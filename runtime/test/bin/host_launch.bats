#!/usr/bin/env bats
# témoins de bin/host_launch.sh — la racine des sockets tmux vient du spawner, jamais d'un défaut du lanceur
#
# Le lancement réel (tmux, holder, teardown) est prouvé par test/integration/host_launch_test.sh, une
# sonde manuelle. Ce fichier tient ce qui se joue sans tmux : le refus d'une racine absente (RT-C-15).
# Le lanceur portait `/run/lcars/tmux-sock` pour défaut, alors que PodTmux, `fleet`, `lcars` et les
# consoles cherchent les sockets sous `~/.lcars/run/tmux-sock` : un pod lancé sans la variable
# naissait là où rien ne le voit.

load ../support/refute

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../../bin/host_launch.sh"
  POD_DIR="$BATS_TEST_TMPDIR/pod"; mkdir -p "$POD_DIR"
  export LCARS_POD_SESSION_ID="test-session-uuid"
  export LCARS_POD_SESSION_NAME_PREFIX="lordzurp_admiral"
  # un tmux qui note son appel : aucun témoin ci-dessous ne doit l'atteindre
  export CALLS="$BATS_TEST_TMPDIR/tmux.calls"
  export LCARS_TMUX_BIN="$BATS_TEST_TMPDIR/tmux"
  printf '#!/usr/bin/env bash\necho "TMUX $*" >> "$CALLS"\n' > "$LCARS_TMUX_BIN"; chmod +x "$LCARS_TMUX_BIN"
}

@test "sans LCARS_TMUX_SOCK_BASE : refus qui nomme la variable et sa source, aucun défaut recopié, tmux jamais appelé" {
  unset LCARS_TMUX_SOCK_BASE
  run "$SCRIPT" admiral pod-1 "$POD_DIR" /bin/true
  [ "$status" -eq 1 ]
  [[ "$output" == *"LCARS_TMUX_SOCK_BASE: non posé"*"Fleet.Spawner.PodTmux"* ]]
  [[ "$output" != *"/run/lcars/tmux-sock"* ]]
  refute test -s "$CALLS"
}

@test "racine posée mais absente du disque : refus qui la nomme, tmux jamais appelé" {
  export LCARS_TMUX_SOCK_BASE="$BATS_TEST_TMPDIR/jamais-cree"
  run "$SCRIPT" admiral pod-1 "$POD_DIR" /bin/true
  [ "$status" -eq 1 ]
  [[ "$output" == *"sock parent $LCARS_TMUX_SOCK_BASE missing"* ]]
  refute test -s "$CALLS"
}

# Le siege de la fleet (l'arch LCARS) : hors sandbox, avec un home a lui, son pod_dir. Ce que bwrap
# monterait dans le `.claude` du pod y est LIE — et rien d'autre. Un tmux qui refuse la session arrete
# le lanceur juste apres : on mesure ce qui est pose avant.
own_home() {
  export LCARS_TMUX_SOCK_BASE="$BATS_TEST_TMPDIR/socks"; mkdir -p "$LCARS_TMUX_SOCK_BASE"
  printf '#!/usr/bin/env bash\necho "TMUX $*" >> "$CALLS"; exit 1\n' > "$LCARS_TMUX_BIN"
  export CLAUDE_DIR="$BATS_TEST_TMPDIR/human/.claude"
  mkdir -p "$CLAUDE_DIR/plugins/fleet-tools" "$BATS_TEST_TMPDIR/skills/brief-write"
  echo '{}' > "$CLAUDE_DIR/.credentials.json"
  export LCARS_POD_OWN_HOME=1 LCARS_SKILLS_PLUGINS="fleet-tools"
  export LCARS_SKILLS_PATHS="brief-write:$BATS_TEST_TMPDIR/skills/brief-write"
}

@test "home a lui : les identifiants et les plugins de l'humain sont LIES dans le .claude du pod" {
  own_home
  HOME="$POD_DIR" run "$SCRIPT" architect architect-lcars-fleet "$POD_DIR" /bin/true
  [ "$(readlink "$POD_DIR/.claude/.credentials.json")" = "$CLAUDE_DIR/.credentials.json" ]
  [ "$(readlink "$POD_DIR/.claude/plugins/fleet-tools")" = "$CLAUDE_DIR/plugins/fleet-tools" ]
}

