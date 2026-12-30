#!/usr/bin/env bats
# bats tests for bin/face_git.sh, against a real bwrap
#
# The script is the engine's Git in a face a pod writes. Its refusals come before bwrap; what a
# trapped face makes Git execute or write goes through the real sandbox (skipped when bwrap is
# absent). The engine side is the ExUnit witness of Fleet.PodRepo.FaceGit.

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../../bin/face_git.sh"
  TMP_BASE="$(cd "$(mktemp -d)" && pwd -P)"
  export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
  FACE="$TMP_BASE/face"
  git init -q -b workshop "$FACE"
  echo a > "$FACE/a.md"
  git -C "$FACE" add .
  git -C "$FACE" -c user.email=a@b -c user.name=a commit -q -m a
  COPY="$TMP_BASE/q.git"
  git init -q --bare "$COPY"
  git -C "$COPY" fetch -q "$FACE" "+refs/heads/workshop:refs/forge/workshop"
}

teardown() {
  chmod -R u+rwX "$TMP_BASE" 2>/dev/null || true
  rm -rf "$TMP_BASE"
}

@test "missing arguments: the engine's fault, unavailable, exit 69" {
  run "$SCRIPT" "$FACE" -
  [ "$status" -eq 69 ]
  [[ "$output" == "face_git.sh: unavailable: usage:"* ]]
}

@test "a relative face path: the engine's fault, unavailable, exit 69" {
  run "$SCRIPT" face - status
  [ "$status" -eq 69 ]
  [[ "$output" == *"unavailable: face path must be absolute"* ]]
}

@test "a missing face: refused, exit 64" {
  run "$SCRIPT" "$TMP_BASE/absent" - status
  [ "$status" -eq 64 ]
  [[ "$output" == "face_git.sh: cannot enter"* ]]
}

@test "a symlink as the face: refused, exit 64" {
  ln -s "$FACE" "$TMP_BASE/link"
  run "$SCRIPT" "$TMP_BASE/link" - status
  [ "$status" -eq 64 ]
  [[ "$output" == *"does not resolve to itself"* ]]
}

@test "a non-canonical face path: refused, exit 64" {
  run "$SCRIPT" "$FACE/../face" - status
  [ "$status" -eq 64 ]
  [[ "$output" == *"does not resolve to itself"* ]]
}

@test "a FIFO in place of the face: refused at once, exit 64" {
  mkfifo "$TMP_BASE/fifo"
  run timeout 5 "$SCRIPT" "$TMP_BASE/fifo" - status
  [ "$status" -eq 64 ]
  [[ "$output" == *"cannot enter"* ]]
}

@test "a copy that is not an absolute bare repository: the engine's fault, exit 69" {
  run "$SCRIPT" "$FACE" q.git status
  [ "$status" -eq 69 ]
  [[ "$output" == *"unavailable: copy path must be absolute"* ]]

  mkdir "$TMP_BASE/plain"
  run "$SCRIPT" "$FACE" "$TMP_BASE/plain" status
  [ "$status" -eq 69 ]
  [[ "$output" == *"unavailable: copy is not a bare repository"* ]]
}

@test "a copy reached through a link (a symlinked home) is resolved, not refused" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  ln -s "$TMP_BASE" "$TMP_BASE/home-link"
  run "$SCRIPT" "$FACE" "$TMP_BASE/home-link/q.git" \
    fetch -q "$TMP_BASE/home-link/q.git" "+refs/forge/workshop:refs/remotes/origin/workshop"
  [ "$status" -eq 0 ]
}

@test "a bubblewrap older than 0.8 (no --bind-fd): the engine's fault, unavailable, exit 69" {
  mkdir -p "$TMP_BASE/oldbin"
  printf '#!/bin/sh\necho "bubblewrap 0.6.1"\n' > "$TMP_BASE/oldbin/bwrap"
  chmod +x "$TMP_BASE/oldbin/bwrap"
  PATH="$TMP_BASE/oldbin:$PATH" run "$SCRIPT" "$FACE" - status
  [ "$status" -eq 69 ]
  [[ "$output" == *"unavailable: bubblewrap 0.8 or later"* ]]
}

@test "git runs in the face, and the forge arrives from the copy" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  run "$SCRIPT" "$FACE" "$COPY" fetch -q "$COPY" "+refs/forge/workshop:refs/remotes/origin/workshop"
  [ "$status" -eq 0 ]
  run "$SCRIPT" "$FACE" - rev-parse origin/workshop
  [ "$status" -eq 0 ]
  [ "$output" = "$(git -C "$FACE" rev-parse HEAD)" ]
}

@test "the copy is read-only inside the sandbox" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  run "$SCRIPT" "$FACE" "$COPY" -c "alias.w=!touch $COPY/written" w
  [ "$status" -ne 0 ]
  [ ! -e "$COPY/written" ]
}

@test "the sandbox environment carries nothing of the caller's" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  FORGE_TOKEN=must-not-cross run "$SCRIPT" "$FACE" - -c 'alias.e=!env' e
  [ "$status" -eq 0 ]
  [[ "$output" != *"must-not-cross"* ]]
  [[ "$output" == *"GIT_CONFIG_GLOBAL=/dev/null"* ]]
}

@test "the sandbox sees neither /proc nor what lies beside the face" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  run "$SCRIPT" "$FACE" - -c "alias.p=!test -e /proc/self" p
  [ "$status" -ne 0 ]
  run "$SCRIPT" "$FACE" - -c "alias.s=!test -e $COPY" s
  [ "$status" -ne 0 ]
  run "$SCRIPT" "$FACE" - -c "alias.h=!test -e $HOME" h
  [ "$status" -ne 0 ]
}

