#!/usr/bin/env bash
# L'instrument de mesure de la CI : octets écrits sur le disque, octets reçus et envoyés, durée,
# par step et pour le job. Le format des lignes qu'il imprime est décrit en tête de
# `.gitea/workflows/ci.yml` ; la méthode et ses limites, ci-dessous.
#
#   bash scripts/ci/mesure.sh run <step> <script>   enveloppe d'un `run:` (le `shell:` du step)
#   bash scripts/ci/mesure.sh apres <step>          ligne d'une action `uses:`, par différence
#   bash scripts/ci/mesure.sh job                   ligne du job, puis le bilan de toutes les lignes
#   bash scripts/ci/mesure.sh verifie <step> <grandeur> <attendu> <min_ppm> <max_ppm> <marge>
#                                                   le calibrage : rouge si la mesure s'écarte
#
# LA MÉTHODE.
#   · Disque : `write_bytes` (et `cancelled_write_bytes`) de `/proc/$$/io` du bash de cette
#     enveloppe, lus avant et après la commande du step, qu'elle lance comme son ENFANT. Le noyau
#     ajoute au compteur d'un parent ce qu'ont écrit ses enfants terminés et attendus : la
#     différence est ce que toute la commande a fait écrire, page par page, sur un système de
#     fichiers adossé à un disque. Un tmpfs n'y est pas compté (ce n'est pas le disque) : dans le
#     job, `/dev/shm` en est un, `/tmp` NON (il est sur l'overlay du conteneur, donc compté, comme
#     le workspace et les volumes du runner). Un processus détaché que la commande n'attend pas
#     n'y est pas compté. Une page salie puis libérée avant d'atteindre le disque (un fichier
#     effacé tôt) reste dans `write_bytes` et passe aussi dans `cancelled_write_bytes`.
#   · Réseau : la somme des compteurs de `/proc/net/dev` hors `lo`. Chaque job a son propre réseau,
#     donc ces compteurs sont ceux du job, depuis la création de son interface.
#   · Durée : `EPOCHREALTIME`, sans lancer de processus.
#
# CE QUE L'ENVELOPPE GARDE DU STEP. La commande tourne comme sous `shell: bash` (et sous le défaut,
# qui est le même) : `bash --noprofile --norc -eo pipefail <script>`, même environnement, même
# répertoire. Le code de sortie de la commande est celui du step : l'enveloppe ne rend jamais un
# step rouge vert, ni l'inverse. Ce qu'elle mesure n'entre pas dans le code de sortie.
#
# CE QUE L'INSTRUMENT COÛTE. Il n'écrit que sous `/dev/shm` (un tmpfs : zéro octet de disque, et
# chaque invocation mesure quand même ses propres écritures, totalisées dans la ligne du job), ne
# télécharge rien, et ne reçoit que la réponse de l'API qui donne l'attente en file (mesurée à
# part, dans la ligne du job). Une panne de l'instrument imprime une ligne qui le dit, jamais un
# rouge : seul `verifie`, le calibrage, sait sortir rouge.

# Les sources des compteurs : une seule ligne chacune, que le calibrage saboté remplace.
IO_SRC="/proc/$$/io"
NET_SRC="/proc/net/dev"

ETAT="${BANC_MESURE_DIR:-/dev/shm/banc-mesure}"
PREFIXE="BANC-MESURE v1"

# `w`, `c` : octets écrits et annulés de ce bash (enfants terminés compris).
lire_io() {
  w=0 c=0
  local k v
  while read -r k v; do
    case "$k" in
      write_bytes:) w="$v" ;;
      cancelled_write_bytes:) c="$v" ;;
    esac
  done <"$IO_SRC" 2>/dev/null
  case "$w$c" in *[!0-9]*) w=0 c=0 ;; esac
}

# `rx`, `tx` : octets reçus et envoyés par toutes les interfaces du job, `lo` exclue.
lire_net() {
  rx=0 tx=0
  local l nom champs
  {
    read -r l
    read -r l
    while read -r l; do
      nom="${l%%:*}"
      nom="${nom//[[:space:]]/}"
      [ "$nom" = "lo" ] && continue
      champs="${l#*:}"
      read -r -a f <<<"$champs"
      case "${f[0]}${f[8]}" in "" | *[!0-9]*) continue ;; esac
      rx=$((rx + f[0]))
      tx=$((tx + f[8]))
    done
  } <"$NET_SRC" 2>/dev/null
}

# `t` : l'instant présent en microsecondes depuis l'époque.
lire_t() {
  t="${EPOCHREALTIME//[.,]/}"
}

# Le point de mesure laissé par le dernier step mesuré : `t0p rx0p tx0p`.
lire_point() {
  t0p="" rx0p="" tx0p=""
  [ -r "$ETAT/point" ] && read -r t0p rx0p tx0p <"$ETAT/point"
  case "$t0p$rx0p$tx0p" in "" | *[!0-9]*) return 1 ;; esac
  return 0
}

poser_point() {
  printf '%s %s %s\n' "$1" "$2" "$3" >"$ETAT/point" 2>/dev/null
}

