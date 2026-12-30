#!/usr/bin/env bats
# bats tests for bin/bwrap_launch.sh (ADR-G sanctuary)
#
# The model is ASYNC and detached (bwrap → tmux new-session -d → command; bwrap returns 0, the exit
# code is not propagated). So we stub bwrap (echoing its invocation) and assert the ASSEMBLY of the
# flags. The real sanctuary isolation (/ RO, /home tmpfs, closed env) is NOT tested here: its e2e proof
# is test/probes/gate-r0.1-bwrap.sh (an INSIDE probe against a real bwrap+tmux+vendor — manual/opt-in, it needs
# the bwrap syscalls). What IS covered here: args, the `:?` session guards, setup checks, assembly
# (clearenv/die-with-parent/binds/setenv/sock-dir/tmux), the pre-exec trap, and the N0/N1 frontier.

load ../support/refute

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../../bin/bwrap_launch.sh"
  TMP_BASE="$(mktemp -d)"

  POD_DIR="$TMP_BASE/pod-engineer-test"; mkdir -p "$POD_DIR/.claude"
  export CLAUDE_DIR="$TMP_BASE/claudedir"; mkdir -p "$CLAUDE_DIR"
  # Human creds: the launcher binds `.credentials.json` (auth :bind, native in-place OAuth refresh), so
  # the file MUST exist host-side or the launcher fails at the boundary. Empty fixture — the bwrap stub
  # does not read it, we only test the assembly.
  : > "$CLAUDE_DIR/.credentials.json"
  # The login dedicated to the pods: this is the file the launcher binds, never the one above.
  export LCARS_PODS_LOGIN_DIR="$TMP_BASE/claude-pods"; mkdir -p "$LCARS_PODS_LOGIN_DIR"
  : > "$LCARS_PODS_LOGIN_DIR/.credentials.json"
  export LCARS_TMUX_SOCK_BASE="$TMP_BASE/sock"; mkdir -p "$LCARS_TMUX_SOCK_BASE"

  # Per-pod MCP socket: central provisions it BEFORE the launch (the dir MUST pre-exist — bwrap MOUNTS
  # it, it does not create it). We simulate that provisioning here for the `pod-1` id the tests use.
  export LCARS_FLEET_MCP_SOCK_BASE="$TMP_BASE/mcp-sock"; mkdir -p "$LCARS_FLEET_MCP_SOCK_BASE/pod-1"

  # Vendor stub (just -x + a share dir). Explicit authority, no PATH resolution.
  export LCARS_VENDOR_NAME="claude"
  export LCARS_VENDOR_BIN="$TMP_BASE/vendor/bin/claude"
  export LCARS_VENDOR_SHARE="$TMP_BASE/vendor/share"
  mkdir -p "$(dirname "$LCARS_VENDOR_BIN")" "$LCARS_VENDOR_SHARE"
  echo '#!/usr/bin/env bash' > "$LCARS_VENDOR_BIN"; chmod +x "$LCARS_VENDOR_BIN"

  # Session: set by the spawner in prod.
  export LCARS_POD_SESSION_ID="test-session-uuid"
  export LCARS_POD_SESSION_NAME_PREFIX="lordzurp_engineer"

  # The mandate's git identity is the HUMAN (set by the spawner through ForgeIdentity; read with a
  # strict `:?` by the launcher, so `--setenv GIT_*` no-boots without it). Deterministic fixture, so the
  # tests reach the assembly.
  export GIT_AUTHOR_NAME="Test Human"
  export GIT_AUTHOR_EMAIL="test-human@lcars.invalid"
  export GIT_COMMITTER_NAME="Test Human"
  export GIT_COMMITTER_EMAIL="test-human@lcars.invalid"

  # bwrap stub: echoes the full invocation (including the tmux command) → assembly assertions.
  export LCARS_BWRAP_BIN="$TMP_BASE/bwrap-stub"
  cat > "$LCARS_BWRAP_BIN" <<'EOF'
#!/usr/bin/env bash
printf 'BWRAP_ARGS:'
for a in "$@"; do printf ' %s' "$a"; done
printf '\n'
exit 0
EOF
  chmod +x "$LCARS_BWRAP_BIN"
}

teardown() { rm -rf "$TMP_BASE"; }

# ============================ Args ============================

@test "args: exit 1 with no argument" {
  run "$SCRIPT"; [[ "$status" -eq 1 ]]; [[ "$output" == *"usage:"* ]]
}
@test "args: exit 1 with 3 args (command missing)" {
  run "$SCRIPT" engineer pod-1 "$POD_DIR"; [[ "$status" -eq 1 ]]; [[ "$output" == *"usage:"* ]]
}
@test "args: exit 1 when role is an empty string" {
  run "$SCRIPT" "" pod-1 "$POD_DIR" /bin/true; [[ "$status" -eq 1 ]]; [[ "$output" == *"non-empty"* ]]
}

# ===================== Session (strict :?) ====================

@test "session: non-zero exit + message when LCARS_POD_SESSION_ID is absent" {
  unset LCARS_POD_SESSION_ID
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -ne 0 ]]; [[ "$output" == *"session UUID required"* ]]
}
@test "session: non-zero exit + message when LCARS_POD_SESSION_NAME_PREFIX is absent" {
  unset LCARS_POD_SESSION_NAME_PREFIX
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -ne 0 ]]; [[ "$output" == *"pod label required"* ]]
}

# ======================= Setup checks ========================