# Les skills du catalogue passent par `--plugin-dir` (claude_launch.sh) : `.claude/skills` est le
# niveau `user`, que le pod ne charge pas. Le lanceur compose le plugin sous le pod dir et le nomme
# a la commande par LCARS_SKILLS_PLUGIN_DIR — le tmux ci-dessous note ce qu'il recoit.
PLUGIN_REL=".lcars/plugins/lcars-catalogue"

env_tmux() {
  printf '#!/usr/bin/env bash
echo "TMUX $* PLUGIN=${LCARS_SKILLS_PLUGIN_DIR:-unset}" >> "$CALLS"; exit 1
' > "$LCARS_TMUX_BIN"
}

@test "skills : composees en plugin sous le pod dir, nommees a la commande, jamais liees dans .claude/skills" {
  own_home; env_tmux
  HOME="$POD_DIR" run "$SCRIPT" architect architect-lcars-fleet "$POD_DIR" /bin/true
  [ "$(readlink "$POD_DIR/$PLUGIN_REL/skills/brief-write")" = "$BATS_TEST_TMPDIR/skills/brief-write" ]
  [ ! -e "$POD_DIR/.claude/skills/brief-write" ]
  grep -qF "PLUGIN=$POD_DIR/$PLUGIN_REL" "$CALLS"
}

@test "skills : un pod hote SANS home a lui recoit aussi son plugin" {
  export LCARS_TMUX_SOCK_BASE="$BATS_TEST_TMPDIR/socks"; mkdir -p "$LCARS_TMUX_SOCK_BASE"
  mkdir -p "$BATS_TEST_TMPDIR/skills/card-revision"
  export LCARS_SKILLS_PATHS="card-revision:$BATS_TEST_TMPDIR/skills/card-revision"
  env_tmux
  run "$SCRIPT" admiral pod-1 "$POD_DIR" /bin/true
  [ "$(readlink "$POD_DIR/$PLUGIN_REL/skills/card-revision")" = "$BATS_TEST_TMPDIR/skills/card-revision" ]
  grep -qF "PLUGIN=$POD_DIR/$PLUGIN_REL" "$CALLS"
}

@test "skills : aucune skill, aucun plugin nomme" {
  own_home; env_tmux
  unset LCARS_SKILLS_PATHS
  export LCARS_SKILLS_PLUGIN_DIR="/herite/de/l/appelant"
  HOME="$POD_DIR" run "$SCRIPT" architect architect-lcars-fleet "$POD_DIR" /bin/true
  [ ! -e "$POD_DIR/$PLUGIN_REL" ]
  grep -qF "PLUGIN=unset" "$CALLS"
}

@test "skills : un skill retire au profil ne reste pas d'une vie a l'autre, ni un lien laisse dans .claude/skills" {
  own_home
  mkdir -p "$POD_DIR/$PLUGIN_REL/skills" "$POD_DIR/.claude/skills"
  ln -s "$BATS_TEST_TMPDIR" "$POD_DIR/$PLUGIN_REL/skills/ancien"
  ln -s "$BATS_TEST_TMPDIR" "$POD_DIR/.claude/skills/ancien"
  HOME="$POD_DIR" run "$SCRIPT" architect architect-lcars-fleet "$POD_DIR" /bin/true
  [ ! -e "$POD_DIR/$PLUGIN_REL/skills/ancien" ]
  [ ! -e "$POD_DIR/.claude/skills/ancien" ]
  [ -L "$POD_DIR/$PLUGIN_REL/skills/brief-write" ]
}

@test "home a lui demande, mais HOME n'est pas le pod : refus, rien n'est lie, tmux jamais appele" {
  own_home
  HOME="$BATS_TEST_TMPDIR/human" run "$SCRIPT" architect architect-lcars-fleet "$POD_DIR" /bin/true
  [ "$status" -eq 1 ]
  [[ "$output" == *"is not the pod dir"* ]]
  [ ! -e "$POD_DIR/.claude/.credentials.json" ]
  refute test -s "$CALLS"
}

@test "un nom de skill qui sort du dossier est refuse, comme sous bwrap" {
  own_home
  export LCARS_SKILLS_PATHS="../evasion:$BATS_TEST_TMPDIR/skills/brief-write"
  HOME="$POD_DIR" run "$SCRIPT" architect architect-lcars-fleet "$POD_DIR" /bin/true
  [ "$status" -eq 1 ]
  [[ "$output" == *"path-traversal"* ]]
}

