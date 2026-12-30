#!/usr/bin/env bats
# bats tests for bin/forge-cli.sh — the single call surface for an external forge
#
# WHAT THESE PIN, AND WHY THEY EXIST. The dialogue with the external forge lived in ELEVEN places
# (seven `gh`/`glab` invocations, four `auth status` probes) and every one carried the same defect:
# the destination host was never passed. `--dest-host` was accepted, was used to build the push URL,
# and reached NO CLI call — the rail pushed to the Enterprise instance and talked to github.com,
# `approve` probed and CREATED the repository on github.com while pushing somewhere else.
#
# Eleven sites, one defect. These witnesses pin the property where it now lives: the helper. They
# TOUCH NO FORGE — `gh`/`glab` are doubled by stubs on the PATH which RECORD THEIR ARGUMENTS to a
# file. What is checked is therefore not "it works" but "the command was called with the host",
# which is the property at stake.

load ../support/refute

setup() {
  SUT="$BATS_TEST_DIRNAME/../../bin/forge-cli.sh"
  [ -x "$SUT" ]
  STUBS="$BATS_TEST_TMPDIR/stubs"; mkdir -p "$STUBS"
  ARGLOG="$BATS_TEST_TMPDIR/args"
  export PATH="$STUBS:$PATH"
}

# A double that logs its arguments and returns whatever we tell it to.
_stub() { # _stub <name> <exit> [stdout]
  cat > "$STUBS/$1" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$ARGLOG"
[[ -n "${3:-}" ]] && printf '%s\n' '${3:-}'
exit ${2}
EOF
  chmod +x "$STUBS/$1"
}

# A PATH without any forge CLI, whatever is installed on this machine.
_bare_path() {
  BARE="$BATS_TEST_TMPDIR/bare"; mkdir -p "$BARE"
  ln -sf "$(command -v bash)" "$BARE/bash"
}

# ─── The host IS qualified: the property eleven sites did not hold ─────────────────────────────

@test "gh: the repository argument carries the HOST, not just OWNER/REPO" {
  _stub gh 0 'master'
  run "$SUT" default-branch --host github --dest-host ghe.example.com --repo acme/widget
  [ "$status" -eq 0 ]
  # THE FORBIDDEN LIE: talking to github.com while pushing to the enterprise instance.
  # `repo view` takes its repository POSITIONALLY, `release view` via `--repo`: what is pinned is the
  # qualified string, not the flag shape — the host must travel, the syntax may vary.
  grep -q "ghe.example.com/acme/widget" "$ARGLOG"
  refute grep -qE "(^| )acme/widget( |$)" "$ARGLOG"
}

@test "gh: the host is qualified EVEN for github.com (no conditional branch)" {
  # An `if [[ $host != github.com ]]` would be one more path never taken, so one more never tested.
  _stub gh 0 'main'
  run "$SUT" default-branch --host github --dest-host github.com --repo acme/widget
  [ "$status" -eq 0 ]
  grep -q "github.com/acme/widget" "$ARGLOG"
}

@test "glab: the host travels through GITLAB_HOST, which covers EVERY verb" {
  # `--repo` also accepts a full URL on the GitLab side, but the variable covers `auth status` too,
  # where `--repo` does not exist. One mechanism for every verb.
  cat > "$STUBS/glab" <<'EOF'
#!/usr/bin/env bash
printf 'GITLAB_HOST=%s\n' "${GITLAB_HOST:-EMPTY}" >> "$ARGLOG_OUT"
exit 0
EOF
  chmod +x "$STUBS/glab"
  run env ARGLOG_OUT="$ARGLOG" "$SUT" auth-ok --host gitlab --dest-host gitlab.internal.lan --repo grp/proj
  grep -q "GITLAB_HOST=gitlab.internal.lan" "$ARGLOG"
}

# ─── auth-ok: on the target host, never on a global state ──────────────────────────────────────

@test "auth-ok: the probe carries --hostname of the DESTINATION" {
  # Bare, `auth status` exits 1 as soon as ANY host has an issue, and exits 0 as soon as ONE host is
  # fine. The two errors are symmetric and both wrong.
  _stub gh 0
  run "$SUT" auth-ok --host github --dest-host ghe.example.com --repo acme/widget
  [ "$status" -eq 0 ]
  grep -q -- "auth status --hostname ghe.example.com" "$ARGLOG"
}

@test "auth-ok: a missing CLI answers 4 — NOT INSTALLED, distinct from logged out" {
  # TWO REASONS TO ANSWER NO, AND THEY NEED DIFFERENT GESTURES. The container installs neither `gh` nor
  # `glab` (`10-packages.sh`), so "absent" is the majority case on a fresh machine — and telling
  # that operator to run `gh auth login` sends them looking for a setting on a binary they do not
  # have. The PATH below holds bash alone: a `glab` installed on this machine is never reached.
  _bare_path
  run env PATH="$BARE" "$SUT" auth-ok --host gitlab --dest-host gitlab.com --repo grp/proj
  [ "$status" -eq 4 ]
}

@test "auth-ok: a CLI present but logged out answers 1 — 'log in', not 'install'" {
  _stub gh 1
  run "$SUT" auth-ok --host github --dest-host github.com --repo acme/widget
  [ "$status" -eq 1 ]
}

@test "auth-ok: logged out is a plain non-zero, and quiet — the CALLER says the gesture" {
  # The callers refuse on any non-zero (the CLI is required: it carries the push credential and
  # the identity) and name the gesture themselves: 4 = install it, anything else = log in.
  _stub gh 1
  run "$SUT" auth-ok --host github --dest-host github.com --repo acme/widget
  [ "$status" -ne 0 ]
  [ "$status" -lt 10 ]
  [ -z "$output" ]
}

# ─── repo-exists: THREE states, not two ────────────────────────────────────────────────────────

@test "repo-exists: a 404 -> 1 (absent)" {
  _stub gh 1 'GraphQL: Could not resolve to a Repository with the name'
  run "$SUT" repo-exists --host github --dest-host github.com --repo acme/absent
  [ "$status" -eq 1 ]
}

@test "repo-exists: any other error -> 2 (UNDECIDABLE), never 'absent'" {
  # `gh repo view` exits non-zero for "absent" AND for "private, not allowed to see it". Conflated,
  # somebody else's private repository made us proceed to a creation that failed with "name already
  # exists" — a message that teaches nobody anything.
  _stub gh 1 'HTTP 401: Bad credentials'
  run "$SUT" repo-exists --host github --dest-host github.com --repo acme/widget
  [ "$status" -eq 2 ]
}

@test "repo-exists: present -> 0" {
  _stub gh 0 '{"name":"widget"}'
  run "$SUT" repo-exists --host github --dest-host github.com --repo acme/widget
  [ "$status" -eq 0 ]
}

# ─── whoami: the account the CLI is logged into, on THIS host ─────────────────────────────────

# ⚖ capitaine, 2026-10-05 : l'adresse suit les réglages du compte, LCARS ne choisit pas.
# gh_account <visibility of the primary address> [rc of user/emails]: `gh api user` and
# `gh api user/emails` answer apart. A name with a space (the real case) — `_stub` cannot carry one.
gh_account() {
  cat > "$STUBS/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$ARGLOG"
case "\$*" in
  *user/emails*) [[ "${2:-0}" == 0 ]] || { echo 'HTTP 404: Not Found (user:email scope)'; exit 1; }
                 echo '[{"email":"other@x.org","primary":false,"visibility":"public"},{"email":"lordzurp@example.com","primary":true,"verified":true,"visibility":$1}]' ;;
  *) echo '{"login":"lordzurp","id":649210,"name":"Ti nicO"}' ;;
esac
EOF
  chmod +x "$STUBS/gh"
}

@test "whoami github, primary address PUBLIC on the account: that address, asked on the destination's host" {
  gh_account '"public"'
  run "$SUT" whoami --host github --dest-host ghe.example.com --repo -/-
  [ "$status" -eq 0 ]
  [[ "$output" == $'lordzurp\t649210\tTi nicO\tlordzurp@example.com\tgithub:primary-public' ]]
  grep -q -- '--hostname ghe.example.com user/emails' "$ARGLOG"
}

@test "whoami github, address kept PRIVATE on the account: the noreply address of that host" {
  gh_account '"private"'
  run "$SUT" whoami --host github --dest-host ghe.example.com --repo -/-
  [ "$status" -eq 0 ]
  [[ "$output" == $'lordzurp\t649210\tTi nicO\t649210+lordzurp@users.noreply.ghe.example.com\tgithub:noreply' ]]
  gh_account null
  run "$SUT" whoami --host github --dest-host github.com --repo -/-
  [[ "$output" == *$'\t649210+lordzurp@users.noreply.github.com\tgithub:noreply' ]]
}

@test "whoami github without the user:email scope: exit 4, the gesture named, nothing on stdout" {
  gh_account '"public"' 1
  run bash -c "'$SUT' whoami --host github --dest-host github.com --repo -/- 2>&1 >/dev/null"
  [ "$status" -eq 4 ]
  [[ "$output" == *"gh auth refresh -h github.com -s user:email"* ]]
  run bash -c "'$SUT' whoami --host github --dest-host github.com --repo -/- 2>/dev/null"
  [ -z "$output" ]
}

@test "whoami gitlab: the commit email the user chose, else the public one, else the noreply" {
  _stub glab 0 '{"username":"zurp","id":42,"name":null,"commit_email":"commits@example.com","public_email":"pub@example.com"}'
  run "$SUT" whoami --host gitlab --dest-host gitlab.com --repo -/-
  [ "$status" -eq 0 ]
  [[ "$output" == $'zurp\t42\t\tcommits@example.com\tgitlab:commit_email' ]]
  _stub glab 0 '{"username":"zurp","id":42,"name":"Z","commit_email":"","public_email":"pub@example.com"}'
  run "$SUT" whoami --host gitlab --dest-host gitlab.com --repo -/-
  [[ "$output" == $'zurp\t42\tZ\tpub@example.com\tgitlab:public_email' ]]
  _stub glab 0 '{"username":"zurp","id":42,"name":"Z"}'
  run "$SUT" whoami --host gitlab --dest-host gitlab.example.org:8443 --repo -/-
  [[ "$output" == $'zurp\t42\tZ\t42-zurp@users.noreply.gitlab.example.org\tgitlab:noreply' ]]
}

@test "whoami: the CLI fails or answers without login/id -> 3, nothing printed on stdout" {
  _stub gh 1 'HTTP 401: Bad credentials'
  run bash -c "'$SUT' whoami --host github --dest-host github.com --repo -/- 2>/dev/null"
  [ "$status" -eq 3 ]
  [ -z "$output" ]
  _stub gh 0 '{"message":"ok"}'
  run bash -c "'$SUT' whoami --host github --dest-host github.com --repo -/- 2>/dev/null"
  [ "$status" -eq 3 ]
  [ -z "$output" ]
}

# ─── usage refusals ────────────────────────────────────────────────────────────────────────────

@test "an unknown --host is refused, and both valid ones are named" {
  run "$SUT" auth-ok --host bitbucket --dest-host x --repo a/b
  [ "$status" -eq 1 ]
  [[ "$output" == *"github|gitlab"* ]]
}

@test "an unknown verb is refused, and the valid ones are named" {
  run "$SUT" fusionne --host github --repo a/b
  [ "$status" -eq 1 ]
  [[ "$output" == *"default-branch"* ]]
  [[ "$output" == *"release-create"* ]]
  [[ "$output" != *"request-"* ]]
}

# ─── The release of a tagged publication: on an EXISTING tag, absent ≠ failed ────────────────

@test "release-find: found (0 + url), ABSENT (1), FAILED (3) are three answers" {
  _stub gh 0 'https://ghe.example.com/acme/widget/releases/tag/v1'
  run "$SUT" release-find --host github --dest-host ghe.example.com --repo acme/widget --tag v1
  [ "$status" -eq 0 ]
  [[ "$output" == *"/releases/tag/v1"* ]]
  grep -q "release view v1 --repo ghe.example.com/acme/widget" "$ARGLOG"

  _stub gh 1 'release not found'
  run "$SUT" release-find --host github --dest-host ghe.example.com --repo acme/widget --tag v1
  [ "$status" -eq 1 ]

  _stub gh 1 'HTTP 502: bad gateway'
  run "$SUT" release-find --host github --dest-host ghe.example.com --repo acme/widget --tag v1
  [ "$status" -eq 3 ]
}

