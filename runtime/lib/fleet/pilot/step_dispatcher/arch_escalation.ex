defmodule Fleet.Pilot.StepDispatcher.ArchEscalation do
  @moduledoc """
  Writes PR-side escalations selected by review, publish and merge policy callers.
  Posts an explanatory decision-role comment, adds awaits-arch on the parent issue,
  then removes its in-flight label. Comment failures are logged; returned label errors
  become :escalation_incomplete. Unexpected exceptions can interrupt this sequence.

  Missing role credentials skip the comment without using system identity in its place;
  labels still use the supplied forge options. There is no separate comment-repair job.
  Once awaits-arch is visible to the poller, it suppresses this PR path, including a
  possible retry after in-flight removal failed. An error return alone schedules no retry.

  Keep this separate from StepRunCompleter.await_arch: that issue-side comment is the
  judge's verdict record, whereas this decision-role comment is explanatory. Both paths
  must report label failures. Fleet.Pilot documents the escalation layers.
  """

  require Logger

  @awaits_arch_label Fleet.Labels.awaits_arch()
  @in_flight_label Fleet.Labels.in_flight()

  defmodule Seams do
    @moduledoc """
    Narrow forge-write dependency boundary.
    """
    @enforce_keys [:forge, :repo, :forge_opts]
    defstruct [:forge, :repo, :forge_opts]

    @type t :: %__MODULE__{
            forge: module(),
            repo: String.t(),
            # Transport options; decision-role signing and dedup options are added for the comment.
            forge_opts: keyword()
          }
  end

  @doc """
  Escalates exhausted or unreadable rework budget supplied by the caller.
  Detail appears in the comment, not the dedup marker. Returns a rework-exhausted
  skip after successful label operations, :escalation_incomplete on returned label
  errors, or :not_fleet_branch when the parent issue cannot be parsed.
  """
  @spec escalate_rework(Seams.t(), integer(), String.t(), term()) ::
          {:skipped, term()} | {:error, term()}
  def escalate_rework(%Seams{} = seams, pr_number, head, detail) do
    with {:ok, issue_n} <- issue_of_branch_or_skip(head) do
      signature = Fleet.Forge.Protocol.rework_exhausted_marker(pr_number)

      body =
        "**Architecte** — ⚠ Rework non convergent sur la PR ##{pr_number} (issue ##{issue_n}) : le budget " <>
          "de rounds de review est épuisé (`#{inspect(detail)}`). Le producteur ne satisfait pas les juges. " <>
          "Reprends : re-cadre le brief, tranche le désaccord et renvoie la PR au producteur avec ta " <>
          "consigne (`pr_rework` : une reprise de plus, hors budget — une tête qui ne passe toujours " <>
          "pas te revient), ou ferme la PR. L'issue reste hors-dispatch " <>
          "tant que `lcars-awaits-arch` est posé.\n\n" <> signature

      case escalate_to_arch(seams, issue_n, signature, body) do
        :ok -> {:skipped, {:rework_exhausted_escalated, pr_number}}
        {:error, reason} -> {:error, {:escalation_incomplete, pr_number, reason}}
      end
    end
  end

  @doc """
  Escalates repeated publish failures with a separate marker from exhausted review
  rounds: failed publication creates no new judge verdict and cannot advance that budget.
  Uses the same comment and label sequence as the other escalations.
  """
  @spec escalate_publish_failures(Seams.t(), integer(), String.t(), map()) ::
          {:skipped, term()} | {:error, term()}
  def escalate_publish_failures(%Seams{} = seams, pr_number, head, detail) do
    with {:ok, issue_n} <- issue_of_branch_or_skip(head) do
      signature = "[publish-brake-escalation:pr-#{pr_number}]"

      body =
        "**Architecte** — ⚠ Frein publish : le livrable du producteur échoue à se publier en " <>
          "boucle sur la PR ##{pr_number} (issue ##{issue_n}) — #{inspect(detail)}. Le travail " <>
          "du pod n'atteint jamais la forge (les juges ne re-jugent donc jamais). Les marqueurs " <>
          "`[publish-fail:...]` de l'issue portent chaque échec avec sa raison. Reprends : lis le " <>
          "dernier échec (le diagnostic nomme HEAD et son parent), tranche, ou ferme la PR. " <>
          "L'issue reste hors-dispatch tant que `lcars-awaits-arch` est posé.\n\n" <> signature

      case escalate_to_arch(seams, issue_n, signature, body) do
        :ok -> {:skipped, {:publish_brake_escalated, pr_number}}
        {:error, reason} -> {:error, {:escalation_incomplete, pr_number, reason}}
      end
    end
  end

  @doc """
  Escalates the supplied merge, CI, provenance or arbitration cause on the parent issue.
  Reason text must preserve the caller's diagnosis without inventing a resolution attempt.
  Returns a merge-blocked skip after successful label operations, an incomplete-escalation
  error on returned label failures, or :not_fleet_branch. Keep these standard dispatch
  result shapes: the poller has no separate :escalated result branch.
  """
  @spec escalate_merge_blocked(
          Seams.t(),
          integer(),
          String.t(),
          atom() | tuple(),
          term(),
          keyword()
        ) ::
          {:skipped, term()} | {:error, term()}
  def escalate_merge_blocked(%Seams{} = seams, pr_number, head, class, reason, opts \\ []) do
    with {:ok, issue_n} <- issue_of_branch_or_skip(head) do
      signature =
        Fleet.Forge.Protocol.merge_blocked_marker(
          pr_number,
          class_slug(class),
          Keyword.get(opts, :episode)
        )

      # Match the suggested action to the cause; CI and provenance failures need no conflict work.
      body =
        "**Architecte** — ⚠ Merge bloqué sur la PR ##{pr_number} (issue ##{issue_n}) — " <>
          merge_blocked_cause(class, reason) <>
          merge_blocked_gesture(class, reason) <>
          " L'issue reste hors-dispatch tant que `lcars-awaits-arch` est posé.\n\n" <> signature

      case escalate_to_arch(seams, issue_n, signature, body) do
        :ok -> {:skipped, {:merge_blocked_escalated, pr_number}}
        {:error, reason} -> {:error, {:escalation_incomplete, pr_number, reason}}
      end
    end
  end

  @doc """
  Escalates a ticket in review whose fleet PR is assigned to other humans than the poller's:
  that poller does not list it, and must not take it (`Fleet.Pilot.Poller.ReviewVisibility`).
  `cause` names the PR's assignees and the poller's human. Nothing is reassigned; the same
  comment and label sequence as the other escalations. Its caller is the poller's repair, not
  the dispatch rail: the success is `{:ok, _}`, not a dispatch skip reason (`Fleet.Labels.wait_for/1`
  knows those).
  """
  @spec escalate_foreign_assignee(Seams.t(), integer(), String.t(), %{
          assignees: [String.t()],
          human: String.t()
        }) :: {:ok, term()} | {:skipped, :not_fleet_branch} | {:error, term()}
  def escalate_foreign_assignee(%Seams{} = seams, pr_number, head, cause) do
    with {:ok, issue_n} <- issue_of_branch_or_skip(head) do
      signature = "[foreign-assignee-escalation:pr-#{pr_number}]"
      others = Enum.map_join(cause.assignees, ", ", &"`#{&1}`")

      body =
        "**Architecte** — ⚠ La PR ##{pr_number} (issue ##{issue_n}) est en revue, mais assignée " <>
          "à #{others} et non à `#{cause.human}`, l'humain du poller de ce ticket. Ce poller ne " <>
          "liste que les PR assignées à son humain : aucun de ses juges ne part sur cette PR, et " <>
          "il ne la réassigne pas — ce serait prendre le travail d'un autre poller. Reprends : " <>
          "tranche avec ton humain à qui revient la PR, puis réassigne-la (ou rends le ticket à " <>
          "l'autre humain) et retire `lcars-awaits-arch`. L'issue reste hors-dispatch tant que " <>
          "`lcars-awaits-arch` est posé.\n\n" <> signature

      case escalate_to_arch(seams, issue_n, signature, body) do
        :ok -> {:ok, {:foreign_assignee_escalated, pr_number}}
        {:error, reason} -> {:error, {:escalation_incomplete, pr_number, reason}}
      end
    end
  end

  @doc """
  Escalates a review handoff the poller could not resume: a ticket in review whose fleet PR has
  no assignee, and whose jury, build stopwatch or assignment the forge keeps refusing
  (`Fleet.Pilot.Poller.ReviewVisibility`). `cause` names the step that failed (`kind`), the
  forge's last answer, the failed passes and the poller's human. The marker carries the kind: a
  failure of another step on the same PR is explained again rather than deduplicated. The same
  comment and label sequence as the other escalations; its caller is the poller's repair, so the
  success is `{:ok, _}`, as for `escalate_foreign_assignee/4`.
  """
  @spec escalate_review_handoff(Seams.t(), integer(), String.t(), %{
          kind: atom(),
          reason: term(),
          failures: pos_integer(),
          human: String.t()
        }) :: {:ok, term()} | {:skipped, :not_fleet_branch} | {:error, term()}
  def escalate_review_handoff(%Seams{} = seams, pr_number, head, cause) do
    with {:ok, issue_n} <- issue_of_branch_or_skip(head) do
      signature = "[review-handoff-escalation:pr-#{pr_number}:#{cause.kind}]"

      body =
        "**Architecte** — ⚠ La PR ##{pr_number} (issue ##{issue_n}) est en revue SANS assigné, et " <>
          "le poller n'arrive pas à reprendre sa remise en revue : #{handoff_step(cause.kind)} " <>
          "échoue à chaque passe (#{cause.failures} échecs de suite, dernière réponse de la " <>
          "forge : `#{inspect(cause.reason, limit: 8, printable_limit: 300)}`). Tant qu'elle n'est " <>
          "pas assignée à `#{cause.human}`, ce poller ne la liste pas : aucun de ses juges ne " <>
          "part. Reprends : fais lever la cause côté forge (le jeton de la fleet, ses droits sur " <>
          "le dépôt, le compte du juré ou de l'humain), puis retire `lcars-awaits-arch` — le " <>
          "poller reprend alors lui-même la remise en revue (jury complété, chrono du build " <>
          "arrêté, PR assignée). L'issue reste hors-dispatch tant que `lcars-awaits-arch` est " <>
          "posé.\n\n" <> signature

      case escalate_to_arch(seams, issue_n, signature, body) do
        :ok -> {:ok, {:review_handoff_escalated, pr_number}}
        {:error, reason} -> {:error, {:escalation_incomplete, pr_number, reason}}
      end
    end
  end

  defp handoff_step(:request_review), do: "la demande de revue des jurés manquants"
  defp handoff_step(:review_state), do: "la lecture du jury de la PR"
  defp handoff_step(:stop_stopwatch), do: "l'arrêt du chrono du build"
  defp handoff_step(:assign), do: "l'assignation de la PR"
  defp handoff_step(other), do: "l'étape `#{other}`"

  # The marker's class: the cause, so that an escalation of another cause on the same PR is
  # explained again rather than deduplicated.
  defp class_slug(class) when is_atom(class), do: Atom.to_string(class)

  defp class_slug({kind, sub}) when is_atom(kind) and is_atom(sub),
    do: "#{kind}-#{sub}"

  defp class_slug(_class), do: "other"

  # Say what the passes of THIS conflict did, and what the PR's earlier conflicts did: a pass is
  # open while the head lacks the base it was sent to integrate (ConflictLadder's ledger).
  defp merge_blocked_cause(:conflict, {:conflict_rework_exhausted, ledger, detail}),
    do:
      "conflit git avec `#{ledger.branch}`, et ce conflit-ci ne converge pas : #{ledger.rework} " <>
        "passe(s) du producteur et #{ledger.chief} du chief ont tourné dessus, et la tête de la PR " <>
        "ne contient toujours pas la base qu'elles devaient intégrer ; " <>
        chief_detail(detail) <> "." <> earlier_conflicts(ledger)

  defp merge_blocked_cause(:conflict, {:conflict_ceiling, ledger, ceiling}),
    do:
      "conflit git avec `#{ledger.branch}`, et la PR a atteint son plafond : elle a déjà résolu " <>
        "#{ledger.episodes} conflit(s) (plafond #{ceiling})#{legacy_note(ledger)}, et " <>
        "`#{ledger.branch}` l'a rattrapée après chacun. Elle touche des lignes que ses briques " <>
        "sœurs touchent aussi, et ne passe pas ses juges avant qu'une autre atterrisse : la fleet " <>
        "n'ouvre pas une résolution de plus."

  defp merge_blocked_cause(:conflict, {:conflict_budget_unreadable, why}),
    do:
      "conflit git, et le budget de rework-conflit est ILLISIBLE sur la forge " <>
        "(`#{inspect(why)}`) → le rail ne peut pas borner une passe de plus."

  defp merge_blocked_cause(:conflict, _reason),
    do:
      "conflit git (les deux côtés touchent les mêmes lignes) → le merge automatique est impossible, résolution manuelle requise."

  # A forge read that failed is a NAMED cause, not « non classifié ».
  defp merge_blocked_cause(:rerequest_read_failed, why),
    do:
      "la liste des juges re-demandés est ILLISIBLE sur la forge (`#{inspect(why)}`) → le rail " <>
        "ne sait pas qui re-convoquer. Relis la PR et re-demande la review toi-même."

  defp merge_blocked_cause(:policy, _reason),
    do:
      "blocage de branch-protection non levable mécaniquement (commits signés requis, ou une approbation manquante hors re-request) → à débloquer manuellement."

  # The merge call got no answer (`Remediation.route_merge_failure/4`, `{:transport, _}`): its
  # outcome is unknown, the base did not hold the head when it was read — never a protection block.
  defp merge_blocked_cause(:merge_unanswered, %{exception: exception} = facts),
    do:
      "#{unanswered(exception, facts.timeout_ms)} La forge a pu écrire la fusion après coup " <>
        "(asterion PR #80, cyclops PR #649) : la PR se lisait `merged: false`, et la tête de la " <>
        "PR n'était pas dans #{base_name(facts)} quand le rail l'a lue. Rien n'a été conclu de " <>
        "la réponse manquante : la forge n'a rien refusé, elle n'a pas répondu."

  # The base holds the head, the marking was refused (`MergeAndPromote`): the forge's answer as is.
  defp merge_blocked_cause(:merged_unmarked, facts),
    do:
      "la base porte la tête, la PR ne peut pas être marquée fusionnée : " <>
        "`#{inspect(facts.refusal)}`. La tête `#{String.slice(facts.head_sha, 0, 12)}` est dans " <>
        "l'historique de `#{facts.base_ref}` (`#{facts.base_sha}`) — la fusion a eu lieu — " <>
        "mais la PR se lit toujours `merged: false`, et la forge a refusé le marquage " <>
        "`manually-merged`."

  # A favorable jury with policy-rejected findings needs arbitration, not an invented Git conflict.
  defp merge_blocked_cause(:verdict_gray_zone, reason),
    do:
      "zone grise du verdict — le jury a rendu un AVIS FAVORABLE, la courbe de tolérance de la " <>
        "carte refuse sur " <>
        "les findings rendus par ces mêmes juges, et #{gray_zone_detail(reason)} Aucun conflit " <>
        "git, aucun refus de juge : c'est un arbitrage qui manque, et il te revient."

  # Pending CI is an infrastructure diagnosis, not a failed merge or disputed verdict.
  defp merge_blocked_cause(:ci_stalled, reason),
    do:
      "la CI est PENDANTE au-delà de la borne (#{reason}) → aucun verdict ne viendra tant qu'un " <>
        "runner ne sert pas ce label. Aucun conflit à résoudre, rien à arbitrer : vérifie le runner et ses " <>
        "labels, ou le `runs-on:` du workflow."

  # The gate's own classes (`CiGate.decide/4` → `Remediation.ci_stalled/5`), each with its gesture.
  # `message` is the gate's sentence, already naming the label, the delay or the missing workflow.
  defp merge_blocked_cause({:ci_stalled, :unclaimed}, message),
    do:
      "la CI est BLOQUÉE — #{message} Aucun verdict ne viendra tant qu'un runner ne sert pas " <>
        "ce label. Aucun conflit à résoudre, rien à arbitrer : vérifie le runner et ses labels, ou le " <>
        "`runs-on:` du workflow."

  defp merge_blocked_cause({:ci_stalled, _state}, message),
    do: merge_blocked_cause(:ci_stalled, message)

  defp merge_blocked_cause({:ci_impossible, :no_workflow}, message),
    do:
      "la CI est IMPOSSIBLE sur cette PR — #{message} Aucun workflow ne peut rendre de verdict : " <>
        "ajoute ou répare le rail CI du projet (`project_reset_ci_rail`). Aucun conflit à résoudre."

  defp merge_blocked_cause(:ci_red_loop, message),
    do:
      "la CI est ROUGE sur deux têtes successives — #{message} Le producteur n'arrive pas à la " <>
        "remettre au vert : reprends le rail, renvoie la PR au producteur avec ta consigne " <>
        "(`pr_rework` : sa reprise intègre d'abord la base), ou re-cadre le ticket. " <>
        park_hint() <> " Aucun conflit à résoudre."

  # The head was re-run once, then reworked, and came back unchanged and still red: the producer has
  # nothing to fix, or cannot see it (cyclops#177, 2026-10-18 — a flaky job; its `ci_trial` was green).
  defp merge_blocked_cause(:ci_red_unchanged, message),
    do:
      "la CI reste ROUGE sur une tête que le producteur a rendue SANS la changer — #{message} Ses " <>
        "jobs en échec ont déjà été relancés une fois, puis le producteur a repris : il n'a rien " <>
        "corrigé, ou ne voit pas le rouge (un essai `ci_trial` n'écrit aucun statut sur la PR). " <>
        "Lis le job rouge (`project_ci_runs`, `project_ci_log`) : un test instable se corrige ou " <>
        "se met de côté dans le projet, un vrai rouge se renvoie au producteur avec ta consigne " <>
        "(`pr_rework` : sa reprise intègre d'abord la base — un correctif déjà fusionné y entre). " <>
        "Un rouge venu de " <>
        "l'extérieur (un service tiers en panne) se relance par `project_ci_rerun` sur le run " <>
        "`pull_request` de la PR, une fois le service revenu — relance AVANT de lever le mandat : " <>
        "levé sur la même tête toujours rouge, il te revient au tour suivant. " <>
        park_hint() <> " Aucun conflit à résoudre."

  # An infrastructure red (`Remediation.CiInfra`): its paced re-runs are spent, or the forge
  # refused one. No producer was sent — the architect re-runs once the service answers, or
  # reclassifies.
  defp merge_blocked_cause(:ci_red_infra, %{} = red),
    do:
      "la CI reste ROUGE sur #{red.sha8} pour une cause d'INFRASTRUCTURE externe : le " <>
        "journal du job `#{red.job}` (run #{Enum.map_join(red.run_ids, ", ", &"##{&1}")}) " <>
        "finit sur `#{red.signature}`. #{infra_reruns(red)} Aucun producteur n'a été " <>
        "envoyé : il n'aurait rien à corriger. Conduite : vérifie que le service répond " <>
        "(miroir, PPA, forge, réseau), puis relance les jobs en échec par `project_ci_rerun` " <>
        "sur le run `pull_request` de la PR — relance AVANT de lever le mandat : levé sur la " <>
        "même tête toujours rouge, il te revient au tour suivant. Si la lecture est fausse " <>
        "(la signature est là, mais le rouge vient du code ou d'un test), renvoie la PR au " <>
        "producteur avec le job rouge à corriger (`pr_rework`, ta consigne dans son ordre), ou " <>
        "re-cadre le ticket. " <>
        park_hint() <> " Aucun conflit à résoudre."

  # Provenance refusal requires intervention rather than repeating the same failed seal.
  defp merge_blocked_cause(:provenance_incoherent, reason),
    do:
      "la PROVENANCE de la brique est INCOHÉRENTE (`#{inspect(reason)}`) → le mur déterministe " <>
        "refuse le merge tant que l'attestation ment sur la brique. Aucun conflit git : relis le " <>
        "statement `refs/lcars/provenance/<sha>` et la base du livrable, puis re-cadre ou fais " <>
        "re-livrer."

  defp merge_blocked_cause(:off_limits, path),
    do:
      "la PR change `#{path}`, que l'org dont ce projet est membre DÉTIENT → le mur du merge la " <>
        "refuse : seul un mandat de l'org change ce chemin. Aucun conflit git : fais re-livrer sans " <>
        "ce changement, ou demande-le à l'org."

  # The doc card's forced merge, refused by the runtime's own checks (`ReviewLifecycle.DocMerge`):
  # `message` names the cause — the bound, the head, the diff. Nothing was sent to the forge.
  defp merge_blocked_cause(class, message)
       when class in [
              :doc_bound_outside,
              :doc_head_moved,
              :doc_bound_absent,
              :doc_bound_unverifiable
            ],
       do:
         "carte doc, merge forcé REFUSÉ par le runtime — #{message}. Aucune requête de merge n'a " <>
           "été envoyée. Un diff hors borne est un ticket de code (re-cadre avec `supersedes`) ; une " <>
           "borne absente est l'affaire de l'humain du projet (`doc_bound` de son `.lcars.json`, à " <>
           "défaut celle de son catalogue) ; " <>
           "une tête déplacée se relit sur la PR avant de lever le mandat."

  # The doc card's forced merge, sent pinned to the verified head and refused by the forge: the
  # head moved after the runtime's last read (`head_commit_id`, Gitea 409, measure Q7). Nothing
  # was merged; the PR reads `mergeable: false` while the forge recomputes — not a git conflict.
  defp merge_blocked_cause(:doc_head_refused_by_forge, message),
    do:
      "carte doc, merge forcé REFUSÉ par la forge — #{message}. Rien n'a été fusionné, et ce " <>
        "n'est pas un conflit git : la tête poussée après la vérification n'a été jugée ni sur sa " <>
        "CI ni sur sa borne. Relis-la sur la PR avant de lever le mandat."

  defp merge_blocked_cause(_unknown, reason),
    do:
      "échec de merge non classifié par le système (`#{inspect(reason)}`) → à trancher manuellement."

  defp unanswered(%{reason: :timeout}, ms),
    do:
      "délai dépassé sur la fusion : `POST …/merge` sans réponse de la forge en " <>
        "#{seconds(ms)} s (le délai de réception de l'appel de fusion)."

  defp unanswered(exception, _ms),
    do:
      "erreur de transport sur la fusion, issue inconnue : `POST …/merge` sans réponse " <>
        "(`#{inspect(exception)}`)."

  defp seconds(ms), do: div(ms, 1000)

  defp base_name(%{base: base}) when is_binary(base), do: "`#{base}`"
  defp base_name(_facts), do: "la base"

  defp infra_reruns(%{reruns: n, refused: nil}),
    do:
      "Ses jobs en échec ont déjà été relancés #{n} fois, à distance, et retombent sur la " <>
        "même panne."

  defp infra_reruns(%{reruns: n, refused: why}),
    do:
      "Ses jobs en échec ont été relancés #{n} fois, puis la forge a REFUSÉ la relance " <>
        "suivante (`#{inspect(why)}`)."

  # The CI-red escalations park behind an open blocker (`Remediation.ci_red_rework/4`): the
  # architect's gesture for a red whose fix lives in another ticket.
  defp park_hint,
    do:
      "Si le correctif vit dans un autre ticket, pose la dépendance de ce ticket vers le ticket " <>
        "correcteur (`dependency_add`, `number` = ce ticket, `blocker` = le correcteur ; ou " <>
        "`depends_on` d'`issue_create`) : l'escalade CI rouge " <>
        "est garée tant que ce bloqueur reste ouvert, et revient à sa fermeture si la tête est " <>
        "toujours rouge."

  defp chief_detail(:exception_pass_spent), do: "la passe chief de ce conflit est déjà jouée"

  defp chief_detail(:exception_pass_disabled),
    do: "la passe chief n'est pas armée sur ce conteneur"

  defp chief_detail({:exception_pass_undispatchable, why}),
    do: "la passe chief n'a pas pu être lancée (`#{inspect(why)}`)"

  # Proven resolutions only; legacy markers are named apart, their outcome unknown.
  defp earlier_conflicts(%{resolved: 0, legacy: 0}), do: ""

  defp earlier_conflicts(%{resolved: 0, legacy: n}),
    do:
      " Avant lui, la PR porte #{n} passe(s) d'avant l'enregistrement des bases, d'issue inconnue."

  defp earlier_conflicts(ledger),
    do:
      " Avant lui, #{ledger.resolved} passe(s) de cette PR ont intégré leur base" <>
        legacy_note(ledger) <> " : les conflits précédents sont résolus, c'est celui-ci qui bute."

  defp legacy_note(%{legacy: 0}), do: ""

  defp legacy_note(%{legacy: n}),
    do: " (dont #{n} passe(s) d'avant l'enregistrement des bases, d'issue inconnue)"

  # Only conflict and protection causes receive their specific Git/protection instruction. Name
  # only the gestures the architect has: the system pushes a pass's commits, the architect pushes
  # nothing. A forge that failed is not a conflict that does not converge: lifting resumes it.
  defp merge_blocked_gesture(:conflict, {:conflict_budget_unreadable, _}),
    do:
      " C'est la forge qui a manqué, pas la résolution : une fois qu'elle répond, lever le mandat " <>
        "relance l'échelle."

  defp merge_blocked_gesture(:conflict, reason) do
    branch =
      case reason do
        {_, %{branch: b}, _} -> "`#{b}`"
        _ -> "la base"
      end

    " Le système a joué les passes qu'il pouvait, et tu n'as aucun outil qui pousse dans la " <>
      "branche de la PR. Tes gestes : re-cadrer (`issue_create` avec `supersedes`), retirer le " <>
      "ticket (`issue_retire`), ou le porter à ton humain, qui peut fusionner #{branch} dans la " <>
      "branche sans réécrire l'historique. Lever le mandat sans l'un d'eux te rend cette escalade " <>
      "au tour suivant."
  end

  defp merge_blocked_gesture(:policy, _reason),
    do:
      " Le système n'y touche PAS (barrière forge-aveugle : le pod n'a pas de credentials pour " <>
        "pousser). Reprends : lève le blocage de protection ou re-demande la review."

  defp merge_blocked_gesture(:merge_unanswered, facts),
    do:
      " Ton geste : vérifie la PR — sa tête est-elle dans #{base_name(facts)} (comparaison de " <>
        "la forge) ? Puis relance en levant le mandat (retire `lcars-awaits-arch`) : le rail fait " <>
        "exactement UNE nouvelle tentative, et relit d'abord la base — s'il y trouve la tête, il " <>
        "marque la PR fusionnée et converge le ticket sans refusionner. Cette escalade ne revient " <>
        "que si cette tentative échoue encore, ou sur une nouvelle tête."

  defp merge_blocked_gesture(:merged_unmarked, facts),
    do:
      " Le système n'y touche plus : porte-le à ton humain. Son geste, admin du dépôt : " <>
        "activer « marquer manuellement comme fusionnée » (`allow_manual_merge`), marquer la PR " <>
        "(`POST …/pulls/<n>/merge`, `do: manually-merged`, `merge_commit_id: #{facts.base_sha}`), " <>
        "remettre le réglage à sa valeur. La PR marquée fusionnée, le rail converge le ticket au " <>
        "passage suivant."

  defp merge_blocked_gesture(_other, _reason), do: " Le système n'y touche PAS."

  defp gray_zone_detail(:verdict_pass_disabled),
    do: "la passe d'arbitrage du gatekeeper n'est PAS armée sur ce conteneur."

  defp gray_zone_detail(:verdict_pass_spent),
    do: "la passe d'arbitrage unique du gatekeeper a déjà été dépensée sans convergence."

  defp gray_zone_detail({:verdict_pass_undispatchable, why}),
    do: "la passe d'arbitrage n'a pas pu être convoquée (`#{inspect(why)}`)."

  defp gray_zone_detail(other), do: "l'arbitrage n'a pas abouti (`#{inspect(other)}`)."

  # The explanatory comment is best-effort; returned label errors determine the escalation result.
  defp escalate_to_arch(%Seams{} = seams, issue_n, signature, body) do
    # Decision role signs the escalation; the exception role signs its own resolution work.
    # Missing credentials skip the comment, never substitute system authorship.
    # A posted throttle can prevent this path from retrying a failed or skipped comment.
    case Fleet.Forge.Client.as_role(
           seams.forge_opts,
           seams.repo,
           Fleet.Project.Roles.gatekeeper_role()
         ) do
      {:ok, gk} ->
        gk_opts =
          gk |> Keyword.put(:dedup_signature, signature) |> Keyword.put(:dedup_any_author, true)

        case seams.forge.post_comment(seams.repo, issue_n, body, gk_opts) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "ArchEscalation: issue ##{issue_n} escalation comment NOT posted (#{inspect(reason)}) — " <>
                "the arch will see the awaits-arch label without its explanation (no re-post rail)"
            )
        end

      {:error, reason} ->
        Logger.warning(
          "ArchEscalation: issue ##{issue_n} escalation comment SKIPPED (gatekeeper token: " <>
            "#{inspect(reason)}) — label-only escalation, no explanation on the issue"
        )
    end

    # Adding awaits-arch throttles dispatch once the poller sees it. A returned error
    # surfaces in the tally; this function itself schedules no retry.
    case seams.forge.add_label(seams.repo, issue_n, @awaits_arch_label, seams.forge_opts) do
      {:error, reason} ->
        Logger.error(
          "ArchEscalation: issue ##{issue_n} escalated but throttle label #{inspect(@awaits_arch_label)} " <>
            "NOT added (#{inspect(reason)}) — the PR will re-dispatch (churn) until the label sticks"
        )

        # Leave in-flight intact if awaits-arch was not confirmed; do not remove both guards.
        {:error, {:awaits_arch_label_failed, reason}}

      _ ->
        # After awaits-arch, remove stale in-flight. Failure leaves contradictory labels
        # and returns an error, but the new throttle can prevent retry through this PR path.
        case seams.forge.remove_label(seams.repo, issue_n, @in_flight_label, seams.forge_opts) do
          {:error, reason} ->
            Logger.error(
              "ArchEscalation: issue ##{issue_n} awaits-arch SET but #{inspect(@in_flight_label)} NOT removed " <>
                "(#{inspect(reason)}) — invariant awaits-arch⇒¬in-flight violated (both labels present, stale " <>
                "in-flight shields pods from reap); poller re-attempts next tick (idempotent)"
            )

            {:error, {:in_flight_removal_failed, reason}}

          _ ->
            :ok
        end
    end
  end

  # Use the shared feature-branch parser; escalation needs only the parent issue number.
  defp issue_of_branch_or_skip(head) do
    case Fleet.Forge.Protocol.parse_feature_branch(head) do
      {:ok, {issue_n, _producer}} -> {:ok, issue_n}
      :error -> {:skipped, :not_fleet_branch}
    end
  end
end
