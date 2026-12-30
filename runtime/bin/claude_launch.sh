#!/usr/bin/env bash
# PROD-V2 — INTERACTIVE claude vendor launcher, PTY-puppet (N1 vendor frontier, subscription)
# Identity env (supplied by the spawner; not subject to masking, so env is fine here, unlike the SP):
#   LCARS_POD_SESSION_ID          PRE-ALLOCATED session UUID (uuidgen, state.json at spawn) — required
#   LCARS_POD_RESUME              0 = first creation (--session-id); 1 = recovery (--resume)
#   LCARS_POD_SESSION_NAME_PREFIX Desktop-readable pod label (<project>#<ticket>_<role>, or
#                                 <project>_<role> when not ticket-bound) — required, verbatim
# Exit codes:
#   0   : success (propagated through exec)
#   1   : setup error (cap-profile/jq/claude binary missing, empty args/SP, missing session env)
#   *   : propagated claude crash

set -euo pipefail


# LCARS_CLAUDE_BIN is set by bwrap: the owning human's per-user claude, relocated into the pod. The
# PATH fallback resolves $POD_DIR/.local/bin first ⇒ NEVER the system apt build (stale, no auto-update).
CLAUDE_BIN="${LCARS_CLAUDE_BIN:-$(command -v claude 2>/dev/null || true)}"
: "${CLAUDE_BIN:?claude binary not found (LCARS_CLAUDE_BIN set by bwrap, or the per-user ~/.local PATH)}"
JQ_BIN="${LCARS_JQ_BIN:-/usr/bin/jq}"


