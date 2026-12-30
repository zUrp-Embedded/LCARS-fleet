# runtime/services — les services de la MACHINE

**Date** : 2026-08-25
**Dernière révision** : 2026-12-09
**Statut** : EN SERVICE — source canonique de ce qui est posé en `/opt/lcars`
**Référencé par** : `deploy/modules.d/50-runtime-helpers.sh` (les pose) · `deploy/modules.d/64-services.sh`
(les démarre) · `deploy/docker/Dockerfile` (`ENTRYPOINT` sur `container/boot.sh`)

## Ce que ce répertoire est

Le code qui tourne **après** l'install, hors du checkout, la plupart du temps en root. Ce n'est ni
du provisionnement (`deploy/`) ni le runtime BEAM (`lib/`) : ce sont les **services de la machine**.

Il porte les chaînes d'escalade du conteneur, et c'est ce qui justifie qu'on puisse les trouver.
La boîte de dépôt du deck est la seule dont l'identité n'est **pas** établie par le noyau : le deck a authentifié
la personne à sa porte OIDC et l'affirme sur le fil ; la porte d'en face ne nomme que le deck et ne
rejuge pas ce login (arbitrage du 2026-09-18) : elle croit le deck sur *qui est devant l'écran*. C'est une **trace**, pas une
preuve opposable, et le service le dit dans son en-tête :

```
lcars catalogue install                 l'humain
  → catalogue.sock, SO_PEERCRED         le noyau enonce l'appelant
  → catalogue-executor.py               lcars-authority, demande `is_admin` a la forge
  → forge-gestures.sh install

lcars-authority-ask <compte>            un shell, un rail
  → roles.sock, SO_PEERCRED             le meme service, membre du groupe de la fleet (sans la forge)
  → le jeton du role, une ligne

une probe neuve : POST /probe + code     le code de 4 chiffres de `lcars probe enroll`, sans jeton
  → le deck, probe.sock /enroll/*       le deck relaie au runtime de l'humain qui TIENT le code ;
                                        il ne forge pas, il ne parle pas a probe-token.sock
  → Fleet.Probe.Enrollment              le runtime de cet humain, sous son uid
  → probe-token.sock, SO_PEERCRED       le meme service, la meme regle : le groupe de la fleet
  → catalogue-executor.py               minte `probe-<nom>` sur le compte `probe`, en basic auth
                                        avec le seed qu'il detient ; l'ancien du meme nom est supprime
  → le jeton (`read:repository`, `read:user`), une ligne

outil de pod `ready_room_send`          l'architect d'un projet, par le runtime de son humain
  → ready-room.sock, SO_PEERCRED        le noyau enonce l'humain, membre du groupe de la fleet ;
                                        le contenu traverse la socket, le projet source est affirme
  → catalogue-executor.py               le meme geste que la boite de depot (`ecrire_depot`)
  → le commit dans la ready room d'un AUTRE projet, sous `ready-room/<org>/<projet source>/`,
    `Deposit-Via: <org>/<projet source>`

onglet « boite de depot » du deck       l'humain, identifie par la forge (OIDC)
  ou POST /deposit + jeton personnel    ou, sans navigateur, la forge dit a qui est le jeton
  → deposit.sock, login SUR LE FIL      le noyau enonce le DECK ; l'humain est affirme par lui,
                                        la porte ne le rejuge pas
  → catalogue-executor.py               lcars-authority, ecrit par l'API de contenu de la forge
  → le commit : l'humain AUTEUR, le compte systeme COMMITTER et pousseur

/auth/login par une adresse privee      un navigateur du LAN, par un hote que la liste ne porte pas
  non enregistree                       (IPv4 10/8, 172.16/12, 192.168/16, 169.254/16, IPv6 fc00::/7)
  → entrance.sock, l'hote SUR LE FIL    le noyau enonce le DECK ; la porte rejuge la borne
  → catalogue-executor.py               PATCH de l'application OAuth2 du deck, designee par son
                                        client_id ; la forge regenere le secret
  → entrances.json (32 au plus)         les entrees apprises et le secret neuf, que le deck relit ;
                                        deck-oidc.sh les garde au provisioning et au boot

Fleet.Admiral.ToolchainReconciler       le BEAM, sous l'humain
  → toolchain.sock (rien sur le fil)    la socket dit le verbe, la forge dit le contenu
  → privileged-executor.py              root, l'UNIQUE process root : il resout la tete de `tool_request`
  → runtime/bin/lcars-toolchain-converge <sha>
```

