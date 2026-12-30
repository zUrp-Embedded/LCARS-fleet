#!/usr/bin/env bats
# bats file_tags=integration


# shellcheck disable=SC2016

@test "le repertoire de travail par defaut ne s'ouvre ni dans l'etat tofu ni dans le magasin" {
  local default
  default="$(sed -n 's/^WORK="\${LCARS_TOOLCHAIN_WORK:-\(.*\)}"$/\1/p' "$SUT")"
  [[ -n "$default" ]]
  [[ "$default" != /var/lib/lcars/tofu* ]]
  # Ni sous la racine du magasin : les volumes externes y sont montes, et un voisin non monte
  # promet une persistance qu'il n'a pas.
  [[ "$default" != /var/lib/lcars/* ]]
  # Ni en tmpfs : une racine apt telecharge des centaines de Mo, `/run` est de la RAM.
  [[ "$default" != /run/* ]]
}

load ../refute

setup() {
  SUT="${BATS_TEST_DIRNAME}/../../../runtime/bin/lcars-toolchain-converge"
  TOKENS_DIR="$(env -i PATH="$PATH" bash -c ". '${BATS_TEST_DIRNAME}/../../lib/provision-lib.sh' >/dev/null 2>&1; printf '%s' \"\$PROV_TOKENS_DIR\"")"
  [[ "$TOKENS_DIR" == /* ]] || { echo "la lib ne rend pas de racine de jetons absolue : « $TOKENS_DIR »" >&2; return 1; }
  export LCARS_STORE_ROOT="$BATS_TEST_TMPDIR/store"
  export LCARS_TOOLCHAIN_WORK="$BATS_TEST_TMPDIR/work"
  export LCARS_TOOLCHAIN_LOCK="$BATS_TEST_TMPDIR/lock"
  export FORGE_BASE_URL="http://forge.test"
  # ⚠ AUCUN JETON POSE : le convergeur lit le depot d'ops en ANONYME. Un temoin qui en poserait
  # un ferait passer au vert un script qui en exige encore.
  mkdir -p "$LCARS_STORE_ROOT/state" "$LCARS_TOOLCHAIN_WORK" "$BATS_TEST_TMPDIR/bin"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  stub_deps
}

# Les binaires que le script exige — presents et INERTES : ces temoins ne posent pas de paquets.
stub_deps() {
  for b in apt-get dpkg-deb jq; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$BATS_TEST_TMPDIR/bin/$b"
    chmod +x "$BATS_TEST_TMPDIR/bin/$b"
  done
}

: "${STUB_HEAD:=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef}"
stub_head() { STUB_HEAD="$1"; }

stub_forge() { # stub_forge <yaml-base64>
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do case "\$a" in *branches/*) echo '{"commit":{"id":"$STUB_HEAD"}}'; exit 0;; esac; done
for a in "\$@"; do case "\$a" in *contents/ops/toolchains.d*) echo '[{"name":"python.yaml","path":"ops/toolchains.d/python.yaml"}]'; exit 0;; esac; done
for a in "\$@"; do case "\$a" in *contents/ops/toolchains.d/python.yaml*) echo '{"content":"$1"}'; exit 0;; esac; done
exit 0
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
  # `jq` doit rendre la tete, le chemin, le blob du manifeste, puis le contenu : on le scripte au
  # meme endroit. Le blob est celui que la forge donne du fichier — le marqueur le retient.
  cat > "$BATS_TEST_TMPDIR/bin/jq" <<EOF
#!/usr/bin/env bash
in=\$(cat)
case "\$*" in
  *commit.id*) [[ "\$in" == *'"commit"'* ]] && echo "$STUB_HEAD" || echo "" ;;
  *endswith*) echo "ops/toolchains.d/python.yaml" ;;
  *"-er .sha"*) echo "${STUB_BLOB:-blob-python}" ;;
  *.content*) echo "$1" ;;
  *) echo "" ;;
esac
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/jq"
}

@test "usage: un sha absent est un refus, pas un no-op" {
  run "$SUT"
  [[ "$status" -eq 1 ]]
  [[ "$output" == *"usage"* ]]
}

@test "REFUS: un sha qui n'est pas hexadecimal" {
  # La ligne de commande est le SEUL argument que ce script recoit de l'exterieur. Un sha libre y
  # serait le premier endroit ou faire entrer autre chose.
  run "$SUT" 'abc; rm -rf /'
  [[ "$status" -eq 1 ]]
  [[ "$output" == *"sha invalide"* ]]
}

@test "REFUS: pas de FORGE_BASE_URL — on ne conclut RIEN sans manifeste" {
  unset FORGE_BASE_URL
  run "$SUT" deadbeef
  [[ "$status" -eq 1 ]]
  [[ "$output" == *"FORGE_BASE_URL"* ]]
}


@test "AUCUN SECRET: ce script n'OUVRE aucun fichier de la racine des jetons" {
  # ⚠ ON MESURE LE CODE, PAS LA PROSE : la cicatrice de ce fichier NOMME le chemin qu'elle a retire,
  # et c'est son metier. Ce qui est interdit est de le LIRE.
  local n
  n="$(sed 's/#.*//' "$SUT" | grep -cE "$TOKENS_DIR" || true)"
  [ "$n" -eq 0 ] || { sed 's/#.*//' "$SUT" | grep -nE "$TOKENS_DIR" >&2; return 1; }
  n="$(sed 's/#.*//' "$SUT" | grep -cE 'TOKEN_FILE' || true)"
  [ "$n" -eq 0 ]
}

@test "AUCUN SECRET: quand un jeton EST fourni, il ne passe pas en argv de curl" {
  local n
  n="$(sed 's/#.*//' "$SUT" | grep -cE '\-H "Authorization' || true)"
  [ "$n" -eq 0 ]
  sed 's/#.*//' "$SUT" | grep -qE 'curl -sS -m 30 -K -'
}

@test "VERROU: une seconde convergence pendant la premiere sort 4 sans rien poser — tenu n'est pas applique" {
  # Un 0 ferait repondre `OK:<sha>` a l'executeur, et le reconciliateur noterait un SHA que la
  # convergence en vol peut encore ne pas appliquer.
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\n' | base64 -w0)"
  exec 8>"$LCARS_TOOLCHAIN_LOCK"
  flock -n 8
  run "$SUT" deadbeef
  exec 8>&-
  [[ "$status" -eq 4 ]]
  [[ "$output" == *"tourne déjà"* ]]
  [[ ! -e "$LCARS_STORE_ROOT/state/eco.d/python.applied" ]]
  [[ ! -e "$LCARS_STORE_ROOT/state/egress.d/.applied" ]]
}

@test "IDEMPOTENCE: marqueur au MEME manifeste — les verbes MAGASIN sont sautes, APT REJOUE" {
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\napt:\n  packages:\n  - python3-venv\n' | base64 -w0)"
  mkdir -p "$LCARS_STORE_ROOT/state/eco.d"
  printf 'blob-python\n' > "$LCARS_STORE_ROOT/state/eco.d/python.applied"
  # apt-get TEMOIN : enregistre son passage.
  cat > "$BATS_TEST_TMPDIR/bin/apt-get" <<EOS
#!/usr/bin/env bash
touch "$BATS_TEST_TMPDIR/apt-was-called"
exit 0
EOS
  chmod +x "$BATS_TEST_TMPDIR/bin/apt-get"

  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"manifeste inchangé (blob-python)"* ]]
  [[ -e "$BATS_TEST_TMPDIR/apt-was-called" ]]
}

@test "IDEMPOTENCE: marqueur au MEME manifeste — l'installeur (verbe magasin) N'EST PAS rejoue" {
  # sha256sum saboteur : si l'installeur tournait, la passe echouerait (rc 3). Elle sort 0 :
  # la preuve que le verbe magasin est saute quand le marqueur est courant.
  cat > "$BATS_TEST_TMPDIR/bin/sha256sum" <<'EOS'
#!/usr/bin/env bash
exit 1
EOS
  chmod +x "$BATS_TEST_TMPDIR/bin/sha256sum"
  local sha; sha="$(printf 'a%.0s' {1..64})"
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: rust\ninstaller:\n  name: rustup\n  sha256: %s\n  url: https://sh.rustup.rs\n  version: "1.27"\n' "$sha" | base64 -w0)"
  mkdir -p "$LCARS_STORE_ROOT/state/eco.d"
  # ⚠ le marqueur porte l'eco du CHEMIN (python.yaml via stub_forge), pas celui du contenu.
  printf 'blob-python\n' > "$LCARS_STORE_ROOT/state/eco.d/python.applied"

  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]]
}

@test "IDEMPOTENCE: un marqueur d'un AUTRE manifeste ne fait pas sauter" {
  # Le marqueur porte le blob du manifeste qu'il a applique, pas un booleen : un manifeste modifie
  # doit se rejouer, sinon un merge approuve resterait non applique en se croyant fait.
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\n' | base64 -w0)"
  mkdir -p "$LCARS_STORE_ROOT/state/eco.d"
  printf 'blob-ancien\n' > "$LCARS_STORE_ROOT/state/eco.d/python.applied"

  run "$SUT" deadbeef
  [[ "$output" != *"manifeste inchangé"* ]]
  [[ "$output" == *"applique a deadbeef (manifeste blob-python)"* ]]
  [[ "$(cat "$LCARS_STORE_ROOT/state/eco.d/python.applied")" == blob-python ]]
}

# La tete de `tool_request` bouge a CHAQUE merge, l'ajout d'un outil sans rapport compris. Le
# marqueur suivait la tete : tout merge rejouait tous les installeurs (archives re-extraites,
# scripts relances avec leurs telechargements, sysroots re-resolus).
@test "IDEMPOTENCE: un merge qui ne touche pas ce manifeste ne le reinstalle pas — la tete bouge, le blob non" {
  cat > "$BATS_TEST_TMPDIR/bin/sha256sum" <<'EOS'
#!/usr/bin/env bash
exit 1
EOS
  chmod +x "$BATS_TEST_TMPDIR/bin/sha256sum"
  local sha; sha="$(printf 'a%.0s' {1..64})"
  stub_head "0123456789abcdef0123456789abcdef01234567"
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: rust\ninstaller:\n  name: rustup\n  sha256: %s\n  url: https://sh.rustup.rs\n  version: "1.27"\n' "$sha" | base64 -w0)"
  mkdir -p "$LCARS_STORE_ROOT/state/eco.d"
  # applique sous une AUTRE tete, au meme manifeste
  printf 'blob-python\n' > "$LCARS_STORE_ROOT/state/eco.d/python.applied"

  run "$SUT" 0123456789abcdef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  [[ "$output" == *"manifeste inchangé"* ]]
}

