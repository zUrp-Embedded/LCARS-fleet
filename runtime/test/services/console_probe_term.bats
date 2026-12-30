#!/usr/bin/env bats
# témoin de runtime/services/console.sh — le terminal des probes : un ttyd `--url-arg` sous l'humain,
# sur sa socket, dont la commande est la garde `console-probe.py` ; et la clé du siège de l'humain,
# créée PAR lui, publiée à côté de son deck
#
# ttyd, setpriv, install, chmod, chown, getent et id sont des doublures en tête de PATH qui
# journalisent leur ligne ; ssh-keygen est le vrai, derrière une doublure qui journalise son argv.

# ⚠ SC2030/SC2031 : chaque `@test` est un sous-shell, et c'est l'isolation voulue.
# shellcheck disable=SC2030,SC2031

load ../support/refute

setup() {
  SRC="$BATS_TEST_DIRNAME/../../services/console.sh"
  BINDIR="$BATS_TEST_TMPDIR/bin"; mkdir -p "$BINDIR"
  CALLS="$BATS_TEST_TMPDIR/calls"; : > "$CALLS"
  ROOT="$(mktemp -d /tmp/lcpt.XXXXXX)"
  HUMAN_HOME="$BATS_TEST_TMPDIR/home-bt"; mkdir -p "$HUMAN_HOME"
  GUARD="$BINDIR/console-probe.py"

  # Les processus de la doublure se notent ici, pour que le teardown les tue TOUS : aucun ne survit au
  # cas qui les a lancés.
  DOUBLE_PIDS="$BATS_TEST_TMPDIR/double.pids"; : > "$DOUBLE_PIDS"

  # Ce que la garde de lancement de console.sh doit distinguer, reglable socket par socket (le nom de
  # base, `probe-term.sock`, une ligne chacun) : une socket posée EN RETARD par un processus vivant
  # (secondes, toutes les sockets), un processus vivant qui ne pose JAMAIS la sienne, et un processus
  # qui MEURT avant de la poser.
  TTYD_SOCK_DELAY="$BATS_TEST_TMPDIR/ttyd.delay"; echo 0 > "$TTYD_SOCK_DELAY"
  TTYD_SANS_SOCK="$BATS_TEST_TMPDIR/ttyd.sans-sock"; : > "$TTYD_SANS_SOCK"
  TTYD_MEURT="$BATS_TEST_TMPDIR/ttyd.meurt"; : > "$TTYD_MEURT"

  # ttyd lie ET écoute sa socket, comme le vrai : la sonde d'idempotence se connecte.
  #
  # ⚠ AUCUN DÉLAI DE VIE : l'écouteur sert sa socket tant que le fichier est le sien (même inode), et
  # le teardown le tue. Avec un `sleep` fixe, un cas qui le dépasse (une CI chargée) retrouvait au
  # second passage une console MORTE, que console.sh relance à juste titre — et le témoin
  # d'idempotence rougissait sur un défaut de la doublure, pas du produit.
  #
  # Le retard (3e argument) précède le bind : c'est un ttyd lent à démarrer, pas un ttyd mort.
  cat > "$BINDIR/ttyd-listener.py" <<'EOF'
import os, socket, sys, time
path, pids, delay = sys.argv[1], sys.argv[2], float(sys.argv[3])
with open(pids, "a") as f:
    f.write("%d\n" % os.getpid())
time.sleep(delay)
s = socket.socket(socket.AF_UNIX)
s.bind(path)
s.listen(8)
ino = os.stat(path).st_ino
s.settimeout(0.2)
while True:
    try:
        c, _ = s.accept()
        c.close()
    except socket.timeout:
        pass
    try:
        if os.stat(path).st_ino != ino:
            break
    except FileNotFoundError:
        break
EOF
  cat > "$BINDIR/ttyd" <<EOF
#!/usr/bin/env bash
echo "ttyd \$*" >> "$CALLS"
echo "\$\$" >> "$DOUBLE_PIDS"
sock=""; prev=""
for a in "\$@"; do [[ "\$prev" == "-i" ]] && sock="\$a"; prev="\$a"; done
grep -qxF -- "\${sock##*/}" "$TTYD_MEURT" && exit 1
if [[ -n "\$sock" ]] && ! grep -qxF -- "\${sock##*/}" "$TTYD_SANS_SOCK"; then
  # aucune attente ici : comme le vrai ttyd, la socket arrive quand elle arrive, et c'est console.sh
  # qui l'attend
  setsid python3 "$BINDIR/ttyd-listener.py" "\$sock" "$DOUBLE_PIDS" "\$(cat "$TTYD_SOCK_DELAY")" \
    </dev/null >/dev/null 2>&1 3>&- &
fi
# le processus « ttyd » lui-même, sous le pid noté plus haut : console.sh le veut vivant après son
# lancement. Son argv porte le répertoire de la doublure, que le teardown vérifie avant de tuer.
#
# ⚠ AUCUN DÉLAI DE VIE, ET LES DESCRIPTEURS LÂCHÉS : il vit jusqu'au teardown, qui le tue. Un
# \`sleep\` fixe faisait dépendre le verdict de la garde \`kill -0\` d'une durée que la charge du runner
# décidait. Et il hérite de la sortie de console.sh, donc du tuyau de \`run\` : sans les redirections,
# \`run\` attendrait sa mort, c'est-à-dire le teardown, qui ne vient qu'après.
exec python3 -c 'import signal; signal.pause()' "$BINDIR/ttyd" </dev/null >/dev/null 2>&1 3>&-
EOF
  cat > "$BINDIR/setpriv" <<EOF
#!/usr/bin/env bash
echo "setpriv \$*" >> "$CALLS"
while [[ \$# -gt 0 && "\$1" != "--" ]]; do shift; done
shift || true
exec "\$@"
EOF
  # install : -d crée le répertoire ; sinon il COPIE, comme le vrai (la publication de la clé publique).
  cat > "$BINDIR/install" <<EOF
#!/usr/bin/env bash
echo "install \$*" >> "$CALLS"
args=("\$@"); dst="\${args[-1]}"
if [[ " \$* " == *" -d "* ]]; then mkdir -p "\$dst"; else cp "\${args[-2]}" "\$dst"; fi
EOF
  cat > "$BINDIR/ssh-keygen" <<EOF
#!/usr/bin/env bash
echo "ssh-keygen \$*" >> "$CALLS"
exec "$(command -v ssh-keygen)" "\$@"
EOF
  for c in chmod chown; do printf '#!/usr/bin/env bash\necho "%s $*" >> "%s"\n' "$c" "$CALLS" > "$BINDIR/$c"; done
  cat > "$BINDIR/getent" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "passwd bt")           echo "bt:x:1000:1000::$HUMAN_HOME:/bin/bash" ;;
  "group lcars-console") echo "lcars-console:x:2001:" ;;
  *) exit 2 ;;