# 6-069 — LE TRAP EMPORTAIT $POD_DIR SUR N'IMPORTE QUEL ECHEC DE SETUP, et toutes ces
# verifications-la sont posees APRES lui. A cet instant le repertoire a deja ete entierement projete
# par la fleet : clone AVEC son historique git, CLAUDE.md, prompt systeme, brief, settings.json,
# wake_hook.sh, hook de trailer. Un socat manquant faisait recloner le depot au prochain essai.
#
# Le script declare lui-meme `pod_dir … (caller responsibility)` quatre lignes plus bas, et le
# proprietaire a son propre teardown garde, exerce sur un pod TERMINAL. « On n'a pas pu demarrer »
# n'est pas « ce pod est fini ».
#
# On boucle sur les CINQ echecs de setup plutot que sur un seul : le trap est unique, mais les
# chemins qui l'atteignent ne le sont pas, et c'est justement leur nombre qui fait le defaut.
@test "6-069: un echec de setup ne detruit PAS le pod_dir deja projete" {
  local temoin="$POD_DIR/clone/.git/HEAD"
  mkdir -p "$(dirname "$temoin")"
  echo "ref: refs/heads/main" > "$temoin"

  run_setup_failure() {
    run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
    [[ "$status" -ne 0 ]] || return 1
    [[ -f "$temoin" ]] || return 2
    [[ "$(cat "$temoin")" == "ref: refs/heads/main" ]] || return 3
  }

  # 1. bwrap absent
  ( export LCARS_BWRAP_BIN="/nonexistent/bwrap"; run_setup_failure )
  [[ -f "$temoin" ]]

  # 2. tmux absent
  ( export LCARS_TMUX_BIN="/nonexistent/tmux"; run_setup_failure )
  [[ -f "$temoin" ]]

  # 3. binaire vendor absent
  ( export LCARS_VENDOR_BIN="/nonexistent/claude"; run_setup_failure )
  [[ -f "$temoin" ]]

  # 4. claudeDir absent
  ( export CLAUDE_DIR="/nonexistent/claudedir"; run_setup_failure )
  [[ -f "$temoin" ]]

  # Le contenu est intact, pas seulement le chemin.
  [[ "$(cat "$temoin")" == "ref: refs/heads/main" ]]
}

# TEMOIN — sans lui, la preuve ci-dessus passerait aussi si le script n'echouait plus du tout, ou
# s'il n'atteignait plus jamais le trap. Le repertoire de socket, LUI, est bien a ce script : il le
# cree, donc il le nettoie.
@test "6-069: TEMOIN — le repertoire de socket, lui, EST nettoye (c'est ce script qui le cree)" {
  local sock_dir="$LCARS_TMUX_SOCK_BASE/pod-1"
  mkdir -p "$sock_dir"

  # Un echec APRES la creation du sock dir : le parent existe, mais socat/le vendor manquent.
  export LCARS_VENDOR_BIN="/nonexistent/claude"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -ne 0 ]]

  [[ ! -d "$sock_dir" ]]
}

@test "setup: exit 2 when bwrap is missing" {
  export LCARS_BWRAP_BIN="/nonexistent/bwrap"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true; [[ "$status" -eq 2 ]]; [[ "$output" == *"bwrap missing"* ]]
}
@test "setup: exit 2 when tmux is missing" {
  export LCARS_TMUX_BIN="/nonexistent/tmux"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true; [[ "$status" -eq 2 ]]; [[ "$output" == *"tmux missing"* ]]
}
@test "setup: exit 2 when the vendor is missing" {
  export LCARS_VENDOR_BIN="/nonexistent/claude"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true; [[ "$status" -eq 2 ]]; [[ "$output" == *"vendor"* ]]
}
@test "setup: exit 1 when claudeDir is missing" {
  export CLAUDE_DIR="/nonexistent/claudedir"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true; [[ "$status" -eq 1 ]]; [[ "$output" == *"claudeDir"* ]]
}
@test "DR-023 retired: LCARS_GIT_MIRROR is read no more — set, it binds nothing and stops nothing" {
  # The pod's repository is made by the engine (Fleet.PodRepo.Workspace): no host directory of Git
  # objects is mounted into a pod any more.
  mkdir -p "$TMP_BASE/git-mirror"
  export LCARS_GIT_MIRROR="$TMP_BASE/git-mirror"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"BWRAP_ARGS:"* ]]
  [[ "$output" != *"git-mirror"* ]]

  export LCARS_GIT_MIRROR="/nonexistent/mirror"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
}
@test "mandat: issues/ est monte RO par-dessus le pod_dir (le mandat est immuable, le SP dit vrai)" {
  # Le mandat (issues/mandate.md) est adresse par contenu : le pod le lit, ne l'ecrit jamais. Le SP
  # promet "lecture seule" → l'implementation doit le tenir. SANDBOX_HOME=$POD_DIR ici (pas de
  # LCARS_POD_HOME) → la cible est $POD_DIR/issues.
  mkdir -p "$POD_DIR/issues"
  printf 'ORDRE\n' > "$POD_DIR/issues/mandate.md"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"--ro-bind $POD_DIR/issues $POD_DIR/issues"* ]]
}

@test "mandat: sans issues/, aucun ro-bind issues (garde -d inerte, pas d'echec)" {
  # setup ne cree pas issues/ → le montage est inerte, pas fatal (meme posture que le miroir git).
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"BWRAP_ARGS:"* ]]
  [[ "$output" != *"--ro-bind $POD_DIR/issues"* ]]
}

@test "hook de role: le repertoire du moteur est monte RO et sa config devient la globale du pod" {
  export LCARS_POD_HOOKS_DIR="$TMP_BASE/engine-hooks/pod-1"; mkdir -p "$LCARS_POD_HOOKS_DIR"
  : > "$LCARS_POD_HOOKS_DIR/global.gitconfig"
  run "$SCRIPT" architect pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"--ro-bind $LCARS_POD_HOOKS_DIR /lcars/hooks"* ]]
  # la DERNIERE occurrence est celle du hook (bwrap la garde), apres /dev/null
  local tail="${output##*--setenv GIT_CONFIG_GLOBAL}"
  [[ "$tail" == " /lcars/hooks/global.gitconfig "* ]]
  # jamais en ecriture : le pod ne reecrit pas le hook de son role
  [[ "$output" != *"--bind $LCARS_POD_HOOKS_DIR"* ]]
  # jamais par la config de commande : elle vaudrait pour TOUS les depots du pod
  [[ "$output" != *"GIT_CONFIG_COUNT"* ]]
}

@test "hook de role: sans LCARS_POD_HOOKS_DIR, ni montage ni config (la ligne d'hier)" {
  unset LCARS_POD_HOOKS_DIR
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"--setenv GIT_CONFIG_GLOBAL /dev/null"* ]]
  [[ "$output" != *"/lcars/hooks"* ]]
}

