#!/usr/bin/env bats
# témoins de la skill Modern Web Guidance du catalogue web-demo — vendorisée telle quelle, épinglée,
# hors ligne, télémétrie coupée sur l'appel
#
# La copie (catalogues/web-demo/skills/modern-web-guidance) est l'archive npm épinglée à l'octet, aux
# modifications déclarées de son SKILL.md près ; l'outil de l'épingle (vendor/modern-web-guidance/
# vendor.sh) refuse toute autre copie. Les appels que le SKILL.md fait faire sont joués TELS QU'IL LES
# ÉCRIT, depuis un plugin composé comme les lanceurs le composent, sous une sentinelle node qui
# consigne et refuse toute connexion, résolution, requête et tout sous-processus — et, quand le noyau
# le permet, dans un namespace sans réseau.

load ../support/refute

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  CAT="$REPO/catalogues/web-demo"
  SKILL="$CAT/skills/modern-web-guidance"
  VENDOR="$CAT/vendor/modern-web-guidance"
  OUTIL="$VENDOR/vendor.sh"
  ARCHIVE="$VENDOR/modern-web-guidance-1.0.0.tgz"
  T="$BATS_TEST_TMPDIR"
}

# la copie, dupliquée pour être altérée sans toucher au catalogue
copie() { cp -a "$SKILL" "$T/copie"; }

# le SKILL.md de l'archive, à côté des tests
skill_md_archive() {
  mkdir -p "$T/archive"
  tar -xzf "$ARCHIVE" -C "$T/archive" package/skills/modern-web-guidance/SKILL.md
  printf '%s' "$T/archive/package/skills/modern-web-guidance/SKILL.md"
}

# les lignes des blocs de commande du SKILL.md de la copie
lignes_de_commande() { awk '/^```sh$/ { dedans = 1; next } /^```$/ { dedans = 0 } dedans' "$SKILL/SKILL.md"; }

BINAIRE='"$LCARS_SKILLS_PLUGIN_DIR/skills/modern-web-guidance/modern-web.mjs"'

# ─── L'épingle (critère 1) ────────────────────────────────────────────────────────────────────────

@test "épingle : modern-web-guidance 1.0.0, le sha1 et l'intégrité sha512 du registre — et l'archive les porte" {
  grep -qx 'PACKAGE=modern-web-guidance' "$VENDOR/pin"
  grep -qx 'VERSION=1.0.0' "$VENDOR/pin"
  grep -qx 'SHA1=e8d27ab97ab9fe7ba0885c9db72d53e9d8d28b9b' "$VENDOR/pin"
  grep -qx 'INTEGRITY=sha512-vafIZwC8AS6QjM2yyoflZbnc7n3/TVOMLbEMRdPTwcFy0f9/Tq8s5rJQ8UIqRt2KPl9ixravyaMR4nTGuUrcmg==' "$VENDOR/pin"
  [ "$(sha1sum "$ARCHIVE" | cut -d' ' -f1)" = e8d27ab97ab9fe7ba0885c9db72d53e9d8d28b9b ]
}

@test "épingle : la copie du catalogue est l'archive épinglée, aux modifications déclarées près" {
  run bash "$OUTIL" verify
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == "OK modern-web-guidance 1.0.0 : $SKILL est l'archive épinglée"* ]]
}

@test "épingle : une copie altérée d'UN octet est refusée, et le refus nomme le fichier" {
  copie
  printf 'x' >> "$T/copie/guides/accessibility/accessibility.md"
  run bash "$OUTIL" verify "$ARCHIVE" "$T/copie"
  [ "$status" -eq 1 ]
  [[ "$output" == *"REFUS modern-web-guidance: la copie $T/copie n'est pas l'archive"*"guides/accessibility/accessibility.md"* ]]
}

@test "épingle : un binaire de la copie altéré est refusé" {
  copie
  printf '\n' >> "$T/copie/modern-web.mjs"
  run bash "$OUTIL" verify "$ARCHIVE" "$T/copie"
  [ "$status" -eq 1 ]
  [[ "$output" == *"modern-web.mjs"* ]]
}

