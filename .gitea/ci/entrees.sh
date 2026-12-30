#!/usr/bin/env bash
# les sortes d'entrées du cache de la CI de LCARS, et leur pose dans le job — lu par prepare.sh et
# cache-plt.sh (source), après .gitea/ci/cache.sh
#
#   Chaque sorte est un couple `<sorte>_valide <entrée>` (la forme attendue ; le sceau, cache.sh le
#   vérifie) et `<sorte>_preparer <répertoire vide>` (le SEUL endroit où elle se télécharge, s'installe
#   ou se compile). `outils_du_cache` les enchaîne pour prepare.sh ; `plt_publier` sert cache-plt.sh.
#   Ce que les fonctions lisent, l'appelant le pose :
#
#     PIN PIN_SHA OTP   le pin d'Elixir (deploy/installer-constants.env)
#     OTP_COMPLET       la version complète de l'OTP d'apt (son fichier OTP_VERSION)
#     RUNTIME           runtime/ de l'arbre du job
#     RUFF_VERSION      la version de ruff du poste de développement
#     ST_VERSION ST_SOURCE ST_ARCHIVE ST_SHA
#                       l'archive linux-amd64 de la version figée de Syncthing (probe/syncthing.json)
#
#   Une préparation tourne dans la condition d'un `if` (cache_entree) : `set -e` n'y agit pas, chaque
#   geste y est donc chaîné (`&&`, `|| return 1`).
#
#   ⚠ LES CLÉS PORTENT LA RECETTE. Une entrée publiée ne change plus, et une entrée présente que la
#   validation refuse est un échec de tous les jobs jusqu'à ce qu'un humain l'efface (cache.sh). Une
#   sorte dont on change la forme attendue, le contenu ou le sceau change donc de clé — d'où le
#   suffixe `-scelle` d'Elixir et de ruff, publiés sans sceau par le hotfix de validation du
#   2026-11-25 sous les clés d'avant.

# Elixir : le zip officiel épinglé, vérifié contre sa somme, extrait une fois.
elixir_cle() { printf '%s' "${PIN}-otp${OTP}-${PIN_SHA:0:16}-scelle"; }
elixir_valide() { [[ -x "$1/bin/elixir" && -x "$1/bin/mix" && "$(cat "$1/.sha256" 2>/dev/null)" == "$PIN_SHA" ]]; }
elixir_preparer() {
  curl -fsSL --retry 3 -o "$1/elixir.zip" "https://github.com/elixir-lang/elixir/releases/download/v${PIN}/elixir-otp-${OTP}.zip" || return 1
  echo "$PIN_SHA  $1/elixir.zip" | sha256sum -c --quiet || { echo "ÉCHEC: le zip d'Elixir $PIN ne porte pas la somme épinglée" >&2; return 1; }
  unzip -q "$1/elixir.zip" -d "$1" && rm -f "$1/elixir.zip" && printf '%s\n' "$PIN_SHA" >"$1/.sha256"
}

# Hex et rebar : un MIX_HOME par Elixir et par OTP, posé par `mix local.hex` et `mix local.rebar`
# à sa préparation, puis relu par les portes (`--if-missing` : rien n'y est écrit). Les versions de
# Hex et de rebar sont celles du jour de la préparation, et le restent jusqu'au prochain Elixir ou
# OTP : avant, chaque job prenait la dernière.
mixhome_cle() { printf '%s' "elixir${PIN}-otp${OTP_COMPLET}"; }
mixhome_valide() { compgen -G "$1/archives/hex-*" >/dev/null && [[ -n "$(find "$1/elixir" -name rebar3 -type f 2>/dev/null)" ]]; }
mixhome_preparer() {
  MIX_HOME="$1" mix local.hex --force >/dev/null && MIX_HOME="$1" mix local.rebar --force >/dev/null
}