@test "hook de role: un repertoire absent, un lien, ou sans sa config, est dit et laisse de cote — le pod part" {
  mkdir -p "$TMP_BASE/ailleurs" "$TMP_BASE/sans-config"
  : > "$TMP_BASE/ailleurs/global.gitconfig"
  ln -s "$TMP_BASE/ailleurs" "$TMP_BASE/lien"
  for dir in "$TMP_BASE/absent" "$TMP_BASE/lien" "$TMP_BASE/sans-config"; do
    export LCARS_POD_HOOKS_DIR="$dir"
    run "$SCRIPT" architect pod-1 "$POD_DIR" /bin/true
    [[ "$status" -eq 0 ]]
    [[ "$output" == *"no role trailer hook"* ]]
    [[ "$output" != *"/lcars/hooks"* ]]
    [[ "$output" == *"--setenv GIT_CONFIG_GLOBAL /dev/null"* ]]
  done
}

@test "outillage: LCARS_POD_TOOLCHAIN_ENV absent -> INERT, aucun --setenv de plus (DR-023)" {
  # Le pendant exact du miroir git ci-dessus : un conteneur sans magasin doit produire la ligne de
  # commande d'hier, pas une ligne degradee. Un outillage manquant ralentit un pod, il ne le tue pas.
  unset LCARS_POD_TOOLCHAIN_ENV
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"BWRAP_ARGS:"* ]]
  [[ "$output" != *"CARGO_HOME"* ]]
}

@test "outillage: chaque paire devient un --setenv" {
  export LCARS_POD_TOOLCHAIN_ENV=$'CARGO_HOME=/store/toolchains/rust\nIDF_PATH=/store/toolchains/esp'
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"--setenv CARGO_HOME /store/toolchains/rust"* ]]
  [[ "$output" == *"--setenv IDF_PATH /store/toolchains/esp"* ]]
}

@test "outillage: LCARS_PATH_PREPEND PREFIXE le PATH, il ne le REMPLACE pas" {
  # LE CAS QUI COMPTE. Un `--setenv PATH` venu du tableau ecraserait `$SANDBOX_HOME/.local/bin` et
  # couperait le pod de ses propres outils — une toolchain gagnee contre un pod casse. Le PATH final
  # est compose par CE script, jamais fourni par le fichier.
  export LCARS_POD_TOOLCHAIN_ENV='LCARS_PATH_PREPEND=/store/toolchains/rust/bin'
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"--setenv PATH /store/toolchains/rust/bin:"*"/.local/bin:/usr/local/bin:/usr/bin:/bin"* ]]
  # et il n'apparait PAS comme une variable a lui seul
  [[ "$output" != *"--setenv LCARS_PATH_PREPEND"* ]]
}

@test "outillage: une clef d'outillage ne peut pas ecraser une variable du contrat" {
  # bwrap garde la DERNIERE occurrence (mesure : `--setenv V a --setenv V b` rend b). La garde est
  # donc que le tableau d'outillage passe EN PREMIER et que le contrat, deplie apres, ait le dernier
  # mot. ⚠ Une v1 de ce temoin epinglait l'ordre INVERSE en croyant epingler la garde — son propre
  # commentaire disait « derniere occurrence » ET « le contrat passe en premier », c'est-a-dire la
  # victoire du pirate. Temoin vert, propriete violee : le hollow-green exact que ce fichier chasse.
  export LCARS_POD_TOOLCHAIN_ENV='HOME=/tmp/pirate'
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  # Sans LCARS_POD_HOME, SANDBOX_HOME == POD_DIR : c'est LUI la valeur du contrat ici.
  pirate_pos=$(awk '{print index($0, "--setenv HOME /tmp/pirate")}' <<< "$output" | head -1)
  contract_pos=$(awk '{print index($0, "--setenv HOME '"$POD_DIR"'")}' <<< "$output" | head -1)
  [[ "$pirate_pos" -gt 0 ]]
  [[ "$contract_pos" -gt 0 ]]
  [[ "$pirate_pos" -lt "$contract_pos" ]]
}

@test "mounts: mode+src binds in place (the ordinary form, unchanged)" {
  mkdir -p "$TMP_BASE/plain"
  export LCARS_POD_MOUNTS="ro:$TMP_BASE/plain"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"--ro-bind $TMP_BASE/plain $TMP_BASE/plain"* ]]
}

@test "mounts: mode+src+dst binds the SOURCE at the DESTINATION (pinned reference face)" {
  # The pinned reference lives in the pod dir so it survives its source, but it is bound at the
  # canonical face path so a pointer written in a brief resolves unchanged. Source and destination
  # differ HERE and nowhere else.
  mkdir -p "$TMP_BASE/pinned"
  export LCARS_POD_MOUNTS="ro:$TMP_BASE/pinned:/home/projects.workshop/demo"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"--ro-bind $TMP_BASE/pinned /home/projects.workshop/demo"* ]]
}

@test "mounts: a RELATIVE destination is refused (the belt covers the target too)" {
  mkdir -p "$TMP_BASE/pinned"
  export LCARS_POD_MOUNTS="ro:$TMP_BASE/pinned:home/projects.workshop/demo"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 1 ]]
  [[ "$output" == *"mount target is not absolute"* ]]
}

@test "mounts: a RW translation onto a system root is refused on the DESTINATION" {
  # A translated mount could otherwise land a writable tree on /etc while its source looks innocent.
  mkdir -p "$TMP_BASE/innocent"
  export LCARS_POD_MOUNTS="rw:$TMP_BASE/innocent:/etc"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 1 ]]
  [[ "$output" == *"RW forbidden on a system root"* ]]
}

@test "setup: exit 1 when pod_dir is missing" {
  run "$SCRIPT" engineer pod-1 "$TMP_BASE/nope" /bin/true; [[ "$status" -eq 1 ]]; [[ "$output" == *"pod_dir"* ]]
}
@test "setup: exit 1 when the sock parent is missing" {
  export LCARS_TMUX_SOCK_BASE="/nonexistent/sock-base"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true; [[ "$status" -eq 1 ]]; [[ "$output" == *"sock parent"* ]]
}
@test "setup: sans LCARS_TMUX_SOCK_BASE le lanceur refuse en nommant la variable — aucun défaut recopié (RT-C-15)" {
  # Le défaut d'origine, /run/lcars/tmux-sock, n'était pas la racine où l'hôte (PodTmux, lcars,
  # consoles) cherche les sockets des pods : un lancement à la main posait un pod que personne ne voyait.
  unset LCARS_TMUX_SOCK_BASE
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 1 ]]
  [[ "$output" == *"LCARS_TMUX_SOCK_BASE: non posé"*"Fleet.Spawner.PodTmux"* ]]
  [[ "$output" != *"/run/lcars/tmux-sock"* ]]
}
@test "setup: exit 1 when the per-pod MCP socket dir is missing (central's provisioning contract)" {
  rm -rf "$LCARS_FLEET_MCP_SOCK_BASE/pod-1"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true; [[ "$status" -eq 1 ]]; [[ "$output" == *"dir socket MCP"* ]]
}

