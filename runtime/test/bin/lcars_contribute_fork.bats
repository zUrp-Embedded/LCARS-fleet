#!/usr/bin/env bats
# bats tests for `lcars contribute fork` and `lcars contribute envoyer-fork` — le fork de la cible d'un
# correspondant, comme un envoi, par le sas
#
# The third party's repositories are bare repositories on disk; `https://<forge>/` reaches them
# through an `insteadOf` in the test HOME's gitconfig. The REAL `lcars` and `forge-cli.sh` run, over
# one double of `gh` and `glab` on the PATH that plays the third party's API: the account, the
# repositories and their fork network (kept in a file), the rights (Owner on the repositories named in
# STUB_OWNER), the creation of a fork — counted, renamed with STUB_RENOMME, created empty with
# STUB_FORK_LENT (the forge is still copying it), failing after it made the fork when the file
# `fork-echoue` exists — and the link of a copy (GitLab). The release is doubled for the sas's door:
# it lays the head in a bare repository, the sas, and keeps what it was given.
#
# Time 2 is played here as the runtime plays it on the captain's yes (`ProjectContribute.Sas.Fork`):
# one step at a time, the head read in the sas — the sas's own bookkeeping is witnessed in ExUnit
# (`project_contribute_sas_fork_test.exs`).
#
# Every scenario that both forges can play runs on both: a `scn_*` function, and one @test per forge.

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
  export LCARS_AUTHORITY_ASK_BIN="$T/ask"
  printf '#!/usr/bin/env bash\nprintf "t\\n"\n' > "$LCARS_AUTHORITY_ASK_BIN"; chmod +x "$LCARS_AUTHORITY_ASK_BIN"
  export LCARS_CODE_ROOT="$T/projects"; mkdir -p "$LCARS_CODE_ROOT/demo"

  cat > "$T/release" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *Roster.eval_main*) printf '%s\n' system_architect fleet_engineer ;;
  *ContributeSas.eval_open*)
    rm -rf "$SAS_STORE/sas.git"; git init -q --bare "$SAS_STORE/sas.git"
    git -C "$LCARS_SAS_GIT_DIR" push -q "$SAS_STORE/sas.git" \
        "$LCARS_SAS_BASE:refs/heads/base" "$LCARS_SAS_COMMIT:refs/heads/contribution" || exit 1
    printf '%s|%s|%s|%s|%s\n' "${LCARS_SAS_KIND:-}" "${LCARS_SAS_TARGET:-}" "${LCARS_SAS_GESTE:-}" \
      "${LCARS_SAS_CAPACITES:-}" "${LCARS_SAS_DEST_PUSH:-}" > "$SAS_STORE/sorte"
    printf '%s' "${LCARS_SAS_CONSTATS:-}" > "$SAS_STORE/constats"
    printf '%s\n' "$LCARS_SAS_TITLE" > "$SAS_STORE/title"; cp "$LCARS_SAS_DESCRIPTION_FILE" "$SAS_STORE/description"
    printf '%s|%s\n' "$LCARS_SAS_REPO" "$LCARS_SAS_CORRESPONDENT" >> "$SAS_STORE/opens"
    echo "contribute fork: sas lcars-sas/demo ouvert — RIEN n'est parti chez le tiers"
    echo "contribute fork: sas du fork $LCARS_SAS_TARGET -> https://forge.lcars.test/lcars-sas/demo/pulls/1" ;;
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
import json, os, subprocess, sys, urllib.parse
cli, argv = os.path.basename(sys.argv[0]), sys.argv[1:]
D, R = os.environ["STUB_DIR"], os.environ["STUB_REMOTES"]
gh = cli == "gh"
def log(line):
    with open(os.path.join(D, "calls"), "a") as fh: fh.write(line + "\n")
log("CLI %s %s" % (cli, " ".join(argv)))
def die(msg, code=1): sys.stderr.write(msg + "\n"); sys.exit(code)
def out(obj): sys.stdout.write(json.dumps(obj) + "\n"); sys.exit(0)
def opt(name): return argv[argv.index(name) + 1] if name in argv else None
def fields():
    return dict(argv[i + 1].split("=", 1) for i, a in enumerate(argv) if a in ("--raw-field", "--field"))
