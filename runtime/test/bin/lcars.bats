#!/usr/bin/env bats
# bats tests for `lcars forge` (pool) + the fail-closed paths of `lcars publish run` and the doctors
#
# Auth is the forge CLI (gh/glab), so a forge carries NO token — the pool is host+owner and the
# credential lives in the CLI's own store. Since 2026-10-04 the CLI is REQUIRED: it carries the push
# credential and the public identity (`publish link`, lcars_publish_link.bats); the old "Tier 2" (a
# helper wired by hand, a PR opened by hand) is gone. Covered here: the guards that fire BEFORE any
# fetch/push — pool validation, a publication that needs a binding — and the doctors. The
# publication itself is witnessed in lcars_publish_run.bats. HOME is redirected to a tmp so
# ~/.lcars/{forges,publish} is controlled; gh/glab are stubbed.

setup() {
  # ⚠ L'ENVIRONNEMENT DE LA MACHINE N'A PAS SON MOT A DIRE ICI. Ces temoins mesurent une ABSENCE de
  # forge ; si la variable existe deja dans l'environnement, ils mesurent la machine et passent au
  # rouge sans que rien ne soit casse. Mesure du 2026-08-18 : `provision --env` exporte
  # `FORGE_BASE_URL` (set -a) pour tout le run, gate compris — quatre temoins rouges sur une
  # installation parfaitement saine, et verts joues a la main.
  unset FORGE_BASE_URL FORGE_PUBLIC_URL FORGE_TOKEN_FILE FORGE_ADMIN_TOKEN
  SCRIPT="$BATS_TEST_DIRNAME/../../bin/lcars"
  TMP="$(mktemp -d)"
  export HOME="$TMP"                       # -> ~/.lcars resolves under TMP
  BIN="$TMP/bin"; mkdir -p "$BIN"

  # gh/glab stubs: `auth status` succeeds unless STUB_AUTHED=0 (the CLI-auth precondition probe).
  for cli in gh glab; do
    cat > "$BIN/$cli" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "auth" && "$2" == "status" ]]; then
  [[ "${STUB_AUTHED:-1}" == "1" ]] && exit 0 || exit 1
fi
exit 0
STUB
    chmod +x "$BIN/$cli"
  done

  # git stub: `ls-remote` succeeds iff STUB_BASE_PRESENT=1 (the publish-status base-populated probe).
  # No other test invokes git (publish run refuses before any fetch).
  cat > "$BIN/git" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "ls-remote" ]]; then
  [[ "${STUB_BASE_PRESENT:-1}" == "1" ]] && exit 0 || exit 2
fi
exit 0
STUB
  chmod +x "$BIN/git"
  export PATH="$BIN:$PATH"
}

teardown() { rm -rf "$TMP"; }

@test "forge add: missing flags -> exit 1 (usage)" {
  run "$SCRIPT" forge add mine --host github
  [ "$status" -eq 1 ]
  [[ "$output" == *"usage"* ]]
}

@test "forge add: unknown host -> exit 1" {
  run "$SCRIPT" forge add mine --host bitbucket --owner alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"--host inconnu"* ]]
}

@test "forge add: name with a slash -> exit 1 (no path traversal)" {
  run "$SCRIPT" forge add "../evil" --host github --owner alice
  [ "$status" -eq 1 ]
  [[ "$output" == *"nom invalide"* ]]
}

@test "forge add then list: round-trip (no token, auth is the CLI)" {
  run "$SCRIPT" forge add mine --host gitlab --owner alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"enregistree"* ]]
  [[ "$output" == *"glab auth login"* ]]
  run "$SCRIPT" forge list
  [ "$status" -eq 0 ]
  [[ "$output" == *"mine"* ]]
  [[ "$output" == *"gitlab"* ]]
}

@test "publish run: no repo -> exit 1 (usage)" {
  run "$SCRIPT" publish run
  [ "$status" -eq 1 ]
  [[ "$output" == *"usage"* ]]
}

