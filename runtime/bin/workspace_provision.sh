#!/usr/bin/env bash
# PROD-V2 — the engine's gestures on a pod workspace, in a sandbox, never Git in the pod's repo
#
# Usage (by the engine):
#   workspace_provision.sh <home> <copy> build <forge_url> <base> <base_sha|-> <pr_base|-> <feature> <hook|->
#     [<lot_sha>]
#   workspace_provision.sh <home> - swap
#   workspace_provision.sh <tree> <pack_dir> refresh-base <sha>
#   workspace_provision.sh <dir> - purge
#   workspace_provision.sh <dir> - prune-ignored
#
# <home> is the engine's directory of one pod workspace (Fleet.PodRepo.Workspace): the pod sees
# only <home>/tree, mounted as its cwd; <home>/staging, <home>/trash (and trash.* put aside) and the
# build's transient results <home>/built.* are the engine's, taken or removed before any swap. What
# the engine keeps (the original CLAUDE.md, the last base delivered) is in a directory no sandbox
# mounts writable. One bind of <home> keeps every rename below within a single mount.
#
# The tree is written by a live pod: its .git (config, hooks, attributes, a gitfile), its links and
# its files are untrusted, and can change at any moment. So Git never runs in it, not even in a
# sandbox: a repository's own configuration outranks command-line overrides
# (protocol.<name>.allow, url.<x>.insteadOf) and would run code. Each gesture runs in a sandbox with
# no network, no /proc and an empty environment, that sees /usr and only the directories of the
# gesture.
#
# - build: the repository is made in <home>/staging from <copy>, the engine's copy of the forge
#   for this gesture (a bare repository with refs/forge/* and tags, read-only here): base
#   (base_sha or the forge's tip, tags followed), refs/lcars/base, refs/lcars/lot at lot_sha when
#   given (a lot beside the code: its commits as objects, nothing checked out), the feature
#   branch, the harness material removed (never following a link), the trailer hook. The original
#   CLAUDE.md and the list of removed material go to <home>/built.claude-md and
#   <home>/built.victims (NUL-separated), which the engine takes before the swap. The tree is not
#   touched: a failure here changes nothing the pod sees. The previous gesture's trash is purged
#   first, or put aside when a live writer holds it.
# - swap: every entry of the tree is renamed into <home>/trash (a rename cares neither about the
#   content nor about a live writer), then the built entries are renamed into the tree. The tree
#   directory itself stays: a live pod keeps its mount. Any failure here may leave the tree half
#   made: the engine counts it lost.
# - refresh-base: a live pod's refs/lcars/base moves to <sha>. Only the tree is mounted (writable)
#   and the engine's pack (read-only, /lcars/pack): the pack is copied into .git/objects/pack under
#   exclusive temporary names then renamed, the ref written as a file. Exit 65 when the tree has
#   no usable .git any more: missing, or a link where the gesture writes, or a write that fails.
# - purge: empties a directory whatever its modes (a pod can leave 0500 directories behind).
# - prune-ignored: removes from a workspace that left its pod (a morgue) what its repository
#   ignores (.gitignore files, .git/info/exclude), and nothing else: tracked files, untracked files
#   that are not ignored and .git stay. The pod's repository is not opened: Git runs on a repository
#   of the sandbox's own /tmp, with the workspace as work tree and a copy of the pod's index (which
#   files are tracked) and of its info/exclude; nothing of the pod's .git/config is read. Exit 65,
#   nothing removed, when the workspace has no readable .git (missing, a link or a gitfile, no
#   HEAD or index, an index this Git refuses). Prints `lcars-pruned=<entries> <KiB>`: the ignored
#   entries removed and their disk usage. An entry that cannot be removed stays, uncounted.
#
# The directory a gesture works on is canonicalised, entered once (cd -P) and bound by descriptor:
# a component swapped for a link after the check cannot redirect the bind. Lines this script
# prints for the engine start with "lcars-"; everything the sandbox writes on stderr starts with
# "sandbox| ".
set -Eeuo pipefail

me=workspace_provision.sh
refuse() { echo "$me: $*" >&2; exit 64; }

# ---------------------------------------------------------------- inside the sandbox

# Git on the staging repository only: built by this script from the forge copy, never by the pod.
gs() {
  git -c core.hooksPath=/dev/null -c core.fsmonitor= -c protocol.allow=never \
    -c protocol.file.allow=always -c gc.auto=0 -c maintenance.auto=false \
    -c core.logAllRefUpdates=false --literal-pathspecs -C "$home/staging" "$@"
}