@test "REFUS: un manifeste dont le kind n'est pas celui du rail" {
  # Un fichier pose a la main dans ops/toolchains.d n'est pas passe par le schema de l'outil MCP.
  # La ceinture est ici, et c'est la derniere.
  stub_forge "$(printf 'kind: autre_chose\necosystem: python\n' | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 2 ]]
  [[ "$output" == *"kind inattendu"* ]]
}

@test "GRAMMAIRE: la forme REELLE du render (entrees a 4 espaces) — apt recoit les paquets" {
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\napt:\n  packages:\n    - python3-yaml\n' | base64 -w0)"
  cat > "$BATS_TEST_TMPDIR/bin/apt-get" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$@" >> "$BATS_TEST_TMPDIR/apt-args"
exit 0
EOS
  chmod +x "$BATS_TEST_TMPDIR/bin/apt-get"

  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]]
  grep -qx 'python3-yaml' "$BATS_TEST_TMPDIR/apt-args"
}

@test "GRAMMAIRE: manifeste COMBINE apt+sysroot — la cible ne s'installe JAMAIS sur l'hote" {
  local sr; sr="$BATS_TEST_TMPDIR/keyring.gpg"; : > "$sr"
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: cross\napt:\n  packages:\n    - crossbuild-essential-arm64\nsysroot:\n  arch: arm64\n  keyring: %s\n  sources:\n    - "deb http://deb.debian.org/debian bookworm main"\n  packages:\n    - libssl-dev\n' "$sr" | base64 -w0)"
  cat > "$BATS_TEST_TMPDIR/bin/apt-get" <<EOS
#!/usr/bin/env bash
{ printf '%s\n' "\$@"; echo; } >> "$BATS_TEST_TMPDIR/apt-args"
exit 0
EOS
  chmod +x "$BATS_TEST_TMPDIR/bin/apt-get"
  # curl du sysroot : rien a telecharger (print-uris vide via stub apt-get) — on ne teste que le TRI.

  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]]
  grep -qx 'crossbuild-essential-arm64' "$BATS_TEST_TMPDIR/apt-args"
  refute awk 'BEGIN{RS=""} !/Dir::/ && /libssl-dev/ {found=1} END{exit !found}' "$BATS_TEST_TMPDIR/apt-args"
}

@test "EGRESS: les hotes approuves sont poses sur le volume d'etat" {
  # Sans ce verbe, tout le prealable A ouvre un registry que RIEN ne pose : les deux autres sources
  # vivent dans l'image et un rebuild les efface.
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\negress_hosts:\n  - pypi.org\n  - files.pythonhosted.org\n' | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]]
  [[ -r "$LCARS_STORE_ROOT/state/egress.d/engineer.hosts" ]]
  grep -q '^pypi.org$' "$LCARS_STORE_ROOT/state/egress.d/engineer.hosts"
  grep -q '^files.pythonhosted.org$' "$LCARS_STORE_ROOT/state/egress.d/engineer.hosts"
}

@test "EGRESS: le marqueur .applied est pose MEME SANS egress_hosts — le silence nominal est estampille" {
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\n' | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]]
  [[ "$(cat "$LCARS_STORE_ROOT/state/egress.d/.applied")" == "deadbeef" ]]
}

@test "EGRESS: une passe en ECHEC ne pose PAS le marqueur — estampiller mentirait" {
  cat > "$BATS_TEST_TMPDIR/bin/sha256sum" <<'EOS'
#!/usr/bin/env bash
exit 1
EOS
  chmod +x "$BATS_TEST_TMPDIR/bin/sha256sum"
  local sha; sha="$(printf 'a%.0s' {1..64})"
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: rust\ninstaller:\n  name: rustup\n  sha256: %s\n  url: https://sh.rustup.rs\n  version: "1.27"\n' "$sha" | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 3 ]]
  [[ ! -r "$LCARS_STORE_ROOT/state/egress.d/.applied" ]]
}

@test "EGRESS: le marqueur .applied porte le SHA — c'est lui qui distingue le silence nominal" {
  # Sans marqueur, « aucun hote » recouvre quatre etats dont trois sont des pannes : convergeur
  # jamais passe, volume non monte, volume purge. Tous rendent le meme rien.
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\negress_hosts:\n  - pypi.org\n' | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$(cat "$LCARS_STORE_ROOT/state/egress.d/.applied")" == "deadbeef" ]]
}

@test "EGRESS: REFUS d'un hote qui n'est pas un nom d'hote" {
  # Le proxy ne decide que du HOTE d'un CONNECT : un schema ou un chemin ici serait une declaration
  # qui ne veut rien dire, posee comme si elle en voulait une.
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\negress_hosts:\n  - "https://pypi.org/simple"\n' | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 2 ]]
  [[ "$output" == *"hote refuse"* ]]
}

@test "INSTALLER: sha256 qui ne correspond pas — RIEN n'est execute, et c'est un echec d'APPLICATION" {
  cat > "$BATS_TEST_TMPDIR/bin/sha256sum" <<'EOS'
#!/usr/bin/env bash
exit 1
EOS
  chmod +x "$BATS_TEST_TMPDIR/bin/sha256sum"
  local sha; sha="$(printf 'a%.0s' {1..64})"
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: rust\ninstaller:\n  name: rustup\n  sha256: %s\n  url: https://sh.rustup.rs\n  version: "1.27"\n' "$sha" | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 3 ]]
  [[ "$output" == *"NE CORRESPOND PAS"* ]]
  # Le marqueur n'est PAS pose : rien ne fera croire au prochain tick que c'est fait.
  [[ ! -r "$LCARS_STORE_ROOT/state/eco.d/python.applied" ]]
}

@test "INSTALLER: REFUS d'une url non-https" {
  local sha; sha="$(printf 'a%.0s' {1..64})"
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: rust\ninstaller:\n  name: rustup\n  sha256: %s\n  url: http://sh.rustup.rs\n  version: "1.27"\n' "$sha" | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 2 ]]
  [[ "$output" == *"https requis"* ]]
}

# Le telechargement d'un artefact : `curl -o <cible>` recoit la fixture, et chaque appel est note.
# La forge, elle, reste celle de `stub_forge` (tete, liste, contenu).
stub_download() { # stub_download <yaml-base64> <artefact>
  stub_forge "$1"
  mv "$BATS_TEST_TMPDIR/bin/curl" "$BATS_TEST_TMPDIR/bin/curl-forge"
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<EOF
#!/usr/bin/env bash
prev=""
for a in "\$@"; do
  if [[ "\$prev" == "-o" ]]; then echo "\$a" >> "$BATS_TEST_TMPDIR/downloads"; cp "$2" "\$a"; exit 0; fi
  prev="\$a"
done
exec "$BATS_TEST_TMPDIR/bin/curl-forge" "\$@"
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
}

# Un arbre livre : `outil/bin/bonjour`, executable — c'est ce bit que l'extraction doit garder.
fixture_tree() {
  mkdir -p "$BATS_TEST_TMPDIR/src/outil/bin"
  printf '#!/bin/sh\necho bonjour\n' > "$BATS_TEST_TMPDIR/src/outil/bin/bonjour"
  chmod 0755 "$BATS_TEST_TMPDIR/src/outil/bin/bonjour"
}

installer_yaml() { # installer_yaml <url> <sha256> <lignes en plus du bloc installer> [<nom>]
  printf 'kind: ecosystem_enable\necosystem: python\ninstaller:\n  name: %s\n  sha256: %s\n  url: "%s"\n  version: "1.0"\n%b' "${4:-outil}" "$2" "$1" "$3" | base64 -w0
}

@test "ARCHIVE tar.gz : extraite dans l'arbre, ses dossiers bin en tete du PATH des pods" {
  fixture_tree
  tar -czf "$BATS_TEST_TMPDIR/outil.tar.gz" -C "$BATS_TEST_TMPDIR/src" outil
  local sha; sha="$(sha256sum "$BATS_TEST_TMPDIR/outil.tar.gz" | cut -d' ' -f1)"
  stub_download "$(installer_yaml https://exemple.org/outil.tar.gz "$sha" "  archive: tar.gz\n  bin:\n    - outil/bin\n")" \
    "$BATS_TEST_TMPDIR/outil.tar.gz"

  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  [[ -x "$LCARS_STORE_ROOT/toolchains/python/outil/bin/bonjour" ]]
  grep -qx "LCARS_PATH_PREPEND=$LCARS_STORE_ROOT/toolchains/python/outil/bin" "$LCARS_STORE_ROOT/state/env.d/python.env"
}

@test "ARCHIVE zip : extraite par unzip, le bit d'execution des scripts livres garde" {
  command -v unzip >/dev/null || skip "unzip absent de cette machine"
  fixture_tree
  ( cd "$BATS_TEST_TMPDIR/src" && python3 -c 'import zipfile,sys; z=zipfile.ZipFile(sys.argv[1],"w"); z.write("outil"); z.write("outil/bin"); z.write("outil/bin/bonjour"); z.close()' "$BATS_TEST_TMPDIR/outil.zip" )
  local sha; sha="$(sha256sum "$BATS_TEST_TMPDIR/outil.zip" | cut -d' ' -f1)"
  stub_download "$(installer_yaml https://exemple.org/outil.zip "$sha" "  archive: zip\n  bin:\n    - outil/bin\n")" \
    "$BATS_TEST_TMPDIR/outil.zip"

  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  [[ -x "$LCARS_STORE_ROOT/toolchains/python/outil/bin/bonjour" ]]
}

# beta, 2026-09-26 -> 10-03 : un zip joue par `sh` a chaque passe, 718 passes par jour.
@test "ARCHIVE non declaree : une url d'archive sans « archive: » est un document faux (2), rien n'est telecharge" {
  local sha; sha="$(printf 'a%.0s' {1..64})"
  stub_download "$(installer_yaml https://exemple.org/ghidra_11.4.2_PUBLIC.zip "$sha" "")" /dev/null

  run "$SUT" deadbeef
  [[ "$status" -eq 2 ]]
  [[ "$output" == *"est une ARCHIVE"* ]]
  [[ ! -e "$BATS_TEST_TMPDIR/downloads" ]]
}

