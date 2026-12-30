---
name: verification-par-un-autre-que-l-auteur
description: Les tests qui prouvent un changement de firmware sont conçus avant le code, et par un autre que son auteur (mots-clés : IV&V, independance, test-first, auteur, juge, reviewer).
preuve: L
plateformes: []
---

# Un autre que l'auteur conçoit la preuve

**Date** : 2026-11-22
**Dernière révision** : 2026-11-22
**Statut** : fixture — unité d'essai du générateur et du moteur, pas une règle validée ; le corpus réel est celui du ticket #188
**Référencé par** : `../../README.md`

## Énoncé

La vérification d'un changement de firmware est conçue avant le code, et par un autre que celui qui
l'écrit : l'auteur ne choisit pas seul ce qui prouvera qu'il a raison.

## Raison

Un auteur teste ce qu'il a pensé à faire, et passe à côté de ce qu'il n'a pas vu. Les cas qu'il
oublie dans le code, il les oublie aussi dans ses tests.

## Vérification

- Les critères d'acceptation existent avant le premier commit du changement. Oui / non.
- Celui qui juge la preuve n'est pas celui qui a écrit le code. Oui / non.
