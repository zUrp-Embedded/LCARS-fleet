#!/usr/bin/env bash
# RECETTE PYTHON : l'interpréteur que le projet déclare, téléchargé une fois par version, puis
# l'environnement de son fichier de dépendances, créé et installé une fois par contenu de ce fichier
# et par interpréteur ; chacun rangé sous `$LCARS_CI_CACHE_DIR`, relu ensuite.
#
#   bash scripts/ci/recettes/python.sh python <projet>
#                                     l'interpréteur de `<projet>/.python-version` : une entrée
#                                     immuable par version, son `bin/` mis sur le `PATH`
#   bash scripts/ci/recettes/python.sh python-deps <requirements> [venv]
#                                     l'environnement de `<requirements>`, sur le `python3` du
#                                     `PATH`, rangé de même et lié en `venv` (`.venv` par défaut)
#
# `projet` est le répertoire qui porte `.python-version` et `sommes-ci` (`.` à la racine du dépôt) ;
# `requirements`, le fichier de dépendances du projet. Joué après « python », « python-deps »
# construit l'environnement sur l'interpréteur déclaré ; joué seul, sur le `python3` de l'image.
#
# LA MÉTHODE. Deux entrées immuables, rangées et préparées comme le dit le socle (`entree_immuable`) :
#
#   python/<version>-<triple>-<sha256, 16>/   l'archive `install_only_stripped` de
#                                             python-build-standalone, extraite : un CPython
#                                             relocalisable (il trouve sa bibliothèque d'après son
#                                             propre chemin, rien à réécrire après la publication),
#                                             sa bibliothèque standard compilée en `.pyc` à la
#                                             préparation
#   python-venv/<clé>/                        un venv complet : `python3 -m venv`, puis
#                                             `pip install --no-deps -r <requirements>`
#
# L'INTERPRÉTEUR. La version est le contenu de `<projet>/.python-version` (le fichier que lisent
# uv et pyenv), une version EXACTE, `<majeur>.<mineur>.<correctif>`, sur sa seule ligne : `3.13`,
# un nom (`pypy@3.10`), un commentaire ou une seconde ligne sont refusés, rouge (`## Test` compare
# `python3 -V` à ce contenu, tel quel). SANS `.python-version`, « python » refuse, rouge : un projet
# qui joue ce step veut un interpréteur épinglé, et une mise à jour de l'image ne doit pas changer
# le sien sans qu'il le demande. Un projet qui garde le `python3` de l'image ne joue pas ce step :
# « python-deps » seul prend le `python3` du `PATH`. La source est python-build-standalone (le
# projet d'Astral dont uv tire ses interpréteurs), sur GitHub : l'archive
# `cpython-<version>+<publication>-<triple>-install_only_stripped.tar.gz` de la publication
# `<publication>` (une date, `AAAAMMJJ`), vérifiée contre la somme que déclare `<projet>/sommes-ci`
# AVANT toute extraction ; une version sans somme déclarée est refusée, le journal dit où la lire.
# L'archive ne porte presque aucun `.pyc` (3 pour 1 074 modules en 3.13.18) : sans préparation,
# chaque step qui importe un module de la bibliothèque standard écrirait son `__pycache__` DANS
# l'entrée (le job tourne en root, rien ne l'en empêche). La préparation la compile donc entière
# (`compileall`, chemins des `.pyc` donnés pour l'entrée finale), puis vérifie que l'interpréteur
# extrait dit la version déclarée. L'entrée porte la somme de l'archive (`.sha256`) et celle de son
# contenu (`.contenu`), recalculée à chaque lecture (1,8 s à chaud, run 6531, plus bas) : un
# `.pyc` ou un paquet écrit dans l'entrée depuis sa publication la fait refuser, rouge.
#
# L'ENVIRONNEMENT. Un venv neuf à chaque job, même nourri par le volume `~/.cache/pip`, réécrit tout
# l'environnement : pip par ensurepip, puis chaque paquet décompressé et compilé. Mesuré avec
# numpy (runs 6387 et 6388, chaque commande sous sa propre enveloppe) : à chaud, `python3 -m venv`
# écrit 17 371 136 octets et `pip install` 88 297 472 (et reçoit 10 220) ; à froid, 17 371 136 et
# 121 868 288, et 17 347 894 octets reçus. Ici, l'environnement est une entrée immuable.
# La clé est la somme de ce que l'environnement dit valoir (`pret_pour` : `python3 -VV` et le
# fichier de dépendances, à l'octet), du chemin de `python3` (le `bin/python` du venv y mène : avec
# « python », c'est l'entrée de l'interpréteur, dont le nom porte sa version et sa somme) et de
# l'architecture : changer une dépendance ou l'interpréteur change l'entrée. `--no-deps` puis
# `pip check` : l'entrée porte exactement les paquets du fichier ; un fichier qui n'épingle pas une
# dépendance transitive est refusé, rouge, pas complété en silence. Les paquets viennent de
# `~/.cache/pip`, le volume que pip partageait déjà entre jobs (il y écrit chaque fichier par un
# temporaire renommé), et n'y sont lus qu'à la préparation : à chaud, pip ne tourne pas. Si le
# projet déclare un `.python-version` à côté du fichier de dépendances, « python-deps » refuse,
# rouge, un `python3` qui n'est pas à cette version (« python » n'a pas été joué avant lui).
# UN VENV PORTE DES CHEMINS ABSOLUS : les shebangs des scripts de `bin/` (`pip`, `pytest`), les
# `activate`, la ligne `command` de `pyvenv.cfg`. Préparé dans le `.prepa.*`, il est donc réécrit,
# avant la publication, pour son chemin FINAL ; la préparation refuse de publier si un fichier
# autre qu'un `.pyc` porte encore le chemin du `.prepa.*` (un `.pyc` le porte dans `co_filename`,
# que Python corrige au chargement). `bin/python` est un lien vers `python3`, et `pyvenv.cfg` ne
# nomme, hors sa ligne `command`, que l'interpréteur et son répertoire : ils valent tels quels au
# chemin final.
# Publiée, l'entrée est LIÉE en `<venv>` (un lien symbolique : rien n'est recopié, donc aucun lien
# physique à espérer entre deux montages). `.venv/bin/python` y trouve son `pyvenv.cfg`, ses paquets
# et leurs `.pyc`, compilés par pip à la préparation : un run chaud n'y écrit rien.
# Deux gardes :
#   · `<entrée>/.pret` porte `pret_pour` : la suite (`## Test`) ne prend `.venv` tel quel que s'il
#     dit valoir pour son python3 et son fichier de dépendances ; sinon elle crée le sien ;
#   · l'entrée porte la somme de son contenu (`.contenu`), recalculée à chaque lecture : une entrée
#     modifiée depuis sa publication (un `pip install` au travers du lien) est refusée, rouge.
# Un job dont `<venv>` est déjà un vrai répertoire n'y touche pas (`lier`) : la suite garde ou
# refait le sien. Sans `LCARS_CI_CACHE_DIR`, les entrées sont préparées dans le temporaire du job
# (le journal le dit) : le job reste vert, et prépare à chaque run.
# POURQUOI PAS uv ET LE VOLUME `~/.cache/uv`. Mesuré sur ce runner (runs 6387 froid et 6388 chaud,
# uv 0.13.10, `uv pip install --no-deps`) : le workspace, `~/.cache/uv` et `$LCARS_CI_CACHE_DIR` sont trois
# montages du MÊME système de fichiers (ext4, `st_dev` 2128), et le noyau refuse quand même un
# lien physique de l'un à l'autre : uv le dit (« Failed to hardlink files; falling back to full
# copy »), un fichier installé a 1 lien, et l'installation à chaud écrit 57 114 624 octets (plus
# 4 411 392 pour pytest : uv ne compile pas les `.pyc`). Le cache et l'environnement sur le même
# montage (`UV_CACHE_DIR` et le venv sous `$LCARS_CI_CACHE_DIR`), les liens sont faits (2 liens) et
# l'installation à chaud écrit 327 680 octets, mais l'environnement vit alors hors du workspace,
# refait à chaque job à un chemin que deux jobs partagent. L'entrée immuable, relue en place, ne
# copie ni ne lie rien : 0 octet. Aucun volume n'est donc demandé au runner.
#
# CE QU'UN PROJET PYTHON COPIE POUR AVOIR LA MÊME CI. Pas d'action `setup-python`, pas
# d'`actions/cache`, pas de volume à ajouter :
#   · `scripts/ci/socle.sh` et cette recette, tels quels, au même endroit l'un de l'autre ;
#   · les steps « Outils — Python » et « Dépendances — Python » du `ci.yml`, dans cet ordre, avant
#     son step de test, avec le `if:` de ce step et leur `shell:` de mesure : `bash
#     scripts/ci/recettes/python.sh python <projet>` et `… python-deps <requirements> .venv`.
#     « Outils — Python » met l'interpréteur sur le `PATH` de TOUS les steps qui le suivent : un
#     `python3` qu'ils appellent est le sien.
# CE QU'IL DÉCLARE, dans son dépôt :
#   · `<projet>/.python-version`, la version exacte, seule sur sa ligne (`<majeur>.<mineur>.<correctif>`) ;
#   · `<projet>/sommes-ci`, une ligne par architecture du runner :
#       python <version> <triple> <publication> <sha256>
#     où `<triple>` est `<arch>-unknown-linux-gnu` (`x86_64`, `aarch64`), `<publication>` la date
#     de la publication de python-build-standalone qui porte cette version, et la somme celle de
#     `cpython-<version>+<publication>-<triple>-install_only_stripped.tar.gz` dans
#     `https://github.com/astral-sh/python-build-standalone/releases/download/<publication>/SHA256SUMS` ;
#   · le fichier de dépendances, qui épingle chaque paquet ET ses dépendances transitives à une
#     version exacte, chacun avec une roue pour cette version de Python (il est installé en
#     `--no-deps`, puis `pip check` : un oubli est refusé, rouge) — pip vérifie ce qu'il télécharge,
#     aucune somme à déclarer pour eux ; et `.venv` (sans `/` : c'est un lien) dans son `.gitignore`.
# CE QUE LA RECETTE POSE pour les steps suivants : « python », le `bin/` de l'interpréteur sur le
# `PATH` (`$GITHUB_PATH`) ; « python-deps », rien (ni `PATH`, ni `GITHUB_ENV`), son seul effet est
# le lien `<venv>`. Elle LIT `LCARS_CI_CACHE_DIR`, `GITHUB_REPOSITORY`, `GITHUB_PATH` et
# `RUNNER_TEMP`.
# LES LIGNES DE `## Test` QUI VONT AVEC, dans son step de test : le prérequis (le `python3` du
# `PATH` est à la version de `.python-version`, sinon 75 : jamais un venv sur un autre
# interpréteur), celle qui garde `.venv` s'il vaut pour ce python3 et ce fichier (`.venv/.pret`),
# sinon crée et installe le sien (75 si pip échoue : un pod sans réseau), celle qui imprime la
# version de l'environnement et la compare à la déclarée, puis les outils appelés par
# `.venv/bin/python -m …` :
#   command -v python3 >/dev/null && [ "$(python3 -V 2>&1)" = "Python $(cat <projet>/.python-version)" ] || { echo "Prérequis absent : python3 (la version de <projet>/.python-version)."; exit 75; }
#   { python3 -VV && cat <requirements>; } | cmp -s - .venv/.pret || { rm -rf .venv && python3 -m venv .venv && .venv/bin/python -m pip install --disable-pip-version-check --no-deps -r <requirements> && { python3 -VV && cat <requirements>; } >.venv/.pret; } || { echo "Prérequis absent : l'environnement Python de <requirements>."; exit 75; }
#   .venv/bin/python -c 'import platform, sys; print("Python de la suite : " + sys.version); sys.exit(platform.python_version() != open("<projet>/.python-version").read().strip())'
#   .venv/bin/python -m pytest -q <projet>
# LE VOLUME QU'ELLE LIT, sans en demander un nouveau : `~/.cache/pip`, à la préparation de
# l'environnement seulement. L'interpréteur n'est sur aucun volume.
# LES RUNS QUI LA PROUVENT. L'INTERPRÉTEUR DÉCLARÉ ET SON ENVIRONNEMENT (Python 3.13.18, l'image
# portant 3.12.3), le `ci.yml` de ci-banc à `name:` et `on:` près, même tête : à froid (run 6529,
# clés jamais vues), « Outils — Python » reçoit 36 777 062 octets (l'archive : 35 634 173) et en
# écrit 144 785 408 (dont 35 639 296 annulés avant le disque) en 4,7 s, l'entrée fait 117 769 982
# octets ; « Dépendances — Python », sur lui, reçoit 70 octets (la roue cp313 de numpy, 15,7 Mo,
# était déjà sur `~/.cache/pip`, apportée par la course 6528) et en écrit 104 304 640 en 10,2 s,
# l'entrée fait 79 649 917 octets ; le job dure 135,2 s. À chaud (run 6531), le premier reçoit
# 0 octet et en écrit 4 096 en 1,8 s (la somme du contenu de l'entrée, relue, en est l'essentiel),
# le second 0 et 0 en 0,9 s ; les autres steps restent à leur base. Sans les steps, sur le
# `python3` de l'image, le prérequis de `## Test` sort en 75 sans créer de `.venv` (run 6528).
# DEUX JOBS QUI PRÉPARENT LE MÊME INTERPRÉTEUR ET LE MÊME ENVIRONNEMENT (run 6528, les deux partis
# sans entrée Python, dans une racine propre à l'essai, retirée à la fin) : l'interpréteur, préparé
# de 13:00:02.864 à 10.668 (b) et de 02.897 à 10.326 (a) ; l'environnement, de 10.810 à 22.301 (b)
# et de 10.889 à 22.062 (a). Chaque fois, le perdant (b) le dit (« un autre job a publié l'entrée
# entre-temps : la sienne est lue, la mienne jetée ») ; une entrée de chaque, aucun `.prepa.*`
# restant ; le `python3` du `PATH` et le `bin/python` de `.venv` mènent à l'entrée publiée de
# l'interpréteur, où aucun fichier n'a été écrit depuis la préparation de l'environnement ; les
# deux jobs verts, et les lignes Python de `## Test` aussi (« Python de la suite : 3.13.18 … »,
# 17 tests).
# L'ENVIRONNEMENT, sur le `python3` de l'image (avant l'interpréteur déclaré), le `ci.yml` de
# ci-banc à `name:` et `on:` près, même tête : à froid (run 6385, clé
# jamais vue), « Dépendances — Python » reçoit 16 796 290 octets (numpy, 15,7 Mo) et en écrit
# 138 194 944 en 6,2 s ; à chaud (run 6386), 0 et 0 en 0,3 s. Dans « Suite », à chaud (runs 6387 et
# 6388) : la ligne qui garde `.venv` 0 octet écrit, pytest 49 152. Seule avec le socle, dans un
# répertoire qui ne porte que lui, elle et `python/` : 4 096 écrits, 86 reçus, puis pytest vert
# (run 6509, job `python`).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../socle.sh"