@test "publish run: repo without slash -> exit 1" {
  run "$SCRIPT" publish run notaslug
  [ "$status" -eq 1 ]
  [[ "$output" == *"n'est pas un owner/nom"* ]]
}

@test "publish run: project not linked -> exit 1, and the gesture that links it is named" {
  run "$SCRIPT" publish run fleet/demo
  [ "$status" -eq 1 ]
  [[ "$output" == *"n'est pas lie"* ]]
  [[ "$output" == *"publish link fleet/demo"* ]]
}

@test "publish run: a binding that does not say where it publishes -> exit 1, the gesture that remakes it" {
  mkdir -p "$HOME/.lcars/publish"
  printf '{"host":"github","dest_host":"github.com","base":"main","publish_name":"Alice","publish_email":"alice@example.org"}' \
    > "$HOME/.lcars/publish/fleet__demo.json"
  run "$SCRIPT" publish run fleet/demo
  [ "$status" -eq 1 ]
  [[ "$output" == *"ne declare pas « dest_repo »"*"--remplacer"* ]]
}

# --- doctors: forge status + publish status (Lot 3b) -------------------------------------------------

@test "forge status: authenticated forge -> [ok]" {
  "$SCRIPT" forge add mine --host github --owner alice >/dev/null
  run "$SCRIPT" forge status
  [ "$status" -eq 0 ]
  [[ "$output" == *"[ok]"* ]]
  [[ "$output" == *"mine"* ]]
}

@test "forge status: not authenticated -> [!!] (auth login)" {
  "$SCRIPT" forge add mine --host github --owner alice >/dev/null
  STUB_AUTHED=0 run "$SCRIPT" forge status
  [ "$status" -eq 0 ]
  [[ "$output" == *"[!!]"* ]]
  [[ "$output" == *"auth login"* ]]
}

@test "publish status: unbound project -> calm (non lie, option), no nag" {
  run "$SCRIPT" publish status fleet/demo
  [ "$status" -eq 0 ]
  [[ "$output" == *"non lie (option)"* ]]
  [[ "$output" != *"[!!]"* ]]
}

@test "publish status: linked + authed + base present -> readiness all [ok]" {
  mkdir -p "$HOME/.lcars/publish"
  cat > "$HOME/.lcars/publish/fleet__demo.json" <<'J'
{"host":"github","dest_host":"github.com","dest_repo":"alice/Demo","base":"main","publish_name":"Alice","publish_email":"1+alice@users.noreply.github.com"}
J
  STUB_BASE_PRESENT=1 run "$SCRIPT" publish status fleet/demo
  [ "$status" -eq 0 ]
  [[ "$output" == *"lie a github.com/alice/Demo"* ]]
  [[ "$output" == *"[ok] gh authentifie"* ]]
  [[ "$output" == *"base « main » presente"* ]]
  [[ "$output" != *"[!!]"* ]]
}

@test "publish status: base absent — the two gestures, populate an empty repo or re-read the base" {
  mkdir -p "$HOME/.lcars/publish"
  printf '{"host":"github","dest_host":"github.com","dest_repo":"alice/Demo","base":"main","publish_name":"A","publish_email":"1+a@users.noreply.github.com"}' \
    > "$HOME/.lcars/publish/fleet__demo.json"
  STUB_BASE_PRESENT=0 run "$SCRIPT" publish status fleet/demo
  [ "$status" -eq 0 ]
  [[ "$output" == *"[!!] base « main » absente"*"publish run fleet/demo » la peuple"*"publish link fleet/demo » relit sa base"* ]]
}