@test "release-create gh: on the EXISTING tag only (--verify-tag), host-qualified, notes from the file" {
  printf 'notes\n' > "$BATS_TEST_TMPDIR/notes"
  _stub gh 0 'https://ghe.example.com/acme/widget/releases/tag/v1'
  run "$SUT" release-create --host github --dest-host ghe.example.com --repo acme/widget \
      --tag v1 --title "v1 — t" --notes-file "$BATS_TEST_TMPDIR/notes"
  [ "$status" -eq 0 ]
  grep -q -- "release create v1 --repo ghe.example.com/acme/widget --verify-tag --title v1 — t --notes-file $BATS_TEST_TMPDIR/notes" "$ARGLOG"
  _stub gh 1 'tag v1 not found'
  run "$SUT" release-create --host github --dest-host ghe.example.com --repo acme/widget \
      --tag v1 --title t --notes-file "$BATS_TEST_TMPDIR/notes"
  [ "$status" -eq 3 ]
}

@test "release-create glab: the tag is asked for FIRST — absent, no release (glab would create the tag)" {
  printf 'notes\n' > "$BATS_TEST_TMPDIR/notes"
  _stub glab 1 '404 Not Found'
  run "$SUT" release-create --host gitlab --dest-host gl.example.org --repo acme/widget \
      --tag v1 --title t --notes-file "$BATS_TEST_TMPDIR/notes"
  [ "$status" -eq 3 ]
  [[ "$output" == *"ABSENT"* ]]
  grep -q "^api projects/acme%2Fwidget/repository/tags/v1" "$ARGLOG"
  refute grep -q "^release create" "$ARGLOG"

  _stub glab 0 'https://gl.example.org/acme/widget/-/releases/v1'
  run "$SUT" release-create --host gitlab --dest-host gl.example.org --repo acme/widget \
      --tag v1 --title t --notes-file "$BATS_TEST_TMPDIR/notes"
  [ "$status" -eq 0 ]
  grep -q "^release create v1 --repo acme/widget --name t --notes-file" "$ARGLOG"
}

@test "release-find glab: absent (404) is 1, a failure is 3" {
  _stub glab 1 '404 Not Found'
  run "$SUT" release-find --host gitlab --dest-host gl.example.org --repo acme/widget --tag v1
  [ "$status" -eq 1 ]
  _stub glab 1 'connection refused'
  run "$SUT" release-find --host gitlab --dest-host gl.example.org --repo acme/widget --tag v1
  [ "$status" -eq 3 ]
}

@test "release-create: without a readable notes file, refused before any CLI call" {
  _stub gh 0
  run "$SUT" release-create --host github --repo acme/widget --tag v1 --title t --notes-file /nope
  [ "$status" -eq 1 ]
  [ ! -s "$ARGLOG" ]
}

@test "release-url: the web page to create it by hand (Tier 2), host-qualified, no CLI" {
  run "$SUT" release-url --host gitlab --dest-host gl.example.org --repo acme/widget --tag v1
  [ "$status" -eq 0 ]
  [ "$output" = "https://gl.example.org/acme/widget/-/releases/new?tag_name=v1" ]
}

# ─── pr-find / pr-create: the pair (head repository, branch), never the branch alone ───────────

_gl_stub() { # glab: the project id, then the merge requests of the branch
  cat > "$STUBS/glab" <<EOF
#!/usr/bin/env bash
printf 'GITLAB_HOST=%s %s\n' "\${GITLAB_HOST:-EMPTY}" "\$*" >> "$ARGLOG"
case "\$*" in
  *merge_requests*) printf '%s\n' '$1' ;;
  "api projects/"*) printf '{"id": 7}\n' ;;
esac
EOF
  chmod +x "$STUBS/glab"
}

@test "pr-find gh: host-qualified, and only OUR branch: a fork's PR of the same branch name is absent" {
  _stub gh 0 '[{"url":"https://x/pull/9","isCrossRepository":true,"headRepositoryOwner":{"login":"autre"}}]'
  run "$SUT" pr-find --host github --dest-host ghe.example.com --repo acme/widget --head b --base main
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  grep -q "pr list --repo ghe.example.com/acme/widget --head b --base main --state open" "$ARGLOG"
}

@test "pr-find gh: the PR of the same repository, by its url" {
  _stub gh 0 '[{"url":"https://x/pull/9","isCrossRepository":true,"headRepositoryOwner":{"login":"autre"}},{"url":"https://x/pull/3","isCrossRepository":false,"headRepositoryOwner":{"login":"acme"}}]'
  run "$SUT" pr-find --host github --repo acme/widget --head b --base main
  [ "$status" -eq 0 ]
  [ "$output" = "https://x/pull/3" ]
}

@test "pr-find gh: --head-repo takes the PR of THAT fork, whatever the case of its owner" {
  _stub gh 0 '[{"url":"https://x/pull/3","isCrossRepository":false,"headRepositoryOwner":{"login":"acme"}},{"url":"https://x/pull/9","isCrossRepository":true,"headRepositoryOwner":{"login":"Moi"}}]'
  run "$SUT" pr-find --host github --repo acme/widget --head b --base main --head-repo moi/widget
  [ "$status" -eq 0 ]
  [ "$output" = "https://x/pull/9" ]
}

@test "pr-find gh: a CLI that fails is 3, not « absent » — the caller would create" {
  _stub gh 1
  run "$SUT" pr-find --host github --repo acme/widget --head b --base main
  [ "$status" -eq 3 ]
  [[ "$output" == *"gh pr list a ECHOUE"* ]]
}

@test "pr-find gh: an unreadable answer is 3, not « absent »" {
  _stub gh 0 'pas du json'
  run "$SUT" pr-find --host github --repo acme/widget --head b --base main
  [ "$status" -eq 3 ]
}

@test "pr-find glab: filtered by the head project's id, the names encoded, the host through GITLAB_HOST" {
  _gl_stub '[{"web_url":"https://g/mr/9","source_project_id":8},{"web_url":"https://g/mr/3","source_project_id":7}]'
  run "$SUT" pr-find --host gitlab --dest-host gl.example.org --repo grp/sous/proj --head fix/a#b --base main --head-repo moi/proj
  [ "$status" -eq 0 ]
  [ "$output" = "https://g/mr/3" ]
  grep -q "^GITLAB_HOST=gl.example.org api projects/moi%2Fproj$" "$ARGLOG"
  grep -q "^GITLAB_HOST=gl.example.org api projects/grp%2Fsous%2Fproj/merge_requests?state=opened&source_branch=fix%2Fa%23b&target_branch=main&per_page=100$" "$ARGLOG"
}

@test "pr-find glab: absent is 1, a CLI that fails is 3" {
  _gl_stub '[{"web_url":"https://g/mr/9","source_project_id":8}]'
  run "$SUT" pr-find --host gitlab --repo grp/proj --head b --base main
  [ "$status" -eq 1 ]
  _stub glab 1
  run "$SUT" pr-find --host gitlab --repo grp/proj --head b --base main
  [ "$status" -eq 3 ]
}

@test "pr-find: --head and --base are required" {
  _stub gh 0 '[]'
  run "$SUT" pr-find --host github --repo acme/widget --head b
  [ "$status" -eq 1 ]
  [ ! -e "$ARGLOG" ]
}

@test "pr-create gh: to the base, from the branch, with the body as a FILE ; prints the url" {
  printf 'corps\n' > "$BATS_TEST_TMPDIR/body"
  _stub gh 0 'https://ghe.example.com/acme/widget/pull/4'
  run "$SUT" pr-create --host github --dest-host ghe.example.com --repo acme/widget --head b --base main --title "Un titre" --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 0 ]
  [ "$output" = "https://ghe.example.com/acme/widget/pull/4" ]
  grep -qF "pr create --repo ghe.example.com/acme/widget --base main --head b --title Un titre --body-file $BATS_TEST_TMPDIR/body" "$ARGLOG"
}

@test "pr-create gh: from a fork, the head is owner:branch" {
  printf 'corps\n' > "$BATS_TEST_TMPDIR/body"
  _stub gh 0 'https://github.com/acme/widget/pull/4'
  run "$SUT" pr-create --host github --repo acme/widget --head b --base main --head-repo moi/widget --title T --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 0 ]
  grep -qF -- "--head moi:b " "$ARGLOG"
}

# Measured on glab 1.53: `glab mr create --repo` dies outside a git repository, and a worker has none.
_gl_create_stub() {
  cat > "$STUBS/glab" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do printf '[%s]\n' "\$a" >> "$ARGLOG"; done
printf 'GITLAB_HOST=%s\n' "\${GITLAB_HOST:-EMPTY}" >> "$ARGLOG"
[[ "\$*" == *"--method POST"* ]] && { printf '%s\n' '{"iid": 4, "web_url": "https://gl.example.org/grp/proj/-/merge_requests/4"}'; exit 0; }
printf '{"id": 7}\n'
EOF
  chmod +x "$STUBS/glab"
}

@test "pr-create glab: posted on the head project, the target by id, the description read from the FILE ; prints the url" {
  printf '# corps\n\nsuite\n' > "$BATS_TEST_TMPDIR/body"
  _gl_create_stub
  run "$SUT" pr-create --host gitlab --dest-host gl.example.org --repo grp/proj --head b --base main --head-repo moi/proj --title "Un titre" --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 0 ]
  [ "$output" = "https://gl.example.org/grp/proj/-/merge_requests/4" ]
  grep -qx '\[projects/grp%2Fproj\]' "$ARGLOG"
  grep -qx '\[projects/moi%2Fproj/merge_requests\]' "$ARGLOG"
  grep -qx '\[source_branch=b\]' "$ARGLOG"
  grep -qx '\[target_branch=main\]' "$ARGLOG"
  grep -qx '\[target_project_id=7\]' "$ARGLOG"
  grep -qx '\[title=Un titre\]' "$ARGLOG"
  grep -qxF "[description=@$BATS_TEST_TMPDIR/body]" "$ARGLOG"
  grep -qx 'GITLAB_HOST=gl.example.org' "$ARGLOG"
  # neither of the two CLI gestures that need a git repository
  refute grep -qx '\[mr\]' "$ARGLOG"
}

@test "pr-create glab: without --head-repo, posted on the target itself" {
  printf 'corps\n' > "$BATS_TEST_TMPDIR/body"
  _gl_create_stub
  run "$SUT" pr-create --host gitlab --repo grp/proj --head b --base main --title T --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 0 ]
  grep -qx '\[projects/grp%2Fproj/merge_requests\]' "$ARGLOG"
}

@test "pr-create glab: a failed post is 3 with its cause ; an answer without url is 3" {
  printf 'corps\n' > "$BATS_TEST_TMPDIR/body"
  cat > "$STUBS/glab" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == *"--method POST"* ]] && { echo "glab: 409 another open merge request exists" >&2; exit 1; }
printf '{"id": 7}\n'
EOF
  chmod +x "$STUBS/glab"
  run "$SUT" pr-create --host gitlab --repo grp/proj --head b --base main --title T --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 3 ]
  [[ "$output" == *"409 another open merge request"* ]]
  cat > "$STUBS/glab" <<'EOF'
#!/usr/bin/env bash
printf '{"id": 7}\n'
EOF
  chmod +x "$STUBS/glab"
  run "$SUT" pr-create --host gitlab --repo grp/proj --head b --base main --title T --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 3 ]
}

@test "pr-create: a CLI that fails is 3 ; one that gives no url is 3 ; the options are required" {
  printf 'corps\n' > "$BATS_TEST_TMPDIR/body"
  _stub gh 1
  run "$SUT" pr-create --host github --repo acme/widget --head b --base main --title T --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 3 ]
  [[ "$output" == *"gh pr create a ECHOUE"* ]]
  _stub gh 0 'pas une url'
  run "$SUT" pr-create --host github --repo acme/widget --head b --base main --title T --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 3 ]
  run "$SUT" pr-create --host github --repo acme/widget --head b --base main --title T --body-file "$BATS_TEST_TMPDIR/absent"
  [ "$status" -eq 1 ]
}

# ─── The verbs of a contribution to a third party ──────────────────────────────────────────────
#
# These create public objects under the captain's name: nothing here reaches a forge. The JSON shapes
# and the stderr of a 404 are those measured with the real gh 2.46 and glab 1.53 over a simulated forge.

# A double answering per call, first matching route wins, an unknown call fails loudly. It records the
# host, the arguments, what its stdin is, and the body handed to --input (deleted once the verb returns).
_forge() { # _forge <cli>
  ROUTES="$BATS_TEST_TMPDIR/routes"; INPUT="$BATS_TEST_TMPDIR/input.json"; STDINLOG="$BATS_TEST_TMPDIR/stdin"
  : > "$ROUTES"
  cat > "$STUBS/$1" <<EOF
#!/usr/bin/env bash
printf 'GITLAB_HOST=%s %s\n' "\${GITLAB_HOST:-none}" "\$*" >> "$ARGLOG"
readlink /proc/self/fd/0 >> "$STDINLOG" 2>/dev/null || echo closed >> "$STDINLOG"
prev=""; for a in "\$@"; do [[ "\$prev" == --input ]] && cp "\$a" "$INPUT"; prev="\$a"; done
while IFS=\$'\x1f' read -r glob rc out err; do
  case "\$*" in
    \$glob) [[ -z "\$out" ]] || printf '%s\n' "\$out"
           [[ -z "\$err" ]] || printf '%s\n' "\$err" >&2
           exit "\$rc" ;;
  esac
