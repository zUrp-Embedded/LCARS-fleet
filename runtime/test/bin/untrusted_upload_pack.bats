#!/usr/bin/env bats
# bats tests for bin/untrusted_upload_pack.sh, against a real bwrap
#
# The script is the upload-pack the engine hands to `git fetch` for a repository a pod can write.
# Its refusals come before bwrap; serving a repository goes through the real sandbox (skipped when
# bwrap is absent). The engine side, and what a hostile repository cannot hand over, are the
# ExUnit witnesses of Fleet.PodRepo.Fetch.

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../../bin/untrusted_upload_pack.sh"
  TMP_BASE="$(cd "$(mktemp -d)" && pwd -P)"
  export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
  REPO="$TMP_BASE/repo"
  git init -q -b main "$REPO"
  echo a > "$REPO/a.txt"
  git -C "$REPO" add .
  git -C "$REPO" -c user.email=a@b -c user.name=a commit -q -m a
}

teardown() {
  rm -rf "$TMP_BASE"
}

@test "no repository argument: the engine's fault, unavailable, exit 69" {
  run "$SCRIPT"
  [ "$status" -eq 69 ]
  [[ "$output" == "untrusted_upload_pack.sh: unavailable: repository path required"* ]]
}

@test "a relative repository path: the engine's fault, unavailable, exit 69" {
  run "$SCRIPT" repo
  [ "$status" -eq 69 ]
  [[ "$output" == *"unavailable: repository path must be absolute"* ]]
}

@test "a missing repository: refused, exit 64" {
  run "$SCRIPT" "$TMP_BASE/absent"
  [ "$status" -eq 64 ]
  [[ "$output" == *"cannot enter"* ]]
}

@test "a file instead of a directory: refused, exit 64" {
  run "$SCRIPT" "$REPO/a.txt"
  [ "$status" -eq 64 ]
  [[ "$output" == *"cannot enter"* ]]
}

@test "a symlink as the repository: refused, exit 64" {
  ln -s "$REPO" "$TMP_BASE/link"
  run "$SCRIPT" "$TMP_BASE/link"
  [ "$status" -eq 64 ]
  [[ "$output" == *"does not resolve to itself"* ]]
}

@test "a symlinked directory on the way: refused, exit 64" {
  ln -s "$TMP_BASE" "$TMP_BASE/dir-link"
  run "$SCRIPT" "$TMP_BASE/dir-link/repo"
  [ "$status" -eq 64 ]
  [[ "$output" == *"does not resolve to itself"* ]]
}

@test "a non-canonical path: refused, exit 64" {
  run "$SCRIPT" "$REPO/../repo"
  [ "$status" -eq 64 ]
  [[ "$output" == *"does not resolve to itself"* ]]
}

@test "a FIFO in place of the repository: refused at once, exit 64" {
  mkfifo "$TMP_BASE/fifo"
  run timeout 5 "$SCRIPT" "$TMP_BASE/fifo"
  [ "$status" -eq 64 ]
  [[ "$output" == *"cannot enter"* ]]
}

@test "a bubblewrap older than 0.8 (no --ro-bind-fd): the engine's fault, unavailable, exit 69" {
  mkdir -p "$TMP_BASE/oldbin"
  printf '#!/bin/sh\necho "bubblewrap 0.6.1"\n' > "$TMP_BASE/oldbin/bwrap"
  chmod +x "$TMP_BASE/oldbin/bwrap"
  PATH="$TMP_BASE/oldbin:$PATH" run "$SCRIPT" "$REPO"
  [ "$status" -eq 69 ]
  [[ "$output" == *"unavailable: bubblewrap 0.8 or later"* ]]
}

@test "the repository is served through the sandbox, whatever path git appends" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  run git ls-remote --upload-pack="'$SCRIPT' '$REPO'" "file://$TMP_BASE/nonexistent" refs/heads/main
  [ "$status" -eq 0 ]
  [[ "$output" == *"refs/heads/main"* ]]
}

# The probes below run a copy of the script whose final command is replaced by a probe: what the
# sandbox around it sees is what upload-pack would see. Each asserts the replacement took place.
probe_copy() {
  local command="$1" extra="${2:-}"
  PROBE="$TMP_BASE/probe.sh"
  local target='-- /usr/bin/git -c pack.threads=1 upload-pack "$repo"'
  local line
  # A `&` in the probe (`>&2`) is literal, not the matched text (bash 5.2 patsub_replacement).
  shopt -u patsub_replacement 2>/dev/null || true
  while IFS= read -r line; do
    if [[ "$line" == *"$target"* ]]; then
      printf '%s\n' "${line/"$target"/-- $command}"
    elif [[ -n "$extra" && "$line" == "cd /" ]]; then
      printf '%s\n' "cd /; $extra"
    else
      printf '%s\n' "$line"
    fi
  done < "$SCRIPT" > "$PROBE"
  chmod +x "$PROBE"
  grep -qF -- "-- $command" "$PROBE"
}

@test "the sandbox environment carries nothing of the caller's" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  probe_copy "/usr/bin/env"
  FORGE_TOKEN=must-not-cross run "$PROBE" "$REPO"
  [ "$status" -eq 0 ]
  [[ "$output" != *"must-not-cross"* ]]
  [[ "$output" == *"GIT_CONFIG_GLOBAL=/dev/null"* ]]
}

@test "/usr/local is empty inside the sandbox" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  [ -n "$(ls -A /usr/local)" ] || skip "/usr/local is empty on this host: nothing to hide"
  probe_copy "/usr/bin/ls -A /usr/local"
  run "$PROBE" "$REPO"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "every line the sandbox writes on stderr is prefixed" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  probe_copy "/usr/bin/sh -c 'echo \"fatal: from inside\" >&2'"
  run "$PROBE" "$REPO"
  [[ "$output" == *"sandbox| fatal: from inside"* ]]
  [[ "$output" != "fatal: from inside"* ]]
}

@test "a path swapped for a symlink after the check still binds the directory opened" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  echo original > "$REPO/marker"
  OTHER="$TMP_BASE/other"
  mkdir -p "$OTHER"
  echo other > "$OTHER/marker"
  probe_copy "/usr/bin/cat \"\$repo/marker\"" "sleep 2"
  "$PROBE" "$REPO" > "$TMP_BASE/probe.out" 2>&1 &
  local pid=$!
  sleep 1
  mv "$REPO" "$TMP_BASE/repo.orig"
  ln -s "$OTHER" "$REPO"
  wait "$pid"
  [ "$(cat "$TMP_BASE/probe.out")" = "original" ]
}
