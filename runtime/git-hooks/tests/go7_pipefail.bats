#!/usr/bin/env bats
# bats tests for pre-commit — the GO-7 header predicates under `pipefail`
#
# WHY THIS EXISTS. `check_md_header` and `check_code_header` (then `check_source_header`) fed `grep -q` through a pipe. `grep -q`
# leaves at its first match; a writer that has not finished writing then takes SIGPIPE, and under
# `pipefail` — the hook's own, and `shell_gate.sh`'s, which extracts these predicates by `sed` — the
# pipe returns the WRITER's failure: a header that is THERE read as missing. The 2026-10-04 gate went
# red on `gate-brief-request-section.md`, whose `<!-- Date: … -->` sits on line 1, next to an
# « echo: write error: Broken pipe ». A file larger than a pipe buffer makes it happen every time;
# a small one, when the scheduler says so.
#
# The predicates are extracted exactly as `shell_gate.sh` extracts them, and run under the same
# `set -euo pipefail`.

setup() {
  HOOK="$BATS_TEST_DIRNAME/../pre-commit"
  D="$BATS_TEST_TMPDIR"
  long="$(printf '%010000d' 0)"
  { echo '**Date** : 2026-10-04'; for _ in $(seq 1 14); do echo "$long"; done; } > "$D/big.md"
  { echo '# SOURCE: x'; for _ in $(seq 1 19); do echo "$long"; done; } > "$D/big.sh"
  { echo 'no header here'; for _ in $(seq 1 14); do echo "$long"; done; } > "$D/none.md"
}

# Runs <predicate> <file> in a strict shell holding only the extracted predicate.
_pred() {
  bash -c 'set -euo pipefail
    eval "$(sed -n "/^$2()/,/^}/p" "$1")"
    for _ in 1 2 3 4 5; do "$2" "$3" || exit 1; done' _ "$HOOK" "$1" "$2"
}

@test "a header on line 1 of a file larger than a pipe buffer is FOUND, under pipefail" {
  run _pred check_md_header "$D/big.md"
  [ "$status" -eq 0 ]
  run _pred check_code_header "$D/big.sh"
  [ "$status" -eq 0 ]
}

@test "a missing header is still missing" {
  run _pred check_md_header "$D/none.md"
  [ "$status" -ne 0 ]
  run _pred check_code_header "$D/none.md"
  [ "$status" -ne 0 ]
}
