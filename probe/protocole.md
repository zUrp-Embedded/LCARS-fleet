# Vérifier l'agent d'une probe sur machine réelle

**Date** : 2026-11-22
**Dernière révision** : 2026-12-25
**Statut** : actif — protocole à jouer après le merge, par le capitaine ou un architecte, sur un laptop Ubuntu récent tout juste installé ou un Raspberry Pi sur une SD neuve, à partir de l'installation par `probe.sh` (§ 0, K) ; les poses à la main restent en annexe A, pour le diagnostic ; et le § 8 sur un Mac, par le capitaine ou l'agent de macbenth ; ce que la CI de `runtime/test/probe/` ne peut pas voir (le vendor, systemd, la messagerie, le LAN) ; le § 10 le terminal de la probe dans le deck (M) ; le § 11 vérifie l'agent sur un Mac (N2), par le capitaine sur macbenth ; le § 12 les outils de l'agent (H1), sur une probe posée ; le § 13 vérifie le superviseur sur un Mac (N3), par le capitaine sur macbenth ; le § 14 l'environnement de référence d'un projet et son empreinte (H3), sur une probe posée ; le § 15 vérifie l'installation de bout en bout (K) ; le § 16 vérifie l'agent sous Windows (W1), et le § 17 son superviseur (W2), à jouer par le capitaine sur winbench2 ; le § 18 vérifie l'installation d'un seul geste sur un Mac (N4), à jouer par le capitaine sur macbenth ; le § 20 le courrier (#563), sur un banc de chaque système et la boîte Syncthing qu'ils partagent ; le § 21 le Syncthing embarqué (#572) — sa pose sur une machine vierge, sa relance et son retour après un redémarrage, le maillage des probes et l'appareil de l'humain, et sa santé, mesurée et montrée au deck
**Référencé par** : `probe/README.md`, `probe/superviseur/README.md`, `probe.sh`

Chaque étape donne sa commande et le résultat attendu. Le process de l'agent se désigne par son
argv (`--remote-control`), pas par son nom : le binaire du vendor peut s'appeler d'après sa version.
 Un résultat différent s'écrit dans le
ticket, avec la sortie : c'est une mesure, pas un échec du protocole. `<nom>` est le nom de la
probe (`[a-z0-9-]{1,32}`), `<checkout>` le clone de lcars-fleet sur la machine,
`/opt/lcars-probe/lcars-fleet` — celui que `probe.sh` pose, lisible par tous les comptes.

## 0. L'installation : `probe.sh`

Le chemin d'installation d'une probe Linux (D14) : un geste, sur une machine neuve, en ssh, jusqu'au
login du vendor. `<deck>` est l'URL du deck du siège, celle où les humains se connectent (son port est
`LCARS_LANDING_PORT`), `<login>` l'humain dont la fleet pilotera la probe. `probe.sh` dit chaque étape
sur une ligne `probe.sh: …` ; quand l'une échoue, sa ligne dit pourquoi, et l'annexe A la rejoue seule.

| # | Commande | Attendu |
|---|---|---|
| 0.1 | sur le siège, sous `<login>` : `lcars probe enroll` | « code d'enregistrement : <code> », puis « valable jusqu'a <heure> (15 min), usage unique. » ; aucun jeton |
| 0.2 | sur la machine, en ssh : `curl -fsSL http://<siège>:10010/fleet/lcars-fleet/raw/probe.sh \| sudo bash -s -- <code> <deck> <nom> ; echo $?` | « machine : … », « paquets à installer : … » (ceux qui manquent : **à noter**), « sshd : … », « harnais : cloné depuis http://<siège>:10010/fleet/lcars-fleet.git dans /opt/lcars-probe/lcars-fleet (<sha>, main) », « posé : /etc/gitconfig (safe.directory …) », les lignes des deux poses (« compte lcars-agent : créé », « compte lcars-probe : créé », les « posé : … »), « probe <nom> enregistree : … », « configuration du superviseur : posée depuis l'enregistrement … », « superviseur relancé … », « probe_seat_key: clé du siège posée … », « CLI du vendor : installé … », une ligne « réseau : … » (0.11), « probe <nom> installée. », puis le login à jouer et la relance de l'agent ; ni le jeton ni la fleet à l'écran ; `0`. La durée totale est **à noter** |
| 0.3 | `command -v tmux jq git python3 sudo avahi-daemon avahi-browse ; systemctl is-enabled ssh.service ssh.socket ; systemctl is-active ssh.service ssh.socket` | sept chemins ; au moins un `enabled` et un `active` (Ubuntu démarre sshd par sa socket, Raspberry Pi OS par son service) |
| 0.4 | `sudo -u lcars-agent git -C /opt/lcars-probe/lcars-fleet rev-parse HEAD ; sudo -u lcars-probe git -C /opt/lcars-probe/lcars-fleet rev-parse HEAD ; git config --system --get-all safe.directory ; git -C /opt/lcars-probe/lcars-fleet rev-parse --abbrev-ref HEAD` | le même `<sha>` deux fois, sans « dubious ownership » ; `/opt/lcars-probe/lcars-fleet` ; `main` |
| 0.5 | `sudo stat -c '%a %U:%G %n' /etc/lcars-probe/enrollment.json /etc/lcars-probe/token /etc/lcars-probe/superviseur.json ; sudo cat /etc/lcars-probe/superviseur.json ; sudo sha256sum /etc/lcars-probe/enrollment.json /etc/lcars-probe/token /etc/lcars-probe/superviseur.json` | `600 root:root …/enrollment.json`, `640 root:lcars-probe` deux fois ; `{"deck": "<deck>", "fleet": "<login>"}` (sur plusieurs lignes) ; les trois sommes, **à garder** pour 0.8 et 0.10 |
| 0.6 | `sudo -iu lcars-agent /home/lcars-agent/.local/bin/claude --version ; sudo grep -c lcars-seat-key /home/lcars-agent/.ssh/authorized_keys` | une version, **à noter** ; `1` |
| 0.7 | `systemctl show -p MainPID,NRestarts lcars-probe lcars-agent` ; rejouer sans code : `curl -fsSL http://<siège>:10010/fleet/lcars-fleet/raw/probe.sh \| sudo bash ; echo $?` ; refaire le `show` | « paquets : déjà là », « harnais : déjà à jour », « inscription : déjà faite … aucun code demandé », « configuration du superviseur : déjà là (non touchée) », « clé du siège déjà posée », « CLI du vendor : déjà là », **aucune** ligne « posé : » ; `0` ; les mêmes `MainPID` et `NRestarts` avant et après, pour les deux unités |
| 0.8 | la ligne de 0.2 rejouée telle quelle (son code est consommé) | « probe_enroll: refuse par le deck (HTTP …) — code_used : … », puis « ÉCHEC — le deck refuse le code <code> … » ; sortie `3` ; les sommes de 0.5 inchangées |
| 0.9 | un nouveau code (0.1), puis `curl … \| sudo bash -s -- <code2>` | « configuration du superviseur : posée depuis l'enregistrement … », « superviseur relancé … » ; le `MainPID` de lcars-agent inchangé (0.7), celui de lcars-probe nouveau ; le journal du superviseur, comme au 7.2.4 |
| 0.10 | un code qui n'existe pas : `curl … \| sudo bash -s -- 0000` ; puis le deck coupé (une adresse où personne n'écoute) : `curl … \| sudo bash -s -- <code3> http://<siège>:9` | « refuse par le deck (HTTP …) — unknown_code : … », sortie `3` ; puis « le deck http://<siège>:9 ne répond pas … », sortie `4` ; les sommes de 0.5 inchangées après chacun |
| 0.11 | la ligne « réseau : » de 0.2 ; `nmcli -t -f NAME,UUID,TYPE connection show --active`, et pour chaque connexion : `nmcli -g connection.permissions connection show <uuid> ; nmcli -g connection.autoconnect connection show <uuid>` (et `nmcli -g 802-11-wireless-security.psk-flags connection show <uuid>` pour un Wi-Fi) | **à noter** : ce que le script a dit, et la forme réelle des champs (`user:<login>` ? `1 (agent-owned)` ?) — les doublures de `runtime/test/probe/probe_sh.bats` s'y recalent. Sur un Ubuntu Server sans NetworkManager : « pas de NetworkManager actif ». Un ⚠ porte son geste `nmcli` : le jouer, rejouer 0.7, puis le reboot du 5.3 le vérifie |
| 0.12 | les dernières lignes de 0.2 : `sudo -iu lcars-agent /home/lcars-agent/.local/bin/claude auth login`, puis `sudo systemctl restart lcars-agent` | le § 2 se joue avant, le § 3 les joue |

## 1. L'agent posé

`probe.sh` a joué la pose de l'agent (0.2) ; son geste à la main est en annexe (A1).

| # | Commande | Attendu |
|---|---|---|
| 1.3 | `sudo cat /etc/sudoers.d/lcars-agent ; sudo visudo -c` | une ligne `lcars-agent ALL=(ALL) NOPASSWD: ALL` ; `visudo -c` n'affiche qu'une ligne, « /etc/sudoers: parsed OK », sans ligne par fichier de `sudoers.d` |
| 1.4 | `systemctl cat lcars-agent` | l'unité de `probe_pose.sh --unit <nom>` : `StartLimitBurst=5`, `Restart=always`, `SuccessExitStatus=78`, `RestartPreventExitStatus=78`, aucun `Nice=` |

## 2. Avant le login : la garde

| # | Commande | Attendu |
|---|---|---|
| 2.1 | `sudo systemctl restart lcars-agent ; journalctl -u lcars-agent -n 5 --no-pager` | une ligne « probe: login Claude absent (… sans claudeAiOauth.accessToken) — sous le compte lcars-agent : « claude auth login », puis « sudo systemctl restart lcars-agent » » ; aucun `claude` lancé (`pgrep -u lcars-agent -af -- --remote-control` vide) |
| 2.2 | attendre 5 minutes, puis `systemctl is-failed lcars-agent ; systemctl show -p NRestarts lcars-agent` | `inactive` (pas `failed`) ; `NRestarts=0` |

## 3. Le login et le premier démarrage

| # | Commande | Attendu |
|---|---|---|
| 3.1 | `sudo -iu lcars-agent claude auth login` | le déroulé sans navigateur local est **à écrire** dans le ticket (une URL à ouvrir ailleurs, un code à recoller ?) ; à la fin, `~lcars-agent/.claude/.credentials.json` existe |
| 3.2 | `sudo systemctl restart lcars-agent ; systemctl is-active lcars-agent` | `active` — c'est le seul geste après le login, sans réinstallation |
| 3.3 | `journalctl -u lcars-agent -n 20 --no-pager` | « probe: probe-<nom> — session <uuid> (--session-id) ». Les lignes du lanceur (`claude_launch: system_prompt_mode=append …`) ne sont pas dans journald, et pas lisibles dans le pane tmux, que l'interface du vendor repeint : leur absence n'est pas un écart |
| 3.4 | `pgrep -u lcars-agent -af -- --remote-control` | l'argv porte `--remote-control probe-<nom>`, `--session-id <uuid>`, `--append-system-prompt-file /home/lcars-agent/.lcars/system-prompt.md`, `--permission-mode bypassPermissions`, `--disallowedTools`, `--allowedTools mcp__probe__lire_depot,mcp__probe__forge_joignable,mcp__probe__mesure,mcp__probe__environnement` (les outils du profil, et eux seuls), `--mcp-config /home/lcars-agent/.mcp-fleet.json --strict-mcp-config` ; **ni** `--model`, **ni** `--effort`, **ni** `--system-prompt-file` ; **ni** aucun `mcp__fleet__` : l'agent n'a pas de MCP fleet (`spec.scope.fleet_tools: false`) |
| 3.5 | `sudo -iu lcars-agent tmux -S /home/lcars-agent/.lcars/run/tmux.sock attach` (détacher : `Ctrl-b d`) | l'interface du vendor, **sans** dialogue de bypass ni de confiance ; aucune erreur sur `--disallowedTools ""`. Le pane affiche l'identifiant claude.ai de la session Remote Control, `session_…` : le relever, le § 4 en a besoin |
| 3.6 | mesure : le CLI accepte-t-il `--disallowedTools ""` ? | noter la réponse dans le ticket : la session de 3.5 est ouverte, et `journalctl` ne porte aucune erreur d'argument |

## 4. La messagerie

| # | Commande | Attendu |
|---|---|---|
| 4.1 | dans Claude Desktop du capitaine, la liste des sessions Remote Control | une session `probe-<nom>`. Elle peut ne pas y apparaître : elle se joint alors par son identifiant claude.ai, le `session_…` relevé au 3.5 ; noter dans le ticket laquelle des deux voies a servi |
| 4.2 | un architecte du siège écrit à la session de la probe (« ping »), par son nom `probe-<nom>`, ou par son `session_…` (3.5) quand la liste ne la montre pas | la probe accuse réception à l'architecte, puis répond ; l'architecte reçoit les deux, et n'accuse pas réception de l'accusé |

## 5. La reprise

