#!/usr/bin/env bash
# l'enrôlement d'un runner CI sur une forge montée par l'installeur (poste ou banc) — jeton d'enregistrement, réseau de la forge, images des labels, preuve par la forge
#
# USAGE : forge-runner.sh --forge-api <url-api avec /api/v1> --admin-token-file <chemin>
#                         --network <réseau compose de la forge> --project <projet compose du runner>
#                         [--instance-url <adresse de la forge vue du runner>] [--reg-token-file <chemin>] [--labels <liste>]
#                         [--name <nom>] [--cpus <n>] [--capacity <n>] [--repo <owner/nom>] [--job-options <options>]
#                         [--job-privileged] [--bench <base>] [--reconfigure | --apt-cache]
#         forge-runner.sh --help
#   --instance-url   défaut : l'adresse interne de la forge, PROV_FORGE_INTERNAL_URL
#   --labels         défaut : PROV_RUNNER_LABELS ; chaque image docker:// nommée est vérifiée, puis semée
#   --name           le nom du runner sur la forge (défaut lcars-runner) : deux runners d'une forge se distinguent par lui
#   --cpus           les cœurs que le runner prend au plus (défaut 0 : aucune limite)
#   --capacity       les jobs qu'il joue à la fois (défaut : PROV_RUNNER_CAPACITY des constantes)
#   --repo           le runner s'enregistre sur CE dépôt, pas sur la forge : elle ne lui donne que ses jobs.
#                    Un label ne cloisonne rien — tout workflow peut le nommer —, la portée d'enregistrement si.
#   --job-options    des options docker ajoutées à chaque job de CE runner (`--security-opt …`), après celles
#                    du compose (`--init` compris) qu'elles ne remplacent pas ; un workflow
#                    ne peut pas les demander, le runner les retire. Avec --reconfigure, à redonner : la config
#                    se pose entière. Lettres, chiffres, espaces et = : , . _ / - seulement (elles entrent
#                    dans la config YAML du runner).
#   --job-privileged chaque job de CE runner tourne en `privileged` dans son daemon embarqué : /proc démasqué,
#                    /proc/sys inscriptible (bwrap --disable-userns). Aucune option ne le remplace — le runner
#                    efface `systempaths=unconfined` en fusionnant. Exige --repo ; avec --reconfigure, à redonner.
#   --bench         le runner d'un banc : lui et ses volumes portent le marqueur lcars.bench=<base> (runner-compose.bench.yml)
#   --reconfigure    le runner est enregistré et seule sa config a changé : il est RECRÉÉ, ses volumes gardés
#                    (enregistrement, daemon.json, images et caches des jobs) — ni jeton, ni `down -v` ;
#                    une image des labels déjà dans son daemon embarqué ne se tire pas, même absente de la machine
#   --apt-cache      le runner est en marche et sa config conforme : seul le cache apt des jobs se repose dans
#                    son daemon, le runner n'est PAS recréé (ses jobs en cours continuent)
# EXIT  : 0 runner enregistré, ou enregistrement que la portée du jeton ne permet pas de vérifier (dit) · 1 arguments, ou label dont l'image est introuvable · 2 la forge ne rend pas
#         de jeton d'enregistrement · 3 le daemon ne rend pas la mémoire de sa machine (le plafond du runner),
#         le runner ne se monte pas, son daemon embarqué ne répond pas, une
#         image n'y est pas semée, ou la forge ne liste pas ce runner (l'id que son enregistrement écrit).
#         Un cache apt des jobs qui ne se pose pas n'est PAS un échec : dit, retiré, les jobs vont en direct.
#
# Rejouable après chaque destruction de la forge : l'identité d'un runner appairé à une forge morte
# survit dans le volume du projet, d'où le `down -v` avant chaque pose.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/provision-lib.sh
. "$HERE/../lib/provision-lib.sh"
# réseau et projet n'ont pas de défaut : un défaut qui viserait un autre déploiement enrôlerait le
# runner à côté de sa forge, et la CI resterait muette sans une ligne pour le dire
FORGE_API="" ; TOKEN_FILE="" ; REG_FILE="" ; INSTANCE_URL="$PROV_FORGE_INTERNAL_URL" ; NETWORK=""
PROJECT="" ; LABELS="$PROV_RUNNER_LABELS" ; DOCKER_BIN="${DOCKER_BIN:-docker}" ; BENCH="" ; RECONFIGURE=0 ; APT_CACHE=0
NAME=lcars-runner ; CPUS=0 ; CAPACITY="" ; REPO="" ; JOB_OPTIONS="" ; JOB_PRIVILEGED=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --forge-api)    FORGE_API="${2:?}"; shift 2 ;;
    # les jetons arrivent par fichier : un argv se lit dans /proc par tout l'hôte
    --admin-token-file) TOKEN_FILE="${2:?}"; shift 2 ;;
    --reg-token-file)   REG_FILE="${2:?}"; shift 2 ;;
    --instance-url) INSTANCE_URL="${2:?}"; shift 2 ;;
    --network)      NETWORK="${2:?}"; shift 2 ;;
    --project)      PROJECT="${2:?}"; shift 2 ;;
    --labels)       LABELS="${2:?}"; shift 2 ;;
    --name)         NAME="${2:?}"; shift 2 ;;
    --cpus)         CPUS="${2:?}"; shift 2 ;;
    --capacity)     CAPACITY="${2:?}"; shift 2 ;;
    --repo)         REPO="${2:?}"; shift 2 ;;
    --job-options)  JOB_OPTIONS="${2:?}"; shift 2 ;;
    --job-privileged) JOB_PRIVILEGED=true; shift ;;
    --bench)       BENCH="${2:?}"; shift 2 ;;
    --reconfigure)  RECONFIGURE=1; shift ;;
    --apt-cache)    APT_CACHE=1; shift ;;
    -h|--help)      sed -n '/^# USAGE/,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "forge-runner : option inconnue : $1" >&2; exit 1 ;;
  esac