@test "épingle : un fichier en plus, un fichier en moins, la licence retirée — refusés" {
  copie
  : > "$T/copie/plante.mjs"
  run bash "$OUTIL" verify "$ARCHIVE" "$T/copie"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Only in $T/copie: plante.mjs"* ]]
  rm "$T/copie/plante.mjs" "$T/copie/search.mjs"
  run bash "$OUTIL" verify "$ARCHIVE" "$T/copie"
  [ "$status" -eq 1 ]
  [[ "$output" == *"search.mjs"* ]]
  rm -rf "$T/copie"; copie
  rm "$T/copie/LICENSE"
  run bash "$OUTIL" verify "$ARCHIVE" "$T/copie"
  [ "$status" -eq 1 ]
  [[ "$output" == *"LICENSE"* ]]
}

@test "épingle : un bit d'exécution perdu, un lien posé dans la copie — refusés" {
  copie
  chmod -x "$T/copie/modern-web.mjs"
  run bash "$OUTIL" verify "$ARCHIVE" "$T/copie"
  [ "$status" -eq 1 ]
  [[ "$output" == *"modern-web.mjs : bit d'exécution 0, l'archive dit 1"* ]]
  chmod +x "$T/copie/modern-web.mjs"
  ln -s /etc/passwd "$T/copie/guides/lien"
  run bash "$OUTIL" verify "$ARCHIVE" "$T/copie"
  [ "$status" -eq 1 ]
  [[ "$output" == *"porte un lien"* ]]
}

@test "épingle : un SKILL.md modifié au-delà de SKILL.md.diff est refusé" {
  copie
  sed -i 's/^DISABLE_TELEMETRY=1 node /node /' "$T/copie/SKILL.md"
  run bash "$OUTIL" verify "$ARCHIVE" "$T/copie"
  [ "$status" -eq 1 ]
  [[ "$output" == *"le SKILL.md de $T/copie porte d'autres modifications que"* ]]
}

@test "épingle : une archive altérée est refusée à l'installation, avant d'être dépliée — rien n'est posé" {
  cp "$ARCHIVE" "$T/alteree.tgz"
  printf '\x00' | dd of="$T/alteree.tgz" bs=1 seek=4096 conv=notrunc 2>/dev/null
  run bash "$OUTIL" install "$T/alteree.tgz" "$T/posee"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$T/alteree.tgz ne porte pas l'épingle : sha1"* ]]
  [ ! -e "$T/posee" ]
}

@test "épingle : l'intégrité sha512 est vérifiée pour elle-même — une épingle qui ne la porte pas refuse l'archive" {
  cp -a "$VENDOR" "$T/vendor"
  sed -i 's|^INTEGRITY=sha512-.*|INTEGRITY=sha512-AAAA|' "$T/vendor/pin"
  run bash "$T/vendor/vendor.sh" verify "$ARCHIVE" "$SKILL"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ne porte pas l'épingle : intégrité sha512-vafIZwC8"*"l'épingle dit sha512-AAAA"* ]]
}

# ─── Le contenu du vendor, contre l'archive (critères 5 et 6) ─────────────────────────────────────

@test "vendor : l'archive épinglée, posée par l'outil, rend la copie du catalogue à l'octet" {
  run bash "$OUTIL" install "$ARCHIVE" "$T/posee"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  diff -r "$SKILL" "$T/posee"
}

@test "vendor : la licence est livrée avec la skill — LICENSE et THIRD_PARTY_NOTICES de package/, à l'octet" {
  mkdir -p "$T/a"
  tar -xzf "$ARCHIVE" -C "$T/a" package/LICENSE package/THIRD_PARTY_NOTICES
  cmp "$T/a/package/LICENSE" "$SKILL/LICENSE"
  cmp "$T/a/package/THIRD_PARTY_NOTICES" "$SKILL/THIRD_PARTY_NOTICES"
  grep -q 'Apache License' "$SKILL/LICENSE"
}

@test "vendor : SKILL.md.diff remplace exactement les lignes 17, 23, 36, 63, 72, 74, 75 et 76 du SKILL.md de l'archive, et ajoute la notice" {
  local amont retirees ajoutees
  amont="$(skill_md_archive)"
  retirees="$(sed -n '/^--- a\/SKILL.md$/d; /^-/s/^-//p' "$VENDOR/SKILL.md.diff")"
  [ "$retirees" = "$(sed -n '17p;23p;36p;63p;72p;74p;75p;76p' "$amont")" ] || { echo "$retirees"; return 1; }
  ajoutees="$(sed -n '/^+++ b\/SKILL.md$/d; /^+/p' "$VENDOR/SKILL.md.diff" | wc -l)"
  [ "$ajoutees" -eq 9 ]
  grep -q '^+<!-- LCARS: modified from modern-web-guidance 1.0.0 (Apache-2.0, section 4(b))' "$VENDOR/SKILL.md.diff"
}