done < "$ROUTES"
echo "route inconnue: \$*" >&2
exit 99
EOF
  chmod +x "$STUBS/$1"
}
_route() { printf '%s\x1f%s\x1f%s\x1f%s\n' "$1" "$2" "${3:-}" "${4:-}" >> "$ROUTES"; } # _route <glob> <rc> [stdout] [stderr]

GH_404='gh: Not Found (HTTP 404)'
GL_404='glab: 404 Not found (HTTP 404)'

# ── fork-of ──

_gh_network() {
  _forge gh
  _route '*repos/tiers/widget' 0 '{"id":1,"full_name":"tiers/widget"}'
  _route '*repos/moi/parent' 0 '{"id":2,"fork":true,"parent":{"id":1},"source":{"id":1}}'
  _route '*repos/moi/deep' 0 '{"id":3,"fork":true,"parent":{"id":40},"source":{"id":1}}'
  _route '*repos/moi/mid' 0 '{"id":6,"fork":true,"parent":{"id":1},"source":{"id":60}}'
  _route '*repos/moi/grand' 0 '{"id":7,"fork":true,"parent":{"id":40,"full_name":"inter/widget"},"source":{"id":60}}'
  _route '*repos/inter/widget' 0 '{"id":40,"fork":true,"parent":{"id":1,"full_name":"tiers/widget"},"source":{"id":60}}'
  _route '*repos/moi/cut' 0 '{"id":8,"fork":true,"parent":{"id":41,"full_name":"inter/prive"},"source":{"id":60}}'
  _route '*repos/inter/prive' 1 '{"message":"Not Found"}' "$GH_404"
  _route '*repos/moi/ring' 0 '{"id":9,"fork":true,"parent":{"id":9,"full_name":"moi/ring"},"source":{"id":60}}'
  _route '*repos/moi/orphan' 0 '{"id":10,"fork":true}'
  _route '*repos/moi/nameless' 0 '{"id":11,"fork":true,"parent":{"id":42},"source":{"id":60}}'
  _route '*repos/moi/alone' 0 '{"id":4,"fork":false}'
  _route '*repos/moi/widget' 0 '{"id":5,"full_name":"moi/widget","fork":true,"parent":{"id":50,"full_name":"autre/widget"},"source":{"id":50,"full_name":"autre/widget"}}'
  _route '*repos/autre/widget' 0 '{"id":50,"full_name":"autre/widget","fork":false}'
  _route '*repos/moi/secret' 1 '{"message":"Not Found"}' "$GH_404"
  _route '*repos/moi/down' 1 '' 'gh: Bad Gateway (HTTP 502)'
  _route '*repos/moi/garbled' 0 'pas du json'
  _route '*repos/moi/noid' 0 '{"parent":{"id":1}}'
}

@test "fork-of gh: a fork of the target, directly, by the root of its network or by its chain of parents, is 0" {
  _gh_network
  run "$SUT" fork-of --host github --repo moi/grand --target tiers/widget
  [ "$status" -eq 0 ]
  grep -qF -- "api --hostname github.com repos/inter/widget" "$ARGLOG"
  run "$SUT" fork-of --host github --repo moi/parent --target tiers/widget
  [ "$status" -eq 0 ]
  run "$SUT" fork-of --host github --repo moi/deep --target tiers/widget
  [ "$status" -eq 0 ]
  run "$SUT" fork-of --host github --repo moi/mid --target tiers/widget
  [ "$status" -eq 0 ]
}

@test "fork-of gh: not a fork, or a HOMONYM outside the network, or the target itself, is 1" {
  _gh_network
  run "$SUT" fork-of --host github --repo moi/alone --target tiers/widget
  [ "$status" -eq 1 ]
  run "$SUT" fork-of --host github --repo moi/widget --target tiers/widget
  [ "$status" -eq 1 ]
  run "$SUT" fork-of --host github --repo tiers/widget --target tiers/widget
  [ "$status" -eq 1 ]
}

@test "fork-of gh: cannot read is 3, never « not a fork » — a 404, a failure, an unreadable answer, either side, anywhere along the chain" {
  _gh_network
  for repo in moi/secret moi/down moi/garbled moi/noid moi/cut moi/ring moi/orphan moi/nameless; do
    run "$SUT" fork-of --host github --repo "$repo" --target tiers/widget
    [ "$status" -eq 3 ]
  done
  run "$SUT" fork-of --host github --repo moi/parent --target moi/down
  [ "$status" -eq 3 ]
}

_gl_network() {
  _forge glab
  _route '*projects/tiers%2Fwidget' 0 '{"id":1,"path_with_namespace":"tiers/widget"}'
  _route '*projects/moi%2Fparent' 0 '{"id":2,"forked_from_project":{"id":1}}'
  _route '*projects/moi%2Fdeep' 0 '{"id":3,"forked_from_project":{"id":40}}'
  _route '*projects/40' 0 '{"id":40,"forked_from_project":{"id":1}}'
  _route '*projects/moi%2Falone' 0 '{"id":4}'
  _route '*projects/moi%2Fwidget' 0 '{"id":5,"path_with_namespace":"moi/widget","forked_from_project":{"id":50,"path_with_namespace":"autre/widget"}}'
  _route '*projects/50' 0 '{"id":50}'
  _route '*projects/moi%2Fsecret' 1 '{"message":"404 Project Not Found"}' "$GL_404"
  _route '*projects/moi%2Fdown' 1 '' 'glab: 502 Bad Gateway (HTTP 502)'
  _route '*projects/moi%2Fgarbled' 0 'pas du json'
  _route '*projects/moi%2Fbroken' 0 '{"id":6,"forked_from_project":{"id":41}}'
  _route '*projects/41' 1 '' 'glab: 502 Bad Gateway (HTTP 502)'
  _route '*projects/moi%2Fring' 0 '{"id":7,"forked_from_project":{"id":42}}'
  _route '*projects/42' 0 '{"id":42,"forked_from_project":{"id":42}}'
}

@test "fork-of glab: a fork of the target, directly or by its chain of parents, is 0" {
  _gl_network
  run "$SUT" fork-of --host gitlab --repo moi/parent --target tiers/widget
  [ "$status" -eq 0 ]
  run "$SUT" fork-of --host gitlab --repo moi/deep --target tiers/widget
  [ "$status" -eq 0 ]
}

@test "fork-of glab: not a fork, or a HOMONYM outside the network, or the target itself, is 1" {
  _gl_network
  run "$SUT" fork-of --host gitlab --repo moi/alone --target tiers/widget
  [ "$status" -eq 1 ]
  run "$SUT" fork-of --host gitlab --repo moi/widget --target tiers/widget
  [ "$status" -eq 1 ]
  run "$SUT" fork-of --host gitlab --repo tiers/widget --target tiers/widget
  [ "$status" -eq 1 ]
}

@test "fork-of glab: cannot read is 3, never « not a fork » — anywhere along the chain, a chain that never ends included" {
  _gl_network
  for repo in moi/secret moi/down moi/garbled moi/broken moi/ring; do
    run "$SUT" fork-of --host gitlab --repo "$repo" --target tiers/widget
    [ "$status" -eq 3 ]
  done
  run "$SUT" fork-of --host gitlab --repo moi/parent --target moi/down
  [ "$status" -eq 3 ]
}

# ── what is not an answer does not read as « no » or « absent » ──

@test "fork-of, branch-state, pr-view: a usage refused is 64, never their 1 — and no call, both forges" {
  local host
  _forge gh; _forge glab
  for host in github gitlab; do
    run "$SUT" fork-of --host "$host" --repo moi/parent
    [ "$status" -eq 64 ]
    run "$SUT" branch-state --host "$host" --repo tiers/widget
    [ "$status" -eq 64 ]
    run "$SUT" pr-view --host "$host" --repo tiers/widget --number 'https://x/pull/4'
    [ "$status" -eq 64 ]
    run "$SUT" pr-view --host "$host" --repo tiers/widget
    [ "$status" -eq 64 ]
    run "$SUT" fork-of --host "$host" --target tiers/widget
    [ "$status" -eq 64 ]
    run "$SUT" fork-of --host "$host" --repo moi/parent --target tiers/widget --inconnue x
    [ "$status" -eq 64 ]
    run "$SUT" branch-state --host "$host" --repo tiers/widget --branch
    [ "$status" -eq 64 ]
  done
  run "$SUT" pr-view --host bitbucket --repo tiers/widget --number 4
  [ "$status" -eq 64 ]
  [ ! -e "$ARGLOG" ]
}

