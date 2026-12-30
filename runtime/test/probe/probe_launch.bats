#!/usr/bin/env bats
# témoins de probe/bin/probe_launch.sh — l'agent d'une probe lancé par le vrai claude_launch.sh
#
# Chaque témoin pose l'agent par le vrai probe_pose.sh sous une racine factice (support/probe_decor),
# puis joue le lanceur sous un vrai tmux, avec un faux `claude` qui écrit son argv. Ce qui reste hors
# d'atteinte d'un témoin — le vendor qui joue les hooks, systemd qui compte les morts, la messagerie —
# est le protocole sur machine réelle de probe/protocole.md.

load ../support/refute
load ../support/probe_decor

setup() {
  probe_decor
}

teardown() {
  probe_teardown
}

UUID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

# ─── le profil, donné au vrai claude_launch.sh ─────────────────────────────────────────────────────

@test "profil : append sur ~/.lcars/system-prompt.md, bypass, ni --model ni --effort ni --system-prompt-file, label probe-<nom>" {
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  [ -s "$FAKE_ARGV" ]
  argv_pair --append-system-prompt-file "$HOME/.lcars/system-prompt.md"
  argv_pair --permission-mode bypassPermissions
  argv_pair --remote-control probe-essai
  refute grep -qxE -- '--model|--effort|--system-prompt-file' "$FAKE_ARGV"
}

@test "profil : aucun outil fleet — --allowedTools porte les outils de la probe que le profil déclare, et eux seuls ; --disallowedTools vide" {
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  [ -s "$FAKE_ARGV" ]
  refute grep -q 'mcp__fleet__' "$FAKE_ARGV"
  [ "$(grep -cx -- '--allowedTools' "$FAKE_ARGV")" -eq 1 ]
  [ "$(argv_value --allowedTools)" = "$(jq -r '.spec.scope.allowedTools | join(",")' "$PROBE_REPO/probe/agent/cap-profile.json")" ]
  [ "$(argv_value --allowedTools)" = "mcp__probe__lire_depot,mcp__probe__forge_joignable,mcp__probe__mesure,mcp__probe__environnement" ]
  argv_pair --disallowedTools ""
}

@test "outils : la configuration MCP posée est donnée au vendor, seule (--strict-mcp-config), et son pont est joignable par le lien" {
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  argv_pair --mcp-config "$HOME/.mcp-fleet.json"
  grep -qx -- '--strict-mcp-config' "$FAKE_ARGV"
  cmp "$PROBE_REPO/probe/agent/mcp-fleet.json" "$HOME/.mcp-fleet.json"
  [ "$(jq -r '.mcpServers | keys | join(",")' "$HOME/.mcp-fleet.json")" = probe ]
  # le lien que la commande de la configuration lance, vers le superviseur du checkout
  [ -L "$HOME/.lcars/superviseur.py" ]
  [ "$(readlink "$HOME/.lcars/superviseur.py")" = "$PROBE_REPO/probe/superviseur/superviseur.py" ]
  jq -r '.mcpServers.probe.args[-1]' "$HOME/.mcp-fleet.json" | grep -qF '"$HOME/.lcars/superviseur.py" outils'
}

@test "secours : le geste de secours de Syncthing est joignable par le lien que les prompts nomment" {
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  [ -L "$HOME/.lcars/probe_syncthing.py" ]
  [ "$(readlink "$HOME/.lcars/probe_syncthing.py")" = "$PROBE_REPO/probe/bin/probe_syncthing.py" ]
  for p in "$PROBE_REPO"/probe/agent/system-prompt*.md; do
    grep -qF 'python3 ~/.lcars/probe_syncthing.py secours etat' "$p"
  done
}

@test "profil : les réglages sont ceux de ~/.lcars/settings.json, chargés par --settings" {
  run "$PROBE_LAUNCH" essai
  argv_pair --settings "$HOME/.lcars/settings.json"
  argv_pair --setting-sources project,local
}

@test "répertoire d'exécution : créé en 0700, la socket tmux de l'agent y vit" {
  rm -rf "$HOME/.lcars/run"
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  [ "$(stat -c %a "$HOME/.lcars/run")" = 700 ]
  [ "${SOCK%/*}" = "$HOME/.lcars/run" ]
}

