#!/usr/bin/env bats
# bats tests for `lcars contribute commenter` and `lcars contribute envoyer-commentaire` — un
# commentaire vers un correspondant, ses pièces jointes comprises, par le sas
#
# The REAL `lcars` and `forge-cli.sh` run, over one double of `gh` and `glab` on the PATH that plays
# the third party: its issues and PR/MR, their comments, the account's gists (GitHub) and the
# project's snippets (GitLab), kept in files and counted. The internal forge is a bare repository on
# disk whose `workshop` branch holds the attachments; the release is doubled for its doors (its scan
# refuses the marker SECRET-PLANTE in what it is given, so that a refusal proves WHAT was judged).
#
# Time 1 (`contribute commenter`) hands the sas door (`tool sas-open`) its head: the double lays it
# in a bare repository, the sas, and keeps what it was given. Time 2 is played here as the runtime
# plays it on the captain's yes (`ProjectContribute.Sas.Comment`): one step at a time, the head read
# in the sas, a step noted once it succeeded, a retry starting at the first step not noted — the
# sas's own bookkeeping is witnessed in ExUnit (`project_contribute_sas_comment_test.exs`).
#
# Every scenario runs on both forges: a `scn_*` function, and one @test per forge.

load ../support/refute

setup() {
  T="$BATS_TEST_TMPDIR"
  HOMEDIR="$T/home"; mkdir -p "$HOMEDIR/.lcars/contribute/fleet__demo"
  export HOME="$HOMEDIR"
  export GIT_CONFIG_NOSYSTEM=1
  git config --global init.defaultBranch main

  BIN="$T/bin"; mkdir -p "$BIN"
  cp "$BATS_TEST_DIRNAME/../../bin/lcars" "$BIN/lcars"
  cp "$BATS_TEST_DIRNAME/../../bin/forge-cli.sh" "$BIN/forge-cli.sh"
  cp "$BATS_TEST_DIRNAME/../../bin/publish-rules.sh" "$BIN/publish-rules.sh"
  export LCARS_FACTS_SH="$BATS_TEST_DIRNAME/../../services/lib/facts.sh"
  SUT="$BIN/lcars"

  # the internal forge: the project, its code face and its workshop face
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
    printf '%s|%s|%s|%s|%s\n' "${LCARS_SAS_KIND:-}" "${LCARS_SAS_TARGET:-}" "${LCARS_SAS_CAPACITES:-}" \
      "${LCARS_SAS_PIECES:-}" "${LCARS_SAS_BRANCH:-}" > "$SAS_STORE/sorte"
    printf '%s\n' "$LCARS_SAS_SOURCE" > "$SAS_STORE/source"
    printf '%s\n' "$LCARS_SAS_TITLE" > "$SAS_STORE/title"; cp "$LCARS_SAS_DESCRIPTION_FILE" "$SAS_STORE/description"
    printf '%s|%s|%s\n' "$LCARS_SAS_REPO" "$LCARS_SAS_CORRESPONDENT" "$LCARS_SAS_DEST_UPSTREAM" >> "$SAS_STORE/opens"
    echo "contribute commenter: sas lcars-sas/demo ouvert — RIEN n'est parti chez le tiers"
    echo "contribute commenter: sas du commentaire $LCARS_SAS_TARGET -> https://forge.lcars.test/lcars-sas/demo/pulls/1" ;;
  *SecretScan*)
    rc=0
    from="${LCARS_SCAN_FROM:-$(git hash-object -t tree /dev/null)}"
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

  # the third party: one double for both CLIs. Issue 277 and PR/MR 12 exist (on GitHub, 12 answers
  # as an issue too, a PR's way). STUB_FAIL_AT=<n> makes its n-th API call fail AFTER its effect: a
  # publication or a post made at the forge whose answer never came back.
  STUBS="$T/stubs"; mkdir -p "$STUBS"
  export STUB_DIR="$T/tiers"; mkdir -p "$STUB_DIR"
  cat > "$STUBS/forge-stub" <<'EOF'
#!/usr/bin/env python3
import json, os, sys, urllib.parse
cli, argv = os.path.basename(sys.argv[0]), sys.argv[1:]
D = os.environ["STUB_DIR"]
def load(n, d):
    p = os.path.join(D, n)
    return json.load(open(p)) if os.path.exists(p) else d
def save(n, v): json.dump(v, open(os.path.join(D, n), "w"))
with open(os.path.join(D, "calls"), "a") as fh: fh.write("CLI %s %s\n" % (cli, " ".join(argv)))
def die(msg, code=1): sys.stderr.write(msg + "\n"); sys.exit(code)
if argv[:2] == ["auth", "status"]: sys.exit(0)
if argv[0] != "api": die("appel inconnu: " + " ".join(argv), 64)
rest, opts, path = argv[1:], {}, None
while rest:
    a = rest.pop(0)
    if a in ("--hostname", "--method", "--input", "--header"): opts[a] = rest.pop(0)
    elif a.startswith("--"): opts[a] = True
    elif path is None: path = a
