#!/usr/bin/env bats
# témoin de forme de forge-recipe/instance/sas.tf — l'org des sas de contribution, et ce qu'elle n'est pas
#
# LA RECETTE A ÉTÉ JOUÉE POUR DE VRAI le 2026-11-15, sur une Gitea 1.26.1 (le binaire de la version
# du déploiement, lancé à blanc ; le banc est décrit dans le message du commit qui pose ce fichier).
# Le module `instance/` sur forge vierge : l'org naît privée, l'architecte entre dans `Owners` ; la
# seconde passe, état gardé, rend un plan vide ; à ÉTAT PERDU l'org est importée, pas recréée, et
# l'adhésion converge ; l'org repassée publique à la main est remise privée sans perdre son
# propriétaire. Ce témoin ne rejoue pas tofu : il tient la FORME qui a été mesurée.

load ../../../support/refute

setup() {
  DIR="$BATS_TEST_DIRNAME/../../../../services/forge-recipe/instance"
  TF="$DIR/sas.tf"
  EXISTING="$DIR/existing.tf"
  [ -f "$TF" ] && [ -f "$EXISTING" ]
}

bloc() { # bloc <en-tête exact> — le corps d'un bloc de premier niveau, commentaires retirés
  awk -v h="$1" '$0 == h " {" { dans = 1; next } dans && /^}/ { dans = 0 } dans { sub(/#.*/, ""); print }' "$TF"
}

@test "l'org est PRIVÉE, et la visibilité n'est pas ignorée : une passe la remet privée" {
  local b; b="$(bloc 'resource "gitea_org" "sas"')"
  [ -n "$b" ] || { echo "resource gitea_org.sas introuvable" >&2; return 1; }
  grep -qE '^  name += var\.sas_org$' <<<"$b"
  grep -qE '^  visibility += "private"$' <<<"$b"
  # ⚠ à l'inverse de l'org de catalogue : ignorer la visibilité laisserait publique une org qu'un
  # admin aurait ouverte, et un sas montrerait sa contribution avant l'approbation
  grep -qE 'ignore_changes += \[repo_admin_change_team_access\]' <<<"$b"
  refute grep -q 'visibility\]' <<<"$b"
  refute grep -qE 'ignore_changes = \[[^]]*visibility' <<<"$b"
}

@test "le nom de l'org n'a AUCUN défaut dans la recette — il vient du fait, par -var" {
  local b; b="$(bloc 'variable "sas_org"')"
  [ -n "$b" ] || { echo "variable sas_org introuvable" >&2; return 1; }
  refute grep -q 'default' <<<"$b"
}

@test "l'architecte seul est propriétaire : une adhésion, à la team Owners, et aucune autre team" {
  local b; b="$(bloc 'resource "gitea_team_membership" "sas_owner"')"
  grep -qF 'team_id    = one([for t in data.gitea_teams.sas.teams : t.id if t.name == "Owners"])' <<<"$b"
  grep -qE '^  username   = var\.sas_owner$' <<<"$b"
  grep -q '^  default     = "system_architect"$' <<<"$(bloc 'variable "sas_owner"')"
  # le propriétaire est un compte que ce module crée, et la précondition le vérifie
  grep -qF 'contains(var.system_roles, var.sas_owner)' <<<"$b"

  # rien d'autre ne donne un droit sur cette org : ni team, ni autre adhésion, ni collaborateur
  local n
  n="$(grep -cE '^resource "gitea_team_membership"' "$TF")"
  [ "$n" -eq 1 ] || { echo "$n adhésions dans sas.tf, une seule attendue (l'architecte)" >&2; return 1; }
  refute grep -qE '^resource "gitea_(team|repository_collaborator)" ' "$TF"
  # aucune adhésion pour un humain : le siège y accède en site-admin
  refute grep -qE 'builtin_human|var\.system_account' "$TF"
}

@test "l'adhésion ignore team_id : une modification de l'org ne la fait pas remplacer" {
  # MESURÉ (2026-11-15) : sans cette ligne, l'org repassée privée diffère la lecture des teams,
  # team_id devient inconnu, et tofu détruit l'adhésion du dernier propriétaire — Gitea refuse,
  # « user is the last member of owner team », l'apply meurt et l'org reste publique
  grep -qE '^    ignore_changes = \[team_id\]$' <<<"$(bloc 'resource "gitea_team_membership" "sas_owner"')"
}

@test "la lecture des teams attend l'org : depends_on, sans quoi une forge vierge meurt au plan" {
  local b; b="$(bloc 'data "gitea_teams" "sas"')"
  grep -qE '^  organisation = gitea_org\.sas\.name$' <<<"$b"
  grep -qE '^  depends_on   = \[gitea_org\.sas\]$' <<<"$b"
}

@test "le propriétaire attendu sort de la recette : le geste le relit pour rétrograder le créateur" {
  grep -q '^output "sas_owner" {$' "$TF"
  grep -q '^  value = var.sas_owner$' "$TF"
  # et le geste le demande bien à cette sortie-là
  grep -qF 'tofu output -raw sas_owner' "$BATS_TEST_DIRNAME/../../../../services/forge-gestures.sh"
}

@test "seconde passe à état perdu : l'org existante est SONDÉE puis IMPORTÉE, jamais recréée" {
  # la sonde demande l'org des sas (et elle seule), au même script que le module catalogue
  grep -qE '^    org       = var\.sas_org$' "$EXISTING"
  grep -qE '^    teams     = ""$' "$EXISTING"
  # et le bloc d'import vise la ressource, nourri par ce que la sonde a trouvé
  awk '/^import \{/,/^\}/' "$EXISTING" | grep -qF 'to       = gitea_org.sas' \
    || { echo "aucun import vers gitea_org.sas" >&2; return 1; }
  grep -qE '^  existing_sas_org = \{$' "$EXISTING"
  grep -qF 'for_each = local.existing_sas_org' "$EXISTING"
}
