#!/usr/bin/env bash
# la commande `statusLine` d'un pod — l'instantané pour le runtime, la jauge de contexte dans sa barre tmux
#
# Claude Code l'appelle à chaque rafraîchissement de sa ligne de statut, avec un JSON sur stdin :
# `context_window` (taille, usage courant, `used_percentage`) et `rate_limits` (`five_hour`,
# `seven_day` : `used_percentage`, `resets_at` en secondes epoch). Mesuré le 2026-10-19 en OAuth,
# sous la config des pods (`--setting-sources project,local`). Il y place aussi `model` :
# `{id, display_name}`, et `effort` : `{level}` (`low`, `medium`, `high`, `xhigh`, `max`), absent quand
# le modèle ne prend pas d'effort (https://code.claude.com/docs/en/statusline).
#
# Il y place aussi `session_id` et `cost` : `total_cost_usd` (le chiffre de `/cost`, cumulé sur la
# session), `total_duration_ms`, `total_api_duration_ms`, `total_lines_added`, `total_lines_removed`
# (mesuré par l'architecte sur 2.1.325, absent de la doc embarquée). Après un `/clear`, l'identifiant
# change et le cumul repart de zéro.
#
# Trois gestes, et rien sur stdout (le TUI n'affiche pas de ligne en plus) :
#   1. l'instantané `$LCARS_POD_HOME/.lcars/statusline.json` — `rate_limits`, `context_window`, `cost`
#      (ses cinq nombres) et `session_id` seulement, posé d'un coup (fichier temporaire puis `mv`). Le
#      runtime en tire les quotas de l'humain (`/api/claude-usage`) et le relevé de coût de la session
#      (`Fleet.Spawner.CostLedger`) ; il le lit comme une donnée NON FIABLE : l'agent écrit aussi ici.
#      `transcript_path` n'y entre pas : le runtime trouve les transcripts lui-même, jamais par un chemin
#      que le pod lui donne.
#   2. la jauge de contexte, à gauche de la barre tmux de SA session (`$TMUX` : la commande tourne
#      dans le pane de Claude Code). Le lanceur laisse cette place vide (claude_launch.sh).
#   3. le modèle de la session et son effort, à droite de la barre, DEVANT le titre du pane que le
#      lanceur y pose (claude_launch.sh) : `display_name`, à défaut `id`, puis `effort.level`. Ils
#      sont relus à chaque appel, et la barre suit donc un `/model` ou un `/effort`. Sans effort
#      lisible, le modèle seul ; sans modèle lisible, la droite reste telle quelle.
#
# Règles de lecture reprises de claude-hud (jarrodwatts/claude-hud, MIT, src/stdin.ts) : un
# `used_percentage` > 0 fait foi ; à 0 ou absent — Claude Code envoie 0 avant la première réponse —,
# input + cache_creation + cache_read sur `context_window_size`.
#
# Ne casse jamais la session : toute erreur se tait, et la commande sort 0.

set -u
umask 077

entree="$(head -c 262144)" || exit 0
[[ -n "$entree" ]] || exit 0

home="${LCARS_POD_HOME:-$HOME}"
dossier="$home/.lcars"
if mkdir -p "$dossier" 2>/dev/null; then
  instantane="$dossier/statusline.json"
  if jq -c '{
         rate_limits: (.rate_limits // null),
         context_window: (.context_window // null),
         cost: (if (.cost | type) == "object" then
                  .cost | {total_cost_usd, total_duration_ms, total_api_duration_ms,
                           total_lines_added, total_lines_removed}
                else null end),
         session_id: (if (.session_id | type) == "string" then .session_id[0:64] else null end)
       }' <<<"$entree" > "$instantane.tmp" 2>/dev/null; then
    mv -f "$instantane.tmp" "$instantane" 2>/dev/null || rm -f "$instantane.tmp"
  else
    rm -f "$instantane.tmp"
  fi
fi

# Le pourcentage de contexte, entier 0..100, ou rien.
pct="$(jq -r '
  (.context_window // {}) as $c
  | (if ($c.used_percentage | type) == "number" and $c.used_percentage > 0 then $c.used_percentage
     elif ($c.context_window_size | type) == "number" and $c.context_window_size > 0 then
       ($c.current_usage // {}) as $u
       | ((($u.input_tokens // 0) + ($u.cache_creation_input_tokens // 0)
           + ($u.cache_read_input_tokens // 0)) * 100 / $c.context_window_size)
     else null end)
  | if . == null then "" else ([[., 100] | min, 0] | max | round) end
' <<<"$entree" 2>/dev/null)"

# Le nom du modèle, sans caractère de contrôle et borné à 24 caractères, ou rien.
modele="$(jq -r '
  (.model // null) as $m
  | (if ($m | type) == "object" then
       [$m.display_name, $m.id] | map(select(type == "string" and test("\\S"))) | first
     else null end)
  | if . == null then "" else (explode | map(select(. >= 32 and . != 127)) | implode | .[0:24]) end
' <<<"$entree" 2>/dev/null)"

# Le niveau d'effort : un mot en minuscules, borné à 8 lettres, ou rien.
effort="$(jq -r '
  (.effort // null) as $e
  | (if ($e | type) == "object" then $e.level else null end)
  | if type == "string" and test("\\A[a-z]{1,8}\\z") then . else "" end
' <<<"$entree" 2>/dev/null)"

[[ -n "${TMUX:-}" ]] || exit 0
cible=()
[[ -n "${TMUX_PANE:-}" ]] && cible=(-t "$TMUX_PANE")

# La droite : le modèle, son effort, puis le titre du pane, sous la forme que le lanceur lui donne. Le
# nom est échappé pour tmux — `##` pour un `#` (sinon lu comme un format), `%%` pour un `%` (strftime).
if [[ -n "$modele" ]]; then
  modele="${modele//#/##}"
  modele="${modele//%/%%}"
  tmux set-option "${cible[@]}" status-right \
    " #[fg=colour223]$modele ${effort:+#[fg=colour244]$effort }#[fg=colour238]│ #[fg=colour214]#{=/64/…:pane_title}#[default] " \
    >/dev/null 2>&1 || :
fi

[[ "$pct" =~ ^[0-9]+$ ]] || exit 0

# Une barre de largeur fixe, remplie au prorata, et la valeur à côté — la forme des jauges du deck.
LARGEUR=12
plein=$(( (pct * LARGEUR + 50) / 100 ))
# Deux morceaux bâtis à part : couper une chaîne de « █ » par `${x:0:n}` compte en OCTETS sous une
# locale qui n'est pas UTF-8, et rendrait une barre tronquée au milieu d'un caractère.
remplie="" vide=""
for (( i = 0; i < LARGEUR; i++ )); do
  if (( i < plein )); then remplie+="█"; else vide+="░"; fi
done
couleur=colour214
(( pct >= 90 )) && couleur=colour203

# `%%` : tmux passe status-left par strftime, un `%` seul y serait lu comme un format de date.
tmux set-option "${cible[@]}" status-left \
  " #[fg=colour244]contexte #[fg=$couleur]$remplie#[fg=colour238]$vide #[fg=colour223]$pct %%#[default] " \
  >/dev/null 2>&1 || :
exit 0