count = load("count", 0) + 1; save("count", count)
fail = os.environ.get("STUB_FAIL_AT") == str(count)
method = opts.get("--method", "GET")
body = json.load(open(opts["--input"])) if "--input" in opts else None
gh = cli == "gh"
NOT_FOUND = "gh: Not Found (HTTP 404)" if gh else "glab: 404 Not found (HTTP 404)"
def answer(obj, raw=False):
    if fail: die("HTTP 502: la réponse s'est perdue")
    sys.stdout.write(obj if raw else json.dumps(obj) + "\n"); sys.exit(0)
if os.environ.get("STUB_THREAD_FAIL") and ("/issues/" in path or "/pulls/" in path or "/merge_requests/" in path):
    die("HTTP 502: boom")
p = path.split("?")[0]
me = {"login": "lordzurp", "username": "lordzurp", "id": 649210}
ISSUES, PRS = [277], [12]
host = "github.com" if gh else "gitlab.example.org"
def thread_url(kind, n):
    if gh: return "https://github.com/tiers/widget/%s/%d" % ("issues" if kind == "issue" else "pull", n)
    return "https://gitlab.example.org/tiers/widget/-/%s/%d" % ("issues" if kind == "issue" else "merge_requests", n)
seg = p.split("/")
if p == "user":
    if "--include" in opts:
        sys.stdout.write("HTTP/2.0 200 OK\r\nX-Oauth-Scopes: %s\r\n\r\n" % os.environ.get("STUB_SCOPES", "gist, repo"))
    answer(me)
# ── the rights (`forge-cli rights`)
rights = os.environ.get("STUB_RIGHTS", "")
if gh and p == "repos/tiers/widget":
    push = rights != "non-membre"
    answer({"id": 1, "archived": False, "visibility": "public", "has_issues": os.environ.get("STUB_ISSUES") != "off",
            "owner": {"type": "User"}, "permissions": {"admin": False, "maintain": False, "push": push, "triage": push, "pull": True}})
if not gh and p == "projects/tiers%2Fwidget":
    off = lambda k: "disabled" if os.environ.get(k) == "off" else "enabled"
    answer({"id": 1, "archived": False, "visibility": "public", "issues_access_level": off("STUB_ISSUES"),
            "merge_requests_access_level": "enabled", "snippets_access_level": off("STUB_SNIPPETS")})
if not gh and p == "projects/tiers%2Fwidget/members/all/649210":
    if rights == "non-membre": die(NOT_FOUND)
    answer({"access_level": 30})
# ── the threads
def thread(kind, n):
    if gh and kind == "issue" and n in PRS:
        return {"number": n, "state": "open", "locked": False, "pull_request": {}}
    if n not in (ISSUES if kind == "issue" else PRS): die(NOT_FOUND)
    if gh: return {"number": n, "state": "open", "locked": False, "merged": False}
    return {"iid": n, "state": "opened", "discussion_locked": None, "web_url": thread_url(kind, n)}
comments = load("comments.json", [])
if gh and len(seg) == 5 and seg[:3] == ["repos", "tiers", "widget"] and seg[3] in ("issues", "pulls"):
    answer(thread("issue" if seg[3] == "issues" else "pr", int(seg[4])))
if not gh and len(seg) == 4 and seg[:2] == ["projects", "tiers%2Fwidget"] and seg[2] in ("issues", "merge_requests"):
    answer(thread("issue" if seg[2] == "issues" else "pr", int(seg[3])))
def on_comments(kind, n):
    key = "%s/%d" % ("issue" if gh else kind, n)
    if method == "POST":
        c = {"id": 1000 + len(comments), "key": key, "body": body["body"]}
        comments.append(c); save("comments.json", comments)
        if gh: answer({"id": c["id"], "html_url": "%s#issuecomment-%d" % (thread_url(kind, n), c["id"])})
        answer({"id": c["id"], "body": c["body"]})
    listed = [c for c in comments if c["key"] == key]
    if gh: answer([{"id": c["id"], "body": c["body"], "user": {"login": "lordzurp"},
                    "html_url": "%s#issuecomment-%d" % (thread_url(kind, n), c["id"])} for c in listed])
    answer([{"id": 1, "system": True, "author": {"id": 649210}, "body": "a changé la description"}] +
           [{"id": c["id"], "system": False, "author": {"id": 649210}, "body": c["body"]} for c in listed])
if gh and len(seg) == 6 and seg[:4] == ["repos", "tiers", "widget", "issues"] and seg[5] == "comments":
    on_comments("issue", int(seg[4]))
