#!/usr/bin/env bash
# L'AMORCE : le step qu'un job colle AVANT LE CHECKOUT quand son image n'a pas les outils de base
# (node pour `actions/checkout`, git, curl, python3, et au besoin le compilateur). Une image Debian
# ou Ubuntu nue (`debian:trixie`, `ubuntu:26.04`) les reçoit d'une vraie installation par apt, la
# même que `apt-get install` : les paquets viennent du cache de la CI, et à chaud rien ne se
# retélécharge, ni paquet ni index.
#
# RIEN NE JOUE CE FICHIER. Avant le checkout, le dépôt n'est pas là (la règle du node des actions,
# en tête de `recettes/node.sh`) : le step porte son propre texte. Ce qui est entre les marques
# `# >>> amorce` et `# <<< amorce`, ci-dessous, est le `run:` du step, tel quel, sans rien y
# changer ; ce fichier est l'original, que shellcheck et le test du rail de lcars-fleet lisent. Le
# step à coller, entre les marques `projet : avant le checkout` du `ci.yml`, après « Mesure —
# début » et avant le node des actions s'il y est (aucun `if:` : le checkout en a besoin dans tous
# les cas) :
#
#      - name: Amorce
#        shell: bash
#        env:
#          # Les paquets, séparés par des blancs : <nom>[:<architecture>][=<version>].
#          AMORCE_PAQUETS: "nodejs git ca-certificates curl xz-utils python3 gcc libc6-dev"
#          # Sans effet que sur la clé : la changer, c'est résoudre de nouveau sur les index du jour.
#          AMORCE_REVISION: "1"
#        run: |
#          <le texte de scripts/ci/amorce.sh entre ses marques, indenté sous `run: |`>
#
# Il ne porte aucune expression d'Actions : le moteur les interpolerait dans tout le texte du `run:`.
#
# LA MÉTHODE. Une entrée immuable, au sens du socle (`entree_immuable` : préparée dans un `.prepa.*`
# du même répertoire, publiée par `mv -T`, le perdant d'une course lit l'entrée du gagnant, jamais
# réécrite), recopiée en petit ici, puisque le socle n'est pas encore lisible :
#
#   $LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/amorce/<clé>/
#       debs/       les `.deb` de la résolution, tels qu'apt les a téléchargés et vérifiés
#       .paquets    une ligne par `.deb` : nom, version, architecture, fichier, sa somme SHA256,
#                   celle de l'index signé
#       .contenu    la somme du contenu de l'entrée, recalculée à chaque lecture
#
# LA CLÉ ne lit que des fichiers de l'image et la déclaration du step, jamais un index : le format
# de cette amorce (`FORMAT`), l'architecture de dpkg, l'`ID`, la `VERSION_ID` et le
# `VERSION_CODENAME` de `/etc/os-release`, les sources et les préférences d'apt de l'image
# (`/etc/apt/sources.list`, `sources.list.d/`, `preferences`, `preferences.d/`), CHAQUE PAQUET
# INSTALLÉ DANS L'IMAGE AVEC SA VERSION (`/var/lib/dpkg/status`, lu comme un fichier), et la
# déclaration (`AMORCE_PAQUETS`, triée, et `AMORCE_REVISION`). Les versions y sont parce que
# l'installation en dépend : une image réémise avec une `libc6` plus récente rendrait inutilisable
# le `libc6-dev` d'une entrée résolue pour l'ancienne. Elle donne une autre clé, donc une nouvelle
# résolution, et l'ancienne entrée n'est ni relue ni réécrite.
#
# À FROID (la clé n'a pas d'entrée), dans un état apt PRIVÉ, sous le temporaire du job (ses index,
# son cache d'archives ; les sources de l'image, son proxy compris, lues telles quelles) :
#   · `apt-get update` (une erreur ou un avertissement d'index, et c'est rouge) : apt vérifie la
#     signature de chaque `InRelease` contre la clé de son dépôt ;
#   · `apt-get --print-uris install` : la liste des `.deb` de la résolution ; puis `apt-get install
#     --download-only`, sans les paquets recommandés (apt vérifie chaque `.deb` contre l'index) ;
#   · chaque `.deb` est vérifié ici aussi, contre la somme SHA256 que l'index signé donne de sa
#     version (`apt-cache show <nom>=<version>`, un seul appel ; `--print-uris` ne donne que le
#     MD5) : un `.deb` qui ne la porte pas, qui manque, ou qui n'est pas dans la liste, et rien
#     n'est publié, rouge ;
#   · `.paquets` et `.contenu` sont écrits, l'entrée publiée.
# Puis LA POSE, la même à froid et à chaud : `apt-get install` des `.deb` de l'entrée, par leur
# chemin, sans aucune source ni aucun index (un état apt vide, privé) : apt ne connaît pas d'autre
# paquet que ceux de l'entrée et de l'image, et ses méthodes http et https passent par un proxy
# qui ne répond pas (`127.0.0.1:9`, la détection du runner écartée) : rien ne peut venir du
# réseau, un paquet qui manquerait fait rougir la pose. apt y est joué en `-qq` : il n'imprime pas
# ses lignes « Get: », qui, pour un `.deb` lu sur place, se liraient comme un téléchargement ; le
# journal garde celles de dpkg (« Unpacking », « Setting up »). apt ordonne l'installation, joue les
# scripts de maintenance, remplace ce que l'image porte dans une version plus ancienne — la libc
# comprise, quand l'index en a une plus récente (`gcc`, `libc6-dev`, `build-essential`). C'est la
# différence avec `recettes/apt.sh`, qui extrait un jeu à côté de l'image et refuse donc la libc :
# ici, le conteneur du job est jetable, et l'installation ne déborde pas du job. (`--no-download`
# ne s'emploie pas : apt n'y résout pas le chemin d'un `.deb` donné par son chemin, « Internal
# Error, Pathname to install is not absolute », run 7562 de lcars-fleet.) Ensuite, chaque paquet
# déclaré doit être installé (à sa version, si elle est déclarée), sinon rouge ; le journal liste
# les paquets de l'image mis à jour, « ancienne -> nouvelle ».
# À CHAUD, la clé est recalculée des mêmes fichiers, l'entrée relue si son contenu est encore celui
# de sa publication : aucun index lu ni téléchargé, aucun paquet téléchargé, seule la pose. Une
# entrée qui existe sans être valide (incomplète, ou modifiée depuis sa publication) n'est ni
# relue, ni repréparée, ni réécrite : rouge, et le journal dit de l'effacer.
#
# LA SÉCURITÉ. Les paquets posés à chaud sont ceux qu'apt a vérifiés à froid : apt a vérifié les
# signatures des index et chaque `.deb` contre l'index ; l'amorce l'a revérifié contre la somme
# SHA256 de l'index signé, et l'a écrite dans `.paquets`. L'entrée n'est jamais modifiée après sa
# publication ; `.contenu`, recalculé à chaque lecture, refuse une entrée dont un fichier a été
# ajouté, retiré ou modifié, `.paquets` compris. Ce que cela ne couvre pas, comme pour toutes les
# entrées du gabarit : qui peut écrire dans `$LCARS_CI_CACHE_DIR` peut réécrire une entrée ET sa
# somme. Le cache est au runner, et seuls ses jobs l'écrivent.
#
# LA MESURE. Ce step précède le checkout, donc l'instrument (`scripts/ci/mesure.sh`) : il imprime
# lui-même sa ligne, au format de l'instrument, `BANC-MESURE v1 step=amorce type=run …` (octets
# écrits et annulés, reçus et envoyés, durée, code de sortie), la range avec les autres pour le
# bilan de « Mesure — job », et pose le point d'où « Mesure — checkout » compte : le checkout ne
# porte pas les octets de l'amorce. Sans « Mesure — début » avant lui, il imprime la ligne, sans
# rien ranger.
#
# CE QU'ELLE LIT : `AMORCE_PAQUETS` et `AMORCE_REVISION` (le step), `LCARS_CI_CACHE_DIR`,
# `GITHUB_REPOSITORY`, `RUNNER_TEMP`, et, de l'image, `/etc/os-release`, `/etc/apt/` et
# `/var/lib/dpkg/status`. `AMORCE_BORNE` borne chaque `apt-get` de la préparation (300 s par
# défaut, trois essais). `AMORCE_RACINE` et `BANC_MESURE_DIR` ne servent qu'au test du rail (une
# fausse image, les points de mesure hors de `/dev/shm`). Ce qu'elle POSE : les paquets, dans
# l'image ; rien sur `$GITHUB_PATH` ni `$GITHUB_ENV` (ils sont sous `/usr`). Sans
# `LCARS_CI_CACHE_DIR` utilisable, l'entrée est préparée dans le temporaire du job (le journal le
# dit) : le job reste vert, et télécharge à chaque run.
#
# CE QU'ELLE A COÛTÉ, et ce que le projet retire de son `ci.yml` : `scripts/ci/README.md`,
# section 4.12.
# >>> amorce
set -euo pipefail
# L'amorce du gabarit de CI de la fleet : sa méthode, en tête de scripts/ci/amorce.sh dans le dépôt.
FORMAT=1
R="${AMORCE_RACINE:-}"
m="${BANC_MESURE_DIR:-/dev/shm/banc-mesure}"
prepa="" etat=""