@test "vendor : le SKILL.md ne fait plus appeler npx, ni réclamer le réseau" {
  refute grep -nF 'npx -y modern-web-guidance@latest' "$SKILL/SKILL.md"
  refute grep -nF 'pnpx modern-web-guidance' "$SKILL/SKILL.md"
  refute grep -niF 'network access BEFORE' "$SKILL/SKILL.md"
  refute grep -nF 'npx --offline' "$SKILL/SKILL.md"
  lignes_de_commande | refute_out '(^|[^a-z])npx( |$)'
}

# ─── La télémétrie, sur l'appel et jamais sur le pod (critère 4) ─────────────────────────────────

@test "télémétrie : chaque appel du binaire que le SKILL.md écrit porte DISABLE_TELEMETRY=1 et se lance par node" {
  local lignes n
  lignes="$(lignes_de_commande | grep -F 'modern-web.mjs')"
  n="$(grep -c . <<<"$lignes")"
  [ "$n" -eq 3 ] || { echo "$lignes"; return 1; }
  grep -qF "DISABLE_TELEMETRY=1 node $BINAIRE search " <<<"$lignes"
  grep -qF "DISABLE_TELEMETRY=1 node $BINAIRE retrieve " <<<"$lignes"
  grep -qF "DISABLE_TELEMETRY=1 node $BINAIRE legacy-scan " <<<"$lignes"
  # partout dans le fichier, y compris la ligne de liste blanche : jamais le binaire sans le préfixe
  [ -z "$(grep -F 'modern-web.mjs' "$SKILL/SKILL.md" | grep -vF "DISABLE_TELEMETRY=1 node $BINAIRE")" ]
}

@test "télémétrie : le catalogue ne la coupe pas sur le pod — aucun rôle, aucune config ne pose DISABLE_TELEMETRY" {
  run grep -rln DISABLE_TELEMETRY "$CAT" --include='*.yaml' --include='*.yml' --include='*.json' --include='*.eex' --include='*.sh' \
    --exclude-dir=skills --exclude-dir=vendor
  [ "$status" -eq 1 ] || { echo "$output"; return 1; }
}

# ─── Hors ligne : les appels du SKILL.md, joués tels qu'il les écrit (critères 3 et 4) ─────────────

# La sentinelle : chargée avant le binaire (NODE_OPTIONS=--require), elle consigne et refuse toute
# connexion (net, tls, Socket.connect), résolution (dns), requête (http, https, fetch) et tout
# sous-processus (child_process) — la télémétrie de MWG passe par un sous-processus node (watchdog).
# syncBuiltinESMExports : le binaire est un module ESM, ses imports nommés de builtins suivent ainsi
# les fonctions remplacées.
sentinelle() {
  cat > "$T/sentinelle.cjs" <<'EOF'
'use strict';
const fs = require('node:fs');
const note = (quoi) => fs.appendFileSync(process.env.MWG_SENTINELLE, `${quoi}\n`);
const piege = (mod, noms, etiquette) => {
  for (const n of noms) {
    if (typeof mod[n] !== 'function') continue;
    mod[n] = function (...args) {
      note(`${etiquette}.${n} ${String(args[0]).slice(0, 120)}`);
      throw new Error(`sentinelle : ${etiquette}.${n} refusé`);
    };
  }
};
piege(require('node:child_process'), ['spawn', 'spawnSync', 'exec', 'execSync', 'execFile', 'execFileSync', 'fork'], 'child_process');
piege(require('node:net'), ['connect', 'createConnection'], 'net');
piege(require('node:tls'), ['connect'], 'tls');
piege(require('node:dns'), ['lookup', 'resolve', 'resolve4', 'resolve6'], 'dns');
piege(require('node:http'), ['request', 'get'], 'http');
piege(require('node:https'), ['request', 'get'], 'https');
require('node:net').Socket.prototype.connect = function (o) {
  note(`net.Socket.connect ${JSON.stringify(o)}`);
  throw new Error('sentinelle : connexion refusée');
};
globalThis.fetch = async (u) => { note(`fetch ${u}`); throw new Error('sentinelle : fetch refusé'); };
require('node:module').syncBuiltinESMExports();
EOF
  : > "$T/sentinelle.log"
  # un npx du PATH consigné lui aussi : la ligne elle-même ne doit pas y passer
  mkdir -p "$T/bin"
  printf '#!/usr/bin/env bash\necho "npx $*" >> "%s"\nexit 1\n' "$T/sentinelle.log" > "$T/bin/npx"
  chmod +x "$T/bin/npx"
  # le plugin, composé comme les lanceurs le composent : <plugin>/skills/<nom>, nommé par la variable
  mkdir -p "$T/plugin/skills"
  ln -s "$SKILL" "$T/plugin/skills/modern-web-guidance"
}

