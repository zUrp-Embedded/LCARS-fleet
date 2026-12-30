# La CI d'une PR — quand l'essai `ci_trial` en tient lieu

**Date** : 2026-11-01
**Dernière révision** : 2026-12-21
**Statut** : actif — doc mainteneur du chemin CI d'une PR
**Référencé par** : `lib/fleet/pilot/README.md`, `lib/fleet/forge/README.md`

Le contrat est dans les `@moduledoc` : `Fleet.Forge.TrialProof` (ce qui compte, les statuts, le
doublon), `Fleet.Pilot.StepDispatcher.ReviewLifecycle.CiGate` (la porte avant le jury),
`Fleet.Pilot.StepRunCompleter.open_deliverable_pr/2` (l'ouverture de la PR),
`Fleet.MCP.PodTools.CiTrial` (l'essai), `Fleet.MCP.PodTools.CiResults` (ce qu'en lisent les juges).
Ce document relie ces morceaux et dit pourquoi.

## Le chemin d'aujourd'hui

1. Le producteur joue `ci_trial` sans argument : son commit est publié sur sa branche de livraison
   et le `ci.yml` du projet y est lancé par `workflow_dispatch`. Ce run ne pose **aucun** statut de
   commit (mesuré, Gitea 1.26).
2. Il livre ; le système ouvre la PR. L'ouverture déclenche le run `pull_request` du même `ci.yml`,
   qui pose les statuts `CI / <job> (pull_request)`.
3. La porte CI (`CiGate`) lit les statuts de la tête avant de convoquer les juges.
4. Le merge passe la protection de `main` posée par l'onboarding : deux approbations et au moins un
   statut `CI / *` vert (`Faces.protect_main`, mesuré dans `.gitea/probes/merge-protection/`).

Avant le ticket 25, le run de l'étape 2 rejouait celui de l'étape 1 sur le même sha : 58 % des tours,
environ 150 h de runner sur six semaines.

## Quand l'essai vaut pour la PR

Un run vaut pour la PR **si et seulement si** c'est le plus récent run de la tête, parmi ceux qui sont
à la fois :

- lancés par `workflow_dispatch` (le `ci_trial` d'un producteur, ou un humain qui lance `ci.yml` à la
  main : même fichier, même preuve) ;
- du fichier `ci.yml` du projet, lu dans le `path` du run (`ci.yml@<ref>`) ;
- sur le sha **exact** de la tête de la PR ;

et que ce run est terminé (`completed`), conclusion `success`.

Pourquoi c'est la même preuve : pour un `pull_request`, Gitea joue le `ci.yml` de la tête de la
branche (mesuré, M1 de `.gitea/probes/ci-trial-proof/`). Un run de ce fichier sur ce sha prouve ce
que le run de la PR prouverait, et rien de plus large.

## Quand il ne vaut pas

Le chemin d'aujourd'hui s'applique, inchangé, quand :

- l'essai est **rouge, en cours ou annulé** — y compris quand un run vert plus ancien existe sur le
  même sha : c'est le plus récent qui décide ;
- l'essai porte sur **un autre sha** que la tête : un commit ajouté après l'essai, une reprise ;
- c'est un essai **`trial-*.yml`** : un autre fichier, qui ne pose aucun statut et ne compte jamais ;
- la PR a **déjà** des statuts (un run `pull_request` en cours ou rouge) : la porte lit ces statuts
  comme avant, un essai vert ne rend pas verte une PR rouge ni ne court-circuite une CI en cours.

## Comment le vert de l'essai devient celui de la PR

**Des statuts posés par le système.** Pour chaque job vert du run reconnu, un statut `success` est
posé sur le sha, sous le contexte que Gitea compose pour ses propres runs :
`<nom du workflow> / <job> (workflow_dispatch)` — `CI / gates (workflow_dispatch)` pour le `ci.yml`
nommé `CI`. Ce contexte tombe sous le glob `CI / *` exigé par la protection de `main` : **la règle
ne change pas**, ce sont des statuts qui rapportent un run réel qui la satisfont. Ils sont signés par
le compte système (les `forge_opts` du pilote) : aucun nouveau credential. La description du statut
nomme le run.

Ces statuts sont posés à deux endroits, le même code (`TrialProof.stand_in/3`) :

- **à l'ouverture de la PR** (`open_deliverable_pr/2`), juste après la publication et avant la PR ;
- **à la porte CI**, quand la tête n'a encore aucun statut : filet si l'ouverture n'a pas pu les
  poser. Un essai reconnu dont le statut est refusé attend sous sa propre raison
  (`{:ci_unreadable, {:trial_attest, _}}`) : la passe suivante réessaie, aucun juge n'est convoqué
  sans statut.

**Le doublon évité.** Une PR **neuve** dont la tête porte un essai reconnu s'ouvre sous un titre qui
porte `[skip ci]` : Gitea ne lance alors aucun workflow pour l'événement `pull_request` d'ouverture
(`[actions] SKIP_WORKFLOW_STRINGS`, valeur par défaut, que le déploiement ne change pas). Le titre est
rendu aussitôt ; l'édition d'un titre ne lance rien (types par défaut de `pull_request` : opened,
synchronize, reopened), et le prochain push sur la branche rejoue la CI comme avant.

Le titre n'est utilisé que si rien d'autre n'est perdu :

- `ci.yml` est le **seul** workflow du commit qu'une PR déclenche (`pull_request` ou
  `pull_request_target`) — le skip vaut pour tous les workflows de l'événement, un projet qui fait
  tourner d'autres contrôles sur ses PR garde son doublon plutôt que de les perdre ;