# The filters leave a mark in the face too: the witness proves they ran, inside.
@test "what the face's config makes git execute stays in the sandbox" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  printf '*.md filter=evil\n' > "$FACE/.gitattributes"
  git -C "$FACE" config filter.evil.clean \
    "touch $FACE/.git/RAN_filter $TMP_BASE/PWNED_filter; cat"
  git -C "$FACE" config core.fsmonitor \
    "touch $FACE/.git/RAN_fsmonitor $TMP_BASE/PWNED_fsmonitor; false"
  echo b > "$FACE/b.md"
  run "$SCRIPT" "$FACE" - add -A -- .
  [ "$status" -eq 0 ]
  run "$SCRIPT" "$FACE" - status --porcelain
  [ -e "$FACE/.git/RAN_filter" ]
  [ -e "$FACE/.git/RAN_fsmonitor" ]
  [ ! -e "$TMP_BASE/PWNED_filter" ]
  [ ! -e "$TMP_BASE/PWNED_fsmonitor" ]
}

# Ordinary project content makes git warn on stderr while it lists paths on stdout: the list the
# engine reads must stay a list.
@test "stderr stays out of a successful output, and comes back prefixed on a failure" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  printf '* text eol=crlf\n' > "$FACE/.gitattributes"
  git -C "$FACE" add .gitattributes
  git -C "$FACE" -c user.email=a@b -c user.name=a commit -q -m attrs
  echo changed > "$FACE/a.md"
  run "$SCRIPT" "$FACE" - diff --name-only HEAD
  [ "$status" -eq 0 ]
  [ "$output" = "a.md" ]

  run "$SCRIPT" "$FACE" - rev-parse --verify refs/heads/absent
  [ "$status" -ne 0 ]
  [[ "$output" == "sandbox| fatal: "* ]]
}

@test "a link planted in .git leads into the sandbox, never to the human's file" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  echo ORIGINAL > "$TMP_BASE/bashrc"
  ln -sf "$TMP_BASE/bashrc" "$FACE/.git/COMMIT_EDITMSG"
  mkdir -p "$FACE/.git/logs"
  ln -sf "$TMP_BASE/bashrc" "$FACE/.git/logs/HEAD"
  echo c > "$FACE/c.md"
  "$SCRIPT" "$FACE" - add -A -- .
  run "$SCRIPT" "$FACE" - -c user.name=s -c user.email=s@x commit -q -m "written by the pod"
  [ "$status" -eq 0 ]
  [ "$(cat "$TMP_BASE/bashrc")" = "ORIGINAL" ]
}

# A copy of the script with one line replaced; it asserts the replacement took place.
probe_copy() {
  local target="$1" replacement="$2" line
  PROBE="$TMP_BASE/probe.sh"
  while IFS= read -r line; do
    if [[ "$line" == "$target" ]]; then
      printf '%s\n' "$replacement"
    else
      printf '%s\n' "$line"
    fi
  done < "$SCRIPT" > "$PROBE"
  chmod +x "$PROBE"
  grep -qxF -- "$replacement" "$PROBE"
}

# The face of another human (a shared project): its owner shows as another uid, and the system
# file that admits it is not in the sandbox. Git's own test switch plays the other owner.
@test "a face owned by another human is admitted" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  probe_copy "  --setenv GIT_NO_LAZY_FETCH 1 \\" \
    "  --setenv GIT_NO_LAZY_FETCH 1 --setenv GIT_TEST_ASSUME_DIFFERENT_OWNER 1 \\"
  run "$PROBE" "$FACE" - rev-parse HEAD
  [ "$status" -eq 0 ]
  [ "$output" = "$(git -C "$FACE" rev-parse HEAD)" ]
}

# bwrap failing to make the sandbox exits 1, like Git: the engine must read the engine's fault.
@test "a sandbox that does not start is the engine's fault, unavailable, exit 69" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  probe_copy "  --dev /dev \\" "  --ro-bind /nonexistent-lcars-source /x --dev /dev \\"
  run "$PROBE" "$FACE" - status
  [ "$status" -eq 69 ]
  [[ "$output" == "face_git.sh: unavailable: the sandbox did not start"* ]]
}

# The copy says when its check of the face is done, then waits, before the bind, for the face to
# be swapped: the swap lands in that window whatever the machine's speed.
@test "a path swapped for a symlink after the check still binds the directory opened" {
  command -v bwrap >/dev/null || skip "bwrap absent"
  OTHER="$TMP_BASE/other"
  git init -q -b other "$OTHER"
  probe_copy "cd /" \
    "cd /; touch '$TMP_BASE/checked'; until [ -e '$TMP_BASE/swapped' ]; do sleep 0.1; done"
  timeout 30 "$PROBE" "$FACE" - symbolic-ref HEAD > "$TMP_BASE/out" 2>&1 &
  local pid=$!
  timeout 20 bash -c "until [ -e '$TMP_BASE/checked' ]; do sleep 0.1; done"
  mv "$FACE" "$TMP_BASE/face.orig"
  ln -s "$OTHER" "$FACE"
  touch "$TMP_BASE/swapped"
  wait "$pid"
  [ "$(cat "$TMP_BASE/out")" = "refs/heads/workshop" ]
}
