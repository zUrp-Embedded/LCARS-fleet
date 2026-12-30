#!/usr/bin/env bash
# RECETTE SYSROOT : l'arbre des bibliothèques d'une AUTRE architecture que celle du job (le
# Raspberry Pi OS trixie arm64, par exemple), résolu sur les dépôts que la cible emploie, téléchargé
# et extrait une fois par contenu de sa déclaration, rangé sous `$LCARS_CI_CACHE_DIR`, relu ensuite
# sans lire aucun index apt et sans jouer ni `apt-get` ni `dpkg-deb`. Un compilateur croisé le lit
# (`--sysroot`), et pkg-config (`PKG_CONFIG_SYSROOT_DIR`) : un projet compile pour sa cible contre
# les bibliothèques de sa cible.
#
#   bash scripts/ci/recettes/sysroot.sh sysroot <projet>
#
# `projet` est le répertoire qui porte la déclaration `sysroot-ci` (et les clés qu'elle nomme).
#
# LA MÉTHODE. Une entrée immuable, rangée et préparée comme le dit le socle (`entree_immuable`) :
#
#   sysroot/<architecture>-<clé>/   l'arbre de la cible (`usr/`, `etc/`, et `lib`, `bin`, `sbin`,
#                                   liens vers `usr/`), sans sa documentation ; `.paquets` (nom,
#                                   version, architecture de chaque paquet posé), `.resolution` (la
#                                   résolution d'apt : version et origine de chaque paquet),
#                                   `.contenu` (la somme du contenu : `somme_contenu` du socle)
#
# CE QUI LA SÉPARE DE `apt.sh`, ET POURQUOI. Un jeu apt est EXÉCUTÉ par l'hôte du job : ses
# programmes sur le `PATH`, ses bibliothèques sur `LD_LIBRARY_PATH`, ses chemins réécrits pour son
# chemin final. Un sysroot n'est jamais exécuté : il est LU par un compilateur croisé et par
# pkg-config, qui interprètent ses chemins absolus RELATIVEMENT à lui. Donc :
#   · LA RÉSOLUTION PART D'UN ÉTAT DPKG VIDE, l'architecture de la cible pour architecture native :
#     ni l'état dpkg de l'image, ni ses sources, ni sa libc n'y entrent. Seule sa configuration apt
#     (`/etc/apt/apt.conf.d/`, son proxy compris) est lue, à la préparation ;
#   · LA CLÉ NE LIT PAS L'IMAGE : la même entrée sert quelle que soit l'image du job (noble ou
#     trixie, mesuré par l'exploration #397 de lcars-fleet : la même entrée de 151 Mo sur les deux) ;
#   · la libc et le chargeur de la cible SONT le sysroot : la préparation EXIGE la libc de la cible
#     (`usr/lib/<triplet>/libc.so.6`, un ELF de son architecture), au lieu de la refuser ;
#   · RIEN DU SYSROOT n'entre dans le `PATH` ni dans `LD_LIBRARY_PATH`, et AUCUN FICHIER N'EST
#     RÉÉCRIT : les `.pc` et les scripts d'édition des liens (`libc.so`) restent ceux des paquets,
#     le compilateur et pkg-config les lisent sous le sysroot. Seuls les liens symboliques absolus
#     deviennent relatifs (ils désigneraient l'hôte), et `lib`, `bin`, `sbin` deviennent les liens
#     vers `usr/` que `base-files` pose sur la cible (`/usr` fusionné) : un paquet qui livre encore
#     sous `/lib` y est rangé sous `usr/lib`.
#
# LA CLÉ ne lit que des fichiers du projet : la déclaration `<projet>/sysroot-ci` et les clés de
# signature qu'elle nomme, à l'octet, et le format de préparation de cette recette
# (`SYSROOT_FORMAT`). Ni index, ni image, ni architecture du runner.
#
# À FROID (la clé n'a pas d'entrée), dans un état apt PRIVÉ, sous le temporaire du job
# (`APT_CONFIG` : ses index, son cache d'archives, ses sources, ses clés, un état dpkg vide ; rien
# n'est écrit sous `/etc/apt` ni sous `/var/lib/apt`, et rien ne s'installe sur l'hôte) :
#   · chaque `.deb` déclaré par son url (`deb`) est téléchargé et vérifié contre sa somme AVANT
#     qu'apt ou dpkg-deb le lisent, puis il doit être un paquet de l'architecture déclarée ;
#   · `apt-get update` sur les seuls dépôts déclarés, chacun signé par SA clé (`Signed-By`) ; une
#     erreur ou un avertissement d'index, et c'est rouge ;
#   · `apt-get install --download-only` des paquets déclarés et des `.deb` pris à leur url, sans
#     les paquets recommandés : apt résout leurs dépendances sur les dépôts, et vérifie chaque
#     paquet contre la signature de son dépôt ;
#   · chaque `.deb` est extrait par `dpkg-deb -x`, sans dpkg, sans script de maintenance ; un
#     `.deb` pris à son url passe devant le même paquet d'un dépôt ; la documentation
#     (`usr/share/{doc,man,info,lintian}`) est retirée ; `/usr` est fusionné, les liens absolus
#     rendus relatifs ;
#   · une entrée sans la libc de la cible est refusée, rouge (le journal dit de déclarer
#     `libc6-dev`) ; sinon sa somme est calculée et elle est publiée.
# À CHAUD, la clé est recalculée des mêmes fichiers, l'entrée relue si son contenu est encore celui
# de sa publication (`.contenu`, recalculé à chaque lecture) : aucun index lu, ni `apt-get` ni
# `dpkg-deb` joués, rien de téléchargé. Une entrée modifiée depuis sa publication est refusée,
# rouge, et n'est pas repréparée (le socle dit de l'effacer). Deux jobs qui préparent le même
# sysroot : un seul publie, l'autre lit l'entrée publiée (le socle). Sans `LCARS_CI_CACHE_DIR`,
# l'entrée est préparée dans le temporaire du job (le journal le dit) : le job reste vert, et
# résout à chaque run.
#
# LES MISES À JOUR. À chaud, aucun index n'est lu : l'entrée garde les versions de sa résolution.
# Un projet reprend les mises à jour de sa cible en changeant sa déclaration (sa ligne `revision`) :
# le run suivant résout de nouveau, et publie une AUTRE entrée ; l'ancienne n'est ni lue ni
# effacée. Un `.deb` déclaré par son url ne change qu'avec sa ligne.
#
# CE QU'UN PROJET COPIE POUR AVOIR LA MÊME CI. Pas d'action, pas d'`actions/cache`, pas de volume :
#   · `scripts/ci/socle.sh` et cette recette, tels quels, au même endroit l'un de l'autre ;
#   · le step « Outils — sysroot » du `ci.yml`, avant son step de test, avec le `if:` de ce step et
#     son `shell:` de mesure : `bash scripts/ci/recettes/sysroot.sh sysroot <projet>`.
# L'image du job porte apt (`apt-get`, `dpkg-deb`), curl et `sha256sum` : la préparation les joue,
# la lecture à chaud n'en joue aucun.
# CE QU'IL DÉCLARE, dans `<projet>/sysroot-ci`, une ligne par élément, `#` commence un commentaire :
#   architecture <arch dpkg>          `arm64`, `armhf` ou `amd64`, une seule ligne ; une autre
#                                     architecture est refusée, rouge ;
#   depot <clé> <url> <suite> <composant>…
#                                     un dépôt de la cible, en `http://` SEULEMENT : `https://` est
#                                     refusé, rouge (le proxy apt du runner ne le sert pas, il le
#                                     laisse partir en direct). La signature du dépôt reste vérifiée
#                                     par apt, contre `<clé>`, un fichier du projet (`<projet>/<clé>`,
#                                     sans « .. », qui ne mène pas hors du projet), gardé avec son
#                                     extension : `.asc` (armure ASCII) ou `.gpg` (binaire, la clé du
#                                     paquet `raspberrypi-archive-keyring`), apt choisit sa lecture
#                                     d'après elle ; une autre extension est refusée, rouge ;
#   deb <url> <sha256>                un `.deb` pris à son url (le pool d'un dépôt, pour une version
#                                     que son index ne porte plus), vérifié contre sa somme avant
#                                     qu'apt le lise ; ses dépendances viennent des dépôts ;
#   paquet <nom>[=<version>]          un paquet du sysroot (ses dépendances suivent) ;
#   direct <hôte>                     cet hôte est lu EN DIRECT, sans le proxy apt du runner (index
#                                     et `.deb`), et le journal du step le dit : le recours quand le
#                                     cache du runner répond en erreur pour lui seul (le 28/11 et le
#                                     29/11 : `503 Cannot allocate memory` sur archive.raspberrypi.com,
#                                     qui répond 200 en direct) ;
#   revision <texte>                  sans effet que sur la clé : la changer, c'est résoudre de nouveau.
# Au moins un dépôt, et au moins un `paquet` ou un `deb`. Ce qui n'a pas sa forme est refusé, rouge.
# CE QUE LA RECETTE POSE pour les steps suivants, par `$GITHUB_ENV` : `SYSROOT_<ARCH>`
# (`SYSROOT_ARM64`), le chemin de l'entrée. Rien d'autre : le compilateur, l'éditeur de liens et
# pkg-config se règlent dans le step du projet (`scripts/ci/README.md`, section du sysroot, les
# variables d'un build croisé Rust et C). Elle LIT `LCARS_CI_CACHE_DIR`, `GITHUB_REPOSITORY`,
# `GITHUB_ENV` et `RUNNER_TEMP`, et, de l'image, `/etc/apt/apt.conf.d/` et le détecteur de proxy
# du runner (`/etc/apt/lcars-proxy-detect`), à la préparation seulement.
# LES LIGNES DE `## Test` QUI VONT AVEC, dans son step de test : un prérequis qui sort en 75 si le
# sysroot n'est pas posé, puis la suite, qui ne lit le sysroot que par `SYSROOT_<ARCH>`. Pour une
# crate `pi/` qui se lie à libcamera :
#   [ -f "${SYSROOT_ARM64:-}/usr/lib/aarch64-linux-gnu/libc.so.6" ] && command -v clang-18 >/dev/null && command -v ld.lld-18 >/dev/null || { echo "Prérequis absent : le sysroot arm64 de pi/sysroot-ci (SYSROOT_ARM64), clang-18 et lld."; exit 75; }
#   . pi/env-croisee.sh
#   cargo build --locked --release --target aarch64-unknown-linux-gnu --manifest-path pi/Cargo.toml
# AUCUN VOLUME n'est demandé : l'entrée est sous `$LCARS_CI_CACHE_DIR`. Le cache apt du runner
# (apt-cacher-ng, par le proxy) sert les index et les `.deb` à la préparation seulement.
# LES RUNS QUI LA PROUVENT. Le run 7282 de lcars-fleet, sur le runner de code, sous une racine de
# cache neuve, pour le sysroot du Pi (54 paquets, dont la libcamera du dépôt Raspberry Pi) et une
# crate Rust qui s'y lie : à froid, « Outils — sysroot » écrit 248 487 936 octets et en reçoit
# 50 931 817 en 16,2 s, l'entrée fait 151 052 580 octets ; à chaud, 4 096 écrits, 0 reçu, 5,4 s ;
# la même entrée relue sous `debian:trixie`, apt-get, dpkg-deb et curl remplacés par des espions qui
# n'ont pas été joués ; deux préparations en course, une entrée, aucun `.prepa.*`. Le détail, et le
# binaire aarch64 joué sous qemu-user contre le sysroot : section 4.11 de `scripts/ci/README.md`. Le
# test du rail de lcars-fleet la joue derrière des doublures d'apt-get, de dpkg-deb et de curl, sur
# deux fausses images (la résolution d'apt n'y est pas reproduite) : chaque garde y a son mutant.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../socle.sh"