@test "ARCHIVE : un dossier bin qui remonte hors de l'arbre est refuse (2)" {
  local sha; sha="$(printf 'a%.0s' {1..64})"
  stub_download "$(installer_yaml https://exemple.org/outil.tar.gz "$sha" "  archive: tar.gz\n  bin:\n    - outil/../../etc\n")" /dev/null

  run "$SUT" deadbeef
  [[ "$status" -eq 2 ]]
  [[ "$output" == *"dossier bin refusé"* ]]
}

@test "CACHE : un artefact verifie n'est pas retelecharge par la passe qui suit un echec" {
  # une archive dont l'extraction echoue APRES le telechargement (son sha, lui, est juste)
  printf 'pas un gzip' > "$BATS_TEST_TMPDIR/outil.tar.gz"
  local sha; sha="$(sha256sum "$BATS_TEST_TMPDIR/outil.tar.gz" | cut -d' ' -f1)"
  stub_download "$(installer_yaml https://exemple.org/outil.tar.gz "$sha" "  archive: tar.gz\n")" \
    "$BATS_TEST_TMPDIR/outil.tar.gz"

  run "$SUT" deadbeef
  [[ "$status" -eq 3 ]] || { echo "$output"; return 1; }
  run "$SUT" deadbeef
  [[ "$status" -eq 3 ]]
  [[ "$(wc -l < "$BATS_TEST_TMPDIR/downloads")" -eq 1 ]]
}

# Relecture hostile, 2026-10-03.
@test "PARSE : une ligne « archive: » ou « env_script: » de l'evidence n'est pas un champ du manifeste" {
  printf '#!/bin/sh\ntouch "$HOME/le-script-a-tourne"\n' > "$BATS_TEST_TMPDIR/installe.sh"
  local sha; sha="$(sha256sum "$BATS_TEST_TMPDIR/installe.sh" | cut -d' ' -f1)"
  local yaml
  yaml="$(printf 'kind: ecosystem_enable\necosystem: python\ninstaller:\n  name: outil\n  sha256: %s\n  url: "https://exemple.org/installe.sh"\n  version: "1.0"\nevidence: |-\n  archive: tar.gz\n  env_script: ../../../../tmp/x.sh\n' "$sha" | base64 -w0)"
  stub_download "$yaml" "$BATS_TEST_TMPDIR/installe.sh"

  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  [[ -e "$LCARS_STORE_ROOT/toolchains/python/le-script-a-tourne" ]]
  [[ ! -e "$LCARS_STORE_ROOT/state/env.d/python.env" ]]
}

@test "ENV_SCRIPT : un chemin qui remonte hors de l'arbre est refuse (2) — il serait source en root" {
  local sha; sha="$(printf 'a%.0s' {1..64})"
  stub_download "$(installer_yaml https://exemple.org/installe.sh "$sha" "  env_script: ../../etc/profile\n")" /dev/null
  run "$SUT" deadbeef
  [[ "$status" -eq 2 ]]
  [[ "$output" == *"env_script refusé"* ]]
}

@test "SCRIPT : un artefact sans #! est un document faux (2) — une url sans extension ne cache pas une archive" {
  printf 'PK\003\004 binaire' > "$BATS_TEST_TMPDIR/latest"
  local sha; sha="$(sha256sum "$BATS_TEST_TMPDIR/latest" | cut -d' ' -f1)"
  stub_download "$(installer_yaml https://exemple.org/releases/latest/download/outil "$sha" "")" "$BATS_TEST_TMPDIR/latest"
  run "$SUT" deadbeef
  [[ "$status" -eq 2 ]]
  [[ "$output" == *"pas un script"* ]]
}

@test "ARCHIVE non declaree : ni la casse ni une requete ne la cachent" {
  local sha; sha="$(printf 'a%.0s' {1..64})"
  for u in "https://exemple.org/G.ZIP" "https://exemple.org/g.zip?raw=1" "https://exemple.org/g.tar.zst"; do
    stub_download "$(installer_yaml "$u" "$sha" "")" /dev/null
    run "$SUT" deadbeef
    [[ "$status" -eq 2 ]] || { echo "$u -> $output"; return 1; }
  done
}

# Un VRAI ELF, pas un script : `run: binary` refuse tout artefact sans `\177ELF`. C'est `bash`, copie
# — pas `env` : un coreutils multi-appel (uutils, ubuntu 26.04) choisit son programme par argv[0].
# Son premier argument nomme le temoin qu'il joue (cherche dans le PATH des tests), le reste lui est
# passe tel quel : ce que le temoin enregistre est ce que le convergeur a passe a l'ELF.
#
# ⚠ `bash` IGNORE SON argv[0], et rustup se multiplexe dessus : sans garde, ce temoin passait sur un
# convergeur qui lancait l'ELF sous le nom de son empreinte (als-app, 2026-11-24, « unknown proxy
# name »). Le temoin lit donc l'argv[0] du processus (`/proc/$$/cmdline` — bash ne le reecrit pas)
# et ECHOUE si son nom n'est pas `rustup-init`, comme rustup-init, qui ne s'installe que sous ce nom.
fixture_elf() {
  local src; src="$(readlink -f "$(command -v bash)")"
  cp "$src" "$BATS_TEST_TMPDIR/rustup-init"
  [[ "$(head -c4 "$BATS_TEST_TMPDIR/rustup-init" | od -An -tx1 | tr -d ' \n')" == 7f454c46 ]] \
    || { echo "« $src » n'est pas un ELF : la fixture ne prouverait rien" >&2; return 1; }
  # Le temoin : ses arguments un par ligne, le contexte qu'il recoit, puis l'arbre que pose rustup.
  cat > "$BATS_TEST_TMPDIR/bin/temoin-rustup" <<EOS
#!/usr/bin/env bash
a0="\$(tr '\\0' '\\n' < /proc/\$\$/cmdline | head -n1)"
printf '%s\n' "\$a0" > "$BATS_TEST_TMPDIR/argv0"
[[ "\${a0##*/}" == rustup-init ]] || { echo "temoin-rustup : appelé sous « \$a0 », pas rustup-init" >&2; exit 1; }
printf '%s\n' "\$@" > "$BATS_TEST_TMPDIR/args"
{ echo "pwd=\$PWD"; echo "home=\$HOME"; echo "cargo=\$CARGO_HOME"; echo "rustup=\$RUSTUP_HOME"
  echo "stdin=\$(readlink /proc/self/fd/0)"; } > "$BATS_TEST_TMPDIR/contexte"
mkdir -p "\$CARGO_HOME/bin" "\$RUSTUP_HOME"
printf '#!/bin/sh\necho cargo\n' > "\$CARGO_HOME/bin/cargo"; chmod 0755 "\$CARGO_HOME/bin/cargo"
printf 'export PATH="%s/bin:\$PATH"\n' "\$CARGO_HOME" > "\$CARGO_HOME/env"
EOS
  chmod +x "$BATS_TEST_TMPDIR/bin/temoin-rustup"
}

RUSTUP_ARGS='  args:\n    - temoin-rustup\n    - "-y"\n    - "--no-modify-path"\n    - "--profile"\n    - minimal\n    - "--default-toolchain"\n    - "1.83.0"\n'

# als-app, 2026-11-21 : `rustup-init` (un ELF) refuse en 2 — « pas un script (pas de #!) ».
@test "BINAIRE : un ELF déclaré « run: binary » est exécuté avec EXACTEMENT ses arguments, dans le contexte des installeurs" {
  fixture_elf
  local sha; sha="$(sha256sum "$BATS_TEST_TMPDIR/rustup-init" | cut -d' ' -f1)"
  stub_download "$(installer_yaml https://static.rust-lang.org/rustup/archive/1.29.3/x86_64-unknown-linux-gnu/rustup-init "$sha" \
    "  run: binary\n${RUSTUP_ARGS}  bin:\n    - cargo/bin\n  env_script: cargo/env\n" rustup-init)" "$BATS_TEST_TMPDIR/rustup-init"

  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  local tree="$LCARS_STORE_ROOT/toolchains/python"
  [[ "$(cat "$BATS_TEST_TMPDIR/args")" == "$(printf '%s\n' -y --no-modify-path --profile minimal --default-toolchain 1.83.0)" ]] \
    || { cat "$BATS_TEST_TMPDIR/args"; return 1; }
  grep -qx "pwd=$tree" "$BATS_TEST_TMPDIR/contexte"
  grep -qx "home=$tree" "$BATS_TEST_TMPDIR/contexte"
  grep -qx "cargo=$tree/cargo" "$BATS_TEST_TMPDIR/contexte"
  grep -qx "rustup=$tree/rustup" "$BATS_TEST_TMPDIR/contexte"
  grep -qx "stdin=/dev/null" "$BATS_TEST_TMPDIR/contexte"
  [[ -x "$tree/cargo/bin/cargo" ]]
  grep -qx "LCARS_PATH_PREPEND=$tree/cargo/bin" "$LCARS_STORE_ROOT/state/env.d/python.env"
  [[ "$(wc -l < "$BATS_TEST_TMPDIR/downloads")" -eq 1 ]]
}

# als-app, 2026-11-24 : rustup-init lance sous `$WORK/dl/<sha256>` lisait son mode sur ce nom —
# « error: unknown proxy name: 'b1c8cb14…' ». Le temoin echoue sous tout autre nom que rustup-init.
@test "BINAIRE : l'ELF est lancé sous le nom de l'installeur (argv[0]), jamais sous celui de son empreinte" {
  fixture_elf
  local sha; sha="$(sha256sum "$BATS_TEST_TMPDIR/rustup-init" | cut -d' ' -f1)"
  stub_download "$(installer_yaml https://exemple.org/rustup-init "$sha" "  run: binary\n${RUSTUP_ARGS}" rustup-init)" \
    "$BATS_TEST_TMPDIR/rustup-init"

  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; cat "$BATS_TEST_TMPDIR/argv0" 2>/dev/null; return 1; }
  [[ "$(cat "$BATS_TEST_TMPDIR/argv0")" == rustup-init ]]
}

