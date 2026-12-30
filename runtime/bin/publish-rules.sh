#!/usr/bin/env bash
# PROD — what is INTERNAL to the fleet and never leaves with a publication, sourced by `lcars`
#
# No body: sourcing it reads the machine's facts (`facts.sh`) and defines SYSTEM_EMAIL and the three
# rules below. `lcars publish link` judges the public identity with them, `lcars publish run` the
# message of the published commit.

# ⚖ Decision 3 : le compte systeme est un FAIT de la machine. Le voisin resout le checkout, la
# racine du produit resout la machine — voir `lcars-toolchain-converge` pour le pourquoi des deux.
_PUBLISH_RULES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FACTS_SH="${LCARS_FACTS_SH:-$_PUBLISH_RULES_DIR/../services/lib/facts.sh}"
[[ -r "$FACTS_SH" ]] || FACTS_SH=/opt/lcars/services/lib/facts.sh
# shellcheck source=../services/lib/facts.sh
. "$FACTS_SH"
# shellcheck disable=SC2034  # read by whoever sources this file (lcars), not here
SYSTEM_EMAIL="$LCARS_SYSTEM_ACCOUNT@lcars.local"

# ⚠ INTERNE = TOUTE ADRESSE QUI NE PEUT ÊTRE L'IDENTITÉ PUBLIQUE DE PERSONNE : le domaine de la forge
# locale, l'adresse système, et une adresse SANS DOMAINE ROUTABLE (pas de point après le `@`).
# `captain@Nico-SuperCharged` — l'identité de l'hôte, qui a signé tous les livrables d'un banc le
# 2026-09-23 — passait pour humaine et serait partie telle quelle vers la forge publique.
internal_ident_re() { # <system_email>
  printf '@lcars\.local|%s|@[^.@]+$' "$(printf '%s' "$1" | sed 's/[.[\*^$]/\\&/g')"
}
is_internal_email() { # <email> <system_email> — capturer, puis tester (MUR I16)
  local trouve
  trouve="$(printf '%s\n' "$1" | grep -iE "$(internal_ident_re "$2")" || true)"
  [[ -n "$trouve" ]]
}
# Un trailer de role de la forge interne, ou une adresse de son domaine, dans un message.
internal_msg_re() { printf 'Co-authored-by:\s*LCARS-|@lcars\.local'; }
