#!/usr/bin/env bats
# témoin de forme de forge-recipe/forge.tf — l'org de catalogue garde son propriétaire quand elle change
#
# LA RECETTE A ÉTÉ JOUÉE POUR DE VRAI le 2026-11-15, sur une Gitea 1.26.1 (binaire officiel, sqlite),
# tofu 1.12.3 et le provider go-gitea 0.8.1 (le banc est décrit dans le message du commit qui pose ce
# fichier) : l'org de catalogue posée, le créateur rétrogradé, une description posée par un admin —
# sans la correction, l'apply meurt sur « user is the last member of owner team » ; avec, l'org est
# modifiée et l'adhésion du compte système n'est pas touchée. Ce témoin ne rejoue pas tofu : il tient
# la FORME qui a été mesurée.

setup() {
  TF="$BATS_TEST_DIRNAME/../../../services/forge-recipe/forge.tf"
  [ -f "$TF" ]
}

bloc() { # bloc <en-tête exact> — le corps d'un bloc de premier niveau, commentaires retirés
  awk -v h="$1" '$0 == h " {" { dans = 1; next } dans && /^}/ { dans = 0 } dans { sub(/#.*/, ""); print }' "$TF"
}

@test "l'adhésion du compte système ignore team_id : une modification de l'org ne la fait pas remplacer" {
  local b; b="$(bloc 'resource "gitea_team_membership" "owner"')"
  [ -n "$b" ] || { echo "resource gitea_team_membership.owner introuvable" >&2; return 1; }
  # MESURÉ (2026-11-15) : sans cette ligne, toute modification en attente sur gitea_org.this diffère
  # la lecture des teams, team_id devient inconnu, et tofu détruit l'adhésion du dernier propriétaire
  # — Gitea refuse, l'apply meurt et l'org n'est pas modifiée
  grep -qE '^    ignore_changes = \[team_id\]$' <<<"$b"
}

@test "l'adhésion trouve Owners par one(), et la donne au compte système" {
  local b; b="$(bloc 'resource "gitea_team_membership" "owner"')"
  # `one()` et pas `[0]` : une liste sans Owners fait échouer l'adhésion au lieu de donner l'org à
  # la première team venue
  grep -qF 'team_id  = one([for t in data.gitea_teams.org.teams : t.id if t.name == "Owners"])' <<<"$b"
  grep -qE '^  username = var\.system_account$' <<<"$b"
}

@test "la lecture des teams attend l'org : depends_on, sans quoi une forge vierge meurt au plan" {
  local b; b="$(bloc 'data "gitea_teams" "org"')"
  grep -qE '^  organisation = gitea_org\.this\.name$' <<<"$b"
  grep -qE '^  depends_on   = \[gitea_org\.this\]$' <<<"$b"
}
