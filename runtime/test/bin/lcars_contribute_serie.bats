#!/usr/bin/env bats
# bats tests for `lcars contribute serie` and `lcars contribute envoyer-serie` — une série de commits
# vers un correspondant, par le sas
#
# Real git end to end: the third party (`tiers/widget`), our fork (`moi/widget`) and the internal
# forge are bare repositories on disk; `https://<forge>/` reaches them through an `insteadOf` in the
# test HOME's gitconfig. The LOT is a git bundle the suite builds on a base B of the third party, from
# commits written as the fleet writes them (an internal author, `LCARS-` trailers), and publishes in
# the project's workshop face. The REAL `lcars` and `forge-cli.sh` run, over one double of `gh` and
# `glab` on the PATH that plays the third party's API: rights, branches (read in the bare repositories,
# protection from STUB_PROTEGEES), the fork network, PR/MR (kept in a file) and their commits (read in
# git), the rules that cover the name of a branch to create from STUB_REGLES (wildcard patterns; on
# GitHub the double matches them as the forge does, on GitLab it lists them with the protected branches,
# and forge-cli matches; STUB_REGLES_ECHEC makes that read fail). The release is doubled for its doors; its scan refuses the marker SECRET-PLANTE in what it is
# given, so that a refusal proves WHAT was judged.
#
# Time 1 (`contribute serie`) hands the sas door (`tool sas-open`) B and the series re-signed: the
# double lays them in a bare repository, the sas, and keeps what it was given. Time 2 is played here as
# the runtime plays it on the captain's yes (`ProjectContribute.Sas.Series`): one step at a time, the
# head read in the sas — the sas's own bookkeeping is witnessed in ExUnit
# (`project_contribute_sas_series_test.exs`).
#
# Every scenario runs on both forges: a `scn_*` function, and one @test per forge.

load ../support/refute

setup() {
  T="$BATS_TEST_TMPDIR"
  HOMEDIR="$T/home"; mkdir -p "$HOMEDIR/.lcars/contribute/fleet__demo"
  export HOME="$HOMEDIR"
  export GIT_CONFIG_NOSYSTEM=1
  unset GIT_CONFIG_GLOBAL GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL \
        GIT_AUTHOR_DATE GIT_COMMITTER_DATE
  git config --global init.defaultBranch main

  BIN="$T/bin"; mkdir -p "$BIN"
  cp "$BATS_TEST_DIRNAME/../../bin/lcars" "$BIN/lcars"
  cp "$BATS_TEST_DIRNAME/../../bin/forge-cli.sh" "$BIN/forge-cli.sh"
  cp "$BATS_TEST_DIRNAME/../../bin/publish-rules.sh" "$BIN/publish-rules.sh"
  export LCARS_FACTS_SH="$BATS_TEST_DIRNAME/../../services/lib/facts.sh"
  SUT="$BIN/lcars"

  # the internal forge: the project and its workshop face
  FORGE="$T/forge/fleet/demo.git"; mkdir -p "$(dirname "$FORGE")"
  git init -q --bare "$FORGE"
  W="$T/atelier"; git init -q "$W"
  git -C "$W" checkout -q --orphan workshop
  printf 'notes\n' > "$W/README.md"
  git -C "$W" add -A
  git -C "$W" -c user.name=g -c user.email=g@lcars.local commit -q -m "atelier"
  git -C "$W" push -q "$FORGE" workshop
  printf 'FORGE_BASE_URL=file://%s/forge\nFORGE_BOT_LOGIN=system_starfleet\n' "$T" > "$HOMEDIR/fleet.env"
  export LCARS_FLEET_ENV="$HOMEDIR/fleet.env"
  export LCARS_AUTHORITY_ASK_BIN="$T/ask"
  printf '#!/usr/bin/env bash\nprintf "t\\n"\n' > "$LCARS_AUTHORITY_ASK_BIN"; chmod +x "$LCARS_AUTHORITY_ASK_BIN"
  export LCARS_CODE_ROOT="$T/projects"; mkdir -p "$LCARS_CODE_ROOT/demo"

  cat > "$T/release" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *Roster.eval_main*) printf '%s\n' system_architect fleet_engineer ;;
  *workshop_branch*) echo workshop ;;
  *code_branch*) echo main ;;
  *ContributeSas.eval_open*)
    rm -rf "$SAS_STORE/sas.git"; git init -q --bare "$SAS_STORE/sas.git"
    git -C "$LCARS_SAS_GIT_DIR" push -q "$SAS_STORE/sas.git" \
        "$LCARS_SAS_BASE:refs/heads/base" "$LCARS_SAS_COMMIT:refs/heads/contribution" || exit 1
    printf '%s|%s|%s|%s|%s|%s\n' "${LCARS_SAS_KIND:-}" "${LCARS_SAS_TARGET:-}" "${LCARS_SAS_PLACE:-}" \
      "${LCARS_SAS_LOT:-}" "${LCARS_SAS_CAPACITES:-}" "${LCARS_SAS_BRANCH:-}" > "$SAS_STORE/sorte"
    printf '%s\n' "$LCARS_SAS_SERIE" > "$SAS_STORE/serie"
    printf '%s' "${LCARS_SAS_CONSTATS:-}" > "$SAS_STORE/constats"
    printf '%s\n' "$LCARS_SAS_SOURCE" > "$SAS_STORE/source"
    printf '%s\n' "$LCARS_SAS_BASE" > "$SAS_STORE/base"
    printf '%s\n' "$LCARS_SAS_DEST" > "$SAS_STORE/dest"
    printf '%s\n' "$LCARS_SAS_TITLE" > "$SAS_STORE/title"; cp "$LCARS_SAS_DESCRIPTION_FILE" "$SAS_STORE/description"
    printf '%s|%s|%s\n' "$LCARS_SAS_REPO" "$LCARS_SAS_CORRESPONDENT" "$LCARS_SAS_DEST_PUSH" >> "$SAS_STORE/opens"
    echo "contribute serie: sas lcars-sas/demo ouvert — RIEN n'est parti chez le tiers"
    echo "contribute serie: sas de la série $LCARS_SAS_BRANCH -> https://forge.lcars.test/lcars-sas/demo/pulls/1" ;;
  *SecretScan*)
    rc=0
    from="${LCARS_SCAN_FROM:-$(git hash-object -t tree /dev/null)}"
    printf '%s %s\n' "$from" "$LCARS_SCAN_TO" >> "$SAS_STORE/scans"
    while IFS= read -r p; do
      if git -C "$LCARS_SCAN_GIT_DIR" cat-file blob "$LCARS_SCAN_TO:$p" | grep -q SECRET-PLANTE; then
        printf 'REFUS\t%s\tmarqueur\t1\tSECRET-***\n' "$p"; rc=3
      fi
    done < <(git -C "$LCARS_SCAN_GIT_DIR" diff-tree -r --name-only "$from" "$LCARS_SCAN_TO")
    exit "$rc" ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$T/release"
  export LCARS_FLEET_BIN="$T/release"
  export SAS_STORE="$T/sas"; mkdir -p "$SAS_STORE"

  # the third party's API: one double for both CLIs
  STUBS="$T/stubs"; mkdir -p "$STUBS"
  export STUB_DIR="$T/tiers" STUB_REMOTES="$T/remotes"; mkdir -p "$STUB_DIR" "$STUB_REMOTES"
  cat > "$STUBS/forge-stub" <<'EOF'
