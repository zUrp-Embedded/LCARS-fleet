# Le contrat de la probe avec `claude_launch.sh` — chaque entrée du lanceur, classée

**Date** : 2026-11-22
**Dernière révision** : 2026-12-22
**Statut** : actif — la classification que lit le mur `runtime/test/support/probe_launch_contract.sh` ; une entrée que le lanceur lit et qui manque ici fait rougir la CI
**Référencé par** : `runtime/test/support/probe_launch_contract.sh`, `runtime/test/probe/launch_contract.bats`, `probe/README.md`

La probe appelle `runtime/bin/claude_launch.sh` tel quel (`probe/bin/probe_launch.sh`), sous Linux,
macOS et Windows : les trois systèmes passent les mêmes entrées, par les mêmes lignes de
`probe_launch.sh` et de `probe_pose.sh` — le mur les lit pour les trois —, et ce tableau vaut pour
tous ; ce qui diffère sous Windows est la valeur, dite dans la raison. Sous Windows, la fenêtre du
dossier Démarrage (`lcars-agent.cmd`, rendue par `probe_pose.sh --unit`) et `probe/bin/probe_tenir.sh`
ne passent rien au lanceur : elles posent l'environnement de `probe_launch.sh`, comme l'unité et le
LaunchAgent. Le lanceur
évolue avec les pods de la fleet, et plusieurs de ses entrées sont facultatives : une entrée
renommée de son côté ne fait pas échouer la probe, elle lui retire en silence ce qu'elle portait.

**L'inventaire n'est pas ici.** Le mur le dérive du lanceur à chaque run : ses arguments
positionnels, les variables `LCARS_*` qu'il lit, les fichiers qu'il lit sous le pod_dir et les
champs `.spec.*` du profil. Ce tableau classe chaque entrée. Le mur échoue quand :

- une entrée lue n'a pas de ligne ici, ou une ligne nomme une entrée que le lanceur ne lit plus ;
- une entrée **fournie** ne l'est pas : variable non exportée par `probe_launch.sh`, fichier que
  `probe_pose.sh` ne pose pas depuis `probe/agent/`, champ absent ou `null` dans
  `probe/agent/cap-profile.json`, argument que `probe_launch.sh` ne passe pas ;
- une entrée **absente** (exprès) n'a pas de raison, ou la probe la fournit quand même ;
- le mode que le profil déclare (`spec.invocation.system_prompt_mode`) n'est plus lu à ce champ, ou
  n'est plus une valeur que le lanceur accepte.

Une troisième classe, **connue**, est une divergence relevée : le lanceur lit une entrée que la
probe devrait fournir et ne fournit pas. Elle compte comme classée, le mur ne rougit pas pour elle,
et le témoin `divergences connues` de `runtime/test/probe/launch_contract.bats` la montre en `skip`
avec sa raison, qui nomme le ticket du correctif. Aucune aujourd'hui.

Une entrée absente se rouvre en lisant sa raison : c'est elle qui dit si elle doit devenir fournie.

