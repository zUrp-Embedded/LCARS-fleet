#!/usr/bin/env bash
# PROTO-V2 — enrôlement per-humain : ~/.lcars, ~/pods, env seed-once, sondes creds (instruct-only)
# JOUE PAR : le convergeur d'humains, pour chaque humain de la fleet, dans l'ordre des noms.
# Ni terrain ni dependance ne se declarent ici : ces en-tetes ne sont lus que dans
# `deploy/modules.d`, et les recopier ici promettait une mecanique que personne ne joue.

set -euo pipefail
# L'hote nomme le protocole per-humain (LCARS_HUMAN_PROTOCOL) : le convergeur, ou un temoin. Le
# contrat de ce dialecte est dans le fichier source, il ne se recopie pas ici.
# shellcheck source=../lib/human-protocol.sh
. "${LCARS_HUMAN_PROTOCOL:?LCARS_HUMAN_PROTOCOL non posé — lance via human-converger, pas le module nu}"

HOME_DIR="$(human_home)"
ENV_FILE="$HOME_DIR/.lcars/fleet.env"
TEMPLATE="$LCARS_PREFIX/etc/fleet.env.template"

#
# ⚠ ET IL CONVERGE, il ne se seed PAS une fois. C'est l'inverse de `fleet.env` juste en dessous,
# et la différence est le SUJET : l'env est la configuration d'un humain, ce bloc est une limite
# posée sur ce qu'un agent a le droit de faire. Une limite qu'un premier passage pose et qu'aucun
# suivant ne rétablit n'est pas une limite.
# La source vit dans le provisionnement lui-même — pas sous `$LCARS_PREFIX/etc` comme le template
# d'env : celui-là dépend de `60-deploy`, et un garde-fou qui n'existe que si un autre module a
# réussi avant lui est absent précisément les jours où il compte.
# ⚠ RELATIF AU MODULE, PAS `repo_root()` : le fichier vit en frere du module (`../agent/`), et un
# chemin relatif au fichier dit ou il est sans rien supposer de qui joue le module — `repo_root()`
# demanderait une racine, donc un contrat avec le lanceur.
AUTOMODE_SRC="${LCARS_AUTOMODE_SRC:-$(dirname "${BASH_SOURCE[0]}")/../agent/claude-automode.json}"
CLAUDE_SETTINGS="$HOME_DIR/.claude/settings.json"

# Le fichier porte-t-il DÉJÀ le bloc canonique ? Comparaison sur la valeur normalisée (`jq -S`),
# pas sur les octets : un fichier ré-indenté par le harnais n'est pas une dérive.
automode_current() {
  [[ -r "$CLAUDE_SETTINGS" ]] || return 1
  jq -S -c '.autoMode // {} | {hard_deny, classifyAllShell}' "$CLAUDE_SETTINGS" 2>/dev/null
}
automode_wanted() {
  jq -S -c '{hard_deny, classifyAllShell}' "$AUTOMODE_SRC" 2>/dev/null
}

apply_automode() {
  [[ -r "$AUTOMODE_SRC" ]] || { p_fail "garde-fou d'écriture introuvable ($AUTOMODE_SRC)"; return 1; }
  [[ "$(automode_current)" == "$(automode_wanted)" ]] && return 0

  mkdir -p "$HOME_DIR/.claude" || { p_fail "mkdir ~/.claude"; return 1; }

  local base='{}'
  if [[ -f "$CLAUDE_SETTINGS" ]]; then
    jq -e . "$CLAUDE_SETTINGS" >/dev/null 2>&1 \
      || { p_fail "$CLAUDE_SETTINGS n'est pas du JSON valide — garde-fou NON posé, rien n'a été touché"; return 1; }
    base="$(cat "$CLAUDE_SETTINGS")"
  fi

  local tmp
  tmp="$(mktemp "$HOME_DIR/.claude/.settings.XXXXXX")" || { p_fail "tmp settings"; return 1; }
  # `*` fusionne les objets et REMPLACE les tableaux : les clefs voisines de l'humain survivent,
  # `hard_deny` est repris en entier — une règle à moitié reprise ne garde rien.
  if ! printf '%s' "$base" | jq --slurpfile a "$AUTOMODE_SRC" '.autoMode = ((.autoMode // {}) * $a[0])' > "$tmp"; then
    rm -f "$tmp"; p_fail "fusion du garde-fou en échec"; return 1
  fi
  chmod 0644 "$tmp"
  mv -f "$tmp" "$CLAUDE_SETTINGS" || { rm -f "$tmp"; p_fail "écriture de $CLAUDE_SETTINGS"; return 1; }
  LCARS_CHANGED=$((LCARS_CHANGED + 1))
  p_chg "garde-fou d'écriture fusionné dans $CLAUDE_SETTINGS (les autres clefs sont intactes)"
}