# Le login du siege : le plus recent des deux fichiers, compare par date de modification. Un lien
# n'est pas un bind : le vendor ecrit son rafraichissement par renommage, le lien devient le fichier
# ordinaire du siege — son login vivant —, et `~/.claude` garde les jetons que ce rafraichissement a
# retires. Mesure du 2026-11-12 : un `ln -sfn` a chaque lancement supprimait ce fichier vivant et
# repointait le siege sur le login mort de l'humain. Les dates sont posees, pas attendues.
SECRET="MARQUEUR-SECRET-NE-DOIT-JAMAIS-SORTIR"

creds_files() {
  own_home
  HUMAN="$CLAUDE_DIR/.credentials.json"
  SEAT="$POD_DIR/.claude/.credentials.json"
  mkdir -p "$POD_DIR/.claude"
  printf '{"humain":"%s-humain"}\n' "$SECRET" > "$HUMAN"
}

# Chaque lancement est aussi un temoin du login de l'humain : ni son contenu ni sa date ne bougent,
# que le lanceur garde le fichier du siege ou lie celui de l'humain — c'est dans ce second cas
# qu'une ecriture sur le chemin du siege atterrirait dans ~/.claude.
launch_seat() {
  cp -p "$HUMAN" "$BATS_TEST_TMPDIR/humain.avant-lancement"
  HOME="$POD_DIR" run "$SCRIPT" architect architect-lcars-fleet "$POD_DIR" /bin/true
  [[ "$output" != *"$SECRET"* ]]
  refute grep -qF "$SECRET" "$CALLS"
  cmp "$HUMAN" "$BATS_TEST_TMPDIR/humain.avant-lancement"
  [ ! "$HUMAN" -nt "$BATS_TEST_TMPDIR/humain.avant-lancement" ]
  [ ! "$HUMAN" -ot "$BATS_TEST_TMPDIR/humain.avant-lancement" ]
}

@test "login du siege plus recent que celui de l'humain : garde octet pour octet, l'humain intouche" {
  creds_files
  touch -d '2 days ago' "$HUMAN"
  printf '{"siege":"%s-vivant"}\n' "$SECRET" > "$SEAT"
  cp "$SEAT" "$BATS_TEST_TMPDIR/siege.avant"; cp -p "$HUMAN" "$BATS_TEST_TMPDIR/humain.avant"
  launch_seat
  [ ! -L "$SEAT" ]
  cmp "$SEAT" "$BATS_TEST_TMPDIR/siege.avant"
  cmp "$HUMAN" "$BATS_TEST_TMPDIR/humain.avant"
  [ ! "$HUMAN" -nt "$BATS_TEST_TMPDIR/humain.avant" ]
  [[ "$output" == *"keeps its own login $SEAT"* ]]
}

@test "siege sans login : il lit celui de l'humain" {
  creds_files
  launch_seat
  cmp "$SEAT" "$HUMAN"
  [[ "$output" == *"reads the human's login $HUMAN"* ]]
}

@test "login de l'humain plus recent (un /login refait dans ~/.claude) : le siege le reprend" {
  creds_files
  printf '{"siege":"%s-perime"}\n' "$SECRET" > "$SEAT"
  touch -d '2 days ago' "$SEAT"
  launch_seat
  cmp "$SEAT" "$HUMAN"
  [[ "$output" == *"reads the human's login $HUMAN"* ]]
}

@test "une ecriture du vendor par renommage sur le chemin du siege survit au lancement suivant" {
  creds_files
  touch -d '1 hour ago' "$HUMAN"
  launch_seat
  cmp "$SEAT" "$HUMAN"
  printf '{"siege":"%s-rafraichi"}\n' "$SECRET" > "$POD_DIR/.claude/.credentials.json.tmp"
  cp "$POD_DIR/.claude/.credentials.json.tmp" "$BATS_TEST_TMPDIR/rafraichi"
  mv "$POD_DIR/.claude/.credentials.json.tmp" "$SEAT"
  launch_seat
  [ ! -L "$SEAT" ]
  cmp "$SEAT" "$BATS_TEST_TMPDIR/rafraichi"
  refute cmp -s "$HUMAN" "$BATS_TEST_TMPDIR/rafraichi"
}

