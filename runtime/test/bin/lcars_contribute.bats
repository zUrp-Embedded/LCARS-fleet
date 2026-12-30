#!/usr/bin/env bats
# bats tests for `lcars contribute` — proposer un changement a un depot tiers, sans rien y effacer
#
# Real git end to end: the third party (« l'amont »), its fork and the internal forge are bare
# repositories on disk; `https://<forge>/` reaches them through an `insteadOf` in the test HOME's
# gitconfig (the human's config is kept by the gesture: no production seam). The REAL `forge-cli.sh`
# runs, over doubles of `gh` and `glab` on the PATH: they answer from a store of PR/MR, and record
# every call. The release is doubled for its four doors; its scan looks for a marker in what it is
# given, so that a refusal proves WHAT was judged (the scan's own patterns are witnessed in ExUnit).
#
# A contribution has TWO times. `contribute run` builds J and hands it to the sas door
# (`tool sas-open`): its double lays J and its base in a bare repository, the sas, and keeps what it
# was given. The sas's forge steps (creation, Actions off, pull request, reviews, the yes) are the
# runtime's, witnessed in ExUnit (`project_contribute_sas_test.exs`). Time 2 is `contribute
# envoyer`, which the runtime runs on the captain's yes with J read in the sas: `_envoie` plays it
# here as the runtime does. `_contribue` plays both, so that a scenario about what reaches the third
# party reads it there; `_sas` plays time 1 alone.
#
# Every scenario runs on both forges: a `scn_*` function, and one @test per forge.

load ../support/refute

setup() {
  T="$BATS_TEST_TMPDIR"
  HOMEDIR="$T/home"; mkdir -p "$HOMEDIR/.lcars/publish" "$HOMEDIR/.lcars/forges"
  export HOME="$HOMEDIR"
  export GIT_CONFIG_NOSYSTEM=1
  git config --global init.defaultBranch main

  BIN="$T/bin"; mkdir -p "$BIN"
  cp "$BATS_TEST_DIRNAME/../../bin/lcars" "$BIN/lcars"
  cp "$BATS_TEST_DIRNAME/../../bin/forge-cli.sh" "$BIN/forge-cli.sh"
  cp "$BATS_TEST_DIRNAME/../../bin/publish-rules.sh" "$BIN/publish-rules.sh"
  export LCARS_FACTS_SH="$BATS_TEST_DIRNAME/../../services/lib/facts.sh"
  SUT="$BIN/lcars"
  CALLS="$T/calls"; : > "$CALLS"
  export STUB_LOG="$CALLS" STUB_PRS="$T/prs.json" STUB_FAIL_CREATE="$T/pr-fails" STUB_REMOTES="$T/remotes"
  printf '[]' > "$STUB_PRS"

  # the internal forge
  FORGE="$T/forge/fleet/demo.git"; mkdir -p "$(dirname "$FORGE")"
  git init -q --bare "$FORGE"
  printf 'FORGE_BASE_URL=file://%s/forge\nFORGE_BOT_LOGIN=system_starfleet\n' "$T" > "$HOMEDIR/fleet.env"
  export LCARS_FLEET_ENV="$HOMEDIR/fleet.env"
  export LCARS_AUTHORITY_ASK_BIN="$T/ask"
  printf '#!/usr/bin/env bash\nprintf "t\\n"\n' > "$LCARS_AUTHORITY_ASK_BIN"; chmod +x "$LCARS_AUTHORITY_ASK_BIN"
  export LCARS_CODE_ROOT="$T/projects"; mkdir -p "$LCARS_CODE_ROOT/demo"

  # the release's three doors; its scan refuses the marker SECRET-PLANTE in what changes between
  # two trees, unless the path is admitted
  cat > "$T/release" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *Roster.eval_main*) printf '%s\n' system_architect fleet_engineer ;;
  *code_branch*) echo main ;;
  *ContributeSas.eval_open*)
    # the sas door: J and its base laid in the sas, what it was given kept beside it
    [[ ! -e "$SAS_STORE/refuse" ]] || { echo "contribute run: le sas de la branche $LCARS_SAS_BRANCH est APPROUVÉ et pas encore envoyé — rien n'est créé" >&2; exit 3; }
    rm -rf "$SAS_STORE/sas.git"; git init -q --bare "$SAS_STORE/sas.git"
    git -C "$LCARS_SAS_GIT_DIR" push -q "$SAS_STORE/sas.git" \
        "$LCARS_SAS_BASE:refs/heads/base" "$LCARS_SAS_COMMIT:refs/heads/contribution" || exit 1
    printf '%s\n' "$LCARS_SAS_BRANCH" > "$SAS_STORE/branch"; printf '%s\n' "$LCARS_SAS_SOURCE" > "$SAS_STORE/source"
    printf '%s\n' "$LCARS_SAS_TITLE" > "$SAS_STORE/title"; cp "$LCARS_SAS_DESCRIPTION_FILE" "$SAS_STORE/description"
    printf '%s|%s|%s|%s|%s\n' "$LCARS_SAS_REPO" "$LCARS_SAS_BRANCH" "$LCARS_SAS_REQUESTER" "$LCARS_SAS_DEST" "$LCARS_CONTRIBUTE_DIR" >> "$SAS_STORE/opens"
    printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "$LCARS_SAS_CORRESPONDENT" "$LCARS_SAS_DEST_FORGE" "$LCARS_SAS_DEST_HOST" "$LCARS_SAS_DEST_UPSTREAM" \
      "$LCARS_SAS_DEST_PUSH" "$LCARS_SAS_DEST_BASE" "$LCARS_SAS_DEST_NAME" "$LCARS_SAS_DEST_EMAIL" > "$SAS_STORE/destination"
    echo "contribute run: sas lcars-sas/demo ouvert — RIEN n'est parti chez le tiers"
    echo "contribute run: sas de la branche $LCARS_SAS_BRANCH -> https://forge.lcars.test/lcars-sas/demo/pulls/1" ;;
  *SecretScan*)
    rc=0
    from="${LCARS_SCAN_FROM:-$(git hash-object -t tree /dev/null)}"
    while IFS= read -r p; do
      if git -C "$LCARS_SCAN_GIT_DIR" cat-file blob "$LCARS_SCAN_TO:$p" | grep -q SECRET-PLANTE; then
        if grep -qxF "$p" <<<"${LCARS_SCAN_ADMIT:-}"; then
          printf 'admis\t%s\tmarqueur\t1\tSECRET-***\n' "$p"
        else
          printf 'REFUS\t%s\tmarqueur\t1\tSECRET-***\n' "$p"; rc=3
        fi
      fi
    done < <(git -C "$LCARS_SCAN_GIT_DIR" diff-tree -r --name-only "$from" "$LCARS_SCAN_TO")
    exit "$rc" ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$T/release"
  export LCARS_FLEET_BIN="$T/release"
  export SAS_STORE="$T/sas"; mkdir -p "$SAS_STORE"

  # the two CLIs: one double, which records and answers from the store
  STUBS="$T/stubs"; mkdir -p "$STUBS"
  cat > "$STUBS/forge-stub" <<'EOF'
#!/usr/bin/env python3
import json, os, sys, urllib.parse
cli, argv = os.path.basename(sys.argv[0]), sys.argv[1:]
store, log = os.environ["STUB_PRS"], os.environ["STUB_LOG"]
remotes = os.environ["STUB_REMOTES"]
def note(line):
    with open(log, "a") as fh: fh.write(line + "\n")
note("CLI %s %s" % (cli, " ".join(argv)))
def opt(name):
    return argv[argv.index(name) + 1] if name in argv else None
def die(msg, code=1):
    sys.stderr.write(msg + "\n"); sys.exit(code)
def exists(repo):
    return os.path.isdir(os.path.join(remotes, repo + ".git"))
prs = json.load(open(store))
ids = {"tiers/widget": 1, "moi/widget": 2, "autre/widget": 3}
if argv[:2] == ["auth", "status"]:
    sys.exit(int(os.environ.get("STUB_AUTH", "0")))
if argv[:2] == ["repo", "view"]:
    repo = argv[2].split("/", 1)[1] if cli == "gh" else argv[2]
    if not exists(repo): die("could not resolve repository: not found")
    if "default_branch" in " ".join(argv) or "defaultBranchRef" in argv or "-F" in argv:
        d = os.environ.get("STUB_DEFAULT", "main")
        print(d if cli == "gh" else json.dumps({"default_branch": d}))
    sys.exit(0)
def fields():
    return dict(argv[i + 1].split("=", 1) for i, a in enumerate(argv) if a in ("--raw-field", "--field"))
def creating():
    note("PROMPT %s" % (os.environ.get("GH_PROMPT_DISABLED") if cli == "gh" else os.environ.get("GLAB_NO_PROMPT")))
    if os.path.exists(os.environ["STUB_FAIL_CREATE"]):
        os.remove(os.environ["STUB_FAIL_CREATE"]); die("HTTP 502: boom")
def record(head_repo, target, branch, base, title, body, url):
    note("CREATE %s -> %s %s" % (head_repo, target, base))
    prs.append({"target": target, "head_repo": head_repo, "branch": branch, "base": base, "title": title, "body": body, "url": url})
    json.dump(prs, open(store, "w"))
if cli == "glab" and "--method" in argv:
    creating()
    head_repo = urllib.parse.unquote(argv[argv.index("--method") + 2].split("/")[1])
    f = fields()
    target = [r for r, i in ids.items() if str(i) == f["target_project_id"]][0]
    url = "https://gitlab.example.org/%s/-/merge_requests/%d" % (target, len(prs) + 1)
    record(head_repo, target, f["source_branch"], f["target_branch"], f["title"], open(f["description"][1:]).read(), url)
    print(json.dumps({"web_url": url, "iid": len(prs)}))
    sys.exit(0)
if argv[0] == "api":
    path = [a for a in argv[1:] if not a.startswith("--") and a != opt("--hostname")][0]
    addr = os.environ.get("STUB_ADDR")
    # the account's rights (`forge-cli rights`): Developer / push by default; STUB_RIGHTS=lecture
    # reads without pushing, non-membre is no member, echec makes the reading fail
    rights = os.environ.get("STUB_RIGHTS", "")
    if rights == "echec" and (path.startswith("repos/") or "/members/" in path):
        die("HTTP 502: boom")
    if path == "user" and "--include" in argv:
        sys.stdout.write("HTTP/2.0 200 OK\r\nX-Oauth-Scopes: gist, read:org, repo\r\n\r\n")
    if path == "user":
        if cli == "gh": print(json.dumps({"login": os.environ.get("STUB_LOGIN", "lordzurp"), "id": 649210, "name": "Ti nicO"}))
        else: print(json.dumps({"username": os.environ.get("STUB_LOGIN", "lordzurp"), "id": 649210, "name": "Ti nicO", "commit_email": addr or "nico@example.org"}))
    elif path.startswith("user/emails"):
        print(json.dumps([{"primary": True, "visibility": "public", "email": addr or "nico@example.org"}]))
    elif "/merge_requests" in path:
        if os.environ.get("STUB_FIND_FAILS"): die("HTTP 502", 1)
        target = urllib.parse.unquote(path.split("/")[1])
        q = urllib.parse.parse_qs(urllib.parse.urlsplit(path).query)
        print(json.dumps([{"web_url": p["url"], "source_project_id": ids[p["head_repo"]]} for p in prs
                          if p["target"] == target and p["branch"] == q["source_branch"][0] and p["base"] == q["target_branch"][0]]))
    elif path.startswith("repos/"):
        repo = path[len("repos/"):]
        if not exists(repo): die("gh: Not Found (HTTP 404)")
        push = rights not in ("lecture", "non-membre")
        print(json.dumps({"archived": False, "visibility": "public", "has_issues": True, "owner": {"type": "User"},
                          "permissions": {"admin": False, "maintain": False, "push": push, "triage": push, "pull": True}}))
    elif "/members/all/" in path:
        if rights == "non-membre": die("glab: 404 Not found (HTTP 404)")
        print(json.dumps({"access_level": 20 if rights == "lecture" else 30}))
    elif path.startswith("projects/"):
        repo = urllib.parse.unquote(path.split("/")[1])
        if repo not in ids: die("404 not found")
        print(json.dumps({"id": ids[repo], "archived": False, "visibility": "public", "issues_access_level": "enabled",
                          "merge_requests_access_level": "enabled", "snippets_access_level": "enabled"}))
    else:
        die("api inconnue: " + path)
    sys.exit(0)