# `t rx tx w c` : l'instant (µs), les octets reçus et envoyés du job (hors `lo`), écrits et annulés
# de ce bash (ses enfants terminés compris).
compteurs() {
  local rx tx w=0 c=0 k v
  read -r rx tx < <(awk 'NR>2 { sub(/^ +/, ""); split($0, a, /[: ]+/); if (a[1] != "lo") { r += a[2]; s += a[10] } } END { print r+0, s+0 }' /proc/net/dev)
  { while read -r k v; do
    case "$k" in write_bytes:) w="$v" ;; cancelled_write_bytes:) c="$v" ;; esac
  done; } 2>/dev/null <"/proc/$$/io" || true
  echo "${EPOCHREALTIME//[.,]/} $rx $tx $w $c"
}
read -r t0 rx0 tx0 w0 c0 < <(compteurs)

fin() {
  local rc=$? t1 rx1 tx1 w1 c1 l
  [ -z "$prepa" ] || rm -rf "$prepa"
  [ -z "$etat" ] || rm -rf "$etat"
  read -r t1 rx1 tx1 w1 c1 < <(compteurs)
  l="BANC-MESURE v1 step=amorce type=run ecrits_octets=$((w1 - w0)) annules_octets=$((c1 - c0)) recus_octets=$((rx1 - rx0)) envoyes_octets=$((tx1 - tx0)) duree_ms=$(((t1 - t0) / 1000)) code_sortie=$rc"
  echo "$l"
  if [ -d "$m" ]; then
    { echo "$l" >>"$m/lignes" && echo "$((w1 - w0))" >>"$m/ecrits" && echo "$t1 $rx1 $tx1" >"$m/point"; } 2>/dev/null || true
  fi
  exit "$rc"
}
trap fin EXIT