#!/usr/bin/env python3
import fnmatch, json, os, subprocess, sys, urllib.parse
cli, argv = os.path.basename(sys.argv[0]), sys.argv[1:]
D, R = os.environ["STUB_DIR"], os.environ["STUB_REMOTES"]
gh = cli == "gh"
with open(os.path.join(D, "calls"), "a") as fh: fh.write("CLI %s %s\n" % (cli, " ".join(argv)))
def die(msg, code=1): sys.stderr.write(msg + "\n"); sys.exit(code)
def out(obj): sys.stdout.write(json.dumps(obj) + "\n"); sys.exit(0)
def opt(name): return argv[argv.index(name) + 1] if name in argv else None
NOT_FOUND = "gh: Not Found (HTTP 404)" if gh else "glab: 404 Not found (HTTP 404)"
IDS = {"tiers/widget": 1, "moi/widget": 2}
for i, r in enumerate(sorted(json.load(open(os.path.join(os.environ["STUB_DIR"], "forks.json"))) if os.path.exists(os.path.join(os.environ["STUB_DIR"], "forks.json")) else [])):
    IDS[r] = 3 + i
def repo_of(key):
    if key.isdigit(): return [r for r, i in IDS.items() if str(i) == key][0]
    return urllib.parse.unquote(key)
def bare(repo): return os.path.join(R, repo + ".git")
def exists(repo): return os.path.isdir(bare(repo))
def git(*args):
    return subprocess.run(["git"] + list(args), capture_output=True, text=True)
def head_of(repo, branch):
    r = git("-C", bare(repo), "rev-parse", "--verify", "-q", "refs/heads/" + branch)
    return r.stdout.strip() if r.returncode == 0 else None
DEFAULT = os.environ.get("STUB_DEFAULT", "main")
PROTECTED = os.environ.get("STUB_PROTEGEES", "").split()
RULES = os.environ.get("STUB_REGLES", "").split()
def rules_read():
    if os.environ.get("STUB_REGLES_ECHEC"): die("%s: Forbidden (HTTP 403)" % cli)
rights = os.environ.get("STUB_RIGHTS", "")
prs_path = os.path.join(D, "prs.json")
prs = json.load(open(prs_path)) if os.path.exists(prs_path) else []
def save(): json.dump(prs, open(prs_path, "w"))
# moi/widget is a fork of the target; so is a fork the double made (`contribute fork`'s time 2)
made = json.load(open(os.path.join(D, "forks.json"))) if os.path.exists(os.path.join(D, "forks.json")) else {}
def fork_info(repo):
    if os.environ.get("STUB_PAS_FORK"): return None
    if repo == "moi/widget" or repo in made: return {"id": 1, "full_name": "tiers/widget"}
    return None
def make_fork(target, owner, name):
    new = owner + "/" + name
    if new not in IDS: IDS[new] = 3 + len(made)
    os.makedirs(os.path.dirname(bare(new)), exist_ok=True)
    subprocess.run(["git", "clone", "-q", "--bare", bare(target), bare(new)], check=True, capture_output=True)
    made[new] = target
    json.dump(made, open(os.path.join(D, "forks.json"), "w"))
    with open(os.path.join(D, "calls"), "a") as fh: fh.write("FORK-CREATE %s\n" % new)
    return new
def pr_commits(p):
    v = os.path.join(D, "vue.git")
    if not os.path.isdir(v): git("init", "-q", "--bare", v)
    git("-C", v, "fetch", "-q", bare(p["head_repo"]), "+refs/heads/%s:refs/h" % p["branch"])
    git("-C", v, "fetch", "-q", bare(p["target"]), "+refs/heads/%s:refs/b" % p["base"])
    lines = git("-C", v, "rev-list", "--reverse", "--topo-order", "--parents", "refs/b..refs/h").stdout.split("\n")
    return [(l.split()[0], l.split()[1:]) for l in lines if l.strip()]
def create(head_repo, target, branch, base, title, body):
    if os.path.exists(os.path.join(D, "pr-echoue")):
        os.remove(os.path.join(D, "pr-echoue")); die("HTTP 502: boom")
    n = len(prs) + 1
    url = ("https://github.com/%s/pull/%d" % (target, n)) if gh else ("https://gitlab.example.org/%s/-/merge_requests/%d" % (target, n))
    prs.append({"number": n, "target": target, "head_repo": head_repo, "branch": branch, "base": base,
                "title": title, "body": body, "url": url})
    save()
    with open(os.path.join(D, "calls"), "a") as fh: fh.write("CREATE %s %s -> %s %s\n" % (head_repo, branch, target, base))
    return n, url
if argv[:2] == ["auth", "status"]: sys.exit(0)
# ── the default branch (`forge-cli default-branch`)
if argv[:2] == ["repo", "view"]:
    repo = argv[2].split("/", 1)[1] if gh else argv[2]
    if not exists(repo): die("could not resolve repository: not found")
    if gh: print(DEFAULT); sys.exit(0)
    out({"default_branch": DEFAULT})
# ── the PR/MR of GitHub's CLI
if gh and argv[:2] == ["pr", "list"]:
    target = opt("--repo").split("/", 1)[1]
    out([{"url": p["url"], "isCrossRepository": p["head_repo"] != target,
          "headRepositoryOwner": {"login": p["head_repo"].split("/")[0]}} for p in prs
         if p["target"] == target and p["branch"] == opt("--head") and p["base"] == opt("--base")])
if gh and argv[:2] == ["pr", "create"]:
    target = opt("--repo").split("/", 1)[1]
    head = opt("--head")
    head_repo = head.split(":")[0] + "/widget" if ":" in head else target
    n, url = create(head_repo, target, head.split(":", 1)[-1], opt("--base"), opt("--title"), open(opt("--body-file")).read())
    print(url); sys.exit(0)
if gh and argv[:2] == ["pr", "view"]:
    p = [p for p in prs if p["number"] == int(argv[2])]
    if not p: die("GraphQL: Could not resolve to a PullRequest with the number of %s." % argv[2])
    ci = os.environ.get("STUB_CI", "")
    checks = [{"__typename": "CheckRun", "status": "IN_PROGRESS", "conclusion": None}] if ci == "pending" else []
    out({"state": "OPEN", "mergeable": "MERGEABLE", "statusCheckRollup": checks})
if argv[0] != "api": die("appel inconnu: %s %s" % (cli, " ".join(argv)), 64)
# ── the API
args = [a for a in argv[1:] if not a.startswith("--") and a != opt("--hostname") and a != opt("--method")
        and not (argv[argv.index(a) - 1] in ("--raw-field", "--field"))]
path = args[0]
method = opt("--method") or "GET"
p, _, query = path.partition("?")
seg = p.split("/")
me = {"login": "lordzurp", "username": "lordzurp", "id": 649210}
if p == "user":
    if "--include" in argv: sys.stdout.write("HTTP/2.0 200 OK\r\nX-Oauth-Scopes: gist, repo\r\n\r\n")
    out(me)
if p == "user/emails":
    out([{"email": "nico@example.org", "primary": True, "visibility": "private"}])
def fields():
    return dict(argv[i + 1].split("=", 1) for i, a in enumerate(argv) if a in ("--raw-field", "--field"))
push = rights != "lecture"
if gh and seg[0] == "repos" and len(seg) >= 3:
    repo = seg[1] + "/" + seg[2]
    if not exists(repo): die(NOT_FOUND)
    if len(seg) == 3:
        d = {"id": IDS[repo], "full_name": repo, "default_branch": DEFAULT, "archived": False, "visibility": "public",
             "has_issues": True, "owner": {"type": "User"}, "fork": fork_info(repo) is not None,
             "permissions": {"admin": False, "maintain": False, "push": push, "triage": push, "pull": True}}
        f = fork_info(repo)
        if f: d["parent"], d["source"] = f, f
        out(d)
    if seg[3:] == ["forks"] and method == "POST":
        f = fields()
        out({"full_name": make_fork(repo, f.get("organization") or me["login"], f.get("name") or seg[2])})
    if len(seg) == 5 and seg[3] == "branches":
        b = urllib.parse.unquote(seg[4]); h = head_of(repo, b)
        if not h: die(NOT_FOUND)
        out({"name": b, "commit": {"sha": h}, "protected": b in PROTECTED})
    if len(seg) == 6 and seg[3:5] == ["rules", "branches"]:
        rules_read()
        b = urllib.parse.unquote(seg[5])
        out([{"type": t, "ruleset_source_type": "Repository", "ruleset_source": repo, "ruleset_id": 40 + i}
             for i, r in enumerate(RULES) if fnmatch.fnmatchcase(b, r) for t in ("creation", "update")])
    if len(seg) == 6 and seg[3] == "pulls" and seg[5] == "commits":
        pr = [x for x in prs if x["number"] == int(seg[4]) and x["target"] == repo][0]
        out([{"sha": s, "parents": [{"sha": u} for u in ups]} for s, ups in pr_commits(pr)])
