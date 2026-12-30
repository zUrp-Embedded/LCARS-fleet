#!/usr/bin/env bash
# sonde du CONTRAT VENDOR — les drapeaux dont le launcher depend existent-ils encore, et la surface
# que le binaire embarque (ses skills, ses commandes) est-elle celle qu'on a revue ?
#
# `claude_launch.sh` depend d'une vingtaine de drapeaux mesures a des versions PRECISES du binaire
# vendor, et le binaire se met a jour tout seul. Sans cette sonde, un drapeau renomme s'apprend au
# PREMIER POD CASSE, plusieurs couches sous l'endroit ou la cause vit.
#
# LES SKILLS EMBARQUEES. Le binaire compile une quinzaine de skills, et certaines ecrivent dans les
# reglages du harnais ou lancent du travail hors de la fleet : celles-la sont refusees au modele de
# chaque pod (`Fleet.Spawner.Pod.Assets.refused_skills/0`). Une skill que le vendor AJOUTE doit faire
# rougir quelque chose plutot qu'arriver en silence dans chaque pod : c'est ici. Rouge, on revoit la
# liste des refus, puis la liste attestee ci-dessous.
#
#   QUELLE LISTE ELLE ATTESTE. Celle que le binaire declare dans le message `system/init` de
#   `-p --output-format stream-json`, dans un environnement HERMETIQUE : home et config jetables,
#   `--setting-sources ""`, AUCUN identifiant, telemetrie coupee, et l'API pointee sur un port local
#   ferme. Le message `init` sort avant toute authentification ; sans identifiant, le binaire rend
#   ensuite « Not logged in » et s'arrete de lui-meme, sans appeler l'API (mesure 2.1.321). La sonde
#   lit la ligne puis tue le processus. AUCUN modele n'est appele.
#   Deux champs du message sont attestes : `skills` (ce que l'outil Skill liste) et le reste de
#   `slash_commands` (les commandes integrees, dont `/init` : le modele en atteint certaines par
#   l'outil Skill, cf. https://code.claude.com/docs/en/skills).
#
#   CE N'EST PAS LA LISTE QU'UN VRAI POD VOIT. Celle-la depend du compte et des drapeaux distants du
#   vendor, donc de l'hote : mesuree le 2026-11-12 par l'architecte en 2.1.321, sous un vrai login,
#   le modele voyait 14 skills, dont `schedule` et `keybindings-help` (absentes ici) et `init` et
#   `security-review` (ici des commandes), sans `deep-research`, `verify`, `debug`, `batch`, `doctor`
#   ni `run-skill-generator` (presentes ici) ; starfleet voyait en plus `artifact-capabilities`,
#   `artifact-design` et `artifact-diagramming`. La liste hermetique, elle, ne depend que du binaire :
#   c'est elle qu'une mise a jour du vendor fait bouger, et la seule qu'une sonde puisse figer.
#
# CE QU'ELLE NE COUVRE PAS : l'algo de SLUGIFICATION (`SeedStore.slugify`), l'autre contrat vendor.
# Un changement la-bas ne casse rien VISIBLEMENT — il fait pointer le resume vers un repertoire
# vide, donc un pod repart sans sa memoire au lieu d'echouer. Le sonder demanderait de LANCER une
# vraie session : non fait ici, et nomme pour qu'on ne croie pas le contrat entierement couvert.
# Ni les skills qu'un compte ou un drapeau distant ajoute (ci-dessus).
#
# USAGE : claude_probe.sh [--bin claude]
# EXIT  : 0 contrat tenu · 1 contrat ROMPU (drapeaux absents, surface embarquee changee ou
#         illisible — nommes sur stderr) · 2 le binaire vendor est introuvable ou ne repond pas a --help

set -euo pipefail

CLAUDE_BIN="${CLAUDE_BIN:-claude}"
JQ_BIN="${LCARS_JQ_BIN:-jq}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bin) CLAUDE_BIN="${2:?}"; shift 2 ;;
    -h|--help) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "claude_probe: option inconnue: $1" >&2; exit 1 ;;
  esac
done

# Les drapeaux LOAD-BEARING : ceux dont l'absence casse un spawn ou un contrat de pod, pas la liste
# exhaustive de ce que le launcher passe — un drapeau cosmetique qui disparait degrade, il ne ment pas.
REQUIRED=(
  --system-prompt-file      # le SP du role ; sans lui le pod demarre SANS son mandat
  --append-system-prompt-file
  --setting-sources         # d'ou viennent les settings ; sans lui, ceux de l'humain fuient
  --settings                # le settings.json compose du pod, et les refus de skills qu'il porte
  --mcp-config              # la socket MCP par-pod
  --strict-mcp-config       # interdit les serveurs MCP hors config — mur de perimetre
  --permission-mode         # allow/deny enforces ; sans lui, le defaut du vendor s'applique
  --tools                   # les outils natifs d'un pod sans humain ; sans lui, tout le jeu du vendor
  --allowedTools            # la scope du cap-profile
  --disallowedTools
  --model
  --effort
  --session-id              # l'identite de session, base du resume
  --resume
  --remote-control          # visibilite Desktop
  --plugin-dir              # le seul vehicule des skills du catalogue vers un pod
)

# La surface embarquee attestee — Claude Code 2.1.321, environnement hermetique (en-tete), triee.
EMBEDDED_SKILLS=(
  batch claude-api code-review dataviz debug deep-research doctor fewer-permission-prompts loop
  plugin-authoring run run-skill-generator simplify update-config verify workflow-authoring
)
EMBEDDED_COMMANDS=(
  __remote-workflow agents auto-mode-setup autocompact clear color compact config context effort
  fast focus goal heapdump init insights list-agents mcp model output-style recap reload-plugins
  reload-skills rename security-review team-onboarding usage workflow-launch-exec
)