@test "every new verb: its CLI not installed is 3, a failure — not the 1 of « no » or « absent » — both forges" {
  _proof_dir
  _bare_path
  local host v
  for host in github gitlab; do
    for v in "fork-of --repo moi/widget --target tiers/widget" "fork-create --repo tiers/widget" \
             "branch-state --repo tiers/widget --branch main" "branch-rules --repo tiers/widget --branch main" \
             "proof-publish --repo tiers/widget --dir $PROOF --title T" \
             "pr-view --repo tiers/widget --number 4" "rights --repo tiers/widget"; do
      # shellcheck disable=SC2086
      run env PATH="$BARE" "$SUT" ${v%% *} --host "$host" ${v#* }
      [ "$status" -eq 3 ]
      [[ "$output" == *"absent"* ]]
    done
  done
  run env PATH="$BARE" "$SUT" fork-link --host gitlab --repo moi/copie --target tiers/widget
  [ "$status" -eq 3 ]
}

# ── fork-create / fork-link ──

@test "fork-create gh: posted on the target, the chosen name sent, the full name printed, nothing cloned" {
  _forge gh
  _route '*repos/tiers/widget/forks*' 0 '{"id":9,"full_name":"moi/mon-nom"}'
  run "$SUT" fork-create --host github --repo tiers/widget --fork-name mon-nom
  [ "$status" -eq 0 ]
  [ "$output" = "moi/mon-nom" ]
  grep -qF -- "api --hostname github.com repos/tiers/widget/forks --method POST --raw-field name=mon-nom" "$ARGLOG"
  refute grep -qE 'clone|repo fork|organization' "$ARGLOG"
}

@test "fork-create gh: without a name none is sent ; the name printed is the forge's, not the one asked ; an organization is sent" {
  _forge gh
  _route '*repos/tiers/widget/forks*' 0 '{"full_name":"moi/widget-1"}'
  run "$SUT" fork-create --host github --repo tiers/widget
  [ "$status" -eq 0 ]
  [ "$output" = "moi/widget-1" ]
  refute grep -q 'name=' "$ARGLOG"
  run "$SUT" fork-create --host github --repo tiers/widget --fork-name autre --namespace mon-org
  [ "$output" = "moi/widget-1" ]
  grep -qF -- "--raw-field organization=mon-org" "$ARGLOG"
}

@test "fork-create glab: posted on the target, name AND path chosen, the full name printed, nothing cloned" {
  _forge glab
  _route '*projects/grp%2Fsous%2Fproj/fork*' 0 '{"id":9,"path_with_namespace":"moi/mon-nom"}'
  run "$SUT" fork-create --host gitlab --repo grp/sous/proj --fork-name mon-nom --namespace moi
  [ "$status" -eq 0 ]
  [ "$output" = "moi/mon-nom" ]
  grep -qF -- "api projects/grp%2Fsous%2Fproj/fork --method POST --raw-field name=mon-nom --raw-field path=mon-nom --raw-field namespace_path=moi" "$ARGLOG"
  refute grep -qE 'clone|repo fork' "$ARGLOG"
}

@test "fork-create: the name taken is a failure with its cause ; an answer without a name is 3 — both forges" {
  _forge glab
  _route '*fork*' 1 '{"message":"has already been taken"}' 'glab: 409 Project namespace name has already been taken (HTTP 409)'
  run "$SUT" fork-create --host gitlab --repo grp/proj
  [ "$status" -eq 3 ]
  [[ "$output" == *"already been taken"* ]]
  _forge glab
  _route '*fork*' 0 '{"id":9}'
  run "$SUT" fork-create --host gitlab --repo grp/proj
  [ "$status" -eq 3 ]
  _forge gh
  _route '*forks*' 1 '' 'gh: Forbidden (HTTP 403)'
  run "$SUT" fork-create --host github --repo tiers/widget
  [ "$status" -eq 3 ]
  [[ "$output" == *"HTTP 403"* ]]
  _forge gh
  _route '*forks*' 0 '{"id":9}'
  run "$SUT" fork-create --host github --repo tiers/widget
  [ "$status" -eq 3 ]
}

@test "fork-link glab: the existing copy is linked to the target's id, by POST on the copy" {
  _forge glab
  _route '*projects/moi%2Fcopie/fork/7*' 0 '{"id":8}'
  _route '*projects/grp%2Fproj' 0 '{"id":7}'
  run "$SUT" fork-link --host gitlab --repo moi/copie --target grp/proj
  [ "$status" -eq 0 ]
  [ "$output" = "moi/copie" ]
  grep -qF -- "api projects/moi%2Fcopie/fork/7 --method POST" "$ARGLOG"
}

@test "fork-link glab: a target unreadable is 3 with nothing posted ; a refusal is 3" {
  _forge glab
  _route '*projects/grp%2Fproj' 1 '' "$GL_404"
  run "$SUT" fork-link --host gitlab --repo moi/copie --target grp/proj
  [ "$status" -eq 3 ]
  refute grep -q -- '--method POST' "$ARGLOG"
  _forge glab
  _route '*projects/grp%2Fproj' 0 '{"id":7}'
  _route '*/fork/7*' 1 '' 'glab: 409 Project already forked (HTTP 409)'
  run "$SUT" fork-link --host gitlab --repo moi/copie --target grp/proj
  [ "$status" -eq 3 ]
  [[ "$output" == *"already forked"* ]]
}

@test "fork-link gh: NOT AVAILABLE, exit 5 of its own, and no call: GitHub cannot convert a repository" {
  _forge gh
  run "$SUT" fork-link --host github --repo moi/copie --target tiers/widget
  [ "$status" -eq 5 ]
  [[ "$output" == *"NON DISPONIBLE"* ]]
  [ ! -e "$ARGLOG" ]
}

# ── branch-state ──

SHA_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

_gh_branches() {
  _forge gh
  _route '*repos/tiers/widget/branches/main' 0 "{\"name\":\"main\",\"protected\":true,\"commit\":{\"sha\":\"$SHA_A\"}}"
  _route '*repos/tiers/widget/branches/fix%2Fa%23b' 0 "{\"name\":\"fix/a#b\",\"protected\":false,\"commit\":{\"sha\":\"$SHA_A\"}}"
  _route '*repos/tiers/widget/branches/absente' 1 '{"message":"Branch not found"}' 'gh: Branch not found (HTTP 404)'
  _route '*repos/tiers/widget/branches/down' 1 '' 'gh: Bad Gateway (HTTP 502)'
  _route '*repos/tiers/widget/branches/sans-garde' 0 "{\"name\":\"sans-garde\",\"commit\":{\"sha\":\"$SHA_A\"}}"
  _route '*repos/tiers/widget/branches/sans-tete' 0 '{"name":"sans-tete","protected":false,"commit":{}}'
  _route '*repos/tiers/widget/branches/tete-vide' 0 '{"name":"tete-vide","protected":false,"commit":{"sha":""}}'
  _route '*repos/tiers/widget' 0 '{"id":1,"default_branch":"main"}'
  _route '*repos/tiers/absent*' 1 '{"message":"Not Found"}' "$GH_404"
  _route '*repos/tiers/down*' 1 '' 'gh: Bad Gateway (HTTP 502)'
}

_gl_branches() {
  _forge glab
  _route '*repository/branches/main' 0 "{\"name\":\"main\",\"protected\":true,\"commit\":{\"id\":\"$SHA_A\"}}"
  _route '*repository/branches/fix%2Fa%23b' 0 "{\"name\":\"fix/a#b\",\"protected\":false,\"commit\":{\"id\":\"$SHA_A\"}}"
  _route '*repository/branches/absente' 1 '{"message":"404 Branch Not Found"}' 'glab: 404 Branch Not Found (HTTP 404)'
  _route '*repository/branches/down' 1 '' 'glab: 502 Bad Gateway (HTTP 502)'
  _route '*repository/branches/sans-garde' 0 "{\"name\":\"sans-garde\",\"commit\":{\"id\":\"$SHA_A\"}}"
  _route '*repository/branches/sans-tete' 0 '{"name":"sans-tete","protected":false,"commit":{}}'
  _route '*repository/branches/tete-vide' 0 '{"name":"tete-vide","protected":false,"commit":{"id":""}}'
  _route '*projects/grp%2Fproj' 0 '{"id":7,"default_branch":"main"}'
  _route '*projects/grp%2Fabsent*' 1 '{"message":"404 Project Not Found"}' "$GL_404"
  _route '*projects/grp%2Fdown*' 1 '' 'glab: 502 Bad Gateway (HTTP 502)'
}

@test "branch-state gh: its head, protected or not, default or not, in the stable format ; the name encoded" {
  _gh_branches
  run "$SUT" branch-state --host github --repo tiers/widget --branch main
  [ "$status" -eq 0 ]
  [ "$output" = "head=$SHA_A"$'\n'"protected=true"$'\n'"default=true" ]
  run "$SUT" branch-state --host github --repo tiers/widget --branch 'fix/a#b'
  [ "$status" -eq 0 ]
  [ "$output" = "head=$SHA_A"$'\n'"protected=false"$'\n'"default=false" ]
}

@test "branch-state glab: its head, protected or not, default or not, in the stable format ; the name encoded" {
  _gl_branches
  run "$SUT" branch-state --host gitlab --repo grp/proj --branch main
  [ "$status" -eq 0 ]
  [ "$output" = "head=$SHA_A"$'\n'"protected=true"$'\n'"default=true" ]
  run "$SUT" branch-state --host gitlab --repo grp/proj --branch 'fix/a#b'
  [ "$status" -eq 0 ]
  [ "$output" = "head=$SHA_A"$'\n'"protected=false"$'\n'"default=false" ]
}

@test "branch-state gh: absent is 1 and silent ; a CLI that fails is 3 ; a repository it cannot read is 3, not « absent »" {
  _gh_branches
  run "$SUT" branch-state --host github --repo tiers/widget --branch absente
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  run "$SUT" branch-state --host github --repo tiers/widget --branch down
  [ "$status" -eq 3 ]
  run "$SUT" branch-state --host github --repo tiers/absent --branch main
  [ "$status" -eq 3 ]
  run "$SUT" branch-state --host github --repo tiers/down --branch main
  [ "$status" -eq 3 ]
}

@test "branch-state glab: absent is 1 and silent ; a CLI that fails is 3 ; a repository it cannot read is 3, not « absent »" {
  _gl_branches
  run "$SUT" branch-state --host gitlab --repo grp/proj --branch absente
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  run "$SUT" branch-state --host gitlab --repo grp/proj --branch down
  [ "$status" -eq 3 ]
  run "$SUT" branch-state --host gitlab --repo grp/absent --branch main
  [ "$status" -eq 3 ]
  run "$SUT" branch-state --host gitlab --repo grp/down --branch main
  [ "$status" -eq 3 ]
}

@test "branch-state: a failure naming a branch 404 is a failure — only the forge's own HTTP 404 means absent" {
  _forge gh
  _route '*repos/tiers/widget/branches/404' 1 '' 'Get "https://api.github.com/repos/tiers/widget/branches/404": dial tcp: i/o timeout'
  _route '*repos/tiers/widget' 0 '{"default_branch":"main"}'
  run "$SUT" branch-state --host github --repo tiers/widget --branch 404
  [ "$status" -eq 3 ]
}

@test "branch-state: no « protected » or no head in the answer is 3 — read as false, the caller would push ; both forges" {
  _gh_branches
  for b in sans-garde sans-tete tete-vide; do
    run "$SUT" branch-state --host github --repo tiers/widget --branch "$b"
    [ "$status" -eq 3 ]
  done
  _gl_branches
  for b in sans-garde sans-tete tete-vide; do
    run "$SUT" branch-state --host gitlab --repo grp/proj --branch "$b"
    [ "$status" -eq 3 ]
  done
}

# ── branch-rules ──
# What would protect a branch about to be created: GitHub answers the rules that apply to the name,
# GitLab the protected branches of the project, which forge-cli matches against the name.

_gh_rules() {
  _forge gh
  _route '*repos/tiers/widget/rules/branches/release%2F258\?per_page=100 --paginate' 0 \
    '[{"type":"creation","ruleset_source_type":"Repository","ruleset_source":"tiers/widget","ruleset_id":42},{"type":"update","ruleset_source_type":"Repository","ruleset_source":"tiers/widget","ruleset_id":42}][{"type":"deletion","ruleset_source_type":"Organization","ruleset_source":"tiers","ruleset_id":7}]'
  _route '*repos/tiers/widget/rules/branches/libre\?per_page=100 --paginate' 0 '[]'
  _route '*repos/tiers/widget/rules/branches/sans-type*' 0 '[{"ruleset_id":42}]'
  _route '*repos/tiers/widget/rules/branches/objet*' 0 '{"message":"ok"}'
  _route '*repos/tiers/widget/rules/branches/down*' 1 '' 'gh: Bad Gateway (HTTP 502)'
  _route '*repos/tiers/absent/rules/branches/*' 1 '{"message":"Not Found"}' "$GH_404"
}

_gl_rules() { # the protected branches of grp/proj, over two pages
  _forge glab
  _route '*projects/grp%2Fproj/protected_branches\?per_page=100 --paginate' 0 \
    '[{"id":1,"name":"main"},{"id":2,"name":"release/*","inherited":true}][{"id":3,"name":"*-stable"},{"id":4,"name":"v1.0"}]'
  _route '*projects/grp%2Fsans-nom/protected_branches*' 0 '[{"id":1}]'
  _route '*projects/grp%2Fobjet/protected_branches*' 0 '{"id":1,"name":"main"}'
  _route '*projects/grp%2Fdown/protected_branches*' 1 '' 'glab: 502 Bad Gateway (HTTP 502)'
  _route '*projects/grp%2Fabsent/protected_branches*' 1 '{"message":"404 Project Not Found"}' "$GL_404"
  _route '*projects/grp%2Finterdit/protected_branches*' 1 '{"message":"403 Forbidden"}' 'glab: 403 Forbidden (HTTP 403)'
}

@test "branch-rules gh: each ruleset that applies to the name, named with its rules, every page ; the classic protections said unread" {
  _gh_rules
  run "$SUT" branch-rules --host github --repo tiers/widget --branch release/258
  [ "$status" -eq 0 ]
  [ "$output" = "rule=le ruleset 7 de tiers (Organization) : deletion"$'\n'"rule=le ruleset 42 de tiers/widget (Repository) : creation, update"$'\n'"unread=les protections classiques par motif (branch protection rules)" ]
  # nothing applies: the form GitHub does not expose for a name is still said
  run "$SUT" branch-rules --host github --repo tiers/widget --branch libre
  [ "$status" -eq 0 ]
  [ "$output" = "unread=les protections classiques par motif (branch protection rules)" ]
  grep -q 'api --hostname github.com repos/tiers/widget/rules/branches/libre?per_page=100 --paginate' "$ARGLOG"
  refute grep -q -- '--method' "$ARGLOG"
}

@test "branch-rules glab: GitLab's wildcards matched on the whole name, '*' across '/', the rest literal ; every page" {
  _gl_rules
  local b
  run "$SUT" branch-rules --host gitlab --repo grp/proj --branch release/a/b
  [ "$status" -eq 0 ]
  [ "$output" = "rule=la branche protégée « release/* » (héritée du groupe)" ]
  run "$SUT" branch-rules --host gitlab --repo grp/proj --branch 2-stable
  [ "$status" -eq 0 ]
  [ "$output" = "rule=la branche protégée « *-stable »" ]
  run "$SUT" branch-rules --host gitlab --repo grp/proj --branch main
  [ "$status" -eq 0 ]
  [ "$output" = "rule=la branche protégée « main »" ]
  run "$SUT" branch-rules --host gitlab --repo grp/proj --branch v1.0
  [ "$status" -eq 0 ]
  [ "$output" = "rule=la branche protégée « v1.0 »" ]
  # read, and nothing covers it: no line at all
  for b in mainx xmain release 2-stablex v1x0 v1.00; do
    run "$SUT" branch-rules --host gitlab --repo grp/proj --branch "$b"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
  grep -q 'GITLAB_HOST=gitlab.com api projects/grp%2Fproj/protected_branches?per_page=100 --paginate' "$ARGLOG"
  refute grep -q -- '--method' "$ARGLOG"
}

@test "branch-rules: a read that fails is 3, never « no rule » — a 404, a 403, a 502, an answer without its fields ; both forges" {
  _gh_rules
  local b r
  for b in down sans-type objet; do
    run "$SUT" branch-rules --host github --repo tiers/widget --branch "$b"
    [ "$status" -eq 3 ]
    refute_out '^(rule|unread)=' <<<"$output"
  done
  run "$SUT" branch-rules --host github --repo tiers/absent --branch libre
  [ "$status" -eq 3 ]
  _gl_rules
  for r in sans-nom objet down absent interdit; do
    run "$SUT" branch-rules --host gitlab --repo "grp/$r" --branch main
    [ "$status" -eq 3 ]
    refute_out '^(rule|unread)=' <<<"$output"
  done
  run "$SUT" branch-rules --host github --repo tiers/widget
  [ "$status" -eq 64 ]
  run "$SUT" branch-rules --host gitlab --repo grp/proj --branch
  [ "$status" -eq 64 ]
}

# ── rights ──

# gh answers `--include` with its headers, CRLF and a blank line before the body: a route is one
# line, so a wrapper writes them, and the routed double answers the rest.
_gh_rights() { # _gh_rights [header line, CRLF-terminated]
  _forge gh
  mv "$STUBS/gh" "$STUBS/gh-routes"
  cat > "$STUBS/gh" <<STUB
#!/usr/bin/env bash
if [[ "\$*" == *"--include user" ]]; then
  printf 'GITLAB_HOST=%s %s\n' "\${GITLAB_HOST:-none}" "\$*" >> "$ARGLOG"
  printf 'HTTP/2.0 200 OK\r\n${1:-X-Oauth-Scopes: gist, read:org, repo\r\n}\r\n{"login":"moi","id":5}\n'
  exit 0
fi
exec "$STUBS/gh-routes" "\$@"
STUB
  chmod +x "$STUBS/gh"
  _route '*repos/tiers/widget' 0 '{"id":1,"archived":false,"visibility":"public","has_issues":true,"owner":{"type":"Organization"},"permissions":{"admin":false,"maintain":false,"push":true,"triage":true,"pull":true},"secret_scanning":"token-like"}'
  _route '*repos/tiers/prive' 0 '{"id":3,"archived":false,"visibility":"private","permissions":{"admin":false,"push":false,"pull":true}}'
  _route '*repos/tiers/anonyme' 0 '{"id":2,"archived":false,"visibility":"public"}'
  _route '*repos/tiers/absent' 1 '{"message":"Not Found"}' "$GH_404"
  _route '*repos/tiers/down' 1 '' 'gh: Bad Gateway (HTTP 502)'
}

@test "rights gh: the account's permissions on the repository, named fields only, host-qualified, on one line" {
  _gh_rights
  run "$SUT" rights --host github --dest-host ghe.example.com --repo tiers/widget
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 1 ]
  [ "$(jq -c .permissions <<<"$output")" = '{"admin":false,"maintain":false,"pull":true,"push":true,"triage":true}' ]
  [ "$(jq -r '[.forge, .repo, .archived, .visibility, .owner_type, .has_issues] | map(tostring) | join(" ")' <<<"$output")" = "github tiers/widget false public Organization true" ]
  # the OAuth scopes of gh's token, read on the account
  [ "$(jq -c .scopes <<<"$output")" = '["gist","read:org","repo"]' ]
  # nothing else of the answer: the fields named, no more
  [ "$(jq -r 'keys | join(" ")' <<<"$output")" = "archived forge has_issues owner_type permissions repo scopes visibility" ]
  refute grep -q 'secret_scanning' <<<"$output"
  grep -q -- '--hostname ghe.example.com repos/tiers/widget' "$ARGLOG"
  grep -q -- '--hostname ghe.example.com --include user' "$ARGLOG"
}

