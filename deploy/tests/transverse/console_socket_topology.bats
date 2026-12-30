#!/usr/bin/env bats
# bats file_tags=integration
# bats tests for console.sh + console-landing.sh — le terminal n'a pas de port, une socket par humain

# shellcheck disable=SC2016

load ../refute
load ../support/compose

setup() {
  SRC="$BATS_TEST_DIRNAME/../../../runtime/services/console.sh"
  LANDING="$BATS_TEST_DIRNAME/../../../runtime/services/console-landing.sh"
  DOCKERFILE="$BATS_TEST_DIRNAME/../../docker/Dockerfile"
  BINDIR="$BATS_TEST_TMPDIR/bin"
  CALLS="$BATS_TEST_TMPDIR/calls"

  ROOT="$(mktemp -d /tmp/lct.XXXXXX)"

  mkdir -p "$BINDIR"
  : > "$CALLS"

  # ttyd creates its socket only when asked to -- the two cases are the two things this suite must
  # tell apart: a launcher that works, and a launcher whose process lives while nothing listens.
  TTYD_MAKES_SOCK="$BATS_TEST_TMPDIR/ttyd.makesock"
  echo 1 > "$TTYD_MAKES_SOCK"
  # Ce que la garde de lancement de console.sh doit distinguer, reglable socket par socket (le nom de
  # base, `console.sock`, `pod.sock`, une ligne chacun) : une socket posee EN RETARD par un processus
  # vivant (secondes, toutes les sockets), un processus vivant qui ne pose JAMAIS la sienne, et un
  # processus qui MEURT avant de la poser.
  TTYD_SOCK_DELAY="$BATS_TEST_TMPDIR/ttyd.delay"; echo 0 > "$TTYD_SOCK_DELAY"
  TTYD_SANS_SOCK="$BATS_TEST_TMPDIR/ttyd.sans-sock"; : > "$TTYD_SANS_SOCK"
  TTYD_MEURT="$BATS_TEST_TMPDIR/ttyd.meurt"; : > "$TTYD_MEURT"

  # Les processus de la doublure se notent ici, pour que le teardown les tue TOUS : aucun ne survit au
  # cas qui les a lances.
  DOUBLE_PIDS="$BATS_TEST_TMPDIR/double.pids"
  : > "$DOUBLE_PIDS"

  # BIND *ET* LISTEN, comme le vrai ttyd. Un `bind` seul cree bien un fichier de socket, mais toute
  # connexion dessus est REFUSEE — et c'est exactement ce que la sonde d'idempotence mesure. Une
  # doublure qui ne fait que binder rendrait « morte » une console que le vrai ttyd sert.
  #
  # ⚠ AUCUN DELAI DE VIE : l'ecouteur sert sa socket tant que le fichier est le sien (meme inode), et
  # le teardown le tue. Avec un `sleep` fixe, un cas qui le depasse (une CI chargee) retrouvait au
  # second passage une console MORTE, que console.sh relance a juste titre — et le temoin
  # d'idempotence rougissait sur un defaut de la doublure, pas du produit.
  #
  # Le retard (3e argument) precede le bind : c'est un ttyd lent a demarrer, pas un ttyd mort.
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
if [[ "\$(cat "$TTYD_MAKES_SOCK")" == "1" && -n "\$sock" ]] && ! grep -qxF -- "\${sock##*/}" "$TTYD_SANS_SOCK"; then
  # The real ttyd binds an AF_UNIX socket at the path given to \`-i\`; a plain file would make the
  # script's \`-S\` guard pass on something that is not a socket, i.e. test the wrong property.
  # Le \`setsid\` + les redirections detachent l'ecouteur du tuyau de bats, qui attendrait sinon sa fin.
  # Aucune attente ici : comme le vrai ttyd, la socket arrive quand elle arrive, et c'est console.sh
  # qui l'attend.
  setsid python3 "$BINDIR/ttyd-listener.py" "\$sock" "$DOUBLE_PIDS" "\$(cat "$TTYD_SOCK_DELAY")" \
    </dev/null >/dev/null 2>&1 3>&- &
fi
# Le processus « ttyd » lui-meme, sous le pid note plus haut : console.sh le veut vivant apres son
# lancement. Son argv porte le repertoire de la doublure, que le teardown verifie avant de tuer.
#
# ⚠ AUCUN DELAI DE VIE, ET LES DESCRIPTEURS LACHES : il vit jusqu'au teardown, qui le tue. Un
# \`sleep\` fixe faisait dependre le verdict de la garde \`kill -0\` d'une duree que la charge du runner
# decidait. Et il herite de la sortie de console.sh, donc du tuyau de \`run\` : sans les redirections,
# \`run\` attendrait sa mort, c'est-a-dire le teardown, qui ne vient qu'apres.
exec python3 -c 'import signal; signal.pause()' "$BINDIR/ttyd" </dev/null >/dev/null 2>&1 3>&-
EOF

  cat > "$BINDIR/setpriv" <<EOF
#!/usr/bin/env bash
echo "setpriv \$*" >> "$CALLS"
while [[ \$# -gt 0 && "\$1" != "--" ]]; do shift; done
shift || true
exec "\$@"
EOF

  cat > "$BINDIR/install" <<EOF
#!/usr/bin/env bash
echo "install \$*" >> "$CALLS"
d=""; for a in "\$@"; do d="\$a"; done
mkdir -p "\$d"
EOF

  for c in chmod chown; do
    cat > "$BINDIR/$c" <<EOF
#!/usr/bin/env bash
echo "$c \$*" >> "$CALLS"
exit 0
EOF
  done

  cat > "$BINDIR/getent" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "passwd bt")            echo "bt:x:1000:1000::/tmp/bt-home:/bin/bash" ;;
  "group lcars-console")  echo "lcars-console:x:2001:" ;;
  "group fleet")          echo "fleet:x:2000:" ;;
  *) exit 2 ;;