if not gh and len(seg) == 5 and seg[:2] == ["projects", "tiers%2Fwidget"] and seg[4] == "notes":
    on_comments("issue" if seg[2] == "issues" else "pr", int(seg[3]))
# ── the attachments: the account's gists, the project's snippets
pubs = load("pieces.json", [])
if gh and p == "gists":
    if method == "POST":
        g = {"id": "g%d" % len(pubs), "description": body["description"], "public": body["public"],
             "files": {n: f["content"] for n, f in body["files"].items()}}
        pubs.append(g); save("pieces.json", pubs)
        answer({"id": g["id"], "html_url": "https://gist.github.com/lordzurp/" + g["id"]})
    answer([{"id": g["id"], "description": g["description"], "files": {n: {"filename": n} for n in g["files"]}} for g in pubs])
if gh and len(seg) == 2 and seg[0] == "gists":
    g = [g for g in pubs if g["id"] == seg[1]][0]
    answer({"id": g["id"], "html_url": "https://gist.github.com/lordzurp/" + g["id"],
            "files": {n: {"content": c, "truncated": False} for n, c in g["files"].items()}})
if not gh and p == "projects/tiers%2Fwidget/snippets":
    web = lambda s: "https://gitlab.example.org/tiers/widget/-/snippets/%d" % s["id"]
    if method == "POST":
        s = {"id": 50 + len(pubs), "title": body["title"], "visibility": body["visibility"],
             "files": {f["file_path"]: f["content"] for f in body["files"]}}
        pubs.append(s); save("pieces.json", pubs)
        answer({"id": s["id"], "web_url": web(s)})
    answer([{"id": s["id"], "title": s["title"], "author": {"id": 649210}, "web_url": web(s),
             "files": [{"path": n, "raw_url": "%s/raw/main/%s" % (web(s), urllib.parse.quote(n))} for n in s["files"]]}
            for s in pubs])
if not gh and len(seg) == 8 and seg[2] == "snippets" and seg[4] == "files" and seg[7] == "raw":
    s = [s for s in pubs if s["id"] == int(seg[3])][0]
    answer(s["files"][urllib.parse.unquote(seg[6])], raw=True)
die("api inconnue: %s %s" % (method, path), 64)
EOF
  chmod +x "$STUBS/forge-stub"
  ln -s forge-stub "$STUBS/gh"; ln -s forge-stub "$STUBS/glab"
  export PATH="$STUBS:$PATH"

  TEXTE="$T/texte.md"
  printf 'Bonjour,\n\nLes mesures du banc sont jointes : {{pieces}}\n\nCordialement.\n' > "$TEXTE"
}

# The scenario's correspondent `tiers`, as `lcars contribute link` writes it: the target
# tiers/widget on the forge of the scenario.
_forge() { # github|gitlab
  FORGE_KIND="$1"
  case "$1" in
    github) FORGE_HOST=github.com ;;
    gitlab) FORGE_HOST=gitlab.example.org ;;
  esac
  cat > "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json" <<EOF
{"name":"tiers","forge":"pool","host":"$1","dest_host":"$FORGE_HOST","upstream_repo":"tiers/widget",
 "push_repo":"tiers/widget","base":"main","public_name":"Ti nicO","public_email":"nico@example.org"}
EOF
  jq '{correspondent: .name} + (. | {host, dest_host, upstream_repo, push_repo, base, public_name, public_email})' \
    "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json" > "$T/destination.json"
}

_atelier() { # _atelier <chemin> <contenu> — a file of the workshop, published on the forge
  mkdir -p "$(dirname "$W/$1")"
  printf '%s' "$2" > "$W/$1"
  git -C "$W" add -A
  git -C "$W" -c user.name=g -c user.email=g@lcars.local commit -q -m "atelier $1"
  git -C "$W" push -q "$FORGE" workshop
}

_pieces() { # the scenario's attachments: two files, one of them hidden
  _atelier amont/mesures/mesures.csv $'t;v\n1;2\n'
  _atelier "amont/mesures/.note du banc.txt" $'é, mesuré le 16/11\n'
}

_commente() { # time 1, on issue 277 with the scenario's attachments, then what is given
  run "$SUT" contribute commenter fleet/demo --sur issue --numero 277 --texte-fichier "$TEXTE" "$@"
}

_tete() { git -C "$SAS_STORE/sas.git" rev-parse refs/heads/contribution; }

_etape() { # <etape> [--pieces-url <url>] — one step of time 2, on the head of the sas
  run "$SUT" contribute envoyer-commentaire fleet/demo --correspondant tiers --cible "${CIBLE:-issue/277}" \
    --depot "$SAS_STORE/sas.git" --tete "$(_tete)" --destination-fichier "$T/destination.json" --etape "$@"
}

