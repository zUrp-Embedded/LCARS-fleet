#!/usr/bin/env bash
# RECETTE GO : la toolchain de la ligne `go` de `go.mod`, puis les modules de `go.sum`, chacun
# téléchargé une fois, rangé sous `$LCARS_CI_CACHE_DIR`, relu ensuite.
#
#   bash scripts/ci/recettes/go.sh go <module>
#                                     la toolchain Go de la ligne `go` de `<module>/go.mod` : une
#                                     entrée immuable par version
#   bash scripts/ci/recettes/go.sh go-deps <module>
#                                     les modules de `<module>/go.sum`, téléchargés une fois,
#                                     rangés de même, lus par `GOMODCACHE`
#
# `module` est le répertoire du module Go (`.` s'il est à la racine du dépôt).
#
# LA MÉTHODE. Aucun volume du runner ne porte une toolchain Go, `~/go/pkg/mod` ni
# `~/.cache/go-build`. Deux parties sont immuables, et se rangent comme le dit le socle, par
# `entree_immuable` :
#
#   go/<version>-linux-<arch>-<sha256, 16>/   l'archive officielle de go.dev/dl, extraite : c'est
#                                             un GOROOT (le `go` le trouve d'après son propre
#                                             chemin, rien à réécrire après la publication) ; son
#                                             `go.env` y porte `GOTOOLCHAIN=local`
#   go-mod/<clé>/mod/                         le cache des modules (`GOMODCACHE`) : `go mod
#                                             download` de `<module>`, puis la preuve que tout ce
#                                             que `go test` lira est là (`go list -deps -test`
#                                             sous `GOPROXY=off`)
#
# La version de Go est la ligne `go` de `<module>/go.mod`, EXACTE (`go <majeur>.<mineur>.<correctif>`),
# et nulle part ailleurs : une ligne `toolchain` qui en dirait une autre est refusée. La somme de
# l'archive, publiée par go.dev (`https://go.dev/dl/?mode=json`), est dans `<module>/sommes-ci` :
# une version sans somme déclarée est refusée, le journal dit où la lire. Pas d'action `setup-go` :
# deux jobs qui installent en même temps dans un tool cache où l'on écrit cassent, et laissent un
# arbre partiel marqué `.complete` (run 6376).
# AUCUN TÉLÉCHARGEMENT DE TOOLCHAIN PAR GO LUI-MÊME. `GOTOOLCHAIN=auto` (le défaut, que donne le
# `go.env` de la distribution) fait télécharger par `go` une toolchain plus récente dès que la ligne
# `go` ou `toolchain` d'un `go.mod` dépasse la sienne. Trois verrous : la toolchain posée est celle
# de la ligne `go`, jamais plus ancienne ; son `go.env` dit `GOTOOLCHAIN=local`, réécrit dans la
# préparation (une ligne qui dépasse devient une erreur) ; et `## Test` appelle `go` sous
# `GOTOOLCHAIN=local`, ce qui vaut aussi pour la sonde et les pods, qui n'ont pas ce `go.env`.
# LES MODULES. La clé est la somme de la version de Go du job, de `go.mod` et de `go.sum` : changer
# une dépendance ou de version change l'entrée. Le job lit l'entrée par `GOMODCACHE` et pose
# `GOPROXY=off` (`$GITHUB_ENV`) : un module qui manquerait est une erreur, jamais un téléchargement
# au travers de `GOMODCACHE` dans l'entrée. L'entrée porte la somme de son contenu (`.contenu`),
# recalculée à chaque lecture : une entrée modifiée depuis sa publication est refusée, rouge.
# `-modcacherw` : les fichiers de l'entrée restent effaçables par qui l'a préparée (la garde est
# `.contenu`, pas les droits : le job tourne en root).
#
# LE CACHE DE BUILD (`GOCACHE`) : LE VOLUME QUE CETTE RECETTE DEMANDE. Ce n'est pas une entrée
# immuable : il grossit à chaque compilation et Go y écrit à chaque commande, il ne va donc pas
# sous `$LCARS_CI_CACHE_DIR`. Il reste au défaut de Go, `~/.cache/go-build`, neuf dans chaque job :
# Go ne livre plus sa bibliothèque standard compilée (depuis 1.20), et un `GOCACHE` neuf la
# recompile, avec les dépendances, à chaque job. Mesuré (runs 6399 et 6405, cache isolé, chaque
# commande sous sa propre enveloppe, mêmes octets à 4 Ko près ; durées de 6405, deux à cinq fois
# plus en 6399 sur un runner chargé) : la bibliothèque standard et la dépendance compilées seules
# écrivent 128 876 544 octets en 2,8 s, puis `go test` du projet 5 079 040 ; `go test -count=1` sur
# un `GOCACHE` neuf, comme ici, 133 169 152 en 3,1 s ; sur un `GOCACHE` qui a déjà servi, 3 260 416
# en 0,1 s (3 477 504 le projet changé : seul le projet se recompile ; le lien et le binaire de
# test, effacés, sont les 3 Mo). LE VOLUME À POSER : `~/.cache/go-build` (`/root/.cache/go-build`
# dans l'image), le `GOCACHE` par défaut de Go — la recette n'a rien à changer pour le lire —,
# partagé entre projets et entre jobs comme `~/.cache/pip`. Deux jobs simultanés sur un même
# `GOCACHE` (run 6401, simulé dans `$LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/essai-20-course-6401/
# go-build`, retiré à la fin) : leurs `go test`, partis du cache vide, se chevauchent 4,5 s
# (16:50:15.117 → 19.581 et 15.113 → 19.587), verts tous deux ; `GODEBUG=gocacheverify=1 go test`
# (tout recompilé et comparé à ce que le cache porte) passe ensuite dans les deux. Sans ce volume,
# le job reste vert : il recompile. `-count=1` n'est pas une option de confort : sur un cache qui
# survit, sans elle, le second `go test` rend `(cached)` et ne joue aucun test (runs 6399 et 6405).
# Non essayé : un `GOCACHEPROG` (Go ≥ 1.24) qui lirait une couche immuable sous
# `$LCARS_CI_CACHE_DIR` et écrirait le reste dans le job éviterait le volume, au prix d'un
# programme de cache à maintenir.
#
# CE QU'UN PROJET GO COPIE POUR AVOIR LA MÊME CI. Pas d'action `setup-go`, pas d'`actions/cache` :
#   · `scripts/ci/socle.sh` et cette recette, tels quels, au même endroit l'un de l'autre ;
#   · les steps « Outils — Go » et « Dépendances — Go » du `ci.yml`, avant son step de test, avec
#     le `if:` de ce step et leur `shell:` de mesure : `bash scripts/ci/recettes/go.sh go <module>`
#     et `… go-deps <module>`.
# CE QU'IL DÉCLARE, dans son module :
#   · `go.mod`, dont la ligne `go` est la version EXACTE (une ligne `toolchain` qui en dirait une
#     autre est refusée), et son `go.sum` commité ;
#   · `sommes-ci`, une ligne par architecture du runner :
#       go <version> linux-<arch> <sha256>
#     où `<arch>` est celle de go.dev (`amd64`, `arm64`) et la somme le champ `sha256` du fichier
#     `go<version>.linux-<arch>.tar.gz` dans `https://go.dev/dl/?mode=json`.
# CE QUE LA RECETTE POSE pour les steps suivants : le `bin/` de la toolchain sur le `PATH`,
# `GOMODCACHE` (l'entrée des modules) et `GOPROXY=off` (un module absent est une erreur, pas un
# téléchargement dans l'entrée). Rien d'autre : ni `GOROOT` (le `go` le trouve d'après son chemin),
# ni `GOPATH`, ni `GOCACHE`. Elle LIT `LCARS_CI_CACHE_DIR`, `GITHUB_REPOSITORY`, `GITHUB_PATH`,
# `GITHUB_ENV` et `RUNNER_TEMP`.
# LES LIGNES DE `## Test` QUI VONT AVEC, dans son step de test, chacune sous `GOTOOLCHAIN=local` :
# le prérequis (le `go` du `PATH` est celui de `go.mod`, sinon 75), `go mod download` (75 s'il
# échoue : un pod sans réseau), puis `go test -count=1 ./...` :
#   command -v go >/dev/null && [ "$(GOTOOLCHAIN=local go env GOVERSION)" = "go$(sed -n 's/^go //p' <module>/go.mod)" ] || { echo "Prérequis absent : go (la version de <module>/go.mod)."; exit 75; }
#   (cd <module> && GOTOOLCHAIN=local go mod download) || { echo "Prérequis absent : les modules de <module>/go.sum."; exit 75; }
#   (cd <module> && GOTOOLCHAIN=local go test -count=1 ./...)
# LES RUNS QUI LA PROUVENT. Mesuré, le `ci.yml` de ci-banc à `name:` et `on:` près, même tête : à
# froid (run 6402), « Outils — Go » reçoit 73 231 461 octets et en écrit 359 378 944 en 7,1 s
# (l'archive fait 70,7 Mo, l'arbre posé 244 Mo), « Dépendances — Go » reçoit 53 084 octets et en
# écrit 2 551 808 en 0,3 s, le job dure 29,5 s ; à chaud (run 6403), le premier reçoit 0 octet et
# en écrit 16 384 (le compteur de télémétrie locale que `go version` crée sous `~/.config/go`), le
# second 0 et 4 096. Aucune toolchain n'est téléchargée par `go` lui-même, à froid ni à chaud.
# DEUX JOBS QUI PRÉPARENT LA MÊME VERSION (run 6401, les deux partis sans entrée de Go, dans une
# racine propre à l'essai) : la toolchain, préparée de 16:50:06.989 à 13.781 et de 06.987 à
# 14.697 ; les modules, de 14.777 à 15.018 et de 14.777 à 15.027. Chaque fois, le perdant du `mv -T`
# le dit (« un autre job a publié l'entrée entre-temps : la sienne est lue, la mienne jetée ») ; une
# entrée de chaque, aucun `.prepa.*` restant, les deux jobs verts et leur `go test` aussi. Base
# actuelle, à chaud (run 6485, puis 6505 sur cette recette) : 16 384 écrits et 0 reçu, puis 4 096
# et 0. Seule avec le socle, dans un répertoire qui ne porte que lui, elle et le module
# (`sommes-ci` compris) : 20 480 écrits et 0 reçu, puis 8 192 et 0, et `go test` vert (run 6509,
# job `go`).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../socle.sh"