purge() {
  local dir="$1"
  chmod -R u+rwX -- "$dir" 2>/dev/null || true
  find "$dir" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
}

# .claude entries (directories or links), CLAUDE.local.md anywhere, CLAUDE.md except at the root;
# find -P never follows a link, .git trees are skipped, a victim is not descended into. The same
# kinds as Fleet.HarnessMaterial (onboarding's adoption gate): the two lists move together. The
# list of what was removed goes to <home>/built.victims, NUL-separated, names as they are.
sanitize() {
  local list
  list="$(mktemp)"
  (cd "$home/staging" && find . -name .git -prune -o \
    \( -name .claude \( -type d -o -type l \) -prune -print0 \) -o \
    \( \( -name CLAUDE.md -o -name CLAUDE.local.md \) ! -path ./CLAUDE.md -prune -print0 \)) \
    > "$list"
  [[ -s "$list" ]] || return 0

  # Tracked victims first go skip-worktree, so a commit-all never records their deletion. Paths
  # are literal, never patterns (a name with `*` must match itself only).
  (cd "$home/staging" && xargs -0 -r -n 500 git --literal-pathspecs -c core.hooksPath=/dev/null \
    -c core.fsmonitor= ls-files -z -- < "$list" | xargs -0 -r -n 500 git \
    -c core.hooksPath=/dev/null -c core.fsmonitor= update-index --skip-worktree --)
  (cd "$home/staging" && xargs -0 -r -n 500 rm -rf -- < "$list")
  cp -- "$list" "$home/built.victims"
}

# The engine's leftovers of an interrupted gesture. A trash a live writer still holds is put aside
# (a later gesture purges it) rather than failing this one.
clear_leftovers() {
  local d aside
  for d in "$home"/staging "$home"/trash "$home"/trash.* "$home"/built.*; do
    [[ -e "$d" || -L "$d" ]] || continue
    if [[ -d "$d" && ! -L "$d" ]]; then
      purge "$d" 2>/dev/null || true
      rmdir -- "$d" 2>/dev/null && continue
      [[ "$d" == "$home"/trash.* ]] && continue
      # An empty directory of a fresh unique name: the rename replaces it, never collides.
      aside="$(mktemp -d "$home/trash.XXXXXXXX")"
      mv -T -- "$d" "$aside" 2>/dev/null || true
    else
      rm -f -- "$d"
    fi
  done
}

build() {
  local copy="$1" forge_url="$2" base="$3" base_sha="$4" pr_base="$5" feature="$6" hook="$7"
  local lot_sha="${8:--}"
  local staging="$home/staging"

  clear_leftovers
  mkdir -p -- "$home/tree"

  git init -q --template= -b "$base" "$staging"
  gs remote add origin "$forge_url"
  gs config remote.origin.fetch "+refs/heads/$base:refs/remotes/origin/$base"
  gs fetch -q --no-write-fetch-head "$copy" "+refs/forge/$base:refs/remotes/origin/$base"

  local target="origin/$base"
  if [[ "$base_sha" != - ]]; then
    # A pinned base the branch does not reach (a PR head) comes from the forge copy by its SHA.
    gs cat-file -e "$base_sha^{commit}" 2>/dev/null ||
      gs fetch -q --no-write-fetch-head \
        --upload-pack="git -c uploadpack.allowReachableSHA1InWant=true upload-pack" \
        "$copy" "$base_sha"
    target="$base_sha"
  fi
  gs checkout -q -B "$base" "$target"
  gs branch -q --set-upstream-to "origin/$base" "$base"

  if [[ "$pr_base" != - ]]; then
    gs fetch -q --no-write-fetch-head "$copy" "+refs/forge/$pr_base:refs/lcars/base"
  else
    gs update-ref refs/lcars/base HEAD
  fi

  # A lot beside the code shares no history with the base: it never enters the branch, the pod
  # reads it (or takes files from it) at its pinned commit.
  if [[ "$lot_sha" != - ]]; then
    gs cat-file -e "$lot_sha^{commit}" 2>/dev/null ||
      gs fetch -q --no-write-fetch-head \
        --upload-pack="git -c uploadpack.allowReachableSHA1InWant=true upload-pack" \
        "$copy" "$lot_sha"
    gs update-ref refs/lcars/lot "$lot_sha"
  fi
  gs checkout -q -B "$feature"

  sanitize

  if [[ "$hook" != - ]]; then
    mkdir -p -- "$staging/.git/hooks"
    cp /lcars/hook "$staging/.git/hooks/prepare-commit-msg"
    chmod 0755 "$staging/.git/hooks/prepare-commit-msg"
  fi

  # What the engine keeps goes to files of <home> (the pod never reaches <home> during a build),
  # not to stdout: no output cap, no stderr line mixed into it, an empty document stays empty.
  # A regular file only: a committed link is a blob too, whose content is a path, not a document.
  local mode
  mode="$(gs ls-tree HEAD -- CLAUDE.md | cut -d' ' -f1)"
  if [[ "$mode" == 100644 || "$mode" == 100755 ]]; then
    gs cat-file blob HEAD:CLAUDE.md > "$home/built.claude-md"
  fi
  local head
  head="$(gs rev-parse HEAD)"
  printf 'lcars-head=%s\n' "$head"
}