**Deux règles d'entrée sur les portes du noyau.** `catalogue.sock` agit avec l'autorité de la
forge : il demande à la forge, à chaque geste, si l'appelant en est admin (`forge_is_admin`).
`roles.sock`, `probe-token.sock` et `ready-room.sock` sont frappées par le runtime d'un humain : elles
jugent l'appelant sur son appartenance au groupe unix de la fleet (`LCARS_FLEET_GROUP`, le groupe de
leurs sockets), relue dans la base à chaque demande, sans aucun appel à la forge (`in_fleet_group`).
Ce groupe, le convergeur (`human-converger.sh`) le tient depuis l'équipe `humans` de la forge.
**Le risque est assumé** : un humain sorti de l'équipe garde l'accès à ces trois portes jusqu'au tour
suivant du convergeur (`LCARS_CONVERGER_INTERVAL`, 30 s par défaut), et les membres du groupe que le
convergeur ne révoque jamais (un compte qui ouvre un shell root, le siège, l'humain de bootstrap) les
gardent. En échange, aucune demande de jeton n'attend plus la forge. Le mint d'un jeton de probe et
l'écriture d'un envoi interrogent toujours la forge : c'est le geste lui-même, pas l'appartenance.

## La boîte de dépôt du deck

Elle pose un fichier dans `ready-room/` de la face workshop d'un projet, avec l'humain comme auteur
du commit (`Deposit-Via: deck`), et réveille l'architecte du projet. Deux façons de dire qui dépose,
**une seule règle d'entrée** — celle de la connexion au deck : membre de l'équipe des humains de la
forge, ou admin de la forge (`may_enter` dans `console-deck.py`, que le dépôt par jeton consulte par
`deposit_may_call`) :

- **au navigateur** : l'onglet « Boîte de dépôt », après la connexion OIDC (cookie de session et
  `X-Deck-Csrf`) ;
- **depuis une autre machine du LAN**, sans navigateur — un agent qui doit envoyer des journaux,
  des rapports, des sorties de test : le **jeton d'accès personnel de l'humain** dans l'en-tête
  `Authorization` (`token <jeton>` ou `Bearer <jeton>`). Le deck demande à la forge à qui est le
  jeton (`GET /api/v1/user`, puis ses équipes par `GET /api/v1/user/teams`) et le dépôt suit
  ensuite exactement le chemin du navigateur : mêmes gardes (projet, nom, taille, fichier vide),
  même transit, même porte, même attribution.

