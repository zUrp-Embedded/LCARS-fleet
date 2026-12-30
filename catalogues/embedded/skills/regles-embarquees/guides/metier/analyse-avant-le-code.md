---
name: analyse-avant-le-code
description: Avant de construire, le brief d'un changement de firmware dit ce qu'il touche, comment il peut tomber en panne et quel est l'état sûr (mots-clés : hazard analysis, FMEA, AMDEC, failure mode, mode de panne, safe state, fail-safe).
preuve: L
plateformes: []
---

# L'analyse vient avant le code

**Date** : 2026-11-22
**Dernière révision** : 2026-11-22
**Statut** : fixture — unité d'essai du générateur et du moteur, pas une règle validée ; le corpus réel est celui du ticket #188
**Référencé par** : `../../README.md`

## Énoncé

Le brief d'un changement de firmware dit ce que le changement touche, les modes de panne qu'il
ouvre, et l'état sûr où la carte se met quand l'un d'eux arrive : actionneurs coupés, sorties au
repos, rien d'écrit à moitié.

## Raison

Une panne que personne n'a nommée avant le code n'a pas de garde : elle se découvre sur la carte,
quand l'actionneur reste collé.

## Vérification

- Le brief liste les modes de panne du changement. Oui / non.
- Pour chacun, il nomme l'état sûr et ce qui y amène la carte. Oui / non.