esac
EOF

  printf '#!/usr/bin/env bash\nexit 0\n' > "$BINDIR/id"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$BINDIR/podsh"

  chmod 0755 "$BINDIR"/*

  mkdir -p /tmp/bt-home
  export PATH="$BINDIR:$PATH"
  export LCARS_CONSOLE_SOCK_ROOT="$ROOT/console"
  export LCARS_CONSOLE_POD="$BINDIR/podsh"
}

teardown() {
  kill_doubles "$DOUBLE_PIDS"
  [[ -n "${ROOT:-}" && "$ROOT" == /tmp/lct.* ]] && rm -rf "$ROOT"
}

# Tue les processus que la doublure a notes, puis verifie qu'aucun ne survit au cas. Un pid n'est
# tue que si son argv porte encore le repertoire de la doublure : un pid recycle n'est pas a nous.
double_vivant() { # <pid> <repertoire de la doublure>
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

run_console() {
  run bash "$SRC" --human bt
}

# L'horloge des cas qui mesurent un temps : microsecondes, quel que soit le separateur de la locale.
now_us() { local t="${EPOCHREALTIME//[!0-9]/}"; echo "$(( 10#$t ))"; }
ms_since() { echo "$(( ($(now_us) - $1) / 1000 ))"; }

# La borne que console.sh se donne pour attendre une socket, lue dans console.sh : un cas qui la
# recopierait passerait encore le jour ou elle change.
borne_s() { sed -n 's/^CONSOLE_SOCK_WAIT_S=\([0-9][0-9]*\)$/\1/p' "$SRC"; }

# The ttyd command line for a given socket name, or "" -- every assertion about the reachable
# surface reads THIS, never the script's source.
ttyd_line() {
  grep -- "^ttyd .*$1" "$CALLS" | head -1
}

@test "NEITHER ttyd carries -p — the terminal has no port at all" {
  run_console
  [ "$status" -eq 0 ]

  # Both launches must appear, or the assertion below passes by measuring nothing.
  [ -n "$(ttyd_line console.sock)" ]
  [ -n "$(ttyd_line pod.sock)" ]

  refute grep -qE "^ttyd .* -p( |$)" "$CALLS"
  refute grep -q -- "-i 0.0.0.0" "$CALLS"
}

@test "each ttyd listens on an AF_UNIX socket under the console root" {
  run_console
  [ "$status" -eq 0 ]

  [[ "$(ttyd_line console.sock)" == *"-i $LCARS_CONSOLE_SOCK_ROOT/bt/console.sock"* ]]
  [[ "$(ttyd_line pod.sock)"     == *"-i $LCARS_CONSOLE_SOCK_ROOT/bt/pod.sock"* ]]
}

@test "the per-human directory is asked for as 2710 <human>:lcars-console" {
  run_console
  [ "$status" -eq 0 ]

  grep -q -- "install -d -m 2710 -o bt -g lcars-console $LCARS_CONSOLE_SOCK_ROOT/bt" "$CALLS"
  # Re-affirmed after the fact: `install -d` does NOT re-apply the mode to an existing directory,
  # so a directory inherited from an earlier version would silently keep the old one.
  grep -q -- "chmod 2710 $LCARS_CONSOLE_SOCK_ROOT/bt" "$CALLS"
  grep -q -- "chown bt:lcars-console $LCARS_CONSOLE_SOCK_ROOT/bt" "$CALLS"
}

@test "ttyd is asked to refuse a request without the identity header" {
  run_console
  [ "$status" -eq 0 ]

  [[ "$(ttyd_line console.sock)" == *"-H X-LCARS-Human"* ]]
  [[ "$(ttyd_line pod.sock)"     == *"-H X-LCARS-Human"* ]]
}

@test "ttyd still runs AS the human, never as root" {
  # The socket is the new boundary, and it would be worth nothing if the shell behind it ran with
  # more rights than its owner. What is typed in the browser has exactly the human's rights.
  run_console
  [ "$status" -eq 0 ]

  grep -q -- "setpriv --reuid bt --regid 1000" "$CALLS"
  refute grep -qE "^setpriv .*--reuid (root|0)( |$)" "$CALLS"
}

@test "le gid primaire vient de passwd, pas du login — un groupe eponyme n'est pas supposé" {
  # bt a le gid 1000 et AUCUN groupe `bt` : la doublure `getent` refuse `group bt` (exit 2), comme
  # une vraie base ou le groupe n'existe pas.
  run_console
  [ "$status" -eq 0 ]

  refute grep -qE "^setpriv .*--regid bt( |$)" "$CALLS"
  # les DEUX consoles (humain et pod) passent par la meme identite — le second site avait ete
  # oublie une fois deja, il est nomme ici.
  [ "$(grep -c -- "setpriv --reuid bt --regid 1000" "$CALLS")" -ge 2 ]
}

@test "un humain dont le groupe primaire est NOMMÉ démarre quand même — la faute d'origine" {
  cat > "$BINDIR/getent" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "passwd lcars")         echo "lcars:x:1001:1003::/tmp/bt-home:/bin/bash" ;;
  "group lcars-console")  echo "lcars-console:x:2001:" ;;
  "group fleet")          echo "fleet:x:1003:" ;;
  *) exit 2 ;;
esac
EOF
  chmod 0755 "$BINDIR/getent"

  run bash "$SRC" --human lcars
  [ "$status" -eq 0 ]

  grep -q -- "setpriv --reuid lcars --regid 1003" "$CALLS"
  refute grep -q -- "--regid lcars" "$CALLS"
}

@test "a live process with NO socket is a FAILURE, not a running console" {
  echo 0 > "$TTYD_MAKES_SOCK"
  local borne t0 ms
  borne="$(borne_s)"
  # La borne existe, nommee, et elle tient sous les 10 s qu'on lui accorde : console.sh tourne a
  # l'entree du conteneur, ou sshd attend derriere lui.
  [ -n "$borne" ]
  [ "$borne" -le 10 ]

  t0="$(now_us)"
  run_console
  ms="$(ms_since "$t0")"

  [ "$status" -eq 1 ]
  [[ "$output" == *"AUCUNE socket en $LCARS_CONSOLE_SOCK_ROOT/bt/console.sock apres $borne s — injoignable"* ]] \
    || { echo "$output"; return 1; }
  # Le processus vit, rien n'arrete l'attente que la borne : le temps passe est la borne, et pas plus.
  [ "$ms" -ge "$(( borne * 1000 ))" ] || { echo "rendu en $ms ms, avant la borne de $borne s" >&2; return 1; }
  [ "$ms" -lt "$(( borne * 1000 + 3000 ))" ] || { echo "rendu en $ms ms, borne de $borne s" >&2; return 1; }
}

@test "une socket LENTE, processus vivant, est une console VIVANTE — le verdict n'est pas pris a un instant fixe" {
  # 1,5 s : nettement au-dela des 0,4 s ou console.sh jugeait autrefois, une fois pour toutes. Le
  # runner charge du rouge intermittent de « rejoue sur une console VIVANTE » faisait exactement ca.
  echo 1.5 > "$TTYD_SOCK_DELAY"
  local t0 ms
  t0="$(now_us)"
  run_console
  ms="$(ms_since "$t0")"

  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"console de bt vivante"* ]]
  # la console des pods est lente elle aussi, et attendue de meme
  [[ "$output" == *"consoles de pod de bt sur $LCARS_CONSOLE_SOCK_ROOT/bt/pod.sock"* ]]
  [[ "$output" != *"AUCUNE socket"* ]]
  # le retard a bien eu lieu : sans lui, ce cas ne mesurerait rien
  [ "$ms" -ge 1500 ]
}

@test "un ttyd MORT avant sa socket : sortie 1, « MORTE », sans attendre la borne" {
  echo console.sock > "$TTYD_MEURT"
  local borne t0 ms
  borne="$(borne_s)"
  [ -n "$borne" ]

  t0="$(now_us)"
  run_console
  ms="$(ms_since "$t0")"

  [ "$status" -eq 1 ]
  [[ "$output" == *"console de bt MORTE au demarrage"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"AUCUNE socket"* ]]
  # la mort arrete l'attente : on est loin de la borne
  [ "$ms" -lt "$(( borne * 1000 / 2 ))" ] || { echo "rendu en $ms ms, borne de $borne s" >&2; return 1; }
}

@test "les consoles de pod sans socket : dites injoignables apres la borne, et la sortie reste 0" {
  echo pod.sock > "$TTYD_SANS_SOCK"
  local borne t0 ms
  borne="$(borne_s)"
  [ -n "$borne" ]

  t0="$(now_us)"
  run_console
  ms="$(ms_since "$t0")"

  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"console de bt vivante"* ]]
  [[ "$output" == *"AUCUNE socket en $LCARS_CONSOLE_SOCK_ROOT/bt/pod.sock apres $borne s — injoignables"* ]] \
    || { echo "$output"; return 1; }
  [ "$ms" -lt "$(( borne * 1000 + 3000 ))" ]
}

@test "les consoles de pod MORTES au demarrage : dites, sans attendre la borne, et la sortie reste 0" {
  echo pod.sock > "$TTYD_MEURT"
  local borne t0 ms
  borne="$(borne_s)"
  [ -n "$borne" ]

  t0="$(now_us)"
  run_console
  ms="$(ms_since "$t0")"

  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"consoles de pod de bt MORTES au demarrage"* ]] || { echo "$output"; return 1; }
  [ "$ms" -lt "$(( borne * 1000 / 2 ))" ]
}

@test "--port is REFUSED, not ignored — an option that swallows a value it drops is worse than none" {
  run bash "$SRC" --human bt --port 21004
  [ "$status" -eq 1 ]
  [[ "$output" == *"n'a plus de port"* ]]
}

@test "console.sh refuses outright when the console group is missing" {
  # A socket landing in the wrong group is unreachable by the deck, and nothing downstream would say
  # so: the console would look launched and be dead. Fail here, loudly, or not at all.
  cat > "$BINDIR/getent" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "passwd bt") echo "bt:x:1000:1000::/tmp/bt-home:/bin/bash" ;;
  *) exit 2 ;;
esac
EOF
  chmod 0755 "$BINDIR/getent"

  run_console
  [ "$status" -ne 0 ]
  [[ "$output" == *"lcars-console"* ]]
  refute grep -q "^ttyd" "$CALLS"
}

ports_of() { # ports_of <compose> — les ports du conteneur publiés, le compose rendu avec les constantes de l'installeur, sans daemon
  env -i PATH="$PATH" HOME="$HOME" DOCKER_HOST="unix://$BATS_TEST_TMPDIR/aucun-daemon.sock" LCARS_STORE_PREFIX=temoin \
    docker compose --env-file "$BATS_TEST_DIRNAME/../../installer-constants.env" -f "$1" -p temoin config --format json \
    | jq -r '.services[].ports[]? | .target' | sort -u
}

@test "NOTHING of the per-human block space is published" {
  compose_requis
  local dir="$BATS_TEST_DIRNAME/../../docker" p
  for p in $(ports_of "$dir/docker-compose.yml"); do
    [ "$p" -lt 21000 ] || [ "$p" -gt 25999 ] \
      || { echo "docker-compose.yml publie $p, dans l'espace des blocs" >&2; return 1; }
  done
}

@test "l'instrument voit encore les publications qui restent" {
  compose_requis
  local dir="$BATS_TEST_DIRNAME/../../docker" pub
  pub="$(ports_of "$dir/docker-compose.yml")"
  [ -n "$pub" ]
  grep -qx "20999" <<< "$pub"   # la porte du conteneur
  grep -qx "22"    <<< "$pub"   # ssh, la porte d'admin
}

@test "the deck gains the console group and NOT fleet" {
  # DEUX GROUPES, ET LE SECOND EST VENU AVEC LA PORTE DE DEPOT : le deck relaie un fichier a la
  # socket que le service d'autorite ouvre sur SON groupe. Ce qui est epingle n'est pas le nombre,
  # c'est la LISTE — elle se compose de variables, et `fleet` n'y entre jamais : il porte la lecture
  # de l'install et les jetons de role.
  grep -q -- '--groups "$GROUPES"' "$LANDING"
  grep -q 'GROUPES="$CONSOLE_GROUP"' "$LANDING"
  grep -q 'GROUPES="$CONSOLE_GROUP,$DEPOSIT_GROUP"' "$LANDING"
  refute grep -qE -- '--groups .*fleet' "$LANDING"
  refute grep -qE 'GROUPES=.*fleet' "$LANDING"
  # ⚠ ET LE SECOND GROUPE NE TUE PAS LE DECK QUAND IL MANQUE : sans console le deck n'a plus de
  # metier, sans porte de depot il perd un onglet. Le premier `getent` sort, le second parle.
  grep -qE 'getent group "\$DEPOSIT_GROUP"' "$LANDING"
  grep -E '^[^#]*setpriv' "$LANDING" | refute_out '--init-groups'
}


humans_sh() { # humans_sh <passwd-file> <ignore> [--verbose]
  # Le 2e argument est mort — l'eligibilite ne lit aucun groupe — et sa POSITION est gardee pour ne
  # pas reecrire vingt appels. Le nommer `ignore` dit ce qu'il est.
  local pw="$1"; shift
  [[ $# -gt 0 ]] && shift
  local defs="$BATS_TEST_TMPDIR/login.defs"
  printf 'UID_MIN 1000\nUID_MAX 60000\n' > "$defs"
  LCARS_CONSOLE_PASSWD="$pw" PASSWD_DEFS="$defs" \
    run bash "$BATS_TEST_DIRNAME/../../../runtime/services/console-humans.sh" "$@"
}

@test "bornes d'uid illisibles : AUCUNE liste, et le motif est dit" {
  # La borne decide qui recoit une console. La deviner ouvrirait un shell web a tout ce qui vit
  # sous un UID_MIN reel plus haut que le defaut — un fail-open silencieux.
  local pw="$BATS_TEST_TMPDIR/passwd" home="$BATS_TEST_TMPDIR/h"
  mkdir -p "$home/zoe"
  printf 'zoe:x:1015:1015::%s/zoe:/bin/bash\n' "$home" > "$pw"

  LCARS_CONSOLE_PASSWD="$pw" PASSWD_DEFS="$BATS_TEST_TMPDIR/nexistepas" \
    run bash "$BATS_TEST_DIRNAME/../../../runtime/services/console-humans.sh"
  [ "$status" -eq 0 ]
  [[ "$output" != *"zoe"* ]]
  # ⚠ ON EPINGLE LA PROPRIETE, PAS LA FORMULE. L'assertion cherchait « bornes d'uid illisibles »,
  # une phrase que la phase 5 a remplacee en centralisant la lecture : le refus dit maintenant
  # laquelle des deux bornes manque ET dans quel fichier. Elle est meilleure, et le temoin rougissait
  # sur un comportement juste. Ce qui doit tenir : aucune liste, et un refus qui NOMME le fichier a
  # reparer — sans lui, l'operateur ne sait pas ou regarder.
  [[ "$output" == *"UID_MIN illisible"* ]]
  [[ "$output" == *"$BATS_TEST_TMPDIR/nexistepas"* ]]
  [[ "$output" == *"aucune liste rendue"* ]]
}

@test "console-humans rend TROIS colonnes — login, uid, et le home qu'il vient de valider" {
  local pw="$BATS_TEST_TMPDIR/passwd" home="$BATS_TEST_TMPDIR/h"
  mkdir -p "$home/zoe"
  printf 'root:x:0:0::/root:/bin/bash\n' > "$pw"
  printf 'zoe:x:1015:1015::%s/zoe:/bin/bash\n' "$home" >> "$pw"

  humans_sh "$pw" "zoe"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "zoe 1015 $home/zoe" ]
}

@test "le SIEGE a une console, comme tout humain de la machine" {
  local pw="$BATS_TEST_TMPDIR/passwd" home="$BATS_TEST_TMPDIR/h"
  mkdir -p "$home/zoe" "$home/admiral"
  printf 'admiral:x:1000:1000::%s/admiral:/bin/bash\n' "$home" > "$pw"
  printf 'zoe:x:1015:1015::%s/zoe:/bin/bash\n' "$home" >> "$pw"

  humans_sh "$pw" ""
  [ "$status" -eq 0 ]
  [[ "$output" == *"zoe"* ]]
  [[ "$output" == *"admiral"* ]]
}

@test "l'eligibilite ne lit NI le siege NI un groupe — trois faits locaux, et c'est tout" {
  # Un uid de siege pose ne change rien a la liste : la regle ne le consulte plus. Ce qui sort un
  # compte, c'est son uid hors plage, son home absent ou son shell.
  local pw="$BATS_TEST_TMPDIR/passwd" home="$BATS_TEST_TMPDIR/h"
  mkdir -p "$home/patron" "$home/zoe"
  printf 'patron:x:1000:1000::%s/patron:/bin/bash\n' "$home" > "$pw"
  printf 'zoe:x:1015:1015::%s/zoe:/bin/bash\n' "$home" >> "$pw"
  printf 'nobody:x:65534:65534::/nonexistent:/usr/sbin/nologin\n' >> "$pw"

  LCARS_SYSADMIN_UID=1000 humans_sh "$pw" ""
  [ "$status" -eq 0 ]
  [[ "$output" == *"patron"* ]]
  [[ "$output" == *"zoe"* ]]
  [[ "$output" != *"nobody"* ]]
}


@test "l'humain de fleet du rail poste (useradd -g fleet) est servi — le cas qui affichait « 0 pod »" {
  local pw="$BATS_TEST_TMPDIR/passwd" home="$BATS_TEST_TMPDIR/h"
  mkdir -p "$home/lcars"
  printf 'lcars:x:1001:2000::%s/lcars:/bin/bash\n' "$home" > "$pw"

  humans_sh "$pw" ""
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "lcars 1001 $home/lcars" ]
}

@test "un humain ORDINAIRE est servi quels que soient ses groupes — le gid ne decide plus rien" {
  local pw="$BATS_TEST_TMPDIR/passwd" home="$BATS_TEST_TMPDIR/h"
  mkdir -p "$home/zoe" "$home/max"
  # Deux gids sans aucun rapport avec `fleet`, et aucun fichier de groupe n'est fourni : sous
  # l'ancienne regle, les deux etaient rejetes.
  printf 'zoe:x:1015:4242::%s/zoe:/bin/bash\n' "$home" > "$pw"
  printf 'max:x:1016:7777::%s/max:/bin/bash\n' "$home" >> "$pw"

  humans_sh "$pw" ""
  [ "$status" -eq 0 ]
  [[ "$output" == *"zoe"* ]]
  [[ "$output" == *"max"* ]]
}

@test "un humain SANS home est refuse — une console sans home s'ouvre sur / et ment" {
  local pw="$BATS_TEST_TMPDIR/passwd" home="$BATS_TEST_TMPDIR/h"
  mkdir -p "$home/zoe"
  printf 'zoe:x:1015:1015::%s/zoe:/bin/bash\n' "$home" > "$pw"
  printf 'max:x:1016:1016::%s/absent:/bin/bash\n' "$home" >> "$pw"

  humans_sh "$pw" "zoe,max"
  [ "$status" -eq 0 ]
  [[ "$output" == *"zoe"* ]]
  [[ "$output" != *"max"* ]]
}

@test "un revoque (nologin) et un compte systeme sont hors de la liste" {
  local pw="$BATS_TEST_TMPDIR/passwd" home="$BATS_TEST_TMPDIR/h"
  mkdir -p "$home/zoe" "$home/gone" "$home/svc"
  printf 'zoe:x:1015:1015::%s/zoe:/bin/bash\n' "$home" > "$pw"
  printf 'gone:x:1016:1016::%s/gone:/usr/sbin/nologin\n' "$home" >> "$pw"
  printf 'svc:x:120:120::%s/svc:/bin/bash\n' "$home" >> "$pw"

  humans_sh "$pw" "zoe,gone,svc"
  [ "$status" -eq 0 ]
  [[ "$output" == *"zoe"* ]]
  [[ "$output" != *"gone"* ]]
  [[ "$output" != *"svc"* ]]
}


@test "rejoue sur une console VIVANTE : aucun ttyd de plus, la socket n'est pas touchee" {
  run_console
  [ "$status" -eq 0 ]
  local avant; avant="$(grep -c '^ttyd ' "$CALLS")"
  local inode; inode="$(stat -c '%i' "$LCARS_CONSOLE_SOCK_ROOT/bt/console.sock")"

  run_console
  [ "$status" -eq 0 ]

  # Pas un ttyd de plus : ni pour la console, ni pour les pods.
  [ "$(grep -c '^ttyd ' "$CALLS")" -eq "$avant" ]
  # ET LA SOCKET EST LA MEME — un `rm -f` suivi d'un re-bind rendrait le meme CHEMIN avec un autre
  # inode, ce qui coupe tout navigateur deja connecte. Le compte de processus seul ne le verrait pas.
  [ "$(stat -c '%i' "$LCARS_CONSOLE_SOCK_ROOT/bt/console.sock")" = "$inode" ]
}

@test "une socket RESIDUELLE (fichier sans serveur) est bien remplacee" {
  mkdir -p "$LCARS_CONSOLE_SOCK_ROOT/bt"
  python3 -c 'import socket,sys
s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$LCARS_CONSOLE_SOCK_ROOT/bt/console.sock"
  [ -S "$LCARS_CONSOLE_SOCK_ROOT/bt/console.sock" ]

  run_console
  [ "$status" -eq 0 ]
  [ -n "$(ttyd_line console.sock)" ]
}


hc_cmd() { grep -A1 '^HEALTHCHECK ' "$DOCKERFILE" | tail -n1; }

@test "la sonde de l'image teste le DECK, pas seulement sshd" {
  # Sans cette moitie, le healthcheck mesure une porte d'admin et la presente comme la sante du
  # conteneur. Les deux ports sont testes : sshd reste la porte de secours, le deck est l'entree.
  hc_cmd | grep -q '/dev/tcp/127.0.0.1/22'
  hc_cmd | grep -q 'LCARS_LANDING_PORT'
}

@test "une landing DESACTIVEE ne rend pas le conteneur malade — c'est un reglage, pas une panne" {
  # `LCARS_LANDING=0` est supporte par l'entrypoint. Sonder son port quand meme transformerait un
  # reglage en panne definitive : le conteneur serait *unhealthy* a vie, sans que rien ne soit casse.
  hc_cmd | grep -q '${LCARS_LANDING:-1}'
}

@test "la sonde de l'image est du JSON valide — la forme exec, pas un shell devine" {
  # Un `CMD` en forme exec est un tableau JSON. Une guillemet mal echappee ne casse pas le build :
  # docker retombe sur la forme SHELL et execute la ligne autrement que ce qu'on a ecrit.
  run python3 -c 'import json,sys; a=json.loads(sys.stdin.read().strip().removeprefix("CMD ")); sys.exit(0 if len(a)==3 and a[0]=="bash" else 1)'  <<< "$(hc_cmd)"
  [ "$status" -eq 0 ]
}