PBS_DL="https://github.com/astral-sh/python-build-standalone/releases/download"

# Les valeurs que lisent la préparation et la validité de l'interpréteur.
PY_VERSION="" PY_TRIPLE="" PY_PUBLICATION="" PY_SHA=""

interpreteur_valide() {
  [ -x "$1/bin/python3" ] && [ "$(cat "$1/.sha256" 2>/dev/null)" = "$PY_SHA" ] &&
    [ -f "$1/.contenu" ] && [ "$(cat "$1/.contenu")" = "$(somme_contenu "$1")" ]
}

preparer_interpreteur() {
  local d="$1" final="$2" archive lu
  archive="cpython-$PY_VERSION+$PY_PUBLICATION-$PY_TRIPLE-install_only_stripped.tar.gz"
  # La somme est vérifiée avant toute extraction : une archive qui ne la passe pas sort ici, et le
  # `trap` efface la préparation.
  telecharger "$PBS_DL/$PY_PUBLICATION/${archive//+/%2B}" "$d/python.tar.gz" sha256 "$PY_SHA"
  tar -xzf "$d/python.tar.gz" -C "$d" --strip-components=1 --no-same-owner
  rm -f "$d/python.tar.gz"
  lu=$("$d/bin/python3" -V 2>&1) || lu=""
  if [ "$lu" != "Python $PY_VERSION" ]; then
    echo "outils : l'archive $archive donne « $lu », pas Python $PY_VERSION : l'entrée n'est pas publiée."
    exit 1
  fi
  # La bibliothèque standard compilée ici, pour le chemin final de l'entrée : aucun step n'aura
  # de `.pyc` à écrire dans l'entrée. `-B` : les modules que `compileall` importe lui-même ne
  # laissent pas de `.pyc` au chemin de la préparation ; `-f` : tout est recompilé, rien n'est gardé.
  "$d/bin/python3" -I -B -m compileall -q -f -j0 -s "$d" -p "$final" "$d/lib"
  printf '%s\n' "$PY_SHA" >"$d/.sha256"
  somme_contenu "$d" >"$d/.contenu"
}