GO_DL="https://go.dev/dl"

# Les valeurs que lisent la préparation et la validité de la toolchain Go.
GO_VERSION="" GO_ARCH="" GO_SHA=""

go_valide() {
  [ -x "$1/bin/go" ] && [ "$(cat "$1/.sha256" 2>/dev/null)" = "$GO_SHA" ]
}

preparer_go() {
  local d="$1"
  telecharger "$GO_DL/go$GO_VERSION.linux-$GO_ARCH.tar.gz" "$d/go.tar.gz" sha256 "$GO_SHA"
  tar -xzf "$d/go.tar.gz" -C "$d" --strip-components=1 --no-same-owner
  rm -f "$d/go.tar.gz"
  # Le défaut de la distribution est `GOTOOLCHAIN=auto` : un `go.mod` qui demande plus récent
  # ferait télécharger une toolchain par `go` lui-même. Ici, c'est une erreur.
  sed -i 's/^GOTOOLCHAIN=.*$/GOTOOLCHAIN=local/' "$d/go.env"
  if [ "$(grep -c '^GOTOOLCHAIN=' "$d/go.env")" != 1 ] || ! grep -qx 'GOTOOLCHAIN=local' "$d/go.env"; then
    echo "outils : $d/go.env ne dit pas GOTOOLCHAIN=local : l'entrée n'est pas publiée."
    exit 1
  fi
  printf '%s\n' "$GO_SHA" >"$d/.sha256"
}

