#!/usr/bin/env bash
# RECETTE NODE : node à la version que le projet déclare, téléchargé une fois par version ; les
# dépendances npm de son `package-lock.json`, installées une fois par verrou et par node ; les
# navigateurs de Playwright, téléchargés une fois par version de Playwright verrouillée ; chacun
# rangé sous `$LCARS_CI_CACHE_DIR`, relu ensuite. Et le node des actions JavaScript pour un job qui
# tourne dans une image sans node (plus bas : il ne passe pas par ce script).
#
#   bash scripts/ci/recettes/node.sh node <projet>
#                                     node de `<projet>/.node-version` : une entrée immuable par
#                                     version, son `bin/` mis sur le `PATH`
#   bash scripts/ci/recettes/node.sh node-deps <projet>
#                                     les dépendances de `<projet>/package-lock.json`, sur le node
#                                     du `PATH`, rangées de même et liées en `<projet>/node_modules`
#   bash scripts/ci/recettes/node.sh playwright <projet> <navigateur>…
#                                     les navigateurs de Playwright (`chromium-headless-shell`…), à
#                                     la version de `playwright-core` que verrouille
#                                     `<projet>/package-lock.json`, rangés de même, lus par
#                                     `PLAYWRIGHT_BROWSERS_PATH`
#
# `projet` est le répertoire qui porte `package.json`, `package-lock.json`, `.node-version` et
# `sommes-ci` (`.` à la racine du dépôt). Dans cet ordre : « node-deps » lit le node que « node »
# a posé, « playwright » le Playwright que « node-deps » a lié.
#
# LA MÉTHODE. Trois entrées immuables, rangées et préparées comme le dit le socle (`entree_immuable`) :
#
#   node/<version>-linux-<arch>-<sha256, 16>/   l'archive officielle de nodejs.org
#                                               (`node-v<version>-linux-<arch>.tar.gz`), extraite :
#                                               node trouve npm et sa bibliothèque d'après son propre
#                                               chemin, rien à réécrire après la publication ;
#                                               `.sha256`, la somme de l'archive
#   node-modules/<clé>/node_modules/            `npm ci` du verrou, et `.pret` ; `.contenu`
#   playwright/<version>-<clé>/                 `playwright install <navigateur>…` ; `.contenu`
#
# NODE. La version est le contenu de `<projet>/.node-version` (le fichier que lisent fnm, nodenv
# et `setup-node`), EXACTE, `<majeur>.<mineur>.<correctif>` sans `v`, seule sur sa ligne : `26`,
# `lts/*` ou un commentaire sont refusés, rouge (`## Test` compare `node -v` à ce contenu). L'archive
# vient de `https://nodejs.org/dist/v<version>/`, vérifiée contre la somme que déclare
# `<projet>/sommes-ci` AVANT toute extraction ; une version sans somme déclarée est refusée, le
# journal dit où la lire ; la préparation vérifie que le node extrait dit la version déclarée. Une
# entrée n'est valide que si son `bin/node` existe et que son `.sha256` porte la somme déclarée.
# L'image par défaut porte son propre node (24.19.0, sous `/opt/acttoolcache`) : celui-ci passe
# devant pour tous les steps qui suivent, et c'est lui que `## Test` exige.
#
# LES DÉPENDANCES NPM. `npm ci` efface `node_modules` puis le réécrit en entier à chaque job, même
# quand le volume `~/.npm` a déjà toutes les archives. Ici, `node_modules` est une entrée immuable.
# La clé est la somme de l'architecture et de ce que l'entrée dit valoir (`pret_pour` : `node -v`
# et le verrou, à l'octet) : changer une dépendance ou de node change l'entrée (un module natif est
# compilé pour une ABI de node). La préparation copie `package.json` et `package-lock.json` dans le
# `.prepa.*` et y joue `npm ci` (les archives viennent du volume `~/.npm`, `--prefer-offline` ; les
# scripts d'installation des paquets tournent, là et seulement là) ; elle refuse de publier si un
# fichier de `node_modules` porte le chemin du `.prepa.*`. Publiée, l'entrée est LIÉE en
# `<projet>/node_modules` (un lien symbolique : rien n'est recopié). Node résout un `import` depuis
# le projet au travers du lien, puis depuis le chemin réel du paquet, dans l'entrée : les
# dépendances d'un paquet y sont à côté de lui. Deux gardes, celles de Python :
#   · `node_modules/.pret` porte `pret_pour` : la suite (`## Test`) ne prend `node_modules` tel quel
#     que s'il dit valoir pour son node et son verrou ; sinon elle refait le sien (`npm ci`) ;
#   · l'entrée porte la somme de son contenu (`.contenu`), recalculée à chaque lecture : une entrée
#     modifiée depuis sa publication (un `npm install` au travers du lien) est refusée, rouge.
# Un job dont `<projet>/node_modules` est déjà un vrai répertoire n'y touche pas (`lier`) : la suite
# garde ou refait le sien.
#
# LES NAVIGATEURS DE PLAYWRIGHT. Playwright télécharge ses navigateurs à part (`playwright
# install`), une révision par version de Playwright, dans `PLAYWRIGHT_BROWSERS_PATH`. La version
# est celle de `playwright-core` dans `<projet>/package-lock.json` (le paquet qui porte le registre
# des navigateurs) ; le Playwright lié par « node-deps » doit être celui-là, sinon rouge. La clé
# est la somme du format de cette recette, de l'architecture, de l'`ID` et de la `VERSION_ID` de
# l'image (Playwright choisit ses archives d'après la plateforme), de la version et des navigateurs
# demandés. La préparation joue `playwright install <navigateur>…` dans le `.prepa.*` (Playwright y
# vérifie ses archives) ; elle retire `.links` (le registre de ramasse-miettes de Playwright, qui
# nomme le chemin du projet qui a installé), vérifie que chaque exécutable des navigateurs trouve
# ses bibliothèques (`ldd`, sous le `LD_LIBRARY_PATH` du job), écrit `.contenu` et publie.
# Publiée, elle est lue par `PLAYWRIGHT_BROWSERS_PATH` (`$GITHUB_ENV`) ; `.contenu`, recalculé à
# chaque lecture, la refuse rouge si elle a changé, et `ldd` est rejoué : un navigateur à qui
# manque une bibliothèque est rouge ICI, avec la liste, et pas au lancement d'un test.
# CHROMIUM ET LES BIBLIOTHÈQUES DE L'IMAGE. Le Chromium headless de Playwright demande à l'image
# des bibliothèques qu'elle n'a pas toujours (l'image par défaut, noble : NSS, NSPR, ATK, AT-SPI,
# Xcomposite, Xdamage, Xfixes, Xrandr, GBM, xkbcommon, ALSA). Elles viennent de la recette apt
# (`apt.sh apt <projet>`, déclaration `<projet>/paquets-ci`), jouée AVANT ce step : son
# `LD_LIBRARY_PATH` vaut pour lui et pour les suivants. Playwright ne les vérifie pas lui-même pour
# le Chromium de Chrome for Testing (`DEPENDENCIES_VALIDATED` est écrit à l'installation sans rien
# avoir lu) : c'est `ldd` qui le fait ici. Ce marqueur est vide, et Playwright le réécrit au
# lancement quand il a plus de 30 jours (sa date seulement : `.contenu`, qui ne lit que les
# contenus, ne change pas).
#
# CE QU'UN PROJET NODE COPIE POUR AVOIR LA MÊME CI. Pas d'action `setup-node`, pas
# d'`actions/cache`, pas de volume à ajouter :
#   · `scripts/ci/socle.sh` et cette recette, tels quels, au même endroit l'un de l'autre ;
#   · les steps « Outils — Node » et « Dépendances — Node » du `ci.yml`, dans cet ordre, avant son
#     step de test, avec le `if:` de ce step et leur `shell:` de mesure : `bash
#     scripts/ci/recettes/node.sh node <projet>` et `… node-deps <projet>`. « Outils — Node » met
#     node sur le `PATH` de TOUS les steps qui le suivent ;
#   · s'il joue Playwright : « Outils — apt (<projet>) » (`bash scripts/ci/recettes/apt.sh apt
#     <projet>`, et `scripts/ci/recettes/apt.sh`), puis « Outils — Playwright » (`… playwright
#     <projet> chromium-headless-shell`), après les deux premiers.
# CE QU'IL DÉCLARE, dans `<projet>` :
#   · `.node-version`, la version exacte, seule sur sa ligne (`<majeur>.<mineur>.<correctif>`) ;
#   · `sommes-ci`, une ligne par architecture du runner :
#       node <version> linux-<arch> <sha256>
#     où `<arch>` est celle de nodejs.org (`x64`, `arm64`) et la somme celle de
#     `node-v<version>-linux-<arch>.tar.gz` dans `https://nodejs.org/dist/v<version>/SHASUMS256.txt` ;
#   · `package.json` et `package-lock.json` commités — npm vérifie ce qu'il télécharge contre les
#     `integrity` du verrou, aucune somme à déclarer pour eux ; et `node_modules` (sans `/` : c'est
#     un lien) dans son `.gitignore` ;
#   · s'il joue Playwright : `@playwright/test` verrouillé, et `paquets-ci` avec les bibliothèques
#     que demande le navigateur sur son image (le journal de « Outils — Playwright » les liste,
#     par `ldd`, quand il en manque une).
# CE QUE LA RECETTE POSE pour les steps suivants : « node », le `bin/` de node sur le `PATH`
# (`$GITHUB_PATH`) ; « node-deps », rien (ni `PATH`, ni `GITHUB_ENV`), son seul effet est le lien
# `<projet>/node_modules` ; « playwright », `PLAYWRIGHT_BROWSERS_PATH` (`$GITHUB_ENV`). Elle LIT
# `LCARS_CI_CACHE_DIR`, `GITHUB_REPOSITORY`, `GITHUB_PATH`, `GITHUB_ENV`, `RUNNER_TEMP`, le
# `LD_LIBRARY_PATH` du job et, de l'image, `/etc/os-release`. Sans `LCARS_CI_CACHE_DIR`, les
# entrées sont préparées dans le temporaire du job (le journal le dit) : le job reste vert, et
# télécharge à chaque run.
# LES LIGNES DE `## Test` QUI VONT AVEC, dans son step de test : le prérequis (le node du `PATH`
# est à la version de `.node-version`, sinon 75), celle qui garde `node_modules` s'il vaut pour ce
# node et ce verrou (`.pret`), sinon refait le sien (75 si `npm ci` échoue : un pod sans réseau),
# celle qui exige le Chromium de Playwright et ses bibliothèques (75 sinon), puis les tests, sans
# `npx` (il interroge le registre npm à chaque appel, pour sa notification de mise à jour) :
#   command -v node >/dev/null && command -v npm >/dev/null && [ "$(node -v)" = "v$(cat <projet>/.node-version)" ] || { echo "Prérequis absent : node et npm (la version de <projet>/.node-version)."; exit 75; }
#   { node -v && cat <projet>/package-lock.json; } | cmp -s - <projet>/node_modules/.pret || { rm -rf <projet>/node_modules && (cd <projet> && npm ci --no-audit --no-fund --no-update-notifier) && { node -v && cat <projet>/package-lock.json; } ><projet>/node_modules/.pret; } || { echo "Prérequis absent : les dépendances npm de <projet>/package-lock.json."; exit 75; }
#   o=$(cd <projet> && node_modules/.bin/playwright install --dry-run chromium-headless-shell) && d=$(printf '%s\n' "$o" | sed -n 's/^ *Install location: *//p' | head -n 1) && [ -f "$d/INSTALLATION_COMPLETE" ] && e=$(ls "$d"/*/chrome-headless-shell) && ! ldd "$e" | grep -q 'not found' || { echo "Prérequis absent : …"; exit 75; }
#   (cd <projet> && node --test 'tests/*.test.mjs')
#   (cd <projet> && node_modules/.bin/playwright test)
# LE VOLUME QU'ELLE LIT, sans en demander un nouveau : `~/.npm`, à la préparation des dépendances
# seulement (npm y écrit chaque archive sous un nom de contenu, par un temporaire renommé). node
# et les navigateurs ne sont sur aucun volume.
#
# UN JOB DANS UNE IMAGE SANS NODE. `actions/checkout`, comme toute action JavaScript, est jouée par
# le `node` du conteneur du job ; une image qui n'en a pas (`espressif/idf:v5.3.2`) fait mourir le
# job au checkout. Le node des actions se pose donc AVANT le checkout, par un step qui ne peut pas
# lire cette recette ni le socle : le dépôt n'est pas encore là. Il les recopie en petit — même
# entrée (`node/<version>-linux-<arch>-<sha256, 16>/`, même témoin `.sha256`), même préparation
# (`mktemp -d` à côté, somme vérifiée avant extraction, `mv -T`, le perdant lit l'entrée du
# gagnant) — et met son `bin/` sur le `PATH` par `$GITHUB_PATH` : les actions des steps suivants le
# trouvent. La version et la somme sont dans le step (le `.node-version` du projet n'est pas encore
# lisible) ; la même que celle du projet, c'est la même entrée. Le step à copier, en premier après
# « Mesure — début » s'il y est (aucun `if:` : le checkout en a besoin dans tous les cas) :
#
# >>> node-des-actions
#      - name: Node des actions
#        shell: bash
#        env:
#          NODE_VERSION: "<version>"
#          # node-v<version>-linux-x64.tar.gz dans https://nodejs.org/dist/v<version>/SHASUMS256.txt
#          NODE_SHA256: "<sha256>"
#        run: |
#          set -euo pipefail
#          case "$(uname -m)" in x86_64) a=x64 ;; aarch64) a=arm64 ;; *) echo "architecture $(uname -m) non portée"; exit 1 ;; esac
#          r="${LCARS_CI_CACHE_DIR:-}"
#          if [ -n "$r" ] && [ -d "$r" ] && [ -w "$r" ] && [[ "${GITHUB_REPOSITORY:-}" == */* ]]; then
#            p="$r/$GITHUB_REPOSITORY/node"
#          else
#            p="${RUNNER_TEMP:-/tmp}/outils-sans-cache/node"
#            echo "outils : LCARS_CI_CACHE_DIR inutilisable : node est posé sans cache, et sera retéléchargé."
#          fi
#          e="$p/$NODE_VERSION-linux-$a-${NODE_SHA256:0:16}"
#          valide() { [ -x "$e/bin/node" ] && [ "$(cat "$e/.sha256" 2>/dev/null)" = "$NODE_SHA256" ]; }
#          if valide; then
#            echo "outils : node $NODE_VERSION en cache, rien de téléchargé : $e"
#          else
#            [ ! -e "$e" ] || { echo "outils : $e existe mais n'est pas une entrée valide : l'effacer."; exit 1; }
#            echo "outils : node $NODE_VERSION absent du cache : préparation, puis publication dans $e"
#            mkdir -p "$p"
#            t=$(mktemp -d "$p/.prepa.XXXXXX")
#            trap 'rm -rf "$t"' EXIT
#            curl -fsSL --retry 3 --max-time 600 -o "$t/node.tar.gz" \
#              "https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-linux-$a.tar.gz"
#            echo "$NODE_SHA256  $t/node.tar.gz" | sha256sum -c --quiet -
#            tar -xzf "$t/node.tar.gz" -C "$t" --strip-components=1 --no-same-owner
#            rm -f "$t/node.tar.gz"
#            printf '%s\n' "$NODE_SHA256" >"$t/.sha256"
#            chmod 755 "$t"
#            if ! mv -T "$t" "$e" 2>/dev/null; then
#              valide || { echo "outils : publication de $e impossible."; exit 1; }
#              echo "outils : un autre job a publié l'entrée entre-temps : la sienne est lue, la mienne jetée."
#              rm -rf "$t"
#            fi
#            trap - EXIT
#          fi
#          echo "$e/bin" >>"$GITHUB_PATH"
#          echo "outils : node des actions : $e/bin/node ($("$e/bin/node" -v))"
# <<< node-des-actions
#
# `scripts/tests/outils-node.bats` joue ce step tel qu'il est écrit ci-dessus, entre ses deux
# marques : une somme fausse n'y est jamais publiée, et son entrée est celle de « node ».
#
# LES RUNS QUI LA PROUVENT. Le sous-projet de ci-banc (`node/` : node 26.13.1, l'image portant
# 24.19.0 ; `pretty-bytes` 7.2.0 et `@playwright/test` 1.65.1 ; Chromium headless 159, révision
# 1255 de `chromium-headless-shell`, et FFmpeg qu'il tire), le `ci.yml` de ci-banc à `name:` et
# `on:` près. Sans les bibliothèques, Chromium ne démarre pas (« libnspr4.so: cannot open shared
# object file », run 6552) ; `ldd` y nomme les treize que `node/paquets-ci` déclare par leurs
# paquets. À froid (run 6553, clés jamais vues), en écrits / reçus / durée : « Outils — apt (node) »
# 344 576 000 / 80 276 812 / 6,5 s, l'entrée 202 714 293 octets (35 paquets, dont libx11-6 et les
# siens de l'image mis à jour) ; « Outils — Node » 298 840 064 / 65 227 970 / 5,9 s, l'entrée
# 224 474 581 octets ; « Dépendances — Node » 22 282 240 / 0 / 0,4 s (les archives étaient déjà
# sur `~/.npm`), l'entrée 19 095 845 octets ; « Outils — Playwright » 434 241 536 / 138 941 969 /
# 13,8 s, l'entrée 299 138 926 octets ; le job 87,1 s. À chaud (run 6554) : 4 096 / 0, 4 096 / 0,
# 0 / 0 et 4 096 / 0, en 0,13, 0,04, 0,06 et 0,21 s, et les autres steps restent à leur base ;
# « Suite » joue node --test (4 tests) et Playwright dans Chromium (1 test) sur les entrées, sans
# les modifier (aucun fichier écrit dans l'entrée de node depuis sa publication, run 6558, après
# les `npm ci` de 6553 et des courses). DEUX JOBS QUI PRÉPARENT NODE, LES DÉPENDANCES ET LES
# NAVIGATEURS (run 6557, partis sans entrée, dans une racine propre à l'essai, retirée à la fin ;
# le jeu apt relu du cache du projet) : node de 15:02:33.736 à 41.885 (a) et de 33.673 à 43.825
# (b) ; les dépendances de 43.895 à 44.413 (a) et de 43.873 à 44.361 (b) ; les navigateurs de
# 44.460 à 03:06.486 (a) et de 44.513 à 04.398 (b). Chaque fois, le perdant le dit (« un autre job
# a publié l'entrée entre-temps ») ; une entrée par clé, aucun `.prepa.*`, aucun fichier écrit
# dans les entrées depuis leur publication ; les lignes node de `## Test` vertes dans les deux, et,
# sans les steps (le node de l'image), en 75 sans poser `node/node_modules`. UNE IMAGE SANS NODE
# (`espressif/idf:v5.3.2`, run 6555, racine propre à l'essai, retirée à la fin) : le step « Node
# des actions » à froid 298 840 064 / 65 205 145 / 6,0 s, puis `actions/checkout` y tourne
# (247 323 reçus, le dépôt) ; à chaud, 4 096 / 0 / 8 ms, puis le checkout. Les tests de
# `scripts/tests/outils-node.bats`, de `node --test` et de Playwright mordent : un mutant par garde
# les rougit (run 6558 ; ci-dessus, la somme retirée de la recette et du step, `.contenu` et le
# chemin du `.prepa.*` plus vérifiés, `ldd` retiré, `## Test` sans sa sortie en 75 ou sans `.pret`).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../socle.sh"