if not gh and seg[0] == "projects":
    repo = repo_of(seg[1])
    if not exists(repo): die(NOT_FOUND)
    if len(seg) == 2:
        d = {"id": IDS[repo], "path_with_namespace": repo, "default_branch": DEFAULT, "archived": False,
             "visibility": "public", "issues_access_level": "enabled", "merge_requests_access_level": "enabled",
             "snippets_access_level": "enabled"}
        f = fork_info(repo)
        if f: d["forked_from_project"] = {"id": f["id"]}
        out(d)
    if seg[2:4] == ["members", "all"]:
        out({"access_level": 30 if push else 20})
    if seg[2:] == ["fork"] and method == "POST":
        f = fields()
        out({"path_with_namespace": make_fork(repo, f.get("namespace_path") or me["username"], f.get("path") or repo.split("/")[-1])})
    if seg[2:4] == ["repository", "branches"]:
        b = urllib.parse.unquote("/".join(seg[4:])); h = head_of(repo, b)
        if not h: die(NOT_FOUND)
        out({"name": b, "commit": {"id": h}, "protected": b in PROTECTED})
    if seg[2:] == ["protected_branches"]:
        rules_read()
        out([{"id": i + 1, "name": n} for i, n in enumerate(PROTECTED + RULES)])
    if seg[2] == "merge_requests" and len(seg) == 3 and method == "POST":
        f = dict(argv[i + 1].split("=", 1) for i, a in enumerate(argv) if a in ("--raw-field", "--field"))
        target = repo_of(f["target_project_id"])
        n, url = create(repo, target, f["source_branch"], f["target_branch"], f["title"], open(f["description"][1:]).read())
        out({"iid": n, "web_url": url})
    if seg[2] == "merge_requests" and len(seg) == 3:
        q = urllib.parse.parse_qs(query)
        out([{"iid": x["number"], "web_url": x["url"], "source_project_id": IDS[x["head_repo"]]} for x in prs
             if x["target"] == repo and x["branch"] == q["source_branch"][0] and x["base"] == q["target_branch"][0]])
    if seg[2] == "merge_requests" and len(seg) >= 4:
        pr = [x for x in prs if x["number"] == int(seg[3]) and x["target"] == repo]
        if not pr: die(NOT_FOUND)
        if len(seg) == 4:
            ci = os.environ.get("STUB_CI", "")
            out({"iid": pr[0]["number"], "state": "opened", "has_conflicts": False, "detailed_merge_status": "mergeable",
                 "merge_status": "can_be_merged", "head_pipeline": {"status": "running"} if ci == "pending" else None})
        if seg[4] == "commits":
            out([{"id": s, "parent_ids": ups} for s, ups in reversed(pr_commits(pr[0]))])
die("api inconnue: %s %s" % (method, path), 64)
EOF
  chmod +x "$STUBS/forge-stub"
  ln -s forge-stub "$STUBS/gh"; ln -s forge-stub "$STUBS/glab"
  export PATH="$STUBS:$PATH"

  DESCR="$T/description.md"
  printf '## Capteur\n\nAjoute le capteur et sa documentation (#258).\n' > "$DESCR"
}

# The scenario's forge, the third party on it, and the correspondent `tiers` as `lcars contribute link`
# writes it: the target tiers/widget, base main, pushing to the target itself (or to <push_repo>).
_forge() { # github|gitlab [push_repo]
  FORGE_KIND="$1"
  case "$1" in
    github) FORGE_HOST=github.com ;;
    gitlab) FORGE_HOST=gitlab.example.org ;;
  esac
  git config --global url."file://$STUB_REMOTES/".insteadOf "https://$FORGE_HOST/"
  _correspondant "${2:-tiers/widget}"

  UP="$STUB_REMOTES/tiers/widget.git"; mkdir -p "$(dirname "$UP")"
  git init -q --bare "$UP"
  A="$T/amont"; git clone -q "$UP" "$A" 2>/dev/null
  printf 'demo\n' > "$A/README.md"; printf 'ligne\n' > "$A/lib.txt"
  git -C "$A" add -A
  git -C "$A" -c user.name=tiers -c user.email=tiers@tiers.org commit -q -m "init de l'amont"
  git -C "$A" push -q origin main
  B="$(git -C "$A" rev-parse HEAD)"
}

_correspondant() { # <push_repo>
  cat > "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json" <<EOF
{"name":"tiers","forge":"pool","host":"$FORGE_KIND","dest_host":"$FORGE_HOST","upstream_repo":"tiers/widget",
 "push_repo":"$1","base":"main","public_name":"Ti nicO","public_email":"nico@example.org"}
EOF
  jq '{correspondent: .name} + (. | {host, dest_host, upstream_repo, push_repo, base, public_name, public_email})' \
    "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json" > "$T/destination.json"
}

# The frozen destination the next sas will carry: the correspondent as it is now.
_correspondant_relu() {
  jq '{correspondent: .name} + (. | {host, dest_host, upstream_repo, push_repo, base, public_name, public_email})' \
    "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json" > "$T/destination.json"
}

_fork() { # our fork moi/widget: the third party's history, under another owner
  mkdir -p "$STUB_REMOTES/moi"
  git clone -q --bare "$UP" "$STUB_REMOTES/moi/widget.git"
}

_amont() { # _amont <fichier> <contenu> [branche] — the third party moves a branch, without us
  git -C "$A" fetch -q origin
  git -C "$A" checkout -q -B "${3:-main}" "origin/${3:-main}"
  printf '%s\n' "$2" > "$A/$1"
  git -C "$A" add -A
  git -C "$A" -c user.name=tiers -c user.email=tiers@tiers.org commit -q -m "amont $1"
  git -C "$A" push -q origin "${3:-main}"
}

_designee() { # _designee <branche> — the maintainer opens the branch for us, at B
  git -C "$UP" branch "$1" "$B"
}

# THE LOT: commits written as the fleet writes them, on <base>, bundled, published in the workshop at
# amont/258/serie.bundle. LOT_COMMITS: « fichier=contenu » words, one commit each (default two).
_lot() { # _lot [base]
  local base="${1:-$B}" L="$T/lot" spec f
  rm -rf "$L"; git clone -q "$UP" "$L" 2>/dev/null
  git -C "$L" fetch -q "$UP" "$base" 2>/dev/null || true
  git -C "$L" checkout -q -B serie "$base"
  for spec in ${LOT_COMMITS:-capteur.txt=capteur README.md=documente}; do
    f="${spec%%=*}"; mkdir -p "$(dirname "$L/$f")"; printf '%s\n' "${spec#*=}" > "$L/$f"
    git -C "$L" add -A
    git -C "$L" -c user.name=fleet_engineer -c user.email=fleet_engineer@lcars.local \
      commit -q -m "Ajoute $f" -m "Pour #258 : ${spec#*=}." \
      -m $'LCARS-Ticket: 12\nCo-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>\nCo-authored-by: LCARS-engineer <engineer@lcars.local>'
  done
  _publie_lot "$base..serie"
}

_publie_lot() { # <revisions> — the bundle of the lot work tree, in the workshop
  mkdir -p "$W/amont/258"
  git -C "$T/lot" bundle create -q "$W/amont/258/serie.bundle" "$1" 2>/dev/null || git -C "$T/lot" bundle create "$W/amont/258/serie.bundle" "$1"
  git -C "$W" add -A
  git -C "$W" -c user.name=g -c user.email=g@lcars.local commit -q -m "lot 258"
  git -C "$W" push -q "$FORGE" workshop
}

