---
name: twdt-avec-init-et-panic
description: Le chien de garde des tâches ESP-IDF est configuré avec INIT et PANIC, faute de quoi la carte se fige sans rien dire (mots-clés : watchdog, TWDT, task watchdog, esp_task_wdt, INIT, PANIC, freeze, sdkconfig).
preuve: M
plateformes: [esp-idf]
---

# Le chien de garde des tâches a INIT et PANIC

**Date** : 2026-11-22
**Dernière révision** : 2026-11-22
**Statut** : fixture — unité d'essai du générateur et du moteur, pas une règle validée ; le corpus réel est celui du ticket #188
**Référencé par** : `../../README.md`

## Énoncé

Le chien de garde des tâches est démarré par la configuration (`CONFIG_ESP_TASK_WDT_INIT=y`) et
redémarre la carte quand il expire (`CONFIG_ESP_TASK_WDT_PANIC=y`).

## Raison

Sans PANIC, une tâche bloquée ne produit qu'une ligne de journal, et la carte reste figée sans que
rien ne le signale.

## Vérification

- Garde mécanique : le sdkconfig produit par le build porte les deux options, et la CI le lit.
