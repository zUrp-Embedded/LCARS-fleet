#!/usr/bin/env bash
# le mur de contrat entre la probe et runtime/bin/claude_launch.sh — l'inventaire des entrées du
# lanceur, dérivé de son texte, confronté à la classification de probe/contrat-lanceur.md et à ce que
# la probe fournit vraiment
#
# La probe appelle le lanceur tel quel ; plusieurs de ses entrées sont facultatives, et une entrée
# renommée de son côté retire en silence à la probe ce qu'elle portait. Le LANCEUR EST L'AUTORITÉ :
# l'inventaire se relit dans son texte à chaque run, jamais dans une liste tenue à côté — c'est
# l'entrée nouvelle qu'on cherche, et une liste recopiée ne la voit pas. Ses témoins :
# runtime/test/probe/launch_contract.bats ; il vit sous support/, la zone des outils des témoins.
#
# L'INVENTAIRE, sur le texte du lanceur sans ses commentaires (ligne entière, ou fin de ligne après
# un blanc) :
#   arg      les `$N` hors des corps de fonction, et leur nombre par la garde `$# -ne N`
#   env      chaque `LCARS_[A-Z0-9_]+`
#   fichier  chaque `$POD_DIR/<chemin>` (ou `${POD_DIR}/…`) ; un `$POD_DIR/` suivi d'une autre forme
#            (`$POD_DIR/$x`) est une forme que l'analyse ne reconnaît pas, et le mur échoue en la
#            nommant plutôt que de la perdre
#   champ    chaque `.spec.<a>.<b>…` ; un `.spec` suivi d'autre chose qu'un `.<nom>` (`.spec[...]`,
#            `.spec | …`) est une forme non reconnue, même règle
# Hors inventaire, et c'est voulu : le PATH (`command -v claude`, le repli quand LCARS_CLAUDE_BIN
# manque — la probe la fournit), `TMUX`/`TMUX_PANE` (la barre tmux, hors du contrat de lancement).
#
# CE QUE LA PROBE FOURNIT, lu dans ses fichiers :
#   env      `export NOM=` dans probe/bin/probe_launch.sh
#   fichier  `pose "$AGENT_FILES/<source>" "$H/<chemin>"` dans probe/bin/probe_pose.sh, et la source
#            non vide sous probe/agent/ — chaque source, quand la pose en a une par système (le
#            prompt : system-prompt.md sous Linux, system-prompt-macos.md sous macOS)
#   champ    une valeur non `null` dans probe/agent/cap-profile.json
#   arg      les mots qui suivent `bash "$CLAUDE_LAUNCH"` dans probe/bin/probe_launch.sh
#
# USAGE  probe_launch_contract.sh [--inventaire] [--lanceur F] [--probe D] [--classement F]
#   --inventaire   imprime l'inventaire dérivé (« <catégorie> <entrée> », une par ligne) et sort
#   --lanceur F    le lanceur lu (défaut runtime/bin/claude_launch.sh du dépôt)
#   --probe D      l'arbre de la probe lu (défaut probe/ du dépôt)
#   --classement F la classification (défaut <probe>/contrat-lanceur.md)
#
# EXIT   0  le contrat tient ; chaque divergence connue est imprimée sur stdout, « connue: … »
#        1  le contrat est rompu : chaque écart est nommé sur stderr
#        2  usage, fichier absent, ou une forme que l'analyse ne reconnaît pas
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
LANCEUR="$REPO/runtime/bin/claude_launch.sh"
PROBE="$REPO/probe"
CLASSEMENT=""
INVENTAIRE_SEUL=0

# Le champ où la probe DÉCLARE son mode de prompt : c'est sa déclaration, pas une lecture du lanceur.
MODE_CHAMP=".spec.invocation.system_prompt_mode"