if cli == "gh" and argv[:2] == ["pr", "list"]:
    if os.environ.get("STUB_FIND_FAILS"): die("HTTP 502", 1)
    target = opt("--repo").split("/", 1)[1]
    print(json.dumps([{"url": p["url"], "isCrossRepository": p["head_repo"] != target,
                       "headRepositoryOwner": {"login": p["head_repo"].split("/")[0]}} for p in prs
                      if p["target"] == target and p["branch"] == opt("--head") and p["base"] == opt("--base")]))
    sys.exit(0)
if cli == "gh" and argv[:2] == ["pr", "create"]:
    creating()
    target = opt("--repo").split("/", 1)[1]
    head, base, title = opt("--head"), opt("--base"), opt("--title")
    branch = head.split(":", 1)[-1]
    head_repo = head.split(":")[0] + "/widget" if ":" in head else target
    url = "https://github.com/%s/pull/%d" % (target, len(prs) + 1)
    record(head_repo, target, branch, base, title, open(opt("--body-file")).read(), url)
    print(url)
    sys.exit(0)
die("appel inconnu: %s %s" % (cli, " ".join(argv)), 64)
EOF
  chmod +x "$STUBS/forge-stub"
  ln -s forge-stub "$STUBS/gh"; ln -s forge-stub "$STUBS/glab"
  export PATH="$STUBS:$PATH"

  DESCR="$T/description.md"
  printf '## Pourquoi\n\nLe *lib* etait faux.\n' > "$DESCR"
}

# The forge of the scenario: the third party, the project imported from it (same commits, plus the
# declaration and the CI rail), bound to nothing yet.
_forge() { # github|gitlab
  FORGE_KIND="$1"
  case "$1" in
    github) FORGE_HOST=github.com;        URL_PR="https://github.com/tiers/widget/pull"
            WANT_ID="Ti nicO <nico@example.org>" ;;
    gitlab) FORGE_HOST=gitlab.example.org; URL_PR="https://gitlab.example.org/tiers/widget/-/merge_requests"
            WANT_ID="Ti nicO <nico@example.org>" ;;
  esac
  git config --global url."file://$T/remotes/".insteadOf "https://$FORGE_HOST/"
  printf '{"host":"%s","dest_host":"%s","owner":"tiers"}' "$1" "$FORGE_HOST" > "$HOMEDIR/.lcars/forges/pool.json"

  UP="$T/remotes/tiers/widget.git"; mkdir -p "$(dirname "$UP")"
  git init -q --bare "$UP"
  A="$T/amont"; git clone -q "$UP" "$A" 2>/dev/null
  mkdir -p "$A/sous"
  printf 'demo\n' > "$A/README.md"; printf 'ligne\n' > "$A/lib.txt"; printf 'autre\n' > "$A/autre.txt"
  printf 'amont\n' > "$A/CLAUDE.md"; printf 'amont\n' > "$A/sous/CLAUDE.md"
  git -C "$A" add -A
  git -C "$A" -c user.name=tiers -c user.email=tiers@tiers.org commit -q -m "init de l'amont"
  git -C "$A" push -q origin main

  W="$T/work"; git clone -q "$UP" "$W"
  git -C "$W" remote set-url origin "$FORGE"
  mkdir -p "$W/.gitea/workflows"
  printf '{"upstream":"https://%s/tiers/widget"}\n' "$FORGE_HOST" > "$W/.lcars.json"
  printf 'on: push\n' > "$W/.gitea/workflows/ci.yml"
  git -C "$W" add -A
  git -C "$W" -c user.name=g -c user.email=g@lcars.local commit -q -m "chore(import-externe): declaration et rail"
  git -C "$W" push -q origin main
  cp "$W/.lcars.json" "$LCARS_CODE_ROOT/demo/.lcars.json"
}

_interne() { # _interne <fichier> <contenu> [message] — a merged commit of the fleet, on the forge
  mkdir -p "$(dirname "$W/$1")"
  printf '%s\n' "$2" > "$W/$1"
  git -C "$W" add -A
  git -C "$W" -c user.name=fleet_engineer -c user.email=fleet_engineer@lcars.local \
    commit -q -m "${3:-interne $1}" -m "LCARS-Ticket: 12"
  git -C "$W" push -q origin main
}

_amont() { # _amont <fichier> <contenu> — the third party moves its base, without us
  mkdir -p "$(dirname "$A/$1")"
  printf '%s\n' "$2" > "$A/$1"
  git -C "$A" add -A
  git -C "$A" -c user.name=tiers -c user.email=tiers@tiers.org commit -q -m "amont $1"
  git -C "$A" push -q origin main
}

# The scenario's correspondent: the project's upstream, under the name `tiers`.
_lie() { "$SUT" contribute link fleet/demo tiers "$@" >/dev/null; }

# Time 2, as the runtime plays it on the captain's yes: J read in the sas, the sas's text — the one
# given at time 1 unless SAS_TITRE / SAS_DESCR stand for the captain's edit. Its arguments follow
# (`--etape`, `--destination-fichier`): without them, both steps in one call.
_envoie() {
  local J S
  J="$(git -C "$SAS_STORE/sas.git" rev-parse refs/heads/contribution)"; S="$(cat "$SAS_STORE/source")"
  run "$SUT" contribute envoyer fleet/demo --branche "$(cat "$SAS_STORE/branch")" --depot "$SAS_STORE/sas.git" \
    --commit "$J" --source "$S" --titre "${SAS_TITRE:-$(cat "$SAS_STORE/title")}" \
    --description-fichier "${SAS_DESCR:-$SAS_STORE/description}" "$@"
}

_geste() { # _geste <arguments of contribute run> — time 1, then time 2 on the sas it opened
  run "$SUT" contribute run "$@"
  [[ "$status" -eq 0 && "$output" == *"sas de la branche"* ]] || return 0
  local t1="$output"
  _envoie
  output="$t1"$'\n'"$output"
}

_contribue() { # _contribue [options] — both times, on the scenario's branch
  _geste fleet/demo --branche contrib/x --titre "Corrige le lib" --description-fichier "$DESCR" "$@"
}

_sas() { # time 1 alone, on the scenario's branch
  run "$SUT" contribute run fleet/demo --branche contrib/x --titre "Corrige le lib" --description-fichier "$DESCR"
}
_opens() { [[ -e "$SAS_STORE/opens" ]] && wc -l < "$SAS_STORE/opens" || echo 0; }

_ok() { [ "$status" -eq 0 ] || { echo "$output"; return 1; }; }
_ko() { [ "$status" -ne 0 ] || { echo "$output"; return 1; }; }

_refs() { # every ref of every remote: what must not move
  local r
  for r in "$UP" "$T/remotes/moi/widget.git" "$FORGE"; do
    [[ -d "$r" ]] && git -C "$r" for-each-ref --format='%(objectname) %(refname)' | sed "s|^|$r |"
  done
  return 0
}
_creations() { grep -c '^CREATE ' "$CALLS" || true; }
_fork() { # the fork exists: the third party's history, under another owner
  mkdir -p "$T/remotes/moi"
  git clone -q --bare "$UP" "$T/remotes/moi/widget.git"
}
up() { git -C "$UP" "$@"; }
pr() { jq -r "$1" "$STUB_PRS"; }

# ─── 1. lier ────────────────────────────────────────────────────────────────────────────────────

scn_lier() {
  local avant; avant="$(_refs)"
  run "$SUT" contribute link fleet/demo tiers
  _ok
  local b="$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json"
  [ "$(jq -r .upstream_repo "$b")" = tiers/widget ]
  [ "$(jq -r .push_repo "$b")" = tiers/widget ]
  [ "$(jq -r .base "$b")" = main ]
  [ "$(jq -r .host "$b")" = "$FORGE_KIND" ]
  [ "$(jq -r '.public_name + " <" + .public_email + ">"' "$b")" = "$WANT_ID" ]
  [ "$(stat -c %a "$b")" = 600 ]
  [[ "$output" == *"Rien n'a été poussé"* ]]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
}
@test "[github] lier : l'amont vient de la déclaration, résolu dans le pool ; l'identité vient du compte ; rien n'est poussé" { _forge github; scn_lier; }
@test "[gitlab] lier : l'amont vient de la déclaration, résolu dans le pool ; l'identité vient du compte ; rien n'est poussé" { _forge gitlab; scn_lier; }

scn_lier_sans_amont() {
  printf '{}\n' > "$LCARS_CODE_ROOT/demo/.lcars.json"
  run "$SUT" contribute link fleet/demo tiers
  _ko
  [[ "$output" == *"lcars project upstream"* ]]
  [ ! -e "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json" ]
}
@test "[github] lier : un projet sans amont est refusé, et le geste qui l'écrit est nommé" { _forge github; scn_lier_sans_amont; }
@test "[gitlab] lier : un projet sans amont est refusé, et le geste qui l'écrit est nommé" { _forge gitlab; scn_lier_sans_amont; }

scn_lier_identite_interne() {
  STUB_ADDR=captain@lcars.local run "$SUT" contribute link fleet/demo tiers
  _ko
  [[ "$output" == *"adresse INTERNE"* ]]
  [ ! -e "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json" ]
  STUB_LOGIN=x STUB_ADDR=fleet@ailleurs.org run "$SUT" contribute link fleet/demo tiers
  _ok
}
@test "[github] lier : l'identité passe les règles de la publication (une adresse interne est refusée)" { _forge github; scn_lier_identite_interne; }
@test "[gitlab] lier : l'identité passe les règles de la publication (une adresse interne est refusée)" { _forge gitlab; scn_lier_identite_interne; }

scn_relier_autre_identite() {
  _lie
  local b="$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json" avant; avant="$(cat "$b")"
  STUB_ADDR=autre@example.org run "$SUT" contribute link fleet/demo tiers
  _ko
  [[ "$output" == *"--remplacer"* ]]
  [ "$(cat "$b")" = "$avant" ]
  STUB_ADDR=autre@example.org run "$SUT" contribute link fleet/demo tiers --remplacer
  _ok
  [ "$(jq -r .public_email "$b")" = autre@example.org ]
}
@test "[github] relier sous une autre identité demande --remplacer" { _forge github; scn_relier_autre_identite; }
@test "[gitlab] relier sous une autre identité demande --remplacer" { _forge gitlab; scn_relier_autre_identite; }

scn_lier_pool() {
  # the pool's owner is not the third party: said, never chosen; --forge names it, on the same host
  printf '{"host":"%s","dest_host":"%s","owner":"moi"}' "$FORGE_KIND" "$FORGE_HOST" > "$HOMEDIR/.lcars/forges/pool.json"
  run "$SUT" contribute link fleet/demo tiers
  _ko
  [[ "$output" == *"contribute link: aucune forge du pool"*"--forge <nom>"* ]]
  run "$SUT" contribute link fleet/demo tiers --forge pool
  _ok
  printf '{"host":"%s","dest_host":"ailleurs.example","owner":"tiers"}' "$FORGE_KIND" > "$HOMEDIR/.lcars/forges/loin.json"
  run "$SUT" contribute link fleet/demo tiers --forge loin
  _ko
  [[ "$output" == *"la forge « loin » est sur ailleurs.example"* ]]
}
@test "[github] lier : aucune forge du pool pour l'amont est dit ; --forge nomme celle du même hôte, pas une autre" { _forge github; scn_lier_pool; }
@test "[gitlab] lier : aucune forge du pool pour l'amont est dit ; --forge nomme celle du même hôte, pas une autre" { _forge gitlab; scn_lier_pool; }

scn_lier_base() {
  git -C "$UP" branch stable main
  run "$SUT" contribute link fleet/demo tiers --base stable
  _ok
  [ "$(jq -r .base "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json")" = stable ]
  run "$SUT" contribute link fleet/demo tiers --base absente
  _ko
  [[ "$output" == *"la base « absente » n'existe pas"* ]]
  # relier sans la nommer ne la change pas
  run "$SUT" contribute link fleet/demo tiers
  _ok
  [ "$(jq -r .base "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json")" = stable ]
}
@test "[github] la base par défaut est celle de l'amont, --base la change, et elle doit exister" { _forge github; scn_lier_base; }
@test "[gitlab] la base par défaut est celle de l'amont, --base la change, et elle doit exister" { _forge gitlab; scn_lier_base; }

# ─── 2. essai ───────────────────────────────────────────────────────────────────────────────────

