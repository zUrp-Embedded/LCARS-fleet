# ═══════════════════════════════════════════════════════════════════════════
# LCARS Fleet — ce que la forge PORTE DÉJÀ, module INSTANCE
#
# Même mécanique que `../existing.tf`, et elle est aussi nécessaire ICI : ce module s'applique EN
# PREMIER, donc c'est LUI qui prend le 409 d'abord sur une forge existante. Une correction qui
# n'aurait porté que sur le module catalogue n'aurait jamais été atteinte.
#
# Il sonde les COMPTES, et l'org des sas (`sas.tf`) : la seule org que ce module possède. Il ne
# sonde aucune team : `Owners` n'est pas une ressource de ce module, et l'adhésion converge à la
# création (204 sur un membre déjà là, cf. `../existing.tf`).
# ═══════════════════════════════════════════════════════════════════════════

# Le script vit dans le module parent parce qu'il est le MÊME contrat pour les deux modules, et
# qu'une seconde copie dérive. `path.module` le résout depuis l'endroit d'où l'apply est joué.
data "external" "forge" {
  program = ["${path.module}/../forge-existing.sh"]

  # Les comptes se sondent sans autorité — `/users/<login>` est public (200 anonyme, 404 sur un
  # absent). ⚠ L'ORG DES SAS, ELLE, EN EXIGE UNE : elle est PRIVÉE, et une org privée rend 404 à un
  # anonyme comme à un non-membre. Lue ainsi, une org présente serait « absente », tofu tenterait de
  # la créer, et l'apply mourrait en 409 « user already exists ». La sonde prend le jeton dans
  # l'environnement (`TF_VAR_gitea_token`, le canal que `forge-gestures.sh apply` exporte), et le
  # jeton master est site-admin : il voit l'org même hors de ses teams.
  query = {
    gitea_url = var.gitea_url
    org       = var.sas_org
    teams     = ""
    # `compact` : `builtin_human` est VIDE sur un déploiement de travail (aucun compte de démo n'y
    # est semé). Sans lui, la requête porterait une entrée vide et ferait chercher un user « ».
    users     = join(",", compact(concat([var.system_account, var.builtin_human, var.probe_account], var.system_roles)))
  }
}

locals {
  existing_users = {
    for k, v in data.external.forge.result : trimprefix(k, "user:") => v if startswith(k, "user:")
  }

  # Les deux comptes non indexés se rendent facultatifs par une carte à zéro ou une entrée — un bloc
  # `import` n'a pas de condition, mais un `for_each` vide ne produit aucun import.
  existing_system = { for k, v in local.existing_users : k => v if k == var.system_account }
  existing_human  = { for k, v in local.existing_users : k => v if k == var.builtin_human }
  existing_probe  = { for k, v in local.existing_users : k => v if k == var.probe_account }
  existing_roles  = { for k, v in local.existing_users : k => v if contains(var.system_roles, k) }

  # Carte à zéro ou une entrée, comme `existing_org` du module catalogue.
  existing_sas_org = {
    for k, v in data.external.forge.result : trimprefix(k, "org:") => v if startswith(k, "org:")
  }
}

import {
  for_each = local.existing_system
  to       = gitea_user.system
  id       = each.value
}

import {
  for_each = local.existing_human
  to       = gitea_user.human[0]
  id       = each.value
}

# Le compte des probes : une forge qui le porte deja (etat perdu, second deploiement) le reprend au
# lieu de mourir en 409 sur sa creation.
import {
  for_each = local.existing_probe
  to       = gitea_user.probe
  id       = each.value
}

import {
  for_each = local.existing_roles
  to       = gitea_user.system_role[each.key]
  id       = each.value
}

# Une forge dont l'org des sas existe déjà (état perdu, second déploiement) la reprend dans l'état au
# lieu de la recréer : l'id est numérique, comme pour l'org de catalogue.
import {
  for_each = local.existing_sas_org
  to       = gitea_org.sas
  id       = each.value
}