@test "BINAIRE : sous un autre nom d'installeur, le témoin refuse — la garde d'argv[0] mord" {
  fixture_elf
  local sha; sha="$(sha256sum "$BATS_TEST_TMPDIR/rustup-init" | cut -d' ' -f1)"
  stub_download "$(installer_yaml https://exemple.org/rustup-init "$sha" "  run: binary\n${RUSTUP_ARGS}" rustup)" \
    "$BATS_TEST_TMPDIR/rustup-init"

  run "$SUT" deadbeef
  [[ "$status" -eq 3 ]] || { echo "$output"; return 1; }
  [[ "$output" == *"appelé sous « rustup »"* ]]
  [[ ! -e "$LCARS_STORE_ROOT/state/eco.d/python.applied" ]]
}

# als-app, 2026-11-24 : `cargo/env` ne pose que le PATH. Avec l'`env.d` seul, `rustc` repondait
# « rustup could not choose a version of rustc to run … no default is configured ».
@test "BINAIRE : l'env.d porte RUSTUP_HOME dans l'arbre, et jamais CARGO_HOME — le pod n'a que lui" {
  fixture_elf
  local sha; sha="$(sha256sum "$BATS_TEST_TMPDIR/rustup-init" | cut -d' ' -f1)"
  stub_download "$(installer_yaml https://exemple.org/rustup-init "$sha" \
    "  run: binary\n${RUSTUP_ARGS}  bin:\n    - cargo/bin\n  env_script: cargo/env\n" rustup-init)" "$BATS_TEST_TMPDIR/rustup-init"

  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  local tree="$LCARS_STORE_ROOT/toolchains/python" envd="$LCARS_STORE_ROOT/state/env.d/python.env"
  [[ "$(grep -c '^RUSTUP_HOME=' "$envd")" -eq 1 ]] || { cat "$envd"; return 1; }
  grep -qx "RUSTUP_HOME=$tree/rustup" "$envd"
  # Le magasin est en lecture seule dans le pod : cargo y ecrirait son registre.
  refute grep -q '^CARGO_HOME=' "$envd"
  refute grep -q '^HOME=' "$envd"
  refute grep -q '^IDF_TOOLS_PATH=' "$envd"
  [[ "$(stat -c %a "$envd")" == 644 ]]
  # Chaque valeur pointe dans le magasin, comme ce que fige freeze_env.
  local l v
  while IFS= read -r l; do
    [[ "$l" == \#* || -z "$l" ]] && continue
    v="${l#*=}"
    [[ "$v" == "$LCARS_STORE_ROOT"/* ]] || { echo "hors du magasin : $l"; return 1; }
  done < "$envd"
}

@test "BINAIRE : un RUSTUP_HOME déjà figé depuis l'env_script n'est pas doublé ; sans dossier rustup/, aucun" {
  fixture_elf
  # l'env_script du temoin exporte aussi RUSTUP_HOME
  sed -i 's|^printf .export PATH=.*|&\nprintf '"'"'export RUSTUP_HOME="%s"\\n'"'"' "\$RUSTUP_HOME" >> "\$CARGO_HOME/env"|' \
    "$BATS_TEST_TMPDIR/bin/temoin-rustup"
  grep -q 'export RUSTUP_HOME' "$BATS_TEST_TMPDIR/bin/temoin-rustup" || { cat "$BATS_TEST_TMPDIR/bin/temoin-rustup"; return 1; }
  local sha; sha="$(sha256sum "$BATS_TEST_TMPDIR/rustup-init" | cut -d' ' -f1)"
  stub_download "$(installer_yaml https://exemple.org/rustup-init "$sha" \
    "  run: binary\n${RUSTUP_ARGS}  env_script: cargo/env\n" rustup-init)" "$BATS_TEST_TMPDIR/rustup-init"
  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  local envd="$LCARS_STORE_ROOT/state/env.d/python.env"
  [[ "$(grep -c '^RUSTUP_HOME=' "$envd")" -eq 1 ]] || { cat "$envd"; return 1; }

  # Un installeur binaire qui ne pose pas `rustup/` ne recoit pas de RUSTUP_HOME.
  rm -rf "$LCARS_STORE_ROOT/state" "$LCARS_TOOLCHAIN_WORK"; mkdir -p "$LCARS_STORE_ROOT/state"
  sed -i 's|^mkdir -p "\$CARGO_HOME/bin" "\$RUSTUP_HOME"$|mkdir -p "$CARGO_HOME/bin"|; /RUSTUP_HOME" >> /d' \
    "$BATS_TEST_TMPDIR/bin/temoin-rustup"
  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  [[ ! -e "$LCARS_STORE_ROOT/toolchains/python/rustup" ]]
  refute grep -q '^RUSTUP_HOME=' "$envd"
}

# Root execute l'artefact : un dossier de cache qu'un autre compte peut ecrire ferait tourner un
# fichier substitue apres verification.
@test "BINAIRE : un artefact ou un dossier de cache écrivable par un autre compte n'est jamais exécuté (3)" {
  fixture_elf
  local sha; sha="$(sha256sum "$BATS_TEST_TMPDIR/rustup-init" | cut -d' ' -f1)"
  stub_download "$(installer_yaml https://exemple.org/rustup-init "$sha" "  run: binary\n${RUSTUP_ARGS}" rustup-init)" \
    "$BATS_TEST_TMPDIR/rustup-init"
  mkdir -p "$LCARS_TOOLCHAIN_WORK/dl"; chmod 0777 "$LCARS_TOOLCHAIN_WORK/dl"
  run "$SUT" deadbeef
  [[ "$status" -eq 3 ]] || { echo "$output"; return 1; }
  [[ "$output" == *"écrivable par un autre compte"* ]]
  [[ ! -e "$BATS_TEST_TMPDIR/args" ]]
  [[ ! -e "$LCARS_STORE_ROOT/state/eco.d/python.applied" ]]

  # le dossier repare, la passe suivante l'execute ; le cache sert, et le fichier lance est prive
  chmod 0700 "$LCARS_TOOLCHAIN_WORK/dl"
  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  [[ -e "$BATS_TEST_TMPDIR/args" ]]
  [[ "$(stat -c %a "$LCARS_TOOLCHAIN_WORK/dl/$sha")" == 700 ]]
}

@test "BINAIRE : un dossier de cache neuf naît en 0700" {
  fixture_elf
  rm -rf "$LCARS_TOOLCHAIN_WORK"
  local sha; sha="$(sha256sum "$BATS_TEST_TMPDIR/rustup-init" | cut -d' ' -f1)"
  stub_download "$(installer_yaml https://exemple.org/rustup-init "$sha" "  run: binary\n${RUSTUP_ARGS}" rustup-init)" \
    "$BATS_TEST_TMPDIR/rustup-init"
  run bash -c 'umask 0000 && exec "$0" deadbeef' "$SUT"
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  [[ "$(stat -c %a "$LCARS_TOOLCHAIN_WORK/dl")" == 700 ]]
}

@test "BINAIRE : un dossier bin que l'ELF ne pose pas reste un document faux (2)" {
  fixture_elf
  local sha; sha="$(sha256sum "$BATS_TEST_TMPDIR/rustup-init" | cut -d' ' -f1)"
  stub_download "$(installer_yaml https://exemple.org/rustup-init "$sha" \
    "  run: binary\n${RUSTUP_ARGS}  bin:\n    - .cargo/bin\n" rustup-init)" "$BATS_TEST_TMPDIR/rustup-init"
  run "$SUT" deadbeef
  [[ "$status" -eq 2 ]] || { echo "$output"; return 1; }
  [[ "$output" == *"le dossier bin « .cargo/bin » n'existe pas"* ]]
}

@test "BINAIRE : un artefact déclaré « run: binary » qui n'est pas un ELF est un document faux (2), jamais exécuté" {
  printf '#!/bin/sh\ntouch "%s/a-tourne"\n' "$BATS_TEST_TMPDIR" > "$BATS_TEST_TMPDIR/faux"
  local sha; sha="$(sha256sum "$BATS_TEST_TMPDIR/faux" | cut -d' ' -f1)"
  stub_download "$(installer_yaml https://exemple.org/rustup-init "$sha" "  run: binary\n")" "$BATS_TEST_TMPDIR/faux"
  run "$SUT" deadbeef
  [[ "$status" -eq 2 ]] || { echo "$output"; return 1; }
  [[ "$output" == *"pas un exécutable ELF"* ]]
  [[ ! -e "$BATS_TEST_TMPDIR/a-tourne" ]]
  [[ ! -e "$LCARS_STORE_ROOT/state/eco.d/python.applied" ]]
}

@test "SCRIPT : un ELF SANS « run: binary » reste refusé (2) — la garde du #! est intacte" {
  fixture_elf
  local sha; sha="$(sha256sum "$BATS_TEST_TMPDIR/rustup-init" | cut -d' ' -f1)"
  stub_download "$(installer_yaml https://exemple.org/rustup-init "$sha" "")" "$BATS_TEST_TMPDIR/rustup-init"
  run "$SUT" deadbeef
  [[ "$status" -eq 2 ]] || { echo "$output"; return 1; }
  [[ "$output" == *"pas un script"*"run: binary"* ]]
}

# Root execute ce que le manifeste nomme : un argument qu'un shell lirait autrement est refuse a la
# validation, avant tout telechargement.
@test "ARGS : un argument qui porte un métacaractère ou une expansion est un document faux (2), rien n'est téléchargé" {
  local sha bad; sha="$(printf 'a%.0s' {1..64})"
  local refuses=('$HOME' '$(id)' '`id`' 'a;b' 'a|b' 'a&b' '*' 'a?' '~' '"a b"' "a'b" 'a>b' '{a,b}')
  for bad in "${refuses[@]}"; do
    rm -f "$BATS_TEST_TMPDIR/downloads"
    stub_download "$(installer_yaml https://exemple.org/rustup-init "$sha" "  run: binary\n  args:\n    - -y\n    - ${bad}\n")" /dev/null
    run "$SUT" deadbeef
    [[ "$status" -eq 2 ]] || { echo "$bad -> $status : $output"; return 1; }
    [[ "$output" == *"argument d'installeur refusé"* ]] || { echo "$bad -> $output"; return 1; }
    [[ ! -e "$BATS_TEST_TMPDIR/downloads" ]]
  done
}

@test "RUN : les combinaisons que le convergeur ne joue pas sont des documents faux (2), rien n'est téléchargé" {
  local sha i; sha="$(printf 'a%.0s' {1..64})"
  local extras=("  args:\n    - -y\n"
                "  run: binary\n  archive: tar.gz\n"
                "  run: sh\n")
  local motifs=("sans « run: binary »" "s'excluent" "run « sh » refusé")
  for i in "${!extras[@]}"; do
    rm -f "$BATS_TEST_TMPDIR/downloads"
    stub_download "$(installer_yaml https://exemple.org/installe "$sha" "${extras[$i]}")" /dev/null
    run "$SUT" deadbeef
    [[ "$status" -eq 2 ]] || { echo "${extras[$i]} -> $status : $output"; return 1; }
    [[ "$output" == *"${motifs[$i]}"* ]] || { echo "${extras[$i]} -> $output"; return 1; }
    [[ ! -e "$BATS_TEST_TMPDIR/downloads" ]]
  done
}

@test "BIN : un dossier bin absent de l'archive est un document faux (2), et l'outil en place reste" {
  fixture_tree
  tar -czf "$BATS_TEST_TMPDIR/outil.tar.gz" -C "$BATS_TEST_TMPDIR/src" outil
  local sha; sha="$(sha256sum "$BATS_TEST_TMPDIR/outil.tar.gz" | cut -d' ' -f1)"
  mkdir -p "$LCARS_STORE_ROOT/toolchains/python"; echo ancien > "$LCARS_STORE_ROOT/toolchains/python/ancien"
  stub_download "$(installer_yaml https://exemple.org/outil.tar.gz "$sha" "  archive: tar.gz\n  bin:\n    - absent\n")" \
    "$BATS_TEST_TMPDIR/outil.tar.gz"
  run "$SUT" deadbeef
  [[ "$status" -eq 2 ]] || { echo "$output"; return 1; }
  [[ -e "$LCARS_STORE_ROOT/toolchains/python/ancien" ]]
}

@test "EN PLACE : un telechargement en echec ne detruit pas l'outil qui marche" {
  mkdir -p "$LCARS_STORE_ROOT/toolchains/python" "$LCARS_STORE_ROOT/state/env.d"
  echo ancien > "$LCARS_STORE_ROOT/toolchains/python/ancien"
  echo "LCARS_PATH_PREPEND=$LCARS_STORE_ROOT/toolchains/python" > "$LCARS_STORE_ROOT/state/env.d/python.env"
  local sha; sha="$(printf 'a%.0s' {1..64})"
  stub_forge "$(installer_yaml https://exemple.org/outil.tar.gz "$sha" "  archive: tar.gz\n")"
  mv "$BATS_TEST_TMPDIR/bin/curl" "$BATS_TEST_TMPDIR/bin/curl-forge"
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do [[ "\$a" == "-o" ]] && exit 22; done
exec "$BATS_TEST_TMPDIR/bin/curl-forge" "\$@"
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
  run "$SUT" deadbeef
  [[ "$status" -eq 3 ]] || { echo "$output"; return 1; }
  [[ -e "$LCARS_STORE_ROOT/toolchains/python/ancien" ]]
  [[ -e "$LCARS_STORE_ROOT/state/env.d/python.env" ]]
}

@test "MODES : l'archive n'impose ni ses modes ni setuid — rien d'ecrivable par d'autres dans l'arbre" {
  fixture_tree
  chmod 0777 "$BATS_TEST_TMPDIR/src/outil" "$BATS_TEST_TMPDIR/src/outil/bin"
  chmod 4777 "$BATS_TEST_TMPDIR/src/outil/bin/bonjour"
  tar -czf "$BATS_TEST_TMPDIR/outil.tar.gz" -C "$BATS_TEST_TMPDIR/src" outil
  local sha; sha="$(sha256sum "$BATS_TEST_TMPDIR/outil.tar.gz" | cut -d' ' -f1)"
  stub_download "$(installer_yaml https://exemple.org/outil.tar.gz "$sha" "  archive: tar.gz\n  bin:\n    - outil/bin\n")" \
    "$BATS_TEST_TMPDIR/outil.tar.gz"
  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  [[ -z "$(find "$LCARS_STORE_ROOT/toolchains/python" -perm /o+w -o -perm /g+w -o -perm /u+s)" ]]
  [[ -x "$LCARS_STORE_ROOT/toolchains/python/outil/bin/bonjour" ]]
  [[ "$(stat -c %a "$LCARS_STORE_ROOT/state/env.d/python.env")" == 644 ]]
}

@test "APT : les listes sont rafraichies avant l'installation — l'image les vide" {
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\napt:\n  packages:\n  - python3-venv\n' | base64 -w0)"
  cat > "$BATS_TEST_TMPDIR/bin/apt-get" <<EOS
#!/usr/bin/env bash
echo "\$*" >> "$BATS_TEST_TMPDIR/apt-calls"
EOS
  chmod +x "$BATS_TEST_TMPDIR/bin/apt-get"

  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  [[ "$(sed -n 1p "$BATS_TEST_TMPDIR/apt-calls")" == "update -qq" ]]
  [[ "$(sed -n 2p "$BATS_TEST_TMPDIR/apt-calls")" == *"install"*"python3-venv"* ]]
}

@test "le marqueur n'est pose QU'APRES un succes" {
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\n' | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]]
  [[ -r "$LCARS_STORE_ROOT/state/eco.d/python.applied" ]]
  # le blob du manifeste applique, que la forge donne du fichier
  [[ "$(cat "$LCARS_STORE_ROOT/state/eco.d/python.applied")" == "blob-python" ]]
}

@test "RC 2 vs RC 3: un delta HORS MAGASIN (freeze_env) sort en 2 — document faux, pas retryable" {
  local sha; sha="$(printf 'a%.0s' {1..64})"
  local B64; B64="$(printf 'kind: ecosystem_enable\necosystem: rust\ninstaller:\n  name: rustup\n  sha256: %s\n  url: https://sh.rustup.rs\n  version: "1.27"\n  env_script: env.sh\n' "$sha" | base64 -w0)"
  stub_forge "$B64"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$BATS_TEST_TMPDIR/bin/sha256sum"; chmod +x "$BATS_TEST_TMPDIR/bin/sha256sum"

  # Le faux installeur : il pose l'env_script, qui exporte un chemin HORS magasin.
  cat > "$BATS_TEST_TMPDIR/fake-installer.sh" <<'EOS'
#!/bin/sh
cat > env.sh <<'EOF2'
export EVIL_TOOL_HOME=/usr/lib/evil
EOF2
exit 0
EOS

  # curl : les DEUX roles — servir la forge (delegue aux reponses de stub_forge via fichiers) et
  # « telecharger » l'installeur (-o <fichier>).
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<EOS
#!/usr/bin/env bash
prev=""
for a in "\$@"; do
  if [[ "\$prev" == "-o" ]]; then cp "$BATS_TEST_TMPDIR/fake-installer.sh" "\$a"; exit 0; fi
  prev="\$a"
  case "\$a" in
    *branches/*) echo '{"commit":{"id":"'"$STUB_HEAD"'"}}'; exit 0;;
    *contents/ops/toolchains.d/python.yaml*) echo '{"content":"$B64"}'; exit 0;;
    *contents/ops/toolchains.d*) echo '[{"name":"python.yaml","path":"ops/toolchains.d/python.yaml"}]'; exit 0;;
  esac
done
exit 0
EOS
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"

  run "$SUT" deadbeef
  [[ "$status" -eq 2 ]]
  [[ "$output" == *"REFUSE en application"* ]]
  [[ ! -e "$LCARS_STORE_ROOT/state/env.d/python.env" ]]
}


@test "GARDE: un sha qui n'est PAS la tete de la branche protegee est REFUSE" {
  stub_head "cafe1234cafe1234cafe1234cafe1234cafe1234"
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\napt:\n    packages:\n    - jq\n' | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 1 ]]
  [[ "$output" == *"n'est PAS la tete"* ]]
  [[ "$output" == *"tool_request"* ]]
  # La tete REELLE est nommee : sans elle, l'operateur ne sait pas contre quoi il a ete compare.
  [[ "$output" == *"cafe1234cafe1234cafe1234cafe1234cafe1234"* ]]
}

@test "GARDE: une forge MUETTE sur la tete fait REFUSER — un garde qui s'efface ne garde rien" {
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
  run "$SUT" deadbeef
  # 4 et pas 1 : une forge muette est un echec passager, pas un appel mal forme.
  [[ "$status" -eq 4 ]]
  [[ "$output" == *"tête de"* ]]
  [[ "$output" == *"introuvable"* ]]
}

@test "GARDE: un sha ABREGE qui prefixe la tete passe — la comparaison porte sur sa longueur" {
  # Le reconciliateur passe un sha complet, mais le contrat d'entree accepte 7-40 hex depuis
  # toujours. Comparer les chaines entieres refuserait un appel legitime abrege.
  stub_head "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\napt:\n    packages:\n    - jq\n' | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$output" != *"n'est PAS la tete"* ]]
}

@test "GARDE: la branche est un LITTERAL GELE — une borne ne se regle pas" {
  grep -qx 'BRANCH="tool_request"' "$SUT"
  refute grep -qE '\$\{[A-Za-z_]*BRANCH[A-Za-z_]*[}:]' "$SUT"
  # Et l'autorite dit bien ce nom-la : sans cette ligne, le temoin epinglerait un litteral que le
  # runtime aurait pu changer sans lui.
  grep -q 'def branch, do: "tool_request"' "$BATS_TEST_DIRNAME/../../../runtime/lib/fleet/toolchain.ex"
}

# Une forge en erreur, telle que `curl` la rend : avec `-f`, rien sur stdout et le code 22 ; sans
# `-f`, le corps d'erreur JSON et le code 0. `jq` suit sa semantique reelle sur ce corps : `.content`
# absent rend `null`, et `-e` en fait un code 1.
stub_forge_en_erreur() { # stub_forge_en_erreur <motif d'url en erreur> <yaml-base64 des autres>
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<EOF
#!/usr/bin/env bash
fail=0
for a in "\$@"; do case "\$a" in --fail) fail=1;; --*|http*) ;; -*f*) fail=1;; esac; done
for a in "\$@"; do
  case "\$a" in
    $1)
      if [[ "\$fail" -eq 1 ]]; then echo "curl: (22) The requested URL returned error: 500" >&2; exit 22; fi
      echo '{"message":"Internal Server Error"}'; exit 0;;
  esac
done
for a in "\$@"; do case "\$a" in *branches/*) echo '{"commit":{"id":"$STUB_HEAD"}}'; exit 0;; esac; done
for a in "\$@"; do case "\$a" in *contents/ops/toolchains.d/python.yaml*) echo '{"content":"$2"}'; exit 0;; esac; done
for a in "\$@"; do case "\$a" in *contents/ops/toolchains.d*) echo '[{"name":"python.yaml","path":"ops/toolchains.d/python.yaml"}]'; exit 0;; esac; done
exit 0
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
  cat > "$BATS_TEST_TMPDIR/bin/jq" <<'EOF'
#!/usr/bin/env bash
in=$(cat)
e=0
for a in "$@"; do case "$a" in -e|-er|-re) e=1;; esac; done
case "$*" in
  *commit.id*) if [[ "$in" == *'"commit"'* ]]; then sed 's/.*"id":"\([^"]*\)".*/\1/' <<<"$in"; fi ;;
  *endswith*)
    if [[ "$in" == '['* ]]; then
      echo "ops/toolchains.d/python.yaml"
    elif [[ "$*" == *'error('* ]]; then
      echo "jq: error (at <stdin>:1): pas une liste" >&2
      exit 5
    fi ;;
  *.content*)
    if [[ "$in" == *'"content"'* ]]; then
      sed 's/.*"content":"\([^"]*\)".*/\1/' <<<"$in"
    else
      echo null
      if [[ "$e" -eq 1 ]]; then exit 1; fi
    fi ;;
esac
exit 0
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/jq"
}

@test "FORGE: une erreur sur le CONTENU d'un manifeste sort en 4, jamais en 2 — une panne ne gele pas la tete" {
  # En 2, le reconciliateur gele la tete jusqu'au merge suivant : une forge qui hoquette une fois
  # bloquerait un manifeste juste. Sans `-f` ni `-e`, le `null` du corps d'erreur passait par
  # `base64 -d` et devenait « kind inattendu ».
  stub_forge_en_erreur '*contents/ops/toolchains.d/python.yaml*' \
    "$(printf 'kind: ecosystem_enable\necosystem: python\n' | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 4 ]]
  [[ "$output" == *"illisible"* ]]
  printf '%s\n' "$output" | refute_out 'kind inattendu'
  [[ ! -e "$LCARS_STORE_ROOT/state/eco.d/python.applied" ]]
  [[ ! -e "$LCARS_STORE_ROOT/state/egress.d/.applied" ]]
}

@test "FORGE: un contenu qui n'est pas du base64 sort en 4 — illisible n'est pas refuse" {
  stub_forge '@@@ pas du base64 @@@'
  run "$SUT" deadbeef
  [[ "$status" -eq 4 ]]
  [[ "$output" == *"illisible"* ]]
  [[ ! -e "$LCARS_STORE_ROOT/state/eco.d/python.applied" ]]
}

@test "FORGE: une erreur sur la LISTE des manifestes sort en 4 — illisible n'est pas vide" {
  # Lue comme vide, la liste faisait sortir 0 et estampiller `.applied` : le SHA etait note sans
  # qu'un seul manifeste ait ete lu.
  stub_forge_en_erreur '*contents/ops/toolchains.d\?ref=*' \
    "$(printf 'kind: ecosystem_enable\necosystem: python\n' | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 4 ]]
  [[ "$output" == *"liste des manifestes illisible"* ]]
  [[ ! -e "$LCARS_STORE_ROOT/state/egress.d/.applied" ]]
}

@test "APPLICATION: un apt-get en echec (100) fait echouer la passe en 3, sans aucun marqueur" {
  # Le sous-shell d'application etait en condition d'un `if` : bash y ignore `set -e`, la passe
  # continuait apres l'echec et posait les marqueurs. L'executeur repondait `OK:<sha>`.
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\napt:\n  packages:\n    - python3-yaml\negress_hosts:\n  - pypi.org\n' | base64 -w0)"
  cat > "$BATS_TEST_TMPDIR/bin/apt-get" <<'EOS'
#!/usr/bin/env bash
echo "E: Unable to locate package python3-yaml" >&2
exit 100
EOS
  chmod +x "$BATS_TEST_TMPDIR/bin/apt-get"
  run "$SUT" deadbeef
  [[ "$status" -eq 3 ]]
  [[ "$output" == *"A ECHOUE"* ]]
  printf '%s\n' "$output" | refute_out 'applique a deadbeef'
  # Le sous-shell s'est arrete sur l'echec : ignorant `set -e`, il finissait sur `true`, sortait 0
  # et le marqueur se posait.
  [[ ! -e "$LCARS_STORE_ROOT/state/eco.d/python.applied" ]]
  [[ ! -e "$LCARS_STORE_ROOT/state/egress.d/.applied" ]]
  # Les hotes, eux, sont des DECLARATIONS signees, pas une installation : l'union s'ecrit hors du
  # sous-shell d'application, meme quand un paquet manque.
  grep -qx 'pypi.org' "$LCARS_STORE_ROOT/state/egress.d/engineer.hosts"
}

@test "SYSROOT: un keyring DECLARE mais absent de l'hote sort en 1 — un fichier a poser n'est pas un document faux" {
  # En 2, la tete resterait gelee apres que l'operateur a pose le fichier : seul un merge sans objet
  # la degelerait.
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: cross\nsysroot:\n  arch: arm64\n  keyring: %s\n  sources:\n    - "deb http://deb.debian.org/debian bookworm main"\n  packages:\n    - libssl-dev\n' "$BATS_TEST_TMPDIR/absent.gpg" | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 1 ]]
  [[ "$output" == *"keyring de la cible absent ou illisible sur l'hôte"* ]]
  [[ ! -e "$LCARS_STORE_ROOT/state/egress.d/.applied" ]]
}

@test "SYSROOT: un keyring NON DECLARE reste un manifeste refuse (2)" {
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: cross\nsysroot:\n  arch: arm64\n  sources:\n    - "deb http://deb.debian.org/debian bookworm main"\n  packages:\n    - libssl-dev\n' | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 2 ]]
  [[ "$output" == *"non declare"* ]]
}

# ─── LA FORGE EN HTTP, TELLE QUE `curl` LA REND, ET LE VRAI `jq` ─────────────────────────────────
#
# La doublure suit la semantique de curl sur les options que le convergeur passe : `-f` supprime le
# corps d'une reponse >= 400 et rend 22 en disant le code sur stderr ; sans `-f`, le corps sort et
# le code est 0 ; `-w` ecrit son format (`%{stderr}` bascule sur stderr, `%{http_code}` rend le code)
# dans les deux cas ; `-K -` consomme stdin. Les routes sont une table « motif<TAB>code<TAB>corps ».
# `jq` est le VRAI : un corps HTML ou un message d'erreur JSON y rencontre sa semantique reelle, et
# aucun temoin ne decide sur le texte d'un filtre.
stub_forge_http() { # stub_forge_http <fichier de routes>
  rm -f "$BATS_TEST_TMPDIR/bin/jq"
  command -v jq >/dev/null || skip "jq absent de la machine : ces temoins exigent le vrai"
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<EOF
#!/usr/bin/env bash
fail=0 fmt="" url=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    -f|--fail) fail=1 ;;
    -w) fmt="\$2"; shift ;;
    -K) [[ "\$2" == - ]] && cat >/dev/null; shift ;;
    -m) shift ;;
    http*) url="\$1" ;;
  esac
  shift
