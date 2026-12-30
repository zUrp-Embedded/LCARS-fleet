#!/usr/bin/env bash
# dérive le roster (roles.auto.tfvars.json) de la recette forge depuis un catalogue
#
# USAGE  enroll-catalogue.sh --tofu-dir <dir> [--catalogue <racine>] [--image <img> | --release <bin> | --repo <runtime>]
#   --tofu-dir    la recette qui reçoit roles.auto.tfvars.json
#   --catalogue   la racine du catalogue lu ; sans elle, l'image ou la release lit le sien
#   --image       le roster est demandé à l'image (docker run … roles-tfvars) : rien à compiler sur l'hôte
#   --release     le roster est demandé à la release posée (eval Fleet.Roster)
#   --repo        le roster est compilé depuis les sources (mix) ; défaut quand ni image ni release
#   ENV   DOCKER_BIN  la CLI docker de --image (défaut : docker)
#   SORTIE  le catalogue lu, le fichier écrit, les rôles et l'org, une ligne chacun
#   EXIT  0 · 1 arguments, jq absent ou source illisible · 2 roster non rendu ou vide · 3 tofu-dir absent ou non inscriptible
#
# Il n'écrit aucune recette : un catalogue est la pièce qu'un opérateur remplace, et générer la
# recette depuis lui donnerait à un fichier remplaçable l'autorité d'élargir ses propres droits.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CATALOGUE=""
TOFU_DIR=""
IMAGE=""
REPO=""
RELEASE=""
DOCKER_BIN="${DOCKER_BIN:-docker}"

say() { echo "[enroll-catalogue] $*"; }
die() { echo "[enroll-catalogue] ERREUR: $1" >&2; exit "${2:-1}"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --catalogue) CATALOGUE="${2:?}"; shift 2 ;;
    --tofu-dir)  TOFU_DIR="${2:?}";  shift 2 ;;
    --image)     IMAGE="${2:?}";     shift 2 ;;
    --repo)      REPO="${2:?}";      shift 2 ;;
    --release)   RELEASE="${2:?}";   shift 2 ;;
    -h|--help)   sed -n '2,/^[^#]/{/^[^#]/!s/^# \{0,1\}//p;}' "${BASH_SOURCE[0]}"; exit 0 ;;
    *)           die "argument inconnu: $1" ;;
  esac
done

[[ -n "$CATALOGUE" || -n "$IMAGE" || -n "$RELEASE" ]] || die "--catalogue <root> requis (ou --image / --release, qui portent le sien)"
[[ -n "$TOFU_DIR"  ]] || die "--tofu-dir <dir> requis"
[[ -d "$TOFU_DIR"  ]] || die "tofu-dir introuvable: $TOFU_DIR" 3
command -v jq >/dev/null 2>&1 || die "jq requis sur cette machine : le roster se valide et se lit par lui (apt install jq)"

[[ -n "$CATALOGUE" && -d "$CATALOGUE" ]] && CATALOGUE="$(cd "$CATALOGUE" && pwd)"
LU="${CATALOGUE:-son catalogue livré}"

[[ -n "$REPO" || -n "$IMAGE" || -n "$RELEASE" ]] || REPO="$(cd "$HERE/../../runtime" && pwd)"

