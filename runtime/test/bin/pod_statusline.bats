#!/usr/bin/env bats
# témoins de bin/pod_statusline.sh — l'instantané du pod, la jauge de contexte et le modèle dans un VRAI tmux
#
# Le script est la commande `statusLine` des pods : Claude Code lui donne un JSON sur stdin. On le joue
# contre un serveur tmux réel (socket privée du test), avec `$TMUX` et `$TMUX_PANE` posés comme dans le
# pane de Claude Code, et on lit ce qu'il a posé : l'option, et son rendu par tmux. La droite de la barre
# part de ce que le lanceur y pose (claude_launch.sh) : le titre du pane, que Claude Code renseigne.

load ../support/refute

setup() {
  command -v tmux >/dev/null && command -v jq >/dev/null || skip "tmux et jq requis (le script en dépend dans le pod)"
  SCRIPT="$BATS_TEST_DIRNAME/../../bin/pod_statusline.sh"
  POD_HOME="$BATS_TEST_TMPDIR/pod"; mkdir -p "$POD_HOME"
  SOCK="$BATS_TEST_TMPDIR/t.sock"
  tmux -S "$SOCK" -f /dev/null new-session -d -s p 'sleep 60'
  PANE="$(tmux -S "$SOCK" display -p -t p '#{pane_id}')"
  SERVER_PID="$(tmux -S "$SOCK" display -p '#{pid}')"
  tmux -S "$SOCK" select-pane -t "$PANE" -T "✳ Claude Code"
  tmux -S "$SOCK" set-option -t "$PANE" status-right " #[fg=colour214]#{=/64/…:pane_title}#[default] "
}

teardown() { tmux -S "$SOCK" kill-server 2>/dev/null || true; }

joue() { # joue <json> → le script, dans le pane, sous le home du pod
  run env TMUX="$SOCK,$SERVER_PID,0" TMUX_PANE="$PANE" LCARS_POD_HOME="$POD_HOME" bash "$SCRIPT" <<<"$1"
}
rendu() { tmux -S "$SOCK" display -p -t p '#{T:status-left}'; }
droite() { tmux -S "$SOCK" display -p -t p '#{T:status-right}'; }

@test "le pourcentage natif fait foi : jauge de 12 cases au prorata, valeur à côté, rien sur stdout" {
  joue '{"context_window":{"context_window_size":200000,"used_percentage":42,"current_usage":{"input_tokens":5}}}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [[ "$(rendu)" == *"contexte #[fg=colour214]█████#[fg=colour238]░░░░░░░ #[fg=colour223]42 %#[default]"* ]]
}

@test "un natif à 0 (avant la première réponse) cède au calcul par tokens — et au-delà de 90 %, la jauge rougit" {
  joue '{"context_window":{"context_window_size":200000,"used_percentage":0,"current_usage":{"input_tokens":100000,"cache_creation_input_tokens":0,"cache_read_input_tokens":90000}}}'
  [ "$status" -eq 0 ]
  [[ "$(rendu)" == *"#[fg=colour203]███████████#[fg=colour238]░ #[fg=colour223]95 %"* ]]
}

@test "l'instantané : rate_limits, context_window, cost et session_id seulement, 0600, posé d'un coup" {
  joue '{"model":{"id":"claude-opus-5-5","display_name":"Opus 5.5"},"context_window":{"context_window_size":200000,"used_percentage":42},"rate_limits":{"five_hour":{"used_percentage":15,"resets_at":1760000000},"seven_day":{"used_percentage":82,"resets_at":1760100000}},"cost":{"total_cost_usd":0.3317,"total_duration_ms":91000,"total_api_duration_ms":42000,"total_lines_added":12,"total_lines_removed":3},"session_id":"2badcafe-1001-4dad-babe-0003dec0de13","transcript_path":"/secret","cwd":"/w"}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  local f="$POD_HOME/.lcars/statusline.json"
  [ "$(jq -c 'keys' "$f")" = '["context_window","cost","rate_limits","session_id"]' ]
  [ "$(jq -r '.rate_limits.seven_day.used_percentage' "$f")" = 82 ]
  [ "$(jq -c '.context_window' "$f")" = '{"context_window_size":200000,"used_percentage":42}' ]
  [ "$(jq -c '.cost' "$f")" = '{"total_cost_usd":0.3317,"total_duration_ms":91000,"total_api_duration_ms":42000,"total_lines_added":12,"total_lines_removed":3}' ]
  [ "$(jq -r '.session_id' "$f")" = 2badcafe-1001-4dad-babe-0003dec0de13 ]
  refute grep -q secret "$f"
  [ "$(stat -c %a "$f")" = 600 ]
  [ ! -e "$f.tmp" ]
}

@test "le coût de l'instantané ne garde que ses cinq nombres ; un coût ou un identifiant mal formé y devient null" {
  joue '{"cost":{"total_cost_usd":1.5,"total_duration_ms":1,"total_api_duration_ms":1,"total_lines_added":0,"total_lines_removed":0,"note":"un texte de la conversation"},"session_id":"abc"}'
  [ "$status" -eq 0 ]
  local f="$POD_HOME/.lcars/statusline.json"
  [ "$(jq -c '.cost | keys' "$f")" = '["total_api_duration_ms","total_cost_usd","total_duration_ms","total_lines_added","total_lines_removed"]' ]
  refute grep -q conversation "$f"
  joue '{"cost":"1.5","session_id":7}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(jq -c '[.cost, .session_id]' "$f")" = '[null,null]' ]
}