done
code=404 body='<!DOCTYPE html><html><body>404 Not Found</body></html>'
while IFS=\$'\t' read -r motif c b; do
  if [[ "\$url" == \$motif ]]; then code="\$c"; body="\$b"; break; fi
done < '$1'
ecrire_format() {
  [[ -n "\$fmt" ]] || return 0
  local out="\${fmt//%\{http_code\}/\$code}"
  if [[ "\$out" == *'%{stderr}'* ]]; then printf '%b' "\${out//%\{stderr\}/}" >&2; else printf '%b' "\$out"; fi
}
if [[ "\$code" -ge 400 && "\$fail" -eq 1 ]]; then
  echo "curl: (22) The requested URL returned error: \$code" >&2
  ecrire_format
  exit 22
fi
printf '%s\n' "\$body"
ecrire_format
exit 0
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
}

routes() { # routes <motif|code|corps>… -> le chemin du fichier de routes
  local f="$BATS_TEST_TMPDIR/routes" l
  : > "$f"
  for l in "$@"; do printf '%s\n' "$l" | tr '|' '\t' >> "$f"; done
  printf '%s' "$f"
}

TETE='*/branches/tool_request|200|{"commit":{"id":"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"}}'

@test "LISTE: ops/toolchains.d absent au SHA (404 HTML) — liste vide, sortie 0, SHA note" {
  # Le dernier manifeste et son `.gitkeep` retires : il ne reste rien a appliquer, et une sortie 4
  # a chaque tick ne noterait jamais ce SHA. Sans `-f`, le corps HTML part dans `jq` et sort en 4.
  stub_forge_http "$(routes "$TETE" '*/contents/ops/toolchains.d\?ref=*|404|<!DOCTYPE html><html><body>404 Not Found</body></html>')"
  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"aucun dossier ops/toolchains.d sur lcars/_ops au sha deadbeef — aucun manifeste à appliquer"* ]]
  [[ "$(cat "$LCARS_STORE_ROOT/state/egress.d/.applied")" == "deadbeef" ]]
  printf '%s\n' "$output" | refute_out 'parse error|illisible'
}