@test "rights gh: no scopes stated is null, never presumed ; an answer without permissions, an absent or unreadable repository is 3" {
  _gh_rights 'X-Github-Media-Type: github.v3\r\n'
  run "$SUT" rights --host github --repo tiers/prive
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.scopes, .permissions.maintain, .permissions.push, .has_issues, .owner_type, .visibility]' <<<"$output")" = '[null,null,false,null,null,"private"]' ]
  local r
  for r in anonyme absent down; do
    run "$SUT" rights --host github --repo "tiers/$r"
    [ "$status" -eq 3 ]
  done
}

_gl_rights() {
  _forge glab
  _route '*members/all/5' 0 '{"id":5,"username":"moi","access_level":30}'
  _route '*api user' 0 '{"username":"moi","id":5}'
  _route '*projects/grp%2Fproj' 0 '{"id":7,"archived":false,"visibility":"public","issues_access_level":"enabled","merge_requests_access_level":"enabled","snippets_access_level":"disabled","runners_token":"GR1348941-secret"}'
}

@test "rights glab: the account's effective level (members/all), the project's settings, named fields only — never its runners token" {
  _gl_rights
  run "$SUT" rights --host gitlab --dest-host gl.example.org --repo grp/proj
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 1 ]
  [ "$(jq -r '[.forge, .repo, .access_level, .archived, .visibility, .issues_access_level, .merge_requests_access_level, .snippets_access_level] | map(tostring) | join(" ")' <<<"$output")" = "gitlab grp/proj 30 false public enabled enabled disabled" ]
  [ "$(jq -r 'keys | join(" ")' <<<"$output")" = "access_level archived forge issues_access_level merge_requests_access_level repo snippets_access_level visibility" ]
  refute grep -q 'GR1348941\|runners' <<<"$output"
  grep -q 'GITLAB_HOST=gl.example.org api projects/grp%2Fproj/members/all/5' "$ARGLOG"
}

@test "rights glab: no member is level 0, once the project answered ; a member read that fails, a project unreadable, an account unread are 3" {
  _gl_rights
  : > "$ROUTES"
  _route '*members/all/5' 1 '{"message":"404 Not found"}' "$GL_404"
  _route '*api user' 0 '{"username":"moi","id":5}'
  _route '*projects/grp%2Fproj' 0 '{"id":7,"archived":true,"visibility":"public"}'
  _route '*projects/grp%2Fabsent' 1 '{"message":"404 Project Not Found"}' "$GL_404"
  run "$SUT" rights --host gitlab --repo grp/proj
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.access_level, .archived, .issues_access_level]' <<<"$output")" = '[0,true,null]' ]
  run "$SUT" rights --host gitlab --repo grp/absent
  [ "$status" -eq 3 ]
  : > "$ROUTES"
  _route '*members/all/5' 1 '' 'glab: 502 Bad Gateway (HTTP 502)'
  _route '*api user' 0 '{"username":"moi","id":5}'
  _route '*projects/grp%2Fproj' 0 '{"id":7,"archived":false,"visibility":"public"}'
  run "$SUT" rights --host gitlab --repo grp/proj
  [ "$status" -eq 3 ]
  : > "$ROUTES"
  _route '*api user' 1 '' 'glab: 401 Unauthorized (HTTP 401)'
  _route '*projects/grp%2Fproj' 0 '{"id":7,"archived":false,"visibility":"public"}'
  run "$SUT" rights --host gitlab --repo grp/proj
  [ "$status" -eq 3 ]
}

# ── proof-publish ──

_proof_dir() {
  PROOF="$BATS_TEST_TMPDIR/preuve"; mkdir -p "$PROOF"
  printf '1  a\r\n' > "$PROOF/SHA256SUMS"
  printf 'é\n\n' > "$PROOF/.note cachée.txt"
}

@test "proof-publish gh: a PUBLIC gist, every name and every byte in a JSON body, on the host ; prints its url" {
  _proof_dir
  _forge gh
  _route '*gists*' 0 '{"id":"1","html_url":"https://ghe.example.com/gist/1"}'
  run "$SUT" proof-publish --host github --dest-host ghe.example.com --repo tiers/widget --dir "$PROOF" --title "La preuve"
  [ "$status" -eq 0 ]
  [ "$output" = "https://ghe.example.com/gist/1" ]
  grep -q -- "api --hostname ghe.example.com gists --method POST --input " "$ARGLOG"
  python3 - "$INPUT" <<'EOF'
import json,sys
b=json.load(open(sys.argv[1]))
assert b["public"] is True, b
assert b["description"] == "La preuve", b
assert b["files"] == {"SHA256SUMS":{"content":"1  a\r\n"},".note cachée.txt":{"content":"é\n\n"}}, b
EOF
}

@test "proof-publish glab: a PUBLIC project snippet, every name and every byte in a JSON body ; prints its url" {
  _proof_dir
  _forge glab
  _route '*projects/grp%2Fsous%2Fproj/snippets*' 0 '{"id":1,"web_url":"https://gl.example.org/grp/sous/proj/-/snippets/1"}'
  run "$SUT" proof-publish --host gitlab --dest-host gl.example.org --repo grp/sous/proj --dir "$PROOF" --title "La preuve"
  [ "$status" -eq 0 ]
  [ "$output" = "https://gl.example.org/grp/sous/proj/-/snippets/1" ]
  grep -q -- "^GITLAB_HOST=gl.example.org api projects/grp%2Fsous%2Fproj/snippets --method POST --input " "$ARGLOG"
  python3 - "$INPUT" <<'EOF'
import json,sys
b=json.load(open(sys.argv[1]))
assert b["visibility"] == "public", b
assert b["title"] == "La preuve", b
assert {f["file_path"]:f["content"] for f in b["files"]} == {"SHA256SUMS":"1  a\r\n",".note cachée.txt":"é\n\n"}, b
EOF
}

@test "proof-publish: not multipart, no token, and the body does not outlive the verb — both forges" {
  _proof_dir
  export TMPDIR="$BATS_TEST_TMPDIR/tmp"; mkdir -p "$TMPDIR"
  local host cli
  for host in github gitlab; do
    if [[ "$host" == github ]]; then cli=gh; else cli=glab; fi
    _forge "$cli"
    _route '*' 0 '{"html_url":"https://g/1","web_url":"https://g/1"}'
    run "$SUT" proof-publish --host "$host" --repo grp/proj --dir "$PROOF" --title T
    [ "$status" -eq 0 ]
    [ -z "$(ls -A "$TMPDIR")" ]
    grep -qF -- '--header Content-Type: application/json' "$ARGLOG"
  done
  refute grep -qiE -- '--form|multipart|token|authorization' "$ARGLOG"
  unset TMPDIR
}

@test "proof-publish: a forge's refusal is 3 with its cause ; an answer without url is 3 — both forges" {
  _proof_dir
  _forge gh
  _route '*' 1 '' 'gh: Validation Failed (HTTP 422)'
  run "$SUT" proof-publish --host github --repo tiers/widget --dir "$PROOF" --title T
  [ "$status" -eq 3 ]
  [[ "$output" == *"HTTP 422"* ]]
  _forge gh
  _route '*' 0 '{"id":"1"}'
  run "$SUT" proof-publish --host github --repo tiers/widget --dir "$PROOF" --title T
  [ "$status" -eq 3 ]
  _forge glab
  _route '*' 1 '' 'glab: 400 Bad Request (HTTP 400)'
  run "$SUT" proof-publish --host gitlab --repo grp/proj --dir "$PROOF" --title T
  [ "$status" -eq 3 ]
  [[ "$output" == *"HTTP 400"* ]]
  _forge glab
  _route '*' 0 '{"id":1}'
  run "$SUT" proof-publish --host gitlab --repo grp/proj --dir "$PROOF" --title T
  [ "$status" -eq 3 ]
}

@test "proof-publish: what a forge cannot carry is refused before any call, none dropped in silence — both forges" {
  _forge gh; _forge glab
  for host in github gitlab; do
    _proof_dir; mkdir "$PROOF/sous-dossier"
    run "$SUT" proof-publish --host "$host" --repo grp/proj --dir "$PROOF" --title T
    [ "$status" -eq 1 ]; [[ "$output" == *"sous-dossier"* ]]
    rm -r "$PROOF"

    _proof_dir; printf 'hors du repertoire\n' > "$BATS_TEST_TMPDIR/dehors"; ln -s "$BATS_TEST_TMPDIR/dehors" "$PROOF/lien"
    run "$SUT" proof-publish --host "$host" --repo grp/proj --dir "$PROOF" --title T
    [ "$status" -eq 1 ]; [[ "$output" == *"lien"* ]]
    rm -r "$PROOF"

    _proof_dir; printf '\xff\xfe' > "$PROOF/binaire"
    run "$SUT" proof-publish --host "$host" --repo grp/proj --dir "$PROOF" --title T
    [ "$status" -eq 1 ]; [[ "$output" == *"binaire"* ]]
    rm -r "$PROOF"

    _proof_dir; printf ' \n' > "$PROOF/blanc"
    run "$SUT" proof-publish --host "$host" --repo grp/proj --dir "$PROOF" --title T
    [ "$status" -eq 1 ]; [[ "$output" == *"blanc"* ]]
    rm -r "$PROOF"

    mkdir "$BATS_TEST_TMPDIR/rien-$host"
    run "$SUT" proof-publish --host "$host" --repo grp/proj --dir "$BATS_TEST_TMPDIR/rien-$host" --title T
    [ "$status" -eq 1 ]

    run "$SUT" proof-publish --host "$host" --repo grp/proj --dir /nope --title T
    [ "$status" -eq 1 ]
    _proof_dir
    run "$SUT" proof-publish --host "$host" --repo grp/proj --dir "$PROOF"
    [ "$status" -eq 1 ]
    rm -r "$PROOF"
  done
  [ ! -e "$ARGLOG" ]
}

# ── pr-view ──