@test "une entrée qui n'est pas du JSON ne casse rien : sortie 0, l'instantané d'avant gardé, la barre intacte" {
  joue '{"context_window":{"context_window_size":100,"used_percentage":30}}'
  local avant; avant="$(cat "$POD_HOME/.lcars/statusline.json")"
  joue 'pas du json'
  [ "$status" -eq 0 ]
  [ "$(cat "$POD_HOME/.lcars/statusline.json")" = "$avant" ]
  [ ! -e "$POD_HOME/.lcars/statusline.json.tmp" ]
  [[ "$(rendu)" == *"30 %"* ]]
}

@test "hors tmux (pas de \$TMUX) : l'instantané seul, sortie 0" {
  run env -u TMUX LCARS_POD_HOME="$POD_HOME" bash "$SCRIPT" <<<'{"context_window":{"context_window_size":100,"used_percentage":10}}'
  [ "$status" -eq 0 ]
  [ -s "$POD_HOME/.lcars/statusline.json" ]
  [[ "$(rendu)" != *"contexte"* ]]
}

@test "le modèle s'affiche à droite, devant le titre du pane qui reste affiché ; rien sur stdout" {
  joue '{"model":{"id":"claude-opus-5-5","display_name":"Opus 5.5"},"context_window":{"context_window_size":100,"used_percentage":30}}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [[ "$(droite)" == *"#[fg=colour223]Opus 5.5 #[fg=colour238]│ #[fg=colour214]✳ Claude Code#[default]"* ]]
  [[ "$(rendu)" == *"30 %"* ]]
}

@test "la barre suit un changement de modèle : le nouveau s'affiche, l'ancien disparaît" {
  joue '{"model":{"id":"claude-opus-5-5","display_name":"Opus 5.5"}}'
  [[ "$(droite)" == *"Opus 5.5"* ]]
  joue '{"model":{"id":"claude-sonnet-5","display_name":"Sonnet 5"}}'
  [ "$status" -eq 0 ]
  [[ "$(droite)" == *"Sonnet 5"* ]]
  [[ "$(droite)" != *"Opus"* ]]
  [[ "$(droite)" == *"✳ Claude Code"* ]]
}

@test "sans nom lisible, l'identifiant du modèle" {
  joue '{"model":{"id":"claude-sonnet-5","display_name":"  "}}'
  [ "$status" -eq 0 ]
  [[ "$(droite)" == *"claude-sonnet-5 #[fg=colour238]│ #[fg=colour214]✳ Claude Code"* ]]
}

@test "une entrée sans modèle, ou au modèle invalide, ne casse rien : sortie 0, rien sur stdout, la barre telle qu'elle était" {
  local avant; avant="$(droite)"
  local e
  for e in '{"context_window":{"context_window_size":100,"used_percentage":30}}' \
           '{"model":null,"context_window":{"context_window_size":100,"used_percentage":30}}' \
           '{"model":"Opus","context_window":{"context_window_size":100,"used_percentage":30}}' \
           '{"model":{"id":7,"display_name":""},"context_window":{"context_window_size":100,"used_percentage":30}}'; do
    joue "$e"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(droite)" = "$avant" ]
    [[ "$(droite)" == *"✳ Claude Code"* ]]
    [[ "$(rendu)" == *"30 %"* ]]
  done
  joue '{"model":{"display_name":"Opus 5.5"}}'
  avant="$(droite)"
  joue 'pas du json'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(droite)" = "$avant" ]
}

@test "le nom du modèle s'affiche tel quel : ni format tmux, ni date, ni contrôle ; borné à 24 caractères" {
  joue '{"model":{"display_name":"A#{pane_id} 100%\u0007 et une traîne bien trop longue"}}'
  [ "$status" -eq 0 ]
  [[ "$(droite)" == *"#[fg=colour223]A#{pane_id} 100% et une  #[fg=colour238]│"* ]]
}

@test "l'effort s'affiche entre le modèle et le titre du pane, et suit un changement de niveau" {
  joue '{"model":{"display_name":"Opus 5.6"},"effort":{"level":"xhigh"}}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [[ "$(droite)" == *"#[fg=colour223]Opus 5.6 #[fg=colour244]xhigh #[fg=colour238]│ #[fg=colour214]✳ Claude Code#[default]"* ]]
  joue '{"model":{"display_name":"Opus 5.6"},"effort":{"level":"low"}}'
  [[ "$(droite)" == *"Opus 5.6 #[fg=colour244]low #[fg=colour238]│"* ]]
  [[ "$(droite)" != *"xhigh"* ]]
}

@test "sans effort, ou à l'effort invalide : le modèle seul, sortie 0, rien sur stdout" {
  local e
  for e in '' ',"effort":null' ',"effort":"high"' ',"effort":{}' ',"effort":{"level":3}' \
           ',"effort":{"level":""}' ',"effort":{"level":"#{pane_id}"}' ',"effort":{"level":"high\nlow"}' \
           ',"effort":{"level":"beaucouptroplong"}'; do
    joue '{"model":{"display_name":"Opus 5.6"}'"$e"'}'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [[ "$(droite)" == *"#[fg=colour223]Opus 5.6 #[fg=colour238]│ #[fg=colour214]✳ Claude Code#[default]"* ]]
  done
}
