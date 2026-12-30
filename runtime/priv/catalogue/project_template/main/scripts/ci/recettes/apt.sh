#!/usr/bin/env bash
# RECETTE APT : le jeu de paquets système qu'un projet déclare — ses dépendances comprises, et le
# cas échéant des paquets d'un dépôt tiers déclaré —, résolu, téléchargé et extrait une fois par
# contenu de la déclaration et par identité de l'image, rangé sous `$LCARS_CI_CACHE_DIR`, relu
# ensuite sans lire aucun index apt et sans jouer ni `apt-get` ni `dpkg`.
#
#   bash scripts/ci/recettes/apt.sh apt <projet>
#
# `projet` est le répertoire qui porte la déclaration `paquets-ci` (et les clés qu'elle nomme).
#
# LA MÉTHODE. Une entrée immuable, rangée et préparée comme le dit le socle (`entree_immuable`) :
#
#   apt/<clé>/   les fichiers des paquets du jeu, extraits (`usr/`, `etc/`, `lib/`…), sans leur
#                documentation ; `.paquets` (nom, version, architecture de chaque paquet posé),
#                `.remplace` (les paquets de l'image que le jeu met à jour), `.env` (ce que la
#                recette pose pour les steps suivants), `.contenu` (la somme du contenu, hors des
#                `__pycache__/` : `somme_jeu`, plus bas)
#
# LA CLÉ ne lit que des fichiers, jamais un index apt : la déclaration `<projet>/paquets-ci` et les
# clés de signature qu'elle nomme, à l'octet ; l'identité de l'image — `ID`, `VERSION_ID` et
# `VERSION_CODENAME` de `/etc/os-release`, l'architecture (`uname -m`), les sources de la
# distribution (`/etc/apt/sources.list` et `/etc/apt/sources.list.d/<ID>.sources`), et la liste
# des NOMS des paquets installés dans l'image (`/var/lib/dpkg/status`, lu comme un fichier : dpkg
# ne tourne pas) ; et le format de préparation de cette recette (`APT_FORMAT`). Les noms des
# paquets de l'image y sont parce que la résolution écarte ce que l'image porte déjà : une image
# qui perd une bibliothèque dont le jeu dépendait, ou qui en change le nom (un changement d'ABI
# change le nom du paquet), donne une autre clé, donc une nouvelle résolution, au lieu d'une entrée
# qui lui manquerait. Une image qui met seulement à jour une version (la même ABI) garde la clé.
#
# À FROID (la clé n'a pas d'entrée), dans un état apt PRIVÉ, sous le temporaire du job (`APT_CONFIG`
# : ses index, son cache d'archives, ses sources ; rien n'est écrit sous `/etc/apt` ni sous
# `/var/lib/apt`, la configuration de l'image — son proxy compris — est lue telle quelle) :
#   · les sources sont celles de la distribution de l'image, et les dépôts que le projet déclare,
#     chacun signé par SA clé (`Signed-By`) : les dépôts tiers que l'image a ajoutés n'y sont pas ;
#   · `apt-get update` (une erreur ou un avertissement d'index, et c'est rouge), puis
#     `apt-get install --download-only` sans les paquets recommandés : apt résout le jeu contre
#     l'état dpkg de l'image (il n'en télécharge que ce qu'elle n'a pas, ou qu'elle a dans une
#     version plus ancienne qu'une dépendance exige) et vérifie chaque paquet contre la signature
#     de son dépôt ;
#   · chaque `.deb` est extrait par `dpkg-deb -x`, sans dpkg, sans script de maintenance ; sa
#     documentation (`usr/share/{doc,man,info,lintian}`) est retirée ;
#   · LES CHEMINS ABSOLUS. Un paquet s'attend à vivre sous `/` : un fichier texte qui nomme un de
#     ses propres chemins (`/usr/lib/<multiarch>/cmake/Qt6Gui/…` dans les configurations CMake de
#     Qt, le `prefix=/usr` d'un `.pc`) est réécrit pour le chemin FINAL de l'entrée, avant la
#     publication. Est réécrit un chemin dont le plus long préfixe existant dans le jeu n'existe
#     pas dans l'image (il ne peut désigner que le jeu), et, dans un `.pc`, une variable dont la
#     valeur absolue existe dans le jeu ; un lien symbolique absolu vers un fichier du jeu devient
#     relatif. Un binaire n'est pas réécrit : le `RUNPATH` (ou `RPATH`) absolu d'une bibliothèque
#     du jeu (celui de `libproxy`, `/usr/lib/<multiarch>/libproxy`, où elle trouve son greffon) est
#     relevé, et le répertoire qu'il nomme dans le jeu va dans `LD_LIBRARY_PATH`. La préparation
#     refuse de publier, rouge, une entrée dont un fichier ou un lien porte encore le chemin du
#     `.prepa.*` ;
#   · une entrée qui porterait la libc ou le chargeur dynamique (`libc.so.6`, `ld-linux*`) est
#     refusée, rouge : `LD_LIBRARY_PATH` les ferait passer devant ceux de l'image ;
#   · `.paquets`, `.remplace` et `.env` sont écrits, la taille de l'entrée imprimée, sa somme
#     calculée, et l'entrée publiée.
# UN PAQUET DE L'IMAGE QUE LE JEU MET À JOUR (une dépendance exige une version plus récente que la
# sienne : pour ci-banc, `libx11-6` et les siens, et `util-linux` et ses bibliothèques, venus avec
# les dépendances de fish) est dans l'entrée, à la version de la résolution : ses programmes et ses
# bibliothèques passent devant ceux de l'image (`PATH`, `LD_LIBRARY_PATH`), comme un
# `apt-get install` les aurait remplacés. Le journal de chaque run les liste (`.remplace`,
# « ancienne -> nouvelle »).
# À CHAUD, la clé est recalculée des mêmes fichiers, l'entrée relue si son contenu est encore
# celui de sa publication (`.contenu`, recalculé à chaque lecture, comme les autres recettes) :
# rien n'est téléchargé, aucun index n'est lu ni réécrit, aucun paquet n'est extrait. Une entrée
# modifiée depuis sa publication est refusée, rouge, et n'est pas repréparée (le socle dit de
# l'effacer). Sans `LCARS_CI_CACHE_DIR`, l'entrée est préparée dans le temporaire du job (le journal
# le dit) : le job reste vert, et résout à chaque run.
# CE QU'UN JOB PEUT FAIRE DE L'ENTRÉE : en lire tout, en exécuter les programmes. Un module python
# importé depuis l'entrée (par le `PYTHONPATH` qu'une `env` déclare, ou par un programme du jeu)
# y écrit son `__pycache__/` : le job tourne en root, rien ne l'en empêche, et les `.deb` n'en
# livrent pas (ils les génèrent au `postinst`, qui ne tourne pas ici). La somme de l'entrée ne lit
# donc aucun répertoire `__pycache__` (`somme_jeu`) : ce qu'y écrit un interpréteur est dérivé de ses
# sources, et il le réécrit quand il ne correspond plus à leur date et à leur taille. Tout autre
# fichier, lien ou répertoire écrit, modifié ou retiré dans l'entrée la rend invalide, un `.pyc`
# posé à côté de son source compris. Ce que la somme ne voit pas : ce qui est écrit dans un
# `__pycache__/` par un autre moyen que l'interpréteur. Une entrée publiée avant cette règle porte
# la somme de tout son contenu (`somme_contenu` du socle), qui est celle de `somme_jeu` quand ses
# paquets ne livrent aucun `__pycache__/` : elle reste lue telle quelle, sa clé n'a pas changé, et
# un `__pycache__/` écrit depuis ne la rend plus invalide ; celle dont un paquet livrait un
# `__pycache__/` est lue tant que son contenu entier est celui de sa publication. Mesuré par
# l'exploration #397 de
# lcars-fleet (runs 6753 et 6754 : le `__pycache__` d'un module importé rendait le job suivant
# rouge).
#
# CE QUI TOURNE SUR L'ENTRÉE, ET CE QUI N'Y TOURNE PAS. Un programme du jeu y tourne s'il trouve ce
# dont il a besoin par les variables que la recette pose, ou relativement à lui-même : CMake (son
# `share/cmake-*` est cherché à côté de son binaire), les bibliothèques (`LD_LIBRARY_PATH`), les
# configurations CMake et pkg-config (relocalisables, ou réécrites), Qt (ses greffons et ses
# modules QML par les variables que le projet déclare, `QT_PLUGIN_PATH` et `QML_IMPORT_PATH`).
# Un programme qui ne lit qu'un chemin compilé en lui (`/usr/share/<lui>`, `/etc/<lui>`, les
# pilotes DRI de Mesa sous `/usr/lib/<multiarch>/dri`) ne le trouve pas : si la variable qui le
# déplace existe, le projet la déclare (`env`) ; sinon, ce projet passe par une image de CI qui
# installe le paquet. Aucun script de maintenance n'a tourné : rien de ce qu'un `postinst`
# génère (un cache, un lien d'alternatives, un utilisateur) n'est dans l'entrée.
#
# LES MISES À JOUR. À chaud, aucun index n'est lu : l'entrée garde les versions de sa résolution,
# comme une image garde celles de sa construction. UN PROJET REPREND LES MISES À JOUR DE SÉCURITÉ
# de la distribution (et celles d'un dépôt tiers) en changeant sa déclaration — sa ligne
# `revision`, par exemple : le run suivant résout de nouveau sur les index du jour, et publie une
# AUTRE entrée, qui porte les versions courantes de `<codename>-updates` et `<codename>-security`
# (`.paquets` les liste, le journal du step aussi) ; l'ancienne n'est ni lue ni effacée. Une
# mise à jour de l'image qui change la liste de ses paquets fait de même. UNE VERSION DÉCLARÉE QUI
# A QUITTÉ LE MIROIR (`paquet <nom>=<version>` ; un PPA ne garde que la dernière, les poches
# `-updates` et `-security` aussi) : l'entrée déjà publiée reste lue, rien ne change tant que la
# clé ne change pas ; la prochaine résolution (déclaration ou image changées, cache effacé) est
# rouge — `apt-get` dit que la version n'est plus là —, sans rien publier : le projet déclare la
# version du jour, ou le seul nom.
#
# POURQUOI PAS `apt-get install` À CHAQUE JOB, NI UNE IMAGE PROPRE AU PROJET. Mesuré par
# l'exploration #27 sur Qt 6 (151 paquets, 98 Mo de `.deb`, 521 Mo installés) : la réinstallation
# écrit 757 Mo par job (94 pour `apt-get update`, 663 pour l'installation ; runs 6494 et 6496) ;
# une image propre au projet fait aussi bien à chaud, mais chaque changement coûte environ 72 s et
# 1,4 Go écrits par le daemon, hors du cache du projet (ces deux-là sont mesurés par la même
# exploration, sa note `explorations/issue-27.md` sur la branche `lcars/issue-27-engineer`, sans
# numéro de run).
#
# CE QU'UN PROJET COPIE POUR AVOIR LA MÊME CI. Pas d'action, pas d'`actions/cache`, pas de volume :
#   · `scripts/ci/socle.sh` et cette recette, tels quels, au même endroit l'un de l'autre ;
#   · le step « Outils — apt » du `ci.yml`, avant son step de test, avec le `if:` de ce step et son
#     `shell:` de mesure : `bash scripts/ci/recettes/apt.sh apt <projet>`. Ses variables valent pour
#     TOUS les steps qui le suivent : le placer juste avant le step de test.
# CE QU'IL DÉCLARE, dans `<projet>/paquets-ci`, une ligne par élément, `#` commence un commentaire :
#   paquet <nom>[=<version>]          un paquet du jeu (ses dépendances suivent) ;
#   depot <clé> <url> <suite> <composant>…
#                                     un dépôt tiers, en `http://` SEULEMENT : `https://` est
#                                     refusé, rouge (le proxy apt du runner ne le sert pas, il le
#                                     laisse partir en direct : `Acquire::https::Proxy "DIRECT"`).
#                                     La signature du dépôt reste vérifiée par apt, contre `<clé>`,
#                                     le fichier de sa clé publique (armure ASCII, `.asc`), dans
#                                     `<projet>` ; `<suite>` peut dire `{codename}` (celui de l'image) ;
#   env <variable> <chemin>[:<chemin>…]
#                                     une variable posée pour les steps suivants, ses chemins
#                                     RELATIFS à l'entrée (`{multiarch}` : `x86_64-linux-gnu`…),
#                                     chacun présent dans le jeu, sinon rouge ; mise devant sa
#                                     valeur courante ;
#   revision <texte>                  sans effet que sur la clé : la changer, c'est résoudre de nouveau.
# CE QUE LA RECETTE POSE pour les steps suivants (`.env`, journal du step) : sur le `PATH`
# (`$GITHUB_PATH`), les `usr/bin`, `bin`, `usr/sbin` et `sbin` du jeu ; par `$GITHUB_ENV`,
# devant leur valeur courante : `LD_LIBRARY_PATH` (les répertoires du jeu qui portent des `.so`, et
# ceux que nomme le `RUNPATH` absolu d'un de ses binaires),
# `CMAKE_PREFIX_PATH` (`usr`, si le jeu porte une configuration CMake), `PKG_CONFIG_PATH` (ses
# répertoires `pkgconfig`), et les `env` déclarées. Elle LIT `LCARS_CI_CACHE_DIR`,
# `GITHUB_REPOSITORY`, `GITHUB_PATH`, `GITHUB_ENV` et `RUNNER_TEMP`, et, de l'image,
# `/etc/os-release`, `/etc/apt/` et `/var/lib/dpkg/status`.
# LES LIGNES DE `## Test` QUI VONT AVEC, dans son step de test : un prérequis qui sort en 75 si le
# jeu n'est pas posé (ses outils sur le `PATH`, ce que ses variables désignent présent), puis la
# suite du projet, qui ne lit que ces outils et ces variables. Pour ci-banc :
#   command -v cmake >/dev/null && command -v ctest >/dev/null && command -v fish >/dev/null && [ -f "${QML_IMPORT_PATH%%:*}/QtQuick/qmldir" ] && [ -f "${QT_PLUGIN_PATH%%:*}/platforms/libqoffscreen.so" ] || { echo "Prérequis absent : …"; exit 75; }
#   cmake -S qt -B qt/build
#   cmake --build qt/build --parallel
#   ctest --test-dir qt/build --output-on-failure
# AUCUN VOLUME n'est demandé : l'entrée est sous `$LCARS_CI_CACHE_DIR`. Le cache apt du runner
# (apt-cacher-ng, par le proxy) sert les `.deb` et les index à la préparation seulement.
# LES RUNS QUI LA PROUVENT. Le jeu de ci-banc (`qt/paquets-ci` : CMake 3.28.3, Qt 6.4.2 avec le
# greffon `offscreen` et les modules QML QtQuick, QtQml et QtQml.WorkerScript, fish 4.9.3 du PPA
# fish-shell/release-4 ; 136 paquets posés, dont 14 de l'image mis à jour), le `ci.yml` de ci-banc
# à `name:` et `on:` près : à froid (run 6545, clé jamais vue), « Outils — apt » reçoit 127 135 520
# octets (34 Mo d'index, 93 Mo de `.deb`, par le proxy) et en écrit 646 086 656 (dont 82 690 048
# annulés avant le disque) en 8,3 s ; l'entrée fait 408 925 085 octets ; 332 fichiers réécrits pour
# son chemin final, un lien rendu relatif, deux répertoires de `RUNPATH` relevés (dont celui de
# `libproxy`, qui cassait l'édition des liens du test QML sans lui : run 6537). À chaud (run 6546),
# le step reçoit 0 octet et en écrit 8 192 en 0,26 s, et les autres steps restent à leur base ;
# « Suite » configure et construit le sous-projet par le CMake de l'entrée, et CTest passe ses
# trois tests (QtCore, le composant QML sous `offscreen`, fish). Le premier essai du test QML a
# rougi sur le module QtQml.WorkerScript, que le paquet de QtQuick ne tire pas (run 6538) : c'est
# au projet de le déclarer. DEUX JOBS QUI PRÉPARENT LE MÊME JEU (run 6542, partis sans entrée, dans
# une racine propre à l'essai, retirée à la fin) : de 14:18:48.437 à 59.814 (b) et de 48.496 à
# 58.945 (a) ; le perdant (b) le dit (« un autre job a publié l'entrée entre-temps ») ; une entrée,
# aucun `.prepa.*`, aucun fichier écrit dans l'entrée depuis sa publication ; les lignes Qt de
# `## Test` vertes dans les deux, et, jouées sans le step, en 75 sans rien construire. Un essai
# précédent de la même course (run 6541) a vu le `apt-get update` du job b s'arrêter au milieu de
# ses index jusqu'à la borne du job, l'autre job étant allé au bout : d'où la borne et les trois
# essais de `apt_get`, que la course 6542 n'a pas eu à jouer. Les tests de `scripts/tests/outils-apt.bats`
# mordent : un mutant par garde (https accepté, chemin de la préparation non vérifié, `apt-get` joué
# à chaud, clé sans les paquets de l'image ou sans les clés des dépôts, libc acceptée, chemins non
# réécrits, `## Test` sans sa sortie en 75) les rougit, comme ceux de QtCore, du composant QML et
# de fish (run 6544).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../socle.sh"

