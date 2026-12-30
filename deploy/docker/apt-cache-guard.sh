#!/usr/bin/env bash
# la garde du cache apt des jobs CI — apt-cacher-ng en enfant, relancé quand lui seul répond en erreur à ce que l'amont sert en direct
#
# USAGE  apt-cache-guard.sh <commande du cache…>
#   Le processus 1 du conteneur du cache (apt-cache.Dockerfile) : il lance le cache, et toutes les
#   LCARS_APT_CACHE_GUARD_EVERY secondes demande chaque requête de contrôle par le cache. Une réponse
#   5xx du cache se compare à la même requête en direct :
#     - l'amont la sert (2xx) : le cache est en faute — il est RELANCÉ (le geste qui a levé la panne du
#       2026-11-10) ; en faute encore au contrôle qui suit sa relance, il est ARRÊTÉ : son port se ferme,
#       et l'apt de chaque job va en direct (lcars-proxy-detect, runner-compose.yml) ; il est relancé et
#       recontrôlé LCARS_APT_CACHE_GUARD_PAUSE secondes plus tard ;
#     - l'amont échoue aussi : le cache n'est pas en cause, il est gardé tel quel.
#   Chaque relance et chaque arrêt écrivent une ligne sur la sortie de la garde (`docker logs` du
#   conteneur du cache) : la date, le runner, la requête, le code du cache et celui de l'amont.
#   Un cache qui meurt de lui-même fait sortir la garde avec son code : docker relance le conteneur.
#
#   À chaque contrôle aussi, la garde confronte les listes que le cache détient à ce que l'amont annonce
#   (expirer_perimees) : pour chaque suite rangée (…/dists/<suite>/InRelease, ou Release), elle lit en
#   direct le même fichier à l'URL d'origine que le cache a notée dans son .head (X-Original-Source), et
#   tout fichier rangé de la suite dont la taille ou le SHA256 n'est pas celui qu'il annonce — et ce
#   fichier lui-même s'il a changé — est RETIRÉ du cache, son .head avec : la requête suivante d'un job
#   le refait chercher à l'amont. C'est le geste qui a levé les « Hash Sum mismatch » et « File has
#   unexpected size » du 2026-11-24, que le cache resservait pendant des heures alors que l'amont servait
#   le bon fichier. Un fichier plus court que la taille de son .head est en cours d'écriture : il est
#   laissé au cache. L'amont injoignable : rien n'est retiré. Chaque retrait écrit une ligne : la date,
#   le runner, l'URL du fichier, sa taille et son empreinte, et celles que l'amont annonce.
#
# ENVIRONNEMENT
#   LCARS_APT_CACHE_RUNNER         le runner qui porte ce cache, nommé dans chaque trace (forge-runner.sh le pose)
#   LCARS_APT_CACHE_GUARD_URLS     les requêtes de contrôle, séparées par des espaces (défaut : InRelease
#                                  de noble sur archive.ubuntu.com et de noble-security sur security.ubuntu.com)
#   LCARS_APT_CACHE_GUARD_EVERY    secondes entre deux contrôles (défaut 120)
#   LCARS_APT_CACHE_GUARD_PAUSE    secondes d'arrêt d'un cache que sa relance n'a pas remis en service (défaut 600)
#   LCARS_APT_CACHE_GUARD_TIMEOUT  borne de chaque requête, en secondes (défaut 20)
#   LCARS_APT_CACHE_PROXY          le cache vu de la garde (défaut http://127.0.0.1:3142)
#   LCARS_APT_CACHE_DIR            le répertoire où le cache range ses fichiers (défaut /var/cache/apt-cacher-ng)
#
# La borne : un contrôle dure au plus TIMEOUT × (2 × requêtes de contrôle + suites rangées) secondes.
# Une erreur du cache est vue au plus EVERY + cette durée après son début — 200 s avec les défauts et un
# cache sans suite, 360 s avec huit —, le cache relancé dans la foulée ; une relance qui n'a pas suffi
# le fait arrêter au contrôle suivant. Une liste périmée est retirée au plus EVERY + cette même durée
# après que l'amont sert le bon fichier ; un `apt-get update` lancé ensuite la reçoit de l'amont. Toute
# requête est bornée : un cache qui accepte la connexion sans répondre ne suspend pas la garde.

set -uo pipefail