NOT_FOUND = "gh: Not Found (HTTP 404)" if gh else "glab: 404 Not found (HTTP 404)"
ME = {"login": "lordzurp", "username": "lordzurp", "id": 649210, "name": "Ti nicO"}
def state(name, default):
    p = os.path.join(D, name)
    return json.load(open(p)) if os.path.exists(p) else default
def save(name, value): json.dump(value, open(os.path.join(D, name), "w"))
forks = state("forks.json", {})          # repository -> the repository it is a fork of
ids = state("ids.json", {})
def id_of(repo):
    if repo not in ids:
        ids[repo] = len(ids) + 1; save("ids.json", ids)
    return ids[repo]
def repo_of(key):
    if key.isdigit():
        return [r for r, i in ids.items() if str(i) == key][0]
    return urllib.parse.unquote(key)
def bare(repo): return os.path.join(R, repo + ".git")
def exists(repo): return os.path.isdir(bare(repo))
def parent(repo):
    if os.environ.get("STUB_PAS_FORK"): return None
    return forks.get(repo)
OWNER = os.environ.get("STUB_OWNER", "").split()
def mine(repo): return repo in OWNER or repo.split("/")[0] == ME["login"]
def create_fork(target, owner, name):
    if os.environ.get("STUB_RENOMME"): name += "-1"
    new = owner + "/" + name
    os.makedirs(os.path.dirname(bare(new)), exist_ok=True)
    if os.environ.get("STUB_FORK_LENT"):
        subprocess.run(["git", "init", "-q", "--bare", bare(new)], check=True)
    else:
        subprocess.run(["git", "clone", "-q", "--bare", bare(target), bare(new)], check=True, capture_output=True)
    forks[new] = target; save("forks.json", forks)
    log("FORK-CREATE %s <- %s" % (new, target))
    marker = os.path.join(D, "fork-echoue")
    if os.path.exists(marker):
        os.remove(marker); die("HTTP 502: Bad Gateway")
    return new
if argv[:2] == ["auth", "status"]: sys.exit(0)
if argv[:2] == ["repo", "view"]:
    repo = argv[2].split("/", 1)[1] if gh else argv[2]
    if not exists(repo): die("could not resolve repository: not found")
    print(json.dumps({"name": repo.split("/")[-1]})); sys.exit(0)
if argv[0] != "api": die("appel inconnu: %s %s" % (cli, " ".join(argv)), 64)
args = [a for i, a in enumerate(argv[1:], 1) if not a.startswith("--")
        and argv[i - 1] not in ("--hostname", "--method", "--raw-field", "--field")]
path = args[0]
method = opt("--method") or "GET"
p, _, query = path.partition("?")
seg = p.split("/")
if p == "user":
    if "--include" in argv: sys.stdout.write("HTTP/2.0 200 OK\r\nX-Oauth-Scopes: gist, repo\r\n\r\n")
    out(ME)
if p == "user/emails":
    out([{"email": "nico@example.org", "primary": True, "visibility": "private"}])
if gh and seg[0] == "repos" and len(seg) >= 3:
    repo = seg[1] + "/" + seg[2]
    if not exists(repo): die(NOT_FOUND)
    if len(seg) == 3:
        f = parent(repo)
        d = {"id": id_of(repo), "full_name": repo, "default_branch": "main", "archived": False,
             "visibility": "public", "has_issues": True, "owner": {"type": "User"}, "fork": f is not None,
             "permissions": {"admin": mine(repo), "maintain": False, "push": mine(repo) or repo == "tiers/widget",
                             "triage": False, "pull": True}}
        if f: d["parent"] = d["source"] = {"id": id_of(f), "full_name": f}
        out(d)
    if seg[3:] == ["forks"] and method == "POST":
        f = fields()
        new = create_fork(repo, f.get("organization") or ME["login"], f.get("name") or seg[2])
        out({"full_name": new, "fork": True})
