defmodule Fleet.Pilot.StepRunConsumer do
  @moduledoc """
  Consumes pod.completed events, derives per-run context and delegates forge completion.
  GateEngine resolves intent; this GenServer applies verdicts, stores pending evaluations
  and chooses synchronous vs runner execution. It also handles evaluation results and
  architect-resolution metadata from work_item.completed.

  Payloads with any workflow_map_id key skip. Others need binary workspace/role and
  nonempty binary base_sha plus a parseable issue_id; this is not filesystem or SHA validation.
  Repository comes from the event (nested repository before bare repo), with configured
  repo/remote fallback. Event remote overrides only when an event repo is accepted.

  Gates may advance, rebound or summon an issue-keyed exception judge; undecidable
  does not imply a gatekeeper workflow step. Evaluation context lives in gate_evals
  with TTL/sweep. Broker metadata can reconstruct it after consumer loss, provided
  that metadata survives and the named card still loads. Reconstruction reloads the
  card using metadata repo/config fallback, not the resume payload's repo.

  CompletionOutbox writes before processing and deletes on ok, skip or escalation.
  With offload, ok may mean only Task admission: the entry is deleted before the
  eventual forge result. Replay is a boot message, not a periodic retry or a guarantee
  of beating orphan reclamation. Evaluation continuations are not journaled here.

  A producer whose mapped step has a gate that judges declared outputs is judged on a view of its
  delivered commit (view_fun, default `Fleet.Workflow.StepOutputs.view/3`; for a gate that cites
  the doc bound, bound_view_fun, default `Fleet.Workflow.DocBound.view/3`), taken in a task of the
  completion supervisor, never in the singleton; the completion resumes on the view's message,
  and the publication is then bound to the viewed commit. The view comes before publication: it
  lengthens the time between the end of the work item and the PR, when reclamation may already
  read the issue as orphaned. A view is taken once: taken again after reclamation, it could read
  the HEAD of the next run. A view or a publication the engine cannot take judges nothing and
  bills nothing: a passing cause is left to reclamation, three times in a row on an issue at most
  (the streak lives in this process, a taken delivery ends it); a lasting one, or the third,
  freezes the issue to the architect (`Fleet.Pilot.DeliveryUnavailable`, TerminalEscalation).
  Either way the journaled completion goes at once, as does a replay whose workspace is gone:
  replayed, it would view the HEAD of whatever ran since. A view refused on the pod's repository
  judges the outputs absent.
  `maybe_complete/2` takes no view: it judges what the payload carries.

  Seams include repo/remote, forge_client/forge_opts, role_emails (default ForgeIdentity),
  loader, deliverable/deliverable_mode_fun, completer, task_queue, spawner, wake_recovery and
  view_fun. subscribe defaults true. ops_root affects gate-trace pinning here, not all completer
  calls. escalate_fun reports stuck architect drains; gate_eval_ttl_ms/sweep_ms bound dated RAM
  contexts. step_run_runner nil runs synchronously; production injects offload_async. Arity 2
  carries death metadata, arity 1 does not. Offload can fall back inline; gates/resolution before
  the closure still run in the singleton, and may call the forge (markers, budget reads).
  """

  use GenServer
  require Logger

  alias Fleet.Event
  alias Fleet.EventRouter.Bus
  alias Fleet.Opts
  alias Fleet.Pilot.CompletionOutbox
  alias Fleet.Pilot.DeliveryUnavailable

  alias Fleet.Pilot.StepRunConsumer.GateEngine
  alias Fleet.Pilot.StepRunConsumer.GatekeeperEscalation
  alias Fleet.Pilot.StepRunConsumer.StepRunBuild
  alias Fleet.Pilot.StepRunConsumer.TerminalEscalation
  alias Fleet.Pilot.StepRunConsumer.Verdict
  alias Fleet.Shutdown.Quiesce
  alias Fleet.Workflow.Deliverable

  defstruct [
    :repo,
    :remote,
    :forge_opts,
    :role_emails,
    :step_run_completer,
    :forge_client,
    :loader,
    :deliverable,
    :deliverable_mode_fun,
    :task_queue,
    :spawner,
    :wake_recovery,
    :escalate_fun,
    :view_fun,
    :bound_view_fun,
    ops_root: nil,
    # The code faces' root, where a project's `.lcars.json` (its doc bound) is read.
    code_root: nil,
    # {repo, n} => engine unavailabilities in a row (view or publication), until a delivery goes.
    unavailable: %{},
    gate_evals: %{},
    gate_eval_ttl_ms: nil,
    gate_eval_sweep_ms: nil,
    step_run_runner: nil
  ]

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {gs_opts, init_opts} = Keyword.split(opts, [:name])
    name = Keyword.get(gs_opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, init_opts, name: name)
  end

  @step_run_task_supervisor Fleet.Pilot.StepRunTaskSupervisor
  @gate_eval_ttl_ms 7_200_000
  @gate_eval_sweep_ms 600_000

  @doc false
  @spec task_supervisor() :: module()
  def task_supervisor, do: @step_run_task_supervisor

  @doc """
  Counts live completion tasks for graceful shutdown. Returns `0` when the supervisor is absent and
  `:unknown` when a present supervisor cannot be queried. `CI-02`.
  """
  @spec inflight_completions() :: non_neg_integer() | :unknown
  def inflight_completions do
    if is_pid(Process.whereis(@step_run_task_supervisor)) do
      %{active: n} = DynamicSupervisor.count_children(@step_run_task_supervisor)
      n
    else
      0
    end
  rescue
    _ -> :unknown
  catch
    :exit, _ -> :unknown
  end

  @doc false
  @spec offload_async((-> any()), map()) ::
          {:ok, :inline | :offloaded} | {:error, :inline_crashed}
  def offload_async(fun, meta \\ %{}),
    do:
      Fleet.Pilot.Offload.async_or_inline(
        @step_run_task_supervisor,
        fun,
        {"StepRunConsumer", "completion lost", meta}
      )

  @impl GenServer
  def init(opts) do
    if Keyword.get(opts, :subscribe, true), do: :ok = Bus.subscribe()

    state = %__MODULE__{
      repo: Keyword.get(opts, :repo),
      remote: Keyword.get(opts, :remote),
      forge_opts: Keyword.get(opts, :forge_opts, []),
      role_emails: Keyword.get(opts, :role_emails, &default_role_emails/1),
      step_run_completer: Keyword.get(opts, :step_run_completer, Fleet.Pilot.StepRunCompleter),
      forge_client: Keyword.get(opts, :forge_client),
      loader: Keyword.get(opts, :loader, Fleet.Workflow.Loader),
      deliverable: Keyword.get(opts, :deliverable),
      # Role resolution needs both role and catalogue root when no effective mode travels in the payload.
      deliverable_mode_fun: Keyword.get(opts, :deliverable_mode_fun, &default_deliverable_mode/2),
      task_queue: Keyword.get(opts, :task_queue, Fleet.TaskQueue),
      spawner: Keyword.get(opts, :spawner, Fleet.Spawner),
      wake_recovery: Keyword.get(opts, :wake_recovery, &Fleet.Pilot.WakeRecovery.wake/3),
      escalate_fun:
        Keyword.get(opts, :escalate_fun, &Fleet.Pilot.IncidentRegistry.escalate_gated/5),
      # The view of a producer's delivered commit, for a gate that judges declared outputs.
      view_fun: Keyword.get(opts, :view_fun, &Fleet.Workflow.StepOutputs.view/3),
      # The view of a producer's delivered commit measured against its project's doc bound.
      bound_view_fun: Keyword.get(opts, :bound_view_fun, &Fleet.Workflow.DocBound.view/3),
      code_root: Keyword.get(opts, :code_root),
      gate_evals: %{},
      gate_eval_ttl_ms: Keyword.get(opts, :gate_eval_ttl_ms, @gate_eval_ttl_ms),
      gate_eval_sweep_ms: Keyword.get(opts, :gate_eval_sweep_ms, @gate_eval_sweep_ms),
      step_run_runner: Keyword.get(opts, :step_run_runner),
      ops_root: Keyword.get(opts, :ops_root)
    }

    Logger.info(
      "StepRunConsumer: start (MULTI-PROJECT: repo/remote per-step-run) " <>
        "fallback_repo=#{inspect(state.repo)} fallback_remote=#{inspect(state.remote)}"
    )

    Process.send_after(self(), :sweep_gate_evals, state.gate_eval_sweep_ms)

    # Defer replay until after init so boot does not wait on forge writes.
    # A self-message starts replay promptly but cannot guarantee completion before poller reclamation.
    if Keyword.get(opts, :replay_outbox, true), do: send(self(), :replay_completion_outbox)

    {:ok, state}
  end

  # Reprocess retained payloads; entries may already have partial or complete forge effects.
  @impl GenServer
  def handle_info(:replay_completion_outbox, state) do
    case CompletionOutbox.pending() do
      [] ->
        {:noreply, state}

      entries ->
        Logger.info(
          "StepRunConsumer: #{length(entries)} completion(s) DUE au demarrage — reprise " <>
            "(chaine idempotente : les etapes deja faites sautent, aucun run d'agent)"
        )

        Enum.reduce(entries, {:noreply, state}, fn payload, {:noreply, acc} ->
          handle_pod_completed(payload, acc)
        end)
    end
  end

  @impl GenServer
  def handle_info(%Event{source: :spawner, type: :"pod.completed", payload: p}, state) do
    Quiesce.busy(fn -> handle_pod_completed(p, state) end)
  end

  def handle_info({:delivery_view, p, job, result}, state) do
    Quiesce.busy(fn -> resume_with_view(p, job, result, state) end)
  end

  # The publication's word on the engine, sent back by its completion (the completer has logged
  # the unavailability and its kind), stamped with the time its run began.
  def handle_info({:delivery_unavailable, repo, n, role, reason, began}, state) do
    Quiesce.busy(fn ->
      transient? = Deliverable.transient_unavailability?(reason)
      run_state = if is_binary(repo), do: %{state | repo: repo}, else: state
      {:noreply, engine_unavailable(n, role, reason, transient?, run_state, began, state)}
    end)
  end

  # A delivery taken ends the streak; a run that began before it and fails later is not counted.
  def handle_info({:delivery_taken, repo, n, began}, state) do
    entry = %{streak: 0, at: System.monotonic_time(:millisecond), taken: began}
    {:noreply, %{state | unavailable: Map.put(state.unavailable, {repo, n}, entry)}}
  end

  def handle_info(
        %Event{source: :task_queue, type: :"work_item.completed", correlation_id: corr} =
          ev,
        state
      )
      when is_binary(corr) do
    if arch_escalation_resolved?(ev) do
      _ = drain_awaits_arch(ev, state)
      {:noreply, state}
    else
      resume_or_reconstruct(ev, corr, state)
    end
  end

  def handle_info(
        %Event{source: :task_queue, type: :"work_item.cleared", correlation_id: corr},
        state
      )
      when is_binary(corr) do
    case Map.pop(state.gate_evals, corr) do
      {nil, _} ->
        {:noreply, state}

      {_eval_ctx, gate_evals} ->
        Logger.info(
          "StepRunConsumer: eval mandate #{corr} cleared without a verdict — resume context released"
        )

        {:noreply, %{state | gate_evals: gate_evals}}
    end
  end

  def handle_info(:sweep_gate_evals, state) do
    Process.send_after(self(), :sweep_gate_evals, state.gate_eval_sweep_ms)

    now = System.monotonic_time(:millisecond)
    ttl = state.gate_eval_ttl_ms

    {kept, expired} =
      Enum.split_with(state.gate_evals, fn {_corr, ctx} -> fresh?(ctx, now, ttl) end)

    for {corr, _ctx} <- expired do
      Logger.warning(
        "StepRunConsumer: eval context #{corr} expired (no verdict within the eval TTL) — " <>
          "released; a late verdict would still resume via the broker metadata"
      )
    end

    # The streaks past their window count for nothing any more: they go with the expired evals.
    streaks = Map.reject(state.unavailable, fn {_key, entry} -> not recent?(entry, now) end)

    {:noreply, %{state | gate_evals: Map.new(kept), unavailable: streaks}}
  end

  def handle_info(%Event{}, state), do: {:noreply, state}

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case Fleet.Pilot.Offload.handle_down(ref, pid, reason) do
      {:handled, {:died, death_reason, %{pod_id: pod_id} = meta}}
      when is_binary(pod_id) and pod_id != "" ->
        emit_publish_lost(pod_id, death_reason, meta)

      _nominal_metaless_or_not_mine ->
        :ok
    end

    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp emit_publish_lost(pod_id, death_reason, meta) do
    _ =
      Bus.safe_emit(
        :workflow,
        :"deliverable.publish_lost",
        [
          pod_id: pod_id,
          correlation_id: meta |> Map.get(:issue) |> to_string(),
          payload: %{"reason" => death_reason |> inspect() |> String.slice(0, 200)}
        ],
        context: "StepRunConsumer: deliverable.publish_lost (completion task died, non-fatal)"
      )

    :ok
  end

  # Journal before processing. Returned journal errors allow completion to continue;
  # purge sees the runner's return, which may be admission rather than forge completion.
  # A producer whose gate judges declared outputs first needs a view of its delivered commit: the
  # view is taken off the singleton and the completion resumes when it comes back.
  # Only the engine sets payload["delivered"], from a view it took itself.
  defp handle_pod_completed(p, state) do
    p = Map.delete(p, "delivered")
    _ = journalise_completion(p)

    case view_job(p, state) do
      :none -> complete(p, state)
      {:view, job} -> start_view(p, job, state)
      {:gone, job} -> view_gone(p, job, state)
      {:unavailable, job, reason} -> view_unavailable(p, job, reason, state)
    end
  end

  defp complete(p, state) do
    outcome = maybe_complete(p, state)
    _ = purge_outbox(p, outcome)
    completion_reply(p, outcome, state)
  end

  # Only a producer's mapped worker step whose gate judges declared outputs is viewed
  # (GateEngine.judged_outputs/2); every other completion goes straight on.
  defp view_job(p, state) do
    with false <- Map.has_key?(p, "workflow_map_id"),
         true <- project_payload?(p),
         {:ok, n} <- parse_issue_number(p["issue_id"]),
         run_state = step_run_state(p, state),
         {:ok, true} <- producer?(p["role"], p, run_state),
         false <- blocked_producer?(p),
         {:ok, judged} <- judged_view(p, run_state) do
      job = Map.merge(%{n: n, repo: run_state.repo, workspace: p["workspace"]}, judged)

      cond do
        not File.dir?(job.workspace) ->
          {:gone, job}

        is_binary(run_state.remote) and run_state.remote != "" ->
          {:view, Map.put(job, :remote, run_state.remote)}

        true ->
          {:unavailable, job, {:options, {:remote, run_state.remote}}}
      end
    else
      _ -> :none
    end
  end

  # What the gate judges on the delivered commit: declared outputs (`patterns`), or the project's
  # doc bound (`bound`, read now — the declaration as `main` has it). A view is one or the other:
  # a forced-merge card declaring outputs is refused at publish (`Loader`); any other step citing
  # both is viewed for its outputs, and its bound fact stays false — fail-closed.
  defp judged_view(p, run_state) do
    seams = gate_seams(run_state)

    case GateEngine.judged_outputs(p, seams) do
      [_ | _] = patterns ->
        {:ok, %{patterns: patterns}}

      _ ->
        if GateEngine.judges_bound?(p, seams),
          do: {:ok, %{bound: read_doc_bound(run_state)}},
          else: :none
    end
  end

  defp read_doc_bound(run_state) do
    opts = if run_state.code_root, do: [code_root: run_state.code_root], else: []
    Fleet.Project.Declaration.doc_bound(run_state.repo, opts)
  end

  defp blocked_producer?(p),
    do: TerminalEscalation.blocked_flag?(Verdict.unwrap_worker_envelope(p["result"] || %{}))

  # The view runs in a task of the completion supervisor, never in the singleton: the pod decides
  # how long fetching its repository takes. The task counts as an in-flight completion for the
  # drain; a view lost with its node leaves the journaled completion to the next replay. Without
  # the supervisor it runs inline, said.
  defp start_view(p, job, state) do
    consumer = self()
    funs = {state.view_fun, state.bound_view_fun}

    # The view fetches the pod's workspace, as the publication does: it owns the ticket and the pod
    # while it runs (`Fleet.Pilot.CompletionsInFlight`), inline fallback included.
    run = fn ->
      view =
        Fleet.Pilot.CompletionsInFlight.track(job.repo, job.n, p["pod_id"], fn ->
          safe_view(funs, job)
        end)

      send(consumer, {:delivery_view, p, job, view})
    end

    case start_task(run) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "StepRunConsumer: view task NOT started (#{inspect(reason)}) — the view of " <>
            "#{job.repo}##{job.n} runs in the singleton"
        )

        run.()
    end

    {:noreply, state}
  end

  defp start_task(run) do
    Task.Supervisor.start_child(@step_run_task_supervisor, run)
  catch
    :exit, reason -> {:error, reason}
  end

  # A view that raises, or answers in another shape, is the engine's failure, never a verdict on
  # the pod.
  defp safe_view({view_fun, bound_view_fun}, job) do
    taken =
      case job do
        %{bound: bound} -> bound_view_fun.(job.workspace, job.remote, bound)
        %{patterns: patterns} -> view_fun.(job.workspace, job.remote, patterns)
      end

    case taken do
      {:ok, %{} = view} -> {:ok, view}
      {:error, _} = refused -> refused
      other -> {:error, {:delivery_unavailable, {:view_malformed, inspect(other, limit: 5)}}}
    end
  rescue
    e -> {:error, {:delivery_unavailable, {:view_raised, Exception.message(e)}}}
  catch
    kind, reason ->
      {:error, {:delivery_unavailable, {:view_raised, {kind, inspect(reason, limit: 5)}}}}
  end

  defp resume_with_view(p, _job, {:ok, view}, state),
    do: complete(Map.put(p, "delivered", view), state)

  defp resume_with_view(p, job, {:error, {:delivery_unavailable, reason}}, state),
    do: view_unavailable(p, job, reason, state)

  # What the pod's repository holds was refused: its outputs are judged absent, on its account.
  defp resume_with_view(p, job, {:error, reason}, state) do
    Logger.warning(
      "StepRunConsumer: the delivery of #{job.repo}##{job.n} was refused " <>
        "(#{DeliveryUnavailable.redacted(reason)}) — its declared outputs are judged absent"
    )

    complete(Map.put(p, "delivered", %{"error" => DeliveryUnavailable.kind(reason)}), state)
  end

  # The engine could not take the view: nothing is judged and nothing counts against the pod, and
  # the journaled completion goes in every case — replayed later, it would view the HEAD of
  # whatever ran since. Then as for a publication (`engine_unavailable/7`).
  defp view_unavailable(p, job, reason, state) do
    _ = CompletionOutbox.delete(p)

    transient? =
      DeliveryUnavailable.log("StepRunConsumer", "view of the delivery", job.repo, job.n, reason) ==
        :transient

    {:noreply,
     engine_unavailable(
       job.n,
       p["role"],
       reason,
       transient?,
       step_run_state(p, state),
       :current,
       state
     )}
  end

  @unavailable_streak 3
  # A streak older than this began before whatever happened since: it starts again.
  @streak_window_ms 6 * 3_600_000

  # The engine could not take n's delivery (its view or its publication; the pod's work is not in
  # question and its brake counts nothing). What may clear on its own is left to reclamation, which
  # dispatches the issue again once its lock is an orphan — @unavailable_streak times in a row at
  # most, within @streak_window_ms. What will not, or what did not clear in that many runs,
  # freezes the issue to the architect, the human's channel to the fleet: `lcars-awaits-arch`
  # stops dispatch instead of running pod after pod on a machine that cannot deliver. A freeze
  # that fails is logged by the completion runner and the issue follows reclamation (no notice
  # reaches the issue then: the engine's log says it).
  #
  # The streak lives in this process, the consumer of this node: a restart, or a message lost with
  # a consumer that died meanwhile, begins it again, still bounded. A completed run that went on
  # to rework, or a publication whose route failed after it, does not end it or ends it: what
  # ends it is complete_pr's `{:ok, _}`. The result of a run that began before the last delivery
  # taken (`began`, `:current` for the view, which belongs to the run under way) is not counted: a
  # slow run's late failure does not freeze an issue delivered since.
  defp engine_unavailable(n, role, reason, transient?, run_state, began, state) do
    key = {run_state.repo, n}
    now = System.monotonic_time(:millisecond)
    entry = Map.get(state.unavailable, key)

    if superseded?(entry, began) do
      state
    else
      streak = if recent?(entry, now), do: entry.streak + 1, else: 1
      count_or_freeze(key, streak, now, entry, {n, role, reason, transient?, run_state}, state)
    end
  end

  defp superseded?(%{taken: taken}, began) when is_integer(taken) and is_integer(began),
    do: began < taken

  defp superseded?(_entry, _began), do: false

  defp recent?(%{at: at}, now), do: now - at < @streak_window_ms
  defp recent?(nil, _now), do: false

  defp count_or_freeze(key, streak, now, entry, {n, role, reason, transient?, run_state}, state) do
    if transient? and streak < @unavailable_streak do
      kept = %{streak: streak, at: now, taken: entry && entry.taken}
      %{state | unavailable: Map.put(state.unavailable, key, kept)}
    else
      if transient?,
        do:
          Logger.error(
            "StepRunConsumer: #{inspect(run_state.repo)}##{n} — the engine could not take its " <>
              "delivery #{streak} times in a row (#{DeliveryUnavailable.redacted(reason)}): " <>
              "frozen to the architect rather than dispatched again"
          )

      _ =
        TerminalEscalation.freeze_to_arch(
          n,
          role,
          :delivery_unavailable,
          DeliveryUnavailable.body(reason),
          terminal_seams(run_state)
        )

      %{state | unavailable: Map.delete(state.unavailable, key)}
    end
  end

  # A journaled completion replayed after its pod's workspace went: nothing is left to view, and
  # judging nothing would bill the pod for the engine's delay. The issue follows reclamation.
  defp view_gone(p, job, state) do
    Logger.warning(
      "StepRunConsumer: completion of #{job.repo}##{job.n} dropped — its workspace " <>
        "#{job.workspace} is gone, nothing to view; the issue follows reclamation"
    )

    _ = CompletionOutbox.delete(p)
    {:noreply, state}
  end

  defp journalise_completion(p) do
    case CompletionOutbox.put(p) do
      {:ok, _key} ->
        :ok

      {:error, :no_work_item_id} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "StepRunConsumer: completion NON journalisee #{p["issue_id"]} (#{inspect(reason)}) — " <>
            "elle se deroule, mais une mort de la Task la perdrait (6-127)"
        )
    end
  end

  # Remove on ok/skip/escalate, retain returned errors. Offload ok purges before the Task
  # finishes; escalation also removes the original while its continuation lives in RAM/broker.
  defp purge_outbox(p, {:ok, _}), do: CompletionOutbox.delete(p)
  defp purge_outbox(p, {:skip, _}), do: CompletionOutbox.delete(p)
  defp purge_outbox(p, {:escalate, _, _}), do: CompletionOutbox.delete(p)
  # The engine could not take the publication: this process counts it and freezes when it must
  # (`engine_unavailable/7`); replayed, it would be counted again.
  defp purge_outbox(p, {:error, {:publish, {:delivery_unavailable, _}}}),
    do: CompletionOutbox.delete(p)

  defp purge_outbox(_p, _outcome), do: :ok

  defp completion_reply(_p, {:ok, _outcome}, state), do: {:noreply, state}

  defp completion_reply(p, {:escalate, corr, eval_ctx}, state) do
    Logger.info(
      "StepRunConsumer: gate→gatekeeper #{p["issue_id"]} step=#{eval_ctx.step} corr=#{inspect(corr)}"
    )

    eval_ctx = Map.put(eval_ctx, :stored_at, System.monotonic_time(:millisecond))

    {:noreply, %{state | gate_evals: Map.put(state.gate_evals, corr, eval_ctx)}}
  end

  defp completion_reply(p, {:skip, reason}, state) do
    Logger.debug("StepRunConsumer: skip #{p["issue_id"]} (#{inspect(reason)})")
    {:noreply, state}
  end

  defp completion_reply(p, {:error, reason}, state) do
    Logger.warning("StepRunConsumer: end-of-step-run FAIL #{p["issue_id"]}: #{inspect(reason)}")
    {:noreply, state}
  end

  # Undated contexts are retained.
  defp fresh?(%{stored_at: at}, now, ttl) when is_integer(at), do: now - at < ttl
  defp fresh?(_ctx, _now, _ttl), do: true

  defp do_resume_gate(eval_ctx, ev, corr, state) do
    case resume_gate(eval_ctx, ev.payload, step_run_state(eval_ctx.payload, state)) do
      {:ok, _outcome} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "StepRunConsumer: gate resume FAIL corr=#{inspect(corr)}: #{inspect(reason)}"
        )
    end
  end

  defp resume_or_reconstruct(ev, corr, state) do
    case Map.pop(state.gate_evals, corr) do
      {nil, _} ->
        case reconstruct_eval_ctx(ev.payload, state) do
          {:ok, eval_ctx} ->
            do_resume_gate(eval_ctx, ev, corr, state)
            {:noreply, state}

          :not_gate_eval ->
            {:noreply, state}
        end

      {eval_ctx, gate_evals} ->
        state = %{state | gate_evals: gate_evals}
        do_resume_gate(eval_ctx, ev, corr, state)
        {:noreply, state}
    end
  end

  defp arch_escalation_resolved?(%Event{payload: payload}) when is_map(payload) do
    meta = Map.get(payload, :metadata) || Map.get(payload, "metadata") || %{}
    is_map(meta) and Map.get(meta, "awaits_arch") == true
  end

  defp arch_escalation_resolved?(_), do: false

  # An abandoned MANDATE is its org's to re-issue (`Fleet.Pilot.ArchWake.owner/2`): the org's lead
  # is told, never the member's architect, which told to rewrite it would rewrite the org's norm.
  # Whoever cannot be told is the project's architect, as ever: the ticket is closed already, this
  # is news, not a gesture. Public for its witness: the abandon path's full fixture is the gate
  # test's, which is async.
  @doc false
  @spec abandon_notice(String.t(), pos_integer(), String.t(), String.t()) ::
          {{:architect, String.t()} | {:pod, String.t()}, String.t()}
  def abandon_notice(repo, n, trace, arch_trace) do
    case Fleet.Pilot.ArchWake.owner(repo, n) do
      {:ok, {:org, _meta}} ->
        org_abandon_notice(repo, n, trace)

      {:ok, _repo} ->
        {{:architect, repo}, arch_trace}

      # Its provenance unread: it may be the org's. Told, but never invited to rewrite it.
      :skip ->
        {{:architect, repo},
         "**Architecte** — brief ABANDONNÉ par le juge. " <>
           trace <>
           " (Non récupérable. Ce ticket est peut-être un MANDAT de ton org — sa provenance n'a pu " <>
           "être lue : ne le ré-émets pas toi-même, dis-le à ton humain.)"}
    end
  end

  defp org_abandon_notice(repo, n, trace) do
    notice =
      "**Org** — le MANDAT `#{repo}##{n}` a été ABANDONNÉ par le juge du membre. " <>
        trace <>
        " (Non récupérable ; ré-émets un mandat corrigé si besoin : `org_issue_create` vers " <>
        "`#{repo}`.)"

    case Fleet.Project.Org.lead_pod_id() do
      {:ok, pod_id} ->
        {{:pod, pod_id}, notice}

      # No lead resolves: the member's architect hears the news, never the invitation to rewrite.
      {:error, _} ->
        {{:architect, repo},
         "**Architecte** — un MANDAT de l'org (`#{repo}##{n}`) a été ABANDONNÉ par le juge. " <>
           trace <> " (Non récupérable. Ne le ré-émets pas toi-même : dis-le à ton humain.)"}
    end
  end

  defp kick_told(spawner, {{:architect, repo}, notice}),
    do: TerminalEscalation.kick_architect(spawner, repo, notice)

  defp kick_told(spawner, {{:pod, pod_id}, notice}),
    do: TerminalEscalation.kick_pod(spawner, pod_id, "org lead", notice)

  defp drain_awaits_arch(%Event{payload: payload}, state) do
    meta = Map.get(payload, :metadata) || Map.get(payload, "metadata") || %{}
    repo = Map.get(meta, "repo")
    number = Map.get(meta, "number")
    forge = state.forge_client || Fleet.Forge.Client

    if is_binary(repo) and is_integer(number) do
      case remove_await_labels(forge, repo, number, state.forge_opts) do
        {:ok, _} ->
          Logger.info(
            "StepRunConsumer: awaits-arch drained on #{repo}##{number} (arch resolved) → poller serves the next"
          )

        {:error, reason} ->
          # The label still blocks worker dispatch; report the failed drain through the incident seam.
          drain_failed(repo, number, {:remove_label_failed, reason}, state)
      end
    else
      # Without a valid target, only the incident path can name the failure.
      drain_failed(repo, number, {:metadata_incomplete, meta}, state)
    end

    :ok
  end

  # The wait's kind goes first: a kind left behind would mislabel the ticket's next wait.
  defp remove_await_labels(forge, repo, number, forge_opts) do
    with {:ok, _} <-
           forge.remove_label(repo, number, Fleet.Labels.awaits_arch_redirect(), forge_opts) do
      forge.remove_label(repo, number, Fleet.Labels.awaits_arch(), forge_opts)
    end
  end

  # Report a stuck drain with target-keyed gating; unknown targets share one signature.
  # The escalation result is ignored and exceptions propagate, so no durable incident is guaranteed.
  # Worker exclusion does not imply that ArchWake/Poller cannot re-offer the issue.
  defp drain_failed(repo, number, cause, state) do
    target = if is_binary(repo) and is_integer(number), do: "#{repo}##{number}", else: "unknown"

    Logger.error(
      "StepRunConsumer: awaits-arch NOT drained on #{target} (#{inspect(cause)}) — the label " <>
        "STAYS and the dispatcher skips every issue that carries it: this ticket has left the " <>
        "pipeline and no tick will re-offer it"
    )

    escalate = state.escalate_fun || (&Fleet.Pilot.IncidentRegistry.escalate_gated/5)

    _ =
      escalate.(
        :awaits_arch_stuck,
        target,
        cause,
        "awaits_arch_stuck:#{target}",
        state.forge_opts
      )

    :ok
  end

  defp reconstruct_eval_ctx(payload, state) when is_map(payload) do
    meta = Map.get(payload, :metadata) || Map.get(payload, "metadata") || %{}

    if is_map(meta) and meta["gate_eval"] == true do
      with rp when is_map(rp) <- meta["resume_payload"],
           workflow_map_name when is_binary(workflow_map_name) <- meta["workflow_map"],
           step when is_binary(step) <- meta["step"],
           role when is_binary(role) <- meta["resume_role"],
           n when is_integer(n) <- meta["resume_n"],
           {:ok, workflow_map} <- load_workflow_map(state, workflow_map_name, meta["repo"]) do
        {:ok, %{n: n, role: role, payload: rp, workflow_map: workflow_map, step: step}}
      else
        other ->
          Logger.warning(
            "StepRunConsumer: metadata gate_eval but eval_ctx reconstruction impossible " <>
              "(#{inspect(other)}) — verdict NOT resumed (fail-loud, no resume on truncated context)"
          )

          :not_gate_eval
      end
    else
      :not_gate_eval
    end
  end

  defp reconstruct_eval_ctx(_, _), do: :not_gate_eval

  @doc false
  @spec maybe_complete(map(), term()) ::
          {:ok, term()} | {:skip, term()} | {:escalate, term(), map()} | {:error, term()}
  def maybe_complete(payload, state) do
    cond do
      Map.has_key?(payload, "workflow_map_id") ->
        {:skip, :workflow_map_pod}

      not project_payload?(payload) ->
        {:skip, :no_project}

      true ->
        case parse_issue_number(payload["issue_id"]) do
          {:ok, n} -> run_step_run(payload, n, step_run_state(payload, state))
          :error -> {:skip, {:bad_issue_id, payload["issue_id"]}}
        end
    end
  end

  defp step_run_state(payload, state) do
    case GateEngine.payload_repo(payload) do
      repo when is_binary(repo) and repo != "" ->
        %{state | repo: repo, remote: payload["remote"] || state.remote}

      _ ->
        state
    end
  end

  defp run_step_run(payload, n, state) do
    role = payload["role"]

    case producer?(role, payload, state) do
      {:error, reason} ->
        TerminalEscalation.escalate_terminal_error(reason, n, role, terminal_seams(state))

      {:ok, is_producer?} ->
        run_step_run_classified(payload, n, role, is_producer?, state)
    end
  end

  # Only workflow_map_load_failed emits this draft; terminal categories also request architect action.
  defp gate_error(reason, n, role, state) do
    emit_workflow_map_failed_draft(reason, n, role)

    if TerminalEscalation.terminal_escalate?(reason),
      do: TerminalEscalation.escalate_terminal_error(reason, n, role, terminal_seams(state)),
      else: {:error, reason}
  end

  # A viewed producer carries payload["delivered"]: its gate judges the files of that commit, and
  # the publication pushes that commit or nothing (`expected_head`, StepRunBuild).
  defp run_step_run_classified(payload, n, role, is_producer?, state) do
    if is_producer? and blocked_producer?(payload) do
      TerminalEscalation.escalate_blocked_producer(payload, n, role, terminal_seams(state))
    else
      case GateEngine.resolve_next(payload, n, gate_seams(state), is_producer?) do
        {:error, reason} ->
          gate_error(reason, n, role, state)

        {:escalate, corr, eval_ctx} ->
          {:escalate, corr, eval_ctx}

        {:judge_verdict, decision, trace, ctx} ->
          # The judge wrote this trace: its account authors the archive. resume_gate's trace is
          # the gatekeeper's, filed under this judge's ref: it carries no author, so the system.
          apply_verdict(decision, trace, Map.put(ctx, :trace_author, ctx.role), state)

        {:ok, intent, {next_assignee, next_step}} ->
          complete_business_step_run(
            payload,
            n,
            role,
            %{
              intent: intent,
              next_assignee: next_assignee,
              next_step: next_step,
              comment_body: nil,
              judge_target: nil
            },
            state,
            is_producer?
          )
      end
    end
  end

  defp terminal_seams(state) do
    %TerminalEscalation.Seams{
      repo: state.repo,
      step_run_completer: state.step_run_completer,
      completer_opts: completer_opts(state),
      spawner: state.spawner,
      task_queue: state.task_queue,
      run_completion: fn label, fun -> run_completion(state, label, fun) end
    }
  end

  defp gate_seams(state) do
    %GateEngine.Seams{
      loader: state.loader,
      deliverable_mode_fun: state.deliverable_mode_fun,
      repo: state.repo,
      forge_opts: state.forge_opts,
      forge_client: state.forge_client,
      escalation: escalation_seams(state)
    }
  end

  defp completer_opts(state),
    do: [forge_opts: state.forge_opts] |> Opts.maybe_put(:forge_client, state.forge_client)

  defp run_completion(state, label, fun) when is_function(fun, 0),
    do: run_completion(state, label, %{}, fun)

  # A runner may return before exec completes; errors log inside the closure but do not
  # update the outbox there. Orphan reclamation re-dispatches work, not this saved result.
  defp run_completion(state, label, meta, fun) do
    exec = fn ->
      outcome = fun.()

      case outcome do
        {:error, reason} ->
          Logger.warning("StepRunConsumer: end-of-step-run FAIL #{label}: #{inspect(reason)}")

        _ ->
          Logger.info("StepRunConsumer: end-of-step-run #{label} → #{inspect(outcome)}")
      end

      outcome
    end

    case state.step_run_runner do
      nil -> run_sync(exec)
      runner when is_function(runner, 2) -> runner.(exec, meta)
      runner when is_function(runner, 1) -> runner.(exec)
    end
  end

  defp run_sync(fun), do: fun.()

  # The caller supplies a named route; execution/building is deferred together. The runner may
  # run it in a task: what the publication says of the engine comes back to this process, which
  # counts it (`engine_unavailable/7`), with the time the run began.
  defp complete_business_step_run(payload, n, role, route, state, producer?) do
    consumer = self()
    began = System.monotonic_time(:millisecond)

    # The completion owns its ticket and its pod while it runs (`CompletionsInFlight`): the result
    # is submitted, the task queue no longer counts it, and its publication still reads the pod's
    # workspace.
    run_completion(state, "##{n}", %{pod_id: payload["pod_id"], issue: n}, fn ->
      Fleet.Pilot.CompletionsInFlight.track(state.repo, n, payload["pod_id"], fn ->
        build_and_complete(payload, {n, role, route, producer?}, state, {consumer, began})
      end)
    end)
  end

  defp build_and_complete(payload, {n, role, route, producer?}, state, {consumer, began}) do
    case StepRunBuild.build(payload, n, role, route, build_seams(state), producer?) do
      {:error, _} = err ->
        err

      step_run when is_map(step_run) ->
        hc_opts = completer_opts(state) |> Opts.maybe_put(:deliverable, state.deliverable)

        step_run
        |> state.step_run_completer.complete_pr(hc_opts)
        |> tell_delivery(consumer, {state.repo, n, role, began})
        |> offer_if_frozen(n, state)
    end
  end

  defp tell_delivery(
         {:error, {:publish, {:delivery_unavailable, reason}}} = err,
         to,
         {repo, n, role, began}
       ) do
    send(to, {:delivery_unavailable, repo, n, role, reason, began})
    err
  end

  defp tell_delivery({:ok, _} = ok, to, {repo, n, _role, began}) do
    send(to, {:delivery_taken, repo, n, began})
    ok
  end

  defp tell_delivery(other, _to, _run), do: other

  # A juror's unreadable envelope froze its issue to the architect inside the completion.
  defp offer_if_frozen({:ok, :awaiting_arch} = frozen, n, state) do
    TerminalEscalation.offer_arch(terminal_seams(state), n, :escalation)
    frozen
  end

  defp offer_if_frozen(other, _n, _state), do: other

  defp build_seams(state) do
    %StepRunBuild.Seams{
      repo: state.repo,
      remote: state.remote,
      role_emails: state.role_emails,
      deliverable_mode_fun: state.deliverable_mode_fun,
      forge_client: state.forge_client,
      forge_opts: state.forge_opts
    }
  end

  defp producer?(role, payload, state),
    do:
      GateEngine.producer?(
        role,
        state.deliverable_mode_fun,
        payload["deliverable_mode"],
        GateEngine.catalogue_root(payload)
      )

  @doc false
  # Resolve each role in its event catalogue; nil uses the default image.
  # An unloadable profile must not silently reclassify a producer as a judge.
  @spec default_deliverable_mode(String.t(), Path.t() | nil) ::
          {:ok, String.t()} | {:error, :cap_profile_unloadable}
  def default_deliverable_mode(role, root \\ nil) do
    case Fleet.CapProfile.load(role, root) do
      {:ok, cap} ->
        {:ok, Fleet.CapProfile.deliverable_mode(cap)}

      other ->
        Logger.error(
          "StepRunConsumer: cap-profile for role #{inspect(role)} UNLOADABLE (#{inspect(other)}) — " <>
            "deliverable_mode UNRESOLVABLE → producer/judge classification FAILS LOUD (no silent judge " <>
            "reclassification, no unverified push). FIX the role's cap-profile."
        )

        {:error, :cap_profile_unloadable}
    end
  end

  defp escalation_seams(state) do
    %GatekeeperEscalation.Seams{
      task_queue: state.task_queue,
      spawner: state.spawner,
      repo: state.repo,
      forge: state.forge_client,
      forge_opts: state.forge_opts,
      wake_recovery: state.wake_recovery
    }
  end

  @doc false
  # Resumption returns the completion runner's open result contract.
  @spec resume_gate(map(), map(), term()) :: term()
  def resume_gate(
        %{n: _n, role: _role, payload: _payload, workflow_map: _workflow_map, step: _step} = ctx,
        raw_payload,
        state
      ) do
    result = Verdict.gate_result(raw_payload)

    # Preserve invalid_reason on the resumed path as well as direct gate decoding.
    {decision, invalid_reason} = Verdict.gate_decision_with_reason(result)
    trace = Verdict.verdict_comment("gatekeeper (juge d'exception §L441)", decision, result)
    apply_verdict(decision, trace, Map.put(ctx, :invalid_reason, invalid_reason), state)
  end

  defp apply_verdict(
         decision,
         trace,
         %{n: n, role: role, payload: payload, workflow_map: workflow_map, step: step} = ctx,
         state
       ) do
    # Gate traces use gate-verdicts, separate from deliverable verdicts for the same issue/role.
    # Long traces are archived and cited after their whole text; short ones remain inline.
    trace =
      Fleet.Workflow.Pinning.render(
        trace,
        [
          work_dir: verdict_work_dir(state),
          ref: Fleet.Layout.gate_verdict_ref(n, role),
          kind: "Verdict",
          label: "gate-verdict",
          repo: state.repo
        ] ++ trace_author(ctx, state)
      )

    case decision do
      "continue" ->
        # Reclassify on this shared direct/resume path, then use the same terminal intent rule:
        # producer -> review, nonproducer -> promote, next step -> advance.
        with {:ok, is_producer?} <- producer?(role, payload, state),
             {:ok, intent, {next_assignee, next_step}} <-
               GateEngine.advance_intent(workflow_map, step, is_producer?) do
          complete_business_step_run(
            payload,
            n,
            role,
            %{
              intent: intent,
              next_assignee: next_assignee,
              next_step: next_step,
              comment_body: trace,
              judge_target: Map.get(ctx, :judge_target)
            },
            state,
            is_producer?
          )
        end

      "abandon" ->
        arch_trace =
          "**Architecte** (auteur du brief) — brief ABANDONNÉ par le juge. " <>
            trace <> " (Non récupérable ; re-crée un brief corrigé si besoin.)"

        # Notify inside the closure only after successful close, even when runner admission returns early.
        close_with_trace(n, role, arch_trace, state, fn ->
          kick_told(state.spawner, abandon_notice(state.repo, n, trace, arch_trace))
        end)

      # Invalid envelope is a format failure, not an authored refusal. The live judge was already
      # refused at `submit_result` (MCP, up to its cap): what reaches here freezes to the architect.
      "halt_invalid" ->
        why = Map.get(ctx, :invalid_reason) || "enveloppe `gate-decision.json` invalide"

        TerminalEscalation.freeze_to_arch(
          n,
          role,
          "halt_invalid",
          trace <> "\n\nEnveloppe refusée : " <> why,
          terminal_seams(state),
          await_origin(ctx)
        )

      # A brief its judge sent back is the architect's to rewrite (within its lineage's cap).
      "redirect" when is_map_key(ctx, :judge_target) and ctx.judge_target == "brief" ->
        TerminalEscalation.send_back_brief(n, role, trace, terminal_seams(state))

      other ->
        # Freeze through the shared terminal path; avoid a second audit event for the same action.
        TerminalEscalation.freeze_to_arch(
          n,
          role,
          other,
          trace,
          terminal_seams(state),
          await_origin(ctx)
        )
    end
  end

  # Which judge froze the ticket, as the arbitration gesture reads it: the brief's judge answers
  # through the brief (`supersedes`), a step judge of the deliverable through an arbitration. A
  # context that does not say (a resumed gate) says nothing, and the gesture refuses in doubt.
  defp await_origin(%{judge_target: "brief"}), do: "brief-judge"
  defp await_origin(%{judge_target: _}), do: "step-judge"
  defp await_origin(_ctx), do: nil

  defp emit_workflow_map_failed_draft({:workflow_map_load_failed, name, msg}, n, role) do
    case Bus.safe_emit(
           :workflow,
           :"workflow_map.failed",
           [
             correlation_id: to_string(n),
             payload: %{
               "workflow_map" => name,
               "issue" => n,
               "role" => role,
               "reason" => to_string(msg),
               "producer" => "draft:step_run_consumer"
             }
           ],
           on_unregistered: :log
         ) do
      :ok ->
        :ok

      {:error, why} ->
        Logger.warning("StepRunConsumer: workflow_map.failed draft NOT emitted: #{inspect(why)}")
    end
  end

  defp emit_workflow_map_failed_draft(_other_reason, _n, _role), do: :ok

  # Only a trace its judge wrote names an author; any other gate trace stays the system's.
  defp trace_author(%{trace_author: role}, state),
    do: [author_role: Fleet.Workflow.OpsObjectSync.author_role(Map.get(state, :repo), role)]

  defp trace_author(_ctx, _state), do: []

  # Missing directory leaves trace inline; missing repo cannot name an ops worktree.
  # Directory absence alone does not establish onboarding history.
  defp verdict_work_dir(%{repo: repo, ops_root: ops_root}) when is_binary(repo) do
    dir = Path.join(ops_root || Fleet.Layout.ops_root(), Fleet.Layout.project_name(repo))
    if File.dir?(dir), do: dir
  end

  defp verdict_work_dir(_state) do
    Logger.warning(
      "StepRunConsumer: verdict NOT pinned — this event names no repo, so no ops face can be " <>
        "addressed (a producer defect, not a missing face); the trace posts inline"
    )

    nil
  end

  # `on_closed` runs inside the completion closure, only on `{:ok, _}` — whatever the runner.
  defp close_with_trace(n, role, trace, state, on_closed) when is_function(on_closed, 0) do
    step_run = %{
      repo: state.repo,
      issue_number: n,
      role: role,
      deliverable_opts: nil,
      step_run_sha: "gate-abandon",
      next_assignee: nil,
      # Declare retirement at the verdict site; do not infer it from a signature downstream.
      closure: :retired,
      comment_body: trace
    }

    run_completion(state, "##{n}", fn ->
      result = state.step_run_completer.complete(step_run, completer_opts(state))

      case result do
        {:ok, _} -> _ = on_closed.()
        _ -> :ok
      end

      result
    end)
  end

  # Reconstruction uses metadata repo, then configured fallback, to select the card catalogue.
  defp load_workflow_map(state, workflow_map_name, repo),
    do:
      Fleet.Pilot.WorkflowMapNav.safe_load(
        state.loader,
        workflow_map_name,
        Fleet.Workflow.Loader.card_opts_for_repo(repo || Map.get(state, :repo))
      )

  defp project_payload?(p) do
    is_binary(p["workspace"]) and is_binary(p["base_sha"]) and p["base_sha"] != "" and
      is_binary(p["role"])
  end

  @doc false
  @spec parse_issue_number(String.t()) :: {:ok, integer()} | :error
  defdelegate parse_issue_number(issue_id), to: Fleet.Pilot.IssueId, as: :parse

  defp default_role_emails(role) do
    case Fleet.Credentials.ForgeIdentity.for_role(role) do
      {:ok, id} ->
        # A native deliverable is the human's work: the human alone commits it.
        [id.author_email]

      {:error, reason} ->
        Logger.warning(
          "StepRunConsumer: forge identity unresolvable (role=#{role}): #{inspect(reason)} — " <>
            "allowed_emails=[] (the deliverable identity gate will reject the push, fail-closed)"
        )

        []
    end
  end
end