# ============== bwrap assembly (stub echo) ==============

@test "asm: --clearenv (closed env)" {
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true; [[ "$output" == *"--clearenv"* ]]
}
@test "asm: --die-with-parent (orphan-safe)" {
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true; [[ "$output" == *"--die-with-parent"* ]]
}
@test "asm: the sandbox is SEALED — --unshare-all, and --share-net exists nowhere any more" {
  # The pod has no route to anywhere. Its egress leaves through a unix socket and a CONNECT proxy
  # that decides host by host; sharing the host stack would put the open web on the same pipe as
  # the vendor API, and denying `WebFetch` while `Bash` has `curl` only moves the gesture from a
  # traced tool to an untraced one.
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$output" == *"--unshare-all"* ]]
  [[ "$output" != *"--share-net"* ]]
}

@test "egress: no socket provisioned -> no bind, no socat, and the pod is simply sealed" {
  unset LCARS_POD_EGRESS_SOCK
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" != *"/run/lcars/egress"* ]]
}

@test "egress: a socket WITHOUT its provisioned dir is FATAL, never a silent open pod" {
  export LCARS_FLEET_EGRESS_SOCK_BASE="$TMP_BASE/nonexistent-egress"
  export LCARS_POD_EGRESS_SOCK="$TMP_BASE/nonexistent-egress/pod-1/sock"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 1 ]]
  [[ "$output" == *"dir socket egress"* ]]
}

@test "egress: socat MISSING is exit 2 — a missing package must not degrade into an open pod" {
  export LCARS_FLEET_EGRESS_SOCK_BASE="$TMP_BASE/egress"
  mkdir -p "$TMP_BASE/egress/pod-1"
  export LCARS_POD_EGRESS_SOCK="$TMP_BASE/egress/pod-1/sock"
  export LCARS_SOCAT_BIN="/nonexistent/socat"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 2 ]]
  [[ "$output" == *"socat missing"* ]]
}

@test "egress: provisioned -> the dir is bound, socat is bound RO, and the proxy env is set" {
  export LCARS_FLEET_EGRESS_SOCK_BASE="$TMP_BASE/egress"
  mkdir -p "$TMP_BASE/egress/pod-1"
  export LCARS_POD_EGRESS_SOCK="$TMP_BASE/egress/pod-1/sock"
  export LCARS_SOCAT_BIN="$TMP_BASE/fake-socat"; : > "$LCARS_SOCAT_BIN"; chmod +x "$LCARS_SOCAT_BIN"

  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"--bind $TMP_BASE/egress/pod-1 $TMP_BASE/egress/pod-1"* ]]
  [[ "$output" == *"--ro-bind $LCARS_SOCAT_BIN $LCARS_SOCAT_BIN"* ]]
  # The vendor CLI honours these natively (undici).
  [[ "$output" == *"--setenv HTTPS_PROXY http://127.0.0.1:8118"* ]]
  # NO_PROXY is set EMPTY on purpose: an inherited one is a documented bypass of the only wall.
  [[ "$output" == *"--setenv NO_PROXY "* ]]
}