@test "publish status: a binding WITHOUT public identity is not ready — said, with the gesture" {
  mkdir -p "$HOME/.lcars/publish"
  printf '{"host":"github","dest_host":"github.com","dest_repo":"alice/Demo","base":"main"}' \
    > "$HOME/.lcars/publish/fleet__demo.json"
  STUB_BASE_PRESENT=1 run "$SCRIPT" publish status fleet/demo
  [ "$status" -eq 0 ]
  [[ "$output" == *"[!!] la liaison ne porte pas d'identite publique"*"publish link fleet/demo"* ]]
}

# ⚠ L'AIDE DE CE CLI EST UN HEREDOC NON PROTÉGÉ (`cat >&2 <<EOF`), parce qu'elle interpole `$PROG`.
# Un accent grave non échappé y ouvre une SUBSTITUTION DE COMMANDE : le shell exécute ce qu'il y a
# entre les deux et met sa sortie — vide — à la place. L'aide perd alors le fragment, et rien ne le
# dit : elle s'imprime, elle a l'air normale, il manque juste un bout de phrase.
#
# Mesuré le 2026-09-17 : « sont declares (`Fleet.Layout.system_project/0`, le catalogue embarque) »
# s'imprimait « sont declares (, le catalogue embarque) ». Le plancher shellcheck n'attrape que le
# cas où le fragment contient aussi un `<` (qu'il lit comme une redirection) ; celui-là passait.
@test "aide : aucun accent grave non echappe dans le heredoc — sinon l'aide mange son propre texte" {
  local corps
  corps="$(awk '/^usage\(\) \{$/,/^EOF$/' "$SCRIPT")"
  [ -n "$corps" ]

  # un accent grave ECHAPPE (\`) est le seul admis ; tout autre ouvre une substitution
  local fautifs
  fautifs="$(grep -n '`' <<<"$corps" | grep -v '\\`' || true)"
  [ -z "$fautifs" ] || { echo "accents graves non echappes dans l'aide :"; echo "$fautifs"; return 1; }
}

@test "aide : chaque fragment entre accents graves SURVIT a l'impression — la mesure, pas la relecture" {
  local rendu; rendu="$(bash "$SCRIPT" --help 2>&1)"
  [ -n "$rendu" ]

  # l'instrument : ce que la source annonce, et ce que l'aide imprime vraiment
  local frag n=0
  while IFS= read -r frag; do
    n=$((n + 1))
    [[ "$rendu" == *"$frag"* ]] \
      || { echo "l'aide n'imprime pas « $frag » — un heredoc l'a substitue"; return 1; }
  done < <(awk '/^usage\(\) \{$/,/^EOF$/' "$SCRIPT" | grep -o '\\`[^`]*\\`' | sed 's/\\`//g')

  [ "$n" -ge 4 ] || { echo "instrument casse : $n fragment(s) trouve(s), au moins 4 attendus"; return 1; }
}

# ⚠ UN REPERTOIRE COURANT ILLISIBLE FAIT MOURIR LE BEAM, ET SA PLAINTE NE PARLE DE RIEN. Mesure du
# 2026-09-18 sur le banc 2004 : `lcars` lance depuis le home d'un AUTRE compte rend un « Kernel pid
# terminated (logger) » avec une pile `code_server`, puis ecrit un crash dump. Le meme geste dans un
# dossier lisible marche. Le refus nomme le dossier, le compte, et le geste qui repare.
@test "un repertoire courant ILLISIBLE est un refus NOMME, avant tout — pas un crash du BEAM" {
  [ "$(id -u)" -ne 0 ] || skip "a jouer sans privilege : root lit un repertoire en 000"
  local mur="$TMP/mur"
  mkdir -p "$mur"

  # ⚠ ON N'ENTRE PAS DANS UN DOSSIER A 000 : le cas REEL est un dossier qu'on habite et dont les
  # droits tombent — ce qui arrive des qu'un process garde le cwd d'un autre compte (`runuser`).
  run bash -c "cd '$mur' && chmod 000 '$mur' && '$SCRIPT' help"
  chmod 755 "$mur"

  [ "$status" -eq 1 ] || { echo "$output"; return 1; }
  [[ "$output" == *"n'est pas lisible par"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"cd ~"* ]]
  # ce que le crash rendait, et qu'on ne veut plus voir
  [[ "$output" != *"Kernel pid terminated"* ]]
}

