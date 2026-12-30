#!/usr/bin/env bats
# témoins de probe/superviseur/probe_superviseur_pose.sh — le geste qui pose le superviseur d'une probe,
# l'unité, le sudo, la configuration et la déclaration mDNS qu'il écrit
#
# La pose se joue sous une racine factice ($LCARS_PROBE_ROOT), avec des doublures des commandes
# privilégiées : les portes refusent root, et un témoin ne crée pas de compte sur la machine qui le
# joue. La racine porte déjà l'agent (le compte et le groupe `lcars-agent` que probe_pose.sh crée) :
# le superviseur se pose après lui. Ce que systemd et avahi font de ces fichiers est le protocole sur
# machine réelle (probe/protocole.md, section du superviseur) ; ici, ils sont lus.

load ../support/refute

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  POSE="$REPO/probe/superviseur/probe_superviseur_pose.sh"
  export R="$BATS_TEST_TMPDIR/r" CALLS="$BATS_TEST_TMPDIR/calls"
  DOUBLES="$BATS_TEST_TMPDIR/doubles"
  mkdir -p "$R/etc" "$DOUBLES"
  printf 'lcars-agent:x:1500:1500::/home/lcars-agent:/bin/bash\n' > "$R/etc/passwd"
  printf 'lcars-agent:x:1500:\n' > "$R/etc/group"
  : > "$CALLS"
  cat > "$DOUBLES/getent" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  passwd) grep -m1 "^$2:" "$LCARS_PROBE_ROOT/etc/passwd" ;;
  group) grep -m1 "^$2:" "$LCARS_PROBE_ROOT/etc/group" ;;
  *) exit 2 ;;
esac || exit 2
EOF
  cat > "$DOUBLES/useradd" <<'EOF'