| # | Commande | Attendu |
|---|---|---|
| 5.1 | donner à l'agent un échange (4.2 suffit), puis `sudo pkill -u lcars-agent -f -- --remote-control` | en moins de 10 s, l'unité relance (`journalctl` : « la session de l'agent est terminée », puis « session <même uuid> (--resume) ») |
| 5.2 | s'attacher (3.5) | la **même** conversation ; un message « RÉVEIL LCARS (hh:mm:ss) : reprise après une relance de l'agent, la machine n'a pas redémarré … tâches détachées (nohup, setsid, &) sont mortes … journal de travail » arrive **seul**, remis comme un « Stop hook feedback » (le canal du hook du réveil), pas comme un message de l'utilisateur, et l'agent y répond |
| 5.3 | `sudo reboot` ; après le boot, `systemctl is-active lcars-agent`, `journalctl -u lcars-agent -b --no-pager \| grep 'probe:'` et s'attacher (3.5) ; puis un architecte du siège écrit à la session de la probe (« ping », comme au 4.2) | `active` ; la même conversation ; le message dit « reprise après un reboot de la machine ». **La messagerie, dans les deux sens** : la probe accuse réception à l'architecte puis répond, l'architecte reçoit les deux ; l'écriture du siège ne reçoit pas « HTTP 409 — the peer session may have ended or restarted », et le compte rendu de l'agent n'est pas marqué « à sens unique » (il arrive au siège avec son adresse d'expéditeur). **Le réseau** : déjà là au démarrage de l'unité, le journal ne porte aucune ligne « réseau ». Monté tard (le Wi-Fi après `network-online.target`, mesuré sur linbench le 2026-11-22) : « probe: réseau injoignable (api.anthropic.com:443) — l'agent attend au plus 120 s avant de démarrer », puis « réseau joignable (api.anthropic.com:443) après <N> s — l'agent démarre », avant la ligne « session <uuid> (--resume) » ; le RÉVEIL arrive après. Monté après 120 s : « réseau toujours injoignable … l'agent démarre sans lui », puis, quand il répond, « l'agent, démarré sans lui, est relancé pour rejoindre la messagerie », une relance de l'unité, et le message dit « reprise après un reboot de la machine, puis une relance quand le réseau a répondu ». Noter dans le ticket lequel des trois cas a été vu, et le <N> |

## 6. sudo et le HALT

| # | Commande | Attendu |
|---|---|---|
| 6.1 | `sudo -iu lcars-agent sudo -n true ; echo $?` | `0`, sans mot de passe demandé |
| 6.2 | six fois de suite, attendre la relance puis tuer : `for i in 1 2 3 4 5 6; do sleep 7; sudo pkill -u lcars-agent -f -- --remote-control; done` | `systemctl is-failed lcars-agent` → `failed` ; `journalctl -u lcars-agent` : « Start request repeated too quickly » |
| 6.3 | `sudo systemctl reset-failed lcars-agent ; sudo systemctl start lcars-agent` | `active` ; la conversation reprend avec son message |

## 7. Le superviseur

Le superviseur (`probe/superviseur/README.md`) est posé et configuré par `probe.sh` (§ 0) ; ses gestes à la main sont en annexe (A7). `<siège>` est la
machine du siège, `<deck>` l'URL de son deck, celle où les humains se connectent (son port est
`LCARS_LANDING_PORT`), `<login>` le login de l'humain dont la fleet pilote la probe, et `<probe>` le nom
mDNS de la probe sur le LAN (`<hôte>.local`), `<sha>` le commit du checkout de la probe, celui que sa
description porte en `superviseur.harnais.commit` (`sudo git -C <checkout> rev-parse HEAD` sur la probe,
relu après un `update`). Les ordres du § 7.4 se déposent dans le registre du
runtime en marche par `lcars probe <verbe> <nom>`, sous `<login>` sur le siège : la commande passe par
le socket de contrôle de cet humain (`~/.lcars/run/api.sock`), et le donneur inscrit est « human ».

### 7.1 Le superviseur posé

| # | Commande | Attendu |
|---|---|---|
| 7.1.4 | `systemctl cat lcars-probe ; sudo cat /etc/sudoers.d/lcars-probe ; sudo visudo -c` | l'unité de `--unit <nom>` : `User=lcars-probe`, `Nice=19`, `IOSchedulingClass=idle` ; la ligne sudo de `start`, `stop`, `restart` de `lcars-agent.service` et de `probe_update.sh <nom>` ; `visudo -c` n'affiche qu'une ligne, « /etc/sudoers: parsed OK » (comme au 1.3) |

### 7.2 Le jeton et la configuration, par le code d'enregistrement

La probe reçoit son jeton par l'enregistrement par code (0.1, 0.2) : le jeton ne passe ni par un
écran, ni par un argv, ni par un presse-papier. Le code de 4 chiffres, lui, n'est pas un secret
durable : usage unique, 15 minutes. `probe.sh` tire la configuration du superviseur
(`/etc/lcars-probe/token`, `/etc/lcars-probe/superviseur.json`) d'`enrollment.json`, sans rien
afficher (0.5) ; le superviseur ne lit pas `enrollment.json` lui-même.

| # | Commande | Attendu |
|---|---|---|
| 7.2.4 | `sudo systemctl restart lcars-probe ; sleep 60 ; journalctl -u lcars-probe -n 5 --no-pager` | « inscrite auprès du deck <deck> (fleet <login>) », moins de 55 s après « superviseur démarré » : la ligne s'écrit à la première réponse du deck, qui tient la requête longue jusqu'à 50 s quand aucun ordre n'attend (`PROBE_WAIT_S`), plus 5 s de marge. Un refus s'y lit : « refus du deck … : 401 token_refused … », une seule ligne même s'il dure |

### 7.3 La probe au siège

| # | Commande | Attendu |
|---|---|---|
| 7.3.1 | sur le siège, sous `<login>` : `curl -s --unix-socket /run/lcars/console/<login>/deck.sock http://lcars/api/probes \| jq '.probes[] \| {name, seen_at_ms, expires_at_ms, d: .description.materiel}'` | une entrée `<nom>`, `seen_at_ms` récent, `expires_at_ms` = `seen_at_ms` + 150000, le matériel de la machine |
| 7.3.2 | idem, `jq '.probes[].description \| {mesure, agent, forge, bridage}'` | `mesure.en_cours` à `false`, l'unité de l'agent `active`, `claude` à `true`, la forge `joignable: true` |
| 7.3.3 | idem, avant les ordres du § 7.4 : `curl -s --unix-socket /run/lcars/console/<login>/deck.sock http://lcars/api/probes \| jq --arg sha '<sha>' '[.. \| strings \| scan("[0-9a-f]+") \| select(length >= 40 and . != $sha)] \| length'` | `0` : aucune suite de 40 chiffres hexadécimaux ou plus — la forme du jeton — hors du commit du checkout (`harnais.commit`, le seul attendu). Le jeton n'est cité nulle part : le siège ne l'a jamais vu |

### 7.4 Les ordres

Chaque verbe se dépose au siège par `lcars probe <verbe> <nom>`, puis son résultat se lit dans
`lcars probe list`, ou dans `GET /api/probes` (7.3.1, `jq '.probes[].results'`), en moins de 10 s.

| # | Verbe | Attendu |
|---|---|---|
| 7.4.1 | `status` | « probe <nom> : ordre status depose, id … (donneur : human). » au dépôt ; un résultat `ok: true` dont la `sortie` porte `"etat": "active"`, `"claude": true`, `"en_cours": false` |
| 7.4.2 | `stop` | `ok: true`, « systemctl stop lcars-agent.service : fait (0) — l'unité est maintenant inactive/dead » ; `pgrep -u lcars-agent -f -- --remote-control` vide sur la probe |
| 7.4.3 | `start` | `ok: true`, « … maintenant active/running » ; l'agent reprend sa conversation (§ 5.2) |
| 7.4.4 | `restart` | `ok: true` ; `systemctl show -p NRestarts lcars-agent` inchangé (un restart demandé n'est pas une mort) |
| 7.4.5 | `update`, puis, 90 s après, `journalctl -u lcars-probe --since -3min --no-pager` et `curl -s http://<probe>:10090/info \| jq .superviseur.harnais.commit` | `ok: true`, une sortie « harnais : <avant> → <après> (main) » (ou « déjà à jour »), les lignes de `probe_pose.sh`, « agent relancé », les lignes de `probe_superviseur_pose.sh` et « superviseur reposé ; il se relance lui-même sur le code à jour, une fois ce résultat rendu au deck » ; `git -C <checkout> log -1 --format=%H` = la tête de `main` à la forge. Le journal porte, après la ligne de l'ordre, « relance après update : les résultats sont rendus au deck, le superviseur sort … », « relance : le superviseur sort, systemd (Restart=always) le relance … », puis un nouveau « superviseur démarré : … » ; `/info` rend la tête de `main`. L'ordre ne rend qu'un résultat : la relance du superviseur ne le perd pas, ni ne le rend deux fois |
| 7.4.5 bis | sur la probe, `sudo <checkout>/probe/superviseur/probe_update.sh <nom>` (update joué à la main, en root par ssh) | sortie 0 ; les mêmes lignes, puis « probe_superviseur_pose: superviseur relancé (lcars-probe.service) » et « superviseur reposé et relancé sur le code à jour » : joué hors du superviseur, update le relance lui-même ; `systemctl show -p ActiveEnterTimestamp lcars-probe` a avancé |
| 7.4.6 | un verbe inconnu : `lcars probe reboot <nom> ; echo $?`, puis le même dépôt au runtime, sans la CLI : `curl -s -w ' %{http_code}\n' --unix-socket ~/.lcars/run/api.sock -H 'content-type: application/json' -d '{"verb": "reboot"}' http://localhost/api/probes/<nom>/orders` | la CLI refuse sans rien envoyer : « lcars: probe: verbe inconnu « reboot » — list, enroll, ou un ordre : start, stop, restart, status, update », puis `1` ; le runtime refuse avant la probe : `{"error":"unknown_verb","why":"le verbe n'est pas l'un de start, stop, restart, status, update"}` et `400` ; rien n'apparaît dans `lcars probe list`. Le refus de la probe elle-même (« verbe inconnu ») est tenu par la CI |
| 7.4.7 | `journalctl -u lcars-probe --since -10min --no-pager` | une ligne « ordre <id> <verbe> : … » par ordre ; chaque ordre stop, start ou restart y ajoute aussi trois lignes de sudo : « pam_unix(sudo:session): session opened … », « … COMMAND=/usr/bin/systemctl <verbe> lcars-agent.service », « pam_unix(sudo:session): session closed … » (update passe par le même sudo, sur `probe_update.sh <nom>`) ; rien d'autre entre deux ordres |

### 7.5 L'état de mesure

| # | Commande | Attendu |
|---|---|---|
| 7.5.1 | `sudo -iu lcars-agent python3 <checkout>/probe/superviseur/superviseur.py mesure pose essai du protocole` | `{"en_cours": true, "depuis": "…", "raison": "essai du protocole"}` |
| 7.5.2 | déposer `restart`, puis `stop`, puis `update` | trois résultats `ok: false`, « refusé : mesure_en_cours — … » ; le PID de `pgrep -u lcars-agent -f -- --remote-control` est le même avant et après |
| 7.5.3 | `curl -s http://<probe>:10090/info \| jq .mesure` et 7.3.2 | `en_cours: true` des deux côtés |
| 7.5.3 bis | la mesure toujours posée, sur la probe : `sudo <checkout>/probe/superviseur/probe_update.sh <nom> ; echo $?`, puis `sudo <checkout>/probe/superviseur/probe_superviseur_pose.sh <nom> ; echo $?` et `sudo <checkout>/probe/bin/probe_pose.sh <nom> ; echo $?` | chacun sort en `1` sur une ligne « ÉCHEC — mesure en cours (depuis <depuis>, raison : essai du protocole) : … ne touche à rien tant qu'elle est déclarée … » ; `git -C <checkout> log -1 --format=%H` inchangé (ni fetch ni reset), le PID de l'agent et `systemctl show -p ActiveEnterTimestamp lcars-probe` inchangés. La garde est dans les scripts : jouée en root, à la main, elle tient comme le refus des ordres |
| 7.5.4 | `sudo -iu lcars-agent python3 <checkout>/probe/superviseur/superviseur.py mesure leve`, puis déposer `restart` | `{"en_cours": false}` ; `ok: true`, même déposé aussitôt : le refus d'un ordre relit l'état de mesure à neuf. `/info` (7.5.3), lui, sert la même description pendant 5 s (`INFO_CACHE_S`) : il peut montrer encore `en_cours: true` jusqu'à 5 s après `mesure leve`, ce n'est pas un écart |

### 7.6 Le LAN

| # | Commande | Attendu |
|---|---|---|
| 7.6.1 | depuis une autre machine du LAN : `curl -s http://<probe>:10090/info \| jq '{nom, materiel, temperature, bridage, alimentation, energie, disque}'` | la description ; chaque mesure indisponible vaut `{"absent": "…"}` |
| 7.6.2 | idem : `curl -s http://<probe>:10090/info \| grep -c -e accessToken -e '"deck"'`, puis `curl -s http://<probe>:10090/info \| jq --arg sha '<sha>' '[.. \| strings \| scan("[0-9a-f]+") \| select(length >= 40 and . != $sha)] \| length'` ; puis **sur la probe**, contre le même `/info` : `curl -s http://localhost:10090/info \| sudo grep -cF -f /etc/lcars-probe/token` | `0` trois fois. Le dernier compare au contenu du fichier du jeton sans l'afficher ; il se joue sur la probe, seule à porter `/etc/lcars-probe/token` |
| 7.6.3 | idem : `curl -s -o /dev/null -w '%{http_code}\n' -X POST http://<probe>:10090/info ; curl -s -o /dev/null -w '%{http_code}\n' http://<probe>:10090/ ; curl -s -o /dev/null -w '%{http_code}\n' http://<probe>:10090/depot/` | `405`, `404`, `404` : une probe qui ne porte pas le rôle master ne sert que `/info` (le master, § 9) |
| 7.6.4 | depuis une autre machine du LAN : `avahi-browse -rt _lcars-probe._tcp` | une entrée « lcars-probe <nom> sur <hôte> », `port = [10090]`, `txt = ["path=/info" "name=<nom>"]` — le rôle master ne s'y annonce pas, même posé : la découverte passe par le deck (§ 9) |
| 7.6.5 | sur le siège (WSL2) : `avahi-browse -rt _lcars-probe._tcp` | **à noter** : le multicast atteint-il WSL2 ? Hors du chemin critique, le push au deck suffit (D9) |

### 7.7 Le poids, et `describe` sous le compte du superviseur

| # | Commande | Attendu |
|---|---|---|
| 7.7.1 | `touch /tmp/repere`, attendre 10 minutes sans ordre, puis `sudo find / -xdev -newer /tmp/repere -user lcars-probe 2>/dev/null` | rien : aucun fichier écrit par le superviseur |
| 7.7.2 | après une heure : `ps -o pid,rss,ni,cls,args -u lcars-probe` | **à noter** : le RSS (attendu sous 30 Mo), `NI` = 19, `CLS` = `TS` |
| 7.7.3 | `sudo grep write_bytes /proc/$(systemctl show -p MainPID --value lcars-probe)/io`, deux fois à 10 minutes d'écart, sans ordre entre les deux | `write_bytes` inchangé |
| 7.7.4 | `sudo -u lcars-probe python3 -I -B <checkout>/probe/superviseur/superviseur.py describe <nom> \| jq '.materiel, .temperature, .bridage, .energie'` | **à noter** (`03-PLAN.md` §1) : `product_name` est-il lisible sans root (sinon `materiel` absent ou le modèle du Pi) ? Sur le Pi, `bridage` décodé (le compte est dans `video` par l'unité ; sous `sudo -u`, sans ce groupe, une absence `vcgencmd … a échoué` est attendue et se note) |

## 8. Sur un Mac : `describe`

Joué par le capitaine ou par l'agent de macbenth, sous le compte de la session, sans pose : l'agent et
le superviseur se posent aux § 11 et § 12. `describe` se lance hors service, avec le
python d'Apple, `/usr/bin/python3` — celui qu'un service de launchd verra, `/opt/homebrew/bin` n'étant
pas dans son PATH. `<checkout>` est un clone de `main` sur le Mac ; le `git` d'Apple demande les outils
de ligne de commande de Xcode : sans eux, l'archive de la forge suffit
(`http://<siège>:10010/fleet/lcars-fleet/archive/main.tar.gz`). `describe` ne lance que des commandes
de macOS, sous la locale C, chacune bornée à 2 s (`MAC_COMMANDE_S`) : celles du 8.6.

| # | Commande | Attendu |
|---|---|---|
| 8.1 | `/usr/bin/python3 --version ; uname -sm ; sw_vers` | `Python 3.9.x` ; `Darwin arm64` ; la version de macOS et son build, **à noter** |
| 8.2 | `cd <checkout> && /usr/bin/time -p /usr/bin/python3 -I -B probe/superviseur/superviseur.py describe <nom> > /tmp/describe.json ; echo $?` | `0` ; la ligne `real` **à noter** : le temps total, attendu sous 1 s. `describe` est rejoué à chaque appel au deck et toutes les 5 s de `/info` au plus |
| 8.3 | `/usr/bin/jq '{hote, materiel, architecture, os, memoire, charge, alimentation, energie, disque}' /tmp/describe.json` | une valeur par champ : `hote` ; `materiel.modele` = `sysctl -n hw.model` (`Macmini9,1`), `fabricant` « Apple Inc. » ; `arm64` ; `os.nom` « macOS <version> (<build>) », `os.noyau` = `uname -r` ; `memoire` en Kio, `total_kio` = `sysctl -n hw.memsize` / 1024 (8388608 pour 8 Go) ; `charge` en flottants à point, `cpus`, et `coeurs` (`performance` et `efficacite`, 4 et 4 sur un M1) ; `alimentation.secteur` à `true` et `batteries` à `[]` sur le Mac mini — un MacBook rend la sienne, comparée à `pmset -g batt` ; `energie.profil_plateforme` et `veille_min` (`pmset -g`) ; `disque` de `/`, comparé à `df -k /`. Un `{"absent": …}` parmi ces champs est un écart : le noter avec sa raison |
| 8.4 | `/usr/bin/jq -c 'paths(type == "object" and has("absent")) as $p \| {champ: ($p \| map(tostring) \| join(".")), raison: getpath($p).absent}' /tmp/describe.json` | les absences, et elles seules : `temperature` et `bridage` (aucune lecture connue sans root), `energie.gouverneur` et `energie.preference_energie`, et `forge` quand le checkout n'a pas de remote `origin` (une archive). Chaque raison, hors `forge`, dit « macOS » ; aucune ne nomme `/proc`, `/sys` ou `systemctl`. `agent` n'est pas absent : `agent.unite` lu par `launchctl print` (`"etat": "non chargé"` avant la pose de l'agent, § 11), `agent.claude` par `ps` |
| 8.5 | `LC_ALL=fr_FR.UTF-8 sysctl -n vm.loadavg ; LC_ALL=fr_FR.UTF-8 /usr/bin/python3 -I -B probe/superviseur/superviseur.py describe <nom> \| /usr/bin/jq -c .charge` | la première peut rendre une virgule décimale (`{ 1,92 1,88 1,63 }`) ; la charge de `describe` reste en flottants à point (`1.92`) |
| 8.6 | `for loc in C "$LANG"; do for c in 'sysctl kern.hostname kern.osrelease hw.model hw.memsize hw.activecpu vm.loadavg vm.swapusage hw.perflevel0.name hw.perflevel0.physicalcpu hw.perflevel1.name hw.perflevel1.physicalcpu' sw_vers vm_stat 'pmset -g batt' 'pmset -g' 'pmset -g therm' "ioreg -rd1 -c IOPlatformExpertDevice \| grep -e manufacturer -e '\"model\"'"; do echo "\$ LC_ALL=$loc $c"; LC_ALL=$loc sh -c "$c" 2>&1; echo "(sortie $?)"; done; done > /tmp/sorties-mac.txt` | le fichier des sorties réelles, sous la locale C (celle de `describe`) puis sous celle de la session. Il se colle dans le ticket : ce sont les fixtures du Mac factice de `runtime/test/probe/probe_superviseur_test.py` (`SYSCTL_MACMINI`, `SW_VERS_SORTIE`, `VM_STAT_SORTIE`, `IOREG_SORTIE`, `BATT_SECTEUR`, `PMSET_SORTIE`), qu'un ticket recale sur elles. Le filtre d'`ioreg` ne garde que deux lignes : sa sortie complète porte le numéro de série. `pmset -g therm` n'est pas lu par `describe` : sa sortie, **à noter**, dira si le bridage se lit sans root. Une forme qui diffère de celle des fixtures est une mesure, pas un échec du protocole |

## 9. Le rôle master et son dépôt

Sur une probe Linux (ou un Mac, `~/.lcars-probe` au lieu de `/var/lib/lcars-probe`) que l'architecte
désigne, sous le compte de l'agent ; « une autre probe » est une probe de la même fleet, Windows
comprise (`probe/superviseur/README.md`, « Le rôle master et son dépôt »).

| # | Commande | Attendu |
|---|---|---|
| 9.1 | `python3 ~/.lcars/superviseur.py master etat \| jq .fleet` | `etat: "connu"`, `probe` et `url` nuls quand la fleet n'a pas de master ; `etat: "inconnu"` et son `pourquoi` quand le deck ne répond pas |
| 9.2 | `python3 ~/.lcars/superviseur.py master pose --lecture brutes=<un dossier de la machine> ; echo $?` | le JSON du rôle, `role: true`, `url` = `http://<adresse de la probe>:10090/depot/`, `depot` (les bornes : `8589934592`, `17179869184`, `1073741824` sans `/etc/lcars-probe/depot.json`) ; `0` |
| 9.3 | sur une autre probe, dans la minute : `python3 ~/.lcars/superviseur.py master etat \| jq .fleet` ; sur une probe Windows, la même commande sous Git Bash | `probe` = le nom du master, `url` = celle de 9.2, sans qu'elle ait été écrite nulle part |
| 9.4 | sur cette autre probe (Linux ou macOS) : `python3 ~/.lcars/superviseur.py master pose ; echo $?` | `cause: "autre_master"`, le nom du master, `3` ; sous Windows, `cause: "windows"`, `3` ; rien n'a changé (`master etat`) |
| 9.5 | depuis une autre machine : `u=<url> ; printf 'essai\n' > /tmp/e ; curl -fsS -T /tmp/e -H "X-Sha256: $(sha256sum /tmp/e \| cut -d' ' -f1)" "${u}essai/e" ; curl -s -o /dev/null -w '%{http_code}\n' -T /tmp/e "${u}essai/e"` | l'accusé `201` (`sha256`, `sha256_verifie: true`), puis `409` : un nom existant n'est pas remplacé |
| 9.6 | `curl -fsS "${u}essai/" \| jq .entrees ; curl -fsS -r 0-2 "${u}essai/e" ; curl -s -o /dev/null -w '%{http_code}\n' "${u}absent/"` | `[{nom: "e", type: "fichier", taille: 6, date: …}]` ; `ess` ; `404` |
| 9.7 | `curl -s -o /dev/null -w '%{http_code}\n' -X DELETE "${u}essai/e" ; curl -s -o /dev/null -w '%{http_code}\n' -T /tmp/e "${u}brutes/x"` | `405`, `403` : ni effacement par HTTP, ni écriture dans un dossier en lecture seule |
| 9.8 | sur le master : `sudo -u lcars-probe ln -s /etc/lcars-probe/token /var/lib/lcars-probe/depot/t` ; depuis l'autre machine : `curl -s -o /dev/null -w '%{http_code}\n' "${u}t"` ; puis retirer le lien | `403` : aucun secret servi, quel que soit le lien qui y mène |
| 9.9 | sur le master : `python3 ~/.lcars/superviseur.py master leve` ; depuis l'autre machine : `curl -s -o /dev/null -w '%{http_code}\n' "${u}essai/e"` | `404` aussitôt ; le fichier reste sur le disque du master (le ménage est à son agent) |

## 10. Le terminal de la probe dans le deck (M)

Le terminal se vérifie après le § 7 : la probe est enregistrée, son superviseur appelle le deck.
`<adresse>` est l'adresse que la probe déclare (10.5) ; `<login>` et `<deck>` sont ceux du § 7.

| # | Commande | Attendu |
|---|---|---|
| 10.1 | sur la probe : `systemctl is-active ssh.service ssh.socket` | au moins un `active` : `probe.sh` a posé `openssh-server` et activé sshd (0.3) |
| 10.2 | sur le siège, sous `<login>` : `stat -c '%a %U' ~/.lcars/probe-ssh/id_ed25519 ; stat -c '%a %U:%G' /run/lcars/console/<login>/probe-ssh.pub ; cut -d' ' -f1,3 /run/lcars/console/<login>/probe-ssh.pub` | `600 <login>` ; `640 <login>:lcars-console` ; `ssh-ed25519 lcars-seat:<login>@<siège>`. La paire est créée par `console.sh` au lancement des consoles de l'humain |
| 10.3 | réenregistrer la probe (0.1, puis 0.9 : `probe.sh` repose la clé du siège) ; sur la probe : `sudo jq -r '.seat_key' /etc/lcars-probe/enrollment.json \| cut -d' ' -f1,3 ; sudo grep -c PRIVATE /etc/lcars-probe/enrollment.json` | `ssh-ed25519 lcars-seat:<login>@<siège>`, la ligne de 10.2 ; `0` : aucune clé privée n'a voyagé |
| 10.4 | sur la probe : `sudo <checkout>/probe/bin/probe_seat_key.py`, rejouée aussitôt ; puis `sudo grep -c lcars-seat-key ~lcars-agent/.ssh/authorized_keys ; sudo stat -c '%a %U' ~lcars-agent/.ssh ~lcars-agent/.ssh/authorized_keys` | « clé du siège posée dans /home/lcars-agent/.ssh/authorized_keys … », puis « clé du siège déjà posée … » ; `1` ; `700 lcars-agent`, `600 lcars-agent` |
| 10.5 | `sudo systemctl restart lcars-probe`, attendre une minute ; sur le siège : `curl -s --unix-socket /run/lcars/console/<login>/deck.sock http://lcars/api/probes \| jq '.probes[].description.ssh'` | `adresse` : l'adresse de la probe sur le LAN (**à noter**, avec `ip -br addr` de la probe : est-ce bien celle que le siège joint ? sous WSL en NAT, c'est la question) ; `port` `22` ; `cle_hote` : `cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub` de la probe |
| 10.6 | le deck, rechargé, sous `<login>` | un groupe « Probes » dans le rail, sous les agents de la fleet, et un onglet `<nom>`. Aucune résolution mDNS n'a servi (7.6.5) |
| 10.7 | ouvrir l'onglet | le pane de l'agent : l'interface du vendor, celle du 3.5 |
| 10.8 | y taper un message à l'agent, puis Entrée | le texte s'affiche dans la saisie du vendor, et l'agent y répond |
| 10.9 | `Ctrl-b d` dans l'onglet ; sur la probe : `pgrep -u lcars-agent -f -- --remote-control ; systemctl is-active lcars-agent` | l'onglet dit « [detached …] » puis « [connexion fermee] » ; le même PID qu'avant 10.7, `active` : l'agent n'a pas été arrêté. Recharger la page rouvre l'attache |
| 10.10 | sur le siège, sous `<login>` : `ssh -F /dev/null -i ~/.lcars/probe-ssh/id_ed25519 -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null -l lcars-agent <adresse> id ; echo $?` | « open terminal failed: not a terminal », puis un code non nul ; **aucune** ligne `uid=` : la commande demandée n'est pas jouée |
| 10.11 | idem avec `sh -c 'echo libre'` à la place de `id`, puis avec `-tt` et sans commande | aucune ligne `libre` ; avec `-tt`, l'attache du pane de l'agent (détacher : `Ctrl-b d`) |
| 10.12 | idem, `-N -L 10091:127.0.0.1:10090` en tâche de fond, puis `curl -s -m 5 http://127.0.0.1:10091/info ; echo $?` | aucune description : la redirection est refusée (« administratively prohibited » dans la sortie de `ssh`), `curl` sort non nul |
| 10.13 | `sudo systemctl stop lcars-probe`, attendre 160 s, puis regarder le rail | l'onglet de la probe a disparu (le registre l'oublie 150 s après son dernier appel, la page relit l'état toutes les 10 s) ; `sudo systemctl start lcars-probe` : il revient en moins d'une minute |

## 11. Sur un Mac : l'agent (N2)

Joué par le capitaine sur macbenth, **dans sa session graphique** (Terminal), sous son compte : l'agent
tourne sous ce compte, par un LaunchAgent (`probe/README.md`, « Sur macOS »). `<humain>` est ce compte
(`id -un`), `<uid>` son `id -u`. L'agent tourne sous le HOME de ce compte, `~`, avec son login Claude
(décision du capitaine, 29/11 : `probe/README.md`, « L'agent partage la configuration et le login Claude
du compte ») ; une probe posée avant, avec l'ancien `~/.lcars-agent`, se reprend au 11.10. La session
Claude que le capitaine a déjà ouverte sur le Mac reste ouverte pendant tout le § : elle partage le
login de l'agent, et rien du § ne doit la tuer ni la déconnecter. Le process de l'agent se désigne par `--remote-control probe-<nom>` : un `pkill claude` tuerait aussi la
session de l'humain.

### 11.0 Les prérequis (ce que `probe.sh` pose sur un Mac, § 18)

| # | Commande | Attendu |
|---|---|---|
| 11.0.1 | `command -v brew \|\| ls /opt/homebrew/bin/brew` ; puis `brew install tmux bash flock` | brew présent (sinon : l'installeur de https://brew.sh, **à noter**) ; `/opt/homebrew/bin/tmux`, `/opt/homebrew/bin/bash` (`--version` : 5.x) et `/opt/homebrew/bin/flock` exécutables |
| 11.0.2 | `ls -l ~/.local/bin/claude /usr/bin/jq` | les deux, exécutables (relevé du 23/11 : claude 2.1.330, jq d'Apple) |
| 11.0.3 | un clone de `main` (ou l'archive de la forge, comme au § 8) **hors** de `~/Documents`, `~/Desktop` et `~/Downloads`, par exemple `~/lcars-fleet` ; `ls -l <checkout>/probe/bin/` | `probe_launch.sh`, `probe_pose.sh`, `probe_reseau.sh` exécutables. Dans un dossier que TCC protège, launchd ne pourrait pas lire le lanceur |
| 11.0.4 | `sudo grep -n includedir /etc/sudoers ; ls -ld /etc/sudoers.d` | une ligne `#includedir /private/etc/sudoers.d` ; le répertoire, `root wheel` |
| 11.0.5 | `sysctl -n kern.bootsessionuuid` ; `pmset -g assertions \| grep -i PreventUserIdleSystemSleep` | un UUID, **à noter** (le 11.7 le compare) ; les assertions déjà tenues — le `caffeinate` lancé à la main par le capitaine en est une : **l'arrêter** pour le 11.9, et le noter |

### 11.1 La pose

| # | Commande | Attendu |
|---|---|---|
| 11.1.1 | `sudo <checkout>/probe/bin/probe_pose.sh <nom>` | refus : « sur macOS, la pose se joue sous le compte de l'humain, sans sudo … », sortie 1, rien posé |
| 11.1.2 | `<checkout>/probe/bin/probe_pose.sh <nom>` | sudo demande le mot de passe une fois ; « compte : celui de l'humain, <humain> ; HOME de l'agent : le sien, /Users/<humain> », les « posé : … » (sudoers, les quatre fichiers, le LaunchAgent), « copie du .claude.json d'avant l'agent : /Users/<humain>/.lcars/claude.json.avant-agent … », « LaunchAgent lcars-agent : chargé dans gui/<uid> », « login Claude : celui du compte, déjà là — l'agent s'en sert » ; **aucune** commande de login ; aucun ⚠ ; sortie 0 |
| 11.1.3 | rejouer 11.1.2 | **aucune** ligne « posé : » ; « LaunchAgent lcars-agent : déjà chargé, l'agent n'est pas relancé » ; sortie 0 |
| 11.1.4 | `sudo cat /etc/sudoers.d/lcars-agent ; sudo visudo -c ; sudo -k ; sudo -n true ; echo $?` | `<humain> ALL=(ALL) NOPASSWD: ALL` ; `visudo -c` dit « parsed OK » pour chaque fichier ; `0`, sans mot de passe demandé |
| 11.1.5 | `diff <(<checkout>/probe/bin/probe_pose.sh --unit <nom>) ~/Library/LaunchAgents/lcars-agent.plist && plutil -lint ~/Library/LaunchAgents/lcars-agent.plist` | aucune différence ; « OK » |
| 11.1.6 | `launchctl print gui/$(id -u)/lcars-agent \| grep -E '^\s*(state\|runs\|last exit code\|program\|spawn type) ='` | `state = running`, `runs = 1` ; `spawn type` **à noter** (attendu : `interactive`) ; `plutil -extract EnvironmentVariables.HOME raw ~/Library/LaunchAgents/lcars-agent.plist` : `/Users/<humain>` |
| 11.1.7 | `tail -n 3 ~/.lcars/log/agent.log` ; **aucune** fenêtre du trousseau ouverte au lancement | « probe: probe-<nom> — session <uuid> (--session-id) » ; aucune ligne « login Claude du compte absent ». Une fenêtre « claude veut accéder… » du trousseau est un écart **à noter** : c'est ce que le HOME du compte doit supprimer |

### 11.2 Le login du compte, que l'agent partage

L'agent n'a pas de login à lui : il se sert de celui du compte, dans le trousseau de la session.

| # | Commande | Attendu |
|---|---|---|
| 11.2.1 | `~/.local/bin/claude auth status ; security find-generic-password -s 'Claude Code-credentials' 2>&1 \| grep -E '"acct"\|"mdat"\|keychain:'` | `"loggedIn": true` ; l'entrée du compte, et sa date de modification (`mdat`) **à noter** (ni l'un ni l'autre n'affiche le secret : pas de `-w`) |
| 11.2.2 | seulement si 11.2.1 rend `"loggedIn": false` : `~/.local/bin/claude auth login` dans la session, puis `launchctl kickstart -k gui/$(id -u)/lcars-agent` | le login du compte, une fois, comme pour toute session Claude ; puis 11.1.7 |
| 11.2.3 | `launchctl kickstart -k gui/$(id -u)/lcars-agent ; sleep 10 ; tail -n 3 ~/.lcars/log/agent.log ; launchctl print gui/$(id -u)/lcars-agent \| grep -E '^\s*state ='` | « session <même uuid> (--resume) » ; `state = running` ; **aucune** fenêtre du trousseau ; dans la session Claude déjà ouverte du capitaine, un message : elle répond, connectée |

### 11.3 Le premier démarrage

| # | Commande | Attendu |
|---|---|---|
| 11.3.1 | `ps -axo pid,args \| grep -- '--remote-control probe-<nom>' \| grep -v grep` | l'argv porte `--remote-control probe-<nom>`, `--session-id <uuid>` (minuscules), `--append-system-prompt-file /Users/<humain>/.lcars/system-prompt.md`, `--permission-mode bypassPermissions` ; ni `--model`, ni `--effort`, ni `mcp__fleet__` |
| 11.3.2 | `tmux -S ~/.lcars/run/tmux.sock attach` (détacher : `Ctrl-b d`) | l'interface du vendor, sans dialogue de bypass ni de confiance ; l'identifiant `session_…` du Remote Control **à relever** |
| 11.3.3 | `cmp ~/.lcars/system-prompt.md <checkout>/probe/agent/system-prompt-macos.md ; ls -la ~/.claude.json ~/.lcars/claude.json.avant-agent ; jq -r '.projects \| keys[]' ~/.claude.json` | aucune sortie de `cmp` ; `~/.claude.json` réécrit au lancement (le lanceur y pose l'onboarding et Remote Control), la copie d'avant l'agent datée de la pose ; la clé `/Users/<humain>/work` parmi celles du fichier |

### 11.4 La messagerie

| # | Commande | Attendu |
|---|---|---|
| 11.4.1 | dans Claude Desktop du capitaine, la liste des sessions Remote Control | une session `probe-<nom>`, ou sa jonction par le `session_…` de 11.3.2 ; noter laquelle des deux voies a servi |
| 11.4.2 | un architecte du siège écrit à la session (« ping ») | la probe accuse réception, puis répond ; l'architecte reçoit les deux et n'accuse pas réception de l'accusé. Demander à l'agent où il est : il répond que la machine est celle de l'humain, pas jetable, qu'il tourne sous son HOME avec sa configuration Claude (un banc), et que ses sessions et ses données ne sont pas à lui |

### 11.5 Un kill de claude, et la reprise

| # | Commande | Attendu |
|---|---|---|
| 11.5.1 | demander à l'agent de lancer `nohup sleep 3600 >/dev/null 2>&1 &` et de le noter dans son journal ; puis `pkill -f -- '--remote-control probe-<nom>'` | en moins de 10 s, la relance : le journal (`agent.log`) dit « la session de l'agent est terminée », puis « session <même uuid> (--resume) » ; la session Claude de l'humain, intacte |
| 11.5.2 | s'attacher (11.3.2) | la même conversation ; un message « RÉVEIL LCARS (hh:mm:ss) : reprise après une relance de l'agent, la machine n'a pas redémarré : ta conversation a repris. … vérifie lesquelles tournent encore (ps) … » arrive seul, comme un « Stop hook feedback », et l'agent y répond |
| 11.5.3 | `pgrep -f 'sleep 3600'` | **à noter** : la tâche détachée a-t-elle survécu à la relance ? (attendu : oui, launchd ne tue pas ce qui a quitté le groupe de processus ; le message de 11.5.2 ne dit pas qu'elle est morte) |

### 11.6 Une déconnexion, puis une connexion de l'humain

| # | Commande | Attendu |
|---|---|---|
| 11.6.1 | menu Pomme → Fermer la session ; puis rouvrir la session de <humain> | à la connexion, l'agent repart seul (`RunAtLoad`) : `launchctl print gui/$(id -u)/lcars-agent` → `state = running` |
| 11.6.2 | `tail -n 5 ~/.lcars/log/agent.log` ; s'attacher | « session <même uuid> (--resume) » ; le message dit « reprise après une relance de l'agent, la machine n'a pas redémarré » (le boot n'a pas changé) ; l'architecte joint la session (11.4.2) |

### 11.7 Un redémarrage, la connexion de l'humain, puis la reprise

| # | Commande | Attendu |
|---|---|---|
| 11.7.1 | `sudo shutdown -r now` ; au démarrage, le mot de passe FileVault, puis la session | **avant** la connexion, l'agent ne tourne pas, et la messagerie ne le joint pas (**à noter** : ce que l'architecte reçoit) ; la connexion automatique est-elle ignorée sous FileVault ? **à noter** |
| 11.7.2 | après la connexion : `sysctl -n kern.bootsessionuuid ; launchctl print gui/$(id -u)/lcars-agent \| grep -E '^\s*state =' ; grep 'probe:' ~/.lcars/log/agent.log \| tail -n 5` | un UUID différent de celui de 11.0.5 ; `state = running` ; « session <même uuid> (--resume) » ; une attente du réseau éventuelle, comme au 5.3 Linux (**à noter** : lequel des trois cas) |
| 11.7.3 | s'attacher ; puis un architecte écrit à la session | la même conversation ; le message dit « reprise après un reboot de la machine » et que les tâches détachées sont mortes après un redémarrage (`pgrep -f 'sleep 3600'` vide) ; la messagerie dans les deux sens, sans « HTTP 409 » |

### 11.8 Le HALT

| # | Commande | Attendu |
|---|---|---|
| 11.8.1 | `for i in 1 2 3 4 5 6; do sleep 7; pkill -f -- '--remote-control probe-<nom>'; done ; sleep 10` | `cat ~/.lcars/state/halt` : l'UUID de boot, puis « <date> : 6 démarrages en moins de 60 s » ; le journal : « probe: HALT — 6 démarrages en moins de 60 s : claude n'est pas lancé, et l'agent n'est plus relancé … » ; `launchctl print` : `state = not running`, `last exit code = 0` ; aucun process `--remote-control probe-<nom>` |
| 11.8.2 | `launchctl kickstart gui/$(id -u)/lcars-agent ; sleep 5 ; tail -n 1 ~/.lcars/log/agent.log` | « probe: HALT (… 6 démarrages en moins de 60 s) — l'agent n'est pas relancé … » : le HALT tient |
| 11.8.3 | `rm ~/.lcars/state/halt ; launchctl kickstart gui/$(id -u)/lcars-agent` | `state = running` ; la conversation reprend avec son message |

### 11.9 La QoS et la veille

| # | Commande | Attendu |
|---|---|---|
| 11.9.1 | `P=$(pgrep -f -- '--remote-control probe-<nom>') ; ps -o pid,pri,nice,args -p $P ; sudo taskinfo $P 2>/dev/null \| grep -iE 'qos\|darwinbg\|role\|background'` | `NI` à 0, `PRI` celui d'un processus de premier plan (≈ 31, pas 4) ; aucune politique « darwinbg » ni QoS `background`/`utility` ; la sortie de `taskinfo` **à noter** (son nom ou ses champs peuvent différer) |
| 11.9.2 | demander à l'agent de jouer `/usr/bin/time -p sh -c 'i=0; while [ $i -lt 3000000 ]; do i=$((i+1)); done'`, puis le jouer dans le Terminal de l'humain | les deux durées du même ordre, **à noter** : l'agent n'est pas sur les cœurs E (facteur 4,7 en arrière-plan) |
| 11.9.3 | `pmset -g assertions \| grep -B1 -A2 -i caffeinate` | une assertion `PreventUserIdleSystemSleep` tenue par `caffeinate -i -w <pid du lanceur>` ; **aucune** `PreventUserIdleDisplaySleep` de ce `caffeinate` : l'écran peut s'éteindre |
| 11.9.4 | laisser la machine sans geste plus longtemps que sa veille d'inactivité (`pmset -g` : `sleep`) ; puis un architecte écrit à la session | l'écran s'est éteint, la machine ne s'est pas endormie (`pmset -g log \| grep -i 'Entering Sleep'` sans entrée sur la période) ; l'agent répond |
| 11.9.5 | `launchctl kill TERM gui/$(id -u)/lcars-agent ; sleep 5 ; pmset -g assertions \| grep -ci caffeinate ; launchctl print gui/$(id -u)/lcars-agent \| grep -E '^\s*(state\|last exit code) ='` | `0` : l'assertion est lâchée avec l'agent ; `state = not running`, `last exit code = 0`, et 30 s plus tard toujours arrêté (un arrêt demandé n'est pas relancé). `launchctl kickstart gui/$(id -u)/lcars-agent` le redémarre |

### 11.10 La reprise d'une probe posée avant le 29/11, par `update`

Sur une probe posée avec l'ancien HOME à part (`~/.lcars-agent`, son propre login) — macbenth au 29/11 —,
**avant** toute autre étape du §, et sans aucun geste sur le Mac : la reprise est l'affaire de l'`update`
(`probe/README.md`, « Une probe posée avant le 29/11 »).

| # | Commande | Attendu |
|---|---|---|
| 11.10.1 | sur le Mac, avant : `ls ~/.lcars-agent ~/.lcars-agent/work ; plutil -extract EnvironmentVariables.HOME raw ~/Library/LaunchAgents/lcars-agent.plist ; grep lcars-seat-key ~/.ssh/authorized_keys \| grep -o -- '-S [^ ]*'` | l'ancien HOME et son `work/` ; `/Users/<humain>/.lcars-agent` ; `-S /Users/<humain>/.lcars-agent/.lcars/run/tmux.sock` (**à noter**) |
| 11.10.2 | au siège : `lcars probe update <nom>` | `ok: true` ; la sortie porte « reprise : … l'agent de l'ancien HOME est arrêté (LaunchAgent lcars-agent déchargé) », « reprise faite : /Users/<humain>/.lcars-agent n'est plus lu, il peut être retiré », « clé du siège : l'entrée lcars-seat-key attache la socket du HOME de l'agent (~/.lcars/run/tmux.sock) », « login Claude : celui du compte, déjà là » ; une ligne « ⚠ reprise : gardé dans … » est **à noter** |
| 11.10.3 | sur le Mac : `plutil -extract EnvironmentVariables.HOME raw ~/Library/LaunchAgents/lcars-agent.plist ; cat ~/.lcars-agent/LISEZMOI.txt ; ls ~/work ~/.lcars/state ; tail -n 5 ~/.lcars/log/agent.log` | `/Users/<humain>` ; le LISEZMOI dit la reprise et ce qui reste ; le travail et l'état de l'agent sous `~` ; « session <uuid d'avant> (--resume) » — la conversation d'avant reprise (sinon, **à noter**) ; **aucune** fenêtre du trousseau au lancement |
| 11.10.4 | dans Claude Desktop, la session `probe-<nom>` ; un architecte lui écrit | elle est dans la liste Remote Control et répond (le 29/11, l'agent de macbenth en était resté dehors) |
| 11.10.5 | `grep lcars-seat-key ~/.ssh/authorized_keys \| grep -o -- '-S [^ ]*'` ; puis l'onglet de la probe dans le deck | `-S /Users/<humain>/.lcars/run/tmux.sock` ; l'onglet attache la session de l'agent |
| 11.10.6 | `lcars probe update <nom>` une seconde fois | aucune ligne « reprise » : faite une fois. `rm -rf ~/.lcars-agent`, puis un kickstart : l'agent repart, rien ne le relisait |

## 12. Les outils de l'agent (H1)

Le superviseur est posé, configuré et inscrit (§ 7.1 à 7.3). `<projet>` est le slug d'un projet du siège
dont la fleet de `<login>` a la ready room, `<org>/<dépôt>` un dépôt de ce projet sur la forge, `<sha>`
un commit de ce dépôt qui n'est la tête d'aucune branche (`git ls-remote` ne le montre pas), `<branche>`
une de ses branches. Les appels d'outils se demandent à l'agent dans sa session (§ 3.5 ou § 4) : on lui
écrit « appelle `lire_depot` avec … », et il rend ce que l'outil répond.

### 12.1 La pose et le chargement

| # | Commande | Attendu |
|---|---|---|
| 12.1.1 | sur une probe posée avant H1, dont le superviseur tourne déjà sur un harnais qui porte l'update complet (7.4.5) : déposer `update` au siège, et rien d'autre | la sortie de l'`update` porte « posé : /home/lcars-agent/.mcp-fleet.json » et « posé : /home/lcars-agent/.cap-profile.json », puis, de la pose du superviseur, « posé : /etc/systemd/system/lcars-probe.service » et « superviseur : pas relancé ici (relance différée) … » ; `ok: true`. Le superviseur se relance ensuite de lui-même (le journal du 7.4.5) : aucun geste root à la main |
| 12.1.2 | `command -v git ; sudo stat -c '%a %U:%G %n' /var/lib/lcars-probe/outils /var/lib/lcars-probe/miroirs /var/lib/lcars-probe/outils/outils.sock` | un chemin ; `2750 lcars-probe:lcars-agent …/outils`, `755 lcars-probe:lcars-probe …/miroirs`, `660 lcars-probe:lcars-agent …/outils.sock` — le groupe de la socket est hérité du répertoire (setgid) : un autre groupe se note, l'agent ne joindrait pas le serveur |
| 12.1.3 | `journalctl -u lcars-probe -n 5 --no-pager` | « superviseur démarré : GET /info sur le port 10090, annonce _lcars-probe._tcp par avahi, outils de l'agent sur /var/lib/lcars-probe/outils/outils.sock » |
| 12.1.4 | `sudo systemctl restart lcars-agent`, puis `pgrep -u lcars-agent -af -- --remote-control` et `pgrep -u lcars-agent -af -- 'superviseur.py outils'` | l'argv du 3.4 ; un process `python3 -I -B /home/lcars-agent/.lcars/superviseur.py outils`, sous `lcars-agent`, enfant de `claude` |
| 12.1.5 | s'attacher (3.5), taper `/mcp` | le serveur `probe` connecté, quatre outils : `lire_depot`, `forge_joignable`, `mesure`, `environnement` (H3, § 14) ; aucun autre serveur. Le pane ne porte aucune demande de permission pour eux |
| 12.1.6 | demander à l'agent d'appeler `forge_joignable` | `joignable: true`, `mesure_a_iso` et `mesure_il_y_a_s` (au plus 900) ; avec `remesurer: true`, `mesure_il_y_a_s` à 0 |

### 12.2 Lire un dépôt du siège

| # | Commande | Attendu |
|---|---|---|
| 12.2.1 | l'agent appelle `lire_depot` avec `depot: <org>/<dépôt>`, `sha: <sha>` | `sha: <sha>`, `geste: clone`, `dossier: /home/lcars-agent/work/<dépôt>` ; la durée de l'appel est **à noter** |
| 12.2.2 | `sudo -iu lcars-agent git -C ~/work/<dépôt> rev-parse HEAD ; sudo find /home/lcars-agent/work/<dépôt> ! -user lcars-agent \| wc -l ; sudo -iu lcars-agent git -C ~/work/<dépôt> remote get-url origin` | `<sha>` ; `0` : chaque fichier est à l'agent ; `/var/lib/lcars-probe/miroirs/<org>/<dépôt>.git` |
| 12.2.3 | `sudo -iu lcars-agent git -C ~/work/<dépôt> push origin HEAD:refs/heads/essai ; echo $?` | un refus (« Permission denied » ou « unable to create … ») et un code non nul : le miroir n'est pas à l'agent, et rien ne va vers la forge |
| 12.2.4 | l'agent appelle `lire_depot` avec `depot: <org>/<dépôt>`, `branche: <branche>` | `geste: mise_a_jour`, `sha` = la tête de `<branche>` à la forge (`git ls-remote http://<siège>:10010/<org>/<dépôt>.git refs/heads/<branche>` sur le siège) |
| 12.2.5 | l'agent appelle `lire_depot` avec `depot: <org>/n-existe-pas`, `branche: main` | un refus, `cause: depot_inconnu` ; `sudo ls /var/lib/lcars-probe/miroirs/<org>/` ne porte pas `n-existe-pas.git` |
| 12.2.6 | `systemctl show -p MemoryPeak,MemoryMax lcars-probe` après 12.2.1 | **à noter** : le pic sous `MemoryMax` (256 Mio) ; un refus `cause: memoire` au 12.2.1 se note avec la taille du dépôt (`du -sh` du miroir) |

### 12.3 et 12.4 (retirés)

Le dépôt d'une probe vers une ready room, et sa file, sont retirés (#571).

### 12.5 Une mesure posée par l'outil

| # | Commande | Attendu |
|---|---|---|
| 12.5.1 | l'agent appelle `mesure` avec `action: pose`, `raison: essai H1` | `{"en_cours": true, "depuis": "…", "raison": "essai H1"}` |
| 12.5.2 | `sudo -iu lcars-agent python3 <checkout>/probe/superviseur/superviseur.py mesure etat` ; déposer `restart` au siège (§ 7.4) | le même état ; `ok: false`, « refusé : mesure_en_cours — … », le PID de l'agent inchangé (7.5.2) |
| 12.5.3 | l'agent appelle `mesure` avec `action: leve`, puis déposer `restart` | `{"en_cours": false}` ; `ok: true` |

### 12.6 Le poids, avec les outils

| # | Commande | Attendu |
|---|---|---|
| 12.6.1 | sans appel d'outil ni ordre : rejouer 7.7.1 et 7.7.3 | rien d'écrit, `write_bytes` inchangé : le serveur des outils dort dans `accept` |
| 12.6.2 | `sudo grep voluntary_ctxt_switches /proc/$(systemctl show -p MainPID --value lcars-probe)/task/*/status`, deux fois à une minute d'écart, sans ordre ni appel | **à noter** : seul le fil de la requête longue avance (un réveil par réponse du deck, toutes les 50 s au plus) ; les autres fils, inchangés |

## 13. Sur un Mac : le superviseur (N3)

Joué par le capitaine sur macbenth, dans sa session, sous son compte, après le § 11 : l'agent est posé
et connecté. Le superviseur tourne sous ce même compte (`probe/superviseur/README.md`, « Sur macOS »).
`<humain>` et `<uid>` sont ceux du § 11 ; `<siège>`, `<deck>`, `<login>` et `<sha>` ceux du § 7 ;
`<probe>` le nom mDNS du Mac (`<hôte>.local`). Les ordres se déposent comme au § 7.4.

### 13.1 La pose

| # | Commande | Attendu |
|---|---|---|
| 13.1.1 | `/usr/bin/python3 --version ; ls -l /usr/bin/dns-sd ; launchctl print gui/$(id -u)/lcars-agent \| grep -E '^\s*state ='` | `Python 3.9.x` (**à noter**) ; `dns-sd` présent ; `state = running` (11.2.5) |
| 13.1.2 | `sudo <checkout>/probe/superviseur/probe_superviseur_pose.sh <nom>` | refus : « sur macOS, la pose se joue sous le compte de l'humain, sans sudo … », sortie 1, rien posé |
| 13.1.3 | `<checkout>/probe/superviseur/probe_superviseur_pose.sh <nom>` | aucun mot de passe demandé ; « compte : celui de l'humain, <humain> ; état du superviseur /Users/<humain>/.lcars-probe », « posé : …/.lcars-probe/etc/superviseur.json », « posé : …/Library/LaunchAgents/lcars-probe.plist », « jeton à poser : … », « LaunchAgent lcars-probe : chargé dans gui/<uid> » ; aucun ⚠ ; sortie 0 |
| 13.1.4 | `launchctl print gui/$(id -u)/lcars-probe \| grep -E '^\s*(state\|pid) ='` ; rejouer 13.1.3 ; refaire le `print` | « configuration : déjà là (non touchée) », « LaunchAgent lcars-probe : déjà chargé, le superviseur n'est pas relancé », **aucune** ligne « posé : » ; `state = running` et le même `pid` avant et après |
| 13.1.5 | `stat -f '%Lp %Su %N' ~/.lcars-probe/etc ~/.lcars-probe/etc/superviseur.json ; diff <(<checkout>/probe/superviseur/probe_superviseur_pose.sh --unit <nom>) ~/Library/LaunchAgents/lcars-probe.plist && plutil -lint ~/Library/LaunchAgents/lcars-probe.plist ; launchctl print gui/$(id -u)/lcars-probe \| grep -E '^\s*(program\|spawn type) ='` | `700 <humain> …/etc`, `600 <humain> …/superviseur.json` ; aucune différence, « OK » ; `program = /usr/bin/python3` ; `spawn type` **à noter** (attendu : `background`) |
| 13.1.6 | `tail -n 3 ~/.lcars-probe/log/superviseur.log` | « superviseur démarré : GET /info sur le port 10090, annonce _lcars-probe._tcp par dns-sd, outils de l'agent sur /Users/<humain>/.lcars-probe/outils/outils.sock », « annonce _lcars-probe._tcp par dns-sd : name=<nom> path=/info », puis « configuration incomplète — /Users/<humain>/.lcars-probe/etc/superviseur.json : deck et fleet vide ; aucun appel au deck », une seule fois |

### 13.2 Le jeton et la configuration, par le code d'enregistrement

| # | Commande | Attendu |
|---|---|---|
| 13.2.1 | sur le siège, sous `<login>` : `lcars probe enroll` | « code d'enregistrement : <code> », valable 15 min, usage unique (0.1) |
| 13.2.2 | sur le Mac : `/usr/bin/python3 <checkout>/probe/bin/probe_enroll.py --out ~/.lcars-probe/etc/enrollment.json <deck> <nom> <code> ; stat -f '%Lp %Su' ~/.lcars-probe/etc/enrollment.json` | « probe <nom> enregistree : jeton et fleet ranges dans /Users/<humain>/.lcars-probe/etc/enrollment.json », sortie 0, ni le jeton ni la fleet à l'écran ; `600 <humain>` |
| 13.2.3 | `(umask 077 && cd ~/.lcars-probe/etc && /usr/bin/jq -er .token enrollment.json > token.new && /usr/bin/jq -e '{deck, fleet} \| select(.deck and .fleet)' enrollment.json > superviseur.json.new && mv -f token.new token && mv -f superviseur.json.new superviseur.json) ; echo $? ; stat -f '%Lp' ~/.lcars-probe/etc/token ~/.lcars-probe/etc/superviseur.json` | `0`, rien d'autre à l'écran ; `600` deux fois. Sans sudo : la configuration est au compte de l'humain |
| 13.2.4 | `launchctl kickstart -k gui/$(id -u)/lcars-probe ; sleep 60 ; tail -n 3 ~/.lcars-probe/log/superviseur.log` | « inscrite auprès du deck <deck> (fleet <login>) », moins de 55 s après « superviseur démarré » (7.2.4) |

### 13.3 La probe au siège

| # | Commande | Attendu |
|---|---|---|
| 13.3.1 | sur le siège : `curl -s --unix-socket /run/lcars/console/<login>/deck.sock http://lcars/api/probes \| jq '.probes[] \| select(.name == "<nom>") \| .description \| {materiel, mesure, agent, forge}'` | `materiel.modele` = `sysctl -n hw.model` du Mac ; `mesure.en_cours` à `false` ; `agent.unite` : `job` `gui/<uid>/lcars-agent`, `etat` `running`, `halt` `false` ; `agent.claude` à `true` ; la forge `joignable: true` |
| 13.3.2 | le 7.3.3, sur le siège | `0` : aucune suite de 40 chiffres hexadécimaux hors du commit du checkout |

### 13.4 Les ordres

| # | Commande | Attendu |
|---|---|---|
| 13.4.1 | `lcars probe status <nom>` | un résultat `ok: true`, sa sortie « état de gui/<uid>/lcars-agent et de l'agent », `"etat": "running"`, `"claude": true`, `"en_cours": false` |
| 13.4.2 | `lcars probe restart <nom>` ; sur le Mac : `grep 'probe:' ~/.lcars/log/agent.log \| tail -n 2` | `ok: true`, « launchctl kickstart -k gui/<uid>/lcars-agent : fait (0) — le job est maintenant running » ; « session <même uuid> (--resume) » ; la session Claude de l'humain, intacte |
| 13.4.3 | sur le Mac : `/usr/bin/python3 <checkout>/probe/superviseur/superviseur.py mesure pose essai du protocole` ; déposer `stop` ; puis `/usr/bin/python3 <checkout>/probe/superviseur/superviseur.py mesure leve` | `{"en_cours": true, …}` ; `ok: false`, « refusé : mesure_en_cours — … », l'agent toujours `running` ; `{"en_cours": false}` |
| 13.4.4 | `lcars probe stop <nom>`, attendre 30 s, puis `lcars probe start <nom>` | `ok: true`, « launchctl kill TERM gui/<uid>/lcars-agent : fait (0) — le job est maintenant not running », toujours arrêté 30 s après ; puis « launchctl kickstart gui/<uid>/lcars-agent : fait (0) — le job est maintenant running » |
| 13.4.5 | `lcars probe update <nom>`, puis, 60 s après, sur le Mac : `tail -n 4 ~/.lcars-probe/log/superviseur.log` | `ok: true`, « harnais : <avant> → <après> (main) » (ou « déjà à jour »), les lignes de `probe_pose.sh` sans mot de passe demandé (le sudoers du § 11), « agent relancé (gui/<uid>/lcars-agent) », les lignes de `probe_superviseur_pose.sh` et « superviseur reposé ; il se relance lui-même … » ; sa durée **à noter**. Le journal porte « relance après update : … », « relance : le superviseur sort, launchd (KeepAlive) le relance … » (ou, son LaunchAgent changé, « … rechargé (bootout, bootstrap) hors du job »), puis un nouveau « superviseur démarré : … » ; `launchctl print gui/<uid>/lcars-probe` le montre `running` |
| 13.4.5 bis | sur le Mac, une mesure posée (13.4.3) : `<checkout>/probe/superviseur/probe_update.sh <nom> ; echo $?`, puis la mesure levée | `1`, « ÉCHEC — mesure en cours (depuis …, raison : essai du protocole) : update ne touche à rien … » ; ni le checkout, ni l'agent, ni le superviseur n'ont bougé |
| 13.4.6 | sur le Mac : `ls -l ~/.lcars-probe/outils/outils.sock` ; puis demander à l'agent d'appeler `mcp__probe__forge_joignable`, puis `mcp__probe__mesure` avec `etat` | la socket, `srw-rw----` à <humain> ; l'agent rend `joignable: true` et `{"en_cours": false}` : le pont, lancé sous le HOME de l'agent, joint le superviseur sous le home du compte. Le § 12 joué sur le Mac, avec `~/.lcars-probe/` pour `/var/lib/lcars-probe/`, vérifie le reste des outils |

### 13.5 L'annonce, le LAN

| # | Commande | Attendu |
|---|---|---|
| 13.5.1 | sur le Mac : `ps -axo args \| grep '^/usr/bin/dns-sd -R'` | `/usr/bin/dns-sd -R lcars-probe <nom> sur <hôte> _lcars-probe._tcp local 10090 name=<nom> path=/info` |
| 13.5.2 | depuis une autre machine du LAN : `avahi-browse -rt _lcars-probe._tcp` | une entrée « lcars-probe <nom> sur <hôte> », `port = [10090]`, `txt = ["path=/info" "name=<nom>"]` (7.6.4) |
| 13.5.3 | idem : `curl -s -m 5 http://<probe>:10090/info \| jq '{nom, materiel}'` | la description du Mac. Une boîte de dialogue du pare-feu de macOS (python3 et les connexions entrantes) est **à noter**, avec la réponse donnée |
| 13.5.5 | `launchctl kill TERM gui/$(id -u)/lcars-probe ; sleep 15 ; launchctl print gui/$(id -u)/lcars-probe \| grep -E '^\s*state =' ; ps -axo args \| grep -c '^/usr/bin/dns-sd -R'` | `state = running` : relancé par launchd (`KeepAlive`) ; `1` — l'ancien `dns-sd` est parti avec son superviseur. Un `2` est **à noter** : un `dns-sd` orphelin |

## 14. L'environnement de référence d'un projet (H3)

Le superviseur est posé, configuré et inscrit (§ 7.1 à 7.3), les outils de l'agent chargés (§ 12.1).
Aucun projet ne déclare encore son environnement : la vérification se joue sur un dépôt d'essai,
`<org>/<bac>`, où le capitaine pousse depuis le siège deux commits. `<sha1>` porte
`requirements.txt` (`six==1.16.0`) et `.lcars/probe-environnement.json` :

```json
{"schema": 1,
 "commande": ["sh", "-c", "python3 -m venv --clear \"$BAC_WORK_DIR/venv\" && \"$BAC_WORK_DIR/venv/bin/pip\" install --quiet -r requirements.txt"],
 "variables": {"BAC_WORK_DIR": "{racine}"},
 "environnement": "{racine}/venv",
 "empreinte": {"lecteur": "python"}}
```

`<sha2>`, son enfant, ne change que `requirements.txt` (`six==1.15.0`). `--clear` recrée le virtualenv
à chaque construction : c'est ce qui rend la commande capable de réaligner. La probe a besoin de
`python3-venv` et de PyPI, pour cette commande seulement : c'est celle du projet. `<env>` désigne
`/var/lib/lcars-probe/environnements/<org>/<bac>`. Les appels d'outils se demandent à l'agent comme au
§ 12. Une fois des environnements construits, la description porte leurs sha : le 7.3.3 se lit alors
hors de ces sha.

### 14.1 La pose et le chargement

| # | Commande | Attendu |
|---|---|---|
| 14.1.1 | sur une probe posée avant H3 : déposer `update` au siège (7.4.5) | `ok: true`, la pose du superviseur dans sa sortie ; `sudo stat -c '%a %U:%G' /var/lib/lcars-probe/environnements` rend `2770 lcars-probe:lcars-agent` |
| 14.1.2 | `sudo systemctl restart lcars-agent`, s'attacher, `/mcp` | les quatre outils du 12.1.5, dont `environnement` |

### 14.2 Un projet qui ne déclare rien

| # | Commande | Attendu |
|---|---|---|
| 14.2.1 | l'agent appelle `environnement` avec `depot: fleet/lcars-fleet`, `branche: main` | un refus, `cause: sans_declaration`, le chemin `.lcars/probe-environnement.json` nommé |
| 14.2.2 | `sudo ls -A /var/lib/lcars-probe/environnements/ ; curl -s http://<probe>:10090/info \| jq .environnements` | rien ; `{}` |

### 14.3 Construire

| # | Commande | Attendu |
|---|---|---|
| 14.3.1 | l'agent appelle `environnement` avec `depot: <org>/<bac>`, `sha: <sha1>` | `geste: construit`, `environnement: <env>/reference/racine/venv`, `variables.BAC_WORK_DIR: <env>/reference/racine`, `empreinte.paquets_lus.six: 1.16.0`, l'interpréteur de la probe ; la durée de l'appel (`duree_s`) est **à noter** |
| 14.3.2 | `sudo find <env> ! -user lcars-agent \| wc -l ; sudo -iu lcars-agent git -C <env>/reference/source rev-parse HEAD` | `0` : tout est à l'agent ; `<sha1>` |
| 14.3.3 | `curl -s http://<probe>:10090/info \| jq '.environnements["<org>/<bac>"]'` | `reference.sha: <sha1>`, `reference.condense` = `defaut.condense` = le `condense` du 14.3.1, `ecart.aucun: true` — lu par le superviseur, sous son compte |

### 14.4 Modifier à la main, voir l'écart

| # | Commande | Attendu |
|---|---|---|
| 14.4.1 | `sudo -iu lcars-agent <env>/reference/racine/venv/bin/pip install --quiet six==1.15.0` | sortie 0 |
| 14.4.2 | attendre 6 s (le cache de `/info`), puis `curl -s http://<probe>:10090/info \| jq '.environnements["<org>/<bac>"].ecart'` | `aucun: false`, `n: 1`, `paquets.six: {"reference": "1.16.0", "lu": "1.15.0"}` |
| 14.4.3 | au siège, 7.3.1 avec `jq '.probes[].description.environnements'`, après le prochain appel du superviseur (50 s au plus) | le même écart : la description poussée au deck le porte |

### 14.5 Réaligner

| # | Commande | Attendu |
|---|---|---|
| 14.5.1 | l'agent appelle `environnement` avec `depot: <org>/<bac>`, `sha: <sha1>` | `geste: realigne`, `ecart_avant.paquets.six: {"reference": "1.16.0", "lu": "1.15.0"}`, le `condense` du 14.3.1 |
| 14.5.2 | 14.4.2 | `aucun: true`, `n: 0` |

### 14.6 Un A/B sans toucher la référence

| # | Commande | Attendu |
|---|---|---|
| 14.6.1 | `sudo find <env>/reference -newer <env>/reference/etat.json \| wc -l` et le `condense` de `reference` dans `/info` : les noter | un nombre, un condensé |
| 14.6.2 | l'agent appelle `environnement` avec `depot: <org>/<bac>`, `sha: <sha2>`, `nom: ab-six` | `geste: construit`, `environnement: <env>/ab-six/racine/venv`, `ecart_a_la_reference.paquets.six: {"reference": "1.16.0", "lu": "1.15.0"}` |
| 14.6.3 | `sudo -iu lcars-agent <env>/ab-six/racine/venv/bin/pip install --quiet six==1.14.0`, puis l'agent appelle `environnement` avec `action: etat`, `nom: ab-six` | `ecart_a_sa_construction.paquets.six: {"reference": "1.15.0", "lu": "1.14.0"}` ; dans `/info`, `nommes.ab-six` avec `sha: <sha2>` |
| 14.6.4 | l'agent appelle `environnement` avec `action: supprimer`, `nom: ab-six` | `supprime: <env>/ab-six` ; `sudo ls <env>` ne porte plus que `reference` ; `/info` n'a plus `ab-six` sous `nommes` |
| 14.6.5 | 14.6.1, puis 14.4.2 | le même nombre, le même condensé, `aucun: true` : la référence n'a pas bougé |
| 14.6.6 | l'agent appelle `environnement` avec `action: supprimer` (sans `nom`) | un refus, `cause: reference_protegee` |

### 14.7 Le poids, avec un environnement construit

| # | Commande | Attendu |
|---|---|---|
| 14.7.1 | sans appel d'outil ni ordre, et sans lire `/info` : rejouer 7.7.1 et 7.7.3 | rien d'écrit, `write_bytes` inchangé |
| 14.7.2 | si `strace` est sur la probe : `sudo timeout 120 strace -f -e trace=openat -p $(systemctl show -p MainPID --value lcars-probe) 2>&1 \| grep -c METADATA`, sans lire `/info` | `0` : les cycles reprennent l'empreinte lue, ils ne relisent pas les métadonnées des paquets |

### 14.8 Le rapport de mesure

| # | Commande | Attendu |
|---|---|---|
| 14.8.1 | demander à l'agent une mesure courte dans l'environnement de `<org>/<bac>` (`python -c 'import six; print(six.__version__)'`), et son rapport | il réaligne d'abord (un appel `environnement` au sha), lance la mesure avec les `variables` rendues, et le rapport porte le nom de l'environnement, le sha, le `condense`, l'interpréteur et l'écart (`aucun`) |

## 15. L'installation de bout en bout (K)

La vérification réelle de `probe.sh`, sur deux machines neuves : un laptop sous Ubuntu 26.04 tout juste
installé, puis un Raspberry Pi sur une SD neuve (Raspberry Pi OS Lite 64 bits, flashée avec Pi Imager,
ssh ouvert, D14). Chaque mesure **à noter** s'écrit dans le ticket, avec sa sortie.

| # | Geste | Attendu |
|---|---|---|
| 15.1 | sur l'Ubuntu 26.04 neuf : le § 0 entier, puis les § 2 à 7, le § 10 et le § 12 | conformes ; les écarts **à noter**, avec ce que la ligne de `probe.sh` disait |
| 15.2 | sur le Pi neuf : le § 0 entier ; puis `file -L /home/lcars-agent/.local/bin/claude ; uname -m` | 0.2 en `0` ; **mesure : l'installeur du vendor sert-il linux-arm64 ?** — sa sortie dans 0.2, `aarch64` deux fois, la version de 0.6. Un refus de l'installeur arrête `probe.sh` en 1 (« l'installeur du vendor a échoué ») : sa sortie se note telle quelle |
| 15.3 | sur chaque machine : 0.7 (le rejeu sans casse), puis 0.9 (un nouveau code) | conformes : rien de recréé, aucun agent relancé ; le jeton remplacé |
| 15.4 | sur chaque machine, après le login (§ 3) : le reboot du 5.3 | conforme, et le cas réseau vu ; la ligne « réseau : » de 0.2 disait-elle juste ? |
| 15.5 | sur le Pi, après un échange (4.2) : `sudo pkill -9 -u lcars-agent -f -- --remote-control`, attendre la relance ; puis un second échange, et la **coupure secteur** au milieu d'une réponse de l'agent ; le courant rendu, `journalctl -u lcars-agent -b --no-pager \| grep 'probe:'` et s'attacher (3.5) | **mesure : `--resume` après une coupure secteur.** « session <même uuid> (--resume) » ou un UUID neuf (le transcript tronqué a-t-il été écarté ?) ; la conversation reprise, et ce qu'elle a gardé du dernier échange ; le message de reprise dit « reprise après un reboot de la machine » |
| 15.6 | sur le Pi, après une heure de travail de l'agent : `ps -o pid,rss,args -u lcars-agent --sort=-rss \| head -n 5 ; free -m` | **mesure : la mémoire de l'agent sur un Pi** — le RSS de `claude` et de ses enfants, la mémoire libre ; le modèle du Pi et sa mémoire totale |
| 15.7 | réinstaller une machine : la reflasher (ou la réinstaller), un nouveau code, la même ligne (0.2) | conforme à 0.2 ; au siège, la probe reprend son nom, son jeton est remplacé (le précédent ne sert plus) |

## 16. Sous Windows : l'agent (W1)

À jouer par le capitaine sur winbench2, **dans sa session**, sous son compte, **sans élévation** :
aucune étape ne passe par « Exécuter en tant qu'administrateur », et une invite UAC qui s'ouvre est un
écart **à noter** (on y répond Non). L'agent tourne sous ce compte, dans sa fenêtre console
(`probe/README.md`, « Sur Windows »). Les commandes sont écrites pour **Git Bash** (`bash` : celui de
Git, ouvert par « Git Bash »), sauf celles marquées `cmd` ou `PS` (PowerShell). `<profil>` est
`%USERPROFILE%` (sous Git Bash : `$USERPROFILE`, et `~` quand Git Bash a le profil pour HOME), le
HOME de l'agent : il y tourne avec le login Claude du compte (décision du capitaine, 29/11 :
`probe/README.md`, « L'agent partage la configuration et le login Claude du compte ») ; une probe
posée avant, avec l'ancien `<profil>\.lcars-agent`, se reprend au 16.10. `<démarrage>` est le dossier
Démarrage, `$APPDATA/Microsoft/Windows/Start Menu/Programs/Startup`. La session Claude que le
capitaine a déjà ouverte reste ouverte pendant tout le § : elle partage le login de l'agent, et rien du
§ ne doit la tuer ni la déconnecter. Le process de l'agent se désigne par `--remote-control probe-<nom>`,
jamais par son nom (`claude.exe`) : un `taskkill /IM claude.exe` tuerait aussi la session de l'humain.
En PowerShell, la ligne qui le trouve, `<P>` plus bas :
`Get-CimInstance Win32_Process -Filter "CommandLine like '%--remote-control probe-<nom>%'"`.

### 16.0 Les prérequis (ce que W3 posera)

| # | Commande | Attendu |
|---|---|---|
| 16.0.1 | `uname -s ; command -v bash ; bash --version \| head -1 ; cygpath -w / ; cygpath -w "$BASH"` | `MINGW64_NT-10.0-19045` ; `/usr/bin/bash` ; GNU bash 5.x ; la racine de Git (`C:\Program Files\Git\` au relevé) ; son `usr\bin\bash.exe`. `ls "$(cygpath -u "$(cygpath -w /)")bin/bash.exe"` : le bash de Git que la fenêtre nommera |
| 16.0.2 | `ls -l "$USERPROFILE/.local/bin/claude.exe" ; command -v jq ; jq --version ; py -3 --version` | claude.exe présent ; un `jq` (sinon : poser `jq.exe` hors de `C:\Program Files\Git`, sans élévation — par exemple `<profil>\.local\bin\jq.exe` —, puis `export LCARS_JQ_BIN=<son chemin>` pour la pose) ; Python 3.10. **À noter** : la version de jq, et `printf '{"a":"b"}' \| jq -r .a \| od -c` (un `\r` avant `\n` : le CRLF que `probe_jq.sh` retire) |
| 16.0.3 | un clone de `main` (ou l'archive de la forge, comme au § 8) sous le profil, par exemple `~/lcars-fleet` ; `ls -l <checkout>/probe/bin/` | `probe_launch.sh`, `probe_pose.sh`, `probe_tenir.sh`, `probe_jq.sh`, `probe_veille.py` |
| 16.0.4 | `awk '$1 == "btime"' /proc/stat ; sleep 10 ; awk '$1 == "btime"' /proc/stat` ; et `PS` : `(Get-CimInstance Win32_OperatingSystem).LastBootUpTime` | les deux `btime` **identiques** (sinon on s'arrête : le boot du lanceur serait faux, le résultat va dans le ticket) ; la date du démarrage, la même que celle de PowerShell, **à noter** (le 16.7 la compare) |
| 16.0.5 | `cmd` : `where bash` ; `PS` : `wsl -l --running` | la liste des `bash.exe` du PATH de Windows, **à noter** (au relevé : celui de WSL d'abord) ; les distributions WSL qui tournent, **à noter** (le 16.3.6 compare) |

### 16.1 La pose

| # | Commande | Attendu |
|---|---|---|
| 16.1.1 | `<checkout>/probe/bin/probe_pose.sh --sudoers <nom> ; echo $?` | « pas de sudo sous Windows … », `1` |
| 16.1.2 | `<checkout>/probe/bin/probe_pose.sh <nom>` | **aucune invite UAC** ; « compte : celui de l'humain, <humain>, sans élévation ; HOME de l'agent : son profil, C:\Users\<humain> », les « posé : … » (les quatre fichiers, `lcars-agent.cmd`), « copie du .claude.json d'avant l'agent : … », « fenêtre lcars-agent : ouverte, et posée dans le dossier Démarrage de l'humain », « login Claude : celui du compte, déjà là — l'agent s'en sert » ; **aucune** commande de login ; aucun ⚠ ; sortie 0. Une fenêtre console `probe-<nom>` s'ouvre **et reste ouverte** |
| 16.1.3 | `tail -n 4 ~/.lcars/log/agent.log` | « probe: probe-<nom> — session <uuid> (--session-id) » ; **aucune** ligne « ⚠ USERPROFILE … n'est pas HOME », ni « login Claude du compte absent » |
| 16.1.4 | rejouer 16.1.2 | **aucune** ligne « posé : » ; la fenêtre rouverte, puis refermée comme en 16.1.2 ; sortie 0 |
| 16.1.5 | `diff <(<checkout>/probe/bin/probe_pose.sh --unit <nom>) "$APPDATA/Microsoft/Windows/Start Menu/Programs/Startup/lcars-agent.cmd" && cat "$APPDATA/Microsoft/Windows/Start Menu/Programs/Startup/lcars-agent.cmd"` | aucune différence ; `chcp 65001`, `set "HOME=C:/Users/<humain>"` et **aucun** `set "USERPROFILE=…"`, le `start "probe-<nom>" /d … /normal "C:\Program Files\Git\bin\bash.exe" "…/probe_tenir.sh" <nom>` ; **aucun** chemin écrit qui ne vienne de la machine (ni nom d'utilisateur ni lecteur autres que les siens) |
| 16.1.6 | `ls -la ~/.claude.json ~/.lcars/claude.json.avant-agent ; sha256sum ~/.lcars/claude.json.avant-agent` | `~/.claude.json` réécrit au lancement ; la copie d'avant l'agent datée de la pose, empreinte **à noter** (le 16.9 la compare) |

### 16.2 Le login du compte, que l'agent partage

L'agent n'a pas de login à lui : `claude.exe` prend celui du compte à `USERPROFILE`, que ni la fenêtre ni
le lanceur ne redéfinissent.

| # | Commande | Attendu |
|---|---|---|
| 16.2.1 | `"$USERPROFILE/.local/bin/claude.exe" auth status` | `"loggedIn": true` (le compte) |
| 16.2.2 | seulement si 16.2.1 rend `"loggedIn": false` : `cmd` : `"%USERPROFILE%\.local\bin\claude.exe" auth login` (la ligne de la pose), puis rouvrir l'agent (16.2.5) | le login du compte, une fois, comme pour toute session Claude |
| 16.2.3 | `PS` : `<P> \| % { $_.ProcessId }` ; puis demander à l'agent de jouer `echo $HOME $USERPROFILE` | un process ; `/c/Users/<humain> C:\Users\<humain>` : le profil du compte, sans `.lcars-agent` |
| 16.2.4 | dans la session Claude déjà ouverte du capitaine, un message | elle répond, connectée : le login partagé tient pour les deux |
| 16.2.5 | rouvrir l'agent : double-clic sur `lcars-agent.cmd` dans `shell:startup` (Win+R → `shell:startup`) | la fenêtre ouverte, une seconde s'ouvre et se ferme (« déjà tenu par une autre fenêtre ») ; fermée, une fenêtre `probe-<nom>` s'ouvre **et reste ouverte**, l'interface du vendor y paraît. `tail ~/.lcars/log/agent.log` : « probe: probe-<nom> — session <uuid> (--resume) » |

### 16.3 Le premier démarrage

| # | Commande | Attendu |
|---|---|---|
| 16.3.1 | `PS` : `<P> \| Select-Object ProcessId, Priority, CommandLine \| Format-List` | un seul process ; `Priority` `8` (normale) ; la ligne porte `--remote-control probe-<nom>`, `--session-id <uuid>` (minuscules), `--append-system-prompt-file C:/Users/<humain>/.lcars/system-prompt.md` (la forme du chemin **à noter**), `--permission-mode bypassPermissions` ; ni `--model`, ni `--effort`, ni `mcp__fleet__` |
| 16.3.2 | dans la fenêtre | l'interface du vendor, **sans** dialogue de bypass ni de confiance, en couleurs, les accents lisibles ; l'identifiant `session_…` du Remote Control **à relever**. Une interface en mode `--print` (une ligne puis la sortie) dirait que claude n'a pas de terminal : on s'arrête, le résultat va dans le ticket |
| 16.3.3 | `jq -r '.projects \| keys[]' ~/.claude.json` après une minute de session | la clé que `claude_launch.sh` a écrite (`C:/Users/<humain>/work`) ; **à noter** : une seconde clé que le vendor aurait ajoutée, et sa forme (`C:\\…` ?) — si elle diffère, le dialogue de confiance de 16.3.2 l'aurait montré |
| 16.3.4 | `ls ~/.claude/projects/` | un dossier `C--Users-<humain>-work` (la forme que le lanceur cherche pour la reprise) ; un autre nom est **à noter**, et la reprise du 16.5 échouera |
| 16.3.5 | demander à l'agent de jouer, par son outil Bash, `uname -s ; echo $BASH ; command -v bash ; echo $USERPROFILE` | `MINGW64_NT-…`, le bash de Git (`/usr/bin/bash`), `C:\Users\<humain>` : son shell est Git Bash, pas WSL, sous le profil du compte |
| 16.3.6 | `PS` : `wsl -l --running` | la même liste qu'en 16.0.5 : ni les hooks, ni le serveur MCP de l'agent n'ont lancé WSL |
| 16.3.7 | `ls -d ~/wake_hook.sh ~/turn.flag` | `wake_hook.sh` (un lien, ou la copie que fait `ln -s` sans le mode développeur : **à noter**), `turn.flag` absent (premier lancement) |

### 16.4 La messagerie

| # | Commande | Attendu |
|---|---|---|
| 16.4.1 | dans Claude Desktop du capitaine, la liste des sessions Remote Control | une session `probe-<nom>`, ou sa jonction par le `session_…` de 16.3.2 ; noter laquelle des deux voies a servi |
| 16.4.2 | un architecte du siège écrit à la session (« ping ») | la probe accuse réception, puis répond ; l'architecte reçoit les deux. Demander à l'agent où il est : il répond que la machine est celle de l'humain, qu'il n'a pas d'élévation, et que son shell est Git Bash |
| 16.4.3 | lui demander ses outils `mcp__probe__*` | le superviseur pas encore posé (§ 17) : aucun ; claude a signalé le serveur `probe` en échec sans s'arrêter : **à noter** ce que l'interface en dit. Posé, les quatre (17.5.3) |

### 16.5 Un kill de claude, et la reprise — le hook joué par le bash de Git

| # | Commande | Attendu |
|---|---|---|
| 16.5.1 | demander à l'agent de lancer `nohup sleep 3600 >/dev/null 2>&1 &` et de le noter dans son journal ; puis `PS` : `<P> \| Invoke-CimMethod -MethodName Terminate` | en moins de 10 s, la relance dans la **même** fenêtre : `agent.log` dit « la session de l'agent est terminée … — sa fenêtre la relance », « le lanceur est sorti en 3 — relancé dans 5 s », puis « session <même uuid> (--resume) » ; la session Claude de l'humain, intacte |
| 16.5.2 | regarder la fenêtre | la même conversation ; un message « RÉVEIL LCARS (hh:mm:ss) : reprise après une relance de l'agent, la machine n'a pas redémarré : ta conversation a repris. … vérifie lesquelles tournent encore (ps) … » arrive **seul**, comme un « Stop hook feedback », et l'agent y répond. **Sans lui, on s'arrête** : le hook n'a pas été joué, ou pas par le bash de Git — le résultat va dans le ticket |
| 16.5.3 | `cat ~/turn.flag ~/turn.flag.seen ; ls -d ~/turn.flag.lock* 2>&1` | les deux lignes identiques (le hook a écrit la trace de remise) ; **aucun** `turn.flag.lock.d` restant ; un `turn.flag.lock` (le fichier de `flock`) n'existe pas — sa présence dirait qu'un `flock` a été trouvé, **à noter** |
| 16.5.4 | `ps -ef \| grep 'sleep 3600' \| grep -v grep` | **à noter** : la tâche détachée a-t-elle survécu à la relance ? (attendu : oui, rien ne tue ce qui a quitté claude ; le message de 16.5.2 ne dit pas qu'elle est morte) |

### 16.6 Une déconnexion, puis une connexion de l'humain

| # | Commande | Attendu |
|---|---|---|
| 16.6.1 | Démarrer → Se déconnecter ; puis rouvrir la session | à la connexion, la fenêtre `probe-<nom>` s'ouvre seule (dossier Démarrage) ; Windows la lance-t-il tout de suite ou après un délai ? **à noter** |
| 16.6.2 | `tail -n 6 ~/.lcars/log/agent.log` ; regarder la fenêtre | « session <même uuid> (--resume) » ; le message dit « reprise après une relance de l'agent, la machine n'a pas redémarré » (le boot n'a pas changé) ; l'architecte joint la session (16.4.2) |

### 16.7 Un redémarrage, la connexion de l'humain, puis la reprise

| # | Commande | Attendu |
|---|---|---|
| 16.7.1 | Démarrer → Marche/Arrêt → **Redémarrer** (pas Arrêter : avec le démarrage rapide, un arrêt n'est pas un démarrage) ; au démarrage, la session | **avant** la connexion, l'agent ne tourne pas, et la messagerie ne le joint pas (**à noter** : ce que l'architecte reçoit) |
| 16.7.2 | après la connexion : `awk '$1 == "btime"' /proc/stat ; grep 'probe:' ~/.lcars/log/agent.log \| tail -n 5` | un `btime` différent de celui de 16.0.4 ; « session <même uuid> (--resume) » ; une attente du réseau éventuelle, comme au 5.3 Linux (**à noter** : lequel des trois cas) |
| 16.7.3 | regarder la fenêtre ; puis un architecte écrit à la session | la même conversation ; le message dit « reprise après un reboot de la machine » ; `ps -ef \| grep 'sleep 3600'` vide ; la messagerie dans les deux sens, sans « HTTP 409 » |
| 16.7.4 | mesure : Arrêter (pas Redémarrer), rallumer, ouvrir la session ; `awk '$1 == "btime"' /proc/stat` et la fin du journal | **à noter** : le `btime` a-t-il changé ? (attendu, avec le démarrage rapide : non, et le message dit « relance » — l'écart écrit au README) |

### 16.8 Le HALT et l'arrêt

| # | Commande | Attendu |
|---|---|---|
| 16.8.1 | `PS` : `1..6 \| % { Start-Sleep 7; <P> \| Invoke-CimMethod -MethodName Terminate }` ; puis 10 s | `cat ~/.lcars/state/halt` : le `btime`, puis « <date> : 6 démarrages en moins de 60 s » ; le journal : « probe: HALT — 6 démarrages … », puis « le lanceur est sorti en 0 … » ; la fenêtre s'est fermée ; aucun process `<P>` |
| 16.8.2 | rouvrir `lcars-agent.cmd` (16.2.5) | la fenêtre s'ouvre et se ferme ; le journal : « probe: HALT (… 6 démarrages en moins de 60 s) — l'agent n'est pas relancé … » : le HALT tient |
| 16.8.3 | `rm ~/.lcars/state/halt` ; rouvrir `lcars-agent.cmd` | la fenêtre reste ouverte ; la conversation reprend avec son message |
| 16.8.4 | rouvrir `lcars-agent.cmd` une seconde fois, l'agent tournant | une seconde fenêtre s'ouvre et se ferme ; le journal : « … déjà tenu par une autre fenêtre (pid <N>) — celle-ci ne lance rien » ; un seul process `<P>` |
| 16.8.5 | `kill $(cut -d' ' -f1 ~/.lcars/run/tenir)` | la fenêtre se ferme ; aucun process `<P>` ; `~/.lcars/run/tenir` absent. Rouvrir l'agent (16.2.5) le redémarre |
| 16.8.6 | fermer la fenêtre `probe-<nom>` par sa croix | aucun process `<P>` en 10 s ; **à noter** : `py` de la veille (`PS` : `Get-CimInstance Win32_Process -Filter "CommandLine like '%probe_veille%'"`) est-il parti aussi ? |

### 16.9 La priorité, la veille, et ce qui n'a pas bougé

Les priorités de mémoire et d'E/S d'un process ne se lisent pas par `Get-Process` : `Prio <pid>` les
lit par l'API (`GetProcessInformation(ProcessMemoryPriority)`, `NtQueryInformationProcess(ProcessIoPriority)`),
sans élévation — un process du compte. À coller une fois dans le PowerShell de la session :

```powershell
Add-Type -Namespace LCARS -Name Prio -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr OpenProcess(uint acces, bool herite, int pid);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
[DllImport("kernel32.dll")] public static extern bool GetProcessInformation(IntPtr h, int classe, ref int valeur, int taille);
[DllImport("ntdll.dll")] public static extern int NtQueryInformationProcess(IntPtr h, int classe, ref int valeur, int taille, IntPtr rendu);
'@
function Prio($id) {
  $h = [LCARS.Prio]::OpenProcess(0x0400, $false, $id)
  $m = -1; $io = -1
  [void][LCARS.Prio]::GetProcessInformation($h, 0, [ref]$m, 4)
  [void][LCARS.Prio]::NtQueryInformationProcess($h, 33, [ref]$io, 4, [IntPtr]::Zero)
  [void][LCARS.Prio]::CloseHandle($h)
  "pid $id : mémoire $m, E/S $io, CPU $((Get-Process -Id $id).PriorityClass)"
}
```

La mémoire va de 1 (très basse) à 5 (normale), les E/S de 0 (très basses) à 2 (normales) ; un `-1` est
une lecture refusée, **à noter**.

| # | Commande | Attendu |
|---|---|---|
| 16.9.1 | `PS` : `<P> \| % { (Get-Process -Id $_.ProcessId).PriorityClass }` | `Normal` |
| 16.9.1 bis | `PS` : `<P> \| % { Prio $_.ProcessId }` | pour chaque ligne, `mémoire 5, E/S 2, CPU Normal` : la fenêtre ouverte par la pose ou la connexion de l'humain ; un ordre du deck donne les mêmes (17.4.7) |
| 16.9.2 | demander à l'agent de jouer `time (i=0; while [ $i -lt 3000000 ]; do i=$((i+1)); done)`, puis le jouer dans Git Bash de l'humain | les deux durées du même ordre, **à noter** |
| 16.9.3 | `cmd` : `powercfg /requests` (sans élévation : si Windows la demande, `PS` : `Get-CimInstance Win32_Process -Filter "CommandLine like '%probe_veille%'"`, et le noter) | sous `SYSTEM:`, une entrée pour le `python.exe` de la veille ; **rien** sous `DISPLAY:` : l'écran peut s'éteindre |
| 16.9.4 | laisser la machine sans geste plus longtemps que sa veille d'inactivité (`powercfg /query SCHEME_CURRENT SUB_SLEEP STANDBYIDLE`, ou Paramètres → Alimentation) ; puis un architecte écrit à la session | l'écran s'est éteint, la machine ne s'est pas endormie (`PS` : `Get-WinEvent -LogName System -MaxEvents 50 \| ? Id -eq 42` sans entrée sur la période) ; l'agent répond |
| 16.9.5 | 16.8.5 (arrêter l'agent), puis `cmd` : `powercfg /requests` | plus d'entrée de la veille : elle est lâchée avec l'agent |
| 16.9.6 | rejouer 16.1.6 ; `"$USERPROFILE/.local/bin/claude.exe" auth status` | la même empreinte de la copie d'avant l'agent : rien ne l'a remplacée ; `"loggedIn": true` : le login du compte a tenu tout le § |

### 16.10 La reprise d'une probe posée avant le 29/11, par `update`

Sur une probe posée avec l'ancien HOME à part (`<profil>\.lcars-agent`, son propre login) — winbench2
au 29/11 —, le superviseur posé (§ 17), **avant** toute autre étape du §, sans geste sur le PC
(`probe/README.md`, « Une probe Windows posée avant le 29/11 »).

| # | Commande | Attendu |
|---|---|---|
| 16.10.1 | avant : `grep -i '^set "HOME=' "$APPDATA/Microsoft/Windows/Start Menu/Programs/Startup/lcars-agent.cmd" ; cut -d' ' -f1 ~/.lcars-agent/.lcars/run/tenir ; ls ~/.lcars-agent/work` | `set "HOME=C:/Users/<humain>/.lcars-agent"` ; le pid de la fenêtre qui tient l'agent, **à noter** ; son travail |
| 16.10.2 | au siège : `lcars probe update <nom>` | `ok: true` ; la sortie porte « reprise : la fenêtre de l'ancien HOME est arrêtée (pid <celui de 16.10.1>), l'agent avec elle », « reprise faite : … n'est plus lu, il peut être retiré », puis « agent relancé (fenêtre lcars-agent) » ; **aucune invite UAC** |
| 16.10.3 | `grep -ci '^set "\(HOME\|USERPROFILE\)=' "$APPDATA/Microsoft/Windows/Start Menu/Programs/Startup/lcars-agent.cmd" ; cat ~/.lcars-agent/LISEZMOI.txt ; ls ~/work ~/.lcars/state ; tail -n 5 ~/.lcars/log/agent.log` | `1` (le seul `set "HOME=C:/Users/<humain>"`) ; le LISEZMOI dit la reprise ; le travail et l'état sous le profil ; « session <uuid d'avant> (--resume) » (sinon, **à noter**) ; **une seule** fenêtre `probe-<nom>` ouverte, et un seul process `<P>` |
| 16.10.4 | un architecte écrit à la session `probe-<nom>` | elle répond, dans la liste Remote Control de Claude Desktop |
| 16.10.5 | `lcars probe update <nom>` une seconde fois | aucune ligne « reprise » : faite une fois ; le répertoire `.lcars-agent` peut être retiré |

## 17. Sous Windows : le superviseur (W2)

À jouer par le capitaine sur winbench2, après le § 16 (l'agent posé, connecté, sa fenêtre ouverte),
**dans sa session**, sous son compte, **sans élévation** : une invite UAC qui s'ouvre est un écart **à
noter** (on y répond Non), hors de la seule question du pare-feu (17.1.6). Le superviseur tourne sous ce
même compte (`probe/superviseur/README.md`, « Sur Windows »). Les conventions du § 16 valent ici : Git
Bash sauf `cmd` et `PS`, `<profil>` (le HOME de l'agent), `<démarrage>`, `<P>` ; `<sv>` est `<profil>\.lcars-probe`
(sous Git Bash : `~/.lcars-probe`, quand `~` est le profil — 17.0.1 le vérifie) ; `<siège>`, `<deck>`,
`<login>` sont ceux du § 7, et `<adresse>` l'adresse de winbench2 que la description donne
(`.description.ssh.adresse`, 17.3.1). Les ordres se déposent comme au § 7.4.

### 17.0 Les prérequis

| # | Commande | Attendu |
|---|---|---|
| 17.0.1 | `echo $HOME ; py -3 --version ; command -v git ; git --version` | `/c/Users/<humain>` (le profil ; sinon, `<sv>` s'écrit `$(cygpath -u "$USERPROFILE")/.lcars-probe` dans tout le §) ; `Python 3.10.x` ; un `git` (celui de Git for Windows, `/mingw64/bin/git` ou `/cmd/git`) |
| 17.0.2 | `ls "$APPDATA/Microsoft/Windows/Start Menu/Programs/Startup" ; cut -d' ' -f1 ~/.lcars/run/tenir` | `lcars-agent.cmd` seul ; le pid de la fenêtre de l'agent, **à noter** |
| 17.0.3 | `ls -l <checkout>/probe/superviseur/` | `superviseur.py`, `probe_superviseur_pose.sh`, `probe_superviseur_tenir.sh`, `probe_fenetre.sh`, `probe_update.sh` |

### 17.1 La pose

| # | Commande | Attendu |
|---|---|---|
| 17.1.1 | `<checkout>/probe/superviseur/probe_superviseur_pose.sh --avahi <nom> ; echo $?` | « sous Windows, aucune annonce mDNS … rien à imprimer », `1` |
| 17.1.2 | `<checkout>/probe/superviseur/probe_superviseur_pose.sh <nom>` | **aucune invite UAC** ; « compte : celui de l'humain, <humain>, sans élévation ; état du superviseur C:\Users\<humain>\.lcars-probe », « posé : …/.lcars-probe/etc/superviseur.json », « jeton à poser : … », « posé : …/Startup/lcars-probe.cmd », « fenêtre lcars-probe : ouverte, et posée dans le dossier Démarrage de l'humain » ; aucun ⚠ ; sortie 0. Une fenêtre `lcars-probe <nom>` paraît **minimisée** dans la barre des tâches |
| 17.1.3 | rejouer 17.1.2 | « configuration : déjà là (non touchée) », « fenêtre lcars-probe : le superviseur y tourne déjà (pid <N>), il n'est pas relancé », **aucune** ligne « posé : » ; une seule fenêtre `lcars-probe <nom>` |
| 17.1.4 | `diff <(<checkout>/probe/superviseur/probe_superviseur_pose.sh --unit <nom>) "$APPDATA/Microsoft/Windows/Start Menu/Programs/Startup/lcars-probe.cmd" && cat "$APPDATA/Microsoft/Windows/Start Menu/Programs/Startup/lcars-probe.cmd"` | aucune différence ; `chcp 65001`, `set "LCARS_PROBE_GIT_BASH=C:\Program Files\Git\bin\bash.exe"`, `start "lcars-probe <nom>" /d "C:\Users\<humain>\.lcars-probe" /min /low "…\bash.exe" "…/probe_superviseur_tenir.sh" <nom>` ; aucun chemin écrit qui ne vienne de la machine |
| 17.1.5 | `PS` : `Get-CimInstance Win32_Process -Filter "CommandLine like '%superviseur.py run%'" \| % { $_.CommandLine; (Get-Process -Id $_.ProcessId).PriorityClass }` | la ligne `… -X utf8 -I -B …\superviseur.py run <nom> --port 10090` d'un `python.exe` (et celle de `py.exe`) ; `Idle` : le superviseur passe après tout (l'agent : `Normal`, 16.9.1) |
| 17.1.6 | la boîte de dialogue du pare-feu de Windows (au premier démarrage, pour `python.exe`) | **à noter** : son texte, et la réponse donnée. Y répondre « Autoriser » demande l'élévation (une invite UAC) : c'est le seul geste du § qui la demande, fait une fois par l'humain ; sans lui, 17.3.3 et 17.6 ne se jouent que depuis winbench2 |
| 17.1.7 | `tail -n 3 ~/.lcars-probe/log/superviseur.log` | « superviseur démarré : GET /info sur le port 10090, annonce mDNS absente (Windows), outils de l'agent sur 127.0.0.1:<port> (porte C:\Users\<humain>\.lcars-probe\etc\outils.json) ; E/S en arrière-plan », puis « configuration incomplète — C:\Users\<humain>\.lcars-probe\etc\superviseur.json : deck et fleet vide ; aucun appel au deck », une seule fois |

### 17.2 Le jeton et la configuration, par le code d'enregistrement

| # | Commande | Attendu |
|---|---|---|
| 17.2.1 | sur le siège, sous `<login>` : `lcars probe enroll` | « code d'enregistrement : <code> », valable 15 min, usage unique (0.1) |
| 17.2.2 | sur winbench2 : `py -3 <checkout>/probe/bin/probe_enroll.py --out ~/.lcars-probe/etc/enrollment.json <deck> <nom> <code>` | « probe <nom> enregistree : jeton et fleet ranges dans C:\Users\<humain>\.lcars-probe\etc\enrollment.json » (ou sa forme `C:/…`), sortie 0, ni le jeton ni la fleet à l'écran |
| 17.2.3 | `(cd ~/.lcars-probe/etc && py -3 -c $'import json, os\nwith open("enrollment.json", encoding="utf-8") as f: e = json.load(f)\nwith open("token.new", "w", encoding="utf-8") as f: f.write(e["token"] + "\\n")\nwith open("superviseur.json.new", "w", encoding="utf-8") as f: json.dump({"deck": e["deck"], "fleet": e["fleet"]}, f)\nos.replace("token.new", "token")\nos.replace("superviseur.json.new", "superviseur.json")') ; echo $? ; ls ~/.lcars-probe/etc/` | `0`, rien d'autre à l'écran : le jeton passe d'un fichier à l'autre, jamais par l'écran ni un argument ; `enrollment.json`, `outils.json`, `superviseur.json`, `token` |
| 17.2.4 | `kill $(cut -d' ' -f1 ~/.lcars-probe/run/tenir) ; cmd //d //c "$(cygpath -w "$APPDATA/Microsoft/Windows/Start Menu/Programs/Startup/lcars-probe.cmd")" ; sleep 60 ; tail -n 3 ~/.lcars-probe/log/superviseur.log` | « arrêt demandé : le superviseur de la probe <nom> est arrêté, et n'est pas relancé », « superviseur démarré : … », puis « inscrite auprès du deck <deck> (fleet <login>) », moins de 55 s après « superviseur démarré » (7.2.4) |

### 17.3 La probe au siège, et `GET /info`

| # | Commande | Attendu |
|---|---|---|
| 17.3.1 | sur le siège : `curl -s --unix-socket /run/lcars/console/<login>/deck.sock http://lcars/api/probes \| jq '.probes[] \| select(.name == "<nom>") \| .description \| {hote, materiel, os, memoire, charge, temperature, bridage, alimentation, energie, agent, forge, superviseur, ssh}'` | `os.nom` « Windows 10 Pro … (build 19045.…) », `os.noyau` `10.0.19045` ; `materiel.modele` « To Be Filled By O.E.M. » (le registre, tel quel) ; `memoire.total_kio` la mémoire de la machine, `swap_*` absents ; `charge.1m` absent (« … load average »), `charge.cpus` le nombre de processeurs logiques ; `temperature` et `bridage` absents, leur raison dit l'élévation ; `alimentation` `{"secteur": true, "batteries": []}` ; `energie.profil_plateforme` « AMD Ryzen Balanced » ; `agent.unite` : `etat` `tenue`, `halt` `false`, et `agent.claude` `true` ; la forge `joignable: true` ; `superviseur.mdns` absent ; `ssh.cle_hote` absente (pas de terminal du deck). Chaque mesure absente a la forme `{"absent": "<pourquoi>"}` |
| 17.3.2 | le 7.3.3, sur le siège | `0` : aucune suite de 40 chiffres hexadécimaux hors du commit du checkout |
| 17.3.3 | sur le siège : `curl -s -m 5 http://<adresse>:10090/info \| jq '{nom, os, superviseur, agent}'` | la description de 17.3.1, sans `ssh`. Un délai dépassé est **à noter**, avec la réponse de 17.1.6 : le pare-feu garde le port |
| 17.3.4 | sur winbench2 : `curl -s http://localhost:10090/info \| jq -c '[.. \| objects \| select(has("absent")) \| keys] \| unique'` | `[["absent"]]` : un objet `absent` n'a que cette clé |

### 17.4 Les ordres

| # | Commande | Attendu |
|---|---|---|
| 17.4.1 | `lcars probe status <nom>` | un résultat `ok: true`, sa sortie « état de la fenêtre lcars-agent.cmd et de l'agent », `"etat": "tenue"`, `"claude": true`, `"en_cours": false` |
| 17.4.2 | `lcars probe restart <nom>` ; sur winbench2 : `grep 'probe:' ~/.lcars/log/agent.log \| tail -n 3 ; cut -d' ' -f1 ~/.lcars/run/tenir` | `ok: true`, « TerminateProcess de claude (pid <N>), que la fenêtre relance : fait (0) — la fenêtre est maintenant tenue (pid <M>) » ; « le lanceur est sorti en 3 — relancé dans 5 s », « session <même uuid> (--resume) » ; le **même** pid de fenêtre qu'en 17.0.2 ; la session Claude de l'humain, intacte |
| 17.4.3 | sur winbench2 : `py -3 <checkout>/probe/superviseur/superviseur.py mesure pose essai du protocole` ; déposer `stop`, puis `restart` ; puis `py -3 <checkout>/probe/superviseur/superviseur.py mesure leve` | `{"en_cours": true, …}` ; deux fois `ok: false`, « refusé : mesure_en_cours — … » (le texte de Linux), la fenêtre de l'agent toujours là, claude vivant ; `{"en_cours": false}` |
| 17.4.4 | `lcars probe stop <nom>`, attendre 30 s, puis `lcars probe start <nom>` | `ok: true`, « probe_fenetre.sh arreter : fait (0) — la fenêtre est maintenant fermée » ; la fenêtre `probe-<nom>` partie, aucun process `<P>`, toujours ainsi 30 s après ; puis « probe_fenetre.sh ouvrir : fait (0) — la fenêtre est maintenant tenue (pid …) », une fenêtre `probe-<nom>` rouverte, la conversation reprise |
| 17.4.5 | `lcars probe update <nom>` ; puis sur winbench2 : `tail -n 4 ~/.lcars-probe/log/superviseur.log` | `ok: true`, « harnais : <avant> → <après> (main) » (ou « déjà à jour »), les lignes de `probe_pose.sh` (« fenêtre lcars-agent : l'agent y tourne déjà … »), « agent relancé (fenêtre lcars-agent) », les lignes de la pose du superviseur (« … relance différée »), « superviseur reposé ; il se relance lui-même … » ; **aucune invite UAC** ; la fenêtre de l'agent rouverte ; sa durée **à noter**. `diff` de `lcars-agent.cmd` avant et après : aucune différence (les valeurs de la pose d'origine). Au journal : « relance après update : les résultats sont rendus au deck … », « relance : le superviseur sort, sa fenêtre (probe_superviseur_tenir.sh, Restart=always) le relance … », « le superviseur est sorti en 0 — relancé dans 10 s », puis « superviseur démarré » et « inscrite » : la même fenêtre (`~/.lcars-probe/run/tenir` inchangé) |
| 17.4.5 bis | `py -3 <checkout>/probe/superviseur/superviseur.py mesure pose essai ; <checkout>/probe/superviseur/probe_update.sh <nom> ; echo $? ; py -3 <checkout>/probe/superviseur/superviseur.py mesure leve` | « probe_update: ÉCHEC — mesure en cours (depuis …, raison : essai) : update ne touche à rien … », `1` : la garde de mesure lit l'état sous le profil ; rien n'a bougé (le commit du checkout, les deux fenêtres) |
| 17.4.6 | `cat ~/.lcars/bin/python3 ; PS` : `wsl -l --running` | `exec py -3 "$@"` ; la même liste qu'en 16.0.5 : ni les ordres ni `update` n'ont lancé le bash de WSL |
| 17.4.7 | si 17.4.5 a amené le code de #579 (« harnais : <avant> → <après> »), l'`update` a été joué par l'ancien superviseur : attendre « superviseur démarré » au journal, puis `lcars probe update <nom>` une seconde fois. Puis, `PS` (`Prio`, 16.9) : `<P> \| % { Prio $_.ProcessId }` ; puis `Get-CimInstance Win32_Process -Filter "CommandLine like '%superviseur.py run%'" \| % { Prio $_.ProcessId }` | pour chaque ligne de `<P>`, `mémoire 5, E/S 2, CPU Normal` : l'agent ouvert par un `update` du deck n'hérite pas de l'arrière-plan du superviseur (winbench2, 09/12 : mémoire 1, E/S 0) — les mêmes qu'en 16.9.1 bis. Le superviseur : `CPU Idle`, sa mémoire et ses E/S sous celles de l'agent, **à noter** : il reste en arrière-plan. Rejouer la lecture de `<P>` après le `start` de 17.4.4 : les mêmes |

### 17.5 Les outils de l'agent

| # | Commande | Attendu |
|---|---|---|
| 17.5.1 | `py -3 -c "import json, os; d = json.load(open(os.path.expanduser('~/.lcars-probe/etc/outils.json'))); print(d['hote'], d['port'])"` ; puis `cmd` : `netstat -ano \| findstr LISTENING \| findstr :<port>` | `127.0.0.1 <port>` (la clé n'est pas imprimée) ; une seule ligne, `127.0.0.1:<port>` — ni `0.0.0.0`, ni `[::]` |
| 17.5.2 | depuis le siège : `curl -s -m 5 http://<adresse>:<port>/ ; echo $?` | un code non nul (connexion refusée ou délai) : le port des outils ne se joint pas du réseau |
| 17.5.3 | demander à l'agent la liste de ses outils `mcp__probe__*`, puis d'appeler `mcp__probe__forge_joignable`, puis `mcp__probe__mesure` avec `etat` | les quatre ; `joignable: true` ; `{"en_cours": false}` : le pont, lancé par `python3` (`py -3`) sous le répertoire de l'agent, joint la porte du superviseur sous le profil |

### 17.7 Le poids, la relance, la session

| # | Commande | Attendu |
|---|---|---|
| 17.7.1 | `PS` : `Get-Process python \| ? { (Get-CimInstance Win32_Process -Filter "ProcessId=$($_.Id)").CommandLine -like '*superviseur.py run*' } \| Select Id, PriorityClass, CPU, WorkingSet64` ; 10 min plus tard, la même | `Idle` ; le temps processeur à peine monté, la mémoire stable : **à noter**, les deux lignes |
| 17.7.2 | le gestionnaire des tâches : « Fin de tâche » sur le `python.exe` du superviseur ; 15 s plus tard, `tail -n 3 ~/.lcars-probe/log/superviseur.log` | « le superviseur est sorti en <code> — relancé dans 10 s », puis « superviseur démarré : … » et « inscrite auprès du deck … » : la fenêtre le relance |
| 17.7.3 | Démarrer → Se déconnecter, puis rouvrir la session | les deux fenêtres rouvertes par le dossier Démarrage (`probe-<nom>`, et `lcars-probe <nom>` minimisée) ; 17.4.1 rejoué : `ok: true` |
| 17.7.4 | rejouer 16.9.6 | le `.claude.json` de l'humain et son login n'ont pas bougé de tout le § |

## 18. Sur un Mac : l'installation d'un seul geste (N4)

À jouer par le capitaine sur macbenth, qui n'a pas de probe, **sous le compte actif** (celui de sa
session graphique), en ssh ou dans le Terminal, **sans sudo** (`probe/README.md`, « Sur macOS »,
« L'installation d'un seul geste »). `<humain>` et `<uid>` sont ceux du § 11 ; `<siège>`,
`<deck>`, `<login>` ceux du § 0 ; `<checkout>` est ici `~/.lcars-probe/lcars-fleet`. La session Claude
déjà ouverte du capitaine reste ouverte pendant tout le § : elle sert de témoin, rien ne doit la toucher.
Un LaunchAgent `lcars-agent` ou `lcars-probe` qu'un essai à la main a laissé (§ 11, § 13) est **à
noter** : la pose le réécrit sur le clone de `probe.sh`, et le recharge.

| # | Commande | Attendu |
|---|---|---|
| 18.0 | `command -v brew \|\| ls /opt/homebrew/bin/brew /usr/local/bin/brew ; /bin/bash --version \| head -n 1 ; ls -l /usr/bin/jq ; xcode-select -p ; ls -l ~/.local/bin/claude ; ls -d ~/.lcars-probe ~/.lcars-agent ~/Library/LaunchAgents/lcars-*.plist` | brew présent (sinon 18.2) ; le bash de macOS, `3.2.x` **à noter** ; la présence de `/usr/bin/jq` **à noter** (relevé du 23/11 : celui d'Apple) ; un chemin des outils de ligne de commande ; claude, **à noter** ; ni `~/.lcars-probe`, ni `~/.lcars-agent`, ni LaunchAgent `lcars-*` (sinon : à noter, ci-dessus — un `~/.lcars-agent` d'avant le 29/11 est repris par la pose, 11.10) |
| 18.1 | sur le siège : `lcars probe enroll` ; sur le Mac : `curl -fsSL http://<siège>:10010/fleet/lcars-fleet/raw/probe.sh \| sudo bash -s -- <code> <deck> <nom> ; echo $?` | « ÉCHEC — sur macOS, probe.sh se joue sous le compte actif de la machine, sans sudo … », `1` ; `ls ~/.lcars-probe` : absent. Le code n'a pas servi |
| 18.2 | seulement si brew manque : la ligne de 18.3 | « ÉCHEC — brew absent : probe.sh ne l'installe pas … », la commande officielle `/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"`, `1`, rien posé ; la jouer dans la session (elle demande le mot de passe), puis 18.3 |
| 18.3 | `curl -fsSL http://<siège>:10010/fleet/lcars-fleet/raw/probe.sh \| bash -s -- <code> <deck> <nom> ; echo $?` | dans l'ordre : « machine : macOS <version>, arm64, compte <humain> » ; « brew : à installer : … » puis « brew : installés : … », ou « brew : déjà là » (**à noter**) ; « jq : /usr/bin/jq, celui de macOS » (ou « celui de brew », **à noter**) ; « harnais : cloné depuis http://<siège>:10010/fleet/lcars-fleet.git dans /Users/<humain>/.lcars-probe/lcars-fleet (<sha>, main) » — jusque-là, le bash de macOS : une ligne « bad substitution » ou « unbound variable » avant elle est **à noter** ; « probe <nom> » ; la pose de l'agent, **sudo y demande le mot de passe une fois** (le sudoers), ses « posé : … », « LaunchAgent lcars-agent : chargé dans gui/<uid> » ; la pose du superviseur, « LaunchAgent lcars-probe : chargé dans gui/<uid> » ; « probe <nom> enregistree : … » ; « configuration du superviseur : posée depuis l'enregistrement (…/.lcars-probe/etc/token, …, 0600, au compte <humain>) », « superviseur relancé … » ; « probe_seat_key: clé du siège posée dans /Users/<humain>/.ssh/authorized_keys (attache du tmux de l'agent seulement) », puis « terminal du deck : sous le compte <humain> — il s'ouvre si la Session à distance (Remote Login) de macOS est ouverte à ce compte … », ou, la Session à distance jamais ouverte, « ⚠ terminal du deck : la Session à distance (Remote Login) de macOS n'a jamais été ouverte (/etc/ssh/ssh_host_ed25519_key.pub absente) … » (**à noter**) ; « CLI du vendor : déjà là … » (ou installé) ; « réseau : pas de vérification nmcli sur macOS … » ; « probe <nom> installée. » ; « reste à faire : terminal du deck … » dans le second cas seulement ; « login Claude : celui du compte, déjà là — l'agent s'en sert … » (le compte connecté), sinon le login du compte à jouer (`/Users/<humain>/.local/bin/claude auth login`) puis `launchctl kickstart -k gui/<uid>/lcars-agent` — jamais sous un autre HOME. Aucun autre ⚠ que la Session à distance jamais ouverte et le claude absent avant le vendor ; ni le jeton ni la fleet à l'écran ; `0`. La durée **à noter** |
| 18.4 | `stat -f '%Lp %Su %N' ~/.lcars-probe/etc ~/.lcars-probe/etc/enrollment.json ~/.lcars-probe/etc/token ~/.lcars-probe/etc/superviseur.json ; cat ~/.lcars-probe/etc/superviseur.json ; shasum -a 256 ~/.lcars-probe/etc/enrollment.json ~/.lcars-probe/etc/token ~/.lcars-probe/etc/superviseur.json` | `700 <humain> …/etc`, puis `600 <humain>` trois fois ; `{"deck": "<deck>", "fleet": "<login>"}` (sur plusieurs lignes) ; les trois sommes, **à garder** pour 18.9 et 18.11 |
| 18.5 | `git -C ~/.lcars-probe/lcars-fleet rev-parse --abbrev-ref HEAD ; plutil -extract ProgramArguments.0 raw ~/Library/LaunchAgents/lcars-agent.plist ; plutil -extract EnvironmentVariables.LCARS_JQ_BIN raw ~/Library/LaunchAgents/lcars-agent.plist ; plutil -extract ProgramArguments.3 raw ~/Library/LaunchAgents/lcars-probe.plist ; sudo -k ; sudo -n true ; echo $?` | `main` ; `<préfixe de brew>/bin/bash` ; le jq de 18.3 ; `/Users/<humain>/.lcars-probe/lcars-fleet/probe/superviseur/superviseur.py` ; `0`, sans mot de passe demandé |
| 18.6 | `tail -n 3 ~/.lcars-probe/log/superviseur.log ; grep -c lcars-seat-key ~/.ssh/authorized_keys` ; si la Session à distance est fermée (`ls /etc/ssh/ssh_host_ed25519_key.pub` absent, ou `nc -z localhost 22` refusé) : l'ouvrir, en administrateur, l'accès permis à `<humain>` — Réglages Système › Général › Partage › Session à distance (Remote Login) —, puis attendre un appel du superviseur (60 s) ; sur le siège : `curl -s --unix-socket /run/lcars/console/<login>/deck.sock http://lcars/api/probes \| jq '.probes[] \| select(.name == "<nom>") \| .description.ssh'` ; puis le rail du deck, groupe « Probes » | « inscrite auprès du deck <deck> (fleet <login>) » ; `1` ; `adresse` (celle du Mac sur la route du deck), `port` `22`, `cle_hote` la clé de `/etc/ssh/ssh_host_ed25519_key.pub` du Mac (type et base64), `systeme` `Darwin`, `compte` `<humain>` ; l'onglet de la probe dans le groupe « Probes » (18.17). La Session à distance déjà ouverte ou ouverte ici, et le réglage « Autoriser l'accès pour » : **à noter** |
| 18.7 | le § 11.2 entier : le login du compte, que l'agent partage ; puis `launchctl kickstart -k gui/$(id -u)/lcars-agent` | conformes au § 11.2 ; `state = running`, aucune fenêtre du trousseau (11.2.3) |
| 18.8 | `launchctl print gui/$(id -u)/lcars-agent \| grep -E '^\s*pid =' ; launchctl print gui/$(id -u)/lcars-probe \| grep -E '^\s*pid ='` ; rejouer sans code : `curl -fsSL http://<siège>:10010/fleet/lcars-fleet/raw/probe.sh \| bash ; echo $?` ; refaire les deux `print` | « brew : déjà là », « harnais : déjà à jour », « inscription : déjà faite … aucun code demandé », « configuration du superviseur : déjà là (non touchée) », « LaunchAgent lcars-agent : déjà chargé, l'agent n'est pas relancé », « CLI du vendor : déjà là », « login Claude : celui du compte, déjà là — l'agent s'en sert … » ; **aucune** ligne « posé : », **aucun mot de passe demandé** ; `0` ; les mêmes deux `pid` avant et après |
| 18.9 | la ligne de 18.3 rejouée telle quelle (son code est consommé) | « … code_used : … », puis « ÉCHEC — le deck refuse le code <code> … » ; `3` ; les sommes de 18.4 inchangées |
| 18.10 | un nouveau code (`lcars probe enroll`), puis `curl … \| bash -s -- <code2>` ; les deux `print` de 18.8 | « configuration du superviseur : posée depuis l'enregistrement … », « superviseur relancé … » ; le `pid` de l'agent inchangé, celui du superviseur nouveau |
| 18.11 | `curl … \| bash -s -- 0000` ; puis `curl … \| bash -s -- <code3> http://<siège>:9` | « … unknown_code : … », `3` ; puis « le deck http://<siège>:9 ne répond pas … », `4` ; les sommes de 18.4 (celles de 18.10 pour le jeton) inchangées après chacun |
| 18.12 | `shasum -a 256 ~/Library/LaunchAgents/lcars-agent.plist ~/Library/LaunchAgents/lcars-probe.plist` ; le 13.4.5 (`lcars probe update <nom>`) ; refaire le `shasum` | les mêmes sommes : rejouées par update, sous le PATH du superviseur, les poses retiennent le même brew et le même jq que `probe.sh` |
| 18.13 | un ordre du siège : `lcars probe restart <nom>` ; sur le Mac : `grep 'probe:' ~/.lcars/log/agent.log \| tail -n 2` | `ok: true`, « launchctl kickstart -k gui/<uid>/lcars-agent : fait (0) — le job est maintenant running » ; « session <même uuid> (--resume) » ; la session Claude de l'humain, intacte |
| 18.15 | le redémarrage : `sysctl -n kern.bootsessionuuid` (**à noter**) ; `sudo shutdown -r now` ; au démarrage, le mot de passe FileVault, puis **la session du compte** ouverte ; avant cette ouverture, au siège, la liste des probes (18.6) | avant la session, ni l'agent ni le superviseur ne tournent : la probe quitte la liste du deck au plus 150 s après son dernier appel (**à noter** : ce que l'architecte reçoit) ; la connexion automatique est-elle ignorée sous FileVault ? **à noter** (11.7.1) |
| 18.16 | après l'ouverture de la session : `sysctl -n kern.bootsessionuuid ; for j in lcars-agent lcars-probe; do launchctl print gui/$(id -u)/$j \| grep -E '^\s*state ='; done ; ps -axo args \| grep -E '\.lcars-probe/lcars-fleet/probe/(bin/probe_launch\.sh\|superviseur/superviseur\.py)' \| grep -v grep ; grep 'probe:' ~/.lcars/log/agent.log \| tail -n 3 ; sleep 60 ; tail -n 3 ~/.lcars-probe/log/superviseur.log` | un UUID différent de celui de 18.15 ; `state = running` deux fois ; deux process, `<brew>/bin/bash /Users/<humain>/.lcars-probe/lcars-fleet/probe/bin/probe_launch.sh <nom>` et `/usr/bin/python3 -I -B /Users/<humain>/.lcars-probe/lcars-fleet/probe/superviseur/superviseur.py run <nom> --port 10090` — le clone de `probe.sh`, rien d'autre ; « session <même uuid> (--resume) » (une attente du réseau éventuelle, **à noter**, comme au 11.7.2) ; un nouveau « superviseur démarré : … », puis « inscrite auprès du deck <deck> (fleet <login>) » ; au siège, la probe revenue dans la liste (18.6), `agent.unite.etat` `running` |
| 18.17 | s'attacher (`<brew>/bin/tmux -S ~/.lcars/run/tmux.sock attach`), puis détacher (`Ctrl-b d`) ; depuis le deck, l'onglet de la probe (groupe « Probes »), qui attache la même session par ssh sous `<humain>` (l'entrée `lcars-seat-key` de `~/.ssh/authorized_keys`, la commande forcée `exec <brew>/bin/tmux -u -S /Users/<humain>/.lcars/run/tmux.sock attach-session -t '=lcars-agent'`) ; y taper, puis `Ctrl-b d` ; puis un architecte écrit à la session | la même conversation, sur le Mac et dans l'onglet, l'interface du vendor dessinée sans `_` ; ce qu'on tape dans l'onglet arrive au pane ; détaché, l'agent tourne encore (`launchctl print gui/<uid>/lcars-agent` : `state = running`) ; une erreur de l'onglet (« Permission denied », « Connection refused », « tmux: not found ») **à noter**, avec `log show --last 5m --predicate 'process == "sshd-session" OR process == "sshd"'` ; le message de reprise dit « reprise après un reboot de la machine » (11.7.3) ; la messagerie dans les deux sens, sans « HTTP 409 » |
| 18.18 | le reste du § 12 (les outils de l'agent : 12.2, 12.5 et 12.6), avec `~/.lcars-probe/` pour `/var/lib/lcars-probe/` et `~/.lcars-probe/log/superviseur.log` pour `journalctl -u lcars-probe`, puis les § 13.3 à 13.5 | conformes ; les écarts **à noter** |

## 19. (retiré) Le repli sur le master, et l'outil du rôle

Le rôle master et le repli de `lire_depot` sur un master sont retirés (#571) : rien à vérifier ici.

## 20. Le courrier

Un banc posé du harnais à jour, son Syncthing en maillage avec une autre machine du partage
(`<ailleurs>`, un autre banc ou une machine de l'humain : § 21) ; `<boîte>` est son chemin fixé sur le
banc, `~/boite_a_agents` du compte de l'agent, `<nom>` le nom du banc. À jouer sur un banc Linux, sur
macbenth et sur winbench2 : le chemin vers le réveil est le même, le compte change (`probe/README.md`,
« Le courrier »).

| # | Commande | Attendu |
|---|---|---|
| 20.1 | `curl -s http://<probe>:10090/info \| jq .courrier`, sans rien déclarer | `{"surveille": true, "boite": "<boîte>", "dossier": "<boîte>/courrier/<nom>", …}` ; `boite_absente` tant que Syncthing n'a pas posé la boîte |
| 20.2 | l'agent joue `python3 ~/.lcars/superviseur.py courrier declare <boîte>`, puis `… courrier etat` | le premier refusé en usage (sortie 2) : le geste n'existe plus ; le second rend la boîte, le dossier, `lisible: true` et ce qui y est |
| 20.3 | sur `<ailleurs>`, l'agent au repos sur le banc : un courrier écrit selon la convention dans `courrier/<nom>/` de la boîte (un nom en point, puis renommé) | dans la minute qui suit son arrivée sur le banc, la session de l'agent reçoit « RÉVEIL LCARS (hh:mm:ss) : info : courrier — 1 arrivé dans <boîte>/courrier/<nom> : <le fichier>. … », une seule fois ; le journal de l'agent a la ligne « courrier : réveil courrier-… écrit » |
| 20.4 | pendant la synchronisation d'un gros fichier dans `courrier/<nom>/` | aucun réveil pour le `.syncthing.*.tmp` ; un seul quand le fichier a pris son nom |
| 20.5 | le banc redémarré (`sudo reboot` ; sur un Mac et sous Windows, la session rouverte), puis 20.3 rejoué avec un autre courrier, posé pendant le redémarrage | d'abord le message de reprise, puis un réveil pour le seul courrier nouveau : aucun pour celui de 20.3 |
| 20.6 | le siège hors du LAN (ou la route vers le deck coupée) : 20.3 rejoué | le même réveil ; `/info` le dit (`courrier.dernier_reveil`) |

## 21. Syncthing embarqué

À jouer sur une machine vierge de chaque système — un laptop Ubuntu amd64, un Raspberry Pi arm64,
macbenth, winbench2 —, avant d'y réinstaller un banc (décision de l'humain, le 09/12). Le siège a
`LCARS_PROBE_SYNCTHING_DOSSIER` (l'ID du dossier déjà sur le laptop de l'humain) et
`LCARS_PROBE_SYNCTHING_APPAREILS` (`laptop=<ID de son appareil>`) dans `~/.lcars/fleet.env`, puis
`fleet restart`. `<nom>` est le nom de la probe, `<boîte>` `~/boite_a_agents` du compte de l'agent
(`probe/README.md`, « Syncthing »). Sous Linux, les commandes de l'agent se jouent par
`sudo -iu lcars-agent` ; sur un Mac et sous Windows, sous le compte de l'humain.

| # | Commande | Attendu |
|---|---|---|
| 21.1 | l'installation d'un seul geste (§ 0 ; sur un Mac, § 18 ; sous Windows, `probe_pose.sh <nom>` sous Git Bash, sans élévation) | une ligne « syncthing <version> (<plateforme>) posé : … — sha256 de <archive> vérifié », la version et la plateforme celles de `probe/syncthing.json` ; puis « Syncthing de la probe <nom> posé (unité lcars-syncthing … » (LaunchAgent, fenêtre) ; sortie 0. Sous Windows, aucune invite d'élévation |
| 21.2 | la pose rejouée | « … déjà en place … », rien de téléchargé ; Syncthing pas relancé (Linux : `systemctl show -p MainPID lcars-syncthing` inchangé) |
| 21.3 | la somme de la plateforme faussée dans une copie de `probe/syncthing.json`, posée en `LCARS_PROBE_SYNCTHING_FIGE` pour `probe_syncthing.py installer <plateforme> /tmp/st` | sortie 3, la ligne « somme sha256 fausse pour <archive> : lue …, attendue … » ; rien sous `/tmp/st/<version>` |
| 21.4 | Linux : `ps -o user= -p $(systemctl show -p MainPID --value lcars-syncthing)` et `pgrep -u lcars-agent -a syncthing` ; macOS : `launchctl print gui/$(id -u)/lcars-syncthing` ; Windows : la fenêtre `lcars-syncthing` réduite dans la barre des tâches | `lcars-agent`, et un `syncthing serve --home /home/lcars-agent/.lcars/syncthing --no-browser --no-restart --no-upgrade` ; `state = running` ; la fenêtre, et `syncthing.exe` dans le gestionnaire des tâches sous le compte de l'humain |
| 21.5 | tuer Syncthing (`pkill -u lcars-agent -x syncthing` ; sur un Mac, `pkill -x syncthing` ; sous Windows, `syncthing.exe` terminé dans le gestionnaire des tâches) | relancé en quelques secondes par l'unité, le LaunchAgent, ou le `tenir` de la fenêtre ; le journal le dit (« Syncthing est sorti en … ») |
| 21.6 | **le redémarrage** : `sudo reboot` (sur un Mac et sous Windows, redémarrer, puis l'humain ouvre sa session) | 21.4 rejoué : Syncthing tourne, sans geste de plus — au démarrage de la machine sous Linux, à l'ouverture de la session sur un Mac et sous Windows |
| 21.7 | `curl -s http://<probe>:10090/info \| jq .syncthing` | l'appareil, `probe-<nom>`, la version figée, la boîte, le dossier de la fleet (dans la minute qui suit le premier appel au deck), `decouverte_globale: true`, `relais: true`, `mise_a_jour_auto: false` ; aucune clé d'API |
| 21.8 | sous le compte de l'agent : `probe_syncthing.py etat <racine>` (Linux `/opt/lcars-probe/syncthing`, ailleurs `~/.lcars/binaires/syncthing`) | `configuration.options` : `globalAnnounceEnabled`, `relaysEnabled`, `localAnnounceEnabled`, `natEnabled` à `true`, `autoUpgradeIntervalH` à `0` ; `gui` sur `127.0.0.1` ; `dossiers` : un seul, l'ID de la fleet, le chemin `<boîte>` |
| 21.9 | une deuxième probe installée (21.1) ; attendre une minute, puis 21.7 sur chacune | chacune a l'autre dans `pairs` ; ni l'une ni l'autre n'a été retouchée à la main |
| 21.10 | une troisième ; 21.9 rejoué | chacune a les deux autres et `laptop` dans `pairs` |
| 21.11 | sur le laptop de l'humain, son Syncthing : accepter chaque appareil `probe-<nom>` qu'il propose, et le partage du dossier | rien n'y est fait par LCARS ; une fois accepté, un fichier posé dans le dossier du laptop paraît dans `<boîte>` de chaque probe, et un fichier posé dans `<boîte>` d'une probe paraît sur les autres et sur le laptop |
| 21.12 | une probe hors du LAN de l'humain (un partage de connexion), un fichier posé sur le laptop | il arrive quand même (découverte globale, relais) ; l'interface du laptop dit la connexion (directe ou relais) |
| 21.13 | journal de Syncthing, une journée plus tard (Linux : `journalctl -u lcars-syncthing`) | aucune ligne de mise à jour automatique ; « No automatic upgrades » au lancement |
| 21.14 | **la santé** (`probe/README.md`, « La santé ») : deux probes maillées et les appareils acceptés sur le laptop (21.11), `curl -s http://<probe>:10090/info \| jq .syncthing.sante` | `etat: "sain"`, `pairs` : `connectes` égal à `configures`, `depuis` et `mesure` en heure locale, `disque.libre` (octets), `disque.seuil` `"1 %"`, aucune `raison` ; `syncthing.appareil` toujours à sa place ; aucune clé d'API |
| 21.15 | la page Statut du deck, sous l'humain de la fleet | sous chaque probe, une ligne `syncthing` : « sain — <n>/<n> pair(s) connecte(s) — depuis … » ; une probe d'avant la santé : « santé NON RENDUE — … » |
| 21.16 | sous le compte de l'agent : `python3 ~/.lcars/superviseur.py courrier etat \| jq .syncthing` | la même santé qu'en 21.14 |
| 21.17 | sur une probe A, arrêter Syncthing (Linux : `sudo systemctl stop lcars-syncthing` ; macOS : `launchctl bootout gui/$(id -u)/lcars-syncthing` ; Windows : `probe_syncthing.py arreter` sous Git Bash) ; 21.14 sur A tout de suite, puis 4 min plus tard | `muet`, raison « arrêt demandé : Syncthing arrêté » ; 4 min plus tard, toujours `muet` (« aucune mesure depuis … » au-delà de 180 s). Sur une probe B : `sain`, un pair connecté de moins ; la ligne de A au deck dit MUET |
| 21.18 | une probe dont c'est le seul pair : son pair arrêté (21.17) ; 21.14 sur elle à 2 min, puis à 6 min | à 2 min : `sain`, `connectes` 0 ; à 6 min : `aucun_pair`, `depuis` l'heure de l'arrêt du pair, pas celle de la déclaration. Le pair relancé (la pose rejouée, ou `systemctl start`), `sain` dans la minute |
| 21.19 | **la clé d'API ne sort pas** : sous le compte de l'agent, le contrôle ci-dessous | « aucune fuite », la clé trouvée dans la seule configuration de Syncthing |
| 21.20 | **la reprise** (`probe/README.md`, « La reprise ») : sur une probe A, Syncthing suspendu (Linux : `sudo pkill -STOP -u lcars-agent -x syncthing` ; macOS : `pkill -STOP -x syncthing` ; Windows : `syncthing.exe` suspendu dans le Moniteur de ressources) ; 21.14 sur A à 2 min, puis à 8 min | à 2 min : `muet` (« … ne répond pas »), `reprise.relance` `null`. Vers 5 min, le journal du `tenir` (21.13 ; ailleurs, `~/.lcars/log/syncthing.log`) dit « reprise : relance automatique : muet depuis 5 min — … » ; à 8 min : `sain`, `reprise.relance` porte son moment et sa cause, `relances_heure` 1 ; `syncthing.appareil` inchangé ; aucun réveil de l'agent |
| 21.21 | **la mesure d'abord** : `python3 <checkout>/probe/superviseur/superviseur.py mesure pose essai` sous le compte de l'agent, puis 21.20 ; à 8 min, la mesure levée (`mesure leve`) ; 21.14 une minute plus tard | à 8 min : toujours `muet`, `reprise.differee` `true`, aucune relance ; la ligne `syncthing` de A au deck dit « relance differee : mesure en cours ». Une minute après la levée : la relance jouée, `sain` |
| 21.22 | **le réveil**, l'agent de A tournant : le marqueur de la boîte écarté (`mv <boîte>/.stfolder /tmp/stfolder.temoin`), puis `python3 ~/.lcars/probe_syncthing.py secours relancer` ; attendre 12 min ; puis le marqueur remis (`mv /tmp/stfolder.temoin <boîte>/.stfolder`) et `secours relancer` de nouveau | `erreur` (« folder marker missing »), une relance automatique 5 min plus tard, et 5 min après elle, **un** réveil dans la session de l'agent : « RÉVEIL LCARS (hh:mm:ss) : syncthing — ERREUR depuis … Tenté : une relance automatique à … Réveil : l'incident persiste 5 min après la relance automatique de … Le geste de secours : … » ; aucun autre pendant que l'erreur dure ; `reprise.reveil` `remis: true`. Le marqueur remis : `sain`, et un second et dernier réveil, « info : syncthing — rétabli : … » |
| 21.22 bis | **un fichier que Syncthing ne tire pas**, l'agent de A tournant : un fichier que A ne peut pas écrire, posé sur une autre probe (A sous Windows : `nul.py` ; ailleurs : un fichier neuf dans un dossier de la boîte donné à root sur A, `sudo chown root <dossier>`) ; 21.14 sur A après 1 h ; puis le fichier retiré là où il a été posé (ou le dossier rendu au compte de l'agent) | `erreur`, le fichier nommé dans `raison` ; `relances_heure` inchangé et le pid de Syncthing le même après 1 h ; **un** réveil : « syncthing — ERREUR DE TIRAGE depuis … Tenté : aucune relance … ». Le fichier réglé : `sain`, et 5 min plus tard un seul « info : syncthing — rétabli : plus aucune erreur de tirage … » |
| 21.23 | **le `tenir` figé** : Linux : `sudo pkill -STOP -u lcars-agent -f 'probe_syncthing.py tenir'` ; macOS : `pkill -STOP -f 'probe_syncthing.py tenir'` ; Windows : le `python.exe` de la fenêtre `lcars-syncthing` suspendu dans le Moniteur de ressources ; 21.14 et le journal 5 min plus tard | « gardien : le `tenir` (pid …) ne bat plus depuis 3 min — Syncthing arrêté, le `tenir` tué, l'unité le relance » (le LaunchAgent ; sous Windows, « le gardien le relance », dans la même fenêtre) ; Linux : `systemctl show -p NRestarts lcars-syncthing` a pris 1 ; `sain`, `reprise.relance.cause` « le `tenir` ne bat plus … », `syncthing.appareil` inchangé. Aucun privilège n'est donné à `lcars-probe` : `sudo -l -U lcars-probe` inchangé |
| 21.24 | **le geste de secours**, sous le compte de l'agent : l'empreinte de la boîte relevée (`find <boîte> -type f -not -path '*/.stfolder/*' -print0 \| sort -z \| xargs -0 sha256sum \| sha256sum`), puis `python3 ~/.lcars/probe_syncthing.py secours etat`, `secours relancer`, `secours reindexer`, l'empreinte relevée de nouveau | chacun sort en 0, `"repond": true`, la santé détaillée et les 30 dernières lignes du journal ; le journal du `tenir` a « secours : <geste>, demandé par l'agent — … » ; après `reindexer`, `sain` dans les minutes qui suivent ; la même empreinte, le même `syncthing.appareil` ; `syncthing.sante.reprise.secours` dit le dernier geste |
| 21.25 | **le `tenir` arrêté pour de bon**, l'agent tournant : 21.17, puis attendre 9 min ; Syncthing relancé (Linux : `sudo systemctl start lcars-syncthing`) | 8 min après la dernière mesure, **un** réveil : « syncthing — MUET depuis … : la santé n'est plus mesurée … » ; relancé, `sain`, puis « info : syncthing — rétabli » |
| 21.26 | la configuration après 21.20 à 21.25 : 21.8 | la découverte globale et les relais toujours actifs |

Le contrôle de 21.19 lit la clé dans le process Python, jamais en argv, et la cherche dans les argv des
process (`/proc` sous Linux, la sortie de `ps` sur un Mac), dans les fichiers du home de l'agent et de
l'échange, dans `/info` et dans le journal de Syncthing (journald sous Linux ; ailleurs,
`~/.lcars/log/syncthing.log`, sous le home). Sous Windows, les argv ne se lisent pas ainsi : la CI les
prouve.

```
python3 - <<'PY'
import os, re, subprocess, urllib.request
cfg = os.path.expanduser("~/.lcars/syncthing/config.xml")
k = re.search(r"<apikey>(.*?)</apikey>", open(cfg).read()).group(1).encode()
fuites = []
def lu(argv):
    try: return subprocess.run(argv, capture_output=True).stdout
    except FileNotFoundError: return b""
for pid in filter(str.isdigit, os.listdir("/proc") if os.path.isdir("/proc") else []):
    try:
        if k in open("/proc/%s/cmdline" % pid, "rb").read(): fuites.append("argv de %s" % pid)
    except OSError: pass
if k in lu(["ps", "-axo", "args"]): fuites.append("argv (ps)")
for racine in (os.path.expanduser("~"), "/var/lib/lcars-probe/syncthing"):
    for d, _, fs in os.walk(racine):
        for f in fs:
            p = os.path.join(d, f)
            try:
                if p != cfg and os.path.isfile(p) and k in open(p, "rb").read(): fuites.append(p)
            except OSError: pass
o = urllib.request.build_opener(urllib.request.ProxyHandler({}))
if k in o.open("http://127.0.0.1:10090/info", timeout=30).read(): fuites.append("/info")
if k in lu(["journalctl", "-u", "lcars-syncthing", "--no-pager"]): fuites.append("journal")
print(fuites or "aucune fuite")
PY
```

## Annexe A. Les poses à la main, pour le diagnostic

`probe.sh` joue ces gestes ; quand une étape de 0.2 échoue, on la rejoue ici seule, pour lire sa
sortie. Les identifiants sont ceux qu'ils portaient avant `probe.sh` (préfixés `A`).

### A0. Les prérequis (ce que `probe.sh` pose)

| # | Commande | Attendu |
|---|---|---|
| A0.1 | `command -v tmux jq git` | trois chemins. Leur présence sur un Ubuntu neuf est **à noter** ; absents : `sudo apt install -y tmux jq git` |
| A0.2 | `sudo git clone http://<siège>:10010/fleet/lcars-fleet.git /opt/lcars-probe/lcars-fleet` | le clone, sur `main` |
| A0.3 | `ls -l <checkout>/probe/bin/` | `probe_enroll.py`, `probe_launch.sh`, `probe_pose.sh` et `probe_reseau.sh`, exécutables (`-rwxr-xr-x`) |

### A1. La pose de l'agent

| # | Commande | Attendu |
|---|---|---|
| A1.1 | `sudo <checkout>/probe/bin/probe_pose.sh <nom>` | « compte lcars-agent : créé », les fichiers « posé : … », l'unité activée ; une ligne « login à faire, sous le compte lcars-agent … » ; sortie 0 |
| A1.2 | `sudo <checkout>/probe/bin/probe_pose.sh <nom>` (rejouée) | « compte lcars-agent : déjà là », **aucune** ligne « posé : » ; sortie 0 |
| A1.5 | `sudo -iu lcars-agent bash -c 'curl -fsSL https://claude.ai/install.sh \| bash'` puis `sudo -iu lcars-agent bash -c '~/.local/bin/claude --version'` | l'installeur officiel du vendor pose `~/.local/bin/claude` (à vérifier sur la page d'installation de Claude Code le jour du test) ; sa note « ~/.local/bin is not in your PATH » est sans effet : `probe_launch.sh` donne au lanceur le chemin du binaire (`LCARS_CLAUDE_BIN`, `~/.local/bin/claude` par défaut) ; une version s'affiche. Le `~` est entre apostrophes pour être développé sous `lcars-agent` : écrit nu (`sudo -iu lcars-agent ~/.local/bin/claude --version`), le shell appelant le développe en son propre home, et la commande échoue |

### A7. Le superviseur : sa pose, son jeton et sa configuration

| # | Commande | Attendu |
|---|---|---|
| A7.1.1 | `command -v python3 sudo avahi-daemon avahi-browse` | un chemin par commande présente. Sur un Ubuntu Server neuf, `avahi-browse` manque : il vient du paquet `avahi-utils`. Absents : `sudo apt install -y python3 sudo avahi-daemon avahi-utils` |
| A7.1.2 | `sudo <checkout>/probe/superviseur/probe_superviseur_pose.sh <nom>` | « compte lcars-probe : créé », les fichiers « posé : … » (sudoers, `superviseur.json`, déclaration avahi, unité), « jeton à poser : … » ; sortie 0 |
| A7.1.3 | `systemctl show -p MainPID,NRestarts lcars-probe lcars-agent` ; rejouer A7.1.2 ; refaire le `show` | « compte lcars-probe : déjà là », « configuration : déjà là (non touchée) », **aucune** ligne « posé : » ; les mêmes `MainPID` et `NRestarts` avant et après, pour les deux unités |
| A7.1.5 | `journalctl -u lcars-probe -n 5 --no-pager` | « superviseur démarré : GET /info sur le port 10090 … », puis « configuration incomplète — /etc/lcars-probe/superviseur.json : deck et fleet vide ; aucun appel au deck » une seule fois |
| A7.2.1 | sur le siège, sous `<login>` : `lcars probe enroll` | « code d'enregistrement : <code> », puis « valable jusqu'a <heure> (15 min), usage unique. » ; aucun jeton |
| A7.2.2 | sur la probe : `sudo <checkout>/probe/bin/probe_enroll.py <deck> <nom> <code> ; sudo stat -c '%a %U:%G' /etc/lcars-probe/enrollment.json` | « probe <nom> enregistree : jeton et fleet ranges dans /etc/lcars-probe/enrollment.json », sortie 0, ni le jeton ni la fleet à l'écran ; `600 root:root`. Un refus : « probe_enroll: refuse par le deck (HTTP …) — <cause> : … », sortie 3 — redemander un code (A7.2.1) |
| A7.2.3 | sur la probe : `sudo sh -c 'umask 027 && cd /etc/lcars-probe && jq -er .token enrollment.json > token.new && jq -e "{deck, fleet} \| select(.deck and .fleet)" enrollment.json > superviseur.json.new && chgrp lcars-probe token.new superviseur.json.new && mv -f token.new token && mv -f superviseur.json.new superviseur.json' ; echo $? ; sudo stat -c '%a %U:%G' /etc/lcars-probe/token /etc/lcars-probe/superviseur.json ; sudo cat /etc/lcars-probe/superviseur.json` | `0`, rien d'autre à l'écran ; `640 root:lcars-probe` deux fois ; `{"deck": "<deck>", "fleet": "<login>"}` (sur plusieurs lignes). Ni `install` ni `/dev/stdin` : l'`install` d'Ubuntu 26.04 (uutils coreutils 0.10.0) échoue en ENOENT quand sa source est `/dev/stdin` et que sa destination existe, et `superviseur.json` existe depuis 7.1.2. Les deux fichiers sont écrits à côté, puis renommés sur les anciens |
