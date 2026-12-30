#!/usr/bin/env bash
# PROD-V2 — the upload-pack side of the engine's fetch from a repository a pod can write
#
# Usage (by git, never by hand), each path quoted as its own word:
#   git fetch "--upload-pack='untrusted_upload_pack.sh' '<repo>'" file://<repo> …
#
# A repository a pod can write is an UNTRUSTED remote. Git runs upload-pack INSIDE that repository:
# its config, its alternates, a gitfile or a symlink would all resolve on the host, with the human's
# rights. Here upload-pack runs in a sandbox that sees nothing but that repository, read-only:
# anything that points outside it resolves to nothing.
#
# - The repository is the FIRST argument, fixed by the engine when it builds the command. The path
#   git appends after it is ignored: the engine's word, not git's parsing, names what is served.
# - The repository is entered ONCE, here (cd -P: a FIFO or a file is refused without blocking), and
#   the sandbox binds that open directory (--ro-bind-fd): a path component swapped for a symlink
#   after the engine's check cannot redirect the bind. The opened directory must resolve to the
#   path itself, so a symlink anywhere in it is refused. bwrap closes the descriptor once bound:
#   nothing inside can walk up from it. --ro-bind-fd needs bubblewrap 0.8 or later.
# - Every line the sandbox writes on stderr is prefixed with "sandbox| ": text the pod controls
#   never starts a line, so the engine's reading of a failure cannot be steered from inside. This
#   script's own refusals start with its name: those about the repository exit 64; those about the
#   engine (its argument, its bwrap) say "unavailable:" and exit 69 — no fault of the pod.
# - --clearenv: the engine's environment (forge credentials among it) never reaches the sandbox.
#   GIT_PROTOCOL is read before and set again inside: without it the fetch falls back to v0, which
#   advertises every ref.
# - Only /usr is visible, without /usr/local. Merged /usr gets the usual links; a host without it
#   gets its own /bin, /lib, /lib64, /sbin read-only.
# - /dev is required (upload-pack opens /dev/null); /proc, /tmp and /etc are not.
set -euo pipefail

me=untrusted_upload_pack.sh
refuse() { echo "$me: $*" >&2; exit 64; }
unavailable() { echo "$me: unavailable: $*" >&2; exit 69; }

[[ $# -ge 1 && -n "$1" ]] ||
  unavailable "repository path required (first argument, set by the engine)"
repo="$1"
protocol="${GIT_PROTOCOL:-version=2}"

[[ "$repo" == /* ]] || unavailable "repository path must be absolute"

bwrap_version="$(bwrap --version 2>/dev/null)" || unavailable "bwrap not available"
[[ "$bwrap_version" =~ ([0-9]+)\.([0-9]+) ]] ||
  unavailable "bwrap version unreadable: $bwrap_version"
((BASH_REMATCH[1] > 0 || BASH_REMATCH[2] >= 8)) ||
  unavailable "bubblewrap 0.8 or later required (--ro-bind-fd), found: $bwrap_version"

cd -P -- "$repo" 2>/dev/null || refuse "cannot enter $repo"
exec {repo_fd}<. || refuse "cannot open $repo"
resolved="$(readlink "/proc/self/fd/$repo_fd")" || refuse "cannot resolve $repo"
[[ "$resolved" == "$repo" ]] ||
  refuse "$repo does not resolve to itself (symlink or non-canonical path)"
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

exec 2> >(sed -u 's/^/sandbox| /' >&2)

exec bwrap \
  --unshare-all \
  --die-with-parent \
  --new-session \
  --cap-drop ALL \
  --clearenv \
  --ro-bind /usr /usr \
  ${usr_local[@]+"${usr_local[@]}"} \
  ${root_args[@]+"${root_args[@]}"} \
  --dev /dev \
  --ro-bind-fd "$repo_fd" "$repo" \
  --setenv PATH /usr/bin \
  --setenv HOME /nonexistent \
  --setenv GIT_PROTOCOL "$protocol" \
  --setenv GIT_NO_LAZY_FETCH 1 \
  --setenv GIT_CONFIG_NOSYSTEM 1 \
  --setenv GIT_CONFIG_GLOBAL /dev/null \
  -- /usr/bin/git -c pack.threads=1 upload-pack "$repo"