CLAUDE_PATH="$(command -v "$CLAUDE_BIN" 2>/dev/null || true)"
[[ -n "$CLAUDE_PATH" ]] \
  || { echo "claude_probe: binaire vendor introuvable: $CLAUDE_BIN" >&2; exit 2; }

HELP="$("$CLAUDE_PATH" --help 2>&1)" \
  || { echo "claude_probe: '$CLAUDE_BIN --help' a echoue" >&2; exit 2; }

[[ -n "$HELP" ]] || { echo "claude_probe: '$CLAUDE_BIN --help' n'a rien rendu" >&2; exit 2; }

VERSION="$("$CLAUDE_PATH" --version 2>/dev/null | head -1 || echo inconnue)"
BROKEN=0

# Le vendor factorise deux drapeaux en `--system-prompt[-file]` : on retire `[` et `]` AVANT de
# chercher, sinon le token exact est introuvable et le contrat declare rompu sur un drapeau present.
HELP_FLAT="${HELP//[/}"
HELP_FLAT="${HELP_FLAT//]/}"

MISSING=()
for flag in "${REQUIRED[@]}"; do
  grep -qE -- "(^|[[:space:]])${flag}([[:space:],=]|\$)" <<<"$HELP_FLAT" || MISSING+=("$flag")
done

if [[ ${#MISSING[@]} -gt 0 ]]; then
  echo "claude_probe: CONTRAT VENDOR ROMPU (version $VERSION) — drapeaux absents de --help :" >&2
  printf '  %s\n' "${MISSING[@]}" >&2
  echo "claude_probe: un spawn echouera au premier pod ; corriger bin/claude_launch.sh" >&2
  BROKEN=1
fi

# Le message `init`, lu dans l'environnement hermetique de l'en-tete. `env -i` : rien de l'appelant
# n'entre (ni son login, ni ses proxies, ni ses reglages). Le processus est tue des que la ligne est
# la ; 30 s au plus sinon.
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/cwd"
(
  cd "$WORK/cwd"
  exec env -i PATH=/usr/bin:/bin HOME="$WORK" CLAUDE_CONFIG_DIR="$WORK/.claude" \
    ANTHROPIC_BASE_URL=http://127.0.0.1:9 \
    DISABLE_TELEMETRY=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_AUTOUPDATER=1 \
    "$CLAUDE_PATH" -p "lcars vendor probe" --output-format stream-json --verbose --setting-sources ""
) >"$WORK/out" 2>"$WORK/err" &
PROBE_PID=$!
INIT=""
for _ in $(seq 1 300); do
  INIT="$(head -n1 "$WORK/out" 2>/dev/null | "$JQ_BIN" -c 'select(.type == "system" and .subtype == "init")' 2>/dev/null || true)"
  [[ -n "$INIT" ]] && break
  kill -0 "$PROBE_PID" 2>/dev/null || break
  sleep 0.1
done
kill "$PROBE_PID" 2>/dev/null || true
wait "$PROBE_PID" 2>/dev/null || true
[[ -n "$INIT" ]] || INIT="$(head -n1 "$WORK/out" 2>/dev/null | "$JQ_BIN" -c 'select(.type == "system" and .subtype == "init")' 2>/dev/null || true)"

# Ecart entre la liste attestee et la liste lue : nomme ce qui est ajoute et ce qui est retire.
surface_drift() {
  local label=$1 actual=$2; shift 2
  local expected added removed
  expected="$(printf '%s\n' "$@" | sort -u)"
  added="$(comm -13 <(printf '%s\n' "$expected") <(printf '%s\n' "$actual" | sed '/^$/d' | sort -u))"
  removed="$(comm -23 <(printf '%s\n' "$expected") <(printf '%s\n' "$actual" | sed '/^$/d' | sort -u))"
  [[ -z "$added$removed" ]] && return 0
  echo "claude_probe: CONTRAT VENDOR ROMPU (version $VERSION) — $label embarquees changees :" >&2
  [[ -n "$added" ]] && sed 's/^/  ajoutee : /' <<<"$added" >&2
  [[ -n "$removed" ]] && sed 's/^/  retiree : /' <<<"$removed" >&2
  return 1
}

if [[ -z "$INIT" ]]; then
  echo "claude_probe: CONTRAT VENDOR ROMPU (version $VERSION) — aucun message system/init lu de '-p --output-format stream-json' : la surface embarquee n'est pas attestee" >&2
  sed -n '1,5p' "$WORK/err" | sed 's/^/  stderr: /' >&2
  BROKEN=1
else
  SKILLS="$("$JQ_BIN" -r '.skills // [] | .[]' <<<"$INIT")"
  COMMANDS="$("$JQ_BIN" -r '(.skills // []) as $s | (.slash_commands // []) - $s | .[]' <<<"$INIT")"
  surface_drift "skills" "$SKILLS" "${EMBEDDED_SKILLS[@]}" || BROKEN=1
  surface_drift "commandes" "$COMMANDS" "${EMBEDDED_COMMANDS[@]}" || BROKEN=1
fi

if [[ $BROKEN -ne 0 ]]; then
  echo "claude_probe: revoir bin/claude_launch.sh, la liste des refus (Fleet.Spawner.Pod.Assets.refused_skills/0), puis les listes de cette sonde" >&2
  exit 1
fi

echo "claude_probe: contrat vendor OK — ${#REQUIRED[@]} drapeaux presents, ${#EMBEDDED_SKILLS[@]} skills et ${#EMBEDDED_COMMANDS[@]} commandes embarquees inchangees"
