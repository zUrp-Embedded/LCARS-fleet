# probe/ — l'agent d'une probe, et le geste qui le pose

**Date** : 2026-11-22
**Dernière révision** : 2026-12-25
**Statut** : actif — les pièces qui font vivre l'agent Claude d'une probe sur une machine Linux du LAN, sur un Mac (dans la session de son humain, avec son superviseur, N3) ou sur un PC Windows (l'agent dans la session de son humain, W1, et son superviseur, W2), et le client de son enregistrement par code ; le superviseur (E), les outils de l'agent (H1, et l'environnement de référence d'un projet, H3) et le terminal de la probe dans le deck (M) sont posés dessus, Syncthing embarqué (la version figée, vérifiée, tenue sous le compte de l'agent, maillée avec les autres probes de la fleet et les appareils de l'humain) et le courrier (la boîte, à son chemin fixé, et le veilleur qui réveille l'agent quand un courrier y arrive) aussi, `probe.sh` (K, à la racine du dépôt) installe le tout d'un seul geste sur Linux, et sur un Mac sous le compte actif
**Référencé par** : `probe/bin/probe_pose.sh` (l'unité la nomme en `Documentation=`), `probe/bin/probe_enroll.py`, `probe/bin/probe_seat_key.py`, `probe/protocole.md`, `probe.sh`, `runtime/test/probe/`

Une probe est une machine du LAN, dédiée et jetable — un laptop Ubuntu x86_64, un Raspberry Pi
arm64 — où tourne un seul agent Claude, piloté par les architectes du siège. Ce répertoire porte de
quoi tenir cet agent en vie quoi qu'il arrive, sauf si la machine meurt (D27). Sur un Mac, la probe
est la machine d'un humain, et l'agent vit dans sa session : voir « Sur macOS » ; sur un PC Windows de
même, sans élévation et sans tmux : voir « Sur Windows ».

## L'installation d'un seul geste : `probe.sh`

Sur une machine Linux neuve (Ubuntu, Raspberry Pi OS : apt), en ssh, avec un code demandé sur le
siège par `lcars probe enroll` (D14) :

```
curl -fsSL http://<siège>:10010/fleet/lcars-fleet/raw/probe.sh | sudo bash -s -- <code> <deck> [<nom>]
```

`<deck>` est l'adresse du deck du siège (`http://<siège>:<port>`, son `LCARS_LANDING_PORT`), `<nom>` le
nom de la probe (par défaut celui de l'enregistrement, sinon le nom d'hôte : à donner quand d'autres
machines portent le même). La forge est celle du geste, `http://<hôte du deck>:10010`, ou `--forge
<url>`. Le script, `probe.sh` à la racine du dépôt (il suit `main`), joue dans cet ordre :

1. les paquets qui manquent : `tmux`, `jq`, `git`, `python3`, `sudo`, `avahi-daemon`, `avahi-utils`,
   `openssh-server`, puis sshd activé et démarré ;
2. le clone `/opt/lcars-probe/lcars-fleet`, suivi sur `main`, et son chemin en `safe.directory` dans
   `/etc/gitconfig` — sans lui, git refuse le clone de root aux autres comptes (« dubious ownership ») ;
3. les deux poses du clone, `probe/bin/probe_pose.sh` et `probe/superviseur/probe_superviseur_pose.sh`,
   puis le Syncthing de la probe (`probe/bin/probe_syncthing_pose.sh`, « Syncthing ») : il démarre
   après la pose du superviseur, qui crée l'échange où il écrit son appareil, à ses droits ;
4. l'échange du code (`probe/bin/probe_enroll.py`) ;
5. la configuration du superviseur tirée de l'enregistrement (`/etc/lcars-probe/token`,
   `/etc/lcars-probe/superviseur.json`, `0640 root:lcars-probe`), écrite à côté puis renommée, sans rien
   afficher ni rien passer en argv ; le superviseur relancé quand elle change ;
6. la clé du siège (`probe/bin/probe_seat_key.py`) ;
7. le CLI du vendor sous le compte de l'agent, par son installeur officiel (`https://claude.ai/install.sh`) ;
8. une vérification du réseau : la connexion active de NetworkManager monte-t-elle au démarrage sans
   session (ni `connection.permissions` d'un utilisateur, ni `autoconnect` coupé, ni mot de passe du
   Wi-Fi gardé par la session) ? Sinon, la ligne dit le geste `nmcli` qui la corrige. Sans
   NetworkManager (Ubuntu Server : netplan et systemd-networkd), la configuration est celle du système.

Il finit par ce qui reste : le login de l'agent, à la main (D13), `sudo -iu lcars-agent
/home/lcars-agent/.local/bin/claude auth login`, puis `sudo systemctl restart lcars-agent`. Le login
est affiché, pas lancé : sous `curl | sudo bash`, l'entrée standard est le tube, pas le terminal.

**Rejoué, il ne casse rien** : `sudo probe.sh` sans argument sur une probe inscrite ne réinstalle aucun
paquet, ne demande aucun code, ne relance ni l'agent ni le superviseur, et fait suivre `main` au clone
(comme `update`). `sudo probe.sh <code>` réinscrit la probe au même deck, sous le même nom : le jeton est
remplacé, le superviseur relancé. La ligne déjà collée, rejouée, présente un code consommé : le deck le
refuse (`code_used`), le script sort en 3, et rien n'est touché. Sortie : 0 installée jusqu'au login ·
1 une étape en échec (sa ligne le dit) · 2 usage · 3 code refusé par le deck (sa cause) · 4 deck
injoignable. Les témoins : `runtime/test/probe/probe_sh.bats` ; la vérification réelle, les § 0 et 15
de `protocole.md`.

**Sur un Mac**, le même geste, sous le compte actif de la machine et **sans sudo** (en root, il
refuse) : `curl -fsSL http://<siège>:10010/fleet/lcars-fleet/raw/probe.sh | bash -s -- <code> <deck>
[<nom>]`. Il installe la même probe, transposée : voir « Sur macOS », « L'installation d'un seul
geste ».

## Ce qui est ici

| Fichier | Rôle |
|---|---|
| `bin/probe_pose.sh` | le geste de pose : compte, sudo, fichiers, unité. Joué en root, rejouable ; sur macOS, sudo, fichiers et LaunchAgent, joué sous le compte de l'humain |
| `bin/probe_launch.sh` | lancé par l'unité : garde du login, attente du réseau, choix de la conversation, message de reprise, PTY tmux et holder. **Fork de `runtime/bin/host_launch.sh`** |
| `bin/probe_reseau.sh` | le réseau de l'agent, joué par `probe_launch.sh` : l'attente bornée avant de démarrer claude, et le guetteur qui relance claude démarré sans réseau |
| `bin/probe_reprise.py` | avant une reprise, joué par `probe_launch.sh` : retire du transcript le prompt système et les définitions d'outils enregistrés qui ne sont plus ceux du lancement (« Le prompt et les outils d'une reprise ») |
| `bin/probe_tenir.sh` | Windows : joué dans la fenêtre console de l'agent, il relance `probe_launch.sh` comme le LaunchAgent de macOS, et tient le verrou « une fenêtre par machine » |
| `bin/probe_veille.py` | Windows : la veille d'inactivité retenue tant que l'agent vit (`SetThreadExecutionState`), l'équivalent de `caffeinate -i` |
| `bin/probe_jq.sh` | Windows : le jq que `claude_launch.sh` reçoit, le `jq.exe` natif sans ses CR de fin de ligne |
| `bin/probe_enroll.py` | l'échange du code d'enregistrement : présente le code au deck, range le jeton, la fleet et la clé du siège reçus. python3 et sa bibliothèque standard, rien d'autre |
| `bin/probe_syncthing.py` | le Syncthing de la probe : `installer` (le binaire de la version figée, vérifié par son sha256), `tenir` (la configuration produite, puis `syncthing serve`, sous le compte de l'agent), `etat`, `tenu`, `arreter` (« Syncthing ») |
| `bin/probe_syncthing_pose.sh` | la pose de Syncthing, jouée par `probe_pose.sh` : le binaire, puis l'unité `lcars-syncthing` (Linux), le LaunchAgent (macOS) ou la fenêtre du dossier Démarrage (Windows) ; `--unit` les imprime |
| `syncthing.json` | **la version figée** de Syncthing : la version, la source (la publication officielle) et, par plateforme, l'archive et son sha256 |
| `bin/probe_seat_key.py` | le geste du terminal (M, D21) : pose la clé du siège dans l'`authorized_keys` de l'agent, derrière la commande forcée de l'attache du tmux. Joué en root, rejouable ; K l'appelle |
| `agent/cap-profile.json` | le profil de l'agent, posé en `~/.cap-profile.json` |
| `agent/settings.json` | ses réglages, posés en `~/.lcars/settings.json` |
| `agent/system-prompt.md` | son prompt système léger, posé en `~/.lcars/system-prompt.md`. **Sans en-tête GO-7** : le fichier part tel quel dans le prompt du modèle (le hook `pre-commit` l'exempte). Ajouté à celui du vendor (`system_prompt_mode: append`) ; dérivé de `runtime/priv/catalogue-system/sp_builder/sp_drafts/agent-admiral-base.md` (« Tes limites, dites d'avance ») et de `runtime/priv/catalogue-system/sp_builder/sp_blocks/role/architect.md` (l'accusé de réception) |
| `agent/system-prompt-macos.md` | la variante macOS du prompt, posée au même endroit sur un Mac : la machine est celle de l'humain |
| `agent/system-prompt-windows.md` | la variante Windows du prompt, posée au même endroit sur un PC : la machine est celle de l'humain, et l'agent n'a pas d'élévation |
| `agent/mcp-fleet.json` | sa configuration MCP, posée en `~/.mcp-fleet.json` : un seul serveur, `probe`, le pont des outils de l'agent (`superviseur.py outils`, voir `superviseur/README.md`, « Les outils de l'agent ») |
| `contrat-lanceur.md` | chaque entrée que lit `runtime/bin/claude_launch.sh`, classée fournie ou absente exprès — la classification du mur de contrat |
| `protocole.md` | la vérification sur machine réelle, ce que la CI ne voit pas |

Sont pris **tels quels** dans le checkout, jamais copiés : `runtime/bin/claude_launch.sh` (le
lanceur du vendor, commun aux pods de la fleet) et `runtime/priv/spawner/wake_hook.sh` (le
véhicule du message de reprise ; sans `flock`, il prend un verrou de répertoire — Windows). Le checkout d'où la pose est jouée est celui que l'unité lance :
il reste en place, lisible par le compte de l'agent.

Les témoins sont sous `runtime/test/probe/` (et leur décor sous `runtime/test/support/probe_decor.bash`) :
la porte du runtime (`runtime/test/shell_gate.sh`) les découvre et les joue sans corpus de plus.

## Les noms que E et K reprennent

| Quoi | Valeur |
|---|---|
| compte Unix de l'agent | `lcars-agent`, home `/home/lcars-agent`, groupe `lcars-agent` |
| sudo | `/etc/sudoers.d/lcars-agent` : `lcars-agent ALL=(ALL) NOPASSWD: ALL` (D28) |
| unité systemd | `lcars-agent.service` (`/etc/systemd/system/`), `WantedBy=multi-user.target` |
| nom dans la messagerie | `probe-<nom>` — le `<nom>` passé à la pose, celui du jeton forge `probe-<nom>` (C) |
| cwd de l'agent | `~/work` ; son journal de travail : `~/work/journal.md` |
| socket tmux, session | `~/.lcars/run/tmux.sock`, session `lcars-agent` |
| état du lanceur | `~/.lcars/state/boot_id` |
| checkout de la probe (K) | `/opt/lcars-probe/lcars-fleet`, clone de root suivi sur `main` de la forge, lisible de tous ; son chemin en `safe.directory` dans `/etc/gitconfig` |
| enregistrement de la probe | `/etc/lcars-probe/enrollment.json` (défaut de `probe_enroll.py --out`), mode `0600`, propriétaire celui qui joue le client — voir « L'enregistrement par code » |
| clé du siège (M) | champ `seat_key` de l'enregistrement : la clé **publique** ssh de la fleet de rattachement, une ligne `ssh-ed25519 <base64> lcars-seat:<login>@<siège>` |
| entrée du terminal (M) | `~lcars-agent/.ssh/authorized_keys`, la ligne marquée `lcars-seat-key` : `restrict,no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-user-rc,pty,command="exec tmux -S /home/lcars-agent/.lcars/run/tmux.sock attach-session -t '=lcars-agent'"` ; `~/.ssh` en `0700`, le fichier en `0600`, au compte de l'agent |
| où le siège joint la probe (M) | le champ `ssh` de la description poussée au deck : `adresse` (sur la route du deck), `port` `22`, `cle_hote` (`/etc/ssh/ssh_host_ed25519_key.pub`) ; sur un Mac, `systeme` (`Darwin`) et `compte`, le compte de l'humain où l'agent tourne (« Sur macOS ») |
| côté siège (M) | la paire de l'humain `~/.lcars/probe-ssh/id_ed25519` (privée, `0600`, créée par lui), sa partie publique publiée en `/run/lcars/console/<login>/probe-ssh.pub` ; le ttyd du terminal sur `/run/lcars/console/<login>/probe-term.sock`, sa garde `/opt/lcars/console-probe.py` ; l'onglet `/probe-term/<login>/ws?arg=<nom>` |
| compte Unix du superviseur (E) | `lcars-probe`, compte système sans shell, home `/var/lib/lcars-probe`, groupe `lcars-probe` |
| sudo du superviseur | `/etc/sudoers.d/lcars-probe` : `/usr/bin/systemctl start\|stop\|restart lcars-agent.service` et `<checkout>/probe/superviseur/probe_update.sh <nom>`, rien d'autre |
| unité du superviseur | `lcars-probe.service` (`/etc/systemd/system/`), `WantedBy=multi-user.target`, `Nice=19`, `IOSchedulingClass=idle` |
| configuration du superviseur | `/etc/lcars-probe/superviseur.json` (`deck`, `fleet`) et `/etc/lcars-probe/token` (le jeton `probe-<nom>`), `0640 root:lcars-probe` |
| serveur du superviseur | `GET /info` sur le port TCP `10090` ; sur la probe qui porte le rôle master, son dépôt en plus, `GET` et `PUT /depot/…` (« Le dépôt du master ») |
| rôle master (#586) | `superviseur.py master pose [--lecture <nom>=<chemin>]… \| leve \| etat`, sous le compte de l'agent ; le rôle `/var/lib/lcars-probe/master/role`, le master de la fleet que le deck dit `master/fleet.json` (`2770 lcars-probe:lcars-agent`) ; le dépôt `/var/lib/lcars-probe/depot` (`2775`) ; ses bornes `/etc/lcars-probe/depot.json` ; dans `/info` : `master` |
| annonce mDNS | type `_lcars-probe._tcp`, déclaration `/etc/avahi/services/lcars-probe.service`, TXT `name=<nom>` et `path=/info` |
| état de mesure | `/var/lib/lcars-probe/mesure/en-cours` (répertoire `2770 lcars-probe:lcars-agent`) ; le geste : `superviseur.py mesure pose <raison>` \| `leve` \| `etat`, ou l'outil `mesure` |
| outils de l'agent (H1, H3) | le serveur MCP `probe` : `mcp__probe__lire_depot`, `mcp__probe__forge_joignable`, `mcp__probe__mesure`, `mcp__probe__environnement` ; le pont `superviseur.py outils` (lien `~/.lcars/superviseur.py`, posé par `probe_launch.sh`) |
| socket des outils | `/var/lib/lcars-probe/outils/outils.sock` (répertoire `2750 lcars-probe:lcars-agent`, socket `0660`) : une ligne JSON-RPC par connexion |
| miroirs des dépôts lus (H1) | `/var/lib/lcars-probe/miroirs/<propriétaire>/<dépôt>.git` (`0755 lcars-probe`) : dépôts nus, écrits par le superviseur, clonés par le pont |
| déclaration d'un environnement de référence (H3) | `.lcars/probe-environnement.json` dans le dépôt d'un projet, optionnelle, lue au sha demandé ; sa forme : `probe/superviseur/README.md`, § L'environnement de référence d'un projet |
| la boîte (#572) | `~/boite_a_agents` du compte de l'agent (`/home/lcars-agent/boite_a_agents`), fixée par le harnais : le dossier que Syncthing partage, sous l'ID de dossier de la fleet (« Syncthing ») |
| courrier (#563) | le veilleur surveille `<boîte>/courrier/<nom>/` d'office ; `superviseur.py courrier etat` ; son état sous `/var/lib/lcars-probe/courrier/` (`2770 lcars-probe:lcars-agent`) ; le dossier d'un destinataire `<boîte>/courrier/<adresse>/` ; dans `/info` : `courrier` (« Le courrier ») |
| Syncthing (#572) | le binaire `/opt/lcars-probe/syncthing/<version>/syncthing` (root, `0755`) ; l'unité `lcars-syncthing.service` (`/etc/systemd/system/`), sous `lcars-agent`, `WantedBy=multi-user.target` ; sa configuration et ses clés `~/.lcars/syncthing/` (`0700`) ; l'échange avec le superviseur `/var/lib/lcars-probe/syncthing/` (`2770 lcars-probe:lcars-agent` : `appareil.json`, `pairs.json`, `sante.json`) ; l'appareil `probe-<nom>` ; dans `/info` : `syncthing` ; la reprise, le gardien du `tenir` et le geste de secours de l'agent (`probe_syncthing.py secours`) : « Syncthing », « La reprise » |
| environnements de référence (H3) | `/var/lib/lcars-probe/environnements/<propriétaire>/<dépôt>/<nom>/` (`2770 lcars-probe:lcars-agent`) : `reference` est l'environnement par défaut, un autre nom un environnement d'A/B ; `source/`, `racine/`, `construction.log`, `etat.json` (la référence enregistrée) ; leur empreinte dans `/info` (`environnements`) |

S'attacher à l'agent : depuis le deck du siège, l'onglet de la probe sous « Probes » (voir « Le terminal
de la probe ») ; sur la machine, `sudo -iu lcars-agent tmux -S /home/lcars-agent/.lcars/run/tmux.sock attach`.

## L'enregistrement par code

Une probe neuve n'a pas de jeton forge. L'humain obtient sur le siège un code de 4 chiffres,
usage unique, valable 15 minutes (`lcars probe enroll`) ; la probe le présente au deck, et reçoit
son jeton `probe-<nom>` et le login de la fleet qu'elle rejoint — celle de l'humain qui a demandé
le code. Un jeton du même nom qui existait est remplacé (C).

```
probe_enroll.py [--out <fichier>] <deck> <nom> <code>     # <deck> : http://<siège>:<port>
```

Le fil : `POST <deck>/probe` **sans** `Authorization`, le corps `{"name": <nom>, "code": <code>}`.
Le fichier rangé est un objet JSON — l'objet rendu par le deck, sans `ok`, plus l'adresse du deck :

```json
{"deck": "http://siege:8080", "fleet": "<login de l'humain>", "name": "<nom>",
 "seat_key": "ssh-ed25519 AAAA… lcars-seat:<login>@<siège>", "token": "<jeton>"}
```

Les champs que le client ne connaît pas sont **recopiés tels quels** : la réponse porte la clé
publique du siège (`seat_key`, M, D21) sans que le client la connaisse, et `probe_seat_key.py` la lit
ici. Un deck qui n'a pas de clé publiée pour cette fleet rend l'enregistrement sans elle. Le
fichier est écrit d'un coup, mode `0600`, et remplace le précédent ; un refus n'y touche pas. Ni le
jeton ni la fleet ne paraissent sur la sortie standard ou d'erreur. Sortie : 0 rangé · 2 usage ·
3 refus du deck (sa cause nommée : `unknown_code`, `code_used`, `code_expired`, `code_ambiguous`,
`code_void`, `mint_failed`…) · 4 deck injoignable ou réponse illisible · 5 fichier non écrit.

Le client range, il ne branche rien. C'est `probe.sh` (K) qui le joue, en root, avec
`--out /etc/lcars-probe/enrollment.json`, puis remplit depuis ce fichier la configuration que le
superviseur (E) lit, `/etc/lcars-probe/superviseur.json` (`deck`, `fleet`) et `/etc/lcars-probe/token`
— le superviseur ne lit pas l'enregistrement lui-même.

## Le terminal de la probe

Dans le deck du siège, le groupe « Probes » du rail liste les probes de la fleet de l'humain, un
onglet par probe vivante ; une probe muette depuis 150 s quitte la liste, et son onglet avec. L'onglet
ouvre un terminal attaché au tmux de l'agent : on y voit ce qu'il fait, on y tape, et `Ctrl-b d`
détache sans l'arrêter (D21, voie 3).

Le chemin, et ce qui le garde :

- **côté siège**, le ttyd du terminal tourne sous l'humain, sur sa socket, derrière le relais du deck,
  sans port. Sa commande est une garde, `console-probe.py`, qui revalide le nom contre la liste des
  probes de la fleet de CET humain, lit l'adresse et la clé d'hôte que la probe déclare (`ssh` de sa
  description), puis remplace son processus par `ssh -l lcars-agent` avec la clé de l'humain, sans
  commande distante. La clé est **par humain**, dans son home : un humain n'atteint que les probes
  enregistrées dans sa fleet, comme il n'atteint que sa console. Le compte est `lcars-agent`, un nom
  du siège, sauf pour une probe macOS (`ssh.systeme` = `Darwin`), dont l'agent vit sous le compte de
  l'humain du Mac : la garde y prend le compte que la description déclare (`ssh.compte`) s'il a la
  forme d'un nom de compte, et n'ouvre rien sinon (« Sur macOS ») ;
- **côté probe**, la seule porte entrante est sshd, et la clé n'y ouvre que la commande forcée de son
  entrée : l'attache du tmux de l'agent. Une commande demandée (`ssh … id`) n'est pas jouée ; les
  redirections, l'agent et X11 sont refusés. La probe n'accepte toujours aucun ordre entrant (D10).

```
sudo <checkout>/probe/bin/probe_seat_key.py [--enrollment <fichier>]   # défaut : /etc/lcars-probe/enrollment.json
<checkout>/probe/bin/probe_seat_key.py --macos <home du compte> <tmux de brew> --enrollment <fichier>   # un Mac, sans sudo
```

La pose ajoute la ligne marquée `lcars-seat-key`, ou la remplace à sa place si la clé a changé, et ne
touche à aucune autre ligne ; rejouée, elle laisse le fichier tel quel. Sortie : 0 posée ou déjà là ·
2 usage · 3 enregistrement sans clé du siège valide · 4 compte de l'agent absent · 5 fichier non
écrit. `openssh-server` est un prérequis de la probe (K) : sans lui, la description ne porte pas de
clé d'hôte, et le siège refuse de se connecter.

## Le geste de pose

```
sudo <checkout>/probe/bin/probe_pose.sh <nom>        # <nom> : [a-z0-9-]{1,32}
<checkout>/probe/bin/probe_pose.sh --unit <nom>      # imprime l'unité, ne pose rien
```

Il crée le compte s'il manque, pose le sudoers (validé par `visudo -c` avant d'être posé), les
répertoires `~/.lcars`, `~/.lcars/state` et `~/work`, les quatre fichiers de `agent/`, puis l'unité,
qu'il active et démarre ; enfin le Syncthing de la probe, par `bin/probe_syncthing_pose.sh`
(« Syncthing »). **Rejoué, il ne casse rien ni ne duplique rien** : un fichier identique
n'est pas réécrit, le compte existant est gardé, sudoers et unité sont des fichiers entiers, et un
agent qui tourne n'est pas relancé. Un fichier de `agent/` changé dans le checkout est reposé ; il
prend effet au prochain lancement de l'agent.

Il **ne contient** ni paquets, ni installeur du vendor, ni échange de code, ni login : `tmux`, `jq`
et `~/.local/bin/claude` sont des prérequis (K les pose), et le login se fait à la main
(`claude auth login` sous le compte de l'agent, D13). Aucun `.credentials.json` n'est copié ni lié
d'une autre machine : le refresh token tourne, et invaliderait l'autre machine (#129).

## La vie de l'agent

- **Lancement.** L'unité joue `probe_launch.sh <nom>` sous `lcars-agent`. Le lanceur ouvre une
  session tmux dont la commande est `claude_launch.sh probe probe-<nom> $HOME` : le pod_dir est le
  HOME du compte, donc `~/.claude.json`, `~/.claude/projects`, `~/.cap-profile.json` et `~/.lcars/`
  sont les chemins que `claude_launch.sh` et le vendor lisent.
- **La garde du login.** Sans `~/.claude/.credentials.json` portant un
  `claudeAiOauth.accessToken` non vide (la sémantique de `runtime/lib/fleet/credentials/gate.ex`),
  `claude` n'est pas lancé : une ligne du journal dit le geste, et le lanceur sort en **78**, que
  l'unité déclare `SuccessExitStatus` et `RestartPreventExitStatus`. Une probe posée avant son login
  reste donc `inactive`, jamais `failed`, et ne consomme pas le budget de morts. Après le login :
  `sudo systemctl restart lcars-agent`.
- **Le réseau au boot.** `network-online.target` peut précéder le Wi-Fi (NetworkManager, linbench
  le 2026-11-22), et claude démarré sans réseau ouvre un Remote Control qui ne se reconnecte pas :
  l'agent vit, mais la messagerie ne le joint plus. Après la garde du login, le lanceur attend que
  `api.anthropic.com:443` réponde (une connexion TCP, la cible est sur le chemin Internet de la
  messagerie, pas sur le LAN), au plus 120 s, et le journal dit l'attente et son issue. La borne
  passée, claude démarre quand même (une probe hors LAN vit, D22), et un guetteur le relance une
  fois, dès que la cible répond ; le message de reprise de la vie suivante garde la vraie cause
  (« reprise après un reboot de la machine, puis une relance quand le réseau a répondu »). Machine
  allumée, la cible répond au premier essai : rien n'est attendu ni journalisé. Cible, borne et pas :
  `LCARS_PROBE_RESEAU_*` (`bin/probe_reseau.sh`).
- **La conversation.** La plus récente du cwd qui porte un vrai échange (un enregistrement `user`
  ou `assistant`) est reprise par `--resume` ; aucune, un UUID neuf et `--session-id`. Il n'y a pas
  de « session neuve sur demande » (D7) : `/clear` dans la session en ouvre une, et la règle la
  reprendra dès qu'elle aura un échange.
- **Le prompt et les outils d'une reprise** sont ceux de ce lancement, sur les trois systèmes. Claude
  Code enregistre dans le transcript le prompt système et les définitions d'outils, et renvoie ces
  copies à chaque reprise : sans geste, un `update` n'atteindrait jamais un agent déjà en conversation.
  Avant de lancer claude, `probe_reprise.py` compare l'enregistrement au `~/.lcars/system-prompt.md` du
  lancement et aux outils que le superviseur sert, et retire ce qui est périmé — les règles des pods de
  la fleet (`Fleet.Spawner.Pod.PromptPins`, `ToolPins`). La conversation est gardée, ligne pour ligne ;
  rien de périmé, rien n'est écrit. Un transcript que le geste ne comprend pas reste intact, la reprise
  se fait comme avant, et le journal de l'agent nomme la cause : c'est ainsi que se voit un format
  changé par une nouvelle version de Claude Code. Le superviseur muet 15 s, les outils enregistrés sont
  retirés dans le doute. **Un changement d'outils arrive une relance après celui du prompt** : `update`
  relance l'agent avant le superviseur, qui sert encore les anciennes définitions à ce moment-là.
- **Le message de reprise**, à chaque reprise, même après un simple `kill` : le lanceur écrit
  `~/turn.flag` avec un jeton neuf, et `wake_hook.sh` (hooks `SessionStart` puis `FileChanged` de
  `~/.lcars/settings.json`, ceux des pods de la fleet) le remet à l'agent sans geste humain :
  « RÉVEIL LCARS (hh:mm:ss) : reprise après un reboot de la machine | une relance de l'agent… ». Le
  reboot se distingue de la relance par l'identifiant de boot du noyau
  (`/proc/sys/kernel/random/boot_id`), comparé au dernier noté. Un premier lancement ne reçoit
  rien. C'est voulu bavard : une conversation reprise reste au repos tant que rien ne lui parle
  (macbenth a perdu 6 h ainsi).
- **Le holder.** Une attente bloquante (`tmux wait-for` sur un canal que personne ne signale), qui
  rend la main quand le serveur tmux meurt avec `claude` : le lanceur sort alors en **3**, et
  l'unité relance (`Restart=always`, `RestartSec=5`). SIGTERM (`systemctl stop`) tue le serveur tmux
  par le trap, et le lanceur sort en 0.
- **Le HALT.** Au-delà de 5 démarrages en 60 s, l'unité passe en `failed` et y reste jusqu'à un
  geste humain (`systemctl reset-failed lcars-agent` puis `start`).
- **La priorité est normale, voulue.** Ni `Nice=`, ni classe idle/batch : ce que l'agent lance en
  hérite, et les bancs ont mesuré un facteur 4,7 de lenteur en classe d'arrière-plan. C'est le
  superviseur qui doit être léger, pas l'agent.
- **Le veilleur du courrier.** Le lanceur règle les jetons en attente (le courrier, Syncthing) avant
  d'écrire le message de reprise, puis lance `superviseur.py courrier veille` sous le compte de
  l'agent, qui le réveille par `~/turn.flag` quand un courrier arrive dans la boîte (« Le courrier »),
  ou quand Syncthing a besoin de lui (« La reprise »). Il pose le lien `~/.lcars/probe_syncthing.py`,
  par lequel l'agent joue le geste de secours de Syncthing (« Le geste de secours »).
- **Les tâches détachées meurent** à chaque fin de vie de l'unité, reboot ou non : systemd tue tout
  ce qui reste dans son groupe de contrôle. Le message de reprise le dit à l'agent.

## Sur macOS

La pose et le lanceur sont les mêmes scripts : ils lisent `uname -s`, et ce qui diffère sous Darwin
est dit ici. Le choix du capitaine (23/11) : l'agent tourne **sous le compte de l'humain, dans sa
session graphique**, par un LaunchAgent — un seul login, les autorisations TCC déjà là, pas de seconde
session sur 8 Go. Il en découle qu'**un redémarrage attend que l'humain ouvre sa session** (FileVault),
et que sa déconnexion arrête l'agent. Le sudo sans mot de passe (D28) s'applique donc au compte de
l'humain : c'est voulu. Depuis le 29/11, l'agent y tourne aussi **sous le HOME du compte, avec son
login Claude** : la machine est un banc (« L'agent partage la configuration et le login Claude du
compte », ci-dessous).

### L'installation d'un seul geste : `probe.sh`

Le geste de Linux, joué **sous le compte actif de la machine** (le choix du capitaine, 25/11 : « c'est
des machines de test »), en ssh ou dans le Terminal, **sans sudo** — en root, il refuse : les
LaunchAgents de l'agent et du superviseur vivent dans le domaine `gui/<uid>` de ce compte, et leurs
poses refusent root :

```
curl -fsSL http://<siège>:10010/fleet/lcars-fleet/raw/probe.sh | bash -s -- <code> <deck> [<nom>]
```

Le même script lit `uname -s`, et transpose les étapes de Linux :

| Linux | macOS |
|---|---|
| 1. les paquets d'apt, sshd démarré | les prérequis par **brew**, qu'il n'installe pas : sans brew, il s'arrête en 1 sur la commande officielle (`/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"`, https://brew.sh — son installeur demande le mot de passe et une interaction). Puis, d'un seul `brew install`, ce qui manque de `bash`, `tmux`, `flock`, et `jq` quand macOS n'en porte pas (`/usr/bin/jq` n'est pas sur tous les macOS). brew est celui que nomme `LCARS_PROBE_BREW`, sinon celui du PATH, sinon `/opt/homebrew` ou `/usr/local` ; son préfixe vient de `brew --prefix`. `git` et `python3` sont ceux des outils de ligne de commande de Xcode, que brew demande déjà ; `dns-sd`, intégré, tient lieu d'avahi ; sshd n'est pas touché |
| 2. le clone `/opt/lcars-probe/lcars-fleet`, `safe.directory` | le clone `~/.lcars-probe/lcars-fleet`, hors des dossiers que TCC protège, suivi sur `main` de même (rejoué : `fetch`, `reset`, comme l'ordre `update`) ; au compte qui le lance, il n'a pas de `safe.directory` à déclarer. **La suite est jouée par le bash de brew, depuis ce clone** : `curl \| bash` lance le bash de macOS (3.2), que la CI ne tient pas ; ce qui précède s'en tient à ce qu'il connaît (un témoin le vérifie) |
| 3. les deux poses du clone | les mêmes, en branche Darwin, **entières** : rien n'en est retiré ni contourné. Le préfixe de brew et le jq retenus leur sont passés (`LCARS_PROBE_BREW`, `LCARS_JQ_BIN`) ; la première pose de l'agent demande le mot de passe une fois, pour son sudoers |
| 4-5. l'échange du code, la configuration du superviseur | le même échange (`probe_enroll.py --out ~/.lcars-probe/etc/enrollment.json`) et la même règle : `~/.lcars-probe/etc/token` et `superviseur.json`, `0600` au compte (le répertoire `0700`), écrits à côté puis renommés, rien affiché ni passé en argv ; le superviseur relancé (`launchctl kickstart -k gui/<uid>/lcars-probe`) quand ils changent |
| 6. la clé du siège | sans sudo, dans `~/.ssh/authorized_keys` **du compte de l'humain**, où l'agent tourne (`probe_seat_key.py --macos`), derrière la seule attache du tmux de l'agent (ci-dessous) ; tant que la Session à distance (Remote Login) de macOS n'a jamais été ouverte (aucune clé d'hôte dans `/etc/ssh`), il le dit dans ce qui reste à faire |
| 7. le CLI du vendor | celui du compte, `~/.local/bin/claude`, que le LaunchAgent nomme ; par l'installeur officiel s'il manque |
| 8. le réseau sans session (nmcli) | **absent** (ci-dessous) ; dit. À sa place, **l'accès « Réseau local » du bash de brew**, vérifié dans le contexte de l'update (« L'accès Réseau local », ci-dessous) |

Il finit par le login Claude **du compte**, que l'agent partage, s'il manque : `~/.local/bin/claude
auth login`, puis `launchctl kickstart -k gui/<uid>/lcars-agent` — le login déjà là (`claude auth
status` rend `loggedIn: true`), il le dit, et ne demande rien : il n'y a pas de second login.
**Rejoué, il ne casse rien**, comme sous Linux : aucune formule présente n'est réinstallée, aucun code demandé sans code, les LaunchAgents inchangés ne sont ni
rechargés ni relancés (seul le job d'une seule fois de la vérification « Réseau local » est chargé
puis retiré) ; un nouveau code remplace le jeton et relance le superviseur, jamais l'agent ;
la ligne déjà collée sort en 3 sans rien toucher. Mêmes sorties : 0 · 1 · 2 · 3 · 4. Les témoins :
`runtime/test/probe/probe_sh_macos.bats` ; la vérification réelle, le § 18 de `protocole.md`.

**Le terminal du deck sur un Mac** (M) — sous le compte de l'humain, où l'agent tourne déjà, avec le
sudo sans mot de passe que la pose lui a donné : la clé du siège n'y ajoute aucun droit, seulement un
transport.

- **côté probe**, `probe.sh` pose la clé du siège dans `~/.ssh/authorized_keys` du compte, une ligne
  marquée `lcars-seat-key` aux options de l'entrée Linux (ni shell, ni redirection, ni agent, ni X11),
  dont la commande forcée est
  `exec <brew>/bin/tmux -u -S /Users/<humain>/.lcars/run/tmux.sock attach-session -t '=lcars-agent'` :
  la socket que le lanceur ouvre sous le HOME de l'agent, celui du compte ; le tmux de brew par son
  chemin complet (sshd ne lance la commande qu'avec le PATH du système), `-u` parce qu'une session ssh
  n'y reçoit pas de LANG en UTF-8, la cible entre apostrophes parce que sshd joue la commande par le
  shell du compte, zsh, qui développe un mot nu `=nom` en chemin de commande. Les autres lignes du
  fichier ne sont ni lues ni réécrites ; rejouée, la pose n'écrit rien. Une entrée posée avant la
  reprise (« Une probe posée avant le 29/11 ») attache l'ancienne socket,
  `~/.lcars-agent/.lcars/run/tmux.sock` : la pose de l'agent, qu'`update` rejoue, la repose depuis
  `~/.lcars-probe/etc/enrollment.json`. Le superviseur déclare la clé d'hôte du Mac
  (`/etc/ssh/ssh_host_ed25519_key.pub`), le marqueur `ssh.systeme` = `Darwin` et le compte,
  `ssh.compte` ;
- **côté siège**, la garde se connecte sous ce compte, s'il a la forme d'un nom de compte
  (`[A-Za-z0-9][A-Za-z0-9._-]*`), et seulement pour une probe macOS. Une probe qui déclarerait un
  autre compte n'y gagne rien : la clé du siège n'est acceptée que là où la pose l'a déposée ;
- **le geste de l'humain** : ouvrir la **Session à distance (Remote Login)** de macOS si elle est
  fermée — Réglages Système › Général › Partage › Session à distance, en administrateur, l'accès
  permis à ce compte. `probe.sh` ne l'ouvre pas. Jamais ouverte, le Mac n'a pas de clé d'hôte : le
  superviseur la déclare absente et l'onglet le dit. Une clé d'hôte lisible ne prouve pas que la
  Session à distance est ouverte (refermée, les clés restent) : l'onglet montre alors l'erreur de
  `ssh`, comme sous Linux sans sshd.

**Ce qui est absent sur un Mac, et pourquoi** — la vérification du réseau sans session : `nmcli`
n'existe pas sous macOS, et l'agent vit dans la session de l'humain, donc après son réseau. L'attente
du réseau par le lanceur (`probe/bin/probe_reseau.sh`) reste celle de N2.

### L'accès Réseau local

**Le bash de brew (`<brew>/bin/bash`) doit avoir l'accès « Réseau local » de macOS**, sans quoi
l'ordre `update` échoue à son fetch. L'humain l'accorde une fois, dans sa session :

```
Réglages Système → Confidentialité et sécurité → Réseau local → bash, autorisé
```

**Pourquoi.** macOS ne laisse joindre le réseau local (la forge du siège en est) qu'aux programmes que
l'humain y a autorisés, et il prête au `git` lancé par un script l'accès du bash qui le lance — pas
celui de git, ni celui du job. L'update est joué par le superviseur, sous launchd, par le bash de brew
(`probe/superviseur/README.md`, « Sur macOS ») : refusé, son `git fetch` échoue comme devant une forge
éteinte (« Failed to connect … Couldn't connect to server »). Mesuré sur macbenth (macOS 27.2.1, 28 et
29/11) : l'update a échoué deux fois au fetch pendant que le superviseur (Python) déclarait la forge
joignable ; sous le même LaunchAgent, `git ls-remote` échouait en 3 ms quand `/usr/bin/curl` et Python
rendaient 200 ; la liste « Réseau local » portait Python, pas bash. bash ajouté, `git ls-remote` et
l'update ont abouti. Le geste est celui que l'humain fait déjà pour Python ; on ne le contourne pas
(faire passer le transfert par Python ou par un relais compliquerait la mise à jour). Pourquoi curl passe sans que bash soit
autorisé n'est pas établi.

**La pose le vérifie.** Depuis le Terminal ou ssh, le fetch du harnais passe même sans cet accès : il
ne prouve rien pour l'update. `probe.sh` charge donc, dans `gui/<uid>` et sans sudo, un job d'une seule
fois (`lcars-reseau-local`, le PATH du superviseur, la session Aqua), où le bash de brew joue un
`git ls-remote` de la forge par le clone ; puis il le retire. Il dit l'une de quatre choses :

- le bash de la probe, lancé par launchd comme l'update, joint la forge ;
- il ne la joint pas, alors que la pose la joint : macOS lui refuse l'accès — la ligne nomme le geste
  ci-dessus et le bash par son chemin, et elle est redite dans ce qui reste à faire ;
- il ne la joint pas, et la pose non plus : les deux causes possibles (la forge ne répond plus, ou
  l'accès refusé), avec le geste ;
- la vérification n'a pas eu lieu (launchd ne l'a pas lancée, ou elle n'a pas rendu en 30 s) : non
  vérifié, avec le geste.

Rien de cela n'arrête l'installation : la probe est posée, c'est son update qui échouerait. L'accès
accordé, rejouer `probe.sh` sans code le vérifie. **L'update le dit aussi** : sur macOS, un fetch en
échec nomme sa cause dans le résultat de l'ordre (`probe/superviseur/README.md`, « Sur macOS »).

### Les noms

| Quoi | Valeur |
|---|---|
| compte | celui de l'humain, aucun compte créé |
| checkout de la probe | `~/.lcars-probe/lcars-fleet`, cloné par `probe.sh`, suivi sur `main`, au compte |
| HOME de l'agent | celui de l'humain, `~` : le HOME du LaunchAgent et le pod_dir de `claude_launch.sh` ; `~/work`, son cwd ; `~/.lcars/`, les fichiers du lanceur ; `~/.lcars/claude.json.avant-agent`, la copie du `~/.claude.json` d'avant l'agent |
| login Claude | celui du compte (le trousseau de la session), que l'agent partage : pas de second login |
| sudo | `/etc/sudoers.d/lcars-agent` : `<humain> ALL=(ALL) NOPASSWD: ALL`, `0440 root:wheel` |
| LaunchAgent | label `lcars-agent`, `~/Library/LaunchAgents/lcars-agent.plist`, domaine `gui/<uid>` |
| journal | `~/.lcars/log/agent.log` (sortie et erreur du job : il n'y a pas de journald) |
| HALT | `~/.lcars/state/halt` ; le compteur, `~/.lcars/state/demarrages` |
| socket tmux, session | `~/.lcars/run/tmux.sock`, session `lcars-agent` |
| clé du siège (M) | `~/.ssh/authorized_keys` de l'humain, la ligne marquée `lcars-seat-key` : l'attache de cette session par `<brew>/bin/tmux -u`, rien d'autre |
| Syncthing (#572) | sous le compte de l'humain : LaunchAgent `lcars-syncthing`, `~/Library/LaunchAgents/lcars-syncthing.plist`, domaine `gui/<uid>` ; le binaire `~/.lcars/binaires/syncthing/<version>/syncthing` ; sa configuration `~/.lcars/syncthing/` ; son journal `~/.lcars/log/syncthing.log` ; la boîte `~/boite_a_agents` |
| superviseur (N3) | sous le compte de l'humain : LaunchAgent `lcars-probe`, `~/Library/LaunchAgents/lcars-probe.plist`, domaine `gui/<uid>` ; posé par `probe/superviseur/probe_superviseur_pose.sh <nom>`, sans sudo (`probe/superviseur/README.md`, « Sur macOS ») |
| configuration du superviseur | `~/.lcars-probe/etc/superviseur.json` et `~/.lcars-probe/etc/token` (`0600`, répertoire `0700`) ; l'enregistrement par code y range `enrollment.json` (`probe_enroll.py --out`) |
| état du superviseur | `~/.lcars-probe/` : `mesure/`, `courrier/`, `outils/` (la socket des outils de l'agent), `miroirs/` (les dépôts lus), `environnements/`, `log/superviseur.log` |
| annonce mDNS | un `dns-sd -R` que le superviseur garde ouvert : `_lcars-probe._tcp`, TXT `name=<nom>` et `path=/info` |

### L'agent partage la configuration et le login Claude du compte

**La règle** : l'agent tourne sous le HOME du compte de l'humain, et se sert de sa configuration et de
son login Claude. **Sa raison** : le Mac d'une probe est une machine de banc, pas le poste de travail
du capitaine — préserver sa configuration Claude n'y a pas d'objet (décision du capitaine, le 29/11).

Avant, l'agent avait son HOME à part, `~/.lcars-agent`, pour que le lanceur n'écrase pas le
`~/.claude.json` de l'humain. Mesuré les 28 et 29/11, cela coûtait un second login à la main sur
chaque machine, et une alerte du trousseau à chaque lancement : Claude Code (2.1.332) lit ses
identifiants par `security find-generic-password -a $USER -s "Claude Code-credentials…"`, et sous un
HOME détourné macOS ne trouve pas le trousseau de la session et ouvre sa fenêtre ; le 29/11, après
un `update`, l'agent de macbenth est resté hors de Remote Control malgré l'alerte annulée.

Ce qui en découle :

- **`claude_launch.sh` réécrit `~/.claude.json` du compte à chaque lancement** (l'onboarding, la
  confiance du cwd, Remote Control au démarrage). La pose en garde d'abord une copie, une fois :
  `~/.lcars/claude.json.avant-agent` ; une copie déjà là n'est pas remplacée. Un `~/.claude.json`
  que le compte ne peut pas lire (à root, par exemple) arrête la pose avant toute écriture : elle
  nomme le fichier, son propriétaire et son mode, et le geste qui le répare (`sudo chown <compte>
  ~/.claude.json`), sans le jouer ; rejouée après, elle va au bout. Le reste de
  `~/.claude/` n'est touché que par le vendor ; le lanceur n'y charge pas les réglages de l'humain
  (`--setting-sources project,local`, celui de toute la fleet) ;
- **le login est celui du compte**, déjà là : la garde du lanceur le demande à claude (`claude auth
  status`), et ni la pose ni le lanceur ne lisent ni ne copient le trousseau ou `.credentials.json` —
  un refresh token copié tourne et invalide la machine d'où il vient (#129). La pose ne dit une
  commande de login (`~/.local/bin/claude auth login`) que s'il manque ;
- **une session Claude de l'humain peut tourner à côté** : le prompt de l'agent lui dit de ne pas la
  tuer, ni de changer le reste de la configuration Claude sans que l'architecte le demande.

### Une probe posée avant le 29/11

Elle avait l'ancien HOME à part, `~/.lcars-agent`, avec son propre login. **Un ordre `update` du siège
la reprend, sans geste de l'humain** : il rejoue la pose (`probe/superviseur/probe_update.sh`), et la
pose, trouvant `~/.lcars-agent` sans son `LISEZMOI.txt` :

1. décharge le LaunchAgent qui tourne encore sous l'ancien HOME (l'agent et sa session tmux avec lui) ;
2. déplace sous `~` ce que l'agent y retrouve : son état (`.lcars/state` : HALT, compteur, boot), son
   journal (`.lcars/log/agent.log`), son répertoire de travail (`work/`, entrée par entrée) et les
   conversations de son cwd (de `.claude/projects/<l'ancien cwd>` vers `~/.claude/projects/<~/work>`,
   que le lanceur reprend). **Rien n'écrase ce qui est déjà à sa place** : une entrée dont la place
   est prise reste dans `~/.lcars-agent`, et la pose la nomme ;
3. écrit `~/.lcars-agent/LISEZMOI.txt`, qui dit la reprise faite et ce qui y reste, puis charge le
   LaunchAgent neuf ; rejouée, la pose ne reprend plus rien ;
4. repose l'entrée `lcars-seat-key` qui attachait l'ancienne socket (« Le terminal du deck sur un
   Mac »).

**Ce qui reste dans `~/.lcars-agent`, et n'est plus lu** : l'ancien login de l'agent (`.claude/`, et
ce que le vendor en a rangé), son ancienne configuration Claude (`.claude.json`, `.claude/`), les
copies des fichiers du lanceur, et ce qui n'avait pas sa place. **Il peut être retiré** (`rm -rf
~/.lcars-agent`) une fois l'agent reparti sous le HOME du compte : rien ne le relit, et la pose ne le
recrée pas.

### Le geste de pose

```
<checkout>/probe/bin/probe_pose.sh <nom>              # SOUS LE COMPTE DE L'HUMAIN, sans sudo
<checkout>/probe/bin/probe_pose.sh --unit <nom>       # imprime le LaunchAgent, ne pose rien
<checkout>/probe/bin/probe_pose.sh --sudoers <nom>    # imprime la ligne sudoers, ne pose rien
```

Joué en root, il refuse : le LaunchAgent est celui de la session de l'humain. Il demande `sudo` pour le
seul sudoers : validé par `visudo -c`, posé seulement si `/etc/sudoers` inclut `sudoers.d` (sinon la
ligne serait ignorée). Puis, sous le home de l'humain, les fichiers de `agent/` (le prompt venant de
`system-prompt-macos.md`) et la copie de `~/.claude.json` ; la reprise d'une probe posée avant le 29/11
(ci-dessus) ; et le LaunchAgent, validé par `plutil -lint` et chargé
(`launchctl enable`, `bootstrap gui/<uid>`). **Rejoué, il ne casse rien ni ne duplique rien** ; un
LaunchAgent inchangé et chargé n'est pas rechargé, l'agent n'est pas relancé. **Un LaunchAgent changé
est rechargé** (`bootout` puis `bootstrap`), et l'agent relancé : launchd ne relit pas un plist chargé,
là où systemd prend une unité changée au prochain démarrage.

Prérequis, que `probe.sh` pose : `brew install tmux bash flock` (le préfixe de brew est
`LCARS_PROBE_BREW` à la pose, sinon celui du brew du PATH — rejouée par `update`, la pose a le PATH du
LaunchAgent du superviseur, en tête duquel elle a mis brew —, sinon `/opt/homebrew`), le CLI du vendor
en `~/.local/bin/claude` (l'installeur natif), et jq : `/usr/bin/jq` (celui d'Apple) s'il est là, sinon
`<brew>/bin/jq` (`brew install jq`), ou celui que nomme `LCARS_JQ_BIN` à la pose. Le lanceur ne cherche
de lui-même que `/usr/bin/jq` : **le LaunchAgent lui nomme le jq retenu** (`LCARS_JQ_BIN`), et la pose
avertit quand celui-là manque. `flock` sert au hook du réveil (`wake_hook.sh`) : sans lui, le message de reprise n'est
jamais remis (le hook prend alors le verrou de répertoire de Windows, que macOS ne mesure pas : brew
reste le prérequis). Le checkout doit être hors des dossiers que TCC protège (`~/Documents`, `~/Desktop`,
`~/Downloads`) : un job launchd ne peut pas y lire le lanceur.

### Ce qui diffère dans la vie de l'agent

- **Le bash.** Le LaunchAgent lance le lanceur par le bash de brew, nommé par son chemin, et met
  `<brew>/bin` en tête du PATH du job : le `bash` que tmux lance pour `claude_launch.sh` est le même.
  `probe.sh` joue de même ses étapes après le clone par le bash de brew.
  Le bash d'Apple (3.2) n'est pas tenu : la CI joue bash 5, et `claude_launch.sh`, commun à la fleet,
  n'est vérifié nulle part sous 3.2 — une compatibilité promise sans témoin pourrirait.
  `/opt/homebrew/bin` n'étant pas dans le PATH d'un job launchd, tmux et claude sont aussi nommés par
  leur chemin (`LCARS_TMUX_BIN`, `LCARS_CLAUDE_BIN`, le `~/.local/bin/claude` du compte).
- **La garde du login** ne suppose aucun fichier : le login du compte est dans le trousseau de la
  session. Elle demande à claude, sous le HOME du compte, `claude auth status`, et lance claude
  seulement si l'objet JSON rendu porte `loggedIn: true`. Sinon, une ligne du journal dit le geste
  (`~/.local/bin/claude auth login` dans la session, puis `launchctl kickstart -k
  gui/<uid>/lcars-agent`), et le lanceur sort en **0**.
- **Les sorties sans relance valent 0, pas 78.** launchd n'a pas de `RestartPreventExitStatus` : le
  LaunchAgent déclare `KeepAlive` `SuccessfulExit=false`, relancé sur une sortie non nulle et sur elle
  seule. Le login absent, le HALT et l'arrêt demandé (SIGTERM) sortent en 0 ; la session morte sort en
  3 et est relancée (`ThrottleInterval` 5, le `RestartSec` de l'unité). **Écart** : `launchctl print`
  montre `last exit code = 0` pour un login absent, là où systemd garde 78 ; la cause est dans le
  journal.
- **Le HALT est tenu par le lanceur**, launchd n'ayant pas de `StartLimitBurst` : il note chaque
  démarrage, et au-delà de 5 dans les 60 dernières secondes, il pose `~/.lcars/state/halt` (le boot,
  puis la cause), ne lance rien et sort en 0. Tant que le fichier est là, chaque démarrage sort de
  même. Il se lève en le retirant, ou par un redémarrage de la machine (comme l'état `failed`).
  **Écarts** : un démarrage qui meurt avant d'être noté (le lanceur tué à l'instant de sa naissance)
  n'est pas compté ; le login absent ne l'est pas non plus, voulu, comme sous systemd.
- **Ni arrière-plan, ni veille.** Le LaunchAgent est `ProcessType` `Interactive` : sans lui, launchd
  bride le job, et en QoS d'arrière-plan un processus part sur les cœurs E (facteur 4,7, `06-DEBRIEF.md`
  §4). Ni `Nice`, ni `LowPriorityIO`. Tant que le lanceur vit, `caffeinate -i -w <son pid>` tient
  l'assertion `PreventUserIdleSystemSleep` : la machine ne se met pas en veille d'inactivité, l'écran
  peut s'éteindre. **Hors de portée** : la veille au rabat du capot d'un MacBook, que `-i` ne retient
  pas.
- **Le reboot** se distingue de la relance par `sysctl -n kern.bootsessionuuid`. Une déconnexion puis
  une connexion de l'humain sont une relance.
- **Les tâches détachées ne meurent pas à coup sûr** : sans groupe de contrôle, un `setsid` échappe au
  nettoyage de launchd. Le message de reprise ne dit pas qu'elles sont mortes après une relance, il dit
  de vérifier ; le prompt macOS le dit aussi.
- **Le prompt** est `agent/system-prompt-macos.md` : la machine est celle de l'humain, pas jetable ; le
  HOME et la configuration Claude du compte sont ceux de l'agent (un banc, décision du capitaine du
  29/11), ses sessions et ses données ne sont pas à lui ; un redémarrage demande que l'humain ouvre sa
  session. Les sections communes sont celles du prompt Linux, à l'octet (témoin).
- `find -printf`, `date +%N`, `/proc` et `timeout` n'existent pas sous macOS : le lanceur trie les
  transcripts par `ls -t`, prend `uuidgen`, et l'attente du réseau borne son essai par un garde
  (`wait -n`, le bash de brew). L'essai y est `nc -z`, celui de macOS, qui essaie chaque adresse du
  nom : le `/dev/tcp` du bash de brew restait bloqué sur un nom résolu d'abord en IPv6 sans route
  (macbenth, 2026-11-28), et l'agent attendait 120 s à chaque démarrage, puis son guetteur bouclait.
- **Les outils de l'agent (H1)** : `.mcp-fleet.json` et le profil sont les mêmes que sous Linux, et le
  serveur `probe` est chargé. Ils sont servis par le superviseur du Mac (N3,
  `superviseur/probe_superviseur_pose.sh` sous le compte de l'humain) : la socket est
  `~/.lcars-probe/outils/outils.sock`, les miroirs `~/.lcars-probe/miroirs/`. Le pont, lancé sous le HOME de l'agent, les lit sous le home du compte
  (passwd), comme le superviseur. Sans superviseur posé, le pont ne joint pas la socket, `tools/list`
  rend une erreur, et l'agent n'a aucun outil `mcp__probe__*`. Les environnements de référence (H3)
  vivent sous `~/.lcars-probe/environnements/`, et leur empreinte est dans la description du Mac.

### Le pilotage

Sous le compte de l'humain, sans sudo — `gui/$(id -u)/lcars-agent` est la cible. Les ordres du
superviseur (N3) jouent ces commandes : `start`, `stop`, `restart`, `status`, et `update` le
`kickstart -k` (`probe/superviseur/README.md`, « Sur macOS ») :

| Geste | Commande |
|---|---|
| démarrer | `launchctl kickstart gui/$(id -u)/lcars-agent` ; déchargé (`bootout`), `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/lcars-agent.plist` |
| arrêter | `launchctl kill TERM gui/$(id -u)/lcars-agent` — le lanceur sort en 0, non relancé ; une connexion de l'humain le relance (`RunAtLoad`) |
| relancer | `launchctl kickstart -k gui/$(id -u)/lcars-agent` |
| lire l'état | `launchctl print gui/$(id -u)/lcars-agent` : `state = running` ou `not running`, `pid`, `runs`, `last exit code` ; HALT : `~/.lcars/state/halt` présent ; la cause d'un arrêt : `tail ~/.lcars/log/agent.log` |
| lever le HALT | `rm ~/.lcars/state/halt ; launchctl kickstart gui/$(id -u)/lcars-agent` |

S'attacher à l'agent : `tmux -S ~/.lcars/run/tmux.sock attach` (le tmux de brew).

## Sur Windows

La pose et le lanceur sont les mêmes scripts, joués sous **Git Bash** : `uname -s` y rend `MINGW64_NT-…`
(ou `MSYS_NT`, `CYGWIN_NT`), et ce qui diffère est dit ici. Natif, pas WSL (l'architecte, 24/11) : le
banc doit mesurer Windows, et le réseau de WSL est en NAT. Comme sur macOS (le choix du capitaine,
même raison), l'agent tourne **sous le compte de l'humain, dans sa session**, sous son profil et avec
son login Claude (« L'agent partage la configuration et le login Claude du compte », ci-dessous) ; un
redémarrage attend que l'humain ouvre sa session, et sa déconnexion arrête l'agent. **Aucune
élévation** : le compte de winbench2 est un administrateur sous UAC, en jeton filtré, et une invite
bloquerait une pose sans surveillance comme un démarrage à l'ouverture de session.

### Les noms

| Quoi | Valeur |
|---|---|
| compte | celui de l'humain, non élevé, aucun compte créé |
| HOME de l'agent | le profil de l'humain (`%USERPROFILE%`) : le HOME que la fenêtre pose, le USERPROFILE de la session, que rien ne redéfinit, et le pod_dir de `claude_launch.sh` ; `work`, son cwd ; `.lcars\`, les fichiers du lanceur ; `.lcars\claude.json.avant-agent`, la copie du `.claude.json` d'avant l'agent |
| login Claude | celui du compte, que l'agent partage : pas de second login |
| la fenêtre | `lcars-agent.cmd` dans le dossier Démarrage de l'humain (`%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup`, `shell:startup`) ; elle ouvre la fenêtre console `probe-<nom>` |
| répertoire d'exécution | `.lcars\run`, créé sans mode POSIX : les droits du profil le protègent (« Ce qui se remplace sous Windows ») |
| verrou de la fenêtre | `.lcars\run\tenir` : le pid de `probe_tenir.sh` et le boot |
| Syncthing (#572) | la fenêtre `lcars-syncthing` (réduite), ouverte par `lcars-syncthing.cmd` du dossier Démarrage, où `py -3` joue `probe_syncthing.py tenir … --boucle` ; le binaire `.lcars\binaires\syncthing\<version>\syncthing.exe` ; sa configuration `.lcars\syncthing\` ; son journal `.lcars\log\syncthing.log` ; son verrou `.lcars\run\syncthing.verrou` ; la boîte `boite_a_agents` du profil |
| journal | `.lcars\log\agent.log` (la fenêtre montre les mêmes lignes) |
| HALT | `.lcars\state\halt` ; le compteur, `.lcars\state\demarrages` |
| sudo, socket tmux | aucun |

### Le geste de pose

```
<checkout>/probe/bin/probe_pose.sh <nom>             # SOUS GIT BASH, dans la session de l'humain, sans élévation
<checkout>/probe/bin/probe_pose.sh --unit <nom>      # imprime la fenêtre (lcars-agent.cmd), ne pose rien
```

Elle pose, sous le profil, les fichiers de `agent/` (le prompt venant de `system-prompt-windows.md`)
et la copie du `.claude.json` ; reprend une probe posée avant le 29/11 (ci-dessous) ; écrit
`lcars-agent.cmd` dans le dossier Démarrage, puis l'ouvre
(`%COMSPEC% /d /c`). `--sudoers` est refusé : il n'y a pas de sudo. **Rejouée, elle ne casse rien ni ne
duplique rien** ; une fenêtre qui tient l'agent n'est pas rouverte, l'agent n'est pas relancé. **Une
fenêtre changée** (un autre nom, un autre chemin) est réécrite, l'ancienne arrêtée (SIGTERM à
`probe_tenir.sh`, qui arrête le lanceur et claude) et la nouvelle ouverte. Le dossier Démarrage ne
demande aucune élévation ; une tâche planifiée (`schtasks /sc onlogon`), elle, n'a pas pu être mesurée
sans élévation sur winbench2, et une tâche est créée par défaut en priorité 7, sous la normale : la
pose n'en crée pas.

**Rien n'y est écrit en dur** — ni compte, ni profil, ni machine, ni chemin d'installation : le profil
vient de `USERPROFILE`, le dossier Démarrage d'`APPDATA`, le bash de Git de la racine que
`cygpath -w /` rend (`<racine>\bin\bash.exe`), le reste de variables au défaut dérivé, lues à la pose
et écrites dans la fenêtre :

| Variable | Défaut |
|---|---|
| `LCARS_CLAUDE_BIN` | `<profil>\.local\bin\claude.exe`, où l'installeur natif le pose, hors du PATH |
| `LCARS_JQ_BIN` | le `jq` du PATH ; Git Bash n'en a pas, et sans lui la pose **refuse** : la fenêtre bouclerait sur un lanceur qui ne peut pas démarrer |
| `LCARS_PROBE_GIT_BASH` | `<racine de Git>\bin\bash.exe` |
| `LCARS_PROBE_PYTHON` | `py -3` (écrite dans la fenêtre seulement si elle est posée) |

Prérequis, que W3 posera : Git for Windows, `jq.exe`, `claude.exe`, Python (`py -3`, 3.10). Le
checkout reste en place : la fenêtre lance son `probe_tenir.sh`. `probe.sh` (K) n'installe qu'une
probe Linux : sous Windows, la pose se joue à la main, jusqu'à l'installation en un geste de W3.

### L'agent partage la configuration et le login Claude du compte

**La règle et sa raison sont celles de macOS** : le PC d'une probe est une machine de banc, pas le
poste de travail du capitaine, et l'agent tourne sous le profil du compte, avec sa configuration et
son login Claude (décision du capitaine, le 29/11). Avant, il avait son HOME à part,
`%USERPROFILE%\.lcars-agent`, et le lanceur y posait aussi `USERPROFILE` : un second login à faire à
la main, sous deux variables posées dans la console, et un HOME détourné qui a pris part à la fenêtre
qui ne tenait pas (#425).

`claude.exe` prend son répertoire de configuration et son login à `USERPROFILE` (relevé de
winbench2). La fenêtre pose `HOME` au profil, écrit à la pose — un `HOME` posé ailleurs dans
l'environnement de Windows n'y entre pas —, et ni elle ni le lanceur ne redéfinissent `USERPROFILE` :
c'est celui de la session. Le lanceur range l'état de l'agent sous `HOME` et y réécrit `.claude.json` ;
un `USERPROFILE` qui ne serait pas ce `HOME` est dit au journal (le `.claude.json` du lanceur ne serait
pas celui que `claude.exe` lit). La pose garde, une fois, la copie du `.claude.json` d'avant l'agent
(`.lcars\claude.json.avant-agent`) ; ni elle ni le lanceur ne lisent ni ne copient le login. Le login
du compte absent, la pose et le journal disent le geste, dans une console de la session :

```
"%USERPROFILE%\.local\bin\claude.exe" auth login
```

puis la fenêtre rouverte. Jamais copié : un refresh token copié tourne et invalide la machine d'où il
vient (#129).

### Une probe Windows posée avant le 29/11

Comme sur macOS (« Une probe posée avant le 29/11 »), **un ordre `update` du siège la reprend sans geste
de l'humain** : la pose rejouée trouve `.lcars-agent` sans son `LISEZMOI.txt`, arrête la fenêtre que
son ancien verrou (`.lcars-agent\.lcars\run\tenir`) dit vivante — la pose sort en échec, avant tout
déplacement, si elle ne s'arrête pas en 10 s : un seul agent —, déplace sous le profil l'état, le
journal, le répertoire de travail et les conversations de l'ancien cwd (rien n'écrase ce qui est déjà
à sa place), écrit `.lcars-agent\LISEZMOI.txt`, puis ouvre la fenêtre neuve ; `update` la relance
ensuite (`probe_fenetre.sh relancer`), sur le nouveau verrou. Ce qui reste dans `.lcars-agent` —
l'ancien login, l'ancienne configuration Claude, ce qui n'avait pas sa place — n'est plus lu, et le
répertoire peut être retiré.

### Ce qui se remplace sous Windows

- **systemd et launchd → la fenêtre et `probe_tenir.sh`.** À la connexion de l'humain, Windows joue
  `lcars-agent.cmd` ; il passe en UTF-8 (`chcp 65001`), pose l'environnement (HOME au profil, claude,
  jq, le bash de Git), puis `start` ouvre la fenêtre `probe-<nom>` — sa propre console, en priorité
  `/normal` — et rend la main : le `.cmd` ne tourne plus pendant que l'agent vit, et la pose peut le
  réécrire. **L'agent tourne aux priorités normales quel que soit son lanceur** — mémoire 5, E/S
  normales, classe `Normal`, et tout ce qu'il lance avec lui : à la connexion de l'humain comme quand
  un ordre du deck (`start`, `restart`, `update`) ouvre sa fenêtre par le superviseur. Le superviseur
  reste en arrière-plan (E/S et mémoire, et sa fenêtre en `/low`), mais crée hors de cet arrière-plan
  ce qui ouvre la fenêtre de l'agent : `/normal` ne rend que la classe du processeur, et les priorités
  d'E/S et de mémoire se transmettent d'un process à ce qu'il crée (`superviseur/README.md`, « Sur
  Windows »). Dans la fenêtre, le bash de Git, **nommé par son chemin**, joue `probe_tenir.sh`, qui
  relance `probe_launch.sh` avec la sémantique du LaunchAgent : une sortie 0 (login absent, HALT, arrêt
  demandé) n'est pas relancée, et la fenêtre se ferme ; toute autre l'est, après 5 s. Une seconde
  fenêtre, sur le même boot, ne lance rien ; le lanceur joué à la main à côté d'elle refuse (sortie 0).
  **Chaque sortie de la fenêtre laisse sa cause à la fin du journal**, puisque la fenêtre fermée n'en
  montre plus rien : une erreur de mise en place (argument, pause, checkout incomplet), une commande
  en échec (nommée, avec sa ligne et son erreur), une seconde fenêtre, la sortie 0 du lanceur, un
  arrêt demandé (SIGTERM), une interruption (Ctrl-C). Seule exception, le journal qui ne s'ouvre pas
  (HOME absent, ou `.lcars\log` qui ne se crée pas) : la cause ne va alors qu'à la console.
- **Le mode 0700 du répertoire d'exécution → les droits du profil de l'humain.** Sous Linux et macOS,
  `~/.lcars/run` est créé en 0700 : la socket tmux de l'agent y vit, et le mode interdit à un autre
  compte de s'y attacher. Sous Windows, il n'y a ni tmux ni socket : le répertoire ne porte que le
  verrou de la fenêtre, et il vit sous le profil de l'humain (`%USERPROFILE%\.lcars`), dont les
  droits NTFS — par défaut son compte, SYSTEM et les administrateurs — le protègent ; un mode POSIX
  n'y ajoute rien (le raisonnement du superviseur, `superviseur/README.md`, « Sur Windows »). La
  fenêtre et le lanceur le créent donc **sans mode** : sur winbench2 (29/11), Git Bash refusait d'en
  changer les droits (« install: cannot change permissions of ‘…/.lcars-agent/.lcars/run’:
  Permission denied », sous l'ancien HOME de l'agent, sous un PowerShell normal comme administrateur), et ce refus fermait la
  fenêtre avant qu'elle n'écrive son journal. **Garanti** : le répertoire existe, et un refus de ses
  droits n'arrête ni la fenêtre ni le lanceur. **Pas garanti** : un mode POSIX, que Windows
  n'applique pas.
- **tmux → la console de la fenêtre.** claude y tourne, son entrée et sa sortie d'erreur rendues à la
  console : c'est elle qui lui donne le terminal sans lequel il passe en mode `--print` (le PTY que
  tmux donnait ailleurs). Le holder attend son pid. `claude_launch.sh` ne pose pas sa barre tmux :
  `TMUX` n'est pas posé, son bloc ne joue pas.
- **Les chemins que voit `claude.exe`** sont sous leur forme Windows (`cygpath`) : `USERPROFILE`
  (celui de la session), le cwd (`LCARS_POD_CWD`, `C:/…/work`, la clé de `.claude.json`, et le dossier
  `C--…-work` de ses transcripts) et le pod dir des hooks (`LCARS_POD_DIR`, `C:/…`, dont le hook rend
  `turn.flag` à surveiller). Ses arguments (`--settings`, `--append-system-prompt-file`…) sont convertis
  par Git Bash.
- **Le bash des hooks** : `CLAUDE_CODE_GIT_BASH_PATH` nomme le bash de Git pour les hooks et l'outil
  Bash de claude, et le bash du lanceur passe en tête du PATH que claude hérite : le `bash` des hooks
  de `settings.json` et de `.mcp-fleet.json` est celui de Git, jamais celui de WSL que le PATH de
  Windows trouve d'abord sur winbench2 (`C:\Windows\system32\bash.exe`). `settings.json` est le même
  que sous Linux.
- **`flock` → un verrou de répertoire**, dans `wake_hook.sh` : sans `flock`, le hook sortirait en 0
  sans rien remettre. Le répertoire `turn.flag.lock.d` est créé atomiquement et retiré à la sortie ;
  laissé par un hook tué, il est repris après 3 s. Là où `flock` existe (la fleet, Linux, macOS), rien
  ne change.
- **jq → `jq.exe`, par `probe_jq.sh`** : le jq natif écrit en CRLF, et `claude_launch.sh` lirait
  `append\r` ; il reçoit `probe_jq.sh` en `LCARS_JQ_BIN`, qui retire les CR et garde le code de sortie.
- **`/proc/sys/kernel/random/boot_id` → `btime`**, la ligne du `/proc/stat` de Git Bash : l'heure du
  démarrage de la machine, en secondes. **Écart** : le démarrage rapide de Windows n'est pas un
  démarrage — un arrêt puis un allumage reprennent le noyau mis en veille, et le boot ne change pas :
  le message dit « relance » (et de vérifier les tâches détachées) là où la machine s'est éteinte. Un
  **redémarrage**, lui, change le boot. Un réglage de l'horloge peut aussi décaler `btime` d'une
  seconde : le lanceur le lirait comme un redémarrage (le message dit « reboot », le HALT est levé) —
  à mesurer au § 16.
- **uuidgen → `/dev/urandom`** (un UUID version 4) ; `find -printf` et `date +%N` sont ceux de GNU.
- **`caffeinate -i` → `probe_veille.py`**, joué par `py -3` : `SetThreadExecutionState(ES_CONTINUOUS
  | ES_SYSTEM_REQUIRED)`, sans `ES_DISPLAY_REQUIRED` (l'écran peut s'éteindre). Il lit un tube dont le
  lanceur et claude tiennent l'autre bout : la veille est lâchée quand les deux sont morts, même tués
  sans trap. Sans Python, l'agent démarre, et le journal dit que la veille n'est pas tenue.
- **La garde du login, le HALT et les sorties sont ceux de macOS** (`claude auth status` ; 5 démarrages
  en 60 s ; 0 sans relance), lus par `probe_tenir.sh` au lieu de launchd. Le HALT se lève en retirant
  son fichier puis en rouvrant la fenêtre, ou par un redémarrage.
- **Le réseau** : l'attente bornée est la même (`timeout` et `/dev/tcp` de Git Bash) ; le guetteur
  tue claude par son pid au lieu du serveur tmux.
- **Le prompt** est `agent/system-prompt-windows.md` : la machine est celle de l'humain ; le profil et
  la configuration Claude du compte sont ceux de l'agent (un banc, décision du capitaine du 29/11) ; pas
  d'élévation ; le shell est Git Bash, pas WSL ; un redémarrage demande que l'humain ouvre sa session.
  Les sections communes sont celles du prompt Linux, à l'octet (témoin).

### Ce qui est absent sous Windows, et ce qu'il en coûte

- **tmux, et avec lui le terminal du deck** (`ssh -l lcars-agent` puis l'attache du tmux, M) : `sshd`
  est arrêté et son installation demande une élévation. On ne s'attache pas à l'agent depuis le siège :
  **Remote Control reste son canal**, et sur la machine, sa fenêtre est l'attache.
- **L'élévation** : ni sudo, ni administrateur ; l'agent n'a que les droits de l'humain non élevé. Un
  geste qui la demande (un service, un pilote, `Program Files`, `HKLM`) ouvrirait une invite que
  personne ne voit : le prompt le lui dit.
- **`setsid`** : Git Bash n'en a pas, et rien ne le remplace. Les tâches détachées de l'agent
  (`nohup`, `&`) ne meurent pas à coup sûr quand seul l'agent est relancé (pas de groupe de contrôle,
  comme sur macOS) : le message de reprise dit de vérifier, et le prompt le dit aussi. Une fenêtre
  fermée, une déconnexion ou un redémarrage les arrêtent.
- **Un agent par machine** n'est pas tenu à la manière de Linux (le nouveau lanceur tue le serveur
  tmux de l'ancien) : sous Windows, le second refuse.
- **Les outils de l'agent (H1, H3) et le superviseur** viennent de W2 (`probe/superviseur/README.md`,
  « Sur Windows ») : `.mcp-fleet.json` est le même que sous Linux, et son `python3` est
  `~/.lcars/bin/python3`, que le lanceur écrit à chaque lancement (`exec py -3 "$@"`, ou
  `LCARS_PROBE_PYTHON`) en tête du PATH de claude ; Python sous Windows n'ayant pas `socket.AF_UNIX`
  (relevé), le pont joint le superviseur en TCP sur l'adresse de bouclage seule, par la porte qu'il
  publie. Sans superviseur posé, le serveur `probe` ne démarre pas, et l'agent n'a aucun outil
  `mcp__probe__*`.
- **Le journal système** : pas de journald ; le journal est le fichier de l'agent, et la fenêtre.

### Le pilotage

Sous le compte de l'humain, sans élévation. Les ordres du superviseur (W2) jouent ces gestes, par
`probe/superviseur/probe_fenetre.sh` : `start` ouvre, `stop` arrête, `restart` termine claude (par l'API,
`TerminateProcess` sur sa ligne de commande), `status` lit la fenêtre, `update` relance la fenêtre
(`probe/superviseur/README.md`, « Sur Windows ») :

| Geste | Commande |
|---|---|
| démarrer | ouvrir `lcars-agent.cmd` du dossier Démarrage (`shell:startup`), ou dans `cmd` : `"%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\lcars-agent.cmd"` |
| arrêter | fermer la fenêtre `probe-<nom>` ; sous Git Bash : `kill $(cut -d' ' -f1 ~/.lcars/run/tenir)` (SIGTERM, sortie 0) |
| relancer | tuer claude, la fenêtre le relance : en PowerShell, `Get-CimInstance Win32_Process -Filter "CommandLine like '%--remote-control probe-<nom>%'" \| Invoke-CimMethod -MethodName Terminate` |
| lire l'état | la fenêtre ouverte, et `.lcars\run\tenir` du profil présent ; HALT : `.lcars\state\halt` présent ; la cause d'un arrêt : la fin de `.lcars\log\agent.log` |
| lever le HALT | retirer `.lcars\state\halt` du profil, puis démarrer |

## Syncthing

Syncthing fait partie de la probe, au même titre que l'agent (décision de l'humain, le 09/12) : c'est
**la brique de transport des probes**, pour les fichiers et pour le courrier de secours entre comptes
(« Le courrier »). Les probes passent sur un autre compte Anthropic que la fleet, et la messagerie
entre sessions ne passe pas d'un compte à l'autre. Avant, Syncthing était posé à la main sur chaque
machine, en étoile autour du laptop de l'humain ; le harnais le pose, le configure et le tient, et les
probes se **maillent** : chacune est en lien direct avec les autres, sans point de défaillance unique.

### La version

**Figée dans le dépôt**, `probe/syncthing.json` : la version (v2.1.7), la source — la publication
officielle, `https://github.com/syncthing/syncthing/releases/download/<version>/` — et, pour chaque
plateforme, le nom de l'archive et son sha256, ceux du `sha256sum.txt.asc` de la publication :

| Plateforme | Archive | Où |
|---|---|---|
| `linux-amd64` | `syncthing-linux-amd64-<version>.tar.gz` | un laptop Ubuntu x86_64 |
| `linux-arm64` | `syncthing-linux-arm64-<version>.tar.gz` | un Raspberry Pi 64 bits |
| `macos-arm64` | `syncthing-macos-arm64-<version>.zip` | un Mac Apple silicon |
| `windows-amd64` | `syncthing-windows-amd64-<version>.zip` | un PC Windows x86_64 |

**Une autre plateforme** (un Raspberry Pi OS 32 bits, un Mac Intel, Windows arm64) n'a pas d'archive
figée : la pose le dit (« aucune archive de Syncthing n'est figée pour cette plateforme »), ne pose
rien, et l'agent vit sans la boîte. L'y ajouter, c'est ajouter sa ligne au fichier figé. Aucune des
quatre plateformes ne demande d'élévation pour faire tourner Syncthing sous le compte de l'agent.

**La mise à jour automatique est coupée** : un changement de version est un commit, jamais un
téléchargement de Syncthing lui-même. La configuration produite met `autoUpgradeIntervalH` à 0, et
`serve` est lancé avec `--no-upgrade` (et `STNOUPGRADE`).

### L'installation

La pose de l'agent (`bin/probe_pose.sh`, que `probe.sh` joue sous Linux et sur un Mac, et qu'on joue
sous Git Bash sous Windows) joue `bin/probe_syncthing_pose.sh <nom>` en dernier. Sous Linux, `probe.sh`
la joue sans Syncthing (`LCARS_PROBE_SANS_SYNCTHING=1`) et pose Syncthing lui-même, après la pose du
superviseur : c'est elle qui crée l'échange (`/var/lib/lcars-probe/syncthing`, `2770
lcars-probe:lcars-agent`), et un Syncthing démarré avant écrivait `appareil.json` dans un échange
absent ou pas encore à ses droits. La pose :

1. **le binaire** : `probe_syncthing.py installer <plateforme> <racine>` télécharge l'archive de la
   plateforme depuis la source figée, **vérifie son sha256** contre la somme figée, puis en tire le
   seul binaire (`syncthing`, `syncthing.exe`) sous `<racine>/<version>/`, avec la somme de son
   archive à côté. **Une somme fausse fait échouer l'installation** : la ligne dit la somme lue et
   l'attendue, rien n'est posé, et la pose de l'agent sort en échec. Rejouée, la pose ne retélécharge
   rien. La racine : `/opt/lcars-probe/syncthing` sous Linux (à root, lisible de tous),
   `~/.lcars/binaires/syncthing` sur un Mac et sous Windows (le compte de l'humain, sans élévation) ;
2. **le service**, sous le compte de l'agent, par **le mécanisme qui tient l'agent** :
   - Linux : l'unité `lcars-syncthing.service`, `User=lcars-agent`, `Restart=always`, `RestartSec=5`,
     5 démarrages au plus en 60 s, `WantedBy=multi-user.target` — les lignes de l'unité de l'agent
     (un témoin les compare) : activée, démarrée au démarrage de la machine, relancée ;
   - macOS : le LaunchAgent `lcars-syncthing` du domaine `gui/<uid>`, `RunAtLoad`, `KeepAlive`
     `SuccessfulExit=false`, `ThrottleInterval` 5, la session Aqua — ceux du LaunchAgent de l'agent
     (un témoin les compare) : relancé, repris à l'ouverture de la session ;
   - Windows : `lcars-syncthing.cmd` dans le dossier Démarrage, qui ouvre à la connexion de l'humain
     la fenêtre `lcars-syncthing`, réduite, où `py -3` joue `probe_syncthing.py tenir … --boucle` : il
     relance Syncthing lui-même après 5 s, comme `probe_tenir.sh` l'agent. Un seul `tenir` par compte
     (un verrou) ; la fenêtre changée, la pose arrête l'ancien (`probe_syncthing.py arreter`) et ouvre
     la nouvelle.

Sur un Mac et sous Windows, un redémarrage attend que l'humain ouvre sa session, comme l'agent.
Rejouée, la pose ne relance rien qui tourne sur un service inchangé.

### La configuration

Le service joue `probe_syncthing.py tenir <nom> <racine>` sous le compte de l'agent. À son premier
lancement, `syncthing generate` crée les clés et la configuration de l'appareil sous
`~/.lcars/syncthing/` (`0700`) ; puis, à chaque lancement, **la configuration produite** part de
celle de Syncthing et n'y règle que ce qui est au harnais :

- l'appareil s'appelle `probe-<nom>` ;
- **la boîte**, un seul dossier, `~/boite_a_agents` du compte de l'agent, sous **l'ID de dossier de la
  configuration de la fleet** (le même que la boîte de l'humain : les probes la rejoignent, elles n'en
  créent pas une seconde ; le harnais n'en grave aucun), partagé avec chaque pair. Tant que le deck
  n'a pas donné d'ID, aucun dossier ;
- les pairs, et eux seuls (ci-dessous), chacun en adresse `dynamic` ;
- **Internet reste ouvert** : la découverte globale, la découverte locale, le NAT et les relais sont
  actifs, et le restent même si quelqu'un les coupait ; LCARS ne gère pas le transport au-delà de ce
  que fait Syncthing ;
- la mise à jour automatique coupée, le rapport d'usage refusé, l'interface et l'API sur l'adresse de
  bouclage seule.

**La clé d'API ne sort pas** : Syncthing la génère dans sa configuration (`0600`, au compte de
l'agent). Les process qui tournent sous le compte de l'agent ont le droit de la lire pour interroger
Syncthing — le `tenir` la lit pour mesurer la santé (ci-dessous). Elle n'apparaît **jamais** ailleurs
que dans cette configuration : ni dans un argv, ni dans un autre fichier, ni dans un journal, ni dans
`/info`, ni dans la description. Elle ne part que dans l'en-tête `X-API-Key` d'une requête à l'API,
sur l'adresse de bouclage. Le superviseur, sous Linux sous un autre compte, ne la lit pas.
`probe_syncthing.py etat <racine>` dit ce qui est appliqué et la dernière santé, sans elle.

### La santé

Un Syncthing vivant qui ne synchronise pas ne se voit pas dans sa configuration : **la santé** dit ce
qui marche. Le `tenir` la mesure **toutes les 30 s** tant que Syncthing tourne, sous le compte de
l'agent, par l'API REST de Syncthing (les pairs connectés, l'état du dossier, ce qui reste à tirer,
les erreurs de tirage) et l'espace libre du volume de la boîte, puis l'écrit dans
`/var/lib/lcars-probe/syncthing/sante.json` (sur un Mac et sous Windows, `.lcars-probe/syncthing` du
home du compte). Le superviseur la met dans `/info` et dans la description qui part au deck, sous
`syncthing.sante`, à côté de `syncthing.appareil` (« Le contrat », ci-dessous). La reprise y répond
(« La reprise », ci-dessous) : une relance automatique de Syncthing quand une relance le soigne, et le
réveil de l'agent quand elle ne suffit pas.

Elle rend **un état**, le plus grave de ceux que la mesure remplit, dans cet ordre :

| État | Ce qui le déclare | Seuil |
|---|---|---|
| `muet` | Syncthing absent ou muet : il ne tourne pas (le binaire absent, sorti, arrêté ; sous Windows, un ancien qui ne se laisse pas arrêter), ou son API ne répond pas en 5 s ; ou la santé n'est plus mesurée — le superviseur la dit muette quand sa dernière mesure a plus de **180 s** | immédiat |
| `sans_dossier` | le deck n'a pas encore donné l'ID du dossier de la fleet : aucune boîte n'est partagée | immédiat |
| `disque` | Syncthing arrête le dossier faute de place : son dossier ou ses erreurs de tirage disent `insufficient space` | celui de Syncthing, le `minDiskFree` du dossier (1 % par défaut) : la santé n'en invente pas un second |
| `erreur` | le dossier en état d'erreur, ou des erreurs de tirage (« delete dir: directory not empty »…) : leur nombre et les **3 premiers messages** de Syncthing, chacun borné à 200 caractères | immédiat |
| `aucun_pair` | aucun des pairs configurés n'est connecté (aucun pair configuré compte aussi) | **5 min de suite** |
| `sans_progres` | il reste des éléments à tirer, un pair connecté les a tous (sa complétude, vue de cette probe, est entière), et le dossier ne bouge pas — ni sa séquence locale, ni ce qui reste à tirer | **5 min de suite** |
| `sain` | rien de ce qui précède | — |

Chaque état porte **le moment depuis lequel il dure** (`depuis`). Pour `aucun_pair` et `sans_progres`,
c'est le début de la condition, pas sa déclaration : une probe déclarée « aucun pair » à 03:17 l'est
depuis 03:12. Pendant les 5 min, la santé reste saine — un pair qui redémarre ne la change pas. Les
5 min se comptent sur l'horloge monotone : l'horloge d'un Raspberry Pi sans RTC, qui saute au
démarrage, ne déclare rien. Un fichier qui se transfère plus de 5 min sans qu'aucun fichier ne
s'achève se lit `sans_progres` : la boîte porte du courrier et des rapports, pas des fichiers de
cette taille. Un `tenir` relancé reprend la santé à zéro.

**Le contrat** (`syncthing.sante` de `/info` et de la description, le seul champ de la description que
le deck nomme) :

| Champ | Ce qu'il porte |
|---|---|
| `etat` | l'un des sept états ci-dessus |
| `depuis`, `mesure` | le début de l'état et le moment de la mesure, en heure locale ISO (`2026-12-09T03:12:00+0100`) |
| `raison` | quand l'état n'est pas `sain` : la phrase qui le dit, 400 caractères au plus |
| `pairs` | `connectes` (absent quand Syncthing est muet) et `configures` |
| `dossier`, `a_tirer` | l'état du dossier selon Syncthing (`idle`, `syncing`, `error`…), et ce qui reste à tirer (`elements`, `octets`) |
| `erreurs` | quand il y en a : `nombre`, et `messages`, les 3 premiers |
| `disque` | `libre` (les octets libres du volume de la boîte), `seuil` (le `minDiskFree` du dossier), `arret` (vrai quand Syncthing arrête le dossier faute de place) |
| `reprise` | ce que la reprise en a fait (« La reprise », ci-dessous) : `relance`, `relances_heure`, `relances_max`, `differee`, `borne`, `reveil_demande`, `reveil`, `secours` |

Le tout tient sous 4 Kio : le superviseur relit le fichier borné, champ par champ (il vient du compte
de l'agent). Tant que le `tenir` n'a rien mesuré, `syncthing.sante` est `{"absent": …}` — jamais une
santé ; sans appareil écrit, c'est `syncthing` entier qui l'est. La vue des probes du deck montre, sur
la ligne `syncthing` de chaque probe, l'état, les pairs connectés sur configurés, depuis quand, et la
raison quand l'état n'est pas sain ; une santé absente, ou une description d'avant la santé, s'y lit
« santé NON RENDUE », jamais « sain ».

La santé est mesurée sur les trois systèmes par le même `tenir` (son code ne dépend que de Python) ;
`runtime/test/probe/probe_syncthing_test.py` la prouve état par état sur un double de l'API, les
témoins du superviseur sur un Mac et sous Windows de bout en bout, et
`runtime/test/probe/probe_syncthing_reel_test.py` sur **le vrai binaire figé**, en CI : deux probes
qui se connectent, un courrier qui passe de l'une à l'autre, puis `sans_dossier`, `sain`,
`aucun_pair`, `erreur`, `disque` et `muet` produits par Syncthing lui-même. `sans_progres` ne se
produit pas de façon reproductible sur le vrai binaire : le double le prouve.

### La reprise

La réparation normale de Syncthing est **automatique**, par le harnais ; l'agent de la probe peut aussi
réparer, en intervention manuelle de secours (« Le geste de secours », ci-dessous). Sur un banc, il n'y
a pas de « c'est à l'humain » : Syncthing fait partie du banc (décision de l'humain, le 09/12). Le
`tenir` applique la reprise à chaque mesure (`Reprise`, `probe/bin/probe_syncthing.py`) ; une relance
y est un arrêt de Syncthing et de ce qu'il a lancé (SIGTERM, et SIGCONT pour un `serve` suspendu ;
30 s pour sortir, puis SIGKILL ; sous Windows, « L'arrêt sous Windows », ci-dessous), puis son
lancement sur la configuration produite.

**Un incident** commence quand l'état déclaré quitte `sain` pour un autre que `sans_dossier`, et finit
au premier `sain` déclaré : un passage d'un état à l'autre (`muet`, puis `erreur`) reste le même
incident. Une relance faite, l'incident n'est pas clos avant 5 min : Syncthing relancé reconnecte ses
pairs, et ses premières mesures saines ne disent pas encore qu'il est soigné. **« Persiste »** : l'incident
n'est pas clos 5 min après la relance. Des fichiers que Syncthing ne tire pas ne sont pas un incident :
ils sont suivis à part (« Un fichier bloqué », ci-dessous).

Une relance ne soigne que ce qui est dans le process : ni un disque plein, ni un dossier que le deck
n'a pas donné, ni un fichier qui ne peut pas s'écrire.

| État | Action automatique | Si l'incident persiste |
|---|---|---|
| `muet`, l'API ne répond pas alors que Syncthing tourne, 5 min de suite | une relance | le réveil de l'agent |
| `erreur` du dossier lui-même (son marqueur `.stfolder` absent…), 5 min de suite | une relance | le réveil de l'agent |
| `erreur` de tirage de fichiers | **aucune, jamais** : Syncthing retente de lui-même | un seul réveil de l'agent, l'erreur ayant duré 5 min |
| `aucun_pair`, `sans_progres` (déjà fenêtrés à 5 min par la santé) | une relance, à la déclaration | le réveil de l'agent |
| `disque` | aucune | le réveil de l'agent, à la déclaration |
| `sans_dossier` | aucune : c'est le deck qui ne l'a pas donné, et le deck le montre | rien |
| `muet` parce que Syncthing ne tourne pas | rien de plus : l'unité, le LaunchAgent ou la boucle le relancent déjà | le réveil de l'agent, l'état durant 5 min |

**Un fichier bloqué** — un nom que le système réserve, un droit refusé, un conflit de type — reste en
erreur tant que quelqu'un ne le règle pas, et une relance n'y fait que couper les pairs et rescanner la
boîte. Il n'en provoque donc aucune, et l'agent, qui sait ce qu'est le fichier, est réveillé **une
fois**, même si d'autres fichiers échouent ensuite : leur nombre et les premiers messages se lisent dans
la santé, qui montre `erreur` comme avant. À chaque essai, Syncthing vide sa liste d'erreurs, et la santé
repasse à `sain` un instant : ce n'est pas la fin du blocage. Il finit quand, 5 min de suite, il n'y a
plus d'erreur, plus rien à tirer et que le dossier est au repos ; l'agent reçoit alors un seul
« rétabli ». Des erreurs passagères, normales pendant une synchronisation (disparues 5 min de suite avant
d'avoir réveillé l'agent), ne disent rien. Un `tenir` relancé reprend le blocage.

Pendant ce temps, **les autres pannes gardent leur reprise** : la reprise suit la santé les fichiers
bloqués mis à part (`ecarter`), avec la même relance, le même réveil et le même « rétabli » que sans eux,
même quand la santé montre `erreur`, plus grave, à la place de `aucun_pair`. Un fichier bloqué reste « à
tirer » : il ne compte pas pour `sans_progres` tant qu'il est en erreur, ni pendant que Syncthing le
retente ou scanne, s'il ne reste que lui. Dans `sante.json`, le blocage est sous `reprise.blocage`
(`debut`, `nombre`, `messages`, `reveil`), et l'état que la reprise suit sous `hors_fichiers`, présent
pendant un blocage seulement.

**Les bornes.** Au plus **une relance par incident** ; au plus **trois relances automatiques par heure
glissante** et par probe : un banc qui bat ne relance pas en boucle. Au-delà, plus aucune relance, et
le réveil de l'agent (« borne atteinte »). Les moments des relances sont gardés dans la santé : un
`tenir` relancé (l'unité, le LaunchAgent, la fenêtre) reprend l'incident ouvert, sa relance et celles
de l'heure. Les durées se comptent sur l'horloge monotone tant que le `tenir` vit ; l'heure glissante,
sur les moments de l'horloge murale.

**La mesure d'abord** — une intention qui ressemble à un défaut. Un banc mesure des performances, et
une relance de Syncthing, avec son nouveau scan de la boîte, perturbe la mesure : on préfère une boîte
en panne pendant une campagne à une campagne faussée. Tant qu'une mesure est posée
(`/var/lib/lcars-probe/mesure/en-cours`, que le `tenir` lit sous le compte de l'agent ; sur un Mac et
sous Windows, `.lcars-probe/mesure/en-cours` du home du compte), **aucune relance automatique** : elle
est différée, la santé (`reprise.differee`) et le deck le disent (« relance differee : mesure en
cours »). À la levée de la mesure, la relance est jouée si l'incident dure encore. Le réveil de
l'agent, lui, n'est pas différé : c'est l'agent qui mesure, il décide.

**Le réveil de l'agent**, un par incident et un par blocage, par le courrier : la reprise le
**demande** dans la santé (`reprise.incident.reveil`, `reprise.blocage.reveil`), et le veilleur du
courrier (« Le courrier », plus bas), sous le compte de
l'agent, l'écrit dans `~/turn.flag` par le protocole du jeton — jamais par-dessus un jeton pas encore
remis, et un jeton remplacé avant sa remise (le lanceur de l'agent) est récrit : rien n'est perdu.
Le message dit l'état, depuis quand, la raison, ce que la probe a tenté (la relance, son moment et sa
cause ; ou pourquoi aucune), pourquoi l'agent est réveillé, et le geste de secours :
« RÉVEIL LCARS (hh:mm:ss) : syncthing — ERREUR depuis … : … Tenté : une relance automatique à … (…).
Réveil : l'incident persiste 5 min après la relance automatique de … Le geste de secours : … ». Pour un
fichier bloqué : « syncthing — ERREUR DE TIRAGE depuis …, 1 élément(s) : <fichier> : … ». Le
veilleur réveille aussi quand la santé n'est plus mesurée depuis 180 s puis 5 min (le `tenir` arrêté
pour de bon, ou figé sans que son gardien le reprenne). Quand l'incident pour lequel l'agent a été
réveillé se résorbe — la première santé saine que le veilleur lit —, un second et dernier réveil :
« info : syncthing — rétabli : … ». Celui d'un fichier bloqué attend la fin du blocage. Rien d'autre ne réveille l'agent : pas de rappel périodique. Pour
le réveil, un incident va du premier état qui demande l'agent à la première santé saine que le
veilleur lit (un passage toutes les 30 s).

**Le `tenir` figé.** Le `tenir` lance son **gardien** (`probe_syncthing.py garder`), un process à part,
dans sa propre session, et lui bat à chaque passage court (toutes les 2 s, une ligne sur un tube : le
pid de Syncthing). Sans battement depuis 180 s, le `tenir` est figé — la santé n'est plus mesurée :
le gardien le reprend sans l'agent, sous les mêmes règles (une reprise par incident, aucune pendant une
mesure, sous la borne : elle compte parmi les relances de l'heure). Il arrête Syncthing, puis tue le
`tenir` (SIGKILL), et une ligne au journal le dit :

- Linux : l'unité le relance (`Restart=always` : une sortie par un signal est un échec) ;
- macOS : le LaunchAgent le relance (`KeepAlive` `SuccessfulExit=false` : une sortie par un signal
  n'est pas un succès) ;
- Windows : rien ne relancerait la fenêtre — le gardien termine Syncthing, puis le `tenir`, dont il
  rejoue l'arrêt jusqu'à ce qu'il soit sorti ; alors seulement il relance le `tenir` lui-même, par son
  argv, dans la même fenêtre. Un Syncthing qui résiste ne retient pas le gardien : il le dit au
  journal, et le `tenir` relancé rejoue l'arrêt avant de lancer le sien.

Le gardien tourne sous le compte de l'agent, comme le `tenir` : aucun privilège n'est donné au compte
du superviseur. Le `tenir` arrêté (ou mort), son tube se ferme et le gardien sort. Un `tenir` arrêté
pour de bon (l'unité tombée après 5 démarrages en 60 s, une fenêtre fermée) relève de la ligne
« Syncthing ne tourne pas » : aucune relance de plus, et le réveil de l'agent.

**L'arrêt sous Windows.** `serve` a un enfant, qui tient la base et survit à son parent : un nouveau
Syncthing lancé par-dessus sort aussitôt en erreur (« Failed to acquire lock »). Le `tenir` n'en lance
donc un qu'une fois sûr qu'aucun ancien ne tourne sur la base de la probe. Avant chaque lancement (à son
démarrage, après une sortie de Syncthing, une relance, un geste de secours), et avant le
`reset-database` de `secours reindexer`, il cherche les Syncthing de la probe parmi les process, les
termine par l'API de Windows (`TerminateProcess`, sans commande externe ni élévation), attend leur
sortie, et cherche de nouveau. Un orphelin, laissé par un arrêt manqué ou un `tenir` mort, est ainsi
arrêté sans geste, et le journal dit son pid.

Un Syncthing **de la probe** se reconnaît à son exécutable (`<racine>/<version>/syncthing.exe`, une
version quelconque) **et** à son `--home` (`~/.lcars/syncthing`), lus sur le process que le `tenir` tient
ouvert et arrête : ni au seul nom, ni à un pid gardé, que Windows peut redonner à un autre. Le Syncthing
de l'humain, qui a un autre `--home`, n'est jamais arrêté. Un binaire de la probe dont la ligne de
commande ne se lit pas ne l'est pas non plus, mais il retient le lancement, et se dit avec son pid.

Quand l'ancien ne se laisse pas arrêter (Windows refuse, ou l'accepte sans que le process sorte : une
machine saturée), l'arrêt est rejoué toutes les 2 s, sans fin, et rien n'est lancé d'ici là. Le `tenir`
bat à son gardien pendant ce temps ; la santé est `muet`, « l'ancien Syncthing ne se laisse pas arrêter :
pid … », le journal aussi, et l'agent est réveillé si cela dure 5 min. `secours etat` y répond de même ;
`relancer` et `reindexer`, demandés alors, ne sont pas joués, et le disent. L'arrêt du `tenir` demandé,
il insiste encore 30 s, puis sort en disant le pid qui reste : le `tenir` suivant l'arrête avant de
lancer le sien.

**Ce qui se voit**, dans `syncthing.sante.reprise` de `/info` et de la description, et sur la ligne
`syncthing` du deck :

| Champ | Ce qu'il porte |
|---|---|
| `relance` | la dernière relance automatique : `moment`, `cause` (l'état, depuis combien de temps, sa raison ; ou le `tenir` figé), ou `null` |
| `relances_heure`, `relances_max` | les relances de l'heure glissante, sur la borne (3) |
| `differee` | vrai : la relance de l'incident en cours attend la levée de la mesure |
| `borne` | vrai : la borne est atteinte pour l'incident en cours, plus aucune relance |
| `reveil_demande` | le réveil que l'incident en cours demande, ou à défaut le blocage : `moment`, `motif` |
| `reveil` | le dernier réveil de Syncthing que le veilleur a écrit : `genre` (`incident` ou `retabli`), `moment`, `motif`, `remis` |
| `secours` | le dernier geste de secours de l'agent : `moment`, `geste`, `issue` |

**Le journal** du `tenir` (journald sous Linux, `journalctl -u lcars-syncthing` ; sur un Mac et sous
Windows, `~/.lcars/log/syncthing.log`) a une ligne à chaque pas : « reprise : incident ouvert »,
« relance différée : mesure en cours », « relance automatique : … », « borne atteinte », « réveil de
l'agent demandé — … », « incident clos », « … erreur(s) de tirage : Syncthing retente, aucune relance »,
« plus aucune erreur de tirage », et celles du gardien. Syncthing y écrit aussi, directement.

Sous Windows, le `tenir`, son gardien et Syncthing ouvrent ce fichier avec le seul droit d'y ajouter
(`FILE_APPEND_DATA` sans `FILE_WRITE_DATA`) : c'est Windows qui met chaque écriture à la fin du fichier,
et le droit suit le fichier que Syncthing hérite. Aucun ne recouvre donc les lignes d'un autre, relances
comprises. Le mode ajout de Python n'y suffit pas : il se déplace à la fin puis écrit, et Syncthing, qui
hérite du fichier, écrirait à sa propre position. Aucun tube entre Syncthing et le journal : un `tenir`
figé ne le bloque pas. Le fichier ne se supprime pas tant que Syncthing tourne.

**Ce qui ne change pas** : ni une relance, ni le gardien, ni un geste de secours ne touchent aux clés
de l'appareil (son ID ne change jamais : le laptop de l'humain accepte les appareils à la main) ni au
contenu de la boîte (partagée : une suppression locale se propagerait partout). Un fichier qui bloque
un tirage se règle par l'agent, qui sait ce qu'il est, jamais par un automate. La configuration
produite garde la découverte globale et les relais actifs.

**La preuve.** `runtime/test/probe/probe_syncthing_test.py` : la politique état par état, les bornes
sur des incidents en alternance, une mesure posée puis levée, un `tenir` relancé qui reprend son
incident, le scénario complet (incident, relance, persistance, réveil, rétablissement : exactement deux
réveils, remis par le vrai `wake_hook.sh`), un fichier bloqué des heures durant, l'horloge simulée
(aucune relance, un réveil, un « rétabli »), et chaque autre panne pendant qu'il dure, comparée à la même
sans lui, le jeton jamais écrasé et jamais perdu, chaque geste de
secours (l'ID de l'appareil, sa clé et l'empreinte de la boîte relevés avant et après), et le `tenir`
figé sous Linux et sur un Mac (le gestionnaire de service joué par le témoin).
`runtime/test/probe/probe_syncthing_windows_test.py` : l'arrêt sous Windows, son API doublée — l'ancien
qui résiste, l'orphelin, le Syncthing d'un humain, le `tenir` figé que son gardien relance ; et le
journal partagé, où chaque ligne du `tenir`, du gardien et de Syncthing doit se retrouver entière.
`runtime/test/probe/probe_syncthing_reel_test.py`, sur le vrai binaire figé, en CI : un incident qui
persiste après sa relance (un seul réveil, puis « rétabli »), un fichier bloqué que Syncthing retente
(aucune relance, un seul réveil, puis « rétabli »), un `serve` figé relancé qui revient
`sain` avec le même ID, et `secours reindexer` qui rend une probe `sain`, avec le même ID et la même
boîte. Ce que les vrais systemd, launchd et Windows en font : `probe/protocole.md`, § 21 (21.20 et
suivants).

### Le geste de secours

L'agent peut réparer lui-même, en intervention manuelle de secours — le chemin propre et documenté,
pour qu'il ne bricole pas la configuration de Syncthing à la main (sous Linux, il a `sudo` : ce n'est
pas une question de droits). Sous son compte :

```
python3 <checkout>/probe/bin/probe_syncthing.py secours etat         # la santé détaillée, la fin du journal
python3 <checkout>/probe/bin/probe_syncthing.py secours relancer     # Syncthing arrêté, relancé
python3 <checkout>/probe/bin/probe_syncthing.py secours reindexer    # son index local reconstruit
```

(sous Windows, `py -3` ; `<checkout>` est `/opt/lcars-probe/lcars-fleet` sous Linux). La demande part
au `tenir` (`~/.lcars/run/syncthing.secours`), qui la joue à son passage suivant et **laisse sa ligne à
son journal** (« secours : relancer, demandé par l'agent — … ») ; le geste attend sa réponse (90 s au
plus, 10 s pour `etat`), puis imprime (JSON) la réponse, la santé détaillée (`sante`, la reprise
comprise), ce qui est appliqué, et les 30 dernières lignes du journal (sous Linux, `journalctl -u
lcars-syncthing`, par `sudo` s'il le faut). `reindexer` arrête Syncthing, joue `syncthing debug
reset-database` (sa base retirée : il la refait au lancement, par un nouveau scan de la boîte), et le
relance. Aucun geste ne touche aux clés de l'appareil ni à la boîte ; après une reconstruction de
l'index, Syncthing peut cependant ramener un fichier que d'autres machines ont supprimé et que cette
boîte garde encore (une modification locale l'emporte sur une suppression) : c'est pourquoi c'est le
geste de l'agent, pas d'un automate. Une demande que le `tenir` a prise sans l'achever dans le délai se
dit telle (sortie 1) : la santé et le journal disent où il en est. Le `tenir` qui ne répond pas
(arrêté, ou figé : son gardien le reprend), rien n'est joué : le geste le dit (sortie 1), retire sa
demande, et donne celui du gestionnaire de service — `sudo systemctl restart lcars-syncthing` sous
Linux, `launchctl kickstart -k gui/$(id -u)/lcars-syncthing` sur un Mac, la fenêtre `lcars-syncthing`
fermée puis `lcars-syncthing.cmd` du dossier Démarrage rouvert sous Windows.

### Les pairs

Le Syncthing de la probe ne parle pas au deck : son superviseur le fait pour lui, à chaque appel
(`probe/superviseur/README.md`, « Syncthing ») :

1. `tenir` écrit l'ID de l'appareil dans `/var/lib/lcars-probe/syncthing/appareil.json` ; le
   superviseur le met dans la description qu'il pousse au deck (`syncthing.appareil`). Le `tenir` le
   vérifie toutes les 30 s : non écrit (l'échange absent ou pas à ses droits, le disque plein) ou
   perdu (l'échange recréé), il le récrit dès que la cause disparaît, sans relancer Syncthing ni
   attendre un changement des pairs ; inchangé, il ne le récrit pas ;
2. le runtime de la fleet (`Fleet.Probe.Syncthing`) rend, dans la réponse à chaque appel, sous
   `syncthing` : l'ID du dossier (`LCARS_PROBE_SYNCTHING_DOSSIER` de `fleet.env`) et les pairs — les
   autres probes de la fleet dont la description porte un appareil, nommées `probe-<nom>`, et les
   appareils que l'humain déclare (`LCARS_PROBE_SYNCTHING_APPAREILS`, `nom=ID,nom=ID`). Le deck le
   relaie tel quel ;
3. le superviseur range ce qu'il reçoit dans `pairs.json` ; `tenir` le relit toutes les 30 s et,
   changé, relance Syncthing sur la configuration récrite.

Une probe déjà enregistrée apprend l'arrivée d'une nouvelle **sans geste**, au plus tard à son
prochain appel au deck (une minute au plus). Les pairs **s'ajoutent** : une probe muette, que le deck
oublie après 150 s, reste un pair des autres ; une probe réinstallée sous le même nom remplace son
ancien appareil. **Rien n'est fait sur le laptop de l'humain** : il y accepte lui-même, à la main,
chaque appareil `probe-<nom>` que son Syncthing lui propose (`probe/protocole.md`, § 21).

### Changer de version

Un commit, et rien d'autre : la nouvelle version dans `probe/syncthing.json`, sa source, et la somme de
chaque archive relevée dans le `sha256sum.txt.asc` de la publication officielle (sa signature vérifiée
par la clé de publication de Syncthing). Sur une probe, l'ordre `update` rejoue la pose : elle pose le
binaire de la nouvelle version, et le `tenir` qui tourne y passe de lui-même au plus 30 s plus tard
(la version figée relue, Syncthing relancé sur le nouveau binaire). L'ancien binaire reste sous
`<racine>/<ancienne version>/`, et peut être retiré.

## Le courrier

Les bancs et le siège vont vivre sur deux comptes Anthropic : la messagerie entre sessions, qui dépend
du compte, ne joint plus les architectes du siège. Et le siège peut quitter le LAN des jours entiers :
ni deck, ni forge. Le canal qui reste est la **boîte**, le dossier que le Syncthing de la probe partage
avec les autres probes de la fleet et les machines de l'humain (« Syncthing », ci-dessus). Ce qui
manquait, c'est le réveil : un agent au repos ne lit rien de lui-même. Le veilleur ne lit rien de
Syncthing (ni son API, ni sa configuration) : seul le système de fichiers fait foi.

**La convention**, fixe — le runtime du siège et les agents des deux comptes la lisent :

- le dossier d'un destinataire est `<boîte>/courrier/<adresse>/` ; l'adresse d'un banc est son nom de
  probe (celui de `/info`, `linbench`), celle d'un architecte le slug de son projet (`als-app`) ;
- un courrier est un fichier Markdown en UTF-8, nommé `<AAAAMMJJTHHMMSSZ>-<adresse de l'expéditeur>.md`,
  l'heure en UTC, écrit une seule fois, sous un nom qui commence par un point, puis renommé — jamais
  modifié ensuite (deux écritures du même fichier depuis deux machines font un conflit Syncthing) ;
- la réponse est un nouveau courrier, dans le dossier de l'expéditeur ;
- la boîte ne porte que le courrier et les rapports, et l'URL et le sha256 de ce qui est déposé au
  dépôt du master — jamais la matière lourde (« Le dépôt du master », ci-dessous). Un fichier publié
  ne se modifie jamais. Un courrier annonce un envoi (l'URL de son dossier au dépôt, la somme de son
  `SHA256SUMS`), il ne le porte pas. Les prompts des probes le disent ;
- l'état « lu » reste local à chaque machine : aucun fichier partagé ne le porte. Aucune
  authentification de l'expéditeur : les machines du partage sont celles de l'humain.

**La boîte est surveillée d'office.** Son chemin est fixé par le harnais, `~/boite_a_agents` du
compte de l'agent, et le veilleur surveille `<boîte>/courrier/<nom>/` dès que l'agent tourne : il n'y
a rien à déclarer (`courrier declare` et `courrier leve` sont retirés depuis #572). L'agent lit ce qui
est surveillé, sous son compte, sans élévation :

```
python3 ~/.lcars/superviseur.py courrier etat
```

Le nom de la probe, qui fait l'adresse du dossier, vient de `LCARS_PROBE_NOM`, que le lanceur exporte
à l'agent. L'état du veilleur (`etat.json`) vit sous l'état du superviseur,
`/var/lib/lcars-probe/courrier/` (`2770 lcars-probe:lcars-agent`, posé par
`probe_superviseur_pose.sh` ; sur un Mac et sous Windows, `.lcars-probe/courrier` du home du compte) :
il survit à un reboot, et le superviseur le lit pour `/info` (`courrier`). La boîte pas encore créée
(Syncthing la pose à son premier lancement), rien n'est signalé, et `/info` le dit (`boite_absente`).
À la première lecture de la boîte, les courriers déjà dans le dossier ne sont pas signalés.

**Le veilleur** (`superviseur.py courrier veille <nom> <turn.flag>`) est un process de l'agent, sous
son compte, lancé et arrêté par `probe_launch.sh` sur les trois systèmes (sous Windows, par le python
de la probe, `py -3`). Pas le superviseur : sous Linux, il tourne sous `lcars-probe`, qui ne lit pas la
boîte (Syncthing la tient sous le compte de l'agent) et n'écrit pas `~/turn.flag` ; et sa boucle attend
le deck jusqu'à 300 s. Le veilleur ne parle ni au deck ni à la forge : un passage toutes les 30 s
(`COURRIER_PERIODE_S`), un `scandir` du seul dossier `<boîte>/courrier/<nom>/`. Les fichiers qui y
apparaissent — ni nom en point (`.syncthing.*` compris), ni `~syncthing~*`, ni sous-dossier, ni lien —
font un jeton dans `~/turn.flag`, que `wake_hook.sh` remet comme le message de reprise :
« RÉVEIL LCARS (hh:mm:ss) : info : courrier — 2 arrivés dans <dossier> : <noms>. … ». Plusieurs
courriers au même passage font un seul réveil ; le message nomme les fichiers tant qu'il tient sous
600 caractères, et compte ceux qu'il ne nomme pas. Jamais de send-keys : il couperait ce que tape
l'humain. Le journal de l'agent a une ligne par changement d'état. Le même veilleur porte le réveil
de Syncthing (« Syncthing », « La reprise »), par le même jeton.

**Ni doublon, ni perte.** `turn.flag` n'a qu'une place, et le lanceur l'écrit aussi. Un courrier ne
compte comme signalé qu'une fois son jeton **remis** (`turn.flag.seen` porte ce jeton) ; jusque-là, il
est en attente, et le veilleur n'écrit pas d'autre jeton. Le veilleur n'écrit jamais par-dessus un
jeton pas encore remis, le sien ou un autre : le message de reprise passe toujours d'abord. Avant
d'écrire le message de reprise (ou de retirer `turn.flag` au premier lancement), le lanceur règle le
jeton du courrier en attente (`courrier regler`) : remis, ses courriers sont signalés ; pas encore
remis, ils le seront de nouveau après le message de reprise. L'état étant sur disque, une relance du
veilleur, de l'agent, du superviseur ou de la machine reprend où il en était, et un courrier arrivé
pendant un arrêt est signalé au premier passage qui suit.

**Les limites.** La boîte qui ne se lit plus (démontée, retirée) ne fait rien signaler et n'efface
rien de ce qui est signalé ; le journal le dit. Un veilleur dont le lanceur est tué sans trap (macOS,
Windows) vit tant que l'autre bout de son entrée est ouvert — le lanceur, ou claude qui l'a hérité —,
puis s'arrête. Rien n'est propre à un système : le réveil atteint l'agent sous Linux, macOS et Windows
par le même chemin (les témoins le jouent sur les décors factices de chacun) ; ce que Syncthing, le
vendor et les vraies machines en font est le § 20 du protocole.

## Le dépôt du master

Syncthing réplique toute la boîte sur chaque appareil : onze jours de lots lourds l'ont montée à 20 Go
pour moins de 3 Go utiles, ont fait traverser le hotspot du laptop de l'humain aux binaires, et ont
retardé le courrier de 40 minutes. Décision de l'humain du 20/12 : la boîte ne porte plus que le
courrier et les rapports ; la **matière lourde** (brutes, binaires, résultats volumineux) va au **dépôt
du master**, un dépôt HTTP de fichiers qu'**une seule** probe du LAN sert à toutes les autres — celle
qui porte le **rôle master**, Linux ou macOS, jamais Windows.

- **Le rôle** se pose par un geste local de l'agent, `superviseur.py master pose` (`--lecture
  <nom>=<chemin>` sert en plus, en lecture seule, un dossier de la machine : les brutes d'un autre
  volume), et se lève par `master leve`. La pose est refusée quand une autre probe de la fleet le porte,
  ou que le deck n'a rien dit du master ; sous Windows, toujours. Le choix de la machine est un geste
  d'exploitation, pas du code.
- **L'URL du dépôt n'est écrite nulle part** : le master la met dans la description qu'il envoie au
  deck (son adresse sur sa route vers le deck, son port), et le deck rend à chaque probe le master de la
  fleet sous `master` — une probe Windows, sans mDNS, comme les autres ; sans master, `probe` est nul.
  L'agent la lit par `python3 ~/.lcars/superviseur.py master etat` (sous `fleet`), ou dans `/info`.
- **Le dépôt** : `GET` d'un fichier (avec `Range`) ou d'un répertoire (sa liste en JSON : nom, type,
  taille, date ; un chemin absent rend `404`), `PUT` d'un fichier neuf (il n'apparaît qu'entier ; un nom
  existant est refusé ; `X-Sha256` vérifié quand il est donné ; l'accusé rend le sha256 reçu), borné
  par fichier, par quota et par une garde disque que `/etc/lcars-probe/depot.json` règle (défauts :
  8 Gio, 16 Gio, 1 Gio). Ni `DELETE` ni autre écriture, pas d'authentification, aucun secret de la
  machine servi. Le ménage est à l'agent du master, sur son disque.
- **Un envoi est un dossier** du dépôt : ses fichiers d'abord, `SHA256SUMS` en dernier ; un lecteur
  ignore un dossier sans `SHA256SUMS`, et vérifie les sommes de ce qu'il tire.

Le contrat du serveur, la découverte et ses refus : `probe/superviseur/README.md`, « Le rôle master et
son dépôt ».

## Le contrat avec `claude_launch.sh`

La probe écrit ce que le lanceur lit, sans y ajouter d'entrée. Le mur de contrat
(`runtime/test/support/probe_launch_contract.sh`) dérive à chaque run les entrées du lanceur de son
texte, et les confronte à leur classification, `contrat-lanceur.md`, et à ce que la probe fournit
vraiment : une entrée nouvelle, renommée ou retirée côté lanceur fait rougir la CI. En résumé :

- l'environnement : `LCARS_POD_SESSION_ID`, `LCARS_POD_RESUME`, `LCARS_POD_SESSION_NAME_PREFIX`,
  `LCARS_POD_CWD`, `LCARS_CLAUDE_BIN` (le PATH d'une unité systemd ne porte pas `~/.local/bin`) ;
  `LCARS_POD_DIR` pour le hook du réveil ;
- les fichiers sous le pod_dir : `.cap-profile.json`, `.lcars/system-prompt.md`,
  `.lcars/settings.json`, `.mcp-fleet.json` (le serveur MCP `probe`, passé en `--mcp-config …
  --strict-mcp-config` : l'agent ne voit que lui) ;
- les champs du profil : `spec.invocation.permission_mode` (`bypassPermissions`),
  `spec.invocation.remote_control` (`true`), `spec.invocation.system_prompt_mode` (`append`,
  déclaré, jamais `null`), `spec.scope.allowedTools` (les quatre outils `mcp__probe__*`, joints en
  `--allowedTools`) et `spec.scope.disallowedTools` (vide), `spec.scope.fleet_tools` (`false` : l'argv
  de l'agent ne porte aucun outil `mcp__fleet__*`, qu'il ne pourrait pas joindre). Ni `model` ni
  `effort` : aucune valeur du vendor n'est écrite (D16) ;
- le prédicat d'un transcript repris (au moins un enregistrement `user` ou `assistant`), que le
  lanceur revérifie lui-même avant `--resume`.

## Ce que la CI ne prouve pas

Les témoins jouent le vrai `claude_launch.sh` et le vrai `wake_hook.sh` sous un vrai tmux, avec un
faux `claude`, et la pose sous une racine factice. Restent hors de leur atteinte, et sont des étapes
de `protocole.md` : que le vendor joue les hooks et remette le message ; que systemd ne relance pas
un login absent et compte les morts (« pas `failed` 5 minutes après une pose sans login », « 6 `kill`
rapides → `failed` ») ; le dialogue de bypass absent ; `--disallowedTools ""` accepté ; le nom dans
la messagerie ; `sudo -n true` ; que le vendor charge le serveur `probe` et montre ses outils à
l'agent, et que le pont joigne la socket et le miroir d'un autre compte (§ 12) ; que l'environnement
d'un vrai projet se construise sous le compte de l'agent et se lise sous celui du superviseur (§ 14) ;
que Syncthing pose un courrier écrit sur une autre machine et que le vendor remette son réveil (§ 20) ;
que le vrai Syncthing prenne la configuration produite, que systemd, launchd et la fenêtre le relancent
et le reprennent après un redémarrage, que les probes se maillent et que l'humain accepte chacune sur
son laptop, que la reprise relance un vrai Syncthing bloqué et que le gardien d'un `tenir` figé soit
relayé par le vrai gestionnaire de service (§ 21). Syncthing a ses témoins :
`runtime/test/probe/probe_syncthing_test.py` (la pose vérifiée, la somme fausse, la configuration
produite, le `tenir` sur un faux binaire, le maillage de trois probes, la reprise, le réveil, le geste
de secours, le `tenir` figé), `runtime/test/probe/probe_syncthing_reel_test.py` (le vrai binaire
figé), `runtime/test/probe/probe_syncthing_pose.bats` (l'unité, le LaunchAgent et la fenêtre,
comparés à ceux de l'agent) et, côté siège, `runtime/test/fleet/probe/door_test.exs` (trois probes
enregistrées, les pairs de chacune). Le courrier a les siens : `runtime/test/probe/probe_courrier_test.py` (la boîte fixe, le veilleur,
le vrai superviseur le deck muet et la forge injoignable), `runtime/test/probe/probe_courrier_comptes_test.py`
(deux comptes réels, celui de l'agent et celui du superviseur) et ceux du lanceur sur chaque système
(`probe_launch.bats`, `probe_macos.bats`, `probe_windows.bats`). Le prompt et les outils d'une reprise
ont `runtime/test/probe/probe_reprise_test.py` et un transcript périmé repris par le lanceur sur chaque
système ; que le vendor, l'enregistrement retiré, rende bien le prompt du lancement est mesuré sur les
pods (`prompt_pins.ex`), pas par la CI.

Sur macOS, `probe.sh` a ses témoins sur le même Mac factice (`runtime/test/probe/probe_sh_macos.bats`) :
brew y est une doublure qui pose les vrais outils, le compte a un nom tiré au hasard ; ce que brew,
launchd, le trousseau et le vendor en font est le § 18 du protocole. Le bash de macOS (3.2), sous
lequel `curl | bash` joue le début du script, n'est pas dans la CI : un témoin lit ce début pour ce
que bash 3.2 n'a pas, et le § 18 le joue sous le vrai.
Les témoins de l'agent (`runtime/test/probe/probe_macos.bats`) jouent la pose et le lanceur sur un
Mac factice : `uname -s` rend Darwin, sudo, launchctl, plutil, sysctl, uuidgen et caffeinate ont leurs
doublures, et le lanceur est joué avec ce que le LaunchAgent posé déclare, sous `env -i`. Restent au
§ 11 du protocole : que launchd charge le job, le relance et ne relance pas une sortie 0 ; le trousseau
(le login de l'agent, et celui de l'humain qui y survit) ; la QoS et l'assertion de veille réelles ;
la connexion qu'un redémarrage attend. Le superviseur sur le même Mac factice a ses témoins
(`runtime/test/probe/probe_superviseur_macos.bats`, `runtime/test/probe/probe_superviseur_macos_test.py`) ;
ce que launchd, `dns-sd` et le LAN en font est le § 12.

Sous Windows, les témoins (`runtime/test/probe/probe_windows.bats`) jouent la pose, la fenêtre et le
lanceur sur un PC factice : `uname -s` rend MINGW64_NT, `cygpath` et `cmd.exe` ont leurs doublures, et
le PATH est celui de Git Bash du relevé — ni `flock`, ni `setsid`, ni `tmux`, ni `jq`, et le bash de
WSL derrière lui ; le `jq.exe` écrit en CRLF, et le message de reprise est remis par le vrai
`wake_hook.sh`. La fenêtre est jouée avec ce que le `.cmd` posé déclare, sous `env -i`. Restent au
§ 16 du protocole : que Windows joue le dossier Démarrage et ouvre la console, que `claude.exe` y ait
son terminal (le nom dans la messagerie), qu'il lance ses hooks par le bash de Git, la forme réelle
des chemins que Git Bash lui passe, `btime` et le démarrage rapide, la veille et la priorité réelles,
la connexion qu'un redémarrage attend.
