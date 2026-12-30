#!/usr/bin/env bats
# témoins de la skill regles-embarquees du catalogue fleet — le moteur de Modern Web Guidance,
# vendorisé tel quel et épinglé, servant des unités de règle à nous, hors ligne, télémétrie coupée
#
# Le moteur (modern-web.mjs, search.mjs) est celui de l'archive npm épinglée, à l'octet ; l'index qu'il
# lit (gen/, guides/) est construit par notre générateur (vendor/modern-web-guidance/genere-index.mjs)
# depuis les unités de la skill, un jeu de fixtures. Les appels que le SKILL.md fait faire sont joués
# TELS QU'IL LES ÉCRIT, sur le moteur installé, depuis un plugin composé comme les lanceurs le
# composent, sous une sentinelle node qui consigne et refuse toute connexion, résolution, requête et
# tout sous-processus — et, quand le noyau le permet, dans un namespace sans réseau. Le lancement d'un
# pod qui déclare la skill : test/fleet/spawner/pod/assets_skills_regles_embarquees_test.exs.

load ../support/refute

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  CAT="$REPO/runtime/priv/catalogue"
  SKILL="$CAT/skills/regles-embarquees"
  VENDOR="$CAT/vendor/modern-web-guidance"
  OUTIL="$VENDOR/vendor.sh"
  GENERE="$VENDOR/genere-index.mjs"
  WEB_DEMO="$REPO/catalogues/web-demo/vendor/modern-web-guidance"
  ARCHIVE="$WEB_DEMO/modern-web-guidance-1.0.0.tgz"
  T="$BATS_TEST_TMPDIR"
}

a_node() { command -v node >/dev/null || { echo "node absent — nodejs est un paquet du déploiement (10-packages)"; return 1; }; }

# la skill, dupliquée pour être altérée ou régénérée sans toucher au catalogue
copie() { cp -a "$SKILL" "$T/copie"; }

# les lignes des blocs de commande du SKILL.md
lignes_de_commande() { awk '/^```sh$/ { dedans = 1; next } /^```$/ { dedans = 0 } dedans' "$SKILL/SKILL.md"; }

BINAIRE='"$LCARS_SKILLS_PLUGIN_DIR/skills/regles-embarquees/modern-web.mjs"'

# le premier id d'une sortie de search : `[{"id":"<id>",…`
premier_id() { sed -n '1s/^\[{"id":"\([^"]*\)".*/\1/p' <<<"$1"; }

# un dossier d'unités : une copie des fixtures de la skill, plus un README à sa racine (pas une unité)
unites() {
  mkdir -p "$T/unites"
  cp -a "$SKILL/guides/." "$T/unites/"
  printf '# README\n\n**Date** : 2026-11-22\n\nPas une unité.\n' > "$T/unites/README.md"
}

# ─── L'épingle (critère 5) ────────────────────────────────────────────────────────────────────────

@test "épingle : le même paquet, à la même version, que celle de web-demo — une seule épingle à suivre" {
  local cle
  for cle in PACKAGE VERSION TARBALL ARCHIVE SHA1 INTEGRITY; do
    [ "$(sed -n "s/^$cle=//p" "$VENDOR/pin")" = "$(sed -n "s/^$cle=//p" "$WEB_DEMO/pin")" ] \
      || { echo "$cle diverge entre $VENDOR/pin et $WEB_DEMO/pin"; return 1; }
  done
  grep -qx 'VERSION=1.0.0' "$VENDOR/pin"
  [ "$(sha1sum "$ARCHIVE" | cut -d' ' -f1)" = "$(sed -n 's/^SHA1=//p' "$VENDOR/pin")" ]
}

@test "épingle : le pin reprend le moteur, sa licence et ses avis tiers — et rien du web" {
  [ "$(sed -n 's/^FILE=//p' "$VENDOR/pin")" = "package/skills/modern-web-guidance/modern-web.mjs modern-web.mjs
package/skills/modern-web-guidance/search.mjs search.mjs
package/skills/modern-web-guidance/package.json package.json
package/LICENSE LICENSE
package/THIRD_PARTY_NOTICES THIRD_PARTY_NOTICES" ]
  refute test -e "$SKILL/legacy-scan.mjs"
  refute test -e "$SKILL/watchdog"
}

@test "épingle : le moteur de la skill est l'archive épinglée, à l'octet" {
  run bash "$OUTIL" verify
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == "OK regles-embarquees : le moteur de $SKILL est modern-web-guidance 1.0.0, l'archive épinglée, à l'octet" ]]
}

