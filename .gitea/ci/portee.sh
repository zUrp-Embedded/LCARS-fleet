#!/usr/bin/env bash
# la portée d'un commit : les suites que son diff peut casser, d'après la carte .gitea/ci/portees
#
# USAGE  .gitea/ci/portee.sh calculer [--sha S] [--main REF] [--evenement E] [--sortie F]
#        .gitea/ci/portee.sh controler
#        .gitea/ci/portee.sh suites <portée>...     les suites de ces portées, une par ligne (union)
#        .gitea/ci/portee.sh shell <portée>...      les fichiers shell de leurs chemins, une par ligne
#        .gitea/ci/portee.sh ci                     controler, puis calculer pour le job (l'évènement
#                                                   de GITHUB_EVENT_NAME, la sortie dans GITHUB_OUTPUT)
#   --carte F   avant la commande : une autre carte que .gitea/ci/portees
#
#   calculer  prend les chemins changés entre S (défaut HEAD) et sa base de fusion avec REF (défaut
#             origin/main), retient l'union des portées qu'ils touchent, et imprime la portée retenue,
#             les suites jouées et les suites sautées. Le gate complet est retenu quand un chemin
#             n'appartient à aucune portée, quand le diff touche .gitea/, un CLAUDE.md ou un .lcars.json,
#             quand il est vide, quand la base de fusion ne se calcule pas, et pour tout évènement autre
#             que pull_request et workflow_dispatch — un push sur main d'abord. La portée ne dépend que
#             de S et de sa base de fusion : pull_request et workflow_dispatch retiennent la même.
#             Avec --sortie, la ligne `portee=<noms>` y est ajoutée — vide pour le gate complet.
#   controler tient la carte contre l'arbre : son en-tête dit ce qui le fait rougir.
#   EXIT  0 · 1 contrôle rouge, ou carte illisible · 2 usage refusé
set -euo pipefail

ARBRE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CARTE="$ARBRE/.gitea/ci/portees"
export LANG=C.UTF-8 LC_ALL=C.UTF-8

usage() { echo "ÉCHEC: $1 — usage : portee.sh [--carte F] calculer|controler|suites|shell|ci …" >&2; exit 2; }

if [[ "${1:-}" == "--carte" ]]; then
  [[ -n "${2:-}" ]] || usage "--carte sans fichier"
  CARTE="$2"
  shift 2
fi
[[ -f "$CARTE" ]] || { echo "ÉCHEC: carte des portées introuvable : $CARTE" >&2; exit 1; }

# Les chemins qui rejouent tout, quelle que soit la carte : la CI elle-même (la carte et son contrôle
# sont sous .gitea/), les conventions que lisent les pods et la déclaration du projet.
hors_tout() {
  case "$1" in
    .gitea/*|CLAUDE.md|*/CLAUDE.md|.lcars.json|*/.lcars.json) return 0 ;;
  esac
  return 1
}

# La porte qui joue un fichier de test, comme les portes le découvrent ; vide : ce n'est pas un test.
porte_de() {
  case "$1" in
    deploy/tests/*.bats) echo deploy ;;
    runtime/test/*.bats|runtime/git-hooks/tests/*.bats|.claude/skills/*/tests/*.bats) echo shell_gate ;;
    runtime/test/*_test.py) echo shell_gate ;;
    runtime/test/*_test.exs) echo exunit ;;
    *.bats|*_test.py|*/test_*.py|test_*.py|*_test.exs) echo autre ;;
    *) echo "" ;;
  esac
}
ETAPES="shellcheck go7 ruff contrats"
etape_nommee() { [[ " $ETAPES " == *" $1 "* ]]; }

# Un chemin de la carte couvre un fichier : un dossier (finit par /) par préfixe, un fichier à l'égal.
couvre() { if [[ "$1" == */ ]]; then [[ "$2" == "$1"* ]]; else [[ "$2" == "$1" ]]; fi; }

