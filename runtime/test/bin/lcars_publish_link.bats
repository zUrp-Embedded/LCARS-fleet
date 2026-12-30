#!/usr/bin/env bats
# bats tests for `lcars publish link` — lier n'est pas publier
#
# ⚖ capitaine, 2026-10-03 : « pourquoi approuver une cible de publication force automatiquement la
# publication, surtout quand ça réécrit tout ? » `publish link` déclare, et rien d'autre. Ce fichier
# tient :
#   · rien n'est poussé ;
#   · la destination nommée, ou l'AMONT du projet (déclaré par l'import) résolu dans le pool ;
#   · le CLI authentifié est exigé, et l'identité publique vient de SON compte (nom + noreply) ;
#   · une fois figée, l'identité ne change qu'avec --remplacer ;
#   · les gardes d'avant : création sur --creer, relier ailleurs sur --remplacer, une destination
#     pour un seul projet, l'identité publique vérifiée.

load ../support/refute

setup() {
  HOMEDIR="$BATS_TEST_TMPDIR/home"
  mkdir -p "$HOMEDIR/.lcars/forges" "$HOMEDIR/.lcars/publish"
  export HOME="$HOMEDIR"

  BIN="$BATS_TEST_TMPDIR/bin"; mkdir -p "$BIN"
  cp "$BATS_TEST_DIRNAME/../../bin/lcars" "$BIN/lcars"
  # The REAL rules: `publish link` sources them for the internal-address rule (never a copy of it).
  cp "$BATS_TEST_DIRNAME/../../bin/publish-rules.sh" "$BIN/publish-rules.sh"
  export LCARS_FACTS_SH="$BATS_TEST_DIRNAME/../../services/lib/facts.sh"
  SUT="$BIN/lcars"
  FCLOG="$BATS_TEST_TMPDIR/fclog"; : > "$FCLOG"
  CALLS="$BATS_TEST_TMPDIR/calls"; : > "$CALLS"

  printf '{"host":"github","dest_host":"github.com","owner":"zurp"}' > "$HOMEDIR/.lcars/forges/gh.json"
  printf 'FORGE_BASE_URL=file://%s/forge\n' "$HOMEDIR" > "$HOMEDIR/fleet.env"
  export LCARS_FLEET_ENV="$HOMEDIR/fleet.env"
  export LCARS_CODE_ROOT="$BATS_TEST_TMPDIR/projects"
  mkdir -p "$LCARS_CODE_ROOT/demo"   # the project's code face: it is on this machine

  # The release, for `lcars tool roles` (the fleet accounts' logins).
  RELEASE="$BATS_TEST_TMPDIR/rel/lcars_fleet"; mkdir -p "$(dirname "$RELEASE")"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" system_architect fleet_engineer\n' > "$RELEASE"
  chmod +x "$RELEASE"
  export LCARS_FLEET_BIN="$RELEASE"

  # Nothing may be pushed: git never pushes. A git spy records every push.
  cat > "$BIN/git" <<EOF
#!/usr/bin/env bash
echo "GIT \$*" >> "$CALLS"
[[ "\$1" == push ]] && exit 99
# ls-remote: STUB_LSREMOTE=empty (no ref), history (STUB_BRANCHES exist, default « trunk ») or
# broken (rc 128). A refs/heads/<b> pattern matches exactly, as git does for a plain name.
if [[ "\$1" == ls-remote ]]; then
  pat="\${@: -1}"
  case "\${STUB_LSREMOTE:-empty}" in
    empty)   [[ " \$* " == *" --exit-code "* ]] && exit 2; exit 0 ;;
    broken)  exit 128 ;;
    history)
      if [[ "\$pat" == refs/heads/* ]]; then
        for b in \${STUB_BRANCHES:-trunk}; do
          [[ "\$pat" == "refs/heads/\$b" ]] && { echo "0123456789abcdef0123456789abcdef01234567	\$pat"; exit 0; }
        done
        exit 2
      fi
      echo "0123456789abcdef0123456789abcdef01234567	refs/heads/x"; exit 0 ;;
  esac
fi
exec /usr/bin/git "\$@"
EOF
  chmod +x "$BIN/git"
  export PATH="$BIN:$PATH"
}

# The forge, as forge-cli.sh answers it. STUB_AUTH: auth-ok's code (0 logged in, 1 out, 4 no CLI);
# STUB_WHOAMI=fail: the CLI cannot say who is logged in.
_forge_cli_stub() { # <exit code for repo-exists>
  cat > "$BIN/forge-cli.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$FCLOG"
case "\$1" in
  auth-ok)        exit \${STUB_AUTH:-0} ;;
  repo-exists)    exit ${1} ;;
  default-branch) printf '%s\n' "\${STUB_DEFAULT-trunk}"; exit 0 ;;
  repo-create)    exit 0 ;;
  whoami)         [[ "\${STUB_WHOAMI:-}" == fail ]] && exit 3
                  [[ "\${STUB_WHOAMI:-}" == noscope ]] && { echo "forge-cli: gh auth refresh -h github.com -s user:email" >&2; exit 4; }
                  printf 'lordzurp\t649210\tTi nicO\t%s\t%s\n' "\${STUB_ADDR:-649210+lordzurp@users.noreply.github.com}" "\${STUB_SOURCE:-github:noreply}"; exit 0 ;;
  *)              exit 0 ;;
esac
EOF
  chmod +x "$BIN/forge-cli.sh"
}

binding() { cat "$HOMEDIR/.lcars/publish/fleet__demo.json"; }
nothing_pushed() { refute grep -q "^GIT push" "$CALLS"; }

# ─── lier n'est pas publier ────────────────────────────────────────────────────────────────────

@test "la liaison est écrite, sans mode, rien n'est poussé, et le geste suivant est dit" {
  _forge_cli_stub 0
  run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  nothing_pushed
  [ "$(binding | jq -r 'has("mode")')" = false ]
  [ "$(binding | jq -r .signe)" = false ]
  [ "$(binding | jq -r .dest_repo)" = zurp/widget ]
  [ "$(binding | jq -r .base)" = trunk ]
  [ "$(stat -c %a "$HOMEDIR/.lcars/publish/fleet__demo.json")" = 600 ]
  [[ "$output" == *"Rien n'a été poussé"* ]]
  [[ "$output" == *"publish run fleet/demo [--tag <vX.Y.Z>]"* ]]
}

@test "l'identité publique est celle du COMPTE authentifié : son nom, et l'adresse que SES réglages donnent" {
  _forge_cli_stub 0
  run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .publish_name)" = "Ti nicO" ]
  [ "$(binding | jq -r .publish_email)" = "649210+lordzurp@users.noreply.github.com" ]
  [ "$(binding | jq -r .identity_source)" = "github:noreply" ]
  rm -f "$HOMEDIR/.lcars/publish/fleet__demo.json"
  # l'adresse principale rendue publique sur le compte : c'est elle, LCARS ne choisit pas
  STUB_ADDR=lordzurp@example.com STUB_SOURCE=github:primary-public \
    run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .publish_email)" = "lordzurp@example.com" ]
  [ "$(binding | jq -r .identity_source)" = "github:primary-public" ]
}

@test "le réglage de l'adresse ne se lit pas (scope user:email absent) : refus qui dit le geste, rien n'est lié" {
  _forge_cli_stub 0
  STUB_WHOAMI=noscope run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -ne 0 ]
  [[ "$output" == *"gh auth refresh -h github.com -s user:email"* ]]
  [[ "$output" == *"rien n'est lié"* ]]
  [ ! -e "$HOMEDIR/.lcars/publish/fleet__demo.json" ]
}

@test "une identité nommée (--publish-*) est notée comme telle dans la liaison" {
  _forge_cli_stub 0
  run "$SUT" publish link fleet/demo --forge gh --as widget --publish-name Z --publish-email z@example.com
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .identity_source)" = "named" ]
  # l'adresse seule nommée, le nom venu du compte : c'est l'adresse qui fait l'identité
  rm "$HOMEDIR/.lcars/publish/fleet__demo.json"
  run "$SUT" publish link fleet/demo --forge gh --as widget --publish-email z@example.com
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .publish_name)" = "Ti nicO" ]
  [ "$(binding | jq -r .identity_source)" = "named" ]
}

# Relecture hostile, 2026-10-05 : le réglage du compte a pu changer depuis le lien (l'adresse rendue
# publique) ; --remplacer refait la liaison, et ce qui n'est pas nommé suit le réglage d'aujourd'hui.
@test "--remplacer sans identité nommée relit le COMPTE, son réglage d'aujourd'hui" {
  _forge_cli_stub 0
  run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .publish_email)" = "649210+lordzurp@users.noreply.github.com" ]
  # sans --remplacer, l'identité figée se garde : la réécriture en dépend
  STUB_ADDR=lordzurp@example.com STUB_SOURCE=github:primary-public \
    run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .publish_email)" = "649210+lordzurp@users.noreply.github.com" ]
  STUB_ADDR=lordzurp@example.com STUB_SOURCE=github:primary-public \
    run "$SUT" publish link fleet/demo --forge gh --as widget --remplacer
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .publish_email)" = lordzurp@example.com ]
  [ "$(binding | jq -r .identity_source)" = "github:primary-public" ]
}

@test "le CLI n'est pas authentifié, ou pas installé : refus qui dit le geste, rien n'est lié" {
  _forge_cli_stub 0
  STUB_AUTH=1 run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -ne 0 ]
  [[ "$output" == *"gh auth login"* ]]
  STUB_AUTH=4 run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -ne 0 ]
  [[ "$output" == *"pas installé"* ]]
  [ ! -e "$HOMEDIR/.lcars/publish/fleet__demo.json" ]
}

@test "le CLI ne dit pas qui est connecté : refus, jamais une identité devinée" {
  _forge_cli_stub 0
  STUB_WHOAMI=fail run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -ne 0 ]
  [[ "$output" == *"ne dit pas quel compte"* ]]
  [ ! -e "$HOMEDIR/.lcars/publish/fleet__demo.json" ]
}

@test "une identité FIGÉE se garde au re-lien ; en changer demande --remplacer" {
  _forge_cli_stub 0
  printf '{"host":"github","dest_host":"github.com","dest_repo":"zurp/widget","base":"main","publish_name":"Lord Zurp","publish_email":"lord@example.org"}' \
    > "$HOMEDIR/.lcars/publish/fleet__demo.json"
  run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .publish_email)" = lord@example.org ]
  [ "$(binding | jq -r .base)" = trunk ]   # relue sur la destination

  run "$SUT" publish link fleet/demo --forge gh --as widget --publish-email autre@example.org
  [ "$status" -ne 0 ]
  [[ "$output" == *"--remplacer"* ]]
  [ "$(binding | jq -r .publish_email)" = lord@example.org ]

  run "$SUT" publish link fleet/demo --forge gh --as widget --publish-email autre@example.org --remplacer
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .publish_email)" = autre@example.org ]
}

@test "une liaison SANS identité (liée avant) la reçoit, celle du compte, sans --remplacer" {
  _forge_cli_stub 0
  printf '{"host":"github","dest_host":"github.com","dest_repo":"zurp/widget","base":"main"}' \
    > "$HOMEDIR/.lcars/publish/fleet__demo.json"
  run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .publish_email)" = "649210+lordzurp@users.noreply.github.com" ]
}

# Relecture hostile, 2026-10-04 : le nom entre dans les SHA publies autant que l'adresse.
@test "changer le NOM seul d'une identité figée demande aussi --remplacer" {
  _forge_cli_stub 0
  printf '{"host":"github","dest_host":"github.com","dest_repo":"zurp/widget","base":"main","publish_name":"Lord Zurp","publish_email":"lord@example.org"}' \
    > "$HOMEDIR/.lcars/publish/fleet__demo.json"
  run "$SUT" publish link fleet/demo --forge gh --as widget --publish-name "J. Zurp"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--remplacer"* ]]
  [ "$(binding | jq -r .publish_name)" = "Lord Zurp" ]
  # l'adresse seule, la meme : le nom fige est garde, pas remplace par celui du compte
  run "$SUT" publish link fleet/demo --forge gh --as widget --publish-email lord@example.org
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .publish_name)" = "Lord Zurp" ]
}

# Relecture hostile, 2026-10-04 : une liaison posee par un agent (`forge_link`) fige `main` ; reprise
# telle quelle sur un amont en `trunk`, la publication aurait cree une branche `main` dans le depot public.
@test "la base d'une liaison précédente ABSENTE de la destination cède à la branche par défaut, et c'est dit" {
  _forge_cli_stub 0
  printf '{"host":"github","dest_host":"github.com","dest_repo":"zurp/widget","base":"main"}' \
    > "$HOMEDIR/.lcars/publish/fleet__demo.json"
  STUB_LSREMOTE=history STUB_BRANCHES=trunk run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .base)" = trunk ]
  [[ "$output" == *"base main -> trunk (main n'existe pas sur github.com/zurp/widget)"* ]]
}

@test "la destination illisible (rc 128) : la base gardée ne se juge pas — refus, jamais un changement muet" {
  _forge_cli_stub 0
  printf '{"host":"github","dest_host":"github.com","dest_repo":"zurp/widget","base":"dev"}' \
    > "$HOMEDIR/.lcars/publish/fleet__demo.json"
  STUB_LSREMOTE=broken run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -ne 0 ]
  [[ "$output" == *"illisible (git ls-remote rc 128)"* ]]
  [ "$(binding | jq -r .base)" = dev ]
}

@test "un dépôt VIDE (aucune branche par défaut, aucune ref) garde la base d'avant" {
  _forge_cli_stub 0
  printf '{"host":"github","dest_host":"github.com","dest_repo":"zurp/widget","base":"dev"}' \
    > "$HOMEDIR/.lcars/publish/fleet__demo.json"
  STUB_DEFAULT='' run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .base)" = dev ]
}

@test "--base n'est qu'un nom de branche : un joker ou une forme invalide est refusé" {
  _forge_cli_stub 0
  for b in 'r*' 'a..b' 'x[1]'; do
    run "$SUT" publish link fleet/demo --forge gh --as widget --base "$b"
    [ "$status" -ne 0 ] || { echo "admise a tort : $b"; return 1; }
    [[ "$output" == *"n'est pas un nom de branche"* ]]
  done
}

@test "--signe sans identité nommée : refus (la clé ne porte pas l'adresse noreply), rien n'est lié" {
  _forge_cli_stub 0
  run "$SUT" publish link fleet/demo --forge gh --as widget --signe
  [ "$status" -ne 0 ]
  [[ "$output" == *"ne porte pas l'adresse noreply"*"--publish-email"* ]]
  [ ! -e "$HOMEDIR/.lcars/publish/fleet__demo.json" ]
}

# Seconde relecture hostile : le garde jugeait la PROVENANCE de l'identite, pas l'adresse.
@test "publication signée : l'adresse noreply est refusée d'où qu'elle vienne — gardée, ou nom seul nommé" {
  _forge_cli_stub 0
  printf '{"host":"github","dest_host":"github.com","dest_repo":"zurp/widget","base":"main","publish_name":"Ti nicO","publish_email":"649210+lordzurp@users.noreply.github.com"}' \
    > "$HOMEDIR/.lcars/publish/fleet__demo.json"
  run "$SUT" publish link fleet/demo --forge gh --as widget --signe
  [ "$status" -ne 0 ]
  [[ "$output" == *"ne porte pas l'adresse noreply"* ]]
  rm -f "$HOMEDIR/.lcars/publish/fleet__demo.json"
  run "$SUT" publish link fleet/demo --forge gh --as widget --signe --publish-name "Lord Zurp"
  [ "$status" -ne 0 ]
  [[ "$output" == *"ne porte pas l'adresse noreply"* ]]
}

@test "une base CHOISIE se garde au re-lien tant qu'elle existe sur la destination" {
  _forge_cli_stub 0
  printf '{"host":"github","dest_host":"github.com","dest_repo":"zurp/widget","base":"dev","publish_name":"L","publish_email":"l@example.org"}' \
    > "$HOMEDIR/.lcars/publish/fleet__demo.json"
  STUB_LSREMOTE=history STUB_BRANCHES="trunk dev" run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .base)" = dev ]
  [[ "$output" != *"base dev ->"* ]]
}

@test "relier AILLEURS retire le dernier résultat de publication — il parlait de l'ancienne destination" {
  _forge_cli_stub 0
  printf '{"host":"github","dest_host":"github.com","dest_repo":"zurp/widget","base":"main","publish_name":"L","publish_email":"l@example.org"}' \
    > "$HOMEDIR/.lcars/publish/fleet__demo.json"
  mkdir -p "$HOMEDIR/.lcars/publish/.last"
  printf '{"outcome":"done"}' > "$HOMEDIR/.lcars/publish/.last/fleet__demo.json"
  run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -e "$HOMEDIR/.lcars/publish/.last/fleet__demo.json" ]   # meme destination : garde
  run "$SUT" publish link fleet/demo --forge gh --as autre --remplacer
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$HOMEDIR/.lcars/publish/.last/fleet__demo.json" ]
}

@test "un amont sur un port non standard se résout dans le pool avec son port" {
  printf '{"host":"gitlab","dest_host":"git.example.org:8443","owner":"grp"}' > "$HOMEDIR/.lcars/forges/gl.json"
  _forge_cli_stub 0
  _declare_upstream "https://git.example.org:8443/grp/proj"
  run "$SUT" publish link fleet/demo
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .dest_host)" = "git.example.org:8443" ]
  # (l'adresse noreply, construite par `forge-cli.sh whoami`, ne porte pas le port : forge-cli.bats)
}

@test "un port invalide dans l'amont : refus lisible, pas une traceback" {
  _forge_cli_stub 0
  _declare_upstream "https://github.com:99999/zurp/t"
  run "$SUT" publish link fleet/demo
  [ "$status" -ne 0 ]
  [[ "$output" == *"ni liaison ni amont déclaré"* ]]
  [[ "$output" != *"Traceback"* ]]
}

@test "un projet qui n'est pas sur cette machine ne se lie pas — rien n'est créé" {
  _forge_cli_stub 1
  run "$SUT" publish link fleet/tyop --forge gh --as widget --creer
  [ "$status" -ne 0 ]
  [[ "$output" == *"pas de face code sur cette machine"* ]]
  refute grep -q "^repo-create" "$FCLOG"
}

@test "GitLab : l'adresse noreply est celle que GitLab rattache au compte (<id>-<login>), sur l'hôte de la forge" {
  printf '{"host":"gitlab","dest_host":"gitlab.com","owner":"grp/sous"}' > "$HOMEDIR/.lcars/forges/gl.json"
  cat > "$BIN/forge-cli.sh" <<EOF
#!/usr/bin/env bash
case "\$1" in
  auth-ok|repo-exists) exit 0 ;;
  default-branch) echo main ;;
  whoami) printf 'zurp\t42\t\t42-zurp@users.noreply.gitlab.com\tgitlab:noreply\n' ;;
esac
EOF
  chmod +x "$BIN/forge-cli.sh"
  run "$SUT" publish link fleet/demo --forge gl --as widget
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .publish_email)" = "42-zurp@users.noreply.gitlab.com" ]
  [ "$(binding | jq -r .publish_name)" = zurp ]
  [ "$(binding | jq -r .dest_repo)" = grp/sous/widget ]
}

@test "publish unlink retire aussi le dernier résultat — il serait lu comme celui de la liaison suivante" {
  printf '{"host":"github","dest_host":"github.com","dest_repo":"zurp/widget","base":"main"}' \
    > "$HOMEDIR/.lcars/publish/fleet__demo.json"
  mkdir -p "$HOMEDIR/.lcars/publish/.last"
  printf '{"outcome":"failed"}' > "$HOMEDIR/.lcars/publish/.last/fleet__demo.json"
  run "$SUT" publish unlink fleet/demo
  [ "$status" -eq 0 ]
  [ ! -e "$HOMEDIR/.lcars/publish/.last/fleet__demo.json" ]
}

# ─── l'amont du projet ─────────────────────────────────────────────────────────────────────────

_declare_upstream() { # <url>
  mkdir -p "$LCARS_CODE_ROOT/demo"
  printf '{"pipeline_default":"x","upstream":"%s"}' "$1" > "$LCARS_CODE_ROOT/demo/.lcars.json"
}

@test "sans --forge : la destination est l'AMONT du projet, résolu dans le pool" {
  _forge_cli_stub 0
  _declare_upstream "https://github.com/Zurp/Telescope.git"
  run "$SUT" publish link fleet/demo
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .dest_repo)" = Zurp/Telescope ]
  [ "$(binding | jq -r .dest_host)" = github.com ]
  [[ "$output" == *"l'amont du projet"*"déclaré dans $LCARS_CODE_ROOT/demo/.lcars.json"* ]]
  nothing_pushed
}

@test "un amont GitLab à sous-groupes : le propriétaire est tout ce qui précède le nom" {
  printf '{"host":"gitlab","dest_host":"gitlab.com","owner":"Grp/Sous"}' > "$HOMEDIR/.lcars/forges/gl.json"
  _forge_cli_stub 0
  _declare_upstream "https://gitlab.com/grp/sous/proj"
  run "$SUT" publish link fleet/demo
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .host)" = gitlab ]
  [ "$(binding | jq -r .dest_repo)" = grp/sous/proj ]
}

@test "sans --forge et sans amont, ou un amont qu'aucune forge du pool ne porte : dit, jamais choisi" {
  _forge_cli_stub 0
  run "$SUT" publish link fleet/demo
  [ "$status" -ne 0 ]
  [[ "$output" == *"ni liaison ni amont déclaré"* ]]

  _declare_upstream "https://github.com/autre/Telescope"
  run "$SUT" publish link fleet/demo
  [ "$status" -ne 0 ]
  [[ "$output" == *"aucune forge du pool pour github.com/autre"* ]]

  _declare_upstream "https://github.com/zurp/Telescope"
  printf '{"host":"github","dest_host":"github.com","owner":"Zurp"}' > "$HOMEDIR/.lcars/forges/gh2.json"
  run "$SUT" publish link fleet/demo
  [ "$status" -ne 0 ]
  [[ "$output" == *"plusieurs forges du pool"* ]]
  [ ! -e "$HOMEDIR/.lcars/publish/fleet__demo.json" ]
}

# beta, 2026-10-06 : maelstrom, créé dans la fleet (aucun amont), lié par --forge/--as ; relancer
# `publish link fleet/maelstrom` sans rien nommer redemandait une destination qu'il connaissait.
@test "sans amont, une liaison déjà écrite : la relier sans rien nommer garde SA destination, et le dit" {
  _forge_cli_stub 0
  run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }

  run "$SUT" publish link fleet/demo
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"destination = celle de la liaison, github.com/zurp/widget"* ]]
  [ "$(binding | jq -r .dest_repo)" = "zurp/widget" ]
}

@test "une liaison ailleurs que l'amont déclaré : la relier sans rien nommer ne la ramène pas à l'amont" {
  _forge_cli_stub 0
  _declare_upstream "https://github.com/zurp/Telescope"
  run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }

  run "$SUT" publish link fleet/demo
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .dest_repo)" = "zurp/widget" ]
  [[ "$output" != *"l'amont du projet"* ]]
}

# ─── les gardes d'avant, portées par publish link ──────────────────────────────────────────────

@test "destination absente sans --creer, refus qui la montre, RIEN créé ni lié" {
  _forge_cli_stub 1
  run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -ne 0 ]
  [[ "$output" == *"github.com/zurp/widget n'existe pas"*"--creer"* ]]
  refute grep -q "^repo-create" "$FCLOG"
  [ ! -e "$HOMEDIR/.lcars/publish/fleet__demo.json" ]
}

@test "destination absente CRÉÉE (--creer), liaison signée, RIEN poussé" {
  _forge_cli_stub 1
  run "$SUT" publish link fleet/demo --forge gh --as widget --creer \
      --publish-name "Lord Zurp" --publish-email lord@example.org --signe
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q "^repo-create" "$FCLOG"
  nothing_pushed
  [ "$(binding | jq -r .base)" = trunk ]
  [ "$(binding | jq -r .publish_email)" = lord@example.org ]
  [ "$(binding | jq -r .signe)" = true ]
  [[ "$output" == *"publish run fleet/demo"* ]]
}

@test "existence INDÉCIDABLE (2) : refus nommé, rien n'est créé" {
  _forge_cli_stub 2
  run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -ne 0 ]
  [[ "$output" == *"INDECIDABLE"* ]]
  refute grep -q "^repo-create" "$FCLOG"
}

@test "identité nommée INTERNE, ou nom d'un compte de la fleet, ou caractères de contrôle — refus, rien n'est lié" {
  _forge_cli_stub 1
  run "$SUT" publish link fleet/demo --forge gh --as widget \
      --publish-name "Lord Zurp" --publish-email lord@lcars.local
  [ "$status" -ne 0 ]
  [[ "$output" == *"INTERNE"* ]]

  run "$SUT" publish link fleet/demo --forge gh --as widget \
      --publish-name fleet_engineer --publish-email lord@example.org
  [ "$status" -ne 0 ]
  [[ "$output" == *"login d'un compte de la fleet"* ]]

  run "$SUT" publish link fleet/demo --forge gh --as widget \
      --publish-name "Lord Zurp" --publish-email $'a@b.c>\ncommitter evil <e@x'
  [ "$status" -ne 0 ]
  [[ "$output" == *"caractere de controle"* ]]

  run "$SUT" publish link fleet/demo --forge gh --as widget \
      --publish-name "Lord Zurp" --publish-email 'a@b.c>committer'
  [ "$status" -ne 0 ]
  [[ "$output" == *"n'est pas une adresse"* ]]

  [ ! -e "$HOMEDIR/.lcars/publish/fleet__demo.json" ]
  refute grep -q "^repo-create" "$FCLOG"
}

@test "la règle des adresses internes ILLISIBLE : refus, jamais une adresse admise par défaut" {
  _forge_cli_stub 0
  printf '#!/usr/bin/env bash\n# pas la regle\n' > "$BIN/publish-rules.sh"
  run "$SUT" publish link fleet/demo --forge gh --as widget --publish-name "Lord Zurp" --publish-email lord@lcars.local
  [ "$status" -ne 0 ]
  [[ "$output" == *"illisible"* ]]
  [ ! -e "$HOMEDIR/.lcars/publish/fleet__demo.json" ]
}

@test "un nom que git NORMALISE en login de la fleet : refus" {
  _forge_cli_stub 0
  for nom in "fleet_engineer " '"fleet_engineer"' "fleet_engineer," $'fleet_engineer\r' $'Lord\e[2K'; do
    run "$SUT" publish link fleet/demo --forge gh --as widget --publish-name "$nom" --publish-email lord@example.org
    [ "$status" -ne 0 ] || { echo "admis a tort : $(printf '%q' "$nom")"; return 1; }
  done
}

@test "destination EXISTANTE dont la base ne se lit pas : refus, jamais « main » deviné" {
  cat > "$BIN/forge-cli.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$FCLOG"
case "\$1" in auth-ok|repo-exists) exit 0 ;; default-branch) exit 1 ;; whoami) printf 'z\t1\tZ\tz@example.com\tgithub:primary-public\n' ;; *) exit 0 ;; esac
EOF
  chmod +x "$BIN/forge-cli.sh"
  STUB_LSREMOTE=history run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -ne 0 ]
  [[ "$output" == *"refuse de deviner"* ]]
  [ ! -e "$HOMEDIR/.lcars/publish/fleet__demo.json" ]
}

@test "re-lier AILLEURS se dit : sans --remplacer, refus ; avec, la liaison change" {
  _forge_cli_stub 1
  printf '{"host":"github","dest_host":"github.com","dest_repo":"zurp/widget","base":"main","mode":"jalon"}' \
    > "$HOMEDIR/.lcars/publish/fleet__demo.json"
  run "$SUT" publish link fleet/demo --forge gh --as widgte
  [ "$status" -ne 0 ]
  [[ "$output" == *"deja lie a github.com/zurp/widget"*"--remplacer"* ]]
  refute grep -q "^repo-create" "$FCLOG"

  run "$SUT" publish link fleet/demo --forge gh --as widgte --remplacer --creer
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .dest_repo)" = zurp/widgte ]
}

# ⚖ capitaine, 2026-10-22 : un seul geste de publication, la liaison n'a plus de mode. Celle d'avant
# le perd au re-lien ; l'exigence de signature, elle, se garde.
@test "re-lier une liaison d'avant : son mode tombe, sa signature exigée se GARDE" {
  _forge_cli_stub 0
  printf '{"host":"github","dest_host":"github.com","dest_repo":"zurp/widget","base":"main","mode":"jalon","signe":true,"publish_name":"Lord Zurp","publish_email":"lord@example.org"}' \
    > "$HOMEDIR/.lcars/publish/fleet__demo.json"
  run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r 'has("mode")')" = false ]
  [ "$(binding | jq -r .signe)" = true ]
  nothing_pushed
}

@test "une destination reçoit d'UN SEUL projet — casse ignorée, liaison illisible comprise" {
  _forge_cli_stub 0
  printf '{"host":"github","dest_host":"github.com","dest_repo":"zurp/widget","base":"main","mode":"jalon"}' \
    > "$HOMEDIR/.lcars/publish/fleet__autre.json"
  run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -ne 0 ]
  [[ "$output" == *"destination d'une autre liaison"* ]]
  run "$SUT" publish link fleet/demo --forge gh --as WIDGET
  [ "$status" -ne 0 ]
  [[ "$output" == *"destination d'une autre liaison"* ]]
  printf '{ tronque' > "$HOMEDIR/.lcars/publish/fleet__autre.json"
  run "$SUT" publish link fleet/demo --forge gh --as ailleurs
  [ "$status" -ne 0 ]
  [[ "$output" == *"fleet__autre"*"illisible"* ]]
}

@test "--mode (il n'y a plus de mode), --as sans --forge : refus nommé" {
  run "$SUT" publish link fleet/demo --forge gh --as widget --mode jalon
  [ "$status" -ne 0 ]
  [[ "$output" == *"option inconnue --mode"* ]]
  run "$SUT" publish link fleet/demo --as widget
  [ "$status" -ne 0 ]
  [[ "$output" == *"--as sans --forge"* ]]
}

# ─── un seul geste de publication ──────────────────────────────────────────────────────────────

@test "publish status : la destination, la signature, l'identité — pas de mode" {
  printf '{"host":"github","dest_host":"github.com","dest_repo":"zurp/widget","base":"main","mode":"jalon","publish_name":"Lord Zurp","publish_email":"lord@example.org","signe":true}' \
    > "$HOMEDIR/.lcars/publish/fleet__demo.json"
  _forge_cli_stub 0
  run "$SUT" publish status fleet/demo
  [ "$status" -eq 0 ]
  [[ "$output" == *"lie a github.com/zurp/widget (base main), signature EXIGEE"*"publie sous Lord Zurp <lord@example.org>"* ]]
  [[ "$output" != *"JALONS"* ]]
}

@test "les gestes des deux rails d'avant n'existent plus : « publish jalon » et « approve » sont refusés" {
  run "$SUT" publish jalon fleet/demo --tag v1.0.0
  [ "$status" -ne 0 ]
  [[ "$output" == *"sous-commande inconnue « jalon »"* ]]
  run "$SUT" approve fleet/demo
  [ "$status" -ne 0 ]
  [[ "$output" == *"commande inconnue 'approve'"* ]]
  nothing_pushed
}

# ─── l'amont : un projet lié apprend d'où il vient ─────────────────────────────────────────────
# ⚖ capitaine, 2026-10-08 : « pas faire comme l'import de projet depuis github qui devient
# amnésique ». Trois projets de beta, importés avant que l'import n'écrive leur amont, ne savaient
# plus d'où ils venaient ; leur liaison, elle, le savait.

# The release records its evals (the runtime's gesture is witnessed in ExUnit, card_revision_test).
_release_recording() { # [exit code of the eval]
  EVALS="$BATS_TEST_TMPDIR/evals"; : > "$EVALS"
  cat > "$RELEASE" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == eval && "\$2" == *eval_record_upstream* ]]; then
  printf '%s|%s|%s|%s\n' "\$2" "\${LCARS_TOOL_ARG:-}" "\${LCARS_TOOL_ARG2:-}" "\${LCARS_TOOL_ARG3:-}" >> "$EVALS"
  exit ${1:-0}
fi
printf "%s\n" system_architect fleet_engineer
STUB
  chmod +x "$RELEASE"
}

@test "un projet SANS amont, lié à la main : son amont est écrit dans sa déclaration, celui de la liaison" {
  _forge_cli_stub 0
  _release_recording
  run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q "eval_record_upstream" "$EVALS"
  [[ "$(cat "$EVALS")" == *"|fleet/demo|https://github.com/zurp/widget|0" ]]
  [[ "$output" == *"Rien n'a été poussé vers la destination"* ]]
  [[ "$output" == *"L'amont de « fleet/demo » manque"* ]]
  nothing_pushed
}

# Revue 2026-10-08 : une liaison reprise telle quelle a pu être écrite par un outil d'agent
# (forge_link) ; l'amont décide aussi de l'org — seule une destination que l'humain NOMME l'écrit.
@test "re-lier sans rien nommer : la liaison est gardée, l'amont n'est PAS écrit depuis elle" {
  _forge_cli_stub 0
  _release_recording
  printf '{"host":"github","dest_host":"github.com","dest_repo":"zurp/widget","base":"trunk"}' \
    > "$HOMEDIR/.lcars/publish/fleet__demo.json"
  run "$SUT" publish link fleet/demo
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -s "$EVALS" ]
}

@test "un projet qui SAIT son amont : rien n'est réécrit dans sa déclaration" {
  _forge_cli_stub 0
  _release_recording
  _declare_upstream "https://github.com/Zurp/Telescope.git"
  run "$SUT" publish link fleet/demo
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -s "$EVALS" ]
}

@test "l'amont ne s'écrit pas : la liaison est faite quand même, et le geste qui le rattrape est dit" {
  _forge_cli_stub 0
  _release_recording 2
  run "$SUT" publish link fleet/demo --forge gh --as widget
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(binding | jq -r .dest_repo)" = zurp/widget ]
  [[ "$output" == *"l'amont n'a pas été écrit"*"project upstream fleet/demo"* ]]
}

@test "project upstream : sans URL, la destination de la liaison ; une URL nommée prime" {
  _release_recording
  printf '{"host":"github","dest_host":"github.com","dest_repo":"zUrp-Astronomics/basilisk"}' \
    > "$HOMEDIR/.lcars/publish/fleet__demo.json"
  run "$SUT" project upstream fleet/demo
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$(tail -1 "$EVALS")" == *"|fleet/demo|https://github.com/zUrp-Astronomics/basilisk|0" ]]

  run "$SUT" project upstream fleet/demo https://gitlab.com/a/b
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$(tail -1 "$EVALS")" == *"|fleet/demo|https://gitlab.com/a/b|0" ]]

  # remplacer un amont écrit est le geste de l'humain, dit
  run "$SUT" project upstream fleet/demo https://gitlab.com/a/c --remplacer
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$(tail -1 "$EVALS")" == *"|fleet/demo|https://gitlab.com/a/c|1" ]]
}

@test "project upstream : ni liaison ni URL, refus qui dit le geste ; un nom sans owner, refusé" {
  _release_recording
  run "$SUT" project upstream fleet/demo
  [ "$status" -ne 0 ]
  [[ "$output" == *"pas de liaison de publication"*"project upstream fleet/demo https://"* ]]
  run "$SUT" project upstream demo
  [ "$status" -ne 0 ]
  [ ! -s "$EVALS" ]
}

# ─── l'org : le site d'une org GitHub la mène, par le geste de l'humain ────────────────────────

# The release records the org evals, one line each, the paths joined by ';'.
_release_recording_org() { # [exit code of the eval]
  EVALS="$BATS_TEST_TMPDIR/evals"; : > "$EVALS"
  cat > "$RELEASE" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == eval && "$2" == *eval_record_org* ]]; then
  printf '%s|%s|%s\n' "${LCARS_TOOL_ARG:-}" "$(printf '%s' "${LCARS_TOOL_ARG2:-}" | tr '\n' ';')" "${LCARS_TOOL_ARG3:-}" >> "@EVALS@"
  exit @CODE@
fi
printf "%s\n" system_architect fleet_engineer
STUB
  sed -i "s|@EVALS@|$EVALS|; s|@CODE@|${1:-0}|" "$RELEASE"
  chmod +x "$RELEASE"
}

@test "project org : le bloc, ses chemins un par ligne, remplacer et retirer sont dits au runtime" {
  _release_recording_org
  run "$SUT" project org fleet/site
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(tail -1 "$EVALS")" = "fleet/site||record" ]

  run "$SUT" project org fleet/site --owns LICENSE --owns "9_Assets/zurp yml" --remplacer
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(tail -1 "$EVALS")" = "fleet/site|LICENSE;9_Assets/zurp yml;|replace" ]

  run "$SUT" project org fleet/site --retirer
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(tail -1 "$EVALS")" = "fleet/site||retire" ]
}

@test "project org : le refus du runtime rend son code" {
  _release_recording_org 1
  run "$SUT" project org fleet/site
  [ "$status" -eq 1 ]
}

@test "project org : ce qui ne se dit pas est refusé avant le runtime" {
  _release_recording_org
  run "$SUT" project org
  [ "$status" -ne 0 ]
  run "$SUT" project org site
  [ "$status" -ne 0 ]
  run "$SUT" project org fleet/site --owns
  [ "$status" -ne 0 ]
  run "$SUT" project org fleet/site --owns ""
  [ "$status" -ne 0 ]
  run "$SUT" project org fleet/site --owns $'a\nb'
  [ "$status" -ne 0 ]
  run "$SUT" project org fleet/site --retirer --owns LICENSE
  [ "$status" -ne 0 ]
  run "$SUT" project org fleet/site --retirer --remplacer
  [ "$status" -ne 0 ]
  run "$SUT" project org fleet/site fleet/autre
  [ "$status" -ne 0 ]
  run "$SUT" project org fleet/site --tout
  [ "$status" -ne 0 ]
  [ ! -s "$EVALS" ]
}