_resultat() { tail -n 1 <<<"$output" | sed -n 's/.* -> \(https\{0,1\}:\/\/[^ ]*\)$/\1/p'; }

# Time 2 as the sas plays it: the steps not noted yet, each noted once it succeeded. 1 when a step
# fails: the next call resumes there.
_envoi() {
  if [[ ! -s "$T/note-pieces" ]]; then
    _etape pieces
    [ "$status" -eq 0 ] || return 1
    if [[ "$output" == *"aucune pièce jointe" ]]; then echo aucune > "$T/note-pieces"; else _resultat > "$T/note-pieces"; fi
    [ -s "$T/note-pieces" ] || return 1
  fi
  if [[ ! -s "$T/note-commentaire" ]]; then
    if [[ "$(cat "$T/note-pieces")" == aucune ]]; then _etape commentaire; else _etape commentaire --pieces-url "$(cat "$T/note-pieces")"; fi
    [ "$status" -eq 0 ] || return 1
    _resultat > "$T/note-commentaire"
    [ -s "$T/note-commentaire" ] || return 1
  fi
}

_ok() { [ "$status" -eq 0 ] || { echo "$output"; return 1; }; }
_ko() { [ "$status" -ne 0 ] || { echo "$output"; return 1; }; }
_opens() { [[ -e "$SAS_STORE/opens" ]] && wc -l < "$SAS_STORE/opens" || echo 0; }
_posts() { grep -c -- '--method POST' "$STUB_DIR/calls" || true; }
_publies() { jq length "$STUB_DIR/pieces.json" 2>/dev/null || echo 0; }
_commentaires() { jq length "$STUB_DIR/comments.json" 2>/dev/null || echo 0; }
_corps() { jq -r ".[$1].body" "$STUB_DIR/comments.json"; }

# The captain's correction: a commit on the sas's branch, the head he will approve.
_corrige() { # _corrige <fichier> <contenu>
  local c="$T/capitaine"
  rm -rf "$c"; git clone -q -b contribution "$SAS_STORE/sas.git" "$c"
  mkdir -p "$(dirname "$c/$1")"; printf '%s' "$2" > "$c/$1"
  git -C "$c" add -A
  git -C "$c" -c user.name=capitaine -c user.email=c@example.org commit -q -m "correction"
  git -C "$c" push -q origin contribution
}

# ─── 1. lancer : l'essai, puis le sas ─────────────────────────────────────────────────────────────

scn_essai() {
  _pieces
  _commente --pieces amont/mesures --essai
  _ok
  [[ "$output" == *"ESSAI — RIEN n'a été créé : ni sas, ni rien chez le tiers."* ]]
  [[ "$output" == *"l'issue #277 de $FORGE_HOST/tiers/widget"* ]]
  [[ "$output" == *"comment_issue=yes attach=yes"* ]]
  [[ "$output" == *"mesures.csv (8 octets)"* ]]
  [[ "$output" == *".note du banc.txt"* ]]
  [[ "$output" == *"titré « tiers/widget#277 »"* ]]
  [[ "$output" == *"    | Les mesures du banc sont jointes : {{pieces}}"* ]]
  [ "$(_opens)" -eq 0 ]
  [ "$(_posts)" -eq 0 ]
  [ ! -e "$SAS_STORE/sas.git" ]
}
@test "[github] essai : le texte, les pièces et la cible sont montrés ; ni sas, ni rien chez le tiers" { _forge github; scn_essai; }
@test "[gitlab] essai : le texte, les pièces et la cible sont montrés ; ni sas, ni rien chez le tiers" { _forge gitlab; scn_essai; }

