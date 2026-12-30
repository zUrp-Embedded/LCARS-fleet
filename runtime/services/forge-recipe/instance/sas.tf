# ═══════════════════════════════════════════════════════════════════════════
# LCARS Fleet — l'org du SAS DE CONTRIBUTION, module INSTANCE
#
# Une contribution part chez un tiers sous le nom du capitaine. Avant l'envoi, elle passe par une PR
# sur notre forge, dans un dépôt temporaire (le « sas ») que le siège lit et approuve. Ce fichier
# pose l'org qui porte ces sas, et rien d'autre : les dépôts, la PR et l'envoi sont le travail de
# l'architecte, au moment d'une contribution.
#
# POURQUOI ICI ET PAS DANS LE MODULE CATALOGUE. Cette org est une autorité d'INSTANCE, comme les
# comptes `system_*` : une par forge, jouée une fois par `forge-gestures.sh apply`. Le module parent
# est rejoué une fois PAR ORG (l'org système, puis chaque catalogue) ; y poser le sas l'aurait
# fait tenter à chaque catalogue installé.
#
# CE QUE CETTE ORG N'EST PAS : une org de catalogue. Le poller ne découvre que les orgs des
# catalogues installés (`Fleet.Catalogue.installed_names/0`), et `Migration.reconcile` importe tout
# dépôt de ces orgs dont `main` porte un `.lcars.json`. Un sas découvert serait traité comme un
# projet. Son nom ne devient donc jamais celui d'un catalogue : `cmd_install` le refuse.
# ═══════════════════════════════════════════════════════════════════════════

# ⚠ AUCUN DÉFAUT, ET C'EST LE POINT. Le nom est un fait de la machine (`LCARS_SAS_ORG`,
# `runtime/etc/facts.env`), et `forge-gestures.sh apply` le passe par `-var`. Un défaut ici serait
# une seconde écriture du même nom, que rien ne compare : le jour où le fait bouge, la recette
# poserait une org que le refus de `cmd_install` ne connaît pas. Sans défaut, tofu refuse de
# planifier au lieu de poser un nom que personne n'a choisi. Le MUR 27 de
# `deploy/tests/variable_walls.bats` garde cette absence.
variable "sas_org" {
  type        = string
  description = "Org des sas de contribution — reçue de forge-gestures.sh (fait LCARS_SAS_ORG)"
}

# Le compte qui tient les sas : l'architecte, rôle SYSTÈME, un compte pour toute l'instance
# (⚖ architecte, 2026-11-15). Il doit être l'un des comptes que ce module crée — la précondition de
# l'adhésion le vérifie, parce qu'une adhésion à un compte absent échoue en 404, loin d'ici.
variable "sas_owner" {
  type        = string
  default     = "system_architect"
  description = "Compte de rôle système propriétaire de l'org des sas — l'architecte"
}

# PRIVÉE (⚖ architecte, 2026-11-15) : un sas porte une contribution que le capitaine n'a pas encore
# approuvée. Un non-membre voit ZÉRO d'une org privée (mesuré le 2026-08-10 sur une org de
# catalogue : 404 sur l'org, sur le dépôt, sur la création d'issue). Le siège la voit quand même :
# il est site-admin de la forge, et un site-admin passe outre les teams. Aucune adhésion n'est donc
# posée pour un humain.
resource "gitea_org" "sas" {
  name       = var.sas_org
  visibility = "private"

  # ⚠ `visibility` N'EST PAS IGNORÉE ICI, À L'INVERSE DE L'ORG DE CATALOGUE (`../forge.tf`). Là, la
  # visibilité est un réglage qu'un admin peut avoir resserré, et le re-roll ne le lui reprend pas.
  # Ici, privée est la DÉCISION : une passe qui trouve l'org publique la remet privée, parce qu'un
  # sas visible montre une contribution avant son approbation.
  lifecycle {
    ignore_changes = [repo_admin_change_team_access]
  }
}

# L'id de la team `Owners`, que Gitea crée avec l'org : même lecture, même raison et même
# `depends_on` que `data.gitea_teams.org` du module catalogue — sans lui, la source serait lue au
# plan, avant que l'org existe.
data "gitea_teams" "sas" {
  organisation = gitea_org.sas.name
  depends_on   = [gitea_org.sas]
}

# LE MINIMUM QUI PERMET DE SUPPRIMER UN DÉPÔT (⚖ architecte, 2026-11-15) : Gitea exige la
# PROPRIÉTÉ pour `DELETE /repos/{o}/{r}` (`reqOwner()`). La propriété de CETTE org, qui ne contient
# que des sas, ne porte donc que sur eux. Aucune autre team : aucun autre compte de rôle n'y écrit,
# et le compte système n'y est pas — il possède les orgs où vivent les projets, pas celle-ci.
#
# MESURÉ LE 2026-11-15 (Gitea 1.26.1), l'architecte seul dans `Owners`, sous un jeton aux scopes
# d'un rôle (`write:repository,write:issue,read:user`) : il lit et SUPPRIME un dépôt de l'org (200,
# 204) ; `system_chief` et `system_starfleet`, hors de l'org, rendent 404 en lecture comme en
# suppression. ⚠ CRÉER un dépôt de l'org exige en plus `write:organization` sur le jeton : 403 sans,
# 201 avec. La propriété donne le droit ; le scope du jeton que le système détient le borne.
#
# Le créateur — le compte du jeton master, qui joue cet apply — entre dans `Owners` par effet de
# bord. Il en sort juste après, par `demote_creator_from_owners` (`forge-gestures.sh`), qui relit
# d'abord que l'architecte y est : une org sans propriétaire ne se répare pas sans site-admin.
resource "gitea_team_membership" "sas_owner" {
  # `one()` et pas `[0]`, comme pour l'org de catalogue : une liste sans `Owners` rend `null`, et
  # l'adhésion échoue en le disant au lieu de donner l'org à la première team venue.
  team_id    = one([for t in data.gitea_teams.sas.teams : t.id if t.name == "Owners"])
  username   = var.sas_owner
  depends_on = [gitea_user.system_role]

  lifecycle {
    # ⚠ LOAD-BEARING, MESURÉ LE 2026-11-15 SUR UNE GITEA 1.26.1 (banc du ticket 185). Sans lui,
    # TOUTE modification en attente sur `gitea_org.sas` — l'org repassée privée après qu'un admin
    # l'a ouverte — diffère la lecture de `data.gitea_teams.sas` à l'apply (`depends_on`). `team_id`
    # devient alors inconnu au plan, et c'est un champ qui force le remplacement : tofu planifie de
    # DÉTRUIRE l'adhésion de l'architecte avant de la recréer, et Gitea refuse — « user is the last
    # member of owner team ». L'apply meurt, et l'org reste publique. L'id de `Owners` naît avec
    # l'org et ne change jamais : l'ignorer après la création ne perd rien.
    ignore_changes = [team_id]

    precondition {
      condition     = contains(var.system_roles, var.sas_owner)
      error_message = "sas_owner doit être l'un des comptes de rôle système que ce module crée (system_roles)."
    }
  }
}

# Ce que `forge-gestures.sh` relit après l'apply pour rétrograder le créateur : le propriétaire
# attendu a UNE écriture, celle de ce module.
output "sas_owner" {
  value = var.sas_owner
}
