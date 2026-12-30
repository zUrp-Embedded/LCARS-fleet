#!/usr/bin/env bash
# le runner CI de la forge du poste — enrôlé par deploy/docker/forge-runner.sh quand aucun runner n'est en ligne, ses enregistrements périmés retirés
# APPLY-ON: wsl linux
# CHECK-ON: wsl linux
# NEEDS: root
# AFTER: 10-packages 12-docker-engine 48-forge-host

set -euo pipefail
# shellcheck source=../lib/provision-lib.sh
. "${PROVISION_LIB:?PROVISION_LIB non posé — ce module se joue par ./provision, pas nu}"

forge_fournie() { p_ok "forge fournie ($PROV_FORGE_URL) — son runner CI est à qui la tient ; cette installation n'en enrôle aucun"; }

advertise_addr
JOB_URL="$(job_forge_url "$PROV_FORGE_HOST_PORT" "$PROV_ADVERTISE")" || JOB_URL=""
SANS_ADRESSE="aucune adresse de cette machine ne joint la forge depuis un job CI (${PROV_ADVERTISE_WHY:-adresse annoncée : $PROV_ADVERTISE}) — le runner n'est pas enrôlé sur une adresse de loopback, qui désigne le conteneur du job lui-même"

RUNNERS=""
lire_runners() { # lire_runners → RUNNERS, la liste des runners de la forge en JSON ; rc 1 sans jeton, sans réponse ou sans liste
  local body rc=0
  RUNNERS=""
  [[ -s "$PROV_MASTER_TOKEN_FILE" ]] || return 1
  body="$(mktemp "${TMPDIR:-/tmp}/forge-runners.XXXXXX")"
  if forge_api GET "$PROV_FORGE_URL/api/v1/admin/actions/runners" "$body" --token-file "$PROV_MASTER_TOKEN_FILE" -m 10 >/dev/null; then
    RUNNERS="$(jq -ce '.runners | arrays' "$body" 2>/dev/null)" || rc=1
  else
    rc=1
  fi
  rm -f "$body"
  return "$rc"
}
# Le runner de CE poste se compte par son nom : un autre runner enregistré sur la forge — celui des
# images, posé au besoin (deploy/docker/runner-images.md) — n'est pas la machine de la CI du code. Compté
# avec, un runner du code mort passait pour « la CI a une machine ».
RUNNER_NOM=lcars-runner
en_ligne() { jq --arg nom "$RUNNER_NOM" '[.[] | select(.name == $nom and .status != "offline")] | length' <<<"$RUNNERS"; }
# un réenrôlement enregistre un runner neuf sous le même nom : les enregistrements plus anciens, hors ligne, sont périmés
perimes() { jq -r 'group_by(.name)[] | (max_by(.id).id) as $neuf | .[] | select(.id != $neuf and .status == "offline") | .id' <<<"$RUNNERS"; }

# ⚖ La mesure vit dans la lib (`prov_runner_ecart`) : le doctor du conteneur pose la MÊME question,
# et une seconde écriture aurait divergé. Ce module lui donne ce que cette passe donnerait au runner.
runner_ecart() { # runner_ecart → ce qui sépare le runner de ce poste de ce que cette passe lui donnerait
  prov_runner_ecart "$PROV_RUNNER_PROJECT-act-1" "$JOB_URL" "$PROV_RUNNER_LABELS"
}

