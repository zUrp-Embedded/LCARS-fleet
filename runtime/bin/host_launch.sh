#!/usr/bin/env bash
# PROTO-V2 — N0 host launcher (containment: none): persistent tmux PTY + per-pod socket-dir + holder, NO bwrap
#
# REPLIQUE le mecanisme de bwrap_launch — `tmux new-session -d` sur un socket-DIR par-pod, plus un
# HOLDER qui tient ce process en vie (le handle de vie EST le Port du spawner) — MINUS la sandbox.
#
# Identity/session env (set by the spawner, INHERITED through the Port — no --setenv, no namespace to
# repopulate; the pod runs in the daemon's real env, and the daemon runs as `User=<human>`):
#   LCARS_POD_SESSION_ID          pre-allocated UUID — required (:? strict, consumed by claude_launch)
#   LCARS_POD_SESSION_NAME_PREFIX required readable pod label, passed through verbatim
#   HOME                          the human's REAL home (set by pod.ex for containment:none) → claude reads
#                                 the native ~/.claude (auth :bind happens natively, OAuth refresh, no 8h
#                                 cliff — the arch is a forever pod).
#   LCARS_VENDOR_BIN              per-user claude binary resolved by the spawner (the authority, not `command -v`).
#
# Usage : host_launch.sh <role> <pod_id> <pod_dir> <command...>
#   <command...> = `claude_launch.sh <role> <pod_id> <pod_dir>` (opaque, argv preserved). The SP is read
#   from $POD_DIR/.lcars/system-prompt.md — it is NOT in the argv.
#
# Teardown (the KEY difference vs bwrap): no namespace, so killing the holder does NOT CASCADE onto the
# tmux server — claude would be orphaned. The holder therefore TRAPS SIGTERM/EXIT and runs `tmux
# kill-server` on the per-pod socket (self-contained teardown; `Pod.Backend.terminate_pod_port/1` stays a
# generic SIGTERM). Safety net: `reap_orphan_pod` (pkill -f pod_id + kill-server) catches it on the next relaunch
# if the trap is missed (hard BEAM crash).
#
# Exit codes:
#   0   : holder exited cleanly (SIGTERM teardown)
#   1   : setup error (empty args/env, unreachable cwd, missing sock parent, missing pod_dir)
#   2   : tmux missing/not-x

set -euo pipefail

TMUX_BIN="${LCARS_TMUX_BIN:-/usr/bin/tmux}"

# MEME chemin que du cote Elixir (`PodTmux.sock_path`) — les deux doivent s'accorder. Aucun défaut ici :
# le spawner exporte la racine à chaque lancement, et un défaut recopié divergerait de la sienne.
SOCK_PARENT="${LCARS_TMUX_SOCK_BASE:?non posé — la racine des sockets tmux vient du spawner (Fleet.Spawner.PodTmux), qui la pose à chaque lancement ; à la main, « source ~/.lcars/run/fleet.runtime.env » la reprend de la fleet qui tourne}"