scn_sas() {
  _pieces
  _commente --pieces amont/mesures
  _ok
  [[ "$(tail -n 1 <<<"$output")" == *"sas du commentaire issue/277 -> https://forge.lcars.test/lcars-sas/demo/pulls/1" ]]
  [ "$(cat "$SAS_STORE/sorte")" = "comment|issue/277|comment_issue=yes attach=yes|amont/mesures|" ]
  [ "$(cat "$SAS_STORE/opens")" = "fleet/demo|tiers|tiers/widget" ]
  # the content is the head of the sas: the text and the workshop's files, byte for byte
  local tete; tete="$(_tete)"
  cmp <(git -C "$SAS_STORE/sas.git" show "$tete:commentaire.md") "$TEXTE"
  cmp <(git -C "$SAS_STORE/sas.git" show "$tete:pieces/mesures.csv") "$W/amont/mesures/mesures.csv"
  cmp <(git -C "$SAS_STORE/sas.git" show "$tete:pieces/.note du banc.txt") "$W/amont/mesures/.note du banc.txt"
  [ "$(git -C "$SAS_STORE/sas.git" ls-tree --name-only "$tete" | paste -sd' ')" = "commentaire.md pieces" ]
  # its base holds nothing: the pull request shows every file of what leaves
  [ "$(git -C "$SAS_STORE/sas.git" rev-parse "refs/heads/base^{tree}")" = "$(git hash-object -t tree /dev/null)" ]
  # the workshop commit read is the one the forge carries
  [ "$(cat "$SAS_STORE/source")" = "$(git -C "$FORGE" rev-parse refs/heads/workshop)" ]
  # the captain reads what leaves and where the link goes
  grep -q 'contenu de la tête de ce sas, pas ce texte-ci' "$SAS_STORE/description"
  grep -qF 'remplace `{{pieces}}`' "$SAS_STORE/description"
  grep -qF 'titré `tiers/widget#277`' "$SAS_STORE/description"
  [ "$(_posts)" -eq 0 ]
  [ "$(_publies)" -eq 0 ]
}
@test "[github] le sas porte le texte et les pièces comme fichiers de sa tête ; rien ne part" { _forge github; scn_sas; }
@test "[gitlab] le sas porte le texte et les pièces comme fichiers de sa tête ; rien ne part" { _forge gitlab; scn_sas; }

# ─── 2. envoyer : la tête approuvée, les pièces d'abord ───────────────────────────────────────────

scn_envoi() {
  _pieces
  _commente --pieces amont/mesures
  _ok
  _envoi || { echo "$output"; return 1; }
  [ "$(_publies)" -eq 1 ]
  [ "$(_commentaires)" -eq 1 ]
  local url; url="$(cat "$T/note-pieces")"
  if [[ "$FORGE_KIND" == github ]]; then
    [ "$url" = "https://gist.github.com/lordzurp/g0" ]
    [ "$(jq -r '.[0].description' "$STUB_DIR/pieces.json")" = "tiers/widget#277" ]
    [ "$(jq -r '.[0].public' "$STUB_DIR/pieces.json")" = true ]
    [[ "$(cat "$T/note-commentaire")" == "https://github.com/tiers/widget/issues/277#issuecomment-"* ]]
  else
    [ "$url" = "https://gitlab.example.org/tiers/widget/-/snippets/50" ]
    [ "$(jq -r '.[0].title' "$STUB_DIR/pieces.json")" = "tiers/widget#277" ]
    [ "$(jq -r '.[0].visibility' "$STUB_DIR/pieces.json")" = public ]
    [[ "$(cat "$T/note-commentaire")" == "https://gitlab.example.org/tiers/widget/-/issues/277#note_"* ]]
  fi
  # the attachments, every byte; published BEFORE the comment
  [ "$(jq -c '.[0].files' "$STUB_DIR/pieces.json")" = '{".note du banc.txt":"é, mesuré le 16/11\n","mesures.csv":"t;v\n1;2\n"}' ]
  [ "$(grep -n -- '--method POST' "$STUB_DIR/calls" | head -1 | grep -c 'gists\|snippets')" -eq 1 ]
  # the comment is the text, its link in the place of {{pieces}}, nothing else
  python3 - "$TEXTE" "$STUB_DIR/comments.json" "$url" <<'PY'
import json,sys
text = open(sys.argv[1], newline="").read()
body = json.load(open(sys.argv[2]))[0]["body"]
assert body == text.replace("{{pieces}}", sys.argv[3]), repr(body)
PY
}
@test "[github] envoi : le gist d'abord, puis le commentaire avec son lien à la place de {{pieces}} ; le texte à l'octet" { _forge github; scn_envoi; }
@test "[gitlab] envoi : le snippet d'abord, puis le commentaire avec son lien à la place de {{pieces}} ; le texte à l'octet" { _forge gitlab; scn_envoi; }

scn_lien_en_fin() {
  _pieces
  printf 'Bonjour,\n\nvoici les mesures.' > "$TEXTE"
  _commente --pieces amont/mesures
  _ok
  _envoi || { echo "$output"; return 1; }
  python3 - "$TEXTE" "$STUB_DIR/comments.json" "$(cat "$T/note-pieces")" <<'PY'
import json,sys
text = open(sys.argv[1], newline="").read()
body = json.load(open(sys.argv[2]))[0]["body"]
assert body == text + "\n\n" + sys.argv[3] + "\n", repr(body)
PY
}
@test "[github] sans {{pieces}}, le lien s'ajoute en dernier paragraphe, rien d'autre" { _forge github; scn_lien_en_fin; }
@test "[gitlab] sans {{pieces}}, le lien s'ajoute en dernier paragraphe, rien d'autre" { _forge gitlab; scn_lien_en_fin; }