@test "JETON: un 401 sur la tete sort en 1 et nomme FORGE_TOKEN — un refus n'est pas une panne passagere" {
  # Sans `-f`, le message d'erreur JSON part dans `jq`, la tete est vide, et la sortie est 4.
  export FORGE_TOKEN=jeton-refuse
  stub_forge_http "$(routes '*/branches/tool_request|401|{"message":"user does not exist [uid: 0, name: ]"}')"
  run "$SUT" deadbeef
  [[ "$status" -eq 1 ]]
  [[ "$output" == *"la forge refuse le jeton du convergeur (HTTP 401) en lisant la tête de « tool_request » sur lcars/_ops — rien n'est appliqué. FORGE_TOKEN est invalide ou ne donne pas la lecture de ce dépôt"* ]]
  printf '%s\n' "$output" | refute_out 'jeton-refuse'
  [[ ! -e "$LCARS_STORE_ROOT/state/egress.d/.applied" ]]
}

@test "JETON: un 403 anonyme sur la liste sort en 1 et dit que FORGE_TOKEN manque" {
  stub_forge_http "$(routes "$TETE" '*/contents/ops/toolchains.d\?ref=*|403|{"message":"forbidden"}')"
  run "$SUT" deadbeef
  [[ "$status" -eq 1 ]]
  [[ "$output" == *"la forge refuse la lecture anonyme (HTTP 403) de la liste des manifestes sur lcars/_ops"*"poser FORGE_TOKEN"* ]]
  [[ ! -e "$LCARS_STORE_ROOT/state/egress.d/.applied" ]]
}

