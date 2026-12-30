#!/usr/bin/env bash
# wakes a long-lived pod THROUGH THE HARNESS: no Monitor to arm or re-arm.
#         Provisioned by Fleet.Spawner.Pod into the pod dir; wired into `.lcars/settings.json`
#         (Assets.pod_settings_json) on two Claude Code hooks:
#
#   SessionStart  `wake_hook.sh session-start <flag>` declares <flag> as a watched path (`watchPaths`).
#   CwdChanged    `wake_hook.sh cwd-changed <flag>` declares it again: a `cd` replaces the watch list.
#   FileChanged   `wake_hook.sh file-changed <flag>`, as `asyncRewake`: every fresh token the fleet
#                 writes wakes the agent (exit 2; stderr reaches it as a system reminder,
#                 "RÉVEIL LCARS (hh:mm:ss) : ton tour" or the informational message verbatim).
#                 Not in a session whose conversation was continued in another one (the event's
#                 transcript ends on a `continued-in` record): that one is parked, the live one wakes.
#
# The Monitor tool expires every 30 min with no permanent mode, and its re-arming was left to the
# agent: a forgotten re-arm fell back on send-keys, which cuts the human's input. A harness hook
# needs no agent discipline, keeps no process alive between wakes, and leaves typed input intact.
#
# Server contract (TurnFlag) is unchanged: "<flag>.seen" = the last DELIVERED token. It is written
# on delivery only, never when arming: once the agent has polled, a delivered token stops the
# send-keys fallback (Pod.kick_stop_reason); before the first poll it stops nothing, the `engage`
# still goes. Flag "<token>" -> "ton tour"; "<token> <message>" -> the message.
set -uo pipefail

mode="${1:-}"
flag="${2:?usage: wake_hook.sh session-start|cwd-changed|file-changed <flag>}"

# JSON string of a path: backslash and double quote escaped (a pod dir is ours, but never trusted raw)
json_str() { local v="${1//\\/\\\\}"; printf '"%s"' "${v//\"/\\\"}"; }

# json_field <json> <key>: the string value of <key>, unescaped (\\ \" \/); empty when absent. No jq:
# the probe agents have none. A \uXXXX stays raw: a path that names no file reads as "no transcript".
json_field() {
  local re='"'"$2"'"[[:space:]]*:[[:space:]]*"(([^"\]|\\.)*)"' v
  [[ "$1" =~ $re ]] || return 0
  v="${BASH_REMATCH[1]}"
  v="${v//\\\\/$'\001'}"; v="${v//\\\"/\"}"; v="${v//\\\//\/}"
  printf '%s' "${v//$'\001'/\\}"
}

# continued_elsewhere <transcript> <session id>: true when this session's conversation goes on in
# another session. Claude Code's own rule (what `/resume` reads to call a session superseded): the
# last `{"type":"continued-in","continuedInSessionId":<id>}` record of the transcript, naming another
# session whose transcript sits next to it, with no finished turn after it — a user prompt, or an
# assistant message with a stop_reason. A finished turn after it means the session was resumed since
# and lives again. No transcript (an empty event, session persistence off) -> false: one session,
# delivered as ever. A transcript path from claude.exe is a Windows one: cygpath turns it into Git
# Bash's form.
continued_elsewhere() {
  local tp="$1" self="$2" rec n next
  [[ -n "$tp" ]] || return 1
  if [[ "$tp" =~ ^[A-Za-z]: || "$tp" == *\\* ]] && command -v cygpath >/dev/null 2>&1; then
    tp="$(cygpath -u "$tp" 2>/dev/null)" || return 1
  fi
  [[ -f "$tp" ]] || return 1
  rec="$(grep -n '^{"type":"continued-in"' "$tp" 2>/dev/null | tail -n 1)"
  [[ -n "$rec" ]] || return 1
  n="${rec%%:*}"
  next="$(json_field "$rec" continuedInSessionId)"
  [[ "$next" =~ ^[A-Za-z0-9-]+$ && "$next" != "$self" && -s "${tp%/*}/$next.jsonl" ]] || return 1
  # awk reads the file itself: a pipe it leaves early would fail the pipeline (pipefail). Its exit:
  # 0 a finished turn after the record, 1 none, anything else a read error -> not continued.
  awk -v n="$n" '
    NR <= n { next }
    index($0, "\"type\":\"assistant\"") && index($0, "\"stop_reason\":\"") &&
      !index($0, "\"isApiErrorMessage\":true") { live = 1; exit }
    index($0, "\"type\":\"user\"") && !index($0, "\"isMeta\":true") &&
      !index($0, "\"isCompactSummary\":true") && !index($0, "\"type\":\"tool_result\"") { live = 1; exit }
    END { exit !live }' "$tp" 2>/dev/null
  [[ $? -eq 1 ]]
}

