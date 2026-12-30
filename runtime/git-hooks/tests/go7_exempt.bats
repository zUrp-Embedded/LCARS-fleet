#!/usr/bin/env bats
# bats tests for pre-commit — the evidence-directory marker, and what it must NOT relax
#
# WHY THIS EXISTS. GO-7 requires a declarative header on every versioned file. A campaign corpus —
# a captured SP, a verbatim brief, a replay input — is worth exactly the byte the agent read, so
# adding a header to it changes what a replay replays. Every corpus so far went in under
# `--no-verify`, which does not skip GO-7 for the corpus: it skips EVERY check for EVERY file in
# that commit. The silent blast radius was the real cost.
#
# The marker is a DECLARATION next to what it exempts, not a path list in the hook — a future
# campaign cannot be foreseen from in here. The tests below pin the two halves that matter: the
# exemption must reach PASS 1 (which rewrites date stamps in place, and would alter the very piece
# it is meant to protect), and it must NOT leak one directory upward.
#
# Real git throughout: the hook reads `git diff --cached`, and a test asserting on its source text
# would prove the string rather than the behaviour.

setup() {
  HOOKS_SRC="$BATS_TEST_DIRNAME/.."
  REPO="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$REPO/.git-init"
  git init -q --initial-branch main "$REPO"
  git -C "$REPO" config user.email a@b.c
  git -C "$REPO" config user.name a

  cp "$HOOKS_SRC/pre-commit" "$REPO/.git/hooks/pre-commit"
  [[ -f "$HOOKS_SRC/hook-config.sh" ]] && cp "$HOOKS_SRC/hook-config.sh" "$REPO/.git/hooks/hook-config.sh"
  chmod 0755 "$REPO/.git/hooks/pre-commit"
}

# A doc with no declarative header — the thing GO-7 exists to refuse.
headerless() {
  mkdir -p "$(dirname "$REPO/$1")"
  printf '# Titre\n\nDu texte, et pas la moindre metadonnee.\n' > "$REPO/$1"
}

mark_evidence() {
  mkdir -p "$REPO/$1"
  : > "$REPO/$1/.go7-exempt"
}

commit_all() {
  git -C "$REPO" add -A
  run git -C "$REPO" commit -q -m "sujet"
}

@test "without the marker, a headerless doc is REFUSED — the wall still stands" {
  headerless "corpus/verbatim.md"

  commit_all

  [ "$status" -ne 0 ]
  [[ "$output" == *"header rule"* ]]
}

@test "with the marker, the same doc goes in" {
  headerless "corpus/verbatim.md"
  mark_evidence "corpus"

  commit_all

  [ "$status" -eq 0 ]
}

@test "the marker reaches SUBDIRECTORIES — a corpus is a tree, not a flat folder" {
  headerless "corpus/round-2/sp-capture.md"
  mark_evidence "corpus"

  commit_all

  [ "$status" -eq 0 ]
}

@test "it does NOT leak upward: a sibling outside the marked dir is still refused" {
  headerless "corpus/verbatim.md"
  mark_evidence "corpus"
  headerless "docs/note.md"

  commit_all

  # The blast radius of `--no-verify` is what this replaces. An exemption that quietly covered the
  # whole commit would be the same defect wearing a marker.
  [ "$status" -ne 0 ]
  [[ "$output" == *"docs/note.md"* ]]
  [[ "$output" != *"corpus/verbatim.md"* ]]
}

@test "PASS 1 is exempt too — the piece is not REWRITTEN, only un-refused" {
  # The half a check-only exemption would miss. Pass 1 does `sed -i` on date stamps; a corpus file
  # carrying a stamp-shaped line would have been silently edited, which is the exact falsification
  # the marker exists to prevent. Protecting the file from refusal and not from alteration would
  # have been worse than useless: it would have looked handled.
  mark_evidence "corpus"
  mkdir -p "$REPO/corpus"
  printf '# Piece captee\n\nSTARDATE: 1999.001\n**Dernière révision** : 1999-01-01\n' \
    > "$REPO/corpus/piece.md"
  local before
  before="$(md5sum < "$REPO/corpus/piece.md")"

  commit_all

  [ "$status" -eq 0 ]
  [ "$(md5sum < "$REPO/corpus/piece.md")" = "$before" ]
}