cmd_go() {
  local module="$1" mod decl tc
  mod="$module/go.mod"
  decl="$module/sommes-ci"
  [ -f "$mod" ] || { echo "outils : pas de $mod : rien à poser."; exit 1; }
  GO_VERSION=$(awk '$1 == "go" { print $2; exit }' "$mod")
  if ! [[ "$GO_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "outils : la ligne go de $mod doit épingler une version exacte de Go (lu : '${GO_VERSION}')."
    exit 1
  fi
  tc=$(awk '$1 == "toolchain" { print $2; exit }' "$mod")
  if [ -n "$tc" ] && [ "$tc" != "go$GO_VERSION" ]; then
    echo "outils : $mod porte « toolchain $tc » : la version de Go est sa ligne go (${GO_VERSION}), et"
    echo "         elle seule. Retirer la ligne toolchain, ou en faire la ligne go."
    exit 1
  fi
  case "$(uname -m)" in
    x86_64) GO_ARCH=amd64 ;;
    aarch64) GO_ARCH=arm64 ;;
    *) GO_ARCH=$(uname -m) ;;
  esac
  GO_SHA=$(declaration "$decl" go "$GO_VERSION" "linux-$GO_ARCH") && [[ "$GO_SHA" =~ ^[0-9a-f]{64}$ ]] || {
    echo "outils : pas de somme déclarée pour Go ${GO_VERSION} (linux-${GO_ARCH}) : ajouter à $decl la ligne"
    echo "         « go ${GO_VERSION} linux-${GO_ARCH} <sha256> », depuis https://go.dev/dl/?mode=json"
    exit 1
  }

  entree_immuable "$(parent_cache go)" "${GO_VERSION}-linux-${GO_ARCH}-${GO_SHA:0:16}" \
    preparer_go go_valide "Go ${GO_VERSION}"
  publier_path "$ENTREE/bin"
  GOTOOLCHAIN=local "$ENTREE/bin/go" version
  echo "outils : GOTOOLCHAIN de la toolchain posée (son go.env) : $(env -u GOTOOLCHAIN "$ENTREE/bin/go" env GOTOOLCHAIN)"
}