@test "egress: the BASE dir is never bound — a sibling's socket is a sibling's allowlist" {
  export LCARS_FLEET_EGRESS_SOCK_BASE="$TMP_BASE/egress"
  mkdir -p "$TMP_BASE/egress/pod-1"
  export LCARS_POD_EGRESS_SOCK="$TMP_BASE/egress/pod-1/sock"
  export LCARS_SOCAT_BIN="$TMP_BASE/fake-socat"; : > "$LCARS_SOCAT_BIN"; chmod +x "$LCARS_SOCAT_BIN"

  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$output" != *"--bind $TMP_BASE/egress $TMP_BASE/egress "* ]]
}
@test "asm: bind pod_dir + creds (single-file .credentials.json)" {
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$output" == *"--bind $POD_DIR $POD_DIR"* ]]
  # Auth :bind means ONLY `.credentials.json` is bound, NOT the human's whole `.claude` — otherwise
  # their hooks leak in as project settings and jam the boot. The native OAuth refresh writes in place
  # on this file. SANDBOX_HOME=$POD_DIR here (no LCARS_POD_HOME) → the target is under $POD_DIR/.claude/.
  [[ "$output" == *"--bind $LCARS_PODS_LOGIN_DIR/.credentials.json $POD_DIR/.claude/.credentials.json"* ]]
}
@test "login: the human's ~/.claude login absent, the dedicated one present → launched on the dedicated file" {
  rm "$CLAUDE_DIR/.credentials.json"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [ "$status" -eq 0 ]
  [[ "$output" == *"--bind $LCARS_PODS_LOGIN_DIR/.credentials.json $POD_DIR/.claude/.credentials.json"* ]]
}
@test "login: no fallback — the human's login present, the dedicated one absent → refused, the gesture named" {
  rm "$LCARS_PODS_LOGIN_DIR/.credentials.json"
  echo '{"claudeAiOauth":{"accessToken":"human-tok"}}' > "$CLAUDE_DIR/.credentials.json"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [ "$status" -eq 1 ]
  [[ "$output" == *"ERR: creds $LCARS_PODS_LOGIN_DIR/.credentials.json missing"* ]]
  [[ "$output" == *"CLAUDE_CONFIG_DIR=$LCARS_PODS_LOGIN_DIR claude auth login"* ]]
  [[ "$output" == *"relaunch"* ]]
  [[ "$output" != *"human-tok"* ]]
  [[ "$output" != *"--bind $CLAUDE_DIR/.credentials.json"* ]]
}
@test "login: LCARS_PODS_LOGIN_DIR is required, CLAUDE_DIR is no stand-in for it" {
  unset LCARS_PODS_LOGIN_DIR
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [ "$status" -ne 0 ]
  [[ "$output" == *"LCARS_PODS_LOGIN_DIR required"* ]]
  [[ "$output" != *"--bind $CLAUDE_DIR/.credentials.json"* ]]
}
@test "login: replacing ~/.claude/.credentials.json by rename leaves the dedicated file and its bind alone" {
  echo 'old-human' > "$CLAUDE_DIR/.credentials.json"
  echo 'dedicated' > "$LCARS_PODS_LOGIN_DIR/.credentials.json"
  local inode; inode="$(stat -c %i "$LCARS_PODS_LOGIN_DIR/.credentials.json")"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [ "$status" -eq 0 ]
  # What the host does: a new file renamed over the old one, a new inode (measured 09/11).
  echo 'new-human' > "$CLAUDE_DIR/.credentials.json.tmp"
  mv "$CLAUDE_DIR/.credentials.json.tmp" "$CLAUDE_DIR/.credentials.json"
  [ "$(stat -c %i "$LCARS_PODS_LOGIN_DIR/.credentials.json")" = "$inode" ]
  [ "$(cat "$LCARS_PODS_LOGIN_DIR/.credentials.json")" = "dedicated" ]
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [ "$status" -eq 0 ]
  [[ "$output" == *"--bind $LCARS_PODS_LOGIN_DIR/.credentials.json $POD_DIR/.claude/.credentials.json"* ]]
  [[ "$output" != *"--bind $CLAUDE_DIR/.credentials.json"* ]]
}
@test "asm: vendor relocated → pod/.local/bin (per-user binary)" {
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$output" == *"--ro-bind $LCARS_VENDOR_BIN $POD_DIR/.local/bin/claude"* ]]
}
@test "asm: bind the per-pod socket dir" {
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$output" == *"--bind $LCARS_TMUX_SOCK_BASE/pod-1 $LCARS_TMUX_SOCK_BASE/pod-1"* ]]
}
@test "asm: per-pod MCP socket — bind the DIR + setenv the socket, NEVER the base wholesale (tenant frontier)" {
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  # The per-pod DIR is bound at the same host==namespace path (central already created `sock` in it).
  [[ "$output" == *"--bind $LCARS_FLEET_MCP_SOCK_BASE/pod-1 $LCARS_FLEET_MCP_SOCK_BASE/pod-1"* ]]
  # The socket path, set for the bridge (read by bridge.py).
  [[ "$output" == *"--setenv LCARS_FLEET_MCP_SOCKET $LCARS_FLEET_MCP_SOCK_BASE/pod-1/sock"* ]]
  # NEVER the base wholesale: that would expose sibling pods' sockets (multi-human tenant leak).
  [[ "$output" != *"--bind $LCARS_FLEET_MCP_SOCK_BASE $LCARS_FLEET_MCP_SOCK_BASE"* ]]
}
@test "asm: --setenv CLAUDE_CODE_DISABLE_AUTO_MEMORY 1 (pod stateless)" {
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true; [[ "$output" == *"--setenv CLAUDE_CODE_DISABLE_AUTO_MEMORY 1"* ]]
}
# ⚖ capitaine, 2026-11-29 : ni consigne « Bash d'abord » (CLAUDE_CODE_THRIFTY_SONIC=0), ni session en
# arrière-plan (CLAUDE_CODE_DISABLE_AGENT_VIEW=1) dans aucune session que LCARS lance — à valeur fixe.
@test "asm: --setenv CLAUDE_CODE_THRIFTY_SONIC 0 and CLAUDE_CODE_DISABLE_AGENT_VIEW 1 (vendor behaviours cut)" {
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"--setenv CLAUDE_CODE_THRIFTY_SONIC 0 "* ]]
  [[ "$output" == *"--setenv CLAUDE_CODE_DISABLE_AGENT_VIEW 1 "* ]]
}
@test "asm: the two vendor switches are fixed — neither the ambient env nor a toolchain key changes them" {
  # bwrap keeps the LAST occurrence of a --setenv: the launcher's value must be the last one.
  export CLAUDE_CODE_THRIFTY_SONIC=1 CLAUDE_CODE_DISABLE_AGENT_VIEW=0
  export LCARS_POD_TOOLCHAIN_ENV=$'CLAUDE_CODE_THRIFTY_SONIC=1\nCLAUDE_CODE_DISABLE_AGENT_VIEW=0'
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  last_setenv() { grep -oE -- "--setenv $1 [^ ]+" <<< "$output" | tail -1; }
  [[ "$(last_setenv CLAUDE_CODE_THRIFTY_SONIC)" == "--setenv CLAUDE_CODE_THRIFTY_SONIC 0" ]]
  [[ "$(last_setenv CLAUDE_CODE_DISABLE_AGENT_VIEW)" == "--setenv CLAUDE_CODE_DISABLE_AGENT_VIEW 1" ]]
}
@test "asm: --setenv HOME = pod_dir" {
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true; [[ "$output" == *"--setenv HOME $POD_DIR"* ]]
}
@test "asm: --setenv session (SESSION_ID / RESUME / NAME_PREFIX)" {
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$output" == *"--setenv LCARS_POD_SESSION_ID test-session-uuid"* ]]
  [[ "$output" == *"--setenv LCARS_POD_RESUME 0"* ]]
  [[ "$output" == *"--setenv LCARS_POD_SESSION_NAME_PREFIX lordzurp_engineer"* ]]
}

