#!/usr/bin/env bash
# PROD-V2 — the engine's Git in a face a pod writes, in a sandbox that sees only that face
#
# Usage (by the engine, Fleet.PodRepo.FaceGit):
#   face_git.sh <face> <copy|-> <git arguments…>
#
# A workshop face is the architect's repository: its .git is written by a live pod. Git run there
# on the host executes what that .git designates (filters, textconv, fsmonitor, a transport named
# by the config, which no -c override can list) and writes through what it holds (a link planted as
# COMMIT_EDITMSG, MERGE_MSG, FETCH_HEAD or a ref log sends the write to a file of the human). Here
# Git runs in a sandbox that sees /usr, the face and, when given, the engine's copy of the forge,
# read-only: whatever the face's .git makes Git execute or write stays in the face. A hard link
# cannot lead out either: Linux refuses a link across mounts, so the pod could only make one to a
# file its own sandbox already shows it.
#
# - The face is entered ONCE (cd -P: a FIFO or a file is refused without blocking) and bound by
#   descriptor, writable (--bind-fd): a path component swapped for a link after the check cannot
#   redirect the bind. The opened directory must resolve to the path itself.
# - <copy> is the engine's quarantine, a bare repository (Fleet.PodRepo.Fetch), canonicalised here
#   and bound read-only at the path given: `git fetch <copy> …` brings the forge into the face
#   without the forge's token or the network ever reaching the sandbox.
# - Git runs as `git -c safe.directory=<face> -C <face> <arguments…>`: the arguments are the
#   engine's, the directory is this script's word. safe.directory is given on the command line
#   (protected configuration): the system file that admits a face another human created is not
#   visible here, and inside the user namespace that human's uid shows as nobody.
# - --clearenv, no network, no /proc, an empty /tmp, a fixed configuration environment: nothing of
#   the engine's reaches the sandbox. /etc/localtime, when present, keeps commits in the host's
#   time zone. /tmp is bounded to 64 MiB where bwrap can bound it.
# - Git's stdout comes back as it is; its stderr only when it fails, after stdout, every line
#   prefixed with "sandbox| ": a warning never mixes into the data the engine reads (a list of
#   paths), and nothing Git prints starts a line the way this script's refusals do.
# - This script's own refusals start with its name: those about the face exit 64; those about the
#   engine (its arguments, its bwrap, its copy, a sandbox that did not start) say "unavailable:"
#   and exit 69 — no fault of the pod.
set -euo pipefail

me=face_git.sh
refuse() { echo "$me: $*" >&2; exit 64; }
unavailable() { echo "$me: unavailable: $*" >&2; exit 69; }

[[ $# -ge 3 ]] || unavailable "usage: <face> <copy|-> <git arguments…>"
face="$1" copy="$2"
shift 2

[[ "$face" == /* ]] || unavailable "face path must be absolute"

extra=()
if [[ "$copy" != - ]]; then
  [[ "$copy" == /* ]] || unavailable "copy path must be absolute"
  # The engine's own directory: a link on its way (a symlinked home) is resolved, not refused.
  real_copy="$(readlink -f -- "$copy")" || unavailable "copy cannot be resolved: $copy"
  [[ -d "$real_copy/objects" ]] || unavailable "copy is not a bare repository: $copy"
  extra+=(--ro-bind "$real_copy" "$copy")
fi

bwrap_version="$(bwrap --version 2>/dev/null)" || unavailable "bwrap not available"
[[ "$bwrap_version" =~ ([0-9]+)\.([0-9]+) ]] ||
  unavailable "bwrap version unreadable: $bwrap_version"
((BASH_REMATCH[1] > 0 || BASH_REMATCH[2] >= 8)) ||
  unavailable "bubblewrap 0.8 or later required (--bind-fd), found: $bwrap_version"

# The sandbox's /tmp holds Git's stderr: bounded where bwrap can bound it (--size, 0.10).
tmp_args=(--tmpfs /tmp)
((BASH_REMATCH[1] > 0 || BASH_REMATCH[2] >= 10)) && tmp_args=(--size 67108864 --tmpfs /tmp)

cd -P -- "$face" 2>/dev/null || refuse "cannot enter $face"
exec {face_fd}<. || refuse "cannot open $face"
resolved="$(readlink "/proc/self/fd/$face_fd")" || refuse "cannot resolve $face"
[[ "$resolved" == "$face" ]] ||
  refuse "$face does not resolve to itself (symlink or non-canonical path)"
cd /

root_args=()
for top in bin lib lib64 sbin; do
  if [[ -L "/$top" ]]; then
    root_args+=(--symlink "$(readlink "/$top")" "/$top")
  elif [[ -d "/$top" ]]; then
    root_args+=(--ro-bind "/$top" "/$top")
  fi
done

usr_local=()
[[ -d /usr/local ]] && usr_local=(--tmpfs /usr/local)

# Inside the sandbox: stderr kept apart until Git has finished, handed back only on a failure.
# shellcheck disable=SC2016 # expanded by the shell inside the sandbox
runner='face="$1"; shift
printf started >&3
exec 3>&-
git -c safe.directory="$face" -C "$face" "$@" 2>/tmp/stderr
rc=$?
if [ "$rc" -ne 0 ]; then sed "s/^/sandbox| /" /tmp/stderr >&2; fi
exit "$rc"'

# bwrap's own failure (a bind that cannot be made, user namespaces refused) exits 1 like Git: the
# sandbox is known to have started only when the runner inside says so, on a descriptor it closes
# before Git runs (nothing of the face can write there). Its stderr is held until then, and
# handed back after stdout.
started="$(mktemp)" || unavailable "cannot make a status file"
errors="$(mktemp)" || unavailable "cannot make an error file"
trap 'rm -f -- "$started" "$errors"' EXIT
rc=0

bwrap \
  --unshare-all \
  --unshare-user \
  --disable-userns \
  --hostname lcars-sandbox \
  --die-with-parent \
  --new-session \
  --cap-drop ALL \
  --clearenv \
  --ro-bind /usr /usr \
  ${usr_local[@]+"${usr_local[@]}"} \
  ${root_args[@]+"${root_args[@]}"} \
  --ro-bind-try /etc/localtime /etc/localtime \
  --dev /dev \
  "${tmp_args[@]}" \
  --bind-fd "$face_fd" "$face" \
  ${extra[@]+"${extra[@]}"} \
  --setenv PATH /usr/bin:/bin \
  --setenv HOME /nonexistent \
  --setenv LC_ALL C \
  --setenv GIT_CONFIG_NOSYSTEM 1 \
  --setenv GIT_CONFIG_GLOBAL /dev/null \
  --setenv GIT_ATTR_NOSYSTEM 1 \
  --setenv GIT_TERMINAL_PROMPT 0 \
  --setenv GIT_NO_LAZY_FETCH 1 \
  -- /usr/bin/bash -c "$runner" face_git "$face" "$@" 3>"$started" 2>"$errors" || rc=$?

[[ "$(cat -- "$started")" == started ]] ||
  unavailable "the sandbox did not start (bwrap exit $rc): $(head -c 300 "$errors")"
cat -- "$errors" >&2
exit "$rc"