if [[ $# -ne 3 ]]; then
  echo "ERR: usage: $0 <role> <pod_id> <pod_dir>" >&2
  exit 1
fi

ROLE="$1"
POD_ID="$2"
# #monde-propre Stage B: under bwrap the REAL pod_dir ($3) is relocated behind LCARS_POD_HOME
# (/home/.pod), and this script runs INSIDE the sandbox — its paths must point at the INTRA-POD home.
POD_DIR="${LCARS_POD_HOME:-$3}"
SP_FILE="$POD_DIR/.lcars/system-prompt.md"


SESSION_ID="${LCARS_POD_SESSION_ID:?session UUID required (pre-allocated by the spawner)}"
POD_RESUME="${LCARS_POD_RESUME:-0}"                          # 0 = first creation; 1 = recovery
SESSION_NAME_PREFIX="${LCARS_POD_SESSION_NAME_PREFIX:?pod label required (Fleet.Layout.pod_label)}"

# Derivation DEFERRED until CAP_PROFILE_JSON below: here we only read the host override.
PERM_ENV_OVERRIDE="${LCARS_PERMISSION_MODE:-}"
# `--settings` is ADDITIVE ⇒ `--setting-sources` must exclude 'user', or the human's settings bleed in.
SETTING_SOURCES="${LCARS_SETTING_SOURCES:-project,local}"
SETTING_SOURCES="${SETTING_SOURCES// /}"
case ",${SETTING_SOURCES}," in
  *,user,*)
    echo "claude_launch: REFUSED — LCARS_SETTING_SOURCES contains 'user' (${SETTING_SOURCES})." >&2
    echo "claude_launch: 'user' would bleed the human's settings into the pod (forbidden: the pod loads no human tier)." >&2
    exit 1
    ;;
esac

if [[ -z "$ROLE" || -z "$POD_ID" || -z "$POD_DIR" ]]; then
  echo "ERR: role, pod_id and pod_dir must be non-empty" >&2
  exit 1
fi
if [[ ! -s "$SP_FILE" ]]; then
  echo "ERR: SP file $SP_FILE missing or empty (written by Fleet.Spawner.Pod in :projecting)" >&2
  exit 1
fi


if [[ ! -x "$CLAUDE_BIN" ]]; then
  echo "ERR: claude binary missing or not executable: $CLAUDE_BIN" >&2
  exit 1
fi

if [[ ! -x "$JQ_BIN" ]]; then
  echo "ERR: jq binary missing or not executable: $JQ_BIN (parsing cap-profile JSON)" >&2
  exit 1
fi

CAP_PROFILE_JSON="$POD_DIR/.cap-profile.json"
if [[ ! -f "$CAP_PROFILE_JSON" ]]; then
  echo "ERR: cap-profile $CAP_PROFILE_JSON missing (written by Fleet.Spawner.Pod in :allocating)" >&2
  exit 1
fi

VER="$("$CLAUDE_BIN" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
if [[ -z "$VER" ]]; then
  echo "WARN: claude --version in an unexpected format — falling back to lastOnboardingVersion 2.1.150" >&2
fi
POD_CWD="${LCARS_POD_CWD:-$POD_DIR}"

# THE CATALOGUE'S SKILLS — one plugin directory, composed and mounted read-only by the sandbox
# launcher (bwrap_launch.sh: outside the pod's home and repository; host_launch.sh: under the pod
# dir), named here by LCARS_SKILLS_PLUGIN_DIR. `--plugin-dir` is the vehicle because it loads under
# any `--setting-sources`: the `~/.claude/skills` the skills were bound to before is the `user` tier,
# which this launcher excludes on purpose, and no catalogue skill had ever reached a pod (measured
# 2026-11-12, Claude Code 2.1.321). Named but absent is a projection/launch skew: refused, loud.
# The embedded skills that write the harness's settings or start work outside the fleet (`/init`
# first) are refused to the model by `permissions.deny` in the pod's settings
# (Fleet.Spawner.Pod.Assets.pod_settings_json/4), not cut wholesale by a flag any more.
SKILL_FLAGS=()
if [[ -n "${LCARS_SKILLS_PLUGIN_DIR:-}" ]]; then
  if [[ ! -d "$LCARS_SKILLS_PLUGIN_DIR/skills" ]]; then
    echo "ERR: LCARS_SKILLS_PLUGIN_DIR=$LCARS_SKILLS_PLUGIN_DIR has no skills/ (composed by the sandbox launcher — projection/launch skew)" >&2
    exit 1
  fi
  SKILL_FLAGS=(--plugin-dir "$LCARS_SKILLS_PLUGIN_DIR")
fi
# Read HERE because it GATES remoteControlAtStartup in the .claude.json below.
# The RUNTIME decides (`LaunchSpec.remote_control?/1`: the profile, its slot scope, the fleet's debug
# switch) and the sandbox launcher forwards it. ⚠ It was NOT forwarded until 2026-10-11, and this
# fallback defaulted an undeclared profile to `true`: every engineer and scribe joined the human's
# Desktop list, thousands of entries. Absent, a pod is INVISIBLE — the direction that costs nothing.
# jq TRAP: `.x // false` treats `false` AND null as "empty"; defaulting on null ONLY preserves both.
if [[ -n "${LCARS_POD_REMOTE_CONTROL:-}" ]]; then
  REMOTE_CONTROL="$LCARS_POD_REMOTE_CONTROL"
else
  REMOTE_CONTROL=$("$JQ_BIN" -r '.spec.invocation.remote_control | if . == null then false else . end' "$CAP_PROFILE_JSON" 2>/dev/null)
fi
RC_STARTUP=$([[ "$REMOTE_CONTROL" != "false" ]] && echo true || echo false)

# `projects` is the agent's REAL cwd ($POD_CWD), not $POD_DIR — otherwise /init runs in a
# non-onboarded dir. The two officialMarketplace* keys are vendor-INTERNAL: they are an anchor to
# re-measure, not a contract — the day the CLI stops reading them the plugins come back in silence.
cat > "$POD_DIR/.claude.json" <<JSONEOF
{ "hasCompletedOnboarding": true, "lastOnboardingVersion": "${VER:-2.1.150}", "migrationVersion": 13,
  "officialMarketplaceAutoInstalled": true, "officialMarketplaceAutoInstallAttempted": true,
  "remoteControlAtStartup": $RC_STARTUP, "hasUsedRemoteControl": true, "remoteDialogSeen": true,
  "projects": { "$POD_CWD": { "allowedTools": [], "hasTrustDialogAccepted": true, "projectOnboardingSeenCount": 10 } } }
JSONEOF


ALLOWED_TOOLS=$("$JQ_BIN" -r '.spec.scope.allowedTools | join(",")' "$CAP_PROFILE_JSON" 2>&1) || { echo "ERR: jq allowedTools failed on $CAP_PROFILE_JSON: $ALLOWED_TOOLS" >&2; exit 1; }
DISALLOWED_TOOLS=$("$JQ_BIN" -r '.spec.scope.disallowedTools | join(",")' "$CAP_PROFILE_JSON" 2>&1) || { echo "ERR: jq disallowedTools failed on $CAP_PROFILE_JSON: $DISALLOWED_TOOLS" >&2; exit 1; }
# THE FLEET'S PAIR (get_work_item, submit_result) is pre-approved for every pod whose profile does not
# say otherwise: `spec.scope.fleet_tools`, ABSENT = true, and the argv of every fleet pod is the one
# it always had. Only `false` drops the pair, and only a profile posted WITHOUT the fleet's runtime
# can say it: the catalogue schema (`scope`, additionalProperties: false) refuses the key at load, so
# no card — the fleet's or an operator's — yields a pod that cannot answer. The probe's profile says
# `false`: it has no fleet MCP, and the pair named tools it could never reach (measured on two
# machines, 2026-11-22). A value other than a boolean is REFUSED, not read as either: a typo must not
# decide whether a pod can answer. With the pair dropped and an empty list, `--allowedTools` is not
# passed at all — an empty pre-approval says nothing.
FLEET_TOOLS=$("$JQ_BIN" -r '.spec.scope.fleet_tools
    | if . == null then "true" elif type == "boolean" then tostring else "invalid " + tojson end' \
  "$CAP_PROFILE_JSON" 2>&1) ||
  { echo "ERR: jq fleet_tools failed on $CAP_PROFILE_JSON: $FLEET_TOOLS" >&2; exit 1; }
case "$FLEET_TOOLS" in
  true) ALLOWED_TOOLS="${ALLOWED_TOOLS:+$ALLOWED_TOOLS,}mcp__fleet__get_work_item,mcp__fleet__submit_result" ;;
  false) ;;
  *)
    echo "ERR: spec.scope.fleet_tools in $CAP_PROFILE_JSON is ${FLEET_TOOLS#invalid } — expected true or false" >&2
    exit 1
    ;;
