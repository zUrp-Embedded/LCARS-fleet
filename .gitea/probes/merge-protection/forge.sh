#!/usr/bin/env bash
# Monte une forge Gitea éphémère dans le job : l'image du déploiement, prise par son digest
# (deploy/docker/forge-compose.yml), dépliée en rootfs et lancée en chroot, sans daemon docker.
#
# USAGE  forge.sh <répertoire de travail>     (root : chroot et mount l'exigent)
#   Laisse une forge qui écoute sur 127.0.0.1:3000 et un site-admin `siteadmin`, mot de passe
#   dans <répertoire>/password. Le seul hôte réseau touché est le registre de l'image.
#   FORGE_ACTIONS=true allume Gitea Actions (réglages par défaut, comme le déploiement) ; sans lui,
#   Actions reste éteint.
set -euo pipefail

W="${1:?répertoire de travail}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE="$HERE/../../../deploy/docker/forge-compose.yml"
mkdir -p "$W"
W="$(cd "$W" && pwd)"
R="$W/rootfs"
PASSWORD="probe-pass-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"

# l'image est celle du déploiement, lue et non recopiée : un changement de digest suit de lui-même
REF="$(sed -nE 's/^[[:space:]]*image:[[:space:]]*(gitea\/gitea:[^@[:space:]]+@sha256:[0-9a-f]{64}).*$/\1/p' "$COMPOSE" | head -1)"
[[ -n "$REF" ]] || { echo "ÉCHEC: aucune image gitea épinglée par digest dans $COMPOSE" >&2; exit 1; }
REPO_NAME="${REF%%:*}"
DIGEST="${REF##*@}"
echo "image : $REF (lue dans deploy/docker/forge-compose.yml)"

case "$(uname -m)" in
  x86_64) ARCH=amd64 ;;
  aarch64) ARCH=arm64 ;;
  *) echo "ÉCHEC: architecture $(uname -m) non prévue" >&2; exit 1 ;;
esac

REGISTRY="https://registry-1.docker.io"
TOKEN="$(curl -fsS "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${REPO_NAME}:pull" | jq -r .token)"
ACCEPT='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'

# un objet du registre, rendu seulement si son sha256 est celui qu'on a demandé
fetch() { # kind(manifests|blobs) digest out
  curl -fsSL -H "Authorization: Bearer $TOKEN" -H "Accept: $ACCEPT" -o "$3" "$REGISTRY/v2/$REPO_NAME/$1/$2"
  local got; got="sha256:$(sha256sum "$3" | cut -d' ' -f1)"
  [[ "$got" == "$2" ]] || { echo "ÉCHEC: $1 $2 reçu avec le digest $got" >&2; exit 1; }
}

fetch manifests "$DIGEST" "$W/top.json"
MT="$(jq -r '.mediaType // empty' "$W/top.json")"
if jq -e '.manifests' "$W/top.json" >/dev/null; then
  M_DIGEST="$(jq -r --arg a "$ARCH" '[.manifests[] | select(.platform.os=="linux" and .platform.architecture==$a)][0].digest' "$W/top.json")"
  echo "index ($MT) → manifeste linux/$ARCH $M_DIGEST"
  fetch manifests "$M_DIGEST" "$W/manifest.json"
else
  cp "$W/top.json" "$W/manifest.json"
fi

rm -rf "${R:?}"; mkdir -p "$R"
n=0
while read -r layer; do
  n=$((n + 1))
  fetch blobs "$layer" "$W/layer.tar"
  tar -xf "$W/layer.tar" -C "$R" --numeric-owner
  # les whiteouts OCI d'une couche effacent ce que les couches précédentes avaient posé
  while IFS= read -r -d '' wh; do
    base="$(basename "$wh")"
    if [[ "$base" == ".wh..wh..opq" ]]; then rm -f "$wh"; continue; fi
    hidden="${base#.wh.}"
    rm -rf "$(dirname "$wh")/${hidden:?}" "$wh"
  done < <(find "$R" -name '.wh.*' -print0)
done < <(jq -r '.layers[].digest' "$W/manifest.json")
rm -f "$W/layer.tar"
echo "rootfs : $n couche(s) dépliée(s)"

GITEA=/usr/local/bin/gitea
[[ -x "$R$GITEA" || -L "$R$GITEA" ]] || GITEA=/app/gitea/gitea
mkdir -p "$R/proc" "$R/dev" "$R/var/lib/gitea/data" "$R/var/lib/gitea/git/repositories" "$R/etc/gitea" "$R/tmp"
chmod 1777 "$R/tmp"
mountpoint -q "$R/proc" || mount -t proc proc "$R/proc"
# récursif : sous docker rootless, /dev/null est lui-même un montage, et un bind simple de /dev
# ne montre que le fichier vide qu'il recouvre (« open /dev/null: permission denied », run 3589)
mountpoint -q "$R/dev" || mount --rbind /dev "$R/dev"
chroot --userspec=1000:1000 "$R" /bin/sh -c ': >/dev/null' \
  || { echo "ÉCHEC: /dev/null inutilisable dans le chroot" >&2; ls -l "$R/dev/null" >&2; exit 1; }

cat > "$R/etc/gitea/app.ini" <<'INI'
APP_NAME = probe
RUN_USER = git
RUN_MODE = prod
WORK_PATH = /var/lib/gitea

[server]
PROTOCOL = http
HTTP_ADDR = 127.0.0.1
HTTP_PORT = 3000
ROOT_URL = http://127.0.0.1:3000/
DISABLE_SSH = true
START_SSH_SERVER = false
OFFLINE_MODE = true
APP_DATA_PATH = /var/lib/gitea/data
LFS_START_SERVER = false

[database]
DB_TYPE = sqlite3
PATH = /var/lib/gitea/data/gitea.db

[repository]
ROOT = /var/lib/gitea/git/repositories
DEFAULT_BRANCH = main

[security]
INSTALL_LOCK = true

[service]
DISABLE_REGISTRATION = true

[mailer]
ENABLED = false

[actions]
ENABLED = @ACTIONS@

[log]
MODE = console
LEVEL = Warn
INI
[[ "${FORGE_ACTIONS:-false}" == true ]] && ACTIONS=true || ACTIONS=false
sed -i "s/@ACTIONS@/$ACTIONS/" "$R/etc/gitea/app.ini"
echo "actions : $ACTIONS"
chown -R 1000:1000 "$R/var/lib/gitea" "$R/etc/gitea"

in_forge() { chroot --userspec=1000:1000 "$R" /usr/bin/env -i HOME=/var/lib/gitea USER=git GITEA_WORK_DIR=/var/lib/gitea PATH=/usr/local/bin:/usr/bin:/bin "$@"; }

echo "binaire : $(in_forge "$GITEA" --version)"
in_forge "$GITEA" web --config /etc/gitea/app.ini >"$W/gitea.log" 2>&1 &
echo $! >"$W/gitea.pid"

for _ in $(seq 1 120); do
  curl -fsS http://127.0.0.1:3000/api/v1/version >/dev/null 2>&1 && break
  sleep 1
done
curl -fsS http://127.0.0.1:3000/api/v1/version || { echo "ÉCHEC: la forge ne répond pas"; tail -50 "$W/gitea.log"; exit 1; }
echo

in_forge "$GITEA" admin user create --config /etc/gitea/app.ini --username siteadmin \
  --password "$PASSWORD" --email siteadmin@probe.local --admin --must-change-password=false
printf '%s' "$PASSWORD" >"$W/password"
echo "forge prête : http://127.0.0.1:3000, site-admin siteadmin"