cmd_python() {
  local projet="$1" vf decl lu
  vf="$projet/.python-version"
  decl="$projet/sommes-ci"
  if [ ! -f "$vf" ]; then
    echo "outils : pas de $vf : aucune version d'interpréteur déclarée, rien n'est posé. Y écrire la"
    echo "         version exacte (« <majeur>.<mineur>.<correctif> »), ou ne pas jouer ce step : « python-deps »"
    echo "         seul prend le python3 de l'image."
    exit 1
  fi
  PY_VERSION=$(cat "$vf")
  if ! [[ "$PY_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "outils : $vf doit porter une version exacte de Python, seule sur sa ligne (lu : '${PY_VERSION}')."
    exit 1
  fi
  case "$(uname -m)" in
    x86_64 | aarch64) PY_TRIPLE="$(uname -m)-unknown-linux-gnu" ;;
    *) echo "outils : architecture $(uname -m) non portée par cette recette."; exit 1 ;;
  esac
  lu=$(declaration "$decl" python "$PY_VERSION" "$PY_TRIPLE") || lu=""
  read -r PY_PUBLICATION PY_SHA <<<"$lu" || true
  if ! [[ "$PY_PUBLICATION" =~ ^[0-9]{8}$ && "$PY_SHA" =~ ^[0-9a-f]{64}$ ]]; then
    echo "outils : pas de somme déclarée pour Python ${PY_VERSION} (${PY_TRIPLE}) : ajouter à $decl la ligne"
    echo "         « python ${PY_VERSION} ${PY_TRIPLE} <publication> <sha256> », la somme de"
    echo "         cpython-${PY_VERSION}+<publication>-${PY_TRIPLE}-install_only_stripped.tar.gz dans"
    echo "         $PBS_DL/<publication>/SHA256SUMS"
    exit 1
  fi

  entree_immuable "$(parent_cache python)" "${PY_VERSION}-${PY_TRIPLE}-${PY_SHA:0:16}" \
    preparer_interpreteur interpreteur_valide "Python ${PY_VERSION}"
  publier_path "$ENTREE/bin"
  echo "outils : python3 des steps suivants : $ENTREE/bin/python3 ($("$ENTREE/bin/python3" -VV))"
}