esac
ALLOWED_FLAGS=()
[[ -n "$ALLOWED_TOOLS" ]] && ALLOWED_FLAGS=(--allowedTools "$ALLOWED_TOOLS")

# A POD WITH NO HUMAN GETS ITS PROFILE'S TOOLS, AND NO OTHER. `--allowedTools` PRE-APPROVES, it does
# not restrict: until 2026-11-15 a fleet pod was offered every built-in tool of the CLI on top of its
# profile — AskUserQuestion (a dialog nobody reads), Agent/Workflow (sub-agents outside the profile),
# and, deferred behind ToolSearch, exit channels around `submit_result` (SendMessage, SendToProject,
# RemoteTrigger, CronCreate, PushNotification…). `--tools` is the vendor's list of the AVAILABLE
# built-in tools, loaded and deferred alike: it takes the profile's native names — `mcp__*` dropped
# (MCP tools are not built-ins, `--strict-mcp-config` bounds those), a `Tool(pattern)` cut to `Tool`.
# Only `interlocutor: fleet`: a role that talks to a human keeps the interactive tools its profile
# does not list (the architect asks with AskUserQuestion, delegates with Agent), and its argv is
# untouched. `--disallowedTools` below still applies on top, unchanged.
INTERLOCUTOR=$("$JQ_BIN" -r '.spec.interlocutor // empty' "$CAP_PROFILE_JSON" 2>/dev/null || true)
TOOLS_FLAGS=()
if [[ "$INTERLOCUTOR" == "fleet" ]]; then
  NATIVE_TOOLS=$("$JQ_BIN" -r '[.spec.scope.allowedTools[] | select(startswith("mcp__") | not) | sub("\\(.*$"; "")]
    | reduce .[] as $t ([]; if index([$t]) then . else . + [$t] end) | join(",")' "$CAP_PROFILE_JSON" 2>&1) ||
    { echo "ERR: jq native tools failed on $CAP_PROFILE_JSON: $NATIVE_TOOLS" >&2; exit 1; }
  TOOLS_FLAGS=(--tools "$NATIVE_TOOLS")
fi

# No validation here: N0 (LaunchSpec.permission_mode) BOUNDS the mode to the CLI enum and REFUSES a
# present-but-out-of-enum value before any launch (DR-021). The `// "default"` covers ABSENCE only.
PERM_MODE="${PERM_ENV_OVERRIDE:-$("$JQ_BIN" -r '.spec.invocation.permission_mode // "default"' "$CAP_PROFILE_JSON" 2>/dev/null)}"
[[ -z "$PERM_MODE" ]] && PERM_MODE="default"
PERM_FLAGS=(--permission-mode "$PERM_MODE")

# `--effort` enum {low,medium,high,xhigh,max}; `--model` takes an alias ('opus'/'sonnet') or a full name.
MODEL=$("$JQ_BIN" -r '.spec.invocation.model // empty' "$CAP_PROFILE_JSON" 2>/dev/null)
EFFORT=$("$JQ_BIN" -r '.spec.invocation.effort // empty' "$CAP_PROFILE_JSON" 2>/dev/null)
MODEL_FLAGS=();  [[ -n "$MODEL"  ]] && MODEL_FLAGS=(--model "$MODEL")
EFFORT_FLAGS=(); [[ -n "$EFFORT" ]] && EFFORT_FLAGS=(--effort "$EFFORT")

RC_FLAGS=()
[[ "$REMOTE_CONTROL" != "false" ]] &&
  RC_FLAGS=(--remote-control "$SESSION_NAME_PREFIX")

POD_SETTINGS_FILE="$POD_DIR/.lcars/settings.json"

# P1/C9: this flag is NOT enough to close the hook leak — that one came through the `project`/`local`
# tiers, which it ALLOWS. The leak is closed at the BIND (.claude pod-owned), not by this flag.
SETTINGS_FLAGS=(--setting-sources "$SETTING_SOURCES")
if [[ -f "$POD_SETTINGS_FILE" ]]; then
  SETTINGS_FLAGS+=(--settings "$POD_SETTINGS_FILE")
fi

# NAMED `.mcp-fleet.json`, NOT `.mcp.json`, to avoid auto-discovery and its trust dialog. The
# `alwaysLoad:true` the emitter carries is what keeps the MCP tools out of ToolSearch at turn 1.
MCP_CONFIG="$POD_DIR/.mcp-fleet.json"
MCP_FLAGS=()
if [[ -f "$MCP_CONFIG" ]]; then
  MCP_FLAGS=(--mcp-config "$MCP_CONFIG" --strict-mcp-config)
else
  echo "WARN: no MCP config ($MCP_CONFIG absent) — ABNORMAL for a real pod (upstream provisioning missing)" >&2
fi

# --session-id requires a UUID — the binary checks it, never a readable name.
# The predicate is POSITIVE (at least one `user` or `assistant` record) on purpose: enumerating the
# preamble types instead would re-open the trap the day the vendor adds one.
resumable_session() {
  local id=$1 f
  f=$(find "$POD_DIR/.claude/projects" -maxdepth 2 -name "$id.jsonl" -print -quit 2>/dev/null)
  [[ -n "$f" ]] || return 1
  if grep -qE '"type":"(user|assistant)"' "$f"; then
    return 0
  fi
  rm -f "$f"
  return 1
}

if [[ "$POD_RESUME" == "1" ]] && resumable_session "$SESSION_ID"; then
  SESSION_FLAGS=(--resume "$SESSION_ID")
else
  SESSION_FLAGS=(--session-id "$SESSION_ID")
fi

# `--remote-control` is accepted silently though ABSENT from --help, and with no TTY the binary falls
# back to --print-like: the tmux PTY (bwrap_launch, N0) is what guarantees interactive RC mode.

# THE PROFILE SAYS WHETHER OUR SP REPLACES THE VENDOR'S OR IS ADDED TO IT — `spec.invocation.
# system_prompt_mode`, `replace` or `append`, never the profile's name. Under `--system-prompt-file`
# our SP REPLACES the vendor's, so whatever discipline the vendor carries goes with it; under
# `--append-system-prompt-file` the vendor's stays upstream and ours is added. ABSENT = `replace`,
# the mode of every role that does not ask. The two flags are EXCLUSIVE: passing both would let the
# vendor arbitrate an order nobody chose. A present value outside the enum is REFUSED here and not
# read as either mode: the schema refuses it at load for a fleet pod, but a profile posted without
# the fleet's runtime (the probe's) reaches this line unvalidated, and a typo must not pick a mode.
# Only ABSENCE (or null) means replace: `// "replace"` would also swallow `false`, and an empty
# string must be refused like any other typo, not defaulted.
SP_MODE=$("$JQ_BIN" -r '.spec.invocation.system_prompt_mode | if . == null then "replace" else tostring end' \
  "$CAP_PROFILE_JSON" 2>&1) ||
  { echo "ERR: jq system_prompt_mode failed on $CAP_PROFILE_JSON: $SP_MODE" >&2; exit 1; }
case "$SP_MODE" in
  replace) SP_FLAGS=(--system-prompt-file "$SP_FILE") ;;
  append)
    SP_FLAGS=(--append-system-prompt-file "$SP_FILE")
    echo "claude_launch: system_prompt_mode=append (read from the profile) — the vendor SP stays upstream" >&2
    ;;
  *)
    echo "ERR: spec.invocation.system_prompt_mode='$SP_MODE' in $CAP_PROFILE_JSON — expected replace or append" >&2
    exit 1
    ;;