# ⚖ capitaine, 2026-10-11 : la décision de visibilité du runtime n'entrait pas dans le bac à sable ;
# le lanceur Claude retombait sur le profil, et tout pod muet devenait visible dans Claude Desktop.
@test "env: the runtime's visibility and permission decisions are forwarded into the sandbox" {
  LCARS_POD_REMOTE_CONTROL=false LCARS_PERMISSION_MODE=acceptEdits run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$output" == *"--setenv LCARS_POD_REMOTE_CONTROL false"* ]]
  [[ "$output" == *"--setenv LCARS_PERMISSION_MODE acceptEdits"* ]]

  # absent, invisible: never a visible pod by omission
  unset LCARS_POD_REMOTE_CONTROL
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$output" == *"--setenv LCARS_POD_REMOTE_CONTROL false"* ]]
}
@test "asm: --setenv LCARS_CLAUDE_BIN = relocated vendor" {
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true; [[ "$output" == *"--setenv LCARS_CLAUDE_BIN $POD_DIR/.local/bin/claude"* ]]
}
@test "asm: --chdir = pod_dir by default" {
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true; [[ "$output" == *"--chdir $POD_DIR"* ]]
}
@test "asm: --chdir = LCARS_POD_CWD when supplied (cwd = branch root)" {
  export LCARS_POD_CWD="$POD_DIR/repo"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true; [[ "$output" == *"--chdir $POD_DIR/repo"* ]]
}
@test "asm: HOLDER = sh -c (tmux new-session -d + wait on the session) — alive WITH the agent, and only with it" {
  # The holder keeps bwrap-PID1 alive → the namespace and the tmux server survive. Without it, bwrap
  # exits the moment new-session -d returns and kills the namespace. The -d daemonizes; the WAIT holds.
  #
  # And the wait is `has-session`, never `sleep infinity`: a holder that outlives its agent leaves a
  # pod whose Port is open and whose tmux is gone — the fleet calls that alive and re-briefs it
  # forever. The pod must die when the session does, so the Port closes and `exited_before_result`
  # gets its chance to run.
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$output" == *"/bin/sh -c"* ]]
  [[ "$output" == *"new-session -d -s"* ]]
  [[ "$output" == *"has-session"* ]]
  [[ "$output" != *"sleep infinity"* ]]
}
# ⚖ capitaine, 2026-10-19 : la barre verte par defaut de tmux sous le terminal ambre du deck. La barre du
# pod se pose dans claude_launch.sh, l'etage que les deux lanceurs partagent (2026-10-23) : celui-ci n'en
# porte plus une copie, que host_launch.sh n'avait pas.
@test "asm: the pod's tmux bar is not this launcher's — claude_launch.sh, shared with host_launch, sets it" {
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$output" == *"new-session -d -s"* ]]
  [[ "$output" != *'status-style'* ]]
  grep -q 'status-style "bg=colour234,fg=colour223"' "$BATS_TEST_DIRNAME/../../bin/claude_launch.sh"
}
@test "asm: session name + command passed as the holder's ARGS (argv preserved, lcars-pod-<id> + command)" {
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$output" == *"lcars-pod-pod-1"* ]]
  [[ "$output" == *"/bin/true"* ]]
}

# ======================= Trap (pre-exec) =====================

# 6-069 — CE TEST DISAIT L'INVERSE, et son titre annoncait le defaut comme une fonctionnalite :
# « a setup error cleans up pod_dir (default) ». Il epinglait donc la destruction du travail deja
# projete par la fleet. Remplace, pas contourne : la propriete tenue ici est celle du repertoire de
# SOCKET, que ce script cree et possede vraiment.
@test "trap: a setup error cleans up the pod SOCKET dir (what this script owns)" {
  local sock_dir="$LCARS_TMUX_SOCK_BASE/pod-1"
  mkdir -p "$sock_dir"
  export CLAUDE_DIR="/nonexistent/claudedir"   # triggers a PRE-exec exit 1
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -ne 0 ]]; [[ ! -d "$sock_dir" ]]
  # Et le pod_dir, lui, SURVIT — cf. le test 6-069 plus haut.
  [[ -d "$POD_DIR" ]]
}
@test "trap: everything preserved with LCARS_BWRAP_NO_CLEANUP=1" {
  local sock_dir="$LCARS_TMUX_SOCK_BASE/pod-1"
  mkdir -p "$sock_dir"
  export LCARS_BWRAP_NO_CLEANUP=1
  export CLAUDE_DIR="/nonexistent/claudedir"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -ne 0 ]]; [[ -d "$POD_DIR" ]]; [[ -d "$sock_dir" ]]
}

# ==================== N0/N1 frontier ========================

@test "frontier: no claude/vendor flag (N0 does not know claude)" {
  # `mkdir -p` is excluded: that is a shell builtin (defensive creation of .claude/), NOT claude's print
  # flag. bwrap_launch passes claude flags ONLY through the opaque ${COMMAND[@]}, never as a literal in
  # the source → any remaining literal `-p ` would be suspect, except this mkdir.
  grep -vE "^\s*#" "$SCRIPT" | grep -vE "mkdir -p" | refute_out "\-\-remote-control|\-\-system-prompt|\-\-mcp-config|\-\-allowedTools|\-\-permission-mode|\-p |\-\-print"
}
@test "frontier: invocable with any command (vendor-agnostic)" {
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /usr/bin/env FOO=bar
  [[ "$status" -eq 0 ]]; [[ "$output" == *"/usr/bin/env FOO=bar"* ]]
}

# ==================== Fleet skills rail: the catalogue plugin =================
#
# The skills reach the CLI through `--plugin-dir` (claude_launch.sh), never through
# `~/.claude/skills`: that is the `user` tier the pod's `--setting-sources` excludes, and a skill
# bound there was never loaded (card-revision, measured 2026-11-12). This launcher composes the
# plugin: a tmpfs outside the pod's home, one read-only bind per skill, the tmpfs remounted
# read-only, and the directory named to the vendor launcher.

PLUGIN=/lcars/plugins/lcars-catalogue

@test "skills: a name:path line is bound RO into the catalogue plugin — path spaces preserved, no host-side mkdir" {
  # Newline format, first `:` separates. The path CARRIES a space — the case a word-split loop
  # would shatter. NC3 invariant: bwrap CREATES the bind target inside the namespace (same as the
  # plugin loop) — the launcher must NOT pre-create it host-side.
  mkdir -p "$POD_DIR/sk root/card-revision"
  export LCARS_SKILLS_PATHS="card-revision:$POD_DIR/sk root/card-revision"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"--ro-bind $POD_DIR/sk root/card-revision $PLUGIN/skills/card-revision"* ]]
  [[ "$output" == *"--setenv LCARS_SKILLS_PLUGIN_DIR $PLUGIN"* ]]
  [[ ! -e "$POD_DIR/.claude/skills" ]]
}

@test "skills: never bound into ~/.claude/skills — the user tier the pod does not load" {
  mkdir -p "$TMP_BASE/skills/card-revision"
  export LCARS_SKILLS_PATHS="card-revision:$TMP_BASE/skills/card-revision"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" != *".claude/skills"* ]]
}