# Les dépendances hex du runtime : récupérées et compilées en `test` une fois par `mix.lock` et par
# OTP et Elixir (config/ ne configure que :lcars_fleet, aucune dépendance ne la lit à sa
# compilation). L'entrée garde `deps/` et `_build/test/lib/` des seules dépendances.
deps_cle() { { printf 'otp %s\nelixir %s\nMIX_ENV test\n' "$OTP_COMPLET" "$PIN"; cat "$RUNTIME/mix.lock"; } | sha256sum | cut -c1-16; }
deps_valide() { [[ -d "$1/deps" ]]; }
deps_preparer() {
  local hexhome l tentative=1
  hexhome="$(mktemp -d)" || return 1
  until ( cd "$RUNTIME" && MIX_ENV="test" HEX_HOME="$hexhome" HEX_HTTP_TIMEOUT="${HEX_HTTP_TIMEOUT:-120}" \
            MIX_DEPS_PATH="$1/deps" MIX_BUILD_PATH="$1/_build/test" mix deps.get --check-locked ); do
    [[ "$tentative" -lt 3 ]] || { echo "ÉCHEC: mix deps.get, $tentative tentatives" >&2; rm -rf "$hexhome"; return 1; }
    sleep "$(( tentative * 15 ))"; tentative=$(( tentative + 1 ))
  done
  ( cd "$RUNTIME" && MIX_ENV="test" HEX_HOME="$hexhome" MIX_DEPS_PATH="$1/deps" MIX_BUILD_PATH="$1/_build/test" \
      mix deps.compile ) || { rm -rf "$hexhome"; return 1; }
  rm -rf "$hexhome"
  # `mix deps.compile` pose aussi la structure de l'application du projet : l'entrée ne garde que
  # les dépendances.
  for l in "$1/_build/test/lib"/*; do
    [[ -d "$1/deps/${l##*/}" ]] || rm -rf "$l" || return 1
  done
}