# Imprime la ligne et la garde pour le bilan de fin de journal.
ligne() {
  local l="$PREFIXE $*"
  printf '%s\n' "$l"
  printf '%s\n' "$l" >>"$ETAT/lignes" 2>/dev/null
}

# Ce que cette invocation a écrit elle-même : au total de l'instrument.
cout_instrument() {
  lire_io
  printf '%s\n' "$((w - ${1:-0}))" >>"$ETAT/instrument" 2>/dev/null
}

ms() { echo "$((($1) / 1000))"; }

cmd_run() {
  local step="$1" script="$2"
  mkdir -p "$ETAT" 2>/dev/null
  local t0 t1 w0 c0 w1 c1 rx0 tx0 rx1 tx1 rc
  lire_io
  w0="$w" c0="$c"
  lire_net
  rx0="$rx" tx0="$tx"
  lire_t
  t0="$t"

  bash --noprofile --norc -eo pipefail "$script"
  rc=$?

  lire_io
  w1="$w" c1="$c"
  lire_net
  rx1="$rx" tx1="$tx"
  lire_t
  t1="$t"

  poser_point "$t1" "$rx1" "$tx1"
  ligne "step=$step type=run ecrits_octets=$((w1 - w0)) annules_octets=$((c1 - c0))" \
    "recus_octets=$((rx1 - rx0)) envoyes_octets=$((tx1 - tx0)) duree_ms=$(ms "$t1 - $t0")" \
    "code_sortie=$rc"
  printf '%s\n' "$((w1 - w0))" >>"$ETAT/ecrits" 2>/dev/null
  # Les écritures de l'instrument : avant la commande (w0), et depuis sa fin.
  lire_io
  printf '%s\n' "$((w0 + w - w1))" >>"$ETAT/instrument" 2>/dev/null
  exit "$rc"
}

cmd_apres() {
  local step="$1"
  mkdir -p "$ETAT" 2>/dev/null
  lire_net
  lire_t
  if lire_point; then
    ligne "step=$step type=uses methode=difference ecrits_octets=non-mesurable" \
      "annules_octets=non-mesurable recus_octets=$((rx - rx0p)) envoyes_octets=$((tx - tx0p))" \
      "duree_ms=$(ms "$t - $t0p")"
  else
    ligne "step=$step type=uses methode=difference ecrits_octets=non-mesurable" \
      "annules_octets=non-mesurable recus_octets=non-mesurable envoyes_octets=non-mesurable" \
      "duree_ms=non-mesurable raison=point-precedent-absent"
  fi
  poser_point "$t" "$rx" "$tx"
  cout_instrument 0
  exit 0
}

# L'attente en file et la mise en place du job, lues dans l'API de la forge avec le jeton du job
# (`GET …/actions/runs/<run>/jobs`) : `created_at` (le job naît avec son run) et `started_at` (un
# runner l'a pris), à la seconde. Le job y est cherché par son nom : l'id du job (`GITHUB_JOB`),
# ou `MESURE_JOB_NOM` quand la forge le nomme autrement (une matrice : `calibrage (non)`).
# Imprime `attente_ms=… mise_en_place_ms=…`, ou leur `non-mesurable` et la raison.
api_job() {
  local debut="$1" page code
  local nm="attente_ms=non-mesurable mise_en_place_ms=non-mesurable"
  [ -n "${MESURE_API:-}" ] && [ -n "${MESURE_TOKEN:-}" ] || { echo "$nm raison=api-sans-jeton"; return; }
  case "${GITHUB_RUN_ID:-}" in "" | *[!0-9]*) echo "$nm raison=run-illisible"; return ;; esac
  page="$ETAT/jobs.json"
  code=$(curl -sS --max-time 30 -o "$page" -w '%{http_code}' \
    -H "Authorization: token ${MESURE_TOKEN}" -H "Accept: application/json" \
    "${MESURE_API%/}/repos/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}/jobs" 2>/dev/null)
  [ "$code" = "200" ] || { echo "$nm raison=api-http-${code:-aucun}"; return; }
  python3 -I - "$page" "${MESURE_JOB_NOM:-${GITHUB_JOB:-}}" "$debut" "$nm" <<'PY' 2>/dev/null || echo "$nm raison=api-illisible"
import json, sys
from datetime import datetime

page, job, debut, nm = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]


def us(s):
    return int(datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp() * 1_000_000)


with open(page, encoding="utf-8") as f:
    body = json.load(f)
jobs = body.get("jobs") if isinstance(body, dict) else None
if not isinstance(jobs, list):
    print(nm + " raison=api-sans-jobs")
    sys.exit(0)
mine = [j for j in jobs if isinstance(j, dict) and j.get("name") == job]
if len(mine) != 1:
    print(nm + " raison=job-%d-candidats" % len(mine))
    sys.exit(0)
j = mine[0]
try:
    cree, pris = us(j["created_at"]), us(j["started_at"])
except (KeyError, TypeError, ValueError):
    print(nm + " raison=dates-illisibles")
    sys.exit(0)
print(
    "attente_ms=%d mise_en_place_ms=%d source=api-jobs"
    % ((pris - cree) // 1000, (debut - pris) // 1000)
)
PY
}