# ⚖ capitaine, 2026-11-29 : ni consigne « Bash d'abord » (CLAUDE_CODE_THRIFTY_SONIC=0), ni session en
# arrière-plan (CLAUDE_CODE_DISABLE_AGENT_VIEW=1) dans aucune session que LCARS lance, à valeur fixe.
@test "vendor : claude voit CLAUDE_CODE_THRIFTY_SONIC=0 et CLAUDE_CODE_DISABLE_AGENT_VIEW=1, quel que soit l'environnement de qui le lance" {
  CLAUDE_CODE_THRIFTY_SONIC=1 CLAUDE_CODE_DISABLE_AGENT_VIEW=0 run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  [ -s "$FAKE_ENV" ]
  [ "$(grep -m1 '^CLAUDE_CODE_THRIFTY_SONIC=' "$FAKE_ENV")" = CLAUDE_CODE_THRIFTY_SONIC=0 ]
  [ "$(grep -m1 '^CLAUDE_CODE_DISABLE_AGENT_VIEW=' "$FAKE_ENV")" = CLAUDE_CODE_DISABLE_AGENT_VIEW=1 ]
}

# ─── le holder suit la session ─────────────────────────────────────────────────────────────────────

@test "holder : claude tué, le holder sort en erreur (3) en moins de 5 s" {
  export FAKE_HOLD=1
  "$PROBE_LAUNCH" essai >"$BATS_TEST_TMPDIR/launch.log" 2>&1 3>&- &
  hpid=$!
  wait_for 10 test -s "$FAKE_PID"
  kill "$(cat "$FAKE_PID")"
  debut=$(date +%s%N)
  wait_for 5 eval '! kill -0 '"$hpid"' 2>/dev/null'
  duree_ms=$(( ($(date +%s%N) - debut) / 1000000 ))
  rc=0; wait "$hpid" || rc=$?
  [ "$rc" -eq 3 ]
  [ "$duree_ms" -lt 5000 ]
  grep -q "la session de l'agent est terminée" "$BATS_TEST_TMPDIR/launch.log"
}

@test "holder : SIGTERM tue le serveur tmux de l'agent, et claude avec" {
  export FAKE_HOLD=1
  "$PROBE_LAUNCH" essai >"$BATS_TEST_TMPDIR/launch.log" 2>&1 3>&- &
  hpid=$!
  wait_for 10 test -s "$FAKE_PID"
  cpid="$(cat "$FAKE_PID")"
  tmux -S "$SOCK" has-session -t lcars-agent
  kill -TERM "$hpid"
  rc=0; wait "$hpid" || rc=$?
  [ "$rc" -eq 0 ]
  refute tmux -S "$SOCK" has-session
  wait_for 3 eval '! kill -0 '"$cpid"' 2>/dev/null'
}

@test "holder : une attente bloquante, aucune boucle ni sleep dans le lanceur" {
  code="$(grep -vE '^[[:space:]]*#' "$PROBE_LAUNCH")"
  grep -qE '"\$TMUX_BIN" -S "\$SOCK" wait-for ' <<<"$code"
  printf '%s\n' "$code" | refute_out '(^|[^a-z_])(sleep|until)([^a-z_]|$)'
  printf '%s\n' "$code" | refute_out '(^|[;&|[:space:]])while[[:space:]]+(true|:)'
}

# ─── la conversation choisie au lancement ──────────────────────────────────────────────────────────

@test "conversation : aucun transcript, un UUID neuf et --session-id" {
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  [[ "$(argv_value --session-id)" =~ $UUID_RE ]]
  refute grep -qx -- '--resume' "$FAKE_ARGV"
}

@test "conversation : un transcript avec un échange est repris par --resume" {
  transcript 11111111-2222-4333-8444-555555555555 1
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  argv_pair --resume 11111111-2222-4333-8444-555555555555
  refute grep -qx -- '--session-id' "$FAKE_ARGV"
}

@test "conversation : un transcript sans échange plus récent ne cache pas l'échange plus ancien" {
  transcript aaaaaaaa-0000-4000-8000-000000000001 1 "2026-01-01 00:00"
  transcript bbbbbbbb-0000-4000-8000-000000000002 0
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  argv_pair --resume aaaaaaaa-0000-4000-8000-000000000001
  refute grep -qx bbbbbbbb-0000-4000-8000-000000000002 "$FAKE_ARGV"
}