NODE_DL="https://nodejs.org/dist"

# Le format de préparation des navigateurs : il entre dans leur clé. Le changer quand la
# préparation change ce qu'elle publie.
PW_FORMAT=1

# La racine de l'image, d'où est lu son `os-release` (`/` en CI ; une suite de tests y met une
# fausse image).
R="${NODE_RACINE_IMAGE:-}"

refus() {
  echo "outils : $*"
  exit 1
}

# L'architecture du runner au sens de nodejs.org.
arch_node() {
  case "$(uname -m)" in
    x86_64) echo x64 ;;
    aarch64) echo arm64 ;;
    *) refus "architecture $(uname -m) non portée par cette recette." ;;
  esac
}

# La version du paquet npm du répertoire `$1`, lue dans son `package.json`.
version_paquet() {
  node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).version)' "$1/package.json" 2>/dev/null
}

# ── node ─────────────────────────────────────────────────────────────────────────────────────

NODE_VERSION="" NODE_ARCH="" NODE_SHA=""

node_valide() {
  [ -x "$1/bin/node" ] && [ "$(cat "$1/.sha256" 2>/dev/null)" = "$NODE_SHA" ]
}

preparer_node() {
  local d="$1" archive lu
  archive="node-v$NODE_VERSION-linux-$NODE_ARCH.tar.gz"
  # La somme est vérifiée avant toute extraction : une archive qui ne la passe pas sort ici, et le
  # `trap` efface la préparation.
  telecharger "$NODE_DL/v$NODE_VERSION/$archive" "$d/node.tar.gz" sha256 "$NODE_SHA"
  tar -xzf "$d/node.tar.gz" -C "$d" --strip-components=1 --no-same-owner
  rm -f "$d/node.tar.gz"
  lu=$("$d/bin/node" -v 2>&1) || lu=""
  [ "$lu" = "v$NODE_VERSION" ] ||
    refus "l'archive $archive donne « $lu », pas v$NODE_VERSION : l'entrée n'est pas publiée."
  printf '%s\n' "$NODE_SHA" >"$d/.sha256"
  echo "outils : l'entrée fait $(du -sb "$d" | cut -f1) octets."
}