_serie() { # time 1, on the scenario's defaults, then what is given
  run "$SUT" contribute serie fleet/demo --lot amont/258/serie.bundle --base "${BASE_SERIE:-$B}" \
    --place "${PLACE:-designee}" --branche "${BRANCHE:-258-capteur}" --titre "Capteur (#258)" \
    --description-fichier "$DESCR" "$@"
}

_tete() { git -C "$SAS_STORE/sas.git" rev-parse refs/heads/contribution; }

_etape() { # <etape> — one step of time 2, on the head of the sas, with the sas's text
  run "$SUT" contribute envoyer-serie fleet/demo --correspondant tiers --place "${PLACE:-designee}" \
    --branche "${BRANCHE:-258-capteur}" --depot "$SAS_STORE/sas.git" --tete "$(_tete)" \
    --base "$(cat "$SAS_STORE/base")" --titre "${SAS_TITRE:-$(cat "$SAS_STORE/title")}" \
    --description-fichier "${SAS_DESCR:-$SAS_STORE/description}" \
    --destination-fichier "$T/destination.json" --etape "$1"
}

_resultat() { tail -n 1 <<<"$output" | sed -n 's/.* -> \(https\{0,1\}:\/\/[^ ]*\)$/\1/p'; }

# Time 2 as the sas plays it: the steps not noted yet, each noted once it succeeded.
_envoi() {
  if [[ ! -s "$T/note-poussee" ]]; then
    _etape poussee
    [ "$status" -eq 0 ] || return 1
    tail -n 1 <<<"$output" > "$T/note-poussee"
  fi
  if [[ ! -s "$T/note-pr" ]]; then
    _etape pr
    [ "$status" -eq 0 ] || return 1
    _resultat > "$T/note-pr"
    [ -s "$T/note-pr" ] || return 1
  fi
}

_ok() { [ "$status" -eq 0 ] || { echo "$output"; return 1; }; }
_ko() { [ "$status" -ne 0 ] || { echo "$output"; return 1; }; }
_opens() { [[ -e "$SAS_STORE/opens" ]] && wc -l < "$SAS_STORE/opens" || echo 0; }
_creations() { grep -c '^CREATE ' "$STUB_DIR/calls" 2>/dev/null || true; }
_refs() { # every ref of the third party and of the fork: what must not move
  local r
  for r in "$UP" "$STUB_REMOTES/moi/widget.git"; do
    [[ -d "$r" ]] && git -C "$r" for-each-ref --format='%(objectname) %(refname)' | sed "s|^|$r |"
  done
  return 0
}
_serie_sas() { git -C "$SAS_STORE/sas.git" rev-list --reverse refs/heads/base..refs/heads/contribution; }
_serie_lot() { git -C "$T/lot" rev-list --reverse "$B..serie"; }

# ─── 1. lancer : l'essai, puis le sas ─────────────────────────────────────────────────────────────

scn_essai() {
  _designee 258-capteur
  _lot
  local avant; avant="$(_refs)"
  _serie --essai
  _ok
  [[ "$output" == *"ESSAI — RIEN n'a été créé : ni sas, ni rien chez le tiers."* ]]
  [[ "$output" == *"la branche désignée « 258-capteur » de $FORGE_HOST/tiers/widget"* ]]
  [[ "$output" == *"vers la base « main » de $FORGE_HOST/tiers/widget"* ]]
  [[ "$output" == *"push=yes open_pr_from_branch=yes"* ]]
  [[ "$output" == *"2 commit(s), re-signé(s) sous Ti nicO <nico@example.org>"* ]]
  [[ "$output" == *"commit 1/2"* && "$output" == *"commit 2/2"* ]]
  [[ "$output" == *"auteur : Ti nicO <nico@example.org>"* ]]
  [[ "$output" == *"committer : Ti nicO <nico@example.org>"* ]]
  [[ "$output" == *"| Ajoute capteur.txt"* ]]
  [[ "$output" == *"| Co-authored-by: Claude <noreply@anthropic.com>"* ]]
  [[ "$output" == *"A capteur.txt"* && "$output" == *"M README.md"* ]]
  [[ "$output" == *"constats : aucun"* ]]
  refute_out 'LCARS-Ticket|lcars\.local' <<<"$output"
  [ "$(_opens)" -eq 0 ]
  [ "$(_creations)" -eq 0 ]
  [ "$(_refs)" = "$avant" ]
  [ ! -e "$SAS_STORE/sas.git" ]
}
@test "[github] essai : chaque commit re-signé, ses fichiers, la place, la branche ; ni sas, ni rien chez le tiers" { _forge github; scn_essai; }
@test "[gitlab] essai : chaque commit re-signé, ses fichiers, la place, la branche ; ni sas, ni rien chez le tiers" { _forge gitlab; scn_essai; }

scn_sas() {
  _designee 258-capteur
  _lot
  local avant; avant="$(_refs)"
  _serie
  _ok
  [[ "$(tail -n 1 <<<"$output")" == *"sas de la série 258-capteur -> https://forge.lcars.test/lcars-sas/demo/pulls/1" ]]
  [ "$(cat "$SAS_STORE/sorte")" = "series|258-capteur|designee|amont/258/serie.bundle|push=yes open_pr_from_branch=yes|258-capteur" ]
  [ "$(cat "$SAS_STORE/opens")" = "fleet/demo|tiers|tiers/widget" ]
  [ "$(cat "$SAS_STORE/dest")" = "$FORGE_HOST/tiers/widget" ]
  # the sas holds B and the series re-signed: what the captain reads commit by commit
  [ "$(git -C "$SAS_STORE/sas.git" rev-parse refs/heads/base)" = "$B" ]
  [ "$(_serie_sas | paste -sd' ')" = "$(cat "$SAS_STORE/serie")" ]
  [ "$(cat "$SAS_STORE/source")" = "$(git -C "$FORGE" rev-parse refs/heads/workshop)" ]
  # criterion 4: commit by commit, the same tree and order; only the message's trailers change
  local src sas i=1
  mapfile -t src < <(_serie_lot); mapfile -t sas < <(_serie_sas)
  [ "${#src[@]}" -eq 2 ] && [ "${#sas[@]}" -eq 2 ]
  for i in 0 1; do
    [ "$(git -C "$SAS_STORE/sas.git" rev-parse "${sas[$i]}^{tree}")" = "$(git -C "$T/lot" rev-parse "${src[$i]}^{tree}")" ]
    [ "${sas[$i]}" != "${src[$i]}" ]
    [ "$(git -C "$SAS_STORE/sas.git" log -1 --format='%an <%ae>|%cn <%ce>' "${sas[$i]}")" = "Ti nicO <nico@example.org>|Ti nicO <nico@example.org>" ]
    [ "$(git -C "$SAS_STORE/sas.git" log -1 --format=%ad --date=raw "${sas[$i]}")" = "$(git -C "$T/lot" log -1 --format=%ad --date=raw "${src[$i]}")" ]
    python3 - <(git -C "$T/lot" log -1 --format=%B "${src[$i]}") <(git -C "$SAS_STORE/sas.git" log -1 --format=%B "${sas[$i]}") <<'PY'
import sys
src, out = open(sys.argv[1]).read().rstrip("\n").split("\n\n"), open(sys.argv[2]).read().rstrip("\n").split("\n\n")
assert src[:-1] == out[:-1], (src, out)                # the subject and the body, as they were
assert out[-1] == "Co-authored-by: Claude <noreply@anthropic.com>", out[-1]
assert "LCARS-Ticket: 12" in src[-1] and "Co-authored-by: LCARS-engineer" in src[-1]
PY
  done
  [ "$(git -C "$SAS_STORE/sas.git" rev-parse "${sas[1]}^")" = "${sas[0]}" ]
  [ "$(git -C "$SAS_STORE/sas.git" rev-parse "${sas[0]}^")" = "$B" ]
  # the sas's pull request carries what the PR/MR will: the title and the description, as given
  [ "$(cat "$SAS_STORE/title")" = "Capteur (#258)" ]
  cmp "$SAS_STORE/description" "$DESCR"
  [ "$(_creations)" -eq 0 ]
  [ "$(_refs)" = "$avant" ]
}
@test "[github] le sas porte B et la série re-signée : même arbre et même ordre, l'identité figée, seuls les trailers changent" { _forge github; scn_sas; }
@test "[gitlab] le sas porte B et la série re-signée : même arbre et même ordre, l'identité figée, seuls les trailers changent" { _forge gitlab; scn_sas; }