# Le format de préparation : il entre dans la clé. Le changer quand la préparation change ce
# qu'elle publie, pour qu'aucune entrée d'avant ne soit relue comme si elle venait d'elle.
APT_FORMAT=1

# La racine de l'image, d'où sont lus son identité, ses sources et son état dpkg (`/` en CI ; une
# suite de tests y met une fausse image).
R="${APT_RACINE_IMAGE:-}"

# Ce que la déclaration et l'image disent, lu par `cmd_apt`.
PROJET="" DECL="" CODENAME="" MULTIARCH=""
PAQUETS=() DEPOTS=() ENVS=() SOURCES_DISTRIB=()
# L'état apt privé de la préparation, effacé avec elle.
APT_ETAT=""
# Vrai si ce job a préparé l'entrée.
PREPARE=""

refus() {
    echo "outils : $*"
    exit 1
}

# `<champ>` de l'`/etc/os-release` de l'image, sans guillemets.
champ_os() {
    sed -n "s/^$1=//p" "$R/etc/os-release" | head -n 1 | tr -d '"'
}

# Les noms des paquets installés dans l'image (`nom:architecture`), triés : `/var/lib/dpkg/status`
# lu comme un fichier.
paquets_image() {
    awk '
        function fin() { if (s ~ / installed$/ && p != "") print p ":" a; p = a = s = "" }
        /^Package:/ { p = $2 }
        /^Architecture:/ { a = $2 }
        /^Status:/ { s = $0 }
        /^$/ { fin() }
        END { fin() }' "$R/var/lib/dpkg/status" | LC_ALL=C sort
}

