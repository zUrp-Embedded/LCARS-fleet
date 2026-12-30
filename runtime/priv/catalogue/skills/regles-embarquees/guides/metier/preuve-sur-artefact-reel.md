---
name: preuve-sur-artefact-reel
description: Prouver un changement de firmware ou d'image sur l'artefact livré et sur sa cible, pas sur un simulateur ni un test hôte seul (mots-clés : test as you fly, artefact, cible, target, banc, bench, simulateur, host test, buildroot).
preuve: L
plateformes: []
---

# Une preuve se fait sur l'artefact réel

**Date** : 2026-11-22
**Dernière révision** : 2026-11-22
**Statut** : fixture — unité d'essai du générateur et du moteur, pas une règle validée ; le corpus réel est celui du ticket #188
**Référencé par** : `../../README.md`

## Énoncé

Un changement qui touche le firmware ou l'image se prouve sur l'artefact qui sera livré, construit
avec la toolchain épinglée, et joué sur sa cible : le firmware sur sa carte, l'image buildroot qui
démarre. Un test hôte prouve la logique, pas l'artefact.

## Raison

« Test as you fly » : on teste ce qui vole, et on fait voler ce qu'on a testé. Un module remplacé
par un simulateur dans les tests hôte n'est joué par aucun d'eux.

## Vérification

- Le livrable nomme l'artefact prouvé (le sha du binaire ou de l'image) et la cible où il a tourné.
- Si le code touché est remplacé par un simulateur dans les tests hôte, le livrable le dit.
