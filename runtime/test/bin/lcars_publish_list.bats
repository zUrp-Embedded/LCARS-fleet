#!/usr/bin/env bats
# bats tests for `lcars publish list` — the human's bindings, one per file of ~/.lcars/publish

load ../support/refute

setup() {
  HOMEDIR="$BATS_TEST_TMPDIR/home"
  PUB="$HOMEDIR/.lcars/publish"
  mkdir -p "$PUB"
  export HOME="$HOMEDIR"
  BIN="$BATS_TEST_TMPDIR/bin"; mkdir -p "$BIN"
  cp "$BATS_TEST_DIRNAME/../../bin/lcars" "$BIN/lcars"
  export LCARS_FACTS_SH="$BATS_TEST_DIRNAME/../../services/lib/facts.sh"
  SUT="$BIN/lcars"
}

@test "no binding: says so, and how to make one" {
  run "$SUT" publish list
  [ "$status" -eq 0 ]
  [[ "$output" == *"aucune liaison"* ]]
  [[ "$output" == *"publish link"* ]]
}

@test "every binding is listed: project, destination, base, public identity — no mode, even a former one" {
  printf '{"host":"github","dest_host":"github.com","dest_repo":"acme/widget","base":"main"}' \
    > "$PUB/fleet__widget.json"
  printf '{"host":"github","dest_host":"github.com","dest_repo":"acme/lcars","base":"main","mode":"jalon","publish_email":"z@example.org"}' \
    > "$PUB/fleet__lcars.json"

  run "$SUT" publish list
  [ "$status" -eq 0 ]
  [[ "$output" == *"fleet/widget"*"github.com/acme/widget (main)"*"SANS identite publique"* ]]
  [[ "$output" == *"fleet/lcars"*"github.com/acme/lcars (main)"*"identite publique : z@example.org"* ]]
  [[ "$output" != *"jalon"* && "$output" != *"brut"* ]]
}

@test "an unreadable binding is named, never skipped" {
  printf 'not json' > "$PUB/fleet__broken.json"
  run "$SUT" publish list
  [ "$status" -eq 0 ]
  [[ "$output" == *"fleet/broken"*"illisible"* ]]
}

@test "publish list takes no argument" {
  run "$SUT" publish list fleet/widget
  [ "$status" -eq 1 ]
}