@test "conversation : de deux échanges, le plus récent est repris" {
  transcript aaaaaaaa-0000-4000-8000-000000000001 1 "2026-01-01 00:00"
  transcript cccccccc-0000-4000-8000-000000000003 1
  run "$PROBE_LAUNCH" essai
  argv_pair --resume cccccccc-0000-4000-8000-000000000003
}

# ─── le prompt et les outils de ce lancement ───────────────────────────────────────────────────────
# Claude Code renvoie à chaque reprise le prompt et les outils que le transcript a enregistrés :
# probe_reprise.py en retire les périmés avant claude. Ses règles ont leurs témoins dans
# probe_reprise_test.py ; ici, le lanceur le joue.

REPRISE_ID=11111111-2222-4333-8444-555555555555

@test "prompt et outils : périmés dans le transcript, ils en sont retirés avant claude ; la conversation est reprise entière" {
  outils_servis
  transcript_vendor "$REPRISE_ID" perime
  [ "$(enregistrements "$REPRISE_ID")" = "$(printf 'prompt=true outils=-\nprompt=true outils=5')" ]
  avant="$(autres_lignes "$REPRISE_ID")"
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  argv_pair --resume "$REPRISE_ID"
  [ "$(enregistrements "$REPRISE_ID")" = "$(printf 'prompt=false outils=-\nprompt=false outils=0')" ]
  [ "$(autres_lignes "$REPRISE_ID")" = "$avant" ]
  [[ "$output" == *"2 enregistrement(s) du prompt système retiré(s) (ce n'était pas le prompt de ce lancement) ; 1 enregistrement(s) d'outils vidé(s) (une définition servie a changé)"* ]]
}

@test "prompt et outils : ceux de ce lancement, le transcript n'est pas touché" {
  outils_servis
  transcript_vendor "$REPRISE_ID" courant
  avant="$(sha256sum "$PROJECTS/$REPRISE_ID.jsonl")"
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  argv_pair --resume "$REPRISE_ID"
  [ "$(sha256sum "$PROJECTS/$REPRISE_ID.jsonl")" = "$avant" ]
  [[ "$output" == *"celui de ce lancement ; les outils enregistrés sont ceux que le superviseur sert ; transcript non touché"* ]]
}

@test "prompt et outils : un transcript périmé que le geste ne comprend pas reste intact, repris comme avant, et le journal dit la cause" {
  transcript_vendor "$REPRISE_ID" perime
  printf '{"type":"assistant","mess' >> "$PROJECTS/$REPRISE_ID.jsonl"
  avant="$(sha256sum "$PROJECTS/$REPRISE_ID.jsonl")"
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  argv_pair --resume "$REPRISE_ID"
  [ "$(sha256sum "$PROJECTS/$REPRISE_ID.jsonl")" = "$avant" ]
  [[ "$output" == *"⚠ reprise : $REPRISE_ID.jsonl laissé intact"*"la ligne 8 n'est pas du JSON"* ]]
}

# un python3 qui note, quand le lanceur joue probe_reprise.py, si la session d'avant tient encore son tmux
python_guette() {
  cat > "$DOUBLES/python3" <<D
#!/usr/bin/env bash
if [[ " \$* " == *"/probe_reprise.py "* ]]; then
  if tmux -S "$SOCK" has-session 2>/dev/null; then echo vivante; else echo finie; fi >> "$BATS_TEST_TMPDIR/session"
  [[ "\${REPRISE_CASSE:-0}" != 1 ]] || exit 1
fi
exec "$(type -P python3)" "\$@"
D
  chmod +x "$DOUBLES/python3"
}

@test "prompt et outils : le transcript n'est réécrit qu'une fois la session d'avant arrêtée, et jamais pour une session neuve" {
  python_guette
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  [ ! -e "$BATS_TEST_TMPDIR/session" ]
  # un serveur tmux resté d'un lancement à la main
  tmux -S "$SOCK" new-session -d -s lcars-agent sleep 300 3>&-
  tmux -S "$SOCK" has-session
  transcript "$REPRISE_ID" 1
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  [ "$(cat "$BATS_TEST_TMPDIR/session")" = finie ]
}

@test "prompt et outils : le geste qui échoue n'arrête pas l'agent, et le journal le dit" {
  python_guette
  transcript "$REPRISE_ID" 1
  REPRISE_CASSE=1 run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  argv_pair --resume "$REPRISE_ID"
  [[ "$output" == *"probe_reprise.py a échoué"* ]]
}

