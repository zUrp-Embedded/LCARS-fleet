<!-- Date: 2026-10-15 · Statut: procédure, hors installeur · Référencé par: README.md, deploy/modules.d/49-forge-runner.sh -->

# Un second runner, pour les builds longs

Le runner que l'installeur pose (`lcars-runner`) fait tourner la CI du code, **deux jobs à la fois
pour toute la forge**. Un build long — une image buildroot pour un Raspberry Pi, par exemple — y prend
une place le temps qu'il dure, et deux builds longs bloquent la CI de tous les projets.

Ce second runner est **optionnel**, posé à la main quand un projet en a besoin. Il ne prend que les
jobs qui le demandent (`runs-on: images`) : la CI du code ne file pas derrière un build, et un build
ne prend pas la place d'un test.

Ce n'est pas de la CI systématique : un architecte le déclenche pour **packager** son projet
(`workflow_dispatch`, ou un tag), pas à chaque PR.

## Ce qu'il est

- Le même runner que celui du code — même image, même config de jobs (`runner-compose.yml` : plafond
  de 3 h, caches pip, npm, uv, buildroot et Rust, le répertoire libre `LCARS_CI_CACHE_DIR`, et le cache
  apt — un apt-cacher-ng que `forge-runner.sh` pose dans son daemon ; leur usage :
  [runner-caches.md](runner-caches.md)) — dans **son propre projet compose**, donc son propre daemon, ses propres caches, une
  limite de cœurs, et **un job à la fois** (`--capacity 1`) : deux builds se partageraient ses cœurs.
- Un nom à lui sur la forge, `lcars-runner-images`. L'installeur ne le gère pas : il compte le runner
  du code par son nom, et ne touche jamais à celui-ci.

## Le poser

Sur la machine de la forge (là où tourne `<base>-runner-act-1`), depuis le clone de LCARS, en root
(le jeton admin de la forge n'est lisible que par root) :

```bash
BASE=lcars          # la base des projets compose : <base>-forge, <base>-runner
PORT=10010          # le port publié de la forge sur cette machine
# l'adresse de la forge vue d'un job : celle que porte déjà le runner du code
JOB_URL="$(docker inspect "$BASE-runner-act-1" --format '{{range .Config.Env}}{{println .}}{{end}}' \
           | sed -n 's/^GITEA_INSTANCE_URL=//p')"

sudo deploy/docker/forge-runner.sh \
  --forge-api "http://127.0.0.1:$PORT/api/v1" \
  --admin-token-file /opt/lcars/var/tokens/forge-master.token \
  --instance-url "$JOB_URL" \
  --network "$BASE-forge_default" \
  --project "$BASE-runner-images" \
  --name lcars-runner-images \
  --labels images:docker://catthehacker/ubuntu:act-latest \
  --cpus 8 \
  --capacity 1
```

- `--capacity` : les jobs qu'il joue à la fois ; sans l'option, celle du runner du code (2).
- `--cpus` : les cœurs qu'il prend au plus. Laisser au moins un tiers de la machine au reste (les
  pods, la CI du code) : 8 sur 12 cœurs. Au-delà des cœurs du daemon, docker refuse.
- La sortie finit sur `runner opérationnel — labels servis : images:…` ; la forge le liste dans
  *Administration du site → Actions → Runners*.
- La première pose tire l'image du label dans le daemon du runner (plusieurs centaines de Mo, une fois).

## S'en servir

Dans le workflow du projet :

```yaml
on: [workflow_dispatch]
jobs:
  image:
    runs-on: images          # pas de `container:` : l'image du label (Ubuntu 24.04, root, node, git)
    timeout-minutes: 170
    steps:
      - uses: actions/checkout@v4
      - run: make -C buildroot ...   # BR2_DL_DIR est déjà posé : les sources restent en cache
```

`actions/checkout` est une action node : elle tourne DANS le conteneur du job. Sans `container:`, le
job prend l'image du label, qui porte node et git (vérifié : checkout, `BR2_DL_DIR` et le ccache en
place). Une image nommée par `container:` (`ubuntu:24.04`, `debian:trixie`, alpine) n'a pas node :
le checkout y échoue, sauf à installer node et git dans un `run:` avant lui.

Buildroot : les sources (`BR2_DL_DIR`, déjà dans l'environnement du job) et le ccache
(`~/.buildroot-ccache`, à activer dans le defconfig par `BR2_CCACHE=y`) restent d'un job à l'autre.
Mesuré pour un Pi Zero 2W 64 bits avec libcamera et Qt6 (banc, 12 cœurs) : 36 min et 839 Mo
téléchargés à froid, 16 min et 6 Mo ensuite.

Un job `runs-on: images` sur une forge où ce runner n'est pas posé reste dans la file, sans erreur,
jusqu'à ce que la forge l'abandonne (24 h). Vérifier qu'il est en ligne avant de lancer un build.

## Le reconfigurer

L'installeur ne le suit pas. Quand la config des jobs change (`runner-compose.yml` : caches,
capacité, cache apt), ou pour changer `--cpus`, rejouer **la même commande avec `--reconfigure`** : le
runner est recréé, son enregistrement, ses images et ses caches gardés. Tant qu'il n'est pas
reconfiguré, il garde la config de jobs de sa dernière pose.

⚠ Sans `--reconfigure`, la commande repose le runner à neuf (`down -v`) : un nouvel enregistrement, et
les caches vidés — les sources buildroot se re-téléchargent.

## Le retirer

```bash
sudo env LCARS_RUNNER_NETWORK="$BASE-forge_default" LCARS_RUNNER_MEMORY=1 docker compose \
  --env-file deploy/installer-constants.env \
  -f deploy/docker/runner-compose.yml -f deploy/docker/runner-network.yml \
  -p "$BASE-runner-images" down -v
```

`LCARS_RUNNER_MEMORY` : le compose exige le plafond de mémoire du runner ([runner-processus.md](runner-processus.md)) ;
`down` ne s'en sert pas, une valeur quelconque suffit.

puis retirer son enregistrement, hors ligne, dans *Administration du site → Actions → Runners*. (Un
runner reposé à neuf laisse aussi son ancien enregistrement : celui-là, la passe suivante de
l'installeur le retire, comme tout enregistrement hors ligne doublé par un plus récent du même nom.)

À faire **avant** de retirer la forge ou un banc (`bench-down.sh`, ou `compose -p <base>-forge down`) :
il tient le réseau de la forge, et ni l'un ni l'autre ne le connaît.