swap() {
  local tree="$home/tree" trash="$home/trash" staging="$home/staging" list e
  [[ -d "$staging/.git" ]] || { echo "nothing built to swap in" >&2; exit 1; }

  # The tree is the engine's directory; the pod may have taken its write bit away.
  chmod u+rwx -- "$tree"
  mkdir -p -- "$trash"

  # Out, in one batch; what refuses to move (a directory made 0500) gets its write bit back and
  # goes alone. A link met here is never chmod-ed; a race can only touch what the pod gets anyway.
  list="$(mktemp)"
  find "$tree" -mindepth 1 -maxdepth 1 -printf '%f\0' > "$list"
  (cd "$tree" && xargs -0 -r mv -t "$trash" -- < "$list") 2>/dev/null || true
  find "$tree" -mindepth 1 -maxdepth 1 -printf '%f\0' > "$list"
  while IFS= read -r -d '' e; do
    [[ -L "$tree/$e" ]] || chmod u+rwx -- "$tree/$e"
    mv -T -- "$tree/$e" "$trash/$e"
  done < "$list"

  # In, one by one with -T: an entry the pod recreated meanwhile is replaced, never entered.
  find "$staging" -mindepth 1 -maxdepth 1 -printf '%f\0' > "$list"
  while IFS= read -r -d '' e; do
    mv -T -- "$staging/$e" "$tree/$e"
  done < "$list"
  rmdir -- "$staging"
}