@test "un lien laisse par un lancement anterieur, meme vers ailleurs, n'est pas un login du siege" {
  creds_files
  printf '{"ailleurs":"%s"}\n' "$SECRET" > "$BATS_TEST_TMPDIR/ailleurs.json"
  ln -s "$BATS_TEST_TMPDIR/ailleurs.json" "$SEAT"
  launch_seat
  [ "$(readlink "$SEAT")" = "$HUMAN" ]
}

@test "dates egales : le fichier du siege, pas plus ancien que celui de l'humain, est garde" {
  creds_files
  printf '{"siege":"%s-vivant"}\n' "$SECRET" > "$SEAT"
  touch -d '1 hour ago' "$HUMAN"; touch -r "$HUMAN" "$SEAT"
  cp "$SEAT" "$BATS_TEST_TMPDIR/siege.avant"
  launch_seat
  [ ! -L "$SEAT" ]
  cmp "$SEAT" "$BATS_TEST_TMPDIR/siege.avant"
}

@test "skills : modern-web-guidance de web-demo — son binaire est sous le plugin nommé, et DISABLE_TELEMETRY n'est pas posé sur le pod" {
  local mwg="$BATS_TEST_DIRNAME/../../../catalogues/web-demo/skills/modern-web-guidance"
  export LCARS_TMUX_SOCK_BASE="$BATS_TEST_TMPDIR/socks"; mkdir -p "$LCARS_TMUX_SOCK_BASE"
  export LCARS_SKILLS_PATHS="modern-web-guidance:$mwg"
  unset DISABLE_TELEMETRY
  printf '#!/usr/bin/env bash
echo "TMUX PLUGIN=${LCARS_SKILLS_PLUGIN_DIR:-unset} TELEMETRIE=${DISABLE_TELEMETRY:-unset}" >> "$CALLS"; exit 1
' > "$LCARS_TMUX_BIN"
  run "$SCRIPT" admiral pod-1 "$POD_DIR" /bin/true
  grep -qF "PLUGIN=$POD_DIR/$PLUGIN_REL TELEMETRIE=unset" "$CALLS"
  [ -f "$POD_DIR/$PLUGIN_REL/skills/modern-web-guidance/modern-web.mjs" ]
}

# Le journal de la fleet : `PodFeed.append/2` n'ecrit qu'en place, dans un fichier ordinaire qui
# existe deja — le lanceur le fait, comme bwrap_launch.sh. Constat du 2026-11-14 : le siege, lance
# ici, n'avait aucun fleet.feed, et chaque jalon tombait (`feed write failed (:enoent)`). Le tmux
# ci-dessous note si le feed existe au moment ou la session part.
feed_tmux() {
  printf '#!/usr/bin/env bash
[[ -f "%s/fleet.feed" && ! -L "%s/fleet.feed" ]] && echo "TMUX $* FEED=present" >> "$CALLS" || echo "TMUX $* FEED=absent" >> "$CALLS"; exit 1
' "$POD_DIR" "$POD_DIR" > "$LCARS_TMUX_BIN"
}

@test "feed : le siege (home a lui) a son fleet.feed, fichier ordinaire, avant que la session parte" {
  own_home; feed_tmux
  [ ! -e "$POD_DIR/fleet.feed" ]
  HOME="$POD_DIR" run "$SCRIPT" architect architect-lcars-fleet "$POD_DIR" /bin/true
  [ -f "$POD_DIR/fleet.feed" ]
  [ ! -L "$POD_DIR/fleet.feed" ]
  [ ! -s "$POD_DIR/fleet.feed" ]
  grep -qF "new-session" "$CALLS"
  grep -qF "FEED=present" "$CALLS"
  refute grep -qF "FEED=absent" "$CALLS"
}

@test "feed : un pod hote SANS home a lui a aussi son fleet.feed" {
  export LCARS_TMUX_SOCK_BASE="$BATS_TEST_TMPDIR/socks"; mkdir -p "$LCARS_TMUX_SOCK_BASE"
  feed_tmux
  run "$SCRIPT" admiral pod-1 "$POD_DIR" /bin/true
  [ -f "$POD_DIR/fleet.feed" ]
  [ ! -L "$POD_DIR/fleet.feed" ]
  grep -qF "FEED=present" "$CALLS"
}