esac

# LA BARRE DU POD, AU THEME DU DECK. Ce script est l'etage que les deux lanceurs partagent
# (bwrap_launch.sh, host_launch.sh) : il tourne DANS le pane de la session tmux, juste avant l'exec,
# et c'est donc ici que la barre se pose, une fois pour tous les pods. Sans elle, tmux pose sa barre
# verte par defaut : `[lcars-pod0:claude*]`, la date, le titre du pane — du bruit en vert vif sous un
# terminal ambre. Palette de console.tmux.conf. Plus de liste de fenetres (le pod n'en a qu'une),
# plus de date ; a droite l'activite que Claude Code pose en titre, bornee. La GAUCHE est vide et
# reservee : la jauge de contexte y est posee par la statusLine (pod_statusline.sh), sur 48 colonnes.
# La statusLine reecrit aussi la DROITE des qu'elle connait le modele : le modele (24 caracteres au
# plus), son niveau d'effort s'il en a un (8 lettres au plus), puis ce meme titre, sous la meme
# forme — d'ou une droite de 100 colonnes et non 72.
# Une option refusee (tmux trop ancien) laisse la barre par defaut — jamais un pod qui ne demarre pas.
if [[ -n "${TMUX:-}" ]]; then
  BAR_TARGET=()
  [[ -n "${TMUX_PANE:-}" ]] && BAR_TARGET=(-t "$TMUX_PANE")
  tmux \
    set-option ${BAR_TARGET[@]+"${BAR_TARGET[@]}"} status-style "bg=colour234,fg=colour223" \; \
    set-option ${BAR_TARGET[@]+"${BAR_TARGET[@]}"} status-left "" \; \
    set-option ${BAR_TARGET[@]+"${BAR_TARGET[@]}"} status-left-length 48 \; \
    set-option ${BAR_TARGET[@]+"${BAR_TARGET[@]}"} status-right " #[fg=colour214]#{=/64/…:pane_title}#[default] " \; \
    set-option ${BAR_TARGET[@]+"${BAR_TARGET[@]}"} status-right-length 100 \; \
    set-option -w ${BAR_TARGET[@]+"${BAR_TARGET[@]}"} window-status-format "" \; \
    set-option -w ${BAR_TARGET[@]+"${BAR_TARGET[@]}"} window-status-current-format "" \
    >/dev/null 2>&1 || :
fi


exec "$CLAUDE_BIN" \
    "${RC_FLAGS[@]}" \
    "${SESSION_FLAGS[@]}" \
    "${SP_FLAGS[@]}" \
    "${PERM_FLAGS[@]}" \
    ${TOOLS_FLAGS[@]+"${TOOLS_FLAGS[@]}"} \
    ${ALLOWED_FLAGS[@]+"${ALLOWED_FLAGS[@]}"} \
    --disallowedTools "$DISALLOWED_TOOLS" \
    ${SKILL_FLAGS[@]+"${SKILL_FLAGS[@]}"} \
    "${MODEL_FLAGS[@]+"${MODEL_FLAGS[@]}"}" \
    "${EFFORT_FLAGS[@]+"${EFFORT_FLAGS[@]}"}" \
    ${SETTINGS_FLAGS[@]+"${SETTINGS_FLAGS[@]}"} \
    ${MCP_FLAGS[@]+"${MCP_FLAGS[@]}"}