# Two pages, listed as GitHub lists them. Measured on 2026-11-06 on public PRs of cli/cli, the REST
# answer carries `parents` ; `gh pr view --json commits` does not.
GH_COMMITS='[{"sha":"aaa1","parents":[{"sha":"000"}]},{"sha":"bbb2","parents":[{"sha":"aaa1"}]}][{"sha":"ccc3","parents":[{"sha":"bbb2"}]}]'
_gh_pr() { # _gh_pr <state> <mergeable> <rollup json> [commits json]
  _forge gh
  _route '*pulls/4/commits*' 0 "${4:-$GH_COMMITS}"
  _route '*pr view*' 0 "{\"state\":\"$1\",\"mergeable\":\"$2\",\"statusCheckRollup\":$3}"
}
_ghview() { run "$SUT" pr-view --host github --repo tiers/widget --number 4; }

@test "pr-view gh: the stable format, in order, host-qualified, the commits oldest first, every page read" {
  _gh_pr OPEN MERGEABLE '[{"__typename":"CheckRun","status":"COMPLETED","conclusion":"SUCCESS"}]'
  run "$SUT" pr-view --host github --dest-host ghe.example.com --repo tiers/widget --number 4
  [ "$status" -eq 0 ]
  [ "$output" = $'state=open\nconflict=false\nci=success\ncommit=aaa1\ncommit=bbb2\ncommit=ccc3' ]
  grep -qF -- "pr view 4 --repo ghe.example.com/tiers/widget --json state,mergeable,statusCheckRollup" "$ARGLOG"
  grep -qF -- "api --hostname ghe.example.com repos/tiers/widget/pulls/4/commits?per_page=100 --paginate" "$ARGLOG"
}

@test "pr-view gh: state and conflict, all their values" {
  _gh_pr OPEN CONFLICTING null;  _ghview; [[ "$output" == $'state=open\nconflict=true\n'* ]]
  _gh_pr OPEN UNKNOWN null;      _ghview; [[ "$output" == $'state=open\nconflict=unknown\n'* ]]
  _gh_pr CLOSED UNKNOWN null;    _ghview; [[ "$output" == $'state=closed\nconflict=unknown\n'* ]]
  # gh no longer computes it once merged: a merged PR has no conflict
  _gh_pr MERGED UNKNOWN null;    _ghview; [[ "$output" == $'state=merged\nconflict=false\n'* ]]
}

@test "pr-view gh: the CI, a verdict out of every check, whichever their kind" {
  local ok='{"__typename":"CheckRun","status":"COMPLETED","conclusion":"SUCCESS"}'
  _gh_pr OPEN MERGEABLE '[]';    _ghview; [[ "$output" == *$'\nci=none\n'* ]]
  _gh_pr OPEN MERGEABLE null;    _ghview; [[ "$output" == *$'\nci=none\n'* ]]
  _gh_pr OPEN MERGEABLE "[$ok,{\"__typename\":\"CheckRun\",\"status\":\"COMPLETED\",\"conclusion\":\"SKIPPED\"},{\"__typename\":\"StatusContext\",\"state\":\"SUCCESS\"}]"
  _ghview; [[ "$output" == *$'\nci=success\n'* ]]
  _gh_pr OPEN MERGEABLE "[$ok,{\"__typename\":\"CheckRun\",\"status\":\"IN_PROGRESS\",\"conclusion\":\"\"}]"
  _ghview; [[ "$output" == *$'\nci=pending\n'* ]]
  _gh_pr OPEN MERGEABLE "[$ok,{\"__typename\":\"StatusContext\",\"state\":\"PENDING\"}]"
  _ghview; [[ "$output" == *$'\nci=pending\n'* ]]
  # the first run from a fork waits for a maintainer: nothing has failed yet
  _gh_pr OPEN MERGEABLE "[$ok,{\"__typename\":\"CheckRun\",\"status\":\"COMPLETED\",\"conclusion\":\"ACTION_REQUIRED\"}]"
  _ghview; [[ "$output" == *$'\nci=pending\n'* ]]
  _gh_pr OPEN MERGEABLE "[$ok,{\"__typename\":\"CheckRun\",\"status\":\"IN_PROGRESS\",\"conclusion\":\"\"},{\"__typename\":\"CheckRun\",\"status\":\"COMPLETED\",\"conclusion\":\"FAILURE\"}]"
  _ghview; [[ "$output" == *$'\nci=failure\n'* ]]
  _gh_pr OPEN MERGEABLE "[$ok,{\"__typename\":\"StatusContext\",\"state\":\"ERROR\"}]"
  _ghview; [[ "$output" == *$'\nci=failure\n'* ]]
  # a value this file does not know: « not available », never a green
  _gh_pr OPEN MERGEABLE "[$ok,{\"__typename\":\"CheckRun\",\"status\":\"COMPLETED\",\"conclusion\":\"NOUVEAU\"}]"
  _ghview; [[ "$output" == *$'\nci=unavailable\n'* ]]
}

@test "pr-view gh: absent is 1 and silent ; a repository it cannot resolve or a failure is 3 ; an unreadable answer is 3, nothing printed" {
  _forge gh
  _route '*' 1 '' 'GraphQL: Could not resolve to a PullRequest with the number of 99. (repository.pullRequest)'
  _ghview
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  _forge gh
  _route '*' 1 '' 'GraphQL: Could not resolve to a Repository with the name tiers/widget. (repository)'
  _ghview
  [ "$status" -eq 3 ]
  _forge gh
  _route '*' 1 '' 'HTTP 502: bad gateway'
  _ghview
  [ "$status" -eq 3 ]
  _gh_pr OPEN MERGEABLE '[]' 'pas du json'
  run bash -c "'$SUT' pr-view --host github --repo tiers/widget --number 4 2>/dev/null"
  [ "$status" -eq 3 ]
  [ -z "$output" ]
  _gh_pr OPEN MERGEABLE '[]' '{"message":"pas une liste"}'
  _ghview
  [ "$status" -eq 3 ]
  _gh_pr 'DRAFT?' MERGEABLE '[]'
  _ghview
  [ "$status" -eq 3 ]
  _forge gh
  _route '*pulls/4/commits*' 1 '' 'gh: Bad Gateway (HTTP 502)'
  _route '*pr view*' 0 '{"state":"OPEN","mergeable":"MERGEABLE","statusCheckRollup":[]}'
  _ghview
  [ "$status" -eq 3 ]
}

# Two pages, listed as GitLab lists them: newest first, with `parent_ids` (measured on 2026-11-06 on
# gitlab-org/cli !4314, its doc fixes no order).
GL_COMMITS='[{"id":"ccc3","parent_ids":["bbb2"]},{"id":"bbb2","parent_ids":["aaa1"]}][{"id":"aaa1","parent_ids":["000"]}]'
_gl_mr() { # _gl_mr <the MR's json fields, without braces> [commits json]
  _forge glab
  _route '*merge_requests/4/commits*' 0 "${2:-$GL_COMMITS}"
  _route '*merge_requests/4' 0 "{$1}"
  _route '*projects/grp%2Fproj' 0 '{"id":7}'
}
_glview() { run "$SUT" pr-view --host gitlab --repo grp/proj --number 4; }
OK_MR='"state":"opened","has_conflicts":false,"detailed_merge_status":"mergeable","head_pipeline":{"status":"success"}'

@test "pr-view glab: the same format, in order, the commits oldest first from GitLab's newest first, every page read" {
  _gl_mr "$OK_MR"
  run "$SUT" pr-view --host gitlab --dest-host gl.example.org --repo grp/proj --number 4
  [ "$status" -eq 0 ]
  [ "$output" = $'state=open\nconflict=false\nci=success\ncommit=aaa1\ncommit=bbb2\ncommit=ccc3' ]
  grep -qF -- "GITLAB_HOST=gl.example.org api projects/grp%2Fproj/merge_requests/4/commits?per_page=100 --paginate" "$ARGLOG"
}

@test "pr-view glab: pages merged into one array read just as well" {
  _gl_mr "$OK_MR" '[{"id":"ccc3","parent_ids":["bbb2"]},{"id":"bbb2","parent_ids":["aaa1"]},{"id":"aaa1","parent_ids":["000"]}]'
  _glview
  [ "$output" = $'state=open\nconflict=false\nci=success\ncommit=aaa1\ncommit=bbb2\ncommit=ccc3' ]
}

@test "pr-view glab: state and conflict, all their values" {
  _gl_mr '"state":"opened","has_conflicts":true,"head_pipeline":null'
  _glview; [[ "$output" == $'state=open\nconflict=true\n'* ]]
  _gl_mr '"state":"opened","has_conflicts":false,"detailed_merge_status":"conflict","head_pipeline":null'
  _glview; [[ "$output" == $'state=open\nconflict=true\n'* ]]
  # « false » is only worth what the forge has computed
  _gl_mr '"state":"opened","has_conflicts":false,"detailed_merge_status":"checking","head_pipeline":null'
  _glview; [[ "$output" == $'state=open\nconflict=unknown\n'* ]]
  _gl_mr '"state":"opened","has_conflicts":false,"merge_status":"unchecked","head_pipeline":null'
  _glview; [[ "$output" == $'state=open\nconflict=unknown\n'* ]]
  _gl_mr '"state":"opened","head_pipeline":null'
  _glview; [[ "$output" == $'state=open\nconflict=unknown\n'* ]]
  _gl_mr '"state":"closed","has_conflicts":false,"detailed_merge_status":"not_open","head_pipeline":null'
  _glview; [[ "$output" == $'state=closed\nconflict=false\n'* ]]
  _gl_mr '"state":"locked","has_conflicts":false,"detailed_merge_status":"not_open","head_pipeline":null'
  _glview; [[ "$output" == $'state=locked\nconflict=false\n'* ]]
  _gl_mr '"state":"merged","has_conflicts":false,"detailed_merge_status":"not_open","head_pipeline":null'
  _glview; [[ "$output" == $'state=merged\nconflict=false\n'* ]]
}

@test "pr-view glab: the CI, by the head pipeline ; none when nothing ran, unavailable when the forge does not say" {
  local base='"state":"opened","has_conflicts":false,"detailed_merge_status":"mergeable"'
  _gl_mr "$base,\"head_pipeline\":null"; _glview; [[ "$output" == *$'\nci=none\n'* ]]
  _gl_mr "$base,\"head_pipeline\":{\"status\":\"skipped\"}"; _glview; [[ "$output" == *$'\nci=none\n'* ]]
  _gl_mr "$base,\"head_pipeline\":{\"status\":\"success\"}"; _glview; [[ "$output" == *$'\nci=success\n'* ]]
  _gl_mr "$base,\"head_pipeline\":{\"status\":\"running\"}"; _glview; [[ "$output" == *$'\nci=pending\n'* ]]
  _gl_mr "$base,\"head_pipeline\":{\"status\":\"manual\"}"; _glview; [[ "$output" == *$'\nci=pending\n'* ]]
  _gl_mr "$base,\"head_pipeline\":{\"status\":\"failed\"}"; _glview; [[ "$output" == *$'\nci=failure\n'* ]]
  _gl_mr "$base,\"head_pipeline\":{\"status\":\"canceled\"}"; _glview; [[ "$output" == *$'\nci=failure\n'* ]]
  _gl_mr "$base,\"head_pipeline\":{\"status\":\"nouveau\"}"; _glview; [[ "$output" == *$'\nci=unavailable\n'* ]]
  _gl_mr "$base"; _glview; [ "$status" -eq 0 ]; [[ "$output" == *$'\nci=unavailable\n'* ]]
}

@test "pr-view glab: absent is 1 and silent ; a project it cannot read, a failure, unreadable commits are 3" {
  _forge glab
  _route '*merge_requests/4' 1 '{"message":"404 Not found"}' "$GL_404"
  _route '*projects/grp%2Fproj' 0 '{"id":7}'
  _glview
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  _forge glab
  : > "$ARGLOG"
  _route '*' 1 '{"message":"404 Project Not Found"}' "$GL_404"
  _glview
  [ "$status" -eq 3 ]
  refute grep -q merge_requests "$ARGLOG"
  _forge glab
  _route '*merge_requests/4' 1 '' 'glab: 502 Bad Gateway (HTTP 502)'
  _route '*projects/grp%2Fproj' 0 '{"id":7}'
  _glview
  [ "$status" -eq 3 ]
  _forge glab
  _route '*merge_requests/4/commits*' 1 '' 'glab: 502 Bad Gateway (HTTP 502)'
  _route '*merge_requests/4' 0 "{$OK_MR}"
  _route '*projects/grp%2Fproj' 0 '{"id":7}'
  _glview
  [ "$status" -eq 3 ]
  _forge glab
  _route '*merge_requests/4/commits*' 0 'pas du json'
  _route '*merge_requests/4' 0 "{$OK_MR}"
  _route '*projects/grp%2Fproj' 0 '{"id":7}'
  run bash -c "'$SUT' pr-view --host gitlab --repo grp/proj --number 4 2>/dev/null"
  [ "$status" -eq 3 ]
  [ -z "$output" ]
}