scn_sans_pieces() {
  printf 'Merci, la correction règle notre cas.\n' > "$TEXTE"
  CIBLE=pr/12
  run "$SUT" contribute commenter fleet/demo --sur pr --numero 12 --texte-fichier "$TEXTE"
  _ok
  [ "$(cat "$SAS_STORE/sorte")" = "comment|pr/12|comment_pr=yes||" ]
  _envoi || { echo "$output"; return 1; }
  [ "$(cat "$T/note-pieces")" = aucune ]
  [ "$(_publies)" -eq 0 ]
  [ "$(_commentaires)" -eq 1 ]
  [ "$(_corps 0)" = "$(cat "$TEXTE")" ]
  python3 - "$TEXTE" "$STUB_DIR/comments.json" <<'PY'
import json,sys
assert json.load(open(sys.argv[2]))[0]["body"] == open(sys.argv[1], newline="").read()
PY
  if [[ "$FORGE_KIND" == gitlab ]]; then
    [[ "$(cat "$T/note-commentaire")" == "https://gitlab.example.org/tiers/widget/-/merge_requests/12#note_"* ]]
  fi
}
@test "[github] sans pièce jointe, sur une PR : le texte seul, à l'octet ; aucun gist" { _forge github; scn_sans_pieces; }
@test "[gitlab] sans pièce jointe, sur une MR : le texte seul, à l'octet ; aucun snippet" { _forge gitlab; scn_sans_pieces; }

scn_correction() {
  _pieces
  _commente --pieces amont/mesures
  _ok
  _corrige commentaire.md $'Bonjour,\n\nmesures corrigées par le capitaine : {{pieces}}\n'
  _corrige pieces/mesures.csv $'t;v\n1;3\n'
  _envoi || { echo "$output"; return 1; }
  [[ "$(_corps 0)" == "Bonjour,"$'\n\n'"mesures corrigées par le capitaine : https://"* ]]
  [ "$(jq -r '.[0].files["mesures.csv"]' "$STUB_DIR/pieces.json")" = $'t;v\n1;3' ]
}
@test "[github] une correction du capitaine dans le sas est ce qui part" { _forge github; scn_correction; }
@test "[gitlab] une correction du capitaine dans le sas est ce qui part" { _forge gitlab; scn_correction; }

# ─── 3. l'idempotence : un échec après chaque appel externe, puis la relance ──────────────────────

scn_idempotence() {
  _pieces
  _commente --pieces amont/mesures
  _ok
  # one send without failure: how many API calls it makes
  rm -f "$STUB_DIR/count"
  _envoi || { echo "$output"; return 1; }
  local total n tries; total="$(cat "$STUB_DIR/count")"
  [ "$total" -ge 4 ]
  for n in $(seq 1 "$total"); do
    rm -f "$STUB_DIR/pieces.json" "$STUB_DIR/comments.json" "$STUB_DIR/count" "$T/note-pieces" "$T/note-commentaire"
    tries=0
    export STUB_FAIL_AT="$n"
    until _envoi; do
      tries=$((tries + 1))
      [ "$tries" -lt 3 ] || { echo "appel $n : l'envoi ne finit pas — $output"; return 1; }
    done
    unset STUB_FAIL_AT
    [ "$tries" -eq 1 ] || { echo "appel $n : l'échec n'a pas eu lieu ($tries)"; return 1; }
    [ "$(_publies)" -eq 1 ] || { echo "appel $n : $(_publies) publications"; return 1; }
    [ "$(_commentaires)" -eq 1 ] || { echo "appel $n : $(_commentaires) commentaires"; return 1; }
  done
}
@test "[github] un échec après chaque appel externe, puis la relance : un seul gist, un seul commentaire" { _forge github; scn_idempotence; }
@test "[gitlab] un échec après chaque appel externe, puis la relance : un seul snippet, un seul commentaire" { _forge gitlab; scn_idempotence; }

scn_relance_apres_succes_non_note() {
  _pieces
  _commente --pieces amont/mesures
  _ok
  _envoi || { echo "$output"; return 1; }
  # the two steps ran at the forge, and the sas noted nothing: the relaunch finds both
  rm -f "$T/note-pieces" "$T/note-commentaire"
  _envoi || { echo "$output"; return 1; }
  [[ "$output" == *"déjà sur l'issue #277"* ]]
  [ "$(_publies)" -eq 1 ]
  [ "$(_commentaires)" -eq 1 ]
}
@test "[github] des étapes faites et non notées : la relance retrouve le gist et le commentaire" { _forge github; scn_relance_apres_succes_non_note; }
@test "[gitlab] des étapes faites et non notées : la relance retrouve le snippet et le commentaire" { _forge gitlab; scn_relance_apres_succes_non_note; }

# ─── 4. les capacités et la cible ─────────────────────────────────────────────────────────────────

