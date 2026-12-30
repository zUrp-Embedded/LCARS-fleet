#!/usr/bin/env bash
# paquets apt du runtime, et la sonde bwrap réelle (un sandbox tourne, pas seulement « le paquet est là »)
# APPLY-ON: wsl linux docker
# CHECK-ON: any
# NEEDS: root

set -euo pipefail
# shellcheck source=../lib/provision-lib.sh
. "${PROVISION_LIB:?PROVISION_LIB non posé — ce module se joue par ./provision, pas nu}"

# Une seule liste pour tous les terrains. `gh` et `ttyd` vivent dans `universe` :
# une image serveur qui ne l'active pas les verra « absents ». `sudo` : le rail s'escalade par lui.
# `procps` : pgrep/pkill, lus par 60, le convergeur et 64. `python3-venv` : PEP 668 est actif, pip
# hors venv échoue par conception ; build-essential, python3-dev, pkg-config, libssl-dev : les
# extensions C, node-gyp et les crates -sys que les pods compilent. `xz-utils` : 16-node détare un
# .tar.xz, et xz n'est que de priorité standard. `acl` : 30-wsl ouvre les projets au compte de
# Windows par une entrée nominative, et Ubuntu ne pose pas setfacl. `openssh-client` : le terminal
# des probes (console.sh) crée la clé du siège de chaque humain par `ssh-keygen` et joint l'agent
# d'une probe par `ssh`.
#
# `zstd` : l'installeur OFFICIEL de claude (`40-claude-bin`, per-humain) télécharge l'artefact
# COMPRESSÉ quand zstd est là, et le binaire NU sinon — 230 Mo. Mesure du 2026-09-17 sur LCARS-beta,
# zstd absent, lien à ~540 ko/s : le téléchargement n'aboutit jamais, et l'échec se présente comme
# une somme de contrôle fausse sur un fichier qui n'existe pas. Aucun humain n'avait `claude`.
# Ce n'est pas un confort : c'est la différence entre une installation qui finit et une qui non.
#
# `nodejs` : le `node` des PODS. Ils voient /usr, pas /opt (bwrap_launch.sh) : le node épinglé de
# 16-node n'y est pas, et le lien /usr/local/bin/node qui y mène y pend. La skill Modern Web Guidance
# du catalogue web-demo lance son binaire par ce node, et son `engines` demande node >= 22 — d'où la
# sonde de version, mesurée sur ce node-là et pas sur le premier du PATH, qui est le pin de 16-node.
PACKAGES=(
  tmux bubblewrap git curl jq unzip xz-utils zstd ca-certificates python3 socat acl
  gh
  util-linux-extra sudo
  procps
  ttyd openssh-client
  python3-venv python3-pip build-essential pkg-config python3-dev libssl-dev
  less bash-completion
  nodejs
)

# le node que les pods voient, et la majeure que la skill Modern Web Guidance exige (son `engines`)
POD_NODE="${PROV_POD_NODE:-/usr/bin/node}"
POD_NODE_MAJOR_MIN=22

# stderr non étouffé : un as_human impossible doit dire sa cause, pas passer pour un sandbox qui échoue
probe_bwrap() {
  as_human bwrap --ro-bind / / --unshare-all --die-with-parent /bin/true
}

# la sonde bwrap mesure le noyau, pas l'image : au build de l'image (BuildKit, sans userns) elle
# ne dit rien de la cible, PROV_KERNEL_PROBES=0 la reporte au boot
sonde_bwrap() { # sonde_bwrap <p_drift|p_fail> — le verdict d'un sandbox qui échoue dépend du verbe
  if [[ "${PROV_KERNEL_PROBES:-1}" == "0" ]]; then
    p_warn "sonde bwrap NON jouée (PROV_KERNEL_PROBES=0 : ce noyau n'est pas celui de la cible) — elle se joue au boot"
  elif probe_bwrap; then
    p_ok "bwrap sandbox opérationnel (sonde réelle, user $PROV_HUMAN)"
  else
    "$1" "bwrap installé mais un sandbox minimal ÉCHOUE (user $PROV_HUMAN) — userns restreints ? sysctl kernel.apparmor_restrict_unprivileged_userns=0 ou profil AppArmor pour bwrap ; sans ça, aucun pod ne spawnera"
  fi
}

sonde_node() { # sonde_node <p_drift|p_fail> — un node absent ou trop vieux, dans le monde des pods
  local v major
  if [[ ! -x "$POD_NODE" ]]; then
    "$1" "node absent des pods ($POD_NODE) — le paquet nodejs le pose ; sans lui, la skill Modern Web Guidance ne se lance pas"
    return 0
  fi
  v="$("$POD_NODE" --version 2>/dev/null || true)"
  major="${v#v}"; major="${major%%.*}"
  if [[ ! "$major" =~ ^[0-9]+$ ]]; then
    "$1" "node des pods ($POD_NODE) illisible : « $v » au lieu d'une version"
  elif [[ "$major" -lt "$POD_NODE_MAJOR_MIN" ]]; then
    "$1" "node des pods ($POD_NODE) en $v, inférieur à $POD_NODE_MAJOR_MIN — la skill Modern Web Guidance exige node >= $POD_NODE_MAJOR_MIN"
  else
    p_ok "node des pods $v ($POD_NODE, >= $POD_NODE_MAJOR_MIN)"
  fi
}

check() {
  local pkg pkg_absent=0
  for pkg in "${PACKAGES[@]}"; do
    if pkg_installed "$pkg"; then
      p_ok "paquet $pkg"
    else
      p_drift "paquet $pkg absent"
      pkg_absent=1
    fi
  done
  [[ "$pkg_absent" -eq 1 ]] || sonde_bwrap p_drift
  sonde_node p_drift
  verdict_check
}

apply() {
  apt_ensure "${PACKAGES[@]}" || verdict_apply
  sonde_bwrap p_fail
  sonde_node p_fail
  verdict_apply
}

case "${1:-}" in check|apply) "$1" ;; *) p_die "mode inconnu: ${1:-} (check|apply)" ;; esac