@test "skills: the plugin is a tmpfs, the skills bound in it, THEN it is remounted read-only — in that order" {
  # bwrap runs its operations in argv order: a remount before the binds would leave nothing to bind
  # into, a remount missing would leave the pod free to plant a skill of its own.
  mkdir -p "$TMP_BASE/skills/card-revision" "$TMP_BASE/skills/brief-write"
  export LCARS_SKILLS_PATHS="card-revision:$TMP_BASE/skills/card-revision
brief-write:$TMP_BASE/skills/brief-write"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  local tmpfs_at bind1_at bind2_at remount_at
  tmpfs_at=$(awk -v n="--tmpfs $PLUGIN " '{print index($0, n)}' <<< "$output" | head -1)
  bind1_at=$(awk -v n="$PLUGIN/skills/card-revision" '{print index($0, n)}' <<< "$output" | head -1)
  bind2_at=$(awk -v n="$PLUGIN/skills/brief-write" '{print index($0, n)}' <<< "$output" | head -1)
  remount_at=$(awk -v n="--remount-ro $PLUGIN " '{print index($0, n)}' <<< "$output" | head -1)
  [[ "$tmpfs_at" -gt 0 && "$bind1_at" -gt "$tmpfs_at" && "$bind2_at" -gt "$bind1_at" && "$remount_at" -gt "$bind2_at" ]]
}

