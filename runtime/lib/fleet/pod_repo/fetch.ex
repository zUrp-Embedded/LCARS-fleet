defmodule Fleet.PodRepo.Fetch do
  @moduledoc """
  Brings a pod's commits into a repository the engine owns, without trusting the repository they
  come from.

  A repository a pod can write is an untrusted REMOTE. Running Git inside it on the host obeys its
  configuration (hooks, textconv, filters, receive-pack, credential helpers), its alternates and any
  symlink or gitfile it holds. This module never does: it fetches from it into a QUARANTINE, and the
  upload-pack that reads the pod's repository runs in a sandbox that sees nothing else
  (`bin/untrusted_upload_pack.sh`), so whatever points outside that repository resolves to nothing.

  - `with_quarantine/2` (or `open_quarantine/1` and `close/1`) gives a gesture a fresh bare
    repository of the engine and removes it afterwards: accepted or refused, nothing a pod sent
    persists, and nothing the engine read from the forge outlives the gesture either (no cache to
    fall out of step). Quarantines live under a directory of the current node boot, under
    `scratch_root/1`, marked with the node's OS pid; every opening sweeps what dead nodes left
    behind and this node's own quarantines older than any gesture (a gesture killed mid-way).
  - `with_lasting_copy/3` is the one exception, for a gesture that comes back to the same
    repository again and again (`Fleet.PodRepo.FaceGit.fetch_forge/4`, the follow of a workshop
    face): a bare repository of the engine, named by its caller, that outlives the gesture and the
    node boot (under `scratch_root/1`, beside the boot directories, never swept with them), so the
    next gesture fetches only what is new to it. Everything it holds came in through this module,
    checked on reception like a quarantine's; one gesture at a time holds it; one no gesture used
    for 30 days is removed.
  - `fetch_forge/3` fills a quarantine from the forge: every branch under `refs/forge/*`, its
    tags; or only the branches a gesture names, with the tags that point into their history, and
    the commits it names by their id (`refs/pinned/*`). It is the engine's copy of the forge for
    one gesture, and what the forge already has. A gesture that reads one file of one branch
    copies only that branch's tip, without its blobs, and then the blobs it reads
    (`fetch_forge_object/4`); a gesture that reads a few files of the whole forge copies its
    commits and trees without blobs (`blobs: false`), then the blobs it reads
    (`fetch_forge_objects/4`).
  - `fetch/4` brings one ref of the pod's repository into the quarantine as `refs/pod/head` and
    returns the commit it names. Fetched after the forge, only what the forge lacks travels. The
    engine side runs with no system or global configuration, no inherited `GIT_*` variable, the C
    locale, no template, no lazy fetch, objects checked on reception (`transfer.fsckObjects`; in a
    copy of the forge without its blobs, a pack with no delta against what the copy lacks, each of
    its objects checked once received, see `fetch/4`), only the file transport, and under resource
    limits (`prlimit`) on top of the deadline.

  Judging and publishing then happen in the quarantine. Paths come from the engine: the pod
  repository must be an absolute, canonical path with no symlink in any component (the sandbox
  re-checks it on the directory it binds, so a component swapped after this check is refused too).
  A refusal is read from the engine's own lines and from the sandbox's prefixed ones, never from
  text the pod controls.
  """

  alias Fleet.Credentials.{ForgeAuth, Shell}

  @pod_ref "refs/pod/head"
  # A quarantine of this node older than this outlived any gesture (they are bounded well below):
  # its holder was killed before it could remove it.
  @stale_quarantine_s 3_600

  # prlimit bounds each process of the fetch, and every child inherits them (the sandboxed
  # upload-pack included); they are not one shared budget. fsize bounds each file written: with a
  # single pack (fetch.unpackLimit=1 below) a fetch writes one .pack, one .idx and one .rev, so at
  # most three times fsize on disk.
  @default_limits [fsize: 2 * 1024 * 1024 * 1024, as: 4 * 1024 * 1024 * 1024, cpu: 600]
  @limit_names [:fsize, :as, :cpu]
  @fetch_timeout_ms 600_000
  # Reading one ref moves no object: a forge that takes longer does not answer.
  @ref_timeout_ms 30_000

  # The engine's side of every command here: nothing from the host's Git configuration, and git's
  # messages in English (a refusal is named from them). Dropping the system file loses nothing the
  # fleet relies on: the forge is reached over plain http on the machine, proxies come from the
  # environment and certificates from the TLS library's defaults.
  @engine_env [
    {"GIT_CONFIG_NOSYSTEM", "1"},
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_ATTR_NOSYSTEM", "1"},
    {"GIT_NO_LAZY_FETCH", "1"},
    {"GIT_TEMPLATE_DIR", ""},
    {"GIT_TERMINAL_PROMPT", "0"},
    {"LC_ALL", "C"},
    {"LANGUAGE", false}
  ]

  # A quarantine lives for one gesture: no maintenance ever runs in it.
  @no_maintenance ["-c", "gc.auto=0", "-c", "maintenance.auto=false"]

  # One pack whatever its size, one thread and bounded pack windows: the address-space limit holds
  # while the packs already there are mapped. Both fetches into a quarantine use them.
  @pack_bounds [
    "-c",
    "fetch.unpackLimit=1",
    "-c",
    "pack.threads=1",
    "-c",
    "core.packedGitWindowSize=32m",
    "-c",
    "core.packedGitLimit=256m"
  ]

  # Receiving what a pod sends: only the file transport, the pack bounds; objects are checked on
  # reception, or right after it in a copy of the forge without its blobs (`receive_config/1`).
  @receive_transport ["-c", "protocol.allow=never", "-c", "protocol.file.allow=always"]

  # Where a copy names the commits it took by their id (`fetch_forge/3`, `:commits`).
  @pinned_prefix "refs/pinned/"

  # The name a copy without blobs gives the forge, on its command lines only.
  @forge_remote "forge"
  # Object ids on one command line: 41 bytes each, far below any argument limit.
  @objects_per_fetch 1_000

  @quarantine_re ~r/\Aq-[0-9a-f]{32}\.git\z/

  # Lasting copies: beside the boot directories, never one of them (the quarantines' sweep only
  # reads `boot-*` and `.new-boot-*`).
  @lasting_dir "lasting"
  @lasting_re ~r/\A[0-9a-f]{64}\.git\z/
  # Touched at every opening: how long since a gesture used the copy.
  @lasting_mark "lcars-opened"
  @lasting_unused_s 30 * 24 * 3600
  @lasting_max_packs 32

  @doc """
  The directory of the engine's quarantines and gesture files: option `:scratch_root`, else
  `:pod_repo_scratch_root` from configuration, else `~/.lcars/pod-repo`.
  """
  @spec scratch_root(keyword()) :: Path.t()
  def scratch_root(opts \\ []) do
    Keyword.get(opts, :scratch_root) ||
      Application.get_env(:lcars_fleet, :pod_repo_scratch_root) ||
      Path.join(Fleet.Layout.state_dir(), "pod-repo")
  end

  @doc """
  Fetches every branch of the forge repository `forge_url` into the engine's bare repository `repo`
  (a quarantine) under `refs/forge/*`, and its tags — or only what `:branch`, `:branches` or
  `:commits` names. `forge_url` is http or https, no redirect
  followed; authentication comes from ForgeAuth, never argv. Objects are checked on reception: a
  malformed object on the forge stops the gesture, loudly, until it is fixed there.

  Refusals: `{:unsafe_forge_url, url}`, `{:unsafe_path, repo}`, `{:invalid_limits, _}`, the
  refusals of `Fleet.Credentials.ForgeAuth.git_env_result/0` (malformed credentials),
  `{:forge_fetch_failed, rc, output_tail}`, and those of the command itself: `{:timeout, ms}`,
  `{:exit, reason}` (it could not start), `{:output_overflow, _, _}`.

  Options: `:auth` (default true), `:allow_file` (default `:pod_repo_forge_allow_file` from
  configuration, false: an absolute local path as forge, for tests), `:timeout_ms` (default
  #{@fetch_timeout_ms}), `:limits` (as for `fetch/4`), `:branch` (only that branch, as
  `refs/forge/<branch>`, no tag: a gesture that needs one branch does not copy the forge;
  `{:invalid_ref, name}` for a name that is not a branch), `:branches` (a nonempty list: only
  those branches, each as `refs/forge/<branch>`, and the tags that point into their history — Git's own
  tag following, as a clone does; each must exist on the forge, a missing one fails the fetch;
  `{:invalid_ref, name}` as for `:branch`), `:commits` (a nonempty list of object ids: those
  commits and their history, each named `refs/pinned/<id>` in `repo`, no tag; a forge that does
  not serve an object by its id refuses, `{:forge_fetch_failed, _, _}`;
  `{:invalid_object_id, oid}` for a name that is no object id). `:branch`, `:branches` and
  `:commits` exclude one another: `{:invalid_option, :branches}` or `{:invalid_option, :commits}`.
  `:tip_only` (with `:branch` only,
  default false: the branch's tip commit and its trees, no older commit and no blob — a shallow,
  blob-less copy, `--depth=1 --filter=blob:none`; a gesture that reads a few files of the tip then
  fetches their blobs by `fetch_forge_object/4`, and whatever else it reads is missing, never
  fetched behind its back: lazy fetches are off. A forge that does not filter ignores the filter
  and sends the tip's blobs: slower, the same copy. `{:invalid_option, :tip_only}` without
  `:branch`), `:blobs` (default true; false: every commit and tree the copy names, no blob —
  `--filter=blob:none`; the blobs a gesture reads then come by `fetch_forge_objects/4`, and a
  forge that does not filter sends them all, as without the option), `:refetch` (default false;
  true: the whole copy again, every object, whatever the quarantine already holds — the blobs a
  copy without them left on the forge, for a reading that cannot name them; not with `:blobs` or
  `:tip_only`, `{:invalid_option, :refetch}`).
  """
  @spec fetch_forge(Path.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def fetch_forge(repo, forge_url, opts \\ []) when is_binary(repo) and is_binary(forge_url) do
    allow_file = allow_file(opts)
    branch = Keyword.get(opts, :branch)

    with :ok <- engine_path(repo),
         :ok <- forge_source(forge_url, allow_file),
         {:ok, refspecs, tags} <- forge_scope(opts),
         {:ok, source} <- forge_copy(copy_kind(opts), branch, forge_url) do
      run_forge_fetch(repo, allow_file, Map.put(source, :tags, tags), refspecs, opts)
    end
  end

  # What the copy holds: everything, everything again, commits and trees, or the tip of a branch.
  defp copy_kind(opts) do
    case {Keyword.get(opts, :tip_only, false), Keyword.get(opts, :blobs, true),
          Keyword.get(opts, :refetch, false)} do
      {false, true, false} -> :whole
      {false, true, true} -> :refetch
      {false, false, false} -> :blobless
      {true, _, false} -> :tip_only
      {_, _, _} -> :invalid_refetch
    end
  end

  @doc """
  Fetches the one object `oid` of the forge repository `forge_url` into the engine's bare
  repository `repo` — a blob of a tip that `fetch_forge/3` copied with `tip_only: true` — and
  nothing it links to. The forge is told nothing of what `repo` holds (no negotiation), so it sends
  the object even when it is reachable from what `repo` already names. The same transport,
  authentication, object checks and limits as `fetch_forge/3`.

  Refusals: `{:invalid_object_id, oid}`, and those of `fetch_forge/3`. Options: `:auth`,
  `:allow_file`, `:limits`, `:timeout_ms` (default #{@ref_timeout_ms}), as for `fetch_forge/3`.
  """
  @spec fetch_forge_object(Path.t(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def fetch_forge_object(repo, forge_url, oid, opts \\ [])
      when is_binary(repo) and is_binary(forge_url) do
    with :ok <- object_id(oid) do
      fetch_forge_objects(
        repo,
        forge_url,
        [oid],
        Keyword.put_new(opts, :timeout_ms, @ref_timeout_ms)
      )
    end
  end

  @doc """
  Fetches the objects `oids` of the forge repository `forge_url` into the engine's bare repository
  `repo` — blobs that a copy without them (`fetch_forge/3` with `blobs: false` or `tip_only:`) left
  on the forge — and nothing they link to, as `fetch_forge_object/4` does for one. They travel in
  as few commands as the command line allows (#{@objects_per_fetch} objects each), all within
  `:timeout_ms` (default #{@fetch_timeout_ms}). An empty list fetches nothing.

  Refusals: `{:invalid_object_id, oid}` for the first name that is no object id, checked before
  anything runs, and those of `fetch_forge/3`. Options as for `fetch_forge_object/4`.
  """
  @spec fetch_forge_objects(Path.t(), String.t(), [String.t()], keyword()) ::
          :ok | {:error, term()}
  def fetch_forge_objects(repo, forge_url, oids, opts \\ [])
      when is_binary(repo) and is_binary(forge_url) and is_list(oids) do
    allow_file = allow_file(opts)

    deadline =
      System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout_ms, @fetch_timeout_ms)

    with :ok <- engine_path(repo),
         :ok <- forge_source(forge_url, allow_file),
         :ok <- object_ids(oids) do
      source = %{
        config: forge_remote(forge_url) ++ ["-c", "fetch.negotiationAlgorithm=noop"],
        word: @forge_remote,
        flags: []
      }

      oids
      |> Enum.uniq()
      |> Enum.chunk_every(@objects_per_fetch)
      |> Enum.reduce_while(:ok, fn chunk, :ok ->
        opts = Keyword.put(opts, :timeout_ms, left(deadline))
        fetch_chunk(repo, allow_file, source, chunk, opts)
      end)
    end
  end

  defp fetch_chunk(repo, allow_file, source, chunk, opts) do
    case run_forge_fetch(repo, allow_file, source, chunk, opts) do
      :ok -> {:cont, :ok}
      {:error, _} = err -> {:halt, err}
    end
  end

  defp object_ids(oids) do
    Enum.reduce_while(oids, :ok, fn oid, :ok ->
      case object_id(oid) do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  defp object_id(oid) when is_binary(oid) do
    if oid =~ ~r/\A[0-9a-f]{40}([0-9a-f]{24})?\z/,
      do: :ok,
      else: {:error, {:invalid_object_id, oid}}
  end

  defp object_id(oid), do: {:error, {:invalid_object_id, oid}}

  defp allow_file(opts) do
    Keyword.get_lazy(opts, :allow_file, fn ->
      Application.get_env(:lcars_fleet, :pod_repo_forge_allow_file, false)
    end)
  end

  defp run_forge_fetch(repo, allow_file, source, refspecs, opts) do
    with {:ok, limits} <- limits(opts),
         {:ok, auth_env} <- auth_env(Keyword.get(opts, :auth, true)) do
      args =
        Shell.git_safe_config_args() ++
          ["-C", repo] ++
          forge_protocols(allow_file) ++
          ["-c", "http.followRedirects=false", "-c", "transfer.fsckObjects=true"] ++
          @pack_bounds ++
          @no_maintenance ++
          source.config ++
          ["fetch", "--no-write-fetch-head"] ++
          tag_flags(Map.get(source, :tags, :none)) ++
          source.flags ++
          ["--end-of-options", source.word] ++
          refspecs

      case Shell.run("prlimit", prlimit_args(limits) ++ ["--", "git" | args],
             env: engine_env(auth_env),
             timeout_ms: Keyword.get(opts, :timeout_ms, @fetch_timeout_ms)
           ) do
        {:ok, {_, 0}} -> :ok
        {:ok, {out, rc}} -> {:error, {:forge_fetch_failed, rc, excerpt(out)}}
        {:error, _} = err -> err
      end
    end
  end

  # The whole copy reads the forge by its URL. The tip-only copy reads it as a named remote of this
  # command line only: Git records a filtered copy as a partial clone of a named remote (a URL is no
  # remote name it accepts), and a missing object of a partial clone is only tolerated when it
  # belongs to that remote. The quarantine's own configuration keeps the remote's partial-clone
  # marks, never its URL.
  # Every object again, read by its URL as the whole copy: no filter a copy without blobs recorded
  # for the named remote applies, and nothing the quarantine holds is negotiated away.
  defp forge_copy(:whole, _branch, forge_url),
    do: {:ok, %{config: [], word: forge_url, flags: []}}

  defp forge_copy(:refetch, _branch, forge_url),
    do: {:ok, %{config: [], word: forge_url, flags: ["--refetch"]}}

  defp forge_copy(:blobless, _branch, forge_url) do
    flags = ["--filter=blob:none"]
    {:ok, %{config: forge_remote(forge_url), word: @forge_remote, flags: flags}}
  end

  defp forge_copy(:tip_only, branch, forge_url) when is_binary(branch) do
    flags = ["--depth=1", "--filter=blob:none"]
    {:ok, %{config: forge_remote(forge_url), word: @forge_remote, flags: flags}}
  end

  defp forge_copy(:tip_only, _branch, _forge_url), do: {:error, {:invalid_option, :tip_only}}

  defp forge_copy(:invalid_refetch, _branch, _forge_url),
    do: {:error, {:invalid_option, :refetch}}

  defp forge_remote(forge_url), do: ["-c", "remote.#{@forge_remote}.url=#{forge_url}"]

  # Credentials never ride in the URL: it ends up as the origin of every workspace, which the pod
  # reads. Authentication comes from ForgeAuth.
  defp forge_source("http" <> _ = url, _allow_file) do
    case URI.new(url) do
      {:ok, %URI{scheme: "http", userinfo: nil, host: host}}
      when is_binary(host) and host != "" ->
        :ok

      {:ok, %URI{scheme: "https", userinfo: nil, host: host}}
      when is_binary(host) and host != "" ->
        :ok

      _ ->
        {:error, {:unsafe_forge_url, url}}
    end
  end

  # A local forge (tests) is an argv word here, never a shell word: absolute and free of control
  # characters is enough.
  defp forge_source(path, true) do
    if Path.type(path) == :absolute and not String.match?(path, ~r/[\x00-\x1F\x7F]/),
      do: :ok,
      else: {:error, {:unsafe_forge_url, path}}
  end

  defp forge_source(url, false), do: {:error, {:unsafe_forge_url, url}}

  # What the copy names, and which tags come with it: every branch and every tag (`:none` to
  # follow, the tags are named), one branch without tags, a few branches and the tags that point
  # into their history (`:follow`: Git's own tag following), or a few commits by their id.
  defp forge_scope(opts) do
    scope = for key <- [:branch, :branches, :commits], do: Keyword.get(opts, key)

    case List.to_tuple(scope) do
      {nil, nil, nil} ->
        {:ok, ["+refs/heads/*:refs/forge/*", "+refs/tags/*:refs/tags/*"], :none}

      {branch, nil, nil} ->
        with {:ok, spec} <- branch_refspec(branch), do: {:ok, [spec], :none}

      {nil, [_ | _] = branches, nil} ->
        with {:ok, specs} <- all_ok(branches, &branch_refspec/1), do: {:ok, specs, :follow}

      {nil, nil, [_ | _] = commits} ->
        with {:ok, specs} <- all_ok(commits, &commit_refspec/1), do: {:ok, specs, :none}

      {_, nil, _} ->
        {:error, {:invalid_option, :commits}}

      _ ->
        {:error, {:invalid_option, :branches}}
    end
  end

  defp branch_refspec(branch) when is_binary(branch) do
    if Fleet.GitRef.valid?(branch) and not String.starts_with?(branch, ["-", "refs/"]),
      do: {:ok, "+refs/heads/#{branch}:refs/forge/#{branch}"},
      else: {:error, {:invalid_ref, branch}}
  end

  defp branch_refspec(other), do: {:error, {:invalid_ref, other}}

  # A commit taken by its id is named in the copy, so that a fetch from the copy that allows only
  # reachable objects (`uploadpack.allowReachableSHA1InWant`) reaches it.
  defp commit_refspec(oid) do
    with :ok <- object_id(oid), do: {:ok, "+#{oid}:#{@pinned_prefix}#{oid}"}
  end

  defp all_ok(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, spec} -> {:cont, {:ok, acc ++ [spec]}}
        err -> {:halt, err}
      end
    end)
  end

  defp tag_flags(:follow), do: []
  defp tag_flags(:none), do: ["--no-tags"]

  @doc """
  The commit the branch `branch` of the forge repository `forge_url` points at, read without
  transferring any object (`ls-remote`), from the engine's bare repository `repo` (a quarantine:
  only the engine's configuration applies), or from no repository at all when `repo` is nil (run
  from `/`: a gesture that only asks where the branch is makes no quarantine for it). `{:ok, sha}`,
  `{:ok, nil}` when the forge has no such branch, or the refusals of `fetch_forge/3` —
  `{:forge_ls_remote_failed, rc, output_tail}` for a command that failed.

  Options: `:auth` (default true), `:allow_file` (as for `fetch_forge/3`), `:timeout_ms` (default
  #{@ref_timeout_ms}).
  """
  @spec forge_branch_head(Path.t() | nil, String.t(), String.t(), keyword()) ::
          {:ok, String.t() | nil} | {:error, term()}
  def forge_branch_head(repo, forge_url, branch, opts \\ [])
      when (is_nil(repo) or is_binary(repo)) and is_binary(forge_url) and is_binary(branch) do
    allow_file =
      Keyword.get_lazy(opts, :allow_file, fn ->
        Application.get_env(:lcars_fleet, :pod_repo_forge_allow_file, false)
      end)

    ref = "refs/heads/" <> branch

    with :ok <- ls_remote_place(repo),
         :ok <- forge_source(forge_url, allow_file),
         {:ok, auth_env} <- auth_env(Keyword.get(opts, :auth, true)) do
      args =
        Shell.git_safe_config_args() ++
          repo_args(repo) ++
          forge_protocols(allow_file) ++
          ["-c", "http.followRedirects=false"] ++
          ["ls-remote", "--refs", "--end-of-options", forge_url, ref]

      case Shell.run("git", args,
             env: engine_env(auth_env),
             timeout_ms: Keyword.get(opts, :timeout_ms, @ref_timeout_ms),
             cd: repo || "/"
           ) do
        {:ok, {out, 0}} -> {:ok, head_of(out, ref)}
        {:ok, {out, rc}} -> {:error, {:forge_ls_remote_failed, rc, excerpt(out)}}
        {:error, _} = err -> err
      end
    end
  end

  defp ls_remote_place(nil), do: :ok
  defp ls_remote_place(repo), do: engine_path(repo)

  defp repo_args(nil), do: []
  defp repo_args(repo), do: ["-C", repo]

  # `<sha>\t<ref>` lines; a pattern also matches longer refs ending with it, so only the exact
  # ref counts.
  defp head_of(out, ref),
    do: out |> String.split("\n", trim: true) |> Enum.find_value(&exact_head(&1, ref))

  defp exact_head(line, ref) do
    case String.split(line, "\t") do
      [sha, ^ref] -> if sha =~ ~r/\A[0-9a-f]{40}([0-9a-f]{24})?\z/, do: sha
      _ -> nil
    end
  end

  defp forge_protocols(allow_file) do
    ["-c", "protocol.allow=never", "-c", "protocol.http.allow=always"] ++
      ["-c", "protocol.https.allow=always"] ++
      if allow_file, do: ["-c", "protocol.file.allow=always"], else: []
  end

  @doc """
  Opens a fresh, empty bare quarantine under the directory of the current node boot in `root`, and
  returns its path. The name is random and the directory is created exclusively: a quarantine is
  never one that existed.
  """
  @spec open_quarantine(Path.t()) :: {:ok, Path.t()} | {:error, term()}
  def open_quarantine(root) when is_binary(root) do
    with :ok <- engine_path(root),
         {:ok, dir} <- boot_dir(root) do
      q =
        Path.join(
          dir,
          "q-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower) <> ".git"
        )

      create_quarantine(q)
    end
  end

  # A quarantine is created whole or not at all.
  defp create_quarantine(q) do
    with :ok <- mkdir_exclusive(q) do
      case init_bare(q) do
        :ok ->
          {:ok, q}

        {:error, _} = err ->
          _ = File.rm_rf(q)
          err
      end
    end
  end

  # The root and the boot directory are private; re-asserted on every opening, it costs a chmod.
  # The boot directory says which OS process owns it: a sweep never touches a live node's.
  defp boot_dir(root) do
    dir = Path.join(root, boot_token())

    with :ok <- File.mkdir_p(root),
         :ok <- File.chmod(root, 0o700),
         :ok <- ensure_boot_dir(root, dir),
         :ok <- File.chmod(dir, 0o700) do
      {:ok, dir}
    else
      {:error, reason} -> {:error, {:quarantine_root, root, reason}}
    end
  end

  # Made whole under a name of its own, its owner written, then renamed into place: another node's
  # sweep never sees it without its owner. Several processes of this node may race to make it;
  # whichever loses finds it made, and removes its own attempt.
  defp ensure_boot_dir(root, dir) do
    owner = Path.join(dir, "pid")

    if File.regular?(owner) do
      :ok
    else
      staging =
        Path.join(
          root,
          ".new-" <>
            Path.basename(dir) <> "-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
        )

      result =
        with :ok <- File.mkdir(staging),
             :ok <- File.write(Path.join(staging, "pid"), System.pid()) do
          File.rename(staging, dir)
        end

      _ = File.rm_rf(staging)
      if File.regular?(owner), do: :ok, else: result
    end
  end

  # One per node boot.
  defp boot_token do
    case :persistent_term.get({__MODULE__, :boot}, nil) do
      nil ->
        token = "boot-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
        :persistent_term.put({__MODULE__, :boot}, token)
        token

      token ->
        token
    end
  end

  defp mkdir_exclusive(q) do
    case File.mkdir(q) do
      :ok -> :ok
      {:error, reason} -> {:error, {:quarantine_not_created, q, reason}}
    end
  end

  @doc """
  Runs `fun` with a fresh quarantine under `root` and removes it afterwards, whatever `fun` returns
  or raises. Every call sweeps `root` first (`sweep_quarantines/1`). A quarantine that cannot be
  opened is `{:error, {:quarantine_unavailable, reason}}`; anything else is what `fun` returned.
  """
  @spec with_quarantine(Path.t(), (Path.t() -> result)) :: result | {:error, term()}
        when result: term()
  def with_quarantine(root, fun) when is_function(fun, 1) do
    _ = sweep_quarantines(root)

    case open_quarantine(root) do
      {:ok, q} ->
        try do
          fun.(q)
        after
          close(q)
        end

      {:error, reason} ->
        {:error, {:quarantine_unavailable, reason}}
    end
  end

  @doc "Removes a quarantine, whatever it holds. Only a quarantine: any other path is refused."
  @spec close(Path.t()) :: :ok | {:error, {:not_a_quarantine, term()}}
  def close(q) when is_binary(q) do
    if engine_path(q) == :ok and Regex.match?(@quarantine_re, Path.basename(q)) do
      _ = File.rm_rf(q)
      :ok
    else
      {:error, {:not_a_quarantine, q}}
    end
  end

  def close(q), do: {:error, {:not_a_quarantine, q}}

  @doc """
  Runs `fun` with the engine's LASTING copy `name` under `root`, holding it: two gestures never
  write it at the same time on this node. A bare repository that outlives the gesture, unlike a
  quarantine: `<root>/#{@lasting_dir}/<name>.git`, `name` being 64 lowercase hex digits the caller
  derives from what the copy is for. `fun` receives the copy and how it was opened: `:kept` (it
  was there, a bare repository), or `{:made, cause}`, made empty now, `cause` being `:absent` (no
  copy yet) or `{:unusable, detail}` (what was there is not a bare repository; removed first).

  The copy holds only what came in through this module (`fetch/4`, `fetch_forge/3`), objects
  checked on reception: what it keeps between two gestures is what spares the next one a full
  copy, never a word a later gesture takes on trust about another repository. Unlike a
  quarantine, what a pod sent persists in it: a lasting copy serves one repository of one pod,
  which its name says, and is shown to nothing else. Its caller says what its refs mean. Every call first removes the lasting copies no gesture opened for
  #{div(@lasting_unused_s, 86_400)} days (a face gone, a branch renamed), and, after `fun`, rolls
  the copy's small packs together once there are more than #{@lasting_max_packs}
  (`repack --geometric`; a failure there changes nothing the copy holds).

  Refusals: `{:copy_unavailable, reason}` (the root, the name, a copy that cannot be made);
  anything else is what `fun` returned.
  """
  @spec with_lasting_copy(Path.t(), String.t(), (Path.t(), opened -> result)) ::
          result | {:error, {:copy_unavailable, term()}}
        when opened: :kept | {:made, :absent | {:unusable, term()}}, result: term()
  def with_lasting_copy(root, name, fun) when is_function(fun, 2) do
    with :ok <- engine_path(root),
         :ok <- lasting_name(name),
         {:ok, dir} <- lasting_dir(root) do
      copy = Path.join(dir, name <> ".git")
      _ = sweep_lasting(dir, copy)

      :global.trans(
        lasting_lock(copy),
        fn -> hold_lasting(dir, copy, fun) end,
        [node()],
        :infinity
      )
    else
      {:error, reason} -> {:error, {:copy_unavailable, reason}}
    end
  end

  @doc """
  Empties the lasting copy `copy` its holder no longer trusts to describe what it reads (made
  again, bare and empty, in place). Called inside `with_lasting_copy/3`, by its holder. `:ok`, or
  `{:error, {:copy_unavailable, reason}}`; any path that is not a lasting copy is refused.
  """
  @spec renew_lasting_copy(Path.t()) :: :ok | {:error, {:copy_unavailable, term()}}
  def renew_lasting_copy(copy) when is_binary(copy) do
    dir = Path.dirname(copy)

    if lasting_copy?(copy) do
      _ = File.rm_rf(copy)

      case make_lasting(dir, copy) do
        :ok -> :ok
        {:error, reason} -> {:error, {:copy_unavailable, reason}}
      end
    else
      {:error, {:copy_unavailable, {:not_a_lasting_copy, copy}}}
    end
  end

  defp lasting_copy?(copy) do
    engine_path(copy) == :ok and Regex.match?(@lasting_re, Path.basename(copy)) and
      Path.basename(Path.dirname(copy)) == @lasting_dir
  end

  defp lasting_name(name) when is_binary(name) do
    if name =~ ~r/\A[0-9a-f]{64}\z/, do: :ok, else: {:error, {:invalid_name, name}}
  end

  defp lasting_name(name), do: {:error, {:invalid_name, name}}

  defp lasting_lock(copy), do: {{__MODULE__, :lasting, copy}, self()}

  # Private like the boot directories, re-asserted on every opening.
  defp lasting_dir(root) do
    dir = Path.join(root, @lasting_dir)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(root, 0o700),
         :ok <- File.chmod(dir, 0o700) do
      {:ok, dir}
    else
      {:error, reason} -> {:error, {:copy_root, root, reason}}
    end
  end

  defp hold_lasting(dir, copy, fun) do
    case open_lasting(dir, copy) do
      {:ok, opened} ->
        try do
          fun.(copy, opened)
        after
          consolidate(copy)
        end

      {:error, reason} ->
        {:error, {:copy_unavailable, reason}}
    end
  end

  defp open_lasting(dir, copy) do
    case File.lstat(copy) do
      {:error, :enoent} ->
        with :ok <- make_lasting(dir, copy), do: {:ok, {:made, :absent}}

      _ ->
        reopen_lasting(dir, copy, unusable(copy))
    end
  end

  defp reopen_lasting(_dir, copy, nil) do
    _ = File.touch(Path.join(copy, @lasting_mark))
    {:ok, :kept}
  end

  defp reopen_lasting(dir, copy, detail) do
    _ = File.rm_rf(copy)
    with :ok <- make_lasting(dir, copy), do: {:ok, {:made, {:unusable, detail}}}
  end

  # A bare repository of its own: read through --git-dir, so a directory that is none never
  # borrows a repository above it.
  defp unusable(copy) do
    case File.lstat(copy) do
      {:ok, %File.Stat{type: :directory}} ->
        case Shell.run(
               "git",
               Shell.git_safe_config_args() ++
                 ["--git-dir", copy, "rev-parse", "--is-bare-repository"],
               env: engine_env([])
             ) do
          {:ok, {"true\n", 0}} -> nil
          {:ok, {out, rc}} -> {:not_a_bare_repository, rc, excerpt(out)}
          {:error, reason} -> reason
        end

      {:ok, %File.Stat{type: type}} ->
        {:not_a_directory, type}

      {:error, reason} ->
        reason
    end
  end

  # Made whole under a name of its own, then renamed into place: a copy is never half made.
  defp make_lasting(dir, copy) do
    staging =
      Path.join(
        dir,
        ".new-" <>
          Path.basename(copy) <> "-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
      )

    result =
      with :ok <- File.mkdir(staging),
           :ok <- init_bare(staging),
           :ok <- File.touch(Path.join(staging, @lasting_mark)) do
        File.rename(staging, copy)
      end

    _ = File.rm_rf(staging)

    case result do
      :ok -> :ok
      {:error, reason} -> {:error, {:copy_not_made, copy, reason}}
    end
  end

  # A copy no gesture opened for long, unless a gesture holds it now; a copy still being made
  # once older than any gesture.
  defp sweep_lasting(dir, current) do
    names = ls_or_empty(dir)
    cutoff = System.os_time(:second) - @lasting_unused_s

    names
    |> Enum.filter(&Regex.match?(@lasting_re, &1))
    |> Enum.map(&Path.join(dir, &1))
    |> Enum.reject(&(&1 == current))
    |> Enum.filter(&unused_since?(&1, cutoff))
    |> Enum.each(fn copy ->
      :global.trans(lasting_lock(copy), fn -> remove(copy) end, [node()], 0)
    end)

    names
    |> Enum.filter(&String.starts_with?(&1, ".new-"))
    |> Enum.map(&Path.join(dir, &1))
    |> Enum.filter(&older_than_any_gesture?/1)
    |> Enum.each(&remove/1)
  end

  defp unused_since?(copy, cutoff) do
    case File.lstat(Path.join(copy, @lasting_mark), time: :posix) do
      {:ok, %File.Stat{mtime: m}} -> m < cutoff
      {:error, _} -> older_than?(copy, cutoff)
    end
  end

  # Each fetch adds a pack (fetch.unpackLimit=1): past a few dozen, the small ones are rolled
  # together, the large ones left as they are.
  defp consolidate(copy) do
    count =
      case File.ls(Path.join([copy, "objects", "pack"])) do
        {:ok, names} -> Enum.count(names, &String.ends_with?(&1, ".pack"))
        {:error, _} -> 0
      end

    if count > @lasting_max_packs, do: repack(copy), else: :ok
  end

  defp repack(copy) do
    args =
      Shell.git_safe_config_args() ++
        ["-C", copy] ++
        @pack_bounds ++ @no_maintenance ++ ["repack", "-d", "-q", "--geometric=2"]

    # A repack that fails or times out leaves the copy's packs as they were — every object still
    # there, only more packs to read: the next follow that finds too many tries again.
    _ = run_bounded(@default_limits, args, @fetch_timeout_ms)
    :ok
  end

  @doc """
  Removes what gestures left behind under `root`: the boot directories of nodes whose OS process
  is gone (a crash, an earlier boot) and, once old, those a node was still making when it died; and,
  in every other boot directory, quarantines older than #{@stale_quarantine_s} s (a gesture killed
  before it could close its quarantine; also what a dead node leaves when its pid was reused). A
  live node's recent quarantines are never touched: two nodes, or two test runs, can share a root.
  """
  @spec sweep_quarantines(Path.t()) :: :ok | {:error, term()}
  def sweep_quarantines(root) when is_binary(root) do
    current = boot_token()

    with :ok <- engine_path(root) do
      names = ls_or_empty(root)

      names
      |> Enum.filter(&String.starts_with?(&1, "boot-"))
      |> Enum.each(&sweep_boot(Path.join(root, &1), &1 == current))

      # A boot directory still being made (a node that died mid-way): old enough to be dead.
      names
      |> Enum.filter(&String.starts_with?(&1, ".new-boot-"))
      |> Enum.map(&Path.join(root, &1))
      |> Enum.filter(&older_than_any_gesture?/1)
      |> Enum.each(&remove/1)
    end
  end

  defp older_than_any_gesture?(path),
    do: older_than?(path, System.os_time(:second) - @stale_quarantine_s)

  defp older_than?(path, cutoff),
    do: match?({:ok, %File.Stat{mtime: m}} when m < cutoff, File.lstat(path, time: :posix))

  defp sweep_boot(dir, true = _current), do: sweep_stale_quarantines(dir)

  defp sweep_boot(dir, false) do
    if owner_alive?(dir), do: sweep_stale_quarantines(dir), else: remove(dir)
  end

  defp remove(path) do
    _ = File.rm_rf(path)
    :ok
  end

  # A boot directory without a readable owner is one no live node can claim.
  defp owner_alive?(dir) do
    case File.read(Path.join(dir, "pid")) do
      {:ok, pid} ->
        pid = String.trim(pid)
        pid =~ ~r/\A[1-9][0-9]*\z/ and File.dir?("/proc/" <> pid)

      {:error, _} ->
        false
    end
  end

  defp sweep_stale_quarantines(dir) do
    dir
    |> ls_or_empty()
    |> Enum.filter(&Regex.match?(@quarantine_re, &1))
    |> Enum.map(&Path.join(dir, &1))
    |> Enum.filter(&older_than_any_gesture?/1)
    |> Enum.each(&remove/1)
  end

  defp ls_or_empty(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, _} -> []
    end
  end

  @doc """
  Fetches `ref` (`HEAD` or a branch name, never a full ref) of the pod repository `pod_repo` into
  quarantine `q` as `refs/pod/head`, through the sandboxed upload-pack. Returns the commit fetched;
  a ref naming anything else is refused.

  Refusals are named: `:invalid_ref`, `:invalid_limits`, `:unsafe_path`, `:wrapper_unavailable`
  (the script absent, or refusing its own environment: argument, bwrap), `:source_refused` (the
  wrapper's checks of the repository), `:sandbox_failed`, `:source_not_a_repository` (not
  a repository once alone: a `.git` pointing elsewhere, a plain directory), `:source_incomplete`
  (objects it only borrows), `:ref_not_found`, `:fsck_refused`, `:object_missing_from_copy` (an
  object the pack needs — a delta base, an object a received one links to — is neither in it nor
  in the quarantine, and is never fetched behind the engine's back), `:resource_limit` (a bound
  killed a process), `:not_a_commit`; anything else is `:pod_fetch_failed` with the exit code.
  Each carries the end of the output.

  Options: `:wrapper` (the upload-pack script, default from config), `:limits` (keyword of prlimit
  bounds, positive integers: `:fsize`, `:as`, `:cpu`), `:timeout_ms` (default
  #{@fetch_timeout_ms}; `{:error, {:timeout, ms}}` when it passes).

  Into a copy of the forge without its blobs (`fetch_forge/3` with `blobs: false`), a check on
  reception would follow every link of the pod's trees, and a file the pod did not change links
  to a blob that stayed on the forge: it would refuse every delivery. And a thin pack, the one
  `git fetch` always asks for, sends a changed file as a delta against its old version, a blob
  that stayed on the forge too. There, the pod's side is asked by `git fetch-pack` for a pack that
  carries every delta base it uses; each object of it is checked once it is received, before
  anything reads it (`index-pack --fsck-objects` on that pack, the same object checks, the same
  limits, within the same deadline: `:fsck_refused` as on reception), then its links, as the
  fetch's own connectivity check does (`rev-list --objects --exclude-promisor-objects`: an object
  the forge's copy names counts as held by the forge), and only then is `refs/pod/head` written.
  """
  @spec fetch(Path.t(), Path.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def fetch(q, pod_repo, ref, opts \\ []) do
    wrapper = Keyword.get_lazy(opts, :wrapper, &wrapper_path/0)

    deadline =
      System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout_ms, @fetch_timeout_ms)

    with {:ok, source} <- qualify_ref(ref),
         {:ok, limits} <- limits(opts),
         :ok <- pod_repo_path(pod_repo),
         :ok <- usable_wrapper(wrapper),
         {:ok, partial} <- partial_copy?(q),
         :ok <- receive_pod(q, pod_repo, source, wrapper, {limits, partial}, deadline) do
      fetched_commit(q)
    end
  end

  # A whole copy of the forge: one fetch, objects checked on reception (`--strict`).
  defp receive_pod(q, pod_repo, source, wrapper, {limits, false}, deadline),
    do: run_fetch(q, pod_repo, source, wrapper, limits, left(deadline))

  # A copy without its blobs. `git fetch` always asks for a thin pack: the pod would send a
  # changed file as a delta against its old version, which the forge has and this copy does not,
  # and with lazy fetches off nothing could resolve it. `fetch-pack` asks for a pack whose every
  # delta base travels inside it, then the engine does what the fetch would have done after it:
  # the objects checked (`check_received/4`), their links (`connected/4`), the ref.
  defp receive_pod(q, pod_repo, source, wrapper, {limits, true}, deadline) do
    before = packs(q)

    with {:ok, sha} <- run_fetch_pack(q, pod_repo, source, wrapper, limits, left(deadline)),
         :ok <- check_received(q, before, limits, deadline),
         :ok <- connected(q, sha, limits, deadline),
         :ok <- set_pod_ref(q, sha) do
      drop_keeps(q, before)
    end
  end

  defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 1)

  # A copy of the forge without its blobs reads the forge as a named remote, which git records as
  # a promisor: the objects that remote's copy names may be missing here.
  defp partial_copy?(q) do
    case git_in(q, ["config", "--get", "remote.#{@forge_remote}.promisor"]) do
      {:ok, {_, 0}} -> {:ok, true}
      {:ok, {_, 1}} -> {:ok, false}
      {:ok, {out, rc}} -> {:error, {:exit, {:quarantine_config, rc, excerpt(out)}}}
      {:error, _} = err -> err
    end
  end

  defp packs(q) do
    case File.ls(Path.join([q, "objects", "pack"])) do
      {:ok, names} -> names |> Enum.filter(&String.ends_with?(&1, ".pack")) |> MapSet.new()
      {:error, _} -> MapSet.new()
    end
  end

  defp receive_config(partial) do
    fsck = if partial, do: "false", else: "true"

    @receive_transport ++
      ["-c", "transfer.fsckObjects=#{fsck}", "-c", "fetch.fsckObjects=#{fsck}"] ++
      @pack_bounds ++ @no_maintenance
  end

  defp new_packs(q, before), do: q |> packs() |> MapSet.difference(before) |> Enum.sort()

  # What a partial copy received unchecked: the packs that were not there before the fetch (one,
  # fetch.unpackLimit=1; none when the pod sent nothing). Indexed again aside, never in place.
  defp check_received(q, before, limits, deadline) do
    q
    |> new_packs(before)
    |> Enum.reduce_while(:ok, fn pack, :ok ->
      case check_pack(q, Path.join([q, "objects", "pack", pack]), limits, deadline) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp check_pack(q, pack, limits, deadline) do
    aside = Path.join(q, "received-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower))

    case File.mkdir(aside) do
      :ok ->
        try do
          index_pack(q, pack, Path.join(aside, "check.idx"), limits, deadline)
        after
          File.rm_rf(aside)
        end

      {:error, reason} ->
        {:error, {:exit, {:check_aside, reason}}}
    end
  end

  defp index_pack(q, pack, idx, limits, deadline) do
    args =
      Shell.git_safe_config_args() ++
        ["-C", q] ++ @pack_bounds ++ ["index-pack", "--fsck-objects", "-o", idx, pack]

    case run_bounded(limits, args, left(deadline)) do
      {:ok, {_, 0}} -> :ok
      {:ok, {out, rc}} -> {:error, classify_failure(out, rc)}
      {:error, _} = err -> err
    end
  end

  defp limits(opts) do
    given = Keyword.get(opts, :limits, [])

    valid =
      Keyword.keyword?(given) and
        Enum.all?(given, fn {name, value} ->
          Enum.member?(@limit_names, name) and is_integer(value) and value > 0
        end)

    if valid,
      do: {:ok, Keyword.merge(@default_limits, given)},
      else: {:error, {:invalid_limits, given}}
  end

  defp run_fetch(q, pod_repo, source, wrapper, limits, timeout_ms) do
    case run_bounded(limits, fetch_args(q, pod_repo, source, wrapper), timeout_ms) do
      {:ok, {_, 0}} -> :ok
      {:ok, {out, rc}} -> {:error, classify_failure(out, rc)}
      {:error, _} = err -> err
    end
  end

  # The commit `source` named, read from fetch-pack's own report (`<oid> <ref>` on its standard
  # output, a line the pod cannot write: what the sandbox prints is prefixed, what the pod's side
  # sends over the wire is printed as `remote: `).
  defp run_fetch_pack(q, pod_repo, source, wrapper, limits, timeout_ms) do
    case run_bounded(limits, fetch_pack_args(q, pod_repo, source, wrapper), timeout_ms) do
      {:ok, {out, 0}} ->
        report = ~r/^([0-9a-f]{40}(?:[0-9a-f]{24})?) #{Regex.escape(source)}$/m

        case Regex.run(report, out, capture: :all_but_first) do
          [sha] -> {:ok, sha}
          nil -> {:error, {:pod_fetch_failed, 0, excerpt(out)}}
        end

      {:ok, {out, rc}} ->
        {:error, classify_failure(out, rc)}

      {:error, _} = err ->
        err
    end
  end

  # What the fetch's own connectivity check does in a copy of the forge without its blobs: every
  # object the received commit reaches is in the quarantine, or named by the forge's copy (a
  # promisor object). Nothing is fetched to answer it (lazy fetches are off).
  defp connected(q, sha, limits, deadline) do
    args =
      Shell.git_safe_config_args() ++
        ["-C", q] ++
        @pack_bounds ++
        ["rev-list", "--objects", "--quiet", "--exclude-promisor-objects", sha, "--not", "--all"]

    case run_bounded(limits, args, left(deadline)) do
      {:ok, {_, 0}} -> :ok
      {:ok, {out, rc}} -> {:error, classify_failure(out, rc)}
      {:error, _} = err -> err
    end
  end

  defp set_pod_ref(q, sha) do
    case git_in(q, ["update-ref", "--no-deref", @pod_ref, sha]) do
      {:ok, {_, 0}} -> :ok
      {:ok, {out, rc}} -> {:error, {:pod_fetch_failed, rc, excerpt(out)}}
      {:error, _} = err -> err
    end
  end

  # fetch-pack keeps what it received (a `.keep` beside the pack) until a ref names it; the fetch
  # removes it once the ref is written, and so does this.
  defp drop_keeps(q, before) do
    q
    |> new_packs(before)
    |> Enum.each(&File.rm(Path.join([q, "objects", "pack", Path.rootname(&1) <> ".keep"])))
  end

  defp run_bounded(limits, git_args, timeout_ms) do
    Shell.run("prlimit", prlimit_args(limits) ++ ["--", "git" | git_args],
      env: engine_env([]),
      timeout_ms: timeout_ms
    )
  end

  # Each cause is a whole-line pattern on a line the pod cannot start: the engine's git writes
  # unprefixed lines, everything from the sandbox starts with "sandbox| ", and the wrapper's own
  # refusals start with its name. Order matters: an fsck refusal, or a delta whose base is in
  # neither the pack nor the quarantine, also ends in index-pack failing, and is named for its
  # cause; an index-pack killed by a bound leaves only git's generic line (`git fetch`), or the
  # signal that killed it (`git fetch-pack`).
  @failure_causes [
    {~r/^untrusted_upload_pack\.sh: unavailable: /m, :wrapper_unavailable},
    {~r/^untrusted_upload_pack\.sh: /m, :source_refused},
    {~r/^sandbox\| bwrap: /m, :sandbox_failed},
    {~r/^sandbox\| fatal: not a git repository: /m, :source_not_a_repository},
    {~r/^sandbox\| fatal: '[^\n]*' does not appear to be a git repository$/m,
     :source_not_a_repository},
    {~r/^fatal: remote error: upload-pack: not our ref [0-9a-f]+$/m, :source_incomplete},
    {~r/^fatal: couldn't find remote ref /m, :ref_not_found},
    {~r/^error: no such remote ref /m, :ref_not_found},
    {~r/^fatal: fsck error in packed object$/m, :fsck_refused},
    {~r/^fatal: could not fetch [0-9a-f]+ from promisor remote$/m, :object_missing_from_copy},
    {~r/^fatal: pack has [0-9]+ unresolved deltas?$/m, :object_missing_from_copy},
    {~r/^fatal: missing (blob|tree|commit|tag) object /m, :object_missing_from_copy},
    {~r/^error: index-pack died of signal [0-9]+$/m, :resource_limit},
    {~r/^fatal: fetch-pack: invalid index-pack output$/m, :resource_limit}
  ]

  @doc false
  # The name of a failed command's refusal, from its output and exit code (see `@failure_causes`).
  @spec classify_failure(String.t(), integer()) :: tuple()
  def classify_failure(out, rc) do
    case Enum.find(@failure_causes, fn {pattern, _} -> Regex.match?(pattern, out) end) do
      {_, cause} -> {cause, excerpt(out)}
      nil -> {:pod_fetch_failed, rc, excerpt(out)}
    end
  end

  defp fetched_commit(q) do
    with {:ok, {sha, 0}} <- git_in(q, ["rev-parse", "--verify", "-q", @pod_ref]),
         sha = String.trim(sha),
         {:ok, {type, 0}} <- git_in(q, ["cat-file", "-t", sha]) do
      case String.trim(type) do
        "commit" -> {:ok, sha}
        other -> {:error, {:not_a_commit, other}}
      end
    else
      {:ok, {out, rc}} -> {:error, {:pod_fetch_failed, rc, excerpt(out)}}
      {:error, _} = err -> err
    end
  end

  defp git_in(q, args) do
    Shell.run("git", Shell.git_safe_config_args() ++ ["-C", q | args], env: engine_env([]))
  end

  defp fetch_args(q, pod_repo, source, wrapper) do
    Shell.git_safe_config_args() ++
      ["-C", q] ++
      receive_config(false) ++
      [
        "fetch",
        "--no-tags",
        "--no-recurse-submodules",
        "--no-write-fetch-head",
        upload_pack(wrapper, pod_repo),
        "--end-of-options",
        "file://" <> pod_repo,
        "+#{source}:#{@pod_ref}"
      ]
  end

  # No `--thin`, no `--include-tag`: a pack holding every delta base it uses, and only what the
  # ref reaches. fetch-pack takes no `--end-of-options`; neither word after its options can start
  # with a dash (an absolute path behind `file://`, a ref `qualify_ref/1` accepted).
  defp fetch_pack_args(q, pod_repo, source, wrapper) do
    Shell.git_safe_config_args() ++
      ["-C", q] ++
      receive_config(true) ++
      [
        "fetch-pack",
        "--no-progress",
        upload_pack(wrapper, pod_repo),
        "file://" <> pod_repo,
        source
      ]
  end

  # Git runs this through `sh -c`: both paths are refused if they carry a quote or a control
  # character, so single quotes hold them as one word each.
  defp upload_pack(wrapper, pod_repo), do: "--upload-pack='#{wrapper}' '#{pod_repo}'"

  defp prlimit_args(limits) do
    Enum.map(limits, fn {name, value} -> "--#{name}=#{value}" end)
  end

  defp init_bare(dir) do
    case Shell.run("git", Shell.git_safe_config_args() ++ ["init", "-q", "--bare", dir],
           env: engine_env([])
         ) do
      {:ok, {_, 0}} -> :ok
      {:ok, {out, rc}} -> {:error, {:bare_init_failed, rc, excerpt(out)}}
      {:error, _} = err -> err
    end
  end

  @doc """
  The environment of every engine-side Git command of this domain: no system or global
  configuration, no template, no lazy fetch, the C locale, and every inherited `GIT_*` variable
  removed.
  """
  @spec engine_env() :: [{String.t(), String.t() | false}]
  def engine_env, do: engine_env([])

  # Ours first, then what authentication adds (without repeating a variable), and every other
  # inherited GIT_* variable removed: GIT_DIR, GIT_CONFIG_PARAMETERS or
  # GIT_ALTERNATE_OBJECT_DIRECTORIES in the BEAM's environment would otherwise reach every command.
  defp engine_env(extra) do
    env = Enum.uniq_by(@engine_env ++ extra, &elem(&1, 0))

    inherited =
      for {name, _} <- System.get_env(),
          String.starts_with?(name, "GIT_"),
          not List.keymember?(env, name, 0),
          do: {name, false}

    inherited ++ env
  end

  defp auth_env(false), do: {:ok, []}
  defp auth_env(true), do: ForgeAuth.git_env_result()

  # A branch is fetched as refs/heads/<name>: a tag of the same name never shadows it.
  defp qualify_ref("HEAD"), do: {:ok, "HEAD"}

  defp qualify_ref(ref) when is_binary(ref) do
    if Fleet.GitRef.valid?(ref) and not String.starts_with?(ref, "refs/"),
      do: {:ok, "refs/heads/" <> ref},
      else: {:error, {:invalid_ref, ref}}
  end

  defp qualify_ref(ref), do: {:error, {:invalid_ref, ref}}

  # Absolute, canonical, and free of quotes and control characters: these paths are words in a
  # `sh -c` command line.
  defp engine_path(path) when is_binary(path) do
    if Path.type(path) == :absolute and Path.expand(path) == path and
         not String.match?(path, ~r/['\x00-\x1F\x7F]/),
       do: :ok,
       else: {:error, {:unsafe_path, path}}
  end

  defp engine_path(path), do: {:error, {:unsafe_path, path}}

  # The pod repository: an engine path, a directory, and no symlink in any component.
  defp pod_repo_path(path) do
    with :ok <- engine_path(path) do
      cond do
        symlink_component(path) != nil -> {:error, {:unsafe_path, path}}
        not File.dir?(path) -> {:error, {:unsafe_path, path}}
        true -> :ok
      end
    end
  end

  defp symlink_component(path) do
    path
    |> Path.split()
    |> Enum.scan(&Path.join(&2, &1))
    |> Enum.find(&match?({:ok, %File.Stat{type: :symlink}}, File.lstat(&1)))
  end

  defp usable_wrapper(wrapper) do
    with :ok <- engine_path(wrapper),
         {:ok, %File.Stat{type: :regular, mode: mode}} <- File.stat(wrapper),
         true <- Bitwise.band(mode, 0o111) != 0 do
      :ok
    else
      _ -> {:error, {:wrapper_unavailable, wrapper}}
    end
  end

  # The end of the output: git's decisive line comes last, after whatever the source printed.
  defp excerpt(out) do
    length = String.length(out)
    if length > 500, do: String.slice(out, length - 500, 500), else: out
  end

  defp wrapper_path do
    Application.get_env(
      :lcars_fleet,
      :pod_repo_upload_pack_path,
      "/usr/local/bin/untrusted_upload_pack.sh"
    )
  end
end