@test "un repertoire courant LISIBLE ne refuse rien — le garde n'est pas un blocage permanent" {
  run bash -c "cd '$TMP' && '$SCRIPT' help"
  [[ "$output" != *"n'est pas lisible"* ]] || { echo "$output"; return 1; }
}

# ⚠ LA LISTE DES PORTES OUTIL S'ECRIVAIT TROIS FOIS : l'aide, le refus d'une porte inconnue, et le
# `case` qui dispatche. L'aide a vieilli sans bruit — elle ignorait `system-project` depuis
# `3420d477` et `ops-repo` depuis `c6e48370`, lues par-dessus l'epaule d'un operateur sur le banc
# 2005 le 2026-09-19. MUR 22 ne tient que les verbes de PREMIER niveau ; rien ne tenait ceux-ci.
_portes_declarees() {
  sed -n 's/^TOOL_PORTES="\(.*\)"$/\1/p' "$SCRIPT" | tr '|' '\n' | awk '{print $1}' | sort -u
}

# Les etiquettes du `case` de cmd_tool, `a|b)` compris, `*)` exclu.
_portes_dispatchees() {
  awk '/^cmd_tool\(\) \{/{on=1} on && /^\}/{exit} on' "$SCRIPT" \
    | sed -n 's/^    \([a-z0-9|_-]*\))$/\1/p' | tr '|' '\n' | sort -u
}

@test "MUR: les portes DECLAREES sont exactement celles que cmd_tool dispatche" {
  local d p
  d="$(_portes_declarees)"; p="$(_portes_dispatchees)"
  [ -n "$d" ] || { echo "TOOL_PORTES ne se lit plus dans $SCRIPT — l'instrument ne mesure rien" >&2; return 1; }
  [ "$(printf '%s\n' "$d" | wc -l)" -ge 4 ] || { echo "seulement $(printf '%s\n' "$d" | wc -l) porte(s) declaree(s) : la forme a change" >&2; return 1; }
  [ "$d" = "$p" ] || {
    echo "declarees : $(echo "$d" | tr '\n' ' ')" >&2
    echo "dispatchees: $(echo "$p" | tr '\n' ' ')" >&2
    echo "→ une porte nommee d'un seul cote est une porte que l'aide promet et que le script refuse," >&2
    echo "  ou l'inverse : un operateur la cherche et ne la trouve pas." >&2
    return 1
  }
}

@test "MUR: l'aide ET le refus nomment la meme liste, parce qu'ils la LISENT au meme endroit" {
  run bash -c "cd '$TMP' && '$SCRIPT' help"
  local aide="$output"
  run bash -c "cd '$TMP' && '$SCRIPT' tool porte-qui-nexiste-pas"
  local refus="$output"

  local porte
  while read -r porte; do
    [[ "$aide"  == *"$porte"* ]] || { echo "l'aide ne nomme pas « $porte »" >&2; return 1; }
    [[ "$refus" == *"$porte"* ]] || { echo "le refus ne nomme pas « $porte »" >&2; return 1; }
  done < <(_portes_declarees)
}

# Un service systemd sans `User=` n'a pas de HOME : le convergeur des humains y demande les roles, et
# une CLI morte au chargement lui faisait lire « aucun role » — tout nom reserve, aucun humain cree.
_release_factice() {
  RELEASE="$TMP/rel/lcars_fleet"; mkdir -p "$RELEASE"
  printf '#!/usr/bin/env bash\necho "system_architect"\necho "fleet_engineer"\n' > "$RELEASE/lcars_fleet"
  chmod +x "$RELEASE/lcars_fleet"
  export LCARS_FLEET_BIN="$RELEASE/lcars_fleet"
}