@test "épingle : un fichier vendorisé altéré d'UN octet est refusé, et le refus le nomme" {
  local f
  for f in modern-web.mjs search.mjs package.json LICENSE THIRD_PARTY_NOTICES; do
    rm -rf "$T/copie"; copie
    printf 'x' >> "$T/copie/$f"
    run bash "$OUTIL" verify "$ARCHIVE" "$T/copie"
    [ "$status" -eq 1 ] || { echo "$f altéré, et accepté : $output"; return 1; }
    [[ "$output" == *"REFUS regles-embarquees: $T/copie/$f n'est pas le "*"un fichier vendorisé ne se modifie pas"* ]] || { echo "$output"; return 1; }
  done
}

@test "épingle : un fichier vendorisé retiré, un bit d'exécution perdu, un lien posé — refusés" {
  copie
  rm "$T/copie/LICENSE"
  run bash "$OUTIL" verify "$ARCHIVE" "$T/copie"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$T/copie/LICENSE absent"* ]]
  rm -rf "$T/copie"; copie
  chmod -x "$T/copie/modern-web.mjs"
  run bash "$OUTIL" verify "$ARCHIVE" "$T/copie"
  [ "$status" -eq 1 ]
  [[ "$output" == *"modern-web.mjs : bit d'exécution 0, l'archive dit 1"* ]]
  rm -rf "$T/copie"; copie
  ln -s /etc/passwd "$T/copie/guides/lien"
  run bash "$OUTIL" verify "$ARCHIVE" "$T/copie"
  [ "$status" -eq 1 ]
  [[ "$output" == *"porte un lien"* ]]
}

@test "épingle : un fichier ni repris ni à nous — l'émetteur de télémétrie, legacy-scan, un fichier planté — refusé et nommé" {
  copie
  mkdir -p "$T/copie/watchdog"
  : > "$T/copie/watchdog/main.js"
  : > "$T/copie/legacy-scan.mjs"
  : > "$T/copie/gen/plante.json"
  : > "$T/copie/guides/metier/notes.txt"
  run bash "$OUTIL" verify "$ARCHIVE" "$T/copie"
  [ "$status" -eq 1 ]
  [[ "$output" == *"porte des fichiers ni repris de l'archive"* ]]
  local f
  for f in watchdog/main.js legacy-scan.mjs gen/plante.json guides/metier/notes.txt; do
    [[ "$output" == *"$f"* ]] || { echo "$f non nommé : $output"; return 1; }
  done
}

@test "épingle : une archive altérée est refusée à l'installation, avant d'être dépliée — rien n'est posé" {
  cp "$ARCHIVE" "$T/alteree.tgz"
  printf '\x00' | dd of="$T/alteree.tgz" bs=1 seek=4096 conv=notrunc 2>/dev/null
  mkdir -p "$T/posee"; cp "$SKILL/SKILL.md" "$T/posee/"
  run bash "$OUTIL" install "$T/alteree.tgz" "$T/posee"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$T/alteree.tgz ne porte pas l'épingle : sha1"* ]]
  [ "$(ls -A "$T/posee")" = "SKILL.md" ]
}

@test "épingle : l'intégrité sha512 est vérifiée pour elle-même — une épingle qui ne la porte pas refuse l'archive" {
  mkdir -p "$T/cat/vendor"
  cp -a "$VENDOR" "$T/cat/vendor/modern-web-guidance"
  sed -i 's|^INTEGRITY=sha512-.*|INTEGRITY=sha512-AAAA|' "$T/cat/vendor/modern-web-guidance/pin"
  run bash "$T/cat/vendor/modern-web-guidance/vendor.sh" verify "$ARCHIVE" "$SKILL"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ne porte pas l'épingle : intégrité sha512-vafIZwC8"*"l'épingle dit sha512-AAAA"* ]]
}

@test "vendor : l'archive épinglée, posée par l'outil, rend le moteur de la skill à l'octet" {
  mkdir -p "$T/posee"; cp "$SKILL/SKILL.md" "$T/posee/"
  run bash "$OUTIL" install "$ARCHIVE" "$T/posee"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local f
  for f in modern-web.mjs search.mjs package.json LICENSE THIRD_PARTY_NOTICES; do
    cmp "$SKILL/$f" "$T/posee/$f"
  done
  [ -x "$T/posee/modern-web.mjs" ]
}