scn_essai() {
  _interne feature.txt "neuf"
  _interne .lcars.json '{"upstream":"changed"}'
  _lie
  local avant; avant="$(_refs)"
  _contribue --essai
  _ok
  [[ "$output" == *"feature.txt"* ]]
  [[ "$output" == *"écarté (reste chez nous) : .lcars.json"* ]]
  [[ "$output" == *"ESSAI"*"RIEN n'a été poussé ni créé"* ]]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
  refute grep -q ' pr create\|--method POST' "$CALLS"
  [ ! -e "$HOMEDIR/.lcars/contribute/.etat/fleet__demo.json" ]
}
@test "[github] essai : le commit et les écartés sont montrés, aucune référence ne bouge, aucune création" { _forge github; scn_essai; }
@test "[gitlab] essai : le commit et les écartés sont montrés, aucune référence ne bouge, aucune création" { _forge gitlab; scn_essai; }

# ─── 3. branche neuve ───────────────────────────────────────────────────────────────────────────

scn_branche_neuve() {
  _interne lib.txt "corrige" "fix: le lib (#12)"
  _interne feature.txt "neuf"
  _lie
  local U; U="$(up rev-parse main)"
  _contribue
  _ok
  local J; J="$(up rev-parse contrib/x)"
  [ "$(up rev-parse main)" = "$U" ]
  # one commit, on the head of the base
  [ "$(up rev-parse "$J^")" = "$U" ]
  [ "$(up rev-list --count "$U..$J")" -eq 1 ]
  # the base's tree, plus what the project changed, minus the excluded paths
  [ "$(up diff --name-status "$U" "$J")" = "$(printf 'A\tfeature.txt\nM\tlib.txt')" ]
  [ "$(up show "$J:lib.txt")" = corrige ]
  # the frozen identity, as author and committer
  [ "$(up log -1 --format='%an <%ae>|%cn <%ce>' "$J")" = "$WANT_ID|$WANT_ID" ]
  # its message is the title and the description, and nothing of ours
  [ "$(up log -1 --format=%B "$J")" = "$(printf 'Corrige le lib\n\n## Pourquoi\n\nLe *lib* etait faux.')" ]
  up cat-file commit "$J" | refute_out -i 'LCARS|lcars\.local|#12'
  # the PR/MR: to the base, with this title and this Markdown
  [ "$(_creations)" -eq 1 ]
  [ "$(pr '.[0].target')" = tiers/widget ]
  [ "$(pr '.[0].head_repo')" = tiers/widget ]
  [ "$(pr '.[0].branch')" = contrib/x ]
  [ "$(pr '.[0].base')" = main ]
  [ "$(pr '.[0].title')" = "Corrige le lib" ]
  [ "$(pr '.[0].body')" = "$(cat "$DESCR")" ]
}
@test "[github] branche neuve : un commit au-dessus de la base, le delta, l'identité figée, le texte donné, la PR" { _forge github; scn_branche_neuve; }
@test "[gitlab] branche neuve : un commit au-dessus de la base, le delta, l'identité figée, le texte donné, la MR" { _forge gitlab; scn_branche_neuve; }

scn_ligne_de_resultat() {
  # time 1 ends on the sas pull request, the line a worker reads; time 2 on the external PR/MR
  _interne feature.txt "neuf"
  _lie
  _sas
  _ok
  [[ "$(tail -n 1 <<<"$output")" =~ ^contribute\ run:\ .*\ -\>\ https://forge\.lcars\.test/lcars-sas/demo/pulls/1$ ]]
  _envoie
  _ok
  [[ "$(tail -n 1 <<<"$output")" =~ ^contribute\ envoyer:\ .*\ -\>\ ${URL_PR}/1$ ]]
}
@test "[github] la dernière ligne d'une contribution réussie finit par -> <url de la PR>" { _forge github; scn_ligne_de_resultat; }
@test "[gitlab] la dernière ligne d'une contribution réussie finit par -> <url de la MR>" { _forge gitlab; scn_ligne_de_resultat; }

# ─── 4-5. l'amont a avancé ──────────────────────────────────────────────────────────────────────

scn_amont_avance() {
  _interne lib.txt "corrige"
  _lie
  _amont autre.txt "ecrit par le tiers"
  _amont tiers-neuf.txt "ajoute par le tiers"
  local U; U="$(up rev-parse main)"
  _contribue
  _ok
  local J; J="$(up rev-parse contrib/x)"
  [ "$(up rev-parse "$J^")" = "$U" ]
  # the third party's work is there, as it has it: posing the project's whole tree would undo it
  [ "$(up show "$J:autre.txt")" = "ecrit par le tiers" ]
  [ "$(up show "$J:tiers-neuf.txt")" = "ajoute par le tiers" ]
  [ "$(up show "$J:lib.txt")" = corrige ]
  [ "$(up diff --name-only "$U" "$J")" = lib.txt ]
}
@test "[github] l'amont a avancé sans conflit : son travail reste, sans retour en arrière" { _forge github; scn_amont_avance; }
@test "[gitlab] l'amont a avancé sans conflit : son travail reste, sans retour en arrière" { _forge gitlab; scn_amont_avance; }

scn_amont_conflit() {
  _interne lib.txt "version du projet"
  _lie
  _amont lib.txt "version du tiers"
  local avant; avant="$(_refs)"
  _contribue
  _ko
  [[ "$output" == *"CONFLIT"*"rien n'est poussé"* ]]
  [[ "$output" == *"conflit : lib.txt"* ]]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
  [ ! -e "$HOMEDIR/.lcars/contribute/.etat/fleet__demo.json" ]
}
@test "[github] l'amont a avancé en conflit : refus dit, aucune référence ne bouge, aucune PR" { _forge github; scn_amont_conflit; }
@test "[gitlab] l'amont a avancé en conflit : refus dit, aucune référence ne bouge, aucune MR" { _forge gitlab; scn_amont_conflit; }

# ─── 6. les fichiers de LCARS ne partent pas ────────────────────────────────────────────────────

_change_les_notres() {
  _interne .lcars.json '{"upstream":"ailleurs"}'
  _interne .gitea/workflows/ci.yml "on: pull_request"
  _interne CLAUDE.md "le notre"
  _interne sous/CLAUDE.md "le notre"
  _interne .claude/x "le notre"
}

scn_ecartes() {
  _change_les_notres
  _interne feature.txt "neuf"
  _lie
  # the third party's own file of the same name moves: it stays his
  _amont CLAUDE.md "amont modifie"
  local U; U="$(up rev-parse main)"
  _contribue --essai
  _ok
  local p
  for p in .lcars.json .gitea/workflows/ci.yml CLAUDE.md sous/CLAUDE.md .claude/x; do
    [[ "$output" == *"écarté (reste chez nous) : $p"* ]]
  done
  _contribue
  _ok
  for p in .lcars.json .gitea/workflows/ci.yml CLAUDE.md sous/CLAUDE.md .claude/x; do
    [[ "$output" == *"écarté (reste chez nous) : $p"* ]]
  done
  local J; J="$(up rev-parse contrib/x)"
  up diff --quiet "$U" "$J" -- .lcars.json .gitea CLAUDE.md sous/CLAUDE.md .claude
  [ "$(up diff --name-only "$U" "$J")" = feature.txt ]
  [ "$(up show "$J:CLAUDE.md")" = "amont modifie" ]
}
@test "[github] les fichiers de LCARS ne partent pas, et sont listés comme écartés" { _forge github; scn_ecartes; }
@test "[gitlab] les fichiers de LCARS ne partent pas, et sont listés comme écartés" { _forge gitlab; scn_ecartes; }

scn_seulement_ecartes() {
  _change_les_notres
  _lie
  local avant; avant="$(_refs)"
  _contribue
  _ok
  [[ "$output" == *"rien a contribuer"*"rien n'est poussé"* ]]
  [[ "$output" == *"écarté (reste chez nous) : .claude/x"* ]]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
}
@test "[github] un projet qui ne change QUE nos fichiers : rien n'est poussé, et c'est dit" { _forge github; scn_seulement_ecartes; }
@test "[gitlab] un projet qui ne change QUE nos fichiers : rien n'est poussé, et c'est dit" { _forge gitlab; scn_seulement_ecartes; }

scn_ecartes_profonds() {
  _interne a/b/.claude/settings.json "nous"
  _interne a/b/CLAUDE.md "nous"
  # same names, not the same thing: these are the third party's code
  _interne a/.lcars.json "code"
  _interne a/.gitea/x "code"
  _interne a/CLAUDE.md.txt "code"
  _lie
  local U; U="$(up rev-parse main)"
  _contribue
  _ok
  [ "$(up diff --name-only "$U" contrib/x | sort)" = "$(printf 'a/.gitea/x\na/.lcars.json\na/CLAUDE.md.txt')" ]
}
@test "[github] tout CLAUDE.md et tout .claude, où qu'ils soient ; .lcars.json et .gitea à la racine seulement" { _forge github; scn_ecartes_profonds; }
@test "[gitlab] tout CLAUDE.md et tout .claude, où qu'ils soient ; .lcars.json et .gitea à la racine seulement" { _forge gitlab; scn_ecartes_profonds; }

# The merge follows renames: a file the third party moves to one of our paths would carry the
# project's change there, past `_contrib_filter`, which only sees the project's side.
_amont_deplace() { # _amont_deplace <de> <vers> — the third party renames a path
  mkdir -p "$(dirname "$A/$2")"
  git -C "$A" mv "$1" "$2"
  git -C "$A" -c user.name=tiers -c user.email=tiers@tiers.org commit -q -m "amont deplace $1"
  git -C "$A" push -q origin main
}

_refus_de_fusion() { # _refus_de_fusion <chemin ecarte>
  _ko
  [[ "$output" == *"écarté touché par la fusion : $1"* ]]
  [[ "$output" == *"chemin écarté"*"rien n'est poussé"* ]]
}

scn_amont_deplace_vers_ecarte() { # <chemin ecarte>
  _interne autre.txt "autre, corrige par le projet"
  _lie
  _amont_deplace autre.txt "$1"
  local avant; avant="$(_refs)"
  _contribue --essai
  _refus_de_fusion "$1"
  _contribue
  _refus_de_fusion "$1"
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
  [ ! -e "$HOMEDIR/.lcars/contribute/.etat/fleet__demo.json" ]
}
@test "[github] l'amont renomme vers CLAUDE.md un fichier que le projet a changé : refus dit, rien ne part" { _forge github; scn_amont_deplace_vers_ecarte docs/CLAUDE.md; }
@test "[gitlab] l'amont renomme vers CLAUDE.md un fichier que le projet a changé : refus dit, rien ne part" { _forge gitlab; scn_amont_deplace_vers_ecarte docs/CLAUDE.md; }
@test "[github] l'amont renomme vers .gitea un fichier que le projet a changé : refus dit, rien ne part" { _forge github; scn_amont_deplace_vers_ecarte .gitea/x; }
@test "[gitlab] l'amont renomme vers .gitea un fichier que le projet a changé : refus dit, rien ne part" { _forge gitlab; scn_amont_deplace_vers_ecarte .gitea/x; }

scn_amont_deplace_vers_ecarte_suivante() {
  # the rename entered the branch with the first contribution; the project's change comes with the second
  _interne feature.txt "neuf"
  _lie
  _amont_deplace autre.txt docs/CLAUDE.md
  _contribue
  _ok
  local J; J="$(up rev-parse contrib/x)"
  _interne autre.txt "autre, corrige par le projet"
  local avant; avant="$(_refs)"
  _contribue
  _refus_de_fusion docs/CLAUDE.md
  [ "$(up rev-parse contrib/x)" = "$J" ]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 1 ]
}
@test "[github] le même renommage à la contribution suivante : refus, la branche reste où elle est" { _forge github; scn_amont_deplace_vers_ecarte_suivante; }
@test "[gitlab] le même renommage à la contribution suivante : refus, la branche reste où elle est" { _forge gitlab; scn_amont_deplace_vers_ecarte_suivante; }

scn_amont_deplace_sans_changement() {
  # the third party's rename alone stays his: the path does not differ from the base, nothing to refuse
  _interne lib.txt "corrige"
  _lie
  _amont_deplace autre.txt docs/CLAUDE.md
  local U; U="$(up rev-parse main)"
  _contribue
  _ok
  [ "$(up diff --name-only "$U" contrib/x)" = lib.txt ]
  [ "$(up show contrib/x:docs/CLAUDE.md)" = autre ]
}
@test "[github] l'amont renomme un fichier que le projet n'a pas changé : rien à refuser" { _forge github; scn_amont_deplace_sans_changement; }
@test "[gitlab] l'amont renomme un fichier que le projet n'a pas changé : rien à refuser" { _forge gitlab; scn_amont_deplace_sans_changement; }

scn_dossier_deplace_vers_ecarte() {
  # the human's gitconfig reaches the merge: under this setting a new file follows its directory
  git config --global merge.directoryRenames true
  _interne sous/neuf.txt "neuf"
  _lie
  _amont_deplace sous/CLAUDE.md .gitea/CLAUDE.md
  local avant; avant="$(_refs)"
  _contribue
  _refus_de_fusion .gitea/neuf.txt
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
}
@test "[github] un fichier neuf qui suit son dossier renommé vers .gitea : refus" { _forge github; scn_dossier_deplace_vers_ecarte; }
@test "[gitlab] un fichier neuf qui suit son dossier renommé vers .gitea : refus" { _forge gitlab; scn_dossier_deplace_vers_ecarte; }

# ─── 7. la garde des secrets ────────────────────────────────────────────────────────────────────

scn_secret_change() {
  _interne config.txt "SECRET-PLANTE"
  _lie
  local avant; avant="$(_refs)"
  _contribue
  _ko
  [[ "$output" == *"REFUS"*"config.txt"* ]]
  [[ "$output" == *"la garde REFUSE"*"rien n'est poussé"* ]]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
  _contribue --admettre autre-chemin
  _ko
  _contribue --admettre config.txt
  _ok
  [[ "$output" == *"admis"*"config.txt"* ]]
  [ "$(up show contrib/x:config.txt)" = SECRET-PLANTE ]
  [ "$(_creations)" -eq 1 ]
}
@test "[github] un secret dans le changement : refus, rien de poussé ; --admettre le chemin EXACT le laisse passer" { _forge github; scn_secret_change; }
@test "[gitlab] un secret dans le changement : refus, rien de poussé ; --admettre le chemin EXACT le laisse passer" { _forge gitlab; scn_secret_change; }

scn_secret_description() {
  _interne feature.txt "neuf"
  _lie
  printf 'Le jeton est SECRET-PLANTE\n' > "$DESCR"
  local avant; avant="$(_refs)"
  _contribue
  _ko
  [[ "$output" == *"REFUS"*"MESSAGE"* ]]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
}
@test "[github] un secret dans la description : refus, rien de poussé, aucune PR" { _forge github; scn_secret_description; }
@test "[gitlab] un secret dans la description : refus, rien de poussé, aucune MR" { _forge gitlab; scn_secret_description; }

scn_secret_ecarte_et_amont() {
  # what stays with us is not sent, what the third party already has is not ours to judge
  _amont vieux.txt "SECRET-PLANTE"
  _interne .claude/notes "SECRET-PLANTE"
  _interne feature.txt "neuf"
  _lie
  _contribue
  _ok
  refute grep -q REFUS <<<"$output"
}
@test "[github] la garde juge ce qui part : ni un chemin écarté, ni ce que l'amont a déjà" { _forge github; scn_secret_ecarte_et_amont; }
@test "[gitlab] la garde juge ce qui part : ni un chemin écarté, ni ce que l'amont a déjà" { _forge gitlab; scn_secret_ecarte_et_amont; }

scn_reference_interne() {
  _interne feature.txt "neuf"
  _lie
  local avant; avant="$(_refs)"
  printf 'Texte\n\nLCARS-Jalon-Source: 0123\n' > "$DESCR"
  _contribue
  _ko
  [[ "$output" == *"référence interne"* ]]
  printf 'Texte\n\nCo-authored-by: LCARS-engineer <x@lcars.local>\n' > "$DESCR"
  _contribue
  _ko
  run "$SUT" contribute run fleet/demo --branche contrib/x --titre "LCARS-Truc: x" --description-fichier "$T/description.md"
  _ko
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
}
@test "[github] un trailer LCARS- ou une attribution interne dans le texte donné : refus" { _forge github; scn_reference_interne; }
@test "[gitlab] un trailer LCARS- ou une attribution interne dans le texte donné : refus" { _forge gitlab; scn_reference_interne; }

# ─── 8. fork ────────────────────────────────────────────────────────────────────────────────────

scn_fork() {
  _fork
  _interne feature.txt "neuf"
  run "$SUT" contribute link fleet/demo tiers --fork moi/widget
  _ok
  [ "$(jq -r .push_repo "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json")" = moi/widget ]
  [ "$(jq -r .upstream_repo "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json")" = tiers/widget ]
  local U; U="$(up rev-parse main)"
  _contribue
  _ok
  run up rev-parse -q --verify refs/heads/contrib/x
  _ko
  local F="$T/remotes/moi/widget.git"
  [ "$(git -C "$F" rev-parse 'contrib/x^')" = "$U" ]
  [ "$(pr '.[0].target')" = tiers/widget ]
  [ "$(pr '.[0].head_repo')" = moi/widget ]
  [ "$(pr '.[0].base')" = main ]
  case "$FORGE_KIND" in
    github) grep -q -- "^CLI gh pr create --repo github.com/tiers/widget --base main --head moi:contrib/x " "$CALLS" ;;
    gitlab) grep -qF -- "CLI glab api --method POST projects/moi%2Fwidget/merge_requests --raw-field source_branch=contrib/x --raw-field target_branch=main --field target_project_id=1 " "$CALLS" ;;
  esac
  # the second contribution finds it again, in the fork
  _interne suite.txt "suite"
  _contribue
  _ok
  [ "$(_creations)" -eq 1 ]
  [ "$(git -C "$F" rev-list --count "$U..contrib/x")" -eq 2 ]
}
@test "[github] fork : la branche arrive dans le fork, la PR part du fork vers la base de l'amont" { _forge github; scn_fork; }
@test "[gitlab] fork : la branche arrive dans le fork, la MR part du fork vers la base de l'amont" { _forge gitlab; scn_fork; }