esac
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' > "$BINDIR/id"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$GUARD"
  chmod 0755 "$BINDIR"/*
  export PATH="$BINDIR:$PATH"
  export LCARS_CONSOLE_SOCK_ROOT="$ROOT/console"
  export LCARS_CONSOLE_POD="$BATS_TEST_TMPDIR/pas-de-console-de-pod"
  export LCARS_CONSOLE_PROBE="$GUARD"
}

teardown() {
  kill_doubles "$DOUBLE_PIDS"
  [[ -n "${ROOT:-}" && "$ROOT" == /tmp/lcpt.* ]] && rm -rf "$ROOT"
}

# Tue les processus que la doublure a notés, puis vérifie qu'aucun ne survit au cas. Un pid n'est
# tué que si son argv porte encore le répertoire de la doublure : un pid recyclé n'est pas à nous.
double_vivant() { # <pid> <répertoire de la doublure>
  local argv
  argv="$(tr '\0' ' ' 2>/dev/null < "/proc/$1/cmdline")" || return 1
  [[ "$argv" == *"$2/"* ]]
}
kill_doubles() { # <fichier des pids>
  local pid survivants
  [[ -s "$1" ]] || return 0
  while read -r pid; do double_vivant "$pid" "$BINDIR" && { kill "$pid" 2>/dev/null || true; }; done < "$1"
  for _ in $(seq 50); do
    survivants=""
    while read -r pid; do double_vivant "$pid" "$BINDIR" && survivants+=" $pid"; done < "$1"
    [[ -z "$survivants" ]] && return 0
    sleep 0.1
  done
  echo "doublure : des processus survivent au cas :$survivants" >&2
  return 1
}

probe_ttyd() { grep -- "^ttyd .*probe-term.sock" "$CALLS" | head -1; }

# L'horloge des cas qui mesurent un temps : microsecondes, quel que soit le séparateur de la locale.
now_us() { local t="${EPOCHREALTIME//[!0-9]/}"; echo "$(( 10#$t ))"; }
ms_since() { echo "$(( ($(now_us) - $1) / 1000 ))"; }

# La borne que console.sh se donne pour attendre une socket, lue dans console.sh.
borne_s() { sed -n 's/^CONSOLE_SOCK_WAIT_S=\([0-9][0-9]*\)$/\1/p' "$SRC"; }

@test "le ttyd des probes : --url-arg, sur probe-term.sock de l'humain, l'en-tête d'identité exigé, aucun port, la garde pour commande" {
  run bash "$SRC" --human bt
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local line; line="$(probe_ttyd)"
  [ -n "$line" ] || { cat "$CALLS"; return 1; }
  [[ "$line" == *"--writable --url-arg -i $LCARS_CONSOLE_SOCK_ROOT/bt/probe-term.sock -H X-LCARS-Human "* ]]
  [[ "$line" == *" $GUARD" ]]
  refute grep -qE "^ttyd .* -p( |$)" "$CALLS"
  # la console de l'humain est toujours là, sur sa socket
  grep -q -- "^ttyd .*-i $LCARS_CONSOLE_SOCK_ROOT/bt/console.sock" "$CALLS"
}

@test "le ttyd des probes tourne SOUS l'humain, et reçoit la racine des sockets où la garde lit la liste" {
  run bash "$SRC" --human bt
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local launch; launch="$(grep -- "^setpriv .* ttyd .*probe-term.sock" "$CALLS")"
  [[ "$launch" == "setpriv --reuid bt --regid 1000 --init-groups -- env "* ]]
  [[ "$launch" == *" HOME=$HUMAN_HOME "* ]]
  [[ "$launch" == *" LCARS_CONSOLE_SOCK_ROOT=$LCARS_CONSOLE_SOCK_ROOT ttyd "* ]]
  refute grep -qE "^setpriv .*--reuid (root|0)( |$)" "$CALLS"
}

@test "la clé du siège : créée PAR l'humain dans son home, la privée en 0600 et dans aucun argv, la publique publiée à côté de son deck" {
  run bash "$SRC" --human bt
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local key="$HUMAN_HOME/.lcars/probe-ssh/id_ed25519"
  [ "$(stat -c '%a' "$key")" = "600" ]
  [ "$(stat -c '%a' "$HUMAN_HOME/.lcars/probe-ssh")" = "700" ]
  grep -q -- "^setpriv --reuid bt --regid 1000 --init-groups -- ssh-keygen -q -t ed25519 -N  -C lcars-seat:bt@" "$CALLS"
  grep -q -- "^ssh-keygen .* -f $key$" "$CALLS"
  cmp -s "$key.pub" "$LCARS_CONSOLE_SOCK_ROOT/bt/probe-ssh.pub"
  grep -q -- "^setpriv --reuid bt --regid 1000 --init-groups -- install -m 0640 $key.pub $LCARS_CONSOLE_SOCK_ROOT/bt/probe-ssh.pub$" "$CALLS"
  # rien de la partie privée sur la sortie, ni dans une ligne de commande journalisée
  local b64; b64="$(sed -n '2p' "$key")"
  [ -n "$b64" ]
  [[ "$output" != *"$b64"* ]]
  refute grep -qF -- "$b64" "$CALLS"
}

@test "rejoué, il garde la clé — les probes qui la portent restent joignables — et ne relance pas un ttyd vivant" {
  run bash "$SRC" --human bt
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local key="$HUMAN_HOME/.lcars/probe-ssh/id_ed25519" avant
  avant="$(sha256sum "$key")"
  : > "$CALLS"
  run bash "$SRC" --human bt
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(sha256sum "$key")" = "$avant" ]
  refute grep -q "^ssh-keygen" "$CALLS"
  [ -z "$(probe_ttyd)" ]
  # la publique est republiée (le répertoire de socket est un tmpfs)
  grep -q -- "install -m 0640 $key.pub $LCARS_CONSOLE_SOCK_ROOT/bt/probe-ssh.pub$" "$CALLS"
}

@test "sans la garde, pas de terminal des probes — ni ttyd, ni clé créée — et la console de l'humain démarre quand même" {
  export LCARS_CONSOLE_PROBE="$BATS_TEST_TMPDIR/absente.py"
  run bash "$SRC" --human bt
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"terminal des probes indisponible pour bt"* ]]
  [ -z "$(probe_ttyd)" ]
  refute grep -q "^ssh-keygen" "$CALLS"
  grep -q -- "^ttyd .*console.sock" "$CALLS"
}

@test "une socket LENTE, processus vivant : la console et le terminal des probes sont dits vivants, sortie 0" {
  # 1,5 s : nettement au-delà des 0,4 s où console.sh jugeait autrefois, une fois pour toutes
  echo 1.5 > "$TTYD_SOCK_DELAY"
  local t0 ms
  t0="$(now_us)"
  run bash "$SRC" --human bt
  ms="$(ms_since "$t0")"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"console de bt vivante"* ]]
  [[ "$output" == *"terminal des probes de bt sur $LCARS_CONSOLE_SOCK_ROOT/bt/probe-term.sock"* ]] \
    || { echo "$output"; return 1; }
  [[ "$output" != *"AUCUNE socket"* ]]
  # le retard a bien eu lieu, deux fois (la console de l'humain, puis le terminal des probes)
  [ "$ms" -ge 3000 ]
}

@test "le terminal des probes sans socket : dit injoignable après la borne, en un temps borné, et la sortie reste 0" {
  echo probe-term.sock > "$TTYD_SANS_SOCK"
  local borne t0 ms
  borne="$(borne_s)"
  [ -n "$borne" ]
  [ "$borne" -le 10 ]
  t0="$(now_us)"
  run bash "$SRC" --human bt
  ms="$(ms_since "$t0")"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"AUCUNE socket en $LCARS_CONSOLE_SOCK_ROOT/bt/probe-term.sock apres $borne s — injoignable"* ]] \
    || { echo "$output"; return 1; }
  [ "$ms" -ge "$(( borne * 1000 ))" ] || { echo "rendu en $ms ms, avant la borne de $borne s" >&2; return 1; }
  [ "$ms" -lt "$(( borne * 1000 + 3000 ))" ] || { echo "rendu en $ms ms, borne de $borne s" >&2; return 1; }
}

@test "le terminal des probes MORT au démarrage : dit, sans attendre la borne, et la sortie reste 0" {
  echo probe-term.sock > "$TTYD_MEURT"
  local borne t0 ms
  borne="$(borne_s)"
  [ -n "$borne" ]
  t0="$(now_us)"
  run bash "$SRC" --human bt
  ms="$(ms_since "$t0")"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"terminal des probes de bt MORT au demarrage"* ]] || { echo "$output"; return 1; }
  [ "$ms" -lt "$(( borne * 1000 / 2 ))" ] || { echo "rendu en $ms ms, borne de $borne s" >&2; return 1; }
}