# La config du runner (`configs:` de runner-compose.yml : capacité, caches montés dans les jobs, le
# fichier apt) vit DANS le conteneur, posée à sa création : un runner enrôlé garde celle de sa pose, et
# l'écart d'adresse ou de labels ne la voit pas. Elle se compare à ce que cette passe poserait.
# Le compose exige le plafond de mémoire du runner (LCARS_RUNNER_MEMORY) : il reçoit celui que
# forge-runner.sh poserait sur ce daemon. Sans lui, compose refuserait le fichier, et l'écart ne serait
# plus jamais vu. Un daemon qui ne le rend pas ne rend pas non plus la config en place : rien n'est dit.
config_ecart() { # config_ecart → rien si le runner porte la config de cette passe ; une phrase sinon
  local conteneur="$PROV_RUNNER_PROJECT-act-1" voulue en_place memoire
  memoire="$(runner_memoire "${PROV_DOCKER_BIN:-docker}")" || return 0
  voulue="$(LCARS_RUNNER_MEMORY="$memoire" "${PROV_DOCKER_BIN:-docker}" compose --env-file "$PROV_CONSTANTS_FILE" -f "$(repo_root)/deploy/docker/runner-compose.yml" \
    -p lcars-config-lue config --format json 2>/dev/null \
    | jq -j '[.configs.runner.content, .configs["apt-proxy"].content, .configs["apt-proxy-detect"].content]
             | map(gsub("\\$\\$"; "$")) | .[]' 2>/dev/null)" || return 0
  [[ -n "$voulue" ]] || return 0
  # `gsub` : compose rend un `$` du contenu échappé en `$$` ; le fichier posé porte `$`.
  # lectures séparées : un runner d'avant le proxy n'a pas `apt-proxy.conf`, et c'est un ÉCART, pas un
  # runner illisible — lu d'une traite, la lecture ratée rendait l'ensemble muet (relecture, 2026-10-14)
  en_place="$("${PROV_DOCKER_BIN:-docker}" exec "$conteneur" cat /etc/lcars-runner/config.yaml 2>/dev/null)" || return 0
  en_place+=$'\n'"$("${PROV_DOCKER_BIN:-docker}" exec "$conteneur" cat /etc/lcars-runner/apt-proxy.conf 2>/dev/null || true)"
  en_place+=$'\n'"$("${PROV_DOCKER_BIN:-docker}" exec "$conteneur" cat /etc/lcars-runner/apt-proxy-detect 2>/dev/null || true)"
  voulue="${voulue%$'\n'}"
  [[ "${en_place%$'\n'}" == "$voulue" ]] \
    || echo "porte une config (capacité, caches des jobs) qui n'est plus celle de l'installeur"
}

# Le cache apt des jobs vit dans le daemon embarqué du runner, pas dans sa config : absent, arrêté ou
# d'une autre recette, les jobs passent en direct et re-tirent leurs paquets à chaque run. Il se repose
# SANS recréer le runner (forge-runner.sh --apt-cache) : un cache qui ne peut pas se poser (registre ou
# miroir injoignable depuis le daemon) recréait sinon le runner à chaque passe, son job en cours avec.
cache_ecart() { # cache_ecart → rien si le cache apt des jobs tourne sur la recette de cette passe ; une phrase sinon
  local conteneur="$PROV_RUNNER_PROJECT-act-1" image etat
  # un runner dont la config ne se lit pas n'est pas mesurable, comme pour config_ecart : rien n'est dit
  [[ -n "$("${PROV_DOCKER_BIN:-docker}" exec "$conteneur" cat /etc/lcars-runner/config.yaml 2>/dev/null)" ]] || return 0
  image="$(apt_cache_image)" || return 0
  etat="$("${PROV_DOCKER_BIN:-docker}" exec "$conteneur" docker inspect -f '{{.State.Running}} {{.Config.Image}}' "$PROV_APT_CACHE" 2>/dev/null || true)"
  [[ "$etat" == "true $image" ]] || echo "n'a pas le cache apt des jobs en marche ($PROV_APT_CACHE, $image)"
}

reposer_cache() {
  if ! docker_endpoint; then
    p_warn "cache apt des jobs non reposable : $PROV_DOCKER_WHY"
    return 0
  fi
  p_step "le runner $PROV_RUNNER_PROJECT $(cache_ecart) : cache reposé, runner gardé"
  local rc=0
  DOCKER_BIN="$PROV_DOCKER_BIN" \
    run_capture bash "$(repo_root)/deploy/docker/forge-runner.sh" \
      --forge-api "$PROV_FORGE_URL/api/v1" --admin-token-file "$PROV_MASTER_TOKEN_FILE" --instance-url "$JOB_URL" \
      --network "$PROV_FORGE_NET" --project "$PROV_RUNNER_PROJECT" \
      --labels "$PROV_RUNNER_LABELS" --apt-cache || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    prov_dump_last
    p_warn "cache apt des jobs NON reposé (rc=$rc — le refus du délégué est au-dessus) — les jobs vont en direct"
    return 0
  fi
  local reste; reste="$(cache_ecart)"
  # un cache absent coûte des octets, jamais un job : un avertissement, pas une passe en échec. Un cache
  # présent qui répond en erreur coûterait des jobs : ce n'est pas cette passe qui le voit, c'est sa garde
  # (deploy/docker/apt-cache-guard.sh), qui le relance ou l'arrête sans attendre un apply
  if [[ -n "$reste" ]]; then
    p_warn "le runner $PROV_RUNNER_PROJECT $reste — les jobs vont en direct ; la passe suivante le retente, sans recréer le runner"
    return 0
  fi
  PROV_CHANGED=$((PROV_CHANGED + 1))
  p_chg "cache apt des jobs reposé — le runner n'a pas été recréé"
}

