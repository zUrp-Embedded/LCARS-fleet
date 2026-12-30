defmodule Fleet.Pilot.IncidentConsumer do
  @moduledoc """
  Consumes Bus events whose events.yaml route has `action: incident`. The route
  supplies the operation, subject key, diagnostic fields and escalation kind.
  Recurrence routes note first and escalate later; immediate routes attempt an
  issue on the first occurrence, then use the registry's cooldown.

  This mailbox is separate from step completion. Production injects `offload_async/1`;
  without a `:runner`, registry calls run synchronously. Refused task admission falls
  back inline; task death is logged, without replay here.

  The brake takes a work ticket out of dispatch when the pods of ONE role on it
  exceed their result delay (`result_timeout`) for the third time. It counts per
  (repo, ticket, role), in this process: the role is read from the pod id
  (`Fleet.PodId.parse_role/2`), the ticket from `payload["issue_id"]`, so a PR judge
  counts for the PR's ticket. Neither the per-role recurrence signature nor the
  registry's outcome (cooldown, failed escalation) decides it: a timeout seen once
  on a ticket is chance, or a saturated host, and a looping ticket loops whatever
  the cooldown. Other failure reasons are not counted. The count resets when the
  brake fires and when a pod of that ticket and role completes (`pod.completed`); it
  does not survive a restart, which can only delay a brake.

  The default brake adds awaits-arch, posts a system comment naming the cause, the
  role, the count and the last pod, carrying `Fleet.Forge.Protocol.result_timeout_brake_marker/2`
  (the arch inbox's verdict), then attempts to clear in-flight. A failed comment does
  not undo the label; a failed label posts nothing. Returned errors are logged and
  exceptions rescued; injected callbacks and synchronous recording can still raise.

  Seams: `:subscribe` (default true), `:routing_fun` (Bus routing), `:record_fun`
  (record_or_escalate/4), `:escalate_fun` (escalate_gated/5), `:brake_fun`
  (default_brake/3, called with repo, ticket number and the brake detail) and
  `:runner` (a function accepting the work closure).
  """

  use GenServer
  require Logger

  alias Fleet.EventRouter.Bus

  # Separate from the completion pool; started by Pilot.Application.
  @task_supervisor Fleet.Pilot.IncidentConsumer.TaskSupervisor

  # Result timeouts of one role on one ticket before the brake fires (architect, 2026-11-14).
  @brake_threshold 3

  defstruct record_fun: nil,
            escalate_fun: nil,
            runner: nil,
            routing_fun: nil,
            brake_fun: nil,
            timeouts: %{}

  @typedoc "What the brake is told: the counted cause and the pod that tipped it."
  @type brake_detail :: %{
          reason: String.t(),
          role: String.t(),
          count: pos_integer(),
          pod_id: String.t()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {gs_opts, init_opts} = Keyword.split(opts, [:name])
    name = Keyword.get(gs_opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, init_opts, name: name)
  end

  @doc false
  @spec task_supervisor() :: module()
  def task_supervisor, do: @task_supervisor

  # Refused task admission runs inline; this does not guarantee recording succeeds.
  @doc false
  @spec offload_async((-> any())) ::
          {:ok, :inline | :offloaded} | {:error, :inline_crashed}
  def offload_async(fun) do
    Fleet.Pilot.Offload.async_or_inline(
      @task_supervisor,
      fun,
      {"IncidentConsumer", "incident NOT recorded"}
    )
  end

  @impl GenServer
  def init(opts) do
    if Keyword.get(opts, :subscribe, true), do: :ok = Bus.subscribe()

    state = %__MODULE__{
      record_fun:
        Keyword.get(opts, :record_fun, &Fleet.Pilot.IncidentRegistry.record_or_escalate/4),
      escalate_fun:
        Keyword.get(opts, :escalate_fun, &Fleet.Pilot.IncidentRegistry.escalate_gated/5),
      runner: Keyword.get(opts, :runner),
      brake_fun: Keyword.get(opts, :brake_fun, &__MODULE__.default_brake/3),
      # Inject the table in tests without mutating global published routing.
      routing_fun: Keyword.get(opts, :routing_fun, &Bus.event_routing/0)
    }

    {:ok, state}
  end

  @impl GenServer
  # Classification comes from routing data; unrelated events are ignored.
  def handle_info(%Fleet.Event{source: source, type: type, payload: p} = ev, state) do
    state = reset_on_completion(state, ev)

    state =
      case Map.get(state.routing_fun.(), {source, type}) do
        %{action: :incident, incident: inc} when is_map(p) ->
          handle_incident(state, inc, p, ev)

        _ ->
          state
      end

    {:noreply, state}
  end

  # Handle monitored task deaths before the catch-all so failures are logged.
  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    _ = Fleet.Pilot.Offload.handle_down(ref, pid, reason)
    {:noreply, state}
  end

  # Any other message (non-failure events we also see via the Bus, or non-Fleet.Event) → no-op.
  def handle_info(_other, state), do: {:noreply, state}

  # Missing or non-binary subjects are rejected: nil would collapse dedup keys.
  # Stable reason and variable diagnostic detail travel separately.
  defp handle_incident(state, inc, payload, ev) do
    case Map.get(payload, inc.subject) do
      subject when is_binary(subject) ->
        reg_opts =
          [
            reason_detail: payload["reason_detail"],
            correlation_id: ev.correlation_id
          ] ++
            if(inc.escalate_kind, do: [escalate_kind: inc.escalate_kind], else: []) ++
            for key <- inc.forward, do: {key, payload[Atom.to_string(key)]}

        # Hand-written routing seams may omit :gate; use the YAML recurrence default.
        case Map.get(inc, :gate, :recurrence) do
          :immediate ->
            escalate_immediate(state, inc, subject, payload["reason"], reg_opts)
            state

          _recurrence ->
            {brake, state} = count_timeout(state, inc.op, payload)
            record(state, inc.op, subject, payload["reason"], reg_opts, brake)
            state
        end

      _ ->
        Logger.warning(
          "IncidentConsumer: routed incident #{ev.type} carries no #{inspect(inc.subject)} " <>
            "subject — producer bug, NOT recorded (a nil subject would collapse the dedup signature)"
        )

        state
    end
  end

  # Immediate signatures use op:subject, without recurrence-key normalization.
  defp escalate_immediate(state, inc, subject, reason, reg_opts) do
    sig = "#{inc.op}:#{subject}"

    exec = fn ->
      case state.escalate_fun.(inc.escalate_kind, subject, reason, sig, reg_opts) do
        {:ok, number} ->
          Logger.warning(
            "IncidentConsumer: #{inc.op} #{subject} → sysadmin issue ##{number} " <>
              "(gate=immediate, 1re occurrence)"
          )

        {:suppressed, issue} ->
          Logger.debug(
            "IncidentConsumer: #{inc.op} #{subject} sous cooldown — l'issue ouverte " <>
              "#{inspect(issue)} porte l'alarme"
          )

        {:error, e} ->
          Logger.error(
            "IncidentConsumer: #{inc.op} #{subject} gate=immediate mais l'escalade a ECHOUE — " <>
              "AUCUNE issue sysadmin (forge down ?) : #{inspect(e)}"
          )
      end
    end

    (state.runner || (&run_sync/1)).(exec)
  end

  defp record(state, op, pod_id, reason, reg_opts, brake) do
    exec = fn ->
      try do
        log_outcome(state.record_fun.(op, pod_id, reason, reg_opts), op, pod_id, reason)
      after
        run_brake(state, brake)
      end
    end

    (state.runner || (&run_sync/1)).(exec)
  end

  defp log_outcome(outcome, op, pod_id, reason) do
    case outcome do
      :recorded ->
        Logger.info(
          "IncidentConsumer: #{op}.failed #{pod_id} → incident recorded (#{inspect(reason)})"
        )

      {:escalated, _} ->
        Logger.warning(
          "IncidentConsumer: #{op}.failed #{pod_id} RECURRENT → escalated (#{inspect(reason)})"
        )

      {:escalation_failed, e} ->
        Logger.error(
          "IncidentConsumer: #{op}.failed #{pod_id} RECURRENT but escalation FAILED — NO sysadmin " <>
            "issue created (forge down?): #{inspect(e)}"
        )

      {:recorded_volatile, e} ->
        Logger.error(
          "IncidentConsumer: #{op}.failed #{pod_id}: incident in MEMORY only — WAL write FAILED " <>
            "(#{inspect(e)}): NOT durable cross-session until the async forge sync absorbs it " <>
            "(a crash before the sync would lose the recurrence)"
        )

      {:record_failed, e} ->
        Logger.error(
          "IncidentConsumer: #{op}.failed #{pod_id}: incident NOT recorded (registry unavailable): #{inspect(e)}"
        )

      {:escalation_suppressed, issue} ->
        # Count/last_seen still advance under cooldown; log repeats at debug level.
        Logger.debug(
          "IncidentConsumer: #{op}.failed #{pod_id} recurrent under cooldown — noted, " <>
            "existing issue #{inspect(issue)} carries the alarm"
        )

      other ->
        Logger.warning(
          "IncidentConsumer: #{op}.failed #{pod_id} → unexpected outcome #{inspect(other)}"
        )
    end
  end

  defp run_brake(_state, nil), do: :ok

  defp run_brake(state, {repo, number, detail}), do: state.brake_fun.(repo, number, detail)

  # Restrict braking to pod result timeouts: other recurrent failures may be
  # recoverable through rework. A sysadmin issue alone does not stop redispatch.
  # Counted here, in the GenServer, before the work closure: concurrent closures
  # must not lose increments, and the brake must not wait on the registry.
  defp count_timeout(state, "pod", payload) do
    with true <- timeout_reason?(payload["reason"]),
         {:ok, {repo, number, role} = key} <- ticket_key(payload) do
      count = Map.get(state.timeouts, key, 0) + 1

      if count >= @brake_threshold do
        detail = %{
          reason: to_string(payload["reason"]),
          role: role,
          count: count,
          pod_id: payload["pod_id"]
        }

        {{repo, number, detail}, %{state | timeouts: Map.delete(state.timeouts, key)}}
      else
        Logger.info(
          "IncidentConsumer: result_timeout #{repo}##{number} (#{role}) " <>
            "#{count}/#{@brake_threshold} avant frein"
        )

        {nil, %{state | timeouts: Map.put(state.timeouts, key, count)}}
      end
    else
      _ -> {nil, state}
    end
  end

  defp count_timeout(state, _op, _payload), do: {nil, state}

  # A result rendered by a pod of that ticket and role ends the streak. The completion
  # payload names its repository under `repository.full_name` (CompletedPayload).
  defp reset_on_completion(state, %Fleet.Event{type: :"pod.completed", payload: p})
       when is_map(p) do
    repo =
      case p do
        %{"repository" => %{"full_name" => full_name}} -> full_name
        _ -> p["repo"]
      end

    case ticket_key(Map.put(p, "repo", repo)) do
      {:ok, key} -> %{state | timeouts: Map.delete(state.timeouts, key)}
      :error -> state
    end
  end

  defp reset_on_completion(state, _ev), do: state

  # An issue number needs its repository, and the role comes from the pod id.
  defp ticket_key(payload) do
    with repo when is_binary(repo) <- payload["repo"],
         pod_id when is_binary(pod_id) <- payload["pod_id"],
         issue_id when is_binary(issue_id) <- payload["issue_id"],
         {:ok, number} <- Fleet.Pilot.IssueId.parse(issue_id),
         {:ok, role} <- Fleet.PodId.parse_role(pod_id, repo) do
      {:ok, {repo, number, role}}
    else
      _ -> :error
    end
  end

  # Match the bus reason's textual category by substring.
  defp timeout_reason?(reason) when is_binary(reason) or is_atom(reason),
    do: to_string(reason) =~ "result_timeout"

  defp timeout_reason?(_), do: false

  @doc false
  # Returned errors and exceptions are logged; throws and exits are not caught.
  @spec default_brake(String.t(), integer(), brake_detail()) :: :ok
  @spec default_brake(String.t(), integer(), brake_detail(), module()) :: :ok
  # The brake callback is injectable at the consumer; its default uses Forge.Client.
  # Unlike MCP boundary indirection, another configurable client adds no boundary here.
  # The fourth argument, the forge client module, is a test seam.
  def default_brake(repo, number, detail, forge \\ Fleet.Forge.Client) do
    case forge.add_label(repo, number, Fleet.Labels.awaits_arch(), []) do
      {:ok, _} ->
        Logger.warning(
          "IncidentConsumer: FREIN — #{repo}##{number} sort du dispatch (#{detail.reason} " <>
            "x#{detail.count}, role #{detail.role}, dernier pod #{detail.pod_id}) : " <>
            "`#{Fleet.Labels.awaits_arch()}` pose, l'arch tranche"
        )

        post_brake_comment(forge, repo, number, detail)
        clear_in_flight(forge, repo, number)
        :ok

      {:error, e} ->
        Logger.error(
          "IncidentConsumer: FREIN NON POSE sur #{repo}##{number} (#{inspect(e)}) — le ticket " <>
            "reste dans la boucle de re-dispatch"
        )

        :ok
    end
  rescue
    e ->
      Logger.error("IncidentConsumer: FREIN a leve sur #{repo}##{number} : #{inspect(e)}")
      :ok
  end

  @doc false
  # The arch inbox shows this body as the ticket's verdict (`escalation_verdict/3`).
  @spec brake_comment(integer(), brake_detail()) :: String.t()
  def brake_comment(number, detail) do
    "**Système** — ⚠ Frein `#{detail.reason}` : les pods `#{detail.role}` de ce ticket ont " <>
      "dépassé leur délai de résultat #{detail.count} fois de suite (dernier pod : " <>
      "`#{detail.pod_id}`). Le ticket sort du dispatch : `#{Fleet.Labels.awaits_arch()}` est " <>
      "posé. Un délai dépassé peut venir du ticket (le pod tourne en rond) comme de l'hôte " <>
      "(mémoire saturée, pods tués) : lis le journal du dernier pod avant de relancer. Lever " <>
      "`#{Fleet.Labels.awaits_arch()}` remet le ticket au dispatch, compteur à zéro.\n\n" <>
      Fleet.Forge.Protocol.result_timeout_brake_marker(number, detail.role)
  end

  # System-authored: the incident has no role identity. Best effort, after the label.
  defp post_brake_comment(forge, repo, number, detail) do
    case forge.post_comment(repo, number, brake_comment(number, detail), []) do
      {:ok, _} ->
        :ok

      {:error, e} ->
        Logger.error(
          "IncidentConsumer: FREIN pose mais commentaire NON poste sur #{repo}##{number} " <>
            "(#{inspect(e)}) — l'arch verra le label sans sa cause"
        )
    end
  rescue
    e ->
      Logger.error(
        "IncidentConsumer: FREIN pose mais commentaire a leve sur #{repo}##{number} : " <>
          "#{inspect(e)}"
      )
  end

  # Clear in-flight after awaits-arch to avoid orphan-lock reconciliation.
  # This is best effort: a failed removal can leave both labels present.
  # Do not use StepRunCompleter.unlock: the incident has no locking-role identity.
  # Consequently its stopwatch is not stopped and no step.unlocked feed event is emitted.
  defp clear_in_flight(forge, repo, number) do
    case forge.remove_label(repo, number, Fleet.Labels.in_flight(), []) do
      {:ok, _} ->
        :ok

      {:error, e} ->
        Logger.error(
          "IncidentConsumer: FREIN pose mais `#{Fleet.Labels.in_flight()}` NON retire sur " <>
            "#{repo}##{number} (#{inspect(e)}) — le verrou orphelin sera repris par la " <>
            "reconciliation et le ticket re-dispatche malgre le frein"
        )

        :ok
    end
  end

  defp run_sync(fun), do: fun.()
end
