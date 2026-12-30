#!/usr/bin/env bats
# bats tests for bin/workspace_provision.sh, against a real bwrap
#
# The script runs the engine's gestures on a pod workspace in a sandbox that sees only what the
# gesture needs. Its refusals come before bwrap; what the sandbox sees is probed on a copy of the
# script whose final command is replaced. The gestures themselves are the ExUnit witnesses of
# Fleet.PodRepo.Workspace and Fleet.ProjectBootstrap.Phase.Clone.

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../../bin/workspace_provision.sh"
  TMP_BASE="$(cd "$(mktemp -d)" && pwd -P)"
  export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
  HOME_DIR="$TMP_BASE/home"
  TREE="$HOME_DIR/tree"
  COPY="$TMP_BASE/forge-copy.git"
  PACK="$TMP_BASE/pack"
  mkdir -p "$TREE" "$PACK"
  git init -q --bare "$COPY"
  SHA=0123456789abcdef0123456789abcdef01234567
}

teardown() {
  chmod -R u+rwX "$TMP_BASE" 2>/dev/null || true
  rm -rf "$TMP_BASE"
}

@test "arguments are checked: count, mode, absolute paths, bare forge copy, full SHA — exit 64" {
  run "$SCRIPT"
  [ "$status" -eq 64 ]
  run "$SCRIPT" "$HOME_DIR" - nope
  [ "$status" -eq 64 ] && [[ "$output" == *"unknown mode"* ]]
  run "$SCRIPT" "$TREE" "$PACK" refresh-base
  [ "$status" -eq 64 ] && [[ "$output" == *"takes 1 argument"* ]]
  run "$SCRIPT" home - swap
  [ "$status" -eq 64 ] && [[ "$output" == *"must be absolute"* ]]
  run "$SCRIPT" "$TREE" "$PACK" refresh-base abc
  [ "$status" -eq 64 ] && [[ "$output" == *"full SHA-1"* ]]
  run "$SCRIPT" "$HOME_DIR" "$TMP_BASE" build https://f/o/p.git main - - feature/x -
  [ "$status" -eq 64 ] && [[ "$output" == *"not a bare repository"* ]]
}

@test "a lot that is not a full SHA is refused before the sandbox — exit 64" {
  run "$SCRIPT" "$HOME_DIR" "$COPY" build https://f/o/p.git main - - feature/x - abc
  [ "$status" -eq 64 ]
  [[ "$output" == *"the lot takes a full SHA-1"* ]]
  run "$SCRIPT" "$HOME_DIR" "$COPY" build https://f/o/p.git main - - feature/x - "$SHA" extra
  [ "$status" -eq 64 ]
  [[ "$output" == *"build takes 6 or 7 arguments"* ]]
}

@test "a hook file that is a link is refused — exit 64" {
  echo '#!/bin/sh' > "$TMP_BASE/hook"
  ln -s "$TMP_BASE/hook" "$TMP_BASE/hook-link"
  run "$SCRIPT" "$HOME_DIR" "$COPY" build https://f/o/p.git main - - feature/x "$TMP_BASE/hook-link"
  [ "$status" -eq 64 ]
  [[ "$output" == *"hook file"* ]]
}

@test "a directory that is not one is refused without blocking — exit 64" {
  mkfifo "$TMP_BASE/fifo"
  run timeout 5 "$SCRIPT" "$TMP_BASE/fifo" - purge
  [ "$status" -eq 64 ]
}

@test "--inside is refused outside the sandbox — exit 64" {
  run "$SCRIPT" --inside purge "$HOME_DIR"
  [ "$status" -eq 64 ]
  [[ "$output" == *"only in the sandbox"* ]]
}

@test "a bubblewrap older than 0.8 is refused — exit 64" {
  mkdir -p "$TMP_BASE/oldbin"
  printf '#!/bin/sh\necho "bubblewrap 0.6.1"\n' > "$TMP_BASE/oldbin/bwrap"
  chmod +x "$TMP_BASE/oldbin/bwrap"
  PATH="$TMP_BASE/oldbin:$PATH" run "$SCRIPT" "$HOME_DIR" - swap
  [ "$status" -eq 64 ]
  [[ "$output" == *"0.8 or later"* ]]
}

@test "a tree without a usable .git: refresh-base exits 65" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  run "$SCRIPT" "$TREE" "$PACK" refresh-base "$SHA"
  [ "$status" -eq 65 ]
  [[ "$output" == *"sandbox| workspace has no usable .git"* ]]
}

@test "swap without a build refuses, touching nothing" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  echo work > "$TREE/work"
  run "$SCRIPT" "$HOME_DIR" - swap
  [ "$status" -ne 0 ]
  [ "$(cat "$TREE/work")" = work ]
}