- la PR n'existe pas encore — sur une reprise, le push a déjà lancé la CI de la PR ;
- le client de forge sait rendre le titre (`set_pr_title/4`).

Un titre qui ne se laisse pas rendre (trois essais) est journalisé en erreur : tant qu'il reste, un
push sur la PR ne lance aucune CI, et la porte, qui ne trouve ni statut ni essai sur la nouvelle tête,
attend puis escalade comme pour toute CI absente.

**Voulu** : une PR peut être fusionnée sans qu'aucun run `pull_request` n'ait tourné. Son vert vient
d'un run du même workflow sur le même sha.

## La reprise d'une PR ouverte : l'essai est le run de la PR

Le `ci_trial` d'un producteur publie sur sa branche de livraison. Quand la PR de cette branche est
déjà ouverte, ce push est un `synchronize` : Gitea crée de lui-même le run `pull_request` du `ci.yml`
de la tête (mesuré, `.gitea/probes/ci-trial-rework/`). L'essai **n'en dispatche pas un second** : il
attend ce run-là et le rend au producteur (`pr_run`, le numéro de la PR). Un commit ne joue donc la
CI complète qu'une fois.

- Ce run pose lui-même les statuts `CI / <job> (pull_request)` : la protection de `main` les lit
  comme ceux de n'importe quelle PR, le système ne pose rien et la PR n'est pas touchée (ni titre,
  ni rien à rendre ensuite).
- Ses artefacts restent : ce sont ceux d'un run de PR.
- Rouge, annulé ou en cours, c'est la CI de la PR dans cet état : la porte le lit comme avant.
- Un `trial-*.yml` ne change pas : branche jetable, aucun run de PR.
- **Dans le doute, l'essai se dispatche comme avant** : aucune PR ouverte sur la branche, une forge
  illisible, un `ci.yml` qu'aucune PR ne déclenche, ou pas de run `pull_request` de `ci.yml` sur ce
  sha dans l'attente bornée (`CiTrial`, 90 s par défaut). La PR peut alors jouer sa CI deux fois, et
  un avertissement le dit — jamais de CI perdue.

Écarté : poser `[skip ci]` sur le titre le temps du push de l'essai. Le skip agirait avant que la
preuve existe : un essai rouge, en cours ou annulé laisserait la PR sans aucun run `pull_request` sur
ce sha, et il suspendrait aussi les autres workflows de PR du commit.