scn_capacites() {
  _pieces
  STUB_ISSUES=off _commente
  _ko
  [[ "$output" == *"comment_issue=no"* ]]
  [[ "$output" == *"aucun sas"* ]]
  if [[ "$FORGE_KIND" == github ]]; then
    STUB_SCOPES="repo" _commente --pieces amont/mesures
  else
    STUB_SNIPPETS=off _commente --pieces amont/mesures
  fi
  _ko
  [[ "$output" == *"attach=no"* ]]
  [ "$(_opens)" -eq 0 ]
  # attach no is no refusal for a comment without attachments
  printf 'Bonjour, sans pièce jointe.\n' > "$TEXTE"
  if [[ "$FORGE_KIND" == github ]]; then STUB_SCOPES="repo" _commente; else STUB_SNIPPETS=off _commente; fi
  _ok
  [ "$(_opens)" -eq 1 ]
  # unknown is no refusal: the sas opens, the capability goes to the captain
  rm -f "$SAS_STORE/opens"
  STUB_RIGHTS=non-membre _commente
  _ok
  [ "$(_opens)" -eq 1 ]
  [ "$(cat "$SAS_STORE/sorte")" = "comment|issue/277|comment_issue=unknown||" ]
  [ "$(_posts)" -eq 0 ]
}
@test "[github] capacités : no refuse (commenter, joindre des pièces), unknown ouvre le sas et le dit" { _forge github; scn_capacites; }
@test "[gitlab] capacités : no refuse (commenter, joindre des pièces), unknown ouvre le sas et le dit" { _forge gitlab; scn_capacites; }

scn_cible() {
  for n in 999 12; do
    run "$SUT" contribute commenter fleet/demo --sur issue --numero "$n" --texte-fichier "$TEXTE"
    _ko
    [[ "$output" == *"l'issue #$n n'existe pas sur $FORGE_HOST/tiers/widget"* ]]
  done
  STUB_THREAD_FAIL=1 _commente
  _ko
  [[ "$output" == *"est illisible (forge-cli comment-target, code 3"* ]]
  for bad in "--sur mr --numero 1" "--sur issue --numero 0" "--sur issue --numero x"; do
    # shellcheck disable=SC2086
    run "$SUT" contribute commenter fleet/demo $bad --texte-fichier "$TEXTE"
    _ko
  done
  [ "$(_opens)" -eq 0 ]
}
@test "[github] une cible absente (ou une PR nommée issue), illisible ou mal dite refuse au lancement" { _forge github; scn_cible; }
@test "[gitlab] une cible absente (ou une MR nommée issue), illisible ou mal dite refuse au lancement" { _forge gitlab; scn_cible; }

# ─── 5. les pièces jointes : un dossier plat de fichiers texte UTF-8 non vides ────────────────────

scn_pieces_refusees() {
  local cas
  _atelier ok/a.txt $'a\n'
  _atelier sousdossier/a.txt $'a\n'; _atelier sousdossier/sous/b.txt $'b\n'
  _atelier binaire/a.bin $'\xff\xfe\x00'
  _atelier vide/a.txt ''
  _atelier blanc/a.txt $' \n'
  mkdir -p "$W/lien"; ln -s ../ok/a.txt "$W/lien/a.txt"; git -C "$W" add -A
  git -C "$W" -c user.name=g -c user.email=g@lcars.local commit -q -m lien; git -C "$W" push -q "$FORGE" workshop
  # committed in the workshop, never published: it is not what the forge carries
  mkdir -p "$W/brouillon"; printf 'x\n' > "$W/brouillon/a.txt"
  git -C "$W" add -A; git -C "$W" -c user.name=g -c user.email=g@lcars.local commit -q -m brouillon
  for cas in sousdossier:sous-dossier binaire:UTF-8 vide:vide blanc:vide lien:lien \
             brouillon:"n'est pas un dossier de l'atelier publié" absent:"n'est pas un dossier de l'atelier publié" \
             ok/a.txt:"n'est pas un dossier de l'atelier publié" ../ok:"relatif à sa racine" /ok:"relatif à sa racine"; do
    _commente --pieces "${cas%%:*}"
    _ko
    [[ "$output" == *"${cas#*:}"* ]] || { echo "${cas%%:*} : $output"; return 1; }
  done
  [ "$(_opens)" -eq 0 ]
  [ "$(_posts)" -eq 0 ]
  _commente --pieces ok/
  _ok
}
@test "[github] pièces jointes : sous-dossier, lien, binaire, vide, non publié refusent au lancement ; rien n'est créé" { _forge github; scn_pieces_refusees; }
@test "[gitlab] pièces jointes : sous-dossier, lien, binaire, vide, non publié refusent au lancement ; rien n'est créé" { _forge gitlab; scn_pieces_refusees; }