# ─── 2. envoyer : la tête approuvée, d'un bloc, puis la PR/MR ─────────────────────────────────────

scn_envoi_designee() {
  _designee 258-capteur
  _lot
  _serie
  _ok
  local tete; tete="$(_tete)"
  _envoi || { echo "$output"; return 1; }
  # exactly the approved head: the same commits, the same sha, the same order
  [ "$(git -C "$UP" rev-parse refs/heads/258-capteur)" = "$tete" ]
  [ "$(git -C "$UP" rev-list --reverse "$B..258-capteur" | paste -sd' ')" = "$(cat "$SAS_STORE/serie")" ]
  [ "$(cat "$T/note-poussee")" = "contribute envoyer-serie: $FORGE_HOST/tiers/widget 258-capteur = $tete" ]
  # only that branch moved
  [ "$(git -C "$UP" rev-parse refs/heads/main)" = "$B" ]
  [ "$(git -C "$UP" for-each-ref --format='%(refname)' | paste -sd' ')" = "refs/heads/258-capteur refs/heads/main" ]
  # the PR/MR, toward the base, with the sas's text, from the target's own branch
  [ "$(_creations)" -eq 1 ]
  [ "$(jq -r '.[0] | "\(.head_repo) \(.branch) -> \(.target) \(.base)"' "$STUB_DIR/prs.json")" = "tiers/widget 258-capteur -> tiers/widget main" ]
  [ "$(jq -r '.[0].title' "$STUB_DIR/prs.json")" = "Capteur (#258)" ]
  [ "$(jq -r '.[0].body' "$STUB_DIR/prs.json")" = "$(cat "$DESCR")" ]
  if [[ "$FORGE_KIND" == gitlab ]]; then
    grep -q -- '--field squash=false' "$STUB_DIR/calls"
    [ "$(cat "$T/note-pr")" = "https://gitlab.example.org/tiers/widget/-/merge_requests/1" ]
  else
    [ "$(cat "$T/note-pr")" = "https://github.com/tiers/widget/pull/1" ]
  fi
  # criterion 11: read back after the send
  [[ "$output" == *"relecture : les 2 commits de la PR/MR sont ceux de la série envoyée, dans son ordre"* ]]
  [[ "$output" == *"relecture : CI du tiers : none"* ]]
  # a relaunch pushes nothing again and creates no second PR/MR
  rm -f "$T/note-poussee" "$T/note-pr"
  _envoi || { echo "$output"; return 1; }
  [ "$(_creations)" -eq 1 ]
  [[ "$output" == *"existe deja"* ]]
}
@test "[github] branche désignée : la tête approuvée part d'un bloc, puis la PR vers la base ; une relance ne refait rien" { _forge github; scn_envoi_designee; }
@test "[gitlab] branche désignée : la tête approuvée part d'un bloc, puis la MR vers la base ; une relance ne refait rien" { _forge gitlab; scn_envoi_designee; }

scn_relance_poussee() {
  _designee 258-capteur
  _lot
  _serie
  _ok
  _etape poussee
  _ok
  local apres; apres="$(_refs)"
  # the push is done and its note was lost: the step again pushes nothing
  _etape poussee
  _ok
  [[ "$output" == *"porte déjà $(_tete)"* ]]
  [ "$(_refs)" = "$apres" ]
}
@test "[github] une poussée rejouée sur une branche qui porte déjà la tête ne pousse rien" { _forge github; scn_relance_poussee; }
@test "[gitlab] une poussée rejouée sur une branche qui porte déjà la tête ne pousse rien" { _forge gitlab; scn_relance_poussee; }

scn_envoi_neuve() {
  _lot
  PLACE=neuve BRANCHE=258-neuve
  _serie
  _ok
  [ "$(cut -d'|' -f3 "$SAS_STORE/sorte")" = neuve ]
  grep -q "protection d'une branche neuve" "$SAS_STORE/constats"
  _envoi || { echo "$output"; return 1; }
  [ "$(git -C "$UP" rev-parse refs/heads/258-neuve)" = "$(_tete)" ]
  [ "$(jq -r '.[0] | "\(.head_repo) \(.branch) -> \(.target) \(.base)"' "$STUB_DIR/prs.json")" = "tiers/widget 258-neuve -> tiers/widget main" ]
  # a new branch that exists is no new branch
  rm -f "$T/note-poussee" "$T/note-pr"
  BRANCHE=258-neuve _serie
  _ko
  [[ "$output" == *"existe déjà sur $FORGE_HOST/tiers/widget"* ]]
  # nor is the default branch, even absent
  STUB_DEFAULT=developpement BRANCHE=developpement _serie
  _ko
  [[ "$output" == *"la branche par défaut de $FORGE_HOST/tiers/widget"* ]]
}
@test "[github] branche neuve chez la cible : créée par la poussée ; existante ou par défaut, refusée" { _forge github; scn_envoi_neuve; }
@test "[gitlab] branche neuve chez la cible : créée par la poussée ; existante ou par défaut, refusée" { _forge gitlab; scn_envoi_neuve; }

scn_envoi_fork() {
  _correspondant moi/widget
  _fork
  _lot
  local cible; cible="$(git -C "$UP" for-each-ref --format='%(objectname) %(refname)')"
  PLACE=fork BRANCHE=258-fork
  _serie
  _ok
  [ "$(cut -d'|' -f3,5 "$SAS_STORE/sorte")" = "fork|push=yes open_pr_from_fork=unknown" ]
  [ "$(cat "$SAS_STORE/dest")" = "$FORGE_HOST/moi/widget" ]
  grep -q "capacité est mesurée « unknown »" "$SAS_STORE/constats"
  _envoi || { echo "$output"; return 1; }
  [ "$(git -C "$STUB_REMOTES/moi/widget.git" rev-parse refs/heads/258-fork)" = "$(_tete)" ]
  [ "$(git -C "$UP" for-each-ref --format='%(objectname) %(refname)')" = "$cible" ]
  [ "$(jq -r '.[0] | "\(.head_repo) \(.branch) -> \(.target) \(.base)"' "$STUB_DIR/prs.json")" = "moi/widget 258-fork -> tiers/widget main" ]
  [[ "$output" == *"relecture : les 2 commits de la PR/MR sont ceux de la série envoyée"* ]]
}
@test "[github] branche neuve dans notre fork : poussée dans le fork, PR depuis lui vers la cible" { _forge github; scn_envoi_fork; }
@test "[gitlab] branche neuve dans notre fork : poussée dans le fork, MR depuis lui vers la cible" { _forge gitlab; scn_envoi_fork; }