scn_fork_absent() {
  run "$SUT" contribute link fleet/demo tiers --fork moi/widget
  _ko
  [[ "$output" == *"n'existe pas — ce geste n'en crée pas"*"repo fork tiers/widget"* ]]
  refute grep -q 'repo fork\|repo create' "$CALLS"
  [ ! -e "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json" ]
}
@test "[github] un fork absent : refus, le geste n'en crée pas et nomme celui qui le fait" { _forge github; scn_fork_absent; }
@test "[gitlab] un fork absent : refus, le geste n'en crée pas et nomme celui qui le fait" { _forge gitlab; scn_fork_absent; }

scn_relier_autre_fork() {
  _fork
  _lie --fork moi/widget
  git clone -q --bare "$UP" "$T/remotes/autre-widget.git"
  mkdir -p "$T/remotes/autre"; mv "$T/remotes/autre-widget.git" "$T/remotes/autre/widget.git"
  run "$SUT" contribute link fleet/demo tiers --fork autre/widget
  _ko
  [[ "$output" == *"--remplacer"* ]]
  # relier sans rien nommer ne le déplace pas
  run "$SUT" contribute link fleet/demo tiers
  _ok
  [ "$(jq -r .push_repo "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json")" = moi/widget ]
  run "$SUT" contribute link fleet/demo tiers --fork autre/widget --remplacer
  _ok
  [ "$(jq -r .push_repo "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json")" = autre/widget ]
}
@test "[github] pousser dans un autre fork demande --remplacer ; relier sans le nommer le garde" { _forge github; scn_relier_autre_fork; }
@test "[gitlab] pousser dans un autre fork demande --remplacer ; relier sans le nommer le garde" { _forge gitlab; scn_relier_autre_fork; }

scn_pr_dun_autre_fork() {
  # somebody else's fork has an open PR/MR from a branch of the same name: it is not ours
  _fork
  _interne feature.txt "neuf"
  _lie --fork moi/widget
  printf '[{"target":"tiers/widget","head_repo":"autre/widget","branch":"contrib/x","base":"main","title":"sienne","body":"","url":"https://example.org/sienne"}]' > "$STUB_PRS"
  _contribue
  _ok
  [ "$(_creations)" -eq 1 ]
  [[ "$(tail -n 1 <<<"$output")" == *" -> $URL_PR/2" ]]
}
@test "[github] la PR d'un autre fork, de même nom de branche, n'est pas la nôtre" { _forge github; scn_pr_dun_autre_fork; }
@test "[gitlab] la MR d'un autre fork, de même nom de branche, n'est pas la nôtre" { _forge gitlab; scn_pr_dun_autre_fork; }

# ─── 9. continuer sa propre contribution ────────────────────────────────────────────────────────

scn_continuer() {
  _interne lib.txt "corrige"
  _lie
  _contribue
  _ok
  local url1 J1; url1="$(tail -n 1 <<<"$output")"; J1="$(up rev-parse contrib/x)"
  _interne suite.txt "suite"
  _interne lib.txt "corrige encore"
  # the base moves meanwhile: the branch does not follow it, and nothing of it comes in
  _amont tiers-neuf.txt "ajoute par le tiers"
  _geste fleet/demo --branche contrib/x --titre "La suite" --description-fichier "$DESCR"
  _ok
  local J2; J2="$(up rev-parse contrib/x)"
  [ "$(up rev-parse "$J2^")" = "$J1" ]
  [ "$(up diff --name-only "$J1" "$J2")" = "$(printf 'lib.txt\nsuite.txt')" ]
  [ "$(up show "$J2:lib.txt")" = "corrige encore" ]
  [ "$(up log -1 --format=%s "$J2")" = "La suite" ]
  [ "$(_creations)" -eq 1 ]
  [ "$(pr 'length')" -eq 1 ]
  [ "$(tail -n 1 <<<"$output")" = "$url1" ]
}
@test "[github] continuer : un commit en avance rapide, le neuf seul, la PR retrouvée et rapportée" { _forge github; scn_continuer; }
@test "[gitlab] continuer : un commit en avance rapide, le neuf seul, la MR retrouvée et rapportée" { _forge gitlab; scn_continuer; }

scn_reprise_pr() {
  _interne feature.txt "neuf"
  _lie
  touch "$STUB_FAIL_CREATE"
  _contribue
  _ko
  [[ "$output" == *"est POSEE, la PR/MR a echoue"*"le sas est gardé, l'envoi se relance"* ]]
  local J; J="$(up rev-parse contrib/x)"
  [ "$(_creations)" -eq 0 ]
  # the runtime retries the approved send, without a new yes: only the PR/MR is created
  _envoie
  _ok
  [ "$(up rev-parse contrib/x)" = "$J" ]
  [[ "$output" == *"porte déjà $J"*"rien n'est poussé"* ]]
  [ "$(_creations)" -eq 1 ]
  [[ "$(tail -n 1 <<<"$output")" == *" -> $URL_PR/1" ]]
  # and again: the same one found and reported, its text kept
  _envoie
  _ok
  [ "$(_creations)" -eq 1 ]
  [[ "$output" == *"existe deja — elle garde son texte"* ]]
  [[ "$(tail -n 1 <<<"$output")" == *" -> $URL_PR/1" ]]
  # « nothing new » is no new contribution: refused at time 1, no sas
  local ouverts; ouverts="$(_opens)"
  _sas
  _ko
  [[ "$output" == *"rien de neuf"*"n'est pas une nouvelle contribution"*"sans nouveau oui"* ]]
  [ "$(_opens)" = "$ouverts" ]
  [ "$(_creations)" -eq 1 ]
}
@test "[github] la PR en échec après la poussée : l'envoi relancé ne crée qu'elle ; « rien de neuf » n'ouvre pas de sas" { _forge github; scn_reprise_pr; }
@test "[gitlab] la MR en échec après la poussée : l'envoi relancé ne crée qu'elle ; « rien de neuf » n'ouvre pas de sas" { _forge gitlab; scn_reprise_pr; }

scn_branche_retiree() {
  # the PR/MR was merged, and its branch deleted over there: the name is free again
  _interne feature.txt "neuf"
  _lie
  _contribue
  _ok
  up update-ref -d refs/heads/contrib/x
  printf '[]' > "$STUB_PRS"
  _interne suite.txt "suite"
  local U; U="$(up rev-parse main)"
  _contribue
  _ok
  [ "$(up rev-parse 'contrib/x^')" = "$U" ]
  [ "$(_creations)" -eq 2 ]
}
@test "[github] une branche retirée côté forge se recrée, au-dessus de la base" { _forge github; scn_branche_retiree; }
@test "[gitlab] une branche retirée côté forge se recrée, au-dessus de la base" { _forge gitlab; scn_branche_retiree; }

