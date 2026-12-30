#!/usr/bin/env bash
# la toolchain de LCARS dans le conteneur d'un job CI — la recette de l'installeur, jouée en root
#
# USAGE  .gitea/ci/prepare.sh <compte>
#
#   Le conteneur du job est un ubuntu de la même LTS que les machines LCARS : Erlang vient d'apt, Elixir
#   du zip officiel épinglé (version et sha256 lus dans deploy/installer-constants.env, comme le fait
#   15-toolchain), les outils du gate de la liste de 10-packages. Puis un compte sans privilège, à qui
#   l'arbre appartient : plusieurs témoins mesurent un refus de permission, qu'un root ne voit jamais.
#   EXIT  0 prêt · 1 un geste a échoué (sa ligne le dit)
set -euo pipefail

COMPTE="${1:?usage: prepare.sh <compte>}"
ARBRE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CONSTANTES="$ARBRE/deploy/installer-constants.env"

constante() { sed -n "s/^$1=//p" "$CONSTANTES"; }
PIN="$(constante PROV_ELIXIR_PIN)"
PIN_SHA="$(constante PROV_ELIXIR_PIN_SHA256)"
OTP="$(constante PROV_ELIXIR_OTP_MAJOR)"
[[ -n "$PIN" && -n "$PIN_SHA" && -n "$OTP" ]] || { echo "ÉCHEC: le pin d'Elixir manque dans $CONSTANTES" >&2; exit 1; }

export DEBIAN_FRONTEND=noninteractive
apt-get update -q
# 10-packages (ce que le gate touche) + erlang (15-toolchain) + bats, shellcheck, pytest (les portes)
# + le CLIENT docker et compose : les témoins des composes et du banc doublent `docker` par un espion
# posé devant le vrai (`command -v docker`) — sans lui, 150 cas rougissent au setup (simulation du
# 2026-10-18). Le démon ne démarre pas : aucun témoin du gate ne l'atteint. `iproute2` : le banc lit son
# adresse de sortie par `ip route` ; sans elle, il annonce la loopback et ses témoins rougissent.
# `python3-yaml` : les murs de structure lisent les composes en Python. `openssh-client` : la publication
# d'un jalon signé fabrique sa clé par `ssh-keygen`. `uidmap` : les témoins du compte d'autorité passent
# de root à un autre compte par `unshare --map-auto` (newuidmap, et les sous-uids que useradd pose).
# Nécessaire, PAS suffisant : dans un conteneur docker, newuidmap se voit refuser l'écriture de
# `uid_map` (« Operation not permitted », mesuré le 2026-10-19) — ces 3 témoins s'y sautent, en le
# disant, comme sur un poste sans sous-uids. Les lever demanderait des capacités au job : non.
# `nodejs` : les murs du manuel le dérivent des scripts par lib/cli.js — sans lui, ils se sautent.
# `openssh-server` : le témoin du terminal des probes (runtime/test/probe/probe_seat_key_test.py) essaie
# la commande forcée contre un vrai sshd, lancé sans privilège sous le compte des portes — sans lui, il
# échoue plutôt que de se sauter.
apt-get install -y -q --no-install-recommends \
  erlang erlang-dev git curl jq unzip ca-certificates python3 python3-pytest socat tmux bubblewrap \
  acl procps sudo build-essential bats shellcheck locales docker.io docker-compose-v2 iproute2 python3-yaml openssh-client openssh-server python3-venv uidmap nodejs >/dev/null

otp="$(erl -noshell -eval 'io:format("~s",[erlang:system_info(otp_release)]),halt().')"
[[ "$otp" == "$OTP" ]] || { echo "ÉCHEC: Erlang/OTP $otp dans ce conteneur, le précompilé d'Elixir est celui de la majeure $OTP" >&2; exit 1; }