# Le module dont l'entrée des modules est préparée.
GOMOD_MODULE=""

gomod_valide() {
  [ -d "$1/mod" ] && [ -f "$1/.contenu" ] && [ "$(cat "$1/.contenu")" = "$(somme_contenu "$1")" ]
}

# Joué avec la toolchain de ce job sur le `PATH`.
preparer_gomod() {
  local d="$1"
  (
    cd "$GOMOD_MODULE"
    export GOMODCACHE="$d/mod" GOTOOLCHAIN=local
    go mod download -modcacherw
    # Tout ce que la suite lira est dans l'entrée : sans réseau, ses paquets et leurs tests se
    # résolvent.
    GOPROXY=off go list -deps -test ./... >/dev/null
  )
  somme_contenu "$d" >"$d/.contenu"
}

cmd_go_deps() {
  local module="$1" v cle
  GOMOD_MODULE="$module"
  [ -f "$module/go.sum" ] || { echo "outils : pas de $module/go.sum : rien à poser."; exit 1; }
  command -v go >/dev/null || { echo "outils : go absent du PATH (« go.sh go » d'abord)."; exit 1; }
  # La version que le job a vraiment sur son PATH : c'est elle qui lit les modules.
  v=$(GOTOOLCHAIN=local go env GOVERSION)
  cle=$({ printf 'go %s\n' "$v"; cat "$module/go.mod" "$module/go.sum"; } | sha256sum | cut -c1-16)

  entree_immuable "$(parent_cache go-mod)" "$cle" preparer_gomod gomod_valide \
    "les modules de $module/go.sum ($v)"
  publier_env GOMODCACHE "$ENTREE/mod"
  publier_env GOPROXY off
  echo "outils : GOMODCACHE=$ENTREE/mod, GOPROXY=off : la suite lit ses modules sans rien télécharger."
}

usage() {
  echo "usage : $0 go <module> | go-deps <module>" >&2
  exit 2
}

[ -n "${2:-}" ] || usage
case "${1:-}" in
  go) cmd_go "$2" ;;
  go-deps) cmd_go_deps "$2" ;;
  *) usage ;;
esac