@test "sans HOME, les portes tool repondent — elles lancent le release sous HOME=/tmp" {
  _release_factice
  cd "$TMP"
  run env -u HOME bash "$SCRIPT" tool roles
  [ "$status" -eq 0 ]
  [[ "$output" == *system_architect* && "$output" == *fleet_engineer* ]]
}

# La porte du scan de secrets : l'expression evaluee est une CONSTANTE, les parametres voyagent dans
# l'environnement. Un chemin nomme par un pod, interpole dans l'expression, serait du code evalue ici.
@test "tool secret-scan : expression CONSTANTE, parametres par l'environnement, jamais dans le code" {
  RELEASE="$TMP/rel/lcars_fleet"; mkdir -p "$RELEASE"
  printf '#!/usr/bin/env bash\nprintf "ARGS=%%s\\n" "$*"; printf "TO=%%s\\n" "$LCARS_SCAN_TO"\n' > "$RELEASE/lcars_fleet"
  chmod +x "$RELEASE/lcars_fleet"
  export LCARS_FLEET_BIN="$RELEASE/lcars_fleet"
  cd "$TMP"
  run env LCARS_SCAN_TO='x");System.halt(9);("' bash "$SCRIPT" tool secret-scan
  [ "$status" -eq 0 ]
  [[ "$output" == *"ARGS=eval Fleet.Application.SecretScan.eval_main()"* ]]
  [[ "$output" == *'TO=x");System.halt(9);("'* ]]
}

# ⚠ B-05 (banc 2001) : `_cwd_lisible` juge le repertoire courant pour l'APPELANT ; sous root, la porte
# descend en `nobody` et le BEAM meurt dans un home 0750 que root lisait. Aucune porte n'a besoin du
# repertoire courant : le release part de `/`. Le geste root/nobody ne se joue pas sans privilege ;
# le `cd /` est commun aux deux branches, c'est lui que ce temoin tient.
_release_qui_dit_ou() {
  RELEASE="$TMP/rel/lcars_fleet"; mkdir -p "$RELEASE"
  cat > "$RELEASE/lcars_fleet" <<'SH'
#!/usr/bin/env bash
printf 'PWD=%s\n' "$(pwd -P)"; printf 'ARGS=%s\n' "$*"; printf 'ARG=%s\n' "${LCARS_TOOL_ARG-<absent>}"
printf 'SCAN=%s\n' "$LCARS_SCAN_GIT_DIR"; printf 'FACTS=%s\n' "$LCARS_FACTS_FILE"
SH
  chmod +x "$RELEASE/lcars_fleet"
}

@test "B-05 : une porte tool lance le release depuis / — jamais depuis le repertoire de l'appelant" {
  _release_qui_dit_ou
  export LCARS_FLEET_BIN="$RELEASE/lcars_fleet"
  cd "$TMP"
  run bash "$SCRIPT" tool roles
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"PWD=/"$'\n'* ]] || { echo "$output"; return 1; }
}