# Elixir, Hex et rebar, les dépendances du runtime, les PLT de Dialyzer, ruff et l'archive figée de
# Syncthing se rangent une fois par version sous `$LCARS_CI_CACHE_DIR` (.gitea/ci/cache.sh, les sortes dans .gitea/ci/entrees.sh) :
# un job chaud ne retélécharge, ne réinstalle et ne recompile rien de ce qui n'a pas changé. Ce
# script n'en télécharge rien lui-même : tout passe par les préparations des entrées.
# shellcheck source=cache.sh
. "$ARBRE/.gitea/ci/cache.sh"
# shellcheck source=entrees.sh
. "$ARBRE/.gitea/ci/entrees.sh"
OTP_COMPLET="$(cat "$(erl -noshell -eval 'io:format("~s",[code:root_dir()]),halt().')/releases/$otp/OTP_VERSION")"
RUNTIME="$ARBRE/runtime"
# ruff : la version du poste de développement — un plancher qui change de version change ce qu'il signale.
RUFF_VERSION=0.16.5
# Syncthing : l'archive linux-amd64 de la version figée de la probe (probe/syncthing.json), rangée au
# cache et liée en SYNCTHING_CI, où le témoin du vrai binaire la lit
# (runtime/test/probe/probe_syncthing_reel_test.py, ARCHIVES).
SYNCTHING_CI=/usr/local/share/lcars-ci/syncthing
fige_syncthing() {
  jq -er "$1" "$ARBRE/probe/syncthing.json" ||
    { echo "ÉCHEC: probe/syncthing.json ne porte pas $1 : la version figée de Syncthing ne se lit pas" >&2; return 1; }
}
ST_VERSION="$(fige_syncthing .version)"
ST_SOURCE="$(fige_syncthing .source)"
ST_ARCHIVE="$(fige_syncthing '.plateformes["linux-amd64"].archive')"
ST_SHA="$(fige_syncthing '.plateformes["linux-amd64"].sha256')"
# Le bilan du job (.gitea/ci/bilan.sh, son dernier step) : ce que chaque entrée a été, lue ou préparée.
LCARS_CI_BILAN="$(mktemp -d "$(cache_tmp)/lcars-ci-bilan.XXXXXX")"
chmod 755 "$LCARS_CI_BILAN"
export LCARS_CI_BILAN
cache_env LCARS_CI_BILAN "$LCARS_CI_BILAN"
outils_du_cache /usr/local/bin "$SYNCTHING_CI" || { echo "ÉCHEC: les outils du cache (sa ligne ÉCHEC le dit)" >&2; exit 1; }

sed -i 's/^# *\(C.UTF-8\)/\1/' /etc/locale.gen 2>/dev/null || true
id "$COMPTE" >/dev/null 2>&1 || useradd -m -s /bin/bash "$COMPTE"
# Un groupe SECONDAIRE : le témoin de `bind()` (catalogue-executor_test.py) chowne vers un groupe autre
# que le primaire, sans quoi il ne distingue pas un chown d'un no-op — et il refuse de passer vert.
getent group "$COMPTE-temoin" >/dev/null || groupadd "$COMPTE-temoin"
usermod -aG "$COMPTE-temoin" "$COMPTE"
# Un SECOND compte, et `ci` qui agit sous lui par sudo, sans mot de passe, sous lui seul : le témoin du
# miroir de la probe (runtime/test/probe/probe_miroir_comptes_test.py) lit un dépôt qui appartient à
# un autre compte que le sien, comme l'agent d'une probe lit le miroir du superviseur. `unshare -Ur`
# ne fait correspondre qu'un uid réel, et `--map-auto` est refusé ici (ci-dessus) : il faut deux
# comptes réels. Aucun shell de connexion ; la règle ne donne pas root.
id "$COMPTE-miroir" >/dev/null 2>&1 || useradd -M -s /usr/sbin/nologin "$COMPTE-miroir"
printf '%s ALL=(%s) NOPASSWD: ALL\n' "$COMPTE" "$COMPTE-miroir" >"/etc/sudoers.d/lcars-$COMPTE-miroir"
chmod 0440 "/etc/sudoers.d/lcars-$COMPTE-miroir"
# La part du bilan que les portes écrivent, sous leur compte (gates.sh : le registre hex interrogé ou non).
: >"$LCARS_CI_BILAN/portes"
chown "$COMPTE:$COMPTE" "$LCARS_CI_BILAN/portes"
chown -R "$COMPTE:$COMPTE" "$ARBRE"
echo "prêt : Erlang/OTP $otp, Elixir $(elixir --short-version), $(bats --version), shellcheck $(shellcheck --version | sed -n 's/^version: //p'), $(ruff --version) — compte $COMPTE"