scn_pieces_refusees_a_l_envoi() {
  _pieces
  _commente --pieces amont/mesures
  _ok
  _corrige pieces/sous/b.txt $'b\n'
  _etape pieces
  _ko
  [[ "$output" == *"sous-dossier"* ]]
  [ "$(_posts)" -eq 0 ]
}
@test "[github] un sous-dossier ajouté dans le sas refuse à l'envoi, rien ne part" { _forge github; scn_pieces_refusees_a_l_envoi; }
@test "[gitlab] un sous-dossier ajouté dans le sas refuse à l'envoi, rien ne part" { _forge gitlab; scn_pieces_refusees_a_l_envoi; }

# ─── 6. ce qui part est jugé, au lancement et sur la tête approuvée ───────────────────────────────

scn_juge_lancement() {
  _pieces
  printf 'Bonjour.\n\nCo-authored-by: LCARS-engineer <x@lcars.local>\n' > "$T/interne.md"
  run "$SUT" contribute commenter fleet/demo --sur issue --numero 277 --texte-fichier "$T/interne.md"
  _ko
  [[ "$output" == *"le texte du commentaire porte une référence interne"* ]]
  _atelier amont/fuite/a.txt $'écrit par fleet_engineer@lcars.local\n'
  _commente --pieces amont/fuite
  _ko
  [[ "$output" == *"la pièce jointe « a.txt » porte une référence interne"* ]]
  _atelier amont/secret/a.txt $'SECRET-PLANTE\n'
  _commente --pieces amont/secret
  _ko
  [[ "$output" == *"REFUS"$'\t'"pieces/a.txt"* ]]
  [[ "$output" == *"la garde REFUSE"* ]]
  printf 'Deux liens : {{pieces}} et {{pieces}}\n' > "$T/deux.md"
  run "$SUT" contribute commenter fleet/demo --sur issue --numero 277 --texte-fichier "$T/deux.md" --pieces amont/mesures
  _ko
  [[ "$output" == *"2 fois {{pieces}}"* ]]
  _commente
  _ko
  [[ "$output" == *"n'a pas de pièce jointe"* ]]
  [ "$(_opens)" -eq 0 ]
  [ "$(_posts)" -eq 0 ]
}
@test "[github] au lancement : référence interne, secret, place du lien jugés ; un constat refuse, rien n'est créé" { _forge github; scn_juge_lancement; }
@test "[gitlab] au lancement : référence interne, secret, place du lien jugés ; un constat refuse, rien n'est créé" { _forge gitlab; scn_juge_lancement; }

scn_juge_envoi() {
  _pieces
  _commente --pieces amont/mesures
  _ok
  _corrige commentaire.md $'Bonjour, SECRET-PLANTE : {{pieces}}\n'
  _etape pieces
  _ko
  [[ "$output" == *"REFUS"$'\t'"commentaire.md"* ]]
  [[ "$output" == *"le sas est gardé"* ]]
  _corrige commentaire.md $'Bonjour : {{pieces}}\n'
  _corrige pieces/mesures.csv $'LCARS-Ticket: 12\n'
  _etape pieces
  _ko
  [[ "$output" == *"la pièce jointe « mesures.csv » porte une référence interne"* ]]
  _corrige pieces/mesures.csv $'t;v\n'
  _corrige notes.md $'pour moi\n'
  _etape pieces
  _ko
  [[ "$output" == *"la tête du sas porte « notes.md »"* ]]
  [ "$(_posts)" -eq 0 ]
}
@test "[github] sur la tête approuvée : une correction du capitaine est rejugée ; un constat refuse, rien ne part" { _forge github; scn_juge_envoi; }
@test "[gitlab] sur la tête approuvée : une correction du capitaine est rejugée ; un constat refuse, rien ne part" { _forge gitlab; scn_juge_envoi; }

# ─── 7. la destination figée ──────────────────────────────────────────────────────────────────────

scn_destination() {
  _pieces
  _commente --pieces amont/mesures
  _ok
  jq '.upstream_repo = "autre/widget"' "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json" > "$T/b" \
    && mv "$T/b" "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json"
  _etape pieces
  [ "$status" -eq 5 ]
  [[ "$output" == *"DESTINATION CHANGEE"* ]]
  rm "$HOMEDIR/.lcars/contribute/fleet__demo/tiers.json"
  _etape pieces
  [ "$status" -eq 5 ]
  [ "$(_posts)" -eq 0 ]
}
@test "[github] un correspondant changé ou retiré depuis le sas : code 5, rien ne part" { _forge github; scn_destination; }
@test "[gitlab] un correspondant changé ou retiré depuis le sas : code 5, rien ne part" { _forge gitlab; scn_destination; }