# pending: the flag holds a token not delivered yet (turn.flag != turn.flag.seen)
pending() {
  local cur last
  cur="$(cat "$flag" 2>/dev/null || true)"; cur="${cur%$'\n'}"
  last="$(cat "$flag.seen" 2>/dev/null || true)"; last="${last%$'\n'}"
  [[ -n "$cur" && "$cur" != "$last" ]]
}

# retouch_pending: once the watch the harness sets up from this answer is in place (~3 s), a token
# still pending is touched, so the FileChanged path delivers it like any other. Decided after the
# wait, not before: a token written while the hook runs is covered too, and one delivered meanwhile
# is left alone. Never rewritten (`touch -c` keeps the content, creates nothing): a fleet write may
# race. Detached, its output closed: the answer is not held back by it.
retouch_pending() {
  (sleep 3; pending && touch -c -- "$flag") </dev/null >/dev/null 2>&1 &
}

case "$mode" in
  session-start)
    cat >/dev/null || true
    # The watch starts with this answer and ignores what is already there: a token written during the
    # cold start would never be delivered.
    retouch_pending
    printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","watchPaths":[%s]}}\n' \
      "$(json_str "$flag")"
    ;;
  cwd-changed)
    # a `cd` by the agent REPLACES the watched paths with what CwdChanged returns: without this
    # answer the flag is no longer watched and every later wake is silent (bench, 2026-10-15).
    # The event of a token written during the command that did the `cd` is lost while the watch is
    # replaced, the watch itself is not (2026-12-08: a bare `touch -c` delivered each stuck token):
    # a token still pending once the new watch is up is touched, like at session start.
    cat >/dev/null || true
    retouch_pending
    printf '{"hookSpecificOutput":{"hookEventName":"CwdChanged","watchPaths":[%s]}}\n' \
      "$(json_str "$flag")"
    ;;
  file-changed)
    # The flag file is the source of the token, re-read below. The event only says WHICH session
    # this run belongs to: its transcript. A conversation continued in another session leaves its
    # first process alive, watching the same flag with the same hooks; it is parked, it will handle
    # nothing more. It must not take the token: the live session would never see it, and .seen
    # would say "delivered". So it stays silent, leaves .seen alone and the lock to the live one.
    evt="$(cat 2>/dev/null || true)"
    if continued_elsewhere "$(json_field "$evt" transcript_path)" "$(json_field "$evt" session_id)"; then
      exit 0
    fi
    # one delivery per token: the harness may run several of these at once on a burst of writes.
    # flock where it exists (Linux, every fleet pod; macOS from brew). Git Bash on Windows (a probe
    # agent) has none, and without the lock this hook would never deliver: a directory, created
    # atomically, holds the same lock there, removed on exit. Its holder killed while holding it
    # leaves it behind: older than 3 s, it is taken over (what it guards lasts milliseconds).
    if command -v flock >/dev/null 2>&1; then
      exec 9>>"$flag.lock" && flock -w 5 9 || exit 0
    else
      lock_dir="$flag.lock.d"
      tries=50
      until mkdir -- "$lock_dir" 2>/dev/null; do
        age=$(( $(date +%s) - $(stat -c %Y -- "$lock_dir" 2>/dev/null || date +%s) ))
        (( age >= 3 )) && rmdir -- "$lock_dir" 2>/dev/null && continue
        (( tries-- > 0 )) || exit 0
        sleep 0.1
      done
      trap 'rmdir -- "$lock_dir" 2>/dev/null' EXIT
    fi
    cur="$(cat "$flag" 2>/dev/null || true)"; cur="${cur%$'\n'}"
    last="$(cat "$flag.seen" 2>/dev/null || true)"; last="${last%$'\n'}"
    [[ -n "$cur" && "$cur" != "$last" ]] || exit 0
    # delivery trace first: the server stops its send-keys fallback as soon as it reads it
    printf '%s\n' "$cur" > "$flag.seen" 2>/dev/null || true
    msg="${cur#* }"
    [[ "$msg" == "$cur" ]] && msg="ton tour"
    # the time keeps two identical wakes apart: twice the same text reads as a loop to the agent
    printf 'RÉVEIL LCARS (%s) : %s\n' "$(date +%H:%M:%S)" "$msg" >&2
    exit 2
    ;;
  *)
    echo "wake_hook.sh: unknown mode '$mode' (session-start|cwd-changed|file-changed)" >&2
    exit 1
    ;;
esac