if [[ $# -lt 4 ]]; then
  echo "ERR: usage: $0 <role> <pod_id> <pod_dir> <command...>" >&2
  exit 1
fi
ROLE="$1"; POD_ID="$2"; POD_DIR="$3"; shift 3
COMMAND=("$@")
[[ -z "$ROLE" || -z "$POD_ID" || -z "$POD_DIR" ]] && { echo "ERR: role, pod_id, pod_dir must be non-empty" >&2; exit 1; }

# Identity/session (read from the env, set by the spawner; :? strict — claude_launch requires them too).
: "${LCARS_POD_SESSION_ID:?session UUID required (pre-allocated by the spawner)}"
: "${LCARS_POD_SESSION_NAME_PREFIX:?pod label required (Fleet.Layout.pod_label)}"

WORKDIR="${LCARS_POD_CWD:-$POD_DIR}"

# tmux session (an INTERNAL name, distinct from claude's RC name prefix) — SAME conventions as bwrap_launch.
POD_SOCK_DIR="$SOCK_PARENT/$POD_ID"
TMUX_SESSION_NAME="lcars-pod-$POD_ID"
# CONSTANT filename (not ${TMUX_SESSION_NAME}.sock): the $POD_ID/ dir already carries the uniqueness, and
# doubling the pod_id overflowed sun_path's 108 bytes for a UUID pod_id. (= Fleet.Spawner.PodTmux.sock_path.)
TMUX_SOCK="$POD_SOCK_DIR/pod.sock"

# Vendor binary: N0 pass-through of the spawner's authority (LCARS_VENDOR_BIN), exposed under the name the
# vendor launcher expects — the SAME relay as bwrap_launch.sh (--setenv LCARS_CLAUDE_BIN). Without it
# claude_launch falls back to `command -v claude`: a stale system binary without the hooks the wake relies on (trap #4).
if [[ -n "${LCARS_VENDOR_BIN:-}" ]]; then
  export LCARS_CLAUDE_BIN="${LCARS_CLAUDE_BIN:-$LCARS_VENDOR_BIN}"
fi

[[ -x "$TMUX_BIN" ]] || { echo "ERR: tmux missing/not-x: $TMUX_BIN (N0 PTY host)" >&2; exit 2; }
[[ -d "$POD_DIR"  ]] || { echo "ERR: pod_dir $POD_DIR missing (caller responsibility)" >&2; exit 1; }
[[ -d "$WORKDIR"  ]] || { echo "ERR: workdir $WORKDIR inaccessible" >&2; exit 1; }
[[ -d "$SOCK_PARENT" ]] || { echo "ERR: sock parent $SOCK_PARENT missing (fleet started via fleet? LCARS_TMUX_SOCK_BASE correct?)" >&2; exit 1; }
install -d -m 0700 "$POD_SOCK_DIR"

# THE FLEET'S FEED, for any host pod: `Fleet.Pilot.PodFeed.append/2` writes in place into a regular
# file that already exists, and never creates it — the launcher makes it, the same gesture as
# bwrap_launch.sh. A link a previous run left as fleet.feed is removed, never followed; a feed
# already written is kept as it is (same inode, not emptied). There is no read-only mount on the
# host: the pod (the fleet's seat, an administrator) can write its own feed, and that is accepted.
[[ -L "$POD_DIR/fleet.feed" ]] && rm -f -- "$POD_DIR/fleet.feed"
[[ -e "$POD_DIR/fleet.feed" ]] || : > "$POD_DIR/fleet.feed" 2>/dev/null || true

# A host pod with a home of its own (LCARS_POD_OWN_HOME=1, the fleet's own seat): HOME is its pod
# dir, and what bwrap binds into the sandbox's `.claude` is linked here instead — the plugins (same
# name checks as bwrap_launch.sh) — and the pod's `.claude` stays its own. The links an earlier
# launcher left in `.claude/skills` are removed: skills reach a pod through `--plugin-dir` now
# (below), and that directory is the `user` tier the vendor launcher never loads.
#
# The seat's login is the NEWER of two files, compared by modification time: the human's
# `$CLAUDE_DIR/.credentials.json` (they set it, `claude` then `/login`; this launcher never writes
# it) and the seat's `$POD_DIR/.claude/.credentials.json`. A link is not a bind: the vendor writes
# its refreshed tokens to a temporary file renamed over the link, so after its first refresh the
# seat holds a regular file of its own, and the human's file is left with the tokens that refresh
# retired. That regular file is the seat's live login and is kept while it is not older than the
# human's; a human file that is newer (a fresh `/login` in ~/.claude) is linked in its place, and
# so is the human's file when the seat has no file, or only a link. Paths are logged, never content.
if [[ "${LCARS_POD_OWN_HOME:-0}" == "1" ]]; then
  [[ "${HOME:-}" == "$POD_DIR" ]] || { echo "ERR: LCARS_POD_OWN_HOME=1 but HOME=${HOME:-} is not the pod dir $POD_DIR" >&2; exit 1; }
  : "${CLAUDE_DIR:?CLAUDE_DIR required, the ~/.claude of the human}"
  HUMAN_CREDS="$CLAUDE_DIR/.credentials.json"
  SEAT_CREDS="$POD_DIR/.claude/.credentials.json"
  [[ -f "$HUMAN_CREDS" ]] || { echo "ERR: creds $HUMAN_CREDS missing (human registration — adr-f)" >&2; exit 1; }
  mkdir -p "$POD_DIR/.claude/plugins"
  if [[ -f "$SEAT_CREDS" && ! -L "$SEAT_CREDS" && ! "$HUMAN_CREDS" -nt "$SEAT_CREDS" ]]; then
    echo "creds: the seat keeps its own login $SEAT_CREDS (not older than $HUMAN_CREDS)" >&2
  else
    ln -sfn "$HUMAN_CREDS" "$SEAT_CREDS"
    echo "creds: the seat reads the human's login $HUMAN_CREDS" >&2
  fi
  find "$POD_DIR/.claude/plugins" -mindepth 1 -maxdepth 1 -type l -delete
  [[ -d "$POD_DIR/.claude/skills" && ! -L "$POD_DIR/.claude/skills" ]] &&
    find "$POD_DIR/.claude/skills" -mindepth 1 -maxdepth 1 -type l -delete
  set -f
  for plugin in ${LCARS_SKILLS_PLUGINS:-}; do
    case "$plugin" in
      *..* | */* | .*) echo "ERR: invalid plugin name '$plugin' (path-traversal)" >&2; exit 1 ;;
    esac
    [[ "$plugin" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "ERR: invalid plugin name '$plugin' (allowlist [A-Za-z0-9._-])" >&2; exit 1; }
    [[ -d "$CLAUDE_DIR/plugins/$plugin" ]] || { echo "ERR: plugin '$plugin' not installed host-side at $CLAUDE_DIR/plugins/$plugin" >&2; exit 1; }
    ln -sfn "$CLAUDE_DIR/plugins/$plugin" "$POD_DIR/.claude/plugins/$plugin"
  done
  set +f
fi

# THE CATALOGUE'S SKILLS, for any host pod: the same plugin directory bwrap_launch.sh composes, here
# under the pod dir, rebuilt at every launch so a skill withdrawn from the role does not outlive it
# — one link per skill at `skills/<name>`, no manifest (the vendor names the plugin after its
# directory: `lcars-catalogue:<name>`). claude_launch.sh hands it to `--plugin-dir`. There is no
# read-only bind without a sandbox: the links point at the catalogue's own directories.
SKILLS_PLUGIN_DIR="$POD_DIR/.lcars/plugins/lcars-catalogue"
rm -rf -- "$SKILLS_PLUGIN_DIR"
while IFS= read -r skill_line; do
  [[ -z "$skill_line" ]] && continue
  skill_name="${skill_line%%:*}"
  skill_path="${skill_line#*:}"
  case "$skill_name" in
    *..* | */* | .* | "") echo "ERR: invalid skill name '$skill_name' (path-traversal)" >&2; exit 1 ;;
  esac
  [[ -d "$skill_path" ]] || { echo "ERR: skill '$skill_name' has no dir at '$skill_path'" >&2; exit 1; }
  mkdir -p "$SKILLS_PLUGIN_DIR/skills"
  ln -sfn "$skill_path" "$SKILLS_PLUGIN_DIR/skills/$skill_name"
done <<< "${LCARS_SKILLS_PATHS:-}"
if [[ -d "$SKILLS_PLUGIN_DIR/skills" ]]; then
  export LCARS_SKILLS_PLUGIN_DIR="$SKILLS_PLUGIN_DIR"
else
  unset LCARS_SKILLS_PLUGIN_DIR
fi

cleanup() {
  "$TMUX_BIN" -S "$TMUX_SOCK" kill-server 2>/dev/null || true
  rm -rf "$POD_SOCK_DIR" 2>/dev/null || true
}
# SIGTERM (spawner-side Port close) / SIGINT → exit → the EXIT trap runs the cleanup (exactly once).
trap 'exit 143' TERM
trap 'exit 130' INT
trap cleanup EXIT

#   `cd $WORKDIR` BEFORE new-session ⇒ the session starts in the code branch (bwrap's `--chdir`).
#   A FRESH per-pod tmux server (per-pod socket) ⇒ it captures the env inherited from the Port, so COMMAND
#   sees HOME/CLAUDE_DIR/GIT_*/LCARS_* as the spawner set them (no --setenv: there is no namespace).
#   NO `exec`: the shell stays alive as the HOLDER (Port handle) AND trappable — otherwise kill-server is missed.
cd "$WORKDIR"
export LCARS_POD_CWD="$WORKDIR"
# F-E1 — the pod's ROOT (where wake_hook.sh/turn.flag of the flag-wake live), distinct from the CODE workspace
# (LCARS_POD_CWD = the branch when a repo is cloned). Under bwrap, $HOME = $POD_DIR gives it; on the host
# (HOME = the real home ≠ pod_dir) the pod has no other door, so we EXPOSE LCARS_POD_DIR.
export LCARS_POD_DIR="$POD_DIR"
# The two vendor behaviours cut for every session LCARS launches, fixed — the same pair as
# bwrap_launch.sh, which says why: no "Bash first" instruction, no background session (one claude
# process per pod). Exported here, before the fresh tmux server captures the env.
export CLAUDE_CODE_THRIFTY_SONIC=0
export CLAUDE_CODE_DISABLE_AGENT_VIEW=1
"$TMUX_BIN" -S "$TMUX_SOCK" new-session -d -s "$TMUX_SESSION_NAME" "${COMMAND[@]}"

# Identifiable argv0 `lcars-hold:<role>:<pod_id>` (resource hygiene): host_launch has NEITHER a namespace
# NOR `--die-with-parent` (unlike bwrap), so on a hard BEAM crash the trap is bypassed, the holder dies and
# the sleep is ORPHANED. Without the pod_id in the argv, the `pkill -f <pod_id>` net does not match it and
# orphans pile up invisibly. With the pod_id carried in argv0 an orphan is VISIBLE
# (`ps | grep lcars-hold:`) and REAPABLE. A subshell `( exec -a … )` rather than a direct `exec`: the
# holder shell stays alive AND trappable — otherwise the trap's `kill-server` teardown would be missed.
( exec -a "lcars-hold:${ROLE}:${POD_ID}" sleep infinity ) &
wait $!
