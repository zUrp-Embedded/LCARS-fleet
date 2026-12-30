# Les caches des jobs du runner de code

**Date** : 2026-11-03
**Dernière révision** : 2026-11-26
**Statut** : actif — ce qu'un job trouve en place sur le runner de code, et la règle pour s'en servir
**Référencé par** : `deploy/docker/runner-compose.yml`, `deploy/docker/apt-cache-guard.sh`, `deploy/docker/runner-images.md`, `deploy/docker/runner-lcars.md`, `README.md`

Chaque conteneur de job démarre neuf : ce qu'il télécharge meurt avec lui. Le runner de code
(`lcars-runner`) monte donc dans **chaque** job des volumes qui survivent au job — sans rien déclarer
dans le workflow. La config qui les pose est `runner-compose.yml` (`container.options` et
`valid_volumes`) ; cette page dit ce qu'un projet en tire et comment.

Les volumes vivent dans le daemon embarqué du runner. Ils sont **communs à tous les projets** que le
runner sert, et **deux jobs à la fois** les partagent (`capacity: 2`). Le runner des images
(`runner-images.md`) et celui de la CI de LCARS (`runner-lcars.md`) portent la même config, chacun avec
ses propres volumes dans son propre daemon.

## Ce qui est en place

| Cache | Volume | Chemin dans le job | Variable | Sûr à deux jobs |
|---|---|---|---|---|
| pip | `lcars-ci-pip` | `/root/.cache/pip` | — (chemin par défaut) | oui |
| npm | `lcars-ci-npm` | `/root/.npm` | — (chemin par défaut) | oui |
| **uv** | `lcars-ci-uv` | `/root/.cache/uv` | — (chemin par défaut) | oui |
| **Go, cache de compilation** | `lcars-ci-go-build` | `/root/.cache/go-build` | — (`GOCACHE` par défaut) | oui |
| buildroot, sources | `lcars-ci-buildroot-dl` | `/root/.buildroot-dl` | `BR2_DL_DIR` | oui |
| buildroot, ccache | `lcars-ci-buildroot-ccache` | `/root/.buildroot-ccache` | — | oui |
| rustup | `lcars-ci-rustup` | `/root/.rustup` | — | voir `runner-compose.yml` (version épinglée) |
| cargo, téléchargements | `lcars-ci-cargo-registry`, `lcars-ci-cargo-git` | `/root/.cargo/registry`, `/root/.cargo/git` | — | oui |
| **répertoire libre** | `lcars-ci-cache` | `/var/cache/lcars-ci` | **`LCARS_CI_CACHE_DIR`** | **seulement par la règle ci-dessous** |
| apt | (proxy, pas de volume) | `lcars-apt-cache:3142` | — | oui |