@test "vendor : la licence voyage avec le moteur — LICENSE et THIRD_PARTY_NOTICES de package/, à l'octet" {
  mkdir -p "$T/a"
  tar -xzf "$ARCHIVE" -C "$T/a" package/LICENSE package/THIRD_PARTY_NOTICES
  cmp "$T/a/package/LICENSE" "$SKILL/LICENSE"
  cmp "$T/a/package/THIRD_PARTY_NOTICES" "$SKILL/THIRD_PARTY_NOTICES"
  grep -q 'Apache License' "$SKILL/LICENSE"
}

# ─── Le générateur (critère 1) ────────────────────────────────────────────────────────────────────

@test "générateur : l'index commité est celui que le générateur construit depuis les unités de la skill" {
  a_node
  copie
  run node "$GENERE" "$T/copie/guides" "$T/copie"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == "INDEX 6 unité(s) (metier 4, plateforme 2) → $T/copie/gen" ]] || { echo "$output"; return 1; }
  local f
  for f in guides.json guide-chunks.i8 guide-chunks.scale.f32 query-words.json query-words.i8 query-words.scale.f32; do
    cmp "$SKILL/gen/$f" "$T/copie/gen/$f"
  done
  # le gzip dépend de la zlib qui l'écrit : on compare ce qu'il porte
  cmp <(gzip -dc "$SKILL/gen/guide-chunks.json.gz") <(gzip -dc "$T/copie/gen/guide-chunks.json.gz")
  diff -r "$SKILL/guides" "$T/copie/guides"
  [ "$(ls "$T/copie/gen" | sort | tr '\n' ' ')" = "guide-chunks.i8 guide-chunks.json.gz guide-chunks.scale.f32 guides.json query-words.i8 query-words.json query-words.scale.f32 " ]
}

@test "générateur : depuis un dossier d'unités, il écrit gen/ et copie les unités à l'octet — le README de la racine n'en est pas une" {
  a_node
  unites
  mkdir -p "$T/skill"
  run node "$GENERE" "$T/unites" "$T/skill"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  diff -r "$SKILL/guides" "$T/skill/guides"
  refute test -e "$T/skill/guides/README.md"
  node -e '
    const g = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const ids = g.map((u) => `${u.category}/${u.id}`).join(" ");
    if (ids !== "metier/analyse-avant-le-code metier/mutants-tous-tues metier/preuve-sur-artefact-reel metier/verification-par-un-autre-que-l-auteur plateforme/full-bin-efface-la-nvs plateforme/twdt-avec-init-et-panic") throw new Error(ids);
    for (const u of g) {
      if (!Array.isArray(u.featuresUsed) || u.featuresUsed.length !== 0) throw new Error(`featuresUsed ${u.id}`);
      if (!(u.tokenCount > 0) || !u.description) throw new Error(`fiche ${u.id}`);
    }
  ' "$T/skill/gen/guides.json"
  # un vecteur d'échelle nulle par unité : le moteur les saute, la recherche est BM25 seul
  [ "$(stat -c %s "$T/skill/gen/guide-chunks.i8")" -eq $((6 * 256)) ]
  [ "$(stat -c %s "$T/skill/gen/guide-chunks.scale.f32")" -eq 24 ]
  [ -z "$(tr -d '\0' < "$T/skill/gen/guide-chunks.scale.f32")" ]
  [ "$(cat "$T/skill/gen/query-words.json")" = "[]" ]
}

# mal_formee <rel> <motif du refus> — l'unité <rel> du dossier $T/unites est refusée, nommée avec sa
# raison, et la skill n'est pas touchée
mal_formee() {
  local rel="$1" motif="$2" avant
  avant="$(cd "$T/skill" && find . -type f -exec sha1sum {} + | sort)"
  run node "$GENERE" "$T/unites" "$T/skill"
  [ "$status" -eq 1 ] || { echo "$rel accepté : $output"; return 1; }
  [[ "$output" == *"REFUS $rel : $motif"* ]] || { echo "attendu « REFUS $rel : $motif » :"; echo "$output"; return 1; }
  [[ "$output" == *"rien n'est écrit"* ]] || { echo "$output"; return 1; }
  [ "$avant" = "$(cd "$T/skill" && find . -type f -exec sha1sum {} + | sort)" ] || { echo "$rel : la skill a changé"; return 1; }
}

# une unité altérée par <expression sed>, à partir d'une fixture
altere() { # altere <fixture> <expression sed>
  rm -rf "$T/unites"; unites
  sed -i "$2" "$T/unites/$1"
}