@test "feed : un journal deja ecrit n'est ni vide ni remplace par un relancement (meme inode, meme octets)" {
  own_home
  printf '11-14 10:15 jalon precedent\n' > "$POD_DIR/fleet.feed"
  cp "$POD_DIR/fleet.feed" "$BATS_TEST_TMPDIR/feed.avant"
  inode_avant="$(stat -c %i "$POD_DIR/fleet.feed")"
  HOME="$POD_DIR" run "$SCRIPT" architect architect-lcars-fleet "$POD_DIR" /bin/true
  cmp "$POD_DIR/fleet.feed" "$BATS_TEST_TMPDIR/feed.avant"
  [ "$(stat -c %i "$POD_DIR/fleet.feed")" = "$inode_avant" ]
}

@test "feed : un lien laisse par un lancement anterieur est remplace par un fichier, jamais suivi" {
  own_home
  printf 'FICHIER HUMAIN\n' > "$BATS_TEST_TMPDIR/human-file"
  touch -d '2000-01-01' "$BATS_TEST_TMPDIR/human-file"
  ln -s "$BATS_TEST_TMPDIR/human-file" "$POD_DIR/fleet.feed"
  HOME="$POD_DIR" run "$SCRIPT" architect architect-lcars-fleet "$POD_DIR" /bin/true
  [ -f "$POD_DIR/fleet.feed" ]
  [ ! -L "$POD_DIR/fleet.feed" ]
  [ ! -s "$POD_DIR/fleet.feed" ]
  [ "$(cat "$BATS_TEST_TMPDIR/human-file")" = "FICHIER HUMAIN" ]
  [ "$(stat -c %Y "$BATS_TEST_TMPDIR/human-file")" = "$(date -d '2000-01-01' +%s)" ]
}

# ⚖ capitaine, 2026-11-29 : ni consigne « Bash d'abord » (CLAUDE_CODE_THRIFTY_SONIC=0), ni session en
# arriere-plan (CLAUDE_CODE_DISABLE_AGENT_VIEW=1) dans aucune session que LCARS lance, a valeur fixe.
# Le tmux ci-dessous JOUE la commande de la session dans l'environnement qu'il recoit — celui que le
# serveur neuf, par pod, capture et donne a la session — et la commande note ce qu'elle voit. Il sort
# ensuite en 1 : le lanceur s'arrete avant son holder.
session_tmux() {
  cat > "$LCARS_TMUX_BIN" <<'TMUX'
#!/usr/bin/env bash
[[ " $* " == *" new-session "* ]] || exit 0
while [[ $# -gt 0 && "$1" != -s ]]; do shift; done
shift 2
"$@"
exit 1
TMUX
  SESSION_ENV="$BATS_TEST_TMPDIR/session.env"
  SESSION_CMD="$BATS_TEST_TMPDIR/session"
  printf '#!/usr/bin/env bash\nenv > "%s"\n' "$SESSION_ENV" > "$SESSION_CMD"; chmod +x "$SESSION_CMD"
}

vu_session() { grep -m1 "^$1=" "$SESSION_ENV" | cut -d= -f2-; }

@test "vendor : la session d'un pod hote recoit CLAUDE_CODE_THRIFTY_SONIC=0 et CLAUDE_CODE_DISABLE_AGENT_VIEW=1" {
  export LCARS_TMUX_SOCK_BASE="$BATS_TEST_TMPDIR/socks"; mkdir -p "$LCARS_TMUX_SOCK_BASE"
  session_tmux
  unset CLAUDE_CODE_THRIFTY_SONIC CLAUDE_CODE_DISABLE_AGENT_VIEW
  run "$SCRIPT" admiral pod-1 "$POD_DIR" "$SESSION_CMD"
  [ -s "$SESSION_ENV" ]
  [ "$(vu_session CLAUDE_CODE_THRIFTY_SONIC)" = 0 ]
  [ "$(vu_session CLAUDE_CODE_DISABLE_AGENT_VIEW)" = 1 ]
}

@test "vendor : l'architecte en mode hote (home a lui) les recoit aussi, et l'environnement de l'appelant ne les change pas" {
  own_home; session_tmux
  export CLAUDE_CODE_THRIFTY_SONIC=1 CLAUDE_CODE_DISABLE_AGENT_VIEW=0
  HOME="$POD_DIR" run "$SCRIPT" architect architect-lcars-fleet "$POD_DIR" "$SESSION_CMD"
  [ -s "$SESSION_ENV" ]
  [ "$(vu_session CLAUDE_CODE_THRIFTY_SONIC)" = 0 ]
  [ "$(vu_session CLAUDE_CODE_DISABLE_AGENT_VIEW)" = 1 ]
}
