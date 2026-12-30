---
name: mutants-tous-tues
description: Chaque mutant déclaré pour un firmware est tué par les suites de tests, et un survivant fait échouer la suite (mots-clés : mutation testing, mutant, survivor, survivant, kill, preuve qui mord).
preuve: M
plateformes: []
---

# Tous les mutants sont tués

**Date** : 2026-11-22
**Dernière révision** : 2026-11-22
**Statut** : fixture — unité d'essai du générateur et du moteur, pas une règle validée ; le corpus réel est celui du ticket #188
**Référencé par** : `../../README.md`

## Énoncé

Chaque mutant déclaré pour le firmware est tué par au moins un test, et un mutant qui survit fait
échouer la suite.

## Raison

Un test qui passe avec et sans le code qu'il garde ne prouve rien : seul le mutant tué montre que
le test mord.

## Vérification

- Garde mécanique : le script de mutation sort en échec sur un survivant, et la CI le joue.