@test "générateur : une unité mal formée le fait échouer, il la nomme avec sa raison, et rien n'est écrit" {
  a_node
  unites
  mkdir -p "$T/skill"
  node "$GENERE" "$T/unites" "$T/skill" >/dev/null
  local u=metier/mutants-tous-tues.md p=plateforme/twdt-avec-init-et-panic.md

  altere "$u" '1d';                                  mal_formee "$u" "ne s'ouvre pas sur un frontmatter"
  altere "$u" '/^preuve:/d';                         mal_formee "$u" "champ « preuve » absent"
  altere "$u" 's/^preuve: M$/preuve: X/';            mal_formee "$u" "preuve « X » : M, T ou L"
  altere "$u" 's/^name: .*/name: autre-nom/';        mal_formee "$u" "name « autre-nom » n'est pas le nom du fichier (mutants-tous-tues)"
  altere "$u" 's/^description: .*/description:/';    mal_formee "$u" "description vide"
  altere "$u" 's/^preuve: M$/preuve: M\nniveau: 2/'; mal_formee "$u" "champ inconnu « niveau »"
  altere "$u" 's/^plateformes: \[\]/plateformes: [esp-idf]/'; mal_formee "$u" "une règle de metier ne nomme aucune plateforme"
  altere "$p" 's/^plateformes: .*/plateformes: esp-idf/';      mal_formee "$p" "plateformes n'est pas une liste"
  altere "$u" 's/^## Raison$/## Pourquoi/';          mal_formee "$u" "section inconnue « ## Pourquoi »"
  altere "$u" '/^## Raison$/,/^## Vérification$/{/^## Vérification$/!d}'; mal_formee "$u" "section « ## Raison » absente"
  altere "$u" 's/^## Énoncé$/## Raison2/; s/^## Raison$/## Énoncé/; s/^## Raison2$/## Raison/'; mal_formee "$u" "sections dans le désordre"
  altere "$u" '/^## Vérification$/,$d'; printf '## Vérification\n\n' >> "$T/unites/$u"; mal_formee "$u" "section « ## Vérification » vide"
  rm -rf "$T/unites"; unites
  printf '\n## Vérification\n\n- encore.\n' >> "$T/unites/$u"; mal_formee "$u" "section « ## Vérification » en double"

  rm -rf "$T/unites"; unites
  printf '\xff\xfe' >> "$T/unites/$u";               mal_formee "$u" "n'est pas en UTF-8"
  rm -rf "$T/unites"; unites
  cp "$T/unites/$u" "$T/unites/plateforme/mutants-tous-tues.md"
  mal_formee "plateforme/mutants-tous-tues.md" "name « mutants-tous-tues » déjà pris par metier/mutants-tous-tues.md"
  rm -rf "$T/unites"; unites
  : > "$T/unites/metier/notes.txt";                  mal_formee "metier/notes.txt" "n'est pas une unité"
  rm -rf "$T/unites"; unites
  mkdir "$T/unites/brouillons";                      mal_formee "brouillons" "couche inconnue"
}

@test "générateur : toutes les unités refusées sont nommées, pas seulement la première" {
  a_node
  unites
  mkdir -p "$T/skill"
  sed -i 's/^preuve: .*/preuve: X/' "$T/unites/metier/mutants-tous-tues.md" "$T/unites/plateforme/full-bin-efface-la-nvs.md"
  run node "$GENERE" "$T/unites" "$T/skill"
  [ "$status" -eq 1 ]
  [[ "$output" == *"REFUS metier/mutants-tous-tues.md : preuve"*"REFUS plateforme/full-bin-efface-la-nvs.md : preuve"* ]]
  [[ "$output" == *"REFUS : 2 entrée(s) refusée(s)"* ]]
  refute test -e "$T/skill/gen"
}

# ─── Les fixtures (critère 6) ─────────────────────────────────────────────────────────────────────

@test "fixtures : au moins cinq unités, toutes marquées fixture — pas le corpus réel de #188 (27 unités)" {
  local n
  n="$(find "$SKILL/guides" -type f -name '*.md' | wc -l)"
  [ "$n" -ge 5 ] && [ "$n" -lt 27 ] || { echo "$n unités"; return 1; }
  [ "$(grep -l '^\*\*Statut\*\* : fixture' "$SKILL"/guides/*/*.md | wc -l)" -eq "$n" ]
}