if not gh and seg[0] == "projects":
    repo = repo_of(seg[1])
    if not exists(repo): die(NOT_FOUND)
    if len(seg) == 2:
        d = {"id": id_of(repo), "path_with_namespace": repo, "default_branch": "main", "archived": False,
             "visibility": "public", "issues_access_level": "enabled", "merge_requests_access_level": "enabled",
             "snippets_access_level": "enabled"}
        f = parent(repo)
        if f: d["forked_from_project"] = {"id": id_of(f)}
        out(d)
    if seg[2:4] == ["members", "all"]:
        out({"access_level": 50 if mine(repo) else 30})
    if seg[2:] == ["fork"] and method == "POST":
        f = fields()
        name = f.get("path") or repo.split("/")[-1]
        new = create_fork(repo, f.get("namespace_path") or ME["username"], name)
        out({"path_with_namespace": new, "forked_from_project": {"id": id_of(repo)}})
    if len(seg) == 4 and seg[2] == "fork" and method == "POST":
        if forks.get(repo): die("glab: 409 Conflict (HTTP 409): Project already forked", 1)
        forks[repo] = repo_of(seg[3]); save("forks.json", forks)
        log("FORK-LINK %s -> %s" % (repo, forks[repo]))
        out({"path_with_namespace": repo, "forked_from_project": {"id": int(seg[3])}})
die("api inconnue: %s %s" % (method, path), 64)
EOF
  chmod +x "$STUBS/forge-stub"
  ln -s forge-stub "$STUBS/gh"; ln -s forge-stub "$STUBS/glab"
  export PATH="$STUBS:$PATH"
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
  printf 'demo\n' > "$A/README.md"
  git -C "$A" add -A
  git -C "$A" -c user.name=tiers -c user.email=tiers@tiers.org commit -q -m "init de l'amont"
  git -C "$A" push -q origin main
}

BINDING_REL=".lcars/contribute/fleet__demo/tiers.json"

_correspondant() { # <push_repo>
  cat > "$HOMEDIR/$BINDING_REL" <<EOF
{"name":"tiers","forge":"pool","host":"$FORGE_KIND","dest_host":"$FORGE_HOST","upstream_repo":"tiers/widget",
 "push_repo":"$1","base":"main","public_name":"Ti nicO","public_email":"nico@example.org",
 "linked_by":"permanent-starfleet","linked_at":"2026-11-18T10:00:00Z"}
EOF
  chmod 600 "$HOMEDIR/$BINDING_REL"
  jq '{correspondent: .name} + (. | {host, dest_host, upstream_repo, push_repo, base, public_name, public_email})' \
    "$HOMEDIR/$BINDING_REL" > "$T/destination.json"
}

_copie() { # <owner/nom> — a copy of the third party's history, ours, no fork of anything
  mkdir -p "$STUB_REMOTES/${1%/*}"
  git clone -q --bare "$UP" "$STUB_REMOTES/$1.git"
}

_fork() { "$SUT" contribute fork fleet/demo "$@"; }
_tete() { git -C "$SAS_STORE/sas.git" rev-parse refs/heads/contribution; }
_ok() { [ "$status" -eq 0 ] || { echo "$output"; return 1; }; }
_ko() { [ "$status" -ne 0 ] || { echo "$output"; return 1; }; }
_opens() { [[ -e "$SAS_STORE/opens" ]] && wc -l < "$SAS_STORE/opens" || echo 0; }
_creations() { grep -c '^FORK-CREATE ' "$STUB_DIR/calls" 2>/dev/null || true; }
_liens() { grep -c '^FORK-LINK ' "$STUB_DIR/calls" 2>/dev/null || true; }
_lier() { jq -r "$1" "$HOMEDIR/$BINDING_REL"; }

# One step of time 2, on the head of the sas, as the sas plays it.
_etape() { # <etape> [--fork <f>]
  local etape="$1"; shift
  run "$SUT" contribute envoyer-fork fleet/demo --correspondant tiers --etape "$etape" \
    --destination-fichier "$T/destination.json" --sas lcars-sas/demo-0a1b \
    --depot "$SAS_STORE/sas.git" --tete "$(_tete)" --demandeur fleet-demo-architect "$@"
}
_resultat() { tail -n 1 <<<"$output" | sed -n 's/^contribute envoyer-fork: fork [a-z]* = \(.*\)$/\1/p'; }

# A sas record of the project, as the runtime writes it: <kind> <state> [correspondent].
_sas_vivant() {
  mkdir -p "$HOMEDIR/.lcars/contribute/.sas"
  printf '{"repo":"fleet/demo","kind":"%s","state":"%s","correspondent":"%s","url":"https://forge.lcars.test/lcars-sas/autre/pulls/1","sas":"lcars-sas/autre","pr":1,"target":"t"}' \
    "$1" "$2" "${3:-tiers}" > "$HOMEDIR/.lcars/contribute/.sas/fleet__demo@${3:-tiers}@$1@x.json"
}