refus() {
  echo "amorce : $*"
  exit 1
}

decl=()
read -r -d '' -a decl <<<"${AMORCE_PAQUETS:-}" || true
[ "${#decl[@]}" -gt 0 ] || refus "AMORCE_PAQUETS ne déclare aucun paquet."
for p in "${decl[@]}"; do
  [[ "$p" =~ ^[a-z0-9][a-z0-9+.-]*(:[a-z0-9]+)?(=[A-Za-z0-9.+:~-]+)?$ ]] ||
    refus "« $p » n'est pas un paquet, <nom>[:<architecture>][=<version>]."
done
[ -r "$R/etc/os-release" ] && [ -r "$R/var/lib/dpkg/status" ] ||
  refus "pas de $R/etc/os-release ou de $R/var/lib/dpkg/status lisible : ce n'est pas une image Debian ou Ubuntu."
arch=$(dpkg --print-architecture)
export DEBIAN_FRONTEND=noninteractive

# Les paquets installés dans l'image, `<nom>:<architecture> <version>`, triés.
paquets_image() {
  awk '
    function fin() { if (s ~ / installed$/ && p != "") print p ":" a, v; p = a = v = s = "" }
    /^Package:/ { p = $2 }
    /^Architecture:/ { a = $2 }
    /^Version:/ { v = $2 }
    /^Status:/ { s = $0 }
    /^$/ { fin() }
    END { fin() }' "$R/var/lib/dpkg/status" | LC_ALL=C sort
}