scn_source_en_retard() {
  _interne feature.txt "neuf"
  local ancien; ancien="$(git -C "$W" rev-parse HEAD)"
  _interne suite.txt "suite"
  _lie
  _contribue
  _ok
  local J; J="$(up rev-parse contrib/x)"
  _contribue --source "$ancien"
  _ko
  [[ "$output" == *"ne contient pas celle de la contribution précédente"* ]]
  [ "$(up rev-parse contrib/x)" = "$J" ]
}
@test "[github] une source qui ne contient pas la contribution précédente : refus" { _forge github; scn_source_en_retard; }
@test "[gitlab] une source qui ne contient pas la contribution précédente : refus" { _forge gitlab; scn_source_en_retard; }

scn_projet_reintegre_lamont() {
  _interne feature.txt "neuf"
  _lie
  _contribue
  _ok
  local J; J="$(up rev-parse contrib/x)"
  # the project brings the third party's work in: a delta from the last source would carry it, under
  # the frozen identity
  _amont tiers-neuf.txt "ajoute par le tiers"
  git -C "$W" -c user.name=g -c user.email=g@lcars.local pull -q --no-rebase --no-edit "$UP" main
  git -C "$W" push -q origin main
  local avant; avant="$(_refs)"
  _contribue
  _ko
  [[ "$output" == *"a réintégré"*"autre branche"*"Rien n'est poussé"* ]]
  [ "$(up rev-parse contrib/x)" = "$J" ]
  [ "$(_refs)" = "$avant" ]
  # a new branch starts from the new common state: only the project's own change leaves
  _interne suite.txt "suite"
  local U; U="$(up rev-parse main)"
  _geste fleet/demo --branche contrib/y --titre "La suite" --description-fichier "$DESCR"
  _ok
  [ "$(up rev-parse 'contrib/y^')" = "$U" ]
  [ "$(up diff --name-only "$U" contrib/y)" = "$(printf 'feature.txt\nsuite.txt')" ]
}
@test "[github] le projet a réintégré l'amont depuis la contribution : refus, une nouvelle branche repart du bon état" { _forge github; scn_projet_reintegre_lamont; }
@test "[gitlab] le projet a réintégré l'amont depuis la contribution : refus, une nouvelle branche repart du bon état" { _forge gitlab; scn_projet_reintegre_lamont; }

scn_source() {
  _interne feature.txt "neuf"
  local ancien; ancien="$(git -C "$W" rev-parse HEAD)"
  _interne suite.txt "pas encore"
  _lie
  _contribue --source "$ancien"
  _ok
  [ "$(up diff --name-only main contrib/x)" = feature.txt ]
}
@test "[github] --source contribue un état de la face code, pas sa tête" { _forge github; scn_source; }
@test "[gitlab] --source contribue un état de la face code, pas sa tête" { _forge gitlab; scn_source; }

# ─── 10. jamais forcé, jamais la branche d'autrui ───────────────────────────────────────────────

scn_commit_dautrui() {
  _interne feature.txt "neuf"
  _lie
  _contribue
  _ok
  # somebody pushes on our branch
  local B="$T/branche"; git clone -q -b contrib/x "$UP" "$B"
  printf 'de quelqu un\n' > "$B/sien.txt"; git -C "$B" add -A
  git -C "$B" -c user.name=x -c user.email=x@x.org commit -q -m "sien"
  git -C "$B" push -q origin contrib/x
  local sien; sien="$(up rev-parse contrib/x)"
  _interne suite.txt "suite"
  local avant; avant="$(_refs)"
  _contribue
  _ko
  [[ "$output" == *"a reçu un commit que ce geste n'a pas posé"*"rien n'est écrasé"* ]]
  [ "$(up rev-parse contrib/x)" = "$sien" ]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 1 ]
}
@test "[github] la branche a reçu un commit que le geste n'a pas posé : refus, rien d'écrasé" { _forge github; scn_commit_dautrui; }
@test "[gitlab] la branche a reçu un commit que le geste n'a pas posé : refus, rien d'écrasé" { _forge gitlab; scn_commit_dautrui; }

scn_commit_pendant_la_lecture() {
  _interne feature.txt "neuf"
  _lie
  _contribue
  _ok
  # somebody pushes between the gesture's two reads of the branch
  local vrai sien; vrai="$(command -v git)"
  cat > "$STUBS/git" <<EOF
#!/usr/bin/env bash
"$vrai" "\$@"; rc=\$?
case " \$* " in
  *" ls-remote "*refs/heads/contrib/x*)
    c="\$(GIT_AUTHOR_NAME=x GIT_AUTHOR_EMAIL=x@x.org GIT_COMMITTER_NAME=x GIT_COMMITTER_EMAIL=x@x.org \
         "$vrai" -C "$UP" commit-tree 'contrib/x^{tree}' -p contrib/x -m sien)"
    "$vrai" -C "$UP" update-ref refs/heads/contrib/x "\$c" ;;
esac
exit \$rc
EOF
  chmod +x "$STUBS/git"
  _interne suite.txt "suite"
  _contribue
  rm -f "$STUBS/git"
  _ko
  [[ "$output" == *"a reçu un commit que ce geste n'a pas posé"*"rien n'est écrasé"* ]]
  sien="$(up rev-parse contrib/x)"
  [ "$(up log -1 --format=%s "$sien")" = sien ]
  [ "$(_creations)" -eq 1 ]
}
@test "[github] un commit d'autrui arrivé entre les deux lectures de la branche : refus, rien d'écrasé" { _forge github; scn_commit_pendant_la_lecture; }
@test "[gitlab] un commit d'autrui arrivé entre les deux lectures de la branche : refus, rien d'écrasé" { _forge gitlab; scn_commit_pendant_la_lecture; }

scn_branche_dautrui() {
  _interne feature.txt "neuf"
  _lie
  up branch contrib/x main
  local avant; avant="$(_refs)"
  _contribue
  _ko
  [[ "$output" == *"ce geste ne l'a jamais créée pour « fleet/demo »"* ]]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
}
@test "[github] une branche existante que le geste n'a jamais créée pour ce projet : refus" { _forge github; scn_branche_dautrui; }
@test "[gitlab] une branche existante que le geste n'a jamais créée pour ce projet : refus" { _forge gitlab; scn_branche_dautrui; }

scn_branche_dun_autre_projet() {
  # the state is per project: a branch made for another project is not ours here
  _interne feature.txt "neuf"
  _lie
  _contribue
  _ok
  mkdir -p "$HOMEDIR/.lcars/contribute/.etat"
  mv "$HOMEDIR/.lcars/contribute/.etat/fleet__demo.json" "$HOMEDIR/.lcars/contribute/.etat/fleet__autre.json"
  _interne suite.txt "suite"
  _contribue
  _ko
  [[ "$output" == *"jamais créée"* ]]
}
@test "[github] l'état des branches est par projet" { _forge github; scn_branche_dun_autre_projet; }
@test "[gitlab] l'état des branches est par projet" { _forge gitlab; scn_branche_dun_autre_projet; }

scn_etat_illisible() {
  # an unreadable state decides nothing: it could be saying the branch is ours
  _interne feature.txt "neuf"
  _lie
  _contribue
  _ok
  printf 'pas du json' > "$HOMEDIR/.lcars/contribute/.etat/fleet__demo.json"
  _interne suite.txt "suite"
  local avant; avant="$(_refs)"
  _contribue
  _ko
  [[ "$output" == *"état des contributions est illisible"* ]]
  [ "$(_refs)" = "$avant" ]
}
@test "[github] un état illisible : refus, rien de poussé" { _forge github; scn_etat_illisible; }
@test "[gitlab] un état illisible : refus, rien de poussé" { _forge gitlab; scn_etat_illisible; }

scn_autre_remote() {
  # the state is per push remote: the same name in another fork was not created by us
  _fork
  _interne feature.txt "neuf"
  _lie
  _contribue
  _ok
  git -C "$T/remotes/moi/widget.git" branch contrib/x main
  _lie --fork moi/widget --remplacer
  _contribue
  _ko
  [[ "$output" == *"jamais créée"* ]]
}
@test "[github] l'état des branches est par remote de poussée" { _forge github; scn_autre_remote; }
@test "[gitlab] l'état des branches est par remote de poussée" { _forge gitlab; scn_autre_remote; }

scn_base_comme_branche() {
  _interne feature.txt "neuf"
  _lie
  local avant; avant="$(_refs)"
  run "$SUT" contribute run fleet/demo --branche main --titre T --description-fichier "$DESCR"
  _ko
  [[ "$output" == *"est la base de la cible"* ]]
  [ "$(_refs)" = "$avant" ]
}
@test "[github] la base elle-même n'est pas une branche de contribution" { _forge github; scn_base_comme_branche; }
@test "[gitlab] la base elle-même n'est pas une branche de contribution" { _forge gitlab; scn_base_comme_branche; }

scn_sans_origine_commune() {
  # a project whose history does not contain the third party's: no merge base, no delta
  local N="$T/seul"; git init -q "$N"
  git -C "$N" remote add origin "$FORGE"
  printf 'x\n' > "$N/x.txt"; git -C "$N" add -A
  git -C "$N" -c user.name=g -c user.email=g@g commit -q -m "seul"
  git -C "$N" push -q --force origin HEAD:main
  _lie
  local avant; avant="$(_refs)"
  _contribue
  _ko
  [[ "$output" == *"aucun état de"* ]]
  [ "$(_refs)" = "$avant" ]
}
@test "[github] un projet sans origine commune avec l'amont : refus" { _forge github; scn_sans_origine_commune; }
@test "[gitlab] un projet sans origine commune avec l'amont : refus" { _forge gitlab; scn_sans_origine_commune; }

scn_amont_refuse_par_fsck() {
  _interne feature.txt "neuf"
  _lie
  # an old third party's history: a tree with a zero-padded mode, which reception checks refuse
  local b t c
  b="$(printf 'x\n' | up hash-object -w --stdin)"
  t="$(python3 -c "import sys, binascii; sys.stdout.buffer.write(b'0100644 f\0' + binascii.unhexlify('$b'))" \
        | up hash-object -t tree -w --stdin --literally)"
  c="$(GIT_AUTHOR_NAME=x GIT_AUTHOR_EMAIL=x@x.org GIT_COMMITTER_NAME=x GIT_COMMITTER_EMAIL=x@x.org \
        git -C "$UP" commit-tree "$t" -p main -m vieux)"
  up update-ref refs/heads/main "$c"
  local avant; avant="$(_refs)"
  _contribue
  _ko
  [[ "$output" == *"zeroPaddedFilemode"* ]]
  [[ "$output" == *"contrôle fsck"*"rien n'est poussé"* ]]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
}
@test "[github] un amont que le contrôle fsck refuse : la cause se lit, rien de poussé" { _forge github; scn_amont_refuse_par_fsck; }
@test "[gitlab] un amont que le contrôle fsck refuse : la cause se lit, rien de poussé" { _forge gitlab; scn_amont_refuse_par_fsck; }

# ─── les contraintes : ni jeton, ni prompt, ni hook, ni CLI manquant après coup ─────────────────

scn_sans_cli() {
  _interne feature.txt "neuf"
  _lie
  local avant; avant="$(_refs)"
  STUB_AUTH=1 _contribue
  _ko
  [[ "$output" == *"n'est pas authentifié"*"rien n'est poussé"* ]]
  [ "$(_refs)" = "$avant" ]
}
@test "[github] un CLI non authentifié se dit AVANT la poussée" { _forge github; scn_sans_cli; }
@test "[gitlab] un CLI non authentifié se dit AVANT la poussée" { _forge gitlab; scn_sans_cli; }

scn_lecture_pr_en_echec() {
  _interne feature.txt "neuf"
  _lie
  STUB_FIND_FAILS=1 _contribue
  _ko
  [[ "$output" == *"n'a pas pu etre lue"*"POSEE"* ]]
  [ "$(_creations)" -eq 0 ]
}
@test "[github] la lecture des PR en échec n'est pas « absente » : aucune création" { _forge github; scn_lecture_pr_en_echec; }
@test "[gitlab] la lecture des MR en échec n'est pas « absente » : aucune création" { _forge gitlab; scn_lecture_pr_en_echec; }