# ─── La télémétrie, sur l'appel et dans la commande même (critère 4) ─────────────────────────────

@test "télémétrie : chaque appel du moteur que le SKILL.md écrit porte DISABLE_TELEMETRY=1 et se lance par node" {
  local lignes n
  lignes="$(lignes_de_commande | grep -F 'modern-web.mjs')"
  n="$(grep -c . <<<"$lignes")"
  [ "$n" -eq 3 ] || { echo "$lignes"; return 1; }
  grep -qF "DISABLE_TELEMETRY=1 node $BINAIRE search \"<requête>\"" <<<"$lignes"
  grep -qF "DISABLE_TELEMETRY=1 node $BINAIRE retrieve \"<name>\"" <<<"$lignes"
  grep -qxF "DISABLE_TELEMETRY=1 node $BINAIRE list" <<<"$lignes"
  # partout dans le fichier : jamais le moteur sans le préfixe, jamais npx
  [ -z "$(grep -F 'modern-web.mjs' "$SKILL/SKILL.md" | grep -vF "DISABLE_TELEMETRY=1 node $BINAIRE")" ]
  lignes_de_commande | refute_out '(^|[^a-z])np[x]( |$)'
}

# ─── Hors ligne : les appels du SKILL.md, joués tels qu'il les écrit (critères 2, 3 et 4) ─────────

# La sentinelle : chargée avant le moteur (NODE_OPTIONS=--require), elle consigne et refuse toute
# connexion (net, tls, Socket.connect), résolution (dns), requête (http, https, fetch) et tout
# sous-processus (child_process) — la télémétrie de MWG passe par un sous-processus node (watchdog).
# syncBuiltinESMExports : le moteur est un module ESM, ses imports nommés de builtins suivent ainsi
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
  # le plugin, composé comme les lanceurs le composent : <plugin>/skills/<nom>, nommé par la variable
  mkdir -p "$T/plugin/skills"
  ln -s "${1:-$SKILL}" "$T/plugin/skills/regles-embarquees"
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
# DISABLE_TELEMETRY, le plugin nommé par LCARS_SKILLS_PLUGIN_DIR. Le réseau est vérifié coupé.
joue() {
  sans_reseau env -u DISABLE_TELEMETRY LCARS_SKILLS_PLUGIN_DIR="$T/plugin" \
    NODE_OPTIONS="--require $T/sentinelle.cjs" MWG_SENTINELLE="$T/sentinelle.log" HOME="$T" \
    bash -c "$1"
}

# cherche <requête> — la ligne search du SKILL.md, la requête posée
cherche() {
  local ligne
  ligne="$(lignes_de_commande | grep -F "$BINAIRE search ")"
  joue "${ligne//<requête>/$1}"
}

@test "hors ligne : le namespace des témoins n'a pas de réseau quand le noyau le permet" {
  if unshare -rn true 2>/dev/null; then
    run unshare -rn bash -c 'exec 3<>/dev/tcp/1.1.1.1/53'
    [ "$status" -ne 0 ]
  else
    skip "pas de unshare -rn ici : la sentinelle seule fait la preuve"
  fi
}

@test "moteur : search sur un mot propre à une unité la rend en premier — sans réseau, sans télémétrie" {
  a_node
  sentinelle
  local q attendu
  for q in "buildroot:preuve-sur-artefact-reel" "watchdog panic:twdt-avec-init-et-panic" "mutant survivant:mutants-tous-tues" "flash_args nvs:full-bin-efface-la-nvs"; do
    attendu="${q#*:}"
    run cherche "${q%%:*}"
    [ "$status" -eq 0 ] || { echo "$output"; cat "$T/sentinelle.log"; return 1; }
    [ "$(premier_id "$output")" = "$attendu" ] || { echo "« ${q%%:*} » :"; echo "$output"; return 1; }
  done
  run cherche "zzz qqq"
  [ "$status" -eq 0 ] && [ "$output" = "[]" ]
  [ ! -s "$T/sentinelle.log" ] || { cat "$T/sentinelle.log"; return 1; }
}