GITCONFIG_EMAIL() { git config --global --get user.email 2>/dev/null || true; }

# Le compte forge de LCARS_LOGIN, en « full_name<TAB>email ». Vide si la forge ne répond pas, si le
# jeton système n'est pas là, ou si ce login n'a pas de compte — trois absences qu'on ne comble pas.
# ⚠ AN ACCOUNT WITH NO USABLE ADDRESS IS NOT AN ABSENT ACCOUNT. Its address is then the
# provisioning one, `<login>@lcars.local`, that EVERY forge account receives (forge.tf, accounts.tf,
# forge-bootstrap.sh), and the third column says where it came from. Two cases:
#   - an EMPTY address (read on 2026-09-23, cause not established): read as « no account », it made
#     this module exit silently at every pass, and the human never had a git identity;
#   - the PLACEHOLDER `<id>+<login>@<no-reply domain>` that Gitea 1.26 shows a non-admin reader for
#     an account that ticked `keep_email_private` (`services/convert/user.go`). It maps commits to
#     the account by its numeric id only (a rebuilt forge gives that id to someone else), and the
#     publication rail would take it for a public identity: it is never posed. It is recognised by
#     the account's OWN id and login, whatever `NO_REPLY_ADDRESS` the forge was given.
#
# ⚠ THE SYSTEM TOKEN IS ASKED OF THE AUTHORITY: this module runs as the human, and on a workstation
# the token file is 0600 lcars-authority. Read directly, it was unreadable at every pass, this
# function returned nothing in silence, and no human ever got a git identity (bench 2002,
# 2026-09-26). The file is used when readable (the container), the authority client otherwise. The
# token stays in memory and reaches curl through a descriptor: never on disk, never in argv.
system_token() { # the system token on stdout, or nothing
  if [[ -r "$LCARS_SYSTEM_TOKEN_FILE" ]]; then
    cat "$LCARS_SYSTEM_TOKEN_FILE"
  else
    "${LCARS_AUTHORITY_ASK_BIN:-$LCARS_LINK_DIR/lcars-authority-ask}" "$LCARS_SYSTEM_ACCOUNT" 2>/dev/null
  fi
}
forge_account() {
  [[ -n "$FORGE_BASE_URL" ]] || return 0
  local tok; tok="$(system_token)" && [[ -n "$tok" ]] || return 0
  forge_curl <(printf '%s\n' "$tok") -s -m 10 \
       "$FORGE_BASE_URL/api/v1/users/$LCARS_LOGIN" 2>/dev/null \
    | jq -r --arg conv "$LCARS_LOGIN@lcars.local" --arg login "$LCARS_LOGIN" \
        'if type=="object" and ((.login // "") != "") then
           (.email | if type=="string" then . else "" end) as $e
           | ((.id // "") | tostring) as $id
           | ($e | ascii_downcase | startswith("\($id)+\($login | ascii_downcase)@")) as $placeholder
           | if $e != "" and ($e | contains("@")) and ($placeholder | not)
             then "\(.full_name // "")\t\($e)\tcompte"
             else "\(.full_name // "")\t\($conv)\tprovisionnement" end
         else empty end' \
       2>/dev/null || true
}

# La sonde ne PARLE que si cette personne a un compte forge. « Pas de compte » est un fait que
# `63-forge-tokens` possède déjà et rapporte ; le redire ici en ferait deux, et deux voix sur un même fait
# divergent le jour où l'une des deux change.
check_git_identity() {
  local mail; mail="$(GITCONFIG_EMAIL)"
  if [[ -n "$mail" ]]; then
    p_ok "identité git posée pour $LCARS_LOGIN <$mail> (le fichier lui appartient — on n'y revient pas)"
    return 0
  fi
  local acct; acct="$(forge_account)"
  [[ -n "$acct" ]] || return 0
  p_drift "identité git absente pour $LCARS_LOGIN — ses commits signeront <login>@<hostname>, que la forge ne mappe sur aucun compte (ni attribution ni avatar) ; l'apply la pose depuis son compte forge"
}

apply_git_identity() {
  local mail; mail="$(GITCONFIG_EMAIL)"
  [[ -z "$mail" ]] || return 0
  local acct name email
  acct="$(forge_account)"
  if [[ -z "$acct" ]]; then
    return 0
  fi
  # Découpe par expansion, PAS par `read` : la tabulation est un blanc d'IFS, et `read` fusionnerait
  # le champ vide d'un compte sans nom complet — tout se décalerait d'une colonne.
  local rest source
  name="${acct%%$'\t'*}"
  rest="${acct#*$'\t'}"
  email="${rest%%$'\t'*}"
  source="${rest#*$'\t'}"
  [[ -n "$name" ]] || name="$LCARS_LOGIN"
  git config --global user.name  "$name"  || { p_fail "git config user.name pour $LCARS_LOGIN"; return 1; }
  git config --global user.email "$email" || { p_fail "git config user.email pour $LCARS_LOGIN"; return 1; }
  LCARS_CHANGED=$((LCARS_CHANGED + 1))
  if [[ "$source" == "provisionnement" ]]; then
    p_chg "identité git posée : $name <$email> (le compte ne montre pas d'adresse utilisable à ce jeton — vide ou masquée : celle du provisionnement, que tout compte forge reçoit)"
  else
    p_chg "identité git posée : $name <$email> (depuis son compte forge — c'est elle qui mappe ses commits, avatar compris)"
  fi
}

# Sondes d'identité — verdicts + consignes, AUCUNE mutation, TOUJOURS en warn : les credentials
# sont des gestes de l'humain, un apply ne peut ni les converger ni échouer dessus.
probe_identity() {
  local pods_login="$HOME_DIR/.claude-pods"
  if [[ -f "$pods_login/.credentials.json" ]]; then
    p_ok "login dédié aux pods présent — sa VALIDITÉ est tranchée au spawn par le runtime (Credentials.Gate), pas ici"
  else
    p_warn "login dédié aux pods absent — l'humain lance « CLAUDE_CONFIG_DIR=$pods_login claude auth login » (geste d'identité, jamais automatisé) ; un nouveau login peut ne pas atteindre les pods déjà lancés, il faut alors les relancer"
  fi
  if [[ -f "$HOME_DIR/.claude/.credentials.json" ]]; then
    p_ok "fichier de credentials claude du siège présent"
  else
    p_warn "credentials claude du siège absentes ($HOME_DIR/.claude/.credentials.json) — le siège sera refusé au spawn ; l'humain lance « claude », /login, bonjour, /exit (geste d'identité, jamais automatisé)"
  fi
}

check() {
  [[ -n "$HOME_DIR" && -d "$HOME_DIR" ]] || { p_fail "home de $LCARS_LOGIN introuvable"; verdict_check; }

  local d
  # ⚠ `.lcars/log` EST DANS LA BOUCLE, sinon l'angle mort est DOUBLE : cree par `mkdir -p` sans chmod
  # propre, il nait au umask (0755 mesure chez les deux humains de la machine) alors que la table
  # affirme 0700 — et un check qui ne le regarderait pas laisserait le doctor aveugle sur un
  # repertoire qui porte les journaux d'un humain.
  for d in "$HOME_DIR/.lcars" "$HOME_DIR/.lcars/log" "$HOME_DIR/pods"; do
    if [[ -d "$d" && "$(stat -c '%a %U' "$d")" == "700 $LCARS_LOGIN" ]]; then
      p_ok "$d (0700 $LCARS_LOGIN)"
    else
      p_drift "$d absent ou pas 0700 $LCARS_LOGIN"
    fi
  done

  if [[ -f "$ENV_FILE" ]]; then
    if grep -q '^FORGE_BASE_URL=' "$ENV_FILE"; then
      p_ok "fleet.env présent (FORGE_BASE_URL posé)"
    else
      p_drift "fleet.env présent mais FORGE_BASE_URL manquant — fleet start refusera ; édite $ENV_FILE"
    fi
  else
    p_drift "fleet.env absent ($ENV_FILE)"
  fi

  if [[ ! -r "$AUTOMODE_SRC" ]]; then
    p_fail "garde-fou d'écriture introuvable ($AUTOMODE_SRC) — le provisionnement est incomplet"
  elif [[ "$(automode_current)" == "$(automode_wanted)" ]]; then
    p_ok "garde-fou d'écriture des agents en place ($CLAUDE_SETTINGS)"
  else
    p_drift "garde-fou d'écriture absent ou divergent dans $CLAUDE_SETTINGS — l'apply le fusionne, le reste du fichier n'est pas touché"
  fi

  check_git_identity
  probe_identity
  verdict_check
}

apply() {
  [[ -n "$HOME_DIR" && -d "$HOME_DIR" ]] || { p_fail "home de $LCARS_LOGIN introuvable"; verdict_apply; }

  mkdir -p "$HOME_DIR/.lcars" "$HOME_DIR/.lcars/log" "$HOME_DIR/pods" || { p_fail "mkdir ~/.lcars ~/pods"; verdict_apply; }
  chmod 0700 "$HOME_DIR/.lcars" "$HOME_DIR/.lcars/log" "$HOME_DIR/pods" || { p_fail "chmod 0700"; verdict_apply; }

  apply_automode

  if [[ ! -f "$ENV_FILE" ]]; then
    if [[ -r "$TEMPLATE" ]]; then
      local tmp
      tmp="$(mktemp "$HOME_DIR/.lcars/.env.XXXXXX")" || { p_fail "tmp env"; verdict_apply; }
      if [[ -n "$FORGE_BASE_URL" ]]; then
        # Le template ne porte AUCUN FORGE_BASE_URL actif (une valeur en dur viserait une forge
        # réelle pour tout conteneur seedé) : l'URL connue du provisioning s'APPEND. Un sed sur la
        # ligne du template réécrirait du commentaire et n'injecterait rien.
        { cat "$TEMPLATE"; echo ""; echo "FORGE_BASE_URL=$FORGE_BASE_URL"; } > "$tmp"
      else
        cat "$TEMPLATE" > "$tmp"
      fi
      # L'exposition des listeners est une propriété du DÉPLOIEMENT, pas de l'humain : le runtime
      # lie en loopback par défaut, ce qui dans un conteneur rend le deck injoignable depuis un
      # navigateur (la loopback est celle du conteneur). Elle voyage donc par l'environnement du
      # substrat — et doit atterrir ICI, parce que `fleet` lit ce fichier et non l'environnement
      # du conteneur : un `su - <humain>` repart d'un environnement vierge.
      if [[ -n "${LCARS_BIND_HOST:-}" ]]; then
        { echo ""; echo "LCARS_BIND_HOST=$LCARS_BIND_HOST"; } >> "$tmp"
      fi
      chmod 0600 "$tmp"
      mv -f "$tmp" "$ENV_FILE"
      LCARS_CHANGED=$((LCARS_CHANGED + 1))
      p_chg "fleet.env seedé depuis le template${FORGE_BASE_URL:+ (FORGE_BASE_URL=$FORGE_BASE_URL)} — désormais À L'HUMAIN, plus jamais réécrit ici"
    else
      p_fail "template absent ($TEMPLATE) — lance d'abord 60-deploy"
    fi
  fi

  if [[ -f "$ENV_FILE" ]] && [[ -n "$FORGE_BASE_URL" ]] \
     && ! grep -q '^FORGE_BASE_URL=' "$ENV_FILE"; then
    local tmpu
    tmpu="$(mktemp "$HOME_DIR/.lcars/.env.XXXXXX")" || { p_fail "tmp env (adresse forge)"; verdict_apply; }
    {
      cat "$ENV_FILE"
      echo ""
      echo "# — posé par 70-human : l'adresse de la forge, connue du provisionnement —"
      echo "FORGE_BASE_URL=$FORGE_BASE_URL"
    } > "$tmpu"
    chmod 0600 "$tmpu"
    mv -f "$tmpu" "$ENV_FILE"
    LCARS_CHANGED=$((LCARS_CHANGED + 1))
    p_chg "adresse de la forge câblée dans $ENV_FILE (FORGE_BASE_URL=$FORGE_BASE_URL)"
  elif [[ -f "$ENV_FILE" ]] && ! grep -q '^FORGE_BASE_URL=' "$ENV_FILE"; then
    p_drift "fleet.env sans FORGE_BASE_URL et aucune forge connue — fleet start refusera ; monte la forge (48-forge-host) ou édite $ENV_FILE"
  fi

  apply_git_identity
  probe_identity
  verdict_apply
}

case "${1:?usage: 70-human.sh <check|apply>}" in
  check) check ;;
  apply) apply ;;
  *) p_die "mode inconnu: $1 (check|apply)" ;;
esac
