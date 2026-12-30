#!/usr/bin/env bash
# Sonde de bout en bout du rail `run: binary` avec le VRAI rustup-init, jouee par
# `.gitea/workflows/trial-rustup-binary.yml` (ou a la main, en root, avec le reseau).
#
# Le convergeur donne en argument applique, sur un magasin temporaire, le manifeste rust d'als-app
# (rustup-init 1.29.3, `run: binary`, `bin: [cargo/bin]`, `env_script: cargo/env`), lu sur une forge
# simulee : un `curl` place en tete du PATH repond aux lectures du depot d'ops et laisse partir tout
# le reste vers le vrai `curl` — le binaire officiel est telecharge de static.rust-lang.org et
# verifie par le convergeur contre son sha256 officiel.
#
# Puis, comme un pod (`runtime/bin/bwrap_launch.sh`, lecture de l'`env.d`) : un compte non root,
# `env -i`, un HOME vierge, le PATH systeme, `LCARS_PATH_PREPEND` en tete et les autres paires de
# l'`env.d` — rien d'autre. `rustc --version`, puis `cargo new` et `cargo build`.
#
# USAGE : probe.sh <convergeur> <attendu>
#   attendu = ok           : la pose reussit et la toolchain marche dans l'environnement fige
#           = unknown-proxy : la pose echoue en « unknown proxy name » (le convergeur d'avant #352)
# EXIT 0 quand l'attendu est observe, 1 sinon.

set -euo pipefail

CONV="$(readlink -f "$1")"
EXPECT="$2"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"

[[ "$(id -u)" -eq 0 ]] || { echo "probe: le convergeur tourne en root, comme en production" >&2; exit 1; }

URL=https://static.rust-lang.org/rustup/archive/1.29.3/x86_64-unknown-linux-gnu/rustup-init
# Lu a la source (`$URL.sha256`), le 2026-11-24.
SHA256=b1c8cb14e30889e7e2999e6b69e62d9e9b9ffc0f4df8180564d306d9680e6c55
HEAD_SHA=0123456789abcdef0123456789abcdef01234567

ROOT="$(mktemp -d /tmp/probe-rustup.XXXXXX)"
chmod 0755 "$ROOT"
STORE="$ROOT/store"; WORK="$ROOT/work"; FAKE="$ROOT/fake-bin"
mkdir -p "$STORE/state" "$FAKE"
chmod 0755 "$STORE" "$STORE/state"

MANIFEST="$(cat <<EOF
kind: ecosystem_enable
ecosystem: rust
installer:
  name: rustup-init
  url: "$URL"
  version: "1.29.3"
  sha256: $SHA256
  run: binary
  args:
    - "-y"
    - "--no-modify-path"
    - "--profile"
    - minimal
    - "--default-toolchain"
    - "1.100.0"
  bin:
    - cargo/bin
  env_script: cargo/env
EOF
)"
B64="$(printf '%s\n' "$MANIFEST" | base64 -w0)"

# La forge simulee : les trois lectures du convergeur. Tout le reste part vers le vrai curl.
REAL_CURL="$(command -v curl)"
cat > "$FAKE/curl" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in
    http://forge.probe/api/v1/repos/*/branches/tool_request)
      echo '{"commit":{"id":"$HEAD_SHA"}}'; exit 0 ;;
    http://forge.probe/api/v1/repos/*/contents/ops/toolchains.d/rust.yaml*)
      echo '{"sha":"blob-rust","content":"$B64"}'; exit 0 ;;
    http://forge.probe/api/v1/repos/*/contents/ops/toolchains.d*)
      echo '[{"name":"rust.yaml","path":"ops/toolchains.d/rust.yaml","type":"file"}]'; exit 0 ;;
    http://forge.probe/*) echo "probe: lecture de forge inattendue : \$a" >&2; exit 22 ;;
  esac
done
exec "$REAL_CURL" "\$@"
EOF
chmod 0755 "$FAKE/curl"

echo "=== convergeur : $CONV"
crc=0
PATH="$FAKE:$PATH" LCARS_STORE_ROOT="$STORE" LCARS_TOOLCHAIN_WORK="$WORK" \
  LCARS_TOOLCHAIN_LOCK="$ROOT/lock" LCARS_FACTS_SH="$REPO/runtime/services/lib/facts.sh" \
  FORGE_BASE_URL=http://forge.probe \
  "$CONV" "$HEAD_SHA" > "$ROOT/converge.log" 2>&1 || crc=$?
cat "$ROOT/converge.log"
echo "=== convergeur : rc=$crc"

if [[ "$EXPECT" == unknown-proxy ]]; then
  if [[ "$crc" -ne 0 ]] && grep -q 'unknown proxy name' "$ROOT/converge.log"; then
    echo "PROBE: attendu observe — la pose echoue en « unknown proxy name »"; exit 0
  fi
  echo "PROBE: attendu NON observe (unknown proxy name)" >&2; exit 1
fi
[[ "$crc" -eq 0 ]] || { echo "PROBE: la pose a echoue" >&2; exit 1; }

ENVD="$STORE/state/env.d/rust.env"
echo "=== $ENVD"
cat "$ENVD"

# Le compte du pod : non root, sans droit d'ecriture sur le magasin.
id probe >/dev/null 2>&1 || useradd --no-create-home --shell /bin/sh probe
PHOME="$ROOT/home"; mkdir -m 0700 "$PHOME"; chown probe: "$PHOME"

# Ce que `bwrap_launch.sh` fait de l'`env.d` : LCARS_PATH_PREPEND en tete du PATH, les autres paires
# telles quelles. Le PATH systeme d'un pod, sans son ~/.local/bin.
POD_PATH=/usr/local/bin:/usr/bin:/bin
KV=()
while IFS= read -r pair; do
  [[ -z "$pair" || "$pair" == \#* ]] && continue
  k="${pair%%=*}"; v="${pair#*=}"
  if [[ "$k" == LCARS_PATH_PREPEND ]]; then
    [[ -n "$v" ]] && POD_PATH="$v:$POD_PATH"
  else
    KV+=("$k=$v")
  fi
done < "$ENVD"

echo "=== environnement du pod : PATH=$POD_PATH ${KV[*]}"
prc=0
setpriv --reuid=probe --regid="$(id -g probe)" --clear-groups \
  env -i HOME="$PHOME" PATH="$POD_PATH" ${KV[@]+"${KV[@]}"} \
  sh -ec 'cd "$HOME"
          env | sort
          echo "--- rustc --version"; rustc --version
          echo "--- cargo --version"; cargo --version
          echo "--- cargo new hello"; cargo new --vcs none hello
          cd hello
          echo "--- cargo build"; cargo build
          echo "--- ./target/debug/hello"; ./target/debug/hello' 2>&1 | tee "$ROOT/pod.log" || prc=$?
[[ "$prc" -eq 0 ]] || { echo "PROBE: l'environnement fige ne suffit pas (rc=$prc)" >&2; exit 1; }
grep -q '^rustc 1\.100\.0 ' "$ROOT/pod.log" \
  || { echo "PROBE: rustc ne repond pas 1.100.0" >&2; exit 1; }
grep -q 'Finished' "$ROOT/pod.log" || { echo "PROBE: cargo build n'a pas fini" >&2; exit 1; }
echo "PROBE: attendu observe — rustc 1.100.0 et cargo build dans l'environnement fige seul"