# Les dépendances de l'entrée `$1`, COPIÉES dans runtime/ (deps/ et _build/test/lib/), puis vérifiées
# hors ligne : mix doit les prendre telles quelles. Copiées et non liées, parce que le compte des
# portes doit pouvoir les récupérer ou les recompiler sans écrire dans l'entrée : la sonde de
# pertinence revient à l'arbre de base par `checkout -f` en gardant runtime/deps et runtime/_build
# (ignorés par git), avec le `mix.lock` de la base, et y joue `mix deps.get` puis la compilation ; au
# travers d'un lien vers une entrée de root, ce serait un rouge étranger au code. ~36 Mo copiés :
# rien n'est retéléchargé ni recompilé.
# Pose LCARS_CI_DEPS_LIEES=1 pour les steps suivants quand mix les accepte (gates.sh lit ce fait) ;
# sinon retire ses copies, et les portes récupèrent et compilent elles-mêmes, comme avant.
deps_poser() {
  local entree="$1" d cible ok=1 copies=()
  mkdir -p "$RUNTIME/deps" "$RUNTIME/_build/test/lib"
  for d in "$entree/deps"/* "$entree/_build/test/lib"/*; do
    [[ -e "$d" ]] || continue
    cible="$RUNTIME/${d#"$entree"/}"
    if [[ -e "$cible" || -L "$cible" ]]; then
      echo "cache : $cible existe déjà : je n'y touche pas."
      ok=0
    elif cp -a "$d" "$cible"; then
      copies+=("$cible")
    else
      ok=0
    fi
  done
  if [[ "$ok" == 1 ]] &&
     ( cd "$RUNTIME" && HEX_OFFLINE=1 MIX_ENV="test" mix deps.loadpaths --no-compile >/dev/null ); then
    echo "cache : ${#copies[@]} dépendance(s) copiée(s) depuis $entree : mix les prend telles quelles."
    cache_env LCARS_CI_DEPS_LIEES 1
    cache_bilan runtime/deps "posées depuis le cache" "${#copies[@]} copie(s), acceptées hors ligne par mix"
  else
    [[ "${#copies[@]}" -eq 0 ]] || rm -rf "${copies[@]}"
    echo "cache : les dépendances de $entree ne satisfont pas runtime/mix.exs : copies retirées, les portes récupèrent et compilent elles-mêmes."
    cache_bilan runtime/deps "refusées" "les portes récupèrent et compilent elles-mêmes"
  fi
}

# Les PLT de Dialyzer (runtime/_build/plts, mix.exs `dialyzer`) : 1,5 à 3,4 min à construire, une
# fois par OTP, Elixir, `mix.lock` et `mix.exs` (qui porte `plt_add_apps`). Une entrée valide est
# LIÉE en runtime/_build/plts : Dialyzer la relit sans l'écrire (une écriture serait un refus, donc
# un rouge, jamais une entrée corrompue). Absente, Dialyzer construit les siennes dans le projet, et
# le dernier step d'un job vert (cache-plt.sh) les publie.
# (deps_cle finit sa ligne : la clé est celle du hotfix, dont l'entrée publiée reste lisible.)
plt_cle() { { deps_cle; cat "$RUNTIME/mix.exs"; } | sha256sum | cut -c1-16; }
plt_valide() { [[ -d "$1/plts" ]] && compgen -G "$1/plts/*.plt" >/dev/null; }
# La copie des PLT que ce job a construites (PLT_SOURCE), prise par plt_publier.
plt_preparer() { cp -a "$PLT_SOURCE" "$1/plts"; }

plt_poser() {
  local cle
  cle="$(plt_cle)"
  cache_parent plts || return 1
  if [[ "$CACHE_SANS" == 1 ]]; then
    [[ ! -L "$RUNTIME/_build/plts" ]] || rm -f "$RUNTIME/_build/plts"
    echo "cache : sans cache, Dialyzer construit ses PLT et rien ne les publie."
    cache_bilan plts "sans cache" "construites par Dialyzer, non publiées"
    return 0
  fi
  cache_env LCARS_CI_PLT_ENTREE "$CACHE_PARENT/$cle"
  mkdir -p "$RUNTIME/_build"
  if cache_valide plt_valide "$CACHE_PARENT/$cle" && cache_lier "$CACHE_PARENT/$cle/plts" "$RUNTIME/_build/plts"; then
    echo "cache : PLT de Dialyzer en cache, rien de reconstruit : $CACHE_PARENT/$cle"
    cache_bilan plts lu "$CACHE_PARENT/$cle"
  elif [[ -e "$CACHE_PARENT/$cle" ]] && ! cache_valide plt_valide "$CACHE_PARENT/$cle"; then
    echo "ÉCHEC: $CACHE_PARENT/$cle existe mais n'est pas une entrée valide (incomplète, ou modifiée depuis sa publication) : je n'y touche pas — l'effacer à la main, aucun job ne le fera" >&2
    cache_bilan plts refusée "$CACHE_PARENT/$cle"
    return 1
  else
    # Un lien d'un passage précédent (une autre tête, dans le même conteneur) ne vaut pas pour celle-ci.
    [[ ! -L "$RUNTIME/_build/plts" ]] || rm -f "$RUNTIME/_build/plts"
    echo "cache : PLT de Dialyzer absentes : Dialyzer les construit, la fin d'un job vert les publie dans $CACHE_PARENT/$cle"
    cache_bilan plts absentes "à construire par Dialyzer, publiées par la fin d'un job vert"
  fi
}

# Publie les PLT construites dans `$1` (runtime/_build/plts) sous l'entrée `$2` (LCARS_CI_PLT_ENTREE).
plt_publier() {
  local plts="$1" entree="$2"
  if [[ -L "$plts" ]]; then
    echo "cache : PLT lues depuis $(readlink "$plts") : rien à publier."
    return 0
  fi
  if ! compgen -G "$plts/*.plt" >/dev/null; then
    echo "cache : aucune PLT dans $plts : rien à publier."
    cache_bilan plts "non construites" "rien à publier"
    return 0
  fi
  cache_parent plts || return 1
  if [[ "$CACHE_SANS" == 1 || "${entree%/*}" != "$CACHE_PARENT" ]]; then
    echo "ÉCHEC: $entree n'est pas une entrée des PLT du cache ($CACHE_PARENT) : rien de publié" >&2
    return 1
  fi
  if cache_valide plt_valide "$entree"; then
    echo "cache : un autre job a publié les PLT entre-temps : la sienne est gardée."
    cache_bilan plts "préparé, copie jetée (un autre job a publié le premier)" "$entree"
    return 0
  fi
  PLT_SOURCE="$plts" cache_entree plts "${entree##*/}" plt_preparer plt_valide "les PLT de Dialyzer"
}