@test "skills: the plugin lives outside the pod's home and its workspace" {
  mkdir -p "$TMP_BASE/skills/card-revision" "$TMP_BASE/ws"
  export LCARS_SKILLS_PATHS="card-revision:$TMP_BASE/skills/card-revision"
  export LCARS_POD_HOME=/home/.pod LCARS_POD_CWD=/home/projet LCARS_POD_CWD_SRC="$TMP_BASE/ws"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  local named
  named=$(grep -oE -- '--setenv LCARS_SKILLS_PLUGIN_DIR [^ ]+' <<< "$output" | awk '{print $3}')
  [[ -n "$named" ]]
  # /home is the tmpfs every pod-writable bind lands on (its home, its workspace)
  [[ "$named" != /home/* && "$named" != "$POD_DIR"* && "$named" != "$TMP_BASE"* ]]
  [[ "$output" == *"--tmpfs $named "* && "$output" == *"--remount-ro $named "* ]]
}

@test "skills: a path-traversal skill name is rejected before any bind" {
  export LCARS_SKILLS_PATHS="../evil:/tmp"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 1 ]]; [[ "$output" == *"path-traversal"* ]]
}

@test "skills: a missing skill dir fails LOUD (projection/launch skew, never a silent skip)" {
  export LCARS_SKILLS_PATHS="ghost:$POD_DIR/absent-skill"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 1 ]]; [[ "$output" == *"no dir"* ]]
}

@test "skills: absent var → no plugin at all (skill-less pods unchanged)" {
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" != *"$PLUGIN"* ]]
  [[ "$output" != *"LCARS_SKILLS_PLUGIN_DIR"* ]]
}

@test "skills: web-demo's modern-web-guidance — the binary its SKILL.md names is in the plugin, and DISABLE_TELEMETRY is never set on the pod" {
  # Its SKILL.md runs `DISABLE_TELEMETRY=1 node "$LCARS_SKILLS_PLUGIN_DIR/skills/modern-web-guidance/
  # modern-web.mjs"`: telemetry is cut on the CALL. Cut on the pod, it would also cut Claude Code's own
  # (the same variable), which the harness wake-up is only proven with.
  local mwg="$BATS_TEST_DIRNAME/../../../catalogues/web-demo/skills/modern-web-guidance"
  [[ -f "$mwg/modern-web.mjs" ]]
  unset LCARS_POD_DISABLE_TELEMETRY DISABLE_TELEMETRY
  export LCARS_SKILLS_PATHS="modern-web-guidance:$mwg"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"--ro-bind $mwg $PLUGIN/skills/modern-web-guidance"* ]]
  [[ "$output" == *"--setenv LCARS_SKILLS_PLUGIN_DIR $PLUGIN "* ]]
  [[ "$output" != *"DISABLE_TELEMETRY"* ]]
}

# ==================== Plugin security (S5) =================

@test "security: a path-traversal plugin name (../) is rejected before any bind (S5 allowlist)" {
  export LCARS_SKILLS_PLUGINS="../evil"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 1 ]]; [[ "$output" == *"path-traversal"* ]]
}
@test "security: a plugin name with a slash is rejected (S5 allowlist)" {
  export LCARS_SKILLS_PLUGINS="a/b"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 1 ]]; [[ "$output" == *"path-traversal"* ]]
}

@test "security: bwrap is started with an EMPTY environment (S2: /proc/1/environ leak)" {
  # bwrap is PID 1 of the pod's namespace and keeps its OWN env: --clearenv scrubs the CHILD,
  # not bwrap. Measured in a live pod, /proc/1/environ handed the agent RELEASE_COOKIE (the
  # Erlang distribution secret) + the central's topology. `env -i` closes it at the source.
  run grep -E '^exec env -i "\$BWRAP_BIN"' "$SCRIPT"
  [[ "$status" -eq 0 ]]
}

@test "security: a secret in the spawner's ambient env never reaches the bwrap process" {
  # End-to-end on the assembly: the stub records ITS OWN environment; with `env -i` the secret
  # exported here must not appear in it (the pod's /proc/1/environ is that very environment).
  # The dump path is BAKED IN (unquoted heredoc → expanded now): under `env -i` the stub itself
  # inherits nothing, so it could not read a variable to find where to write.
  cat > "$LCARS_BWRAP_BIN" <<STUB
#!/usr/bin/env bash
env > "$TMP_BASE/bwrap.env"
exit 0
STUB
  chmod +x "$LCARS_BWRAP_BIN"
  RELEASE_COOKIE="cookie-must-not-leak" run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  run grep -c 'cookie-must-not-leak' "$TMP_BASE/bwrap.env"
  [[ "$output" == "0" ]]
}

# ============== the pod's umask — what makes the shared cache shared ==============
#
# The store's `cache/` is bound `rw` on a setgid directory, so a pod's writes land in the fleet
# group. setgid fixes the GROUP and never the MODE: at 022 every entry pip/npm/cargo leaves is
# `0644`, and the next human's pod reads it without being able to replace it. The cache silently
# becomes one stale copy per human. These two witnesses hold the fix from both ends — that the
# value REACHES the sandbox, and that it is set late enough not to loosen anything else.

@test "toolchain store: the pod is launched under umask 002" {
  # Behavioural, not a grep: the stub records ITS OWN umask, so this proves the value crosses the
  # exec. `env -i` is no threat to it — a umask is a process attribute, not an environment
  # variable — and this witness is what would catch someone "cleaning up" that distinction.
  cat > "$LCARS_BWRAP_BIN" <<STUB
#!/usr/bin/env bash
umask > "$TMP_BASE/bwrap.umask"
exit 0
STUB
  chmod +x "$LCARS_BWRAP_BIN"
  umask 022
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$(cat "$TMP_BASE/bwrap.umask")" == "0002" ]]
}

@test "toolchain store: umask 002 is set LAST, immediately before the exec" {
  # Everything the launcher creates before this point — the pod dir, the socket dir — must keep the
  # mode it was created with. Moving the line up would widen them by a side effect nobody reads as
  # one, and no other witness here would notice.
  run bash -c "grep -n -E '^(umask 002|exec env -i)' '$SCRIPT' | cut -d: -f1 | tr '\\n' ' '"
  read -r umask_line exec_line <<< "$output"
  [[ -n "$umask_line" && -n "$exec_line" ]]
  [[ $((exec_line - umask_line)) -eq 2 ]]
}

# ============================ fleet.feed : le journal est RO pour le pod ============================
#
# `fleet.feed` est ce que le RUNTIME raconte au pod. Le pod_dir etant monte en ecriture, le pod
# pouvait l'editer — et `PodFeed.append/2` RELIT le fichier avant de le reecrire, donc une ligne
# posee par l'agent revient signee par le runtime. Ces tests tiennent les trois proprietes dont
# depend le montage : le fichier EXISTE au spawn (bwrap bind strictement), il n'est PAS tronque
# (le pod_dir survit au respawn), et le ro-bind vient APRES le bind du dossier (bwrap applique
# dans l'ordre : avant, il serait annule).

@test "feed: le fichier est CREE au spawn — sinon bwrap n'a rien a binder" {
  rm -f "$POD_DIR/fleet.feed"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ -f "$POD_DIR/fleet.feed" ]]
}

@test "feed: un journal DEJA ECRIT n'est jamais tronque par un respawn" {
  printf '10:15 jalon precedent\n' > "$POD_DIR/fleet.feed"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  run cat "$POD_DIR/fleet.feed"
  [[ "$output" == *"jalon precedent"* ]]
}

# The pod_dir outlives its pod: a link a previous run left as fleet.feed is replaced by a file of
# its own, the file it named is not touched, and the bind never resolves the link.
@test "feed: un lien laisse par un run precedent est remplace, jamais suivi ni monte" {
  printf 'HUMAN FILE\n' > "$TMP_BASE/human-file"
  touch -d '2000-01-01' "$TMP_BASE/human-file"
  ln -sf "$TMP_BASE/human-file" "$POD_DIR/fleet.feed"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ ! -L "$POD_DIR/fleet.feed" && -f "$POD_DIR/fleet.feed" ]]
  [[ "$(cat "$TMP_BASE/human-file")" == "HUMAN FILE" ]]
  [[ "$(stat -c %Y "$TMP_BASE/human-file")" == "$(date -d '2000-01-01' +%s)" ]]
  [[ "$output" != *"--ro-bind $TMP_BASE/human-file"* ]]
}

@test "feed: monte en LECTURE SEULE dans le home du pod" {
  export LCARS_POD_HOME="/home/.pod"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"--ro-bind $POD_DIR/fleet.feed /home/.pod/fleet.feed"* ]]
}

@test "feed: le ro-bind vient APRES le bind du pod_dir (sinon il est recouvert)" {
  export LCARS_POD_HOME="/home/.pod"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  dir_bind="${output%%--ro-bind $POD_DIR/fleet.feed*}"
  [[ "$dir_bind" == *"--bind $POD_DIR /home/.pod"* ]]
}

@test "feed: un pod dont le cwd RE-MONTE le pod_dir le voit RO sous SES DEUX chemins" {
  # L'arch : /home/.pod et /home/<projet> sont la meme source. Un seul monte RO laisserait
  # l'autre ecrivable, ce qui revient a n'en monter aucun.
  export LCARS_POD_HOME="/home/.pod"
  export LCARS_POD_CWD="/home/chifoumi"
  export LCARS_POD_CWD_SRC="$POD_DIR"
  run "$SCRIPT" architect pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"--ro-bind $POD_DIR/fleet.feed /home/.pod/fleet.feed"* ]]
  [[ "$output" == *"--ro-bind $POD_DIR/fleet.feed /home/chifoumi/fleet.feed"* ]]
}

@test "workspace: monte depuis A COTE du pod_dir sur un cwd hors du home du pod" {
  # Le workspace vit dans <pods>/.workspaces/ et se monte sur le tmpfs /home : aucun point de
  # montage n'est cree DANS le pod_dir, ou le pod pourrait planter un lien qui detourne le montage.
  WS="$TMP_BASE/.workspaces/pod-engineer-test"; mkdir -p "$WS"
  export LCARS_POD_HOME="/home/.pod"
  export LCARS_POD_CWD="/home/.workspace"
  export LCARS_POD_CWD_SRC="$WS"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"--bind $WS /home/.workspace"* ]]
  [[ "$output" != *"/home/.pod/workspace"* ]]
}

@test "feed: un pod dont le cwd est un CLONE ne recoit que le montage du home" {
  # Le producteur travaille dans un clone : il n'y a pas de feed a cet endroit-la, et en binder un
  # y planterait un fichier que le depot ne connait pas.
  export LCARS_POD_HOME="/home/.pod"
  export LCARS_POD_CWD="/home/projet"
  export LCARS_POD_CWD_SRC="$POD_DIR/projet"; mkdir -p "$LCARS_POD_CWD_SRC"
  run "$SCRIPT" engineer pod-1 "$POD_DIR" /bin/true
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"--ro-bind $POD_DIR/fleet.feed /home/.pod/fleet.feed"* ]]
  [[ "$output" != *"/home/projet/fleet.feed"* ]]
}
