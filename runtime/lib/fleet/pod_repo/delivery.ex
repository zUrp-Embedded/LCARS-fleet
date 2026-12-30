defmodule Fleet.PodRepo.Delivery do
  @moduledoc """
  A pod's delivery, brought where the engine can judge and publish it without running Git in the
  pod's repository.

  `with_delivery/5` opens a quarantine of the engine (`Fleet.PodRepo.Fetch.with_quarantine/2`),
  fills it from the forge (`Fleet.PodRepo.Fetch.fetch_forge/3`: the forge's branches under
  `refs/forge/*`, its tags), then fetches the pod's ref into it through the sandboxed upload-pack
  (`Fleet.PodRepo.Fetch.fetch/4`: only what the forge lacks travels), and hands `fun` the commit
  fetched. That commit is PINNED: what the pod does to its repository afterwards changes nothing
  judged or pushed. The quarantine is removed afterwards, whatever `fun` returns or raises; nothing
  of the delivery, nor of the forge as read then, outlives it.

  In the quarantine, what the forge already has is its `refs/forge/*` and its tags, as the forge
  had them when the delivery began: `published_args/0` names them to Git.

  The forge's copy holds every object of the forge by default (`forge_blobs: :all`). A reader that
  knows which files it reads asks for `forge_blobs: :read`: the copy holds the forge's commits and
  trees, without a blob, and the pod's fetch adds only what the forge lacks — a file no commit of
  the delivery touches stays on the forge, however heavy. That reader then brings the blobs it
  reads, and only them: `fetch_commit_blobs/3` (what the diffs of a range of commits read, as the
  delivery gate renders them), `fetch_diff_blobs/3` (what a diff between two revisions reads).
  Nothing is fetched behind its back (lazy fetches are off): a blob it did not bring is missing,
  and the git command that reads it fails; it never reads it from the forge unasked. A forge that
  does not filter what it sends ignores the filter and sends every object: the whole copy, as with
  `:all`.
  """

  alias Fleet.Credentials.Shell
  alias Fleet.PodRepo.Fetch

  @default_timeout_ms 300_000
  # The pod's fetch keeps at least this share of the budget: the forge's fetch is cut before it, so a
  # slow forge is the engine's refusal and a fetch of the pod that runs out of time is the pod's.
  @min_fetch_ms 10_000
  # The smallest budget a delivery accepts: the pod fetch's share and room for the forge's.
  @min_timeout_ms 3 * @min_fetch_ms
  # About 80 000 entries of a listing: past that, the pod's tree is refused, never cut.
  @max_listing_bytes 8_388_608
  # The raw diffs a reader's blobs are named from: tree reads only, about 300 000 changed paths.
  @max_raw_bytes 67_108_864
  # Blob ids asked of the quarantine in one command.
  @oids_per_check 1_000
  @missing_check ["rev-list", "--objects", "--missing=print", "--no-object-names", "--no-walk"]
  @null_oid ~r/\A0+\z/

  # A forge fetch that failed because the forge did not answer (git's messages are in the C locale):
  # anything else it says (401, 403, 404, fsck) stays until fixed.
  @forge_unreachable ~r/Could not resolve host|Failed to connect|Connection refused|Connection reset|Connection timed out|Operation timed out|Empty reply from server|returned error: 5\d\d|HTTP 5\d\d|remote end hung up unexpectedly|gnutls_handshake\(\) failed|SSL_connect|SSL_ERROR|HTTP\/2 stream \d+ was not closed cleanly/

  # Fetch refusals that say nothing about the pod: the engine's own paths, tools or sandbox.
  @engine_fetch_failures [
    :invalid_limits,
    :unsafe_path,
    :wrapper_unavailable,
    :sandbox_failed,
    :exit
  ]

  @enforce_keys [:quarantine, :head]
  defstruct [:quarantine, :head, :forge]

  @type t :: %__MODULE__{quarantine: Path.t(), head: String.t(), forge: String.t() | nil}

  @doc """
  Runs `fun` with the delivery of the pod repository `tree` (its `ref`: `HEAD` or a branch name),
  for the forge repository `repo_url`, and returns what `fun` returned. Refusals before `fun` runs
  are of two kinds:

  - `{:delivery_unavailable, reason}`: the engine could not take a delivery — `{:forge, _}` (the
    forge could not be read, in its share of the budget: all but the pod's #{@min_fetch_ms} ms),
    `{:quarantine, _}`, `{:fetch, _}` for a fetch refusal about the engine's paths, tools or
    sandbox, `{:options, _}`. Nothing is said about the pod; `transient?/1` tells whether it may
    clear on its own.
  - `{:pod_fetch, reason}`: what the pod's repository holds was refused (the other reasons of
    `Fleet.PodRepo.Fetch.fetch/4`, a fetch past the budget included: the pod decides its size).

  Options: `:timeout_ms` (default #{@default_timeout_ms}, at least #{@min_timeout_ms}: a smaller
  budget could never leave the pod's fetch its share), the budget of everything before `fun`;
  `:scratch_root`; `:wrapper` and `:limits` (as for the pod's fetch); `:forge_blobs`, `:all`
  (default) or `:read` (see the module documentation; anything else is `{:options, _}`).
  """
  @spec with_delivery(Path.t(), String.t(), String.t(), keyword(), (t() -> result)) ::
          result | {:error, term()}
        when result: term()
  def with_delivery(tree, repo_url, ref, opts, fun) when is_function(fun, 1) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    with :ok <- budget(timeout_ms),
         {:ok, _blobs} <- forge_blobs(opts) do
      opts
      |> Fetch.scratch_root()
      |> Fetch.with_quarantine(&in_quarantine(&1, tree, repo_url, ref, opts, deadline, fun))
      |> case do
        {:error, {:quarantine_unavailable, reason}} -> unavailable({:quarantine, reason})
        other -> other
      end
    end
  end

  defp in_quarantine(q, tree, repo_url, ref, opts, deadline, fun) do
    {:ok, blobs} = forge_blobs(opts)

    with :ok <- fetch_forge(q, repo_url, blobs, deadline),
         {:ok, head} <- fetch_pod(q, tree, ref, opts, deadline) do
      fun.(%__MODULE__{quarantine: q, head: head, forge: repo_url})
    end
  end

  defp budget(ms) when is_integer(ms) and ms >= @min_timeout_ms, do: :ok
  defp budget(ms), do: unavailable({:options, {:timeout_ms, ms}})

  defp forge_blobs(opts) do
    case Keyword.get(opts, :forge_blobs, :all) do
      blobs when blobs in [:all, :read] -> {:ok, blobs}
      other -> unavailable({:options, {:forge_blobs, other}})
    end
  end

  defp fetch_forge(q, repo_url, blobs, deadline) do
    share = max(remaining(deadline) - @min_fetch_ms, 1)

    case Fetch.fetch_forge(q, repo_url, timeout_ms: share, blobs: blobs == :all) do
      :ok -> :ok
      {:error, reason} -> unavailable({:forge, reason})
    end
  end

  defp fetch_pod(q, tree, ref, opts, deadline) do
    fetch_opts =
      opts
      |> Keyword.take([:wrapper, :limits])
      |> Keyword.put(:timeout_ms, remaining(deadline))

    case Fetch.fetch(q, tree, ref, fetch_opts) do
      {:ok, head} -> {:ok, head}
      {:error, reason} -> fetch_refused(reason)
    end
  end

  # Every refusal of the fetch is a tuple named by its first element.
  defp fetch_refused(reason) do
    if Enum.member?(@engine_fetch_failures, elem(reason, 0)),
      do: unavailable({:fetch, reason}),
      else: {:error, {:pod_fetch, reason}}
  end

  defp unavailable(reason), do: {:error, {:delivery_unavailable, reason}}

  @doc """
  Whether the reason of a `{:delivery_unavailable, reason}` may clear on its own: a forge that did
  not answer (no connection, a timeout, a 5xx), a fetch or a listing that could not start (out of
  descriptors or processes), a listing that ran out of time. The others stay until someone fixes
  the machine or the forge: a forge URL refused,
  credentials refused (401, 403), a repository gone (404), an object the forge holds refused by
  fsck, a tool or the wrapper missing, a quarantine root unusable, a budget too small.
  """
  @spec transient?(term()) :: boolean()
  def transient?({:forge, {:timeout, _}}), do: true
  def transient?({:forge, {:exit, {:port_open, _}}}), do: true
  def transient?({:listing, {:timeout, _}}), do: true
  def transient?({:listing, {:exit, {:port_open, _}}}), do: true

  def transient?({:forge, {:forge_fetch_failed, _, out}}) when is_binary(out),
    do: Regex.match?(@forge_unreachable, out)

  # The blobs a reader brings come from the same forge: what may clear there clears here.
  def transient?({:forge_blobs, {:fetch, reason}}), do: transient?({:forge, reason})
  def transient?({:forge_blobs, {:timeout, _}}), do: true
  def transient?({:forge_blobs, {:exit, {:port_open, _}}}), do: true

  def transient?(_), do: false

  @doc """
  Brings from the forge, into the delivery's quarantine, the blobs that the diffs of the commits
  `revisions` read (revision arguments, as the delivery gate takes them:
  `Fleet.Workflow.DeliverableGate.revisions/2`) and that the quarantine lacks: both sides of every
  path a commit changes against each of its parents, a root commit's whole tree, and, for a merge
  of two parents, both sides of every path each parent changes against their merge base — what a
  content merge and a rename detection between them read (`--diff-merges=remerge`,
  `--find-renames`). A merge whose parents have several merge bases is merged against a base Git
  builds from them, which no list of paths names: the whole forge is fetched again
  (`Fleet.PodRepo.Fetch.fetch_forge/3` with `refetch: true`), every blob of it. Only trees are read
  to name them, never a blob.

  `:ok` — nothing to bring included, and always in a quarantine whose copy holds every blob —, or
  `{:error, {:delivery_unavailable, {:forge_blobs, reason}}}`: `{:fetch, reason}` when the forge
  did not hand them over, else the reason a git command of the quarantine failed. Option
  `:timeout_ms` (default #{@default_timeout_ms}), for all of it.
  """
  @spec fetch_commit_blobs(t(), [String.t()], keyword()) :: :ok | {:error, term()}
  def fetch_commit_blobs(%__MODULE__{} = d, revisions, opts \\ []) when is_list(revisions) do
    deadline =
      System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    raw =
      ["log", "--raw", "-r", "--no-abbrev", "--no-renames", "--root", "--diff-merges=separate"] ++
        ["--format="] ++ revisions

    result =
      with {:ok, changed} <- raw_oids(d.quarantine, raw, deadline),
           {:ok, merged} <- merge_oids(d.quarantine, revisions, deadline) do
        case merged do
          :refetch -> refetch(d, deadline)
          oids -> fetch_missing(d, changed ++ oids, deadline)
        end
      end

    blobs_result(result)
  end

  @doc """
  Brings from the forge, into the delivery's quarantine, the blobs that `git diff` of the
  revision arguments `diff_args` reads and that the quarantine lacks: both sides of every path the
  diff changes (`--no-renames`). Results and option as for `fetch_commit_blobs/3`.
  """
  @spec fetch_diff_blobs(t(), [String.t()], keyword()) :: :ok | {:error, term()}
  def fetch_diff_blobs(%__MODULE__{} = d, diff_args, opts \\ []) when is_list(diff_args) do
    deadline =
      System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    raw = ["diff", "--raw", "-r", "--no-abbrev", "--no-renames"] ++ diff_args ++ ["--"]

    result =
      with {:ok, oids} <- raw_oids(d.quarantine, raw, deadline),
           do: fetch_missing(d, oids, deadline)

    blobs_result(result)
  end

  defp blobs_result(:ok), do: :ok
  defp blobs_result({:error, reason}), do: unavailable({:forge_blobs, reason})

  # Every object id a raw diff names, both sides, but a gitlink's (a commit of another repository)
  # and the null id of a side that does not exist. Lines are `:<mode> <mode> <oid> <oid> <status>`
  # then a tab and the path, quoted by git when odd: a path never starts a line.
  defp raw_oids(q, args, deadline) do
    with {:ok, out} <- git_read(q, args, deadline) do
      oids =
        for line <- String.split(out, "\n"),
            [_, m1, m2, o1, o2] <-
              [Regex.run(~r/\A:(\d{6}) (\d{6}) ([0-9a-f]{40,64}) ([0-9a-f]{40,64}) /, line)],
            {mode, oid} <- [{m1, o1}, {m2, o2}],
            mode != "160000" and not Regex.match?(@null_oid, oid),
            do: oid

      {:ok, oids}
    end
  end

  # The merges of two parents among `revisions`: what each parent changes against their merge
  # base; against each other when they have none (a merge of unrelated histories: every path both
  # add is merged). An octopus is refused by the gate before any diff of it is rendered.
  defp merge_oids(q, revisions, deadline) do
    with {:ok, out} <-
           git_read(q, ["rev-list", "--min-parents=2", "--parents" | revisions], deadline) do
      out
      |> String.split("\n", trim: true)
      |> Enum.map(&String.split/1)
      |> Enum.reduce_while({:ok, []}, &merge_step(q, &1, &2, deadline))
    end
  end

  defp merge_step(q, [_merge, p1, p2], {:ok, acc}, deadline) do
    case merge_side_oids(q, p1, p2, deadline) do
      {:ok, :refetch} -> {:halt, {:ok, :refetch}}
      {:ok, oids} -> {:cont, {:ok, oids ++ acc}}
      {:error, _} = err -> {:halt, err}
    end
  end

  defp merge_step(_q, _octopus, acc, _deadline), do: {:cont, acc}

  defp merge_side_oids(q, p1, p2, deadline) do
    with {:ok, bases} <- merge_bases(q, p1, p2, deadline) do
      case bases do
        [] -> tree_diff_oids(q, [{p1, p2}], deadline)
        [base] -> tree_diff_oids(q, [{base, p1}, {base, p2}], deadline)
        _several -> {:ok, :refetch}
      end
    end
  end

  # git answers 1, with nothing, for commits without a common ancestor.
  defp merge_bases(q, p1, p2, deadline) do
    case run_git(q, ["merge-base", "--all", p1, p2], deadline) do
      {:ok, {out, 0}} -> {:ok, String.split(out, "\n", trim: true)}
      {:ok, {"", 1}} -> {:ok, []}
      other -> git_failed(other)
    end
  end

  defp tree_diff_oids(q, pairs, deadline) do
    Enum.reduce_while(pairs, {:ok, []}, fn {from, to}, {:ok, acc} ->
      case raw_oids(q, ["diff-tree", "-r", "--no-abbrev", "--no-renames", from, to], deadline) do
        {:ok, oids} -> {:cont, {:ok, oids ++ acc}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp refetch(d, deadline) do
    opts = [refetch: true, timeout_ms: remaining(deadline)]
    fetched(Fetch.fetch_forge(d.quarantine, d.forge, opts))
  end

  defp fetched(:ok), do: :ok
  defp fetched({:error, reason}), do: {:error, {:fetch, reason}}

  # The quarantine is asked which of them it lacks (`--missing=print`: `?<oid>`), and the forge
  # sends those: an object the quarantine lacks is one the forge's copy named and left there — the
  # pod's fetch checked that everything else it links to arrived.
  defp fetch_missing(d, oids, deadline) do
    oids
    |> Enum.uniq()
    |> Enum.chunk_every(@oids_per_check)
    |> Enum.reduce_while({:ok, []}, fn chunk, {:ok, acc} ->
      case git_read(d.quarantine, @missing_check ++ chunk, deadline) do
        {:ok, out} ->
          {:cont, {:ok, acc ++ for("?" <> oid <- String.split(out, "\n", trim: true), do: oid)}}

        {:error, _} = err ->
          {:halt, err}
      end
    end)
    |> case do
      {:ok, []} ->
        :ok

      {:ok, missing} ->
        opts = [timeout_ms: remaining(deadline)]
        fetched(Fetch.fetch_forge_objects(d.quarantine, d.forge, missing, opts))

      {:error, _} = err ->
        err
    end
  end

  defp git_read(q, args, deadline) do
    case run_git(q, args, deadline) do
      {:ok, {out, 0}} -> {:ok, out}
      other -> git_failed(other)
    end
  end

  defp run_git(q, args, deadline) do
    Shell.run("git", Shell.git_safe_config_args() ++ ["-C", q | args],
      env: Fetch.engine_env(),
      timeout_ms: remaining(deadline),
      max_output_bytes: @max_raw_bytes
    )
  end

  defp git_failed({:ok, {out, rc}}), do: {:error, {:git_failed, rc, tail(out)}}
  defp git_failed({:error, _} = err), do: err

  @doc """
  What the pod delivers, seen once: the commit its `HEAD` names and the regular files that commit
  tracks under `prefixes` (leading directories, or a file path; `""` is the whole tree), with their
  sizes, read in a quarantine (`ls-tree`: never a stat in the pod's tree, never a link followed).
  Only regular files (modes 100644, 100755) are listed: a link or a submodule is no delivered file.

  `{:ok, %{head: sha, files: [{path, size}]}}`, or the refusals of `with_delivery/5`, and of the
  listing itself: `{:pod_listing, {:too_many_files, max_bytes}}` when what the commit tracks under
  the prefixes exceeds the listing buffer (the pod's tree decides that), `{:delivery_unavailable,
  {:listing, reason}}` otherwise (the engine's git failed, timed out, or wrote a line the parser
  does not know: nothing is guessed from it). Options as for `with_delivery/5`, and
  `:max_listing_bytes` (default #{@max_listing_bytes}), the listing buffer.
  """
  @spec listing(Path.t(), String.t(), [String.t()], keyword()) ::
          {:ok, %{head: String.t(), files: [{String.t(), non_neg_integer()}]}} | {:error, term()}
  def listing(tree, repo_url, prefixes, opts \\ []) when is_list(prefixes) do
    max_bytes = Keyword.get(opts, :max_listing_bytes, @max_listing_bytes)

    with_delivery(tree, repo_url, "HEAD", opts, fn d ->
      with {:ok, files} <- tracked_files(d.quarantine, d.head, prefixes, max_bytes),
           do: {:ok, %{head: d.head, files: files}}
    end)
  end

  # `<mode> <type> <object> <size>\t<path>`, NUL-terminated: paths come as they are, any byte but
  # NUL. Pathspecs are literal: a card's path is never pathspec magic.
  defp tracked_files(q, head, prefixes, max_bytes) do
    paths = if Enum.member?(prefixes, ""), do: [], else: Enum.uniq(prefixes)

    case Shell.run(
           "git",
           Shell.git_safe_config_args() ++
             ["--literal-pathspecs", "-C", q, "ls-tree", "-r", "-l", "-z", head, "--" | paths],
           env: Fetch.engine_env(),
           max_output_bytes: max_bytes
         ) do
      {:ok, {out, 0}} ->
        out |> String.split(<<0>>, trim: true) |> parse_entries([])

      {:ok, {out, rc}} ->
        unavailable({:listing, {:listing_failed, rc, tail(out)}})

      {:error, {:output_overflow, _, max_bytes}} ->
        {:error, {:pod_listing, {:too_many_files, max_bytes}}}

      {:error, reason} ->
        unavailable({:listing, reason})
    end
  end

  defp parse_entries([], acc), do: {:ok, Enum.reverse(acc)}

  defp parse_entries([entry | rest], acc) do
    case Regex.run(~r/\A(\d{6}) (blob|tree|commit) ([0-9a-f]+) +(-|[0-9]+)\t(.+)\z/s, entry) do
      [_, mode, "blob", _oid, size, path] ->
        parse_entries(rest, regular_file(mode, size, path) ++ acc)

      [_, _mode, _type, _oid, _size, _path] ->
        parse_entries(rest, acc)

      nil ->
        unavailable({:listing, {:unparsed, String.slice(entry, 0, 200)}})
    end
  end

  # A blob is a delivered file only as a regular file: a link is a blob too (mode 120000).
  defp regular_file("100644", size, path), do: [{path, String.to_integer(size)}]
  defp regular_file("100755", size, path), do: [{path, String.to_integer(size)}]
  defp regular_file(_mode, _size, _path), do: []

  defp tail(out) when byte_size(out) > 500, do: binary_part(out, byte_size(out) - 500, 500)
  defp tail(out), do: out

  @doc """
  The revision arguments that name what the forge already has, as seen from a delivery's
  quarantine: the forge's branches and tags fetched into it.
  """
  @spec published_args() :: [String.t()]
  def published_args, do: ["--glob=refs/forge/*", "--tags"]

  # At least one millisecond: an exhausted budget still yields a typed timeout, never a bad option.
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 1)
end
