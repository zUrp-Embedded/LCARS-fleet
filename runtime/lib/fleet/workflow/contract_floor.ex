defmodule Fleet.Workflow.ContractFloor do
  @moduledoc """
  The contract the runtime enforces on an order, written by the runtime and appended after the
  catalogue's template to every judge and producer order. A catalogue owns method, role and tone;
  what the runtime does with a result (its envelope, each decision's real effect, what is read of
  the findings, what a delivery may not carry) is described here, where no catalogue can omit or
  contradict it. A floor a catalogue could replace would constrain nothing.

  Three judge kinds share one envelope and differ in what their decision does:
  `:brief_judge` (a step judging the brief before any production), `:step_judge` (a step judging a
  deliverable, the gatekeeper's evaluation of a soft gate included) and `:juror` (a PR judge, the
  gray-zone arbiter included). `effects/1` is the table the text renders; the Pilot's routing is
  pinned to it by witnesses, since this boundary cannot read the Pilot's code.
  """

  alias Fleet.Workflow.GateDecision

  @type judge_kind :: :brief_judge | :step_judge | :juror
  @type effect ::
          :advance
          | :rewrite
          | :frozen
          | :closed
          | :approve
          | :request_changes
          | :escalated
          | :unjudged

  @typedoc "Why a producer resumes its PR — the order and the `summary` voice speak of it."
  @type rework_motive :: :review | :conflict | :exception | :architect | :ci | :unknown

  @judge_kinds [:brief_judge, :step_judge, :juror]
  @rework_motives [:review, :conflict, :exception, :architect, :ci, :unknown]

  # Shown to the judge; witnesses validate both against the wire schemas.
  @envelope_example ~s({"decision": "redirect", "reason": "Renvoi : le critère de fin manque.", ) <>
                      ~s("details": {"regle": "R-1"}, "chain": ["aucun critère de fin", "→ renvoi"]})
  @findings_example ~s({"findings": [{"severity": "minor", "category": "divergent", ) <>
                      ~s("description": "nommage incohérent", "refs": ["lib/x.sh:12"]}], ) <>
                      ~s("severity_max": "minor"})

  @doc "The envelope example the judge floor shows."
  @spec envelope_example() :: String.t()
  def envelope_example, do: @envelope_example

  @doc "The findings example the juror floor shows."
  @spec findings_example() :: String.t()
  def findings_example, do: @findings_example

  @doc "The judge kinds a floor is written for."
  @spec judge_kinds() :: [judge_kind()]
  def judge_kinds, do: @judge_kinds

  @doc """
  Each decision's effect for a judge kind, in `GateDecision.decisions/0` order, plus `:invalid` —
  an envelope the runtime cannot read.
  """
  @spec effects(judge_kind()) :: [{String.t() | :invalid, effect()}]
  def effects(kind) when kind in @judge_kinds do
    Enum.map(GateDecision.decisions(), &{&1, effect(kind, &1)}) ++ [{:invalid, :unjudged}]
  end

  # A juror's `continue` and `redirect` are reviews. Its three escalations post none: the verdict
  # goes to the architect and the producer is not sent back. They stay three decisions, one effect.
  defp effect(:juror, "continue"), do: :approve
  defp effect(:juror, "redirect"), do: :request_changes

  defp effect(:juror, escalation) when escalation in ~w(escalate_user halt_wait_input abandon),
    do: :escalated

  defp effect(_step, "continue"), do: :advance
  defp effect(:brief_judge, "redirect"), do: :rewrite
  defp effect(_step, "abandon"), do: :closed
  defp effect(_step, _decision), do: :frozen

  @doc """
  The table of the project files the fleet itself reads, rendered from `Fleet.Layout`'s names. The
  brief judge's floor carries it; the architect's prompt carries a copy (its `role/architect`
  block) that a witness pins to this rendering.
  """
  @spec fleet_files() :: String.t()
  def fleet_files do
    instructions = "`#{Fleet.Layout.project_instructions_file()}`"
    workflows = Fleet.Layout.workflows_dir()
    [test, harness] = [Fleet.Layout.probe_test_section(), Fleet.Layout.probe_harness_section()]

    # The instructions file is admitted at the root only; the harness's other files nowhere.
    elsewhere =
      (Fleet.Layout.harness_instruction_files() -- [Fleet.Layout.project_instructions_file()])
      |> Enum.map_join(", ", &"`#{&1}`")

    probes =
      Enum.map_join(Fleet.Layout.probe_workflows(), "\n", fn {name, file} ->
        "| `#{workflows}/#{file}` | la sonde `#{name}` | lancée par les juges de PR qui détiennent " <>
          "`run_probe` ; un `${{ inputs.* }}` n'y est accepté qu'en affectation de variable " <>
          "d'environnement |"
      end)

    """
    | Fichier | Ce que la fleet en lit | Effet |
    |---|---|---|
    | #{instructions} (racine) | les sections #{Enum.map_join(Fleet.Layout.prompt_sections(), ", ", &"`## #{&1}`")} — un titre de niveau 2 en colonne 0, reconnu même dans un bloc de code, et sur une frontière de mot (`## Test suite` compte comme `## Test`) | composées dans le prompt de chaque pod du projet ; une section renommée ou retirée sort du prompt des producteurs |
    | #{instructions} (racine) | `## #{test}` et `## #{harness}`, au titre exact, hors bloc de code, au SHA livré | la sonde de pertinence des tests : le bloc de code de `## #{test}` est la commande de test (sans bloc, toute la section) ; `## #{harness}` liste les chemins de la suite |
    | `#{Fleet.Layout.project_declaration_file()}` (racine) | la déclaration du projet | le parcours par défaut (jurés, CI) et le parallélisme du projet ; une livraison qui la change est refusée |
    | `#{workflows}/#{Fleet.Layout.ci_workflow()}` | la CI du projet | ses jobs (`CI / *`) sont les statuts exigés sur `main` ; `ci_trial` la lance sur le travail d'un producteur |
    | `#{workflows}/#{Fleet.Layout.trial_workflow_prefix()}*.yml` | les essais d'un producteur | lancés par `ci_trial` sur une branche jetable ; `on: workflow_dispatch` seul, jamais nommés `CI` ; ne posent aucun statut |
    #{probes}
    | #{instructions} hors racine, #{elsewhere} partout, tout `.claude` | — | refusés dans une livraison : ce sont des consignes qu'un harnais d'agent charge de lui-même |
    """
  end

  @doc "The judge floor appended to a judge's order."
  @spec judge(judge_kind()) :: String.t()
  def judge(kind) when kind in @judge_kinds do
    """

    ---

    ## Le contrat de ton verdict — écrit par le runtime

    Tu rends ta décision par `mcp__fleet__submit_result`, avec pour résultat un objet JSON :
    `{"decision": "<…>", "reason": "<motif>", "details": {…}, "chain": […]}`

    - `decision` (obligatoire) ∈ #{Enum.map_join(GateDecision.decisions(), " · ", &"`#{&1}`")}.
    - `reason` (obligatoire) : une chaîne non vide. #{reason_reader(kind)}
    - `details` (facultatif) : un objet.
    - `chain` (facultatif) : un tableau de chaînes, une étape de raisonnement par entrée ; un tableau
      d'objets est refusé.

    Exemple : `#{@envelope_example}`

    L'enveloppe est validée telle quelle, jamais corrigée à ta place : mal formée, `submit_result` la
    refuse en disant pourquoi, rien n'est clos, et tu la corriges. Au troisième envoi illisible, elle
    est acceptée telle quelle et ne vaut aucune décision.

    ### Ce que fait ta décision #{where(kind)}

    | décision | effet |
    |---|---|
    #{Enum.map_join(effects(kind), "\n", fn {d, e} -> "| #{label(d)} | #{describe(kind, e)} |" end)}

    ### Tes constats

    #{findings(kind)}
    #{fleet_files_section(kind)}\
    """
  end

  # The brief judge checks what a rewrite changes for the fleet: it is told what the fleet reads.
  defp fleet_files_section(:brief_judge) do
    "\n### Les fichiers du projet que la fleet lit\n\n" <>
      "Un brief qui en fait réécrire un change ce que la fleet fait du projet : vérifie ce qu'il en " <>
      "dit contre ces lecteurs.\n\n" <> fleet_files()
  end

  defp fleet_files_section(_kind), do: ""

  defp where(:juror), do: "sur cette PR"
  defp where(_step), do: "à cette étape"

  defp label(:invalid), do: "enveloppe illisible"
  defp label(decision), do: "`#{decision}`"

  defp reason_reader(:juror),
    do:
      "Il ouvre ta revue sur la PR, suivi de `details` (une ligne par clé) et de `chain` (sous " <>
        "« Raisonnement ») : c'est ce que lit le producteur."

  defp reason_reader(_step),
    do:
      "Il est publié tel quel en commentaire sur le ticket, pour l'architecte et l'humain. " <>
        "`details` et `chain` sont validés mais pas publiés : ce qui doit être lu va dans `reason`."

  defp describe(:juror, :approve), do: "ton approbation est posée sur la PR"

  defp describe(:juror, :request_changes),
    do:
      "des changements sont demandés sur la PR : le producteur reprend son travail avec ta revue " <>
        "pour consigne"

  defp describe(:juror, :escalated),
    do:
      "aucune review n'est posée sur la PR et le producteur n'est pas relancé : ton verdict est " <>
        "remis à l'architecte, qui arbitre"

  defp describe(_step, :advance), do: "le ticket passe à l'étape suivante de sa carte"

  defp describe(_kind, :unjudged),
    do: "rien n'est jugé : le ticket est remis à l'architecte, et le juge peut être relancé"

  defp describe(_kind, :rewrite),
    do:
      "le brief revient à l'architecte, qui le réécrit d'après tes constats ; au troisième renvoi " <>
        "d'une même lignée, son humain tranche"

  defp describe(_kind, :closed), do: "le ticket est fermé, l'architecte en est averti"

  defp describe(_kind, :frozen),
    do: "le ticket est gelé et remis à l'architecte, qui tranche avec son humain"

  defp findings(:juror) do
    """
    `details.findings` porte tes constats en machine-lisible, à côté de ta prose. Exemple :
    `#{@findings_example}`
    — `severity` ∈ `critical` · `important` · `minor` ; `severity_max` ∈ les trois plus `none` ;
    `category` ∈ `missing` · `extra` · `divergent` (ce qui manque à la demande, ce qui est en plus,
    ce qui s'en écarte) ; liste vide si tu n'as rien à signaler. C'est un objet, pas une chaîne.
    Validé à part : invalide ou absent, ton verdict tient mais ta mesure est perdue. Si la carte du
    projet déclare un seuil (`block_at`) et qu'un constat l'atteint alors que le jury approuve, la PR
    passe en arbitrage chez le gatekeeper.\
    """
  end

  defp findings(_step) do
    "À cette étape, aucune clé de `details` n'est lue par le runtime — `findings` compris : tes " <>
      "constats sont ceux que ton `reason` écrit."
  end

  @doc """
  The producer floor appended to a build or rework order. `remedy` is what the delivery gate said
  of this ticket's last refused delivery, read on its thread: the producer cannot read the forge.
  A rework floor names the motive of the resumption (`t:rework_motive/0`): its `summary` answers
  a review point by point only when a review is in force; `:rework` alone is that review rework.
  """
  @spec producer(:build | :rework | {:rework, rework_motive()}, String.t() | nil) :: String.t()
  def producer(kind, remedy \\ nil)

  def producer(:rework, remedy), do: producer({:rework, :review}, remedy)

  def producer({:rework, motive} = kind, remedy) when motive in @rework_motives,
    do: producer_floor(kind, remedy)

  def producer(:build, remedy), do: producer_floor(:build, remedy)

  defp producer_floor(kind, remedy) do
    """

    ---

    ## Le contrat de ta livraison — écrit par le runtime

    - Tu travailles dans ton workspace et tu commites (`git add`, `git commit`). Le système pousse ta
      branche et #{opens(kind)} : tu ne pousses pas.
    - `mcp__fleet__submit_result` clôt ta tâche. Ton livrable est ton commit, pas le résultat : n'y
      remets pas le contenu des fichiers.
    - Le résultat porte `summary`, un markdown court publié tel quel sur la PR — #{voice(kind)}.
      Sans lui, la PR ne porte pas ta voix.
    - Bloqué (une information ou une dépendance manque) : rends `{"blocked": true, "summary": "<ce qui
      manque, précisément>"}`. Le ticket part à l'architecte ; aucun commit n'est attendu.
    - Avant de pousser, le système refuse une livraison qui porte un chemin `.claude`, un
      `CLAUDE.md` sous la racine, un `CLAUDE.local.md` où que ce soit, la déclaration
      `#{Fleet.Layout.project_declaration_file()}`, un fichier de secrets (`.env` — ses gabarits
      `.env.example` passent —, une clé, un `.pem`), un secret dans les lignes ajoutées, ou un commit
      d'une autre identité que la tienne. Un refus dit quoi corriger.
    #{remedy_section(remedy)}\
    """
  end

  defp opens(:build), do: "ouvre la PR"
  defp opens({:rework, _motive}), do: "met la PR à jour"

  defp voice(:build), do: "ce que tu as fait et ce que tu as décidé, pour qui relira"
  defp voice({:rework, :review}), do: "comment tu as répondu à chaque point de la revue"

  defp voice({:rework, :conflict}),
    do: "comment tu as résolu le conflit de merge, et ce que tu as composé avec la base"

  defp voice({:rework, :exception}),
    do: "comment tu as composé les deux apports, ou ce qui t'en a empêché"

  defp voice({:rework, :architect}), do: "ce que tu as fait de la consigne de l'architecte"
  defp voice({:rework, :ci}), do: "ce qui rendait la CI rouge, et comment tu l'as corrigé"

  defp voice({:rework, :unknown}),
    do:
      "ce que tu as repris sur la PR et ce que tu as pu établir de son motif — sans répondre " <>
        "à une revue que tu n'as pas lue"

  defp remedy_section(nil), do: ""

  defp remedy_section(remedy) do
    "\n### Ta livraison précédente a été refusée\n\n" <> remedy <> "\n"
  end
end
