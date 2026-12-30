defmodule Fleet.ProjectBootstrap.Phase do
  @moduledoc """
  Workspace provisioning called by Fleet.Spawner.Pod, with filesystem and Git effects.
  Clone handles spawn and resident re-brief; prompt projection and launcher mounts
  belong to their respective stages. Profiles must use CapProfile's normalized string keys.
  """

  defmodule Clone do
    @moduledoc """
    Makes a pod's workspace for a ticket: the project base on its branch, `refs/lcars/base` for
    comparison, a lot beside the code at `refs/lcars/lot` (project `"lot_sha"`, when the ticket
    carries one off the workshop face), the feature branch checked out, the repository's harness
    material removed, the role trailer hook installed.

    Git never runs in the workspace for these gestures (`Fleet.PodRepo.Workspace`): the repository
    is built beside it from the gesture's own copy of the forge, in a sandbox, then swapped in by
    renames. The first clone and the reset between two tickets of a resident pod are the SAME
    gesture: nothing the previous ticket left in the tree survives the swap, and nothing of it runs
    anywhere. A process of the pod still running at the reset may write again afterwards: the
    reset is cold, the dispatcher holds the pod idle. The daemon itself only
    creates, salvages and removes directories.
    """
    require Logger

    alias Fleet.PodRepo.Workspace

    @doc """
    Returns {:ok, workspace, feature_branch}, or {:ok, pod_dir, nil} when repo_path is nil (the
    pod's cwd is then its own directory; nothing is created). Makes base_branch (pinned at
    base_sha when given) with full history in the workspace beside the pod directory
    (`Fleet.Layout.pod_workspace_path/1`), then cuts feature/<slug> (default slug work).

    Rejects non-absolute pod_dir before filesystem effects; confinement under the pod root
    is the caller's responsibility. A residual clone workspace moves to its morgue
    (`Fleet.Layout.pod_workspace_morgue_path/1`), replacing its previous generation, and so does a
    workspace left inside the pod directory by an earlier layout. The morgue keeps the work only:
    what the workspace's repository ignores is removed from it
    (`Fleet.PodRepo.Workspace.prune_ignored/2`), under a deadline of its own of git_timeout_ms; a
    workspace without a readable git repository, or a sort that fails, leaves it whole. Rename
    failure falls back to deletion and logs work loss.

    Refusals are {:clone_failed, reason}. Missing base_branch raises, and malformed profiles may
    also raise. git_timeout_ms bounds the whole gesture (copy of the forge, build, swap).
    """
    @spec clone_or_skip(Path.t(), Fleet.CapProfile.t(), keyword()) ::
            {:ok, Path.t(), String.t() | nil} | {:error, term()}
    def clone_or_skip(pod_dir, %Fleet.CapProfile{} = cap_profile, opts) do
      if confined_pod_dir?(pod_dir),
        do: do_clone_or_skip(pod_dir, cap_profile, opts),
        else: {:error, {:unsafe_pod_dir, pod_dir}}
    end

    defp do_clone_or_skip(pod_dir, %Fleet.CapProfile{spec: spec} = cap_profile, opts) do
      project = spec["project"] || %{}

      case project["repo_path"] do
        nil ->
          # Without a repository the cwd is the pod directory itself (LaunchSpec): no workspace.
          {:ok, pod_dir, nil}

        repo_url ->
          clone_into_workspace(pod_dir, cap_profile, project, repo_url, opts)
      end
    end

    defp clone_into_workspace(pod_dir, cap_profile, project, repo_url, opts) do
      # Layout keeps this producer and Pod's recomputed workspace path aligned without a cycle.
      ws = Fleet.Layout.pod_workspace_path(pod_dir)

      # Deterministic redispatch reuses the directory. Move the predecessor aside so the
      # workspace starts empty; the caller must ensure exclusive ownership of this pod
      # directory. A workspace an earlier layout left INSIDE the pod directory goes the same way.
      morgue_residual_workspace(ws, pod_dir, opts)

      # Dispatch chooses the code/workshop base. Defaulting here would hide a missing decision.
      base =
        project["base_branch"] ||
          raise(ArgumentError,
            message:
              "Phase.Clone: project map for #{inspect(project["repo"])} carries no " <>
                "\"base_branch\" — the face is decided at dispatch and threaded, never " <>
                "re-defaulted here (single-default-site doctrine, face-projet)."
          )

      with {:ok, spec} <- spec(project, base, project["base_sha"], cap_profile, opts),
           :ok <- ensure_workspace_parent(ws),
           {:ok, _} <- provision(ws, repo_url, spec, opts) do
        {:ok, ws, spec.feature}
      else
        {:error, {:before_workspace, reason}} -> {:error, {:clone_failed, reason}}
        {:error, {:workspace_lost, reason}} -> {:error, {:clone_failed, reason}}
        {:error, reason} -> {:error, {:clone_failed, reason}}
      end
    end

    @doc """
    Makes a resident pod's workspace anew for its next ticket, in place: the directory stays (the
    live pod keeps its mount), its content is emptied and made again from the forge at base_sha,
    so nothing of the previous ticket survives. Requires a nonempty base_sha and a base_branch.

    Returns {:ok, ws, feature}; {:reset_failed, reason} when nothing touched the workspace yet
    (missing or invalid input, forge unavailable): it still holds the previous ticket; or
    {:workspace_lost, reason} when the gesture itself failed: the workspace may be emptied, the
    pod cannot work in it any more. Unlike clone_or_skip, this entry point does not check
    absolute pod_dir; callers must provide safe paths.
    """
    @spec reset_in_place(Path.t(), Fleet.CapProfile.t(), keyword()) ::
            {:ok, Path.t(), String.t()} | {:error, term()}
    def reset_in_place(pod_dir, %Fleet.CapProfile{spec: spec} = cap_profile, opts \\ []) do
      project = spec["project"] || %{}
      ws = Fleet.Layout.pod_workspace_path(pod_dir)

      with {:ok, sha} <- required(project["base_sha"], :no_base_sha),
           {:ok, base} <- required(project["base_branch"], :no_base_branch),
           {:ok, repo_url} <- required(project["repo_path"], :no_repo_path),
           {:ok, spec} <- spec(project, base, sha, cap_profile, opts),
           {:ok, _} <- provision(ws, repo_url, spec, opts) do
        {:ok, ws, spec.feature}
      else
        {:error, {:workspace_lost, _}} = lost -> lost
        {:error, {:before_workspace, reason}} -> {:error, {:reset_failed, reason}}
        # Missing base must not silently preserve the previous ticket's state.
        {:error, reason} -> {:error, {:reset_failed, reason}}
      end
    end

    @doc """
    Moves refs/lcars/base of a live workspace to the forge's pr_base_branch, without resetting or
    cleaning anything. Conflict rework needs a fresh comparison base even when the producer keeps
    its existing work and conversation; otherwise it can merge a stale ref and redeliver the same
    conflict. Requires a nonempty pr_base_branch and the project's repo_path.

    When the project also pins its branch on the forge — base_branch (the PR's branch, on a
    resumption) and base_sha (its head the dispatcher read there) —, the workspace follows that
    head first (`Fleet.PodRepo.Workspace.resume/4`): kept as it is when the pod's HEAD is that head
    or descends from it, made anew at that head otherwise (the forge moved past what the pod
    pushed, or the pod holds commits the head does not descend from), the resumption then pushing
    a fast-forward of it. That reseed returns {:ok, {:reseeded, :behind | :diverged, pod_head}};
    opts :cap_profile (its trailer hook) and :slug (feature/<slug>, default work) shape the
    workspace it makes, as for clone_or_skip. A build refused before the swap is
    {:reseed_failed, reason}, the tree as it was; a failed swap is {:workspace_lost, reason}.
    """
    @spec refresh_work_base(Path.t(), map(), keyword()) ::
            {:ok, :refreshed}
            | {:ok, {:reseeded, :behind | :diverged, String.t()}}
            | {:error, term()}
    def refresh_work_base(ws, project, opts \\ []) do
      with {:ok, base} <- required(project["pr_base_branch"], :no_pr_base_branch),
           true <- Fleet.GitRef.valid?(base) or {:error, {:invalid_pr_base_branch, base}},
           {:ok, repo_url} <- required(project["repo_path"], :no_repo_path) do
        case project_head(project) do
          nil ->
            Workspace.refresh_base(Path.dirname(ws), repo_url, base, workspace_opts(opts))
            |> refreshed()

          {branch, sha} ->
            resume(ws, repo_url, project, {branch, sha}, opts)
        end
      end
    end

    defp resume(ws, repo_url, project, {branch, sha}, opts) do
      with {:ok, spec} <- spec(project, branch, sha, Keyword.get(opts, :cap_profile), opts) do
        case Workspace.resume(Path.dirname(ws), repo_url, spec, workspace_opts(opts)) do
          {:ok, {:reseeded, _rel, _pod_head}} = reseeded -> reseeded
          {:error, {:build_failed, reason}} -> {:error, {:reseed_failed, reason}}
          {:error, {:workspace_lost, _}} = lost -> lost
          other -> refreshed(other)
        end
      end
    end

    # The PR's branch and its head on the forge, when the project pins both.
    defp project_head(%{"base_branch" => branch, "base_sha" => sha})
         when is_binary(branch) and branch != "" and is_binary(sha) and sha != "",
         do: {branch, sha}

    defp project_head(_project), do: nil

    defp refreshed(:ok), do: {:ok, :refreshed}
    defp refreshed({:ok, :refreshed}), do: {:ok, :refreshed}
    defp refreshed({:error, {:forge, reason}}), do: {:error, {:forge_unavailable, reason}}

    defp refreshed({:error, {:refresh_failed, reason}}),
      do: {:error, {:refresh_fetch_failed, reason}}

    defp refreshed({:error, _} = err), do: err

    @doc """
    The root CLAUDE.md the last provision of the workspace checked out, ignoring working-tree
    edits or projections: copied out of the repository while it was built, in the engine's own
    directory, so reading it runs no Git in the workspace. :absent when there was none; callers
    then omit repository sections.
    """
    @spec read_original_claude_md(Path.t()) :: {:ok, String.t()} | :absent
    def read_original_claude_md(ws), do: Workspace.original_claude_md(Path.dirname(ws))

    # What the sandboxed gesture needs, every ref validated before it reaches Git.
    defp spec(project, base, base_sha, cap_profile, opts) do
      # Use the dispatcher slug, not the pod identifier, in the agent-visible branch name.
      feature = "feature/#{Keyword.get(opts, :slug, "work")}"
      base_sha = blank_to_nil(base_sha)
      pr_base = blank_to_nil(project["pr_base_branch"])
      # A lot beside the code (`Fleet.Pilot.StepDispatcher`): its pinned commit, refs/lcars/lot.
      lot_sha = blank_to_nil(project["lot_sha"])

      with :ok <- check(Fleet.GitRef.valid?(base), {:invalid_base_branch, base}),
           :ok <- check(Fleet.GitRef.valid?(feature), {:invalid_feature_branch, feature}),
           :ok <- check(is_nil(base_sha) or full_sha?(base_sha), {:invalid_base_sha, base_sha}),
           :ok <-
             check(
               is_nil(pr_base) or Fleet.GitRef.valid?(pr_base),
               {:invalid_pr_base_branch, pr_base}
             ),
           :ok <- check(is_nil(lot_sha) or full_sha?(lot_sha), {:invalid_lot_sha, lot_sha}) do
        {:ok,
         %{
           base: base,
           base_sha: base_sha,
           pr_base: pr_base,
           lot_sha: lot_sha,
           feature: feature,
           hook: trailer_hook(cap_profile)
         }}
      end
    end

    defp check(true, _refusal), do: :ok
    defp check(false, refusal), do: {:error, refusal}

    # The base is pinned by the SHA the dispatcher read on the forge (SHA-1): 40 hex digits.
    defp full_sha?(sha), do: is_binary(sha) and Regex.match?(~r/\A[0-9a-f]{40}\z/, sha)

    defp blank_to_nil(""), do: nil
    defp blank_to_nil(value), do: value

    defp required(value, _missing) when is_binary(value) and value != "", do: {:ok, value}
    defp required(_value, missing), do: {:error, missing}

    # git_timeout_ms is the budget of the whole gesture (copy of the forge, build, swap).
    defp workspace_opts(opts) do
      case Keyword.get(opts, :git_timeout_ms) do
        nil -> []
        ms -> [timeout_ms: ms]
      end
    end

    defp provision(ws, repo_url, spec, opts) do
      case Workspace.provision(Path.dirname(ws), repo_url, spec, workspace_opts(opts)) do
        {:ok, %{removed: removed}} = ok ->
          log_removed(removed, ws)
          ok

        {:error, {:forge, {:timeout, ms}}} ->
          {:error, {:before_workspace, {:git_timeout, ms}}}

        {:error, {:forge, reason}} ->
          {:error, {:before_workspace, {:forge_unavailable, reason}}}

        {:error, {:build_failed, {:timeout, ms}}} ->
          {:error, {:before_workspace, {:git_timeout, ms}}}

        {:error, {:build_failed, reason}} ->
          {:error, {:before_workspace, reason}}

        {:error, {:unavailable, reason}} ->
          {:error, {:before_workspace, {:unavailable, reason}}}

        {:error, {:workspace_lost, {:timeout, ms}}} ->
          {:error, {:workspace_lost, {:git_timeout, ms}}}

        {:error, {:workspace_lost, _}} = lost ->
          lost
      end
    end

    @log_removed 20

    defp log_removed([], _ws), do: :ok

    defp log_removed(removed, ws) do
      {shown, rest} = Enum.split(removed, @log_removed)
      more = if rest == [], do: "", else: " (+#{length(rest)} more)"

      Logger.warning(
        "Phase.Clone: workspace instruction-tier material neutralized (BL-6-16) in #{ws}: " <>
          "#{inspect(shown)}#{more} — the target repo's .claude/, CLAUDE.local.md and nested " <>
          "CLAUDE.md never reach the agent's directive tier"
      )
    end

    # The role trailer's hook, the same a pod gets in the workshop face it writes
    # (`ForgeIdentity.trailer_hook/1`).
    defp trailer_hook(%Fleet.CapProfile{metadata: meta}) do
      case Map.get(meta || %{}, "name") do
        role when is_binary(role) and role != "" ->
          Fleet.Credentials.ForgeIdentity.trailer_hook(role)

        _ ->
          nil
      end
    end

    defp trailer_hook(nil), do: nil

    # The workspaces' directory and this workspace's home are the engine's: private, never a
    # directory a pod sees. The tree itself is made by the gesture.
    defp ensure_workspace_parent(ws) do
      home = Path.dirname(ws)
      workspaces = Path.dirname(home)

      with :ok <- File.mkdir_p(home),
           :ok <- File.chmod(workspaces, 0o700),
           :ok <- File.chmod(home, 0o700) do
        :ok
      else
        {:error, reason} -> {:error, {:workspace_parent, home, reason}}
      end
    end

    # One salvage generation, replaced on redispatch: the residual workspace, or else one an
    # earlier layout left inside the pod directory (`<pod_dir>/workspace`). A legacy entry that is
    # not a real directory (a symlink the pod planted) is removed, never followed. Rename failure
    # logs then attempts deletion; cleanup results are ignored, so this is not transactional.
    defp morgue_residual_workspace(ws, pod_dir, opts) do
      morgue = Fleet.Layout.pod_workspace_morgue_path(pod_dir)
      legacy = Path.join(pod_dir, "workspace")

      case {File.exists?(ws), File.lstat(legacy)} do
        {true, legacy_stat} ->
          :ok = morgue_into(ws, morgue, opts)
          :ok = drop_legacy(legacy, legacy_stat, "a newer workspace was salvaged instead")

        {false, {:ok, %File.Stat{type: :directory}}} ->
          :ok = morgue_into(legacy, morgue, opts)

        {false, legacy_stat} ->
          :ok = drop_legacy(legacy, legacy_stat, "not a real directory")
      end

      :ok
    end

    @spec morgue_into(Path.t(), Path.t(), keyword()) :: :ok
    defp morgue_into(dir, morgue, opts) do
      :ok = remove_dir(morgue)
      _ = File.mkdir_p(Path.dirname(morgue))
      _ = File.chmod(Path.dirname(morgue), 0o700)
      # Moving a directory rewrites its `..`: it needs write permission on the directory itself,
      # which the dead pod may have taken away. The engine made it (never a link): given back.
      _ =
        if match?({:ok, %File.Stat{type: :directory}}, File.lstat(dir)),
          do: File.chmod(dir, 0o700)

      case File.rename(dir, morgue) do
        :ok ->
          pruned = prune_morgue(morgue, opts)

          Logger.error(
            "Phase.Clone: residual workspace of a DEAD predecessor moved to #{morgue} — " <>
              "salvage any uncommitted work there; replaced at the next respawn" <> pruned
          )

        {:error, reason} ->
          Logger.error(
            "Phase.Clone: residual workspace #{dir} could NOT be morgued (#{inspect(reason)}) " <>
              "— falling back to rm_rf (clean slate over wedge; uncommitted work lost)"
          )

          remove_dir(dir)
      end
    end

    # The morgue keeps the work, not what the project declares ignored (build artefacts of
    # several GB): its own .gitignore decides, never a list of names here. In the sandbox, as
    # purge runs, on a deadline of its own — never taken from the clone's that follows: a sort cut
    # short leaves the work whole and the respawn goes on. What it did ends the morgue's log line.
    @spec prune_morgue(Path.t(), keyword()) :: String.t()
    defp prune_morgue(morgue, opts) do
      case Workspace.prune_ignored(morgue, workspace_opts(opts)) do
        {:ok, %{entries: 0}} ->
          "; nothing its repository ignores was there to remove"

        {:ok, %{entries: 1, kib: kib}} ->
          "; removed what its repository ignores: 1 entry, #{format_kib(kib)}"

        {:ok, %{entries: n, kib: kib}} ->
          "; removed what its repository ignores: #{n} entries, #{format_kib(kib)}"

        {:error, {:no_repository, _}} ->
          "; kept WHOLE: no readable git repository there, nothing sorted"

        {:error, {:timeout, ms}} ->
          "; the removal of what its repository ignores was ABANDONED after #{ms} ms: " <>
            "its work is whole, ignored entries may remain"

        {:error, reason} ->
          "; the removal of what its repository ignores FAILED (#{inspect(reason)}): " <>
            "its work is whole, ignored entries may remain"
      end
    end

    defp format_kib(kib) do
      cond do
        kib >= 1_048_576 -> "#{:erlang.float_to_binary(kib / 1_048_576, decimals: 1)} GiB"
        kib >= 1024 -> "#{:erlang.float_to_binary(kib / 1024, decimals: 1)} MiB"
        true -> "#{kib} KiB"
      end
    end

    # A pod-written tree is emptied in the sandbox FIRST (Workspace.purge): a host rm_rf lists what
    # it removes by path, and a writer still alive could swap a directory for a link in between;
    # the purge also removes directories the pod made unwritable. rm_rf then only finishes.
    @spec remove_dir(Path.t()) :: :ok
    defp remove_dir(dir) do
      _ =
        if match?({:ok, %File.Stat{type: :directory}}, File.lstat(dir)), do: Workspace.purge(dir)

      _ = File.rm_rf(dir)
      :ok
    end

    defp drop_legacy(_legacy, {:error, _absent}, _why), do: :ok

    defp drop_legacy(legacy, {:ok, _stat}, why) do
      Logger.warning("Phase.Clone: #{legacy} from an earlier layout removed (#{why})")
      remove_dir(legacy)
    end

    # Clone's local guard prevents CWD-relative mutation. Root confinement and symlink safety
    # remain upstream; this domain cannot depend back on Spawner to derive its pod root.
    defp confined_pod_dir?(pod_dir), do: is_binary(pod_dir) and Path.type(pod_dir) == :absolute

    # Commit identity is supplied by the launcher (human author/committer, role trailer), not
    # written into .git/config here. DeliverableGate checks submitted identity.
  end
end