| catégorie | entrée | classe | raison |
|---|---|---|---|
| arg | `$1` | fournie | le rôle : `probe` |
| arg | `$2` | fournie | le pod_id : le label `probe-<nom>` |
| arg | `$3` | fournie | le pod_dir : `$HOME`, le home du compte de l'agent sous Linux, le home de l'humain (le HOME du LaunchAgent) sous macOS, son profil (le HOME de la fenêtre, le `USERPROFILE` de `claude.exe`) sous Windows, où la pose écrit les fichiers ci-dessous. Sur macOS et Windows, le lanceur y réécrit donc le `.claude.json` du compte à chaque lancement : la machine est un banc, l'agent partage la configuration et le login Claude du compte (décision du capitaine, 2026-11-29), et la pose en garde la copie d'avant l'agent (`~/.lcars/claude.json.avant-agent`) |
| env | `LCARS_CLAUDE_BIN` | fournie | exportée par `probe_launch.sh` depuis sa propre `LCARS_CLAUDE_BIN`, `$HOME/.local/bin/claude` par défaut : sous Linux le PATH d'une unité systemd ne porte pas `~/.local/bin` ; sous macOS, le LaunchAgent la pose au `~/.local/bin/claude` du compte, nommé par son chemin ; sous Windows, la fenêtre la pose au `claude.exe` de l'humain (`<profil>\.local\bin\`, hors du PATH) |
| env | `LCARS_POD_SESSION_ID` | fournie | la conversation reprise, ou un UUID neuf |
| env | `LCARS_POD_RESUME` | fournie | `1` quand un transcript du cwd porte un échange |
| env | `LCARS_POD_SESSION_NAME_PREFIX` | fournie | `probe-<nom>`, le nom de la session dans la messagerie |
| env | `LCARS_POD_CWD` | fournie | `~/work` : au home, le niveau `project` des réglages du vendor serait `~/.claude/settings.json`, qu'il écrit lui-même ; sous Windows, sous la forme que `claude.exe` voit (`cygpath -m`, `C:/…/work`) : c'est la clé de `.claude.json` |
| env | `LCARS_JQ_BIN` | fournie | exportée par `probe_launch.sh` : le jq qu'il vérifie avant de lancer, `/usr/bin/jq` par défaut sous Linux, où l'unité ne la pose pas. Sur macOS, le LaunchAgent la pose au jq que la pose a retenu — celui d'Apple, `/usr/bin/jq`, s'il est là, sinon celui de brew : macOS n'en porte pas toujours. Sous Windows, Git Bash n'a pas de jq : la fenêtre pose le chemin du `jq.exe` que la pose a trouvé, hors de `/usr/bin` de Git (son installation demande une élévation), et le lanceur reçoit `probe/bin/probe_jq.sh`, qui l'appelle et retire les CR de ses fins de ligne — `append\r` ne serait pas un mode qu'il accepte |
| env | `LCARS_POD_HOME` | absente | décidé en B : sans bwrap, le pod_dir est le troisième argument ; `probe_launch.sh` l'`unset` |
| env | `LCARS_POD_REMOTE_CONTROL` | absente | décidé en B : l'argv de l'agent vient de son profil (`spec.invocation.remote_control`), pas de l'environnement de qui le lance ; `unset` |
| env | `LCARS_PERMISSION_MODE` | absente | décidé en B : le mode vient du profil (`spec.invocation.permission_mode`) ; `unset` |
| env | `LCARS_SETTING_SOURCES` | absente | décidé en B : le défaut du lanceur (`project,local`) est celui de l'agent ; `unset` |
| env | `LCARS_SKILLS_PLUGIN_DIR` | absente | décidé en B : la probe n'a pas de catalogue de skills ; `unset` |
| fichier | `.lcars/system-prompt.md` | fournie | le prompt léger, ajouté à celui du vendor (`append`) : `probe/agent/system-prompt.md` sous Linux, `probe/agent/system-prompt-macos.md` sous macOS, `probe/agent/system-prompt-windows.md` sous Windows — le mur vérifie chaque source |
| fichier | `.cap-profile.json` | fournie | le profil de l'agent |
| fichier | `.lcars/settings.json` | fournie | les hooks du réveil (`wake_hook.sh` sur `~/turn.flag`), chargés par `--settings` |
| fichier | `.mcp-fleet.json` | fournie | la configuration MCP de l'agent, posée depuis `probe/agent/mcp-fleet.json` : un seul serveur, `probe`, le pont des outils (`superviseur.py outils` sous le compte de l'agent, par le lien `~/.lcars/superviseur.py` que pose `probe_launch.sh`) ; le lanceur la passe en `--mcp-config … --strict-mcp-config`. Pas de MCP fleet : `.spec.scope.fleet_tools` retire les deux outils fleet. Sous Windows, le même fichier est posé, mais le pont ne joint rien avant W2 (ni superviseur, ni socket `AF_UNIX`) : le serveur `probe` ne démarre pas, et l'agent n'a aucun outil `mcp__probe__*` |
| fichier | `.claude.json` | absente | une sortie, pas une entrée : le lanceur l'écrit à chaque lancement (onboarding, `remoteControlAtStartup`) et ne le lit pas |
| fichier | `.claude/projects` | absente | écrit par le vendor sous le home de l'agent (macOS : son répertoire) ; `probe_launch.sh` lit ce même dossier pour choisir `LCARS_POD_SESSION_ID` et `LCARS_POD_RESUME`, et avant une reprise `probe_reprise.py` y réécrit les lignes du transcript dont le prompt système ou les outils enregistrés ne sont plus ceux du lancement ; le lanceur y revérifie le transcript avant `--resume` (témoins de B, « conversation », `runtime/test/probe/probe_launch.bats`) |
| champ | `.spec.invocation.remote_control` | fournie | `true` : l'agent rejoint la messagerie sous son label |
| champ | `.spec.invocation.permission_mode` | fournie | `bypassPermissions` |
| champ | `.spec.invocation.system_prompt_mode` | fournie | `append`, déclaré, jamais `null` : le prompt du vendor reste en amont |
| champ | `.spec.invocation.model` | absente | décidé en B (D16) : le vendor choisit, aucune valeur du vendor n'est écrite |
| champ | `.spec.invocation.effort` | absente | décidé en B (D16) : le vendor choisit, aucune valeur du vendor n'est écrite |
| champ | `.spec.scope.allowedTools` | fournie | les quatre outils du serveur `probe` (`mcp__probe__lire_depot`, `…forge_joignable`, `…mesure`, `…environnement`), que le lanceur joint en `--allowedTools` ; un tableau absent le fait échouer |
| champ | `.spec.scope.disallowedTools` | fournie | `[]`, pour la même raison |
| champ | `.spec.scope.fleet_tools` | fournie | `false` : l'agent n'a pas de MCP fleet, le lanceur ne lui pré-approuve ni `mcp__fleet__get_work_item` ni `mcp__fleet__submit_result` — `--allowedTools` ne porte que les outils de la probe ; absent, le lanceur les ajoute (l'argv des pods de la fleet, dont le schéma refuse ce champ) |
| champ | `.spec.interlocutor` | absente | seule la valeur `fleet` change l'argv : elle pose `--tools` avec les outils du profil, et `allowedTools` est vide — l'agent perdrait tous les outils intégrés du vendor ; absent, il les garde, comme un rôle qui parle à un humain |