refresh_base() {
  local sha="$1" git_dir="$tree/.git" f name tmp d

  unusable() {
    trap - ERR
    echo "workspace has no usable .git${1:+: $1}" >&2
    exit 65
  }

  # Every directory written below must be a real directory: a link there would send the pack or
  # the ref elsewhere (into the sandbox's tmpfs, say) while the engine records it delivered.
  [[ -d "$git_dir" && ! -L "$git_dir" && -f "$git_dir/HEAD" ]] || unusable
  for d in objects objects/pack refs refs/lcars; do
    [[ ! -L "$git_dir/$d" ]] || unusable "$d is a link"
  done
  [[ -d "$git_dir/objects" ]] || unusable

  # The engine's side: one pack and its index, or the fault is the engine's, not the pod's.
  local packs=(/lcars/pack/pack-*.pack) idxs=(/lcars/pack/pack-*.idx)
  [[ ${#packs[@]} -eq 1 && -f "${packs[0]}" && ${#idxs[@]} -eq 1 && -f "${idxs[0]}" ]] || {
    echo "the engine's pack is missing or not one pack" >&2
    exit 1
  }

  # From here any failure means the pod broke its .git: retrying would fail the same way.
  trap 'unusable "write failed"' ERR
  mkdir -p -- "$git_dir/objects/pack" "$git_dir/refs/lcars"
  [[ ! -L "$git_dir/objects/pack" && ! -L "$git_dir/refs/lcars" ]] || unusable "link planted"

  # Pack first, index last: an index is never visible without its pack. Temporary names are
  # created exclusively (mktemp): nothing the pod planted is written through.
  for f in /lcars/pack/pack-*.pack /lcars/pack/pack-*.idx; do
    name="$(basename -- "$f")"
    tmp="$(mktemp -p "$git_dir/objects/pack" .lcars-new-XXXXXXXX)"
    cp -f -- "$f" "$tmp"
    mv -T -f -- "$tmp" "$git_dir/objects/pack/$name"
  done
  tmp="$(mktemp -p "$git_dir/refs/lcars" .lcars-new-XXXXXXXX)"
  printf '%s\n' "$sha" > "$tmp"
  mv -T -f -- "$tmp" "$git_dir/refs/lcars/base"
  trap - ERR
}

# The pod's repository is never opened as one: its .git/config (core.worktree, core.fsmonitor, a
# filter) would outrank any override. Git reads only data of it — the index, to know what is
# tracked, and info/exclude — copied into a repository this sandbox makes in its own /tmp. What it
# lists as ignored never descends through a link (Git lists a link as a file); a name is removed
# without a trailing slash, so a link is removed, never followed. Nested listings (an ignored
# directory and what it holds) are removed and counted once.
prune_ignored() {
  local dir="$1" git_dir=/tmp/lcars-prune.git
  local dotgit="$1/.git" listed sorted kept dirs parents left e p last="" kib=0 kib_left removed=0

  no_repository() {
    echo "no readable git repository: $1 — nothing removed" >&2
    exit 65
  }

  [[ -d "$dotgit" && ! -L "$dotgit" ]] || no_repository ".git is not a directory"
  [[ -f "$dotgit/HEAD" && ! -L "$dotgit/HEAD" ]] || no_repository "no HEAD"
  [[ -f "$dotgit/index" && ! -L "$dotgit/index" ]] || no_repository "no index"

  git init -q --bare --template= "$git_dir" >/dev/null
  cp -- "$dotgit/index" "$git_dir/index" || no_repository "index unreadable"
  if [[ -f "$dotgit/info/exclude" && ! -L "$dotgit/info/exclude" ]]; then
    mkdir -p -- "$git_dir/info"
    cp -- "$dotgit/info/exclude" "$git_dir/info/exclude" || true
  fi

  listed="$(mktemp)" sorted="$(mktemp)" kept="$(mktemp)"
  dirs="$(mktemp)" parents="$(mktemp)" left="$(mktemp)"
  (cd -P -- "$dir" && git --git-dir="$git_dir" --work-tree=. -c core.hooksPath=/dev/null \
    -c core.fsmonitor= -c core.untrackedCache=false -c gc.auto=0 -c maintenance.auto=false \
    ls-files -z --others --ignored --exclude-standard --directory) > "$listed" ||
    no_repository "its index is refused"
  # Sorted, a directory comes right before what it holds (no process substitution: no /proc).
  sort -z -o "$sorted" -- "$listed"

  while IFS= read -r -d '' e; do
    [[ -n "$last" && "$e" == "$last"* ]] && continue
    [[ "$e" == */ ]] && last="$e"
    p="$dir/${e%/}"
    printf '%s\0' "$p" >> "$kept"
    if [[ -d "$p" && ! -L "$p" ]]; then printf '%s\0' "$p" >> "$dirs"; fi
    if [[ -d "${p%/*}" && ! -L "${p%/*}" && ! -w "${p%/*}" ]]; then
      printf '%s\0' "${p%/*}" >> "$parents"
    fi
  done < "$sorted"

  if [[ -s "$kept" ]]; then
    kib="$({ du -sck --files0-from="$kept" 2>/dev/null || true; } | tail -n 1 | cut -f 1)"
    # A directory the pod made unwritable (0500, a read-only module cache) gets its write bit back
    # first, the ignored entry's own parent included: rm could not empty it otherwise.
    xargs -0 -r chmod u+rwx -- < "$parents" 2>/dev/null || true
    xargs -0 -r chmod -R u+rwX -- < "$dirs" 2>/dev/null || true
    xargs -0 -r rm -rf -- < "$kept" 2>/dev/null || true
  fi

  while IFS= read -r -d '' p; do
    if [[ -e "$p" || -L "$p" ]]; then
      printf '%s\0' "$p" >> "$left"
    else
      removed=$((removed + 1))
    fi
  done < "$kept"
  if [[ -s "$left" ]]; then
    kib_left="$({ du -sck --files0-from="$left" 2>/dev/null || true; } | tail -n 1 | cut -f 1)"
    kib=$((${kib:-0} - ${kib_left:-0}))
  fi

  printf 'lcars-pruned=%s %s\n' "$removed" "${kib:-0}"
}

inside() {
  [[ "${BASH_SOURCE[0]}" == /lcars/provision.sh ]] || refuse "--inside runs only in the sandbox"
  local mode="$1"
  shift

  case "$mode" in
    build)
      home="$1"
      shift
      build "$@"
      ;;
    swap)
      home="$1"
      swap
      ;;
    refresh-base)
      tree="$1"
      refresh_base "$2"
      ;;
    purge) purge "$1" ;;
    prune-ignored) prune_ignored "$1" ;;
    *) refuse "unknown mode: $mode" ;;
  esac
}