# ─── le message de reprise ─────────────────────────────────────────────────────────────────────────

# livre <mode> — joue la commande que ~/.lcars/settings.json câble sur ce hook, comme le vendor la joue
livre() {
  local evt="$1" cmd
  cmd="$(jq -r --arg e "$evt" '.hooks[$e][0].hooks[0].command' "$HOME/.lcars/settings.json")"
  [[ -n "$cmd" && "$cmd" != null ]]
  run bash -c "$cmd" </dev/null
}

@test "reprise après reboot (boot_id changé) : un message neuf, remis par le hook FileChanged, dit reboot, tâches détachées mortes, journal" {
  mkdir -p "$HOME/.lcars/state"; echo "boot-A" > "$HOME/.lcars/state/boot_id"
  echo "boot-B" > "$LCARS_PROBE_BOOT_ID_FILE"
  transcript 11111111-2222-4333-8444-555555555555 1
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  [ -s "$HOME/turn.flag" ]
  [ "$(readlink "$HOME/wake_hook.sh")" = "$PROBE_REPO/runtime/priv/spawner/wake_hook.sh" ]
  livre FileChanged
  [ "$status" -eq 2 ]
  [[ "$output" =~ ^RÉVEIL\ LCARS\ \([0-9]{2}:[0-9]{2}:[0-9]{2}\)\ :\ reprise\ après\ un\ reboot\ de\ la\ machine ]]
  [[ "$output" == *"nohup"*"setsid"*"&"*"mortes"* ]]
  [[ "$output" == *"journal de travail"* ]]
  [ "$(cat "$HOME/.lcars/state/boot_id")" = "boot-B" ]
}

@test "reprise après relance (même boot_id) : le message dit relance, pas reboot" {
  mkdir -p "$HOME/.lcars/state"; echo "boot-A" > "$HOME/.lcars/state/boot_id"
  transcript 11111111-2222-4333-8444-555555555555 1
  run "$PROBE_LAUNCH" essai
  livre FileChanged
  [ "$status" -eq 2 ]
  [[ "$output" == *"reprise après une relance de l'agent, la machine n'a pas redémarré"* ]]
  [[ "$output" == *"nohup"*"setsid"*"&"*"mortes"*"journal de travail"* ]]
  printf '%s\n' "$output" | refute_out 'reboot'
}

@test "reprise : chaque lancement pose un jeton neuf, remis même quand le précédent l'a été" {
  # deux relances de suite : le même message, seul le jeton les distingue
  mkdir -p "$HOME/.lcars/state"; echo "boot-A" > "$HOME/.lcars/state/boot_id"
  transcript 11111111-2222-4333-8444-555555555555 1
  run "$PROBE_LAUNCH" essai
  premier="$(cat "$HOME/turn.flag")"
  livre FileChanged
  [ "$status" -eq 2 ]
  run "$PROBE_LAUNCH" essai
  [ "$(cat "$HOME/turn.flag")" != "$premier" ]
  livre FileChanged
  [ "$status" -eq 2 ]
  [[ "$output" == *"relance de l'agent"* ]]
}

@test "reprise : le hook SessionStart déclare ~/turn.flag, que FileChanged surveille" {
  transcript 11111111-2222-4333-8444-555555555555 1
  run "$PROBE_LAUNCH" essai
  livre SessionStart
  [ "$status" -eq 0 ]
  [ "$(jq -r '.hookSpecificOutput.watchPaths[0]' <<<"${lines[0]}")" = "$HOME/turn.flag" ]
  [ "$(jq -r '.hooks.FileChanged[0].matcher' "$HOME/.lcars/settings.json")" = 'turn\.flag' ]
  [ "$(jq -r '.hooks.FileChanged[0].hooks[0].asyncRewake' "$HOME/.lcars/settings.json")" = true ]
}