## Un commit déjà vert n'est pas rejoué

`ci_trial` sans argument ne relance pas un commit dont le **dernier** run de `ci.yml` sur le sha
publié est fini `success` — un essai précédent, ou le run `pull_request` de la PR sur cette tête
(`TrialProof.last_ci_run/2`) : rien n'est dispatché ni attendu, l'appel rend ce run, `reused: true`,
et sa note le dit. Un dernier run rouge, annulé ou en cours, ou une liste de runs illisible, laisse
l'appel comme avant : seul le vert est repris, un relancement après un rouge est souvent ce qui le
rend vert. Un run `pull_request` repris garde ses artefacts, comme tout run de PR.

Ce que ça change pour la PR : rien. Le run rendu est celui qui compterait de toute façon — un essai
vert reconnu comme plus haut, ou le run de la PR elle-même.

## Ce que lisent les juges

Les deux juges de la PR lisent sa CI par `ci_results`. Sans rien de plus, une PR dont le vert vient
d'un essai leur montre des statuts `CI / <job> (workflow_dispatch)`, un run `workflow_dispatch` et
aucun run `pull_request` — de quoi le relever comme écart, ou refuser une PR saine faute de « CI de
PR ». L'outil leur dit donc le sens de ce vert, à deux endroits :

- **sa description** : un run vert de `ci.yml` lancé par `workflow_dispatch`, sur le sha exact de la
  tête, est la CI de la PR ; ses statuts ont été posés par le système, l'absence de run
  `pull_request` est voulue, un `trial-*.yml` ne compte jamais ;
- **sa sortie**, pour la PR jugée : une clé `pr_ci` nomme le run qui tient lieu de CI de la PR
  (`run_id`, `workflow`, les statuts qui le rapportent) et dit pourquoi. Elle n'est là que quand le
  `verdict` de la tête est `success`, que `TrialProof.proof_run/2` reconnaît un run parmi ceux de la
  tête — la règle de `TrialProof`, jamais recopiée —, que la tête porte ses statuts
  `(workflow_dispatch)`, et qu'elle ne porte aucun statut de son propre run `pull_request`. Une CI
  rouge ou en cours, ou un vert venu du run de la PR : pas de `pr_ci`. Les autres clés ne changent
  pas.

Hors de la tête, les juges lisent aussi, sans rien relancer, les runs que le producteur cite comme
preuve : un essai `trial-*.yml`, des mutants, un rouge avant le correctif. Ils les ouvrent par
`project_ci_runs` et `project_ci_log`, dans le dépôt de leur canal (`Delegation.ProjectCi`). Ce run
cité est une preuve à vérifier, jamais la CI de la PR : celle-là reste ce que `ci_results` rend.

## Ce qui reste un doublon

- **Un projet avec d'autres workflows de PR**, à l'ouverture, comme dit plus haut.
- **Le repli d'une reprise** sur le dispatch, quand le run de la PR n'est pas trouvé à temps.

## Les preuves

- Tests : `test/fleet/forge/trial_proof_test.exs`, `test/fleet/pilot/step_run_completer_trial_proof_test.exs`,
  `describe "un essai ci_trial vert sur la tête"` de
  `test/fleet/pilot/step_dispatcher/review_lifecycle/ci_gate_test.exs`.
- Forge éphémère Gitea 1.26.1 : `.gitea/probes/ci-trial-proof/` (`REPONSES.md` : les mesures et le
  numéro de run).
- La reprise : `describe "a rework — …"` de `test/fleet/mcp/pod_tools/ci_trial_test.exs`, et
  `.gitea/probes/ci-trial-rework/` (`REPONSES.md`).
- Un commit déjà vert : `describe "a commit already green — …"` de
  `test/fleet/mcp/pod_tools/ci_trial_test.exs`.
- Ce que lisent les juges : `describe "a green essay on the head is the PR's CI …"` de
  `test/fleet/mcp/ci_results_test.exs`, et le test de la description de `ci_results` dans
  `test/fleet/mcp/pod_tools_test.exs`.