# ─── 1. lancer : l'essai, puis le sas ─────────────────────────────────────────────────────────────

scn_essai() {
  run _fork --correspondant tiers --creer --essai
  _ok
  [[ "$output" == *"ESSAI — vers « tiers » : CRÉER le fork $FORGE_HOST/lordzurp/widget de la cible $FORGE_HOST/tiers/widget (espace « lordzurp », nom « widget »)"* ]]
  [[ "$output" == *"capacités : fork_create=unknown"* ]]
  [[ "$output" == *"la capacité fork_create est mesurée « unknown » : ce n'est pas un refus"* ]]
  [[ "$output" == *'|   "geste": "creer",'* && "$output" == *'|   "espace": "lordzurp",'* ]]
  [[ "$output" == *'|   "cible": "tiers/widget",'* && "$output" == *'|   "nom": "widget"'* ]]
  [[ "$output" == *"ESSAI — RIEN n'a été créé : ni sas, ni rien chez le tiers."* ]]
  # an organization or a group, another name
  run _fork --creer --espace zurp-org --nom widget-lcars --essai
  _ok
  [[ "$output" == *"CRÉER le fork $FORGE_HOST/zurp-org/widget-lcars"* ]]
  [ "$(_opens)" -eq 0 ]
  [ "$(_creations)" -eq 0 ]
  [ ! -e "$SAS_STORE/sas.git" ]
  [ "$(_lier .push_repo)" = tiers/widget ]
}
@test "[github] essai : le geste, le fork attendu (l'espace du compte, le nom de la cible), la capacité ; rien de créé" { _forge github; scn_essai; }
@test "[gitlab] essai : le geste, le fork attendu (l'espace du compte, le nom de la cible), la capacité ; rien de créé" { _forge gitlab; scn_essai; }

scn_sas() {
  run _fork --creer
  _ok
  [[ "$(tail -n 1 <<<"$output")" == *"sas du fork lordzurp/widget -> https://forge.lcars.test/lcars-sas/demo/pulls/1" ]]
  [ "$(cat "$SAS_STORE/sorte")" = "fork|lordzurp/widget|creer|fork_create=unknown|tiers/widget" ]
  [ "$(cat "$SAS_STORE/opens")" = "fleet/demo|tiers" ]
  [ "$(cat "$SAS_STORE/title")" = "Fork de $FORGE_HOST/tiers/widget : créer lordzurp/widget" ]
  grep -q "capacité fork_create est mesurée « unknown »" "$SAS_STORE/constats"
  # the head of the sas: fork.json, alone, which the captain reads and corrects
  [ "$(git -C "$SAS_STORE/sas.git" ls-tree --name-only "$(_tete)")" = fork.json ]
  [ "$(git -C "$SAS_STORE/sas.git" show "$(_tete):fork.json" | jq -c .)" = '{"geste":"creer","cible":"tiers/widget","espace":"lordzurp","nom":"widget"}' ]
  [ -z "$(git -C "$SAS_STORE/sas.git" ls-tree "$(git -C "$SAS_STORE/sas.git" rev-parse refs/heads/base)")" ]
  grep -q '\*\*Ce qui part est le geste que décrit `fork.json`' "$SAS_STORE/description"
  grep -q "sous le nom que la forge rend, pas celui demandé" "$SAS_STORE/description"
  grep -q "Pour corriger : pousse un commit" "$SAS_STORE/description"
  [ "$(_creations)" -eq 0 ]
  [ "$(_lier .push_repo)" = tiers/widget ]
}
@test "[github] le sas porte le geste, fork.json seul ; rien n'est créé chez le tiers" { _forge github; scn_sas; }
@test "[gitlab] le sas porte le geste, fork.json seul ; rien n'est créé chez le tiers" { _forge gitlab; scn_sas; }

# ─── 2. les refus au lancement ────────────────────────────────────────────────────────────────────