scn_fork_refuse() {
  _lot
  PLACE=fork BRANCHE=258-fork
  # no fork: the correspondent pushes to the target
  _serie
  _ko
  [[ "$output" == *"n'a pas de fork"* && "$output" == *"lance-le d'abord, c'est un envoi par le sas"* ]]
  [[ "$output" == *"contribute fork fleet/demo --correspondant tiers --creer"* ]]
  # a copy that is no fork of the target
  _correspondant moi/widget
  _fork
  STUB_PAS_FORK=1 _serie
  _ko
  [[ "$output" == *"n'est pas un fork de la cible"* && "$output" == *"contribute link fleet/demo tiers --remplacer"* ]]
  [[ "$output" == *"puis lance le fork par le sas"* && "$output" == *"--relier moi/widget"* ]]
  [ "$(_opens)" -eq 0 ]
}
@test "[github] place fork : sans fork, ou une copie hors du réseau de la cible, refusé — avec le geste qui lance le fork" { _forge github; scn_fork_refuse; }
@test "[gitlab] place fork : sans fork, ou une copie hors du réseau de la cible, refusé — avec le geste qui lance le fork" { _forge gitlab; scn_fork_refuse; }

# C4 then C3: the fork launched as a send, made on the captain's yes (time 2 played here as the sas
# plays it), then a series to the place `fork` passes its check of the place.
scn_fork_puis_serie() {
  _lot
  PLACE=fork BRANCHE=258-fork
  _serie --essai
  _ko
  [[ "$output" == *"n'a pas de fork"* ]]
  run "$SUT" contribute fork fleet/demo --correspondant tiers --creer --espace moi
  _ok
  local tete etape
  tete="$(_tete)"
  for etape in fork attente correspondant; do
    run "$SUT" contribute envoyer-fork fleet/demo --correspondant tiers --etape "$etape" \
      --destination-fichier "$T/destination.json" --sas lcars-sas/demo-fork --depot "$SAS_STORE/sas.git" \
      --tete "$tete" --fork moi/widget --demandeur fleet-demo-architect
    _ok
  done
  [ "$(grep -c '^FORK-CREATE moi/widget' "$STUB_DIR/calls")" -eq 1 ]
  [ "$(jq -r .push_repo "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json")" = moi/widget ]
  # the series sees the fork as its place: no refusal of the place
  _correspondant_relu
  _serie --essai
  _ok
  [[ "$output" == *"une branche neuve « 258-fork » dans le fork $FORGE_HOST/moi/widget"* ]]
  [[ "$output" == *"push=yes open_pr_from_fork=unknown"* ]]
  [[ "$output" == *"ESSAI — RIEN n'a été créé"* ]]
}
@test "[github] un fork envoyé par le sas, puis une série vers la place fork passe la vérification de place" { _forge github; scn_fork_puis_serie; }
@test "[gitlab] un fork envoyé par le sas, puis une série vers la place fork passe la vérification de place" { _forge gitlab; scn_fork_puis_serie; }

# ─── 3. la base, la série, ce qui ne part jamais ──────────────────────────────────────────────────

scn_base() {
  _designee 258-capteur
  _lot
  # B unknown at the target
  BASE_SERIE="$(git -C "$T/lot" rev-parse serie)" _serie
  _ko
  [[ "$output" == *"n'existe pas chez la cible"* ]]
  # a series that does not descend from B
  _amont autre.txt autre
  local ailleurs; ailleurs="$(git -C "$UP" rev-parse main)"
  git -C "$UP" branch 258-autre "$ailleurs"
  BASE_SERIE="$ailleurs" BRANCHE=258-autre _serie
  _ko
  [[ "$output" == *"le lot requiert"* || "$output" == *"ne descend pas de B"* ]]
  # a merge in the series
  local L="$T/lot"
  git -C "$L" checkout -q -b cote "$B"
  printf 'cote\n' > "$L/cote.txt"; git -C "$L" add -A
  git -C "$L" -c user.name=x -c user.email=x@example.org commit -q -m cote
  git -C "$L" checkout -q serie
  git -C "$L" -c user.name=x -c user.email=x@example.org merge -q --no-edit cote
  _publie_lot "$B..serie"
  _serie
  _ko
  [[ "$output" == *"porte une fusion"* ]]
  # a lot that is not published
  run "$SUT" contribute serie fleet/demo --lot amont/258/absent.bundle --base "$B" --place designee \
    --branche 258-capteur --titre t --description-fichier "$DESCR"
  _ko
  [[ "$output" == *"n'est pas un fichier de l'atelier publié"* ]]
  [ "$(_opens)" -eq 0 ]
}
@test "[github] base : B absent chez la cible, une série qui n'en descend pas, une fusion, un lot non publié refusent" { _forge github; scn_base; }
@test "[gitlab] base : B absent chez la cible, une série qui n'en descend pas, une fusion, un lot non publié refusent" { _forge gitlab; scn_base; }

scn_ecartes() {
  _designee 258-capteur
  local spec
  for spec in .gitea/workflows/x.yml=on sous/CLAUDE.md=interne .claude/settings.json={} .lcars.json={}; do
    LOT_COMMITS="capteur.txt=capteur $spec" _lot
    _serie
    _ko
    [[ "$output" == *"change un chemin qui ne part jamais chez le tiers"* ]]
    [[ "$output" == *"écarté : ${spec%%=*}"* ]]
  done
  # an internal reference in a message's body is no trailer: it stays, and refuses
  _lot
  local L="$T/lot"
  printf 'x\n' > "$L/x.txt"; git -C "$L" add -A
  git -C "$L" -c user.name=x -c user.email=x@example.org commit -q -m "Ajoute x" -m "vu avec engineer@lcars.local"
  _publie_lot "$B..serie"
  _serie
  _ko
  [[ "$output" == *"porte une référence interne de la fleet"* ]]
  [ "$(_opens)" -eq 0 ]
}
@test "[github] un commit qui change un chemin écarté, ou un message à référence interne, refuse la série" { _forge github; scn_ecartes; }
@test "[gitlab] un commit qui change un chemin écarté, ou un message à référence interne, refuse la série" { _forge gitlab; scn_ecartes; }

scn_garde() {
  _designee 258-capteur
  # a secret added by one commit and removed by the next: the series' net change is clean, its history
  # is not
  LOT_COMMITS="capteur.txt=SECRET-PLANTE capteur.txt=capteur" _lot
  [ -z "$(git -C "$T/lot" diff "$B" serie -- capteur.txt | grep SECRET-PLANTE || true)" ]
  _serie
  _ko
  [[ "$output" == *"la garde REFUSE le commit"* ]]
  # a message
  _lot
  local L="$T/lot"
  printf 'y\n' > "$L/y.txt"; git -C "$L" add -A
  git -C "$L" -c user.name=x -c user.email=x@example.org commit -q -m "Ajoute y" -m "cle SECRET-PLANTE"
  _publie_lot "$B..serie"
  _serie
  _ko
  [[ "$output" == *"la garde REFUSE les messages, le titre ou la description"* ]]
  # the description
  _lot
  printf 'voir SECRET-PLANTE\n' >> "$DESCR"
  _serie
  _ko
  [[ "$output" == *"la garde REFUSE les messages, le titre ou la description"* ]]
  [ "$(_opens)" -eq 0 ]
}
@test "[github] garde des secrets : le diff de chaque commit, chaque message, la description ; un constat refuse" { _forge github; scn_garde; }
@test "[gitlab] garde des secrets : le diff de chaque commit, chaque message, la description ; un constat refuse" { _forge gitlab; scn_garde; }

scn_garde_temps2() {
  _designee 258-capteur
  _lot
  _serie
  _ok
  local avant; avant="$(_refs)"
  # the captain's edited text is judged again before anything leaves; so is the series
  printf 'texte édité, SECRET-PLANTE\n' > "$T/edite.md"
  SAS_DESCR="$T/edite.md" _etape poussee
  _ko
  [[ "$output" == *"la garde REFUSE"* ]]
  [ "$(_refs)" = "$avant" ]
  # every commit's diff is scanned again at time 2 (one scan per commit, then the messages)
  : > "$SAS_STORE/scans"
  _etape poussee
  _ok
  [ "$(wc -l < "$SAS_STORE/scans")" -eq 3 ]
}
@test "[github] sur la tête approuvée, avant la poussée : la série et le texte du sas jugés de nouveau" { _forge github; scn_garde_temps2; }
@test "[gitlab] sur la tête approuvée, avant la poussée : la série et le texte du sas jugés de nouveau" { _forge gitlab; scn_garde_temps2; }