cmd_node() {
  local projet="$1" vf decl
  vf="$projet/.node-version"
  decl="$projet/sommes-ci"
  [ -f "$vf" ] || refus "pas de $vf : aucune version de node déclarée, rien n'est posé. Y écrire la version exacte (« <majeur>.<mineur>.<correctif> »)."
  NODE_VERSION=$(cat "$vf")
  [[ "$NODE_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
    refus "$vf doit porter une version exacte de node, sans « v », seule sur sa ligne (lu : '${NODE_VERSION}')."
  NODE_ARCH=$(arch_node)
  NODE_SHA=$(declaration "$decl" node "$NODE_VERSION" "linux-$NODE_ARCH") && [[ "$NODE_SHA" =~ ^[0-9a-f]{64}$ ]] || {
    echo "outils : pas de somme déclarée pour node ${NODE_VERSION} (linux-${NODE_ARCH}) : ajouter à $decl la ligne"
    echo "         « node ${NODE_VERSION} linux-${NODE_ARCH} <sha256> », la somme de node-v${NODE_VERSION}-linux-${NODE_ARCH}.tar.gz"
    echo "         dans $NODE_DL/v${NODE_VERSION}/SHASUMS256.txt"
    exit 1
  }

  entree_immuable "$(parent_cache node)" "${NODE_VERSION}-linux-${NODE_ARCH}-${NODE_SHA:0:16}" \
    preparer_node node_valide "node ${NODE_VERSION}"
  publier_path "$ENTREE/bin"
  echo "outils : node des steps suivants : $ENTREE/bin/node ($("$ENTREE/bin/node" -v), npm $("$ENTREE/bin/node" -p 'require(process.argv[1]).version' "$ENTREE/lib/node_modules/npm/package.json"))"
}

# ── node-deps ────────────────────────────────────────────────────────────────────────────────

NODE_PROJET=""

# Ce que des dépendances prêtes disent valoir, à l'octet : la ligne que `## Test` recalcule et
# compare à `node_modules/.pret` (le même texte, des deux côtés).
pret_pour() {
  node -v && cat "$NODE_PROJET/package-lock.json"
}

deps_valide() {
  [ -d "$1/node_modules" ] && [ -f "$1/node_modules/.pret" ] && [ -f "$1/.contenu" ] &&
    pret_pour | cmp -s - "$1/node_modules/.pret" &&
    [ "$(cat "$1/.contenu")" = "$(somme_contenu "$1")" ]
}

preparer_deps() {
  local d="$1" restes
  cp "$NODE_PROJET/package.json" "$NODE_PROJET/package-lock.json" "$d/"
  (cd "$d" && npm ci --no-audit --no-fund --no-update-notifier --prefer-offline)
  [ -d "$d/node_modules" ] || refus "npm ci n'a posé aucun node_modules : l'entrée n'est pas publiée."
  restes=$(grep -rlF "$d" "$d/node_modules" || true)
  if [ -n "$restes" ]; then
    echo "outils : ces fichiers portent le chemin de la préparation, l'entrée n'est pas publiée :"
    printf '         %s\n' $restes
    exit 1
  fi
  pret_pour >"$d/node_modules/.pret"
  somme_contenu "$d" >"$d/.contenu"
  echo "outils : l'entrée fait $(du -sb "$d" | cut -f1) octets."
}

cmd_node_deps() {
  local projet="$1" vf cle
  NODE_PROJET="$projet"
  [ -f "$projet/package-lock.json" ] && [ -f "$projet/package.json" ] ||
    refus "pas de $projet/package.json et $projet/package-lock.json : rien à poser."
  command -v node >/dev/null && command -v npm >/dev/null || refus "node et npm absents du PATH (« node.sh node » d'abord)."
  vf="$projet/.node-version"
  if [ -f "$vf" ] && [ "$(node -v)" != "v$(cat "$vf")" ]; then
    echo "outils : $vf déclare node $(cat "$vf"), et le node du PATH ($(command -v node)) dit « $(node -v) » :"
    echo "         aucune dépendance n'est posée pour un autre node (« node.sh node » d'abord)."
    exit 1
  fi
  cle=$({ uname -m; pret_pour; } | sha256sum | cut -c1-16)

  entree_immuable "$(parent_cache node-modules)" "$cle" preparer_deps deps_valide \
    "les dépendances de $projet/package-lock.json (node $(node -v))"

  if lier "$ENTREE/node_modules" "$projet/node_modules" && pret_pour | cmp -s - "$projet/node_modules/.pret"; then
    echo "outils : $projet/node_modules lié à $ENTREE/node_modules : la suite le prend tel quel."
    # Les paquets posés, lus du verrou que `npm ci` laisse dans `node_modules` (sans jouer npm : il
    # écrirait son journal sur `~/.npm` à chaque appel).
    node -e '
      const l = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
      for (const [k, v] of Object.entries(l.packages || {})) console.log("         " + k.replace(/^node_modules\//, "") + " " + v.version);' \
      "$ENTREE/node_modules/.package-lock.json" || true
  else
    echo "outils : $projet/node_modules n'est pas posé : la suite refait elle-même ses dépendances."
  fi
}

# ── playwright ───────────────────────────────────────────────────────────────────────────────

PW_PROJET="" PW_VERSION=""
NAVIGATEURS=()

# Les exécutables des navigateurs de `$1` (les fichiers ELF exécutables de chaque navigateur
# installé), un par ligne.
executables() {
  local f
  find "$1" -mindepth 2 -type f -perm -u+x -print | LC_ALL=C sort | while read -r f; do
    [ "$(head -c 4 "$f" | od -An -tx1 | tr -d ' \n')" = 7f454c46 ] && printf '%s\n' "$f"
  done
}

# Rouge, avec la liste, si un exécutable des navigateurs de `$1` ne trouve pas une bibliothèque.
bibliotheques() {
  local f manque="" l
  while read -r f; do
    # Un exécutable statique (`ffmpeg-linux`) : `ldd` le dit et sort en erreur, rien ne manque.
    l=$({ ldd "$f" 2>/dev/null || true; } | awk '/not found/ { print $1 }' | tr '\n' ' ')
    [ -z "$l" ] || manque="$manque${f#"$1"/} : $l"$'\n'
  done < <(executables "$1")
  if [ -n "$manque" ]; then
    echo "outils : il manque à l'image des bibliothèques des navigateurs (ldd, LD_LIBRARY_PATH=${LD_LIBRARY_PATH:-}) :"
    printf '%s' "$manque" | sed 's/^/         /'
    echo "         Les déclarer dans le paquets-ci du projet (les paquets qui les portent), et jouer"
    echo "         « apt.sh apt <projet> » avant ce step."
    exit 1
  fi
}

pw_valide() {
  [ -f "$1/.navigateurs" ] && [ -f "$1/.contenu" ] && [ "$(cat "$1/.contenu")" = "$(somme_contenu "$1")" ]
}

preparer_pw() {
  local d="$1" n
  PLAYWRIGHT_BROWSERS_PATH="$d" "$PW_PROJET/node_modules/.bin/playwright" install "${NAVIGATEURS[@]}"
  rm -rf "$d/.links"
  n=$(find "$d" -mindepth 2 -maxdepth 2 -name INSTALLATION_COMPLETE | wc -l)
  [ "$n" -gt 0 ] || refus "playwright install n'a installé aucun navigateur : l'entrée n'est pas publiée."
  [ -n "$(executables "$d")" ] || refus "aucun exécutable dans les navigateurs installés : l'entrée n'est pas publiée."
  bibliotheques "$d"
  if grep -rlqF "$d" "$d"; then
    refus "un fichier des navigateurs porte le chemin de la préparation : l'entrée n'est pas publiée."
  fi
  printf '%s\n' "${NAVIGATEURS[@]}" >"$d/.navigateurs"
  somme_contenu "$d" >"$d/.contenu"
  echo "outils : l'entrée fait $(du -sb "$d" | cut -f1) octets."
}

cmd_playwright() {
  local projet="$1" lock lie cle
  shift
  NAVIGATEURS=("$@")
  [ "${#NAVIGATEURS[@]}" -gt 0 ] || refus "aucun navigateur demandé (« playwright <projet> chromium-headless-shell »)."
  PW_PROJET="$projet"
  lock="$projet/package-lock.json"
  [ -f "$lock" ] || refus "pas de $lock : rien à poser."
  command -v node >/dev/null || refus "node absent du PATH (« node.sh node » d'abord)."
  PW_VERSION=$(node -e '
    const l = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const p = (l.packages || {})["node_modules/playwright-core"];
    if (p && typeof p.version === "string") console.log(p.version);' "$lock")
  [[ "$PW_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
    refus "$lock ne verrouille aucune version exacte de playwright-core (lu : '${PW_VERSION}')."
  lie=$(version_paquet "$projet/node_modules/playwright-core") || lie=""
  [ "$lie" = "$PW_VERSION" ] && [ -x "$projet/node_modules/.bin/playwright" ] ||
    refus "$projet/node_modules ne porte pas le Playwright du verrou ($PW_VERSION ; lu : '${lie}') : « node.sh node-deps » d'abord."
  [ -r "$R/etc/os-release" ] || refus "pas de $R/etc/os-release : l'image ne dit pas sa distribution."
  cle=$({
    echo "node.sh playwright format $PW_FORMAT"
    uname -m
    grep -E '^(ID|VERSION_ID)=' "$R/etc/os-release"
    echo "playwright-core $PW_VERSION"
    printf '%s\n' "${NAVIGATEURS[@]}"
  } | sha256sum | cut -c1-16)

  entree_immuable "$(parent_cache playwright)" "$PW_VERSION-$cle" preparer_pw pw_valide \
    "les navigateurs de Playwright $PW_VERSION (${NAVIGATEURS[*]})"
  bibliotheques "$ENTREE"
  publier_env PLAYWRIGHT_BROWSERS_PATH "$ENTREE"
  echo "outils : PLAYWRIGHT_BROWSERS_PATH=$ENTREE :"
  find "$ENTREE" -mindepth 1 -maxdepth 1 -type d -printf '         %f\n' | LC_ALL=C sort
}

usage() {
  echo "usage : $0 node <projet> | node-deps <projet> | playwright <projet> <navigateur>…" >&2
  exit 2
}

[ -n "${2:-}" ] || usage
case "${1:-}" in
  node) cmd_node "$2" ;;
  node-deps) cmd_node_deps "$2" ;;
  playwright) shift; cmd_playwright "$@" ;;
  *) usage ;;
esac