retirer_perimes() {
  local id
  while read -r id; do
    [[ -n "$id" ]] || continue
    if forge_api DELETE "$PROV_FORGE_URL/api/v1/admin/actions/runners/$id" /dev/null --token-file "$PROV_MASTER_TOKEN_FILE" -m 10 >/dev/null; then
      PROV_CHANGED=$((PROV_CHANGED + 1))
      p_chg "enregistrement périmé du runner retiré de la forge (id $id, hors ligne)"
    else
      p_warn "enregistrement périmé du runner non retiré (id $id, hors ligne) — la forge le liste encore"
    fi
  done < <(perimes)
}

# Seule la config a changé : le runner est recréé, ses volumes gardés (forge-runner.sh --reconfigure).
# Le réenrôlement (`down -v`) viderait le magasin du runner — ses images et les caches des jobs.
# occupé : le runner de ce poste, en ligne — un build du runner des images ne retient pas la recréation,
# un enregistrement mort encore marqué occupé non plus
occupe() { jq -e --arg nom "$RUNNER_NOM" 'any(.[]; .name == $nom and .status != "offline" and .busy == true)' <<<"$RUNNERS" >/dev/null 2>&1; }

reconfigurer() {
  # recréer un runner qui travaille tuerait son job, que la forge croirait vivant jusqu'à son délai
  if occupe; then
    p_drift "le runner $PROV_RUNNER_PROJECT $(config_ecart) — occupé par un job : recréé à la prochaine passe"
    return 0
  fi
  if ! docker_endpoint; then
    p_warn "runner CI non reconfigurable : $PROV_DOCKER_WHY"
    return 0
  fi
  p_step "le runner $PROV_RUNNER_PROJECT $(config_ecart) : recréé, volumes gardés"
  local rc=0
  DOCKER_BIN="$PROV_DOCKER_BIN" \
    run_capture bash "$(repo_root)/deploy/docker/forge-runner.sh" \
      --forge-api "$PROV_FORGE_URL/api/v1" --admin-token-file "$PROV_MASTER_TOKEN_FILE" --instance-url "$JOB_URL" \
      --network "$PROV_FORGE_NET" --project "$PROV_RUNNER_PROJECT" \
      --labels "$PROV_RUNNER_LABELS" --reconfigure || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    prov_dump_last
    p_drift "runner CI NON reconfiguré (rc=$rc — le refus du délégué est au-dessus) — il garde sa config d'avant"
    return 0
  fi
  # recréé, il se reconnecte avec son enregistrement : la forge doit le revoir en ligne
  local i
  for i in $(seq 1 30); do
    lire_runners && [[ "$(en_ligne)" -gt 0 ]] && break
    [[ "$i" -lt 30 ]] && sleep 2
  done
  if ! lire_runners || [[ "$(en_ligne)" -eq 0 ]]; then
    p_drift "runner CI reconfiguré mais la forge ne le revoit pas en ligne après 60 s — la CI attendra"
    return 0
  fi
  PROV_CHANGED=$((PROV_CHANGED + 1))
  p_chg "runner CI reconfiguré — capacité, caches des jobs et cache apt de cette passe"
}