# Lit `<projet>/paquets-ci` dans PAQUETS, DEPOTS et ENVS ; refuse, rouge, ce qui n'y a pas sa forme.
lire_declaration() {
    local ligne mot reste cle url suite composants var chemins
    [ -f "$DECL" ] || refus "pas de $DECL : aucun jeu apt déclaré, rien n'est posé."
    while IFS= read -r ligne || [ -n "$ligne" ]; do
        ligne="${ligne%%#*}"
        read -r mot reste <<<"$ligne" || true
        [ -n "${mot:-}" ] || continue
        case "$mot" in
            paquet)
                [[ "$reste" =~ ^[a-z0-9][a-z0-9+.-]*(:[a-z0-9]+)?(=[A-Za-z0-9.+:~-]+)?$ ]] ||
                    refus "$DECL : « paquet $reste » n'est pas « paquet <nom>[=<version>] »."
                PAQUETS+=("$reste")
                ;;
            depot)
                read -r cle url suite composants <<<"$reste" || true
                case "${url:-}" in
                    http://*) ;;
                    https://*)
                        echo "outils : $DECL déclare le dépôt $url en https:// : refusé."
                        echo "         apt le prendrait EN DIRECT, sans le proxy apt du runner (Acquire::https::Proxy"
                        echo "         \"DIRECT\") : chaque préparation irait le chercher sur Internet. Le déclarer en"
                        echo "         http:// : le proxy le sert de son cache, et apt vérifie quand même sa signature,"
                        echo "         contre la clé déclarée ($cle)."
                        exit 1
                        ;;
                    *) refus "$DECL : « depot $reste » : l'url doit commencer par http:// (lu : '${url:-}')." ;;
                esac
                [ -n "${suite:-}" ] && [ -n "${composants:-}" ] ||
                    refus "$DECL : « depot $reste » n'est pas « depot <clé> <url> <suite> <composant>… »."
                [[ "$cle" != /* && "$cle" != *..* && -f "$PROJET/$cle" ]] ||
                    refus "$DECL : la clé du dépôt $url, $PROJET/$cle, n'est pas un fichier du projet."
                DEPOTS+=("$cle $url ${suite//\{codename\}/$CODENAME} $composants")
                ;;
            env)
                read -r var chemins <<<"$reste" || true
                [[ "${var:-}" =~ ^[A-Z_][A-Z0-9_]*$ && -n "${chemins:-}" && "$chemins" != *" "* ]] ||
                    refus "$DECL : « env $reste » n'est pas « env <variable> <chemin>[:<chemin>…] »."
                case ":$chemins:" in
                    *:/* | *..*) refus "$DECL : « env $reste » : des chemins relatifs à l'entrée, sans « .. »." ;;
                esac
                ENVS+=("$var ${chemins//\{multiarch\}/$MULTIARCH}")
                ;;
            revision) ;;
            *) refus "$DECL : « $mot » n'est pas une ligne de jeu apt (paquet, depot, env, revision)." ;;
        esac
    done <"$DECL"
    [ "${#PAQUETS[@]}" -gt 0 ] || refus "$DECL ne déclare aucun paquet."
}

# La clé de l'entrée : la déclaration et ses clés, l'identité de l'image, le format. Aucun index.
cle_jeu() {
    local d f
    {
        echo "apt.sh format $APT_FORMAT"
        uname -m
        grep -E '^(ID|VERSION_ID|VERSION_CODENAME)=' "$R/etc/os-release"
        for f in "${SOURCES_DISTRIB[@]}"; do
            echo "== ${f#"$R"}"
            cat "$f"
        done
        echo "== paquets de l'image"
        paquets_image
        echo "== paquets-ci"
        cat "$DECL"
        for d in "${DEPOTS[@]}"; do
            echo "== ${d%% *}"
            cat "$PROJET/${d%% *}"
        done
    } | sha256sum | cut -c1-16
}

# La somme du contenu de l'entrée `$1` hors de ses répertoires `__pycache__` : celle de
# `somme_contenu` (le socle), aux mêmes octets près, sur une entrée qui n'en a aucun. Un interpréteur
# python qui importe un module de l'entrée y écrit le sien (en tête : CE QU'UN JOB PEUT FAIRE DE
# L'ENTRÉE).
somme_jeu() {
    (
        cd "$1" || exit 1
        {
            find . \( -path ./.contenu -o -type d -name __pycache__ \) -prune -o -type f -print0 |
                LC_ALL=C sort -z | xargs -0 -r sha256sum
            find . -type d -name __pycache__ -prune -o -type l -printf '%p -> %l\n' | LC_ALL=C sort
        } | sha256sum | cut -d' ' -f1
    )
}

# Valide si `.contenu` est la somme du contenu hors des `__pycache__/`, ou, pour une entrée publiée
# avant que la somme les écarte, celle de tout son contenu.
jeu_valide() {
    local c
    if [ ! -f "$1/.paquets" ] || [ ! -f "$1/.env" ] || [ ! -f "$1/.contenu" ]; then
        return 1
    fi
    c=$(cat "$1/.contenu")
    [ "$c" = "$(somme_jeu "$1")" ] || [ "$c" = "$(somme_contenu "$1")" ]
}

# Réécrit les chemins absolus du jeu extrait dans `$1` pour son chemin final `$2` (l'image : `$3`),
# et écrit dans `$4` les répertoires du jeu que nomme le `RUNPATH` (ou `RPATH`) absolu d'un de ses
# binaires : `LD_LIBRARY_PATH` les portera.
reloger() {
    python3 -I - "$1" "$2" "${3:-/}" "$4" <<'PY'
import os, re, struct, sys

prepa, final, image, sortie = (os.fsencode(a) for a in sys.argv[1:5])


def runpaths(b):
    # Les chemins du `DT_RUNPATH` et du `DT_RPATH` d'un ELF 64 bits petit-boutiste (x86_64,
    # aarch64), lus de sa section dynamique ; [] pour tout autre fichier.
    if b[:4] != b"\x7fELF" or b[4:6] != b"\x02\x01":
        return []
    try:
        phoff, = struct.unpack_from("<Q", b, 0x20)
        phentsize, phnum = struct.unpack_from("<HH", b, 0x36)
        charges, dyn = [], None
        for i in range(phnum):
            t, _, off, va, _, filesz, _, _ = struct.unpack_from("<IIQQQQQQ", b, phoff + i * phentsize)
            if t == 1:
                charges.append((va, off, filesz))
            elif t == 2:
                dyn = (off, filesz)
        if dyn is None:
            return []
        strtab, valeurs = None, []
        for k in range(dyn[1] // 16):
            tag, val = struct.unpack_from("<qQ", b, dyn[0] + 16 * k)
            if tag == 0:
                break
            if tag == 5:
                strtab = val
            elif tag in (15, 29):
                valeurs.append(val)
        base = next((off + strtab - va for va, off, sz in charges if strtab is not None and va <= strtab < va + sz), None)
        if base is None:
            return []
        return [c for v in valeurs for c in b[base + v:b.index(b"\0", base + v)].split(b":")]
    except (struct.error, ValueError):
        return []



def dans(racine, chemin):
    return os.path.join(racine, chemin.lstrip(b"/"))


def prefixe(chemin):
    # Le plus long préfixe de `chemin` qui existe dans le jeu, ou None.
    parts = chemin.strip(b"/").split(b"/")
    for k in range(len(parts), 0, -1):
        p = b"/" + b"/".join(parts[:k])
        if os.path.lexists(dans(prepa, p)):
            return p
    return None


def du_jeu(chemin):
    # Le chemin ne peut désigner que le jeu : son plus long préfixe existant dans le jeu n'est pas
    # dans l'image.
    p = prefixe(chemin)
    return p is not None and not os.path.lexists(dans(image, p))


hauts = sorted(
    n for n in os.listdir(prepa)
    if not n.startswith(b".") and os.path.isdir(os.path.join(prepa, n))
    and not os.path.islink(os.path.join(prepa, n))
)
fichiers = liens = 0
bibliotheques = set()
if hauts:
    # Un chemin absolu qui commence par un répertoire du jeu, et n'en continue pas un autre
    # (`${prefix}/lib` est relatif à une variable).
    motif = re.compile(
        rb"(?<![\w.~+\-/}\)$])/(?:" + b"|".join(map(re.escape, hauts)) + rb")(?:/[\w.+\-]+)*"
    )
    variable_pc = re.compile(rb"^([A-Za-z_][\w.]*=)(/\S*)$", re.M)
    for base, _, noms in os.walk(prepa):
        for n in noms:
            f = os.path.join(base, n)
            if os.path.islink(f) or not os.path.isfile(f):
                continue
            with open(f, "rb") as h:
                b = h.read()
            for c in runpaths(b):
                if c.startswith(b"/") and os.path.isdir(dans(prepa, c)) and not os.path.lexists(dans(image, c)):
                    bibliotheques.add(c.strip(b"/"))
            if b"\0" in b[:8192]:
                continue
            nb = motif.sub(lambda m: final + m.group(0) if du_jeu(m.group(0)) else m.group(0), b)
            if n.endswith(b".pc"):
                nb = variable_pc.sub(
                    lambda m: m.group(1) + final + m.group(2)
                    if not m.group(2).startswith(final) and prefixe(m.group(2)) else m.group(0),
                    nb,
                )
            if nb != b:
                mode = os.stat(f).st_mode
                os.chmod(f, mode | 0o200)
                with open(f, "wb") as h:
                    h.write(nb)
                os.chmod(f, mode)
                fichiers += 1
    for base, reps, noms in os.walk(prepa):
        for n in reps + noms:
            lien = os.path.join(base, n)
            if not os.path.islink(lien):
                continue
            cible = os.readlink(lien)
            if not cible.startswith(b"/"):
                continue
            for c in (cible, b"/usr" + cible):
                if os.path.lexists(dans(prepa, c)):
                    os.unlink(lien)
                    os.symlink(os.path.relpath(dans(prepa, c), base), lien)
                    liens += 1
                    break
with open(sortie, "wb") as h:
    h.writelines(c + b"\n" for c in sorted(bibliotheques))
print("outils : chemins absolus du jeu : %d fichier(s) réécrit(s) pour %s, %d lien(s) rendu(s) relatif(s),"
      " %d répertoire(s) de RUNPATH absolu à mettre dans LD_LIBRARY_PATH."
      % (fichiers, final.decode(errors="replace"), liens, len(bibliotheques)))
PY
}

# Imprime ce que la recette posera (`.env`) pour le jeu extrait dans `$1`, les répertoires de
# RUNPATH relevés dans `$2` : une ligne `<variable> <chemin>[:<chemin>…]`, les chemins relatifs à
# l'entrée.
ecrire_env() {
    local d="$1" p l=() e
    for p in usr/bin bin usr/sbin sbin; do
        [ -d "$d/$p" ] && [ ! -L "$d/$p" ] && l+=("$p")
    done
    [ "${#l[@]}" -eq 0 ] || echo "PATH $(IFS=:; echo "${l[*]}")"
    l=()
    for p in "usr/lib/$MULTIARCH" "lib/$MULTIARCH" usr/lib lib; do
        [ -d "$d/$p" ] && [ ! -L "$d/$p" ] &&
            [ -n "$(find "$d/$p" -maxdepth 1 -name '*.so*' -print -quit)" ] && l+=("$p")
    done
    while read -r p; do
        case " ${l[*]} " in *" $p "*) ;; *) l+=("$p") ;; esac
    done <"$2"
    [ "${#l[@]}" -eq 0 ] || echo "LD_LIBRARY_PATH $(IFS=:; echo "${l[*]}")"
    if [ -d "$d/usr" ] && [ -n "$(find "$d/usr" \( -name '*Config.cmake' -o -name '*-config.cmake' \) -print -quit)" ]; then
        echo "CMAKE_PREFIX_PATH usr"
    fi
    l=()
    for p in "usr/lib/$MULTIARCH/pkgconfig" usr/lib/pkgconfig usr/share/pkgconfig; do
        [ -d "$d/$p" ] && l+=("$p")
    done
    [ "${#l[@]}" -eq 0 ] || echo "PKG_CONFIG_PATH $(IFS=:; echo "${l[*]}")"
    for e in "${ENVS[@]}"; do
        echo "$e"
    done
}

# Refuse, rouge, une `env` déclarée dont un chemin n'est pas dans le jeu extrait dans `$1`.
verifier_env() {
    local d="$1" e v ch c l manque=""
    for e in "${ENVS[@]}"; do
        read -r v ch <<<"$e"
        IFS=: read -ra l <<<"$ch"
        for c in "${l[@]}"; do
            [ -e "$d/$c" ] || manque="$manque $c"
        done
        [ -z "$manque" ] || refus "$DECL : « env $v » nomme ce que le jeu ne porte pas :${manque}."
    done
}

# `apt-get -q <arguments>`, borné à APT_BORNE secondes et rejoué jusqu'à trois fois. Une
# préparation qui tourne en même temps qu'une autre, par le même proxy, a vu un `apt-get update`
# s'arrêter net au milieu de ses index, sans erreur ni fin (run 6541, job b, 20 min) : une
# récupération bloquée est coupée et reprise, au lieu de garder le job jusqu'à sa borne.
APT_BORNE="${APT_BORNE:-120}"
apt_get() {
    local n
    for n in 1 2 3; do
        timeout --kill-after=10 "$APT_BORNE" apt-get -q "$@" && return 0
        echo "outils : apt-get $1, essai $n : en échec ou coupé après ${APT_BORNE} s."
    done
    echo "outils : apt-get $1 n'a pas abouti en trois essais : l'entrée n'est pas publiée."
    return 1
}

# Prépare dans `$1` (un répertoire vide) le jeu, pour son chemin final `$2`.
preparer_jeu() {
    local d="$1" final="$2" etat i=0 d1 cle url suite composants debs restes intrus
    PREPARE=1
    etat=$(mktemp -d "${RUNNER_TEMP:-/tmp}/apt-etat.XXXXXX")
    APT_ETAT="$etat"
    trap 'rm -rf "$PREPA" "$APT_ETAT"' EXIT
    mkdir -p "$etat/lists/partial" "$etat/archives/partial" "$etat/cache" "$etat/sources.list.d" "$etat/cles"
    : >"$etat/sources.list"
    for f in "${SOURCES_DISTRIB[@]}"; do
        case "$f" in
            */sources.list) cp "$f" "$etat/sources.list" ;;
            *) cp "$f" "$etat/sources.list.d/" ;;
        esac
    done
    for d1 in "${DEPOTS[@]}"; do
        read -r cle url suite composants <<<"$d1"
        i=$((i + 1))
        cp "$PROJET/$cle" "$etat/cles/depot-$i.asc"
        printf 'Types: deb\nURIs: %s\nSuites: %s\nComponents: %s\nSigned-By: %s\n' \
            "$url" "$suite" "$composants" "$etat/cles/depot-$i.asc" >"$etat/sources.list.d/depot-$i.sources"
    done
    cat >"$etat/apt.conf" <<EOF