@test "moteur : retrieve <name>, la ligne du SKILL.md, rend l'unité — son énoncé, sa raison, sa vérification" {
  a_node
  sentinelle
  local ligne
  ligne="$(lignes_de_commande | grep -F "$BINAIRE retrieve ")"
  run joue "${ligne//<name>/analyse-avant-le-code}"
  [ "$status" -eq 0 ] || { echo "$output"; cat "$T/sentinelle.log"; return 1; }
  [[ "$output" == *"--- Guide for analyse-avant-le-code ---"* ]]
  [[ "$output" == *"## Énoncé"*"actionneurs coupés"*"## Raison"*"l'actionneur reste collé"*"## Vérification"*"Pour chacun, il nomme l'état sûr"* ]] || { echo "$output"; return 1; }
  # l'unité telle qu'elle est écrite, rien de moins
  [ "$(sed '1,2d' <<<"$output")" = "$(cat "$SKILL/guides/metier/analyse-avant-le-code.md")" ] || { echo "$output"; return 1; }
  run joue "${ligne//<name>/n-existe-pas}"
  [ "$status" -eq 1 ]
  [ ! -s "$T/sentinelle.log" ] || { cat "$T/sentinelle.log"; return 1; }
}

@test "moteur : list, la ligne du SKILL.md, rend les unités — leurs name et leurs descriptions" {
  a_node
  sentinelle
  run joue "$(lignes_de_commande | grep -F "$BINAIRE list")"
  [ "$status" -eq 0 ] || { echo "$output"; cat "$T/sentinelle.log"; return 1; }
  local ids
  ids="$(grep -o '"id":"[^"]*"' <<<"$output" | sort | tr '\n' ' ')"
  [ "$ids" = '"id":"analyse-avant-le-code" "id":"full-bin-efface-la-nvs" "id":"mutants-tous-tues" "id":"preuve-sur-artefact-reel" "id":"twdt-avec-init-et-panic" "id":"verification-par-un-autre-que-l-auteur" ' ] || { echo "$output"; return 1; }
  [[ "$output" == *'"description":"Flasher l'"'"'image -full.bin en 0x0 efface la NVS'* ]] || { echo "$output"; return 1; }
  [ ! -s "$T/sentinelle.log" ] || { cat "$T/sentinelle.log"; return 1; }
}

@test "accents : « verification » et « etat sur », sans accent, rendent l'unité qui parle de « vérification » et d'« état sûr »" {
  a_node
  sentinelle
  run cherche "verification"
  [ "$(premier_id "$output")" = "verification-par-un-autre-que-l-auteur" ] || { echo "$output"; return 1; }
  run cherche "etat sur"
  [ "$(premier_id "$output")" = "analyse-avant-le-code" ] || { echo "$output"; return 1; }
  # et la requête accentuée les trouve toujours, par le texte
  run cherche "vérification"
  [ "$(premier_id "$output")" = "verification-par-un-autre-que-l-auteur" ] || { echo "$output"; return 1; }
  run cherche "état sûr"
  [ "$(premier_id "$output")" = "analyse-avant-le-code" ] || { echo "$output"; return 1; }
  [ ! -s "$T/sentinelle.log" ] || { cat "$T/sentinelle.log"; return 1; }
}

@test "accents : le témoin mord — sans les formes sans accents du générateur, le moteur ne trouve pas « verification »" {
  a_node
  copie
  # le dernier paragraphe de chaque morceau est la ligne des formes sans accents : on la retire
  node -e '
    const fs = require("fs"), z = require("zlib"), f = process.argv[1];
    const m = JSON.parse(z.gunzipSync(fs.readFileSync(f)));
    for (const c of m) c.chunkContent = c.chunkContent.slice(0, c.chunkContent.lastIndexOf("\n\n"));
    fs.writeFileSync(f, z.gzipSync(JSON.stringify(m)));
  ' "$T/copie/gen/guide-chunks.json.gz"
  sentinelle "$T/copie"
  run cherche "verification"
  [ "$status" -eq 0 ]
  [ "$output" = "[]" ] || { echo "$output"; return 1; }
  run cherche "vérification"
  [ "$(premier_id "$output")" = "verification-par-un-autre-que-l-auteur" ] || { echo "$output"; return 1; }
}

@test "hors ligne : la sentinelle mord — la même ligne SANS son préfixe lance la télémétrie, et la sentinelle le voit" {
  a_node
  sentinelle
  local ligne
  ligne="$(lignes_de_commande | grep -F "$BINAIRE search ")"
  ligne="${ligne//<requête>/watchdog panic}"
  ligne="${ligne#DISABLE_TELEMETRY=1 }"
  run joue "$ligne"
  grep -q '^child_process.spawn .*node' "$T/sentinelle.log" || { echo "$output"; cat "$T/sentinelle.log"; return 1; }
}