usage() { echo "usage : $0 [--inventaire] [--lanceur F] [--probe D] [--classement F]" >&2; exit 2; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --inventaire) INVENTAIRE_SEUL=1; shift ;;
    --lanceur) [[ $# -ge 2 ]] || usage; LANCEUR="$2"; shift 2 ;;
    --probe) [[ $# -ge 2 ]] || usage; PROBE="$2"; shift 2 ;;
    --classement) [[ $# -ge 2 ]] || usage; CLASSEMENT="$2"; shift 2 ;;
    *) usage ;;
  esac
done
CLASSEMENT="${CLASSEMENT:-$PROBE/contrat-lanceur.md}"
PROBE_LAUNCH="$PROBE/bin/probe_launch.sh"
PROBE_POSE="$PROBE/bin/probe_pose.sh"
PROFIL="$PROBE/agent/cap-profile.json"

introuvable() { echo "probe_launch_contract: $1 absent : $2" >&2; exit 2; }
non_reconnue() { echo "probe_launch_contract: FORME NON RECONNUE dans $LANCEUR — $1 ; le mur ne sait pas en dériver l'entrée" >&2; exit 2; }
[[ -f "$LANCEUR" ]] || introuvable "le lanceur" "$LANCEUR"
command -v jq >/dev/null 2>&1 || introuvable "jq" "PATH"

# le texte sans ses commentaires — `#` en tête de ligne, ou après un blanc et suivi d'un blanc ou de
# la fin de ligne (un `#[fg=…]` dans une chaîne tmux n'est pas un commentaire)
code() { sed -E -e '/^[[:space:]]*#/d' -e 's/[[:space:]]+#([[:space:]].*)?$//' "$1"; }
# le même, sans les corps de fonction (`nom() {` … `}` en colonne 0) : un `$1` y est l'argument de
# la fonction, pas celui du lanceur
code_hors_fonctions() {
  code "$1" | awk '/^[A-Za-z_][A-Za-z0-9_]*\(\)[[:space:]]*\{/ { f = 1; next } f && /^\}/ { f = 0; next } !f'
}

CODE="$(code "$LANCEUR")"

# ─── l'inventaire ─────────────────────────────────────────────────────────────────────────────────

ARGS_ATTENDUS="$(grep -oE '\$# -ne [0-9]+' <<<"$CODE" | grep -oE '[0-9]+$' | sort -u || true)"
[[ "$ARGS_ATTENDUS" =~ ^[0-9]+$ ]] || non_reconnue "la garde du nombre d'arguments n'a pas la forme « \$# -ne N » (trouvé : « ${ARGS_ATTENDUS//$'\n'/ } »)"

inventaire() {
  code_hors_fonctions "$LANCEUR" | grep -oE '\$\{?[1-9]\}?' | tr -d '${}' | sort -un | sed 's/^/arg $/' || true
  grep -oE 'LCARS_[A-Z0-9_]+' <<<"$CODE" | sort -u | sed 's/^/env /' || true
  grep -oE '\$\{?POD_DIR\}?/[^"[:space:]]*' <<<"$CODE" | sed -E 's#^\$\{?POD_DIR\}?/##; s#/+$##' | sort -u | sed 's/^/fichier /' || true
  grep -oE '\.spec(\.[A-Za-z_][A-Za-z0-9_]*)+' <<<"$CODE" | sort -u | sed 's/^/champ /' || true
}

# les formes que l'analyse ne reconnaît pas : le mur s'arrête en les nommant
while IFS= read -r f; do
  [[ -z "$f" ]] && continue
  [[ "$f" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*/?$ ]] || non_reconnue "un fichier du pod_dir lu sous la forme « \$POD_DIR/$f »"
done < <(grep -oE '\$\{?POD_DIR\}?/[^"[:space:]]*' <<<"$CODE" | sed -E 's#^\$\{?POD_DIR\}?/##' || true)
autre_spec="$(grep -oE '\.spec([^.A-Za-z0-9_]|\.[^A-Za-z_]|$)' <<<"$CODE" || true)"
[[ -z "$autre_spec" ]] || non_reconnue "un champ du profil lu sous la forme « $(head -1 <<<"$autre_spec") »"

INVENTAIRE="$(inventaire)"
if [[ "$INVENTAIRE_SEUL" == 1 ]]; then
  printf '%s\n' "$INVENTAIRE"
  exit 0
fi

# ─── la classification et la probe ────────────────────────────────────────────────────────────────

[[ -f "$CLASSEMENT" ]] || introuvable "la classification" "$CLASSEMENT"
[[ -f "$PROBE_LAUNCH" ]] || introuvable "le lanceur de la probe" "$PROBE_LAUNCH"
[[ -f "$PROBE_POSE" ]] || introuvable "la pose de la probe" "$PROBE_POSE"
[[ -f "$PROFIL" ]] || introuvable "le profil de la probe" "$PROFIL"

ECARTS=()
ecart() { ECARTS+=("$1"); }

PROBE_CODE="$(code "$PROBE_LAUNCH")"
POSE_CODE="$(code "$PROBE_POSE")"

# les mots que la probe passe au lanceur : une seule ligne `bash "$CLAUDE_LAUNCH" …`
APPELS="$(grep -E 'bash "\$CLAUDE_LAUNCH"[[:space:]]' <<<"$PROBE_CODE" || true)"
if [[ "$(grep -c . <<<"$APPELS" || true)" -ne 1 ]]; then
  ecart "$PROBE_LAUNCH doit appeler le lanceur une fois, sous la forme « bash \"\$CLAUDE_LAUNCH\" <args> » (trouvé : $(grep -c . <<<"$APPELS" || true) appel(s))"
  ARGS_PASSES=()
else
  read -r -a ARGS_PASSES <<<"${APPELS#*\"\$CLAUDE_LAUNCH\"}"
fi
if [[ "${#ARGS_PASSES[@]}" -ne "$ARGS_ATTENDUS" ]]; then
  ecart "arg : la probe passe ${#ARGS_PASSES[@]} argument(s) au lanceur, qui en exige $ARGS_ATTENDUS (« \$# -ne $ARGS_ATTENDUS »)"
fi

fournie() { # fournie <catégorie> <entrée> — vrai si la probe la fournit ; sinon, dit pourquoi sur stdout
  local cat="$1" e="$2" src srcs
  case "$cat" in
    env)
      grep -qE "^[[:space:]]*export[[:space:]]+$e=" <<<"$PROBE_CODE" && return 0
      echo "probe/bin/probe_launch.sh ne l'exporte pas"; return 1 ;;
    fichier)
      srcs="$(grep -E "^[[:space:]]*pose[[:space:]]+\"\\\$AGENT_FILES/[^\"]+\"[[:space:]]+\"\\\$H/${e//./\\.}\"" <<<"$POSE_CODE" |
        sed -E 's#^[[:space:]]*pose[[:space:]]+"\$AGENT_FILES/([^"]+)".*#\1#' || true)"
      if [[ -z "$srcs" ]]; then echo "probe/bin/probe_pose.sh ne le pose pas en \"\$H/$e\""; return 1; fi
      while IFS= read -r src; do
        [[ -s "$PROBE/agent/$src" ]] && continue
        echo "probe_pose.sh le pose depuis probe/agent/$src, absent ou vide"; return 1
      done <<<"$srcs"
      return 0 ;;
    champ)
      jq -e "$e != null" "$PROFIL" >/dev/null 2>&1 && return 0
      echo "probe/agent/cap-profile.json ne le porte pas (absent ou null)"; return 1 ;;
    arg)
      [[ "${e#\$}" -le "${#ARGS_PASSES[@]}" ]] && return 0
      echo "la probe ne passe que ${#ARGS_PASSES[@]} argument(s)"; return 1 ;;
  esac
}

trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; printf '%s' "${s%"${s##*[![:space:]]}"}"; }

declare -A CLASSE=() RAISON=()
CONNUES=()
NB=0
while IFS= read -r ligne; do
  [[ "$ligne" =~ ^\| ]] || continue
  IFS='|' read -r _ cat e classe raison _ <<<"$ligne"
  cat="$(trim "$cat")"; classe="$(trim "$classe")"; e="$(trim "${e//\`/}")"; raison="$(trim "$raison")"
  [[ "$cat" == "catégorie" || "$cat" =~ ^-+$ ]] && continue
  NB=$((NB + 1))
  cle="$cat $e"
  if [[ -n "${CLASSE[$cle]+x}" ]]; then ecart "classée deux fois : $cle"; continue; fi
  CLASSE[$cle]="$classe"; RAISON[$cle]="$raison"
done <"$CLASSEMENT"
[[ "$NB" -gt 0 ]] || ecart "aucune ligne de classification dans $CLASSEMENT"

declare -A LU=()
while IFS= read -r cle; do
  [[ -z "$cle" ]] && continue
  LU[$cle]=1
  if [[ -z "${CLASSE[$cle]+x}" ]]; then
    ecart "NON CLASSÉE : $cle — le lanceur la lit, $CLASSEMENT ne dit pas si la probe la fournit"
    continue
  fi
  classe="${CLASSE[$cle]}"; raison="${RAISON[$cle]}"; cat="${cle%% *}"; e="${cle#* }"
  case "$classe" in
    fournie)
      pourquoi="$(fournie "$cat" "$e")" || ecart "FOURNIE, MAIS PAS PAR LA PROBE : $cle — $pourquoi" ;;
    absente)
      if [[ -z "$raison" ]]; then
        ecart "ABSENTE SANS RAISON : $cle — sa raison est ce qui permet de juger si elle doit devenir fournie"
      elif [[ "$cat" == arg ]]; then
        ecart "ABSENTE IMPOSSIBLE : $cle — le lanceur exige ses $ARGS_ATTENDUS arguments"
      elif fournie "$cat" "$e" >/dev/null; then
        ecart "ABSENTE, MAIS LA PROBE LA FOURNIT : $cle — la classification ment"
      fi ;;
    connue)
      if [[ -z "$raison" ]]; then
        ecart "CONNUE SANS RAISON : $cle — la raison nomme le ticket du correctif"
      else
        CONNUES+=("connue: $cle — $raison")
      fi ;;
    *) ecart "CLASSE INCONNUE « $classe » pour $cle — fournie, absente ou connue" ;;
  esac
