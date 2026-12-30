#!/usr/bin/env bash
# The PreToolUse hook on Bash of a pod activated for output compression: it hands the harness's
# JSON to token_saver's lcars_hook.py, which may answer with the command rewritten through
# lcars_wrap.py. The pod's settings name it (Fleet.Spawner.Pod.OutputCompression); it ships beside
# the Claude launcher (etc/release.manifest), a directory the sandbox mounts read-only.
#
# Usage: token_saver_hook.sh <brick_dir> [<denied command prefix>...]
#   brick_dir  the token_saver tree (lcars_hook.py, adapter.py, src/, scripts/), mounted read-only
#   prefix     a Bash command the card denies (`git push --force`): a command that mentions one is
#              left as typed, for the vendor's tool gate to see
#
# FAIL-OPEN, ALWAYS EXIT 0, NOTHING ON STDOUT BUT THE ANSWER: no brick, no python3, unreadable
# stdin, an engine that fails or answers garbage — the command passes intact. Exit 2 would BLOCK
# the tool call; any other failure would show the agent an error for a compression that is only
# an economy. Nothing runs before the checks but bash builtins: a pod with no `cat` still works.
#
# `python3 -I -B`: neither PYTHONPATH, nor the user site, nor the script's or the current directory
# is searched, and no bytecode is written. The pod's repository can make no code load here (F4,
# runtime/vendor/token_saver/VENDOR.md); lcars_hook.py puts its own directory on sys.path itself.

brick="${1:-}"
shift 2>/dev/null || true

hook="$brick/lcars_hook.py"
[[ "$brick" == /* && -f "$hook" && -r "$hook" ]] || exit 0

py="$(command -v python3 2>/dev/null)" || exit 0
[[ -n "$py" ]] || exit 0

payload=""
IFS= read -r -d '' payload || true
[[ -n "$payload" ]] || exit 0

answer="$(printf '%s' "$payload" | "$py" -I -B "$hook" "$@" 2>/dev/null)" || exit 0
[[ "$answer" == "{"*"}" ]] || exit 0

printf '%s\n' "$answer"
exit 0