@test "purge empties a directory whatever its modes" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  mkdir -p "$TMP_BASE/p/locked/in"
  chmod 0500 "$TMP_BASE/p/locked"
  run "$SCRIPT" "$TMP_BASE/p" - purge
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$TMP_BASE/p")" ]
}

@test "prune-ignored takes no argument — exit 64" {
  run "$SCRIPT" "$TREE" - prune-ignored extra
  [ "$status" -eq 64 ]
  [[ "$output" == *"prune-ignored takes no argument"* ]]
}

@test "prune-ignored: a tree without a readable .git exits 65, nothing removed" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  echo 'target/' > "$TREE/.gitignore"
  mkdir -p "$TREE/target"
  echo built > "$TREE/target/out"
  run "$SCRIPT" "$TREE" - prune-ignored
  [ "$status" -eq 65 ]
  [[ "$output" == *"sandbox| no readable git repository"* ]]
  [ "$(cat "$TREE/target/out")" = built ]
  # A gitfile pointing elsewhere is no readable repository either: never followed.
  echo "gitdir: $TMP_BASE/elsewhere.git" > "$TREE/.git"
  run "$SCRIPT" "$TREE" - prune-ignored
  [ "$status" -eq 65 ]
  [ "$(cat "$TREE/target/out")" = built ]
}

@test "prune-ignored removes what is ignored, keeps the work, follows no link" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  git init -q -b main "$TREE"
  printf 'target/\nout-link\n' > "$TREE/.gitignore"
  echo code > "$TREE/src.txt"
  git -C "$TREE" add .gitignore src.txt
  echo edited > "$TREE/src.txt"
  echo notes > "$TREE/notes.md"
  mkdir -p "$TREE/target" "$TMP_BASE/outside"
  echo precious > "$TMP_BASE/outside/keep"
  ln -s "$TMP_BASE/outside" "$TREE/out-link"
  ln -s "$TMP_BASE/outside" "$TREE/target/into"
  run "$SCRIPT" "$TREE" - prune-ignored
  [ "$status" -eq 0 ]
  [[ "$output" == *"lcars-pruned=2 "* ]]
  [ ! -e "$TREE/target" ] && [ ! -L "$TREE/out-link" ]
  [ "$(cat "$TREE/src.txt")" = edited ] && [ "$(cat "$TREE/notes.md")" = notes ]
  [ -f "$TREE/.git/index" ]
  [ "$(cat "$TMP_BASE/outside/keep")" = precious ]
}

# A copy of the script whose sandboxed command is a probe. Asserts the replacement took place.
probe_copy() {
  local command="$1"
  PROBE="$TMP_BASE/probe.sh"
  local target='-- /usr/bin/bash /lcars/provision.sh --inside "${inside_args[@]}" "$@"'
  local line
  shopt -u patsub_replacement 2>/dev/null || true
  while IFS= read -r line; do
    if [[ "$line" == *"$target"* ]]; then
      printf '%s\n' "${line/"$target"/-- $command}"
    else
      printf '%s\n' "$line"
    fi
  done < "$SCRIPT" > "$PROBE"
  chmod +x "$PROBE"
  grep -qF -- "-- $command" "$PROBE"
}

@test "the sandbox carries nothing of the caller's environment" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  probe_copy "/usr/bin/env"
  FORGE_TOKEN=must-not-cross run "$PROBE" "$TREE" "$PACK" refresh-base "$SHA"
  [ "$status" -eq 0 ]
  [[ "$output" != *"must-not-cross"* ]]
  [[ "$output" == *"GIT_CONFIG_GLOBAL=/dev/null"* ]]
}

@test "refresh-base sees the tree and the pack only: nothing of the engine beside, no /proc" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  echo KEPT > "$HOME_DIR/engine-file"
  echo SECRET > "$TMP_BASE/beside"
  echo mine > "$TREE/own"
  echo packed > "$PACK/pack-x.pack"
  probe_copy "/usr/bin/sh -c 'cat $HOME_DIR/engine-file $TMP_BASE/beside $TREE/own /lcars/pack/pack-x.pack; ls /proc/1; exit 0'"
  run "$PROBE" "$TREE" "$PACK" refresh-base "$SHA"
  [ "$status" -eq 0 ]
  [[ "$output" != *"KEPT"* ]]
  [[ "$output" != *"SECRET"* ]]
  [[ "$output" == *"mine"* ]]
  [[ "$output" == *"packed"* ]]
  [[ "$output" == *"No such file"* ]]
}

@test "/usr/local is empty inside the sandbox" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  [ -n "$(ls -A /usr/local)" ] || skip "/usr/local is empty on this host: nothing to hide"
  probe_copy "/usr/bin/ls -A /usr/local"
  run "$PROBE" "$HOME_DIR" - swap
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}