Dir::State::Lists "$etat/lists";
Dir::State::status "$R/var/lib/dpkg/status";
Dir::Cache "$etat/cache";
Dir::Cache::archives "$etat/archives";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
Dir::Etc::SourceList "$etat/sources.list";
Dir::Etc::SourceParts "$etat/sources.list.d";
APT::Sandbox::User "root";
APT::Install-Recommends "false";
APT::Install-Suggests "false";
APT::Get::Assume-Yes "true";
Acquire::Retries "3";
Acquire::http::Timeout "30";
EOF
    export APT_CONFIG="$etat/apt.conf"
    echo "outils : résolution dans un état apt privé ($etat), sources : distribution de l'image$( [ "$i" -eq 0 ] || echo ", $i dépôt(s) déclaré(s)")."
    apt_get update --error-on=any
    apt-get -q -s install "${PAQUETS[@]}" >"$etat/simulation" 2>&1 || { cat "$etat/simulation"; exit 1; }
    awk '$1 == "Inst" && $3 ~ /^\[/ { v = $4; sub(/^\(/, "", v); print $2, substr($3, 2, length($3) - 2), "->", v }' \
        "$etat/simulation" >"$d/.remplace"
    apt_get install --download-only "${PAQUETS[@]}"
    unset APT_CONFIG

    debs=$(find "$etat/archives" -maxdepth 1 -name '*.deb' | LC_ALL=C sort)
    : >"$d/.paquets"
    for deb in $debs; do
        dpkg-deb --show --showformat='${Package} ${Version} ${Architecture}\n' "$deb" >>"$d/.paquets"
        dpkg-deb -x "$deb" "$d"
    done
    LC_ALL=C sort -o "$d/.paquets" "$d/.paquets"
    rm -rf "$etat"
    APT_ETAT=""
    [ -s "$d/.paquets" ] || echo "outils : l'image porte déjà tout le jeu : l'entrée n'a aucun paquet."

    intrus=$(find "$d" \( -name 'libc.so.6' -o -name 'ld-linux*.so*' \) -print | sed "s|^$d||")
    if [ -n "$intrus" ]; then
        echo "outils : le jeu porterait la libc ou le chargeur dynamique de l'image, l'entrée n'est pas publiée :"
        printf '         %s\n' $intrus
        echo "         (LD_LIBRARY_PATH les ferait passer devant ceux de l'image) : ce projet passe par une image."
        exit 1
    fi
    rm -rf "$d/usr/share/doc" "$d/usr/share/man" "$d/usr/share/info" "$d/usr/share/lintian"

    reloger "$d" "$final" "$R" "$d/.runpath"
    restes=$( { grep -rlF "$d" "$d" || true; find "$d" -type l -lname "*$d*" -print; } | sed "s|^$d||" | LC_ALL=C sort -u)
    if [ -n "$restes" ]; then
        echo "outils : ces fichiers portent encore le chemin de la préparation, l'entrée n'est pas publiée :"
        printf '         %s\n' $restes
        exit 1
    fi
    verifier_env "$d"
    ecrire_env "$d" "$d/.runpath" >"$d/.env"
    rm -f "$d/.runpath"
    somme_jeu "$d" >"$d/.contenu"
    echo "outils : l'entrée fait $(du -sb "$d" | cut -f1) octets, $(wc -l <"$d/.paquets") paquet(s)."
}

