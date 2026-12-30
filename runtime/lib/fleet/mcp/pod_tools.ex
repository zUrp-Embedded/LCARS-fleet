defmodule Fleet.MCP.PodTools do
  @moduledoc """
  Pod-facing MCP schemas and dispatch. `deftool` registers the schema table in this
  module; handlers delegate to WorkItems, Delegation, Probe and Toolchain.
  ExMCP supplies the schema macros; PodSocketAcceptor owns the per-pod AF_UNIX transport.

  The acceptor supplies `state.pod_id` and checks tool admission and wire schemas.
  Direct calls to these handlers bypass those transport checks. Domain gates resolve
  role from channel identity. Project-bound architect operations also resolve the repo
  from that binding; portfolio operations accept an explicit target repository.
  WorkItems owns correlation and TaskQueue owns completion broadcasts.

  Keep tool enumeration in `deftool`. The AST contracts check gating, effects, input
  schemas, seam declarations and real-backend requirements (`mcp.tools_gated`,
  `mcp.tool_effects`, `mcp.wire_inputschema`, `mcp.seam_surface_declared`,
  `mcp.required_for_real_backend`).

  Each `# vitrine:` line is machine input: `assets/github.io/src/lib/tools.js`
  reads only that line. Preserve it and its line-length directive together.
  `mcp.vitrine_single_line` checks the runtime side.
  """

  use ExMCP.Server

  alias Fleet.MCP.PodTools.CiResults
  alias Fleet.MCP.PodTools.CiTrial
  alias Fleet.MCP.PodTools.Delegation
  alias Fleet.MCP.PodTools.Probe
  alias Fleet.MCP.PodTools.WorkItems

  @base_tool_names ["get_work_item", "submit_result"]

  @doc "The universal pod-interface tool names (task-worker base), exposed to every role."
  @spec base_tool_names() :: [String.t()]
  def base_tool_names, do: @base_tool_names

  # `mcp.tool_effects` checks this map against every deftool declaration.
  # :mutation coalesces concurrent identical calls; completed results are not cached,
  # and failure promotes a waiter to retry. :protocol leaves retry/ack semantics to
  # TaskQueue, including re-broadcasting unconfirmed completions. :read bypasses arbitration.
  @tool_effects %{
    "get_work_item" => :protocol,
    "submit_result" => :protocol,
    "issue_create" => :mutation,
    "org_list" => :read,
    "org_issue_create" => :mutation,
    "org_issue_get" => :read,
    "org_issue_comment" => :mutation,
    "org_issue_retire" => :mutation,
    "org_campaign_open" => :mutation,
    "org_campaign_status" => :read,
    "org_campaign_close" => :mutation,
    "project_create" => :mutation,
    "project_open" => :mutation,
    "project_install" => :mutation,
    "deposit_list" => :read,
    "deposit_import" => :mutation,
    "project_adopt" => :mutation,
    "project_import" => :mutation,
    "project_publish" => :mutation,
    "publish_info" => :read,
    "project_contribute" => :mutation,
    "project_comment" => :mutation,
    "project_series" => :mutation,
    "project_fork" => :mutation,
    "contribute_info" => :read,
    "project_close" => :mutation,
    "project_revise_card" => :mutation,
    "project_reset_ci_rail" => :mutation,
    "project_delete" => :mutation,
    "issue_status" => :read,
    "scratch" => :mutation,
    "workshop_publish" => :mutation,
    "ready_room_send" => :mutation,
    "escalation_list" => :read,
    "card_list" => :read,
    "catalogue_list" => :read,
    "issue_list" => :read,
    "issue_get" => :read,
    "issue_comment" => :mutation,
    "dependency_add" => :mutation,
    "dependency_remove" => :mutation,
    "emergency_stop" => :mutation,
    "project_list" => :read,
    "fleet_ticket_list" => :read,
    "fleet_ticket_get" => :read,
    "fleet_ci_runs" => :read,
    "fleet_ci_log" => :read,
    "project_ci_runs" => :read,
    "project_ci_log" => :read,
    "project_ci_rerun" => :mutation,
    "fleet_pods" => :read,
    "fleet_log" => :read,
    "fleet_ci_rerun" => :mutation,
    "fleet_release" => :mutation,
    "fleet_comment" => :mutation,
    "upstream_snapshot" => :mutation,
    # Writes a read copy in the architect's workshop face (nothing on the forge).
    "exploration_snapshot" => :mutation,
    "lcars" => :mutation,
    "issue_retire" => :mutation,
    "pr_rework" => :mutation,
    "issue_arbitrate" => :mutation,
    "forge_list" => :read,
    "toolchain_request" => :mutation,
    # Dispatch runs a billable runner, so concurrent identical probes must coalesce.
    "run_probe" => :mutation,
    "ci_results" => :read,
    # Publishes the producer's commit on its delivery branch and dispatches the runner.
    "ci_trial" => :mutation,
    # The fleet's probes (machines of the LAN), not `run_probe`: a read, and a deposit in a queue.
    "probe_list" => :read,
    "probe_order" => :mutation
  }

  @doc """
  The declared world-effect of each tool: `:mutation`, `:protocol` or `:read`.

  `:unknown` for a name this module does not declare — the acceptor treats it as a mutation, which
  is the safe direction, and `mix lcars.contracts.check` refuses the omission at the gate.
  """
  @spec tool_effect(String.t()) :: :mutation | :protocol | :read | :unknown
  def tool_effect(tool) when is_binary(tool), do: Map.get(@tool_effects, tool, :unknown)

  deftool "get_work_item" do
    # vitrine: Tire de la fleet la prochaine tâche à traiter ; réponse vide = plus rien à faire, le pod s'arrête.
    meta do
      name("Get Work Item")

      description(
        "Fetch your next task from the LCARS fleet. Returns " <>
          "{\"done\":true} when there is no task left (you then stop), " <>
          "otherwise {\"done\":false,\"work_item\":{...}}."
      )
    end

    input_schema(%{"type" => "object", "properties" => %{}})
  end

  deftool "submit_result" do
    # vitrine: Rend à la fleet le résultat structuré de ta tâche, corrélé au ticket que tu clôts.
    meta do
      name("Submit Result")

      description(
        "Return a task's structured result to the LCARS fleet, in `payload`. `work_item_id` REQUIRED = " <>
          "the `work_item_id` returned by `get_work_item` (the task you are closing): the fleet correlates " <>
          "your deliverable to THIS specific task, never to \"the most recent one\"."
      )
    end

    # Payload descriptions put judge findings guidance at the point of the tool call.
    # Keep business fields permissive: producer deliverables and judge verdicts differ.
    input_schema(%{
      "type" => "object",
      "properties" => %{
        "payload" => %{
          "type" => "object",
          "description" =>
            "Le résultat structuré de ta tâche. SI TU ES UN JUGE : l'enveloppe de verdict " <>
              "(`decision`, `reason`, …) ET, sous `details.findings`, la charge MACHINE de tes " <>
              ~s(findings — `%{"findings" => [%{"severity" => "critical"|"important"|) <>
              ~s("minor", "category" => …, "description" => …}, …]}`. Ta prose est lue par ) <>
              "des humains ; cette charge est lue par le RAIL : c'est elle qui permet à la carte du " <>
              "projet de peser ton verdict au lieu de seulement le compter. L'omettre ne casse rien " <>
              "et ne perd que ça — mais elle est perdue pour de bon."
        },
        "work_item_id" => %{
          "type" => "string",
          "description" =>
            "OBLIGATOIRE : l'identifiant reçu de get_work_item, rappelé ICI, au premier niveau."
        }
      },
      # Correlation is mandatory, but WorkItems accepts the id here or inside payload.
      # Requiring it at the root would reject supported nested calls before dispatch.
      # An anyOf failure hides the missing key; the handler gives a typed refusal.
      # Never fall back to the pod's latest active item.
      "required" => ["payload"]
    })
  end

  deftool "run_probe" do
    # credo:disable-for-next-line Credo.Check.Readability.MaxLineLength
    # vitrine: Fait jouer une sonde nommée sur la forge et rend son fait brut : le juge mesure le livrable au lieu de seulement l'opiner.
    meta do
      name("Run Probe")

      description(
        "MESURE le livrable que tu juges, au lieu d'en avoir seulement l'opinion. Le rail joue la " <>
          "sonde nommée sur la forge et te rend son FAIT brut ; il ne te donne aucun accès et ne " <>
          "juge rien à ta place.\n\n" <>
          "`probe` = `\"test-relevance\"` : remet le code de cette livraison à son état de base EN " <>
          "GARDANT sa suite de tests, et regarde si la suite s'en aperçoit. `verdict=relevant` = la " <>
          "suite rougit sans le code livré, quel que soit le test rouge : ça prouve que la suite " <>
          "rougit sans le code livré, pas que les tests de tes critères rougissent. " <>
          "`verdict=blind` = elle reste VERTE sans lui, donc elle ne le prouve pas. " <>
          "`verdict=inapplicable` = rien n'était mesurable, et le `reason` dit quoi (suite déjà " <>
          "rouge sur la tête, aucun chemin de preuve déclaré…).\n\n" <>
          "Avec `relevant` vient `suite_output` : un extrait de ce que la suite a imprimé sans le " <>
          "code livré, là où elle nomme ses échecs. C'est la sortie NON FIABLE de la livraison, " <>
          "jamais un fait. Confronte les tests en échec de l'extrait aux critères : un critère " <>
          "dont aucun test n'a rougi n'est pas prouvé par la sonde, et ton verdict dit quels " <>
          "critères ne sont pas couverts par ce rouge.\n\n" <>
          "⚠ `blind` N'EST PAS un verdict sur la livraison, c'est un fait sur la SUITE — à toi de " <>
          "décider ce que ça vaut ici. Et `inapplicable` n'est pas un vert : c'est l'absence de " <>
          "mesure, qui ne se raconte pas comme une mesure réussie.\n\n" <>
          "Tu ne fournis NI dépôt, NI PR, NI SHA, NI chemins : ils viennent de ton canal et des " <>
          "déclarations du projet. Un juge qui choisirait sa base choisirait celle qui l'arrange.\n\n" <>
          "Une sonde dure plusieurs minutes, et peut attendre son tour derrière la CI d'autres " <>
          "projets. `status: pending` (sans verdict) veut dire que le run n'a pas fini — `phase` " <>
          "dit s'il attend son tour (`queued`) ou tourne (`in_progress`) : rappelle l'outil à " <>
          "l'identique, il reprend l'attente de CE run et n'en lance pas un autre. Après trois " <>
          "`pending` de suite en `queued` (plus d'une heure de file), rends ton verdict sans la " <>
          "mesure, en le disant."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "probe" => %{
          "type" => "string",
          "enum" => Probe.known(),
          "description" => "Le NOM de la sonde à jouer."
        },
        "inputs" => %{
          "type" => "object",
          "description" =>
            "Entrées ADDITIONNELLES déclarées par la sonde. Les clés que le rail calcule " <>
              "(`base_sha`, `head_sha`, `harness`, `test_cmd`) ne sont jamais écrasées."
        }
      },
      "required" => ["probe"]
    })
  end

  deftool "ci_results" do
    # vitrine: Lit ce que la CI a prouvé sur la tête de la PR jugée : verdict, runs, fin du journal de chaque échec.
    meta do
      name("CI Results")

      description(
        "LIT ce que la CI a prouvé sur la tête de la PR que tu juges : le verdict de la forge pour " <>
          "ce SHA, chaque run avec son issue, et la FIN DU JOURNAL de chaque run en échec. La CI " <>
          "est l'environnement qui fait foi : une suite qui demande des paquets système (un " <>
          "navigateur, une toolchain) y tourne, jamais dans ton pod — tu lis son résultat, tu ne " <>
          "la rejoues pas, et tu n'as pas à conclure « prouvé par lecture ».\n\n" <>
          "Tu ne fournis rien : la PR et son SHA viennent de ton canal. Les runs de sonde " <>
          "(`probe-*`) sont exclus — c'est `run_probe` qui les rapporte. Un `verdict` `pending` " <>
          "veut dire que la CI n'a pas fini : reviens-y plutôt que de conclure.\n\n" <>
          "UN ESSAI VERT EST LA CI DE LA PR, PAR CONSTRUCTION. Un run vert de `ci.yml` lancé par " <>
          "`workflow_dispatch` (le `ci_trial` du producteur), le plus récent sur le sha EXACT de " <>
          "la tête, prouve ce que le run `pull_request` prouverait : même fichier, même commit. " <>
          "Ses statuts `<workflow> / <job> (workflow_dispatch)` ont été posés par le système, " <>
          "et la PR a été ouverte sans rejouer la même CI : l'absence de run `pull_request` sur " <>
          "ce sha est VOULUE, ce n'est pas un écart à relever. Un essai `trial-*.yml` ne compte " <>
          "jamais, ni un run sur un autre sha. Quand c'est le cas de la tête que tu juges, la " <>
          "sortie porte " <>
          "`pr_ci` : le run qui tient lieu de CI de la PR (`run_id`, `workflow`) et les statuts " <>
          "qui le rapportent. Sans `pr_ci`, la CI de la PR est celle que disent `verdict` et " <>
          "`contexts`, comme toujours."
      )
    end

    input_schema(%{"type" => "object", "properties" => %{}})
  end

  deftool "ci_trial" do
    # vitrine: Joue la CI du projet sur ton travail avant de livrer, ou un essai trial-*.yml dans ton image.
    meta do
      name("CI Trial")

      description(
        "JOUE LA CI DU PROJET SUR TON TRAVAIL, AVANT DE LIVRER. Le système publie ton commit " <>
          "courant (HEAD de ton workspace, donc commite d'abord) sur ta branche de livraison, par " <>
          "la même garde que ta livraison, sans ouvrir de PR ; il lance le `.gitea/workflows/ci.yml` " <>
          "du projet sur cette branche et attend la fin du run. Si ta PR est déjà ouverte (une " <>
          "reprise), ce push lance de lui-même son run `pull_request` de `ci.yml` : c'est CE run " <>
          "que l'appel attend et te rend (`pr_run`, le numéro de ta PR), sans en lancer un second " <>
          "— sa conclusion est celle de ta PR. Tu reçois sa `conclusion`, celle de " <>
          "chaque job, et la FIN DU JOURNAL de chaque job en échec : tu corriges et tu relances " <>
          "autant qu'il faut, puis tu livres une fois vert. Un commit DÉJÀ VERT n'est pas rejoué : " <>
          "si le dernier run de `ci.yml` sur ce commit (un essai précédent, ou le run " <>
          "`pull_request` de ta PR sur cette tête) est fini vert, aucun run n'est lancé, l'appel te " <>
          "rend CE run et le signale (`reused: true`) ; après un rouge, il relance comme avant. " <>
          "La CI est l'environnement qui fait foi : " <>
          "un build qui demande une toolchain que ton pod n'a pas y tourne. Un run VERT compte pour " <>
          "ta PR tant que sa tête reste le commit essayé : le système pose ses statuts sur ce " <>
          "commit et la PR ne rejoue pas la même CI. Rouge, inachevé, ou suivi d'un commit de " <>
          "plus, il ne compte pas : la PR joue sa CI (son run `pull_request`), et un essai vert " <>
          "ne rend jamais verte une PR rouge.\n\n" <>
          "Le ticket, la branche et le dépôt viennent de ton canal. Le run peut attendre son tour " <>
          "derrière la CI d'autres projets (un seul runner) : si l'appel n'a pas vu sa fin, il rend " <>
          "`status: pending` avec `phase` (`queued` en file, `in_progress`) et le `run_id` — ce n'est " <>
          "ni une erreur ni un échec ; rappelle `ci_trial` avec `{\"run_id\": <n>}` pour reprendre " <>
          "l'attente de CE run, sans relancer (un nouvel essai est refusé tant que le précédent " <>
          "tourne). Après trois `pending` de suite en file (plus d'une heure), livre : la CI de ta " <>
          "PR jouera de toute façon. Les artefacts du run sont supprimés : " <>
          "un essai ne publie pas de binaire. Une garde qui refuse ton commit (secret, identité) te " <>
          "le dit comme à la livraison.\n\n" <>
          "ESSAI À LA CARTE — `workflow: \"trial-<nom>.yml\"` : au lieu de la CI complète, le système " <>
          "lance TON workflow `.gitea/workflows/trial-<nom>.yml`, commité dans ton travail : un " <>
          "module construit, un test joué, dans l'image de ton choix (`container:`) — une chaîne " <>
          "d'outils qui ne vit que dans cette image ne s'installe nulle part. Il tourne sur une " <>
          "branche jetable (`lcars/trial-<ticket>-<rôle>`, supprimée après le run) : ni la CI de ta " <>
          "PR ni sa timeline ne le voient, et un essai rouge ne pèse pas sur ta livraison. Le " <>
          "fichier doit se déclencher par `on: workflow_dispatch` et rien d'autre, et son `name:` ne " <>
          "doit pas commencer par `CI` : sinon l'essai est refusé, avec ce qu'il faut corriger. Tu " <>
          "reçois la fin du journal de CHAQUE job, réussi ou non."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "workflow" => %{
          "type" => "string",
          "description" =>
            "Facultatif : ton workflow d'essai, `trial-<nom>.yml`. Absent : la CI complète du projet."
        },
        "run_id" => %{
          "type" => "integer",
          "description" =>
            "Facultatif : le `run_id` qu'un `pending` t'a rendu — reprend l'attente de CE run (de ta " <>
              "branche de livraison ou de ton essai), sans rien relancer."
        }
      }
    })
  end

  deftool "issue_create" do
    # credo:disable-for-next-line Credo.Check.Readability.MaxLineLength
    # vitrine: Délègue une brique d'implémentation à la fleet : ouvre un ticket prêt à livrer (engineer → PR → revue → merge).
    meta do
      name("Create Issue")

      description(
        "Delegate an implementation brick of YOUR project to the LCARS fleet: creates a work ticket " <>
          "ready for delivery (engineer → PR → review → merge). Use it to DELEGATE rather than code " <>
          "yourself (the fleet delivers better and preserves your context). `brief` = the FULL brief " <>
          "for the engineer. The system commits your `brief` as the authored doc in your " <>
          "project's ops and the ticket then carries `summary` + the pinned pointer " <>
          "(`Brief: <ref> @ <commit>`); if that materialization cannot complete it DEGRADES to your " <>
          "`brief` INLINE in the ticket instead (logged loud) — never a wall — so ALSO pass " <>
          "`summary`: 2-6 lines, human-facing, " <>
          "what/why/done-when (without it the ticket shows a raw excerpt). If you ALREADY " <>
          "authored+committed the doc yourself (multi-doc brief), pass `brief_ref` (entry doc, e.g. " <>
          "`briefs/<slug>.md`) + `brief_sha` (introducing COMMIT sha) and `brief` then carries the " <>
          "human summary, unchanged. Inline `brief` → the SYSTEM owns the commit; `brief_ref`/" <>
          "`brief_sha` supplied → they name a doc ALREADY on the forge — this pointer is NEVER a " <>
          "vehicle to get your local commits pushed: to hand FILES to the producer, use `lot`. " <>
          ~s(Returns {"status":"issue_created","issue":N,) <>
          "\"title\":<echoed as registered — confirm your number-to-title association on it>}. " <>
          "REWORK of a rejected/abandoned ticket: pass `supersedes: <old issue number>` — the " <>
          "fleet then RETIRES the old ticket itself (system comment + close; never two live " <>
          "tickets for one brick; a ticket with no successor is retired with `issue_retire`). " <>
          "Retiring an open ticket is destructive: its LIVE PR is CLOSED unmerged and its " <>
          "delivery branches (`lcars/issue-<N>-*`) are DELETED, with or without a PR — to " <>
          "keep that work, let the PR land BEFORE superseding. The result echoes " <>
          ~s({"supersedes":N}; a "supersede_warning" means the retirement of the old ticket ) <>
          "stopped at the step it names: the old ticket is stamped `stage/retired`, it will never " <>
          "be dispatched again, and `issue_retire` on it finishes the retirement. " <>
          "ORDER between tickets: `depends_on: [N, ...]` — the fleet writes the edges and the " <>
          "admission holds the ticket back while a blocker is open. Declare the SAME constraint " <>
          "in the brief's precondition block: the edge binds the machine, the prose binds the " <>
          "agent, and neither stands in for the other. " <>
          "CARD: the ticket follows a card (its pipeline: steps, jury, CI). YOU choose it, here, " <>
          "with `card` — and only here: a card named any other way (a line or label written on " <>
          "the forge) is not followed. Without `card`, nothing changes: a `workshop` ticket " <>
          "takes the catalogue's workshop rail, any other the project's declared card."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "title" => %{
          "type" => "string",
          "maxLength" => Delegation.Issues.title_max(),
          "description" =>
            "The ticket's NAME, one line, #{Delegation.Issues.title_max()} characters at most " <>
              "(refused beyond): it names the PR too. What the ticket does goes in `summary` " <>
              "and `brief`, never here."
        },
        "brief" => %{"type" => "string"},
        "criteria" => %{
          "type" => "string",
          "description" =>
            "THE JUDGE'S criteria — a SUMMARY OF THE EXPECTED, self-contained. Distinct from " <>
              "`brief`: `brief` tells the producer HOW to use the material (it may reference the " <>
              "workshop it mounts); `criteria` states WHAT the delivery must satisfy, and it must " <>
              "stand alone — the judge mounts nothing, so a criterion that points to a doc it " <>
              "cannot reach is not a criterion. Committed under `gate-briefs/`, resolved for the " <>
              "judge at dispatch. Omit for a `workshop` ticket (no jury judges it — you close the " <>
              "loop yourself). Required in practice for a `code` ticket: a judge without criteria " <>
              "approves, the one false GREEN this rail exists to refuse."
        },
        "summary" => %{"type" => "string"},
        "brief_ref" => %{"type" => "string"},
        "brief_sha" => %{"type" => "string"},
        "lot" => %{
          "type" => "string",
          "description" =>
            "THE MATTER this ticket works on, when it is FILES rather than words: several " <>
              "documents, a directory, images. Commit them on your workshop face (do not push — " <>
              "you cannot, and you do not have to), then name the lot here with a slug " <>
              "(`[a-z0-9][a-z0-9_-]*`, e.g. `morse-ui-v2`). The fleet publishes your commits as " <>
              "`lcars/lot-<slug>`, pinned, and the producer receives the files, not a " <>
              "description of them: on a `workshop` ticket its workspace STARTS from the " <>
              "lot; on a code ticket it starts from the code face like any ticket, and the " <>
              "lot is matter BESIDE it (the ref `refs/lcars/lot` of its repository, named in " <>
              "its order), never its base. `brief` still says what to DO with the matter. " <>
              "A lot that cannot be published REFUSES the ticket: a ticket naming matter it " <>
              "cannot carry would send a producer to work against material it never saw."
        },
        "supersedes" => %{"type" => "integer"},
        "depends_on" => %{
          "type" => "array",
          "items" => %{"type" => "integer"},
          "description" =>
            "Ticket numbers this one MUST NOT start before. The fleet writes the edges on the " <>
              "forge, which refuses to close a blocked ticket, AND the admission refuses to " <>
              "dispatch it while a blocker is open (wait/depends). This does NOT replace the " <>
              "precondition block of your brief: the producer is forge-blind, it never sees the " <>
              "edge — the edge holds the machine, the prose tells the agent what to assume."
        },
        "card" => %{
          "type" => "string",
          "description" =>
            "OPTIONAL — the card THIS ticket follows instead of its default one. You choose it; " <>
              "nobody else can (a choice written on the forge by hand is ignored, and the ticket " <>
              "says so). CHOOSABLE = ANY card of your project's catalogue, project-scoped ones " <>
              "(e.g. `brief-gate`) included, on the face `destination` names: a workshop-face " <>
              "card for a \"workshop\" ticket, a code-face card otherwise. A card whose jury is " <>
              "SMALLER than your project's card's does NOT merge: the protection of `main` " <>
              "requires the approvals of your project's jury, so its ticket stays blocked at " <>
              "merge. An unknown or wrong-face card REFUSES the ticket before anything is " <>
              "created, and the refusal lists the cards you may choose. ABSENT = exactly as " <>
              "before: \"workshop\" → the catalogue's workshop rail, otherwise the project's " <>
              "declared card."
        },
        "destination" => %{
          "type" => "string",
          "enum" => ["code", Fleet.Labels.destination_workshop_token()],
          "description" =>
            "WHERE THE DELIVERABLE LANDS — not what kind of artefact it is. \"workshop\" = it stays " <>
              "in the project's workshop face: backlog, plans, specs in progress, design " <>
              "notes — material the project is built FROM, which never ships with it. Routed to " <>
              "the scribe, direct path: no scoper (you authored the brief, you judge the return " <>
              "in your own mount), no PR jury (nothing leaves the project, so there is no absent " <>
              "reader to protect — you close the loop yourself). \"code\" or absent = the " <>
              "deliverable SHIPS, on the project's declared card, jury included.\n" <>
              "A ticket whose deliverable is documentation destined for `docs/` — user guide, " <>
              "maintainer or fork doc — is a \"code\" ticket: it ships, so it is written on the " <>
              "code face and judged like any other delivery. Prose is not the criterion; " <>
              "destination is."
        }
      },
      "required" => ["title", "brief"]
    })
  end

  deftool "org_list" do
    # vitrine: Liste les orgs que la machine porte : leur site, leurs membres, ce qu'elles détiennent.
    meta do
      name("List Orgs")

      description(
        "READ the orgs of this machine, live — for the fleet operator, who leads them. An org is " <>
          "a GitHub organisation whose site (`<org>.github.io`) is a project here carrying the " <>
          "human's CHARTER (`lcars project org`); its members are the projects imported from it, " <>
          "the site among them. No argument. Returns " <>
          ~s({"orgs":[{"org","charter","members":[...],"owns":[...]}|{"org","error"}],) <>
          ~s("switches":{"org","mandates","routing","campaigns","owned_paths"}}. ) <>
          "`owns` = the paths the org holds in its members, decided by the human. A switch off " <>
          "is the human's setting: say it, never work around it."
      )
    end

    input_schema(%{"type" => "object", "properties" => %{}})
  end

  deftool "org_issue_create" do
    # vitrine: Délègue une brique à un projet d'une org : un mandat, émis par le chef des orgs.
    meta do
      name("Create Org Mandate")

      description(
        "ONLY for the fleet operator, who leads the orgs (`org_list`): delegates a brick to ONE " <>
          "MEMBER project of an org, as a MANDATE. The member runs it through its own rails (its " <>
          "workflow card decides which) — you do not code in its repository, you write the " <>
          "ticket. The same brief, with the same criteria, sent to several members is how the " <>
          "org gets the SAME result everywhere: write it so that two producers reading it in two " <>
          "repositories cannot diverge — for what the org owns (a sheet, a licence file, a README " <>
          "header), give the EXACT content, not an instruction. `target` = the member, " <>
          "`owner/name`: the org is its own. `criteria` is REQUIRED: it carries the org's norm, " <>
          "the member's judges apply it. `campaign` = a campaign of that org " <>
          "(`org_campaign_open`) grouping the mandates of one pass. The member's architect cannot " <>
          "rewrite, retire or replace a mandate: you do (`supersedes` here, `org_issue_retire`). " <>
          "Refused for a repository that is no org's member (`not_an_org_member`), or " <>
          ~s(while the feature is off \(`org_mandates_disabled`\). Returns {"status":"issue_created",) <>
          ~s("issue":N,"repo":target,"mandate":{...}}.)
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "target" => %{
          "type" => "string",
          "description" => "The member project, `owner/name`, as `org_list` names it."
        },
        "title" => %{
          "type" => "string",
          "maxLength" => Delegation.Issues.title_max(),
          "description" =>
            "The ticket's NAME, one line, #{Delegation.Issues.title_max()} characters at most."
        },
        "brief" => %{"type" => "string"},
        "summary" => %{"type" => "string"},
        "criteria" => %{
          "type" => "string",
          "description" =>
            "THE JUDGE'S criteria, self-contained: the org's norm for this brick. Required."
        },
        "campaign" => %{
          "type" => "integer",
          "description" => "A campaign of the target's org grouping the mandates of one pass."
        },
        "supersedes" => %{
          "type" => "integer",
          "description" =>
            "A mandate the org issued in `target` that this one replaces (a brief sent back by " <>
              "its judge, an escalation you settle by rewriting): the fleet retires the old one. " <>
              "Never a ticket of the member's own (`not_your_mandate`)."
        }
      },
      "required" => ["target", "title", "brief", "criteria"]
    })
  end

  deftool "org_issue_get" do
    # vitrine: Lit un ticket d'un projet d'une org (corps et fil), pour le chef des orgs.
    meta do
      name("Read Org Ticket")

      description(
        "ONLY for the fleet operator, who leads the orgs: reads ONE ticket of a MEMBER project " <>
          "of an org — a mandate, or any ticket of the member — in full (body + comment thread). " <>
          "`target` = the member, `owner/name`. Refused for a repository that is no org's " <>
          "member, or while the feature is off."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "target" => %{"type" => "string"},
        "number" => %{"type" => "integer"}
      },
      "required" => ["target", "number"]
    })
  end

  deftool "org_issue_comment" do
    # vitrine: Répond sur le fil d'un ticket d'un projet d'une org, signé de l'org.
    meta do
      name("Comment Org Ticket")

      description(
        "ONLY for the fleet operator, who leads the orgs: posts a comment signed as the ORG on a " <>
          "ticket of a MEMBER project — your decision on an escalated mandate, an answer to its " <>
          "producer. To settle an escalation it is `submit_result` on your work-item that " <>
          "releases the ticket. A body carrying a protocol marker (`[word:…]`, `<!-- …`) is " <>
          "refused (`protocol_marker_in_body`). Refused for a repository that is no org's " <>
          "member, or while the feature is off."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "target" => %{"type" => "string"},
        "number" => %{"type" => "integer"},
        "body" => %{"type" => "string"}
      },
      "required" => ["target", "number", "body"]
    })
  end

  deftool "org_issue_retire" do
    # vitrine: Retire un mandat d'une org sans le remplacer (≠ supersedes).
    meta do
      name("Retire Org Mandate")

      description(
        "ONLY for the fleet operator, who leads the orgs: RETIRES a MANDATE of the org in a " <>
          "MEMBER project, WITHOUT replacing it (PR closed, delivery branches deleted, " <>
          "dependents released, closed as `stage/retired`, `reason` posted). To replace it by " <>
          "a corrected one, `org_issue_create` with `supersedes`. `target` = the member, " <>
          "`owner/name`. Refused for a ticket that is not a mandate of the org " <>
          "(`not_your_mandate`), for a repository " <>
          "that is no org's member, or while the feature is off."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "target" => %{"type" => "string"},
        "number" => %{"type" => "integer"},
        "reason" => %{"type" => "string"}
      },
      "required" => ["target", "number", "reason"]
    })
  end

  deftool "org_campaign_open" do
    # vitrine: Ouvre une campagne d'une org : le ticket qui groupe les mandats d'une passe.
    meta do
      name("Open Org Campaign")

      description(
        "ONLY for the fleet operator, who leads the orgs: opens a CAMPAIGN of the org `org` (its " <>
          "GitHub name, as `org_list` gives it), in its site's project — the ticket that groups " <>
          "the mandates of one pass (pass its number as `campaign` to `org_issue_create`). It is " <>
          "never worked: the fleet follows it, lists each mandate on it as it is issued, says " <>
          "there when one is delivered and when every mandate issued so far has landed; YOU close " <>
          "it once the pass is complete (`org_campaign_close`). `summary` = what the pass is for, " <>
          "in a few lines. Refused for an org this machine does not charter (`no_such_org`), or " <>
          ~s(while the feature is off \(`org_campaigns_disabled`\). Returns {"status":"campaign_opened",) <>
          ~s("campaign":N}.)
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "org" => %{"type" => "string"},
        "title" => %{"type" => "string", "maxLength" => Delegation.Issues.title_max()},
        "summary" => %{"type" => "string"}
      },
      "required" => ["org", "title", "summary"]
    })
  end

  deftool "org_campaign_status" do
    # vitrine: Où en est une campagne d'une org : chaque mandat, son dépôt, son issue.
    meta do
      name("Org Campaign Status")

      description(
        "ONLY for the fleet operator, who leads the orgs: where a CAMPAIGN of the org `org` " <>
          "stands, read from the forge — each mandate it lists, with its repository, number, " <>
          "title and outcome (`merged`, `retired`, `closed`, `awaits_org` = waiting for YOUR " <>
          "arbitration, `open`, `unknown`), and `done` once every mandate is closed."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{"org" => %{"type" => "string"}, "campaign" => %{"type" => "integer"}},
      "required" => ["org", "campaign"]
    })
  end

  deftool "org_campaign_close" do
    # vitrine: Ferme une campagne d'une org, une fois sa passe complète.
    meta do
      name("Close Org Campaign")

      description(
        "ONLY for the fleet operator, who leads the orgs: closes a CAMPAIGN of the org `org` once " <>
          "its pass is complete — the fleet tells you when every mandate issued so far has " <>
          "landed, not whether you meant to issue more. A closed campaign takes no new mandate. " <>
          "Closing one already closed changes nothing."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{"org" => %{"type" => "string"}, "campaign" => %{"type" => "integer"}},
      "required" => ["org", "campaign"]
    })
  end

  deftool "project_create" do
    # vitrine: Crée un projet : dépôt sur la forge, ses trois faces, le scaffold, et lance son architecte.
    meta do
      name("Create Project")

      description(
        "Start a NEW project: creates the repo on the forge + the THREE face folders " <>
          "(`/home/projects/<name>` on `main` = the deliverable, `/home/projects.ops/<name>` on " <>
          "`ops` = the record the runtime keeps, `/home/projects.workshop/<name>` on `workshop` = " <>
          "the workshop your drafts live in) + " <>
          "the base scaffold, and pushes it. Use it when the human wants to LAUNCH a fresh project. " <>
          "`name` = kebab-case slug. THE CARD CHOICE IS THE CRITICALITY DECLARATION: present the " <>
          "catalogue first (`card_list`, which names the CATALOGUE of every card) and pass " <>
          "the human's chosen card as `workflow_map` plus its `catalogue` — the project lives in that " <>
          "catalogue's forge org, and the binding is FIXED FOR ITS LIFE — so `catalogue` is REQUIRED, never " <>
          "inferred: the listing hands you each card WITH its catalogue, copy both. Two catalogues may " <>
          "both ship a `standard`, and a name alone then designates nothing. The card carries the " <>
          "whole gate (which judges, which CI, which verdict policy); `justification` " <>
          "records the WHY in prose. You MAY ask the framing questions (mains voltage? cuts fingers? " <>
          "how long will it live?) — rubber-duck, not assessor: you NEVER weigh criticality yourself, " <>
          "you relay the human's card choice. If the human declares NOTHING (no card), pass nothing: " <>
          "the project is recorded undeclared on the default card. " <>
          ~s(Returns {"status":"onboarded","repo":...}; then use `issue_create` to deliver bricks ) <>
          "INTO this project — the repo comes from your pod's binding, `issue_create` takes NO " <>
          "`project` parameter."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "name" => %{"type" => "string"},
        "pitch" => %{"type" => "string"},
        "description" => %{"type" => "string"},
        "justification" => %{"type" => "string"},
        "catalogue" => %{"type" => "string"},
        "workflow_map" => %{"type" => "string"}
      },
      "required" => ["name", "catalogue"]
    })
  end

  deftool "project_open" do
    # credo:disable-for-next-line Credo.Check.Readability.MaxLineLength
    # vitrine: Relance un projet déjà sur le conteneur : remet son architecte debout (idempotent) ; `fresh` lui en donne un neuf.
    meta do
      name("Open Project")

      description(
        "OPEN (relaunch) a project ALREADY on the agent machine: ensures its per-project architect is " <>
          "up (idempotent — alive = no-op). An architect stopped by `project_close` comes back " <>
          "NEW (its conversation archived); one left by a fleet restart or a crash RESUMES its " <>
          "conversation. Use it to RESUME working on an existing project (e.g. after " <>
          "the fleet was restarted). It closes a closed project's marker issue. " <>
          "`full_name` = `owner/name`. Dirs absent → " <>
          "error (that project needs `project_install`, or `project_create` if it does not exist). " <>
          "`fresh: true` = a NEW architect in every case, on the human's explicit request only: " <>
          "the running one is stopped and its conversation archived (its directory comes back in " <>
          "`fresh.archived_in`); the new one starts from its workshop and the forge, which are " <>
          "untouched. " <>
          "Returns {\"status\":\"opened\",\"repo\":...,\"architect\":{...}}."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "full_name" => %{"type" => "string"},
        "fresh" => %{"type" => "boolean"}
      },
      "required" => ["full_name"]
    })
  end

  deftool "project_install" do
    # vitrine: Importe un dépôt déjà dans l'org : monte ses trois faces + le gate, sans toucher au contenu de main.
    meta do
      name("Install Project")

      description(
        "Import an EXISTING repo (already on the forge, in the org — pushed outside the fleet or by a human) " <>
          "into the agent machine: the three faces (`/home/projects/<name>` on `main`, " <>
          "`/home/projects.ops/<name>` on `ops`, `/home/projects.workshop/<name>` on `workshop`) + " <>
          "forge-enforced gate, WITHOUT touching the content " <>
          "of `main` (it stays intact). Use it for a project that already exists (≠ project_create, which " <>
          "starts a FRESH project). `full_name` = `owner/name` (e.g. `fleet/deja-la`) — must already be in " <>
          "the fleet org, default branch `main`. Returns {\"status\":\"imported\",\"repo\":...}."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "full_name" => %{"type" => "string"}
      },
      "required" => ["full_name"]
    })
  end

  deftool "deposit_list" do
    # vitrine: Liste ce que ton humain a poussé dans son espace perso et que la fleet ne porte pas encore.
    meta do
      name("List Deposits")

      description(
        "What your human has PUSHED to their personal space on this forge and that the fleet does " <>
          "not carry yet — the deposit candidates. There is no registry behind this: a repo " <>
          "outside every catalogue org is a candidate, a repo inside one is enrolled, and the " <>
          "LOCATION is the state. A candidate already carried under the same name by an org is " <>
          "filtered out (importing takes a COPY and leaves the original with its owner, so " <>
          "without that filter it would be offered again on every pass). " <>
          "Takes NO argument: the human is the one this fleet runs for. " <>
          ~s(Returns {"status":"listed","human":...,"candidates":["<login>/<name>", ...]}. ) <>
          "An unreachable org makes this REFUSE rather than return a short list — a list missing " <>
          "an org would offer to import what is already in."
      )
    end

    input_schema(%{"type" => "object", "properties" => %{}})
  end

  deftool "forge_list" do
    # vitrine: Liste les forges externes enregistrées par ton humain — le pool de publication, lecture seule.
    meta do
      name("List Forges")

      description(
        "The human's registered EXTERNAL forges (the pool they built with `lcars forge add`) — where a " <>
          "project could be published. Read-only; takes NO argument. Use it to PRESENT the forges " <>
          "when the human chooses where a project goes: linking it stays THEIR gesture, at their " <>
          "terminal (`lcars publish link <repo> --forge <name> --as <repo-dest>`), and you give them " <>
          "that command. Whether each forge's CLI is authenticated is a " <>
          "SEPARATE host check (`lcars forge status`), not this. Returns " <>
          "{\"status\":\"listed\",\"forges\":[{\"name\",\"host\",\"dest_host\",\"owner\"}, ...]}."
      )
    end

    input_schema(%{"type" => "object", "properties" => %{}})
  end

  deftool "deposit_import" do
    # credo:disable-for-next-line Credo.Check.Readability.MaxLineLength
    # vitrine: Adopte dans un catalogue un dépôt déposé par ton humain ; gate d'adoption à l'entrée, l'original reste chez lui.
    meta do
      name("Import Deposit")

      description(
        "Adopt a repo your human DEPOSITED in their personal space (`<login>/<name>`, from " <>
          "`deposit_list`) into a catalogue's org — the third import door, and the only one that " <>
          "takes a repo from outside every org. `catalogue` names the destination (its org IS its " <>
          "name). The full ADOPTION GATE runs on the way in: a foreign `.claude/` tree is refused " <>
          "en bloc, every `CLAUDE.md` goes through the reception filter, and the default branch is " <>
          "normalized to `main`. The source is NOT consumed — your human keeps their repo, the " <>
          "fleet works on its copy. Use `project_install` instead for a repo ALREADY in an org. " <>
          "FRAME IT ON THE WAY IN: `workflow_map` + `justification` declare the card and " <>
          "the WHY, exactly as on `project_create` — the card IS the criticality. Undeclared is " <>
          "not forbidden — the project lands on the default card and the declaration says " <>
          "it was never declared, which is a readable state rather than a hole. " <>
          "Returns {\"status\":\"imported\",\"repo\":...,\"from\":...}."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "source" => %{"type" => "string"},
        "catalogue" => %{"type" => "string"},
        "justification" => %{"type" => "string"},
        "workflow_map" => %{"type" => "string"}
      },
      "required" => ["source", "catalogue"]
    })
  end

  deftool "project_adopt" do
    # credo:disable-for-next-line Credo.Check.Readability.MaxLineLength
    # vitrine: Publie sur la forge un projet qui n'existait que sur le disque — l'inverse de l'import, le local jamais écrasé.
    meta do
      name("Adopt Project")

      description(
        "ADOPT a project that lives on the agent machine's DISK but not on the forge — the " <>
          "inverse of project_import: publishes the existing local content (repo created EMPTY, " <>
          "the local main is pushed as-is, ops face brought up, forge gate placed). Use it " <>
          "for a project someone built locally (or whose forge was lost) that the fleet should " <>
          "now work. The local content is NEVER overwritten. `name` = the local dirs' basename " <>
          "(kebab-case). The card/criticality declaration relays like project_create (present " <>
          "the catalogue first when the human declares; an existing committed declaration in the " <>
          "project is kept as-is). Refusals name the right verb: repo already on the forge → use " <>
          "project_import or project_open; no local main → nothing to adopt. Returns " <>
          "{\"status\":\"adopted\",\"repo\":...} like project_create."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "name" => %{"type" => "string"},
        "catalogue" => %{
          "type" => "string",
          "description" =>
            "The catalogue the project is enrolled INTO — its forge org, fixed for the project's " <>
              "life. REQUIRED like on project_create: adopting creates a repo, so the org is a " <>
              "declaration, never inferred."
        },
        "description" => %{"type" => "string"},
        "justification" => %{"type" => "string"},
        "workflow_map" => %{"type" => "string"}
      },
      "required" => ["name", "catalogue"]
    })
  end

  deftool "project_import" do
    # credo:disable-for-next-line Credo.Check.Readability.MaxLineLength
    # vitrine: Rapatrie un dépôt d'une forge externe (GitHub, GitLab, forge déclarée dans le pool) : historique complet, sens unique, via le gate d'adoption.
    meta do
      name("Import External Project")

      description(
        "IMPORT a repo from an EXTERNAL forge (github.com, gitlab.com, or a host the human declared " <>
          "in their pool, `lcars forge add --dest-host` — https URL, nothing else) into the " <>
          "fleet: full history repatriated, repo created in the org, the three faces + " <>
          "forge gate like project_import. ONE-WAY: the external origin is left behind (this " <>
          "is an import, never a mirror). THE ADOPTION GATE runs first (a foreign repo is the " <>
          "found-USB-key of the parking lot): a repo shipping a `.claude/` tree is REFUSED en " <>
          "bloc (we never adopt someone else's hooks), and every CLAUDE.md must pass the " <>
          "mechanical reception filter — on refusal NOTHING reaches the org; the human expurges " <>
          "at the source and retries. Default branch is normalized to `main` (a half-migrated " <>
          "repo with BOTH master and main is refused — the human settles which is real). " <>
          "Private repos: auth is the operator's WIRED git credential helper (gh/glab auth login, " <>
          "or their own helper) — the host clones with it, no token in chat, no env token. `url` = " <>
          "https repo URL; `name` = the kebab-case project " <>
          "name in our org. The card/criticality declaration relays like project_create. " <>
          "Returns {\"status\":\"imported_external\",\"repo\":...}."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "catalogue" => %{"type" => "string"},
        "url" => %{"type" => "string"},
        "name" => %{"type" => "string"},
        "justification" => %{"type" => "string"},
        "workflow_map" => %{"type" => "string"}
      },
      "required" => ["url", "name", "catalogue"]
    })
  end

  deftool "project_publish" do
    # vitrine: Publie un projet sur sa forge externe liée : un seul commit par-dessus le public, jamais forcé.
    meta do
      name("Publish to External Forge")

      description(
        "PUBLISH a project to its LINKED external forge (GitHub or GitLab): the tree of its code " <>
          "face goes out as ONE new commit on top of the public head — a hundred internal commits, " <>
          "one public commit — under the human's public identity, fast-forward, never forced, " <>
          "nothing already published moves, what changes passes the secret scan first. Publish when " <>
          "something the public face shows has changed and was merged — not after every PR. A " <>
          "VERSION adds `tag` (e.g. `v1.2.0`, semver) and an optional `title`: the tag goes with the " <>
          "commit, a release follows with every merged PR since the previous release as notes; on a " <>
          "public head that already carries the project, the tag alone. Tag when the project is " <>
          "worth a version, never to publish a doc. The FIRST publication of a project is its " <>
          "coming out: only when the human said so. " <>
          "An ARCHITECT publishes its own project only (omit `full_name`; another one is refused, " <>
          "`not_your_project`); starfleet does not publish (`forbidden_not_architect`), it reads " <>
          "`publish_info`. ASYNC: returns " <>
          ~s[{"status":"queued","repo":...} at once; the outcome — the commit's (or release's) url, ] <>
          "an empty url when nothing changed, or a failure — arrives later on the fleet bus " <>
          "(project_publish.done / .failed). The external token NEVER enters a pod: the gesture runs " <>
          "host-side. PREREQUISITE: the project is LINKED, the human's gesture at their terminal " <>
          "(`lcars publish link <repo>`). BEFORE asking again, read `publish_info`. Refused AT ONCE " <>
          "with `binding_without_identity` when the binding carries no public identity (one an " <>
          "agent wrote, before linking became the human's alone): `lcars publish link <repo>` " <>
          "freezes it. A public head that carries content the " <>
          "project does not have (an edit made on the forge's web page) is refused, nothing erased: " <>
          "that content comes back into the project first — report it, do not loop."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "full_name" => %{"type" => "string"},
        "tag" => %{"type" => "string"},
        "title" => %{"type" => "string"}
      }
    })
  end

  deftool "publish_info" do
    # vitrine: Dit comment un projet est lié à sa forge externe et ce qu'a donné sa dernière publication.
    meta do
      name("Publish Info")

      description(
        "READ how a project is LINKED to its external forge and what its LAST publication gave — " <>
          "before asking `project_publish` again, never instead of reading. Returns " <>
          ~s({"repo":...,"linked":true|false,"binding":{"dest_host","dest_repo","base","signe",) <>
          ~s("publish_name","publish_email",...},"last":{"outcome":"done"|"failed","at",) <>
          ~s("url"|"reason","reason_detail"}|null}. ) <>
          "Unlinked: the human links it (`lcars publish link`). A binding without " <>
          "`publish_email` cannot publish until the human runs `lcars publish link` on it. A last " <>
          "outcome `failed` names its cause: report it to the human, do not loop on it. " <>
          "An architect reads its own project (omit `full_name`; another one is refused); starfleet " <>
          "reads any project, named in `full_name` (the internal `owner/name`), and does not publish."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{"full_name" => %{"type" => "string"}}
    })
  end

  deftool "project_contribute" do
    # vitrine: Propose un changement du projet à un dépôt tiers : une PR/MR sous le nom de l'humain, essai d'abord.
    meta do
      name("Contribute to Upstream")

      description(
        "PROPOSE a project's change to one of its CORRESPONDENTS, a third-party target on " <>
          "GitHub or GitLab that starfleet linked: ONE new commit on top of the target's base, " <>
          "carrying what the project changed. `correspondent` names it; optional when the " <>
          "project has exactly one, refused when it has several and lists them " <>
          "(`correspondent_required`), refused when unknown (`unknown_correspondent`). At the " <>
          "launch the system measures the account's rights on the push place again: a push no " <>
          "longer allowed, or a measure that fails, refuses before any sas. " <>
          "NOTHING LEAVES AT ONCE: the commit waits in a SAS, a pull request on our forge that " <>
          "the CAPTAIN reads, edits (title, description) and approves, merges or closes. On his " <>
          "yes, the system alone pushes THAT commit fast-forward on `branch` and opens (or finds " <>
          "again) the pull/merge request, with the sas's text; closing the sas refuses it. It " <>
          "leaves under the HUMAN's public identity: show them a `dry_run: true` first — it " <>
          "creates nothing, no sas. A new call on the same `branch` replaces a sas not approved, " <>
          "and is refused while an approved one awaits its send; while one is open, approved or " <>
          "failing, its correspondent cannot be linked again nor removed. " <>
          "`title` is one line, `description` is Markdown text. Files of ours never leave " <>
          "(.lcars.json, .gitea/, any CLAUDE.md, any .claude). An ARCHITECT launches it for its " <>
          "own project only (omit `full_name`; another one is refused, `not_your_project`), the " <>
          "dry run first; the CAPTAIN approves in the sas, and the system sends. Starfleet does " <>
          "not contribute (`forbidden_not_architect`), it reads `contribute_info`. ASYNC: returns " <>
          ~s[{"status":"queued",...} at once; the outcome arrives later on the fleet bus and as an ] <>
          "info wake: the sas url, later the PR/MR url of the send (or its refusal, or a failed " <>
          "send, retried alone), the dry run's output (the commit's files, the set-aside paths; " <>
          "bounded, a cut says so), or the failure's cause. BEFORE asking again, read " <>
          "`contribute_info`: each sas with its state and the captain's reviews and comments. " <>
          "The external token NEVER enters a pod: the gesture runs host-side. " <>
          "Refused AT ONCE with `not_linked` when the project has no correspondent: STARFLEET " <>
          "links one (`lcars contribute link <repo> <correspondent> --cible <url>`, by its " <>
          "console, the same gesture as the human's terminal) — tell your human, who asks " <>
          "starfleet; you launch the sends, the captain approves each one in its sas. A " <>
          "CONFLICT with the target, or a " <>
          "refusal by the secret scan, comes back as a failure with its findings: report it to the " <>
          "human, do not loop on it. Admitting a finding happens at the human's terminal, no " <>
          "argument of this tool does it."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "full_name" => %{"type" => "string"},
        "correspondent" => %{"type" => "string"},
        "branch" => %{"type" => "string"},
        "title" => %{"type" => "string"},
        "description" => %{"type" => "string"},
        "dry_run" => %{"type" => "boolean"}
      },
      "required" => ["branch", "title", "description"],
      "additionalProperties" => false
    })
  end

  deftool "project_comment" do
    # vitrine: Répond sur une issue ou une PR/MR d'un dépôt tiers, pièces jointes comprises, essai d'abord.
    meta do
      name("Comment Upstream")

      description(
        "COMMENT on an issue or a PR/MR of one of the project's CORRESPONDENTS (a third-party " <>
          "target on GitHub or GitLab that starfleet linked): `on` (`issue` or `pr`) and " <>
          "`number` name it, `text` is the comment (Markdown), `attachments` optionally names a " <>
          "FLAT folder of your WORKSHOP, read as the forge holds it — commit and publish it " <>
          "(`workshop_publish`) first: non-empty UTF-8 text files only, no subfolder, no link, " <>
          "no binary. They are published first, as a public snippet of the target project " <>
          "(GitLab) or a public gist (GitHub), and their link is placed in the text where it " <>
          "carries `{{pieces}}`, else as its last paragraph. `correspondent` as for " <>
          "`project_contribute`: optional when the project has exactly one. At the launch the " <>
          "system measures the account's rights on the target again: commenting there, or " <>
          "attaching, measured `no` refuses before any sas; `unknown` does not (the forge " <>
          "decides at the send, the captain reads it before his yes). An issue or PR/MR that " <>
          "does not exist refuses. NOTHING LEAVES AT ONCE: the text and the attachments become " <>
          "the FILES of a SAS (`commentaire.md`, `pieces/`), a pull request on our forge the " <>
          "CAPTAIN reads, corrects by a commit and approves, or closes. What leaves is the head " <>
          "he approved, judged again (secret scan, internal references) — a push after his yes " <>
          "withdraws it. It leaves under the HUMAN's account and public identity: show them a " <>
          "`dry_run: true` first — it creates nothing, no sas, and shows the text, the " <>
          "attachments and the target. A new call on the same issue or PR/MR to the same " <>
          "correspondent replaces a sas not approved. A retry after a failed send never " <>
          "publishes nor posts twice. An ARCHITECT launches it for its own project only (omit " <>
          "`full_name`); starfleet does not. ASYNC: returns " <>
          ~s[{"status":"queued",...} at once; the outcome arrives as an info wake: the sas url, ] <>
          "later the comment's url (or its refusal, or a failed send, retried alone), the dry " <>
          "run, or the failure's cause — read `contribute_info` before asking again. A refusal " <>
          "of the secret scan or of an internal reference comes back with its cause: report it " <>
          "to the human, correct the content; nothing is admitted from here. The external " <>
          "token NEVER enters a pod: the gesture runs host-side."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "full_name" => %{"type" => "string"},
        "correspondent" => %{"type" => "string"},
        "on" => %{"type" => "string", "enum" => ["issue", "pr"]},
        "number" => %{"type" => "integer", "minimum" => 1},
        "text" => %{"type" => "string"},
        "attachments" => %{"type" => "string"},
        "dry_run" => %{"type" => "boolean"}
      },
      "required" => ["on", "number", "text"],
      "additionalProperties" => false
    })
  end

  deftool "project_series" do
    # vitrine: Propose une série de commits re-signée à un dépôt tiers, puis sa PR/MR ; essai d'abord.
    meta do
      name("Send a Series Upstream")

      description(
        "PROPOSE a SERIES of commits to one of the project's CORRESPONDENTS (a third-party " <>
          "target on GitHub or GitLab that starfleet linked), then its pull/merge request " <>
          "toward the correspondent's base. The LOT is a git BUNDLE of your WORKSHOP, read as " <>
          "the forge holds it — commit and publish it (`workshop_publish`) first —: `bundle` " <>
          "is its path, relative to the workshop's root; it holds ONE head whose commits " <>
          "descend LINEARLY (no merge, 100 commits at most) from `base`, the full sha of a " <>
          "commit the target has (B: the head of the branch a maintainer opened, or of the " <>
          "target's base). `place` is where it is pushed: `designated` — the branch `branch` " <>
          "a maintainer opened at the target for you (it exists, is not protected, its head " <>
          "is B or the head your previous series left there); `new` — a new branch at the " <>
          "target; `fork` — a new branch in the correspondent's fork, which must be a fork of " <>
          "the target: without one, launch it first with `project_fork`, through the sas. " <>
          "Never the base, the " <>
          "default branch nor a protected branch. At the launch the system measures the " <>
          "account's rights again: pushing there, or opening the PR/MR from there, measured " <>
          "`no` refuses; `unknown` does not (the captain reads it). EACH COMMIT is judged: a " <>
          "path of ours (.lcars.json, .gitea/, any CLAUDE.md, any .claude), an internal " <>
          "reference in its message, a secret in its diff or its message refuses the series; " <>
          "so does a conflict with the target's base; a base that moved since B, a PR/MR " <>
          "already open are said. The series is then RE-SIGNED once: same tree, same order, " <>
          "same message but its trailers — the internal ones removed, `Co-authored-by: Claude " <>
          "<noreply@anthropic.com>` added —, the HUMAN's public identity as author and " <>
          "committer. NOTHING LEAVES AT ONCE: B and the re-signed commits wait in a SAS, a " <>
          "pull request on our forge where the CAPTAIN reads each commit and approves, or " <>
          "closes; on his yes the system alone pushes EXACTLY those commits in one block, " <>
          "fast-forward, then opens (or finds again) the PR/MR with the sas's title and " <>
          "description, and reads it back. Show your human a `dry_run: true` first — it " <>
          "creates nothing, no sas, and shows each commit (message, author, files), the " <>
          "place, the branch and the findings. A new call on the same `branch` to the same " <>
          "correspondent replaces a sas not approved. `correspondent` as for " <>
          "`project_contribute`: optional when the project has exactly one. An ARCHITECT " <>
          "launches it for its own project only (omit `full_name`); starfleet does not. " <>
          "ASYNC: returns " <>
          ~s[{"status":"queued",...} at once; the outcome arrives as an info wake: the sas url, ] <>
          "later the PR/MR url with its read-back (or the refusal, or a failed send, retried " <>
          "alone), the dry run, or the failure's cause — read `contribute_info` before asking " <>
          "again. A refusal of the secret scan or of an internal reference comes back with " <>
          "its cause: report it to the human, correct the lot; nothing is admitted from here. " <>
          "The external token NEVER enters a pod: the gesture runs host-side."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "full_name" => %{"type" => "string"},
        "correspondent" => %{"type" => "string"},
        "bundle" => %{"type" => "string"},
        "base" => %{"type" => "string"},
        "place" => %{"type" => "string", "enum" => ["designated", "new", "fork"]},
        "branch" => %{"type" => "string"},
        "title" => %{"type" => "string"},
        "description" => %{"type" => "string"},
        "dry_run" => %{"type" => "boolean"}
      },
      "required" => ["bundle", "base", "place", "branch", "title", "description"],
      "additionalProperties" => false
    })
  end

  deftool "project_fork" do
    # vitrine: Crée le fork d'un dépôt tiers, ou relie une copie comme fork, par le sas ; essai d'abord.
    meta do
      name("Fork a Correspondent's Target")

      description(
        "FORK the target of one of the project's CORRESPONDENTS, as a send: `gesture` " <>
          "`create` forks it — into the human account's PERSONAL namespace and under the " <>
          "target's name by default; `namespace` names an organization or a group, " <>
          "`fork_name` another name —; `link` records an existing `copy` (`owner/name`) as a " <>
          "fork of the target, GitLab only, which needs the account's Owner role on that copy. " <>
          "A fork is a PUBLIC act at the third party: it shows in the target's network. " <>
          "Refused at the launch, nothing opened: a correspondent that already pushes " <>
          "elsewhere than its target (changing a fork is a relinking, starfleet's gesture), " <>
          "`link` on GitHub, a copy absent or not owned, a capability measured `no` " <>
          "(`fork_create`, `fork_link`; `unknown` does not refuse, the captain reads it), a " <>
          "name taken by a repository outside the target's network. A fork moves the " <>
          "correspondent's push place: it does not open while another sas aims at that " <>
          "correspondent, and while it lives no other send opens toward it. NOTHING LEAVES " <>
          "AT ONCE: the gesture becomes `fork.json`, the head of a SAS on our forge, which the " <>
          "CAPTAIN reads, may correct by a commit, and approves or closes; on his yes the " <>
          "system alone makes the gesture of the approved head (judged again; a fork already " <>
          "there at the expected name is taken up, never created twice), waits for the fork " <>
          "(asynchronous), checks it is in the target's network, then makes it — under the " <>
          "name THE FORGE GIVES — the correspondent's push place, its rights measured again. " <>
          "From then on `project_series` can push with `place` `fork`. Show your human a " <>
          "`dry_run: true` first — it creates nothing, no sas, and shows the gesture, the fork " <>
          "expected, the capability and the findings. `correspondent` as for " <>
          "`project_contribute`: optional when the project has exactly one. An ARCHITECT " <>
          "launches it for its own project only (omit `full_name`); starfleet does not. " <>
          "ASYNC: returns " <>
          ~s[{"status":"queued",...} at once; the outcome arrives as an info wake: the sas url, ] <>
          "later the fork's url (or the refusal, or a failed send, retried alone from its " <>
          "first step not done), the dry run, or the failure's cause — read `contribute_info` " <>
          "before asking again. The external token NEVER enters a pod: the gesture runs " <>
          "host-side."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "full_name" => %{"type" => "string"},
        "correspondent" => %{"type" => "string"},
        "gesture" => %{"type" => "string", "enum" => ["create", "link"]},
        "namespace" => %{"type" => "string"},
        "fork_name" => %{"type" => "string"},
        "copy" => %{"type" => "string"},
        "dry_run" => %{"type" => "boolean"}
      },
      "required" => ["gesture"],
      "additionalProperties" => false
    })
  end

  deftool "contribute_info" do
    # vitrine: Dit à quel amont un projet contribue et ce qu'a donné sa dernière contribution ou son dernier essai.
    meta do
      name("Contribute Info")

      description(
        "READ a project's CORRESPONDENTS (the third-party targets it can contribute to) and what " <>
          "its LAST contribution, comment or dry run gave — before sending again, never instead " <>
          "of reading. Returns " <>
          ~s({"repo":...,"linked":true|false,"correspondents":[{"name","forge","host",) <>
          ~s("dest_host","target","base","push_repo","fork","public_name","public_email",) <>
          ~s("capabilities":{"push":"yes"|"no"|"unknown",...},"measured_at",) <>
          ~s("measure","linked_by","linked_at","push_by","push_for","push_at"}],) <>
          ~s("last":{"outcome":"sas"|"done"|"essai"|) <>
          ~s("failed","at","correspondent","branch"|"kind","target","url"|"output"|"reason",) <>
          ~s("reason_detail"}|null,"sas":{"sas":[{"correspondent",) <>
          ~s("kind":"code"|"comment"|"series"|"fork",) <>
          ~s("target","branch","state":"ouvert"|"approuvé"|) <>
          ~s("en échec"|"destination changée"|"envoyé"|"fermé"|"illisible","url","waiting_for",) <>
          ~s("feedback":[{"kind","state","body"}],...}],"history":[...]}}. ) <>
          "`capabilities` are deduced from the account's rights measured at the link " <>
          "(`measure`, at `measured_at`); `unknown` is never presumed either way. `sas` " <>
          "lists each sas in place, read on the forge now, with the captain's reviews and " <>
          "comments (`feedback`): a contribution of code (`kind` `code`, its `branch`) or a " <>
          "comment (`kind` `comment`, its `target` `issue/<n>` or `pr/<n>`, the `capabilities` " <>
          "measured at its launch, the workshop folder of its attachments `pieces`, and its " <>
          "`steps`: the attachments' url, then the comment's) or a series (`kind` " <>
          "`series`, its `target` and `branch`, its `place`, the workshop bundle `lot`, its " <>
          "re-signed `commits`, the launch's `findings`, the `capabilities` measured, and its " <>
          "`steps`: the push, then the PR/MR's url with its `relecture`) or a fork (`kind` " <>
          "`fork`, its `target` the fork asked, its `gesture` `creer` or `relier`, the " <>
          "`capabilities` and `findings` of its launch, and its `steps`: the fork as the forge " <>
          "named it, ready, then the correspondent's push place); `history` is the " <>
          "trace's last lines, each naming its correspondent, sort and target: what was sent " <>
          "(a comment with its `url` and its attachments' `pieces_url`; a series with its " <>
          "`place`, its `commits`, its PR/MR `url` and its `relecture`; a fork with its " <>
          "`gesture`, the `fork` the forge rendered and its `url`), refused or failed, " <>
          "once the sas is gone. `fork` is null " <>
          "when the branch is pushed to the target itself; once a fork was sent, it is the " <>
          "correspondent's push place, `push_by` the system that set it, `push_for` who asked " <>
          "and `push_at` when. To get a fork, launch `project_fork`. " <>
          "`last.output` is the dry run with its " <>
          "line breaks, the form to show the human. No correspondent: starfleet links one " <>
          "(`lcars contribute link <repo> <correspondent> --cible <url>`, by its console). A last " <>
          "outcome `failed` names its cause: report it to " <>
          "the human, do not loop on it. An architect reads its own project (omit `full_name`; " <>
          "another one is refused); starfleet reads any project, named in `full_name` (the internal " <>
          "`owner/name`)."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{"full_name" => %{"type" => "string"}}
    })
  end

  deftool "project_close" do
    # vitrine: Met un projet en pause : la fleet s'arrête dessus, disque et forge intacts, réversible (≠ delete).
    meta do
      name("Close Project")

      description(
        "CLOSE a project: stops the fleet ON it — disk and forge stay INTACT (≠ project_delete: " <>
          "nothing is destroyed, this is a pause, fully reversible). The running brick finishes; " <>
          "the NEXT ticket never starts. Mechanics: an OPEN marker issue (`[lcars-parked]` title) " <>
          "holds the closed state on the forge — visible in the UI, no hidden state. The " <>
          "project's architect stops (it comes back at reopen). REOPEN: `project_open` (immediate " <>
          "full reopen, clears the marker), or a human closing the marker issue in the forge UI " <>
          "(the rail resumes; the architect self-respawns at the first pending escalation). " <>
          ~s(`full_name` = `owner/name`. Returns {"status":"closed","outcome":"closed"|) <>
          "\"already_closed\",\"marker_issue\":N,\"architect\":...}."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "full_name" => %{"type" => "string"}
      },
      "required" => ["full_name"]
    })
  end

  deftool "project_revise_card" do
    # vitrine: Révise la carte de validation : la criticité gravée reçoit une révision tracée, sur les tickets futurs.
    meta do
      name("Revise Project Card")

      description(
        "REVISE the validation card of an EXISTING project: the declaration engraved at " <>
          "project_create gets a tracked revision (a C0 PoC that grew serious no longer keeps its " <>
          "fast-track for life). Same doctrine as project_create: PRESENT the catalogue first " <>
          "(`card_list`) and let the HUMAN choose — the card choice IS the criticality " <>
          "declaration, you advise, you never decide. `justification` REQUIRED: the WHY of the " <>
          "revision, committed with the declaration in the project's repo (git history is the " <>
          "ledger). The branch protection re-sizes itself on the new card's jury in the same act. " <>
          "RELAY to the human: tickets already routed keep their engraved card — the revision " <>
          "applies to FUTURE tickets only. `full_name` = `owner/name`. Returns " <>
          ~s({"status":"card_revised","outcome":"revised"|"unchanged","card":...,) <>
          ~s("previous_card":...}; "unchanged" = the identical declaration already stands ) <>
          "(honest no-op, nothing pushed). OPTIONAL `max_fan` = how many tickets THIS project may " <>
          "run at once (1..15). Omit it and the fleet default answers; set it to 1 to watch one " <>
          "pipeline end to end WITHOUT slowing the other projects down."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "full_name" => %{"type" => "string"},
        "workflow_map" => %{"type" => "string"},
        "justification" => %{"type" => "string"},
        "max_fan" => %{"type" => "integer", "minimum" => 1, "maximum" => 15}
      },
      "required" => ["full_name", "workflow_map", "justification"]
    })
  end

  deftool "project_reset_ci_rail" do
    # vitrine: Remet le rail CI d'un projet a l'etat livre — la sortie quand un ci.yml casse bloque toutes les PR.
    meta do
      name("Reset Project CI Rail")

      description(
        "REWRITES the project's CI rail on `main` from the shipped template, and pushes it. THE " <>
          "ESCAPE HATCH OF THE FLOOR: `main` protection requires a `CI / *` status from EVERY " <>
          "project, and a BROKEN `ci.yml` (image without `node`, a `runs-on:` no runner serves, " <>
          "the workflow renamed away from `CI`) produces none — so NO pull request can merge, and " <>
          "nobody can repair it on the forge: humans are `read` there. This verb puts back the " <>
          "shipped rail, green by construction. IT OVERWRITES, and that is its whole point: the " <>
          "existing file IS the defect. `justification` REQUIRED — it replaces someone's work, it " <>
          "is not played by accident. RELAY to the human: a pull request ALREADY open keeps its " <>
          "own rail until its producer fixes it or merges `main` into it; this repairs the SOURCE the next " <>
          ~s(branches inherit. `full_name` = `owner/name`. Returns {"status":"ci_rail_reset",) <>
          ~s("outcome":"reset"|"unchanged","files":[...]}; "unchanged" = the shipped ) <>
          "rail already stands (honest no-op, nothing pushed)."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "full_name" => %{"type" => "string"},
        "justification" => %{"type" => "string"}
      },
      "required" => ["full_name", "justification"]
    })
  end

  deftool "project_delete" do
    # vitrine: Détruit un projet entièrement. Irréversible, fail-closed (force), désarmé par défaut.
    meta do
      name("Delete Project")

      description(
        "DELETE a project entirely: stops its architect, deletes the forge repo (branch-protection " <>
          "falls with it), and removes the 3 local face folders. IRREVERSIBLE, and it destroys " <>
          "WHATEVER `full_name` you pass → FAIL-CLOSED: it does NOTHING unless you pass `force: true` to " <>
          "confirm the destruction (there is no safe auto-detect — an imported repo has real content with " <>
          "0 fleet issues/PRs). Use it to RETIRE a project, or to clean up a FAILED `project_create` " <>
          "(`force: true`) then re-create on clean ground. `full_name` = `owner/name`. Without force → " <>
          "error `force_required`. DISARMED BY DEFAULT on most deployments: if you get " <>
          "`delete_project_disabled`, the tool is switched off for this whole fleet — that is not " <>
          "something you can work around, and it is not a reason to reach for another gesture. " <>
          ~s(Report it to your human and stop. Returns {"status":"deleted","repo":...,) <>
          ~s("binding":...}: a publish binding without public identity is `removed`; one the ) <>
          "human linked (or unreadable) is `set_aside` under ~/.lcars/publish/.retirees — out of " <>
          "the project's name, so a project re-created under it inherits no destination — or " <>
          "`kept` in place when it could not be moved: tell your human either way."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "full_name" => %{"type" => "string"},
        "force" => %{"type" => "boolean"}
      },
      "required" => ["full_name"]
    })
  end

  deftool "issue_status" do
    # vitrine: Donne l'état d'un ticket délégué (issue + PR) : outcome, revue, verdicts — la trace survit au merge.
    meta do
      name("Get Issue Status")

      description(
        "Check the state of a delegated issue of YOUR project (issue + linked PR). " <>
          ~s(`number` = the issue number. Returns {"issue":N,"title":...,"outcome":...} ) <>
          "plus \"pr\" only when there is something true to say. `outcome` values: " <>
          "\"merged\" (closed BY the merge — the delivery proof; only chain issue N+1 on this) | " <>
          "\"closed_without_merge\" (closed WITHOUT delivery: abandon/rejection — do NOT chain) | " <>
          "\"explored\" (an `exploration` ticket closed with its result note: the PoC is KEPT on " <>
          "the ticket's branch, given as \"branch\", with NO PR and NOTHING merged into main — it " <>
          "is not a delivery: do NOT chain a `code` ticket on it as on a merge; an idea worth " <>
          "keeping goes to main through a new `code` ticket) | " <>
          ~s["in_review" (PR open, review running) | "open" (no PR yet) | ] <>
          "\"unknown\" (forge unreachable — retry, decide nothing on it). " <>
          "`pr` = {number,state,merged,review,verdicts,reviews} of the fleet PR — the review trail " <>
          "SURVIVES the merge (how it was judged stays readable after delivery). `review` is the " <>
          ~s(merge gate's own predicate: "approved" | "pending" | "changes_requested" | ) <>
          ~s["no_jury" | "unknown" (read failed). `verdicts` maps each judge to its verdict; ] <>
          ~s(`reviews` gives the SUBSTANCE of each one — [{"login","verdict",) <>
          ~s("submitted_at","body"}], oldest first. Two approvals are the same value in ) <>
          "`verdicts` and are not the same thing: read `body` and `submitted_at` before treating " <>
          "a verdict as a judgement. An empty `body` is a fact, not a missing field. The " <>
          "`reviews` key is ABSENT when no verdict is in force. The `pr` key is ABSENT when no " <>
          ~s[fleet PR exists (nothing to say); {"error":"forge_unreachable"} means the PR read ] <>
          "failed — never confuse it with 'no PR'."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "number" => %{"type" => "integer"}
      },
      "required" => ["number"]
    })
  end

  deftool "exploration_snapshot" do
    # vitrine: Pose dans ton atelier une copie de lecture de la branche d'une exploration close, avec son journal.
    meta do
      name("Exploration Snapshot")

      description(
        "TAKE a READ copy of the kept branch of a CLOSED EXPLORATION of YOUR project (the " <>
          "`exploration` card closes on its branch `lcars/issue-<n>-<role>`, no PR, nothing in " <>
          ~s[main: `issue_status` says "explored" with its "branch") into your workshop face, ] <>
          "under `explored/<branch>/`, with the journal of the branch's commits since its base " <>
          "(where it leaves main). Name it by `number` (the ticket) OR `branch`; `path` copies " <>
          "one sub-path of the tree only. The system reads the forge: nothing is pushed, no CI " <>
          "runs, the branch stays as it is; instruction files (`CLAUDE.md`, `.claude/`) are " <>
          "quarantined, symbolic links removed, 500 MB at most. Taking it again replaces the " <>
          "copy. THE COPY IS YOURS ALONE: it stays out of your workshop's history " <>
          "(`.gitignore`), `workshop_publish` does not push it, and a producer or a judge only " <>
          "receives your workshop's commits — what a ticket must read, commit it in your " <>
          ~s[workshop or pass it as a `lot`. Returns {"path","commit","base","bytes","files",] <>
          ~s("log":[{"sha","title","author","date"}],...}. Refusals: `not_your_project`, ) <>
          "`not_an_exploration_branch` (only `lcars/issue-<n>-*`), `not_a_closed_exploration`, " <>
          "`several_branches` (listed: call again with `branch`), `no_branch`, " <>
          "`branch_not_found`, `path_not_found`, `snapshot_too_large`."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "number" => %{"type" => "integer"},
        "branch" => %{"type" => "string"},
        "path" => %{"type" => "string"},
        "repo" => %{"type" => "string"}
      }
    })
  end

  deftool "scratch" do
    # credo:disable-for-next-line Credo.Check.Readability.MaxLineLength
    # vitrine: Pose une pensée dans le brouillon du workshop, geste réflexe : le système commit/pousse ; ça ajoute seulement, ne coupe jamais.
    meta do
      name("Scratch")

      description(
        "Park a thought in your workshop scratchpad — one argument, no ceremony, and the system " <>
          "commits and pushes it for you. Your note lands as its own markdown block, stamped and " <>
          "closed by a rule, so it stays readable however you wrote it: keep your line breaks, " <>
          "your lists, your snippet. USE IT AS A REFLEX, not as a decision: the moment a " <>
          "point stabilises in a conversation (a conclusion, an arbitration, a constat, a " <>
          "reasoned refusal), drop it here and go on with the next point. The criterion is the " <>
          "NATURE of the exchange, never how important it feels — an importance judgement, late " <>
          "in a context, always answers 'not enough'. " <>
          "WHY IT EXISTS: your session level is ephemeral by definition and a compaction eats it " <>
          "whole; the vendor's own memory is OFF for every pod here. What you did not write is " <>
          "gone, and you will not know it is gone. " <>
          "This tool only ADDS — that is what makes the file trustworthy while the flow runs. " <>
          "Cleaning it is a separate, deliberate act: at triage you open the file yourself and " <>
          "cut, sending what remains to be done to `backlog.md`, what is specified to `plans/`, " <>
          "then commit that triage and publish it (`workshop_publish`) BEFORE your next note: a " <>
          "note lands on " <>
          "the forge first, and your unpublished edits of the file hold it out of your face. " <>
          "A note the forge does not take comes back as an error (`note_not_recorded`): nothing " <>
          "was written, send it again. " <>
          "Notes belong to THIS project's workshop; there is no other place to aim."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "note" => %{"type" => "string"}
      },
      "required" => ["note"]
    })
  end

  deftool "workshop_publish" do
    # credo:disable-for-next-line Credo.Check.Readability.MaxLineLength
    # vitrine: Publie sur la forge ce que tu as commite dans l'atelier du projet ; ce qui n'est pas commite est nomme.
    meta do
      name("Publish Workshop")

      description(
        "Publish the commits of your project's workshop face that the forge does not have yet — " <>
          "YOUR commits, as you wrote them: commit first (git add, git commit, in the project's " <>
          "language), then call this. USE IT when a document is worth keeping outside this " <>
          "container: a spec, a plan, a backlog, a cadrage, a source you imported. " <>
          "WHY IT EXISTS: a pod never pushes (publication is a system act); the system judges " <>
          "what leaves (identities, secrets, harness files) and pushes it, it never commits in " <>
          "your place. What you have not committed does not leave: the receipt names it " <>
          "(`not_committed`). A refusal undoes nothing — it says what to fix. " <>
          "`scratch` is for a thought in the flow; this is for a document you are done writing."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{}
    })
  end

  deftool "ready_room_send" do
    # vitrine: Envoie un fichier publié de ton atelier dans la ready room d'un autre projet.
    meta do
      name("Send to Ready Room")

      description(
        "Send ONE file of your workshop into the ready room of ANOTHER project of this machine — " <>
          "it lands in `ready-room/<your org>/<your project>/<file name>` of that project's " <>
          "workshop, where its architect reads what other projects hand it. USE IT when a " <>
          "document of yours (a spec, a note, an analysis) is needed by another project's team: " <>
          "messaging carries words, this carries the file. WHAT LEAVES IS WHAT IS PUBLISHED: " <>
          "the file is read on the forge, in your project's workshop — commit it and publish it " <>
          "(`workshop_publish`) first. Your own `ready-room/` is not relayed (nobody here judged " <>
          "it). `project` is the destination's slug; `path` the file's path in your workshop " <>
          "(e.g. `plans/cadrage.md`). Sending the same name again replaces YOUR copy there (the " <>
          "old one stays in the history). A refusal says what to do; nothing is sent then."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "project" => %{"type" => "string", "pattern" => "^[a-z0-9][a-z0-9-]*$"},
        "path" => %{"type" => "string", "minLength" => 1}
      },
      "required" => ["project", "path"]
    })
  end

  deftool "escalation_list" do
    # vitrine: Liste les escalades de ton projet qui attendent ton arbitrage.
    meta do
      name("List Escalations")

      description(
        "List the escalations of YOUR project awaiting YOUR arbitration (issues labelled " <>
          "`lcars-awaits-arch`): a role (scoper/engineer/gatekeeper) hit `escalate_user` and " <>
          "handed the decision back to you. The wake (\"ton tour\") only signals THAT there is work; " <>
          "THIS reads WHAT. Returns each awaiting issue with `number`, `title` and `verdict` (the " <>
          "worker's escalation comment — the reasoning). Then act: fix + re-`issue_create`, say your " <>
          "decision on the thread with `issue_comment`, or bring it to your human. " <>
          "⚠ NONE OF THOSE RESOLVES THE ESCALATION. Only `submit_result` on this work item " <>
          "does: it is what drains the `lcars-awaits-arch` label and lets the poller serve the " <>
          "next step. Comment and stop, and the ticket stays in your inbox forever while the " <>
          "fleet re-kicks you about it. Speaking is not deciding. " <>
          "No arguments — it is your project's inbox."
      )
    end

    input_schema(%{"type" => "object", "properties" => %{}, "required" => []})
  end

  deftool "toolchain_request" do
    # credo:disable-for-next-line Credo.Check.Readability.MaxLineLength
    # vitrine: Demande un outil que le conteneur n'a pas (compilateur, runtime, cross) ; un humain admin approuve — pas pour une dépendance de projet.
    meta do
      name("Request a Toolchain")

      description(
        "ASK FOR A TOOL THE CONTAINER DOES NOT HAVE — a compiler, a language runtime, a cross " <>
          "toolchain, a system library your build needs. Use it ONLY when you are BLOCKED: you " <>
          "tried, and the tool is absent. Not to tidy an environment you find sparse.\n" <>
          "⚠ THIS IS NOT HOW YOU INSTALL A PROJECT DEPENDENCY. A python module, an npm package, a " <>
          "crate belong to your project's OWN manifest (`pyproject.toml`, `package.json`, " <>
          "`Cargo.toml`): you commit them there and they install in your workspace, with no " <>
          "privilege and no approval. This tool is for what lives OUTSIDE your project and is " <>
          "shared by EVERY pod on this container — which is exactly why a human has to say yes.\n" <>
          "⚠ NOR FOR A TOOLCHAIN THAT ONLY BUILDS OR TESTS YOUR PROJECT. An SDK, a cross toolchain " <>
          "(esp-idf, an arm sysroot) your build needs is not installed: if you hold `ci_trial`, it " <>
          "runs on the runner, in its image — `container:` in a `trial-*.yml` you commit — and every " <>
          "pod's container stays as it is. This tool is for what YOUR POD needs to work.\n" <>
          "WHAT HAPPENS: the fleet renders your fields as a declaration, opens a pull request on " <>
          "the container's manifest, and A HUMAN ADMIN APPROVES OR REFUSES IT. Nothing installs until " <>
          "they do. If you are working a WORK ITEM, it is put on hold and RE-DISPATCHED once the " <>
          "tool is there — you do not wait for it: you stop, and a later pod picks the item up " <>
          "with the tool in place. If you have NO work item (you are anticipating a need rather " <>
          "than blocked on one), the request still opens: nothing is put on hold, and nothing is " <>
          "re-dispatched, because there is no ticket waiting.\n" <>
          "EXACTLY ONE of `apt`, `installer` or `sysroot` per request — they act on different " <>
          "places, and two in one diff would make the human approve one effect for another.\n" <>
          "ONE DECLARATION PER `ecosystem`, AND YOUR REQUEST REPLACES IT: to correct a tool " <>
          "already declared (a missing `bin`, another version), ask again for that ecosystem with " <>
          "the WHOLE declaration plus your change; asking again before it is merged rewrites " <>
          "your own pending request. Against a MERGED declaration, a request that omits a field or " <>
          "entry is refused AT ONCE with the current declaration to start from — or, when the " <>
          "drop is intended, sent with `replace: true`. A form change, or a request that changes " <>
          "nothing, is refused.\n" <>
          "`evidence` is read BY THE HUMAN and by nobody else: paste the error that stopped you, " <>
          "VERBATIM. It is what they judge on, and a request whose evidence is a paraphrase gets " <>
          "refused for lack of one.\n" <>
          ~s(Returns {"status":"toolchain_requested","pr":N}. An ADMIN's refusal comes back on ) <>
          "your ticket; it is not a failure of this call."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "ecosystem" => %{
          "type" => "string",
          "pattern" => "^[a-z][a-z0-9-]{1,31}$",
          "description" =>
            "What this enables, in one token — `python`, `node`, `rust`, `cross-arm64`. It names " <>
              "the FAMILY, not the package: it is the key the container converges on, and the word the " <>
              "human reads first."
        },
        "apt" => %{
          "type" => "object",
          "description" =>
            "HOST packages, native architecture, into the container's /usr. Monotone: adding one never " <>
              "breaks what worked.",
          "properties" => %{
            "packages" => %{
              "type" => "array",
              "items" => %{"type" => "string", "pattern" => "^[a-z0-9][a-z0-9+.:-]*$"}
            }
          },
          "required" => ["packages"],
          "additionalProperties" => false
        },
        "installer" => %{
          "type" => "object",
          "description" =>
            "An OFFICIAL installer for an SDK apt cannot serve (rustup, a Zephyr/west workspace, " <>
              "esp-idf). The human approves the installer's IDENTITY and its pin, not each command " <>
              "it runs. Three shapes: a SCRIPT (`#!`, played by `sh`, no arguments) by default; an " <>
              "ARCHIVE with `archive`; an official BINARY installer (an ELF) with `run: binary` and " <>
              "its `args`. It runs in its installed tree, with `HOME` at the tree, " <>
              "`CARGO_HOME=<tree>/cargo` and `RUSTUP_HOME=<tree>/rustup`, and stdin closed. " <>
              "Rustup, for instance: `name: rustup-init`, the `rustup-init` url of your target " <>
              "(`https://static.rust-lang.org/rustup/archive/<version>/<target>/rustup-init`) and " <>
              "its official sha256, `run: binary`, `args: [-y, --no-modify-path, --profile, " <>
              "minimal, --default-toolchain, <version>]`, `bin: [cargo/bin]`, " <>
              "`env_script: cargo/env` — `cargo/`, not `.cargo/`: rustup installs under " <>
              "`CARGO_HOME`. A binary runs under its `name`, and rustup picks its mode from that " <>
              "name: it must be `rustup-init`. Pods then get `RUSTUP_HOME` (never `CARGO_HOME`: " <>
              "cargo writes to `~/.cargo`) and `RUSTUP_AUTO_INSTALL=0`: the tree is read-only, " <>
              "so a component or version it lacks is reported missing, never downloaded.",
          "properties" => %{
            "name" => %{"type" => "string", "pattern" => "^[a-z][a-z0-9-]{1,31}$"},
            "url" => %{"type" => "string", "pattern" => "^https://"},
            "version" => %{"type" => "string"},
            "sha256" => %{"type" => "string", "pattern" => "^[a-f0-9]{64}$"},
            "env_script" => %{
              "type" => "string",
              "description" =>
                "Path, RELATIVE to the installed tree, of the script the SDK ships to set its " <>
                  "environment. Your pod never runs it: the container plays it once and freezes the " <>
                  "result. Without it the SDK installs and no pod can use it."
            },
            "archive" => %{
              "type" => "string",
              "enum" => ["zip", "tar.gz", "tar.xz"],
              "description" =>
                "The url is an ARCHIVE, not an installer script (Ghidra ships a .zip): it is " <>
                  "extracted into the tree instead of run. An archive url without it is refused."
            },
            "run" => %{
              "type" => "string",
              "enum" => ["binary"],
              "description" =>
                "The url is an executable ELF (rustup-init), not a script: it is executed " <>
                  "directly, with `args`, without a shell. Not with `archive`; a non-ELF artifact " <>
                  "is refused."
            },
            "args" => %{
              "type" => "array",
              "items" => %{"type" => "string", "pattern" => "^[A-Za-z0-9._+=:,@/-]+$"},
              "description" =>
                "The arguments of a `run: binary` installer, one per entry, passed EXACTLY as " <>
                  "written — nothing is added for you, so declare what makes it non-interactive " <>
                  "(`-y`). Simple values only: letters, digits and `. _ + = : , @ / -`; no space, " <>
                  "no quote, no shell character."
            },
            "bin" => %{
              "type" => "array",
              "items" => %{
                "type" => "string",
                "pattern" => "^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$"
              },
              "description" =>
                "Directories, RELATIVE to the installed tree, put first on every pod's PATH — " <>
                  "how a tool shipped as an archive becomes callable (e.g. " <>
                  "`ghidra_11.4.2_PUBLIC/support` for `analyzeHeadless`)."
            }
          },
          "required" => ["name", "url", "version", "sha256"],
          "additionalProperties" => false
        },
        "sysroot" => %{
          "type" => "object",
          "description" =>
            "A cross-compilation sysroot, ASSEMBLED from the target's own repositories — never " <>
              "taken off a running board. Declare the sources the target itself uses and the " <>
              "packages you link against; the closure is resolved for you.",
          "properties" => %{
            "arch" => %{"type" => "string", "pattern" => "^[a-z0-9]+$"},
            "sources" => %{"type" => "array", "items" => %{"type" => "string"}},
            "keyring" => %{"type" => "string"},
            "packages" => %{
              "type" => "array",
              "items" => %{"type" => "string", "pattern" => "^[a-z0-9][a-z0-9+.:-]*$"}
            }
          },
          "required" => ["arch", "sources", "packages"],
          "additionalProperties" => false
        },
        "egress_hosts" => %{
          "type" => "array",
          "items" => %{"type" => "string", "pattern" => "^[*a-zA-Z0-9._-]+$"},
          "description" =>
            "The registry hosts this ecosystem needs — a package manager the container has installed " <>
              "but cannot reach is a tool you still do not have. Hostnames only: no scheme, no " <>
              "port, no path."
        },
        "evidence" => %{
          "type" => "string",
          "description" =>
            "THE ERROR THAT STOPPED YOU, verbatim. Read by the human who decides, never by the " <>
              "machine that applies."
        },
        "replace" => %{
          "type" => "boolean",
          "description" =>
            "Set ONLY after a refusal showed you the current declaration, when your request " <>
              "drops some of it ON PURPOSE (a version whose `bin` directory changed): the " <>
              "dropped entries are listed at the top of the PR for the admin who signs."
        }
      },
      "required" => ["ecosystem", "evidence"],
      "additionalProperties" => false
    })
  end

  deftool "card_list" do
    # credo:disable-for-next-line Credo.Check.Readability.MaxLineLength
    # vitrine: Liste le catalogue des cartes de validation, à présenter au cadrage : choisir la carte, c'est déclarer la criticité.
    meta do
      name("List Workflow Cards")

      description(
        "List the validation-card catalogue (the canon workflow maps). Use it DURING project framing, " <>
          "BEFORE project_create: the card choice IS the criticality declaration (naming a card = declaring), " <>
          "so PRESENT the catalogue to the human and let THEM choose — you may pre-filter or advise from the " <>
          "framing facts (mains voltage? cuts fingers? how long will it live?), you never decide for them. " <>
          "Each entry carries `name` (the LOADABLE id — pass it as project_create's `workflow_map`), " <>
          "`declared_name` (the card's self-declared label, reference only), `presentation` (FR, show it " <>
          "to the human VERBATIM — it states the card's positioning and judges), " <>
          "`jury` (the PR judges the card convenes) and `steps`. Cards marked TECHNIQUE are fleet tooling, " <>
          "not for real projects. It REFUSES rather than hand back an empty offer: no installed " <>
          "catalogue carries cards (a DEPLOYMENT fact — ask `catalogue_list` what this container serves), " <>
          "or the catalogue was scanned and offers nothing declarable. Never work around a refusal " <>
          "with a card of your own: naming a card IS declaring criticality. No arguments."
      )
    end

    input_schema(%{"type" => "object", "properties" => %{}, "required" => []})
  end

  deftool "catalogue_list" do
    # credo:disable-for-next-line Credo.Check.Readability.MaxLineLength
    # vitrine: Liste les catalogues que ce conteneur sert — l'offre dans laquelle un projet est enrôlé, en amont du choix de la carte.
    meta do
      name("List Catalogues")

      description(
        "The catalogues this container SERVES — the offer a project is enrolled INTO. Present it BEFORE " <>
          "`card_list` during framing: a card belongs to a catalogue, and `project_create` REFUSES a " <>
          "catalogue that is not installed here. Each entry carries `name` (the catalogue's DECLARED " <>
          "identity — pass it as project_create's `catalogue`; it is also its forge org), `bundled` " <>
          "(ships inside the release, so always available and never removable) and `default_card` " <>
          "(the card a project takes when it declares none — absent when the catalogue ships no " <>
          "card). `unreadable` names installed material whose manifest yields no declared name — " <>
          "absent, unparseable or without one: it is served by nothing, the cause is `lcars " <>
          "catalogue verify`'s to name. Do NOT derive this list from " <>
          "`card_list` — a catalogue shipping no card is invisible there. It REFUSES rather than " <>
          "hand back an empty offer: this container always serves at least the catalogue carried by the " <>
          "release, so an empty one means its material is broken, not absent. The result is " <>
          "DISPLAYED as it stands: do not repeat it, answer what was asked of it. No arguments."
      )
    end

    input_schema(%{"type" => "object", "properties" => %{}, "required" => []})
  end

  deftool "issue_list" do
    # vitrine: Liste les tickets ouverts de ton projet — le tableau de situation, pas seulement ta boîte.
    meta do
      name("List Issues")

      description(
        "List the OPEN tickets of YOUR project — the situation board, not just your inbox " <>
          "(`escalation_list` shows ONLY the issues awaiting YOUR arbitration; this shows " <>
          "everything in flight, including tickets a human opened without you). Each entry: " <>
          "`number`, `title`, `labels` (`wfmap/*` names the ticket's card, `stage/*` its step, " <>
          "`wait/*` why it waits, `destination/workshop` its face, `lcars-in-flight` and " <>
          "`lcars-awaits-*` its locks). Closed tickets do not appear — track a specific " <>
          "delegation with `issue_status`, read a full thread with `issue_get`. No arguments — " <>
          "it is your project's board."
      )
    end

    input_schema(%{"type" => "object", "properties" => %{}, "required" => []})
  end

  deftool "issue_get" do
    # vitrine: Lit un ticket en entier : corps + fil de commentaires, la conversation.
    meta do
      name("Get Issue")

      description(
        "READ a ticket of YOUR project in full: body + comment thread, oldest first — the " <>
          "CONVERSATION, where `issue_status` renders a tracking VERDICT. Use it before " <>
          "replying with `issue_comment` (never answer a thread you have not read), and to read " <>
          "what a human or a worker wrote back to you. `number` = the issue number. Returns " <>
          ~s({"issue":N,"title","state","body","labels","comments":[{"author",) <>
          ~s("body","created_at"}]}. A gatekeeper verdict the runtime archived comes WHOLE in ) <>
          "\"archived_verdict\" beside its comment, read from the project's ops face at the " <>
          "version it cites (\"archived\"), even when the comment shows only its start. " <>
          ~s(If "comments" is ABSENT and "comments_error":) <>
          "\"forge_unreachable\" is set, the THREAD read failed — retry; never treat it as an " <>
          "empty thread."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "number" => %{"type" => "integer"}
      },
      "required" => ["number"]
    })
  end

  deftool "issue_comment" do
    # vitrine: Poste un commentaire sur un ticket, en ton nom — typiquement pour répondre à une escalade.
    meta do
      name("Comment Issue")

      description(
        "Post a comment on an issue of YOUR project IN YOUR OWN NAME (the architect role account) — " <>
          "a word to the HUMANS who read the ticket. It reaches NO worker: pods never read the " <>
          "forge. To answer an escalation so that the workers dispatched next receive your " <>
          "decision, use `issue_arbitrate`; to change what the ticket asks, `issue_create` with " <>
          "`supersedes`. `number` = the issue number. `body` = your comment (markdown). " <>
          "Returns {\"status\":\"commented\",\"number\":...}."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "number" => %{"type" => "integer"},
        "body" => %{"type" => "string"}
      },
      "required" => ["number", "body"]
    })
  end

  deftool "dependency_add" do
    # credo:disable-for-next-line Credo.Check.Readability.MaxLineLength
    # vitrine: Déclare qu'un ticket dépend d'un autre, après coup — bloque la clôture du dépendant tant que le bloqueur est ouvert.
    meta do
      name("Add Dependency")

      description(
        "Declare that a ticket of YOUR project DEPENDS ON another, after both exist. " <>
          "`number` = the ticket that waits. `blocker` = the ticket it waits for. Use it when the " <>
          "order between two bricks becomes clear only after you created them — stated in a brief " <>
          "instead, the constraint holds only as long as someone reads it. READ THE `portee` FIELD " <>
          "OF THE ANSWER: if `number` is ALREADY in flight, this edge does NOT stop it (the " <>
          "admission gate reads blockers when a step STARTS, and that reading already happened) — " <>
          "what it blocks is the CLOSURE of `number` until the blocker is resolved. To order work " <>
          "that has not started, use `issue_create` with `depends_on`. An edge already there (open " <>
          "or closed blocker) answers `edge` = `already_present`: nothing was written, nothing " <>
          "needs repairing. Returns " <>
          "{\"issue\":N,\"blocker\":N,\"edge\":\"added\",\"portee\":\"...\"}."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "number" => %{"type" => "integer"},
        "blocker" => %{"type" => "integer"}
      },
      "required" => ["number", "blocker"]
    })
  end

  deftool "dependency_remove" do
    # vitrine: Lève une dépendance ; lever le dernier bloqueur rend le ticket clôturable.
    meta do
      name("Remove Dependency")

      description(
        "LIFT a dependency between two tickets of YOUR project — the inverse of " <>
          "`dependency_add`. `number` = the ticket that was waiting. `blocker` = what it waited " <>
          "for. Lifting the LAST blocker makes `number` closable immediately: the forge holds " <>
          "nothing back any more. Use it when an order you declared turns out not to apply — not " <>
          "to unblock a ticket whose blocker is simply late (that one is still real work). " <>
          "An edge already gone answers `edge` = `already_absent`: nothing was written, nothing " <>
          "needs repairing. " <>
          "Returns {\"issue\":N,\"blocker\":N,\"edge\":\"removed\",\"portee\":\"...\"}."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "number" => %{"type" => "integer"},
        "blocker" => %{"type" => "integer"}
      },
      "required" => ["number", "blocker"]
    })
  end

  deftool "emergency_stop" do
    # credo:disable-for-next-line Credo.Check.Readability.MaxLineLength
    # vitrine: Le frein : ferme tout ce que la fleet a en vol — pour casser un emballement. Le travail en cours est perdu.
    meta do
      name("Emergency Stop")

      description(
        "STOP everything the fleet has in flight, across every open project. Use it to break a " <>
          "runaway — a dispatch loop, pods respawning without end. It CLOSES tickets, it does not " <>
          "kill pods: killing pods resets nothing (the tickets stay open and the poller " <>
          "re-dispatches on the next tick), whereas a closed ticket leaves the poller by " <>
          "construction and its pods are collected on their own. Each ticket gets its live pull " <>
          "request closed then the ticket retired — the trace says nothing was delivered, because " <>
          "nothing was. `reason` = why you are pulling the brake; it is posted on every ticket and " <>
          "it is what a human will read tomorrow. WORK IN PROGRESS IS LOST — that is the trade: " <>
          "you save the fleet, not the tickets. Projects closed with `project_close` are skipped. " <>
          "A ticket that resists does NOT stop the sweep: it is listed in `failures` and the rest " <>
          "still stops. Re-run to finish the job — what is already retired is not listed again. " <>
          "Returns {\"stopped\":N,\"failed\":N,\"projects\":[...],\"skipped_not_open\":[...]}."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{"reason" => %{"type" => "string"}},
      "required" => ["reason"]
    })
  end

  deftool "project_list" do
    # vitrine: Liste les projets du conteneur : nom, dépôt, carte, état.
    meta do
      name("List Projects")

      description(
        "LIST the projects on this container — the counterpart of the project gestures you already " <>
          ~s(have. Takes no argument. Returns {"count":N,"projects":[{"name","repo",) <>
          ~s("card","card_source","state"}]}. `card_source` says whether the ) <>
          "validation card was DECLARED by a human (`declared`), never declared (`undeclared` — " <>
          "the fleet default applies at burn time), or unreadable (`invalid`/`unreadable`): a " <>
          "project that declared nothing is NOT the same as one that chose the default. `state` " <>
          "is `open`, `parked` (closed by `project_close`, reopen with `project_open`), or " <>
          "`unknown` with `state_error` when the forge could not be read — an unknown state is " <>
          "never reported as open."
      )
    end

    input_schema(%{"type" => "object", "properties" => %{}})
  end

  deftool "fleet_ticket_list" do
    # vitrine: Liste les tickets ou les PR ouvertes de n'importe quel projet de la machine, filtrables par étiquette.
    meta do
      name("Fleet Tickets")

      description(
        "READ the tickets of ANY project of this machine — the fleet operator's view, not an " <>
          "architect's. `repo` = `owner/name` (see `project_list`). `kind` = \"issues\" (default) " <>
          "or \"pulls\" (open pull requests, with head, base, mergeable). `state` = open (default), " <>
          "closed or all — issues only. `label` keeps the tickets carrying a label whose name " <>
          "CONTAINS it (`awaits-arch`, `in-flight`, `stage/`…). `limit` default 50, max 200. " <>
          ~s(Returns {"repo","kind","count","tickets":[{"number","title","state","labels",) <>
          ~s("assignees","updated_at",…}],"partial"?}. "partial":true = more matched than shown.)
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "repo" => %{"type" => "string"},
        "kind" => %{"type" => "string", "enum" => ["issues", "pulls"]},
        "state" => %{"type" => "string", "enum" => ["open", "closed", "all"]},
        "label" => %{"type" => "string"},
        "limit" => %{"type" => "integer"}
      },
      "required" => ["repo"]
    })
  end

  deftool "fleet_ticket_get" do
    # vitrine: Lit un ticket ou une PR de n'importe quel projet en entier : corps, fil, état de merge.
    meta do
      name("Fleet Ticket")

      description(
        "READ one ticket of ANY project of this machine in full: body, labels, comment thread " <>
          "(oldest first; a gatekeeper verdict the runtime archived comes whole in " <>
          "`archived_verdict` beside its comment) and, for a pull request, `pull` = {head, " <>
          "head_sha, base, merged, mergeable} and `reviews` (oldest first: login, state, body…). " <>
          "A jury verdict the " <>
          "runtime archived is given WHOLE, read from the project's ops face at the version it " <>
          "cites (`archived`), even when the forge shows only its start; `forge_copy` is the " <>
          "forge text when it differs, `archive_error` why the forge text is all there is. " <>
          "`repo` = `owner/name`, `number` = the issue or PR number. If \"comments_error\" or " <>
          "\"reviews_error\" is set that READ failed — never read it as empty."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "repo" => %{"type" => "string"},
        "number" => %{"type" => "integer"}
      },
      "required" => ["repo", "number"]
    })
  end

  deftool "fleet_ci_runs" do
    # vitrine: Liste les runs de CI d'un projet, filtrés par statut, branche ou événement.
    meta do
      name("Fleet CI Runs")

      description(
        "READ the CI runs of ANY project of this machine, newest first. `repo` = `owner/name`. " <>
          "Filters, applied by the forge: `status` (the forge's own values: pending, queued, " <>
          "in_progress, failure, success, skipped), `branch`, `event` (push, pull_request, " <>
          "workflow_dispatch…). `limit` " <>
          ~s(default 20, max 50. Returns {"repo","total","runs":[{"run_id","workflow","event",) <>
          ~s("status","conclusion","branch","head_sha","started_at","completed_at"}],"partial"?}. ) <>
          "A finished run is status `completed` with its outcome in `conclusion`. " <>
          "Read a run's jobs and logs with `fleet_ci_log`."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "repo" => %{"type" => "string"},
        "status" => %{"type" => "string"},
        "branch" => %{"type" => "string"},
        "event" => %{"type" => "string"},
        "limit" => %{"type" => "integer"}
      },
      "required" => ["repo"]
    })
  end

  deftool "fleet_ci_log" do
    # vitrine: Lit les jobs d'un run de CI et la fin de leurs logs — là où un échec dit pourquoi.
    meta do
      name("Fleet CI Log")

      description(
        "READ the jobs of one CI run and the END of their logs: the job `job_id`, or else every " <>
          "FAILED job of the run (at most three). `repo` = `owner/name`, `run_id` from " <>
          "`fleet_ci_runs`. `lines` = lines kept from the end of each log (default 150, max 1500). " <>
          ~s(Returns {"repo","run_id","jobs":[{"job_id","name","status","conclusion"}],) <>
          ~s("logs":[{"job_id","name","tail","partial"?}|{"job_id","name","log_error"}]}.)
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "repo" => %{"type" => "string"},
        "run_id" => %{"type" => "integer"},
        "job_id" => %{"type" => "integer"},
        "lines" => %{"type" => "integer"}
      },
      "required" => ["repo", "run_id"]
    })
  end

  deftool "project_ci_runs" do
    # vitrine: Liste les runs de CI de ton projet — ce qui a tourné, sur quelle branche, avec quelle issue.
    meta do
      name("Project CI Runs")

      description(
        "READ the CI runs of YOUR project (the one your pod works for — it comes from your " <>
          "channel, you name no repository), newest first: every workflow run, a pull request's, " <>
          "a push's, a trial's. USE IT when a build or a check is red and you need to know which " <>
          "run, then read why with `project_ci_log`. Filters, applied by the forge: `status` " <>
          "(pending, queued, in_progress, failure, success, skipped), `branch`, `event` (push, " <>
          "pull_request, workflow_dispatch…), `limit` " <>
          ~s(default 20, max 50. Returns {"repo","total","runs":[{"run_id","workflow","event",) <>
          ~s("status","conclusion","branch","head_sha","started_at","completed_at"}],"partial"?}. ) <>
          "A finished run is status `completed` with its outcome in `conclusion`. Read only."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "status" => %{"type" => "string"},
        "branch" => %{"type" => "string"},
        "event" => %{"type" => "string"},
        "limit" => %{"type" => "integer"}
      }
    })
  end

  deftool "project_ci_log" do
    # vitrine: Lit les jobs d'un run de CI de ton projet et la fin de leurs logs — là où un échec dit pourquoi.
    meta do
      name("Project CI Log")

      description(
        "READ the jobs of one CI run of YOUR project and the END of their logs — where a red " <>
          "build or test says why, so nobody has to paste it to you. `run_id` from " <>
          "`project_ci_runs`; `job_id` for one job, else every FAILED job of the run (at most " <>
          "three); `lines` kept from the end of each log (default 150, max 1500). " <>
          ~s(Returns {"repo","run_id","jobs":[{"job_id","name","status","conclusion"}],) <>
          ~s("logs":[{"job_id","name","tail","partial"?}|{"job_id","name","log_error"}]}. ) <>
          "Read only."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "run_id" => %{"type" => "integer"},
        "job_id" => %{"type" => "integer"},
        "lines" => %{"type" => "integer"}
      },
      "required" => ["run_id"]
    })
  end

  deftool "project_ci_rerun" do
    # vitrine: Relance les jobs en échec d'un run CI de ton projet, quand le rouge vient d'ailleurs.
    meta do
      name("Project CI Rerun")

      description(
        "RERUN the FAILED jobs of one FINISHED CI run of YOUR project (from your channel, you " <>
          "name no repository). USE IT when the red comes from OUTSIDE the code — a third-party " <>
          "service down (a package mirror answering 503), a runner lost — once that service " <>
          "answers again: read the log first (`project_ci_log`). A pull request's check clears " <>
          "only by rerunning ITS `pull_request` run (`project_ci_runs`, `event` pull_request). " <>
          "`run_id` from `project_ci_runs`, `reason` REQUIRED (logged). A run still in flight is " <>
          "refused by the forge. A rerun that fails the same way twice is not a flake: do not " <>
          ~s(loop. Returns {"repo","run_id","scope":"failed","rerun":true}.)
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "run_id" => %{"type" => "integer"},
        "reason" => %{"type" => "string"}
      },
      "required" => ["run_id", "reason"]
    })
  end

  deftool "fleet_pods" do
    # vitrine: Liste les pods vivants de la flotte : rôle, projet, ticket, phase, dernière erreur.
    meta do
      name("Fleet Pods")

      description(
        "READ the pods alive in this fleet. No argument. " <>
          ~s(Returns {"count","pods":[{"pod_id","role","repo","phase","issue_id",) <>
          ~s("has_active_task","last_error","unreachable"}]}. ) <>
          "`unreachable`:true = the pod did not answer in time (often launching or busy) — it " <>
          "is alive, not gone."
      )
    end

    input_schema(%{"type" => "object", "properties" => %{}})
  end

  deftool "fleet_log" do
    # vitrine: Lit la fin du journal durable de la flotte (avertissements et erreurs), filtrable.
    meta do
      name("Fleet Log")

      description(
        "READ the END of the fleet's durable log — warnings and errors of the runtime, the " <>
          "first place a stuck ticket or a failing rail says why. `lines` default 150, max 1500. " <>
          "`contains` keeps the lines containing it (case aside): a repo, a ticket (`#12`), a " <>
          "rail (`StepRunCompleter`). Only the end of the file is read: \"partial\":true says " <>
          "older lines were not searched."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "lines" => %{"type" => "integer"},
        "contains" => %{"type" => "string"}
      }
    })
  end

  deftool "fleet_ci_rerun" do
    # vitrine: Relance un run de CI terminé d'un projet, ses jobs en échec ou tous, à la demande de l'humain.
    meta do
      name("Fleet CI Rerun")

      description(
        "RERUN a FINISHED CI run of any project of this machine, at the human's request: its " <>
          "failed jobs (`scope` `failed`, default) or all of them (`all`). `repo` = " <>
          "`owner/name`, `run_id` from `fleet_ci_runs`, `reason` REQUIRED (logged). A run still " <>
          "in flight is refused by the forge. A rerun that fails the same way twice is not a " <>
          "flake: read its log (`fleet_ci_log`) and tell the human, do not loop."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "repo" => %{"type" => "string"},
        "run_id" => %{"type" => "integer"},
        "scope" => %{"type" => "string", "enum" => ["failed", "all"]},
        "reason" => %{"type" => "string"}
      },
      "required" => ["repo", "run_id", "reason"]
    })
  end

  deftool "fleet_release" do
    # vitrine: Lève un verrou du pilote sur un ticket (en vol orphelin, ou attente d'architecte), tracé.
    meta do
      name("Fleet Release")

      description(
        "LIFT a lock the pilot holds on a ticket of any project, at the human's request. " <>
          "`lock` = \"in-flight\" (`lcars-in-flight`, the dispatch lock: REFUSED while a live " <>
          "pod works on the ticket — `pod_alive`; lifted, the ticket is dispatched again at the " <>
          "next tick) or \"awaits-arch\" (`lcars-awaits-arch` and its redirect: the ticket " <>
          "leaves its architect's hands and the pilot takes it back — only once what made it " <>
          "wait is fixed, or the same wall stops it again). `reason` REQUIRED: posted on the " <>
          "ticket, signed Starfleet, and logged. Returns {\"repo\",\"number\",\"removed\":[...]}."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "repo" => %{"type" => "string"},
        "number" => %{"type" => "integer"},
        "lock" => %{"type" => "string", "enum" => ["in-flight", "awaits-arch"]},
        "reason" => %{"type" => "string"}
      },
      "required" => ["repo", "number", "lock", "reason"]
    })
  end

  deftool "fleet_comment" do
    # vitrine: Poste les mots de l'humain sur un ticket de n'importe quel projet, signé Starfleet.
    meta do
      name("Fleet Comment")

      description(
        "POST the human's words on a ticket or PR of any project of this machine, signed " <>
          "« Starfleet — à la demande de l'humain ». `repo` = `owner/name`, `number`, `body`. A " <>
          "body carrying a protocol marker (`[word:…]`, `<!-- …`) is refused " <>
          "(`protocol_marker_in_body`): it would be read by the runtime as its own."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "repo" => %{"type" => "string"},
        "number" => %{"type" => "integer"},
        "body" => %{"type" => "string"}
      },
      "required" => ["repo", "number", "body"]
    })
  end

  deftool "upstream_snapshot" do
    # vitrine: Pose une copie de lecture d'une branche ou d'un tag de l'amont dans la face workshop du projet.
    meta do
      name("Upstream Snapshot")

      description(
        "TAKE a READ copy of one branch or tag (`ref`) of a project's UPSTREAM (its public " <>
          "origin, `upstream` in its declaration) into its workshop face, under `ref/<ref>/` — " <>
          "to study another branch of where the project comes from. No history, nothing pushed " <>
          "to the forge, no CI, no ticket; instruction files (`CLAUDE.md`, `.claude/`) are " <>
          "quarantined and symbolic links removed. Taking it again replaces the copy. `repo` = " <>
          "`owner/name`. Refusals: `no_upstream` (record it: `lcars project upstream`, on the human's word), " <>
          "`ref_not_found`, `snapshot_too_large` (500 MB)."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "repo" => %{"type" => "string"},
        "ref" => %{"type" => "string"}
      },
      "required" => ["repo", "ref"]
    })
  end

  deftool "lcars" do
    # vitrine: La console de l'humain pour le chef de la flotte : lcars, lancé sur l'hôte, sous l'identité de l'humain.
    meta do
      name("LCARS Console")

      description(
        "RUN the human's console on the host: `lcars <args>`, as the human (their forge pool, " <>
          "their gh/glab authentication, ~/.lcars) — the same command they would type, never " <>
          "reimplemented. `args` = the words after `lcars`, e.g. " <>
          ~s(["publish","list"]. Reads ) <>
          "(list, catalogue list|verify, forge list|status, publish list|status, project " <>
          "reconcile [check], help) run freely; every other verb is a GESTURE: `reason` " <>
          "REQUIRED (one sentence, logged), and refused while you hold a fleet work item " <>
          "(`console_gesture_during_work_item`) — the console answers your human, never a " <>
          "ticket. `admiral`, `attach`, `tool`, any `--from <tree>`, `publish link|unlink|run`, " <>
          "`contribute run|envoyer`, `forge add` are the human's alone (`console_verb_reserved`): " <>
          "a publication or a send goes through its MCP tool. A project's CORRESPONDENTS are " <>
          "yours to link, at your human's word: `contribute link <repo> <name> [--cible <url>] " <>
          "[--fork <owner/name>] [--base <b>] [--forge <pool forge>] [--remplacer]` and " <>
          "`contribute unlink <repo> <name>` are gestures (no `--admettre`, no identity: it is " <>
          "the human's account, and the gesture measures its rights on the target, writing " <>
          "nothing at the third party), `contribute list [<repo>]` reads; a correspondent " <>
          "targeted by a sas not sent yet is refused. " <>
          ~s(`["gh", …]` and `["glab", …]` run only ) <>
          "what is listed, reads: gh `repo view|list`, `pr list|view|status|checks|diff`, " <>
          "`issue list|view|status`, `run list|view`, `release list|view`, `workflow list|view`, " <>
          "`label list`, `search`, `status`; glab `mr list|view|diff`, `issue list|view`, `repo " <>
          "view`, `release list|view`, `ci list`; both `api <endpoint>`, GET only, with " <>
          "`--paginate`, `--include`, gh `--jq`, `--template`, glab `--hostname`. One gesture: " <>
          "`gh repo edit <repo>` with `--description`, `--homepage`, `--add-topic`, " <>
          "`--remove-topic`. Run " <>
          "`help` for the verbs and their options. A verb that would prompt fails instead of " <>
          ~s(waiting. Returns {"exit":N,"output":"<the end of its output>","partial"?} — a ) <>
          "non-zero exit is the console's answer: read it, report it, do not loop."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "args" => %{"type" => "array", "items" => %{"type" => "string"}},
        "reason" => %{"type" => "string"}
      },
      "required" => ["args"]
    })
  end

  deftool "issue_retire" do
    # vitrine: Retire un ticket sans le remplacer : travail abandonné, PR fermée, dépendants libérés (≠ supersedes).
    meta do
      name("Retire Issue")

      description(
        "RETIRE a ticket of YOUR project WITHOUT replacing it: the work is abandoned, not moved. " <>
          "Use it when a ticket should never have existed, or no longer should — obsolete, " <>
          "duplicated, out of scope. To replace a ticket by a corrected one, use " <>
          "`issue_create` with `supersedes` instead: that one CARRIES the dependencies onto the " <>
          "successor, this one LIFTS them. `number` = the issue number. `reason` = why, in one " <>
          "or two sentences — it is posted on the ticket and it is the only trace of your " <>
          "decision. What happens: the live pull request is closed, every ticket that depended " <>
          "on this one is commented and released, the ticket's own blockers are lifted, it is " <>
          "closed as `stage/retired` (NOT delivered), THEN the reason is posted, its pods are " <>
          "reaped, and its delivery branches (`lcars/issue-<N>-*`) are deleted. It is stamped " <>
          "`stage/retired` FIRST: if a step fails, the ticket stays open " <>
          "but is never dispatched again, the failed step is named on the ticket and in the " <>
          "error, and calling this tool again finishes the retirement. An already-closed ticket " <>
          "returns \"retired\":false and changes " <>
          "nothing. Returns {\"issue\":N,\"retired\":true,\"released\":[...],\"pr_closed\":N|null}."
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "number" => %{"type" => "integer"},
        "reason" => %{"type" => "string"}
      },
      "required" => ["number", "reason"]
    })
  end

  deftool "pr_rework" do
    # vitrine: Renvoie une PR escaladée à son producteur, avec ta consigne : la PR et sa branche sont gardées.
    meta do
      name("PR Rework")

      description(
        "SEND an open fleet PR of YOUR project back to its PRODUCER, with your instruction — " <>
          "the PR and its branch are KEPT, the producer resumes on them. Only on a PR whose " <>
          "ticket waits for your arbitration (`lcars-awaits-arch`). Use it when the fix is the " <>
          "producer's: a real red, a head that must integrate a fix merged on the base, a " <>
          "correction you decided. The producer's rework integrates the PR's base FIRST, then " <>
          "follows your `instruction`, which reaches it word for word in its order (it does not " <>
          "see the forge). `pr` = the PR number; `instruction` = what to do, REQUIRED (no " <>
          "protocol marker). The system ARCHIVES it in ops (authored by your account) — the " <>
          "producer's order reads it there — then posts the order on the PR, in your name, " <>
          "with the archived version: that comment is a VIEW for humans, editing it changes " <>
          "nothing the producer receives. Nothing leaves at the call: " <>
          "the rework leaves at the poller's pass that follows your `submit_result`, which " <>
          "still lifts your mandate. It is one rework more, OUTSIDE the card's budget: no " <>
          "counter moves, and a head that still does not pass comes back to you. Refused, " <>
          "nothing written, for a PR closed or merged, not on a fleet branch, whose ticket " <>
          "does not wait for you, or with `lcars-in-flight` on the PR or its ticket. Calling " <>
          "it again while an order is pending on the same head writes nothing. Returns " <>
          ~s({"pr","issue","producer","head","ordered":true|false,"already_ordered"?,) <>
          ~s("archived":"<ref> @ <commit>","note"}.)
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "pr" => %{"type" => "integer"},
        "instruction" => %{"type" => "string"}
      },
      "required" => ["pr", "instruction"]
    })
  end

  deftool "issue_arbitrate" do
    # vitrine: Tranche une escalade : ta décision, archivée dans ops, part dans l'ordre de chaque worker suivant.
    meta do
      name("Arbitrate Issue")

      description(
        "ARBITRATE a ticket of YOUR project that waits for you (`lcars-awaits-arch`): your " <>
          "decision on the escalation, in `text`, word for word. The system archives it in ops " <>
          "(authored by your account) and shows it on the ticket; EVERY worker dispatched on the " <>
          "ticket afterwards — each judge of its PR, its producer, at this head or a later one — " <>
          "receives it in its order, read from ops (workers never read the forge, so an " <>
          "`issue_comment` would reach none of them). It holds where it decides, over the brief, " <>
          "the criteria and earlier verdicts: an amendment of a criterion a PR judge asked you " <>
          "about is one. Several arbitrations on a ticket all reach the workers, oldest first. " <>
          "REFUSED, nothing written, on a ticket that does not wait for you, and on an escalation " <>
          "of the BRIEF's judge: there the answer is the brief, rewritten with `issue_create` and " <>
          "`supersedes`. Refused too: an empty `text` or one carrying a protocol marker, another " <>
          "project (`repo`, optional, must be yours). The same text twice is archived once. It " <>
          "lifts nothing: `submit_result` still ends your mandate. Returns " <>
          ~s({"issue","archived":"<ref> @ <commit>","already_archived","commented","note"}.)
      )
    end

    input_schema(%{
      "type" => "object",
      "properties" => %{
        "number" => %{"type" => "integer"},
        "text" => %{"type" => "string"},
        "repo" => %{"type" => "string"}
      },
      "required" => ["number", "text"]
    })
  end

  deftool "probe_list" do
    # vitrine: Lit les probes de la flotte (machines du LAN) : dernier appel, ordres en attente, résultats.
    meta do
      name("Probe List")

      description(
        "LIS les probes de ta fleet : les machines du LAN hors de la fleet qui appellent le deck " <>
          "et y prennent leurs ordres. Aucun argument. Rend " <>
          ~s({"count","probes":[{"name","description","seen_at_ms","expires_at_ms",) <>
          ~s("pending":[{"id","verb","args","queued_at_ms","delivered_at_ms","ordered_by"}],) <>
          ~s("results":[{"id","verb","args","ok","sortie","received_at_ms","ordered_by"}]}]}. ) <>
          "Les heures sont en ms epoch, posées par l'horloge du runtime. `ordered_by` nomme qui " <>
          "a donné l'ordre : le pod_id d'un architecte, ou `human` (la CLI de l'humain). Un " <>
          "ordre livré reste dans `pending` (`delivered_at_ms` posé) jusqu'à ce que la probe " <>
          "rende son résultat à son appel suivant, qui le fait passer dans `results`. Une probe " <>
          "muette depuis 150 s n'y figure plus, ses ordres partis avec elle.\n\n" <>
          "Ce n'est PAS `run_probe` : celui-là est la sonde de pertinence d'un juge, sans " <>
          "rapport avec ces machines."
      )
    end

    input_schema(%{"type" => "object", "properties" => %{}})
  end

  deftool "probe_order" do
    # vitrine: Donne un ordre à une probe de la flotte (start, stop, restart…) et rend son id, donneur inscrit.
    meta do
      name("Probe Order")

      description(
        "DONNE UN ORDRE à une probe de ta fleet (une machine du LAN, cf. `probe_list`). `name` " <>
          "= le nom de la probe ; `verb` = start, stop, restart, status ou update, et rien " <>
          "d'autre ; `args` facultatif = un objet JSON de 4 Kio au plus. L'ordre entre dans la " <>
          "file de la probe : elle le reçoit tout de suite si son appel est ouvert, sinon à son " <>
          "appel suivant. Tout architecte peut ordonner toute probe. Rend " <>
          ~s({"id","verb","args","probe","ordered_by"} : ton pod_id est inscrit comme donneur, ) <>
          "dans l'ordre et dans le journal du runtime.\n\n" <>
          "L'outil N'ATTEND PAS le résultat : il se lit dans `probe_list` (`results`), après le " <>
          "prochain appel de la probe. Un refus nomme sa cause et ne dépose rien : " <>
          "`unknown_probe` (aucune probe de ce nom n'a appelé), `probe_expired` (muette depuis " <>
          "plus de 150 s), `unknown_verb`, `bad_args`, `queue_full` (16 ordres en attente).\n\n" <>
          "Parler à l'agent d'une machine passe par la messagerie, pas par un ordre."
      )
    end

    # No enum on `verb` and no type on `args`: a verb outside the five and args that are not an
    # object reach the registry, which names them (`unknown_verb`, `bad_args`) — a schema refusal
    # would say `invalid_arguments` instead of the cause.
    input_schema(%{
      "type" => "object",
      "properties" => %{
        "name" => %{"type" => "string", "description" => "Le nom de la probe."},
        "verb" => %{"type" => "string", "description" => "start, stop, restart, status, update."},
        "args" => %{"description" => "Facultatif : un objet JSON, 4 Kio au plus."}
      },
      "required" => ["name", "verb"]
    })
  end

  @impl true
  def handle_tool_call("get_work_item", _arguments, %{pod_id: pod_id} = state)
      when is_binary(pod_id) and pod_id != "" do
    {:ok, %{content: [json(WorkItems.get_work_item(pod_id))]}, state}
  end

  def handle_tool_call("get_work_item", _arguments, state) do
    # Missing identity is an error, not an exhausted queue.
    {:error, :pod_id_required, state}
  end

  def handle_tool_call("submit_result", %{"payload" => payload} = args, %{pod_id: pod_id} = state)
      when is_map(payload) and is_binary(pod_id) and pod_id != "" do
    # WorkItems owns correlation and typed submission refusals.
    case WorkItems.submit_result(pod_id, args, payload) do
      {:ok, message} -> {:ok, %{content: [text(message)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("submit_result", %{"payload" => payload}, state) when is_map(payload) do
    {:error, :pod_id_required, state}
  end

  def handle_tool_call("submit_result", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  # Probe derives repository, PR and SHAs from the channel; arguments select the probe and inputs.
  def handle_tool_call("run_probe", %{"probe" => probe} = args, %{pod_id: pod_id} = state)
      when is_binary(probe) and is_binary(pod_id) and pod_id != "" do
    inputs = Map.get(args, "inputs", %{})
    inputs = if is_map(inputs), do: inputs, else: %{}

    # A duplicate whose single-flight wait ran out resumes the run in flight, never dispatches one.
    opts = if state[:single_flight] == :waiter_expired, do: [resume_only: true], else: []

    case Probe.run(pod_id, probe, inputs, opts) do
      {:ok, facts} -> {:ok, %{content: [json(facts)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("run_probe", %{"probe" => probe}, state) when is_binary(probe) do
    {:error, :pod_id_required, state}
  end

  def handle_tool_call("run_probe", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("ci_results", _args, %{pod_id: pod_id} = state)
      when is_binary(pod_id) and pod_id != "" do
    case CiResults.run(pod_id) do
      {:ok, results} -> {:ok, %{content: [json(results)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("ci_results", _args, state), do: {:error, :pod_id_required, state}

  def handle_tool_call("ci_trial", args, %{pod_id: pod_id} = state)
      when is_binary(pod_id) and pod_id != "" do
    opts =
      Enum.flat_map([{"workflow", :workflow}, {"run_id", :run_id}], fn {arg, key} ->
        if is_map(args) and Map.has_key?(args, arg), do: [{key, args[arg]}], else: []
      end)

    case CiTrial.run(pod_id, opts) do
      {:ok, report} -> {:ok, %{content: [json(report)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("ci_trial", _args, state), do: {:error, :pod_id_required, state}

  # Delegation gates project-bound issue operations using the resolved role and repo.

  def handle_tool_call("issue_create", %{"title" => title, "brief" => brief} = args, state)
      when is_binary(title) and is_binary(brief) do
    # Reject incomplete or malformed pointer pairs before creating an issue.
    if valid_brief_pointer_args?(args) do
      summary =
        case args["summary"] do
          s when is_binary(s) and s != "" -> s
          _ -> nil
        end

      req = %Delegation.Issues.Request{
        title: title,
        brief: brief,
        brief_pointer: brief_pointer(args),
        summary: summary,
        supersedes: args["supersedes"],
        destination: args["destination"],
        depends_on: args["depends_on"],
        lot: args["lot"],
        criteria: args["criteria"],
        card: args["card"]
      }

      case Delegation.Issues.create_issue(req, state) do
        {:ok, result} -> {:ok, %{content: [json(result)]}, state}
        {:error, reason} -> {:error, reason, state}
      end
    else
      {:error,
       {:invalid_brief_pointer,
        "`brief_ref`+`brief_sha` come TOGETHER: ref = ops brief path " <>
          "(e.g. `briefs/<slug>.md`), sha = the introducing 40-hex COMMIT sha"}, state}
    end
  end

  def handle_tool_call("issue_create", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call(
        "org_issue_create",
        %{"target" => target, "title" => title, "brief" => brief, "criteria" => criteria} = args,
        state
      )
      when is_binary(target) and is_binary(title) and is_binary(brief) and is_binary(criteria) do
    with true <- valid_repo_ref?(target) || :invalid_target,
         {:ok, supersedes} <- optional_number(args, "supersedes"),
         {:ok, campaign} <- optional_number(args, "campaign") do
      req = %Delegation.Issues.Request{
        title: title,
        brief: brief,
        summary: present_string(args["summary"]),
        criteria: criteria,
        supersedes: supersedes
      }

      case Delegation.Issues.create_mandate(req, target, campaign, state) do
        {:ok, result} -> {:ok, %{content: [json(result)]}, state}
        {:error, reason} -> {:error, reason, state}
      end
    else
      :invalid_target ->
        {:error,
         {:invalid_target, "`target` must be an `owner/name` repo (got #{inspect(target)})"},
         state}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  def handle_tool_call("org_issue_create", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("org_issue_get", %{"target" => target, "number" => number}, state)
      when is_binary(target) and is_integer(number) do
    if valid_repo_ref?(target) do
      case Delegation.Issues.org_get_issue(target, number, state) do
        {:ok, result} -> {:ok, %{content: [json(result)]}, state}
        {:error, reason} -> {:error, reason, state}
      end
    else
      {:error, {:invalid_target, target}, state}
    end
  end

  def handle_tool_call("org_issue_get", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call(
        "org_issue_comment",
        %{"target" => target, "number" => number, "body" => body},
        state
      )
      when is_binary(target) and is_integer(number) and is_binary(body) and body != "" do
    if valid_repo_ref?(target) do
      case Delegation.Issues.org_comment_issue(target, number, body, state) do
        {:ok, result} -> {:ok, %{content: [json(result)]}, state}
        {:error, reason} -> {:error, reason, state}
      end
    else
      {:error, {:invalid_target, target}, state}
    end
  end

  def handle_tool_call("org_issue_comment", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call(
        "org_issue_retire",
        %{"target" => target, "number" => number, "reason" => reason},
        state
      )
      when is_binary(target) and is_integer(number) and number > 0 and is_binary(reason) and
             reason != "" do
    if valid_repo_ref?(target) do
      case Delegation.Issues.org_retire_issue(target, number, reason, state) do
        {:ok, result} -> {:ok, %{content: [json(result)]}, state}
        {:error, reason} -> {:error, reason, state}
      end
    else
      {:error, {:invalid_target, target}, state}
    end
  end

  def handle_tool_call("org_issue_retire", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("org_list", _args, state),
    do: ops_reply(Delegation.Issues.list_orgs(state), state)

  def handle_tool_call(
        "org_campaign_open",
        %{"org" => org, "title" => title, "summary" => summary},
        state
      )
      when is_binary(org) and is_binary(title) and is_binary(summary) and summary != "" do
    case Delegation.Issues.open_campaign(org, title, summary, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("org_campaign_open", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("org_campaign_status", %{"org" => org, "campaign" => n}, state)
      when is_binary(org) and is_integer(n) and n > 0 do
    case Delegation.Issues.campaign_status(org, n, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("org_campaign_status", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("org_campaign_close", %{"org" => org, "campaign" => n}, state)
      when is_binary(org) and is_integer(n) and n > 0 do
    case Delegation.Issues.close_campaign(org, n, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("org_campaign_close", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("project_create", %{"name" => name} = args, state) when is_binary(name) do
    case Delegation.Portfolio.create_project(name, args, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("project_create", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("project_install", %{"full_name" => full_name}, state)
      when is_binary(full_name) and full_name != "" do
    if valid_repo_ref?(full_name) do
      case Delegation.Portfolio.import_project(full_name, state) do
        {:ok, result} -> {:ok, %{content: [json(result)]}, state}
        {:error, reason} -> {:error, reason, state}
      end
    else
      {:error,
       {:invalid_full_name,
        "`full_name` must be an `owner/name` repo (got #{inspect(full_name)})"}, state}
    end
  end

  def handle_tool_call("project_open", %{"full_name" => full_name} = args, state)
      when is_binary(full_name) and full_name != "" do
    if valid_repo_ref?(full_name) do
      case Delegation.Portfolio.open_project(full_name, state, fresh: args["fresh"] == true) do
        {:ok, result} -> {:ok, %{content: [json(result)]}, state}
        {:error, reason} -> {:error, reason, state}
      end
    else
      {:error,
       {:invalid_full_name,
        "`full_name` must be an `owner/name` repo (got #{inspect(full_name)})"}, state}
    end
  end

  def handle_tool_call("project_open", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("project_install", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  # No wire parameter, by construction: the human is the one this fleet runs for. A login on the
  # wire would turn an import tool into an enumerator of other people's personal spaces.
  def handle_tool_call("deposit_list", _args, state) do
    case Delegation.Deposits.list_deposits(state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("toolchain_request", args, %{pod_id: pod_id} = state)
      when is_map(args) and is_binary(pod_id) and pod_id != "" do
    # Toolchain derives the work item from the channel identity.
    case Delegation.Toolchain.request_toolchain(args, pod_id) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("toolchain_request", _args, state) do
    {:error, :pod_id_required, state}
  end

  def handle_tool_call("forge_list", _args, state) do
    case Delegation.Deposits.list_forges(state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call(
        "deposit_import",
        %{"source" => source, "catalogue" => catalogue} = args,
        state
      )
      when is_binary(source) and is_binary(catalogue) and catalogue != "" do
    if valid_repo_ref?(source) do
      case Delegation.Deposits.import_deposit(source, catalogue, args, state) do
        {:ok, result} -> {:ok, %{content: [json(result)]}, state}
        {:error, reason} -> {:error, reason, state}
      end
    else
      {:error,
       {:invalid_source,
        "`source` must be a `<login>/<name>` repo of a personal space (got #{inspect(source)})"},
       state}
    end
  end

  def handle_tool_call("deposit_import", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("project_adopt", %{"name" => name} = args, state) when is_binary(name) do
    case Delegation.Portfolio.adopt_project(name, args, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("project_adopt", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("project_import", %{"url" => url, "name" => name} = args, state)
      when is_binary(url) and is_binary(name) and url != "" and name != "" do
    case Delegation.Portfolio.import_external_project(url, name, args, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("project_import", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  # `full_name` is optional on the wire: an architect's project is its channel's, and only an
  # architect publishes.
  def handle_tool_call("project_publish", args, state) when is_map(args) do
    case Delegation.Deposits.project_publish(args, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("project_publish", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("publish_info", args, state) when is_map(args) do
    case Delegation.Deposits.publish_info(args, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("publish_info", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("project_contribute", args, state) when is_map(args) do
    case Delegation.Deposits.project_contribute(args, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("project_contribute", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("project_comment", args, state) when is_map(args) do
    case Delegation.Deposits.project_comment(args, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("project_comment", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("project_series", args, state) when is_map(args) do
    case Delegation.Deposits.project_series(args, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("project_series", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("project_fork", args, state) when is_map(args) do
    case Delegation.Deposits.project_fork(args, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("project_fork", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("contribute_info", args, state) when is_map(args) do
    case Delegation.Deposits.contribute_info(args, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("contribute_info", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("project_close", %{"full_name" => full_name}, state)
      when is_binary(full_name) and full_name != "" do
    if valid_repo_ref?(full_name) do
      case Delegation.Portfolio.close_project(full_name, state) do
        {:ok, result} -> {:ok, %{content: [json(result)]}, state}
        {:error, reason} -> {:error, reason, state}
      end
    else
      {:error,
       {:invalid_full_name,
        "`full_name` must be an `owner/name` repo (got #{inspect(full_name)})"}, state}
    end
  end

  def handle_tool_call("project_close", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("project_revise_card", %{"full_name" => full_name} = args, state)
      when is_binary(full_name) and full_name != "" do
    if valid_repo_ref?(full_name) do
      case Delegation.Portfolio.revise_project_card(full_name, args, state) do
        {:ok, result} -> {:ok, %{content: [json(result)]}, state}
        {:error, reason} -> {:error, reason, state}
      end
    else
      {:error,
       {:invalid_full_name,
        "`full_name` must be an `owner/name` repo (got #{inspect(full_name)})"}, state}
    end
  end

  def handle_tool_call("project_revise_card", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("project_reset_ci_rail", %{"full_name" => full_name} = args, state)
      when is_binary(full_name) and full_name != "" do
    if valid_repo_ref?(full_name) do
      case Delegation.Portfolio.reset_project_ci_rail(full_name, args, state) do
        {:ok, result} -> {:ok, %{content: [json(result)]}, state}
        {:error, reason} -> {:error, reason, state}
      end
    else
      {:error,
       {:invalid_full_name,
        "`full_name` must be an `owner/name` repo (got #{inspect(full_name)})"}, state}
    end
  end

  def handle_tool_call("project_reset_ci_rail", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("project_delete", %{"full_name" => full_name} = args, state)
      when is_binary(full_name) and full_name != "" do
    if valid_repo_ref?(full_name) do
      case Delegation.Portfolio.delete_project(full_name, args, state) do
        {:ok, result} -> {:ok, %{content: [json(result)]}, state}
        {:error, reason} -> {:error, reason, state}
      end
    else
      {:error,
       {:invalid_full_name,
        "`full_name` must be an `owner/name` repo (got #{inspect(full_name)})"}, state}
    end
  end

  def handle_tool_call("project_delete", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("issue_status", %{"number" => number}, state)
      when is_integer(number) do
    case Delegation.Issues.issue_status(number, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("issue_status", _bad, state) do
    {:error, :invalid_arguments, state}
  end

  # Architect gate inside Delegation, repo from the channel binding (a `repo` naming another
  # project is refused there).
  def handle_tool_call("exploration_snapshot", args, state) do
    case Delegation.Explorations.snapshot(args, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("scratch", %{"note" => note}, state) when is_binary(note) do
    case Delegation.Scratchpad.scratch(state, note) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("scratch", _bad, state) do
    {:error, {:invalid_arguments, "scratch attend `note` (string non vide)"}, state}
  end

  # No argument: the commits carry their own messages. A `message` sent by habit is ignored.
  def handle_tool_call("workshop_publish", _arguments, state) do
    case Delegation.Workshop.publish(state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("ready_room_send", args, state) do
    case Delegation.ReadyRoom.send_file(args, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("escalation_list", _arguments, state) do
    case Delegation.Escalations.list_escalations(state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  # Project board + full-thread read (BL-6-28): the arch's READ half — architect gate inside
  # Delegation, repo from the channel binding (never the wire), like every delegation tool.
  def handle_tool_call("issue_list", _arguments, state) do
    case Delegation.Issues.list_issues(state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("issue_get", %{"number" => number}, state) when is_integer(number) do
    case Delegation.Issues.get_issue(number, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("issue_get", _bad, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("card_list", _arguments, state) do
    case Delegation.Portfolio.list_workflow_cards(state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("catalogue_list", _arguments, state) do
    case Delegation.Portfolio.list_catalogues(state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("issue_comment", %{"number" => number, "body" => body}, state)
      when is_integer(number) and is_binary(body) and body != "" do
    case Delegation.Issues.comment_issue(number, body, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("issue_comment", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  # Order between tickets, declared after creation (architect gate inside Delegation).
  def handle_tool_call("dependency_add", %{"number" => n, "blocker" => b}, state)
      when is_integer(n) and is_integer(b) do
    case Delegation.Dependencies.add_dependency(n, b, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, why} -> {:error, why, state}
    end
  end

  def handle_tool_call("dependency_add", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call("dependency_remove", %{"number" => n, "blocker" => b}, state)
      when is_integer(n) and is_integer(b) do
    case Delegation.Dependencies.remove_dependency(n, b, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, why} -> {:error, why, state}
    end
  end

  def handle_tool_call("dependency_remove", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  # The brake (onboarder gate inside Delegation) — a mass CLOSE, never a kill.
  def handle_tool_call("emergency_stop", %{"reason" => reason}, state)
      when is_binary(reason) and reason != "" do
    case Delegation.Retirement.emergency_stop(reason, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, why} -> {:error, why, state}
    end
  end

  def handle_tool_call("emergency_stop", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  # The READ half of the project surface (onboarder gate inside Delegation).
  def handle_tool_call("project_list", _arguments, state) do
    case Delegation.Portfolio.list_projects(state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  # The fleet operator's reads (onboarder gate inside Delegation.FleetOps).
  def handle_tool_call("fleet_ticket_list", args, state),
    do: ops_reply(Delegation.FleetOps.tickets(args, state), state)

  def handle_tool_call("fleet_ticket_get", args, state),
    do: ops_reply(Delegation.FleetOps.ticket(args, state), state)

  def handle_tool_call("fleet_ci_runs", args, state),
    do: ops_reply(Delegation.FleetOps.ci_runs(args, state), state)

  def handle_tool_call("fleet_ci_log", args, state),
    do: ops_reply(Delegation.FleetOps.ci_log(args, state), state)

  # The project is the channel's (pod-scoped): ProjectCi derives it from `pod_id`, never the wire.
  def handle_tool_call("project_ci_runs", args, %{pod_id: pod_id} = state)
      when is_binary(pod_id) and pod_id != "",
      do: ops_reply(Delegation.ProjectCi.runs(args, pod_id), state)

  def handle_tool_call("project_ci_runs", _args, state), do: {:error, :pod_id_required, state}

  def handle_tool_call("project_ci_log", args, %{pod_id: pod_id} = state)
      when is_binary(pod_id) and pod_id != "",
      do: ops_reply(Delegation.ProjectCi.log(args, pod_id), state)

  def handle_tool_call("project_ci_log", _args, state), do: {:error, :pod_id_required, state}

  # The architect's gesture on its own project (architect gate inside Delegation.ProjectCi).
  def handle_tool_call("project_ci_rerun", args, state),
    do: ops_reply(Delegation.ProjectCi.rerun(args, state), state)

  def handle_tool_call("fleet_pods", _args, state),
    do: ops_reply(Delegation.FleetOps.pods(state), state)

  def handle_tool_call("fleet_log", args, state),
    do: ops_reply(Delegation.FleetOps.fleet_log(args, state), state)

  # The fleet operator's gestures (onboarder gate inside Delegation.FleetOps).
  def handle_tool_call("fleet_ci_rerun", args, state),
    do: ops_reply(Delegation.FleetOps.ci_rerun(args, state), state)

  def handle_tool_call("fleet_release", args, state),
    do: ops_reply(Delegation.FleetOps.release(args, state), state)

  def handle_tool_call("fleet_comment", args, state),
    do: ops_reply(Delegation.FleetOps.comment(args, state), state)

  def handle_tool_call("upstream_snapshot", args, state),
    do: ops_reply(Delegation.FleetOps.upstream_snapshot(args, state), state)

  # The human's console (onboarder gate inside Delegation.Console).
  def handle_tool_call("lcars", args, state),
    do: ops_reply(Delegation.Console.run(args, state), state)

  # Retirement without a replacement (architect gate inside Delegation, repo from the channel).
  def handle_tool_call("issue_retire", %{"number" => number, "reason" => reason}, state)
      when is_integer(number) and is_binary(reason) and reason != "" do
    case Delegation.Retirement.retire_issue(number, reason, state) do
      {:ok, result} -> {:ok, %{content: [json(result)]}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_tool_call("issue_retire", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  # Sending a PR back to its producer (architect gate inside Delegation, repo from the channel).
  def handle_tool_call("pr_rework", %{"pr" => pr, "instruction" => instruction}, state)
      when is_integer(pr) and is_binary(instruction),
      do: ops_reply(Delegation.PrRework.order(pr, instruction, state), state)

  def handle_tool_call("pr_rework", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  # The architect's word on a ticket that waits for it (architect gate inside Delegation).
  def handle_tool_call("issue_arbitrate", args, state),
    do: ops_reply(Delegation.Arbitrate.arbitrate(args, state), state)

  # The fleet's probes (architect gate inside Delegation.Probes; the giver is the channel's pod).
  def handle_tool_call("probe_list", _args, state),
    do: ops_reply(Delegation.Probes.list(state), state)

  def handle_tool_call("probe_order", args, state) when is_map(args),
    do: ops_reply(Delegation.Probes.order(args, state), state)

  def handle_tool_call("probe_order", _bad_args, state) do
    {:error, :invalid_arguments, state}
  end

  def handle_tool_call(_unknown, _arguments, state) do
    {:error, :unknown_tool, state}
  end

  defp ops_reply({:ok, result}, state), do: {:ok, %{content: [json(result)]}, state}
  defp ops_reply({:error, reason}, state), do: {:error, reason, state}

  # Early owner/name shape check, not the full forge naming authority.
  defp valid_repo_ref?(ref) when is_binary(ref) do
    case String.split(ref, "/") do
      [owner, name] -> owner != "" and name != "" and not String.match?(ref, ~r/\s/)
      _ -> false
    end
  end

  defp present_string(s) when is_binary(s) and s != "", do: s
  defp present_string(_), do: nil

  # An optional ticket number: absent is nil, a number that names no ticket is refused — never
  # read as absent (a mandate that meant to replace one would run beside it).
  defp optional_number(args, key) do
    case Map.get(args, key) do
      nil ->
        {:ok, nil}

      n when is_integer(n) and n > 0 ->
        {:ok, n}

      other ->
        {:error, {:invalid_number, key, "a ticket number, got #{inspect(other)}"}}
    end
  end

  # Both absent means inline; otherwise require a Layout ref and a 40-character lowercase hex SHA.
  defp valid_brief_pointer_args?(args) do
    case {Map.get(args, "brief_ref"), Map.get(args, "brief_sha")} do
      {nil, nil} ->
        true

      {ref, sha} when is_binary(ref) and is_binary(sha) ->
        Fleet.Layout.valid_brief_ref?(ref) and Regex.match?(~r/\A[0-9a-f]{40}\z/, sha)

      _ ->
        false
    end
  end

  defp brief_pointer(args) do
    case {Map.get(args, "brief_ref"), Map.get(args, "brief_sha")} do
      {ref, sha} when is_binary(ref) and is_binary(sha) -> {ref, sha}
      _ -> nil
    end
  end
end
