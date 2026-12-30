defmodule Fleet.Spawner.Pod.StateFs do
  @moduledoc """
  Persists pod recovery snapshots and removes terminal disk state.

  Snapshots are written atomically and failures are loud but non-fatal. Terminal cleanup removes the
  state and pod directories only when each expanded path is strictly below its configured root.
  """

  require Logger

  alias Fleet.Spawner.Pod.Paths
  alias Fleet.Spawner.Pod.Recovery

  @doc """
  Clears a succeeded, released or killed snapshot before deliberate respawn. Missing, unreadable and
  non-terminal snapshots are left untouched.

  Returns `{:error, reasons}` for incomplete erasure: a surviving tombstone would make
  `recover_or_init/1` immediately release the fresh pod despite an apparently successful spawn.
  """
  @spec clear_terminal_snapshot(String.t(), Fleet.CapProfile.t(), keyword()) ::
          :ok | {:error, [term()]}
  def clear_terminal_snapshot(pod_id, %Fleet.CapProfile{} = cap_profile, opts \\ [])
      when is_binary(pod_id) and is_list(opts) do
    state_fs_path = Paths.state_fs_path_for(pod_id, cap_profile, opts)

    with {:ok, json} <- File.read(state_fs_path),
         {:ok, %{"phase" => phase_str}} <- Jason.decode(json),
         phase when phase in [:succeeded, :released, :killed] <-
           Recovery.phase_from_string(phase_str) do
      case rm_terminal_artifacts(
             Path.dirname(state_fs_path),
             Paths.pod_dir_for(pod_id, opts),
             opts
           ) do
        :ok ->
          Logger.info(
            "pod #{pod_id} clear_terminal_snapshot: tombstone :#{phase} erased (FRESH re-spawn)"
          )

          :ok

        {:error, reasons} ->
          Logger.error(
            "pod #{pod_id} clear_terminal_snapshot: tombstone :#{phase} erase INCOMPLETE (see errors " <>
              "above) — a surviving state.json loops the pod on :release; spawn REFUSED"
          )

          {:error, reasons}
      end
    else
      _ -> :ok
    end
  end

  @doc """
  Removes the pod's workspace and its salvage copy, the pod directory, then — only when all of
  those are gone — the state directory, refusing any path outside their configured roots. Returns
  all removal failures after logging them. The caller must establish that the pod is terminal.
  """
  @spec rm_terminal_artifacts(String.t(), String.t(), keyword()) :: :ok | {:error, [term()]}
  def rm_terminal_artifacts(state_dir, pod_dir, opts \\ [])
      when is_binary(state_dir) and is_binary(pod_dir) and is_list(opts) do
    # Transcripts outlive the pod: removing its directory must not remove how it worked.
    :ok = Fleet.Spawner.Pod.TranscriptArchive.archive(pod_dir)

    # The workspace and its salvage copy live beside the pod directory, not in it: removed with it.
    # The state directory (the tombstone) goes LAST: while any of the others fails to go, the
    # tombstone stays and the warden retries at its next tick.
    root = Paths.pod_dir_root(opts)

    results = rm_workspace_disk(pod_dir, root) ++ [safe_rm_rf(pod_dir, root, :pod_dir)]

    results =
      if Enum.all?(results, &(&1 == :ok)),
        do: results ++ [safe_rm_rf(state_dir, Paths.state_fs_root_for(opts), :state_dir)],
        else: results

    errors_of(results)
  end

  @doc """
  Removes the disk of a pod's workspace only — the workspace home, the engine's directory for it
  and the salvage copy — under the same guards as `rm_terminal_artifacts/3`. The pod directory
  stays: without a state, a pod relaunched under the same id resumes the conversation it holds.
  No state directory is touched. The caller must establish that the pod has no state and no live
  process.
  """
  @spec rm_orphan_workspace(String.t(), keyword()) :: :ok | {:error, [term()]}
  def rm_orphan_workspace(pod_dir, opts \\ []) when is_binary(pod_dir) and is_list(opts),
    do: pod_dir |> rm_workspace_disk(Paths.pod_dir_root(opts)) |> errors_of()

  defp rm_workspace_disk(pod_dir, root) do
    home = Fleet.Layout.pod_workspace_home(pod_dir)

    [
      rm_workspace(home, root, :workspace),
      safe_rm_rf(Fleet.PodRepo.Workspace.engine_dir(home), root, :workspace_kept),
      rm_workspace(Fleet.Layout.pod_workspace_morgue_path(pod_dir), root, :workspace_morgue)
    ]
  end

  defp errors_of(results) do
    case Enum.reject(results, &(&1 == :ok)) do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  # A pod-written tree is emptied in the sandbox FIRST (Workspace.purge): a host rm_rf lists what
  # it removes by path, and a writer still alive could swap a directory for a link in between. It
  # also removes directories the pod made unwritable. rm_rf then only finishes.
  defp rm_workspace(dir, root, label) do
    _ =
      if under_root?(dir, root) and match?({:ok, %File.Stat{type: :directory}}, File.lstat(dir)),
        do: Fleet.PodRepo.Workspace.purge(dir)

    safe_rm_rf(dir, root, label)
  end

  defp under_root?(dir, root),
    do: String.starts_with?(Path.expand(dir), Path.expand(root) <> "/")

  defp safe_rm_rf(dir, root, label) do
    if under_root?(dir, root) do
      case File.rm_rf(dir) do
        {:ok, _} ->
          :ok

        {:error, reason, file} ->
          Logger.error(
            "StateFs: #{label} tombstone erase FAILED at #{inspect(file)} (#{inspect(reason)}) — a surviving " <>
              "state.json will loop the pod on :release (recover_or_init re-reads the tombstone)"
          )

          {:error, {label, reason}}
      end
    else
      Logger.error(
        "StateFs: rm_terminal_artifacts REFUSED #{label} #{inspect(dir)} — not under root " <>
          "#{inspect(root)} (path-escape guard, no rm_rf)"
      )

      {:error, {label, :path_escape}}
    end
  end

  @doc """
  Atomically writes the recovery snapshot. Failures are logged at error level and return `:ok`.
  """
  @spec write_state_fs(map()) :: :ok
  def write_state_fs(state) do
    payload = %{
      "v" => 1,
      "session_id" => state.session_id,
      "cap_profile_name" => Fleet.CapProfile.name(state.cap_profile),
      "started_at" => DateTime.to_iso8601(state.started_at),
      "phase" => Atom.to_string(state.phase),
      "conditions" => state.conditions |> MapSet.to_list() |> Enum.map(&Atom.to_string/1),
      "issue_id" => state.issue_id,
      # Distinguishes a pod-process crash from a Fleet restart.
      "boot_id" => Fleet.Spawner.BootEpoch.id(),
      # PoolSlot needs occupancy after a BEAM crash, while orphaned holders await the warden.
      # Persist the allocated slot directly rather than maintaining a second UUID-format decoder.
      "slot" => slot_payload(state),
      # The launch decision of this life: a failure before the CLI takes it again
      # (`Pod.recover_from_snapshot/3`).
      "resume" => Map.get(state, :resume) == true
    }

    payload =
      if state.phase == :failed and Map.get(state, :failed_before_cli) == true,
        do: Map.put(payload, "failed_before_cli", true),
        else: payload

    tmp = state.state_fs_path <> ".tmp"

    # Sync the snapshot bytes before atomic rename: recovery depends on its boot_id and slot.
    # The parent directory is not fsynced, so the rename is not guaranteed durable on power loss.
    result =
      with :ok <- File.mkdir_p(Path.dirname(state.state_fs_path)),
           :ok <- File.write(tmp, Jason.encode!(payload, pretty: true), [:sync]) do
        File.rename(tmp, state.state_fs_path)
      end

    case result do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "pod #{state.pod_id} write_state_fs FAILED — durable recovery point lost " <>
            "(non-fatal): #{inspect(reason)}"
        )

        :ok
    end
  end

  # `nil` for a pod outside the managed fan-out (recall, hand-built tests): it holds no slot, and
  # `null` says that positively where an absent key would read as "older format, unknown".
  defp slot_payload(state) do
    case {Map.get(state, :opts), cap_role(state)} do
      {opts, role} when is_list(opts) and is_binary(role) ->
        case {Keyword.get(opts, :pool), Keyword.get(opts, :repo_id)} do
          {pool, repo} when is_integer(pool) -> %{"role" => role, "repo" => repo, "pool" => pool}
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp cap_role(state) do
    case Map.get(state, :cap_profile) do
      nil -> nil
      cap -> Fleet.CapProfile.name(cap)
    end
  end
end