# ruff : le plancher python du shell_gate (`ruff absent` est un échec). Aucun paquet apt sur cette
# LTS : pip, dans un venv jetable, à la version du poste de développement — un plancher qui change de
# version change ce qu'il signale. Seul son binaire (autonome) est gardé.
ruff_cle() { printf '%s' "${RUFF_VERSION}-$(uname -m)-scelle"; }
ruff_valide() { [[ -x "$1/ruff" ]] && [[ "$("$1/ruff" --version 2>/dev/null)" == "ruff $RUFF_VERSION" ]]; }
ruff_preparer() {
  python3 -m venv "$1/venv" && "$1/venv/bin/pip" install -q "ruff==$RUFF_VERSION" \
    && cp "$1/venv/bin/ruff" "$1/ruff" && rm -rf "$1/venv"
}

# Syncthing : l'archive linux-amd64 de la version figée de la probe, téléchargée une fois depuis sa
# source figée, vérifiée contre sa somme figée, puis relue. Le témoin du vrai binaire la pose par
# l'installeur du harnais, qui revérifie la somme ; il ne télécharge rien.
syncthing_cle() { printf '%s' "${ST_VERSION}-linux-amd64-${ST_SHA:0:16}"; }
syncthing_valide() { [[ "$(sha256sum "$1/$ST_ARCHIVE" 2>/dev/null | cut -d' ' -f1)" == "$ST_SHA" ]]; }
syncthing_preparer() {
  curl -fsSL --retry 3 -o "$1/$ST_ARCHIVE" "${ST_SOURCE%/}/$ST_ARCHIVE" || return 1
  echo "$ST_SHA  $1/$ST_ARCHIVE" | sha256sum -c --quiet || { echo "ÉCHEC: l'archive de Syncthing $ST_VERSION ne porte pas la somme figée" >&2; return 1; }
}

# Les outils du job, du cache : Elixir, Hex et rebar, les dépendances du runtime, les PLT, ruff, et
# l'archive figée de Syncthing. Les commandes sont liées dans `$1` (/usr/local/bin), l'archive dans
# `$2` (/usr/local/share/lcars-ci/syncthing, hors de /opt : un chemin /opt est une racine du siège,
# que layout.platform_root_single_source garde) ; MIX_HOME est exporté ici et pour les steps
# suivants. Rien n'est retéléchargé, réinstallé ni recompilé de ce qu'une entrée porte déjà.
outils_du_cache() {
  local bin="$1" syncthing="$2"
  cache_entree elixir "$(elixir_cle)" elixir_preparer elixir_valide "Elixir $PIN" || return 1
  ln -sf "$ENTREE/bin/"{elixir,elixirc,mix,iex} "$bin/" || return 1

  cache_entree mix-home "$(mixhome_cle)" mixhome_preparer mixhome_valide "Hex et rebar (Elixir $PIN, OTP $OTP_COMPLET)" || return 1
  export MIX_HOME="$ENTREE"
  cache_env MIX_HOME "$MIX_HOME"

  cache_entree runtime-deps "$(deps_cle)" deps_preparer deps_valide "les dépendances de runtime/mix.lock (OTP $OTP_COMPLET, Elixir $PIN)" || return 1
  deps_poser "$ENTREE"

  plt_poser || return 1

  cache_entree ruff "$(ruff_cle)" ruff_preparer ruff_valide "ruff $RUFF_VERSION" || return 1
  ln -sf "$ENTREE/ruff" "$bin/ruff"

  cache_entree syncthing "$(syncthing_cle)" syncthing_preparer syncthing_valide "Syncthing $ST_VERSION (linux-amd64, $ST_ARCHIVE)" || return 1
  mkdir -p "$(dirname "$syncthing")" && cache_lier "$ENTREE" "$syncthing"
}
