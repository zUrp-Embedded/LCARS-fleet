#!/usr/bin/env bash
# les deux portes de LCARS, telles que l'intégration les jouait — sous un compte sans privilège
#
# USAGE  .gitea/ci/gates.sh [deploy | runtime]     (sans argument : les deux, dans cet ordre)
#        .gitea/ci/gates.sh deploy|runtime <portée>...
#
#   deploy   deploy/gate.sh : plancher shellcheck, en-têtes, corpus bats de l'installeur
#   runtime  mix gate : format, compilation, credo, ExUnit, shell_gate, contrats, topologie, dialyzer, sobelow
#   <portée> après la porte : seulement les suites de ces portées qui sont à cette porte (la carte
#            .gitea/ci/portees, lue par .gitea/ci/portee.sh) — deploy/gate.sh --suites pour deploy ;
#            pour runtime, mix test (sans --cover : un seuil de couverture ne se mesure pas sur une
#            partie), shell_gate.sh --suites et mix lcars.contracts.check, dans l'ordre de mix gate.
#            Sans portée, chaque porte joue tout, comme avant.
#   EXIT  0 vert · sinon le code de la première porte rouge
set -euo pipefail

ARBRE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
[[ "$(id -u)" -ne 0 ]] || { echo "ÉCHEC: les portes se jouent sans privilège — des témoins mesurent un refus de permission que root ne voit pas" >&2; exit 1; }
export LANG=C.UTF-8 LC_ALL=C.UTF-8

# Les deps du runtime AVANT les deux portes : des témoins de deploy/ lancent le runtime réel et se
# sautent sans elles (« dépendances du runtime absentes »).
#
# Elles viennent de hex.pm, comme dans suite.sh : trois tentatives, et un délai de requête hex de 120 s
# (surchargeable). Sur un lien lent (~18 Ko/s, 2026-11-03), une seule tentative au délai par défaut
# tombait à chaque run sur `Request failed (:timeout)` avant qu'aucune porte ne joue ; ce que deps.get
# a déjà tiré reste sur place, chaque tentative repart de là.
#
# Posées depuis le cache et vérifiées par prepare.sh (`LCARS_CI_DEPS_LIEES=1`, .gitea/ci/entrees.sh),
# elles n'ont rien à demander au registre hex : `deps.get` l'interroge même satisfait, et un registre
# injoignable rougissait le job (run 6409). Le contrôle se rejoue ici, hors ligne (`HEX_OFFLINE`) : il
# ne lit que `mix.lock` et `deps/`. S'il échoue, ou sans ce fait, c'est le chemin d'avant, ses trois
# tentatives comprises — le repli, et le seul endroit où cette porte installe quoi que ce soit.
export HEX_HTTP_TIMEOUT="${HEX_HTTP_TIMEOUT:-120}"
# La ligne de la porte `$1` au bilan du job (.gitea/ci/bilan.sh), quand prepare.sh l'a ouvert.
bilan_porte() {
  [[ -n "${LCARS_CI_BILAN:-}" && -w "$LCARS_CI_BILAN/portes" ]] || return 0
  printf '%s|%s|%s\n' "registre hex" "$2" "porte $1" >>"$LCARS_CI_BILAN/portes" || true
}
deps_runtime() {
  local tentative=1
  if [[ "${LCARS_CI_DEPS_LIEES:-}" == 1 ]] &&
     ( cd "$ARBRE/runtime" && HEX_OFFLINE=1 MIX_ENV="test" mix deps.loadpaths --no-compile >/dev/null 2>&1 ); then
    echo "deps du runtime posées depuis le cache et satisfaites par mix.lock : aucun appel au registre hex"
    bilan_porte "$1" "non interrogé"
    return 0
  fi
  bilan_porte "$1" "interrogé (repli : mix local.hex, local.rebar, deps.get)"
  until ( cd "$ARBRE/runtime" \
    && mix local.hex --force --if-missing >/dev/null \
    && mix local.rebar --force --if-missing >/dev/null \
    && MIX_ENV="test" mix deps.get ); do
    if [[ "$tentative" -ge 3 ]]; then
      echo "ÉCHEC: les deps du runtime (mix local.hex / local.rebar / deps.get) ne s'installent pas, $tentative tentatives — aucune porte n'a joué" >&2
      return 1
    fi
    echo "deps du runtime en échec (tentative $tentative/3), nouvel essai dans $(( tentative * 15 )) s" >&2
    sleep "$(( tentative * 15 ))"
    tentative=$(( tentative + 1 ))
  done
}
porte_deploy() { deps_runtime deploy && "$ARBRE/deploy/gate.sh"; }
porte_runtime() { deps_runtime runtime && cd "$ARBRE/runtime" && mix gate; }