[[ $# -gt 0 ]] || { echo "apt-cache-guard : la commande du cache est requise" >&2; exit 64; }

RUNNER="${LCARS_APT_CACHE_RUNNER:-runner inconnu}"
URLS="${LCARS_APT_CACHE_GUARD_URLS:-http://archive.ubuntu.com/ubuntu/dists/noble/InRelease http://security.ubuntu.com/ubuntu/dists/noble-security/InRelease}"
EVERY="${LCARS_APT_CACHE_GUARD_EVERY:-120}"
PAUSE="${LCARS_APT_CACHE_GUARD_PAUSE:-600}"
TIMEOUT="${LCARS_APT_CACHE_GUARD_TIMEOUT:-20}"
PROXY="${LCARS_APT_CACHE_PROXY:-http://127.0.0.1:3142}"
CACHE_DIR="${LCARS_APT_CACHE_DIR:-/var/cache/apt-cacher-ng}"

trace() { printf '%s lcars-apt-cache, runner %s : %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$RUNNER" "$*"; }

CACHE_PID=""
SOMME=""
lancer() { "$@" & CACHE_PID=$!; }
arreter() {
  [[ -n "$CACHE_PID" ]] || return 0
  kill -TERM "$CACHE_PID" 2>/dev/null || true
  wait "$CACHE_PID" 2>/dev/null || true
  CACHE_PID=""
}
fin() { [[ -z "$SOMME" ]] || kill "$SOMME" 2>/dev/null || true; arreter; exit 0; }
trap fin TERM INT

# dormir <s> : rend la main au bout de <s> secondes, ou plus tôt si le cache meurt — la garde sort
# alors avec son code, et docker relance le conteneur comme il relançait le cache seul
dormir() {
  sleep "$1" & SOMME=$!
  if [[ -n "$CACHE_PID" ]]; then wait -n "$SOMME" "$CACHE_PID" 2>/dev/null || true; else wait "$SOMME" 2>/dev/null || true; fi
  if [[ -n "$CACHE_PID" ]] && ! kill -0 "$CACHE_PID" 2>/dev/null; then
    local rc=0; wait "$CACHE_PID" 2>/dev/null || rc=$?
    kill "$SOMME" 2>/dev/null || true
    trace "le cache s'est arrêté de lui-même (code $rc) — le conteneur sort, docker le relance"
    exit "$((rc == 0 ? 1 : rc))"
  fi
  kill "$SOMME" 2>/dev/null || true
  wait "$SOMME" 2>/dev/null || true
  SOMME=""
}

# le code HTTP d'une requête, 000 sans réponse dans la borne. `--noproxy ''` : un no_proxy de
# l'environnement ne détourne pas la requête du cache ; `--noproxy '*'` : ni un http_proxy celle de l'amont.
par_le_cache() { curl -s -o /dev/null -w '%{http_code}' -m "$TIMEOUT" --proxy "$PROXY" --noproxy '' "$1" 2>/dev/null || true; }
en_direct()    { curl -s -o /dev/null -w '%{http_code}' -m "$TIMEOUT" --noproxy '*' "$1" 2>/dev/null || true; }

# controler → FAUTE (la requête, le code du cache et celui de l'amont) et rc 1 si le cache répond 5xx
# à une requête que l'amont sert ; rc 0 sinon
FAUTE=""
AMONT_EN_PANNE=0
controler() {
  local url du_cache direct amont_vu=0
  FAUTE=""
  for url in $URLS; do
    du_cache="$(par_le_cache "$url")"
    [[ "$du_cache" == 5[0-9][0-9] ]] || continue
    direct="$(en_direct "$url")"
    if [[ "$direct" == 2[0-9][0-9] ]]; then
      FAUTE="GET $url → $du_cache par le cache, $direct en direct"
      AMONT_EN_PANNE=0
      return 1
    fi
    amont_vu=1
    [[ "$AMONT_EN_PANNE" -eq 1 ]] \
      || trace "GET $url → $du_cache par le cache, ${direct/#000/sans réponse} en direct — l'amont échoue aussi, le cache n'est pas en cause : gardé"
  done
  AMONT_EN_PANNE="$amont_vu"
  return 0
}

# entete <fichier rangé> <champ> → la valeur du champ dans le .head du fichier (en-tête HTTP, fins CRLF)
entete() { sed -n "s/^$2: *\([^[:space:]]*\).*\$/\1/Ip" "$1.head" 2>/dev/null | head -n 1; }

# annonces <InRelease|Release> → « <sha256> <taille> <chemin> » par fichier du bloc SHA256:
annonces() { awk '/^SHA256:/ { s = 1; next } s && /^ / { print $1, $2, $3; next } { s = 0 }' "$1"; }

# empreinte <fichier> → EMPREINTE « <taille> <sha256> » ; rc 1 s'il n'est plus là. Mémorisée d'un
# contrôle à l'autre tant que la taille et la date du fichier ne changent pas : chaque liste n'est
# relue qu'une fois par version
declare -A EMPREINTES=()
EMPREINTE=""
empreinte() {
  local cle sha
  cle="$(stat -c '%s %Y' -- "$1" 2>/dev/null)" || return 1
  if [[ "${EMPREINTES[$1]:-}" != "$cle "* ]]; then
    sha="$(sha256sum < "$1" 2>/dev/null)" || return 1
    EMPREINTES[$1]="$cle ${sha%% *}"
  fi
  read -r EMPREINTE _ sha <<<"${EMPREINTES[$1]}"
  EMPREINTE="$EMPREINTE $sha"
}

# expirer <fichier> <ce que l'amont annonce : « <taille> <sha256> »> — le retirer du cache, son .head avec
expirer() {
  local url vu="$EMPREINTE"
  url="$(entete "$1" X-Original-Source)"
  rm -f -- "$1" "$1.head"
  unset 'EMPREINTES[$1]'
  trace "${url:-$1} : ${vu/ / octets, sha256 } dans le cache, l'amont annonce ${2/ / octets, sha256 } — retiré du cache, la requête suivante d'un job le prend à l'amont"
}

# expirer_perimees — chaque suite rangée confrontée à son InRelease (ou Release) servi en direct
expirer_perimees() {
  local ref suite url amont sha taille chemin f long sha_amont
  [[ -d "$CACHE_DIR" ]] || return 0
  amont="$(mktemp)" || return 0
  while IFS= read -r -d '' ref; do
    suite="${ref%/*}"
    # une suite rangée sous ses deux noms se confronte une fois, par InRelease
    [[ "${ref##*/}" == Release && -f "$suite/InRelease" ]] && continue
    url="$(entete "$ref" X-Original-Source)"
    [[ "$url" == http://* ]] || continue
    # l'amont injoignable ou en erreur : rien n'est retiré
    curl -sf -o "$amont" -m "$TIMEOUT" --noproxy '*' "$url" 2>/dev/null || continue
    while read -r sha taille chemin; do
      # une annonce qui sortirait de la suite n'est pas suivie
      [[ "$sha" =~ ^[0-9a-f]{64}$ && "$taille" =~ ^[0-9]+$ && -n "$chemin" && "$chemin" != /* && "/$chemin/" != */../* ]] || continue
      f="$suite/$chemin"
      [[ -f "$f" ]] && empreinte "$f" || continue
      [[ "$EMPREINTE" == "$taille $sha" ]] && continue
      # plus court que la taille de son .head : le cache l'écrit encore
      long="$(entete "$f" Content-Length)"
      [[ "$long" =~ ^[0-9]+$ ]] && (( ${EMPREINTE%% *} < long )) && continue
      expirer "$f" "$taille $sha"
    done < <(annonces "$amont")
    if ! cmp -s "$ref" "$amont" && empreinte "$ref"; then
      sha_amont="$(sha256sum < "$amont")"
      expirer "$ref" "$(stat -c %s "$amont") ${sha_amont%% *}"
    fi
  done < <(find "$CACHE_DIR" -path '*/dists/*' -type f \( -name InRelease -o -name Release \) -print0 2>/dev/null)
  rm -f "$amont"
}

lancer "$@"
RELANCE=0
while :; do
  dormir "$EVERY"
  expirer_perimees
  if controler; then RELANCE=0; continue; fi
  if [[ "$RELANCE" -eq 0 ]]; then
    trace "$FAUTE — cache relancé"
    arreter; lancer "$@"; RELANCE=1
    continue
  fi
  # relancé au contrôle d'avant, en faute encore : la relance ne le remet pas en service
  trace "$FAUTE — en faute encore après sa relance : cache arrêté, l'apt des jobs va en direct ; relancé dans ${PAUSE} s"
  arreter
  dormir "$PAUSE"
  trace "$FAUTE au dernier contrôle — cache relancé après ${PAUSE} s d'arrêt, recontrôlé dans ${EVERY} s"
  lancer "$@"
done