# ─── 4. la place : vérifiée au lancement et juste avant la poussée ────────────────────────────────

scn_place_lancement() {
  _lot
  _serie
  _ko
  [[ "$output" == *"la branche désignée « 258-capteur » n'existe pas"* ]]
  _designee 258-capteur
  STUB_PROTEGEES=258-capteur _serie
  _ko
  [[ "$output" == *"PROTÉGÉE"* ]]
  BRANCHE=main _serie
  _ko
  [[ "$output" == *"la base"* ]]
  STUB_RIGHTS=lecture _serie
  _ko
  [[ "$output" == *"push=no"* ]]
  # someone else pushed on the designated branch: its head is neither B nor ours
  _amont autre.txt gehelem 258-capteur
  _serie
  _ko
  [[ "$output" == *"ni la base de la série ($B)"* ]]
  [ "$(_opens)" -eq 0 ]
}
@test "[github] place au lancement : absente, protégée, la base, sans droit, ou avancée par autrui, refusée" { _forge github; scn_place_lancement; }
@test "[gitlab] place au lancement : absente, protégée, la base, sans droit, ou avancée par autrui, refusée" { _forge gitlab; scn_place_lancement; }

scn_place_temps2() {
  _designee 258-capteur
  _lot
  _serie
  _ok
  local avant; avant="$(_refs)"
  STUB_PROTEGEES=258-capteur _etape poussee
  _ko
  [[ "$output" == *"PROTÉGÉE"* ]]
  STUB_RIGHTS=lecture _etape poussee
  _ko
  [[ "$output" == *"push=no"* ]]
  [ "$(_refs)" = "$avant" ]
  # the PR/MR step alone, before the push: nothing opens
  _etape pr
  _ko
  [[ "$output" == *"ne porte pas $(_tete)"* ]]
  [ "$(_creations)" -eq 0 ]
  # the branch moved since the sas: nothing is overwritten
  _amont autre.txt gehelem 258-capteur
  avant="$(_refs)"
  _etape poussee
  _ko
  [[ "$output" == *"quelqu'un d'autre y a poussé"* ]]
  [ "$(_refs)" = "$avant" ]
}
@test "[github] juste avant la poussée : protégée, sans droit, ou avancée depuis le sas, rien ne part" { _forge github; scn_place_temps2; }
@test "[gitlab] juste avant la poussée : protégée, sans droit, ou avancée depuis le sas, rien ne part" { _forge gitlab; scn_place_temps2; }

# A new branch has no protection of its own to read: the rules that cover its NAME are read instead.
scn_neuve_regle() {
  _lot
  PLACE=neuve BRANCHE=release-258
  local avant; avant="$(_refs)"
  # a rule that covers the name refuses, the dry run and the launch, before any sas — and names it
  STUB_REGLES="autre-* release-*" _serie --essai
  _ko
  [[ "$output" == *"la branche neuve « release-258 » de $FORGE_HOST/tiers/widget est PROTÉGÉE avant même d'exister"* ]]
  if [[ "$FORGE_KIND" == gitlab ]]; then
    [[ "$output" == *"couverte par : la branche protégée « release-* »"* ]]
  else
    [[ "$output" == *"couverte par : le ruleset 41 de tiers/widget (Repository) : creation, update"* ]]
  fi
  refute_out 'autre-\*|ruleset 40' <<<"$output"
  STUB_REGLES="release-*" _serie
  _ko
  [[ "$output" == *"PROTÉGÉE avant même d'exister"* ]]
  STUB_REGLES="release-258" _serie
  _ko
  [[ "$output" == *"PROTÉGÉE avant même d'exister"* ]]
  [ "$(_opens)" -eq 0 ]
  # rules that do not cover the name refuse nothing
  STUB_REGLES="autre-* release-2 *-stable" _serie
  _ok
  [ "$(_opens)" -eq 1 ]
  [ "$(_refs)" = "$avant" ]
  # a rule laid since the sas: the same check, just before the push, and nothing leaves
  STUB_REGLES="release-*" _etape poussee
  _ko
  [[ "$output" == *"PROTÉGÉE avant même d'exister"* ]]
  [ "$(_refs)" = "$avant" ]
  _envoi || { echo "$output"; return 1; }
  [ "$(git -C "$UP" rev-parse refs/heads/release-258)" = "$(_tete)" ]
}
@test "[github] branche neuve couverte par un ruleset : refusée à l'essai, au lancement et avant la poussée, la règle nommée" { _forge github; scn_neuve_regle; }
@test "[gitlab] branche neuve couverte par un motif protégé : refusée à l'essai, au lancement et avant la poussée, la règle nommée" { _forge gitlab; scn_neuve_regle; }

scn_fork_regle() {
  _correspondant moi/widget
  _fork
  _lot
  PLACE=fork BRANCHE=258-fork
  STUB_REGLES="258-*" _serie --essai
  _ko
  [[ "$output" == *"la branche neuve « 258-fork » de $FORGE_HOST/moi/widget est PROTÉGÉE avant même d'exister"* ]]
  STUB_REGLES="258-*" _serie
  _ko
  [ "$(_opens)" -eq 0 ]
  _serie
  _ok
  local avant; avant="$(_refs)"
  STUB_REGLES="258-*" _etape poussee
  _ko
  [[ "$output" == *"de $FORGE_HOST/moi/widget est PROTÉGÉE avant même d'exister"* ]]
  [ "$(_refs)" = "$avant" ]
}
@test "[github] branche neuve dans le fork couverte par une règle du fork : refusée au lancement et avant la poussée" { _forge github; scn_fork_regle; }
@test "[gitlab] branche neuve dans le fork couverte par une règle du fork : refusée au lancement et avant la poussée" { _forge gitlab; scn_fork_regle; }

# What does not read stays « unknown », said to the captain; it refuses nothing.
scn_neuve_non_lue() {
  _lot
  PLACE=neuve BRANCHE=258-neuve
  # the read fails: unknown, said in the dry run and in the sas
  STUB_REGLES="258-*" STUB_REGLES_ECHEC=1 _serie --essai
  _ok
  [[ "$output" == *"la protection d'une branche neuve n'a pas pu se lire : la lecture des règles de $FORGE_HOST/tiers/widget a échoué"* ]]
  STUB_REGLES_ECHEC=1 _serie
  _ok
  grep -q "la protection d'une branche neuve n'a pas pu se lire" "$SAS_STORE/constats"
  # read: what the forge does not expose for a name stays unknown (GitHub's classic protections) ;
  # GitLab exposes its protected branches, all read
  _serie
  _ok
  if [[ "$FORGE_KIND" == github ]]; then
    grep -q "aucune règle qu'elle expose ne couvre « 258-neuve » ; ne se lisent pas pour un nom : les protections classiques par motif" "$SAS_STORE/constats"
  else
    grep -q "aucune règle ne couvre « 258-neuve », et toutes les formes de protection qu'elle expose pour un nom sont lues" "$SAS_STORE/constats"
  fi
  # and the push goes on: the forge decides
  STUB_REGLES_ECHEC=1 _envoi || { echo "$output"; return 1; }
  [ "$(git -C "$UP" rev-parse refs/heads/258-neuve)" = "$(_tete)" ]
}
@test "[github] branche neuve : une lecture des règles en échec, ou les protections classiques, restent « unknown » dites au capitaine" { _forge github; scn_neuve_non_lue; }
@test "[gitlab] branche neuve : une lecture des règles en échec reste « unknown » dite au capitaine ; les motifs protégés sont lus" { _forge gitlab; scn_neuve_non_lue; }