# ─── LA CARTE ────────────────────────────────────────────────────────────────────────────────────
POPULATION=()
NOMS=()
declare -A CHEMINS=() SUITES=() SUPPORTS=() CONTROLES=() IGNORES=()
lire_carte() {
  local n=0 ligne mot1 mot2 reste courante=""
  while IFS= read -r ligne || [[ -n "$ligne" ]]; do
    n=$((n + 1))
    ligne="${ligne%%#*}"
    read -r mot1 mot2 reste <<<"$ligne" || true
    [[ -n "${mot1:-}" ]] || continue
    case "$mot1" in
      population)
        [[ -n "${mot2:-}" && -z "${reste:-}" ]] || { echo "ÉCHEC: carte, ligne $n : population <chemin>" >&2; exit 1; }
        POPULATION+=("$mot2") ;;
      portee)
        [[ "${mot2:-}" =~ ^[a-z0-9][a-z0-9-]*$ && -z "${reste:-}" ]] || { echo "ÉCHEC: carte, ligne $n : portee <nom> (minuscules, chiffres, -)" >&2; exit 1; }
        [[ -z "${CHEMINS[$mot2]+x}" ]] || { echo "ÉCHEC: carte, ligne $n : la portée « $mot2 » est déclarée deux fois" >&2; exit 1; }
        courante="$mot2"; NOMS+=("$mot2")
        CHEMINS[$mot2]=""; SUITES[$mot2]=""; SUPPORTS[$mot2]=""; CONTROLES[$mot2]=""; IGNORES[$mot2]="" ;;
      chemin|suite|support)
        [[ -n "$courante" ]] || { echo "ÉCHEC: carte, ligne $n : « $mot1 » hors d'une portée" >&2; exit 1; }
        [[ -n "${mot2:-}" && -z "${reste:-}" ]] || { echo "ÉCHEC: carte, ligne $n : $mot1 <un seul mot>" >&2; exit 1; }
        case "$mot1" in
          chemin) CHEMINS[$courante]+="$mot2"$'\n' ;;
          suite) SUITES[$courante]+="$mot2"$'\n' ;;
          support) SUPPORTS[$courante]+="$mot2"$'\n' ;;
        esac ;;
      controle|ignore)
        [[ -n "$courante" ]] || { echo "ÉCHEC: carte, ligne $n : « $mot1 » hors d'une portée" >&2; exit 1; }
        [[ -n "${mot2:-}" && -n "${reste:-}" ]] || { echo "ÉCHEC: carte, ligne $n : $mot1 <fichier> <motif> — le motif dit pourquoi" >&2; exit 1; }
        if [[ "$mot1" == controle ]]; then CONTROLES[$courante]+="$mot2"$'\n'; else IGNORES[$courante]+="$mot2"$'\n'; fi ;;
      *) echo "ÉCHEC: carte, ligne $n : déclaration inconnue « $mot1 »" >&2; exit 1 ;;
    esac
  done <"$CARTE"
  [[ "${#NOMS[@]}" -gt 0 ]] || { echo "ÉCHEC: la carte $CARTE ne déclare aucune portée" >&2; exit 1; }
}
lignes() { [[ -z "$1" ]] || printf '%s' "$1"; }
existe_portee() { [[ -n "${CHEMINS[$1]+x}" ]]; }

# Les suites d'une liste de portées, union sans doublon, dans l'ordre de la carte.
union_suites() {
  local p
  for p in "$@"; do lignes "${SUITES[$p]}"; done | awk '!vu[$0]++'
}

# Les fichiers suivis que les chemins de ces portées couvrent.
fichiers_de() {
  local -a specs=()
  local p c
  for p in "$@"; do
    while IFS= read -r c; do [[ -z "$c" ]] || specs+=("$c"); done <<<"${CHEMINS[$p]}"
  done
  [[ "${#specs[@]}" -gt 0 ]] || return 0
  git -C "$ARBRE" ls-files -- "${specs[@]}"
}