# ⚠ LA CAUSE D'UN ECHEC EST SUR LE STDERR DE LA SOURCE, ET ELLE EST GARDEE (B-01, banc 2003) : jeté,
# il laissait « la release ne rend pas le roster » sans rien d'autre, et le premier passage d'une
# installation vierge échouait sans dire pourquoi — la commande rejouée à la main réussissait.
# Le stderr d'un succès ne se montre pas : il n'y a rien à expliquer.
ERR="$(mktemp)" || die "mktemp impossible : la cause d'un échec ne pourrait pas être gardée" 1
trap 'rm -f "$ERR"' EXIT
# La fin du stderr d'abord, le constat EN DERNIER : l'installeur ne montre que les dernières lignes
# d'un geste (`prov_dump_last`), et une phrase posée avant 4 000 caractères de pile sortirait de
# l'écran.
# Un stderr fleuve est coupé au MILIEU : une pile Elixir dit sa cause en TÊTE (`** (File.Error) …`),
# un script dit la sienne en dernier ; les deux bouts restent.
echoue() { # echoue <constat> — sort en 2
  local c; c="$(<"$ERR")"
  (( ${#c} <= 4000 )) || c="${c:0:2000}"$'\n'"[…]"$'\n'"${c: -2000}"
  if [[ -n "$c" ]]; then
    printf '%s\n' "$c" >&2
    die "$1 — sa sortie d'erreur est ci-dessus" 2
  fi
  die "$1 (sortie d'erreur vide)" 2
}

if [[ -n "$IMAGE" ]]; then
  SRC="image $IMAGE"
  MOUNT=()
  [[ -n "$CATALOGUE" && -d "$CATALOGUE" ]] && MOUNT=(-v "$CATALOGUE:$CATALOGUE:ro")
  TFVARS="$("$DOCKER_BIN" run --rm ${MOUNT[@]+"${MOUNT[@]}"} "$IMAGE" roles-tfvars ${CATALOGUE:+"$CATALOGUE"} 2>"$ERR")" \
    || echoue "l'image ne rend pas le roster de $LU"
elif [[ -n "$RELEASE" ]]; then
  SRC="release $RELEASE"
  [[ -x "$RELEASE" ]] || die "release non exécutable : $RELEASE" 1
  # L'expression évaluée est une CONSTANTE : la racine voyage dans l'environnement. Interpolée dans
  # `eval_tfvars("…")`, un `"` ou un `#{…}` du chemin serait du code exécuté par la release.
  TFVARS="$(env HOME="${TMPDIR:-/tmp}" RELEASE_TMP="${TMPDIR:-/tmp}" LCARS_TOOL_EVAL=1 \
              LCARS_TOOL_ARG="$CATALOGUE" \
              "$RELEASE" eval 'Fleet.Roster.eval_tfvars(case System.get_env("LCARS_TOOL_ARG", "") do "" -> Fleet.Catalogue.root(); r -> r end)' \
              2>"$ERR")" \
    || echoue "la release ne rend pas le roster de $LU"
else
  SRC="depot $REPO"
  [[ -f "$REPO/mix.exs" ]] || die "pas de mix.exs dans $REPO (--image pour une installation livrée)" 1
  ( cd "$REPO" && mix compile ) >/dev/null 2>"$ERR" || echoue "le dépôt $REPO ne compile pas"
  TFVARS="$(cd "$REPO" && mix lcars.catalogue.roles "$CATALOGUE" --tfvars 2>"$ERR")" \
    || echoue "mix ne rend pas le roster de $LU"
fi

[[ -n "$TFVARS" ]] || die "roster vide pour $LU" 2
# une lecture : la validation, les rôles système devant les rôles métier sans doublon, puis l'org
LECTURE="$(jq -r 'if ((.roles // []) | length) == 0 then error("roster sans rôle") else
                    ((.system_roles // []) + .roles | reduce .[] as $r ([]; if index([$r]) then . else . + [$r] end) | join(" ")),
                    (.org // "")
                  end' <<<"$TFVARS" 2>/dev/null)" \
  || die "roster illisible ou sans rôle pour $LU" 2
{ read -r ROLES_LINE; read -r ORG_LINE || true; } <<<"$LECTURE"

DEST="$TOFU_DIR/roles.auto.tfvars.json"
TMP="$DEST.tmp.$$"
printf '%s\n' "$TFVARS" > "$TMP" || die "écriture impossible dans $TOFU_DIR" 3
mv -f "$TMP" "$DEST" || die "écriture impossible dans $TOFU_DIR" 3

say "catalogue : $LU (lu via $SRC)"
say "écrit     : $DEST"
say "rôles     : $ROLES_LINE"
say "org       : ${ORG_LINE:-<non déclarée>}"
