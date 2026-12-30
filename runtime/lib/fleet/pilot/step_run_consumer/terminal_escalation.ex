defmodule Fleet.Pilot.StepRunConsumer.TerminalEscalation do
  @moduledoc """
  Routes selected gate failures and blocked producers to the architect through await_arch.

  freeze_to_arch delegates execution to the consumer's run_completion closure. After
  await_arch returns ok, it offers/wakes the architect; an offload admission return
  does not itself confirm forge writes. The awaits-arch label excludes worker dispatch,
  and ArchWake/Poller provide further notification opportunities subject to their guards.

  kick_architect instead sends abandonment content after successful closure; a bare
  wake fallback loses that content. Both notification helpers rescue exceptions and
  exits, not throws. Their success is not proof the architect received or acted.

  terminal_escalate? selects policy categories, not proof of permanent failure:
  unreadable budgets/profiles can be repairable. Other errors propagate to their caller.
  This module is one member of the escalation family documented in Fleet.Pilot.
  """

  require Logger

  alias Fleet.Pilot.StepRunConsumer.BriefRedirect
  alias Fleet.Pilot.StepRunConsumer.Verdict
  alias Fleet.Workflow.ProducerWord

  defmodule Seams do
    @moduledoc """
    Forge completion and architect-notification dependencies for an escalation.
    """
    @enforce_keys [
      :repo,
      :step_run_completer,
      :completer_opts,
      :spawner,
      :task_queue,
      :run_completion
    ]
    defstruct [
      :repo,
      :step_run_completer,
      :completer_opts,
      :spawner,
      :task_queue,
      :run_completion
    ]

    @type t :: %__MODULE__{
            repo: String.t() | nil,
            step_run_completer: module(),
            completer_opts: keyword(),
            spawner: module(),
            task_queue: module(),
            run_completion: (String.t(), (-> term()) -> term())
          }
  end

  @doc """
  Whether an unwrapped producer result explicitly reports that it is blocked.
  """
  @spec blocked_flag?(term()) :: boolean()
  def blocked_flag?(m) when is_map(m), do: m["blocked"] == true
  def blocked_flag?(_), do: false

  @doc """
  Whether this error category is routed to human arbitration by the consumer.
  """
  @spec terminal_escalate?(term()) :: boolean()
  def terminal_escalate?({:rework_exhausted, _}), do: true
  def terminal_escalate?({:rework_budget_unreadable, _}), do: true
  def terminal_escalate?({:gate_fail_unsigned, _}), do: true
  def terminal_escalate?({:human_approval_required, _}), do: true

  def terminal_escalate?(:cap_profile_unloadable), do: true
  def terminal_escalate?(_), do: false

  @doc """
  Escalates a blocked producer with its summary as the human-facing reason. The reason is the
  producer's word to the architect: inside the completion closure, it is first archived in ops,
  word for word (`Fleet.Workflow.ProducerWord`, `Fleet.Layout.producer_block_ref/2`), authored by
  the producer's account and committed by the system; the escalation comment shows it and cites
  that version (`<ref> @ <commit>`). An archive that fails never stops the escalation: the comment
  shows the reason unarchived, and the log says so. `seams.completer_opts` may carry `:ops_root`
  and `:ops_commit_fun` (the archive's `:commit_fun`).
  """
  @spec escalate_blocked_producer(map(), pos_integer(), String.t(), Seams.t()) :: term()
  def escalate_blocked_producer(payload, n, role, %Seams{} = seams) do
    reason = Verdict.eng_summary(payload)

    seams.run_completion.(label(n, :blocked_dep), fn ->
      lead = blocked_lead(role, reason, archive_block(seams, n, role, reason))
      await_then_offer(arch_step_run(n, role, :blocked_dep, lead, seams, nil), seams)
    end)
  end

  defp blocked_lead(role, "", :none),
    do: "🚧 **#{role} BLOQUÉ** (dépendance/info manquante) — motif non fourni."

  defp blocked_lead(role, reason, {:ok, entry}),
    do:
      "🚧 **#{role} BLOQUÉ** (dépendance/info manquante) :\n\n#{reason}\n\n" <>
        "Motif archivé dans ops : #{ProducerWord.citation(entry)}"

  defp blocked_lead(role, reason, :not_archived),
    do:
      "🚧 **#{role} BLOQUÉ** (dépendance/info manquante) :\n\n#{reason}\n\n" <>
        "_Motif non archivé dans ops (l'archivage a échoué)._"

  # A blocking without a reason has nothing to archive. An archive that fails or raises never
  # stops the escalation: the architect still waits on the ticket, and the log says what is missing.
  defp archive_block(_seams, _n, _role, ""), do: :none

  defp archive_block(%Seams{} = seams, n, role, reason) do
    opts = seams.completer_opts

    archive_opts =
      opts
      |> Keyword.take([:ops_root])
      |> Fleet.Opts.maybe_put(:commit_fun, Keyword.get(opts, :ops_commit_fun))

    case ProducerWord.archive(seams.repo, :block, n, role, reason, archive_opts) do
      {:ok, _entry} = ok -> ok
      {:error, why} -> block_not_archived(seams.repo, n, role, why)
    end
  rescue
    e -> block_not_archived(seams.repo, n, role, {:raised, Exception.message(e)})
  catch
    kind, why -> block_not_archived(seams.repo, n, role, {kind, why})
  end

  defp block_not_archived(repo, n, role, why) do
    Logger.warning(
      "TerminalEscalation: #{repo}##{n} #{role} blocking reason NOT archived in ops " <>
        "(#{inspect(why)}) — the escalation shows it unarchived"
    )

    :not_archived
  end

  @doc """
  Escalates a terminal error with a reason-specific human message.
  """
  @spec escalate_terminal_error(term(), pos_integer(), String.t(), Seams.t()) :: term()
  def escalate_terminal_error(reason, n, role, %Seams{} = seams),
    do: freeze_to_arch(n, role, :terminal_error, terminal_error_message(reason, role), seams)

  @doc """
  Runs await_arch then offers/wakes after its ok result, within the supplied execution closure.
  Returns the runner's result, which may indicate offload admission rather than completion.
  `origin` names the judge that froze the ticket (`"step-judge"`, `"brief-judge"`), nil when no
  judge did (`StepRunCompleter.await_arch/2`).
  """
  # Decisions include atoms and verdict strings; preserve them in the completion data.
  @spec freeze_to_arch(
          pos_integer(),
          String.t(),
          atom() | String.t(),
          String.t(),
          Seams.t(),
          String.t() | nil
        ) :: term()
  def freeze_to_arch(n, role, decision, comment_body, %Seams{} = seams, origin \\ nil) do
    step_run = arch_step_run(n, role, decision, comment_body, seams, origin)

    seams.run_completion.(label(n, decision), fn -> await_then_offer(step_run, seams) end)
  end

  defp arch_step_run(n, role, decision, comment_body, %Seams{} = seams, origin) do
    step_run = %{
      repo: seams.repo,
      issue_number: n,
      role: role,
      decision: decision,
      comment_body: comment_body
    }

    if is_binary(origin), do: Map.put(step_run, :origin, origin), else: step_run
  end

  @doc """
  Hands a brief its judge sent back to the architect: a rewrite within
  `BriefRedirect.cap/0` redirects of its lineage, an escalation to the human beyond. The lineage
  is read on the forge inside the completion closure, off the consumer's process.
  """
  @spec send_back_brief(pos_integer(), String.t(), String.t(), Seams.t()) :: term()
  def send_back_brief(n, role, trace, %Seams{} = seams) do
    seams.run_completion.("##{n} (brief-redirect)", fn ->
      forge = Keyword.get(seams.completer_opts, :forge_client, Fleet.Forge.Client)
      forge_opts = Keyword.get(seams.completer_opts, :forge_opts, [])

      {decision, comment_body} =
        case BriefRedirect.route(forge, seams.repo, n, forge_opts) do
          {:rewrite, rank} -> {:brief_redirect, trace <> BriefRedirect.rank_line(rank)}
          {:escalate, why} -> {"redirect", BriefRedirect.escalation_lead(why) <> trace}
        end

      await_then_offer(
        %{
          repo: seams.repo,
          issue_number: n,
          role: role,
          decision: decision,
          comment_body: comment_body,
          origin: "brief-judge"
        },
        seams
      )
    end)
  end

  defp await_then_offer(%{issue_number: n, decision: decision} = step_run, %Seams{} = seams) do
    case seams.step_run_completer.await_arch(step_run, seams.completer_opts) do
      {:ok, _} = committed ->
        safe_offer_then_wake(seams, n, mandate_kind(decision))
        committed

      {:error, _} = failed ->
        failed
    end
  end

  defp mandate_kind(:brief_redirect), do: :brief_redirect
  defp mandate_kind(_decision), do: :escalation

  @doc """
  Offers and wakes the architect for an issue already frozen to it by another path. Never raises
  or exits: the Poller's net retries a lost offer.
  """
  @spec offer_arch(Seams.t(), pos_integer(), Fleet.Pilot.ArchWake.kind()) :: :ok
  def offer_arch(%Seams{} = seams, n, kind), do: safe_offer_then_wake(seams, n, kind)

  defp safe_offer_then_wake(%Seams{} = seams, n, kind) do
    _ =
      Fleet.Pilot.ArchWake.offer_then_wake(
        seams.task_queue,
        seams.spawner,
        {seams.repo, n, kind},
        "immediate"
      )

    :ok
  rescue
    e ->
      Logger.warning(
        "StepRunConsumer: immediate arch offer-then-wake raised #{inspect(e)} (non-blocking — " <>
          "label intact, Poller net retries)"
      )

      :ok
  catch
    :exit, reason ->
      Logger.warning(
        "StepRunConsumer: immediate arch offer-then-wake exited #{inspect(reason)} (non-blocking — " <>
          "label intact, Poller net retries)"
      )

      :ok
  end

  @doc """
  Notifies the project architect, or wakes without content if notify_pod is unavailable.

  Returned notify errors log at error level; the wake fallback logs non-ok returns.
  Exceptions and exits warn and return ok. Throws propagate; no notification replay occurs here.
  """
  @spec kick_architect(module(), String.t(), String.t()) :: :ok
  def kick_architect(spawner, repo, message),
    do: kick_pod(spawner, Fleet.Project.Architect.pod_id_for(repo), repo, message)

  @doc """
  `kick_architect/3` for a pod named directly — the org's lead (`Fleet.Project.Org.lead_pod_id/0`),
  told of an abandoned mandate. `about` names what the notice concerns, in the log.
  """
  @spec kick_pod(module(), String.t(), String.t(), String.t()) :: :ok
  def kick_pod(spawner, pod_id, about, message) do
    repo = about

    if Fleet.Opts.exported?(spawner, :notify_pod, 2) do
      # Terminal notification loss merits error level; do not hide a returned notify failure.
      case spawner.notify_pod(pod_id, message) do
        {:error, reason} ->
          Logger.error(
            "TerminalEscalation: architecte #{pod_id} (#{repo}) INJOIGNABLE (#{inspect(reason)}) " <>
              "— le verdict terminal n'a PAS ete remis et rien ne le rejoue ; l'incident reste " <>
              "dans le registre et l'issue forge, la notification est perdue"
          )

        _ ->
          :ok
      end

      :ok
    else
      case spawner.wake_pod(pod_id) do
        :ok ->
          :ok

        other ->
          Logger.warning(
            "StepRunConsumer: notify arch #{pod_id} → #{inspect(other)} (arch unreachable? the human restarts " <>
              "their session — the fleet does NOT reboot the arch; the closing comment remains)"
          )

          :ok
      end
    end
  rescue
    e ->
      Logger.warning("StepRunConsumer: notify arch raised #{inspect(e)} (non-blocking)")
      :ok
  catch
    # Do not let a notification exit invalidate an earlier closure.
    :exit, reason ->
      Logger.warning("StepRunConsumer: notify arch exited #{inspect(reason)} (non-blocking)")
      :ok
  end

  defp label(n, :blocked_dep), do: "##{n} (blocked)"
  defp label(n, :terminal_error), do: "##{n} (terminal-error)"
  defp label(n, _other), do: "##{n}"

  defp terminal_error_message({:rework_exhausted, %{step_runs: sr, budget: b}}, role) do
    "🛑 **Rework épuisé** (dernier producteur : `#{role}`) — #{sr}/#{b} step_runs signés, budget atteint.\n\n" <>
      "L'issue ne peut plus avancer seule (re-dispatch = re-échec). Corrige le brief ou la workflow_map, " <>
      "ou abandonne l'issue."
  end

  defp terminal_error_message({:rework_budget_unreadable, reason}, _role) do
    "🛑 **Budget de rework illisible** (`#{inspect(reason)}`) — on ne rebondit pas à l'aveugle (risque de " <>
      "boucle). Vérifie l'état forge de l'issue (comments `[step_run:…]`) puis relance ou abandonne."
  end

  defp terminal_error_message({:gate_fail_unsigned, reason}, role) do
    "🛑 **Échec de gate non comptabilisé** (step `#{role}`, `#{inspect(reason)}`) — impossible de signer ce " <>
      "run raté sur le compteur forge (écriture KO). On ne rebondit PAS sans le débiter (un rework non " <>
      "budgété peut boucler à l'infini). Vérifie l'accès en écriture à la forge puis relance ou abandonne."
  end

  defp terminal_error_message(:cap_profile_unloadable, role) do
    "🛑 **Cap-profile illisible** (rôle `#{role}`) — le profil a disparu/corrompu depuis le spawn : impossible " <>
      "de savoir si ce rôle PRODUIT du code ou juge. On ne devine PAS (un vrai producteur traité en juge " <>
      "perdrait son livrable). Répare le cap-profile canon du rôle puis relance."
  end

  defp terminal_error_message({:human_approval_required, _reason}, role) do
    "✋ **Aval humain requis** (step `#{role}`, gate `human_approval_required`) — le livrable attend TON " <>
      "approbation. Valide (relance le cycle) ou renvoie en correction. La fleet ne s'auto-approuve jamais."
  end
end