# Les fichiers shell de ces chemins, choisis comme le plancher de shell_gate.sh : l'extension, ou un
# shebang bash/sh pour une entrée qui n'en a pas.
shell_de() {
  local f first
  while IFS= read -r f; do
    [[ -n "$f" && -f "$ARBRE/$f" ]] || continue
    case "$f" in
      *.sh|*.bash|*.bats) printf '%s\n' "$f"; continue ;;
    esac
    first=""
    IFS= read -r first <"$ARBRE/$f" || true
    if [[ "$first" =~ ^#!.*(bash|[^a-z]sh)([[:space:]]|$) ]]; then printf '%s\n' "$f"; fi
  done < <(fichiers_de "$@")
}

# ─── CALCULER ────────────────────────────────────────────────────────────────────────────────────
# Tout ce que le gate complet joue, en suites : ses étapes nommées, et chaque fichier de test de ses
# corpus. Une portée en joue une partie ; le reste est sauté, et nommé.
inventaire_complet() {
  printf '%s\n' "deploy/gate.sh : shellcheck plancher de deploy/" "deploy/gate.sh : GO-7 de deploy/" \
    "format --check-formatted" "compile --warnings-as-errors" "credo --strict" "ExUnit --cover (le seuil de couverture)" \
    shellcheck go7 ruff "shell_gate : token-saver lcars_tests" contrats "lcars.topology --check" dialyzer "sobelow --exit High"
  local f
  while IFS= read -r f; do
    case "$(porte_de "$f")" in deploy|shell_gate|exunit) printf '%s\n' "$f" ;; esac
  done < <(git -C "$ARBRE" ls-files -- deploy/tests runtime/test runtime/git-hooks/tests '.claude/skills/*/tests/*' | sort)
}

calculer() {
  local sha_ref="HEAD" main_ref="origin/main" evenement="${GITHUB_EVENT_NAME:-}" sortie=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --sha) sha_ref="${2:-}"; shift 2 ;;
      --main) main_ref="${2:-}"; shift 2 ;;
      --evenement) evenement="${2:-}"; shift 2 ;;
      --sortie) sortie="${2:-}"; shift 2 ;;
      *) usage "option inconnue « $1 »" ;;
    esac
  done
  local sha base="" raison="" chemin p c
  sha="$(git -C "$ARBRE" rev-parse --verify --quiet "${sha_ref}^{commit}")" || { echo "ÉCHEC: « $sha_ref » n'est pas un commit de $ARBRE" >&2; exit 1; }
  local -a changes=() retenues=()
  declare -A touchees=()

  case "$evenement" in
    pull_request|workflow_dispatch) ;;
    push) raison="un push : chaque fusion sur main rejoue le gate complet" ;;
    "") raison="aucun évènement nommé : seuls pull_request et workflow_dispatch prennent une portée" ;;
    *) raison="l'évènement « $evenement » : seuls pull_request et workflow_dispatch prennent une portée" ;;
  esac
  if [[ -z "$raison" ]]; then
    base="$(git -C "$ARBRE" merge-base "$sha" "$main_ref" 2>/dev/null)" || base=""
    [[ -n "$base" ]] || raison="la base de fusion de ${sha:0:12} avec $main_ref ne se calcule pas"
  fi
  if [[ -z "$raison" ]]; then
    mapfile -t changes < <(git -C "$ARBRE" diff --name-only --no-renames "$base" "$sha")
    [[ "${#changes[@]}" -gt 0 ]] || raison="le diff contre la base de fusion est vide"
  fi
  if [[ -z "$raison" ]]; then
    for chemin in "${changes[@]}"; do
      if hors_tout "$chemin"; then raison="le diff touche $chemin (la CI, une convention ou la déclaration du projet)"; break; fi
      local une=""
      for p in "${NOMS[@]}"; do
        while IFS= read -r c; do
          if [[ -n "$c" ]] && couvre "$c" "$chemin"; then touchees[$p]=1; une=1; fi
        done <<<"${CHEMINS[$p]}"
      done
      [[ -n "$une" ]] || { raison="$chemin n'appartient à aucune portée déclarée"; break; }
    done
  fi
  if [[ -z "$raison" ]]; then
    for p in "${NOMS[@]}"; do [[ -z "${touchees[$p]+x}" ]] || retenues+=("$p"); done
  fi

  echo "=== portée de ${sha:0:12} (évènement ${evenement:-aucun}${base:+, base de fusion ${base:0:12} avec $main_ref}) ==="
  [[ "${#changes[@]}" -eq 0 ]] || echo "chemins changés : ${#changes[@]}"
  if [[ -n "$raison" ]]; then
    echo "portée retenue : aucune — gate complet ($raison)"
    echo "suites jouées : toutes — le gate complet"
    echo "suites sautées : aucune"
    [[ -z "$sortie" ]] || printf 'portee=\n' >>"$sortie"
    return 0
  fi
  local -a jouees=()
  mapfile -t jouees < <(union_suites "${retenues[@]}")
  declare -A jouee=()
  local s n_sh
  for s in "${jouees[@]}"; do jouee[$s]=1; done
  n_sh="$(shell_de "${retenues[@]}" | grep -c . || true)"
  echo "portée retenue : ${retenues[*]}"
  echo "suites jouées : ${#jouees[@]}"
  for s in "${jouees[@]}"; do
    if [[ "$s" == shellcheck ]]; then echo "  jouée  shellcheck ($n_sh fichier(s) shell de la portée)"; else echo "  jouée  $s"; fi
  done
  local -a sautees=()
  while IFS= read -r s; do [[ -n "${jouee[$s]+x}" ]] || sautees+=("$s"); done < <(inventaire_complet)
  echo "suites sautées : ${#sautees[@]}"
  for s in "${sautees[@]}"; do
    if [[ "$s" == shellcheck ]]; then echo "  sautée shellcheck (le plancher hors des fichiers de la portée)"; else echo "  sautée $s"; fi
  done
  [[ -z "$sortie" ]] || printf 'portee=%s\n' "${retenues[*]}" >>"$sortie"
}

