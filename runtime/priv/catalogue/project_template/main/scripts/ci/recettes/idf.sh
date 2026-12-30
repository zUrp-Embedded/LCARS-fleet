#!/usr/bin/env bash
# RECETTE ESP-IDF : IDF à la version que le projet déclare, cloné une fois par version ; les outils
# de construction de ses cibles et son environnement Python, posés une fois par IDF, cibles et
# interpréteur ; les composants du registre d'Espressif que verrouille son `dependencies.lock`, pris
# une fois par verrou ; chacun rangé sous `$LCARS_CI_CACHE_DIR`, relu ensuite, dans l'image du job.
# Ni l'image `espressif/idf`, ni volume.
#
#   bash scripts/ci/recettes/idf.sh idf <projet>
#                                     IDF de `<projet>/sommes-ci` : une entrée immuable par version,
#                                     lue par `IDF_PATH`
#   bash scripts/ci/recettes/idf.sh idf-outils <projet>
#                                     les outils des cibles de `<projet>/sommes-ci` et l'environnement
#                                     Python d'IDF, sur le `python3` du `PATH` : une entrée immuable
#                                     par IDF, cibles et interpréteur, lue par `IDF_TOOLS_PATH`, et
#                                     son `export-ci.sh`
#   bash scripts/ci/recettes/idf.sh idf-composants <projet>
#                                     les composants que verrouille `<projet>/dependencies.lock` :
#                                     un miroir partiel du registre, une entrée immuable par verrou,
#                                     lue par `IDF_COMPONENT_LOCAL_STORAGE_URL`
#   bash scripts/ci/recettes/idf.sh inchangees
#                                     après la construction : les trois entrées lues par le job sont
#                                     celles qui ont été publiées, sinon rouge
#
# `projet` est le répertoire du projet IDF (son `CMakeLists.txt`, `dependencies.lock` et
# `sommes-ci`). Dans cet ordre, après « python » si le projet joue la recette Python : « idf-outils »
# lit l'IDF qu'« idf » a posé, « idf-composants » le gestionnaire de composants qu'« idf-outils » a
# installé.
#
# LA MÉTHODE. Trois entrées immuables, rangées et préparées comme le dit le socle (`entree_immuable`) :
#
#   idf/<version>-<commit, 16>-<marqueur .pyc>/esp-idf/
#                                 l'étiquette d'IDF et ses sous-modules, sans `.git`, ses `.py`
#                                 compilés ; `.commit`, `.contenu`
#   idf-outils/<clé>/             `IDF_TOOLS_PATH` : `tools/<outil>/<version>/` des cibles,
#                                 `python_env/` (le venv d'IDF), le `tools.json` réduit, et
#                                 `export-ci.sh` ; `.contenu`
#   idf-composants/<clé>/miroir/  le miroir partiel du registre (`compote registry sync`) ;
#                                 `.composants`, `.contenu`
#
# Chacune porte la somme de son contenu (`.contenu`), recalculée à chaque lecture (environ 1 s pour
# IDF, 1,5 s pour les outils, run 6571) : une entrée modifiée depuis sa publication est refusée,
# rouge. Le job tourne en root : rien n'empêcherait IDF, ses scripts ou pip d'écrire dans une
# entrée, et c'est ce que les trois préparations ferment, puis ce que `inchangees` constate.
#
# IDF. `<projet>/sommes-ci` déclare l'étiquette et le commit qu'elle porte. La préparation clone
# l'étiquette, sans histoire, et ses sous-modules aux commits que son arbre fixe (`git clone --depth
# 1 --branch <étiquette> --recurse-submodules --shallow-submodules`), depuis
# `https://github.com/espressif/esp-idf.git` ; puis elle vérifie que `HEAD` est le commit déclaré :
# c'est la somme d'IDF, son arbre fixe chaque fichier et le commit de chaque sous-module, et git a
# vérifié chaque objet reçu. Un autre commit (une étiquette déplacée, un faux dépôt) n'est jamais
# publié. Les `.git` sont retirés (la construction ne les lit pas), et
# `version.txt` porte l'étiquette : c'est là qu'IDF lit sa version sans git (`idf.py --version` dit
# « ESP-IDF v5.3.2 » ; `git describe` échoue, et IDF le dit, sans conséquence). Les `.py` d'IDF sont
# compilés à la préparation, pour le chemin final et pour le `python3` du `PATH` (les quelques
# fichiers qui ne compilent pas, des gabarits ou du Python 2, ne s'importent pas non plus) : le
# marqueur de ses `.pyc` (`cpython-313`) est dans le nom de l'entrée, un autre interpréteur aurait la
# sienne, et « idf-outils » refuse un IDF dont les `.pyc` ne sont pas ceux de son `python3`. Sans
# ces `.pyc` ET sans `PYTHONDONTWRITEBYTECODE`, la construction écrit 10 `.pyc` dans l'arbre (ldgen,
# gen_esp32part, python_version_checker ; 16 chemins nouveaux ou modifiés), et `inchangees` la
# rougit (run 6572, mutant `sans-pyc-ni-env`) ; chacun des deux suffit seul (6572 `sans-pyc` et
# 6575 `sans-env`, `inchangees` vert) : la recette garde les deux.
#
# LES OUTILS. `idf_tools.py install` d'IDF, sur un `tools.json` réduit aux outils des cibles
# déclarées : ceux qu'IDF installe toujours pour l'une d'elles (`install: always`) sans le débogage
# ni l'émulation (`openocd-*`, `*-gdb`, `qemu-*` : rien ici ne flashe ni ne débogue, et openocd ne
# démarre pas dans l'image par défaut, faute de libusb, ce qui faisait refuser toute l'installation),
# plus cmake et ninja, qu'IDF attend du système et que l'image n'a pas. Les archives et leurs sommes
# sont celles qu'Espressif publie dans ce `tools.json` : `idf_tools.py` vérifie chaque archive avant
# de l'extraire, puis chaque outil extrait (sa version) ; elles sont ensuite effacées (`dist/`). Pour
# esp32c3 : riscv32-esp-elf (la chaîne de compilation), cmake, ninja, esp-rom-elfs (leurs tailles :
# plus bas, LES RUNS). Puis `idf_tools.py install-python-env`, le venv d'IDF (`python_env/`) : ses paquets viennent du volume `~/.cache/pip`, de PyPI et de
# l'index d'Espressif, aux versions du fichier de contraintes qu'Espressif publie pour cette version
# d'IDF (`espidf.constraints.v<majeur>.<mineur>.txt`, gardé dans l'entrée : à chaud, rien ne le
# retélécharge, la vérification des dépendances le lit hors ligne). Le venv porte le chemin de la
# préparation (shebangs, `pyvenv.cfg`) : réécrit pour le chemin final, comme le fait la recette
# Python, et la préparation refuse de publier si un fichier autre qu'un `.pyc` le porte encore. La
# clé est la somme de l'entrée d'IDF (sa version, son commit, ses `.pyc`), des cibles, du chemin et
# de la version de `python3` (le venv nomme son interpréteur) et de l'architecture.
# CE QUE `export.sh` FAIT À CHAQUE APPEL, `export-ci.sh` LE FAIT UNE FOIS. `$IDF_PATH/export.sh`
# rejoue `idf_tools.py export` sur le `tools.json` complet d'IDF (il refuserait les outils absents),
# et vérifie les dépendances Python à chaque appel. La préparation joue `export` une fois, sur le
# `tools.json` réduit, et en écrit le résultat pour le chemin final : `export-ci.sh` exporte
# `IDF_PATH`, `IDF_TOOLS_PATH`, `IDF_PYTHON_ENV_PATH`, `ESP_ROM_ELF_DIR`, `ESP_IDF_VERSION`, le
# `PATH` des outils et du venv, et `PYTHONDONTWRITEBYTECODE=1` (aucun interpréteur n'écrit de
# `.pyc`, même pour un module que la préparation n'a pas compilé). Rien n'est mis sur le `PATH` du
# job : le cmake d'IDF passerait devant celui d'une autre chaîne (celui du jeu apt de Qt, ici), et le
# `python3` du venv devant l'interpréteur du projet ; la suite lit `export-ci.sh` dans un sous-shell.
#
# LES COMPOSANTS. À chaque configuration (`idf.py reconfigure`, `build`), le gestionnaire de
# composants d'IDF, même avec `dependencies.lock` et `managed_components/` en place, demande au
# registre chaque composant verrouillé à sa version, pour en comparer le `component_hash` à celui du
# verrou (`is_solve_required`, idf-component-manager 2.5.2 ; `IDF_COMPONENT_CHECK_NEW_VERSION=0` ne
# l'arrête pas) ; sans réseau, il le dit (« Cannot establish a connection to the component
# registry ») et passe. Un miroir local, nommé par `IDF_COMPONENT_LOCAL_STORAGE_URL`, est lu AVANT
# le registre, et la recherche s'arrête au premier qui a la version (`local_first_mode`) : le
# registre n'est plus interrogé. La préparation fait ce miroir (`compote registry sync --component
# <espace>/<nom>==<version>…`, les seules versions du verrou), puis vérifie, avant de le publier, que
# chaque composant y est au `component_hash` du verrou : sa fiche, et le contenu de son zip, haché
# comme le fait le gestionnaire (`validate_hash_eq_hashdir`). La somme est donc celle du verrou
# commité ; le gestionnaire la revérifie en posant le composant. La clé est la somme des composants
# du verrou (espace, nom, version, `component_hash`, registre) : un verrou qui change sans changer
# ses composants garde l'entrée. À la configuration, le gestionnaire pose `managed_components/` dans
# le projet et son cache, `~/.cache/Espressif/ComponentManager`, depuis le miroir : propres au job.
#
# APRÈS LA CONSTRUCTION. `inchangees` recalcule la somme du contenu des trois entrées que le job a
# lues (par `IDF_PATH`, `IDF_TOOLS_PATH` et `IDF_COMPONENT_LOCAL_STORAGE_URL`) et la compare à celle
# de leur publication : rouge si l'une a changé, avec la liste de ce qui y a été écrit (les fichiers
# plus récents que son `.contenu`). C'est le constat dans le job lui-même : sinon le job suivant
# refuserait l'entrée, trop tard.
#
# CE QU'UN PROJET ESP-IDF COPIE POUR AVOIR LA MÊME CI. Pas de `container: espressif/idf:<version>`,
# pas d'action `setup-*`, pas d'`actions/cache`, pas de volume à ajouter :
#   · `scripts/ci/socle.sh` et cette recette, tels quels, au même endroit l'un de l'autre ;
#   · les steps « Outils — ESP-IDF », « Outils — ESP-IDF (outils des cibles) » et « Dépendances —
#     ESP-IDF (composants) » du `ci.yml`, dans cet ordre, avant son step de test, avec le `if:` de ce
#     step et leur `shell:` de mesure : `bash scripts/ci/recettes/idf.sh idf <projet>`, `…
#     idf-outils <projet>` et `… idf-composants <projet>` ; puis, après le step de test, avec le même
#     `if:`, « Entrées — ESP-IDF inchangées » (`… inchangees`) ;
#   · pour un interpréteur épinglé (le venv d'IDF le prend), « Outils — Python » de la recette Python
#     avant eux ; sans lui, c'est le `python3` de l'image (il lui faut `venv`).
# CE QU'IL RETIRE S'IL TOURNAIT DANS L'IMAGE `espressif/idf` : le `container: espressif/idf:<version>`
# du job (le job reprend l'image par défaut, `catthehacker/ubuntu:act-latest`, qui porte node : le
# step qui téléchargeait node pour `actions/checkout` à chaque run part aussi), et le
# `. $IDF_PATH/export.sh` de son step de test, remplacé par `. "$IDF_TOOLS_PATH/export-ci.sh"`. Son
# `idf.py build` reste tel quel. L'image ne retire rien d'elle-même du disque du runner : un projet qui
# la quitte demande à lcars-fleet de la retirer : 8,06 Go par version (mesurés par l'exploration
# #26 de ci-banc, runs 6493 à 6519), contre 1 677 155 322 octets pour les entrées d'IDF et de ses
# outils (416 058 113 et 1 261 097 209, runs 6571 et 6572).
# CE QU'IL DÉCLARE, dans `<projet>` :
#   · `sommes-ci`, deux lignes :
#       idf <étiquette> <commit>
#       cibles <cible>…
#     où `<étiquette>` est `v<majeur>.<mineur>.<correctif>` et `<commit>` le commit qu'elle porte
#     (`git ls-remote https://github.com/espressif/esp-idf.git '<étiquette>^{}'`), et les cibles
#     celles pour lesquelles il construit (`esp32c3`…) ;
#   · `dependencies.lock` commité (le gestionnaire de composants l'écrit : ses `component_hash` sont
#     les sommes des composants), et `idf_component.yml` qui épingle chaque composant ;
#   · dans son `.gitignore` : `sdkconfig`, `sdkconfig.old`, `managed_components/` et `build/`.
# CE QUE LA RECETTE POSE pour les steps suivants, par `$GITHUB_ENV`, rien sur le `PATH` : « idf »,
# `IDF_PATH` ; « idf-outils », `IDF_TOOLS_PATH` ; « idf-composants »,
# `IDF_COMPONENT_LOCAL_STORAGE_URL`. Elle LIT `LCARS_CI_CACHE_DIR`, `GITHUB_REPOSITORY`,
# `GITHUB_ENV`, `RUNNER_TEMP` et le `python3` du `PATH` ; la préparation, le réseau (GitHub, les
# archives d'Espressif, PyPI et le registre) et le volume `~/.cache/pip`. Sans
# `LCARS_CI_CACHE_DIR`, les entrées sont préparées dans le temporaire du job (le journal le dit) : le
# job reste vert, et prépare à chaque run.
# LES LIGNES DE `## Test` QUI VONT AVEC, dans son step de test : le prérequis (`export-ci.sh` est là,
# et l'IDF qu'il pose est à la version déclarée, lue dans son `tools/cmake/version.cmake`, sinon 75),
# la configuration (75 si le gestionnaire ne peut joindre ni miroir ni registre : un pod sans
# réseau), puis la construction et ce que la suite vérifie du firmware :
#   [ -r "${IDF_TOOLS_PATH:-}/export-ci.sh" ] && (. "$IDF_TOOLS_PATH/export-ci.sh" && [ "v$(sed -n 's/^set(IDF_VERSION_[A-Z]* \([0-9]*\))$/\1/p' "$IDF_PATH/tools/cmake/version.cmake" | paste -sd.)" = "$(sed -n 's/^idf \(v[^ ]*\) .*$/\1/p' <projet>/sommes-ci)" ]) || { echo "Prérequis absent : …"; exit 75; }
#   r=0; o=$(. "$IDF_TOOLS_PATH/export-ci.sh" && cd <projet> && idf.py reconfigure 2>&1) || r=$?; printf '%s\n' "$o"; [ "$r" -eq 0 ] || { ! printf '%s\n' "$o" | grep -q 'Cannot establish a connection to the component registry' || { echo "Prérequis absent : …"; exit 75; }; exit "$r"; }
#   (. "$IDF_TOOLS_PATH/export-ci.sh" && cd <projet> && idf.py build && <ce qu'il vérifie>)
# AUCUN VOLUME, ET PAS DE CCACHE. IDF, ses outils et les composants sont des entrées immuables sous
# `$LCARS_CI_CACHE_DIR` ; ce que la construction écrit (`build/`, 477 773 824 octets à chaud, run
# 6571, plus 29 622 272 pour la configuration) est propre au job, et la recette ne l'épargne pas : un
# ccache vide l'écrit presque deux fois (816 Mo), un ccache chaud sur un volume du runner n'en
# retirerait qu'environ 20 % (environ 400 Mo écrits ; ces deux-là sont mesurés par l'exploration #26
# de ci-banc, runs 6493 à 6519, sa note `explorations/issue-26.md` sur la branche
# `lcars/issue-26-engineer`). Le volume `~/.cache/ccache` est une option, pas une demande.
# La construction tourne sans ccache : `idf.py` ne l'active que sous `--ccache` ou
# `IDF_CCACHE_ENABLE=1` (ni la recette ni la suite ne la posent), et ccache n'est pas parmi les
# outils posés. Aucun volume de plus que ceux de tous les
# jobs dans les runs ci-dessous.
#
# LES RUNS QUI LA PROUVENT. Le sous-projet de ci-banc (`idf/` : IDF v5.3.2, esp32c3,
# `espressif/led_strip` 3.0.3), dans l'image par défaut, avec le Python 3.13.18 de la recette Python.
# Le `ci.yml` de ci-banc à `name:` et `on:` près : à froid (run 6573, clés jamais vues), en écrits /
# reçus / durée, « Outils — ESP-IDF » 610 832 384 / 126 614 469 / 65,1 s, l'entrée 416 058 113
# octets ; « Outils — ESP-IDF (outils des cibles) » 1 520 844 800 / 210 117 104 / 49,9 s, l'entrée
# 1 261 097 209 octets (chaîne riscv32 1 018 777 673, cmake 153 276 700, ninja 273 768, esp-rom-elfs
# 6 393 560, venv 82 332 329) ; « Dépendances — ESP-IDF (composants) » 217 088 / 94 856 / 1,4 s,
# l'entrée 35 988 octets ; « Suite » 1 589 469 184 / 70 / 97,9 s ; « Entrées — ESP-IDF inchangées »
# 0 / 0 / 1,1 s ; le job 228,1 s (tailles des entrées : runs 6571 et 6572, même contenu). À chaud
# (run 6574) : 4 096 / 0, 4 096 / 0 et 4 096 / 0, en 0,36, 0,99 et 0,66 s ; « Suite » 1 589 465 088
# / 210 ; les autres steps restent à leur base ; le job 105,1 s. Les lignes IDF de `## Test`, chacune
# mesurée à part, à chaud (run 6571) : le prérequis 0 / 0, la configuration 29 622 272 / 70 (7,5 s),
# la construction et la vérification du firmware 477 773 824 / 70 (20,9 s) : le gestionnaire de
# composants n'interroge pas le registre (sans le miroir, sans réseau : « Cannot establish a
# connection to the component registry », vu en local). DEUX JOBS QUI PRÉPARENT IDF, LES OUTILS ET
# LES COMPOSANTS (run 6572, partis sans entrée, dans une racine propre à l'essai, retirée à la fin ;
# l'interpréteur relu du cache du projet) : IDF de 17:11:33.026 à 12:52.974 (a) et de 32.948 à
# 12:58.385 (b) ; les outils de 12:58.500 à 14:26.940 (a) et de 12:58.436 à 14:27.746 (b) ; les
# composants de 14:27.803 à 30.055 (a) et de 27.794 à 29.965 (b). Chaque fois, le perdant le dit
# (« un autre job a publié l'entrée entre-temps ») ; une entrée par clé, aucun `.prepa.*`, les deux
# construisent le firmware et `inchangees` est vert dans les deux. Les tests de
# `scripts/tests/outils-idf.bats` mordent : un mutant par garde les rougit (le commit, la fiche et le
# contenu d'un composant, l'exclusion du débogage, la réécriture du venv, la somme de `inchangees`,
# la compilation des `.py`, `.contenu`, `PYTHONDONTWRITEBYTECODE`, `dist/`, le marqueur des `.pyc`,
# le prérequis de `## Test` sans la version).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../socle.sh"