cmd_job() {
  mkdir -p "$ETAT" 2>/dev/null
  local w_debut rx_fin tx_fin t_fin t_debut rx_debut tx_debut ecrits inst n steps api rx_api tx_api
  lire_io
  w_debut="$w"
  lire_net
  rx_fin="$rx" tx_fin="$tx"
  lire_t
  t_fin="$t"

  t_debut="" rx_debut="" tx_debut=""
  [ -r "$ETAT/debut" ] && read -r t_debut rx_debut tx_debut <"$ETAT/debut"
  case "$t_debut$rx_debut$tx_debut" in
    "" | *[!0-9]*) t_debut="" ;;
  esac

  ecrits=0 inst=0 n=0
  if [ -r "$ETAT/ecrits" ]; then
    while read -r v; do case "$v" in "" | *[!0-9-]*) ;; *) ecrits=$((ecrits + v)) ;; esac; done <"$ETAT/ecrits"
  fi
  if [ -r "$ETAT/instrument" ]; then
    while read -r v; do case "$v" in "" | *[!0-9-]*) ;; *) inst=$((inst + v)) ;; esac; done <"$ETAT/instrument"
  fi
  steps=""
  if [ -r "$ETAT/lignes" ]; then
    while read -r _ _ s _; do
      n=$((n + 1))
      steps="${steps:+$steps,}${s#step=}"
    done <"$ETAT/lignes"
  fi

  if [ -n "$t_debut" ]; then
    api=$(api_job "$t_debut")
  else
    api="attente_ms=non-mesurable mise_en_place_ms=non-mesurable raison=debut-absent"
  fi
  lire_net
  rx_api=$((rx - rx_fin)) tx_api=$((tx - tx_fin))
  # Le coût de cette invocation : ses écritures (la réponse de l'API, posée sous `/dev/shm`).
  lire_io
  inst=$((inst + w - w_debut))

  echo "$PREFIXE bilan debut lignes=$n"
  [ -r "$ETAT/lignes" ] && cat "$ETAT/lignes"
  if [ -n "$t_debut" ]; then
    printf '%s %s\n' "$PREFIXE" "step=job type=job ecrits_octets=$ecrits ecrits_uses=non-mesurable recus_octets=$rx_fin envoyes_octets=$tx_fin recus_avant_steps_octets=$rx_debut envoyes_avant_steps_octets=$tx_debut duree_ms=$(ms "$t_fin - $t_debut") $api instrument_ecrits_octets=$inst instrument_recus_octets=$rx_api instrument_envoyes_octets=$tx_api exclut=phase-post,ecritures-uses,ecritures-avant-steps steps=$steps"
  else
    printf '%s %s\n' "$PREFIXE" "step=job type=job ecrits_octets=$ecrits ecrits_uses=non-mesurable recus_octets=$rx_fin envoyes_octets=$tx_fin duree_ms=non-mesurable $api instrument_ecrits_octets=$inst exclut=phase-post,ecritures-uses,ecritures-avant-steps steps=$steps raison=debut-absent"
  fi
  echo "$PREFIXE bilan fin"
  exit 0
}

# Le calibrage. `<grandeur>` est un champ de la ligne de `<step>` (`ecrits_octets`, …). Vert si
#   attendu × min_ppm / 10⁶ − marge ≤ mesuré ≤ attendu × max_ppm / 10⁶ + marge
# rouge sinon, et rouge aussi si la ligne ou la grandeur manque : une mesure absente n'est pas
# une mesure juste.
cmd_verifie() {
  local step="$1" grandeur="$2" attendu="$3" min="$4" max="$5" marge="$6" l v="" bas haut
  [ -r "$ETAT/lignes" ] || { echo "CALIBRAGE ROUGE : aucune ligne de mesure"; exit 1; }
  while read -r l; do
    case " $l " in *" step=$step "*) ;; *) continue ;; esac
    for f in $l; do
      case "$f" in "$grandeur="*) v="${f#*=}" ;; esac
    done
  done <"$ETAT/lignes"
  case "$v" in "" | *[!0-9]*)
    echo "CALIBRAGE ROUGE : $step $grandeur=${v:-absent} n'est pas une mesure"
    exit 1
    ;;
  esac
  bas=$((attendu * min / 1000000 - marge))
  haut=$((attendu * max / 1000000 + marge))
  if [ "$v" -ge "$bas" ] && [ "$v" -le "$haut" ]; then
    echo "CALIBRAGE VERT : $step $grandeur attendu=$attendu mesure=$v intervalle=[$bas,$haut]"
    exit 0
  fi
  echo "CALIBRAGE ROUGE : $step $grandeur attendu=$attendu mesure=$v hors de [$bas,$haut]"
  exit 1
}

case "${1:-}" in
  run) shift; cmd_run "$@" ;;
  apres) shift; cmd_apres "$@" ;;
  job) shift; cmd_job "$@" ;;
  verifie) shift; cmd_verifie "$@" ;;
  *)
    echo "usage : $0 run <step> <script> | apres <step> | job | verifie …" >&2
    exit 2
    ;;
esac