done
[[ -n "$FORGE_API" && -n "$(read_token "$TOKEN_FILE")" ]] || { echo "forge-runner : --forge-api et --admin-token-file (non vide) requis" >&2; exit 1; }
[[ -n "$NETWORK" && -n "$PROJECT" ]] || { echo "forge-runner : --network et --project requis (le réseau compose de la forge visée)" >&2; exit 1; }
[[ "$RECONFIGURE" -eq 0 || "$APT_CACHE" -eq 0 ]] || { echo "forge-runner : --reconfigure ou --apt-cache, pas les deux (la recréation repose aussi le cache)" >&2; exit 1; }
[[ "$NAME" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "forge-runner : --name « $NAME » n'est pas un nom d'hôte (lettres, chiffres, . _ -)" >&2; exit 1; }
[[ "$CPUS" =~ ^[0-9]+$ ]] || { echo "forge-runner : --cpus « $CPUS » n'est pas un nombre entier de cœurs" >&2; exit 1; }
[[ -z "$CAPACITY" || "$CAPACITY" =~ ^[1-9][0-9]*$ ]] || { echo "forge-runner : --capacity « $CAPACITY » n'est pas un nombre de jobs (1 ou plus)" >&2; exit 1; }
[[ -z "$REPO" || "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "forge-runner : --repo « $REPO » n'est pas <owner>/<dépôt>" >&2; exit 1; }
# ⚠ les options entrent TELLES QUELLES dans la config YAML du runner : un saut de ligne y poserait une clé
[[ "$JOB_OPTIONS" =~ ^[A-Za-z0-9=:,._/\ -]*$ ]] || { echo "forge-runner : --job-options porte un caractère refusé (lettres, chiffres, espaces et = : , . _ / - seulement)" >&2; exit 1; }
# des jobs privileged ne servent qu'UN dépôt : un label ne cloisonne rien, la portée d'enregistrement si
[[ "$JOB_PRIVILEGED" == false || -n "$REPO" ]] || { echo "forge-runner : --job-privileged exige --repo (un runner privileged ne sert qu'un dépôt)" >&2; exit 1; }
# la portée d'enregistrement : la forge entière, ou le seul dépôt de --repo — le jeton se minte et la
# preuve se lit au même endroit
if [[ -n "$REPO" ]]; then RUNNERS_API="$FORGE_API/repos/$REPO/actions/runners"; else RUNNERS_API="$FORGE_API/admin/actions/runners"; fi
RUNNERS_ROUTE="${RUNNERS_API#"$FORGE_API"}"
# l'environnement prime sur --env-file dans l'interpolation de compose
[[ -z "$CAPACITY" ]] || export PROV_RUNNER_CAPACITY="$CAPACITY"

say() { echo "[forge-runner] $*"; }

# le plafond de mémoire du runner (runner-compose.yml, `mem_limit`) : une part de la mémoire de la
# machine du daemon qui le pose, recalculée à chaque passe — jamais une valeur reçue. Illisible, rien ne
# se pose : compose refuse le fichier sans elle, et aucun runner ne tourne sans plafond.
MEMOIRE="$(runner_memoire "$DOCKER_BIN")" \
  || { say "ÉCHEC : le daemon ne rend pas la mémoire de sa machine ($DOCKER_BIN info) — le plafond de mémoire du runner ne se calcule pas, rien n'est posé"; exit 3; }
say "plafond de mémoire du runner : $((MEMOIRE / 1048576)) Mio, swap compris"

COMPOSE_FICHIERS=(-f "$HERE/runner-compose.yml" -f "$HERE/runner-network.yml")
[[ -z "$BENCH" ]] || COMPOSE_FICHIERS+=(-f "$HERE/runner-compose.bench.yml")
# le volume du runner : son état d'enregistrement, et le jeton d'enregistrement le temps qu'il le lise
ETAT_RUNNER=/data/.runner
JETON_RUNNER=/data/.jeton-enregistrement
compose_runner() {
  LCARS_BENCH_BASE="$BENCH" LCARS_RUNNER_NETWORK="$NETWORK" LCARS_FORGE_URL="$INSTANCE_URL" LCARS_RUNNER_LABELS="$LABELS" LCARS_RUNNER_TOKEN_FILE="$JETON_RUNNER" LCARS_RUNNER_NAME="$NAME" LCARS_RUNNER_CPUS="$CPUS" LCARS_RUNNER_MEMORY="$MEMOIRE" LCARS_RUNNER_JOB_OPTIONS="$JOB_OPTIONS" LCARS_RUNNER_JOB_PRIVILEGED="$JOB_PRIVILEGED" \
    "$DOCKER_BIN" compose --env-file "$PROV_CONSTANTS_FILE" "${COMPOSE_FICHIERS[@]}" -p "$PROJECT" "$@"
}

# l'image d'un label, présente dans le daemon embarqué du runner en place : celui qui joue les jobs
dans_le_runner() { [[ -n "$("$DOCKER_BIN" exec "$1" docker image inspect -f '{{.Id}}' "$2" 2>/dev/null)" ]]; }

check_labels() {
  # une image absente se tire avant d'être refusée : les images publiques n'ont jamais été tirées sur une machine neuve.
  # --reconfigure garde le magasin du runner : une image qui y est déjà ne se tire pas, même absente de la machine
  # (le contrôle sur la machine ne sert qu'à semer un runner neuf). Une image nommée par plusieurs labels ne se
  # regarde qu'une fois.
  local missing=() vues=","
  local entry image en_place="" lu=0
  local IFS=,
  for entry in $LABELS; do
    image="${entry#*docker://}"
    [[ "$image" == "$entry" ]] && continue
    [[ "$vues" != *",$image,"* ]] || continue
    vues+="$image,"
    "$DOCKER_BIN" image inspect "$image" >/dev/null 2>&1 && continue
    if [[ "$RECONFIGURE" -eq 1 ]]; then
      # le runner en place se lit avant sa recréation : un refus tombe avant, le runner garde sa config d'avant
      [[ "$lu" -eq 1 ]] || { en_place="$(compose_runner ps -q act 2>/dev/null || true)"; lu=1; }
      if [[ -n "$en_place" ]] && dans_le_runner "$en_place" "$image"; then
        say "image absente de la machine, présente dans le daemon du runner — gardée, pas de tirage : $image"
        continue
      fi
    fi
    say "image absente, tentative de tirage : $image"
    "$DOCKER_BIN" pull -q "$image" >/dev/null 2>&1 || true
    "$DOCKER_BIN" image inspect "$image" >/dev/null 2>&1 || missing+=("$image")
  done

  if [[ ${#missing[@]} -gt 0 ]]; then
    say "REFUS : image(s) introuvable(s) sur ce daemon, et non tirables : ${missing[*]}"
    say "  un runner annonce le label quand même et rate chaque job qui le demande."
    say "  la bâtir (deploy/pack.sh pose lcars-fleet:<tag>), la tirer d'un registre, ou corriger --labels."
    exit 1
  fi
  say "labels : ${LABELS//,/ }"
}

# --apt-cache ne touche ni au runner ni à ses images : rien à vérifier des labels
[[ "$APT_CACHE" -eq 1 ]] || check_labels

if [[ "$RECONFIGURE" -eq 0 && "$APT_CACHE" -eq 0 ]]; then
  # le jeton d'enregistrement se minte par l'API admin ; un jeton admin peut en être refusé (403), et
  # --reg-token-file apporte alors celui que la forge mint depuis son conteneur
  REG="$(read_token "$REG_FILE")"
  if [[ -n "$REG" ]]; then
    say "jeton d'enregistrement fourni (--reg-token-file), pas d'appel API"
  else
    REG_BODY="$(mktemp)"
    forge_api POST "$RUNNERS_API/registration-token" "$REG_BODY" --token-file "$TOKEN_FILE" -m 10 >/dev/null || true
    REG="$(jq -r '.token // empty' "$REG_BODY" 2>/dev/null || true)"
    rm -f "$REG_BODY"
  fi
  [[ -n "$REG" ]] || {
    say "la forge n'a pas rendu de jeton d'enregistrement (portée du jeton ? --reg-token-file)"
    exit 2
  }
  say "jeton d'enregistrement prêt (${#REG} caractères)"
fi

# La config du runner est un `configs:` a contenu en ligne (runner-compose.yml) : compose >= 2.23.1.
# Plus ancien, `create` echouerait sur une cle inconnue ; le dire avant, avec la version lue. Une
# version illisible laisse `create` trancher.
cv="$("$DOCKER_BIN" compose version --short 2>/dev/null || true)"; cv="${cv#v}"
if [[ "$cv" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] \
   && [[ "$(printf '%s\n' 2.23.1 "${BASH_REMATCH[0]}" | sort -V | head -n1)" != 2.23.1 ]]; then
  say "ÉCHEC : docker compose $cv — le runner exige 2.23.1 ou plus (config en ligne, « configs: content »)"
  exit 3
fi
seed_dind_images() {
  local c="$C" out="" entry image vues=","
  dind_a() { dans_le_runner "$c" "$1"; }
  for _ in $(seq 1 30); do
    out="$("$DOCKER_BIN" exec "$c" docker version --format '{{.Server.Version}}' 2>/dev/null || true)"
    [[ -n "$out" ]] && break
    sleep 2
  done
  [[ -n "$out" ]] || {
    say "REFUS : le daemon embarqué du runner ne rend rien après 60 s — il n'a pas démarré (privileged ?"
    say "  apparmor=rootlesskit ?) ou le chemin vers le daemon avale la sortie de « exec » ; rien ne peut être semé."
    exit 3
  }
  say "daemon embarqué du runner : docker $out"

  local IFS=,
  for entry in $LABELS; do
    image="${entry#*docker://}"
    [[ "$image" == "$entry" ]] && continue
    [[ "$vues" != *",$image,"* ]] || continue
    vues+="$image,"
    dind_a "$image" && continue
    if "$DOCKER_BIN" exec "$c" docker pull -q "$image" >/dev/null 2>&1 && dind_a "$image"; then
      continue
    fi
    say "image locale semée dans le daemon du runner : $image"
    "$DOCKER_BIN" save "$image" 2>/dev/null | "$DOCKER_BIN" exec -i "$c" docker load >/dev/null 2>&1 || true
    dind_a "$image" || {
      say "REFUS : $image absente du daemon du runner après semis — le label qui la nomme serait un mensonge"
      exit 3
    }
  done
  say "magasin du runner : toutes les images des labels sont résolubles"
}

# Le cache apt des jobs : un apt-cacher-ng dans le daemon embarqué, que chaque job joint par
# `lcars-apt-cache` (runner-compose.yml : `--add-host …:host-gateway`, et le script apt qui l'y envoie
# quand il répond). Un dossier apt partagé entre jobs simultanés tue le second sur le verrou (`Could
# not get lock`) ; un proxy sert les deux (banc 2005, 2026-10-17). En réseau HÔTE du daemon : rootless,
# un port publié s'ouvre côté rootlesskit et un job ne le joint pas (« connection refused », mesuré) ;
# en hôte, le cache écoute sur toutes les adresses du daemon, dont celle que `host-gateway` donne au job.
#
# Il n'est jamais une condition de la CI : sans réponse du cache, l'apt d'un job va en direct. Un cache
# qui ne se pose pas, ou qu'un job ne joint pas, est dit et RETIRÉ — 49-forge-runner le voit absent à
# la passe suivante et le repose ; un cache en marche mais injoignable y passerait pour conforme.
# Un cache posé qui se met à répondre en erreur, aucune passe ne le voit : sa garde, son processus 1
# (apt-cache-guard.sh), le relance, ou l'arrête — les jobs vont alors en direct (panne du 2026-11-10 :
# 500 sur InRelease pendant 9 h 30, conteneur `Up`).
ensure_apt_cache() {
  local c="$C" image etat net=lcars-apt-cache-sonde rc=0
  sans_cache() { # sans_cache <pourquoi>
    "$DOCKER_BIN" exec "$c" docker rm -f "$PROV_APT_CACHE" >/dev/null 2>&1 || true
    say "CACHE APT ABSENT : $1 — les jobs vont en direct ; 49-forge-runner le reposera"
  }
  image="$(apt_cache_image)" || { sans_cache "sa recette est illisible ($HERE/apt-cache.Dockerfile)"; return 0; }
  etat="$("$DOCKER_BIN" exec "$c" docker inspect -f '{{.State.Running}} {{.Config.Image}}' "$PROV_APT_CACHE" 2>/dev/null || true)"
  if [[ "$etat" != "true $image" ]]; then
    if [[ -z "$("$DOCKER_BIN" exec "$c" docker image inspect -f '{{.Id}}' "$image" 2>/dev/null)" ]]; then
      say "cache apt des jobs : bâti dans le daemon du runner ($image)"
      # le contexte en archive sur l'entrée standard : la recette et la garde qu'elle copie
      tar -C "$HERE" -cf - apt-cache.Dockerfile apt-cache-guard.sh \
        | "$DOCKER_BIN" exec -i "$c" docker build -q -t "$image" -f apt-cache.Dockerfile - >/dev/null \
        || { sans_cache "il ne se bâtit pas dans le daemon du runner ($image)"; return 0; }
    fi
    "$DOCKER_BIN" exec "$c" docker rm -f "$PROV_APT_CACHE" >/dev/null 2>&1 || true
    # la garde (apt-cache-guard.sh) nomme le runner dans chaque trace de relance ou d'arrêt
    "$DOCKER_BIN" exec "$c" docker run -d --name "$PROV_APT_CACHE" --restart unless-stopped --network host \
      -e "LCARS_APT_CACHE_RUNNER=$NAME ($PROJECT-act-1)" \
      -v lcars-ci-apt-cache:/var/cache/apt-cacher-ng "$image" >/dev/null \
      || { sans_cache "il ne démarre pas dans le daemon du runner"; return 0; }
  fi
  # la preuve : un conteneur sur un réseau à lui, comme un job, reçoit une réponse HTTP du cache — bornée :
  # un cache qui accepte et ne répond pas ne suspend ni cette pose ni l'apply qui l'appelle
  "$DOCKER_BIN" exec "$c" docker network rm "$net" >/dev/null 2>&1 || true
  if ! "$DOCKER_BIN" exec "$c" docker network create "$net" >/dev/null 2>&1; then
    sans_cache "le réseau de sa sonde ne se crée pas dans le daemon du runner ($net) — rien n'a été prouvé"
    return 0
  fi
  "$DOCKER_BIN" exec "$c" docker run --rm --network "$net" --add-host "$PROV_APT_CACHE:host-gateway" "$image" \
    timeout 30 bash -c 'for _ in $(seq 1 15); do
               if exec 3<>"/dev/tcp/$0/3142" 2>/dev/null; then
                 printf "GET /acng-report.html HTTP/1.0\r\n\r\n" >&3; read -r -t 5 l <&3; [[ "$l" == HTTP/* ]] && exit 0
               fi; sleep 1; done; exit 1' "$PROV_APT_CACHE" >/dev/null 2>&1 || rc=$?
  "$DOCKER_BIN" exec "$c" docker network rm "$net" >/dev/null 2>&1 || true
  [[ "$rc" -eq 0 ]] || { sans_cache "un job ne le joint pas ($PROV_APT_CACHE:3142)"; return 0; }
  # les dossiers apt partagés d'avant le cache, et les recettes d'avant celle-ci : plus servis
  "$DOCKER_BIN" exec "$c" docker volume rm lcars-ci-apt-archives lcars-ci-apt-lists >/dev/null 2>&1 || true
  local vieille
  while read -r vieille; do
    [[ -z "$vieille" || "$vieille" == "$image" ]] || "$DOCKER_BIN" exec "$c" docker rmi "$vieille" >/dev/null 2>&1 || true
  done < <("$DOCKER_BIN" exec "$c" docker images --format '{{.Repository}}:{{.Tag}}' lcars/apt-cache 2>/dev/null || true)
  say "cache apt des jobs : en ligne, joint depuis un réseau de job ($image)"
}

# --apt-cache : le runner reste tel quel. ensure_apt_cache dit ce qu'il n'a pas pu poser et rend 0 :
# l'appelant relit l'état du cache.
if [[ "$APT_CACHE" -eq 1 ]]; then
  C="$(compose_runner ps -q act)"
  [[ -n "$C" ]] || { say "ÉCHEC : aucun runner en marche dans le projet $PROJECT (compose ps -q act) — rien où poser le cache apt"; exit 3; }
  ensure_apt_cache
  exit 0
fi

# --reconfigure : la config (configs: de runner-compose.yml) a changé, l'enregistrement non. `up
# --force-recreate` reprend le conteneur avec la config de cette passe et garde ses volumes : un `down -v`
# viderait aussi le magasin `dind` — images des labels et caches des jobs — et le run suivant re-
# téléchargerait tout ce que ces caches évitent.
if [[ "$RECONFIGURE" -eq 1 ]]; then
  compose_runner up -d --no-deps --force-recreate act || { say "ÉCHEC : le runner ne se recrée pas (sortie de compose au-dessus)"; exit 3; }
  C="$(compose_runner ps -q act)"
  [[ -n "$C" ]] || { say "ÉCHEC : compose a recréé le runner du projet $PROJECT et ne le rend pas (compose ps -q act)"; exit 3; }
  seed_dind_images
  ensure_apt_cache
  say "runner reconfiguré (projet $PROJECT) — enregistrement, images et caches gardés"
  exit 0
fi
compose_runner down -v >/dev/null 2>&1 || true
compose_runner create || { say "ÉCHEC : le runner ne se crée pas (sortie de compose au-dessus)"; exit 3; }
C="$(compose_runner ps -aq act)"
[[ -n "$C" ]] || { say "ÉCHEC : compose a créé le runner du projet $PROJECT et ne le rend pas (compose ps -aq act)"; exit 3; }
# le jeton entre dans le volume avant le premier démarrage, au compte de l'image rootless (uid 1000) :
# ni argv, ni environnement du conteneur
PLI="$(mktemp -d)"
( umask 077; printf '%s' "$REG" > "$PLI/${JETON_RUNNER##*/}" )
RC_JETON=0
tar -C "$PLI" --owner=1000 --group=1000 -cf - "${JETON_RUNNER##*/}" | "$DOCKER_BIN" cp - "$C:${JETON_RUNNER%/*}" || RC_JETON=$?
rm -rf "$PLI"
[[ "$RC_JETON" -eq 0 ]] || { say "ÉCHEC : le jeton d'enregistrement n'entre pas dans le runner ($JETON_RUNNER)"; exit 3; }
# le daemon embarqué prend ses réseaux ailleurs que le daemon de la machine : par défaut, les deux
# puisent dans 172.17–31, et le premier réseau d'un job (172.18.0.0/16) recouvre celui de la forge sur
# un poste neuf. L'adresse du cache que le runner donne au job (son IP, 172.18.0.2) désigne alors le
# job lui-même : « Failed to restore … ECONNREFUSED » (beta). 198.18/16 (RFC 2544, bancs de test
# réseau) n'est ni un pool par défaut de docker ni l'adresse d'un réseau local.
PLI="$(mktemp -d)"
mkdir -p "$PLI/.config/docker"
printf '%s\n' '{"default-address-pools":[{"base":"198.18.0.0/16","size":24}]}' > "$PLI/.config/docker/daemon.json"
RC_DAEMON=0
tar -C "$PLI" --owner=1000 --group=1000 -cf - .config | "$DOCKER_BIN" cp - "$C:/home/rootless" || RC_DAEMON=$?
rm -rf "$PLI"
[[ "$RC_DAEMON" -eq 0 ]] || { say "ÉCHEC : la configuration du daemon embarqué n'entre pas dans le runner (/home/rootless/.config/docker/daemon.json)"; exit 3; }
compose_runner start || { say "ÉCHEC : le runner ne démarre pas (sortie de compose au-dessus)"; exit 3; }
say "runner lancé (projet $PROJECT, réseau $NETWORK)"

# le daemon embarqué du runner démarre vide : les images publiques, il les tire ; les images
# locales que pack.sh pose sans les publier, il ne peut pas les connaître — elles sont semées
seed_dind_images
ensure_apt_cache

# la preuve d'enregistrement : l'id que ce runner écrit en s'enregistrant, lu dans la liste de la forge ;
# une liste non vide ne prouve rien, un runner d'avant hors ligne y figure encore
SEEN=0
PROBE_HTTP=""
ID=""
BODY="$(mktemp)"
for _ in $(seq 1 20); do
  sleep 3
  if [[ -z "$ID" ]]; then
    ID="$("$DOCKER_BIN" exec "$C" cat "$ETAT_RUNNER" 2>/dev/null | jq -r '.id // empty' 2>/dev/null || true)"
    [[ "$ID" =~ ^[0-9]+$ ]] || { ID=""; continue; }
    "$DOCKER_BIN" exec "$C" rm -f "$JETON_RUNNER" || say "le jeton d'enregistrement reste dans le volume du runner ($JETON_RUNNER)"
  fi
  PROBE_HTTP="$(forge_api GET "$RUNNERS_API" "$BODY" --token-file "$TOKEN_FILE" -m 5)" || true
  [[ ! "$PROBE_HTTP" =~ ^(401|403)$ ]] || break
  [[ "$PROBE_HTTP" == "200" ]] || continue
  if jq -e --argjson id "$ID" '.runners // [] | any(.id == $id)' "$BODY" >/dev/null 2>&1; then
    SEEN=1; say "enregistré : la forge liste ce runner (id $ID)"; break
  fi
done
rm -f "$BODY"

if [[ "$SEEN" -ne 1 ]]; then
  if [[ -z "$ID" ]]; then
    say "ÉCHEC : le runner ne s'est pas enregistré après 60 s ($ETAT_RUNNER absent) — $DOCKER_BIN logs $C dit pourquoi"
    exit 3
  fi
  if [[ "$PROBE_HTTP" =~ ^(401|403)$ ]]; then
    say "NON VÉRIFIÉ (HTTP $PROBE_HTTP sur $RUNNERS_ROUTE — portée du jeton) : le runner s'est enregistré"
    say "  (id $ID), cette sonde ne peut pas dire que la forge le liste."
    exit 0
  fi
  say "ÉCHEC : la forge ne liste pas ce runner (id $ID) après 60 s (HTTP ${PROBE_HTTP:-?})"
  exit 3
fi

say "runner opérationnel — labels servis : $LABELS${REPO:+ — jobs du seul dépôt $REPO}"