# Le dépôt d'IDF (une suite de tests y met un dépôt local).
IDF_DEPOT="${IDF_DEPOT:-https://github.com/espressif/esp-idf.git}"

# Le format des préparations : il entre dans les clés. Le changer quand une préparation change ce
# qu'elle publie.
IDF_FORMAT=1

refus() {
  echo "outils : $*"
  exit 1
}

# Les outils d'IDF que la recette ne pose jamais : le débogage et l'émulation (ni la construction ni
# ses vérifications ne les jouent ; openocd ne démarre pas dans l'image par défaut, faute de libusb).
OUTILS_EXCLUS_RE='^(openocd-.*|.*-gdb|qemu-.*)$'

# Les outils `on_request` que la construction demande, et que l'image par défaut n'a pas.
OUTILS_EN_PLUS="cmake ninja"

# ── déclaration ──────────────────────────────────────────────────────────────────────────────

IDF_PROJET="" IDF_DECL="" IDF_VERSION="" IDF_COMMIT=""
CIBLES=()

# Lit, dans `<projet>/sommes-ci`, la version d'IDF et son commit, puis les cibles.
lire_declaration() {
  local lu
  # shellcheck disable=SC2034 # affectée sans être lue ; gardée telle que dans ci-banc, la directive seule change
  IDF_PROJET="$1"
  IDF_DECL="$1/sommes-ci"
  lu=$(declaration "$IDF_DECL" idf) || lu=""
  read -r IDF_VERSION IDF_COMMIT _ <<<"$lu" || true
  if ! [[ "$IDF_VERSION" =~ ^v[0-9]+\.[0-9]+(\.[0-9]+)?$ && "$IDF_COMMIT" =~ ^[0-9a-f]{40}$ ]]; then
    echo "outils : pas de version d'IDF déclarée : ajouter à $IDF_DECL la ligne"
    echo "         « idf v<majeur>.<mineur>.<correctif> <commit> », où <commit> est le commit (40 chiffres"
    echo "         hexadécimaux) que l'étiquette porte : git ls-remote $IDF_DEPOT 'v<version>^{}'"
    exit 1
  fi
  lu=$(declaration "$IDF_DECL" cibles) || lu=""
  read -r -a CIBLES <<<"$lu" || true
  [ "${#CIBLES[@]}" -gt 0 ] ||
    refus "pas de cibles déclarées : ajouter à $IDF_DECL la ligne « cibles <cible>… »."
  local c
  for c in "${CIBLES[@]}"; do
    [[ "$c" =~ ^esp32[a-z0-9]*$ ]] || refus "$IDF_DECL : « $c » n'est pas une cible d'IDF (esp32…)."
  done
}