scn_refus() {
  # a correspondent that already pushes elsewhere: changing a fork is starfleet's relinking
  _copie moi/widget
  _correspondant moi/widget
  run _fork --creer
  _ko
  [[ "$output" == *"pousse déjà dans $FORGE_HOST/moi/widget, pas dans sa cible — changer de fork n'est pas un envoi"* ]]
  [[ "$output" == *"contribute link fleet/demo tiers --fork <owner/nom> --remplacer"* ]]
  _correspondant tiers/widget
  # the expected name is a repository outside the target's network
  _copie lordzurp/widget
  run _fork --creer
  _ko
  [[ "$output" == *"$FORGE_HOST/lordzurp/widget existe et n'est pas un fork de la cible"* ]]
  # the fork named is the target itself
  run _fork --creer --espace tiers
  _ko
  [[ "$output" == *"le fork nommé est la cible elle-même"* ]]
  # a malformed name or namespace
  run _fork --creer --nom 'a/b'
  _ko
  [[ "$output" == *"« nom » n’est pas un nom de dépôt"* ]]
  run _fork --creer --espace '../x'
  _ko
  [[ "$output" == *"« espace » n’est pas un espace de noms"* ]]
  # one gesture
  run _fork --creer --relier moi/widget
  _ko
  [[ "$output" == *"un seul geste"* ]]
  [ "$(_opens)" -eq 0 ]
  [ "$(_creations)" -eq 0 ]
}
@test "[github] refus : un correspondant qui pousse déjà ailleurs, un nom pris hors du réseau, la cible elle-même, un nom illisible" { _forge github; scn_refus; }
@test "[gitlab] refus : un correspondant qui pousse déjà ailleurs, un nom pris hors du réseau, la cible elle-même, un nom illisible" { _forge gitlab; scn_refus; }

@test "[github] refus : relier une copie comme fork n'existe pas sur GitHub" {
  _forge github
  _copie moi/widget
  run _fork --relier moi/widget
  _ko
  [[ "$output" == *"relier une copie comme fork n'existe pas sur GitHub"* ]]
  [ "$(_opens)" -eq 0 ]
  refute grep -q 'CLI gh api' "$STUB_DIR/calls"
}

@test "[gitlab] refus : relier une copie absente, ou dont le compte n'est pas Owner (fork_link=no)" {
  _forge gitlab
  run _fork --relier moi/widget
  _ko
  [[ "$output" == *"la copie gitlab.example.org/moi/widget n'existe pas"* ]]
  _copie moi/widget
  run _fork --relier moi/widget
  _ko
  [[ "$output" == *"le rôle mesuré du compte sur la copie gitlab.example.org/moi/widget n'est pas Owner (fork_link=no"* ]]
  [ "$(_opens)" -eq 0 ]
  [ "$(_liens)" -eq 0 ]
}