@test "the exemption covers EVERY extension — a captured script is a piece too" {
  mark_evidence "corpus"
  printf '#!/usr/bin/env bash\n# SOURCE: run.sh\n# AUTHOR: engineer\necho ce que le pod a lance\n' \
    > "$REPO/corpus/run.sh"

  commit_all

  # Without the marker this fails on the code-header rule, not the .md one — same falsification,
  # different branch of the hook.
  [ "$status" -eq 0 ]
}

@test "a code file outside the marked dir is refused for its header, and named" {
  mark_evidence "corpus"
  mkdir -p "$REPO/bin"
  printf '#!/usr/bin/env bash\n# SOURCE: bin/tool.sh\n# STARDATE: 2026.296\necho hello\n' \
    > "$REPO/bin/tool.sh"

  commit_all

  [ "$status" -ne 0 ]
  [[ "$output" == *"bin/tool.sh"* ]]
  [[ "$output" == *"git holds them"* ]]
}

@test "a code file without a header goes in, its opening comment kept" {
  mkdir -p "$REPO/bin"
  printf '#!/usr/bin/env bash\n# tool.sh — says hello, the one thing it does.\necho hello\n' \
    > "$REPO/bin/tool.sh"

  commit_all

  [ "$status" -eq 0 ]
}

@test "a boxed banner is a code header too, and an extensionless script is code" {
  mkdir -p "$REPO/bin"
  printf '#!/bin/bash\n#     |  |  2026  |  | SOURCE: tool\necho hello\n' > "$REPO/bin/tool"

  commit_all

  [ "$status" -ne 0 ]
  [[ "$output" == *"bin/tool "* ]]
}

# --- The public pages: exempt by PATH, one test per clause, and the refusals that bound them ---

@test "README.fr.md at the root goes in without a header, like README.md" {
  headerless "README.md"
  headerless "README.fr.md"

  commit_all

  [ "$status" -eq 0 ]
}

@test "a README.fr.md anywhere else is REFUSED — the clause is a path, not a basename" {
  headerless "README.fr.md"
  headerless "deploy/README.fr.md"

  commit_all

  [ "$status" -ne 0 ]
  [[ "$output" == *"✗  deploy/README.fr.md"* ]]
  [[ "$output" != *"✗  README.fr.md"* ]]
}

@test "the Markdown pages of 9_Assets go in without a header, manual included" {
  headerless "9_Assets/certificate.md"
  headerless "9_Assets/manual/setup.en.md"

  commit_all

  [ "$status" -eq 0 ]
}

@test "9_Assets is exempt for its .md at the root ONLY — its yml and a nested 9_Assets are refused" {
  headerless "9_Assets/certificate.md"
  headerless "runtime/9_Assets/page.md"
  printf '# SOURCE: 9_Assets/zurp.yml\nname: x\n' > "$REPO/9_Assets/zurp.yml"

  commit_all

  [ "$status" -ne 0 ]
  [[ "$output" == *"✗  9_Assets/zurp.yml"* ]]
  [[ "$output" == *"✗  runtime/9_Assets/page.md"* ]]
  [[ "$output" != *"certificate.md"* ]]
}

@test "a page of docs/ and the CHANGELOG without a header are REFUSED next to the exempt pages" {
  headerless "README.fr.md"
  headerless "9_Assets/manual/setup.en.md"
  headerless "docs/architecture.md"
  headerless "docs/architecture.fr.md"
  headerless "CHANGELOG.md"

  commit_all

  [ "$status" -ne 0 ]
  [[ "$output" == *"✗  docs/architecture.md"* ]]
  [[ "$output" == *"✗  docs/architecture.fr.md"* ]]
  [[ "$output" == *"✗  CHANGELOG.md"* ]]
  [[ "$output" != *"README.fr.md"* ]]
  [[ "$output" != *"setup.en.md"* ]]
}