# Le marqueur des `.pyc` de l'interpréteur du `PATH` (`cpython-313`) : ceux que la préparation
# compile, et la seule partie de l'interpréteur dont l'arbre d'IDF dépend.
marqueur_pyc() {
  python3 -I -c 'import sys; print(sys.implementation.cache_tag)'
}

# ── idf ──────────────────────────────────────────────────────────────────────────────────────

idf_valide() {
  [ -f "$1/esp-idf/tools/idf.py" ] && [ "$(cat "$1/.commit" 2>/dev/null)" = "$IDF_COMMIT" ] &&
    [ -f "$1/.contenu" ] && [ "$(cat "$1/.contenu")" = "$(somme_contenu "$1")" ]
}

preparer_idf() {
  local d="$1" final="$2" lu
  # L'étiquette, et ses sous-modules aux commits que son arbre fixe, sans histoire.
  git -c advice.detachedHead=false clone -q --depth 1 --branch "$IDF_VERSION" \
    --recurse-submodules --shallow-submodules --jobs 8 "$IDF_DEPOT" "$d/esp-idf"
  # La somme : le commit de l'étiquette. Son arbre fixe chaque fichier, et le commit de chaque
  # sous-module ; git a vérifié chaque objet reçu. Un autre commit sort ici, rien n'est publié.
  lu=$(git -C "$d/esp-idf" rev-parse HEAD)
  [ "$lu" = "$IDF_COMMIT" ] ||
    refus "l'étiquette $IDF_VERSION de $IDF_DEPOT porte le commit $lu, pas $IDF_COMMIT (déclaré dans $IDF_DECL) : l'entrée n'est pas publiée."
  git -C "$d/esp-idf" submodule status --recursive | awk 'substr($0, 1, 1) != " " { bad = 1; print "outils : sous-module non posé : " $0 } END { exit bad }' ||
    refus "un sous-module d'IDF n'est pas au commit que son arbre fixe : l'entrée n'est pas publiée."
  # Sans `.git`, IDF lit sa version dans `version.txt`. La construction ne lit pas les `.git`.
  find "$d/esp-idf" -name .git -prune -exec rm -rf {} +
  printf '%s\n' "$IDF_VERSION" >"$d/esp-idf/version.txt"
  # Les `.py` d'IDF compilés ici, pour le chemin final de l'entrée et pour cet interpréteur : aucun
  # step n'aura de `.pyc` à écrire dans l'arbre. Un fichier qui ne compile pas (un gabarit, du
  # Python 2) ne s'importe pas non plus : Python n'en écrira jamais le `.pyc`.
  python3 -I -B -W ignore -m compileall -qq -f -j0 -s "$d/esp-idf" -p "$final/esp-idf" "$d/esp-idf" || true
  python3 -I -B -W ignore - "$d/esp-idf" <<'PY'
import sys
from pathlib import Path

py = [p for p in Path(sys.argv[1]).rglob("*.py") if p.is_file()]
sans = [p for p in py if not any(p.parent.joinpath("__pycache__").glob(p.stem + ".*.pyc"))]
for p in sans:
    try:
        compile(p.read_bytes(), str(p), "exec")
    except (SyntaxError, ValueError):
        continue
    sys.exit("outils : %s compile, et n'a pas de .pyc : l'entrée n'est pas publiée." % p)
print("outils : %d fichiers .py compilés sur %d (les %d autres ne compilent pas)." % (len(py) - len(sans), len(py), len(sans)))
PY
  printf '%s\n' "$IDF_COMMIT" >"$d/.commit"
  somme_contenu "$d" >"$d/.contenu"
  echo "outils : l'entrée fait $(du -sb "$d" | cut -f1) octets."
}