# Le format de préparation : il entre dans la clé. Le changer quand la préparation change ce
# qu'elle publie, pour qu'aucune entrée d'avant ne soit relue comme si elle venait d'elle.
SYSROOT_FORMAT=1

# La racine de l'image, d'où sont lues sa configuration apt et son détecteur de proxy (`/` en CI ;
# une suite de tests y met une fausse image). La clé ne la lit pas.
R="${SYSROOT_RACINE_IMAGE:-}"

# Ce que la déclaration dit, lu par `lire_declaration`.
PROJET="" DECL="" ARCH="" TRIPLET="" MACHINE=""
PAQUETS=() DEPOTS=() DEBS=() DIRECTS=()
# L'état apt privé de la préparation, effacé avec elle.
APT_ETAT=""
# Vrai si ce job a préparé l'entrée.
PREPARE=""

refus() {
    echo "sysroot : $*"
    exit 1
}

# Lit `<projet>/sysroot-ci` ; refuse, rouge, ce qui n'y a pas sa forme.
lire_declaration() {
    local ligne mot reste cle url suite composants sha racine reel
    [ -f "$DECL" ] || refus "pas de $DECL : aucun sysroot déclaré."
    racine=$(realpath -e "$PROJET")
    while IFS= read -r ligne || [ -n "$ligne" ]; do
        ligne="${ligne%%#*}"
        read -r mot reste <<<"$ligne" || true
        [ -n "${mot:-}" ] || continue
        case "$mot" in
            architecture)
                [ -z "$ARCH" ] || refus "$DECL : deux lignes « architecture »."
                case "$reste" in
                    arm64) TRIPLET=aarch64-linux-gnu MACHINE=183 ;;
                    armhf) TRIPLET=arm-linux-gnueabihf MACHINE=40 ;;
                    amd64) TRIPLET=x86_64-linux-gnu MACHINE=62 ;;
                    *) refus "$DECL : architecture « $reste » non portée (arm64, armhf, amd64)." ;;
                esac
                ARCH="$reste"
                ;;
            paquet)
                [[ "$reste" =~ ^[a-z0-9][a-z0-9+.-]*(=[A-Za-z0-9.+:~-]+)?$ ]] ||
                    refus "$DECL : « paquet $reste » n'est pas « paquet <nom>[=<version>] »."
                PAQUETS+=("$reste")
                ;;
            depot)
                read -r cle url suite composants <<<"$reste" || true
                case "${url:-}" in
                    http://*) ;;
                    https://*)
                        echo "sysroot : $DECL déclare le dépôt $url en https:// : refusé."
                        echo "          apt le prendrait EN DIRECT, sans le proxy apt du runner, qui ne sert pas"
                        echo "          https:// : chaque préparation irait le chercher sur Internet. Le déclarer en"
                        echo "          http:// : le proxy le sert de son cache, et apt vérifie quand même sa"
                        echo "          signature, contre la clé déclarée ($cle)."
                        exit 1
                        ;;
                    *) refus "$DECL : « depot $reste » : l'url doit commencer par http:// (lu : '${url:-}')." ;;
                esac
                [ -n "${suite:-}" ] && [ -n "${composants:-}" ] ||
                    refus "$DECL : « depot $reste » n'est pas « depot <clé> <url> <suite> <composant>… »."
                reel=""
                if [[ "$cle" != /* && "$cle" != *..* && -f "$PROJET/$cle" ]]; then
                    reel=$(realpath -e "$PROJET/$cle")
                fi
                [[ -n "$reel" && "$reel" == "$racine"/* ]] ||
                    refus "$DECL : la clé du dépôt $url, $PROJET/$cle, n'est pas un fichier du projet."
                case "$cle" in
                    *.asc | *.gpg) ;;
                    *) refus "$DECL : la clé $cle doit finir en .asc (armure) ou .gpg (binaire) : apt choisit sa lecture d'après l'extension." ;;
                esac
                DEPOTS+=("$cle $url $suite $composants")
                ;;
            deb)
                read -r url sha <<<"$reste" || true
                [[ "${url:-}" =~ ^https?://[^[:space:]]+\.deb$ && "${sha:-}" =~ ^[0-9a-f]{64}$ ]] ||
                    refus "$DECL : « deb $reste » n'est pas « deb <url du .deb> <sha256> »."
                DEBS+=("$url $sha")
                ;;
            direct)
                [[ "$reste" =~ ^[a-z0-9][a-z0-9.-]*$ ]] || refus "$DECL : « direct $reste » n'est pas « direct <hôte> »."
                DIRECTS+=("$reste")
                ;;
            revision) ;;
            *) refus "$DECL : « $mot » n'est pas une ligne de sysroot (architecture, depot, deb, paquet, direct, revision)." ;;
        esac
    done <"$DECL"
    [ -n "$ARCH" ] || refus "$DECL ne déclare pas d'architecture."
    [ "${#DEPOTS[@]}" -gt 0 ] || refus "$DECL ne déclare aucun dépôt."
    [ $((${#PAQUETS[@]} + ${#DEBS[@]})) -gt 0 ] || refus "$DECL ne déclare aucun paquet."
}

# La clé de l'entrée : la déclaration et ses clés, à l'octet, et le format. Ni index, ni image.
cle_sysroot() {
    local d
    {
        echo "sysroot.sh format $SYSROOT_FORMAT"
        echo "== sysroot-ci"
        cat "$DECL"
        for d in "${DEPOTS[@]}"; do
            echo "== ${d%% *}"
            cat "$PROJET/${d%% *}"
        done
    } | sha256sum | cut -c1-16
}

# Valide si ses témoins sont là et que `.contenu` est encore la somme de son contenu.
sysroot_valide() {
    [ -f "$1/.paquets" ] && [ -f "$1/.resolution" ] && [ -f "$1/.contenu" ] &&
        [ "$(cat "$1/.contenu")" = "$(somme_contenu "$1")" ]
}

# `apt-get -q <arguments>`, borné à APT_BORNE secondes et rejoué jusqu'à trois fois (le motif
# d'`apt.sh` : une récupération bloquée est coupée et reprise).
APT_BORNE="${APT_BORNE:-180}"
apt_get() {
    local n
    for n in 1 2 3; do
        timeout --kill-after=10 "$APT_BORNE" apt-get -q "$@" && return 0
        echo "sysroot : apt-get $1, essai $n : en échec ou coupé après ${APT_BORNE} s."
    done
    echo "sysroot : apt-get $1 n'a pas abouti en trois essais : l'entrée n'est pas publiée."
    return 1
}

# Le `.deb` `$1` dans `$2`, vérifié contre `$3` avant toute lecture. En http://, par le proxy apt
# du runner (son cache le garde), sauf pour un hôte déclaré `direct` ; en https://, en direct.
prendre_deb() {
    local url="$1" f="$2" sha="$3" proxy=DIRECT h
    h="${url#*://}"
    h="${h%%/*}"
    if [[ "$url" == http://* && -x "$R/etc/apt/lcars-proxy-detect" && " ${DIRECTS[*]} " != *" $h "* ]]; then
        proxy=$("$R/etc/apt/lcars-proxy-detect" "$url" 2>/dev/null || echo DIRECT)
    fi
    if [ "$proxy" = DIRECT ]; then
        curl -fsSL --retry 3 --max-time 600 -o "$f" "$url"
    else
        curl -fsSL --retry 3 --max-time 600 --proxy "$proxy" -o "$f" "$url"
    fi
    echo "$sha  $f" | sha256sum -c --quiet - >/dev/null 2>&1 ||
        refus "$url ne porte pas sa somme déclarée ($sha) : $(sha256sum "$f" | cut -d' ' -f1). Rien n'en est lu."
    echo "sysroot : $url — sha256 vérifié$([ "$proxy" = DIRECT ] && echo ", en direct" || echo ", par $proxy")."
}

# L'`e_machine` de l'ELF `$1` (petit-boutiste), ou rien.
machine_elf() {
    [ "$(head -c 4 "$1" | od -An -c | tr -d ' ')" = '177ELF' ] || return 0
    od -An -tu2 -j18 -N2 "$1" | tr -d ' '
}

# Prépare dans `$1` (un répertoire vide) le sysroot. Le chemin final (`$2`) n'y est écrit nulle part.
preparer_sysroot() {
    local d="$1" etat i=0 d1 cle url suite composants ext e sha f deb nom l c rel n=0 libc
    local locaux=() tous=() vus=" "
    PREPARE=1
    etat=$(mktemp -d "${RUNNER_TEMP:-/tmp}/sysroot-etat.XXXXXX")
    APT_ETAT="$etat"
    trap 'rm -rf "$PREPA" "$APT_ETAT"' EXIT
    mkdir -p "$etat/lists/partial" "$etat/archives/partial" "$etat/cache" "$etat/sources.list.d" \
        "$etat/cles" "$etat/preferences.d" "$etat/trusted.gpg.d" "$etat/log" "$etat/locaux" "$etat/apt.conf.d"
    # La configuration apt de l'image (son proxy compris), lue depuis une copie : une dernière partie
    # y envoie en direct les hôtes déclarés `direct`, et les autres au détecteur du runner.
    cp -a "$R/etc/apt/apt.conf.d/." "$etat/apt.conf.d/" 2>/dev/null || true
    if [ "${#DIRECTS[@]}" -gt 0 ]; then
        {
            echo '#!/bin/bash'
            echo 'h="${1#*://}"; h="${h%%/*}"'
            printf 'for d in %s; do [ "$h" = "$d" ] && { echo DIRECT; exit 0; }; done\n' "${DIRECTS[*]}"
            echo "[ -x '$R/etc/apt/lcars-proxy-detect' ] && exec '$R/etc/apt/lcars-proxy-detect' \"\$1\""
            echo 'echo DIRECT'
        } >"$etat/proxy-detect"
        chmod 755 "$etat/proxy-detect"
        echo "Acquire::http::Proxy-Auto-Detect \"$etat/proxy-detect\";" >"$etat/apt.conf.d/zz-sysroot-direct"
        echo "sysroot : lus en direct, sans le proxy apt du runner (ligne « direct ») : ${DIRECTS[*]}."
    fi
    : >"$etat/status"
    : >"$etat/sources.list"
    for d1 in "${DEPOTS[@]}"; do
        read -r cle url suite composants <<<"$d1"
        i=$((i + 1))
        ext="${cle##*.}"
        cp "$PROJET/$cle" "$etat/cles/depot-$i.$ext"
        printf 'Types: deb\nURIs: %s\nSuites: %s\nComponents: %s\nArchitectures: %s\nSigned-By: %s\n' \
            "$url" "$suite" "$composants" "$ARCH" "$etat/cles/depot-$i.$ext" >"$etat/sources.list.d/depot-$i.sources"
    done
    cat >"$etat/apt.conf" <<EOF
APT::Architecture "$ARCH";
APT::Architectures { "$ARCH"; };
Dir::State::Lists "$etat/lists";
Dir::State::status "$etat/status";
Dir::Cache "$etat/cache";
Dir::Cache::archives "$etat/archives";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
Dir::Etc::Parts "$etat/apt.conf.d";
Dir::Etc::SourceList "$etat/sources.list";
Dir::Etc::SourceParts "$etat/sources.list.d";
Dir::Etc::Preferences "$etat/preferences";
Dir::Etc::PreferencesParts "$etat/preferences.d";
Dir::Etc::Trusted "$etat/trusted.gpg";
Dir::Etc::TrustedParts "$etat/trusted.gpg.d";
Dir::Log "$etat/log";
APT::Sandbox::User "root";
APT::Install-Recommends "false";
APT::Install-Suggests "false";
APT::Get::Assume-Yes "true";
Acquire::Languages "none";
Acquire::Retries "3";
Acquire::http::Timeout "30";
EOF
    for e in "${DEBS[@]}"; do
        read -r url sha <<<"$e"
        f="$etat/locaux/${url##*/}"
        prendre_deb "$url" "$f" "$sha"
        [ "$(dpkg-deb --show --showformat='${Architecture}' "$f")" = "$ARCH" ] ||
            refus "$url n'est pas un paquet $ARCH."
        locaux+=("$f")
    done
    export APT_CONFIG="$etat/apt.conf"
    echo "sysroot : résolution $ARCH sur un état dpkg vide ($etat), $i dépôt(s) déclaré(s), ${#locaux[@]} .deb pris à leur url."
    apt_get update --error-on=any
    apt-get -q -s install "${PAQUETS[@]}" "${locaux[@]}" >"$etat/simulation" 2>&1 || { cat "$etat/simulation"; exit 1; }
    grep '^Inst ' "$etat/simulation" | sed 's/^Inst //' | LC_ALL=C sort >"$d/.resolution" || true
    apt_get install --download-only "${PAQUETS[@]}" "${locaux[@]}"
    unset APT_CONFIG

    # Les .deb pris à leur url d'abord ; puis ceux qu'apt a téléchargés, sauf un paquet déjà pris.
    while IFS= read -r deb; do
        [ -n "$deb" ] && tous+=("$deb")
    done < <(printf '%s\n' "${locaux[@]}"; find "$etat/archives" -maxdepth 1 -name '*.deb' | LC_ALL=C sort)
    : >"$d/.paquets"
    for deb in "${tous[@]}"; do
        nom=$(dpkg-deb --show --showformat='${Package}' "$deb")
        case "$vus" in *" $nom "*) continue ;; esac
        vus="$vus$nom "
        dpkg-deb --show --showformat='${Package} ${Version} ${Architecture}\n' "$deb" >>"$d/.paquets"
        dpkg-deb -x "$deb" "$d"
    done
    LC_ALL=C sort -o "$d/.paquets" "$d/.paquets"
    rm -rf "$etat"
    APT_ETAT=""
    rm -rf "$d/usr/share/doc" "$d/usr/share/man" "$d/usr/share/info" "$d/usr/share/lintian"

    # `/usr` fusionné, comme `base-files` le pose sur la cible.
    for l in bin sbin lib; do
        if [ -d "$d/$l" ] && [ ! -L "$d/$l" ]; then
            mkdir -p "$d/usr/$l"
            cp -a "$d/$l/." "$d/usr/$l/"
            rm -rf "${d:?}/$l"
        fi
        if [ -e "$d/usr/$l" ] && [ ! -e "$d/$l" ] && [ ! -L "$d/$l" ]; then
            ln -s "usr/$l" "$d/$l"
        fi
    done
    # Un lien absolu désigne un chemin de la cible : il devient relatif, dans le sysroot.
    while IFS= read -r -d '' l; do
        c=$(readlink "$l")
        case "$c" in /*) ;; *) continue ;; esac
        rel=$(realpath -ms --relative-to="$(dirname "$l")" "$d$c")
        ln -sfn "$rel" "$l"
        n=$((n + 1))
    done < <(find "$d" -type l -print0)
    echo "sysroot : $n lien(s) absolu(s) rendu(s) relatif(s), aucun fichier réécrit."

    libc="$d/usr/lib/$TRIPLET/libc.so.6"
    [ -f "$libc" ] && [ "$(machine_elf "$libc")" = "$MACHINE" ] ||
        refus "le sysroot ne porte pas la libc $ARCH (usr/lib/$TRIPLET/libc.so.6) : déclarer « paquet libc6-dev ». L'entrée n'est pas publiée."
    somme_contenu "$d" >"$d/.contenu"
    echo "sysroot : l'entrée fait $(du -sb "$d" | cut -f1) octets, $(wc -l <"$d/.paquets") paquet(s)."
}

cmd_sysroot() {
    local cle var
    PROJET="$1"
    DECL="$PROJET/sysroot-ci"
    lire_declaration
    cle=$(cle_sysroot)
    echo "sysroot : $DECL ($ARCH, ${#PAQUETS[@]} paquet(s), ${#DEBS[@]} .deb, ${#DEPOTS[@]} dépôt(s)) : clé $cle"
    entree_immuable "$(parent_cache sysroot)" "$ARCH-$cle" preparer_sysroot sysroot_valide "le sysroot $ARCH de $DECL"
    if [ -z "$PREPARE" ]; then
        echo "sysroot : à chaud : aucun index apt lu, ni apt-get ni dpkg-deb joués, aucun paquet extrait."
    fi
    echo "sysroot : paquets ($(wc -l <"$ENTREE/.paquets")), nom version architecture :"
    sed 's/^/         /' "$ENTREE/.paquets"
    echo "sysroot : résolution (version et origine de chaque paquet) :"
    sed 's/^/         /' "$ENTREE/.resolution"
    var="SYSROOT_${ARCH^^}"
    publier_env "$var" "$ENTREE"
    echo "sysroot : $var ← $ENTREE (ni PATH ni LD_LIBRARY_PATH)"
}

case "${1:-}" in
    sysroot)
        [ -n "${2:-}" ] || { echo "usage : $0 sysroot <projet>" >&2; exit 2; }
        cmd_sysroot "$2"
        ;;
    *)
        echo "usage : $0 sysroot <projet>" >&2
        exit 2
        ;;
esac