# ── pr-view: the order of the series comes from the parents, not from the listing ──

_view_commits() { # _view_commits <gh commits json> <glab commits json>: runs both, leaves the answers in GH_OUT, GL_OUT
  _gh_pr OPEN MERGEABLE '[]' "$1"; _ghview; [ "$status" -eq 0 ]; GH_OUT="$output"
  _gl_mr "$OK_MR" "$2"; _glview; [ "$status" -eq 0 ]; GL_OUT="$output"
}

@test "pr-view: a listing in the other sense gives the same order, oldest first — both forges" {
  _view_commits '[{"sha":"ccc3","parents":[{"sha":"bbb2"}]},{"sha":"bbb2","parents":[{"sha":"aaa1"}]},{"sha":"aaa1","parents":[{"sha":"000"}]}]' \
                '[{"id":"aaa1","parent_ids":["000"]},{"id":"bbb2","parent_ids":["aaa1"]},{"id":"ccc3","parent_ids":["bbb2"]}]'
  [[ "$GH_OUT" == *$'\ncommit=aaa1\ncommit=bbb2\ncommit=ccc3' ]]
  [[ "$GL_OUT" == *$'\ncommit=aaa1\ncommit=bbb2\ncommit=ccc3' ]]
}

@test "pr-view: a merge inside the series keeps every parent before its child — both forges" {
  _view_commits '[{"sha":"mmm9","parents":[{"sha":"aaa1"},{"sha":"bbb2"}]},{"sha":"bbb2","parents":[{"sha":"000"}]},{"sha":"aaa1","parents":[{"sha":"000"}]}]' \
                '[{"id":"mmm9","parent_ids":["aaa1","bbb2"]},{"id":"bbb2","parent_ids":["000"]},{"id":"aaa1","parent_ids":["000"]}]'
  [[ "$GH_OUT" == *$'\ncommit=mmm9' ]]
  [[ "$GL_OUT" == *$'\ncommit=mmm9' ]]
}

@test "pr-view: no parents in the answer is commits=unavailable, no commit line, the rest answered — both forges" {
  _view_commits '[{"sha":"aaa1"},{"sha":"bbb2"}]' '[{"id":"bbb2"},{"id":"aaa1"}]'
  [ "$GH_OUT" = $'state=open\nconflict=false\nci=none\ncommits=unavailable' ]
  [ "$GL_OUT" = $'state=open\nconflict=false\nci=success\ncommits=unavailable' ]
}

@test "pr-view: one commit has no order to establish, no commit at all is no line — both forges" {
  _view_commits '[{"sha":"aaa1"}]' '[{"id":"aaa1"}]'
  [[ "$GH_OUT" == *$'\ncommit=aaa1' ]]
  [[ "$GL_OUT" == *$'\ncommit=aaa1' ]]
  _view_commits '[]' '[]'
  [ "$GH_OUT" = $'state=open\nconflict=false\nci=none' ]
  [ "$GL_OUT" = $'state=open\nconflict=false\nci=success' ]
}

# ── pr-create: the series arrives commit by commit, the maintainers may edit it ──

@test "pr-create glab: squash=false is asked for, as a JSON boolean — left out, the project's setting decides" {
  printf 'corps\n' > "$BATS_TEST_TMPDIR/body"
  _gl_create_stub
  run "$SUT" pr-create --host gitlab --repo grp/proj --head b --base main --head-repo moi/proj --title T --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 0 ]
  grep -qx '\[squash=false\]' "$ARGLOG"
  grep -B1 -x '\[squash=false\]' "$ARGLOG" | grep -qx '\[--field\]'
}

@test "pr-create gh: from a fork, nothing forbids the maintainers to edit — exactly these arguments, the default of gh pr create" {
  printf 'corps\n' > "$BATS_TEST_TMPDIR/body"
  _stub gh 0 'https://github.com/acme/widget/pull/4'
  run "$SUT" pr-create --host github --repo acme/widget --head b --base main --head-repo moi/widget --title T --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 0 ]
  [ "$(cat "$ARGLOG")" = "pr create --repo github.com/acme/widget --base main --head moi:b --title T --body-file $BATS_TEST_TMPDIR/body" ]
  refute grep -q 'no-maintainer-edit' "$ARGLOG"
}

# ── What every new verb holds: the host, and a worker's world ──

# One call per verb, with the options that make it reach the CLI.
_new_verb_calls() {
  _proof_dir
  NEW_VERBS=(
    "fork-of --repo moi/widget --target tiers/widget"
    "fork-create --repo tiers/widget"
    "branch-state --repo tiers/widget --branch main"
    "branch-rules --repo tiers/widget --branch main"
    "proof-publish --repo tiers/widget --dir $PROOF --title T"
    "pr-view --repo tiers/widget --number 4"
    "rights --repo tiers/widget"
  )
}

@test "every new verb on gh: --dest-host reaches the CLI, on EVERY call" {
  _new_verb_calls
  _forge gh
  _route '*' 0 '{}'
  local v
  for v in "${NEW_VERBS[@]}"; do
    : > "$ARGLOG"
    # shellcheck disable=SC2086
    run "$SUT" ${v%% *} --host github --dest-host ghe.example.com ${v#* }
    [ -s "$ARGLOG" ]
    while read -r line; do
      [[ "$line" == *"--hostname ghe.example.com "* || "$line" == *"--repo ghe.example.com/tiers/widget "* ]]
    done < "$ARGLOG"
  done
}

@test "every new verb on glab: --dest-host reaches the CLI, on EVERY call" {
  _new_verb_calls
  _forge glab
  _route '*' 0 '{"id":1}'
  local v
  NEW_VERBS+=("fork-link --repo moi/copie --target tiers/widget")
  for v in "${NEW_VERBS[@]}"; do
    : > "$ARGLOG"
    # shellcheck disable=SC2086
    run "$SUT" ${v%% *} --host gitlab --dest-host gl.example.org ${v#* }
    [ -s "$ARGLOG" ]
    while read -r line; do
      [[ "$line" == "GITLAB_HOST=gl.example.org "* ]]
    done < "$ARGLOG"
  done
}

@test "every new verb: outside any git repository, without a terminal, stdin closed — the CLI never reads it" {
  _new_verb_calls
  local outside="$BATS_TEST_TMPDIR/hors-depot" v host
  mkdir -p "$outside"
  _gh_ok() {
    _forge gh
    _route '*repos/tiers/widget/branches/main' 0 '{"protected":false,"commit":{"sha":"abc"}}'
    _route '*rules/branches/main*' 0 '[]'
    _route '*forks*' 0 '{"full_name":"moi/widget"}'
    _route '*gists*' 0 '{"html_url":"https://g/1"}'
    _route '*pulls/4/commits*' 0 '[]'
    _route '*pr view*' 0 '{"state":"OPEN","mergeable":"MERGEABLE","statusCheckRollup":[]}'
    _route '*repos/moi/widget' 0 '{"id":2,"parent":{"id":1}}'
    _route '*--include user' 0 '{"login":"moi","id":5}'
    _route '*repos/tiers/widget' 0 '{"id":1,"default_branch":"main","archived":false,"permissions":{"admin":false,"push":true,"pull":true}}'
  }
  _gl_ok() {
    _forge glab
    _route '*repository/branches/main' 0 '{"protected":false,"commit":{"id":"abc"}}'
    _route '*protected_branches*' 0 '[]'
    _route '*/fork*' 0 '{"path_with_namespace":"moi/widget"}'
    _route '*snippets*' 0 '{"web_url":"https://g/1"}'
    _route '*merge_requests/4/commits*' 0 '[]'
    _route '*merge_requests/4' 0 '{"state":"opened","has_conflicts":false,"head_pipeline":null}'
    _route '*projects/moi%2Fwidget' 0 '{"id":2,"forked_from_project":{"id":1}}'
    _route '*members/all/5' 0 '{"access_level":30}'
    _route '*api user' 0 '{"username":"moi","id":5}'
    _route '*projects/*' 0 '{"id":1,"default_branch":"main","archived":false}'
  }
  for host in github gitlab; do
    if [[ "$host" == github ]]; then _gh_ok; else _gl_ok; fi
    for v in "${NEW_VERBS[@]}"; do
      # shellcheck disable=SC2086
      run bash -c "cd '$outside' && '$SUT' ${v%% *} --host $host ${v#* } <&-"
      [ "$status" -eq 0 ]
    done
  done
  run bash -c "cd '$outside' && '$SUT' fork-link --host gitlab --repo moi/copie --target tiers/widget <&-"
  [ "$status" -eq 0 ]
}

@test "every new verb: the CLI is never handed the caller's stdin — it would wait on it, or swallow it" {
  # Not with stdin closed: bash reopens a closed stdin on /dev/null at startup, and could not tell.
  _new_verb_calls
  local input="$BATS_TEST_TMPDIR/stdin-du-worker" v host cli
  printf 'ne pas lire\n' > "$input"
  for host in github gitlab; do
    if [[ "$host" == github ]]; then cli=gh; else cli=glab; fi
    _forge "$cli"
    _route '*' 0 '{"id":1}'
    for v in "${NEW_VERBS[@]}"; do
      # shellcheck disable=SC2086
      run "$SUT" ${v%% *} --host "$host" ${v#* } < "$input"
    done
  done
  [ -s "$STDINLOG" ]
  refute grep -qv '^/dev/null$' "$STDINLOG"
}

@test "the new verbs are named by the refusal of an unknown verb" {
  run "$SUT" fusionne --host github --repo a/b
  [ "$status" -eq 1 ]
  for v in fork-of fork-create fork-link branch-state branch-rules proof-publish pr-view rights; do
    [[ "$output" == *"$v"* ]]
  done
}

# ── comment-target / comment-find / comment-create / proof-find : a comment and its attachments ──

@test "comment-target gh: an issue, a PR, their state ; host-qualified ; the repository read first" {
  _forge gh
  _route '*repos/tiers/widget/issues/7' 0 '{"number":7,"state":"open","locked":false}'
  _route '*repos/tiers/widget/pulls/9' 0 '{"number":9,"state":"closed","merged":true,"locked":true}'
  _route '*repos/tiers/widget' 0 '{"id":1}'
  run "$SUT" comment-target --host github --dest-host ghe.example.com --repo tiers/widget --on issue --number 7
  [ "$status" -eq 0 ]
  [ "$output" = $'state=open\nlocked=false' ]
  [[ "$(head -1 "$ARGLOG")" == *" api --hostname ghe.example.com repos/tiers/widget" ]]
  run "$SUT" comment-target --host github --repo tiers/widget --on pr --number 9
  [ "$status" -eq 0 ]
  [ "$output" = $'state=merged\nlocked=true' ]
}

@test "comment-target gh: absent is 1 ; a PR named as an issue is no issue, 1 ; a repository it cannot read, a failure, are 3" {
  _forge gh
  _route '*repos/tiers/widget/issues/8' 1 '{"message":"Not Found"}' "$GH_404"
  _route '*repos/tiers/widget/issues/9' 0 '{"number":9,"state":"open","pull_request":{"url":"u"}}'
  _route '*repos/tiers/widget/issues/5' 1 '' 'gh: Bad Gateway (HTTP 502)'
  _route '*repos/tiers/widget' 0 '{"id":1}'
  _route '*repos/tiers/prive*' 1 '{"message":"Not Found"}' "$GH_404"
  run "$SUT" comment-target --host github --repo tiers/widget --on issue --number 8
  [ "$status" -eq 1 ]
  run "$SUT" comment-target --host github --repo tiers/widget --on issue --number 9
  [ "$status" -eq 1 ]
  [[ "$output" == *"est une PR"* ]]
  run "$SUT" comment-target --host github --repo tiers/widget --on issue --number 5
  [ "$status" -eq 3 ]
  run "$SUT" comment-target --host github --repo tiers/prive --on issue --number 8
  [ "$status" -eq 3 ]
}

@test "comment-target glab: an issue, a MR, by the project's encoded path ; absent is 1, a project it cannot read is 3" {
  _forge glab
  _route '*projects/grp%2Fproj/issues/277' 0 '{"iid":277,"state":"opened","discussion_locked":null}'
  _route '*projects/grp%2Fproj/merge_requests/12' 0 '{"iid":12,"state":"locked","discussion_locked":true}'
  _route '*projects/grp%2Fproj/merge_requests/13' 1 '{"message":"404 Not found"}' "$GL_404"
  _route '*projects/grp%2Fproj' 0 '{"id":1}'
  _route '*projects/grp%2Fprive' 1 '{"message":"404 Project Not Found"}' "$GL_404"
  run "$SUT" comment-target --host gitlab --dest-host gl.example.org --repo grp/proj --on issue --number 277
  [ "$status" -eq 0 ]
  [ "$output" = $'state=open\nlocked=false' ]
  grep -q "^GITLAB_HOST=gl.example.org api projects/grp%2Fproj/issues/277" "$ARGLOG"
  run "$SUT" comment-target --host gitlab --repo grp/proj --on pr --number 12
  [ "$output" = $'state=locked\nlocked=true' ]
  run "$SUT" comment-target --host gitlab --repo grp/proj --on pr --number 13
  [ "$status" -eq 1 ]
  run "$SUT" comment-target --host gitlab --repo grp/prive --on pr --number 13
  [ "$status" -eq 3 ]
}

@test "comment-target, comment-find, proof-find: a usage refused is 64, never their 1 — and no call, both forges" {
  _proof_dir
  _forge gh; _forge glab
  printf 'x\n' > "$BATS_TEST_TMPDIR/body"
  for host in github gitlab; do
    run "$SUT" comment-target --host "$host" --repo tiers/widget --on mr --number 4
    [ "$status" -eq 64 ]
    run "$SUT" comment-target --host "$host" --repo tiers/widget --on issue --number 0
    [ "$status" -eq 64 ]
    run "$SUT" comment-find --host "$host" --repo tiers/widget --on issue --number 4
    [ "$status" -eq 64 ]
    run "$SUT" comment-find --host "$host" --repo tiers/widget --number 4 --body-file "$BATS_TEST_TMPDIR/body"
    [ "$status" -eq 64 ]
    run "$SUT" proof-find --host "$host" --repo tiers/widget --dir "$PROOF"
    [ "$status" -eq 64 ]
    mkdir -p "$PROOF/sous"
    run "$SUT" proof-find --host "$host" --repo tiers/widget --dir "$PROOF" --title T
    [ "$status" -eq 64 ]
    [[ "$output" == *"sous"* ]]
    rm -r "$PROOF/sous"
  done
  [ ! -e "$ARGLOG" ]
}

@test "comment-find gh: the account's comment whose body is the file's, line ends and surrounding blanks aside ; another's is none" {
  printf 'Les mesures\r\n\nici.\n' > "$BATS_TEST_TMPDIR/body"
  _forge gh
  _route '*api --hostname github.com user' 0 '{"login":"Moi","id":5}'
  _route '*issues/7/comments*' 0 '[{"user":{"login":"autre"},"body":"Les mesures\n\nici.","html_url":"https://github.com/tiers/widget/issues/7#issuecomment-1"}][{"user":{"login":"moi"},"body":"  Les mesures\n\nici.\n\n","html_url":"https://github.com/tiers/widget/issues/7#issuecomment-2"}]'
  run "$SUT" comment-find --host github --repo tiers/widget --on pr --number 7 --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 0 ]
  [ "$output" = "https://github.com/tiers/widget/issues/7#issuecomment-2" ]
  grep -q -- "repos/tiers/widget/issues/7/comments?per_page=100 --paginate" "$ARGLOG"
  printf 'Autre chose\n' > "$BATS_TEST_TMPDIR/body"
  run "$SUT" comment-find --host github --repo tiers/widget --on pr --number 7 --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "comment-find glab: the account's note, by its id, never a system note ; its url is the thread's with #note_ ; a failure is 3" {
  printf 'Les mesures\n' > "$BATS_TEST_TMPDIR/body"
  _forge glab
  _route '*api user' 0 '{"username":"moi","id":5}'
  _route '*issues/277/notes*' 0 '[{"id":40,"system":true,"author":{"id":5},"body":"Les mesures"},{"id":41,"system":false,"author":{"id":6},"body":"Les mesures"},{"id":42,"system":false,"author":{"id":5},"body":"Les mesures\n"}]'
  _route '*projects/grp%2Fproj/issues/277' 0 '{"iid":277,"web_url":"https://gl.example.org/grp/proj/-/issues/277"}'
  run "$SUT" comment-find --host gitlab --repo grp/proj --on issue --number 277 --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 0 ]
  [ "$output" = "https://gl.example.org/grp/proj/-/issues/277#note_42" ]
  _forge glab
  _route '*api user' 0 '{"username":"moi","id":5}'
  _route '*merge_requests/3/notes*' 1 '' 'glab: 502 Bad Gateway (HTTP 502)'
  _route '*projects/grp%2Fproj/merge_requests/3' 0 '{"iid":3,"web_url":"https://gl.example.org/grp/proj/-/merge_requests/3"}'
  run "$SUT" comment-find --host gitlab --repo grp/proj --on pr --number 3 --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 3 ]
}

@test "comment-create gh: the text byte for byte in a JSON body, on the issue's comments, host-qualified ; prints its url" {
  printf '@moi Les *mesures* : https://g/1\r\n\nfin\n' > "$BATS_TEST_TMPDIR/body"
  _forge gh
  _route '*issues/12/comments*' 0 '{"id":3,"html_url":"https://ghe.example.com/tiers/widget/pull/12#issuecomment-3"}'
  run "$SUT" comment-create --host github --dest-host ghe.example.com --repo tiers/widget --on pr --number 12 --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 0 ]
  [ "$output" = "https://ghe.example.com/tiers/widget/pull/12#issuecomment-3" ]
  grep -q -- "api --hostname ghe.example.com repos/tiers/widget/issues/12/comments --method POST --input " "$ARGLOG"
  python3 - "$INPUT" "$BATS_TEST_TMPDIR/body" <<'EOF'
import json,sys
b=json.load(open(sys.argv[1]))
assert b == {"body": open(sys.argv[2], newline="").read()}, b
EOF
  refute grep -q -- '--field' "$ARGLOG"
}