@test "B-05 : un chemin RELATIF donne a une porte est rendu absolu avant de quitter le repertoire" {
  _release_qui_dit_ou
  mkdir -p "$TMP/cat" "$TMP/depot"
  cd "$TMP"
  local ici; ici="$(pwd -P)"
  # le release lui-meme nomme en relatif
  export LCARS_FLEET_BIN="rel/lcars_fleet/lcars_fleet"

  run bash "$SCRIPT" tool verify cat
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"ARG=$ici/cat"* ]] || { echo "$output"; return 1; }

  run bash "$SCRIPT" tool roles cat
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"ARG=$ici/cat"* ]] || { echo "$output"; return 1; }

  # un VRAI fichier de faits sous un chemin relatif : la CLI le charge avant toute porte
  mkdir -p "$TMP/etc"; cp "$BATS_TEST_DIRNAME/../../etc/facts.env" "$TMP/etc/facts.env"
  run env LCARS_SCAN_GIT_DIR=depot LCARS_FACTS_FILE=etc/facts.env \
    bash "$SCRIPT" tool secret-scan
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"SCAN=$ici/depot"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"FACTS=$ici/etc/facts.env"* ]] || { echo "$output"; return 1; }

  # un chemin deja absolu passe tel quel
  run bash "$SCRIPT" tool verify /chemin/absolu
  [[ "$output" == *"ARG=/chemin/absolu"* ]] || { echo "$output"; return 1; }

  # une variable que le shell tient pour lui n'est pas imposee a la release : `facts.sh` pose
  # LCARS_FACTS_FILE sans l'exporter, et la release ne la voit pas
  run env -u LCARS_FACTS_FILE bash "$SCRIPT" tool roles
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "${lines[-1]}" = "FACTS=" ] || { echo "$output"; return 1; }

  # sans argument, `tool verify` le dit UNE fois
  run bash "$SCRIPT" tool verify
  [ "$status" -ne 0 ]
  [[ "$output" == *"chemin de racine catalogue requis"* ]]
  [ "$(grep -c "chemin de racine catalogue requis" <<<"$output")" -eq 1 ] || { echo "$output"; return 1; }
}

# ⚠ L'EXPRESSION EVALUEE EST UNE CONSTANTE : un chemin ou un nom interpole dans `eval_main("…")`
# serait du code — un dossier nomme `x"#{…}` suffisait, et sous root il s'executait en nobody:fleet.
@test "une porte tool n'evalue jamais un argument : il voyage dans LCARS_TOOL_ARG, jamais herite" {
  _release_qui_dit_ou
  export LCARS_FLEET_BIN="$RELEASE/lcars_fleet"
  local piege="$TMP/x\"#{System.halt(9)}"
  mkdir -p "$piege/cat"
  cd "$piege"

  run bash "$SCRIPT" tool verify cat
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *'ARGS=eval Fleet.Application.CatalogueVerify.eval_main(System.fetch_env!("LCARS_TOOL_ARG"))'* ]] \
    || { echo "$output"; return 1; }
  [[ "$output" == *"ARG=$(pwd -P)/cat"* ]]

  run bash "$SCRIPT" tool roles-tfvars cat
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *'ARGS=eval Fleet.Roster.eval_tfvars(case System.get_env("LCARS_TOOL_ARG", "") do "" -> Fleet.Catalogue.root(); r -> r end)'* ]] \
    || { echo "$output"; return 1; }

  run bash "$SCRIPT" tool roles cat
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *'ARGS=eval Fleet.Roster.eval_main(case System.get_env("LCARS_TOOL_ARG", "") do "" -> Fleet.Catalogue.root(); r -> r end)'* ]] \
    || { echo "$output"; return 1; }

  run bash "$SCRIPT" tool catalogue-source 'nom"#{x}'
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *'ARGS=eval Fleet.Application.CatalogueLifecycle.eval_source(System.fetch_env!("LCARS_TOOL_ARG"))'* ]] \
    || { echo "$output"; return 1; }
  [[ "$output" == *'ARG=nom"#{x}'* ]]

  # sans argument, `roles` lit la racine du release : une valeur HERITEE ne passe pas
  cd "$TMP"
  run env LCARS_TOOL_ARG=/ailleurs bash "$SCRIPT" tool roles
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"ARG="$'\n'* ]] || { echo "$output"; return 1; }
}

@test "sans HOME, un verbe qui lit ~/.lcars refuse en NOMMANT le HOME — pas un « unbound variable »" {
  cd "$TMP"
  run env -u HOME bash "$SCRIPT" list
  [ "$status" -eq 1 ]
  [[ "$output" == *"HOME absent"* ]]
  [[ "$output" != *unbound* ]]
}