scn_continuation() {
  # a first send on the designated branch, then a second series posed on the head it left
  _designee 258-capteur
  _lot
  _serie
  _ok
  _envoi || { echo "$output"; return 1; }
  local premiere; premiere="$(_tete)"
  rm -f "$T/note-poussee" "$T/note-pr"
  LOT_COMMITS="suite.txt=suite" _lot "$premiere"
  BASE_SERIE="$premiere" _serie
  _ok
  _envoi || { echo "$output"; return 1; }
  [ "$(git -C "$UP" rev-parse refs/heads/258-capteur)" = "$(_tete)" ]
  [ "$(git -C "$UP" rev-parse "$(_tete)^")" = "$premiere" ]
  # the PR/MR is found again, and its commits end with the series sent
  [ "$(_creations)" -eq 1 ]
  [[ "$output" == *"relecture : la PR/MR finit par les 1 commits de la série envoyée, dans son ordre, après 2 commits"* ]]
}
@test "[github] une seconde série sur la tête posée par l'envoi précédent avance la branche ; la PR est retrouvée" { _forge github; scn_continuation; }
@test "[gitlab] une seconde série sur la tête posée par l'envoi précédent avance la branche ; la MR est retrouvée" { _forge gitlab; scn_continuation; }

# ─── 5. conflit, base avancée, PR/MR existante ────────────────────────────────────────────────────

scn_conflit() {
  _designee 258-capteur
  LOT_COMMITS="lib.txt=notre" _lot
  _amont lib.txt leur
  _serie
  _ko
  [[ "$output" == *"CONFLIT"* && "$output" == *"conflit : lib.txt"* ]]
  [ "$(_opens)" -eq 0 ]
}
@test "[github] un conflit de la série avec la tête de la base refuse" { _forge github; scn_conflit; }
@test "[gitlab] un conflit de la série avec la tête de la base refuse" { _forge gitlab; scn_conflit; }

scn_constats() {
  _designee 258-capteur
  _lot
  _amont autre.txt avance
  printf '[{"number":1,"target":"tiers/widget","head_repo":"tiers/widget","branch":"258-capteur","base":"main","title":"t","body":"b","url":"%s"}]' \
    "$([[ "$FORGE_KIND" == github ]] && echo https://github.com/tiers/widget/pull/1 || echo https://gitlab.example.org/tiers/widget/-/merge_requests/1)" > "$STUB_DIR/prs.json"
  _serie --essai
  _ok
  [[ "$output" == *"la base « main » de la cible a avancé depuis B"* ]]
  [[ "$output" == *"1 commit(s) de « main » ne sont pas sous la série"* ]]
  [[ "$output" == *"une PR/MR ouverte existe déjà depuis cette branche"* ]]
  _serie
  _ok
  grep -q "a avancé depuis B" "$SAS_STORE/constats"
  grep -q "existe déjà" "$SAS_STORE/constats"
  _envoi || { echo "$output"; return 1; }
  [ "$(_creations)" -eq 0 ]
  [ "$(jq length "$STUB_DIR/prs.json")" -eq 1 ]
}
@test "[github] base avancée et PR existante : dites dans l'essai et le sas ; la PR est retrouvée, pas recréée" { _forge github; scn_constats; }
@test "[gitlab] base avancée et MR existante : dites dans l'essai et le sas ; la MR est retrouvée, pas recréée" { _forge gitlab; scn_constats; }

scn_destination() {
  _designee 258-capteur
  _lot
  _serie
  _ok
  local avant; avant="$(_refs)"
  jq '.push_repo = "autre/widget"' "$T/destination.json" > "$T/d2" && mv "$T/d2" "$T/destination.json"
  _etape poussee
  [ "$status" -eq 5 ]
  [[ "$output" == *"DESTINATION CHANGEE"* ]]
  rm -f "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json"
  _etape poussee
  [ "$status" -eq 5 ]
  [ "$(_refs)" = "$avant" ]
}
@test "[github] un correspondant changé ou retiré depuis le sas : code 5, rien ne part" { _forge github; scn_destination; }
@test "[gitlab] un correspondant changé ou retiré depuis le sas : code 5, rien ne part" { _forge gitlab; scn_destination; }

# A ref of the lot's header that starts with « - » would reach git's command line as an option: refused
# where the header is read, before any fetch — the target here is unreachable, and the refusal is not
# that of its read.
scn_ref_tiret() {
  _designee 258-capteur
  _lot
  python3 - "$W/amont/258/serie.bundle" <<'PY'
import sys
p = sys.argv[1]
data = open(p, "rb").read()
assert data.count(b" refs/heads/serie\n") == 1
open(p, "wb").write(data.replace(b" refs/heads/serie\n", b" --upload-pack=touch-pwned\n", 1))
PY
  git -C "$W" -c user.name=g -c user.email=g@lcars.local commit -q -am "lot 258, ref forgé"
  git -C "$W" push -q "$FORGE" workshop
  git config --global --unset-all url."file://$STUB_REMOTES/".insteadOf
  git config --global url."file://$T/nulle-part/".insteadOf "https://$FORGE_HOST/"
  _serie --essai
  _ko
  [[ "$output" == *"n'est pas un bundle git lisible"* ]]
  [[ "$output" == *"ref « --upload-pack=touch-pwned » : il commence par « - »"* ]]
  refute_out 'lecture de|impossible' <<<"$output"
  _serie
  _ko
  [[ "$output" == *"il commence par « - »"* ]]
  [ "$(_opens)" -eq 0 ]
  [ ! -e "$SAS_STORE/sas.git" ]
  # the same lot with its ref as built goes on, to the read of the target: the unreachable target
  # refuses it there — what tells that the refusal above came before any fetch
  _lot
  _serie --essai
  _ko
  [[ "$output" == *"lecture de $FORGE_HOST/tiers/widget (main) impossible"* ]]
}
@test "[github] un lot dont un ref commence par « - » est refusé à la lecture du lot, avant tout fetch ; rien n'est ouvert" { _forge github; scn_ref_tiret; }
@test "[gitlab] un lot dont un ref commence par « - » est refusé à la lecture du lot, avant tout fetch ; rien n'est ouvert" { _forge gitlab; scn_ref_tiret; }

@test "le message re-signé : trailers internes retirés, lignes de suite comprises ; le co-auteur Claude fondu ; le corps intact" {
  local py
  py="$(sed -n "/^_CONTRIB_RESIGNE_PY='/,/^open(dst/p" "$BATS_TEST_DIRNAME/../../bin/lcars" | sed "1s/^_CONTRIB_RESIGNE_PY='//; \$ s/'\$//")"
  printf 'tree x\nauthor a\n\nSujet\n\nCorps : LCARS-Ticket: pas un trailer ici\n\nLCARS-Ticket: 12\n  suite du ticket\nSigned-off-by: Ti nicO <nico@example.org>\nCo-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>\nCo-authored-by: LCARS-engineer <engineer@lcars.local>\n' > "$BATS_TEST_TMPDIR/objet"
  python3 -c "$py" "$BATS_TEST_TMPDIR/objet" "$BATS_TEST_TMPDIR/msg" 'Co-authored-by: Claude <noreply@anthropic.com>'
  [ "$(cat "$BATS_TEST_TMPDIR/msg")" = "$(printf 'Sujet\n\nCorps : LCARS-Ticket: pas un trailer ici\n\nSigned-off-by: Ti nicO <nico@example.org>\nCo-authored-by: Claude <noreply@anthropic.com>')" ]
  # a subject alone gains its trailer paragraph; a single paragraph is never read as trailers
  printf 'tree x\n\nLCARS-Ticket: 12\n' > "$BATS_TEST_TMPDIR/objet"
  python3 -c "$py" "$BATS_TEST_TMPDIR/objet" "$BATS_TEST_TMPDIR/msg" 'Co-authored-by: Claude <noreply@anthropic.com>'
  [ "$(cat "$BATS_TEST_TMPDIR/msg")" = "$(printf 'LCARS-Ticket: 12\n\nCo-authored-by: Claude <noreply@anthropic.com>')" ]
}