**Le compte des probes n'y dépose pas** (`403`, `not_admitted`) : le dépôt d'une probe par le deck a
été retiré (#571), son transport de fichiers est le dossier Syncthing du harnais. Les commits de
probe déjà dans l'histoire d'un atelier restent tels quels, et se lisent comme les autres.

**Le jeton** : un jeton personnel créé sur la forge par l'humain lui-même (Paramètres → Applications),
avec la seule portée **`read:user`** (mesuré sur Gitea 1.26.1 : elle suffit à `/api/v1/user` et à
`/api/v1/user/teams`) — le deck ne fait que lire qui il est et ses équipes ; c'est la porte du conteneur, pas ce jeton, qui écrit le commit. Aucun
compte n'est créé pour les machines de test. Le jeton traverse la requête et disparaît : le deck ne
le garde dans aucune session ni aucun fichier, et ne l'écrit dans aucun journal ni aucune réponse.

**L'URL** : `http://<adresse LAN du conteneur>:<port du deck>/deposit?project=<slug>&name=<nom>`
(le port du deck, `LCARS_LANDING_PORT`, vaut 20999 par défaut). `name` peut être un chemin relatif
(`lot/rapport.txt`), il se retrouve sous `ready-room/`. Le corps est le fichier, brut. La borne de
taille est celle de la boîte de dépôt (`LCARS_DEPOSIT_MAX_BYTES`).

**Le jeton ne s'écrit pas sur la ligne de commande** — il finirait dans l'historique du shell et
dans `ps`. Il vit dans un fichier lisible par son seul propriétaire, qui porte la ligne d'en-tête
entière, et `curl` la lit avec `-H @fichier` :

```
mkdir -p ~/.config/lcars && umask 077
printf 'Authorization: token %s\n' "$(cat)" > ~/.config/lcars/deck-depot.header   # colle le jeton, puis Ctrl-D

DECK="http://<adresse LAN du conteneur>:20999"
curl --fail-with-body -sS -H @"$HOME/.config/lcars/deck-depot.header" \
  --data-binary @journal-du-banc.log \
  "$DECK/deposit?project=mon-projet&name=banc/journal-du-banc.log"
```

La réponse est celle d'un dépôt au navigateur : `{"ok": true, "sha", "repo", "path", "sha256"}`,
ou `{"ok": false, "why": "<la raison>"}` — `401` pour un jeton que la forge rejette, `403` pour un
compte hors de l'équipe (ou un jeton dont la portée ne laisse pas lire ses équipes), `502` quand la
forge ne répond pas ; dans ces cas rien n'est déposé. Le jeton n'ouvre aucun port de plus : le deck
reste exposé comme avant, sur le LAN.

## Qui pose quoi

| | posé où | tenu par |
|---|---|---|
| `catalogue-executor.py` (+ `lcars_socket.py`) | `/opt/lcars/` | systemd `lcars-catalogue` (compte `lcars-authority`) |
| `privileged-executor.py` (+ `lcars_socket.py`) | `/opt/lcars/` | systemd `lcars-privileged` (root) |
| `human-converger.sh` · `human.d/` · `agent/` | `/opt/lcars/` ; les sous-arbres à côté (cible `/opt/lcars/services/`, le rail pose encore `/opt/lcars/services/`) | systemd `lcars-converger` |
| `console-landing.sh` + `console-deck.py` | `/opt/lcars/` | systemd `lcars-landing` |
| `console.sh` · `console-humans.sh` · `console-status.sh` · `console-pod.sh` · `console-probe.py` | `/opt/lcars/` | piloté par `lcars-converger` |
| `forge-gestures.sh` · `forge-recipe/` | `/opt/lcars/` ; la recette à côté (même cible que ci-dessus) | le boot du conteneur **et** l'exécuteur |
| `provision-role-tokens.sh` | `/opt/lcars/` | le minteur de jetons de rôle — joué par `forge.d/tokens.sh` : `63-forge-tokens` sur un poste, le boot du conteneur |
| `forge.d/` · `human.d/` · `lib/` · `container/` | `/opt/lcars/services/` | les MODULES du produit, leur protocole, et l'init/boot du conteneur (voir ci-dessous) |
| `supervise.sh` | `/opt/lcars/` | le boot du conteneur (`container/boot.sh`), à la place du `Restart=` que le poste laisse à systemd |
| `admiral/skills/` | le `~/.claude` du siège | le provisioning |
| `console.tmux.conf` · `lcars.bashrc` | données du même rail | — |

Une seule pose : `50-runtime-helpers`, joué sur un poste comme au build de l'image.

## Les modules du produit — `human.d/`, `forge.d/`, `lib/`, `container/`

Trois familles de modules sont **utilisées en prod** et vivent donc ici, dans le dialecte des modules (`p_*`, `verdict_*`, `LCARS_*`), sur le protocole de
`lib/module-protocol.sh` (`lib/human-protocol.sh` y ajoute la personne) :

- `human.d/` — les modules per-humain, joués par `human-converger.sh` à chaque humain que la
  forge inscrit, sous l'identité de l'humain ;
- `forge.d/` — les gestes de forge (jetons de rôle, cache des catalogues, dépôt du système, client
  OAuth2 du deck), joués par le boot du conteneur, et par l'installeur à l'install (`deploy/modules.d/62-catalogues`, `63-forge-tokens`, `65-ops-repo`,
  `66-deck-oidc` sont des appelants minces) ;
- `container/` — l'init de l'instance et le boot du conteneur (`init.sh`, `boot.sh`, le PID 1 de l'image).

L'installeur APPELLE ces modules ; il ne leur prête rien, et ils ne lui empruntent rien — c'est
la frontière. Chaque dossier porte son README, qui instruit le protocole `<module> check|apply`.

### Les homonymes des deux dialectes (RT-C-20)

Dix-neuf fonctions portent le même nom ici (`lib/module-protocol.sh`) et chez l'installeur
(`deploy/lib/provision-lib.sh`). **Deux familles, et elles n'ont pas le même statut.** Leur
composition fait foi dans `deploy/tests/transverse/homonymes.bats` ; un homonyme de plus y est un
échec nommé.

**Homonymes PAR DESSEIN — le dialecte appartient au rail.** `p_step`, `p_ok`, `p_chg`, `p_drift`,
`p_warn`, `p_fail`, `p_die`, `verdict_apply`, `verdict_check`. Même protocole, deux dialectes : le
tag (`LCARS_MODULE_TAG` / `PROV_MODULE_TAG`), les compteurs, la couleur — l'installeur parle à un
terminal, le produit à un journal. Les fondre donnerait à l'installeur le piège de sortie du
produit (`LCARS_MODULE_RUN`), donc une autre sortie. L'accord de leurs VERDICTS est tenu à part, par
`deploy/tests/transverse/verdict_parity.bats`.

**Copies à résorber — aucune identité de rail.** `ensure_dir`, `ensure_mode`, `write_atomic`,
`prov_owner`, `prov_refuse_symlink_path`, `run_quiet`, `read_token`, `env_field`, `lan_addr`,
`advertise_addr` : des primitives de fichier et de réseau. Mesuré le 2026-09-19 — elles ne diffèrent
que par le compteur qu'elles incrémentent et par la ponctuation de leurs phrases ; `env_field` et
`lan_addr` sont déjà identiques au caractère près. C'est une dette, et la liste RÉTRÉCIT.

⚠ **Le sens de la dépendance, si une source commune les réunit un jour : deploy → runtime, jamais
l'inverse.** Le kit est un `git archive HEAD`, donc `runtime/` est posé à côté de `deploy/` dès le
premier module — la source est atteignable. Le conteneur, lui, ne porte pas `deploy/` et ne doit
rien lui devoir.
Une machine posée (poste ou conteneur) porte cet arbre à `/opt/lcars/services/` ; un checkout, à
`runtime/services/`.

Le protocole des humains (`lib/human-protocol.sh`) se charge de deux façons, et une variable les
distingue. Un **module** (`human.d/`) le source avec un sujet — `LCARS_LOGIN`, posé par le
convergeur — et refuse sans lui : jamais l'utilisateur courant. Un **hôte** (`human-converger.sh`,
`container/boot.sh`) le source pour la règle seule (`uid_bounds`, `is_fleet_human <login>`) et se déclare
par `LCARS_HUMAN_PROTOCOL_HOST=1` — posée sans `export` juste avant le `source`, `unset` juste
après, pour qu'aucun module lancé ensuite n'en hérite. Un hôte n'emprunte jamais un login comme
sujet. Les bornes (`PASSWD_DEFS` → `login.defs`) et le siège (`LCARS_SEAT_UID_FILE`, puis
`LCARS_SYSADMIN_UID`) sont des faits de machine que le protocole lit ; il ne les reçoit de personne.

⚠ **CE RÉPERTOIRE NE PORTE QUE DES SERVICES ET LES MODULES QUE CES SERVICES JOUENT**, c'est-à-dire
ce que systemd, le convergeur ou le boot du conteneur démarre ou joue. Un binaire que le BEAM ou `runtime/bin/lcars` INVOQUE (`lcars-toolchain-converge`,
`lcars-authority-ask`) vit sous `runtime/bin/`, sous son nom définitif, comme `lcars` et
`fleet` : rien ne le démarre, il n'est dans aucune unité ni aucun `STARTERS`, et la convention
d'ici (`*.sh`/`*.py`) lui donnerait sur le `PATH` un autre nom que le sien.

## La règle, et le témoin qui la tient

**Tout fichier d'ici est POSÉ quelque part** — dans les listes de `50-runtime-helpers`.
`deploy/tests/services_dir.bats` le vérifie, et vérifie aussi que `deploy/docker/` n'en reprend
aucun.

**Un fichier rangé est un fichier dont plus personne ne se demande s'il sert.**