if [[ "${1:-}" == --inside ]]; then
  shift
  # stderr through a plain pipe to the prefixer, stdout kept on fd 3 (no /proc: no process
  # substitution). pipefail hands back the gesture's own exit code.
  { inside "$@" 2>&1 1>&3 3>&- | sed -u 's/^/sandbox| /' 1>&2 3>&-; } 3>&1
  exit 0
fi

# ---------------------------------------------------------------- on the host

[[ $# -ge 3 ]] || refuse "usage: <dir> <copy|pack_dir|-> <mode> [args…]"
target="$1" second="$2" mode="$3"
shift 3

case "$mode" in
  build) [[ $# -eq 6 || $# -eq 7 ]] || refuse "build takes 6 or 7 arguments" ;;
  swap | purge | prune-ignored) [[ $# -eq 0 && "$second" == - ]] || refuse "$mode takes no argument" ;;
  refresh-base) [[ $# -eq 1 ]] || refuse "refresh-base takes 1 argument" ;;
  *) refuse "unknown mode: $mode" ;;
esac

[[ "$target" == /* ]] || refuse "directory path must be absolute"

# An engine directory given by the engine: canonicalised here, a real directory.
engine_dir() {
  local resolved
  resolved="$(readlink -f -- "$1")" || refuse "$2 cannot be resolved: $1"
  [[ -d "$resolved" ]] || refuse "$2 is not a directory: $1"
  printf '%s' "$resolved"
}

extra=()
case "$mode" in
  build)
    copy="$(engine_dir "$second" "forge copy")"
    [[ -d "$copy/objects" ]] || refuse "forge copy $second is not a bare repository"
    extra+=(--ro-bind "$copy" "$copy")
    if [[ "$6" != - ]]; then
      [[ "$6" == /* && -f "$6" && ! -L "$6" ]] || refuse "hook file must be an absolute regular file"
      extra+=(--ro-bind "$6" /lcars/hook)
    fi
    [[ $# -eq 6 || "$7" =~ ^[0-9a-f]{40}$ ]] || refuse "the lot takes a full SHA-1"
    ;;
  refresh-base)
    [[ "$1" =~ ^[0-9a-f]{40}$ ]] || refuse "refresh-base takes a full SHA-1"
    pack_dir="$(engine_dir "$second" "pack directory")"
    extra+=(--ro-bind "$pack_dir" /lcars/pack)
    ;;
esac

bwrap_version="$(bwrap --version 2>/dev/null)" || refuse "bwrap not available"
[[ "$bwrap_version" =~ ([0-9]+)\.([0-9]+) ]] || refuse "bwrap version unreadable: $bwrap_version"
((BASH_REMATCH[1] > 0 || BASH_REMATCH[2] >= 8)) ||
  refuse "bubblewrap 0.8 or later required (--bind-fd), found: $bwrap_version"

self="$(readlink -f -- "${BASH_SOURCE[0]}")"

canonical="$(readlink -f -- "$target")" || refuse "cannot resolve $target"
cd -P -- "$canonical" 2>/dev/null || refuse "cannot enter $target"
exec {dir_fd}<. || refuse "cannot open $target"
resolved="$(readlink "/proc/self/fd/$dir_fd")" || refuse "cannot resolve $target"
[[ "$resolved" == "$canonical" ]] || refuse "$target changed while being entered"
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

inside_args=("$mode" "$canonical")
[[ "$mode" == build ]] && inside_args+=("$copy")

exec bwrap \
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
  --dev /dev \
  --tmpfs /tmp \
  --bind-fd "$dir_fd" "$canonical" \
  ${extra[@]+"${extra[@]}"} \
  --ro-bind "$self" /lcars/provision.sh \
  --setenv PATH /usr/bin \
  --setenv HOME /nonexistent \
  --setenv LC_ALL C \
  --setenv GIT_CONFIG_NOSYSTEM 1 \
  --setenv GIT_CONFIG_GLOBAL /dev/null \
  --setenv GIT_TERMINAL_PROMPT 0 \
  --setenv GIT_NO_LAZY_FETCH 1 \
  -- /usr/bin/bash /lcars/provision.sh --inside "${inside_args[@]}" "$@"