scn_exclusif() {
  # another sas aims at the correspondent: no fork
  _sas_vivant comment open
  run _fork --creer
  _ko
  [[ "$output" == *"un autre sas vise le correspondant « tiers »"* ]]
  [[ "$output" == *"https://forge.lcars.test/lcars-sas/autre/pulls/1 (ouvert ou approuvé)"* ]]
  # sent, or toward another correspondent: it does not count
  _sas_vivant comment sent
  _sas_vivant comment open autre
  run _fork --creer --essai
  _ok
  rm -f "$HOMEDIR"/.lcars/contribute/.sas/*
  # a fork lives: no other send opens toward this correspondent, and starfleet does not relink it
  _sas_vivant fork open
  printf 'texte\n' > "$T/texte.md"
  run "$SUT" contribute run fleet/demo --correspondant tiers --branche b --titre t --description-fichier "$T/texte.md"
  _ko
  [[ "$output" == *"un sas de fork vise le correspondant « tiers »"* && "$output" == *"(fork, ouvert ou approuvé)"* ]]
  run "$SUT" contribute commenter fleet/demo --correspondant tiers --sur issue --numero 3 --texte-fichier "$T/texte.md"
  _ko
  [[ "$output" == *"un sas de fork vise le correspondant « tiers »"* ]]
  run "$SUT" contribute serie fleet/demo --correspondant tiers --lot a/s.bundle --base "$(printf 'b%.0s' {1..40})" \
    --place neuve --branche b --titre t --description-fichier "$T/texte.md"
  _ko
  [[ "$output" == *"un sas de fork vise le correspondant « tiers »"* ]]
  run _fork --creer --essai
  _ko
  run "$SUT" contribute unlink fleet/demo tiers
  _ko
  [[ "$output" == *"visé par un sas pas encore envoyé"* ]]
  [ "$(_opens)" -eq 0 ]
  [ "$(_creations)" -eq 0 ]
}
@test "[github] pas de fork pendant un autre envoi, ni d'autre envoi pendant un fork ; le refus nomme le sas" { _forge github; scn_exclusif; }
@test "[gitlab] pas de fork pendant un autre envoi, ni d'autre envoi pendant un fork ; le refus nomme le sas" { _forge gitlab; scn_exclusif; }

# ─── 3. l'envoi : le geste, l'attente, le correspondant ───────────────────────────────────────────

scn_envoi() {
  run _fork --creer
  _ok
  _etape fork
  _ok
  [ "$(_resultat)" = lordzurp/widget ]
  [[ "$output" == *"fork $FORGE_HOST/lordzurp/widget créé depuis $FORGE_HOST/tiers/widget"* ]]
  [ "$(_creations)" -eq 1 ]
  # the account's own namespace and the target's name are not said to the forge
  refute grep -qE 'organization=|namespace_path=|name=' "$STUB_DIR/calls"
  # the correspondent is not touched before its own step
  [ "$(_lier .push_repo)" = tiers/widget ]
  _etape attente --fork lordzurp/widget
  _ok
  [ "$(tail -n 1 <<<"$output")" = "contribute envoyer-fork: prêt = lordzurp/widget" ]
  [ "$(_lier .push_repo)" = tiers/widget ]
  _etape correspondant --fork lordzurp/widget
  _ok
  [[ "$(tail -n 1 <<<"$output")" == *"pousse dans $FORGE_HOST/lordzurp/widget -> https://$FORGE_HOST/lordzurp/widget" ]]
  # the system's write: the fork, the measure again, who and when; the rest as it was
  [ "$(_lier .push_repo)" = lordzurp/widget ]
  [ "$(_lier .push_by)" = "système" ]
  [ "$(_lier .push_for)" = fleet-demo-architect ]
  [ "$(_lier .push_sas)" = lcars-sas/demo-0a1b ]
  [[ "$(_lier .push_at)" =~ ^20[0-9]{2}-[0-9]{2}-[0-9]{2}T ]]
  [ "$(_lier .measure.push.repo)" = lordzurp/widget ]
  [ "$(_lier .measure.target.repo)" = tiers/widget ]
  [ "$(_lier .capabilities.push)" = yes ]
  [ "$(_lier .linked_by)" = permanent-starfleet ]
  [ "$(_lier .upstream_repo)" = tiers/widget ]
  [ "$(stat -c %a "$HOMEDIR/$BINDING_REL")" = 600 ]
  [ ! -e "$HOMEDIR/$BINDING_REL.tmp" ]
  # what `contribute list` shows of it
  run "$SUT" contribute list fleet/demo
  _ok
  [[ "$output" == *"poussée dans lordzurp/widget"* ]]
  [[ "$output" == *"place de poussée posée par le système le "*", pour fleet-demo-architect (fork par le sas lcars-sas/demo-0a1b)"* ]]
  [ "$(_creations)" -eq 1 ]
}
@test "[github] envoi : le fork créé, prêt, dans le réseau ; puis le correspondant pousse dans le fork, remesuré, qui et quand notés" { _forge github; scn_envoi; }
@test "[gitlab] envoi : le fork créé, prêt, dans le réseau ; puis le correspondant pousse dans le fork, remesuré, qui et quand notés" { _forge gitlab; scn_envoi; }

scn_idempotence() {
  run _fork --creer
  _ok
  # the forge makes the fork, then the answer fails: the step is not noted
  touch "$STUB_DIR/fork-echoue"
  _etape fork
  _ko
  [[ "$output" == *"la création du fork a échoué"* ]]
  [ "$(_creations)" -eq 1 ]
  # the retry finds the account's fork at the expected name, in the target's network: taken up
  _etape fork
  _ok
  [[ "$output" == *"$FORGE_HOST/lordzurp/widget existe déjà dans le réseau de la cible : il est repris, pas recréé"* ]]
  [ "$(_resultat)" = lordzurp/widget ]
  _etape fork
  _ok
  [ "$(_creations)" -eq 1 ]
}
@test "[github] idempotence : un échec après la création, puis la relance — la forge compte une seule création" { _forge github; scn_idempotence; }
@test "[gitlab] idempotence : un échec après la création, puis la relance — la forge compte une seule création" { _forge gitlab; scn_idempotence; }

scn_attente() {
  run _fork --creer
  _ok
  STUB_FORK_LENT=1 _etape fork
  _ok
  # the forge is still copying: the bounded wait fails, nothing touched
  LCARS_CONTRIBUTE_FORK_ATTENTE=0 _etape attente --fork lordzurp/widget
  _ko
  [[ "$output" == *"le fork $FORGE_HOST/lordzurp/widget n'est pas prêt après 0 s"* ]]
  [[ "$output" == *"reprend l'attente, sans recréer le fork"* ]]
  [ "$(_lier .push_repo)" = tiers/widget ]
  # the copy is done: the retry waits again, and creates nothing
  git -C "$A" push -q "$STUB_REMOTES/lordzurp/widget.git" main
  LCARS_CONTRIBUTE_FORK_ATTENTE=5 LCARS_CONTRIBUTE_FORK_PAS=1 _etape attente --fork lordzurp/widget
  _ok
  [ "$(_creations)" -eq 1 ]
  # a repository out of the target's network is not a fork it accepts
  STUB_PAS_FORK=1 _etape attente --fork lordzurp/widget
  _ko
  [[ "$output" == *"n'est pas dans le réseau de forks de la cible"* ]]
  STUB_PAS_FORK=1 _etape correspondant --fork lordzurp/widget
  _ko
  [ "$(_lier .push_repo)" = tiers/widget ]
}
@test "[github] attente : un fork pas prêt dans la limite échoue sans toucher au correspondant ; la relance reprend l'attente" { _forge github; scn_attente; }
@test "[gitlab] attente : un fork pas prêt dans la limite échoue sans toucher au correspondant ; la relance reprend l'attente" { _forge gitlab; scn_attente; }

@test "[github] le nom enregistré est celui que la forge rend, pas celui demandé" {
  _forge github
  run _fork --creer
  _ok
  STUB_RENOMME=1 _etape fork
  _ok
  [[ "$output" == *"la forge a nommé le fork lordzurp/widget-1 (demandé : lordzurp/widget)"* ]]
  [ "$(_resultat)" = lordzurp/widget-1 ]
  _etape attente --fork lordzurp/widget-1
  _ok
  _etape correspondant --fork lordzurp/widget-1
  _ok
  [ "$(_lier .push_repo)" = lordzurp/widget-1 ]
}

scn_espace() {
  run _fork --creer --espace zurp-org --nom widget-lcars
  _ok
  _etape fork
  _ok
  [ "$(_resultat)" = zurp-org/widget-lcars ]
  if [[ "$FORGE_KIND" == github ]]; then
    grep -q 'organization=zurp-org' "$STUB_DIR/calls" && grep -q 'name=widget-lcars' "$STUB_DIR/calls"
  else
    grep -q 'namespace_path=zurp-org' "$STUB_DIR/calls" && grep -q 'path=widget-lcars' "$STUB_DIR/calls"
  fi
}
@test "[github] un espace nommé (une organisation) et un autre nom sont dits à la forge" { _forge github; scn_espace; }
@test "[gitlab] un espace nommé (un groupe) et un autre nom sont dits à la forge" { _forge gitlab; scn_espace; }

@test "[gitlab] relier une copie dont le compte est Owner : reliée une fois, la relance ne la relie pas de nouveau ; le correspondant pousse dans la copie" {
  _forge gitlab
  _copie moi/widget
  export STUB_OWNER=moi/widget
  run _fork --relier moi/widget --essai
  _ok
  [[ "$output" == *"RELIER la copie gitlab.example.org/moi/widget comme fork de la cible gitlab.example.org/tiers/widget"* ]]
  [[ "$output" == *"capacités : fork_link=yes"* ]]
  run _fork --relier moi/widget
  _ok
  [ "$(cut -d'|' -f1-4 "$SAS_STORE/sorte")" = "fork|moi/widget|relier|fork_link=yes" ]
  [ "$(git -C "$SAS_STORE/sas.git" show "$(_tete):fork.json" | jq -c .)" = '{"geste":"relier","cible":"tiers/widget","copie":"moi/widget"}' ]
  _etape fork
  _ok
  [ "$(_resultat)" = moi/widget ]
  [ "$(_liens)" -eq 1 ]
  _etape fork
  _ok
  [[ "$output" == *"est déjà un fork de la cible : le lien n'est pas refait"* ]]
  [ "$(_liens)" -eq 1 ]
  _etape attente --fork moi/widget
  _ok
  _etape correspondant --fork moi/widget
  _ok
  [ "$(_lier .push_repo)" = moi/widget ]
  [ "$(_lier .capabilities.fork_link)" = yes ]
  [ "$(_creations)" -eq 0 ]
}

# ─── 4. la tête approuvée, rejugée ; la destination figée ─────────────────────────────────────────

_corrige() { # <contenu de fork.json> [fichier en plus] — the captain's commit in the sas
  local w="$T/corrige"
  rm -rf "$w"; git clone -q "$SAS_STORE/sas.git" "$w" 2>/dev/null
  git -C "$w" checkout -q contribution
  printf '%s\n' "$1" > "$w/fork.json"
  [[ -z "${2:-}" ]] || printf 'x\n' > "$w/$2"
  git -C "$w" add -A
  git -C "$w" -c user.name=capitaine -c user.email=c@example.org commit -q -m "corrige"
  git -C "$w" push -q origin contribution
}

scn_corrige() {
  run _fork --creer
  _ok
  # the captain names an organization: that is what is made
  _corrige '{"geste": "creer", "cible": "tiers/widget", "espace": "zurp-org", "nom": "widget"}'
  _etape fork
  _ok
  [ "$(_resultat)" = zurp-org/widget ]
  # what the head carries is judged again before anything is made
  local bad
  for bad in '{"geste": "creer", "cible": "autre/widget", "espace": "x", "nom": "w"}' \
             '{"geste": "supprimer", "cible": "tiers/widget"}' \
             '{"geste": "creer", "cible": "tiers/widget", "espace": "x", "nom": "w", "push_repo": "x/y"}' \
             'pas du json'; do
    _corrige "$bad"
    _etape fork
    _ko
    [[ "$output" == *"le geste est refusé"* ]]
  done
  _corrige '{"geste": "creer", "cible": "tiers/widget", "espace": "x", "nom": "w"}' autre.txt
  _etape fork
  _ko
  [[ "$output" == *"la tête du sas porte « autre.txt »"* ]]
  [ "$(_creations)" -eq 1 ]
}
@test "[github] la correction du capitaine est ce qui est fait ; une tête qui ne tient pas est refusée avant tout geste" { _forge github; scn_corrige; }
@test "[gitlab] la correction du capitaine est ce qui est fait ; une tête qui ne tient pas est refusée avant tout geste" { _forge gitlab; scn_corrige; }

scn_destination() {
  run _fork --creer
  _ok
  _etape fork
  _ok
  _etape attente --fork lordzurp/widget
  _ok
  _etape correspondant --fork lordzurp/widget
  _ok
  # the step played again — its line lost: the write is this sas's own, not a destination changed
  _etape correspondant --fork lordzurp/widget
  _ok
  [[ "$output" == *"pousse déjà dans $FORGE_HOST/lordzurp/widget, écrit par ce sas — rien n'est réécrit"* ]]
  # the same write seen from another sas, or by another step: a destination changed
  run "$SUT" contribute envoyer-fork fleet/demo --correspondant tiers --etape correspondant \
    --destination-fichier "$T/destination.json" --sas lcars-sas/un-autre --fork lordzurp/widget --demandeur x
  [ "$status" -eq 5 ]
  [[ "$output" == *"DESTINATION CHANGEE"* ]]
  _etape attente --fork lordzurp/widget
  [ "$status" -eq 5 ]
  # a correspondent removed
  rm -f "$HOMEDIR/$BINDING_REL"
  _etape fork
  [ "$status" -eq 5 ]
  [ "$(_creations)" -eq 1 ]
}
@test "[github] destination : l'écriture du correspondant par ce sas est la sienne ; une autre, ou un retrait, code 5" { _forge github; scn_destination; }
@test "[gitlab] destination : l'écriture du correspondant par ce sas est la sienne ; une autre, ou un retrait, code 5" { _forge gitlab; scn_destination; }