@test "sans HOME, l'aide s'imprime — elle ne lit rien de l'humain" {
  cd "$TMP"
  run env -u HOME bash "$SCRIPT" help
  [ "$status" -eq 0 ]
  [[ "$output" == *"LCARS_API_SOCK=~/.lcars/run/api.sock"* ]]
}

# --- lcars glab : la CLI GitLab de l'humain, comme lcars gh ---

@test "glab: its arguments reach the human's glab, words kept, exit code kept" {
  cat > "$BIN/glab" <<'STUB'
#!/usr/bin/env bash
printf '[%s]' "$@"; echo
exit 7
STUB
  run "$SCRIPT" glab api "projects/a b" --hostname gitlab.ostserver.fr
  [ "$status" -eq 7 ]
  [ "$output" = "[api][projects/a b][--hostname][gitlab.ostserver.fr]" ]
}

@test "gh: its arguments reach the human's gh, as glab's do" {
  cat > "$BIN/gh" <<'STUB'
#!/usr/bin/env bash
printf '[%s]' "$@"; echo
STUB
  run "$SCRIPT" gh repo view "a b"
  [ "$status" -eq 0 ]
  [ "$output" = "[repo][view][a b]" ]
}

@test "glab: absent from the machine, said" {
  rm -f "$BIN/glab"
  mkdir "$TMP/seul"
  for t in bash dirname basename readlink; do
    ln -s "$(command -v "$t")" "$TMP/seul/$t"
  done
  run env PATH="$TMP/seul" "$BASH" "$SCRIPT" glab mr list
  [ "$status" -eq 1 ]
  [[ "$output" == *"glab: la CLI GitLab n'est pas installee"* ]]
}

@test "help names glab" {
  run "$SCRIPT" help
  [ "$status" -eq 0 ]
  [[ "$output" == *"glab <args"* ]]
}

# ─── LES BACS A SABLE DE LA PORTE DU PROJET DU SYSTEME ─────────────────────────────────────────
#
# L'adoption lit la face atelier (`face_git.sh`) et en publie l'histoire (`untrusted_upload_pack.sh`).
# Sur un poste, ces scripts vivent dans le `bin/` du prefixe installe, a cote de la CLI, et rien sous
# `/usr/local/bin`, le defaut de la release : sans leur chemin, la face atelier se lisait « hors de sa
# branche ». La release les lit en mode outil (`config/runtime.exs`, tenu par adopt_test.exs).
_release_qui_dit_ses_bacs() {
  RELEASE="$TMP/rel/lcars_fleet"; mkdir -p "$RELEASE"
  cat > "$RELEASE/lcars_fleet" <<'SH'
#!/usr/bin/env bash
printf 'ARGS=%s\n' "$*"; printf 'TOOL=%s\n' "${LCARS_TOOL_EVAL-<absent>}"
printf 'FACE=%s\n' "${LCARS_FACE_GIT_PATH-<absent>}"
printf 'PACK=%s\n' "${LCARS_UNTRUSTED_UPLOAD_PACK_PATH-<absent>}"
SH
  chmod +x "$RELEASE/lcars_fleet"
  export LCARS_FLEET_BIN="$RELEASE/lcars_fleet"
}

@test "project adopt-system : la release recoit les bacs a sable du bin/ ou la CLI est installee, en mode outil" {
  _release_qui_dit_ses_bacs
  # un poste : la CLI dans le bin/ du prefixe, atteinte par un lien du PATH
  local prefixe="$TMP/opt/lcars/runtime/bin" liens="$TMP/usr/local/bin"
  mkdir -p "$prefixe" "$liens"
  cp "$SCRIPT" "$prefixe/lcars"
  ln -s "$prefixe/lcars" "$liens/lcars"
  local bin; bin="$(readlink -f "$prefixe")"
  cd "$TMP"

  run env -u LCARS_FACE_GIT_PATH -u LCARS_UNTRUSTED_UPLOAD_PACK_PATH \
    LCARS_FACTS_SH="$BATS_TEST_DIRNAME/../../services/lib/facts.sh" \
    bash "$liens/lcars" project adopt-system
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"ARGS=eval Fleet.Project.Onboard.SystemProject.eval_adopt()"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"TOOL=1"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"FACE=$bin/face_git.sh"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"PACK=$bin/untrusted_upload_pack.sh"* ]] || { echo "$output"; return 1; }
}

