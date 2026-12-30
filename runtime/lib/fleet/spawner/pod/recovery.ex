defmodule Fleet.Spawner.Pod.Recovery do
  @moduledoc """
  Pure recovery decisions for a deliberately respawned pod.

  Succeeded, released and killed snapshots release without relaunch. A failure before the agent's
  CLI was started (`before_cli?/1`) redecides: the attempt never ran, so the session is not in
  cause and the pod takes again the launch decision of the failed attempt. Other phases recreate;
  these decisions do not select a session to resume.
  """

  # The refusals a pod meets before its CLI is started: the allocation and projection of its home,
  # and the launch environment (`Pod.LaunchEnv`: its construction, the Git identity, the login).
  # A failure of the launch backend itself is not one of them: the launcher may have started the
  # CLI before failing.
  @before_cli_failures [
    :allocate_failed,
    :project_failed,
    :launch_env_unresolved,
    :git_identity_unresolved,
    :credentials_invalid
  ]

  @doc """
  Maps terminal phases to `:release` and every other phase to `:recreate`.
  """
  @spec recovery_action(atom()) :: :release | :recreate
  def recovery_action(phase) do
    if phase in [:succeeded, :released, :killed], do: :release, else: :recreate
  end

  @doc """
  Like `recovery_action/1`, for a snapshot that says whether its failure came before the CLI:
  a `:failed` snapshot whose failure came before it gives `:redecide`, the rest is unchanged.
  """
  @spec recovery_action(atom(), boolean()) :: :release | :recreate | :redecide
  def recovery_action(:failed, true), do: :redecide
  def recovery_action(phase, _failed_before_cli?), do: recovery_action(phase)

  @doc """
  Whether a pod's failure reason is a refusal met before its CLI was started.
  """
  @spec before_cli?(term()) :: boolean()
  def before_cli?({tag, _detail}) when tag in @before_cli_failures, do: true
  def before_cli?(_reason), do: false

  @doc """
  Whether a decoded snapshot records a failure met before the CLI (`StateFs.write_state_fs/1`).
  """
  @spec failed_before_cli?(map()) :: boolean()
  def failed_before_cli?(%{"phase" => "failed", "failed_before_cli" => true}), do: true
  def failed_before_cli?(_snap), do: false

  @doc """
  Projects the phase-based decision into fresh pod state. The caller validates the snapshot's
  shape, including `session_id`; the persisted identity does not participate in this decision.
  """
  @spec apply_recovery(map(), :recreate | :release, atom()) :: map()
  def apply_recovery(base, :recreate, _phase), do: Map.put(base, :recovery, :recreate)

  def apply_recovery(base, :release, phase) do
    base |> Map.put(:phase, phase) |> Map.put(:recovery, :release)
  end

  @doc """
  Returns the only valid startup continuation: fresh allocation or terminal release.
  """
  @spec first_continue_for(map()) :: :allocate | :release
  def first_continue_for(%{recovery: :recreate}), do: :allocate
  def first_continue_for(%{recovery: :release}), do: :release
  def first_continue_for(_fresh_or_corrupt), do: :allocate

  @doc """
  Maps a startup continuation to its gen_statem phase.
  """
  @spec continue_to_phase(:allocate | :release) :: :allocating | :releasing
  def continue_to_phase(:allocate), do: :allocating
  def continue_to_phase(:release), do: :releasing

  @doc """
  Decodes a snapshot phase to an existing atom, or returns `nil`.
  """
  @spec phase_from_string(term()) :: atom() | nil
  def phase_from_string(s) when is_binary(s) do
    String.to_existing_atom(s)
  rescue
    ArgumentError -> nil
  end

  def phase_from_string(_), do: nil
end