# Le fichier de dépendances de l'environnement à poser.
PY_REQ=""

# Ce qu'un environnement prêt dit valoir, à l'octet : la ligne que `## Test` recalcule et compare à
# `.venv/.pret` (le même texte, des deux côtés).
pret_pour() {
  python3 -VV && cat "$1"
}

venv_valide() {
  [ -x "$1/bin/python" ] && [ -f "$1/.pret" ] && [ -f "$1/.contenu" ] &&
    pret_pour "$PY_REQ" | cmp -s - "$1/.pret" &&
    [ "$(cat "$1/.contenu")" = "$(somme_contenu "$1")" ]
}

preparer_venv() {
  local d="$1" final="$2" restes
  # `--prompt` : sans lui, les `activate` prennent pour invite le nom du `.prepa.*`.
  python3 -m venv --prompt "${final##*/}" "$d"
  "$d/bin/python" -m pip install --disable-pip-version-check --no-input --no-deps -r "$PY_REQ"
  "$d/bin/python" -m pip check --disable-pip-version-check
  # Les chemins absolus du venv, réécrits pour son chemin final : ceux de `bin/` et de
  # `pyvenv.cfg`, les seuls fichiers, hors `.pyc`, qui portent le chemin de la préparation.
  python3 -I - "$d" "$final" <<'PY'
import os, sys

prepa, final = (os.fsencode(a) for a in sys.argv[1:3])
bin_ = os.path.join(prepa, b"bin")
for p in [os.path.join(prepa, b"pyvenv.cfg")] + [os.path.join(bin_, n) for n in os.listdir(bin_)]:
    if os.path.islink(p) or not os.path.isfile(p):
        continue
    with open(p, "rb") as f:
        b = f.read()
    if prepa in b:
        with open(p, "wb") as f:
            f.write(b.replace(prepa, final))
PY
  restes=$(grep -rlF --exclude='*.pyc' "$d" "$d" || true)
  if [ -n "$restes" ]; then
    echo "outils : ces fichiers portent encore le chemin de la préparation, l'entrée n'est pas publiée :"
    printf '         %s\n' $restes
    exit 1
  fi
  pret_pour "$PY_REQ" >"$d/.pret"
  somme_contenu "$d" >"$d/.contenu"
}