@test "project adopt-system : un chemin pose par l'operateur gagne, comme pour bin/fleet" {
  _release_qui_dit_ses_bacs
  cd "$TMP"
  run env LCARS_FACE_GIT_PATH=/ailleurs/face_git.sh \
    LCARS_UNTRUSTED_UPLOAD_PACK_PATH=/ailleurs/untrusted_upload_pack.sh \
    bash "$SCRIPT" project adopt-system --check
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"FACE=/ailleurs/face_git.sh"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"PACK=/ailleurs/untrusted_upload_pack.sh"* ]] || { echo "$output"; return 1; }
}

# Deux lanceurs, un meme fait : `bin/fleet` les exporte a la fleet, `bin/lcars` a la porte. S'ils
# divergeaient, la fleet et l'installeur liraient la face atelier par deux scripts differents. Joue
# comme sur un poste : les deux lanceurs dans le bin/ du prefixe, atteints par leurs liens du PATH.
@test "project adopt-system : les chemins des bacs a sable sont ceux que bin/fleet exporte" {
  _release_qui_dit_ses_bacs
  local prefixe="$TMP/opt/lcars/runtime/bin" liens="$TMP/usr/local/bin" lib="$BATS_TEST_DIRNAME/../../services/lib"
  mkdir -p "$prefixe" "$liens"
  cp "$SCRIPT" "$prefixe/lcars"
  cp "$BATS_TEST_DIRNAME/../../bin/fleet" "$prefixe/fleet"
  ln -s "$prefixe/lcars" "$liens/lcars"
  ln -s "$prefixe/fleet" "$liens/fleet"
  local bin; bin="$(readlink -f "$prefixe")"
  cd "$TMP"

  # `$0` est le lien du PATH, comme quand l'humain tape « fleet » : c'est de lui que bin/fleet tire
  # son repertoire, et il differe du fichier source, donc le dispatcher ne tourne pas
  run env -u LCARS_FACE_GIT_PATH -u LCARS_UNTRUSTED_UPLOAD_PACK_PATH \
    LCARS_UID_BOUNDS_SH="$lib/uid-bounds.sh" LCARS_SERVICES_ENV="$TMP/absent.env" \
    FORGE_BASE_URL=http://forge.test bash -c \
    "source '$prefixe/fleet'; setup_env; printf 'FACE=%s\nPACK=%s\n' \"\$LCARS_FACE_GIT_PATH\" \"\$LCARS_UNTRUSTED_UPLOAD_PACK_PATH\"" \
    "$liens/fleet"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local face_fleet pack_fleet
  face_fleet="$(grep '^FACE=' <<<"$output")"
  pack_fleet="$(grep '^PACK=' <<<"$output")"
  [ "$face_fleet" = "FACE=$bin/face_git.sh" ] || { echo "$output"; return 1; }
  [ "$pack_fleet" = "PACK=$bin/untrusted_upload_pack.sh" ] || { echo "$output"; return 1; }

  run env -u LCARS_FACE_GIT_PATH -u LCARS_UNTRUSTED_UPLOAD_PACK_PATH \
    LCARS_FACTS_SH="$lib/facts.sh" bash "$liens/lcars" project adopt-system
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep '^FACE=' <<<"$output")" = "$face_fleet" ] || { echo "fleet: $face_fleet"; echo "$output"; return 1; }
  [ "$(grep '^PACK=' <<<"$output")" = "$pack_fleet" ] || { echo "fleet: $pack_fleet"; echo "$output"; return 1; }
}
