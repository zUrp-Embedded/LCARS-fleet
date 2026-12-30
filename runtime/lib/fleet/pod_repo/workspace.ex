defmodule Fleet.PodRepo.Workspace do
  @moduledoc """
  The engine's gestures on a pod workspace. Git never runs in the workspace: a live pod writes
  it, and a repository's own configuration outranks any command-line override. Each gesture runs
  `bin/workspace_provision.sh`, in a sandbox with no network that sees only what the gesture
  needs.

  The workspace HOME (`Fleet.Layout.pod_workspace_home/1`) holds `tree` (the workspace, mounted as
  the pod's cwd, the only part the pod sees) and the engine's `staging`, `trash` (and `trash.*`
  put aside while a writer held one) and the build's transient `built.*` results. What the
  engine keeps about the workspace (the original `CLAUDE.md`, the last base delivered) lives in
  its own directory beside it (`engine_dir/1`), which no sandbox mounts writable.

  - `provision/4` makes the workspace — the first clone and the reset between two tickets are the
    same gesture, in two passes. BUILD makes the repository in `staging` from the engine's copy of
    the forge; nothing the pod sees changes, a failure there leaves the tree as it was. SWAP
    renames the tree's entries into `trash` and the built ones into the tree; the tree directory
    stays (a live pod keeps its mount); a failure there loses the workspace.
  - `refresh_base/4` moves a live pod's `refs/lcars/base` to the forge's branch: the engine packs
    what the pod lacks from its copy of the forge, the sandbox (the tree and the pack only) copies
    the pack and writes the ref as a file.
  - `resume/4` brings a live pod's workspace in step with its pull request on the forge: the
    pod's `HEAD`, fetched as a delivery is, against the PR's head; the base refresh alone when the
    pod is on that head or past it, the workspace made anew at that head when the forge moved past
    the pod or away from it.
  - `original_claude_md/1` is the root `CLAUDE.md` the last provision checked out.
  - `purge/1` empties a directory whatever its modes, in the sandbox.
  - `prune_ignored/2` removes from a workspace that left its pod what its repository ignores.

  Every gesture has one deadline (`:timeout_ms`); each step gets what remains. `provision/4`,
  `refresh_base/4` and `resume/4` first copy from the forge, into a quarantine of their own
  (`Fleet.PodRepo.Fetch.fetch_forge/3`), what they read of it — the base branch, the PR's base,
  the tags that point into them, the pinned base and the lot by their id; no other branch —, under
  `Fleet.PodRepo.Fetch.scratch_root/1`, and remove it at the end: nothing read from the forge
  outlives the gesture.
  """

  require Logger

  alias Fleet.Credentials.Shell
  alias Fleet.PodRepo.Fetch

  @default_timeout_ms 300_000
  # The script's exit code for a tree without a usable .git.
  @unusable_rc 65
  # The share of a gesture's deadline kept for the swap: the build stops before it.
  @swap_reserve_ms 5_000
  # What the engine reads back from a build's result files, at most.
  @max_built_bytes 1_048_576
  # A hook file or pack older than this outlived its gesture (a killed node): swept.
  @stale_s 600

  @type spec :: %{
          required(:base) => String.t(),
          required(:feature) => String.t(),
          optional(:base_sha) => String.t() | nil,
          optional(:pr_base) => String.t() | nil,
          optional(:lot_sha) => String.t() | nil,
          optional(:hook) => String.t() | nil
        }

  @doc """
  Makes `home/tree` anew from the forge repository `repo_url`: branch `spec.base` at
  `spec.base_sha` (or the forge's tip), tags followed, `refs/lcars/base` at the forge's
  `spec.pr_base` (or HEAD), `refs/lcars/lot` at `spec.lot_sha` when given (a lot beside the
  code: matter the pod reads, never checked out), `spec.feature` checked out, harness material
  removed, `spec.hook` (a prepare-commit-msg body) installed. Returns the commit checked out and
  the harness material removed (names as they are, possibly with any byte but NUL).

  Refusals with the tree as it was: `{:forge, reason}` (the forge could not be copied),
  `{:build_failed, reason}`, `{:unavailable, reason}`. The swap failed: `{:workspace_lost, reason}`.
  Options: `:timeout_ms` (default #{@default_timeout_ms}), the whole gesture's budget;
  `:scratch_root` and `:script_path` (defaults from configuration).
  """
  @spec provision(Path.t(), String.t(), spec(), keyword()) ::
          {:ok, %{head: String.t(), removed: [String.t()]}} | {:error, term()}
  def provision(home, repo_url, spec, opts \\ []) when is_binary(home) and is_binary(repo_url) do
    deadline = deadline(opts)
    root = Fetch.scratch_root(opts)

    with {:ok, _} <- private_dirs([home, engine_dir(home)]),
         {:ok, built} <-
           with_forge_copy(repo_url, need(spec), deadline, root, fn copy ->
             build(home, copy, repo_url, spec, deadline, root, opts)
           end),
         :ok <- install(home, built, deadline, opts) do
      {:ok, Map.take(built, [:head, :removed])}
    end
  end

  # What a build made goes in: kept, swapped, the previous entries purged.
  defp install(home, built, deadline, opts) do
    # Checked before anything is kept: a build given up here leaves no trace of itself.
    with :ok <- swap_time_left(deadline),
         :ok <- keep(home, built),
         :ok <- swap(home, deadline, opts) do
      # The previous ticket's entries, emptied now; a live writer holding one only delays it to
      # the next gesture, which purges what is left before building.
      trash = Path.join(home, "trash")
      _ = run([trash, "-", "purge"], deadline, opts)
      _ = File.rmdir(trash)
      :ok
    end
  end

  # The build never eats the swap's share of the deadline: cut early, it leaves the tree as it was;
  # a swap cut late would leave it half made.
  defp build(home, copy, repo_url, spec, deadline, root, opts) do
    build_deadline = deadline - @swap_reserve_ms

    result =
      with_hook_file(Map.get(spec, :hook), root, fn hook_path ->
        run(build_args(home, copy, repo_url, spec, hook_path), build_deadline, opts)
      end)

    case result do
      {:ok, out} -> take_build(home, out)
      {:error, {:exited, rc, out}} -> {:error, {:build_failed, {rc, out}}}
      {:error, {:timeout, ms}} -> {:error, {:build_failed, {:timeout, ms}}}
      {:error, reason} -> {:error, {:unavailable, reason}}
    end
  end

  defp swap_time_left(deadline) do
    if deadline - System.monotonic_time(:millisecond) >= @swap_reserve_ms,
      do: :ok,
      else: {:error, {:build_failed, :no_time_for_swap}}
  end

  # The lot is the one optional argument: a workspace without one is built as it always was.
  defp build_args(home, copy, repo_url, spec, hook_path) do
    [home, copy, "build", repo_url, spec.base] ++
      Enum.map([Map.get(spec, :base_sha), Map.get(spec, :pr_base)], &(&1 || "-")) ++
      [spec.feature, hook_path || "-"] ++
      List.wrap(Map.get(spec, :lot_sha))
  end

  # From here on, any failure may leave the tree half made.
  defp swap(home, deadline, opts) do
    case run([home, "-", "swap"], deadline, opts) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:workspace_lost, reason}}
    end
  end

  # What the engine keeps, in its own directory: never written through the tree.
  defp keep(home, %{head: head, claude_md: doc}) do
    dir = engine_dir(home)

    with :ok <- write_kept(dir, "original-CLAUDE.md", doc),
         :ok <- write_kept(dir, "base", head) do
      :ok
    else
      {:error, reason} -> {:error, {:unavailable, reason}}
    end
  end

  defp write_kept(dir, name, nil), do: rm_ok(File.rm(Path.join(dir, name)))
  defp write_kept(dir, name, content), do: File.write(Path.join(dir, name), content)

  defp rm_ok(:ok), do: :ok
  defp rm_ok({:error, :enoent}), do: :ok
  defp rm_ok(err), do: err

  # The build's results: the head on stdout (only this script's stdout can start a line with
  # "lcars-": the sandbox's stderr is prefixed), the original CLAUDE.md and the removed material in
  # files of the home, which the pod never reaches during a build. Taken, then removed, before
  # the swap.
  defp take_build(home, out) do
    doc_file = Path.join(home, "built.claude-md")
    victims_file = Path.join(home, "built.victims")

    with [_, head] <- Regex.run(~r/^lcars-head=([0-9a-f]{40})$/m, out),
         {:ok, claude_md} <- read_built(doc_file, :whole),
         {:ok, victims} <- read_built(victims_file, :prefix) do
      _ = File.rm(doc_file)
      _ = File.rm(victims_file)

      removed =
        for v <- String.split(victims || "", <<0>>, trim: true), do: String.trim_leading(v, "./")

      {:ok, %{head: head, removed: removed, claude_md: claude_md}}
    else
      _ -> {:error, {:build_failed, {:unreadable_output, tail(out)}}}
    end
  end

  # A regular file, or absent (nil). Anything else is not what the build writes. Bounded: a
  # document past @max_built_bytes is not composed into a prompt (absent, and said); the list of
  # removed material is only logged, so its beginning is enough.
  defp read_built(path, how) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_built_bytes ->
        File.read(path)

      {:ok, %File.Stat{type: :regular, size: size}} when how == :whole ->
        Logger.warning(
          "Workspace: original CLAUDE.md of #{size} bytes is over #{@max_built_bytes}: " <>
            "not kept, the pod gets no repository sections"
        )

        {:ok, nil}

      {:ok, %File.Stat{type: :regular}} ->
        read_prefix(path, @max_built_bytes)

      {:error, :enoent} ->
        {:ok, nil}

      _ ->
        {:error, :not_a_file}
    end
  end

  defp read_prefix(path, bytes) do
    with {:ok, io} <- File.open(path, [:read, :binary]) do
      try do
        case IO.binread(io, bytes) do
          data when is_binary(data) -> {:ok, data}
          _ -> {:ok, ""}
        end
      after
        File.close(io)
      end
    end
  end

  @doc """
  Moves `refs/lcars/base` of the (live) workspace in `home` to the forge's `pr_base`. Refusals:
  `{:forge, reason}`, `{:base_missing, pr_base}`, `{:workspace_unusable, output_tail}` when the
  tree has no usable `.git` any more (its pod broke it: retrying cannot help),
  `{:refresh_failed, reason}`, `{:unavailable, reason}`. Same options as `provision/4`.

  Only what the pod lacks travels: the pack excludes the history of the last base the engine
  delivered. A pod that deleted that history from its own repository (branches removed, gc)
  finds the new base's ancestors missing: it hurts only its own repository, and the next
  provision rebuilds it whole.
  """
  @spec refresh_base(Path.t(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def refresh_base(home, repo_url, pr_base, opts \\ []) do
    deadline = deadline(opts)
    root = Fetch.scratch_root(opts)
    pack_dir = Path.join([root, ".packs", random_name()])
    need = %{branches: [pr_base], commits: []}

    try do
      with {:ok, _} <- private_dirs([engine_dir(home)]),
           {:ok, sha} <-
             with_forge_copy(repo_url, need, deadline, root, fn copy ->
               pack_base(home, copy, pr_base, pack_dir, deadline)
             end),
           :ok <- run_refresh(home, pack_dir, sha, deadline, opts) do
        write_kept(engine_dir(home), "base", sha)
        |> case do
          :ok -> :ok
          {:error, reason} -> {:error, {:unavailable, reason}}
        end
      end
    after
      File.rm_rf(pack_dir)
    end
  end

  @doc """
  Brings a live pod's workspace in `home` in step with the forge for a resumption of its pull
  request: `spec.base` is the PR's branch, `spec.base_sha` its head on the forge (what the judges
  saw), `spec.pr_base` the PR's target. One copy of the forge serves the whole gesture; the pod's
  `HEAD` is fetched into it through the sandboxed upload-pack (`Fleet.PodRepo.Fetch.fetch/4`)
  and compared with the forge's head there, never in the pod's repository:

  - the same commit, or one that descends from it (the pod's own work on top): the workspace stays
    as it is and only `refs/lcars/base` moves, as `refresh_base/4` does — `{:ok, :refreshed}`;
  - an ancestor of it (the forge moved past what the pod pushed: a system merge of the base) or a
    history that is not on it (the pod holds commits the forge's head does not descend from): the
    workspace is made anew at the forge's head, as `provision/4` does —
    `{:ok, {:reseeded, :behind | :diverged, pod_head}}`. Nothing the forge has is lost and nothing
    is pushed: a diverged pod's own commits leave its workspace (`pod_head` names them), and the
    resumption starts from the forge's head, which its next push extends.

  A pod `HEAD` the engine cannot fetch (a broken `.git`, an object refused) is not compared: the
  base refresh runs, and names an unusable tree as `refresh_base/4` does. Refusals are those of
  `refresh_base/4` and `provision/4`, and `{:head_missing, sha}` when the forge's copy lacks
  `spec.base_sha`. Same options as `provision/4`, and `:wrapper` for the pod's fetch.
  """
  @spec resume(Path.t(), String.t(), spec(), keyword()) ::
          {:ok, :refreshed}
          | {:ok, {:reseeded, :behind | :diverged, String.t()}}
          | {:error, term()}
  def resume(home, repo_url, %{base_sha: head, pr_base: pr_base} = spec, opts \\ [])
      when is_binary(head) and is_binary(pr_base) do
    deadline = deadline(opts)
    root = Fetch.scratch_root(opts)
    pack_dir = Path.join([root, ".packs", random_name()])

    try do
      with {:ok, _} <- private_dirs([home, engine_dir(home)]),
           {:ok, step} <-
             with_forge_copy(repo_url, need(spec), deadline, root, fn copy ->
               resume_in_copy(home, copy, repo_url, spec, pack_dir, {deadline, root}, opts)
             end) do
        finish_resume(home, pack_dir, step, deadline, opts)
      end
    after
      File.rm_rf(pack_dir)
    end
  end

  defp resume_in_copy(home, copy, repo_url, spec, pack_dir, {deadline, root}, opts) do
    with {:ok, relation} <- pod_relation(home, copy, spec.base_sha, deadline, opts) do
      gesture = %{home: home, copy: copy, repo_url: repo_url, spec: spec, root: root}
      prepare_resume(relation, gesture, pack_dir, deadline, opts)
    end
  end

  # In step: only the base travels. Otherwise the workspace is built anew at the forge's head.
  defp prepare_resume(:in_step, g, pack_dir, deadline, _opts) do
    with {:ok, sha} <- pack_base(g.home, g.copy, g.spec.pr_base, pack_dir, deadline),
         do: {:ok, {:refresh, sha}}
  end

  defp prepare_resume({rel, pod_head}, g, _pack_dir, deadline, opts) do
    with {:ok, built} <- build(g.home, g.copy, g.repo_url, g.spec, deadline, g.root, opts),
         do: {:ok, {:reseed, rel, pod_head, built}}
  end

  defp finish_resume(home, pack_dir, {:refresh, sha}, deadline, opts) do
    with :ok <- run_refresh(home, pack_dir, sha, deadline, opts) do
      case write_kept(engine_dir(home), "base", sha) do
        :ok -> {:ok, :refreshed}
        {:error, reason} -> {:error, {:unavailable, reason}}
      end
    end
  end

  defp finish_resume(home, _pack_dir, {:reseed, rel, pod_head, built}, deadline, opts) do
    with :ok <- install(home, built, deadline, opts), do: {:ok, {:reseeded, rel, pod_head}}
  end

  # Where the pod's HEAD stands against the forge's head, both read in the gesture's copy. A HEAD
  # the engine cannot fetch is not compared (the refresh names a broken tree itself).
  defp pod_relation(home, copy, head, deadline, opts) do
    fetch_opts =
      opts |> Keyword.take([:wrapper]) |> Keyword.put(:timeout_ms, remaining(deadline))

    with :ok <- forge_has(copy, head, deadline) do
      case Fetch.fetch(copy, Path.join(home, "tree"), "HEAD", fetch_opts) do
        {:ok, pod_head} ->
          relation(copy, pod_head, head, deadline)

        {:error, reason} ->
          Logger.warning(
            "Workspace: the pod's HEAD in #{home} could not be fetched (#{inspect(reason)}) — " <>
              "not compared with the forge's head, base refresh only"
          )

          {:ok, :in_step}
      end
    end
  end

  defp forge_has(copy, sha, deadline) do
    case copy_git(copy, ["cat-file", "-e", sha <> "^{commit}"], deadline) do
      {:ok, {_, 0}} -> :ok
      _ -> {:error, {:head_missing, sha}}
    end
  end

  defp relation(_copy, head, head, _deadline), do: {:ok, :in_step}

  defp relation(copy, pod_head, head, deadline) do
    with {:ok, pod_on_forge?} <- ancestor?(copy, head, pod_head, deadline),
         {:ok, forge_past_pod?} <- ancestor?(copy, pod_head, head, deadline) do
      cond do
        pod_on_forge? -> {:ok, :in_step}
        forge_past_pod? -> {:ok, {:behind, pod_head}}
        true -> {:ok, {:diverged, pod_head}}
      end
    end
  end

  # Whether `a` is an ancestor of `b` (or `b` itself), in the gesture's copy.
  defp ancestor?(copy, a, b, deadline) do
    case copy_git(copy, ["merge-base", "--is-ancestor", a, b], deadline) do
      {:ok, {_, 0}} -> {:ok, true}
      {:ok, {_, 1}} -> {:ok, false}
      {:ok, {out, rc}} -> {:error, {:refresh_failed, {:merge_base, rc, tail(out)}}}
      {:error, {:timeout, ms}} -> {:error, {:refresh_failed, {:timeout, ms}}}
      {:error, reason} -> {:error, {:unavailable, reason}}
    end
  end

  # The forge's branch, and what the pod lacks of it, packed from the gesture's copy of the forge.
  defp pack_base(home, copy, pr_base, pack_dir, deadline) do
    with {:ok, sha} <- forge_commit(copy, pr_base, deadline),
         :ok <- pack_missing(copy, sha, delivered_base(home, copy, deadline), pack_dir, deadline) do
      {:ok, sha}
    end
  end

  defp run_refresh(home, pack_dir, sha, deadline, opts) do
    case run([Path.join(home, "tree"), pack_dir, "refresh-base", sha], deadline, opts) do
      {:ok, _} -> :ok
      {:error, {:exited, @unusable_rc, out}} -> {:error, {:workspace_unusable, out}}
      {:error, {:exited, rc, out}} -> {:error, {:refresh_failed, {rc, out}}}
      {:error, {:timeout, ms}} -> {:error, {:refresh_failed, {:timeout, ms}}}
      {:error, reason} -> {:error, {:unavailable, reason}}
    end
  end

  # The last base the engine delivered to this workspace, if the forge still has it: what the pod
  # already holds, excluded from the pack.
  defp delivered_base(home, copy, deadline) do
    with {:ok, sha} <- File.read(Path.join(engine_dir(home), "base")),
         sha = String.trim(sha),
         true <- sha =~ ~r/\A[0-9a-f]{40}\z/,
         {:ok, {_, 0}} <- copy_git(copy, ["cat-file", "-e", sha <> "^{commit}"], deadline) do
      sha
    else
      _ -> nil
    end
  end

  @doc "The root `CLAUDE.md` the last provision of `home` checked out, or `:absent`."
  @spec original_claude_md(Path.t()) :: {:ok, String.t()} | :absent
  def original_claude_md(home) do
    case File.read(Path.join(engine_dir(home), "original-CLAUDE.md")) do
      {:ok, content} -> {:ok, content}
      {:error, _} -> :absent
    end
  end

  @doc """
  The engine's own directory for the workspace in `home`: beside the workspaces, never mounted
  writable in a sandbox. Pod directories are named `pod_<id>`, so it is no pod's workspace.
  """
  @spec engine_dir(Path.t()) :: Path.t()
  def engine_dir(home), do: Path.join([Path.dirname(home), ".engine", Path.basename(home)])

  @doc """
  Empties `dir` whatever its modes (a pod can leave 0500 directories behind), in the sandbox.
  """
  @spec purge(Path.t()) :: :ok | {:error, term()}
  def purge(dir) do
    case run([dir, "-", "purge"], deadline([]), []) do
      {:ok, _} -> :ok
      err -> err
    end
  end

  @doc """
  Removes from `dir`, a workspace that left its pod (its morgue), what its repository declares
  ignored — its `.gitignore` files and `.git/info/exclude` —, in the sandbox, as `purge/1` runs:
  its tracked files (modified or not), its untracked files that are not ignored and its `.git`
  stay. Git never opens the pod's repository: it reads a copy of its index (what is tracked) from
  a repository of the sandbox's own (`bin/workspace_provision.sh`, mode `prune-ignored`).

  Returns `{:ok, %{entries: n, kib: k}}`, the ignored entries removed and their disk usage.
  `{:error, {:no_repository, output_tail}}` when `dir` has no readable `.git` (nothing removed);
  `{:error, {:timeout, ms}}` when the deadline cut it (what is not ignored is untouched; ignored
  entries may be partly removed); `{:error, {:prune_failed, rc, output_tail}}`,
  `{:error, {:unavailable, reason}}`. Options: `:timeout_ms` (default #{@default_timeout_ms}),
  `:script_path`.
  """
  @spec prune_ignored(Path.t(), keyword()) ::
          {:ok, %{entries: non_neg_integer(), kib: non_neg_integer()}} | {:error, term()}
  def prune_ignored(dir, opts \\ []) when is_binary(dir) do
    case run([dir, "-", "prune-ignored"], deadline(opts), opts) do
      {:ok, out} -> pruned(out)
      {:error, {:exited, @unusable_rc, out}} -> {:error, {:no_repository, out}}
      {:error, {:exited, rc, out}} -> {:error, {:prune_failed, rc, out}}
      {:error, {:timeout, ms}} -> {:error, {:timeout, ms}}
      {:error, reason} -> {:error, {:unavailable, reason}}
    end
  end

  defp pruned(out) do
    case Regex.run(~r/^lcars-pruned=(\d+) (\d+)$/m, out) do
      [_, entries, kib] ->
        {:ok, %{entries: String.to_integer(entries), kib: String.to_integer(kib)}}

      nil ->
        {:error, {:prune_failed, 0, tail(out)}}
    end
  end

  # What a build reads from the gesture's copy (`bin/workspace_provision.sh`): the base branch and
  # the PR's base by name, the pinned base and the lot by their id. Nothing else of the forge.
  defp need(spec) do
    %{
      branches: Enum.reject([spec.base, Map.get(spec, :pr_base)], &is_nil/1),
      commits: Enum.reject([Map.get(spec, :base_sha), Map.get(spec, :lot_sha)], &is_nil/1)
    }
  end

  # The gesture's copy of the forge: a quarantine of the engine, filled from the forge, removed
  # when `fun` returns. `{:forge, reason}` when the forge cannot be copied.
  defp with_forge_copy(repo_url, need, deadline, root, fun) do
    result =
      Fetch.with_quarantine(root, fn copy ->
        case copy_forge(copy, repo_url, need, deadline) do
          :ok -> fun.(copy)
          {:error, reason} -> {:error, {:forge, reason}}
        end
      end)

    case result do
      {:error, {:quarantine_unavailable, reason}} -> {:error, {:unavailable, reason}}
      other -> other
    end
  end

  # ⚠ THE COPY HOLDS WHAT THE GESTURE READS, NOT THE FORGE. Every branch of the forge came with
  # every gesture: a workshop branch of 1.5 GB beside a code face of 42 MB was paid at every
  # launch of a code pod, until the copy timed out under load (zurp-embedded-site#76,
  # 2026-12-06). So: the branches the gesture names (those the forge has: a missing one fails
  # where it always did, in the build or as `:base_missing`), the tags that point into their
  # history (what the build hands on), then the pinned commits those branches do not reach, by
  # their id. A forge whose branches could not be listed, or that will not serve a commit by its
  # id (an old protocol serves only what its branches name), gets the whole copy, as before: never
  # less than the gesture reads. Any other refusal (a deadline spent, an unsafe URL) is the
  # gesture's: copying more would not cure it.
  defp copy_forge(copy, repo_url, need, deadline) do
    case present_branches(copy, repo_url, need.branches, deadline) do
      {:ok, branches} ->
        with :ok <- fetch_scope(copy, repo_url, :branches, branches, deadline),
             do: pin_commits(copy, repo_url, need.commits, deadline)

      {:error, {:forge_ls_remote_failed, rc, _}} ->
        whole_copy(copy, repo_url, deadline, {:branches_unlisted, rc})

      {:error, _} = refusal ->
        refusal
    end
  end

  defp present_branches(copy, repo_url, branches, deadline) do
    branches
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, []}, fn branch, {:ok, acc} ->
      case Fetch.forge_branch_head(copy, repo_url, branch, timeout_ms: remaining(deadline)) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, _sha} -> {:cont, {:ok, acc ++ [branch]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  # The pinned commits the copy lacks once its branches are in, by their id. A name that is no
  # object id is left to the build, which refuses it as it always did.
  defp pin_commits(copy, repo_url, commits, deadline) do
    missing =
      commits
      |> Enum.uniq()
      |> Enum.filter(&(&1 =~ ~r/\A[0-9a-f]{40}([0-9a-f]{24})?\z/))
      |> Enum.reject(&match?({:ok, {_, 0}}, copy_git(copy, ["cat-file", "-e", &1], deadline)))

    case fetch_scope(copy, repo_url, :commits, missing, deadline) do
      {:error, {:forge_fetch_failed, rc, _}} ->
        whole_copy(copy, repo_url, deadline, {:commits_refused, rc})

      other ->
        other
    end
  end

  defp fetch_scope(_copy, _repo_url, _scope, [], _deadline), do: :ok

  defp fetch_scope(copy, repo_url, scope, names, deadline),
    do: Fetch.fetch_forge(copy, repo_url, [{scope, names}, timeout_ms: remaining(deadline)])

  defp whole_copy(copy, repo_url, deadline, why) do
    Logger.warning("Workspace: the forge copy falls back to every branch (#{inspect(why)})")

    Fetch.fetch_forge(copy, repo_url, timeout_ms: remaining(deadline))
  end

  defp forge_commit(copy, branch, deadline) do
    case copy_git(
           copy,
           ["rev-parse", "--verify", "-q", "refs/forge/#{branch}^{commit}"],
           deadline
         ) do
      {:ok, {sha, 0}} -> {:ok, String.trim(sha)}
      _ -> {:error, {:base_missing, branch}}
    end
  end

  # What the pod lacks of the branch, packed from the gesture's copy of the forge for the sandbox
  # to copy in.
  defp pack_missing(copy, sha, delivered, pack_dir, deadline) do
    revs = if delivered, do: "#{sha}\n^#{delivered}\n", else: "#{sha}\n"

    script =
      ~s(r="$1" d="$2"; shift 2; printf '%s' "$r" | git "$@" pack-objects --revs -q "$d/pack" >/dev/null)

    argv = ["-c", script, "pack", revs, pack_dir] ++ Shell.git_safe_config_args() ++ ["-C", copy]

    with {:ok, _} <- private_dirs([Path.dirname(pack_dir)]),
         :ok <- sweep_stale(Path.dirname(pack_dir)),
         :ok <- File.mkdir(pack_dir),
         {:ok, {_, 0}} <-
           Shell.run("sh", argv, env: Fetch.engine_env(), timeout_ms: remaining(deadline)) do
      :ok
    else
      {:ok, {out, rc}} -> {:error, {:refresh_failed, {:pack, rc, tail(out)}}}
      {:error, {:timeout, ms}} -> {:error, {:refresh_failed, {:timeout, ms}}}
      {:error, reason} -> {:error, {:unavailable, reason}}
    end
  end

  defp copy_git(copy, args, deadline) do
    Shell.run("git", Shell.git_safe_config_args() ++ ["-C", copy | args],
      env: Fetch.engine_env(),
      timeout_ms: remaining(deadline)
    )
  end

  # The hook body goes through a private file of the engine, mounted read-only in the sandbox.
  defp with_hook_file(nil, _root, fun), do: fun.(nil)

  defp with_hook_file(body, root, fun) when is_binary(body) do
    dir = Path.join(root, ".hooks")
    path = Path.join(dir, random_name())

    with {:ok, _} <- private_dirs([dir]),
         :ok <- sweep_stale(dir),
         :ok <- File.write(path, body, [:exclusive]) do
      try do
        fun.(path)
      after
        File.rm(path)
      end
    end
  end

  # What a killed node left behind: every gesture removes its own.
  defp sweep_stale(dir) do
    cutoff = System.os_time(:second) - @stale_s

    dir
    |> File.ls!()
    |> Enum.map(&Path.join(dir, &1))
    |> Enum.filter(
      &match?({:ok, %File.Stat{mtime: m}} when m < cutoff, File.lstat(&1, time: :posix))
    )
    |> Enum.each(&File.rm_rf/1)
  end

  defp run(args, deadline, opts) do
    script = Keyword.get_lazy(opts, :script_path, &script_path/0)

    # Named before anything runs, rather than read from an exit code.
    if executable?(script) do
      case Shell.run(script, args, timeout_ms: remaining(deadline)) do
        {:ok, {out, 0}} -> {:ok, out}
        {:ok, {out, rc}} -> {:error, {:exited, rc, tail(out)}}
        {:error, _} = err -> err
      end
    else
      {:error, {:script_unavailable, script}}
    end
  end

  defp executable?(path) do
    match?(
      {:ok, %File.Stat{type: :regular, mode: mode}} when Bitwise.band(mode, 0o111) != 0,
      File.stat(path)
    )
  end

  defp deadline(opts) do
    System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout_ms, @default_timeout_ms)
  end

  # At least one millisecond: an exhausted budget still yields a typed timeout, never a bad option.
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 1)

  defp private_dirs(dirs) do
    Enum.reduce_while(dirs, {:ok, dirs}, fn dir, acc ->
      with :ok <- File.mkdir_p(dir), :ok <- File.chmod(dir, 0o700) do
        {:cont, acc}
      else
        {:error, reason} -> {:halt, {:error, {:unavailable, {dir, reason}}}}
      end
    end)
  end

  defp random_name, do: Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)

  defp tail(out) do
    length = String.length(out)
    if length > 500, do: String.slice(out, length - 500, 500), else: out
  end

  defp script_path do
    Application.get_env(
      :lcars_fleet,
      :pod_repo_provision_path,
      "/usr/local/bin/workspace_provision.sh"
    )
  end
end