cmd_idf() {
  lire_declaration "$1"
  command -v git >/dev/null || refus "git absent de l'image."
  command -v python3 >/dev/null || refus "python3 absent du PATH."
  entree_immuable "$(parent_cache idf)" "${IDF_VERSION}-${IDF_COMMIT:0:16}-$(marqueur_pyc)" \
    preparer_idf idf_valide "ESP-IDF ${IDF_VERSION}"
  publier_env IDF_PATH "$ENTREE/esp-idf"
  echo "outils : IDF_PATH=$ENTREE/esp-idf ($(cat "$ENTREE/esp-idf/version.txt"), commit $IDF_COMMIT)"
}

# ── idf-outils ───────────────────────────────────────────────────────────────────────────────

IDF_ENTREE=""

outils_valide() {
  [ -f "$1/export-ci.sh" ] && [ -f "$1/.contenu" ] && [ "$(cat "$1/.contenu")" = "$(somme_contenu "$1")" ]
}

preparer_outils() {
  local d="$1" final="$2" idf="$IDF_ENTREE/esp-idf" restes
  export IDF_PATH="$idf" IDF_TOOLS_PATH="$d" PYTHONDONTWRITEBYTECODE=1
  # Le `tools.json` d'IDF, réduit aux outils des cibles : ceux qu'IDF installe toujours pour l'une
  # d'elles (`install: always`), sans le débogage ni l'émulation, plus cmake et ninja. Les sommes
  # de chaque archive restent celles qu'Espressif y publie : `idf_tools.py` les vérifie avant
  # d'extraire.
  python3 -I - "$idf/tools/tools.json" "$d/tools.json" "$OUTILS_EXCLUS_RE" "$OUTILS_EN_PLUS" "${CIBLES[@]}" <<'PY'
import json, re, sys

src, dst, exclus, en_plus = sys.argv[1], sys.argv[2], re.compile(sys.argv[3]), sys.argv[4].split()
cibles = set(sys.argv[5:])
with open(src, encoding="utf-8") as f:
    d = json.load(f)
garde = []
for t in d["tools"]:
    sup = set(t.get("supported_targets", ["all"]))
    pour_cibles = t.get("install") == "always" and ("all" in sup or sup & cibles)
    if t["name"] in en_plus or (pour_cibles and not exclus.match(t["name"])):
        garde.append(t)
manque = [n for n in en_plus if n not in [t["name"] for t in garde]]
if manque:
    sys.exit("outils : tools.json d'IDF ne porte pas " + " ".join(manque))
d["tools"] = garde
with open(dst, "w", encoding="utf-8") as f:
    json.dump(d, f, indent=2)
print("outils : les outils de " + " ".join(sorted(cibles)) + " : " + " ".join(t["name"] for t in garde))
PY
  local cibles_v
  cibles_v=$(IFS=,; echo "${CIBLES[*]}")
  python3 "$idf/tools/idf_tools.py" --non-interactive --tools-json "$d/tools.json" install --targets "$cibles_v" all
  python3 "$idf/tools/idf_tools.py" --non-interactive --tools-json "$d/tools.json" install-python-env
  # Les archives téléchargées : extraites, elles ne servent plus.
  rm -rf "$d/dist"
  # L'environnement d'IDF, calculé une fois ici (ce que fait `export.sh` à chaque appel), pour le
  # chemin final de l'entrée : `export-ci.sh`, que la suite lit.
  python3 "$idf/tools/idf_tools.py" --non-interactive --tools-json "$d/tools.json" export --format key-value >"$d/export.kv"
  python3 -I - "$d" "$final" "$idf" <<'PY'
import os, shlex, sys

prepa, final, idf = sys.argv[1], sys.argv[2], sys.argv[3]
lignes = ["# L'environnement d'IDF et de ses outils, écrit par scripts/ci/recettes/idf.sh à la préparation.",
          "export IDF_PATH=" + shlex.quote(idf),
          "export IDF_TOOLS_PATH=" + shlex.quote(final)]
with open(os.path.join(prepa, "export.kv"), encoding="utf-8") as f:
    for l in f.read().splitlines():
        k, _, v = l.partition("=")
        if k in ("", "IDF_DEACTIVATE_FILE_PATH"):
            continue
        v = v.replace(prepa, final)
        if k == "PATH":
            if not v.endswith(":$PATH"):
                sys.exit("outils : PATH d'idf_tools.py export illisible : " + v)
            lignes.append("export PATH=" + shlex.quote(v[: -len(":$PATH")]) + ':"$PATH"')
        else:
            lignes.append("export %s=%s" % (k, shlex.quote(v)))
# Aucun `.pyc` écrit dans les entrées, par aucun interpréteur.
lignes.append("export PYTHONDONTWRITEBYTECODE=1")
with open(os.path.join(prepa, "export-ci.sh"), "w", encoding="utf-8") as f:
    f.write("\n".join(lignes) + "\n")
os.remove(os.path.join(prepa, "export.kv"))
PY
  # Le venv d'IDF porte le chemin de la préparation (shebangs de `bin/`, `pyvenv.cfg`) : réécrit
  # pour son chemin final, comme la recette Python le fait pour le sien.
  python3 -I - "$d" "$final" <<'PY'
import os, sys

prepa, final = (os.fsencode(a) for a in sys.argv[1:3])
for racine, _, noms in os.walk(os.path.join(prepa, b"python_env")):
    if not (racine.endswith(b"/bin") or os.path.exists(os.path.join(racine, b"pyvenv.cfg"))):
        continue
    for n in noms:
        p = os.path.join(racine, n)
        if os.path.islink(p) or not os.path.isfile(p) or n.endswith(b".pyc"):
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
  somme_contenu "$d" >"$d/.contenu"
  echo "outils : l'entrée fait $(du -sb "$d" | cut -f1) octets :"
  du -sb "$d"/tools/* "$d/python_env" | sed "s|$d/||; s/^/         /"
}

cmd_idf_outils() {
  local py cle
  lire_declaration "$1"
  py=$(command -v python3) || refus "python3 absent du PATH."
  [ -n "${IDF_PATH:-}" ] && [ -f "$IDF_PATH/tools/idf_tools.py" ] || refus "IDF_PATH ne mène à aucun IDF (« idf.sh idf » d'abord)."
  IDF_ENTREE=$(dirname "$IDF_PATH")
  idf_valide "$IDF_ENTREE" || refus "$IDF_ENTREE n'est pas l'entrée d'IDF $IDF_VERSION déclarée dans $IDF_DECL (« idf.sh idf » d'abord)."
  # Les `.pyc` d'IDF sont ceux de l'interpréteur du venv : un autre (« idf » joué avant « python »)
  # écrirait les siens dans l'arbre à chaque construction.
  [[ "$IDF_ENTREE" == *"-$(marqueur_pyc)" ]] ||
    refus "$IDF_ENTREE a ses .pyc pour un autre interpréteur que $py ($(marqueur_pyc)) : « idf.sh idf » sur ce python3 d'abord."
  # La clé : l'IDF (son entrée : sa version, son commit, ses `.pyc`), les cibles, l'interpréteur du
  # venv (son chemin, que le venv nomme, et sa version) et l'architecture.
  cle=$({
    echo "idf.sh idf-outils format $IDF_FORMAT"
    uname -m
    printf '%s\n' "$IDF_ENTREE" "$py"
    python3 -VV
    printf '%s\n' "${CIBLES[@]}" | LC_ALL=C sort -u
  } | sha256sum | cut -c1-16)
  entree_immuable "$(parent_cache idf-outils)" "$cle" preparer_outils outils_valide \
    "les outils d'ESP-IDF $IDF_VERSION pour ${CIBLES[*]} ($(python3 -V))"
  publier_env IDF_TOOLS_PATH "$ENTREE"
  echo "outils : IDF_TOOLS_PATH=$ENTREE ; la suite lit $ENTREE/export-ci.sh :"
  sed 's/^/         /' "$ENTREE/export-ci.sh"
}

# ── idf-composants ───────────────────────────────────────────────────────────────────────────

COMPOSANTS=""

# Les composants du registre que verrouille `<projet>/dependencies.lock` : une ligne
# `<espace>/<nom> <version> <component_hash> <registre>` chacun, triées.
composants_du_verrou() {
  python -I -B - "$1" <<'PY'
import sys, yaml

with open(sys.argv[1], encoding="utf-8") as f:
    v = yaml.safe_load(f) or {}
lignes = []
for nom, c in (v.get("dependencies") or {}).items():
    src = c.get("source") or {}
    if src.get("type") != "service":
        continue
    if not (c.get("version") and c.get("component_hash")):
        sys.exit("outils : %s sans version ni component_hash dans %s" % (nom, sys.argv[1]))
    lignes.append("%s %s %s %s" % (nom, c["version"], c["component_hash"], src.get("registry_url", "")))
print("\n".join(sorted(lignes)))
PY
}

composants_valide() {
  [ -d "$1/miroir" ] && [ -f "$1/.composants" ] && [ "$(cat "$1/.composants")" = "$COMPOSANTS" ] &&
    [ -f "$1/.contenu" ] && [ "$(cat "$1/.contenu")" = "$(somme_contenu "$1")" ]
}

preparer_composants() {
  local d="$1" args=() nom version _
  while read -r nom version _; do
    args+=(--component "$nom==$version")
  done <<<"$COMPOSANTS"
  # Un miroir partiel du registre : les seules versions verrouillées.
  compote registry sync --resolution all "${args[@]}" "$d/miroir"
  # Chaque composant du miroir, extrait à part, a le `component_hash` du verrou : la somme que le
  # gestionnaire vérifie, ici avant publication.
  COMPOSANTS="$COMPOSANTS" python -I -B - "$d/miroir" <<'PY'
import json, os, sys, tempfile, zipfile
from idf_component_tools.hash_tools.validate import validate_hash_eq_hashdir

miroir = sys.argv[1]
for ligne in os.environ["COMPOSANTS"].splitlines():
    nom, version, somme = ligne.split()[:3]
    espace, court = nom.split("/", 1)
    with open(os.path.join(miroir, "components", espace, court + ".json"), encoding="utf-8") as f:
        versions = [v for v in json.load(f)["versions"] if v["version"] == version]
    if len(versions) != 1 or versions[0]["component_hash"] != somme:
        sys.exit("outils : le miroir n'a pas %s %s au component_hash du verrou : l'entrée n'est pas publiée." % (nom, version))
    with tempfile.TemporaryDirectory() as t:
        with zipfile.ZipFile(os.path.join(miroir, versions[0]["url"])) as z:
            z.extractall(t)
        try:
            validate_hash_eq_hashdir(t, somme)
        except Exception as e:
            sys.exit("outils : %s %s : %s : l'entrée n'est pas publiée." % (nom, version, e))
    print("outils : %s %s, component_hash vérifié (%s)" % (nom, version, somme))
PY
  printf '%s\n' "$COMPOSANTS" >"$d/.composants"
  somme_contenu "$d" >"$d/.contenu"
  echo "outils : l'entrée fait $(du -sb "$d" | cut -f1) octets."
}

cmd_idf_composants() {
  local projet="$1" lock cle
  lock="$projet/dependencies.lock"
  [ -f "$lock" ] || refus "pas de $lock : aucun composant verrouillé, rien à poser."
  [ -n "${IDF_TOOLS_PATH:-}" ] && [ -f "$IDF_TOOLS_PATH/export-ci.sh" ] ||
    refus "IDF_TOOLS_PATH ne mène à aucun outil d'IDF (« idf.sh idf-outils » d'abord)."
  outils_valide "$IDF_TOOLS_PATH" || refus "$IDF_TOOLS_PATH n'est pas une entrée valide des outils d'IDF."
  # shellcheck disable=SC1091
  . "$IDF_TOOLS_PATH/export-ci.sh"
  COMPOSANTS=$(composants_du_verrou "$lock")
  [ -n "$COMPOSANTS" ] || refus "$lock ne verrouille aucun composant du registre : rien à poser."
  cle=$({ echo "idf.sh idf-composants format $IDF_FORMAT"; printf '%s\n' "$COMPOSANTS"; } | sha256sum | cut -c1-16)
  entree_immuable "$(parent_cache idf-composants)" "$cle" preparer_composants composants_valide \
    "les composants de $lock"
  publier_env IDF_COMPONENT_LOCAL_STORAGE_URL "file://$ENTREE/miroir"
  echo "outils : IDF_COMPONENT_LOCAL_STORAGE_URL=file://$ENTREE/miroir :"
  sed 's/^/         /' "$ENTREE/.composants"
}

# ── inchangees ───────────────────────────────────────────────────────────────────────────────

# Après la construction : les trois entrées que le job a lues sont celles qui ont été publiées.
# Rouge si l'une a changé (sa somme de contenu), avec ce qui a été écrit depuis sa publication.
cmd_inchangees() {
  local e nom rouge=0 ecrits n=0 storage="${IDF_COMPONENT_LOCAL_STORAGE_URL:-}"
  for e in "${IDF_PATH:+$(dirname "$IDF_PATH")}" "${IDF_TOOLS_PATH:-}" "${storage:+$(dirname "${storage#file://}")}"; do
    [ -n "$e" ] && [ -f "$e/.contenu" ] || continue
    n=$((n + 1))
    nom=${e#"$(dirname "$(dirname "$e")")/"}
    ecrits=$(find "$e" -newer "$e/.contenu" ! -name .contenu | wc -l)
    if [ "$(cat "$e/.contenu")" = "$(somme_contenu "$e")" ]; then
      echo "outils : $nom inchangée (somme du contenu égale à sa publication ; écrits depuis : $ecrits ; $(du -sb "$e" | cut -f1) octets)."
    else
      rouge=1
      echo "outils : $nom A CHANGÉ depuis sa publication ; écrits depuis ($ecrits) :"
      find "$e" -newer "$e/.contenu" ! -name .contenu | head -n 40 | sed "s|^$e/|         |"
    fi
  done
  [ "$n" -gt 0 ] || refus "aucune entrée d'IDF à vérifier (IDF_PATH, IDF_TOOLS_PATH, IDF_COMPONENT_LOCAL_STORAGE_URL)."
  [ "$rouge" -eq 0 ] || refus "une entrée d'IDF a été modifiée par le job : elle est refusée au prochain, rouge (l'effacer)."
}

usage() {
  echo "usage : $0 idf <projet> | idf-outils <projet> | idf-composants <projet> | inchangees" >&2
  exit 2
}

case "${1:-}" in
  idf) [ -n "${2:-}" ] || usage; cmd_idf "$2" ;;
  idf-outils) [ -n "${2:-}" ] || usage; cmd_idf_outils "$2" ;;
  idf-composants) [ -n "${2:-}" ] || usage; cmd_idf_composants "$2" ;;
  inchangees) cmd_inchangees ;;
  *) usage ;;
esac