@test "premier lancement : aucun message, et un message resté d'une vie précédente est retiré" {
  echo "vieux-jeton reprise après un reboot de la machine : …" > "$HOME/turn.flag"
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  [[ "$(argv_value --session-id)" =~ $UUID_RE ]]
  [ ! -e "$HOME/turn.flag" ]
  livre FileChanged
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# ─── le courrier ───────────────────────────────────────────────────────────────────────────────────
# Le veilleur du courrier (`superviseur.py courrier veille`) est lancé par le lanceur, sous le compte de
# l'agent ; il réveille l'agent par ~/turn.flag, que le vrai wake_hook.sh remet. Son premier passage
# est fait à son démarrage : les témoins l'attendent par une condition, jamais par une durée ; les
# passages suivants sont injectés (`courrier passe`).

SV="$PROBE_REPO/probe/superviseur/superviseur.py"

courrier_passe() { python3 "$SV" courrier passe essai "$HOME/turn.flag" 2>/dev/null | jq -r .passe; }

# boite_la — l'état du courrier que la pose du superviseur crée, et la boîte à son chemin fixe
# (~/boite_a_agents de l'agent), que Syncthing crée ; un premier passage la lit : seul ce qui arrive
# ensuite réveille l'agent
boite_la() {
  mkdir -p "$R/var/lib/lcars-probe/courrier"
  BOITE="$HOME/boite_a_agents"
  DOSSIER="$BOITE/courrier/essai"
  mkdir -p "$DOSSIER"
  [ "$(courrier_passe)" = base ]
}

arrete_fond() {
  kill -TERM "$LPID"
  wait "$LPID" || true
}

@test "courrier : le veilleur lancé avec l'agent le réveille par turn.flag — un courrier arrivé pendant l'arrêt, remis par le vrai wake_hook.sh" {
  boite_la
  echo "# une question" > "$DOSSIER/20261209T101500Z-als-app.md"
  export FAKE_HOLD=1
  lance_fond
  wait_for 10 grep -q ' info : courrier' "$HOME/turn.flag"
  wait_for 10 test -s "$FAKE_ENV"
  grep -qx 'LCARS_PROBE_NOM=essai' "$FAKE_ENV"
  livre FileChanged
  [ "$status" -eq 2 ]
  [[ "$output" == "RÉVEIL LCARS ("??:??:??") : info : courrier — 1 arrivé dans $DOSSIER : 20261209T101500Z-als-app.md. "* ]]
  [ "$(courrier_passe)" = rien ]
  pgrep -f -- "superviseur.py courrier veille essai $HOME/turn.flag"
  arrete_fond
  wait_for 3 eval '! pgrep -f -- "superviseur.py courrier veille essai" >/dev/null'
}

@test "courrier : la boîte pas encore créée (Syncthing ne l'a pas posée), le veilleur ne réveille rien, et le journal le dit" {
  mkdir -p "$R/var/lib/lcars-probe/courrier"
  export FAKE_HOLD=1
  lance_fond
  wait_for 10 grep -q "courrier : la boîte $HOME/boite_a_agents n'existe pas (ou plus) — rien n'est signalé tant qu'elle ne se lit pas" "$LOG"
  [ ! -e "$HOME/turn.flag" ]
  arrete_fond
}

@test "courrier : à la relance de l'agent, le message de reprise passe d'abord, jamais écrasé ; le courrier en attente est signalé après lui" {
  boite_la
  echo "# une question" > "$DOSSIER/20261209T110000Z-asterion.md"
  [ "$(courrier_passe)" = reveil ]
  mkdir -p "$HOME/.lcars/state"; echo "boot-A" > "$HOME/.lcars/state/boot_id"
  transcript 11111111-2222-4333-8444-555555555555 1
  export FAKE_HOLD=1
  lance_fond
  wait_for 10 grep -q "courrier : 1 courrier(s) arrivé(s) : un autre réveil (.*) n'est pas encore remis, il passe d'abord" "$LOG"
  grep -q "courrier : réglé au lancement — le réveil courrier-.* n'a pas été remis : ses 1 courrier(s) seront signalés de nouveau" "$LOG"
  [[ "$(cat "$HOME/turn.flag")" == *" reprise après une relance de l'agent"* ]]
  livre FileChanged
  [ "$status" -eq 2 ]
  [[ "$output" == *"reprise après une relance de l'agent"* ]]
  [ "$(courrier_passe)" = reveil ]
  livre FileChanged
  [ "$status" -eq 2 ]
  [[ "$output" == *": info : courrier — 1 arrivé dans $DOSSIER : 20261209T110000Z-asterion.md"* ]]
  [ "$(courrier_passe)" = rien ]
  arrete_fond
}

@test "courrier : un réveil remis juste avant une relance de l'agent n'est pas signalé une seconde fois — le lanceur le règle avant d'écrire le sien" {
  boite_la
  echo "# une question" > "$DOSSIER/20261209T120000Z-cyclops.md"
  [ "$(courrier_passe)" = reveil ]
  # remis par le vrai wake_hook.sh (le lien que le lanceur pose n'est pas encore là)
  run bash "$PROBE_REPO/runtime/priv/spawner/wake_hook.sh" file-changed "$HOME/turn.flag" </dev/null
  [ "$status" -eq 2 ]
  # remis, et l'agent relancé avant que le veilleur l'ait vu
  mkdir -p "$HOME/.lcars/state"; echo "boot-A" > "$HOME/.lcars/state/boot_id"
  transcript 11111111-2222-4333-8444-555555555555 1
  export FAKE_HOLD=1
  lance_fond
  wait_for 10 grep -q "courrier : $DOSSIER surveillé" "$LOG"
  grep -q "probe essai: courrier : réglé au lancement — le réveil courrier-.* a été remis : ses 1 courrier(s) sont signalés" "$LOG"
  refute grep -q "remplacé avant sa remise" "$LOG"
  livre FileChanged
  [ "$status" -eq 2 ]
  [[ "$output" == *"reprise après une relance de l'agent"* ]]
  [ "$(courrier_passe)" = rien ]
  refute grep -q 'info : courrier' "$HOME/turn.flag"
  arrete_fond
}

# ─── le réseau au boot ─────────────────────────────────────────────────────────────────────────────
# Le décor ouvre un réseau joignable ; ces témoins pointent la cible sur un port de 127.0.0.1 où rien
# n'écoute (injoignable), puis y ouvrent l'écoute (joignable).

# lance_fond — le lanceur en arrière-plan, son journal dans $LOG, son pid dans $LPID
lance_fond() {
  LOG="$BATS_TEST_TMPDIR/launch.log"
  "$PROBE_LAUNCH" essai >"$LOG" 2>&1 3>&- &
  LPID=$!
}

@test "réseau : joignable au premier essai, rien n'est attendu ni journalisé — la machine allumée" {
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  [ -s "$FAKE_ARGV" ]
  printf '%s\n' "$output" | refute_out 'réseau'
}

@test "réseau : injoignable puis joignable — claude attend la cible, démarre quand elle répond, et le journal le dit" {
  port="$(reseau_port_libre)"
  export LCARS_PROBE_RESEAU_CIBLE="127.0.0.1:$port" LCARS_PROBE_RESEAU_BORNE=30
  lance_fond
  wait_for 10 grep -q "réseau injoignable (127.0.0.1:$port) — l'agent attend au plus 30 s" "$LOG"
  sleep 1
  [ ! -e "$FAKE_ARGV" ]
  reseau_ouvre "$port"
  wait_for 10 test -s "$FAKE_ARGV"
  rc=0; wait "$LPID" || rc=$?
  [ "$rc" -eq 3 ]
  grep -qE "réseau joignable \(127\.0\.0\.1:$port\) après [0-9]+ s — l'agent démarre" "$LOG"
  refute grep -q 'relancé' "$LOG"
  [ ! -e "$HOME/.lcars/state/relance_reseau" ]
}

@test "réseau : la borne passée sans réponse, claude démarre quand même, et le journal le dit" {
  port="$(reseau_port_libre)"
  export LCARS_PROBE_RESEAU_CIBLE="127.0.0.1:$port" LCARS_PROBE_RESEAU_BORNE=1
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  [ -s "$FAKE_ARGV" ]
  argv_pair --remote-control probe-essai
  [[ "$output" == *"réseau toujours injoignable"*"après 1 s — l'agent démarre sans lui"* ]]
}

@test "réseau : démarré sans réseau après un reboot, claude est relancé quand la cible répond, et le message dit toujours reboot" {
  mkdir -p "$HOME/.lcars/state"; echo "boot-A" > "$HOME/.lcars/state/boot_id"
  echo "boot-B" > "$LCARS_PROBE_BOOT_ID_FILE"
  transcript 11111111-2222-4333-8444-555555555555 1
  port="$(reseau_port_libre)"
  export LCARS_PROBE_RESEAU_CIBLE="127.0.0.1:$port" LCARS_PROBE_RESEAU_BORNE=1 FAKE_HOLD=1
  lance_fond
  wait_for 10 test -s "$FAKE_PID"
  cpid="$(cat "$FAKE_PID")"
  sleep 1
  kill -0 "$cpid"
  reseau_ouvre "$port"
  wait_for 10 eval '! kill -0 '"$LPID"' 2>/dev/null'
  rc=0; wait "$LPID" || rc=$?
  [ "$rc" -eq 3 ]
  wait_for 3 eval '! kill -0 '"$cpid"' 2>/dev/null'
  grep -q "l'agent, démarré sans lui, est relancé pour rejoindre la messagerie" "$LOG"
  grep -q "^reprise après un reboot de la machine$" "$HOME/.lcars/state/relance_reseau"
  # la vie suivante, que l'unité lance : le réseau répond, et le marqueur dit la cause
  unset FAKE_HOLD
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  argv_pair --resume 11111111-2222-4333-8444-555555555555
  [ ! -e "$HOME/.lcars/state/relance_reseau" ]
  livre FileChanged
  [ "$status" -eq 2 ]
  [[ "$output" =~ ^RÉVEIL\ LCARS\ \([0-9]{2}:[0-9]{2}:[0-9]{2}\)\ :\ reprise\ après\ un\ reboot\ de\ la\ machine,\ puis\ une\ relance\ quand\ le\ réseau\ a\ répondu\ : ]]
  printf '%s\n' "$output" | refute_out "n'a pas redémarré"
}

@test "réseau : SIGTERM pendant l'attente rend la main tout de suite, sans lancer claude" {
  port="$(reseau_port_libre)"
  export LCARS_PROBE_RESEAU_CIBLE="127.0.0.1:$port" LCARS_PROBE_RESEAU_BORNE=60
  lance_fond
  wait_for 10 grep -q 'réseau injoignable' "$LOG"
  debut=$(date +%s%N)
  kill -TERM "$LPID"
  rc=0; wait "$LPID" || rc=$?
  duree_ms=$(( ($(date +%s%N) - debut) / 1000000 ))
  [ "$rc" -eq 0 ]
  [ "$duree_ms" -lt 3000 ]
  [ ! -e "$FAKE_ARGV" ]
}

@test "réseau : la cible par défaut est sur le chemin Internet de la messagerie, pas sur le LAN" {
  code="$(grep -vE '^[[:space:]]*#' "$PROBE_REPO/probe/bin/probe_reseau.sh")"
  grep -qF 'CIBLE="${LCARS_PROBE_RESEAU_CIBLE:-api.anthropic.com:443}"' <<<"$code"
}

# ─── la garde du login ─────────────────────────────────────────────────────────────────────────────

# le code de sortie que l'unité rendue déclare ne compter ni comme un échec ni comme une relance
code_login_de_l_unite() {
  local u s r
  u="$(bash "$PROBE_POSE" --unit essai)"
  s="$(sed -n 's/^SuccessExitStatus=//p' <<<"$u")"
  r="$(sed -n 's/^RestartPreventExitStatus=//p' <<<"$u")"
  [[ -n "$s" && "$s" == "$r" ]] && echo "$s"
}

garde_refuse() {
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq "$(code_login_de_l_unite)" ]
  [ "${#lines[@]}" -eq 1 ]
  [[ "${lines[0]}" == *"login Claude absent"*"claude auth login"*"systemctl restart lcars-agent"* ]]
  [ ! -e "$FAKE_ARGV" ]
  refute tmux -S "$SOCK" has-session
}

@test "garde : sans .credentials.json, claude n'est pas lancé, une ligne dit le geste, et le code est celui que l'unité ne relance pas" {
  rm -f "$HOME/.claude/.credentials.json"
  garde_refuse
}

@test "garde : un fichier sans claudeAiOauth.accessToken non vide vaut absent" {
  for forme in '{}' '{"claudeAiOauth":{}}' '{"claudeAiOauth":{"accessToken":""}}' \
               '{"claudeAiOauth":{"accessToken":42}}' '{"claudeAiOauth":"x"}' 'pas du json'; do
    probe_login "$forme"
    garde_refuse
  done
}

@test "garde : un jeton présent lance claude, et le login fait après coup démarre l'agent sans réinstallation" {
  rm -f "$HOME/.claude/.credentials.json"
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq "$(code_login_de_l_unite)" ]
  [ ! -e "$FAKE_ARGV" ]
  probe_login '{"claudeAiOauth":{"accessToken":"sk-ant-factice"}}'
  run "$PROBE_LAUNCH" essai
  [ "$status" -eq 3 ]
  argv_pair --remote-control probe-essai
}
