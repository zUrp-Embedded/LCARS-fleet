# probe/superviseur/ — le superviseur d'une probe, et le geste qui le pose

**Date** : 2026-11-22
**Dernière révision** : 2026-12-25
**Statut** : actif — le service qui tire les ordres des architectes depuis le deck, les exécute sur l'agent de la probe, décrit la machine et la sert au LAN, et sert à l'agent ses outils (H1 : lire un dépôt, la forge joignable, la mesure ; H3 : l'environnement de référence d'un projet, et son empreinte dans `/info`) ; sur un Mac, sous le compte de l'humain, en LaunchAgent de sa session (N3) ; sous Windows, sous le compte de l'humain, sans élévation, dans une fenêtre du dossier Démarrage, ses outils en TCP sur l'adresse de bouclage (W2) ; `probe.sh` (K) vient dessus
**Référencé par** : `probe/superviseur/probe_superviseur_pose.sh` (l'unité la nomme en `Documentation=`), `probe/protocole.md` (§ 7, § 8, § 12, § 13 et § 14), `probe/README.md` (table des noms), `runtime/test/probe/probe_superviseur_test.py`, `runtime/test/probe/probe_superviseur_depot_test.py`, `runtime/test/probe/probe_outils_test.py`, `runtime/test/probe/probe_environnement_test.py`, `runtime/test/probe/probe_superviseur_pose.bats`, `runtime/test/probe/probe_superviseur_macos_test.py`, `runtime/test/probe/probe_superviseur_macos.bats`, `runtime/test/probe/probe_superviseur_windows_test.py`, `runtime/test/probe/probe_superviseur_windows.bats`, `runtime/test/probe/probe_courrier_test.py`, `runtime/test/probe/probe_courrier_comptes_test.py`, `probe/superviseur/probe_fenetre.sh`, `probe/superviseur/probe_superviseur_tenir.sh`

L'agent d'une probe (`probe/README.md`) vit sous `lcars-agent`. Son superviseur vit à côté, sous un
compte à lui, `lcars-probe`, qui tient le jeton forge de la probe (D12) : il va chercher les ordres
au deck du siège, les exécute sur `lcars-agent.service`, et rend leur résultat (D10). C'est une
organisation, pas un mur (D28) : l'agent a `sudo`. Sur un Mac, l'un et l'autre vivent sous le compte
de l'humain : voir « Sur macOS » ; sous Windows aussi, sans élévation : voir « Sur Windows ».

## Ce qui est ici

| Fichier | Rôle |
|---|---|
| `superviseur.py` | le service (`run` : la requête longue, `/info`, le dépôt du master, le serveur des outils de l'agent), la description de la machine (`describe`), les gestes locaux de l'agent (`mesure`, `master`, `courrier`), le pont des outils de l'agent (`outils`), le veilleur du courrier de l'agent (`courrier veille`). Python 3 sans dépendance, et `git` pour les outils |
| `probe_superviseur_pose.sh` | le geste de pose : compte, sudo restreint, configuration, mesure, courrier, outils de l'agent, mDNS, unité. Joué en root, rejouable. Sur macOS, configuration, état et LaunchAgent, joué sous le compte de l'humain |
| `probe_update.sh` | l'ordre `update`, joué en root par le superviseur (sur macOS et sous Windows, sous le compte de l'humain) ou à la main : le checkout suit `main`, les poses de l'agent et du superviseur rejouées, l'agent relancé, puis le superviseur (« L'ordre update ») ; rien pendant une mesure |
| `mesure_garde.sh` | la garde de mesure des trois gestes root (`probe_update.sh`, `probe_superviseur_pose.sh`, `probe/bin/probe_pose.sh`), qui la lisent (`source`) : une mesure déclarée, et le geste sort en échec sans rien toucher |
| `probe_superviseur_tenir.sh` | Windows : la fenêtre du superviseur, qui le relance toujours (Restart=always), une par machine |
| `probe_fenetre.sh` | Windows : les gestes de la fenêtre de l'agent (W1) — lire si elle le tient, l'ouvrir, l'arrêter, la relancer —, joués par le bash de Git pour les ordres et pour `update` |

Les témoins sont `runtime/test/probe/probe_superviseur_test.py` (le service, contre une doublure du
deck, un faux `systemctl`, une forge factice et des racines `/sys` et `/proc` factices),
`runtime/test/probe/probe_outils_test.py` (les outils de l'agent : le serveur, le pont lancé par
la commande de `probe/agent/mcp-fleet.json`, une forge factice et une doublure du deck),
`runtime/test/probe/probe_superviseur_depot_test.py` (le rôle master et son dépôt : le geste, la
lecture et le dépôt par HTTP, la garde des secrets sous Linux et sous macOS, le master de la fleet
relayé par une doublure du deck, Windows compris),
`runtime/test/probe/probe_superviseur_macos_test.py` (le superviseur sous Darwin, contre des doublures
de `launchctl`, `ps` et `dns-sd`), `runtime/test/probe/probe_environnement_test.py` (l'environnement
de référence : un projet factice qui le déclare et un qui ne le déclare pas, sa construction sans
réseau, l'empreinte dans `describe` et `/info`), `runtime/test/probe/probe_superviseur_windows_test.py`
(le superviseur sous Windows, contre une doublure de l'API de Windows, le vrai `probe_fenetre.sh` et le
vrai `probe_update.sh` joués par un bash nommé par son chemin, et le pont lancé par la commande de
`probe/agent/mcp-fleet.json` sur le canal TCP), `runtime/test/probe/probe_courrier_test.py` (la
boîte fixe, le veilleur du courrier et son réveil remis par le vrai `wake_hook.sh`, le
vrai superviseur lancé le deck muet et la forge injoignable),
`runtime/test/probe/probe_courrier_comptes_test.py` (le courrier et l'échange avec Syncthing sous deux
comptes réels, celui de l'agent et celui du superviseur) et `runtime/test/probe/probe_syncthing_test.py`
(l'appareil dans la description, les pairs rangés, le maillage de trois probes) — tous joints à la porte par
la liste `PYTESTS` de `runtime/test/shell_gate.sh` —, `runtime/test/probe/probe_superviseur_pose.bats` (la pose, sous une
racine factice), `runtime/test/probe/probe_superviseur_macos.bats` (la pose sur le Mac factice des
témoins de l'agent) et `runtime/test/probe/probe_superviseur_windows.bats` (la pose, la fenêtre du
superviseur, les gestes de la fenêtre de l'agent et le `python3` du pont, sur le PC factice des témoins
de l'agent).

## Le geste de pose

```
sudo <checkout>/probe/bin/probe_pose.sh <nom>                    # l'agent d'abord (B)
sudo <checkout>/probe/superviseur/probe_superviseur_pose.sh <nom>
<checkout>/probe/superviseur/probe_superviseur_pose.sh --unit <nom>     # imprime l'unité
<checkout>/probe/superviseur/probe_superviseur_pose.sh --avahi <nom>    # imprime la déclaration mDNS
```

Prérequis (`probe.sh` les pose, K) : `python3`, `sudo`, `git`, `avahi-daemon` et `avahi-utils`, tous paquets
de la distribution. La pose est rejouée par chaque `update` (« L'ordre update ») : une probe posée
avant H1 y reçoit les répertoires des outils, et le superviseur s'y relance sur le code à jour.
Rejouée à la main, son unité changée relance le superviseur ; `LCARS_PROBE_RELANCE=differee` (l'update
joué par le superviseur) ne le relance jamais, `toujours` (l'update joué à la main) le relance même
inchangée. Pendant une mesure déclarée, elle sort en échec sans rien écrire. La pose crée `/etc/lcars-probe/superviseur.json` vide et ne la réécrit jamais : le deck,
la fleet et le jeton se posent à la main tant que l'enregistrement par code (F) n'existe pas ; le
geste est au protocole (`probe/protocole.md`, § 7). Le superviseur relit sa configuration à chaque
appel : la poser ne demande pas de relance, mais une relance coupe l'attente en cours.

## La boucle

1. `POST <deck>/probe`, `Authorization: token <jeton>`, `{"name", "fleet", "description", "results"}`
   — le contrat du commit `e6c7e21ce`. Le deck tient l'appel 50 s ; le client attend 75 s.
2. Une réponse `200` porte des ordres (ou aucun) : chacun est exécuté, et son résultat
   `{"id", "ok", "sortie"}` part à l'appel suivant (16 au plus par appel, `sortie` bornée à 16 Kio
   comptés en octets). L'appel suivant part aussitôt — sauf après une réponse vide rendue sur-le-champ : il attend
   alors que 2 s soient passées depuis le précédent, ce qui ôte toute boucle serrée.
3. Un refus (401, 403, 4xx, 502, 503, 504), une connexion refusée, un deck muet : une attente de 5 s
   (60 s après un 401 ou un 403, qui ne se réparent pas tout seuls), doublée à chaque échec, plafonnée
   à 300 s, remise à la base au premier appel accepté. Le journal (journald) dit la cause à chaque
   changement d'état, jamais à chaque essai.
4. Un `400 bad_results` ou `token_in_body` après des résultats : ces résultats sont abandonnés (ils
   seraient refusés à l'identique à chaque appel). Une sortie d'ordre qui recopierait le jeton part
   caviardée (`<jeton>`).

## Les ordres

| Verbe | Ce qu'il fait | Pendant une mesure |
|---|---|---|
| `start`, `stop`, `restart` | `sudo -n /usr/bin/systemctl <verbe> lcars-agent.service` ; la sortie dit l'état de l'unité après | `start` permis ; `stop` et `restart` refusés |
| `status` | l'état de l'unité (`systemctl show`), si le process de l'agent vit, l'état de mesure, le HOME sous lequel claude tourne (`home`) et les dernières lignes du journal de l'agent (`journal`, `journalctl -u lcars-agent.service`) — voir ci-dessous | permis |
| `update` | `sudo -n probe_update.sh <nom>` : la probe à l'état de `main` (« L'ordre update », D7, D14) | refusé |
| tout autre | rien n'est exécuté : `ok: false`, « verbe inconnu » | — |

Un refus pour mesure rend `ok: false` et une sortie qui commence par `refusé : mesure_en_cours`.

**Ce que `status` dit de l'agent au-delà de « son process vit ».** Le 04/12, l'agent de macbenth
tournait sous l'ancien HOME détourné (`~/.lcars-agent`) : claude n'y trouvait pas le trousseau et
restait hors Remote Control, pendant que `status` rendait `"claude": true`. La sortie de `status` est
une ligne d'en-tête suivie de l'état en JSON, qui porte deux champs de plus que `describe` :

- `home` : `attendu`, le HOME que la pose écrit (sous Linux, le home de `lcars-agent` ; sur un Mac et
  sous Windows, celui du compte de l'humain) ; `processus`, pour chaque process `--remote-control
  probe-<nom>` (3 au plus), son `pid` et son `HOME` — sous Windows, `HOME` et `USERPROFILE`, où
  `claude.exe` prend sa configuration et son login ; `ecarts`, chaque variable qui n'est pas le HOME
  attendu (sous Windows, à l'écriture près : `C:\…`, `C:/…`, `/c/…`, sans casse). Un écart ajoute
  aussi, après le JSON, une ligne `⚠ claude (pid <pid>) tourne sous <variable> = <valeur>, et non sous
  <attendu>, …`. Une valeur qui ne se lit pas vaut `{"absent": "<pourquoi>"}` ; sans process claude,
  `home` entier est absent.
- `journal` : `source` et `lignes`, les 20 dernières lignes du journal de l'agent (sans les séquences
  du terminal, chacune bornée à 200 octets) — sous Linux, celui de l'unité (`journalctl -u
  lcars-agent.service -o json`) ; sur un Mac et sous Windows, `~/.lcars/log/agent.log`, dont seule la
  fin est lue. Un journal illisible vaut `{"absent": "<pourquoi>"}`, jamais une liste vide : sous
  Linux, un refus de droits de journalctl (son avertissement, ou aucune entrée pour un compte qui n'est
  ni root ni dans `systemd-journal`, `adm` ou `wheel`) est dit tel quel.

La sortie de `status` reste sous la borne de 16 Kio : au pire cas (20 lignes de 200 octets, chaque
caractère échappé en JSON), elle fait ~13 Kio ; au-delà, les plus anciennes lignes du journal sont
retirées et comptées (`omises`), jamais le JSON coupé. Le journal n'est lu que par `status` :
`describe`, `/info` et la description poussée au deck ne le portent pas.

**Sous Linux, ni l'un ni l'autre ne se lit sur une probe posée.** Le superviseur tourne sous
`lcars-probe`, l'agent sous `lcars-agent` : l'environnement d'un process d'un autre compte
(`/proc/<pid>/environ`) ne se lit pas sans élévation, et `lcars-probe` n'est dans aucun groupe qui lit
le journal du système (`SupplementaryGroups=video` seulement). `status` les dit donc absents, avec
leur raison. Les rendre lisibles demanderait de changer la pose (un groupe de plus) : ce n'est pas le
superviseur qui s'élève.

## L'ordre update

`probe_update.sh <nom>` amène la probe à l'état de `main`. Il est joué en root par le superviseur
(`sudo -n`, la ligne du sudoers qui le nomme, inchangée) ou à la main (`sudo` par ssh). Ses gestes,
dans cet ordre, le premier qui échoue arrête les suivants :

0. **la garde de mesure** (`mesure_garde.sh`) : `/var/lib/lcars-probe/mesure/en-cours` existe, et
   update sort en `1` sur la ligne « ÉCHEC — mesure en cours (depuis <depuis>, raison : <raison>) : … »,
   avant tout geste — ni fetch, ni reset, ni pose, ni relance ;
1. le checkout suit `main` : `git fetch origin main` puis `reset --hard` ;
2. `probe/bin/probe_pose.sh <nom>`, celui du checkout à jour — qui garde la mesure de même ;
3. l'agent relancé : `systemctl restart lcars-agent.service` ;
4. `probe_superviseur_pose.sh <nom>`, celui du checkout à jour — qui garde la mesure de même : les
   répertoires, le sudo et l'unité de cette version du harnais (les outils de l'agent n'arrivent pas
   autrement) ; puis la relance du superviseur :
   - **joué par le superviseur** (sudo pose `SUDO_USER=lcars-probe` ; sur macOS, le superviseur passe
     `LCARS_PROBE_PAR_SUPERVISEUR=1`), la pose est jouée en `LCARS_PROBE_RELANCE=differee` : une unité
     changée est rechargée (`daemon-reload`), le superviseur n'est pas relancé. Le relancer de là
     tuerait update avec lui (l'unité tue son groupe de contrôle, où update tourne), et l'ordre
     perdrait son résultat, qui ne vit qu'en mémoire. **Le superviseur se relance lui-même** : quand
     l'appel au deck qui porte ce résultat a reçu son `200`, et qu'aucun autre résultat n'est dû, il
     sort ; `Restart=always` le relance, sur le code et l'unité à jour. Un update en échec ne le
     relance pas ;
   - **joué à la main**, la pose est jouée en `LCARS_PROBE_RELANCE=toujours` : elle relance le
     superviseur, son unité changée ou non. Sur une machine où il n'est pas posé (pas d'unité), update
     n'en pose pas un.

La même garde est dans les trois scripts, pas seulement dans le traitement des ordres : c'est ce qui
protège une mesure d'un geste joué à la main en root. `probe_pose.sh` et `probe_superviseur_pose.sh`
la tiennent à chaque pose, qu'elle relance son unité ou non — une pose qui réécrit l'état d'une probe
en pleine mesure n'est pas sans effet. Aucune option ne la force : lever la mesure reste le geste de l'agent. Une probe neuve n'a pas d'état
de mesure : sa première pose passe.

## L'état « mesure en cours »

Déclaré par l'agent, jamais deviné : le fichier `/var/lib/lcars-probe/mesure/en-cours` existe, ou
non. Le geste est local, sans réseau ni jeton, sous le compte de l'agent :

```
python3 <checkout>/probe/superviseur/superviseur.py mesure pose <raison…>
python3 <checkout>/probe/superviseur/superviseur.py mesure leve
python3 <checkout>/probe/superviseur/superviseur.py mesure etat
```

Le répertoire est `2770 lcars-probe:lcars-agent`. L'état survit à un reboot : c'est à l'agent de le
lever (le message de reprise lui dit que ses tâches détachées sont mortes). L'humain garde ssh en
recours (D6). L'outil `mesure` de l'agent (ci-dessous) est ce même geste, joué par le superviseur.

## Le courrier

La boîte, à son chemin fixé (`~/boite_a_agents` du compte de l'agent, que le Syncthing de la probe
tient : « Syncthing », ci-dessous), et le veilleur qui réveille l'agent quand un courrier y arrive :
`probe/README.md`, « Le courrier », dit la convention et le pourquoi. Ce qui est de ce programme :

```
python3 <checkout>/probe/superviseur/superviseur.py courrier etat [--nom <nom>]
python3 <checkout>/probe/superviseur/superviseur.py courrier veille <nom> <turn.flag>    # le lanceur de l'agent
python3 <checkout>/probe/superviseur/superviseur.py courrier regler <nom> <turn.flag>    # le lanceur de l'agent
python3 <checkout>/probe/superviseur/superviseur.py courrier passe <nom> <turn.flag>     # un seul passage
```

- **La boîte n'a rien à déclarer** : son chemin est celui du harnais, `boite_a_agents` sous le home du
  compte de l'agent (`/home/lcars-agent` sous Linux ; le home de l'humain sur un Mac et sous Windows),
  et le veilleur surveille `<boîte>/courrier/<nom>/` dès qu'il tourne. `courrier declare` et
  `courrier leve` sont retirés depuis #572. `etat` dit la boîte, le dossier, ce qui y est (`presents`,
  `lisible`) et ce que le veilleur en a signalé ; le nom de la probe vient de `LCARS_PROBE_NOM`, que
  le lanceur exporte à l'agent, ou de `--nom`.
- **Le veilleur** (`veille`) est lancé par `probe/bin/probe_launch.sh`, sous le compte de l'agent,
  jamais par le service : un passage toutes les `COURRIER_PERIODE_S` (30 s), jusqu'à ce que son entrée
  (le tube que le lanceur tient) se ferme. La boîte pas encore créée (Syncthing ne l'a pas encore
  posée), il ne signale rien et le journal le dit ; à la première lecture de la boîte, les courriers
  déjà là sont notés signalés. Il écrit `etat.json` (les courriers signalés, le jeton en attente,
  `0644`) dans `/var/lib/lcars-probe/courrier/` (`2770 lcars-probe:lcars-agent`) quand il change, et
  `~/turn.flag` quand un courrier arrive, par un temporaire renommé. Il porte aussi le réveil de
  Syncthing (« Syncthing », ci-dessous), par le même jeton. `regler` est le geste du lanceur avant
  d'écrire `turn.flag` : le jeton en attente réglé d'après `turn.flag.seen` (celui du courrier, et
  celui de Syncthing). Le veilleur et `regler` n'écrivent pas l'état en même temps (le verrou
  `courrier/verrou` : flock, `msvcrt.locking` sous Windows).
- **`describe` et `/info`** portent `courrier` : `surveille: true`, `boite`, `dossier`
  (`<boîte>/courrier/<nom>`), `veilleur`, `boite_absente` tant qu'elle n'existe pas, et ce que l'état
  du veilleur dit de ce dossier : `signales`, `en_attente`, `dernier_reveil`. Le service ne lit que
  `etat.json`, jamais la boîte : sous Linux, elle appartient à l'agent.

Ce n'est pas une boucle du service : le superviseur ne fait rien de plus pour le courrier qu'une
lecture d'un petit fichier par description (« Il ne pèse rien »).

## Syncthing : l'appareil, sa santé, et les pairs que le deck donne

Le Syncthing de la probe tourne sous le compte de l'agent (`probe/bin/probe_syncthing.py`, `tenir` ;
`probe/README.md`, « Syncthing ») et ne parle pas au deck : le superviseur le fait pour lui, par trois
fichiers de `/var/lib/lcars-probe/syncthing/` (`2770 lcars-probe:lcars-agent`, posé par
`probe_superviseur_pose.sh` ; sur un Mac et sous Windows, `.lcars-probe/syncthing` du home du compte),
chacun écrit d'un coup en `0644` :

- `appareil.json`, écrit par le `tenir` de l'agent : l'ID de l'appareil, son nom (`probe-<nom>`), la
  version, la boîte, le dossier et les pairs appliqués. **`describe` et `/info` en portent
  `syncthing`** (l'appareil, la version, la boîte, le dossier, les noms des pairs, `decouverte_globale`,
  `relais`, `mise_a_jour_auto`) — ou `{"absent": …}` tant que Syncthing ne l'a pas écrit. Cette
  description part au deck à chaque appel : c'est par elle que la fleet connaît l'appareil ;
- `sante.json`, écrit par le `tenir` à chaque mesure (toutes les 30 s) : **la santé** de Syncthing —
  ce qui marche, pas ce qui est configuré (`probe/README.md`, « La santé » : les sept états, leurs
  seuils, le contrat des champs). **`describe` et `/info` la portent sous `syncthing.sante`**, à côté
  de `syncthing.appareil`, qui reste à sa place et garde sa forme (le runtime la lit,
  `Fleet.Probe.Syncthing.device_of`). Le superviseur la relit **bornée**, champ par champ — l'état
  parmi les sept, la raison à 400 caractères, 3 messages d'erreur de 200 caractères, les nombres
  entiers et positifs —, sous 2 Kio : elle vient d'un autre compte. Une santé dont la dernière mesure
  a plus de **180 s** est rendue `muet` (« aucune mesure depuis … »), depuis cette mesure : le `tenir`
  ne mesure plus, arrêté ou bloqué. Absente ou illisible, `syncthing.sante` est `{"absent": …}`,
  jamais une santé. Elle voyage par la description, comme l'appareil : aucun appel, aucun canal de
  plus. `courrier etat` la donne aussi à l'agent (`syncthing`), à côté de sa boîte. Elle porte **la
  reprise** (`syncthing.sante.reprise`, relue bornée, même quand la santé n'est plus mesurée) : la
  dernière relance automatique (son moment, sa cause), les relances de l'heure sur la borne (3), la
  relance différée par une mesure, la borne atteinte, le réveil que l'incident demande, le dernier
  réveil que le veilleur a écrit (lu dans son état, `courrier/etat.json`) et le dernier geste de
  secours de l'agent (`probe/README.md`, « La reprise ») ;
- `pairs.json`, écrit par le superviseur : chaque réponse du deck porte `syncthing`, `{"dossier": <ID
  ou null>, "pairs": [{"nom", "appareil"}…]}` — les autres probes de la fleet et les appareils que
  l'humain déclare (`Fleet.Probe.Syncthing`, côté runtime). Le superviseur le range : les pairs
  **s'ajoutent** à ceux déjà rangés (une probe muette, que le deck oublie après 150 s, reste un pair ;
  un nom sous un autre ID remplace l'ancien), un dossier nul garde celui qui était rangé, l'appareil
  de cette probe n'est jamais son propre pair, un ID qui n'a pas la forme d'un appareil Syncthing est
  écarté. Le fichier n'est écrit que s'il change, et le journal a une ligne quand il change. Le
  `tenir` de l'agent le relit toutes les 30 s, et relance Syncthing sur la configuration récrite.

Ni la configuration de Syncthing ni sa clé d'API ne sont lues ici : c'est le `tenir`, sous le compte
de l'agent, qui interroge l'API de Syncthing (la clé ne part que dans l'en-tête `X-API-Key`, vers
l'adresse de bouclage, et n'apparaît ni dans un argv, ni dans un autre fichier, ni dans un journal, ni
dans `/info`, ni dans la description). Ce n'est pas un appel de plus : l'appareil et la santé voyagent
dans la description, les pairs dans la réponse à l'appel qui part de toute façon.

**La reprise n'est pas ici** (`probe/README.md`, « La reprise ») : sous Linux, ce service tourne sous
`lcars-probe`, qui ne peut ni relancer `lcars-syncthing` (une unité sous `lcars-agent`) ni écrire
`~/turn.flag` de l'agent sans un privilège de plus, qu'il n'a pas. La relance automatique est jouée
par le `tenir`, sous le compte de l'agent, qui tient Syncthing ; le `tenir` figé est repris par son
gardien, du même compte ; le réveil de l'agent passe par le veilleur du courrier (ci-dessus), sous le
compte de l'agent : la reprise le demande dans la santé (`reprise.incident.reveil`), le veilleur
l'écrit dans `turn.flag` par le même protocole de jeton que le courrier — jamais par-dessus un jeton
non remis, son jeton en attente gardé dans `etat.json` (`syncthing`) et réglé par `courrier regler`
avant que le lanceur n'écrive le sien. Un par incident, puis un « rétabli » à la première santé saine.
Des fichiers que Syncthing ne tire pas ont le leur, à part (`reprise.blocage`) : un seul réveil, et un
« rétabli » quand la reprise dit le blocage fini, pas à une santé saine entre deux essais. La santé
plus mesurée depuis `SYNCTHING_MUETTE_S` puis 5 min réveille aussi. Ce service ne fait que
lire : la santé, la reprise, l'état du veilleur.

## Les outils de l'agent

D12 : la forge se lit librement, et l'agent ne l'écrit pas. Il n'a pas de jeton à lui, n'en demande
pas, et n'écrit rien à la forge — ni `git push`, ni appel d'API qui écrit : ce qu'il produit remonte
par la boîte (`probe/README.md`, « Le courrier »). Il la lit lui-même sans jeton quand il en a besoin (`git ls-remote`, `clone`,
`fetch` d'un dépôt public — celui du harnais l'est, D14 —, requête HTTP `GET`), décision du
capitaine du 29/11 ; un dépôt privé ne se lit pas sans jeton, et rend `404`. Le superviseur lui sert quatre outils MCP, ceux que son profil autorise (`mcp__probe__*`,
`probe/agent/cap-profile.json`), la voie ordinaire, lecture comprise :

| Outil | Ce qu'il fait |
|---|---|
| `lire_depot` | `{depot: "<propriétaire>/<dépôt>", branche \| sha, dossier?}` : le superviseur lit la forge dans un miroir (`git fetch` de la branche, ou du sha complet), puis le pont le clone ou le met à jour dans `~/work/<dossier>` (défaut : le nom du dépôt) et détache la tête sur le sha, qu'il rend. Le résultat dit sa `source` : `forge`, ou `miroir_local` (un sha déjà dans le miroir : un commit ne change pas). Refus nommés : `depot_inconnu`, `branche_inconnue`, `sha_inconnu`, `sha_invalide` (un préfixe ne se demande pas à la forge), `ref_manquante`, `hors_espace`, `dossier_occupe`, `checkout_refuse` (une modification locale en conflit : rien n'est perdu), `forge_injoignable` (la forge muette : une connexion TCP neuve qui échoue en 3 s, `FORGE_CONNECT_S`, ou un `git` qui ne la joint pas)… |
| `forge_joignable` | `{remesurer?}` : la connexion TCP de `describe` (gardée 15 min), avec `mesure_a`, `mesure_a_iso` et `mesure_il_y_a_s` |
| `mesure` | `{action: pose \| leve \| etat, raison?}` : le geste de `superviseur.py mesure`, sans autre sémantique |
| `environnement` | `{depot, action?: construire \| etat \| supprimer, sha \| branche, nom?}` : l'environnement de référence d'un projet (ci-dessous). `construire` lit la forge dans le miroir et la déclaration au sha, puis le pont joue la commande du projet et enregistre l'empreinte ; `etat` relit les empreintes et les écarts ; `supprimer` retire un environnement nommé. Refus nommés : `sans_declaration`, `declaration_invalide`, `construction_echec` (avec le code et la fin du journal), `empreinte_illisible`, `construction_en_cours`, `reference_protegee`, `environnement_inconnu`, `nom_invalide`, et ceux de `lire_depot` |

**Le serveur et le pont.** Le serveur est le process du superviseur : un fil bloqué dans `accept` sur
`/var/lib/lcars-probe/outils/outils.sock`, une ligne JSON-RPC par connexion (le cadrage de
`runtime/bin/fleet_mcp_stdio_bridge.py`). Le pont, `superviseur.py outils`, est lancé par `claude`
sous le compte de l'agent (`~/.mcp-fleet.json`, par le lien `~/.lcars/superviseur.py` que pose
`probe_launch.sh`) : il parle MCP sur stdio et relaie chaque appel. Il ne porte aucun catalogue ; il
joue deux gestes de son côté, parce que le compte du superviseur n'a pas la main sur l'espace de
l'agent : la construction d'un environnement de référence (ci-dessous), et le clone du miroir dans
`~/work` (`git
clone --no-local` : aucun lien dur vers le miroir,
chaque fichier appartient à l'agent ; ce dépôt d'un autre compte est ouvert par l'`upload-pack` du
transport local, qui ne reçoit pas la config du git parent : l'exception `safe.directory` est donnée à
cet upload-pack seul, et les clones de `~/work` gardent le contrôle de propriété de git). Le sudo du
superviseur n'est pas élargi.

**La forge** est celle du remote `origin` du checkout : `http://<siège>:10010/fleet/lcars-fleet.git`
donne `http://<siège>:10010`, et un dépôt `<base>/<propriétaire>/<dépôt>.git`. Le jeton de la probe
part en en-tête HTTP (`http.extraHeader`, par l'environnement de git). Le miroir est
`/var/lib/lcars-probe/miroirs/<propriétaire>/<dépôt>.git` ; le `origin` du clone de l'agent est ce
miroir, que l'agent lit et ne peut pas écrire : rien ne repart vers la forge. git hérite du groupe de
contrôle du superviseur (`MemoryMax=256M`) et tourne sous les mêmes
bornes que lui (`GIT_SOBRE` : un seul fil, un cache de deltas de 16 Mio) ; tué faute de mémoire, l'outil
le dit (`memoire`).

## L'environnement de référence d'un projet

D31 : un projet déclare, **s'il le veut**, comment construire son environnement de référence ; l'outil
`environnement` le construit ou le réaligne à un sha ; un essai A/B se fait dans un environnement
nommé, à part, et l'environnement par défaut reste la référence ; `describe` et `/info` en donnent
l'empreinte et l'écart. La probe reprend ce que le projet a — sa commande — et n'invente rien.

**La déclaration** est le fichier `.lcars/probe-environnement.json` du dépôt du projet, lu **au sha
demandé** (dans le miroir de la probe, `git cat-file`). Un dépôt qui ne le porte pas à ce sha est
refusé, `cause: sans_declaration`, et rien ne change pour lui : rien n'est créé sur la probe, et
`describe` ne porte rien pour ce projet. Sa forme :

```json
{
  "schema": 1,
  "commande": ["bash", ".gitea/scripts/run-als-tests.sh", "bench/tests"],
  "variables": {"ALS_CI_WORK_DIR": "{racine}"},
  "environnement": "{racine}/venv-py3.11",
  "empreinte": {"lecteur": "python"},
  "delai_s": 3600
}
```

| Clé | Ce qu'elle dit |
|---|---|
| `schema` | `1` |
| `commande` | l'argv de la commande du projet qui construit **ou réaligne** l'environnement ; jouée dans une copie du dépôt au sha (son répertoire courant), sous le compte de l'agent, avec l'environnement du pont plus `variables` ; sa sortie va dans `construction.log`. Elle doit rendre l'environnement identique à ce que le sha exige quand elle est rejouée sur un environnement déjà là (un `uv pip sync`, pas un `pip install`) : c'est ce que « réaligner » veut dire |
| `variables` | `{NOM: valeur}`, optionnel : comment la commande reçoit l'emplacement de l'environnement |
| `environnement` | où l'environnement vit : un chemin sous `{racine}` ou `{source}`, sans `..` |
| `empreinte` | comment lire l'empreinte, optionnel (défaut `{"lecteur": "python"}`) : `{"lecteur": "python"}` lit un virtualenv dans ses fichiers — l'interpréteur de `pyvenv.cfg`, chaque paquet de `lib/python*/site-packages/*.dist-info` (et `*.egg-info`), rien n'est exécuté ; `{"commande": [argv], "interpreteur": [argv]?}` joue une commande du projet qui imprime une ligne `nom==version` par paquet (la forme de `pip freeze`, `nom @ url` lu aussi), et, si elle est donnée, une commande dont la première ligne est l'interpréteur — l'une et l'autre bornées à 30 s, jouées par le pont après la construction, puis par le superviseur, **sous son compte** (`lcars-probe`), pour `describe`, `/info` et `etat` : un chemin absolu vaut mieux qu'un outil que seul le `PATH` de l'agent connaît. `temoins`, optionnel : les chemins (motifs glob, relatifs à l'environnement) dont le stat dit qu'il a changé — défaut `pyvenv.cfg` et `lib/python*/site-packages` (lecteur `python`), `bin` (lecteur `commande`) |
| `delai_s` | la borne de la commande, en secondes (défaut 3600, au plus 21600) ; au-delà, elle est tuée avec tout ce qu'elle a lancé |

Les **gabarits**, remplacés dans `commande`, `variables` et `environnement` : `{racine}`, le répertoire
que la probe donne à cet environnement, et `{source}`, la copie du dépôt au sha ; dans
`empreinte.commande` et `empreinte.interpreteur`, `{environnement}` aussi. Un environnement nommé
reçoit une autre `{racine}` : c'est ainsi que la commande apprend où le construire. Une clé inconnue,
un argv vide, un chemin hors des gabarits sont refusés (`declaration_invalide`, avec ce qui ne va pas).

**Le cas d'als-app.** Sa commande `## Test` (`.gitea/scripts/run-als-tests.sh`) crée
`$ALS_CI_WORK_DIR/venv-py3.11`, le synchronise sur `ci-requirements.txt` (`uv pip sync`), puis joue
pytest : la déclaration ci-dessus l'exprime — `{racine}` en `ALS_CI_WORK_DIR`, un environnement nommé
étant un autre `ALS_CI_WORK_DIR`, et `bench/tests` en argument pour réduire la suite, que la commande
joue faute d'un mode « environnement seul ». Un tel mode (un argument qui s'arrête après `uv pip
sync`) rendrait la construction plus courte ; il est à als-app, pas à la probe. La déclaration
elle-même est à écrire par als-app.

**Sur la probe**, chaque environnement vit sous
`/var/lib/lcars-probe/environnements/<propriétaire>/<dépôt>/<nom>/` (`2770 lcars-probe:lcars-agent`,
posé par `probe_superviseur_pose.sh`) : `<nom>` vaut `reference` pour l'environnement par défaut, ou le
nom (`[a-z0-9-]`, 32 au plus) d'un environnement d'A/B. Dedans : `source/` (la copie du dépôt, clonée
du miroir, la tête détachée sur le sha, ses fichiers suivis remis à ce sha), `racine/`,
`construction.log` (la dernière construction), et `etat.json` — **la référence enregistrée** : le sha,
la commande et les variables résolues, de quoi relire l'empreinte, et l'empreinte lue juste après la
construction. Elle n'est écrite que quand la commande a réussi et que l'empreinte se lit : une
construction en échec (`construction_echec`) la laisse telle quelle. Le pont construit sous le compte
de l'agent (umask `022`, répertoires `0755`) ; le superviseur lit sous le compte des autres. Une
construction à la fois par environnement (`construction_en_cours`). La référence ne se supprime pas
(`reference_protegee`) : elle se réaligne.

**Ce que l'outil rend** : `environnement` (le chemin), `variables` (résolues : celles avec lesquelles
lancer une mesure), `racine`, `source`, `empreinte` (`condense` — 16 chiffres hexadécimaux qui changent
avec l'interpréteur ou un paquet —, `interpreteur`, `paquets`, `paquets_lus`), `geste` (`construit`,
ou `realigne` quand une référence existait), `ecart_avant` au réalignement (ce qu'il a défait),
`ecart_a_la_reference` pour un environnement nommé, `duree_s`, `journal` et `journal_fin`. `etat`
rend, pour chaque environnement du dépôt, l'empreinte enregistrée, l'empreinte lue maintenant, l'écart
de l'une à l'autre, et l'écart à la référence d'un environnement nommé.

**L'écart** : `{"aucun", "n", "paquets": {<nom>: {"reference": <version>, "lu": <version>}}}` — une
version `null` est un paquet absent de ce côté —, `interpreteur` quand il diffère, `tronque` au-delà de
20 paquets nommés. Les noms de paquets sont sous leur forme normale (`Typing_Extensions` →
`typing-extensions`).

**Sur un Mac** (N3, § Sur macOS ci-dessous), les environnements vivent sous
`~/.lcars-probe/environnements/` (le même code : `Machine.path`), et l'agent, le superviseur et la
commande du projet sont un seul compte, celui de l'humain.

## Le rôle master et son dépôt

Une seule probe du LAN porte le **rôle master** et sert à toutes les autres un **dépôt HTTP de
fichiers** : la matière lourde des bancs (brutes, binaires, résultats volumineux) — la boîte Syncthing
ne porte que le courrier, les rapports, et l'URL et le sha de ce qui est déposé (décision de l'humain du
20/12 ; `probe/agent/system-prompt.md`, « Le dépôt du master »). Le master est une probe Linux ou macOS,
jamais Windows. Le serveur est celui de `/info`, dans le superviseur, en Python sans dépendance : pas
de serveur tiers, pas d'authentification (le LAN est de confiance, D8), pas de catalogue ni de
rétention. Le ménage du dépôt est à l'agent du master, sur son disque, jamais par HTTP.

**Le geste**, sous le compte de l'agent :

```
superviseur.py master pose [--lecture <nom>=<chemin>]…   le rôle posé ; chaque --lecture sert en
                                                         lecture seule un dossier de la machine
superviseur.py master leve                               le rôle retiré : rien n'est plus servi,
                                                         rien n'est effacé
superviseur.py master etat                               le rôle, et le master de la fleet (JSON)
```

Le rôle est le fichier `/var/lib/lcars-probe/master/role` (sur un Mac, `~/.lcars-probe/master/role`) :
son existence décide, son contenu dit depuis quand et les dossiers en lecture seule (la liste entière :
une repose la remplace). La pose est **refusée** sans rien changer (sortie 3, la cause nommée) :
`windows` sous Windows ; `autre_master` quand le master de la fleet que le deck a dit en dernier est
une autre probe (ou qu'une autre le déclare aussi) ; `decouverte_impossible` quand le deck n'a rien dit
(le superviseur ne tourne pas, le deck ne répond pas) — l'unicité ne se vérifierait pas ;
`depot_absent` sans le répertoire du dépôt ; `lecture_invalide`, `lecture_absente`, `lecture_secret`
pour un dossier en lecture seule qui n'est pas un répertoire absolu, ou qui mène à un secret. Poser le
rôle ne déclare aucune mesure et ne protège l'agent d'aucun ordre.

**La découverte passe par le deck**, pour toutes les probes, Windows compris (qui n'a pas de mDNS) :
la description de chaque appel porte `master` — le rôle, et pour un master l'URL de son dépôt,
`http://<adresse>:<port>/depot/`, où l'adresse est celle de la machine sur sa route vers le deck (celle
que `ssh.adresse` donne au siège) ; le runtime élit le master parmi les probes de **sa liste** qui le
déclarent (`Fleet.Probe.Master` : la pose la plus ancienne, puis le nom) et le rend à chaque probe sous
`master` (`{"probe", "url", "autres"}` ; `probe` et `url` nuls quand aucune ne le porte). Le
superviseur le range, au changement seulement, dans `master/fleet.json` ; un appel qui ne rend rien (le
deck muet, injoignable, qui refuse, ou un runtime qui ne relaie pas le master) le remplace par
`etat: inconnu` et son `pourquoi`. `master etat`, `describe` et `/info` le disent sous `master.fleet`.
L'ensemble sur lequel l'unicité porte est donc la **liste de la fleet** que le deck sert, pas le LAN
entier : une probe d'une autre fleet ne voit pas ce master. Aucune adresse n'est écrite, ni dans le
code ni dans les prompts : le rôle change de machine par un geste.

**Ce que le master sert**, sur le port de `/info` (une probe sans le rôle n'en sert rien : `/depot`
y rend 404, un `PUT` 405 — seul `/info` répond) :

- `GET /depot/<chemin>` : un fichier, entier ou par plage (`Range`, une seule : `206`, ou `416` hors
  du fichier) ; un répertoire, sa liste en JSON — `entrees` : `nom`, `type` (`fichier`, `dossier`,
  `lien`), `taille` (d'un fichier), `date` (de modification, UTC) —, `tronque` au-delà de 1000. Un
  chemin inexistant rend `404`, jamais une liste vide. Un lien posé dans le dépôt est suivi.
- `PUT /depot/<chemin>` : un fichier neuf (`Content-Length` ou chunked). Il s'écrit sous un nom caché
  (`.depot.*.part`, jamais servi ni listé) et ne prend son nom que fini, par un `linkat` qui n'écrase
  rien : un nom n'apparaît qu'entier, un nom existant est refusé (`409 existe`), jamais remplacé.
  `X-Sha256`, quand il est donné, est vérifié (`422 sha256_different`, rien n'est gardé) ; l'accusé
  `201` rend toujours le sha256 reçu (`sha256`, et `sha256_verifie`). Les répertoires du chemin sont
  créés, ouverts sans suivre aucun lien. `Expect: 100-continue` : le refus part avant le corps.
- Les **bornes** : la taille maximale d'un fichier (`413 trop_gros`), le quota (les fichiers réguliers
  du dépôt, sans suivre les liens : `507 quota`) et la garde disque (l'espace que le disque garde libre
  après le dépôt : `507 disque_plein`) refusent **avant d'écrire** ; en chunked, le dépôt est effacé dès
  qu'il les dépasse. Elles se règlent par la configuration de l'hôte, `/etc/lcars-probe/depot.json`
  (sur un Mac, `~/.lcars-probe/etc/depot.json` ; un fichier à part : l'enregistrement réécrit
  `superviseur.json`) — `{"fichier_max_octets": …, "quota_octets": …, "garde_disque_octets": …}` —,
  chacune à son défaut quand elle n'y est pas : 8 Gio, 16 Gio, 1 Gio. Une valeur illisible garde le
  défaut, et `ecarts` le dit. `/info` du master les annonce sous `master.depot`.
- Un **dossier de l'hôte en lecture seule** (`--lecture <nom>=<chemin>`, les brutes sur un autre
  volume) est servi sous `/depot/<nom>/`, listé à la racine du dépôt (`lecture_seule: true`), et cache
  un nom du dépôt qui serait le même ; un `PUT` qui y mènerait est refusé (`403 lecture_seule`). Le
  superviseur doit pouvoir le lire (sous Linux, le compte `lcars-probe`).
- Ni `DELETE`, ni aucune autre méthode : `405`, `Allow: GET, PUT`. Ce qui est déposé n'est ni exécuté
  ni interprété : la probe n'accepte aucun ordre entrant (D10).
- **Aucun secret n'est servi**, quel que soit le chemin ou le lien qui y mène — dans le dépôt comme
  dans un dossier en lecture seule : le chemin RÉEL de ce qui serait lu (liens résolus, puis relu sur
  le descripteur ouvert : `/proc/self/fd`, `F_GETPATH` sur un Mac) est refusé (`403 secret`) sous
  `/etc/lcars-probe`, `/etc/ssh`, `/etc/shadow`, `/etc/sudoers`, `/proc`, `/sys`, `/dev`, à travers
  `.ssh`, `.claude`, `.gnupg`, `.lcars` (l'état de l'agent : sa clé d'API Syncthing), `.aws`, `.kube`,
  `.docker`, `.password-store`, ou nommé comme une clé ou un fichier d'identifiants ; un lien dur vers
  un fichier de la configuration aussi. Sur un Mac, chaque racine compte aussi par son chemin réel
  (`/etc` y est `/private/etc`) et par celui que la machine lit (`~/.lcars-probe/etc`), et le trousseau
  de l'humain (`~/Library/Keychains`) en est une.

Le dépôt est `/var/lib/lcars-probe/depot` (`2775 lcars-probe:lcars-agent` : le superviseur y écrit,
l'agent y fait le ménage ; sur un Mac, `~/.lcars-probe/depot`) ; un lien posé à sa place le met sur un
autre volume. Le rôle et `fleet.json` sont dans `/var/lib/lcars-probe/master` (`2770`). La pose les
crée ; sous Windows, `master/` seul, pour `fleet.json`.

Ce qui n'est pas revenu du retrait de #571 : le partage sur chaque probe (un serveur par probe, aucune
adresse commune), le miroir git du master (la forge est joignable du LAN) et son repli, l'annonce
`role=master` en mDNS, et l'outil `deposer` vers une ready room.

## `describe` et `GET /info`

`describe` rend un objet JSON ; chaque mesure indisponible vaut `{"absent": "<pourquoi>"}`, jamais une
valeur inventée. Les champs : `nom`, `hote`, `materiel` (`/sys/class/dmi/id/product_name`, sinon le
modèle du device-tree du Pi), `architecture`, `os`, `memoire`, `charge`, `temperature` (les capteurs
`hwmon` **par leur nom**, et `cpu_c` pris dans `coretemp`, `k10temp`, `cpu_thermal`, `soc_thermal`,
`acpitz`), `bridage` (`vcgencmd get_throttled`, décodé), `alimentation`, `energie` (profil de plateforme,
gouverneur, préférence d'énergie), `disque`, `mesure`, `agent` (l'unité et le process
`--remote-control probe-<nom>`), `forge` (une connexion TCP au remote `origin` du checkout, refaite au
plus toutes les 15 min, l'URL sans ses identifiants), `superviseur` (port, type mDNS, commit du harnais),
`environnements` (pour chaque `<propriétaire>/<dépôt>` dont un environnement est construit sur la
probe : `reference` — son sha, sa date, son empreinte enregistrée en résumé —, `defaut` — l'empreinte
de l'environnement par défaut, lue —, `ecart` de l'un à l'autre, et `nommes`, chaque environnement
d'A/B avec son sha et le condensé de sa construction ; `{}` quand il n'y en a aucun).

Sur un Mac, les mêmes clés se lisent par les commandes de macOS, jamais par brew : `sysctl` (hôte,
modèle, noyau, mémoire, swap, charge, cœurs), `sw_vers`, `vm_stat` (la mémoire disponible : pages
libres, inactives et spéculatives), `ioreg` (le fabricant), `pmset -g batt` et `pmset -g`. Chacune est
bornée à 2 s et lancée sous la locale C. Deux champs s'y ajoutent : `charge.coeurs` (les cœurs de
performance et d'efficacité d'Apple Silicon) et `energie.veille_min`. `temperature` et `bridage` n'ont
pas de lecture connue sans root : ils sont absents, et leur raison le dit. `agent` se lit par
`launchctl print gui/<uid>/lcars-agent` (`unite` : `job`, `etat`, `pid`, `lancements`,
`derniere_sortie`, et `halt`, le fichier du HALT du lanceur) et par `ps -axww -o args=` (`claude`,
l'argv `--remote-control probe-<nom>`). La vérification sur la machine est le § 8 de
`probe/protocole.md`.

La description qui part au deck porte un champ de plus, `ssh` : où le siège joint l'agent par le
terminal de la probe (D21, M). `adresse` est l'adresse de cette machine sur sa route vers le deck,
relue à chaque appel (un `connect` UDP, qui n'envoie rien) ; `port` est `22` ; `cle_hote` est la clé
d'hôte `/etc/ssh/ssh_host_ed25519_key.pub` (type et base64), que le siège exige de reconnaître avant
de se connecter. Chacun vaut `{"absent": …}` quand il n'est pas lisible — sans `openssh-server`, pas de
clé d'hôte. Sous Windows, `cle_hote` est toujours absente, avec son motif : il n'y a pas de terminal du
deck (« Sur Windows »). Sur un Mac, `ssh` porte deux champs de plus : `systeme`, qui vaut `Darwin` —
le marqueur qui dit au siège que l'agent vit sous le compte de l'humain —, et `compte`, le nom de ce
compte (passwd), sous lequel le siège s'y connecte ; `cle_hote` y est absente tant que la Session à
distance (Remote Login) de macOS n'a jamais été ouverte (« Sur macOS »). Sous Linux, `ssh` reste
`{adresse, port, cle_hote}` : le compte y est un nom du siège. `GET /info` ne le porte pas : il ne
connaît pas le deck.

`master` dit le rôle de la probe et le master de la fleet (« Le rôle master et son dépôt ») : `role`,
et pour un master `depuis`, `url`, `depot` (ses bornes) et `lecture_seule` ; `fleet`, ce que le deck a
dit en dernier du master de la fleet ; sous Windows, `pose` absent, avec son motif. La forme réduite
d'une description trop grosse le garde.

Le serveur du superviseur sert `GET /info` sur le port `10090`, sans authentification
(D8), IPv6 et IPv4, en HTTP/1.1 ; une même description sert 5 s. Sur une probe qui ne porte pas le
rôle master, toute autre route rend 404, toute autre méthode 405 : la probe n'accepte aucun ordre
entrant (D10) ; sur le master, le dépôt s'y ajoute (`GET` et `PUT /depot/…`). Ni `describe` ni `/info`
ne lisent le jeton ni un fichier d'identifiants ; `describe` lit le deck de la configuration pour
l'URL du dépôt d'un master.

## Il ne pèse rien

- Aucune boucle de sondage : l'attente est l'appel au deck, bloqué dans `recv`. `/info`, les outils et
  l'annonce sont passifs : `/info` dort dans `select` sans délai, le serveur des outils dans `accept`,
  et l'annonce est la déclaration `/etc/avahi/services/lcars-probe.service`, qu'avahi-daemon publie
  (`_lcars-probe._tcp`, D9), sans processus du superviseur.
- `Nice=19`, `IOSchedulingClass=idle`, `MemoryMax=256M`, `MemorySwapMax=0` : l'inverse de l'agent, qui
  garde une priorité normale (`probe/README.md`, § La vie de l'agent). Le plafond de mémoire est celui
  du `git` des outils, compté dans le groupe de contrôle de l'unité ; hors lecture d'un dépôt, le
  superviseur reste le python seul.
- Un cycle sans changement d'état n'écrit aucun fichier, hors les miroirs qu'un appel de `lire_depot`
  remplit : `master/fleet.json` ne s'écrit que quand ce que le deck dit du master change ; le journal n'a une ligne qu'à un changement d'état, à un ordre exécuté ou à un appel
  d'outil. Python tourne en `-I -B` : pas de `__pycache__`.
- Le courrier ne lui ajoute aucune boucle : la description lit l'état que le
  veilleur de l'agent écrit (« Le courrier ») ; le veilleur, qui fait un passage toutes les 30 s, est un
  process de l'agent, pas du superviseur.
- L'empreinte d'un environnement de référence n'est pas relue à chaque cycle : le cycle reprend la
  dernière lue tant que sa signature — le stat de l'environnement et de ses témoins, et celui de son
  `etat.json` — n'a pas bougé (un paquet installé, retiré ou changé de version renomme son répertoire
  de métadonnées, donc touche `site-packages`). `/info` la relit quand son cache (5 s) est passé, et
  `describe` en ligne de commande à chaque appel. Rien de cela n'écrit un fichier.

## Sur macOS

Le superviseur d'un Mac est le même programme : sous Darwin (`uname -s`), seul change ce que macOS n'a
pas — systemd, avahi, `/proc`, root et un compte système. Le choix du capitaine (24/11) : il tourne
**sous le compte de l'humain**, dans sa session, comme l'agent (`probe/README.md`, « Sur macOS »), et le
jeton forge vit dans ce compte ; la séparation du jeton et de l'agent que D12 pose sous Linux ne s'y
applique pas (« c'est des machines de tests ») — le reste de D12 tient : l'agent n'écrit à la forge
que par les outils, et ce jeton n'est pas le sien. Session fermée, le Mac quitte le deck : c'est accepté. `<humain>` est le compte
qui pose, `<uid>` son `id -u`, `~` son home : rien de cela n'est écrit dans le code, tout vient de la
machine.

| Quoi | Linux | macOS |
|---|---|---|
| compte | `lcars-probe`, compte système | celui de l'humain, aucun compte créé |
| configuration | `/etc/lcars-probe/` (`superviseur.json`, `token`, `enrollment.json`) | `~/.lcars-probe/etc/` (`0700`, ses fichiers `0600`) |
| état | `/var/lib/lcars-probe/` (`mesure/`, `courrier/`, `syncthing/`, et les outils de l'agent : `outils/`, `miroirs/`, `environnements/`) | `~/.lcars-probe/` (les mêmes) |
| service | `lcars-probe.service` | LaunchAgent `lcars-probe`, `~/Library/LaunchAgents/lcars-probe.plist`, domaine `gui/<uid>` |
| journal | journald | `~/.lcars-probe/log/superviseur.log` |
| ordres | `sudo -n /usr/bin/systemctl … lcars-agent.service` | `launchctl … gui/<uid>/lcars-agent`, sans sudo |
| annonce | la déclaration `/etc/avahi/services/lcars-probe.service` | un `dns-sd -R` que le superviseur garde ouvert |

Le programme ne nomme que les chemins de Linux : `Machine.path` les lit sous le home de l'humain
(`MAC_CHEMINS`), si bien que la mesure, le courrier, la configuration et les outils de l'agent
sont le code de Linux. Ce home est celui du compte (`passwd`), pas `$HOME` : le pont des outils
(`superviseur.py outils`) est lancé par `claude` sous le HOME de l'agent — celui du compte depuis le
29/11 (`probe/README.md`, « L'agent partage la configuration et le login Claude du compte ») —, et
joint la socket et les miroirs sous le même home que le superviseur, sans dépendre de l'environnement où
claude le lance. Le HALT du lanceur que `status` lit est `~/.lcars/state/halt` de ce home.

**La pose**, sous le compte de l'humain, sans sudo (en root, elle refuse), après celle de l'agent (elle
refuse sans son LaunchAgent) :

```
<checkout>/probe/superviseur/probe_superviseur_pose.sh <nom>
<checkout>/probe/superviseur/probe_superviseur_pose.sh --unit <nom>     # imprime le LaunchAgent
```

Elle crée `~/.lcars-probe` et ses répertoires (ceux de Linux, outils de l'agent compris), `etc/superviseur.json` vide s'il n'existe pas (jamais
réécrit : le jeton et la configuration se tirent de l'enregistrement par code, § 13 du protocole), puis
le LaunchAgent, validé par `plutil -lint` et chargé (`launchctl enable`, `bootstrap gui/<uid>`). Rejouée,
elle ne casse rien ; un LaunchAgent changé est rechargé (`bootout` puis `bootstrap`). Le LaunchAgent
lance `/usr/bin/python3 -I -B superviseur.py run <nom> --port 10090` — le python d'Apple, brew n'étant
pas un prérequis du superviseur —, `KeepAlive` (relancé toujours, `ThrottleInterval` 10), et le fait
passer après tout : `ProcessType` `Background`, `Nice` 19, `LowPriorityIO` — l'inverse de l'agent,
`Interactive`. Le code du superviseur s'en tient à la syntaxe de Python 3.9 (le python d'Apple est
3.9.6 sur macbenth). Prérequis : les outils de ligne de commande de Xcode, qui portent
`/usr/bin/python3` et le `git` de l'update.

**Les ordres** — les commandes `launchctl` de `probe/README.md`, « Le pilotage » :

| Verbe | macOS |
|---|---|
| `start` | `launchctl kickstart gui/<uid>/lcars-agent` ; déchargé, `launchctl bootstrap gui/<uid> ~/Library/LaunchAgents/lcars-agent.plist` |
| `stop` | `launchctl kill TERM gui/<uid>/lcars-agent` (le lanceur sort en 0, non relancé) ; un agent déjà arrêté ou déchargé : fait |
| `restart` | `launchctl kickstart -k gui/<uid>/lcars-agent` ; déchargé, `bootstrap` |
| `status` | `launchctl print gui/<uid>/lcars-agent`, le HALT du lanceur, le process `--remote-control probe-<nom>` (`ps`), l'état de mesure ; le HOME de claude (`ps -E -axww -o pid=,command=`, l'environnement des process du compte, dont rien d'autre n'est recopié) et la fin de `~/.lcars/log/agent.log` (« Les ordres ») |
| `update` | `probe_update.sh <nom>` sans sudo, avec `LCARS_PROBE_PAR_SUPERVISEUR=1` : les gestes de Linux (« L'ordre update »), le geste 3 étant `launchctl kickstart -k gui/<uid>/lcars-agent` |

**Le fetch de l'update demande l'accès « Réseau local » du bash de brew.** `probe_update.sh` est lancé
par le `bash` du PATH du LaunchAgent, celui de brew, et macOS prête au `git` de son fetch l'accès
« Réseau local » de ce bash : refusé, le fetch échoue comme devant une forge éteinte, alors que le
superviseur, Python, joint la forge (mesuré sur macbenth, 28 et 29/11). L'humain l'accorde une fois :
Réglages Système → Confidentialité et sécurité → Réseau local → bash, autorisé. `probe.sh` le vérifie
à la pose, dans le contexte de l'update (`probe/README.md`, « L'accès Réseau local »). S'il manque
malgré tout, **le résultat de l'ordre dit la cause** : sous Darwin, un fetch en échec interroge la
forge par le curl de macOS (`/usr/bin/curl`, qui la joint sans cet accès), et sa ligne d'échec dit :

- la forge répond (HTTP 2xx) : macOS refuse l'accès « Réseau local » au bash de la probe, nommé par
  son chemin (`$BASH`), avec le geste ;
- sinon, ou d'un remote qui n'est pas http(s) : les deux causes possibles — la forge ne répond pas, ou
  l'accès refusé —, avec le même geste.

Le geste de l'update ne change pas : le fetch en échec arrête tout, ni reset, ni pose, ni relance.
Sous Linux et Windows, la ligne d'échec est celle d'avant.

Le refus pendant une mesure est celui de Linux, mot pour mot, et la garde des scripts lit
`~/.lcars-probe/mesure/en-cours`. Après un update fait, le superviseur se relance lui-même de même :
il sort, le résultat rendu, et `KeepAlive` le relance. launchd ne relit pas un LaunchAgent chargé :
celui que la pose a changé depuis le démarrage du superviseur (elle l'écrit sans le recharger, en
`differee`) est rechargé, `bootout` puis `bootstrap`, par une commande que le superviseur lance hors de
sa session avant de sortir. Joué à la main, update relance le superviseur par la pose
(`launchctl kickstart -k gui/<uid>/lcars-probe`, ou `bootout` puis `bootstrap` quand son LaunchAgent a
changé).

**L'annonce** est un `dns-sd -R "lcars-probe <nom> sur <hôte>" _lcars-probe._tcp local 10090
name=<nom> path=/info`. Rien ne la sonde : elle est revue au début de chaque appel au deck, et `dns-sd`
n'est relancé que s'il est mort ; le journal en a une ligne par changement. `dns-sd` est un fils du superviseur : launchd l'arrête avec lui.

**Ce qui est absent sur un Mac**, et n'y est pas reconstruit :

- **la borne de mémoire** : launchd n'a pas l'équivalent de `MemoryMax=256M`, qui borne le `git` des
  outils sous Linux ;
- **le groupe `video`** et `vcgencmd` : propres au Raspberry Pi ;
- **journald** : le journal est un fichier, que rien ne fait tourner ; il n'a une ligne qu'à un
  changement d'état ;
- **`temperature` et `bridage`** : aucune lecture connue sans root (ci-dessus, `describe`).

Le terminal du deck (M) y est **présent, sous le compte de l'humain** : `ssh` déclare la clé d'hôte
lue sur le Mac (`/etc/ssh/ssh_host_ed25519_key.pub`), ou son absence avec sa cause — la Session à
distance (Remote Login) de macOS jamais ouverte, un geste de l'humain, administrateur —, `systeme`
(`Darwin`, posé quoi que rendent la clé et le compte) et `compte`, le nom du compte qui fait tourner le
superviseur et l'agent (absent, avec sa cause, si l'uid n'a pas de nom). La clé du siège y est posée
par `probe.sh` dans l'`authorized_keys` de ce compte, derrière la seule attache du tmux de l'agent
(`probe/README.md`, « Sur macOS », « L'installation d'un seul geste »).

La pose est jouée par `probe.sh` (`probe/README.md`, « Sur macOS ») : le préfixe de brew lui est
passé (`LCARS_PROBE_BREW`) ; sans lui, elle prend celui du brew du PATH — rejouée par `update`, celui
que ce LaunchAgent met en tête du PATH —, sinon `/opt/homebrew`.

## Sur Windows

Le superviseur de Windows est le même programme, joué par le Python de Windows (`py -3`, natif — l'agent
de W1 vit sous Git Bash, le superviseur sous Python) : sous Windows (`platform.system()`), seul change
ce que Windows n'a pas — systemd, avahi et `dns-sd`, `/proc`, `AF_UNIX` dans Python, root et un compte
système. Comme sur un Mac (le choix du capitaine, même raison), il tourne **sous le compte de
l'humain**, dans sa session, **sans élévation** — un administrateur sous UAC, dont une invite bloquerait
un démarrage sans surveillance —, et il est lancé comme l'agent : une fenêtre du dossier Démarrage. Le
jeton forge vit sous le profil de l'humain ; la séparation du jeton et de l'agent que D12 pose sous
Linux ne s'y applique pas, le reste de D12 tient. Session fermée, la probe quitte le
deck. Rien n'est écrit dans le code : le profil, `APPDATA`, `COMSPEC` et le bash de Git viennent de la
machine.

| Quoi | Linux | macOS | Windows |
|---|---|---|---|
| compte | `lcars-probe`, compte système | celui de l'humain | celui de l'humain, non élevé, aucun compte créé |
| configuration | `/etc/lcars-probe/` | `~/.lcars-probe/etc/` | `%USERPROFILE%\.lcars-probe\etc\` |
| état | `/var/lib/lcars-probe/` | `~/.lcars-probe/` | `%USERPROFILE%\.lcars-probe\` (les mêmes répertoires, plus `run\`, le verrou de la fenêtre) |
| service | `lcars-probe.service` | LaunchAgent `lcars-probe` | `lcars-probe.cmd` dans le dossier Démarrage (`shell:startup`), à côté de `lcars-agent.cmd` : la fenêtre `lcars-probe <nom>`, minimisée, où `probe_superviseur_tenir.sh` relance le superviseur |
| journal | journald | `~/.lcars-probe/log/superviseur.log` | `%USERPROFILE%\.lcars-probe\log\superviseur.log` |
| ordres | `sudo -n /usr/bin/systemctl …` | `launchctl …`, sans sudo | les gestes de la fenêtre de l'agent (W1), par `probe_fenetre.sh`, joué par le bash de Git nommé par son chemin |
| outils de l'agent | socket AF_UNIX | socket AF_UNIX | TCP sur `127.0.0.1` seul, à un port du système, derrière une clé ; sa porte est `etc\outils.json` |
| annonce mDNS | la déclaration avahi | un `dns-sd -R` | **absente** |
| rôle master | posé par l'agent | posé par l'agent | **refusé** : un client du dépôt du master, qu'il connaît par le deck |

Le programme ne nomme encore que les chemins de Linux : `Machine.path` les lit sous le profil de
l'humain (`MAC_CHEMINS`, comme sur un Mac). Ce profil est celui du compte, lu sur son jeton
(`GetUserProfileDirectoryW`), pas `USERPROFILE` : le pont des outils tourne sous le `USERPROFILE` que
claude.exe hérite, celui de la session depuis le 29/11 (W1 lui en posait un autre, `.lcars-agent`), et
le superviseur n'en dépend pas. Le verrou de la fenêtre de l'agent (`probe_fenetre.sh`) et le HALT de
son lanceur sont `.lcars\run\tenir` et `.lcars\state\halt` de ce profil. Le profil de l'humain ne se lit qu'à son compte, à SYSTEM et aux
administrateurs : c'est lui qui garde la configuration, les modes `0700` et `0600` de la pose n'y
ajoutant rien.

**La pose**, sous Git Bash, dans la session de l'humain, sans élévation, après celle de l'agent (elle
refuse sans `lcars-agent.cmd`) :

```
<checkout>/probe/superviseur/probe_superviseur_pose.sh <nom>           # SOUS GIT BASH, sans élévation
<checkout>/probe/superviseur/probe_superviseur_pose.sh --unit <nom>    # imprime la fenêtre, ne pose rien
```

Elle crée `.lcars-probe` sous le profil, ses répertoires (ceux de Linux, outils de l'agent compris, et
`log`, `run`), `etc\superviseur.json` vide s'il n'existe pas (jamais réécrit : le jeton et la
configuration se tirent de l'enregistrement par code, § 17 du protocole), puis `lcars-probe.cmd` dans le
dossier Démarrage, qu'elle ouvre (`%COMSPEC% /d /c`). Rejouée, elle ne casse rien : une fenêtre qui
tient le superviseur n'est pas rouverte ; une fenêtre changée (un autre nom, un autre chemin) est
réécrite, l'ancienne arrêtée (SIGTERM à `probe_superviseur_tenir.sh`) et la nouvelle ouverte. Le `.cmd`
passe en UTF-8 (`chcp 65001`), pose `LCARS_PROBE_GIT_BASH` (et `LCARS_PROBE_PYTHON` s'il est posé), puis
`start "lcars-probe <nom>" /d <état> /min /low "<bash de Git>" probe_superviseur_tenir.sh <nom>`, et rend
la main. Les valeurs sont celles de W1, lues à la pose :

| Variable | Défaut |
|---|---|
| `LCARS_PROBE_GIT_BASH` | `<racine de Git>\bin\bash.exe`, la racine que `cygpath -w /` rend — jamais le `bash` du PATH, celui de WSL sur winbench2 |
| `LCARS_PROBE_PYTHON` | `py -3`, le lanceur de Python (écrite dans la fenêtre seulement si elle est posée) |

Prérequis, que W3 posera : Git for Windows (son `git` dans le PATH : les outils de l'agent et `update`
le lancent), Python (`py -3` ; 3.10 sur winbench2, le code s'en tient à la syntaxe de 3.9).

**La fenêtre.** `probe_superviseur_tenir.sh` joue `py -3 -X utf8 -I -B superviseur.py run <nom> --port
10090` (`-X utf8` : le journal en UTF-8, quelle que soit la page de code), et le relance **toujours**,
après 10 s — la sémantique de `Restart=always` et de `KeepAlive`. Un SIGTERM l'arrête, sans relance.
Une seconde fenêtre, sur le même boot, ne lance rien (le verrou `run\tenir`, le pid et le `btime` de Git
Bash, comme celui de l'agent) ; le port 10090, pris en exclusivité (`SO_EXCLUSIVEADDRUSE` : sous Windows,
`SO_REUSEADDR` laisserait un second process écouter le même port), le dirait aussi. Le superviseur
**passe après tout** : `/low` met la fenêtre et ce qu'elle lance dans la classe de priorité IDLE (le
`Nice=19` de l'unité), et le superviseur met ses E/S et sa mémoire en arrière-plan
(`PROCESS_MODE_BACKGROUND_BEGIN`, l'`IOSchedulingClass=idle`) — l'inverse de l'agent, `/normal`.
**L'agent n'en hérite pas** : un process que le superviseur crée prend ses priorités d'E/S et de
mémoire et les transmet à ce qu'il lance, et `start … /normal` ne rend que la classe du processeur —
la fenêtre de l'agent ouverte par un ordre tournait en mémoire 1 et E/S très basses (winbench2, 09/12).
Le superviseur sort donc de l'arrière-plan (`PROCESS_MODE_BACKGROUND_END`) le temps de **créer** le
bash de Git qui ouvre la fenêtre — `probe_fenetre.sh ouvrir` et `relancer` (`start`, `restart`),
`probe_update.sh` (`update`, dont la pose de l'agent et la relance de sa fenêtre) —, puis y rentre
aussitôt : il n'en sort que le temps d'un `CreateProcess`, jamais celui de la commande. L'agent, et
tout ce qu'il lance, tourne ainsi aux priorités normales (mémoire 5, E/S normales, classe `Normal`)
quel que soit son lanceur, la connexion de l'humain ou un ordre ; le superviseur reste en arrière-plan.
`stop`, et le `restart` qui termine claude dans sa fenêtre (la fenêtre, déjà ouverte, le relance),
n'ouvrent rien : il ne sort pas de l'arrière-plan. Une sortie refusée n'empêche pas l'ordre, une
rentrée refusée non plus : le journal dit chacune (« le superviseur n'est pas sorti de l'arrière-plan
… », « … n'est pas rentré en arrière-plan … »). Le Syncthing de la probe, dont l'`update` rouvre aussi
la fenêtre quand sa pose change, en prend de même des E/S et une mémoire normales ; sa fenêtre
(`start /min`, sans classe écrite) garde, elle, la classe `Idle` qu'elle hérite de la fenêtre `/low`
du superviseur, quand la connexion de l'humain l'ouvre en `Normal` — sans effet sur une mesure, laissé
tel quel. Le protocole vérifie l'agent sur un vrai Windows (`probe/protocole.md`, 17.4.7).

**Les ordres** — les gestes de `probe/README.md`, « Sur Windows », « Le pilotage » :

| Verbe | Windows |
|---|---|
| `start` | `probe_fenetre.sh ouvrir` : `lcars-agent.cmd` joué par `%COMSPEC% /d /c`, sauf si la fenêtre tient déjà l'agent ; il attend qu'elle le tienne (10 s au plus) — une fenêtre qui se referme (HALT, login absent) n'est pas un échec : l'état le dit, la cause est dans `agent.log` |
| `stop` | `probe_fenetre.sh arreter` : SIGTERM à `probe_tenir.sh` (le pid de son verrou), qui arrête le lanceur et claude ; une fenêtre fermée : fait |
| `restart` | la fenêtre tient l'agent : claude est terminé (`TerminateProcess`, le process dont la ligne de commande porte `--remote-control probe-<nom>` en argument), et la fenêtre le relance — le geste « relancer » de W1 ; la fenêtre ouverte sans claude (entre deux vies, en attente du réseau) : `probe_fenetre.sh relancer` ; fermée : ouverte |
| `status` | `probe_fenetre.sh etat`, le HALT du lanceur, le process claude, l'état de mesure ; `HOME` et `USERPROFILE` de claude.exe, lus dans sa mémoire (son PEB, par `NtQueryInformationProcess` et `ReadProcessMemory`, un process du compte, sans élévation) et la fin de `.lcars\log\agent.log` (« Les ordres ») |
| `update` | `probe_update.sh <nom>` joué par le bash de Git, avec `LCARS_PROBE_PAR_SUPERVISEUR=1` : les gestes de Linux (« L'ordre update »), sa garde de mesure comprise (l'état sous le profil) ; les poses jouées par **ce** bash, celle de l'agent avec les valeurs que sa fenêtre porte (`LCARS_CLAUDE_BIN`, `LCARS_JQ_BIN`, `LCARS_PROBE_GIT_BASH`, `LCARS_PROBE_PYTHON` : la fenêtre reposée est la même) ; le geste 3 est `probe_fenetre.sh relancer` ; au geste 4, la pose en `differee` ne rouvre pas la fenêtre du superviseur (une fenêtre changée prend effet à sa prochaine ouverture), le superviseur sort une fois le résultat rendu, et sa fenêtre le relance sur le code à jour — à la main, en `toujours`, la pose arrête et rouvre sa fenêtre |

Le refus pendant une mesure est celui de Linux, mot pour mot. Le verrou de la fenêtre porte un pid de
Git Bash : seul un process de Git Bash sait le sonder ou le tuer, d'où `probe_fenetre.sh` joué par le
bash de Git, **nommé par son chemin** (`LCARS_PROBE_GIT_BASH`). **Écart** : W1 relance claude par un
PowerShell (`Get-CimInstance Win32_Process -Filter "CommandLine like '%--remote-control probe-<nom>%'" |
Invoke-CimMethod -MethodName Terminate`) ; joué en `powershell -Command`, ce PowerShell porterait le
motif dans sa propre ligne de commande et se terminerait lui-même — le superviseur lit les lignes de
commande par l'API (`NtQueryInformationProcess`), et ne termine que celles où `--remote-control
probe-<nom>` est un argument. Le superviseur prend son propre code à jour après un `update`, comme sous
Linux : il sort une fois le résultat rendu, et sa fenêtre le relance.

**La fenêtre ouverte garde la sortie du geste.** `start`, `restart` et `update` ouvrent la fenêtre de
l'agent (`cmd`, puis `start`, `probe_tenir.sh`, claude). Elle hérite la sortie de la commande que le
superviseur joue, et la garde ouverte tant qu'elle tient l'agent. Le superviseur attend donc sa commande,
pas ses descendants. La sortie de chaque commande va dans un fichier anonyme (le `%TEMP%` de l'humain),
jamais dans un tube, et il le relit quand la commande a fini. Sur un tube, la fin de la sortie ne viendrait
qu'avec celle de la fenêtre. Or `subprocess.run`, sous Windows, la lit sans délai une fois l'enfant tué, et
le superviseur restait figé dans l'ordre, sans résultat ni appel au deck (relevé de winbench2). La fenêtre
n'est pas tuée pour rendre la main : ce serait défaire l'ordre. Une commande qui ne rend pas la main dans
son délai, quelle qu'elle soit, rend 124 et sa mention, comme sous Linux. Le journal le dit, avec la
commande (« commande sans réponse après … s, interrompue (124) : … »).

**Les outils de l'agent** — Python sous Windows n'a pas `socket.AF_UNIX` (relevé de winbench2). Le
serveur des outils écoute en TCP sur **`127.0.0.1` seul**, à un port que le système choisit : un paquet
venu du réseau vers l'adresse de bouclage n'est pas reçu, et une connexion d'une autre adresse est
fermée sans réponse. Ce qui garde la socket AF_UNIX de Linux (ses droits) est ici une **clé**, tirée au
hasard à chaque démarrage : le serveur publie sa porte, `etc\outils.json` (`hote`, `port`, `cle`,
`pid`), dans le répertoire de configuration, que le compte seul lit ;
chaque requête porte la clé, comparée à temps constant ; sans elle, rien n'est servi (`-32001`). Le
cadrage est celui de Linux, une ligne JSON-RPC par connexion. Un pipe nommé (`AF_PIPE`, mesuré sur
winbench2) n'a pas été retenu : celui de `multiprocessing` est créé sans `PIPE_REJECT_REMOTE_CLIENTS`, et
un pipe nommé est alors joignable du réseau (`\\<hôte>\pipe\…`) ; il n'existe pas non plus sous Linux,
où la CI joue ce canal de bout en bout.

Le pont est lancé par `claude.exe` sous le HOME de l'agent (le profil du compte), par le même
`~/.mcp-fleet.json` que sous Linux : `bash -c 'exec python3 -I -B "$HOME/.lcars/superviseur.py" outils'`.
Le `bash` est celui de Git (le lanceur de W1 le met en tête du PATH de claude) ; `python3` est
`~/.lcars/bin/python3`,
que le lanceur (`probe/bin/probe_launch.sh`) réécrit à chaque lancement — `exec py -3 "$@"`, ou
`LCARS_PROBE_PYTHON` —, en tête du même PATH : sous Windows, un `python3`, quand il existe, est l'alias
du Microsoft Store (l'outil Bash de l'agent trouve aussi celui-ci). `~/.lcars/superviseur.py` y est une
copie (le `ln -s` de Git Bash copie sans le mode développeur), refaite à chaque lancement : le pont ne
lit que son propre code. Il joint le canal que le serveur publie — la socket AF_UNIX là où elle existe,
sinon la porte —, sous le profil du compte. Son entrée et sa sortie sont en UTF-8. L'environnement de
référence d'un projet (H3) y prend ses équivalents : le verrou d'une construction par `msvcrt.locking`,
la commande arrêtée avec ce qu'elle a lancé par `taskkill /T`, son programme cherché dans le PATH de
l'agent (`CreateProcess` chercherait d'abord dans `System32`, où `bash` est celui de WSL), et un
virtualenv de Windows lu dans `Lib\site-packages` ; rien de cela n'est mesuré sur winbench2.

**Le pare-feu.** `/info` écoute sur toutes les adresses, port 10090. Au premier démarrage, le pare-feu
de Windows demande s'il laisse entrer `python.exe` ; y répondre oui demande l'élévation (une invite de
l'UAC), que la pose ne fait pas. Sans cette réponse, `/info` ne se joint pas du LAN, et le reste marche : les ordres et la description partent au deck (des
connexions sortantes), et les outils de l'agent sont sur l'adresse de bouclage. C'est un geste de
l'humain, une fois, noté au § 17 du protocole.

**`describe`** lit la machine par l'API de Windows (ctypes, winreg), sans élévation et sans lancer de
commande : `hote` (`gethostname`), `materiel` (le registre, `HKLM\HARDWARE\DESCRIPTION\System\BIOS`, tel
quel — « To Be Filled By O.E.M. » sur winbench2), `os` (`HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion` :
produit, version, build ; `noyau`, `sys.getwindowsversion`), `memoire` (`GlobalMemoryStatusEx` : la
mémoire physique, et `engagement_limite_kio` et `engagement_disponible_kio`, la mémoire virtuelle),
`charge.cpus`, `alimentation` (`GetSystemPowerStatus`), `energie.profil_plateforme` (le plan
d'alimentation actif, `PowerGetActiveScheme`, et `plan_guid`), `disque` (le volume du profil), `agent`
(`unite` : `fenetre`, `etat` `tenue` ou `fermée`, `pid` de la fenêtre, `halt` ; `claude`, son process par
sa ligne de commande). La description qui part au deck porte `ssh` : `adresse` et `port`, et `cle_hote`
absente — pas de terminal du deck sous Windows (W1).

**Ce qui est absent sous Windows**, et n'y est pas reconstruit :

- **l'annonce mDNS** : ni `dns-sd` ni avahi. La probe ne se découvre pas sur le LAN ; son `/info` se
  joint par son adresse, que le deck connaît (`ssh.adresse`) ;
- **la borne de mémoire** : rien sans élévation n'équivaut à `MemoryMax=256M` pour le `git` des outils ;
- **journald** : le journal est un fichier, que rien ne fait tourner ; il n'a une ligne qu'à un
  changement d'état ;
- **`temperature` et `bridage`** : la zone thermique ACPI (`MSAcpi_ThermalZoneTemperature`) exige
  l'administrateur, et l'ACPI de winbench2 ne la prend pas en charge ; `vcgencmd` est propre au Pi ;
- **la charge moyenne** (`charge.1m`, `5m`, `15m`) et le **swap** au sens de Linux : Windows ne tient ni
  l'une ni l'autre — l'engagement est dans `memoire` ;
- **le terminal du deck** (W1) : `cle_hote` absente.

**Écarts écrits.** Une fenêtre du superviseur fermée à la main n'est pas rouverte avant la prochaine
connexion de l'humain (ou `lcars-probe.cmd` rouvert) : le dossier Démarrage ne relance pas. Une porte
restée d'un superviseur tué nomme un port que le système peut redonner à un autre process : sa clé ne
vaut plus rien (elle change à chaque démarrage), mais le pont, jusqu'à la relance du superviseur, y
enverrait sa requête — ni le jeton forge, qui ne quitte pas le superviseur, ni de quoi en répondre au
nom du superviseur sans la clé.

## Ce que la CI ne prouve pas

La découverte mDNS réelle, le passage par `sudo` et systemd, `vcgencmd` sous le compte du superviseur
(groupe `video`), la lecture de `product_name` sans root, le RSS après une heure, `/info` depuis une
autre machine, et le trajet complet siège → probe → siège : ce sont les étapes de `probe/protocole.md`,
§ 7. Pour les outils de l'agent (§ 12) : le vendor qui charge le serveur `probe`, la socket et le miroir
joints d'un autre compte (le groupe hérité par la socket, `safe.directory`), la vraie forge, git sous
`MemoryMax`. Sur un Mac (§ 13) : que launchd charge le LaunchAgent et le
relance, que le python d'Apple joue le superviseur, les commandes `launchctl` réelles sur l'agent, le
pont des outils sous le HOME de l'agent, l'annonce `dns-sd` vue du LAN, et le pare-feu de macOS devant
le port.
Pour l'environnement de référence (§ 14) : la commande d'un vrai projet (son réseau, sa durée sous un
appel d'outil), l'environnement construit sous le compte de l'agent et lu sous celui du superviseur,
un vrai `uv pip install` changé à la main et vu comme un écart.
Sous Windows (§ 17) : que Windows joue le dossier Démarrage et ouvre la fenêtre minimisée en priorité
IDLE, que `py -3` joue le superviseur, ce que l'API rend vraiment (ctypes, le registre, le plan
d'alimentation, les lignes de commande), le `kill` de Git Bash sur le pid du verrou de la fenêtre, `TerminateProcess` de claude
et sa relance, le `python3` du pont trouvé par le bash que `claude.exe` lance, la porte joignable de la
boucle seule, et le pare-feu devant le port 10090.
Pour le courrier (§ 20) : un courrier que Syncthing pose depuis une autre machine, ses temporaires
réels, le réveil remis par le vendor dans la minute, et la boîte réelle de chaque système (le profil
sous Windows, `msvcrt.locking` y compris).
Pour la reprise de Syncthing (§ 21, 21.20 à 21.26) : la relance d'un vrai Syncthing bloqué sur chaque
système, le réveil remis par le vendor, le `tenir` figé que le vrai systemd, le vrai launchd ou la
vraie fenêtre relancent après son gardien, et le geste de secours sous le compte de l'agent.
Pour le journal et le HOME de `status` : le texte de l'avertissement de la vraie journalctl sous
`lcars-probe` ; que `ps -E` de macOS montre bien l'environnement du claude de l'agent (même compte) ;
sous Windows, la lecture du PEB de `claude.exe` (offsets 64 bits, `PROCESS_VM_READ` accordé sans
élévation) — la CI la joue sur ctypes doublé.