# ─── UNE PORTÉE ──────────────────────────────────────────────────────────────────────────────────
# Les suites viennent de la carte ; chaque porte prend les siennes, et une porte sans suite ne joue
# rien (pas même les deps). Une suite qu'aucune des deux ne sait jouer est refusée par la porte.
portee_suites() {
  local liste
  liste="$(bash "$ARBRE/.gitea/ci/portee.sh" suites "${PORTEES[@]}")" || exit 1
  SUITES=()
  [[ -z "$liste" ]] || mapfile -t SUITES <<<"$liste"
}
portee_deploy() {
  local s
  local -a temoins=()
  for s in "${SUITES[@]}"; do [[ "$s" != deploy/* ]] || temoins+=("${s#deploy/}"); done
  if [[ "${#temoins[@]}" -eq 0 ]]; then
    echo "porte deploy, portée ${PORTEES[*]} : aucune suite à cette porte — rien à jouer"
    return 0
  fi
  echo "porte deploy, portée ${PORTEES[*]} : ${#temoins[@]} suite(s) — ${temoins[*]}"
  deps_runtime deploy || return 1
  "$ARBRE/deploy/gate.sh" --suites "${temoins[@]}" || return $?
}
portee_runtime() {
  local s f contrats="" dit="non joués"
  local -a exunit=() hors_mix=()
  for s in "${SUITES[@]}"; do
    case "$s" in
      deploy/*) ;;
      contrats) contrats=1; dit="joués" ;;
      shellcheck)
        while IFS= read -r f; do [[ -z "$f" ]] || hors_mix+=("shellcheck:$f"); done \
          < <(bash "$ARBRE/.gitea/ci/portee.sh" shell "${PORTEES[@]}") ;;
      runtime/test/*_test.exs) exunit+=("${s#runtime/}") ;;
      *) hors_mix+=("$s") ;;
    esac
  done
  if [[ "${#exunit[@]}" -eq 0 && "${#hors_mix[@]}" -eq 0 && -z "$contrats" ]]; then
    echo "porte runtime, portée ${PORTEES[*]} : aucune suite à cette porte — rien à jouer"
    return 0
  fi
  echo "porte runtime, portée ${PORTEES[*]} : ${#exunit[@]} ExUnit, ${#hors_mix[@]} de shell_gate, contrats $dit"
  deps_runtime runtime || return 1
  cd "$ARBRE/runtime" || return 1
  if [[ "${#exunit[@]}" -gt 0 ]]; then MIX_ENV="test" mix test "${exunit[@]}" || return $?; fi
  if [[ "${#hors_mix[@]}" -gt 0 ]]; then BATS_MISSING_FATAL=1 bash test/shell_gate.sh --suites "${hors_mix[@]}" || return $?; fi
  if [[ -n "$contrats" ]]; then MIX_ENV="test" mix lcars.contracts.check || return $?; fi
}
PORTEES=("${@:2}")
if [[ "${#PORTEES[@]}" -gt 0 ]]; then
  portee_suites
  case "$1" in
    deploy)  portee_deploy || exit $? ;;
    runtime) portee_runtime || exit $? ;;
    *)       echo "ÉCHEC: une portée se joue porte par porte — deploy ou runtime, puis la portée (reçu « $1 »)" >&2; exit 1 ;;
  esac
  exit 0
fi

case "${1:-}" in
  deploy)  porte_deploy ;;
  runtime) porte_runtime ;;
  "")      porte_deploy; porte_runtime ;;
  *)       echo "ÉCHEC: porte inconnue « $1 » — deploy ou runtime" >&2; exit 1 ;;
esac