scn_ni_jeton_ni_prompt() {
  mkdir -p "$T/espion"
  cat > "$T/espion/git" <<EOF
#!/usr/bin/env bash
printf 'ARGV prompt=%s %s\n' "\${GIT_TERMINAL_PROMPT:-}" "\$*" >> "$CALLS"
exec $(command -v git) "\$@"
EOF
  chmod +x "$T/espion/git"
  _interne feature.txt "neuf"
  _lie
  PATH="$T/espion:$PATH" _contribue
  _ok
  grep -q "^ARGV prompt=0 .*fetch.*lcars-contribute-amont" "$CALLS"
  grep -q "^ARGV prompt=0 .*push lcars-contribute-poussee" "$CALLS"
  refute grep -qi "authorization\|token t" <(grep "^ARGV\|^CLI" "$CALLS")
  # the CLIs too: never a prompt, never a token in their argv
  grep -q '^PROMPT 1$' "$CALLS"
  refute grep -q -- '--force\| -f ' <(grep "^ARGV.* push " "$CALLS")
  refute grep -rqi 'token' "$HOMEDIR/.lcars/contribute"
}
@test "[github] aucun jeton en argument ni dans un fichier, aucun prompt, aucune poussée forcée" { _forge github; scn_ni_jeton_ni_prompt; }
@test "[gitlab] aucun jeton en argument ni dans un fichier, aucun prompt, aucune poussée forcée" { _forge gitlab; scn_ni_jeton_ni_prompt; }

scn_aucun_hook() {
  mkdir -p "$T/hooks"
  local h
  for h in reference-transaction pre-push post-checkout; do
    printf '#!/usr/bin/env bash\necho "HOOK %s $PWD" >> "%s"\n' "$h" "$CALLS" > "$T/hooks/$h"
    chmod +x "$T/hooks/$h"
  done
  _interne feature.txt "neuf"
  _lie
  git config --global core.hooksPath "$T/hooks"
  _contribue
  _ok
  # a SECOND contribution: the branch is now fetched too (every git call of the gesture is judged)
  git config --global --unset core.hooksPath
  _interne suite.txt "suite"
  git config --global core.hooksPath "$T/hooks"
  _contribue
  _ok
  # the remotes' own hooks run (premise: the hooks do run); the work repository's never
  refute grep -q "^HOOK .*/repo\.git" "$CALLS"
  grep -q "^HOOK reference-transaction $UP" "$CALLS"
}
@test "[github] aucun hook de l'humain ne tourne sur le dépôt de travail" { _forge github; scn_aucun_hook; }
@test "[gitlab] aucun hook de l'humain ne tourne sur le dépôt de travail" { _forge gitlab; scn_aucun_hook; }

scn_signature() {
  ssh-keygen -q -t ed25519 -N '' -f "$T/cle"
  git config --global gpg.format ssh
  git config --global user.signingkey "$T/cle.pub"
  git config --global commit.gpgsign true
  _interne feature.txt "neuf"
  _lie
  _contribue
  _ok
  up cat-file commit contrib/x | sed '/^$/q' | grep -q '^gpgsig'
}
@test "[github] commit.gpgsign de l'humain : le commit est signé (commit-tree l'ignorerait)" { _forge github; scn_signature; }
@test "[gitlab] commit.gpgsign de l'humain : le commit est signé (commit-tree l'ignorerait)" { _forge gitlab; scn_signature; }

# ─── les refus avant tout ───────────────────────────────────────────────────────────────────────

scn_arguments() {
  _lie
  run "$SUT" contribute run fleet/demo --titre T --description-fichier "$DESCR"
  _ko; [[ "$output" == *"usage"* ]]
  run "$SUT" contribute run fleet/demo --branche 'a..b' --titre T --description-fichier "$DESCR"
  _ko; [[ "$output" == *"n'est pas un nom de branche"* ]]
  run "$SUT" contribute run fleet/demo --branche -x --titre T --description-fichier "$DESCR"
  _ko; [[ "$output" == *"n'est pas un nom de branche"* ]]
  run "$SUT" contribute run fleet/demo --branche b --titre T --description-fichier "$T/absent"
  _ko; [[ "$output" == *"illisible ou vide"* ]]
  run "$SUT" contribute run fleet/demo --branche b --titre "$(printf 'x\033[2K')" --description-fichier "$DESCR"
  _ko; [[ "$output" == *"caractere de controle dans le titre"* ]]
  printf 'x\033[2K\n' > "$T/esc.md"
  run "$SUT" contribute run fleet/demo --branche b --titre T --description-fichier "$T/esc.md"
  _ko; [[ "$output" == *"caractere de controle dans la description"* ]]
  run "$SUT" contribute run fleet/autre --branche b --titre T --description-fichier "$DESCR"
  _ko; [[ "$output" == *"n'est pas lie"*"contribute link fleet/autre"* ]]
  run "$SUT" contribute nimporte
  _ko; [[ "$output" == *"sous-commande inconnue"* ]]
  [ "$(_creations)" -eq 0 ]
}
@test "[github] des arguments refusés avant tout" { _forge github; scn_arguments; }
@test "[gitlab] des arguments refusés avant tout" { _forge gitlab; scn_arguments; }

# ─── 12. rien ne change pour la publication ─────────────────────────────────────────────────────

scn_publication_a_part() {
  # a publication binding of the same project, elsewhere: neither read nor written
  local P="$HOMEDIR/.lcars/publish/fleet__demo.json"
  printf '{"host":"%s","dest_host":"%s","dest_repo":"zurp/ailleurs","base":"prod","publish_name":"Autre","publish_email":"autre@ailleurs.org","signe":false}' "$FORGE_KIND" "$FORGE_HOST" > "$P"
  local avant; avant="$(ls -lA --time-style=full-iso "$HOMEDIR/.lcars/publish"; cat "$P")"
  _interne feature.txt "neuf"
  run "$SUT" contribute link fleet/demo tiers
  _ok
  [ "$(jq -r .base "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json")" = main ]
  [ "$(jq -r .public_email "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json")" = nico@example.org ]
  _contribue
  _ok
  [ "$(up rev-parse 'contrib/x^')" = "$(up rev-parse main)" ]
  [ "$(ls -lA --time-style=full-iso "$HOMEDIR/.lcars/publish"; cat "$P")" = "$avant" ]
  # and the other way round: a contribution binding is no publication binding
  rm "$P"
  run "$SUT" publish list
  _ok
  [[ "$output" == *"aucune liaison"* ]]
  run "$SUT" publish run fleet/demo
  _ko
  [[ "$output" == *"n'est pas lie"* ]]
}
@test "[github] publication et contribution : chacune ses liaisons, ni lues ni écrites par l'autre" { _forge github; scn_publication_a_part; }
@test "[gitlab] publication et contribution : chacune ses liaisons, ni lues ni écrites par l'autre" { _forge gitlab; scn_publication_a_part; }

# ─── 12 bis. le sas : rien ne part au temps 1, J part tel quel au temps 2 ────────────────────────

_etat_tete() { # the head the gesture's state holds for the scenario's branch
  jq -r --arg r "$FORGE_HOST/tiers/widget" '.[$r]["contrib/x"].head' "$HOMEDIR/.lcars/contribute/.etat/fleet__demo.json"
}

scn_sas_rien_ne_part() {
  _interne lib.txt "corrige"
  _lie
  local avant U; avant="$(_refs)"; U="$(up rev-parse main)"
  LCARS_CONTRIBUTE_REQUESTER=fleet-demo-architect _sas
  _ok
  # nothing reached the third party: no ref moved, no PR/MR, no state written
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
  refute grep -q ' pr create\|--method POST' "$CALLS"
  [ ! -e "$HOMEDIR/.lcars/contribute/.etat/fleet__demo.json" ]
  # the sas: the base the third party has, J on top of it, and no branch named ops
  local sas="$SAS_STORE/sas.git" J
  J="$(git -C "$sas" rev-parse refs/heads/contribution)"
  [ "$(git -C "$sas" rev-parse refs/heads/base)" = "$U" ]
  [ "$(git -C "$sas" rev-parse "$J^")" = "$U" ]
  [ "$(git -C "$sas" for-each-ref --format='%(refname)' | sort)" = "$(printf 'refs/heads/base\nrefs/heads/contribution')" ]
  [ "$(git -C "$sas" diff --name-only "$U" "$J")" = lib.txt ]
  # what the door is given: project, branch, requester, destination, the human's directory; the text
  [ "$(cat "$SAS_STORE/opens")" = "fleet/demo|contrib/x|fleet-demo-architect|$FORGE_HOST/tiers/widget|$HOMEDIR/.lcars/contribute" ]
  [ "$(cat "$SAS_STORE/title")" = "Corrige le lib" ]
  [ "$(cat "$SAS_STORE/description")" = "$(cat "$DESCR")" ]
  [[ "$(tail -n 1 <<<"$output")" == "contribute run: sas de la branche contrib/x -> https://forge.lcars.test/lcars-sas/demo/pulls/1" ]]
  # typed at a terminal, the gesture names no pod; it is the same path
  _sas
  _ok
  [ "$(tail -n 1 "$SAS_STORE/opens" | cut -d'|' -f3)" = terminal ]
  [ "$(_refs)" = "$avant" ]
}
@test "[github] temps 1 : J et sa base vont dans le sas, rien ne part chez le tiers" { _forge github; scn_sas_rien_ne_part; }
@test "[gitlab] temps 1 : J et sa base vont dans le sas, rien ne part chez le tiers" { _forge gitlab; scn_sas_rien_ne_part; }

scn_sas_j_a_l_octet() {
  _interne lib.txt "corrige"
  _lie
  local U; U="$(up rev-parse main)"
  _sas
  _ok
  local J; J="$(git -C "$SAS_STORE/sas.git" rev-parse refs/heads/contribution)"
  # the third party moves before the yes: J is not rebuilt on it, it leaves as the sas holds it
  _amont tiers-neuf.txt "ajoute par le tiers"
  _envoie
  _ok
  [ "$(up rev-parse contrib/x)" = "$J" ]
  [ "$(up rev-parse "contrib/x^")" = "$U" ]
  [ "$(_etat_tete)" = "$J" ]
  [ "$(_creations)" -eq 1 ]
  [[ "$(tail -n 1 <<<"$output")" == *" -> $URL_PR/1" ]]
}
@test "[github] temps 2 : le sha poussé est J relu dans le sas, même si l'amont a bougé" { _forge github; scn_sas_j_a_l_octet; }
@test "[gitlab] temps 2 : le sha poussé est J relu dans le sas, même si l'amont a bougé" { _forge gitlab; scn_sas_j_a_l_octet; }

scn_sas_texte_edite() {
  _interne lib.txt "corrige"
  _lie
  _sas
  _ok
  local J; J="$(git -C "$SAS_STORE/sas.git" rev-parse refs/heads/contribution)"
  printf '## Corrigé par le capitaine\n\nLe texte du sas.\n' > "$T/edite.md"
  SAS_TITRE="Titre du capitaine" SAS_DESCR="$T/edite.md" _envoie
  _ok
  [ "$(pr '.[0].title')" = "Titre du capitaine" ]
  [ "$(pr '.[0].body')" = "$(cat "$T/edite.md")" ]
  # J's message is the one the captain saw in the sas: frozen at time 1
  [ "$(up log -1 --format=%B "$J")" = "$(printf 'Corrige le lib\n\n## Pourquoi\n\nLe *lib* etait faux.')" ]
}
@test "[github] le texte édité dans le sas crée la PR externe ; le message de J reste celui du temps 1" { _forge github; scn_sas_texte_edite; }
@test "[gitlab] le texte édité dans le sas crée la MR externe ; le message de J reste celui du temps 1" { _forge gitlab; scn_sas_texte_edite; }

scn_sas_texte_edite_refuse() {
  _interne lib.txt "corrige"
  _lie
  _sas
  _ok
  local avant; avant="$(_refs)"
  printf 'Le texte\n\nLCARS-Ticket: 12\n' > "$T/interne.md"
  SAS_DESCR="$T/interne.md" _envoie
  _ko
  [[ "$output" == *"référence interne"*"rien n'est poussé"* ]]
  printf 'Le texte SECRET-PLANTE\n' > "$T/secret.md"
  SAS_DESCR="$T/secret.md" _envoie
  _ko
  [[ "$output" == *"la garde REFUSE"*"le sas est gardé"* ]]
  SAS_TITRE="$(printf 'x\033[2K')" _envoie
  _ko
  [[ "$output" == *"caractere de controle dans le titre"* ]]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
  # the text fixed in the sas, the same J leaves
  _envoie
  _ok
  [ "$(_creations)" -eq 1 ]
}
@test "[github] le texte édité repasse la règle des références internes, la garde et le contrôle du titre" { _forge github; scn_sas_texte_edite_refuse; }
@test "[gitlab] le texte édité repasse la règle des références internes, la garde et le contrôle du titre" { _forge gitlab; scn_sas_texte_edite_refuse; }

