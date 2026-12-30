defmodule Fleet.Spawner.Pod do
  @moduledoc """
  OTP state machine for provisioning, running and releasing a pod.

  The boot sequence is `:allocating → :cleaning → :projecting → :launching →
  :monitoring`. A completed task enters `:extracting`, then releases a one-shot
  pod or returns a long-lived pod to monitoring.

  Boot work uses internal `:proceed` events, which run before external mailbox
  messages. State-entry callbacks cannot emit `:next_event`, so chained boot work
  stays in `:proceed` handlers.
  Monitoring entry subscribes to the pod topic once and arms watchdogs.
  Its response deadline is a state timeout, cancelled when monitoring is left.
  `:publishing` is a condition that gates external reset/rebrief while the pod
  remains in monitoring.

  Recovery uses `state.json` and the fleet boot epoch. Same-epoch snapshots go
  through `Pod.Recovery`; absent snapshots and snapshots from an older epoch
  allow the live-transcript/seed decision in `maybe_slot_resume/1`.
  Explicit resume options take precedence in that decision. A same-epoch snapshot
  of a failure met before the CLI was started (a refusal of the launch environment,
  an empty login among them) takes again the launch decision of the failed attempt:
  its session did not run, so it did not cause the failure.
  """

  @behaviour :gen_statem

  require Logger

  alias Fleet.CapProfile
  alias Fleet.Event
  alias Fleet.EventRouter.Bus
  alias Fleet.Spawner.CostLedger
  alias Fleet.Spawner.Pod.Assets
  alias Fleet.Spawner.Pod.Backend
  alias Fleet.Spawner.Pod.Brief
  alias Fleet.Spawner.Pod.CompletedPayload
  alias Fleet.Spawner.Pod.Events
  alias Fleet.Spawner.Pod.Fs
  alias Fleet.Spawner.Pod.InputTaken
  alias Fleet.Spawner.Pod.Kick
  alias Fleet.Spawner.Pod.LaunchEnv
  alias Fleet.Spawner.Pod.LaunchSpec
  alias Fleet.Spawner.Pod.Liveness
  alias Fleet.Spawner.Pod.McpProvision
  alias Fleet.Spawner.Pod.OutputCompression
  alias Fleet.Spawner.Pod.Paths
  alias Fleet.Spawner.Pod.PromptPins
  alias Fleet.Spawner.Pod.Publishing
  alias Fleet.Spawner.Pod.Recovery
  alias Fleet.Spawner.Pod.Scaffold
  alias Fleet.Spawner.Pod.SessionMint
  alias Fleet.Spawner.Pod.StateFs
  alias Fleet.Spawner.Pod.TaskProbe
  alias Fleet.Spawner.Pod.ToolPins
  alias Fleet.Spawner.Pod.TurnFlag
  alias Fleet.Spawner.PodTmux
  alias Fleet.Spawner.SeedStore
  alias Fleet.Spawner.SessionId
  alias Fleet.SPBuilder

  # Budgets of a whole workspace gesture (a full copy of the forge, then each sandboxed pass on what
  # remains), under the callers' call timeouts in Fleet.Spawner.
  #
  # Reset: 50 s under a 60 s call. Measured on the fleet's own repository (28 MB of pack): about
  # 3 s.
  #
  # Base refresh (and the reseed of a workspace its PR's head moved past, from the same single copy
  # of the forge): 90 s, about twice the worst measured full download — a 788 MB repository took
  # 25 to 44 s on the fleet's machine under load (2026-10-25). Its call timeout is derived from it,
  # so the gesture's own typed refusal always comes back before the call gives up; the margin
  # covers the kill of a timed-out pass and the removal of the gesture's copy of the forge.
  @reset_phase_ms 50_000
  @refresh_phase_ms 90_000
  @refresh_call_ms @refresh_phase_ms + 15_000

  @type state_name ::
          :allocating
          | :cleaning
          | :projecting
          | :launching
          | :monitoring
          | :extracting
          | :releasing

  # Boot runs as chained `:proceed` events: a pod in one of these states answers no call until
  # it reaches `:monitoring`, where its agent is launched.
  @boot_states [:allocating, :cleaning, :projecting, :launching]

  @type condition ::
          :home_projected
          | :process_launched
          | :stream_alive
          | :output_extracted
          | :home_released
          | :publishing

  @type data :: %{
          conditions: MapSet.t(condition()),
          pod_id: String.t(),
          issue_id: String.t(),
          session_id: String.t() | nil,
          started_at: DateTime.t(),
          resume: boolean(),
          cap_profile: CapProfile.t(),
          env_vars: %{String.t() => String.t()},
          pod_dir: Path.t(),
          state_fs_path: Path.t(),
          last_error: term() | nil,
          opts: keyword(),
          port: port() | nil,
          submitted_result: map() | nil,
          extract_retries: non_neg_integer(),
          last_result: map() | nil,
          tmux_session: String.t() | nil,
          liveness_sample: term(),
          skills_paths: [Path.t()]
        }

  @doc """
  Starts the pod state machine. Called by `Fleet.Spawner.spawn_pod/3` through
  its supervisor; provisioning continues through internal events after init.
  A supplied `:slot_key` enables pool allocation and may return
  `{:error, :role_at_capacity}`.
  """
  @spec start_link(map()) :: {:ok, pid()} | :ignore | {:error, term()}
  def start_link(args) do
    # The supervisor serializes this start function through registration. Allocating
    # here avoids two concurrent callers choosing the same free slot before either
    # registers. Direct callers must provide equivalent serialization.
    case Map.get(args, :slot_key) do
      %{role: role, repo: repo} ->
        scope = CapProfile.slot_scope(args.cap_profile)

        case Fleet.Spawner.PoolSlot.allocate(role, repo, scope) do
          {:error, :role_at_capacity} = err ->
            err

          {:ok, pool} ->
            slot = %{role: role, repo: repo, pool: pool}
            args = %{args | opts: Keyword.put(args.opts, :pool, pool)}
            :gen_statem.start_link(name(args.pod_id, slot), __MODULE__, args, [])
        end

      _ ->
        :gen_statem.start_link(name(args.pod_id), __MODULE__, args, [])
    end
  end

  @doc """
  Returns the pod's Registry name for targeted calls and casts.
  """
  @spec name(String.t()) :: {:via, Registry, {Fleet.Spawner.Registry, String.t()}}
  def name(pod_id) when is_binary(pod_id) do
    {:via, Registry, {Fleet.Spawner.Registry, pod_id}}
  end

  @doc """
  Registers the pod with slot metadata `%{role, repo, pool}` so pool accounting
  can inspect allocations without calling potentially unresponsive pods.
  """
  @spec name(String.t(), map()) :: {:via, Registry, {Fleet.Spawner.Registry, String.t(), map()}}
  def name(pod_id, %{} = slot) when is_binary(pod_id) do
    {:via, Registry, {Fleet.Spawner.Registry, pod_id, slot}}
  end

  @doc """
  Whether `phase` is a boot state, before the agent is launched. A pod there is busy in its
  synchronous boot (a clone can last minutes): it does not answer, and is not proven stuck by that.
  """
  @spec boot_state?(term()) :: boolean()
  def boot_state?(phase), do: phase in @boot_states

  @doc "The budget of the base-refresh gesture a `{:refresh_work_base, project}` call runs."
  @spec refresh_phase_ms() :: pos_integer()
  def refresh_phase_ms, do: @refresh_phase_ms

  @doc """
  The timeout of the `{:refresh_work_base, project}` call: strictly above `refresh_phase_ms/0`, so
  the call never gives up before the gesture's own bound does.
  """
  @spec refresh_call_timeout_ms() :: pos_integer()
  def refresh_call_timeout_ms, do: @refresh_call_ms

  @impl :gen_statem
  def callback_mode, do: [:handle_event_function, :state_enter]

  @impl :gen_statem
  def init(args) do
    # Trap supervisor shutdown signals so terminate/3 can release backend resources.
    Process.flag(:trap_exit, true)

    try do
      recovered = recover_or_init(args)

      start_state = Recovery.continue_to_phase(Recovery.first_continue_for(recovered))
      data = Map.drop(recovered, [:phase, :recovery])
      {:ok, start_state, data, [{:next_event, :internal, :proceed}]}
    rescue
      e -> {:stop, {e, __STACKTRACE__}}
    end
  end

  @impl :gen_statem
  def handle_event(:enter, old_state, :monitoring, data) do
    first_entry? = old_state != :extracting

    # The instant its agent was launched: what the task queue's wait for a first pull is measured
    # from (Poller.Reconciliation), not the spawn — a clone can take minutes before it.
    data = if first_entry?, do: Map.put(data, :launched_at, DateTime.utc_now()), else: data
    publish_card(:monitoring, data)

    if first_entry? do
      :ok = Bus.subscribe(Bus.pod_topic(data.pod_id))

      Events.lossy_broadcast("pod.spawned", %{
        "pod_id" => data.pod_id,
        "issue_id" => data.issue_id,
        "issue" => issue_number_of(data.issue_id),
        "role" => CapProfile.name(data.cap_profile),
        "repo" => LaunchSpec.effective_project(data.opts, data.cap_profile)["repo"]
      })
    end

    actions = arm_result_deadline_actions(data)

    # A long-lived pod leaves cost records during its life (CostLedger), the first one a period
    # after its launch.
    {data, actions} =
      if first_entry? and CostLedger.periodic?(CostLedger.context(data)),
        do: {Map.put(data, :cost_recorded_at, monotonic_ms()), [cost_tick_action() | actions]},
        else: {data, actions}

    # Capture the Desktop slot once after launch so it can be restored on a later boot.
    actions =
      if first_entry? and LaunchSpec.remote_control?(data.cap_profile),
        do: [schedule_capture_action(0, capture_slot_first_delay_ms()) | actions],
        else: actions

    {:keep_state, data, actions}
  end

  def handle_event(:enter, _old_state, state, data) do
    publish_card(state, data)
    :keep_state_and_data
  end

  def handle_event(:internal, :proceed, :allocating, data) do
    cap_profile_path = Path.join(data.pod_dir, ".cap-profile.json")

    with {:ok, resolved} <- safe_resolve_disallowed(data.cap_profile),
         :ok <- gate_cap_profile(resolved),
         :ok <- Fs.make_root(data.pod_dir),
         :ok <-
           Fs.safe_write(
             data.pod_dir,
             cap_profile_path,
             Jason.encode!(Map.from_struct(resolved), pretty: true)
           ) do
      {:next_state, :cleaning, data, [{:next_event, :internal, :proceed}]}
    else
      {:error, reason} -> transition_failed(data, {:allocate_failed, reason})
    end
  end

  def handle_event(:internal, :proceed, :cleaning, data) do
    # The segment in progress is recorded before its transcript is set aside, and a fresh session
    # opens the next one (CostLedger) — a resume of the same session continues it.
    :ok = CostLedger.session_start(CostLedger.context(data), data.resume)

    # A leftover transcript would make a fresh launch reject the reused session ID.
    # Resume launches need that transcript and skip this cleanup.
    unless data.resume, do: Scaffold.gc_stale_session_jsonl(data)

    # Reset delivery acknowledgements even on resume: an old .seen would read as this life's
    # delivery and stop the wake fallback for a token the new session never saw.
    TurnFlag.reset(data.pod_dir)
    {:next_state, :projecting, data, [{:next_event, :internal, :proceed}]}
  end

  def handle_event(:internal, :proceed, :projecting, data) do
    # Resolve the catalogue after runtime configuration. Explicit nil disables skills;
    # an absent key selects the catalogue, and a path overrides it.
    skills_root =
      case Application.get_env(:lcars_fleet, :spawner_skills_root, :catalogue) do
        :catalogue -> Assets.skills_root(data.cap_profile)
        other -> other
      end

    repo_md = Path.join(data.pod_dir, "CLAUDE.md.repo-source")

    # Keep .claude owned by the pod so host settings and hooks are not inherited.
    # Generated settings live separately in .lcars.
    pod_claude_dir = Path.join(data.pod_dir, ".claude")
    lcars_dir = Path.join(data.pod_dir, ".lcars")
    issues_dir = Path.join(data.pod_dir, "issues")

    warn_on_image_drift()

    with {:ok, sp_compose} <-
           SPBuilder.compose(
             data.cap_profile,
             CapProfile.active_modops(data.cap_profile),
             pod_id: data.pod_id,
             job_id: data.issue_id
           ),
         {:ok, claude_md} <-
           SPBuilder.compose_claude_md(data.cap_profile, Assets.maybe_path(repo_md)),
         {:ok, skills_paths} <- Assets.maybe_filter_skills(data.cap_profile, skills_root),
         {:ok, agent_draft} <- Assets.read_agent_draft(data.cap_profile),
         # The socle blocks due to the role its draft does not carry are added here (no pod
         # without its socle): a hand-written draft receives them by composition.
         {:ok, system_prompt} <-
           SPBuilder.system_prompt(data.cap_profile, sp_compose.sp_md, agent_draft),
         {:ok, protocole_user} <- Assets.read_protocole_user(data.cap_profile),
         :ok <- Fs.safe_mkdir_p(data.pod_dir, lcars_dir),
         :ok <- Fs.safe_mkdir_p(data.pod_dir, pod_claude_dir),
         :ok <-
           Fs.safe_write(data.pod_dir, Path.join(lcars_dir, "system-prompt.md"), system_prompt),
         :ok <- Fs.safe_write(data.pod_dir, Path.join(data.pod_dir, "CLAUDE.md"), claude_md),
         :ok <-
           Fs.safe_write(data.pod_dir, Path.join(lcars_dir, "protocole-user.md"), protocole_user),
         :ok <-
           Fs.safe_write(
             data.pod_dir,
             Path.join(lcars_dir, "settings.json"),
             Assets.pod_settings_json(
               data.cap_profile,
               System.get_env("LCARS_LANGUAGE"),
               Assets.default_statusline(),
               OutputCompression.hook_command(data.cap_profile, data.opts)
             )
           ),
         :ok <- Fs.safe_mkdir_p(data.pod_dir, issues_dir),
         :ok <-
           Fs.safe_write(
             data.pod_dir,
             Path.join(issues_dir, "#{Brief.issue_id_to_filename(data.issue_id)}.md"),
             Brief.default_brief(data)
           ),
         :ok <- materialize_mandate(data),
         :ok <- Brief.maybe_enqueue_brief(data),
         {:ok, mcp_socket_path} <-
           McpProvision.ensure_pod_socket(
             data.pod_id,
             CapProfile.mcp_fleet_tools(data.cap_profile)
           ),
         :ok <-
           McpProvision.maybe_provision_mcp_config(
             data.pod_dir,
             LaunchSpec.sandbox_home(data.cap_profile, data.pod_dir),
             data.pod_id,
             mcp_socket_path,
             Backend.launch_backend()
           ),
         :ok <- Assets.provision_wake_hook(data),
         :ok <- Scaffold.maybe_bootstrap_project_workspace(data),
         # Restore the transcript before backend launch.
         :ok <- Scaffold.maybe_recall_restore(data) do
      # Retain the socket path for liveness probes and the filtered skills for launch.
      data =
        %{add_condition(data, :home_projected) | skills_paths: skills_paths}
        |> Map.put(:mcp_socket_path, mcp_socket_path)

      {:next_state, :launching, data, [{:next_event, :internal, :proceed}]}
    else
      {:error, reason} -> transition_failed(data, {:project_failed, reason})
    end
  end

  def handle_event(:internal, :proceed, :launching, data) do
    # A crashed Pod can leave its launcher alive; reap the same pod ID before every launch.
    Backend.reap_orphan_pod(data.pod_id)
    # A resume sends the transcript's recorded tool definitions, not the server's: retire them
    # when they changed, now that no client holds the transcript and before the next one starts.
    :ok = ToolPins.before_resume(data)
    # It also sends the system prompt it recorded, not the one composed for this launch in
    # :projecting: drop the record when it is not that prompt, so the client renders it.
    :ok = PromptPins.before_resume(data)
    role = cap_profile_name(data.cap_profile)
    containment = cap_profile_containment(data.cap_profile)

    launcher_path =
      if containment == "none", do: Backend.host_launch_path(), else: Backend.bwrap_launch_path()

    args = %{
      role: role,
      pod_id: data.pod_id,
      pod_dir: data.pod_dir,
      launcher_path: launcher_path,
      claude_launch_path: Backend.claude_launch_path(),
      session_id: data.session_id
    }

    case LaunchEnv.build(data, role, containment, Backend.claude_launch_path()) do
      {:ok, env} -> do_launch_backend(data, args, env)
      {:error, reason} -> transition_failed(data, reason)
    end
  end

  @extract_retry_max 5
  @extract_retry_delay_ms 1_000

  # A failed required broadcast retains the result and retries before any release or reset.
  def handle_event(:internal, :proceed, :extracting, data) do
    result = data.submitted_result || %{}

    case Events.required_broadcast("pod.completed", CompletedPayload.build(data, result)) do
      :ok ->
        do_extract_proceed(%{data | extract_retries: 0}, result)

      {:error, _reason} ->
        n = data.extract_retries

        if n >= @extract_retry_max do
          Logger.error(
            "pod #{data.pod_id} pod.completed UNDELIVERABLE after #{n} retries — result NOT delivered " <>
              "to the step_run → transition_failed (no silent wedge)"
          )

          transition_failed(data, {:pod_completed_undeliverable, n})
        else
          {:next_state, :monitoring, %{data | extract_retries: n + 1},
           [schedule_extract_retry_action()]}
        end
    end
  end

  # Checkpoint before teardown so a teardown failure does not prevent the save attempt.
  def handle_event(:internal, :proceed, :releasing, data) do
    maybe_checkpoint_seed(data)
    :ok = record_session_end(data)
    Backend.teardown_backend(data)
    data = add_condition(data, :home_released)
    StateFs.write_state_fs(put_phase(data, :succeeded))
    {:stop, :normal, data}
  end

  def handle_event(:internal, :proceed, _state, _data), do: :keep_state_and_data

  # The payload this pod's completion would carry, read while it works (a producer's CI essay).
  def handle_event({:call, from}, :completion_context, _state, data),
    do: {:keep_state_and_data, [{:reply, from, CompletedPayload.build(data, %{})}]}

  def handle_event({:call, from}, :info, state, data) do
    info = %{
      pod_id: data.pod_id,
      issue_id: data.issue_id,
      role: cap_profile_name(data.cap_profile),
      # The effective kind: the dispatch's stamp, else the profile's (the gatekeeper is not stamped).
      brief_kind: Keyword.get(data.opts, :brief_kind) || profile_brief_kind(data.cap_profile),
      repo: Keyword.get(data.opts, :repo),
      project_slug: Keyword.get(data.opts, :project_slug),
      repo_id: Keyword.get(data.opts, :repo_id),
      phase: state,
      conditions: MapSet.to_list(data.conditions),
      has_active_task: TaskProbe.pod_has_active_task?(data.pod_id),
      session_id: data.session_id,
      pod_dir: data.pod_dir,
      state_fs_path: data.state_fs_path,
      last_error: data.last_error,
      last_result: data.last_result,
      tmux_session: data.tmux_session,
      launched_at: Map.get(data, :launched_at),
      fleet_rank: fleet_rank(data.cap_profile, Keyword.get(data.opts, :repo))
    }

    {:keep_state_and_data, [{:reply, from, info}]}
  end

  def handle_event({:call, from}, {:refresh_work_base, project}, _state, data) do
    ws = Paths.pod_workspace_path(data.pod_dir)

    # The whole gesture stays under the caller's call timeout (refresh_call_timeout_ms/0).
    # A resumption follows its PR's head on the forge: a workspace the forge moved past (a system
    # merge of the base) or away from is made anew there, in place — the REPL keeps its context,
    # no /clear: the ticket is the same, only the commits under it moved.
    case Fleet.ProjectBootstrap.Phase.Clone.refresh_work_base(ws, project,
           git_timeout_ms: @refresh_phase_ms,
           cap_profile: data.cap_profile
         ) do
      {:ok, :refreshed} ->
        Logger.info(
          "pod #{data.pod_id} refs/lcars/base REFRESHED (conflict rework — the base moved)"
        )

        {:keep_state_and_data, [{:reply, from, :ok}]}

      {:ok, {:reseeded, :behind, pod_head}} ->
        Logger.info(
          "pod #{data.pod_id} workspace RESEEDED at the PR's head #{project["base_sha"]} — the " <>
            "forge moved past the pod's #{pod_head} (a merge it did not make)"
        )

        {:keep_state_and_data, [{:reply, from, :ok}]}

      {:ok, {:reseeded, :diverged, pod_head}} ->
        Logger.warning(
          "pod #{data.pod_id} workspace RESEEDED at the PR's head #{project["base_sha"]} — the " <>
            "pod's #{pod_head} is not on it (commits the forge never had leave the workspace; " <>
            "nothing was pushed over the forge)"
        )

        {:keep_state_and_data, [{:reply, from, :ok}]}

      {:error, {:workspace_unusable, _} = reason} = err ->
        stop_on_unusable_workspace(from, err, reason, "base refresh", data)

      {:error, {:workspace_lost, _} = reason} = err ->
        stop_on_unusable_workspace(from, err, reason, "workspace reseed", data)

      {:error, reason} = err ->
        Logger.error("pod #{data.pod_id} refs/lcars/base refresh FAILED: #{inspect(reason)}")
        {:keep_state_and_data, [{:reply, from, err}]}
    end
  end

  # Cold pipe reset is destructive and relies on the caller's :ready/:publishing gate.
  def handle_event({:call, from}, {:reprovision_pipe_workspace, project, opts}, _state, data) do
    eff_cap = CapProfile.with_project(data.cap_profile, project)

    # Update project provenance only after the disk reset succeeds.
    repinned = %{data | opts: Keyword.put(data.opts, :project, project)}

    # The whole gesture stays under the caller's 60 s call timeout.
    reset_opts = Keyword.put_new(opts, :git_timeout_ms, @reset_phase_ms)

    case Fleet.ProjectBootstrap.Phase.Clone.reset_in_place(data.pod_dir, eff_cap, reset_opts) do
      {:ok, ws, branch} ->
        # Git isolation succeeded; a failed /clear is visible but does not undo the disk reset.
        case PodTmux.send_keys(data.pod_id, "/clear") do
          :ok ->
            Logger.info(
              "pod #{data.pod_id} workspace reprovisioned COLD (#{ws} branch=#{branch}) + /clear"
            )

          {:error, reason} ->
            Logger.error(
              "pod #{data.pod_id} workspace reset COLD (#{ws} branch=#{branch}) but REPL /clear FAILED " <>
                "(#{inspect(reason)}) — REPL keeps the previous issue's context (bleed) until re-cleared"
            )
        end

        {:keep_state, repinned, [{:reply, from, :ok}]}

      {:error, {:workspace_lost, _} = reason} = err ->
        stop_on_unusable_workspace(from, err, reason, "reprovision", data)

      {:error, reason} = err ->
        Logger.error("pod #{data.pod_id} workspace reprovision FAILED: #{inspect(reason)}")
        {:keep_state_and_data, [{:reply, from, err}]}
    end
  end

  def handle_event({:call, from}, :kill, _state, data) do
    maybe_checkpoint_seed(data)
    :ok = record_session_end(data)
    Backend.teardown_backend(data)
    clear_pod_task(data.pod_id)
    data = add_condition(data, :home_released)
    StateFs.write_state_fs(put_phase(data, :killed))
    {:stop_and_reply, :normal, [{:reply, from, :ok}], data}
  end

  def handle_event(:cast, :rearm_deadline, :monitoring, data) do
    {:keep_state_and_data, arm_result_deadline_actions(data)}
  end

  def handle_event(:cast, :rearm_deadline, _state, _data), do: :keep_state_and_data

  # Rearming the named kick timer replaces the existing loop. Allow time for flag
  # delivery before sending fallback input. A new loop marks the session anew at its first send.
  def handle_event(:cast, :arm_kick, _state, data) do
    {:keep_state, Map.delete(data, :kick_input),
     [schedule_kick_action(0, Kick.wake_first_delay_ms())]}
  end

  # Check task state when the deadline fires: idle pods survive; unknown state
  # re-arms the watchdogs rather than treating a failed probe as silence.
  def handle_event(:state_timeout, :result_deadline, :monitoring, data) do
    result_deadline_fire(TaskProbe.active_task_state(data.pod_id), data)
  end

  def handle_event({:timeout, :liveness}, :tick, :monitoring, data) do
    sample = Liveness.liveness_sample(data)
    moved? = Liveness.liveness_moved?(Map.get(data, :liveness_sample), sample)

    # An unobservable sample re-arms the deadline; log the measurement gap.
    if Liveness.unobservable?(sample) do
      Logger.warning(
        "pod #{data.pod_id} liveness UNOBSERVABLE this tick (every signal nil) — " <>
          "deadline re-armed (re-probe), not counted as silence"
      )
    end

    data = Map.put(data, :liveness_sample, sample)

    actions =
      if moved?,
        do: arm_result_deadline_actions(data),
        else: [liveness_tick_action(data)]

    {:keep_state, data, actions}
  end

  def handle_event({:timeout, :liveness}, :tick, _state, _data), do: :keep_state_and_data

  def handle_event({:timeout, :publish_deadline}, :fire, _state, data) do
    # An in-flight publish takes precedence over the timeout fallback.
    if Publishing.publishing?(data) and Fleet.Publish.InFlight.in_flight?(data.pod_id) do
      Logger.warning(
        "pod #{data.pod_id} :publish_deadline fired but a publish is IN FLIGHT — re-arming " <>
          "(observed live, not reset; observation over arithmetic)"
      )

      {:keep_state_and_data, [Publishing.arm_publish_deadline_action(data)]}
    else
      do_publish_deadline_lift(data)
    end
  end

  # One bounded ACK-driven loop handles bootstrap engage and wake fallback.
  def handle_event({:timeout, :kick}, {:attempt, n}, _state, %{tmux_session: session} = data)
      when is_binary(session) do
    bootstrap? = TaskProbe.no_pending_brief?(data.pod_id)
    polled = TaskProbe.polled?(data)
    cap = if bootstrap?, do: Kick.kick_bootstrap_max(), else: Kick.kick_max_attempts()
    mark = Map.get(data, :kick_input)
    {taken?, scanned} = InputTaken.scan(mark, Map.get(data, :pod_dir), Map.get(data, :session_id))

    case kick_stop_reason(data, bootstrap?, polled, taken?) do
      {:stop, pourquoi} ->
        Logger.debug("pod #{data.pod_id} #{pourquoi}")
        {:keep_state_and_data, [cancel_kick_action()]}

      :continue when n >= cap ->
        abandon_kick(data, n, bootstrap?)

      :continue ->
        kick_or_wait(data, mark, scanned, n, kick_retry_ms(bootstrap?, polled), polled)
    end
  end

  def handle_event({:timeout, :kick}, {:attempt, _n}, _state, _data), do: :keep_state_and_data

  # Desktop slot capture is bounded and best-effort.
  def handle_event({:timeout, :capture_slot}, {:attempt, n}, :monitoring, data) do
    case SeedStore.capture_slot_bridge(data.pod_dir, data.session_id) do
      :ok ->
        Logger.debug(
          "pod #{data.pod_id} Desktop slot captured (bridge_status → sidecar) — stable on next boot"
        )

        {:keep_state_and_data, [cancel_capture_action()]}

      _not_yet ->
        if n + 1 < capture_slot_max() do
          {:keep_state_and_data, [schedule_capture_action(n + 1, capture_slot_retry_ms())]}
        else
          Logger.debug(
            "pod #{data.pod_id} Desktop slot NOT captured after #{n + 1} tries (best-effort; " <>
              "re-mint + re-capture next boot)"
          )

          {:keep_state_and_data, [cancel_capture_action()]}
        end
    end
  end

  def handle_event({:timeout, :capture_slot}, {:attempt, _n}, _state, _data),
    do: :keep_state_and_data

  def handle_event({:timeout, :extract_retry}, :fire, :monitoring, %{submitted_result: r} = data)
      when not is_nil(r),
      do: {:next_state, :extracting, data, [{:next_event, :internal, :proceed}]}

  def handle_event({:timeout, :extract_retry}, :fire, _state, _data), do: :keep_state_and_data

  # Leaving monitoring cancels its response deadline.
  def handle_event(
        :info,
        %Event{
          source: :task_queue,
          type: :"work_item.completed",
          pod_id: pid,
          payload: payload
        },
        :monitoring,
        %{pod_id: pid} = data
      ) do
    result = payload[:result] || payload["result"] || %{}

    data =
      data
      |> adopt_task_issue_id(payload)
      |> Map.put(:submitted_result, result)

    {:next_state, :extracting, data,
     [cancel_liveness_action(), {:next_event, :internal, :proceed}]}
  end

  def handle_event(
        :info,
        %Event{source: :task_queue, type: :"work_item.completed"},
        _state,
        _data
      ),
      do: :keep_state_and_data

  # The pod learns of its work through turn.flag and get_work_item, not through these broadcasts:
  # they are expected on its topic at every dispatch. Left to the catch-all below they logged a
  # warning each time (61 on one bench day), drowning the warnings that mean something.
  def handle_event(:info, %Event{source: :task_queue, type: type}, _state, _data)
      when type in [:"work_item.enqueued", :"work_item.assigned"],
      do: :keep_state_and_data

  def handle_event(
        :info,
        %Event{type: :"deliverable.published", pod_id: pid},
        _state,
        %{pod_id: pid} = data
      ) do
    if Publishing.publishing?(data) do
      Logger.info("pod #{data.pod_id} deliverable confirmed on forge -> :ready")
    end

    {:keep_state, Publishing.leave_publishing(data),
     [Publishing.cancel_publish_deadline_action()]}
  end

  def handle_event(
        :info,
        %Event{type: :"deliverable.publish_lost", pod_id: pid} = ev,
        _state,
        %{pod_id: pid} = data
      ) do
    if Publishing.publishing?(data) do
      reason = (ev.payload || %{})["reason"] || "unknown"

      Logger.warning(
        "pod #{data.pod_id} :publishing -> :ready — completion task DIED (#{reason}); " <>
          "named-cause lift, :publish_deadline spared"
      )
    end

    {:keep_state, Publishing.leave_publishing(data),
     [Publishing.cancel_publish_deadline_action()]}
  end

  # The bus routes these events to this pod, so an unhandled event warrants a warning.
  def handle_event(:info, %Event{} = ev, state, data) do
    Logger.warning(
      "pod #{data.pod_id} received #{ev.type} on its own topic with no clause for it " <>
        "(state=#{inspect(state)}) — addressed to this pod and dropped"
    )

    :keep_state_and_data
  end

  def handle_event(:info, {port, {:exit_status, exit_code}}, _state, %{port: port} = data)
      when is_port(port) do
    if MapSet.member?(data.conditions, :output_extracted) do
      {:stop, :normal, data}
    else
      maybe_checkpoint_seed(data)
      :ok = record_session_end(data)
      clear_pod_task(data.pod_id)

      Events.lossy_broadcast("pod.failed", %{
        "pod_id" => data.pod_id,
        "issue_id" => data.issue_id,
        # Issue numbers need a repository to identify the downstream ticket.
        "repo" => Keyword.get(data.opts, :repo),
        "reason" => "exited_before_result",
        "exit_code" => exit_code
      })

      Logger.warning("pod #{data.pod_id} exited before submitting result (exit=#{exit_code})")

      data = Map.put(data, :last_error, {:exited_before_result, exit_code})
      StateFs.write_state_fs(put_phase(data, :failed))
      {:stop, {:shutdown, {:exited_before_result, exit_code}}, data}
    end
  end

  def handle_event(:info, _msg, _state, _data), do: :keep_state_and_data

  # A long-lived pod's cost: a record each period, the snapshot looked at in between (CostLedger).
  def handle_event({:timeout, :cost_tick}, :tick, _state, data) do
    ctx = CostLedger.context(data)
    now = monotonic_ms()

    data =
      if now - Map.get(data, :cost_recorded_at, now) >= CostLedger.interval_ms() do
        :ok = CostLedger.reading(ctx)
        Map.put(data, :cost_recorded_at, now)
      else
        :ok = CostLedger.observe(ctx)
        data
      end

    {:keep_state, data, [cost_tick_action()]}
  end

  @doc false
  @spec result_deadline_fire(atom(), map()) :: :gen_statem.event_handler_result(term())
  def result_deadline_fire(:active, data),
    do: transition_failed(data, {:result_timeout, data.pod_id})

  def result_deadline_fire(:idle, _data), do: :keep_state_and_data

  def result_deadline_fire(:unknown, data),
    do: {:keep_state_and_data, arm_result_deadline_actions(data)}

  # Teardown may already have run; repeated cleanup must not mask the stop reason.
  @impl :gen_statem
  def terminate(reason, _state, data) do
    # The fleet's stop (the supervisor's `:shutdown`): the segment in progress is recorded, and stays
    # open — the pod's next session closes it or continues it.
    if reason == :shutdown, do: :ok = CostLedger.reading(CostLedger.context(data))

    Backend.teardown_backend(data)
    :ok
  rescue
    e ->
      Logger.warning(
        "pod #{Map.get(data, :pod_id)} terminate: teardown raised (non-fatal; stop=#{inspect(reason)}) — #{Exception.message(e)}"
      )

      :ok
  catch
    kind, value ->
      Logger.warning(
        "pod #{Map.get(data, :pod_id)} terminate: teardown #{kind} (non-fatal; stop=#{inspect(reason)}) — #{inspect(value)}"
      )

      :ok
  after
    McpProvision.release_pod_socket(data)
    _ = Fleet.Spawner.Pod.Egress.release(Map.get(data, :pod_id) || "")
  end

  defp kick_stop_reason(data, bootstrap?, polled, taken?) do
    cond do
      Kick.acked?(TaskProbe.brief_pulled?(data.pod_id), bootstrap?, polled) ->
        {:stop, "acked (pull/poll) → kick stopped (carrier rail takes over)"}

      # Hook delivery is enough to stop fallback input, even without a work pull.
      # A delivered but stalled turn is handled by the liveness watchdog.
      polled and TurnFlag.delivered?(Map.get(data, :pod_dir)) ->
        {:stop, "wake: hook delivered (turn.flag == turn.flag.seen) → loop stopped, no send-keys"}

      # The typed input reached the session: typed again during the turn it started, it would
      # only queue behind it. The poll comes when that turn gets there, however long it runs;
      # a stalled turn is the liveness watchdog's, as above.
      taken? ->
        {:stop, "input taken (session transcript) → loop stopped, no duplicate send-keys"}

      bootstrap? and not Kick.profile_send_keys?(data) ->
        {:stop, "bootstrap kick canceled (profile is flag-only, nothing pending)"}

      true ->
        :continue
    end
  end

  defp kick_retry_ms(bootstrap?, polled) do
    cond do
      bootstrap? -> Kick.kick_bootstrap_retry_ms()
      polled -> Kick.wake_retry_ms()
      true -> Kick.kick_retry_ms()
    end
  end

  defp abandon_kick(data, n, bootstrap?) do
    phase = if bootstrap?, do: :bootstrap, else: :wake

    Logger.warning(
      "pod #{data.pod_id} kick (#{phase}) abandoned after #{n} attempts — agent never acked → escalating"
    )

    {reason, reason_detail} = Event.reason_fields({:no_ack, phase})

    Events.lossy_broadcast("wake.failed", %{
      "pod_id" => data.pod_id,
      "issue_id" => data.issue_id,
      "reason" => reason,
      "reason_detail" => reason_detail,
      "pane" => PodTmux.capture_pane(data.pod_id)
    })

    {:keep_state_and_data, [cancel_kick_action()]}
  end

  # Wait for MCP activity and a live tmux session before sending input, to avoid
  # queuing duplicate commands during startup. Waiting still consumes retries. The session is
  # marked before the send, so that what it writes from then on can show the input taken.
  defp kick_or_wait(data, mark, scanned, n, retry, polled) do
    key =
      if TaskProbe.repl_up?(data.pod_id) and PodTmux.alive?(data.pod_id),
        do: Kick.keyword(data, polled)

    scanned =
      if is_binary(key),
        do: InputTaken.mark(scanned, Map.get(data, :pod_dir), Map.get(data, :session_id), key),
        else: scanned

    if is_binary(key), do: Kick.kick_send(data, polled)

    actions = [schedule_kick_action(n + 1, retry)]

    # An unchanged mark leaves the data as it was.
    if scanned == mark,
      do: {:keep_state_and_data, actions},
      else: {:keep_state, Map.put(data, :kick_input, scanned), actions}
  end

  defp materialize_mandate(%{opts: opts, pod_dir: pod_dir} = _data) do
    case Keyword.get(opts, :mandate) do
      %{ref: ref, sha: sha, ops_path: ops_path} = mandate ->
        # The task references this filename in the pod home; launch must fail if
        # the declared document cannot be copied from its pinned revision.
        filename = Map.get(mandate, :filename, "mandate.md")

        with {:ok, file} <- LaunchSpec.pin_object(ops_path, pod_dir, sha, ref),
             {:ok, content} <- Fleet.NoFollow.read(pod_dir, Path.relative_to(file, pod_dir)),
             :ok <-
               Fs.safe_write(pod_dir, Path.join([pod_dir, "issues", filename]), content) do
          :ok
        else
          other ->
            Logger.error(
              "Pod: mandate NOT materialized (#{inspect(other)}) — the order references a file " <>
                "the pod would not have; refusing to launch a pod that cannot read its order"
            )

            {:error, {:mandate_not_materialized, other}}
        end

      _ ->
        :ok
    end
  end

  defp issue_number_of("issue-" <> rest) do
    case Integer.parse(rest) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp issue_number_of(_), do: nil

  defp do_publish_deadline_lift(data) do
    if Publishing.publishing?(data) do
      Logger.warning(
        "pod #{data.pod_id} :publishing -> :ready by DEADLINE (deliverable.published not received in time)"
      )
    end

    {:keep_state, Publishing.leave_publishing(data),
     [Publishing.cancel_publish_deadline_action()]}
  end

  defp do_launch_backend(data, args, env) do
    with {:ok, backend} <- Backend.launch_backend_conforming(),
         {:ok, launched} when is_map(launched) <- backend.launch(args, env) do
      port = Map.get(launched, :port)
      tmux_session = Map.get(launched, :tmux_session)

      data =
        data
        |> Map.put(:port, port)
        |> Map.put(:tmux_session, tmux_session)
        |> Map.put(:session_id, data.session_id)
        |> Map.delete(:kick_input)
        |> add_condition(:process_launched)
        |> add_condition(:stream_alive)

      StateFs.write_state_fs(put_phase(data, :monitoring))

      {:next_state, :monitoring, data, brief_kick_actions(data)}
    else
      {:error, reason} -> transition_failed(data, {:launch_failed, reason})
    end
  end

  defp brief_kick_actions(%{tmux_session: nil}), do: []

  defp brief_kick_actions(%{tmux_session: session}) when is_binary(session),
    do: [schedule_kick_action(0, Kick.kick_first_delay_ms())]

  defp do_extract_proceed(data, result) do
    data =
      data
      |> Map.put(:last_result, result)
      |> add_condition(:output_extracted)

    case lifetime_scope(data.cap_profile) do
      "one-shot" ->
        {:next_state, :releasing, data, [{:next_event, :internal, :proceed}]}

      _other ->
        data =
          data
          |> Map.put(:submitted_result, nil)
          |> remove_condition(:output_extracted)

        {data, pub_actions} = Publishing.maybe_enter_publishing(data)
        {:next_state, :monitoring, data, pub_actions}
    end
  end

  defp lifetime_scope(%CapProfile{} = cp), do: CapProfile.lifetime_scope(cp)

  # A workspace the pod cannot work in is not retried in place: emptied by a failed reset, or its
  # .git broken by the pod itself (a refresh would fail again every time, jamming the role). The
  # pod stops like a kill (reply sent first); the next dispatch makes a fresh workspace.
  defp stop_on_unusable_workspace(from, err, reason, gesture, data) do
    Logger.error(
      "pod #{data.pod_id} workspace UNUSABLE after #{gesture} (#{inspect(reason)}) — pod stopped, " <>
        "the next dispatch gets a fresh workspace"
    )

    maybe_checkpoint_seed(data)
    :ok = record_session_end(data)
    Backend.teardown_backend(data)
    clear_pod_task(data.pod_id)
    data = add_condition(data, :home_released)
    StateFs.write_state_fs(put_phase(data, :killed))
    {:stop_and_reply, :normal, [{:reply, from, err}], data}
  end

  defp maybe_checkpoint_seed(data) do
    case LaunchSpec.rc_project(data.opts, data.cap_profile) do
      nil ->
        :ok

      project ->
        _ =
          SeedStore.checkpoint(
            data.pod_dir,
            project,
            cap_profile_name(data.cap_profile),
            data.session_id,
            checkpoint_issue(data)
          )

        :ok
    end
  end

  # Instance-scoped roles checkpoint per issue. An unparseable issue ID yields nil
  # and falls back to the per-role seed key.
  defp checkpoint_issue(data) do
    if CapProfile.slot_scope(data.cap_profile) == "instance",
      do: issue_number_of(data.issue_id)
  end

  defp recover_or_init(args) do
    base = initial_state(args)

    case File.read(base.state_fs_path) do
      {:error, :enoent} ->
        maybe_slot_resume(base)

      {:ok, json} ->
        case Jason.decode(json) do
          {:ok, %{"session_id" => sid, "phase" => phase_str} = snap} when is_binary(sid) ->
            recover_from_snapshot(base, snap, phase_str)

          _ ->
            Logger.error(
              "pod #{base.pod_id} recover: state.json PRESENT but CORRUPT at #{base.state_fs_path} " <>
                "— fresh init (durable recovery point lost)"
            )

            base
        end

      {:error, reason} ->
        Logger.error(
          "pod #{base.pod_id} recover: state.json UNREADABLE (#{inspect(reason)}) at " <>
            "#{base.state_fs_path} — fresh init"
        )

        base
    end
  end

  # Same-epoch recovery avoids automatically replaying a session that may have
  # caused the pod failure. Older epochs allow transcript/seed reuse.
  # A failure before the CLI started is not the session's: the next attempt is the failed one again.
  defp recover_from_snapshot(base, snap, phase_str) do
    if Map.get(snap, "boot_id") == Fleet.Spawner.BootEpoch.id() do
      phase = Recovery.phase_from_string(phase_str) || :launching

      case Recovery.recovery_action(phase, Recovery.failed_before_cli?(snap)) do
        :redecide -> redecide_after_pre_cli_failure(base, snap)
        action -> Recovery.apply_recovery(base, action, phase)
      end
    else
      Logger.info(
        "pod #{base.pod_id} recover: state.json from a PREVIOUS fleet life " <>
          "(stale epoch) → unified seed decision (not a crash recovery)"
      )

      maybe_slot_resume(base)
    end
  end

  # The failed attempt's decision, taken again: its resume of its session when that transcript is
  # still where the launcher reads it, its fresh start when it started fresh. A snapshot that does
  # not say (written by an earlier build), or whose transcript is gone, falls back to the decision
  # of a pod with no same-life snapshot. Explicit resume options take precedence, as there.
  defp redecide_after_pre_cli_failure(base, snap) do
    Logger.info(
      "pod #{base.pod_id} recover: previous attempt failed BEFORE its CLI started " <>
        "(#{inspect(Map.get(snap, "phase"))}) → same launch decision again, session kept"
    )

    sid = Map.get(snap, "session_id")

    cond do
      base.resume or Keyword.has_key?(base.opts, :recall_seed_jsonl) ->
        base

      Map.get(snap, "resume") == false ->
        base

      Map.get(snap, "resume") == true and resumable_session?(base, sid) ->
        %{base | resume: true, session_id: sid}

      true ->
        maybe_slot_resume(base)
    end
  end

  defp resumable_session?(base, sid) do
    match?({:ok, ^sid}, SessionId.cast(sid)) and
      live_jsonl_exists?(%{base | session_id: sid})
  end

  defp initial_state(args) do
    state_fs_path = Paths.state_fs_path_for(args.pod_id, args.cap_profile, args.opts)
    pod_dir = Paths.pod_dir_for(args.pod_id, args.opts)

    %{
      phase: :pending,
      conditions: MapSet.new(),
      pod_id: args.pod_id,
      issue_id: args.issue_id,
      session_id: resolve_session_id(args),
      started_at: DateTime.utc_now(),
      resume: Keyword.get(args.opts, :resume, false),
      cap_profile: args.cap_profile,
      env_vars: %{},
      pod_dir: pod_dir,
      state_fs_path: state_fs_path,
      last_error: nil,
      opts: args.opts,
      port: nil,
      submitted_result: nil,
      extract_retries: 0,
      last_result: nil,
      tmux_session: nil,
      liveness_sample: nil,
      skills_paths: []
    }
  end

  # For eligible remote-control pods, prefer an existing transcript over a captured
  # seed. Explicit resume options bypass this choice.
  #
  # A remote-control pod is a human's conversation (starfleet, an architect): the human may start
  # a new one inside it (`/clear`, a new session from the Desktop app), and THAT is the one they
  # mean when the pod comes back — not the slot's minted id. The most recent transcript holding a
  # real exchange is resumed, and its id becomes the pod's for the whole runtime (liveness, tool
  # wait). Nothing is renamed or removed: every earlier conversation stays in the pod's
  # `.claude/projects`, where the harness's own `/resume` lists it.
  defp maybe_slot_resume(base) do
    cond do
      base.resume or Keyword.has_key?(base.opts, :recall_seed_jsonl) ->
        base

      not LaunchSpec.remote_control?(base.cap_profile) ->
        base

      (latest = latest_conversation(base)) != nil ->
        %{base | resume: true, session_id: latest}

      live_jsonl_exists?(base) ->
        %{base | resume: true}

      true ->
        case SeedStore.slot_seed(base.session_id) do
          {:ok, seed} ->
            %{base | resume: true, opts: Keyword.put(base.opts, :recall_seed_jsonl, seed)}

          :none ->
            base
        end
    end
  end

  # The conversation the human is in, as a `<uuid>.jsonl` of the pod's cwd that holds a user or
  # assistant record (the launcher's own resumability test), or nil.
  #
  # The newest such transcript, unless Claude Code declared it continued in another session (a
  # `continued-in` record): the live session is then the END of that chain, not the file written
  # last — the continued session's old process may still append to it (its hook's
  # `queue-operation`s), which makes it the newest file long after the human left it. When the chain
  # breaks (a target that is not here, holds no exchange, or loops back), the newest transcript that
  # was never continued is taken. Each transcript is read at most once.
  defp latest_conversation(base) do
    cwd = LaunchSpec.pod_cwd(base.opts, base.cap_profile, base.pod_dir)
    dir = Path.join([base.pod_dir, ".claude", "projects", SeedStore.slugify(cwd)])

    newest_first =
      dir
      |> Path.join("*.jsonl")
      |> Path.wildcard()
      |> Enum.flat_map(&uuid_transcript/1)
      |> Enum.sort_by(fn {_id, mtime} -> mtime end, :desc)
      |> Enum.map(fn {id, _mtime} -> id end)

    case first_conversation(newest_first, dir) do
      nil ->
        nil

      {id, nil, _older} ->
        id

      {id, next, older} ->
        case chain_tip(dir, MapSet.new(newest_first), next, MapSet.new([id])) do
          {:tip, tip} -> tip
          {:broken, seen} -> newest_never_continued(older, dir, seen)
        end
    end
  end

  # The first transcript of `ids` holding an exchange: its id, the session it was continued in (or
  # nil), and the ids after it.
  defp first_conversation([], _dir), do: nil

  defp first_conversation([id | older], dir) do
    case transcript(dir, id) do
      {true, next} -> {id, next, older}
      {false, _} -> first_conversation(older, dir)
    end
  end

  defp chain_tip(dir, present, id, seen) do
    if MapSet.member?(seen, id) or not MapSet.member?(present, id) do
      {:broken, seen}
    else
      case transcript(dir, id) do
        {true, nil} -> {:tip, id}
        {true, next} -> chain_tip(dir, present, next, MapSet.put(seen, id))
        {false, _} -> {:broken, MapSet.put(seen, id)}
      end
    end
  end

  # Every id in `seen` was already read, and is continued or holds no exchange.
  defp newest_never_continued(ids, dir, seen) do
    Enum.find_value(ids, fn id ->
      if not MapSet.member?(seen, id) and transcript(dir, id) == {true, nil}, do: id
    end)
  end

  # One read of the transcript: whether it holds an exchange, and the session Claude Code continued
  # it in (nil when none). An unreadable transcript is neither.
  defp transcript(dir, id) do
    case File.read(Path.join(dir, id <> ".jsonl")) do
      {:ok, raw} -> {conversation?(raw), continued_in(raw)}
      {:error, _} -> {false, nil}
    end
  end

  defp conversation?(raw), do: String.contains?(raw, [~s("type":"user"), ~s("type":"assistant")])

  # `{"type":"continued-in",…,"continuedInSessionId":"<uuid>"}` — Claude Code's record, not ours
  # (observed in 2.1.327). The marker is searched in the raw bytes, and only the line that holds it
  # is decoded: a whole transcript runs to tens of MB. A line that is not such a record at its top
  # level, or whose target is not a session id, is ignored; the last valid one wins.
  defp continued_in(raw) do
    raw
    |> :binary.matches(~s("type":"continued-in"))
    |> Enum.flat_map(fn {pos, _len} -> continued_target(record_line(raw, pos)) end)
    |> List.last()
  end

  defp continued_target(line) do
    with {:ok, %{"type" => "continued-in"} = record} <- Jason.decode(line),
         {:ok, id} <- SessionId.cast(Map.get(record, "continuedInSessionId")) do
      [id]
    else
      _ -> []
    end
  end

  defp record_line(raw, pos) do
    from = line_start(raw, pos, 4096)

    to =
      case :binary.match(raw, "\n", scope: {pos, byte_size(raw) - pos}) do
        {nl, _} -> nl
        :nomatch -> byte_size(raw)
      end

    binary_part(raw, from, to - from)
  end

  defp line_start(raw, pos, window) do
    from = max(pos - window, 0)

    case :binary.matches(raw, "\n", scope: {from, pos - from}) do
      [] when from == 0 -> 0
      [] -> line_start(raw, pos, window * 2)
      newlines -> elem(List.last(newlines), 0) + 1
    end
  end

  defp uuid_transcript(path) do
    id = Path.basename(path, ".jsonl")

    with {:ok, ^id} <- SessionId.cast(id),
         {:ok, %File.Stat{mtime: mtime}} <- File.stat(path, time: :posix) do
      [{id, mtime}]
    else
      _ -> []
    end
  end

  defp live_jsonl_exists?(base) do
    cwd = LaunchSpec.pod_cwd(base.opts, base.cap_profile, base.pod_dir)

    [
      base.pod_dir,
      ".claude",
      "projects",
      SeedStore.slugify(cwd),
      "#{base.session_id}.jsonl"
    ]
    |> Path.join()
    |> File.exists?()
  end

  defp resolve_session_id(args) do
    case Keyword.get(args.opts, :session_id) do
      nil ->
        SessionMint.mint(args.cap_profile, args.opts)

      seed ->
        case SessionId.cast(seed) do
          {:ok, uuid} ->
            uuid

          {:error, :not_uuid_shaped} ->
            raise ArgumentError,
                  "Pod: explicit session_id #{inspect(seed)} is not a valid UUID — a recall/" <>
                    "boot seed must resume a real vendor session; refusing rather than posing a " <>
                    "non-reconstructible identity."
        end
    end
  end

  # The pod's place in the fleet's own section of the console: starfleet (role slot 0) first, the
  # fleet's own seat (`CapProfile.as_system_seat/1`) second, then the pods of the fleet's own
  # project; nil for every other pod. Read from the profile the pod runs, never from its UUID.
  defp fleet_rank(%CapProfile{} = cap, repo) do
    cond do
      CapProfile.catalogued?(cap) and CapProfile.role_index(cap) == 0 -> 0
      CapProfile.system_seat?(cap) -> 1
      is_binary(repo) and Fleet.Layout.system_repo?(repo, Fleet.Catalogue.bundled_name()) -> 2
      true -> nil
    end
  end

  defp cap_profile_name(%CapProfile{} = cap), do: CapProfile.name(cap)

  # ⚠ LA FICHE DU POD SE LIT SANS LUI PARLER. Pendant son lancement (clone du workspace, projection,
  # bwrap) le pod est dans un `:proceed` synchrone et ne repond a aucun `:info` : `list_pods`
  # l'attendait 5 s, le deck coupait a 2 s et affichait la fleet « NON MESUREE » a chaque spawn
  # (beta, 2026-10-04 : les deux coupures de 90 s de mesure tombent sur les deux spawns du log).
  # Posee dans la valeur de registre du pod — la ou les places de pool se lisent deja pour la meme
  # raison — a chaque entree d'etat, elle porte ce qui ne bouge qu'avec la phase.
  defp publish_card(state, data) do
    card = %{
      pod_id: data.pod_id,
      issue_id: Map.get(data, :issue_id),
      role: cap_profile_name(data.cap_profile),
      repo: Keyword.get(data.opts, :repo),
      project_slug: Keyword.get(data.opts, :project_slug),
      phase: state,
      session_id: Map.get(data, :session_id),
      tmux_session: Map.get(data, :tmux_session),
      launched_at: Map.get(data, :launched_at),
      # Same rule as the `:info` reply: the deck groups a launching pod by this card alone.
      fleet_rank: fleet_rank(data.cap_profile, Keyword.get(data.opts, :repo))
    }

    _ =
      Registry.update_value(Fleet.Spawner.Registry, data.pod_id, fn value ->
        Map.put(if(is_map(value), do: value, else: %{}), :card, card)
      end)

    :ok
  end

  defp profile_brief_kind(%CapProfile{} = cap), do: CapProfile.brief_kind(cap)

  defp cap_profile_containment(%CapProfile{} = cap), do: CapProfile.containment(cap)

  # Recovery snapshots need the state name reattached to the callback data.
  defp put_phase(data, phase), do: Map.put(data, :phase, phase)

  # The session's cost record, composed now and written later (CostLedger).
  defp record_session_end(data), do: CostLedger.session_end(CostLedger.context(data))

  defp cost_tick_action,
    do: {{:timeout, :cost_tick}, min(CostLedger.observe_ms(), CostLedger.interval_ms()), :tick}

  defp monotonic_ms, do: System.monotonic_time(:millisecond)

  defp transition_failed(data, reason) do
    Logger.warning("pod #{data.pod_id} failed: #{inspect(reason)}")

    # Early failures may have no transcript; checkpointing then has nothing to save.
    maybe_checkpoint_seed(data)
    :ok = record_session_end(data)
    clear_pod_task(data.pod_id)

    # A refusal met before the CLI started is recorded as such: the next attempt does not hold
    # the session responsible (`recover_from_snapshot/3`).
    data =
      data
      |> Map.put(:last_error, reason)
      |> Map.put(:failed_before_cli, Recovery.before_cli?(reason))

    StateFs.write_state_fs(put_phase(data, :failed))

    # Normalize terms before the raw JSON websocket edge while retaining diagnostic detail.
    {category, reason_detail} = Event.reason_fields(reason)

    Events.lossy_broadcast("pod.failed", %{
      "pod_id" => data.pod_id,
      "issue_id" => data.issue_id,
      "repo" => Keyword.get(data.opts, :repo),
      "reason" => category,
      "reason_detail" => reason_detail
    })

    {:stop, {:shutdown, reason}, data}
  end

  defp add_condition(data, condition) do
    Map.update!(data, :conditions, &MapSet.put(&1, condition))
  end

  defp remove_condition(data, condition) do
    Map.update!(data, :conditions, &MapSet.delete(&1, condition))
  end

  defp clear_pod_task(pod_id) do
    Fleet.TaskQueue.clear_for_pod(pod_id)
    :ok
  rescue
    e ->
      Logger.warning("pod #{pod_id} clear_for_pod failed (non-fatal): #{inspect(e)}")
      :ok
  catch
    :exit, reason ->
      Logger.warning("pod #{pod_id} clear_for_pod unavailable (non-fatal): #{inspect(reason)}")
      :ok
  end

  defp arm_result_deadline_actions(data) do
    if lifetime_scope(data.cap_profile) == "forever" do
      [{:state_timeout, :infinity, :result_deadline}, {{:timeout, :liveness}, :infinity, :tick}]
    else
      [
        {:state_timeout, Liveness.monitor_timeout_ms(data), :result_deadline},
        liveness_tick_action(data)
      ]
    end
  end

  defp liveness_tick_action(data),
    do: {{:timeout, :liveness}, Liveness.liveness_tick_ms(data), :tick}

  defp cancel_liveness_action, do: {{:timeout, :liveness}, :infinity, :tick}

  # Re-briefed pipes attribute completion to the current task rather than their spawn issue.
  defp adopt_task_issue_id(data, payload) do
    case payload[:issue_id] || payload["issue_id"] do
      t when is_binary(t) and t != "" -> %{data | issue_id: t}
      _ -> data
    end
  end

  defp schedule_kick_action(n, delay), do: {{:timeout, :kick}, delay, {:attempt, n}}

  defp schedule_extract_retry_action,
    do: {{:timeout, :extract_retry}, @extract_retry_delay_ms, :fire}

  defp cancel_kick_action, do: {{:timeout, :kick}, :infinity, {:attempt, 0}}

  defp schedule_capture_action(n, delay), do: {{:timeout, :capture_slot}, delay, {:attempt, n}}
  defp cancel_capture_action, do: {{:timeout, :capture_slot}, :infinity, {:attempt, 0}}

  defp capture_slot_first_delay_ms,
    do: Application.get_env(:lcars_fleet, :spawner_capture_slot_first_delay_ms, 5_000)

  defp capture_slot_retry_ms,
    do: Application.get_env(:lcars_fleet, :spawner_capture_slot_retry_ms, 5_000)

  defp capture_slot_max, do: Application.get_env(:lcars_fleet, :spawner_capture_slot_max, 20)

  defp safe_resolve_disallowed(cap_profile) do
    {:ok, CapProfile.with_resolved_disallowed_tools(cap_profile)}
  rescue
    e -> {:error, {:baseline_corrupt, Exception.message(e)}}
  end

  # Validate the resolved profile before writing it, even when boot-time validation
  # is disabled; overlays may change containment restrictions.
  defp gate_cap_profile(resolved) do
    case CapProfile.validate(resolved) do
      :ok -> :ok
      {:error, violations} -> {:error, {:cap_profile_invalid, violations}}
    end
  end

  # Compare disk sources at each spawn to report drift from the published image
  # without changing the image used by running pods.
  defp warn_on_image_drift do
    case SPBuilder.image_drift() do
      {:ok, []} ->
        :ok

      {:ok, drifted} ->
        Logger.warning(
          "SPBuilder.Image: #{length(drifted)} prompt source(s) DIVERGE from the published epoch — " <>
            "pods keep receiving the proven-good image, the disk no longer matches it " <>
            "(restart to open a new epoch): " <>
            Enum.map_join(drifted, ", ", fn {path, how} -> "#{path} (#{how})" end)
        )

      :unpublished ->
        :ok
    end
  end
end