# Pose pour les steps suivants ce que dit `<entrée>/.env`.
poser_jeu() {
    local e="$1" var chemins vals cur c i l
    while read -r var chemins; do
        IFS=: read -ra l <<<"$chemins"
        vals=""
        for c in "${l[@]}"; do vals="${vals:+$vals:}$e/$c"; done
        if [ "$var" = PATH ]; then
            # Le dernier ajouté passe devant : à l'envers, pour que le premier listé reste premier.
            for ((i = ${#l[@]} - 1; i >= 0; i--)); do publier_path "$e/${l[i]}"; done
        else
            cur="${!var:-}"
            publier_env "$var" "$vals${cur:+:$cur}"
        fi
        echo "outils :   $var ← $vals"
    done <"$e/.env"
}

cmd_apt() {
    local id cle n
    PROJET="$1"
    DECL="$PROJET/paquets-ci"
    [ -r "$R/etc/os-release" ] || refus "pas de $R/etc/os-release : l'image ne dit pas sa distribution."
    id=$(champ_os ID)
    CODENAME=$(champ_os VERSION_CODENAME)
    [ -n "$id" ] && [ -n "$CODENAME" ] || refus "$R/etc/os-release ne dit ni ID ni VERSION_CODENAME."
    case "$(uname -m)" in
        x86_64 | aarch64) MULTIARCH="$(uname -m)-linux-gnu" ;;
        *) refus "architecture $(uname -m) non portée par cette recette." ;;
    esac
    for f in "$R/etc/apt/sources.list" "$R/etc/apt/sources.list.d/$id.sources"; do
        [ -f "$f" ] && SOURCES_DISTRIB+=("$f")
    done
    [ "${#SOURCES_DISTRIB[@]}" -gt 0 ] ||
        refus "ni $R/etc/apt/sources.list ni $R/etc/apt/sources.list.d/$id.sources : l'image ne dit pas les sources de sa distribution."
    lire_declaration

    cle=$(cle_jeu)
    n=$(paquets_image | wc -l)
    echo "outils : jeu apt de $DECL (${#PAQUETS[@]} paquet(s) déclaré(s), ${#DEPOTS[@]} dépôt(s)), image $id $(champ_os VERSION_ID) ($CODENAME, $(uname -m), $n paquets installés) : clé $cle"
    entree_immuable "$(parent_cache apt)" "$cle" preparer_jeu jeu_valide "le jeu apt de $DECL"
    if [ -z "$PREPARE" ]; then
        echo "outils : à chaud : aucun index apt lu ni réécrit, ni apt-get ni dpkg joués, aucun paquet extrait."
    fi
    echo "outils : paquets posés ($(wc -l <"$ENTREE/.paquets")), nom version architecture :"
    sed 's/^/         /' "$ENTREE/.paquets"
    if [ -s "$ENTREE/.remplace" ]; then
        echo "outils : paquets de l'image que le jeu met à jour (les siens passent devant) :"
        sed 's/^/         /' "$ENTREE/.remplace"
    fi
    echo "outils : posé pour les steps suivants, depuis $ENTREE :"
    poser_jeu "$ENTREE"
}

case "${1:-}" in
    apt)
        [ -n "${2:-}" ] || { echo "usage : $0 apt <projet>" >&2; exit 2; }
        cmd_apt "$2"
        ;;
    *)
        echo "usage : $0 apt <projet>" >&2
        exit 2
        ;;
esac