@test "comment-create glab: a note on the MR, its url the MR's with #note_<id> ; a refusal is 3 ; an empty text posts nothing" {
  printf 'Les mesures\n' > "$BATS_TEST_TMPDIR/body"
  _forge glab
  _route '*merge_requests/12/notes*' 0 '{"id":77,"body":"Les mesures\n"}'
  _route '*projects/grp%2Fproj/merge_requests/12' 0 '{"iid":12,"web_url":"https://gl.example.org/grp/proj/-/merge_requests/12"}'
  run "$SUT" comment-create --host gitlab --dest-host gl.example.org --repo grp/proj --on pr --number 12 --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 0 ]
  [ "$output" = "https://gl.example.org/grp/proj/-/merge_requests/12#note_77" ]
  grep -q -- "^GITLAB_HOST=gl.example.org api projects/grp%2Fproj/merge_requests/12/notes --method POST --input " "$ARGLOG"
  [ "$(jq -r .body "$INPUT")" = "Les mesures" ]
  _forge glab
  _route '*notes*' 1 '' 'glab: 403 Forbidden (HTTP 403)'
  _route '*projects/grp%2Fproj/issues/4' 0 '{"iid":4,"web_url":"https://gl.example.org/grp/proj/-/issues/4"}'
  run "$SUT" comment-create --host gitlab --repo grp/proj --on issue --number 4 --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 3 ]
  [[ "$output" == *"HTTP 403"* ]]
  : > "$ARGLOG"
  printf ' \n' > "$BATS_TEST_TMPDIR/body"
  run "$SUT" comment-create --host gitlab --repo grp/proj --on issue --number 4 --body-file "$BATS_TEST_TMPDIR/body"
  [ "$status" -eq 1 ]
  [ ! -s "$ARGLOG" ]
}

@test "proof-find gh: the account's gist of that title holding exactly the folder's files and contents ; another content, other names, none" {
  _proof_dir
  _forge gh
  _route '*gists/g2' 0 '{"id":"g2","html_url":"https://gist.github.com/g2","files":{"SHA256SUMS":{"content":"1  a\n","truncated":false},".note cachée.txt":{"content":"é\n","truncated":false}}}'
  _route '*gists/g1' 0 '{"id":"g1","html_url":"https://gist.github.com/g1","files":{"SHA256SUMS":{"content":"autre","truncated":false},".note cachée.txt":{"content":"é","truncated":false}}}'
  _route '*gists?per_page=100*' 0 '[{"id":"g0","description":"T","files":{"SHA256SUMS":{}}},{"id":"g1","description":"T","files":{"SHA256SUMS":{},".note cachée.txt":{}}}][{"id":"g2","description":"T","files":{"SHA256SUMS":{},".note cachée.txt":{}}},{"id":"g3","description":"U","files":{"SHA256SUMS":{},".note cachée.txt":{}}}]'
  run "$SUT" proof-find --host github --repo tiers/widget --dir "$PROOF" --title T
  [ "$status" -eq 0 ]
  [ "$output" = "https://gist.github.com/g2" ]
  refute grep -q 'gists/g0\|gists/g3' "$ARGLOG"
  run "$SUT" proof-find --host github --repo tiers/widget --dir "$PROOF" --title V
  [ "$status" -eq 1 ]
}

@test "proof-find gh: a candidate the forge truncates is 3, never « none » — it would publish twice" {
  _proof_dir
  _forge gh
  _route '*gists/g1' 0 '{"id":"g1","html_url":"u","files":{"SHA256SUMS":{"content":"1","truncated":true},".note cachée.txt":{"content":"é"}}}'
  _route '*gists?per_page=100*' 0 '[{"id":"g1","description":"T","files":{"SHA256SUMS":{},".note cachée.txt":{}}}]'
  run "$SUT" proof-find --host github --repo tiers/widget --dir "$PROOF" --title T
  [ "$status" -eq 3 ]
}

@test "proof-find glab: the snippets of the project the account authored, by title and names, each file read raw at its ref" {
  _proof_dir
  _forge glab
  _route '*snippets/9/files/main/SHA256SUMS/raw' 0 $'1  a'
  _route '*snippets/9/files/main/.note%20cach%C3%A9e.txt/raw' 0 'é'
  _route '*snippets/8/files/main/SHA256SUMS/raw' 0 'autre'
  _route '*snippets/8/files/main/.note%20cach%C3%A9e.txt/raw' 0 'é'
  _route '*snippets?per_page=100*' 0 '[{"id":7,"title":"T","author":{"id":6},"web_url":"https://gl/s/7","files":[{"path":"SHA256SUMS","raw_url":"https://gl/-/snippets/7/raw/main/SHA256SUMS"},{"path":".note cachée.txt","raw_url":"https://gl/-/snippets/7/raw/main/x"}]},{"id":8,"title":"T","author":{"id":5},"web_url":"https://gl/s/8","files":[{"path":"SHA256SUMS","raw_url":"https://gl/-/snippets/8/raw/main/SHA256SUMS"},{"path":".note cachée.txt","raw_url":"https://gl/-/snippets/8/raw/main/x"}]},{"id":9,"title":"T","author":{"id":5},"web_url":"https://gl/s/9","files":[{"path":"SHA256SUMS","raw_url":"https://gl/-/snippets/9/raw/main/SHA256SUMS"},{"path":".note cachée.txt","raw_url":"https://gl/-/snippets/9/raw/main/x"}]}]'
  _route '*api user' 0 '{"username":"moi","id":5}'
  run "$SUT" proof-find --host gitlab --dest-host gl.example.org --repo grp/proj --dir "$PROOF" --title T
  [ "$status" -eq 0 ]
  [ "$output" = "https://gl/s/9" ]
  refute grep -q 'snippets/7/' "$ARGLOG"
  while read -r line; do [[ "$line" == "GITLAB_HOST=gl.example.org "* ]]; done < "$ARGLOG"
  run "$SUT" proof-find --host gitlab --repo grp/proj --dir "$PROOF" --title Z
  [ "$status" -eq 1 ]
}

@test "the comment verbs: outside any git repository, stdin never handed to the CLI — both forges" {
  _proof_dir
  printf 'x\n' > "$BATS_TEST_TMPDIR/body"
  local input="$BATS_TEST_TMPDIR/stdin-du-worker" outside="$BATS_TEST_TMPDIR/hors-depot" host cli v
  printf 'ne pas lire\n' > "$input"; mkdir -p "$outside"
  for host in github gitlab; do
    if [[ "$host" == github ]]; then cli=gh; else cli=glab; fi
    _forge "$cli"
    _route '*' 0 '{"id":1,"login":"moi","state":"open","web_url":"https://g/1","html_url":"https://g/1"}'
    for v in "comment-target --on issue --number 4" "comment-create --on issue --number 4 --body-file $BATS_TEST_TMPDIR/body"; do
      # shellcheck disable=SC2086
      run bash -c "cd '$outside' && '$SUT' ${v%% *} --host $host --repo tiers/widget ${v#* } < '$input'"
      [ "$status" -eq 0 ]
    done
  done
  [ -s "$STDINLOG" ]
  refute grep -qv '^/dev/null$' "$STDINLOG"
}

@test "the comment verbs are named by the refusal of an unknown verb" {
  run "$SUT" fusionne --host github --repo a/b
  for v in proof-find comment-target comment-find comment-create; do
    [[ "$output" == *"$v"* ]]
  done
}