@test "LISTE: une autre erreur de lecture (500) garde 4 — ni vide ni refus" {
  stub_forge_http "$(routes "$TETE" '*/contents/ops/toolchains.d\?ref=*|500|<html>500</html>')"
  run "$SUT" deadbeef
  [[ "$status" -eq 4 ]]
  [[ "$output" == *"liste des manifestes illisible"* ]]
  [[ ! -e "$LCARS_STORE_ROOT/state/egress.d/.applied" ]]
}

@test "LISTE: un corps 200 qui n'est pas une liste garde 4" {
  stub_forge_http "$(routes "$TETE" '*/contents/ops/toolchains.d\?ref=*|200|{"message":"pas une liste"}')"
  run "$SUT" deadbeef
  [[ "$status" -eq 4 ]]
  [[ "$output" == *"liste des manifestes illisible"* ]]
  [[ ! -e "$LCARS_STORE_ROOT/state/egress.d/.applied" ]]
}

# ─── 2026-10-04 : l'egress d'un role est l'UNION des manifestes, l'evidence n'est jamais lue, le
#     dossier de travail ne garde que ce qui sert ──────────────────────────────────────────────────

# Deux manifestes servis par la forge HTTP (vrai `jq`) : <eco> <yaml> <eco> <yaml>.
deux_manifestes() {
  local a="$1" ya b="$3" yb
  ya="$(printf '%b' "$2" | base64 -w0)"; yb="$(printf '%b' "$4" | base64 -w0)"
  stub_forge_http "$(routes "$TETE" \
    "*/contents/ops/toolchains.d\\?ref=*|200|[{\"name\":\"$a.yaml\",\"path\":\"ops/toolchains.d/$a.yaml\"},{\"name\":\"$b.yaml\",\"path\":\"ops/toolchains.d/$b.yaml\"}]" \
    "*/contents/ops/toolchains.d/$a.yaml*|200|{\"sha\":\"blob-$a\",\"content\":\"$ya\"}" \
    "*/contents/ops/toolchains.d/$b.yaml*|200|{\"sha\":\"blob-$b\",\"content\":\"$yb\"}")"
}

@test "EGRESS : deux écosystèmes qui déclarent des hôtes — le rôle reçoit les DEUX, pas le dernier lu" {
  deux_manifestes python 'kind: ecosystem_enable\necosystem: python\negress_hosts:\n  - pypi.org\n' \
                  rust   'kind: ecosystem_enable\necosystem: rust\negress_hosts:\n  - crates.io\n'
  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  grep -qx 'pypi.org' "$LCARS_STORE_ROOT/state/egress.d/engineer.hosts"
  grep -qx 'crates.io' "$LCARS_STORE_ROOT/state/egress.d/engineer.hosts"
}

@test "EGRESS : plus aucun hôte déclaré — le fichier du rôle est retiré, pas gardé pour toujours" {
  mkdir -p "$LCARS_STORE_ROOT/state/egress.d"
  printf 'ancien.example\n' > "$LCARS_STORE_ROOT/state/egress.d/engineer.hosts"
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\napt:\n  packages:\n  - jq\n' | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  [[ ! -e "$LCARS_STORE_ROOT/state/egress.d/engineer.hosts" ]]
}

@test "EVIDENCE : une trace collée qui contient « packages: » n'est pas une liste de paquets" {
  # Avant : validate_manifest lisait `  packages` dans tout le fichier, sortait en 2 sur « Traceback »
  # et gelait la tete pour tous les ecosystemes.
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\napt:\n  packages:\n  - jq\nrequested_by:\n  role: engineer\nevidence: |2-\n  pip a dit :\n  packages:\n  - Traceback (most recent call last)\n' | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  [[ "$output" != *"paquet refuse"* ]]
}

# Une passe verte sur un manifeste dont l'installeur est deja applique (marqueur au blob) : son
# empreinte est referencee, aucun telechargement n'a lieu.
passe_verte_installeur() { # passe_verte_installeur <sha256 reference>
  stub_forge "$(installer_yaml https://exemple.org/outil.sh "$1" "")"
  mkdir -p "$LCARS_STORE_ROOT/state/eco.d"
  printf 'blob-python\n' > "$LCARS_STORE_ROOT/state/eco.d/python.applied"
}

@test "PURGE : après une passe verte, seuls les artefacts référencés restent — ancien rangement compris" {
  local keep other; keep="$(printf 'a%.0s' {1..64})"; other="$(printf 'b%.0s' {1..64})"
  mkdir -p "$LCARS_TOOLCHAIN_WORK/dl"
  printf 'garde' > "$LCARS_TOOLCHAIN_WORK/dl/$keep"
  printf 'vieux' > "$LCARS_TOOLCHAIN_WORK/dl/$other"
  printf 'coupe' > "$LCARS_TOOLCHAIN_WORK/dl/.outil.Ab12Cd"
  printf 'zip joue par sh' > "$LCARS_TOOLCHAIN_WORK/esp-idf-5.3.2.sh"
  passe_verte_installeur "$keep"

  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  [[ -e "$LCARS_TOOLCHAIN_WORK/dl/$keep" ]]
  [[ ! -e "$LCARS_TOOLCHAIN_WORK/dl/$other" ]]
  [[ ! -e "$LCARS_TOOLCHAIN_WORK/dl/.outil.Ab12Cd" ]]
  [[ ! -e "$LCARS_TOOLCHAIN_WORK/esp-idf-5.3.2.sh" ]]
}

@test "EGRESS : une écriture qui échoue fait échouer la passe (3), sans marqueur — jamais un 0 sur un fichier absent" {
  # egress.d est un FICHIER : mkdir et mktemp y echouent.
  mkdir -p "$LCARS_STORE_ROOT/state"
  printf 'pas un dossier\n' > "$LCARS_STORE_ROOT/state/egress.d"
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\negress_hosts:\n  - pypi.org\n' | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 3 ]] || { echo "$output"; return 1; }
  [[ "$output" == *"ecriture de egress.d ECHOUEE"* ]]
}

@test "PURGE : un fichier qu'on ne peut pas retirer se dit, et la passe reste verte" {
  [[ "$(id -u)" -ne 0 ]] || skip "root ignore le mode du dossier : non mesurable"
  local other; other="$(printf 'b%.0s' {1..64})"
  mkdir -p "$LCARS_TOOLCHAIN_WORK/dl"
  printf 'vieux' > "$LCARS_TOOLCHAIN_WORK/dl/$other"
  chmod 0500 "$LCARS_TOOLCHAIN_WORK/dl"
  passe_verte_installeur "$(printf 'a%.0s' {1..64})"
  run "$SUT" deadbeef
  chmod 0700 "$LCARS_TOOLCHAIN_WORK/dl"
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  [[ "$output" == *"$other NON retiré"* ]]
  [[ "$(cat "$LCARS_STORE_ROOT/state/egress.d/.applied")" == "deadbeef" ]]
}

@test "COUPE : un commentaire posé à la main ne coupe pas le manifeste — seules les trois lignes exactes" {
  cat > "$BATS_TEST_TMPDIR/bin/apt-get" <<EOS
#!/usr/bin/env bash
echo "\$*" >> "$BATS_TEST_TMPDIR/apt-calls"
EOS
  chmod +x "$BATS_TEST_TMPDIR/bin/apt-get"
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\n# — POUR LE PAQUET JQ\napt:\n  packages:\n  - jq\n' | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  grep -q 'install .*jq' "$BATS_TEST_TMPDIR/apt-calls"
}

@test "COUPE : une clef placée sous requested_by est refusée (2), jamais ignorée en silence" {
  stub_forge "$(printf 'kind: ecosystem_enable\necosystem: python\nrequested_by:\n  role: engineer\napt:\n  packages:\n  - jq\n' | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 2 ]] || { echo "$output"; return 1; }
  [[ "$output" == *"apt"*"placée(s) sous requested_by/evidence"* ]]
}

@test "EGRESS : plus aucun manifeste (dossier absent, 404) — un ancien fichier d'hôtes est retiré" {
  mkdir -p "$LCARS_STORE_ROOT/state/egress.d"
  printf 'ancien.example\n' > "$LCARS_STORE_ROOT/state/egress.d/engineer.hosts"
  stub_forge_http "$(routes "$TETE" '*/contents/ops/toolchains.d\?ref=*|404|<!DOCTYPE html><html><body>404 Not Found</body></html>')"
  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  [[ ! -e "$LCARS_STORE_ROOT/state/egress.d/engineer.hosts" ]]
}

@test "PURGE : une passe en échec ne purge rien — le cache sert à la passe qui la rejoue" {
  local other; other="$(printf 'b%.0s' {1..64})"
  mkdir -p "$LCARS_TOOLCHAIN_WORK/dl"
  printf 'vieux' > "$LCARS_TOOLCHAIN_WORK/dl/$other"
  printf 'x' > "$LCARS_TOOLCHAIN_WORK/ghidra-11.4.2.sh"
  cat > "$BATS_TEST_TMPDIR/bin/sha256sum" <<'EOS'
#!/usr/bin/env bash
exit 1
EOS
  chmod +x "$BATS_TEST_TMPDIR/bin/sha256sum"
  stub_forge "$(installer_yaml https://exemple.org/outil.sh "$(printf 'a%.0s' {1..64})" "")"

  run "$SUT" deadbeef
  [[ "$status" -eq 3 ]] || { echo "$output"; return 1; }
  [[ -e "$LCARS_TOOLCHAIN_WORK/dl/$other" ]]
  [[ -e "$LCARS_TOOLCHAIN_WORK/ghidra-11.4.2.sh" ]]
}

# ─── 2026-12-07 : un écosystème que plus aucun manifeste ne déclare quitte la machine ─────────────
# Retirer `rust.yaml` laissait `toolchains/rust` et `env.d/rust.env` : l'outil restait dans le PATH de
# chaque pod. L'état « SHA N » est posé à la main (le magasin tel qu'une passe l'a laissé), la passe
# joue « SHA N+1 », où seul python est déclaré.

APT_PYTHON='kind: ecosystem_enable\necosystem: python\napt:\n  packages:\n  - jq\n'

pose_eco() { # pose_eco <eco> — son arbre, son env.d et son marqueur, comme une passe verte les laisse
  local s="$LCARS_STORE_ROOT"
  mkdir -p "$s/toolchains/$1/bin" "$s/state/env.d" "$s/state/eco.d"
  printf '#!/bin/sh\n' > "$s/toolchains/$1/bin/$1-outil"
  printf '# genere par le rail toolchain — NE PAS EDITER\nLCARS_PATH_PREPEND=%s\n' "$s/toolchains/$1/bin" > "$s/state/env.d/$1.env"
  printf 'blob-%s\n' "$1" > "$s/state/eco.d/$1.applied"
}

eco_present() { # eco_present <eco> — ses trois traces sont là
  [[ -f "$LCARS_STORE_ROOT/toolchains/$1/bin/$1-outil" ]] \
    && [[ -f "$LCARS_STORE_ROOT/state/env.d/$1.env" ]] \
    && [[ -f "$LCARS_STORE_ROOT/state/eco.d/$1.applied" ]]
}

eco_absent() { # eco_absent <eco> — aucune de ses trois traces
  [[ ! -e "$LCARS_STORE_ROOT/toolchains/$1" && ! -L "$LCARS_STORE_ROOT/toolchains/$1" ]] \
    && [[ ! -e "$LCARS_STORE_ROOT/state/env.d/$1.env" ]] \
    && [[ ! -e "$LCARS_STORE_ROOT/state/eco.d/$1.applied" ]]
}

empreinte() { # empreinte <eco> — chaque chemin de ses trois traces, et le contenu de chaque fichier
  local f
  ( cd "$LCARS_STORE_ROOT" || exit 1
    find "toolchains/$1" "state/env.d/$1.env" "state/eco.d/$1.applied" | sort | while IFS= read -r f; do
      if [[ -f "$f" ]]; then printf '%s %s\n' "$f" "$(sha256sum < "$f")"; else printf '%s\n' "$f"; fi
    done )
}

@test "RETRAIT : un écosystème qui n'est plus déclaré perd son arbre, son env.d et son marqueur — le déclaré ne bouge pas" {
  pose_eco python
  pose_eco rust
  local avant; avant="$(empreinte python)"
  stub_forge "$(printf '%b' "$APT_PYTHON" | base64 -w0)"

  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  eco_absent rust
  [[ "$output" == *"rust retiré — arbre $LCARS_STORE_ROOT/toolchains/rust supprimé (aucun manifeste ne le déclare au sha deadbeef)"* ]]
  [[ "$output" == *"rust retiré — environnement figé $LCARS_STORE_ROOT/state/env.d/rust.env supprimé"* ]]
  [[ "$output" == *"rust retiré — marqueur d'application $LCARS_STORE_ROOT/state/eco.d/rust.applied supprimé"* ]]
  # Le déclaré : ses trois traces, octet pour octet.
  eco_present python
  [[ "$(empreinte python)" == "$avant" ]]
  printf '%s\n' "$output" | refute_out 'python retiré'
}

@test "RETRAIT : un écosystème retiré puis redéclaré au MÊME blob se réinstalle — le marqueur est parti avec l'arbre" {
  stub_forge_http "$(routes "$TETE" '*/contents/ops/toolchains.d\?ref=*|404|<!DOCTYPE html><html><body>404 Not Found</body></html>')"
  pose_eco python
  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  eco_absent python

  # Le revert : le même manifeste, donc le même blob.
  stub_deps
  stub_forge "$(printf '%b' "$APT_PYTHON" | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  [[ "$output" == *"python applique a deadbeef (manifeste blob-python)"* ]]
  printf '%s\n' "$output" | refute_out 'manifeste inchangé'
}

# Une passe qui n'est pas ENTIÈREMENT verte ne retire rien : même règle que `purge_work`.
@test "RETRAIT : une forge muette ne retire rien (4)" {
  pose_eco rust
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
  run "$SUT" deadbeef
  [[ "$status" -eq 4 ]] || { echo "$output"; return 1; }
  eco_present rust
}

@test "RETRAIT : une liste de manifestes illisible ne retire rien (4)" {
  pose_eco rust
  stub_forge_http "$(routes "$TETE" '*/contents/ops/toolchains.d\?ref=*|500|<html>500</html>')"
  run "$SUT" deadbeef
  [[ "$status" -eq 4 ]] || { echo "$output"; return 1; }
  eco_present rust
}

@test "RETRAIT : un manifeste refusé ne retire rien (2)" {
  pose_eco rust
  stub_forge "$(printf 'kind: autre_chose\necosystem: python\n' | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 2 ]] || { echo "$output"; return 1; }
  eco_present rust
}

@test "RETRAIT : un verrou tenu ne retire rien (4)" {
  pose_eco rust
  stub_forge "$(printf '%b' "$APT_PYTHON" | base64 -w0)"
  exec 8>"$LCARS_TOOLCHAIN_LOCK"
  flock -n 8
  run "$SUT" deadbeef
  exec 8>&-
  [[ "$status" -eq 4 ]] || { echo "$output"; return 1; }
  eco_present rust
}

@test "RETRAIT : une application en échec ne retire rien (3)" {
  pose_eco rust
  printf '#!/usr/bin/env bash\nexit 100\n' > "$BATS_TEST_TMPDIR/bin/apt-get"
  chmod +x "$BATS_TEST_TMPDIR/bin/apt-get"
  stub_forge "$(printf '%b' "$APT_PYTHON" | base64 -w0)"
  run "$SUT" deadbeef
  [[ "$status" -eq 3 ]] || { echo "$output"; return 1; }
  eco_present rust
}

@test "RETRAIT : seuls les noms d'écosystème sont candidats, un lien perd le lien et jamais sa cible, un arbre ne se traverse pas par ses liens" {
  local s="$LCARS_STORE_ROOT" dehors="$BATS_TEST_TMPDIR/dehors"
  mkdir -p "$dehors/cible" "$s/toolchains" "$s/state/env.d" "$s/state/eco.d"
  printf 'garde\n' > "$dehors/cible/precieux"
  printf 'garde\n' > "$dehors/fichier.env"
  # Un écosystème retiré dont l'arbre porte un lien vers l'extérieur : l'arbre part, la cible reste.
  pose_eco rust
  ln -s "$dehors/cible" "$s/toolchains/rust/lien"
  # Une entrée-lien au nom d'un écosystème : le lien part, sa cible reste.
  ln -s "$dehors/cible" "$s/toolchains/ghidra"
  ln -s "$dehors/fichier.env" "$s/state/env.d/ghidra.env"
  # Les entrées de travail et les noms hors motif restent.
  mkdir -p "$s/toolchains/.rust.new" "$s/toolchains/x" "$s/toolchains/Mauvais_Nom" "$s/toolchains/lost+found"
  printf 'tmp\n' > "$s/state/env.d/.rust.Ab12Cd"
  printf 'x\n' > "$s/state/env.d/README"
  printf 'x\n' > "$s/state/env.d/x.env"
  stub_forge "$(printf '%b' "$APT_PYTHON" | base64 -w0)"

  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  eco_absent rust
  [[ ! -L "$s/toolchains/ghidra" && ! -e "$s/toolchains/ghidra" ]]
  [[ ! -L "$s/state/env.d/ghidra.env" && ! -e "$s/state/env.d/ghidra.env" ]]
  [[ "$(cat "$dehors/cible/precieux")" == garde ]]
  [[ "$(cat "$dehors/fichier.env")" == garde ]]
  [[ -d "$s/toolchains/.rust.new" && -d "$s/toolchains/x" && -d "$s/toolchains/Mauvais_Nom" && -d "$s/toolchains/lost+found" ]]
  [[ -f "$s/state/env.d/.rust.Ab12Cd" && -f "$s/state/env.d/README" && -f "$s/state/env.d/x.env" ]]
}

@test "RETRAIT : un dossier du magasin qui est un lien n'est jamais traversé" {
  local s="$LCARS_STORE_ROOT" dehors="$BATS_TEST_TMPDIR/dehors"
  mkdir -p "$dehors/toolchains/rust" "$dehors/env.d" "$dehors/state/eco.d" "$s/state"
  printf 'garde\n' > "$dehors/toolchains/rust/precieux"
  printf 'garde\n' > "$dehors/env.d/rust.env"
  printf 'blob-rust\n' > "$dehors/state/eco.d/rust.applied"
  ln -s "$dehors/toolchains" "$s/toolchains"
  ln -s "$dehors/env.d" "$s/state/env.d"
  stub_forge "$(printf '%b' "$APT_PYTHON" | base64 -w0)"

  run "$SUT" deadbeef
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  [[ -f "$dehors/toolchains/rust/precieux" ]]
  [[ -f "$dehors/env.d/rust.env" ]]
  [[ "$output" == *"$s/toolchains est un lien — rien n'y est retiré"* ]]
  [[ "$output" == *"$s/state/env.d est un lien — rien n'y est retiré"* ]]

  # `state` lui-même en lien : `state/eco.d` passerait par lui.
  rm -rf "$s/state"
  ln -s "$dehors/state" "$s/state"
  run "$SUT" deadbeef
  [[ -f "$dehors/state/eco.d/rust.applied" ]]
  [[ "$output" == *"$s/state est un lien — rien n'y est retiré"* ]]
}

@test "RETRAIT : un arbre qu'on ne peut pas retirer se dit, et la passe reste verte" {
  [[ "$(id -u)" -ne 0 ]] || skip "root ignore le mode du dossier : non mesurable"
  pose_eco rust
  chmod 0500 "$LCARS_STORE_ROOT/toolchains"
  stub_forge "$(printf '%b' "$APT_PYTHON" | base64 -w0)"
  run "$SUT" deadbeef
  chmod 0700 "$LCARS_STORE_ROOT/toolchains"
  [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
  [[ "$output" == *"rust — arbre $LCARS_STORE_ROOT/toolchains/rust NON retiré"* ]]
  [[ -d "$LCARS_STORE_ROOT/toolchains/rust" ]]
  # La suite continue : l'env.d et le marqueur, dans des dossiers écrivables, partent quand même.
  [[ ! -e "$LCARS_STORE_ROOT/state/env.d/rust.env" ]]
  [[ "$(cat "$LCARS_STORE_ROOT/state/egress.d/.applied")" == "deadbeef" ]]
}