cle=$({
  echo "amorce format $FORMAT"
  echo "$arch"
  grep -E '^(ID|VERSION_ID|VERSION_CODENAME)=' "$R/etc/os-release" || true
  for f in "$R"/etc/apt/sources.list "$R"/etc/apt/sources.list.d/* "$R"/etc/apt/preferences "$R"/etc/apt/preferences.d/*; do
    [ -f "$f" ] || continue
    echo "== ${f#"$R"}"
    cat "$f"
  done
  echo "== paquets de l'image"
  paquets_image
  echo "== AMORCE_PAQUETS"
  printf '%s\n' "${decl[@]}" | LC_ALL=C sort -u
  echo "== AMORCE_REVISION ${AMORCE_REVISION:-}"
} | sha256sum | cut -c1-16)

r="${LCARS_CI_CACHE_DIR:-}"
if [ -n "$r" ] && [ -d "$r" ] && [ -w "$r" ] && [[ "${GITHUB_REPOSITORY:-}" == */* ]]; then
  parent="$r/$GITHUB_REPOSITORY/amorce"
else
  parent="${RUNNER_TEMP:-/tmp}/outils-sans-cache/amorce"
  echo "amorce : LCARS_CI_CACHE_DIR inutilisable : les paquets sont pris sans cache, et seront retéléchargés au prochain job."
fi
e="$parent/$cle"
echo "amorce : ${decl[*]} (révision « ${AMORCE_REVISION:-} »), image $(grep -E '^PRETTY_NAME=' "$R/etc/os-release" | cut -d= -f2- | tr -d '"') ($arch, $(paquets_image | wc -l) paquets installés) : clé $cle"

somme() {
  (
    cd "$1" || exit 1
    {
      find . -path ./.contenu -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
      find . -type l -printf '%p -> %l\n' | LC_ALL=C sort
    } | sha256sum | cut -d' ' -f1
  )
}
valide() {
  [ -f "$e/.paquets" ] && [ -f "$e/.contenu" ] && [ -d "$e/debs" ] && [ "$(cat "$e/.contenu")" = "$(somme "$e")" ]
}

etat=$(mktemp -d "${RUNNER_TEMP:-/tmp}/amorce-etat.XXXXXX")

# `apt-get -q` dans l'état privé de la résolution, borné et rejoué jusqu'à trois fois : une
# récupération bloquée au milieu des index est coupée et reprise (la règle de `recettes/apt.sh`).
o=()
apt_borne() {
  local n
  for n in 1 2 3; do
    timeout --kill-after=10 "${AMORCE_BORNE:-300}" apt-get -q "${o[@]}" "$@" && return 0
    echo "amorce : apt-get $1, essai $n : en échec ou coupé après ${AMORCE_BORNE:-300} s."
  done
  refus "apt-get $1 n'a pas abouti en trois essais : rien n'est publié."
}

# Prépare dans `$1` (un répertoire vide) l'entrée : la résolution d'apt sur les index du jour, chaque
# `.deb` vérifié contre la somme SHA256 de l'index signé.
preparer() {
  local d="$1" a="$etat/froid/archives" f n v ar s restes
  mkdir -p "$etat/froid/lists/partial" "$a/partial" "$etat/froid/cache" "$d/debs"
  o=(-o "Dir::State::Lists=$etat/froid/lists" -o "Dir::Cache=$etat/froid/cache" -o "Dir::Cache::archives=$a"
    -o "APT::Sandbox::User=root" -o "APT::Install-Recommends=false" -o "APT::Install-Suggests=false")
  echo "amorce : résolution dans un état apt privé ($etat/froid), sources de l'image."
  apt_borne update --error-on=any
  # Les `.deb` de la résolution, par leur nom dans le cache d'archives.
  apt-get -qq "${o[@]}" -y --print-uris install "${decl[@]}" | awk '{ print $2 }' >"$etat/attendus"
  apt_borne install -y --download-only "${decl[@]}"
  : >"$etat/vus"
  while read -r f; do
    [ -f "$a/$f" ] || refus "$f, dans la résolution, n'a pas été téléchargé : rien n'est publié."
    read -r n v ar < <(dpkg-deb --show --showformat='${Package} ${Version} ${Architecture}\n' "$a/$f")
    s=$(sha256sum "$a/$f" | cut -d' ' -f1)
    echo "$n $v $ar $f SHA256:$s" >>"$etat/vus"
    mv "$a/$f" "$d/debs/$f"
  done <"$etat/attendus"
  restes=$(find "$a" -maxdepth 1 -name '*.deb' -printf '%f ')
  [ -z "$restes" ] || refus "téléchargés hors de la résolution : $restes: rien n'est publié."
  # La somme que l'index signé donne de chaque version téléchargée, lue en un appel d'apt-cache.
  if [ -s "$etat/vus" ]; then
    awk '{ print $1 "=" $2 }' "$etat/vus" | xargs apt-cache "${o[@]}" show |
      awk '/^Package:/ { p = $2 } /^Version:/ { v = $2 } /^Architecture:/ { a = $2 } /^SHA256:/ { print p, v, a, $2 }' >"$etat/index"
  fi
  while read -r n v ar f s; do
    grep -qxF "$n $v $ar ${s#SHA256:}" "$etat/index" ||
      refus "$f ne porte pas la somme SHA256 que donne l'index signé de $n $v : rien n'est publié."
  done <"$etat/vus"
  LC_ALL=C sort "$etat/vus" >"$d/.paquets"
  somme "$d" >"$d/.contenu"
  echo "amorce : l'entrée fait $(du -sb "$d" | cut -f1) octets, $(wc -l <"$d/.paquets") paquet(s)."
}