# ─── CONTRÔLER ───────────────────────────────────────────────────────────────────────────────────
#
# Une citation d'un chemin de la portée, c'est l'un de ses fichiers ou un dossier situé à l'intérieur,
# écrit depuis la racine du dépôt (`probe/bin/x`, `runtime/test/probe/`), depuis runtime/ pour ce qui y
# vit (`test/probe/`, la racine de mix), ou depuis runtime/test/ pour un fichier de ce corpus (le
# `$HERE/probe/x_test.py` de shell_gate.sh) ; séparé par des / ou en os.path.join (`"probe", "bin"`).
# Ce qui précède est la racine : un début de mot, des `../`, une variable (`$REPO/`, `${R}/`,
# `#{root}/`) — `fixtures/probe/` ou `/probe` (une route) n'en sont pas. Un dossier d'un seul mot
# (`probe/`) ne se cite qu'avec sa barre : `"probe"` est un mot du dépôt, pas un chemin. Un support se
# cite par son nom, avec ou sans extension (`load ../support/probe_decor`). Les documents (`*.md`) de
# la population ne sont pas lus : ils racontent les tests, ils n'en sont pas.
ere_echappe() { printf '%s' "$1" | sed 's/[][\.*^$+?(){}|]/\\&/g'; }
SEP="(/|[\"'],[[:space:]]*[\"'])"
GAUCHE='(^|[^A-Za-z0-9_./$-]|\.\./|\$[A-Za-z_][A-Za-z0-9_]*/|\$\{[A-Za-z_][A-Za-z0-9_]*\}/|#\{[^}]*\}/)'
DROITE='([^A-Za-z0-9_.-]|$)'
# après un dossier d'un seul mot : la fin du mot, un glob ou une variable — `probe/bin` est l'aiguille
# de son sous-dossier, et `probe/3` une arité d'Elixir
NU='([[:space:]"'"'"'`)*{$]|$)'
aiguille_chemin() { # <chemin sans / final> — l'ERE de sa citation
  local morceau="" c
  local -a comp=()
  IFS=/ read -ra comp <<<"$1"
  for c in "${comp[@]}"; do
    if [[ -z "$morceau" ]]; then morceau="$(ere_echappe "$c")"; else morceau+="$SEP$(ere_echappe "$c")"; fi
  done
  if [[ "${#comp[@]}" -eq 1 && "$2" == dossier ]]; then printf '%s%s/%s' "$GAUCHE" "$morceau" "$NU"; else printf '%s%s%s' "$GAUCHE" "$morceau" "$DROITE"; fi
}
aiguilles() { # <portée> — une ERE par ligne
  local p="$1" f d s stem
  local -A dossiers=()
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    aiguille_chemin "$f" fichier; echo
    [[ "$f" != runtime/* ]] || { aiguille_chemin "${f#runtime/}" fichier; echo; }
    [[ "$f" != runtime/test/* ]] || { aiguille_chemin "${f#runtime/test/}" fichier; echo; }
    d="$(dirname "$f")"
    while [[ "$d" != . ]]; do
      local dedans=""
      while IFS= read -r c; do [[ -n "$c" && "$c" == */ ]] && couvre "$c" "$d/" && dedans=1; done <<<"${CHEMINS[$p]}"
      [[ -n "$dedans" ]] || break
      dossiers[$d]=1
      d="$(dirname "$d")"
    done
  done < <(fichiers_de "$p")
  for d in "${!dossiers[@]}"; do
    aiguille_chemin "$d" dossier; echo
    [[ "$d" != runtime/* ]] || { aiguille_chemin "${d#runtime/}" dossier; echo; }
  done
  while IFS= read -r s; do
    [[ -n "$s" ]] || continue
    stem="$(basename "$s")"; stem="${stem%.*}"
    printf '(^|[^A-Za-z0-9_-])%s([^A-Za-z0-9_-]|$)\n' "$(ere_echappe "$stem")"
  done <<<"${SUPPORTS[$p]}"
}

# Les citations de la portée dans la population : `fichier<TAB>ce qu'il cite`, un fichier une fois.
# La carte du dépôt et ce script se citent eux-mêmes ; une autre carte posée dans l'arbre aussi.
citations() { # <portée>
  local -a motifs=() hors=(":(exclude).gitea/ci/portees" ":(exclude).gitea/ci/portee.sh" ":(exclude,glob)**/*.md")
  local m sortie rc=0 ligne f cite
  local -A vu=()
  while IFS= read -r m; do [[ -z "$m" ]] || motifs+=(-e "$m"); done < <(aiguilles "$1")
  [[ "$CARTE" != "$ARBRE/"* ]] || hors+=(":(exclude)${CARTE#"$ARBRE/"}")
  # rc 1 : aucune citation, une réponse ; au-delà, git grep n'a pas lu, et un contrôle qui n'a rien lu
  # ne passe pas
  sortie="$(git -C "$ARBRE" grep -I -o -E "${motifs[@]}" -- "${POPULATION[@]}" "${hors[@]}")" || rc=$?
  [[ "$rc" -le 1 ]] || { echo "ÉCHEC: portée $1 : git grep n'a pas lu la population (rc $rc)" >&2; return 1; }
  while IFS= read -r ligne; do
    [[ -n "$ligne" ]] || continue
    f="${ligne%%:*}"; cite="${ligne#*:}"
    [[ -z "${vu[$f]+x}" ]] || continue
    vu[$f]=1
    cite="${cite#"${cite%%[A-Za-z0-9_.\$\{#]*}"}"
    printf '%s\t%s\n' "$f" "$cite"
  done <<<"$sortie"
}

controler() {
  local -a ecarts=()
  local p f s c n_cit=0 n_ent=0
  # sans population, git grep lirait tout l'arbre, la portée comprise ; une population qui ne couvre
  # rien ne lit rien
  [[ "${#POPULATION[@]}" -gt 0 ]] || ecarts+=("aucune population : le contrôle ne saurait pas où chercher les lecteurs")
  for c in "${POPULATION[@]}"; do
    [[ -n "$(git -C "$ARBRE" ls-files -- "$c" | head -1)" ]] || ecarts+=("la population $c ne couvre aucun fichier suivi")
  done
  if [[ "${#ecarts[@]}" -gt 0 ]]; then NOMS=(); fi
  for p in "${NOMS[@]}"; do
    [[ -n "${CHEMINS[$p]}" ]] || ecarts+=("portée $p : aucun chemin")
    [[ -n "${SUITES[$p]}" ]] || ecarts+=("portée $p : aucune suite")
    while IFS= read -r c; do
      [[ -n "$c" ]] || continue
      hors_tout "$c" && ecarts+=("portée $p : le chemin $c rejoue déjà tout (.gitea/, CLAUDE.md, .lcars.json)")
      [[ -n "$(git -C "$ARBRE" ls-files -- "$c" | head -1)" ]] || ecarts+=("portée $p : le chemin $c ne couvre aucun fichier suivi")
    done <<<"${CHEMINS[$p]}"

    declare -A rattache=()
    while IFS= read -r s; do
      [[ -n "$s" ]] || continue
      n_ent=$((n_ent + 1))
      rattache[$s]=suite
      if etape_nommee "$s"; then continue; fi
      if [[ -z "$(git -C "$ARBRE" ls-files -- "$s")" ]]; then ecarts+=("portée $p : la suite $s n'est pas un fichier suivi"); continue; fi
      case "$(porte_de "$s")" in
        deploy|shell_gate|exunit) ;;
        *) ecarts+=("portée $p : la suite $s n'est pas un test qu'une porte joue (ni une étape : $ETAPES)") ;;
      esac
    done <<<"${SUITES[$p]}"
    local genre
    for genre in support controle ignore; do
      local liste
      case "$genre" in support) liste="${SUPPORTS[$p]}" ;; controle) liste="${CONTROLES[$p]}" ;; ignore) liste="${IGNORES[$p]}" ;; esac
      while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        n_ent=$((n_ent + 1))
        [[ -z "${rattache[$f]+x}" ]] || ecarts+=("portée $p : $f est déclaré deux fois")
        rattache[$f]="$genre"
        if [[ -z "$(git -C "$ARBRE" ls-files -- "$f")" ]]; then ecarts+=("portée $p : $genre $f n'est pas un fichier suivi"); continue; fi
      done <<<"$liste"
    done

    # Un test situé dans la portée en est une suite : il la lit par construction.
    while IFS= read -r f; do
      [[ -n "$(porte_de "$f")" ]] || continue
      [[ "${rattache[$f]:-}" == suite ]] || ecarts+=("portée $p : $f est un test de la portée, et n'en est pas une suite")
    done < <(fichiers_de "$p")

    # Qui cite la portée y est rattaché ; un rattachement qui ne la cite plus est mort.
    declare -A citant=()
    local cite cites
    cites="$(citations "$p")" || exit 1
    while IFS=$'\t' read -r f cite; do
      [[ -n "$f" ]] || continue
      citant[$f]="$cite"
      n_cit=$((n_cit + 1))
      local dedans=""
      while IFS= read -r c; do [[ -n "$c" ]] && couvre "$c" "$f" && dedans=1; done <<<"${CHEMINS[$p]}"
      [[ -z "$dedans" ]] || continue
      [[ -n "${rattache[$f]+x}" ]] || ecarts+=("portée $p : $f cite « $cite » et n'est pas rattaché à la portée (suite, support, controle ou ignore)")
    done <<<"$cites"
    for genre in support controle ignore; do
      case "$genre" in support) liste="${SUPPORTS[$p]}" ;; controle) liste="${CONTROLES[$p]}" ;; ignore) liste="${IGNORES[$p]}" ;; esac
      while IFS= read -r f; do
        [[ -n "$f" && -z "${citant[$f]+x}" ]] || continue
        [[ -n "$(git -C "$ARBRE" ls-files -- "$f")" ]] || continue
        ecarts+=("portée $p : $genre $f ne cite plus la portée — l'entrée est morte, retire-la (ou dis ce qu'il lit)")
      done <<<"$liste"
    done
    unset rattache citant
  done
  if [[ "${#ecarts[@]}" -gt 0 ]]; then
    echo "ÉCHEC: la carte des portées ($CARTE) a ${#ecarts[@]} écart(s) :" >&2
    printf '   %s\n' "${ecarts[@]}" >&2
    echo "   (une suite qui lit une portée et n'y est pas jouée serait sautée par un diff qui ne touche que la portée)" >&2
    exit 1
  fi
  echo "--- carte des portées : OK (${#NOMS[@]} portée(s) : ${NOMS[*]} ; $n_ent entrée(s) ; $n_cit fichier(s) de la population citent une portée, tous rattachés) ---"
}

# ─── LES COMMANDES ───────────────────────────────────────────────────────────────────────────────
COMMANDE="${1:-}"
[[ -n "$COMMANDE" ]] || usage "aucune commande"
shift
lire_carte
case "$COMMANDE" in
  calculer) calculer "$@" ;;
  controler) [[ $# -eq 0 ]] || usage "controler ne prend pas d'argument"; controler ;;
  suites|shell)
    [[ $# -gt 0 ]] || usage "$COMMANDE <portée>…"
    for p in "$@"; do existe_portee "$p" || { echo "ÉCHEC: portée inconnue « $p » — la carte déclare : ${NOMS[*]}" >&2; exit 2; }; done
    if [[ "$COMMANDE" == suites ]]; then union_suites "$@"; else shell_de "$@" | sort -u; fi ;;
  ci)
    [[ $# -eq 0 ]] || usage "ci ne prend pas d'argument"
    controler
    calculer --evenement "${GITHUB_EVENT_NAME:-}" ${GITHUB_OUTPUT:+--sortie "$GITHUB_OUTPUT"} ;;
  *) usage "commande inconnue « $COMMANDE »" ;;
esac