converge_ci_runner() {
  [[ -n "$JOB_URL" ]] || { p_drift "$SANS_ADRESSE"; return 0; }
  [[ -s "$PROV_MASTER_TOKEN_FILE" ]] \
    || { p_warn "runner CI non enrôlable : aucun jeton master ($PROV_MASTER_TOKEN_FILE)"; return 0; }
  # une liste illisible n'est pas une liste vide : forge-runner.sh remplacerait le runner existant
  lire_runners \
    || { p_warn "runner CI non mesurable (API muette ou réponse illisible) — rien n'est enrôlé sur une liste inconnue"; return 0; }
  local n ecart
  n="$(en_ligne)"
  if [[ "$n" -gt 0 ]]; then
    ecart="$(runner_ecart)"
    if [[ -z "$ecart" ]]; then
      # la recréation repose aussi le cache : un seul geste quand la config a changé
      if [[ -n "$(config_ecart)" ]]; then
        reconfigurer
        return 0
      fi
      if [[ -n "$(cache_ecart)" ]]; then
        reposer_cache
        return 0
      fi
      p_ok "$n runner(s) CI en ligne — la CI de cette forge a une machine"
      retirer_perimes
      return 0
    fi
    p_step "le runner $PROV_RUNNER_PROJECT $ecart : réenrôlé"
  fi
  if ! docker_endpoint; then
    p_warn "runner CI non enrôlable : $PROV_DOCKER_WHY"
    return 0
  fi
  p_step "forge du poste : enrôlement du runner CI (projet $PROV_RUNNER_PROJECT, réseau $PROV_FORGE_NET)"
  local rc=0
  DOCKER_BIN="$PROV_DOCKER_BIN" \
    run_capture bash "$(repo_root)/deploy/docker/forge-runner.sh" \
      --forge-api "$PROV_FORGE_URL/api/v1" --admin-token-file "$PROV_MASTER_TOKEN_FILE" --instance-url "$JOB_URL" \
      --network "$PROV_FORGE_NET" --project "$PROV_RUNNER_PROJECT" \
      --labels "$PROV_RUNNER_LABELS" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    prov_dump_last
    p_drift "runner CI NON enrôlé (rc=$rc — le refus du délégué est au-dessus) — la CI restera en attente"
    return 0
  fi
  PROV_CHANGED=$((PROV_CHANGED + 1))
  p_chg "runner CI enrôlé — la forge du poste peut faire tourner sa CI"
  lire_runners && retirer_perimes
  return 0
}

check() {
  [[ "$PROV_FORGE_DU_POSTE" -eq 1 ]] || { forge_fournie; verdict_check; }
  if ! forge_up; then
    p_ok "forge du poste éteinte — le runner n'est pas mesurable, et son absence n'est pas une dérive"
    verdict_check
  fi
  [[ -n "$JOB_URL" ]] || { p_drift "$SANS_ADRESSE"; verdict_check; }
  if ! lire_runners; then
    p_warn "runner CI non mesurable (jeton master absent, API muette ou réponse illisible) — la CI peut être sans machine"
    verdict_check
  fi
  local n ecart perime
  n="$(en_ligne)"
  ecart="$(runner_ecart)"
  if [[ "$n" -eq 0 ]]; then
    p_drift "aucun runner CI en ligne — la CI acceptera des jobs que rien ne servira"
  elif [[ -n "$ecart" ]]; then
    p_drift "le runner $PROV_RUNNER_PROJECT $ecart — l'apply le réenrôle"
  elif [[ -n "$(config_ecart)" ]]; then
    p_drift "le runner $PROV_RUNNER_PROJECT $(config_ecart) — l'apply le recrée, volumes gardés"
  elif [[ -n "$(cache_ecart)" ]]; then
    p_drift "le runner $PROV_RUNNER_PROJECT $(cache_ecart) — l'apply le repose, sans recréer le runner"
  else
    p_ok "$n runner(s) CI en ligne — la CI de cette forge a une machine"
  fi
  perime="$(perimes | paste -sd' ' -)"
  [[ -z "$perime" ]] || p_drift "enregistrement(s) périmé(s) du runner sur la forge, hors ligne (id $perime) — l'apply les retire"
  verdict_check
}

apply() {
  [[ "$PROV_FORGE_DU_POSTE" -eq 1 ]] || { forge_fournie; verdict_apply; }
  if ! forge_up; then
    p_warn "forge du poste éteinte — enrôlement du runner reporté (48 la monte)"
    verdict_apply
  fi
  converge_ci_runner
  verdict_apply
}

case "${1:-}" in check|apply) "$1" ;; *) p_die "mode inconnu: ${1:-} (check|apply)" ;; esac