if valide; then
  echo "amorce : paquets en cache, rien de téléchargé : $e"
  echo "amorce : à chaud : aucun index apt lu ni téléchargé, aucun paquet téléchargé."
else
  [ ! -e "$e" ] || refus "$e existe mais n'est pas une entrée valide (incomplète, ou modifiée depuis sa publication) : je n'y touche pas. Réglage du cache : l'effacer."
  echo "amorce : absent du cache : résolution, téléchargement, puis publication dans $e"
  mkdir -p "$parent"
  prepa=$(mktemp -d "$parent/.prepa.XXXXXX")
  preparer "$prepa"
  chmod 755 "$prepa"
  if mv -T "$prepa" "$e" 2>/dev/null; then
    prepa=""
  elif valide; then
    echo "amorce : un autre job a publié l'entrée entre-temps : la sienne est lue, la mienne jetée."
    rm -rf "$prepa"
    prepa=""
  else
    refus "publication de $e impossible."
  fi
fi

# La pose, la même à froid et à chaud : les `.deb` de l'entrée, sans source ni index.
avant=$(paquets_image)
debs=()
while read -r _ _ _ f _; do debs+=("$e/debs/$f"); done <"$e/.paquets"
if [ "${#debs[@]}" -eq 0 ]; then
  echo "amorce : l'image porte déjà tous les paquets déclarés : rien à poser."
else
  mkdir -p "$etat/pose/lists/partial" "$etat/pose/archives/partial" "$etat/pose/cache" "$etat/pose/sources.list.d"
  : >"$etat/pose/sources.list"
  apt-get -qq -y -o "Dir::State::Lists=$etat/pose/lists" -o "Dir::Cache=$etat/pose/cache" \
    -o "Dir::Cache::archives=$etat/pose/archives" -o "Dir::Etc::SourceList=$etat/pose/sources.list" \
    -o "Dir::Etc::SourceParts=$etat/pose/sources.list.d" -o "APT::Sandbox::User=root" \
    -o "APT::Install-Recommends=false" -o "APT::Install-Suggests=false" \
    -o "Acquire::http::Proxy-Auto-Detect=" -o "Acquire::http::Proxy=http://127.0.0.1:9" \
    -o "Acquire::https::Proxy=http://127.0.0.1:9" install "${debs[@]}"
fi
apres=$(paquets_image)
for p in "${decl[@]}"; do
  v=""
  [[ "$p" != *=* ]] || v="${p#*=}"
  awk -v n="${p%%=*}" -v v="$v" '
    { split($1, k, ":") }
    (k[1] == n || $1 == n) && (v == "" || $2 == v) { ok = 1 }
    END { exit !ok }' <<<"$apres" || refus "$p n'est pas installé après la pose."
done
echo "amorce : posés, $(wc -l <"$e/.paquets") paquet(s) de l'entrée ; de l'image, mis à jour (ancienne -> nouvelle) :"
while read -r n v a _ _; do
  old=$(awk -v k="$n:$a" '$1 == k { print $2 }' <<<"$avant")
  [ -z "$old" ] || [ "$old" = "$v" ] || echo "         $n:$a $old -> $v"
done <"$e/.paquets"
# <<< amorce