done <<<"$INVENTAIRE"
for cle in "${!CLASSE[@]}"; do
  [[ -n "${LU[$cle]+x}" ]] || ecart "PÉRIMÉE : $cle — classée, mais le lanceur ne la lit plus"
done

# ─── le mode du prompt ────────────────────────────────────────────────────────────────────────────

MODE_PROBE="$(jq -r "$MODE_CHAMP | if . == null then \"\" else tostring end" "$PROFIL" 2>/dev/null || true)"
MODE_VAR="$(grep -oE "^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=.*${MODE_CHAMP//./\\.}([^A-Za-z0-9_]|$)" <<<"$CODE" |
  sed -E 's/^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=.*/\1/' | head -1 || true)"
MODES=""
if [[ -z "$MODE_PROBE" ]]; then
  ecart "MODE : la probe ne déclare pas $MODE_CHAMP dans $PROFIL"
elif [[ -z "$MODE_VAR" ]]; then
  ecart "MODE : le lanceur ne lit plus le mode du prompt à $MODE_CHAMP, où la probe déclare « $MODE_PROBE »"
else
  MODES="$(awk -v v="$MODE_VAR" '
      $0 ~ "^[[:space:]]*case \"\\$" v "\" in" { c = 1; next }
      c && /^[[:space:]]*esac/ { exit }
      c && match($0, /^[[:space:]]*[^()[:space:]]+\)/) { l = substr($0, RSTART, RLENGTH); gsub(/[[:space:])]/, "", l); print l }
    ' <<<"$CODE" | tr '|' '\n' | grep -vx '\*' | sort -u | paste -sd' ' || true)"
  if [[ -z "$MODES" ]]; then
    ecart "MODE : aucun « case \"\$$MODE_VAR\" in » ne dit les valeurs que le lanceur accepte pour $MODE_CHAMP"
  elif ! grep -qx -- "$MODE_PROBE" < <(tr ' ' '\n' <<<"$MODES"); then
    ecart "MODE : la probe déclare $MODE_CHAMP=« $MODE_PROBE », que le lanceur n'accepte plus (il accepte : $MODES)"
  fi
fi

# ─── le verdict ───────────────────────────────────────────────────────────────────────────────────

if [[ "${#ECARTS[@]}" -gt 0 ]]; then
  echo "probe_launch_contract: le contrat de la probe avec $LANCEUR est ROMPU — ${#ECARTS[@]} écart(s) :" >&2
  printf '  - %s\n' "${ECARTS[@]}" >&2
  exit 1
fi
[[ "${#CONNUES[@]}" -eq 0 ]] || printf '%s\n' "${CONNUES[@]}"
echo "probe_launch_contract: le contrat tient — $(grep -c . <<<"$INVENTAIRE") entrée(s) lues par le lanceur, toutes classées ; ${#CONNUES[@]} divergence(s) connue(s) ; mode « $MODE_PROBE » accepté ($MODES)"
