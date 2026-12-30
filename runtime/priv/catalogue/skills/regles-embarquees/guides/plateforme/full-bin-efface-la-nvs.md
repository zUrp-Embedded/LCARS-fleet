---
name: full-bin-efface-la-nvs
description: Flasher l'image -full.bin en 0x0 efface la NVS alors que flash_args la garde, et le livrable qui fait flasher la carte dit laquelle des deux il emploie (mots-clés : flash, esptool, full.bin, 0x0, flash_args, NVS, erase, partition).
preuve: L
plateformes:
  - esp-idf
---

# L'image complète efface la NVS

**Date** : 2026-11-22
**Dernière révision** : 2026-11-22
**Statut** : fixture — unité d'essai du générateur et du moteur, pas une règle validée ; le corpus réel est celui du ticket #188
**Référencé par** : `../../README.md`

## Énoncé

L'image `-full.bin` écrite en `0x0` remplace toute la flash, NVS comprise ; `flash_args` n'écrit
que le bootloader, la table de partitions et l'application. Le livrable qui fait flasher une carte
dit laquelle des deux il emploie.

## Raison

Une carte reflashée avec l'image complète perd ses réglages, et l'essai qui suit part d'une NVS
vierge sans que personne l'ait voulu.

## Vérification

- Le livrable nomme la commande de flashage et dit si elle garde la NVS. Oui / non.