cmd_python_deps() {
  local req="$1" venv="$2" py cle vf
  [ -f "$req" ] || { echo "outils : pas de $req : rien à poser."; exit 1; }
  py=$(command -v python3) || { echo "outils : python3 absent du PATH."; exit 1; }
  vf="$(dirname "$req")/.python-version"
  if [ -f "$vf" ] && [ "$(python3 -V 2>&1)" != "Python $(cat "$vf")" ]; then
    echo "outils : $vf déclare Python $(cat "$vf"), et le python3 du PATH ($py) dit « $(python3 -V 2>&1) » :"
    echo "         aucun environnement n'est posé sur un autre interpréteur (« python.sh python » d'abord)."
    exit 1
  fi
  PY_REQ="$req"
  cle=$({ uname -m; printf '%s\n' "$py"; pret_pour "$req"; } | sha256sum | cut -c1-16)

  entree_immuable "$(parent_cache python-venv)" "$cle" preparer_venv venv_valide \
    "l'environnement de $req ($(python3 -V))"

  if lier "$ENTREE" "$venv" && pret_pour "$req" | cmp -s - "$venv/.pret"; then
    echo "outils : $venv lié à $ENTREE : la suite le prend tel quel."
    echo "outils : son interpréteur : $(readlink -f "$venv/bin/python")"
    "$venv/bin/python" -m pip list --disable-pip-version-check --format=freeze
  else
    echo "outils : $venv n'est pas posé : la suite crée elle-même son environnement."
  fi
}

usage() {
  echo "usage : $0 python <projet> | python-deps <requirements> [venv]" >&2
  exit 2
}

[ -n "${2:-}" ] || usage
case "${1:-}" in
  python) cmd_python "$2" ;;
  python-deps) cmd_python_deps "$2" "${3:-.venv}" ;;
  *) usage ;;
esac