#!/usr/bin/env bash
echo "useradd $*" >> "$CALLS"
nom="${*: -1}"
printf '%s:x:990:990::/var/lib/lcars-probe:/usr/sbin/nologin\n' "$nom" >> "$LCARS_PROBE_ROOT/etc/passwd"
printf '%s:x:990:\n' "$nom" >> "$LCARS_PROBE_ROOT/etc/group"
EOF
  for c in chown systemctl; do
    printf '#!/usr/bin/env bash\necho "%s $*" >> "$CALLS"\n' "$c" > "$DOUBLES/$c"
  done
  printf '#!/usr/bin/env bash\necho "visudo $*" >> "$CALLS"\n[[ "${VISUDO_REFUSE:-0}" != 1 ]]\n' > "$DOUBLES/visudo"
  chmod +x "$DOUBLES"/*
  export PATH="$DOUBLES:$PATH" LCARS_PROBE_ROOT="$R"
  UNIT_FILE="$R/etc/systemd/system/lcars-probe.service"
}

# l'état de la racine factice : chaque chemin, son mode, et le contenu de chaque fichier
etat() {
  ( cd "$R" && find . -printf '%p %m %y\n' | LC_ALL=C sort && find . -type f -exec sha256sum {} + | LC_ALL=C sort )
}

# ─── idempotence ───────────────────────────────────────────────────────────────────────────────────

@test "pose rejouée : même état (chemins, modes, sha256), un seul compte, rien relancé la seconde fois" {
  run bash "$POSE" essai
  [ "$status" -eq 0 ]
  premier="$(etat)"
  : > "$CALLS"
  run bash "$POSE" essai
  [ "$status" -eq 0 ]
  [ "$(etat)" = "$premier" ]
  [[ "$output" == *"compte lcars-probe : déjà là"* ]]
  printf '%s\n' "$output" | refute_out '^probe_superviseur_pose: posé : '
  refute grep -q '^useradd ' "$CALLS"
  [ "$(grep -c '^lcars-probe:' "$R/etc/passwd")" -eq 1 ]
  # rejouée sans changement : `start` (qui ne fait rien sur une unité active), ni restart ni reload
  [ "$(grep '^systemctl ' "$CALLS")" = "$(printf 'systemctl enable lcars-probe.service\nsystemctl start lcars-probe.service')" ]
}

@test "pose : la première fois, l'unité est rechargée, activée, démarrée ; l'agent n'est jamais touché" {
  run bash "$POSE" essai
  [ "$status" -eq 0 ]
  [ "$(grep '^systemctl ' "$CALLS")" = "$(printf 'systemctl daemon-reload\nsystemctl enable lcars-probe.service\nsystemctl restart lcars-probe.service')" ]
  refute grep -q 'lcars-agent.service' "$CALLS"
  [ "$(grep -c '^useradd ' "$CALLS")" -eq 1 ]
  grep -qx 'useradd --system --user-group --no-create-home --home-dir /var/lib/lcars-probe --shell /usr/sbin/nologin lcars-probe' "$CALLS"
  cmp <(bash "$POSE" --unit essai) "$UNIT_FILE"
}

@test "pose : une unité changée (un autre nom) est relancée, le superviseur seul" {
  bash "$POSE" essai >/dev/null
  : > "$CALLS"
  run bash "$POSE" autre
  [ "$status" -eq 0 ]
  grep -qx 'systemctl restart lcars-probe.service' "$CALLS"
  grep -qx 'systemctl daemon-reload' "$CALLS"
  refute grep -q 'lcars-agent' "$CALLS"
  cmp <(bash "$POSE" --unit autre) "$UNIT_FILE"
}

@test "refus : sans l'agent posé (pas de groupe lcars-agent), rien n'est posé" {
  : > "$R/etc/group"
  run bash "$POSE" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"pose d'abord l'agent"* ]]
  [ ! -s "$CALLS" ]
  [ ! -e "$R/etc/sudoers.d" ]
  [ ! -e "$R/var" ]
}

@test "refus : un nom hors de [a-z0-9-]{1,32}, ou ni root ni racine factice : rien n'est posé" {
  for nom in "" "Essai" "a_b" "../x" "$(printf 'a%.0s' {1..33})"; do
    run bash "$POSE" "$nom"
    [ "$status" -eq 1 ]
  done
  [ "$(id -u)" -ne 0 ]
  LCARS_PROBE_ROOT="" run bash "$POSE" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"en root"* ]]
  [ ! -s "$CALLS" ]
  [ ! -e "$R/etc/sudoers.d" ]
}

# ─── le sudo, la configuration, la mesure ──────────────────────────────────────────────────────────

@test "sudo : start, stop, restart de l'agent et probe_update.sh <nom>, rien d'autre ; validé, 0440 root" {
  run bash "$POSE" essai
  [ "$status" -eq 0 ]
  f="$R/etc/sudoers.d/lcars-probe"
  [ "$(wc -l < "$f")" -eq 1 ]
  [ "$(cat "$f")" = "lcars-probe ALL=(root) NOPASSWD: /usr/bin/systemctl start lcars-agent.service, /usr/bin/systemctl stop lcars-agent.service, /usr/bin/systemctl restart lcars-agent.service, $REPO/probe/superviseur/probe_update.sh essai" ]
  [ "$(stat -c %a "$f")" = 440 ]
  grep -qE '^visudo -cf ' "$CALLS"
  grep -qxF "chown root:root -- $f" "$CALLS"
  # le superviseur lance les mêmes chemins que ceux que le sudoers permet
  grep -qx 'SYSTEMCTL = "/usr/bin/systemctl"' "$REPO/probe/superviseur/superviseur.py"
  [ -x "$REPO/probe/superviseur/probe_update.sh" ]
}

@test "sudo : une ligne que visudo refuse n'est pas posée, et la pose s'arrête avant l'unité" {
  export VISUDO_REFUSE=1
  run bash "$POSE" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"visudo refuse"* ]]
  [ ! -e "$R/etc/sudoers.d/lcars-probe" ]
  [ ! -e "$UNIT_FILE" ]
  refute grep -q '^systemctl ' "$CALLS"
}

@test "configuration : créée vide en 0640 root:lcars-probe ; une configuration et un jeton posés à la main sont gardés" {
  run bash "$POSE" essai
  [ "$status" -eq 0 ]
  conf="$R/etc/lcars-probe/superviseur.json"
  [ "$(cat "$conf")" = '{"deck": "", "fleet": ""}' ]
  [ "$(stat -c %a "$conf")" = 640 ]
  [ "$(stat -c %a "$R/etc/lcars-probe")" = 750 ]
  grep -qxF "chown root:lcars-probe -- $conf" "$CALLS"
  [[ "$output" == *"jeton à poser"* ]]
  printf '{"deck": "http://siege:10000", "fleet": "capitaine"}\n' > "$conf"
  printf 'f00df00d\n' > "$R/etc/lcars-probe/token"
  avant="$(sha256sum "$conf" "$R/etc/lcars-probe/token")"
  run bash "$POSE" essai
  [ "$status" -eq 0 ]
  [ "$(sha256sum "$conf" "$R/etc/lcars-probe/token")" = "$avant" ]
  [[ "$output" == *"configuration : déjà là (non touchée)"* ]]
  printf '%s\n' "$output" | refute_out 'jeton à poser'
}

@test "mesure : le répertoire appartient au superviseur, son groupe est celui de l'agent, 2770" {
  run bash "$POSE" essai
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$R/var/lib/lcars-probe/mesure")" = 2770 ]
  grep -qxF "chown lcars-probe:lcars-agent -- $R/var/lib/lcars-probe/mesure" "$CALLS"
  [ "$(stat -c %a "$R/var/lib/lcars-probe")" = 755 ]
}

@test "courrier : le répertoire appartient au superviseur, son groupe est celui de l'agent, 2770 — le veilleur de l'agent y écrit, le superviseur le lit" {
  run bash "$POSE" essai
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$R/var/lib/lcars-probe/courrier")" = 2770 ]
  grep -qxF "chown lcars-probe:lcars-agent -- $R/var/lib/lcars-probe/courrier" "$CALLS"
}

@test "syncthing : l'échange avec le Syncthing de l'agent appartient au superviseur, son groupe est celui de l'agent, 2770 — chacun y écrit ce que l'autre lit" {
  run bash "$POSE" essai
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$R/var/lib/lcars-probe/syncthing")" = 2770 ]
  grep -qxF "chown lcars-probe:lcars-agent -- $R/var/lib/lcars-probe/syncthing" "$CALLS"
}

@test "outils : la socket et les environnements au groupe de l'agent (2750, 2770), les miroirs au superviseur seul (0755)" {
  run bash "$POSE" essai
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$R/var/lib/lcars-probe/outils")" = 2750 ]
  grep -qxF "chown lcars-probe:lcars-agent -- $R/var/lib/lcars-probe/outils" "$CALLS"
  [ "$(stat -c %a "$R/var/lib/lcars-probe/miroirs")" = 755 ]
  grep -qxF "chown lcars-probe:lcars-probe -- $R/var/lib/lcars-probe/miroirs" "$CALLS"
  [ "$(stat -c %a "$R/var/lib/lcars-probe/environnements")" = 2770 ]
  grep -qxF "chown lcars-probe:lcars-agent -- $R/var/lib/lcars-probe/environnements" "$CALLS"
  # les chemins que la pose crée sont ceux que le superviseur lit
  for c in 'OUTILS_DIR = "/var/lib/lcars-probe/outils"' 'MIROIRS_DIR = "/var/lib/lcars-probe/miroirs"' \
    'ENVS_DIR = "/var/lib/lcars-probe/environnements"'; do
    grep -qxF "$c" "$REPO/probe/superviseur/superviseur.py"
  done
}

# ─── mDNS ─────────────────────────────────────────────────────────────────────────────────────────

@test "mDNS : la déclaration posée publie _lcars-probe._tcp sur le port de l'unité, le nom dans le TXT" {
  run bash "$POSE" essai
  [ "$status" -eq 0 ]
  f="$R/etc/avahi/services/lcars-probe.service"
  cmp <(bash "$POSE" --avahi essai) "$f"
  [ "$(stat -c %a "$f")" = 644 ]
  grep -qx '    <type>_lcars-probe._tcp</type>' "$f"
  grep -qx '    <txt-record>name=essai</txt-record>' "$f"
  port="$(sed -n 's|^    <port>\([0-9]*\)</port>$|\1|p' "$f")"
  [ -n "$port" ]
  grep -qE "^ExecStart=.* run essai --port $port\$" "$UNIT_FILE"
}

# ─── l'unité rendue : il ne pèse rien ──────────────────────────────────────────────────────────────

@test "unité : priorité basse — Nice positif, E/S en classe idle ; l'inverse de l'agent" {
  run bash "$POSE" --unit essai
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qE '^Nice=\+?[1-9][0-9]*$'
  printf '%s\n' "$output" | grep -qx 'IOSchedulingClass=idle'
  printf '%s\n' "$output" | grep -qx 'MemorySwapMax=0'
  # l'agent, lui, garde sa priorité normale (B) : son unité n'a ni l'un ni l'autre
  bash "$REPO/probe/bin/probe_pose.sh" --unit essai | refute_out '^(Nice|IOSchedulingClass)='
}

@test "unité : le superviseur sous son compte, jamais celui de l'agent ni root, avec le nom et le port" {
  run bash "$POSE" --unit essai
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\nUser=lcars-probe\nGroup=lcars-probe\n'* ]]
  printf '%s\n' "$output" | refute_out '^User=(root|lcars-agent)$'
  [[ "$output" == *$'\nExecStart=/usr/bin/python3 -I -B '"$REPO"$'/probe/superviseur/superviseur.py run essai --port 10090\n'* ]]
  [[ "$output" == *$'\nRestart=always\n'* ]]
  [[ "$output" == *$'\nWantedBy=multi-user.target'* ]]
}

@test "unité : SupplementaryGroups=video seulement quand le groupe existe (vcgencmd sur le Pi)" {
  run bash "$POSE" --unit essai
  printf '%s\n' "$output" | refute_out '^SupplementaryGroups='
  printf 'video:x:44:\n' >> "$R/etc/group"
  run bash "$POSE" --unit essai
  [[ "$output" == *$'\nSupplementaryGroups=video\n'* ]]
}

# ─── le rôle master et son dépôt (#586) ; ce que la pose ne crée plus (#571) ───────────────────────

@test "master : le rôle et la connaissance du master au groupe de l'agent (2770), le dépôt 2775 — le superviseur y écrit, l'agent y fait le ménage" {
  run bash "$POSE" essai
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$R/var/lib/lcars-probe/master")" = 2770 ]
  grep -qxF "chown lcars-probe:lcars-agent -- $R/var/lib/lcars-probe/master" "$CALLS"
  [ "$(stat -c %a "$R/var/lib/lcars-probe/depot")" = 2775 ]
  grep -qxF "chown lcars-probe:lcars-agent -- $R/var/lib/lcars-probe/depot" "$CALLS"
}

@test "retirés : ni partage, ni file des dépôts ; l'annonce ne porte que name et path ; --annonce n'existe plus" {
  run bash "$POSE" essai
  [ "$status" -eq 0 ]
  for d in partage depots; do [ ! -e "$R/var/lib/lcars-probe/$d" ]; done
  refute grep -qE 'lcars-probe/(partage|depots)' "$CALLS"
  f="$R/etc/avahi/services/lcars-probe.service"
  [ "$(grep -c '<txt-record>' "$f")" -eq 2 ]
  refute grep -q 'role=' "$f"
  : > "$CALLS"
  run bash "$POSE" --annonce essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"usage"* ]]
  [ ! -s "$CALLS" ]
}

# ─── la garde de mesure, et la relance que l'ordre update demande ──────────────────────────────────

MESURE_JSON='{"depuis": "2026-11-24T10:00:00+0100", "raison": "als point 11"}'
MESURE_LIGNE='mesure en cours (depuis 2026-11-24T10:00:00+0100, raison : als point 11)'

@test "mesure déclarée : la pose qui relancerait le superviseur (son unité changée) sort en échec sur la ligne qui la nomme, et ne touche à rien" {
  bash "$POSE" essai >/dev/null
  printf '%s\n' "$MESURE_JSON" > "$R/var/lib/lcars-probe/mesure/en-cours"
  avant="$(etat)"
  : > "$CALLS"
  run bash "$POSE" autre
  [ "$status" -eq 1 ]
  [[ "$output" == *"ÉCHEC — $MESURE_LIGNE"* ]]
  [ "$(etat)" = "$avant" ]
  [ ! -s "$CALLS" ]
  # ni rejouée telle quelle, ni dans les deux formes que joue update
  for relance in "" differee toujours; do
    LCARS_PROBE_RELANCE="$relance" run bash "$POSE" essai
    [ "$status" -eq 1 ]
    [[ "$output" == *"$MESURE_LIGNE"* ]]
  done
  [ "$(etat)" = "$avant" ]
  [ ! -s "$CALLS" ]
}

@test "mesure déclarée : un fichier illisible (ou un lien pendant) la déclare encore" {
  bash "$POSE" essai >/dev/null
  ln -s "$R/nulle-part" "$R/var/lib/lcars-probe/mesure/en-cours"
  : > "$CALLS"
  run bash "$POSE" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"mesure en cours (depuis ?, raison : non dite)"* ]]
  [ ! -s "$CALLS" ]
}

@test "sans mesure : la mesure levée (le fichier retiré), la pose passe ; un répertoire de mesure vide ne refuse rien" {
  bash "$POSE" essai >/dev/null
  printf '%s\n' "$MESURE_JSON" > "$R/var/lib/lcars-probe/mesure/en-cours"
  run bash "$POSE" autre
  [ "$status" -eq 1 ]
  rm "$R/var/lib/lcars-probe/mesure/en-cours"
  : > "$CALLS"
  run bash "$POSE" autre
  [ "$status" -eq 0 ]
  grep -qx 'systemctl restart lcars-probe.service' "$CALLS"
}

@test "LCARS_PROBE_RELANCE=differee (update joué par le superviseur) : l'unité changée est rechargée, le superviseur jamais relancé" {
  bash "$POSE" essai >/dev/null
  : > "$CALLS"
  LCARS_PROBE_RELANCE=differee run bash "$POSE" autre
  [ "$status" -eq 0 ]
  [ "$(grep '^systemctl ' "$CALLS")" = "$(printf 'systemctl daemon-reload\nsystemctl enable lcars-probe.service\nsystemctl start lcars-probe.service')" ]
  [[ "$output" == *"relance différée"* ]]
  cmp <(bash "$POSE" --unit autre) "$UNIT_FILE"
  : > "$CALLS"
  LCARS_PROBE_RELANCE=differee run bash "$POSE" autre
  [ "$status" -eq 0 ]
  [ "$(grep '^systemctl ' "$CALLS")" = "$(printf 'systemctl enable lcars-probe.service\nsystemctl start lcars-probe.service')" ]
}

@test "LCARS_PROBE_RELANCE=toujours (update joué à la main) : le superviseur est relancé, son unité inchangée ; une valeur inconnue est refusée" {
  bash "$POSE" essai >/dev/null
  : > "$CALLS"
  LCARS_PROBE_RELANCE=toujours run bash "$POSE" essai
  [ "$status" -eq 0 ]
  [ "$(grep '^systemctl ' "$CALLS")" = "$(printf 'systemctl enable lcars-probe.service\nsystemctl restart lcars-probe.service')" ]
  : > "$CALLS"
  LCARS_PROBE_RELANCE=maintenant run bash "$POSE" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"LCARS_PROBE_RELANCE « maintenant » inconnue"* ]]
  [ ! -s "$CALLS" ]
}