scn_sas_tete_changee() {
  _interne lib.txt "corrige"
  _lie
  _sas
  _ok
  local avant; avant="$(_refs)"
  run "$SUT" contribute envoyer fleet/demo --branche contrib/x --depot "$SAS_STORE/sas.git" \
    --commit "$(up rev-parse main)" --source "$(cat "$SAS_STORE/source")" --titre T --description-fichier "$DESCR"
  _ko
  [[ "$output" == *"la tête du sas n'est pas"*"rien n'est poussé"* ]]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
}
@test "[github] temps 2 : un J qui n'est pas la tête du sas ne part pas" { _forge github; scn_sas_tete_changee; }
@test "[gitlab] temps 2 : un J qui n'est pas la tête du sas ne part pas" { _forge gitlab; scn_sas_tete_changee; }

scn_sas_approuve_attend() {
  _interne lib.txt "corrige"
  _lie
  touch "$SAS_STORE/refuse"
  local avant; avant="$(_refs)"
  _sas
  _ko
  [[ "$output" == *"APPROUVÉ et pas encore envoyé"* ]]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
  [ "$(_opens)" -eq 0 ]
}
@test "[github] une relance refusée par le sas (un oui attend son envoi) : refus dit, rien ne part" { _forge github; scn_sas_approuve_attend; }
@test "[gitlab] une relance refusée par le sas (un oui attend son envoi) : refus dit, rien ne part" { _forge gitlab; scn_sas_approuve_attend; }

scn_sas_etapes() {
  # the sas plays the two steps one by one, noting each before the next
  _interne feature.txt "neuf"
  _lie
  _sas
  _ok
  local J; J="$(git -C "$SAS_STORE/sas.git" rev-parse refs/heads/contribution)"
  # the pull request before the push: the branch does not carry J, nothing is opened
  _envoie --etape pr
  _ko
  [[ "$output" == *"ne porte pas $J"*"aucune PR/MR n'est ouverte"* ]]
  [ "$(_creations)" -eq 0 ]
  # the push alone: J on the branch, the last line says it, no PR/MR
  _envoie --etape poussee
  _ok
  [ "$(up rev-parse contrib/x)" = "$J" ]
  [ "$(tail -n 1 <<<"$output")" = "contribute envoyer: $FORGE_HOST/tiers/widget contrib/x = $J" ]
  [ "$(_creations)" -eq 0 ]
  # again: a branch that carries J is not pushed again, the same line
  _envoie --etape poussee
  _ok
  [[ "$output" == *"porte déjà $J"* ]]
  [ "$(tail -n 1 <<<"$output")" = "contribute envoyer: $FORGE_HOST/tiers/widget contrib/x = $J" ]
  # the PR/MR alone, with the sas's text
  _envoie --etape pr
  _ok
  [ "$(_creations)" -eq 1 ]
  [ "$(pr '.[0].title')" = "Corrige le lib" ]
  [[ "$(tail -n 1 <<<"$output")" == *" -> $URL_PR/1" ]]
  [ "$(up rev-parse contrib/x)" = "$J" ]
  # a step the gesture does not know
  _envoie --etape autre
  _ko
  [[ "$output" == *"--etape « autre » inconnue"* ]]
}
@test "[github] temps 2 en deux étapes : la poussée seule, puis la PR seule, sur une branche qui porte J" { _forge github; scn_sas_etapes; }
@test "[gitlab] temps 2 en deux étapes : la poussée seule, puis la MR seule, sur une branche qui porte J" { _forge gitlab; scn_sas_etapes; }

scn_sas_destination_figee() {
  _interne feature.txt "neuf"
  _lie
  _sas
  _ok
  local binding="$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json" avant
  # the door is handed the whole destination the correspondent gave the gesture, its name first
  [ "$(cat "$SAS_STORE/destination")" = "$(jq -r '[.name,.host,.dest_host,.upstream_repo,.push_repo,.base,.public_name,.public_email] | join("|")' "$binding")" ]
  [ "$(cut -d'|' -f1,3,5,6 "$SAS_STORE/destination")" = "tiers|$FORGE_HOST|tiers/widget|main" ]
  avant="$(_refs)"
  local keys='{correspondent: .name, host, dest_host, upstream_repo, push_repo, base, public_name, public_email}'
  # frozen for another push repository: the binding no longer gives it — exit 5, nothing leaves
  jq -c "$keys | .push_repo = \"moi/widget\"" "$binding" > "$T/figee.json"
  _envoie --destination-fichier "$T/figee.json"
  [ "$status" -eq 5 ] || { echo "$output"; return 1; }
  [[ "$output" == *"DESTINATION CHANGEE"*"push_repo : moi/widget -> tiers/widget"*"rien n'est poussé"* ]]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
  # frozen for another correspondent of the same project: refused the same way
  jq -c "$keys | .correspondent = \"autre\"" "$binding" > "$T/figee.json"
  _envoie --destination-fichier "$T/figee.json"
  [ "$status" -eq 5 ] || { echo "$output"; return 1; }
  [[ "$output" == *"DESTINATION CHANGEE"*"correspondent : autre -> tiers"* ]]
  [ "$(_refs)" = "$avant" ]
  # a sas opened before the frozen destination carries `dest` alone: compared on it
  printf '{"dest":"%s/moi/widget"}' "$FORGE_HOST" > "$T/ancien.json"
  _envoie --destination-fichier "$T/ancien.json" --etape poussee
  [ "$status" -eq 5 ] || { echo "$output"; return 1; }
  [ "$(_refs)" = "$avant" ]
  # unreadable: refused, nothing leaves
  printf 'pas du json' > "$T/illisible.json"
  _envoie --destination-fichier "$T/illisible.json"
  _ko
  [ "$status" -ne 5 ]
  [[ "$output" == *"destination figée est illisible"* ]]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
  # the destination the binding still gives: it leaves; the old form too
  jq -c "$keys" "$binding" > "$T/figee.json"
  _envoie --destination-fichier "$T/figee.json"
  _ok
  [ "$(_creations)" -eq 1 ]
  printf '{"dest":"%s/tiers/widget"}' "$FORGE_HOST" > "$T/ancien.json"
  _envoie --destination-fichier "$T/ancien.json"
  _ok
  [ "$(_creations)" -eq 1 ]
}
@test "[github] temps 2 : une liaison qui ne donne plus la destination figée est refusée (code 5), rien ne part" { _forge github; scn_sas_destination_figee; }
@test "[gitlab] temps 2 : une liaison qui ne donne plus la destination figée est refusée (code 5), rien ne part" { _forge gitlab; scn_sas_destination_figee; }

# ─── 13. les correspondants : plusieurs par projet, liés par starfleet ou le terminal, mesurés ───

_autre_cible() { # a second third party on the same forge, which the project does not come from
  mkdir -p "$T/remotes/autre"
  git clone -q --bare "$UP" "$T/remotes/autre/widget.git"
}
_corr() { printf '%s' "$HOMEDIR/.lcars/contribute/fleet__demo/$1.json"; }

scn_plusieurs_correspondants() {
  _autre_cible
  _interne feature.txt "neuf"
  _lie
  local premier; premier="$(cat "$(_corr tiers)")"
  # a second one, another target of the same forge (its owner is not the pool's: --forge names it)
  run "$SUT" contribute link fleet/demo ailleurs --cible "https://$FORGE_HOST/autre/widget" --forge pool
  _ok
  [ "$(jq -r .upstream_repo "$(_corr ailleurs)")" = autre/widget ]
  [ "$(jq -r .name "$(_corr ailleurs)")" = ailleurs ]
  # the first one is untouched, to the byte
  [ "$(cat "$(_corr tiers)")" = "$premier" ]
  [ "$(stat -c %a "$(_corr ailleurs)")" = 600 ]
  [ "$(stat -c %a "$HOMEDIR/.lcars/contribute/fleet__demo")" = 700 ]
  [ "$(stat -c %a "$HOMEDIR/.lcars/contribute")" = 700 ]
  # a name is a short slug, unique in the project: anything else is refused, nothing written
  local n
  for n in Tiers 'a/b' '../x' -x 1x 'a b' "$(printf 'x%.0s' {1..33})"; do
    run "$SUT" contribute link fleet/demo "$n" --cible "https://$FORGE_HOST/autre/widget" --forge pool
    _ko
  done
  [ "$(ls "$HOMEDIR/.lcars/contribute/fleet__demo" | sort | paste -sd' ')" = "ailleurs.json tiers.json" ]
  # two of them: a contribution that names none is refused, and the refusal lists them
  local avant; avant="$(_refs)"
  _contribue --essai
  _ko
  [[ "$output" == *"2 correspondants (ailleurs, tiers)"*"--correspondant"* ]]
  run "$SUT" contribute run fleet/demo --correspondant inconnu --branche contrib/x --titre T --description-fichier "$DESCR"
  _ko
  [[ "$output" == *"« inconnu » n'est pas un correspondant de « fleet/demo »"*"ailleurs, tiers"* ]]
  [ "$(_opens)" -eq 0 ]
  # named, each one goes to its own target
  _sas_vers ailleurs
  _ok
  [ "$(cut -d'|' -f1,5 "$SAS_STORE/destination")" = "ailleurs|autre/widget" ]
  _sas_vers tiers
  _ok
  [ "$(cut -d'|' -f1,5 "$SAS_STORE/destination")" = "tiers|tiers/widget" ]
  [ "$(_refs)" = "$avant" ]
  # the list reads both
  run "$SUT" contribute list fleet/demo
  _ok
  [[ "$output" == *"fleet/demo ailleurs : $FORGE_HOST/autre/widget"* ]]
  [[ "$output" == *"fleet/demo tiers : $FORGE_HOST/tiers/widget"* ]]
}
_sas_vers() { # time 1 alone, towards a named correspondent
  run "$SUT" contribute run fleet/demo --correspondant "$1" --branche contrib/x --titre "Corrige le lib" --description-fichier "$DESCR"
}
@test "[github] plusieurs correspondants : le second ne touche pas le premier ; un nom est un slug ; l'omettre avec deux est refusé et les liste" { _forge github; scn_plusieurs_correspondants; }
@test "[gitlab] plusieurs correspondants : le second ne touche pas le premier ; un nom est un slug ; l'omettre avec deux est refusé et les liste" { _forge gitlab; scn_plusieurs_correspondants; }

scn_sans_amont_une_cible() {
  # no upstream declared: a named target links all the same, and the declaration is not touched
  printf '{}\n' > "$LCARS_CODE_ROOT/demo/.lcars.json"
  local decl; decl="$(cat "$LCARS_CODE_ROOT/demo/.lcars.json")"
  run "$SUT" contribute link fleet/demo ost --cible "$FORGE_HOST/tiers/widget"
  _ok
  [ "$(jq -r '.dest_host + "/" + .upstream_repo' "$(_corr ost)")" = "$FORGE_HOST/tiers/widget" ]
  [ "$(cat "$LCARS_CODE_ROOT/demo/.lcars.json")" = "$decl" ]
  # an upstream declared: another target is linked beside it, and the upstream keeps its meaning
  _autre_cible
  printf '{"upstream":"https://%s/tiers/widget"}\n' "$FORGE_HOST" > "$LCARS_CODE_ROOT/demo/.lcars.json"
  decl="$(cat "$LCARS_CODE_ROOT/demo/.lcars.json")"
  run "$SUT" contribute link fleet/demo autre --cible "https://$FORGE_HOST/autre/widget.git" --forge pool
  _ok
  [ "$(jq -r .upstream_repo "$(_corr autre)")" = autre/widget ]
  [ "$(cat "$LCARS_CODE_ROOT/demo/.lcars.json")" = "$decl" ]
  # a target that is not one is refused before anything
  for c in "http://$FORGE_HOST/tiers/widget" "$FORGE_HOST/tiers" "https://$FORGE_HOST/tiers/widget?x=1" "https://$FORGE_HOST/tiers/../widget"; do
    run "$SUT" contribute link fleet/demo mauvaise --cible "$c"
    _ko
    [[ "$output" == *"--cible"* ]]
  done
  [ ! -e "$(_corr mauvaise)" ]
}
@test "[github] un projet sans amont se lie à une cible nommée ; avec un amont, à une autre cible ; la déclaration ne change pas" { _forge github; scn_sans_amont_une_cible; }
@test "[gitlab] un projet sans amont se lie à une cible nommée ; avec un amont, à une autre cible ; la déclaration ne change pas" { _forge gitlab; scn_sans_amont_une_cible; }