Tous ces chemins appartiennent à root : un job dont l'image tourne sous un autre utilisateur ne peut
pas y écrire, et redéfinit la variable (ou s'en passe).

## apt : le cache, et ce qui arrive quand il répond en erreur

L'apt de chaque job passe par `lcars-apt-cache:3142`, un apt-cacher-ng que `forge-runner.sh` pose dans
le daemon embarqué du runner (recette : `apt-cache.Dockerfile`). Le choix se fait **par hôte, à chaque
`apt-get`** (`lcars-proxy-detect`, `runner-compose.yml`) : le cache s'il accepte une connexion, en
direct sinon. https va toujours en direct. Un cache absent ou arrêté coûte des octets, jamais un job.

Un cache **présent qui répond en erreur** coûterait des jobs : `lcars-proxy-detect` n'ouvre qu'une
connexion, il ne lit pas la réponse (panne du 2026-11-10 : `500 Remote or cache error` sur les
`InRelease` d'Ubuntu pendant 9 h 30, conteneur `Up`, que l'amont servait en direct). Ce cas est à la
**garde du cache** (`apt-cache-guard.sh`), le processus 1 de son conteneur — elle tourne sans
personne, sans attendre une passe de l'installeur :

- toutes les **2 min**, elle demande par le cache l'`InRelease` de `noble` (archive.ubuntu.com) et
  de `noble-security` (security.ubuntu.com), chaque requête bornée à 20 s ;
- **le cache répond 5xx et l'amont sert la même requête en direct** : le cache est en faute, il est
  **relancé** dans son conteneur. Un `apt-get` en cours par lui à cet instant échoue — il échouait
  de toute façon ;
- **en faute encore au contrôle qui suit sa relance** : le cache est **arrêté**. Son port se ferme,
  et l'apt de chaque job va **en direct**. Il est relancé et recontrôlé 10 min plus tard ;
- **l'amont échoue aussi** : le cache n'est pas en cause, il est gardé tel quel — pas de relance en
  boucle pendant une panne de l'archive ;
- **le cache répond** : rien ne se passe.

Un contrôle dure au plus 20 s par requête : 2 × 20 s par requête de contrôle, et 20 s par suite que le
cache détient (ci-dessous). Une erreur du cache est vue au plus **2 min + la durée d'un contrôle** après
son début — 200 s pour un cache sans suite, 360 s pour un cache qui en tient huit — ; le cache est
relancé à cet instant, et arrêté au contrôle suivant si la relance n'y suffit pas. Ni la garde ni la
relance ne touchent au runner : il n'est ni recréé, ni réenrôlé, et ses jobs continuent.

**La trace** : chaque relance et chaque arrêt écrit une ligne dans le journal du conteneur du cache —
la date, le runner, la requête, le code du cache et celui de l'amont. Depuis la machine du runner :

```bash
docker exec lcars-runner-act-1 docker logs lcars-apt-cache
# 2026-11-10T01:16:02Z lcars-apt-cache, runner lcars-runner (lcars-runner-act-1) : GET http://archive.ubuntu.com/ubuntu/dists/noble/InRelease → 500 par le cache, 200 en direct — cache relancé
```

Le journal survit aux relances du cache ; il part avec le conteneur quand le cache est reposé
(nouvelle recette, `forge-runner.sh --apt-cache` ou `--reconfigure`).

## apt : une liste que l'amont a remplacée

Un cache **qui répond 200 avec une liste périmée** coûterait des jobs aussi, et la garde des 5xx ne le
voit pas (nuit du 23 au 24/11 : `File has unexpected size (1125135 != 1125455). Mirror sync in
progress?` sur `resolute-updates/main`, les PR #339, #346, #347 et #348 de lcars-fleet en échec en
boucle ; `Hash Sum mismatch` sur `noble-updates` et `noble-security`, la PR #504 d'als-app). Le cache
resservait des heures un `Packages.gz` que l'amont avait remplacé : l'`InRelease` que recevait le job
était le nouveau, la liste l'ancienne. Les relances échouaient au même sha, jusqu'à ce qu'un humain
retire l'entrée du cache, runner par runner.

Ce retrait, la garde le fait elle-même, à chaque contrôle :

- pour chaque suite que le cache détient (`…/dists/<suite>/InRelease`, ou `Release`), elle lit **en
  direct** le même fichier, à l'URL d'origine que le cache a notée dans son `.head`
  (`X-Original-Source`) ;
- tout fichier rangé de la suite dont la taille ou le SHA256 n'est pas celui que l'amont annonce — et
  l'`InRelease` lui-même s'il a changé — est **retiré du cache**, son `.head` avec. La requête suivante
  d'un job le refait chercher à l'amont ;
- **l'amont injoignable ou en erreur** sur une suite : rien n'en est retiré ;
- un fichier plus court que la taille de son `.head` est **en cours d'écriture** par le cache : il est
  laissé ;
- chaque retrait écrit une ligne au journal du conteneur du cache : la date, le runner, l'URL du
  fichier, sa taille et son SHA256, et ceux que l'amont annonce.

**La borne** : une liste périmée est retirée au plus **2 min + la durée d'un contrôle** après que
l'amont sert le bon fichier — 360 s pour un cache qui tient huit suites. Un `apt-get update` lancé
ensuite la reçoit de l'amont. Pendant une synchronisation du miroir (l'`InRelease` de l'amont annonce
ce qu'il ne sert pas encore), le fichier repris peut être faux à son tour : la garde le retire au
contrôle suivant, jusqu'à ce que l'amont soit cohérent.

**Pourquoi la garde, et pas `By-Hash`** : demandées par leur empreinte, les listes ne pourraient plus
être périmées — mais apt-cacher-ng 3.7.4 laisse sans réponse l'un de deux clients qui demandent au même
instant la même liste de security.ubuntu.com par empreinte (`runner-compose.yml`, banc 2005). Les jobs
gardent `By-Hash "no"` : la configuration apt des jobs ne change pas, et rien ne va de plus en direct —
les `.deb` comme les listes reprises passent par le cache.

```bash
docker exec lcars-runner-act-1 docker logs lcars-apt-cache | grep 'retiré du cache'
# 2026-11-24T06:12:02Z lcars-apt-cache, runner lcars-runner (lcars-runner-act-1) : http://archive.ubuntu.com/ubuntu/dists/resolute-updates/main/binary-amd64/Packages.gz : 1125135 octets, sha256 … dans le cache, l'amont annonce 1125455 octets, sha256 … — retiré du cache, la requête suivante d'un job le prend à l'amont
```

## apt : poser une nouvelle garde

La garde arrive avec la recette : l'étiquette de l'image est l'empreinte de `apt-cache.Dockerfile` et
de `apt-cache-guard.sh`. La configuration apt des jobs (`apt-proxy`, `apt-proxy-detect` dans
`runner-compose.yml`) ne change pas avec elle : aucun runner n'est à recréer. Runner par runner :

- **le runner de l'installeur** (`lcars-runner`) reçoit la nouvelle image du cache à la passe suivante
  de `deploy/provision apply` : 49-forge-runner repose le cache, sans recréer le runner ;
- **le runner de la CI de LCARS** (label `lcars-ci`, `runner-lcars.md`) et **le runner des images**
  (`runner-images.md`) ne sont pas suivis par l'installeur. Chacun se repose par sa propre commande
  `forge-runner.sh`, `--apt-cache` ajouté : le cache seul est rebâti, le runner reste enrôlé et ses
  jobs continuent. Une configuration des jobs qui change (`runner-compose.yml`) demanderait
  `--reconfigure` à la place, avec `--job-privileged` en plus pour le runner lcars.

Le journal de l'ancien cache part avec son conteneur. Vérifier, sur chaque runner reposé :
`docker exec <runner>-act-1 docker exec lcars-apt-cache grep -c expirer_perimees
/usr/local/lib/lcars/apt-cache-guard.sh` rend au moins 1.

## uv

uv trouve son cache à son chemin par défaut (`~/.cache/uv` sous root) : un job qui installe avec uv
est servi sans rien changer. uv verrouille son cache ; deux jobs y écrivent en même temps sans se gêner.

- **Ne posez pas `UV_CACHE_DIR`** ailleurs (ni `XDG_CACHE_HOME`) : uv quitterait le volume. Un script
  qui la pose déjà la retire, ou la fait pointer sur `/root/.cache/uv`.
- Le cache n'est pas sur le système de fichiers du job : uv copie au lieu de lier, et l'écrit une fois
  par job (« Failed to hardlink files »). `UV_LINK_MODE=copy` dans l'environnement du job le tait.
- **Pas de `uv cache clean` ni de `uv cache prune`** dans un workflow : ils videraient le cache sous
  le job voisin, d'un autre projet.
- Le cache de uv garde les paquets, pas uv lui-même ni les interpréteurs qu'il gère
  (`~/.local/share/uv/python`). Ceux-là vont dans le répertoire libre (ci-dessous).

## Go : le cache de compilation

Go range ce qu'il compile dans `GOCACHE`, par défaut `~/.cache/go-build` — sous root,
`/root/.cache/go-build`, où le volume est monté. Un job qui lance `go build` ou `go test` est servi
sans rien changer. Sans le volume, chaque job recompilait la bibliothèque standard : 133 Mo écrits
sur le disque de la machine, 3 à 14 s par job ; avec un cache rempli, 3,3 Mo (ci-banc, run 6580).

Deux jobs à la fois y écrivent sans se gêner : le cache est indexé par contenu — une entrée est nommée
par l'empreinte de ce qui la produit, et deux jobs qui compilent la même chose écrivent la même
entrée. Deux jobs simultanés sur un cache vide sont verts, et `GODEBUG=gocacheverify=1`, qui
fait tout recompiler et compare le résultat aux entrées du cache, ne trouve rien à redire (ci-banc, run 6401).

- **Ne posez pas `GOCACHE`** ailleurs (ni `XDG_CACHE_HOME`, dont il dérive) : Go quitterait le
  volume. Un workflow qui le pose déjà garde son cache à lui, et recompile à chaque job.
- **Pas de `go clean -cache`** dans un workflow : il viderait le cache sous le job voisin, d'un autre
  projet. Go élague lui-même les entrées inutilisées depuis plusieurs jours.
- Ce volume ne tient que le cache de compilation. Les modules téléchargés (`GOMODCACHE`,
  `~/go/pkg/mod`) ne sont pas partagés.

## Le répertoire libre : `LCARS_CI_CACHE_DIR`

Un répertoire persistant, que le runner nomme dans l'environnement de chaque job par
`LCARS_CI_CACHE_DIR`. Un projet y garde ce qu'il réinstallerait sinon à chaque job : un outil, un
interpréteur géré, des archives. Le runner ne connaît pas les projets : il n'y a rien à lui demander
pour qu'un nouveau projet s'en serve.

**La règle d'usage** — le répertoire est partagé par des jobs simultanés de projets différents, et rien
ne l'arbitre que cette règle :

1. **Un sous-répertoire par projet**, à son nom de dépôt : `$LCARS_CI_CACHE_DIR/<owner>/<dépôt>/`.
   Jamais d'écriture ailleurs dans le répertoire.
2. **Ce qui est immuable par version** : un outil, un interpréteur, une archive — rangés sous leur
   version (`…/uv/0.5.11/`, `…/python/3.11.10/`). Une version posée ne se modifie plus.
3. **Poser sans course** : deux jobs du même projet peuvent poser la même version au même instant.
   On installe dans un répertoire temporaire du même sous-répertoire, puis on le renomme à sa place
   (`mv -T`, atomique) ; si la place est déjà prise, on garde celle-là et on jette le sien.
4. **Rien de modifiable** — un environnement virtuel, un répertoire de travail, un état qu'un job
   change — **sauf** s'il est **clé par son contenu** (le hash du fichier de verrouillage dans son
   chemin : `…/venv/<sha256 de uv.lock>/`) **et** protégé contre deux jobs à la fois (posé par la règle
   3, ou sous `flock`), et qu'aucun job ne le modifie après sa pose.

Exemple, pour un projet qui installe uv et un Python géré :

```bash
base="$LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY"          # fleet/als-app
mkdir -p "$base/uv"
export UV_PYTHON_INSTALL_DIR="$base/uv-python"          # interpréteurs gérés : uv les pose sous leur version, et verrouille
uv_dir="$base/uv/0.5.11"
if [ ! -x "$uv_dir/uv" ]; then
  tmp="$(mktemp -d "$base/.uv.XXXXXX")"
  curl -LsSf https://astral.sh/uv/0.5.11/install.sh | env UV_INSTALL_DIR="$tmp" UV_NO_MODIFY_PATH=1 sh
  mv -T "$tmp" "$uv_dir" 2>/dev/null || rm -rf "$tmp"   # un voisin l'a posé avant : on garde le sien
fi
export PATH="$uv_dir:$PATH"
```

`GITHUB_REPOSITORY` est posé par le runner dans chaque job. Depuis uv 0.5, `UV_INSTALL_DIR` reçoit
les binaires directement (avant, dans son `bin/`).

## Purger

Runner au repos (aucun job en cours), depuis la machine du runner :

```bash
docker exec lcars-runner-act-1 docker volume rm lcars-ci-uv lcars-ci-go-build lcars-ci-cache
```

Le volume renaît vide au job suivant. Un ré-enrôlement du runner (`down -v`) vide tous les caches.

## Appliquer une nouvelle config au runner en service

La config se lit à la création du conteneur du runner : une config changée n'agit qu'une fois le
conteneur recréé. `forge-runner.sh --reconfigure` le recrée en gardant son enregistrement, ses images et
ses caches — sans réinstaller la machine. Sur la machine de la forge, depuis le clone de LCARS à jour,
en root :

```bash
BASE=lcars          # la base des projets compose : <base>-forge, <base>-runner
PORT=10010          # le port publié de la forge sur cette machine
JOB_URL="$(docker inspect "$BASE-runner-act-1" --format '{{range .Config.Env}}{{println .}}{{end}}' \
           | sed -n 's/^GITEA_INSTANCE_URL=//p')"

sudo deploy/docker/forge-runner.sh \
  --forge-api "http://127.0.0.1:$PORT/api/v1" \
  --admin-token-file /opt/lcars/var/tokens/forge-master.token \
  --instance-url "$JOB_URL" \
  --network "$BASE-forge_default" \
  --project "$BASE-runner" \
  --reconfigure
```

⚠ **La recréation interrompt les jobs en cours** sur ce runner : la forge les croit vivants jusqu'à
leur délai, puis les marque en échec ; ils sont à relancer. Les jobs en file attendent le retour du
runner, puis partent. Choisir un moment où *Administration du site → Actions → Runners* le montre au
repos. La passe suivante de l'installeur fait le même geste d'elle-même, mais seulement quand le runner
est au repos.

Vérifier : `docker exec "$BASE-runner-act-1" grep -E 'lcars-ci-(uv|go-build|cache)' /etc/lcars-runner/config.yaml`
rend les trois volumes, chacun deux fois : son option `--volume` et sa ligne de `valid_volumes`. Les runners posés à la main (`runner-images.md`, `runner-lcars.md`) se
reconfigurent par leur propre commande, `--reconfigure` ajouté.