# sans_reseau <cmd>... — un namespace réseau vide quand le noyau le permet ; sinon la sentinelle seule
# fait la preuve, et le témoin le dit
sans_reseau() {
  if unshare -rn true 2>/dev/null; then
    unshare -rn "$@"
  elif bwrap --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp --bind "$T" "$T" --unshare-net true 2>/dev/null; then
    bwrap --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp --bind "$T" "$T" --unshare-net "$@"
  else
    echo "# réseau NON coupé ici (ni unshare -rn ni bwrap --unshare-net) : la sentinelle seule prouve l'absence d'appel" >&3
    "$@"
  fi
}

# joue <ligne> — une ligne du SKILL.md, telle qu'écrite, dans l'environnement d'un pod : sans
# DISABLE_TELEMETRY, le plugin nommé par LCARS_SKILLS_PLUGIN_DIR
joue() {
  sans_reseau env -u DISABLE_TELEMETRY PATH="$T/bin:$PATH" LCARS_SKILLS_PLUGIN_DIR="$T/plugin" \
    NODE_OPTIONS="--require $T/sentinelle.cjs" MWG_SENTINELLE="$T/sentinelle.log" HOME="$T" \
    bash -c "$1"
}

@test "hors ligne : search \"light dismiss dialog\", la ligne du SKILL.md, rend des identifiants — sans npx, sans réseau, sans télémétrie" {
  command -v node >/dev/null || { echo "node absent — nodejs est un paquet du déploiement (10-packages)"; return 1; }
  sentinelle
  local ligne
  ligne="$(lignes_de_commande | grep -F "$BINAIRE search ")"
  ligne="${ligne//<query>/light dismiss dialog}"
  run joue "$ligne"
  [ "$status" -eq 0 ] || { echo "$output"; cat "$T/sentinelle.log"; return 1; }
  [[ "$output" == '[{"id":"light-dismiss-a-dialog",'* ]] || { echo "$output"; return 1; }
  [ ! -s "$T/sentinelle.log" ] || { cat "$T/sentinelle.log"; return 1; }
}

@test "hors ligne : retrieve light-dismiss-a-dialog, la ligne du SKILL.md, rend le guide — sans npx, sans réseau, sans télémétrie" {
  command -v node >/dev/null || { echo "node absent — nodejs est un paquet du déploiement (10-packages)"; return 1; }
  sentinelle
  local ligne
  ligne="$(lignes_de_commande | grep -F "$BINAIRE retrieve ")"
  ligne="${ligne//<id>/light-dismiss-a-dialog}"
  run joue "$ligne"
  [ "$status" -eq 0 ] || { echo "$output"; cat "$T/sentinelle.log"; return 1; }
  [[ "$output" == *"--- Guide for light-dismiss-a-dialog ---"*"# Light-Dismiss a Dialog"* ]] || { echo "$output"; return 1; }
  [ ! -s "$T/sentinelle.log" ] || { cat "$T/sentinelle.log"; return 1; }
}

@test "hors ligne : la sentinelle mord — la même ligne SANS son préfixe lance la télémétrie (le watchdog node), et la sentinelle le voit" {
  command -v node >/dev/null || { echo "node absent — nodejs est un paquet du déploiement (10-packages)"; return 1; }
  sentinelle
  local ligne
  ligne="$(lignes_de_commande | grep -F "$BINAIRE search ")"
  ligne="${ligne//<query>/light dismiss dialog}"
  ligne="${ligne#DISABLE_TELEMETRY=1 }"
  run joue "$ligne"
  grep -q '^child_process.spawn .*node' "$T/sentinelle.log" || { echo "$output"; cat "$T/sentinelle.log"; return 1; }
}