scn_qui_lie() {
  # the console's door names its pod; the terminal names none
  LCARS_CONTRIBUTE_REQUESTER=fleet-starfleet run "$SUT" contribute link fleet/demo tiers
  _ok
  [ "$(jq -r .linked_by "$(_corr tiers)")" = fleet-starfleet ]
  [[ "$(jq -r .linked_at "$(_corr tiers)")" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
  run "$SUT" contribute link fleet/demo tiers --remplacer
  _ok
  [ "$(jq -r .linked_by "$(_corr tiers)")" = terminal ]
  LCARS_CONTRIBUTE_REQUESTER='x y' run "$SUT" contribute link fleet/demo tiers
  _ko
  # no argument fixes the identity: it is the account's
  local o
  for o in --publish-name --publish-email --identite --nom --email; do
    run "$SUT" contribute link fleet/demo tiers "$o" Quelqu-un
    _ko
    [[ "$output" == *"option inconnue $o"* ]]
  done
  [ "$(jq -r '.public_name + " <" + .public_email + ">"' "$(_corr tiers)")" = "$WANT_ID" ]
  # unlinked: the file goes, nothing else
  local avant; avant="$(_refs)"
  run "$SUT" contribute unlink fleet/demo tiers
  _ok
  [[ "$output" == *"ne correspond plus avec « tiers »"* ]]
  [ ! -e "$(_corr tiers)" ]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
  run "$SUT" contribute unlink fleet/demo tiers
  _ko
  [[ "$output" == *"n'est pas un correspondant"* ]]
  run "$SUT" contribute run fleet/demo --branche b --titre T --description-fichier "$DESCR"
  _ko; [[ "$output" == *"n'est pas lie"* ]]
}
@test "[github] le correspondant note qui l'a lié et quand ; aucun argument ne fixe l'identité ; le retrait ne touche que son fichier" { _forge github; scn_qui_lie; }
@test "[gitlab] le correspondant note qui l'a lié et quand ; aucun argument ne fixe l'identité ; le retrait ne touche que son fichier" { _forge gitlab; scn_qui_lie; }

scn_mesure() {
  run "$SUT" contribute link fleet/demo tiers
  _ok
  local c; c="$(_corr tiers)"
  # the raw measure, its date, the capabilities deduced from it
  [ "$(jq -r .measure.at "$c")" = "$(jq -r .linked_at "$c")" ]
  [ "$(jq -r .measure.target.forge "$c")" = "$FORGE_KIND" ]
  [ "$(jq -r .measure.target.repo "$c")" = tiers/widget ]
  [ "$(jq -r .capabilities.push "$c")" = yes ]
  [ "$(jq -r .capabilities.open_pr_from_branch "$c")" = yes ]
  [ "$(jq -r .capabilities.comment_issue "$c")" = yes ]
  [ "$(jq -r .capabilities.attach "$c")" = yes ]
  # what the table marks « à mesurer » is unknown, never presumed
  [ "$(jq -r .capabilities.fork_create "$c")" = unknown ]
  [ "$(jq -r .capabilities.open_pr_from_fork "$c")" = unknown ]
  case "$FORGE_KIND" in
    github) [ "$(jq -r .measure.target.permissions.push "$c")" = true ]
            [ "$(jq -r .capabilities.open_issue "$c")" = unknown ]
            [ "$(jq -r .capabilities.fork_link "$c")" = no ] ;;
    gitlab) [ "$(jq -r .measure.target.access_level "$c")" = 30 ]
            [ "$(jq -r .capabilities.open_issue "$c")" = yes ]
            [ "$(jq -r .capabilities.fork_link "$c")" = unknown ] ;;
  esac
  [[ "$output" == *"Capacités mesurées : "*"push=yes"* ]]
  # a reader only: pushing is no capability; no member of a public project: commenting is unknown
  STUB_RIGHTS=lecture run "$SUT" contribute link fleet/demo tiers
  _ok
  [ "$(jq -r .capabilities.push "$c")" = no ]
  STUB_RIGHTS=non-membre run "$SUT" contribute link fleet/demo tiers
  _ok
  [ "$(jq -r .capabilities.comment_issue "$c")" = unknown ]
  [ "$(jq -r .capabilities.push "$c")" = no ]
  # the measure fails: nothing is linked, nothing written
  local avant; avant="$(cat "$c")"
  STUB_RIGHTS=echec run "$SUT" contribute link fleet/demo tiers
  _ko
  [[ "$output" == *"la mesure des droits du compte sur $FORGE_HOST/tiers/widget a échoué"*"rien n'est lié"* ]]
  [ "$(cat "$c")" = "$avant" ]
  STUB_RIGHTS=echec run "$SUT" contribute link fleet/demo neuf
  _ko
  [ ! -e "$(_corr neuf)" ]
  # an unreadable target is refused the same way
  run "$SUT" contribute link fleet/demo absente --cible "https://$FORGE_HOST/tiers/absent"
  _ko
  [ ! -e "$(_corr absente)" ]
}
@test "[github] la liaison mesure : la mesure brute, sa date, les capacités ; « à mesurer » est inconnu ; une mesure en échec ne lie rien" { _forge github; scn_mesure; }
@test "[gitlab] la liaison mesure : la mesure brute, sa date, les capacités ; « à mesurer » est inconnu ; une mesure en échec ne lie rien" { _forge gitlab; scn_mesure; }

scn_remesure() {
  _interne feature.txt "neuf"
  _lie
  local avant; avant="$(_refs)"
  # the rights no longer allow a push: refused before the sas, the dry run too, the cause names it
  STUB_RIGHTS=lecture _sas
  _ko
  [[ "$output" == *"la mesure des droits du compte sur $FORGE_HOST/tiers/widget ne permet plus d'y pousser"*"rien n'est créé, aucun sas"* ]]
  STUB_RIGHTS=lecture _contribue --essai
  _ko
  [[ "$output" == *"ne permet plus d'y pousser"* ]]
  # the measure fails: refused the same way
  STUB_RIGHTS=echec _sas
  _ko
  [[ "$output" == *"la mesure des droits du compte sur $FORGE_HOST/tiers/widget a échoué"*"aucun sas"* ]]
  [ "$(_opens)" -eq 0 ]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
  # measured on the push place: a fork that we can no longer push to refuses as well
  _fork
  _lie --fork moi/widget --remplacer
  STUB_RIGHTS=lecture _sas
  _ko
  [[ "$output" == *"sur $FORGE_HOST/moi/widget ne permet plus d'y pousser"* ]]
  # the rights back: it opens
  _sas
  _ok
  [[ "$output" == *"droits remesurés sur $FORGE_HOST/moi/widget"* ]]
  [ "$(_opens)" -eq 1 ]
}
@test "[github] au lancement, les droits sur la place de poussée sont remesurés : sans poussée, ou en échec, refus avant le sas" { _forge github; scn_remesure; }
@test "[gitlab] au lancement, les droits sur la place de poussée sont remesurés : sans poussée, ou en échec, refus avant le sas" { _forge gitlab; scn_remesure; }

_enregistre_sas() { # <state> [correspondent|-] [file] — a record of the runtime's, as `Sas` writes it
  mkdir -p "$HOMEDIR/.lcars/contribute/.sas"
  local corr=""
  [[ "${2:-tiers}" == - ]] || corr=",\"correspondent\":\"${2:-tiers}\""
  printf '{"repo":"fleet/demo","kind":"code","target":"contrib/x","sas":"lcars-sas/demo-1","pr":1,"url":"https://forge.lcars.test/lcars-sas/demo-1/pulls/1","state":"%s"%s}' \
    "$1" "$corr" > "$HOMEDIR/.lcars/contribute/.sas/${3:-fleet__demo@tiers@code@0123.json}"
}

scn_pas_sous_un_sas() {
  _autre_cible
  _lie
  local c avant
  c="$(_corr tiers)"; avant="$(cat "$c")"
  # open or approved, or a failed send that retries alone: neither relinked nor removed, the sas named
  local etat
  for etat in open failed; do
    _enregistre_sas "$etat"
    run "$SUT" contribute link fleet/demo tiers --cible "https://$FORGE_HOST/autre/widget" --forge pool --remplacer
    _ko
    [[ "$output" == *"visé par un sas pas encore envoyé"*"https://forge.lcars.test/lcars-sas/demo-1/pulls/1"* ]]
    run "$SUT" contribute link fleet/demo tiers
    _ko
    run "$SUT" contribute unlink fleet/demo tiers
    _ko
    [[ "$output" == *"visé par un sas pas encore envoyé"*"lcars-sas/demo-1/pulls/1"* ]]
    [ "$(cat "$c")" = "$avant" ]
  done
  # a record that names no correspondent, or that cannot be read, may target it: it blocks too
  _enregistre_sas open -
  run "$SUT" contribute unlink fleet/demo tiers
  _ko
  printf 'pas du json' > "$HOMEDIR/.lcars/contribute/.sas/fleet__demo@tiers@code@0123.json"
  run "$SUT" contribute unlink fleet/demo tiers
  _ko
  [[ "$output" == *"illisible"* ]]
  # another correspondent's sas, or another project's, does not
  _enregistre_sas open ailleurs
  printf '{"repo":"fleet/autre","correspondent":"tiers","state":"open","sas":"x","pr":1}' > "$HOMEDIR/.lcars/contribute/.sas/fleet__autre@tiers@code@0123.json"
  run "$SUT" contribute link fleet/demo tiers
  _ok
  # sent or refused (closed) no longer blocks
  for etat in sent refused; do
    _enregistre_sas "$etat"
    run "$SUT" contribute link fleet/demo tiers
    _ok
  done
  run "$SUT" contribute unlink fleet/demo tiers
  _ok
  [ ! -e "$c" ]
}
@test "[github] un correspondant visé par un sas pas encore envoyé ne se relie ni ne se retire ; envoyé ou fermé, il ne bloque plus" { _forge github; scn_pas_sous_un_sas; }
@test "[gitlab] un correspondant visé par un sas pas encore envoyé ne se relie ni ne se retire ; envoyé ou fermé, il ne bloque plus" { _forge gitlab; scn_pas_sous_un_sas; }

scn_correspondant_retire_a_l_envoi() {
  _interne feature.txt "neuf"
  _lie
  _sas
  _ok
  jq -c '{correspondent: .name, host, dest_host, upstream_repo, push_repo, base, public_name, public_email}' "$(_corr tiers)" > "$T/figee.json"
  rm "$(_corr tiers)"
  local avant; avant="$(_refs)"
  _envoie --correspondant tiers --destination-fichier "$T/figee.json"
  [ "$status" -eq 5 ] || { echo "$output"; return 1; }
  [[ "$output" == *"DESTINATION CHANGEE"*"« tiers »"*"n'existe plus"*"rien n'est poussé"* ]]
  [ "$(_refs)" = "$avant" ]
  [ "$(_creations)" -eq 0 ]
}
@test "[github] temps 2 : un correspondant retiré depuis l'ouverture du sas refuse l'envoi (code 5), rien ne part" { _forge github; scn_correspondant_retire_a_l_envoi; }
@test "[gitlab] temps 2 : un correspondant retiré depuis l'ouverture du sas refuse l'envoi (code 5), rien ne part" { _forge gitlab; scn_correspondant_retire_a_l_envoi; }

# ─── 14. l'aide ─────────────────────────────────────────────────────────────────────────────────

@test "l'aide décrit le geste, ses options, et ce qu'il ne fait pas" {
  run "$SUT"
  _ok
  local o
  for o in "contribute link" "contribute unlink" "contribute list" "contribute run" "contribute envoyer" \
           SAS --cible --correspondant --fork --base --forge \
           --remplacer --branche --titre --description-fichier --source --admettre --admissions --essai; do
    [[ "$output" == *"$o"* ]] || { echo "absent de l'aide : $o"; return 1; }
  done
  [[ "$output" == *"il ne cree pas de fork"* ]]
  [[ "$output" == *"il ne"*"pousse pas sur la branche d'autrui"* ]]
}
