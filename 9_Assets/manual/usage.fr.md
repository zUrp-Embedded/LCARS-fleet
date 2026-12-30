## 1. Accès

| Accès | Adresse | Usage |
|---|---|---|
| Tableau de bord | `http://<adresse>:20999` | consoles, état de la fleet, documentation |
| Forge | `http://<adresse>:21000` | tickets, pull requests, CI |
| SSH, conteneur avec `--bench` | `ssh captain@<adresse> -p 2222` | le même terminal, sans navigateur |

L'installeur affiche les ports réels.

## 2. Commandes

| Commande | Effet |
|---|---|
| `fleet start` | démarre la fleet |
| `fleet status` | montre son état et ses agents |
| `fleet stop` | l'arrête ; le travail reprend au démarrage suivant |
| `fleet restart` | l'arrête et la redémarre |
| `lcars list` | liste les agents en vie |
| `lcars attach <agent>` | ouvre le terminal d'un agent ; Ctrl-b puis d pour en sortir |

## 3. Premier projet

1. Dans le tableau de bord, groupe `Fleet`, ouvrez `starfleet`, l'agent d'accueil.
2. Demandez un projet : un nom, et ce qu'il doit faire. Un dépôt existant s'importe de la même façon.
3. Choisissez une carte parmi celles qu'il présente. Elle fixe les juges et la CI.
4. L'architecte du projet apparaît dans le tableau de bord. Ouvrez-le et dictez votre première demande.

## 4. Demander un travail

Une demande utile contient quatre choses.

| Élément | Exemple |
|---|---|
| Résultat | « La commande `export` produit un fichier CSV. » |
| Raison | « Le tableur du client ne lit pas le JSON. » |
| Critère de fin | « Un fichier de 10 000 lignes s'ouvre sans erreur. » |
| Limite | « On ne touche pas au format JSON existant. » |

Un ticket porte un seul résultat. L'architecte écrit le ticket et vous dit son numéro.

## 5. États d'un ticket

L'état se lit dans les labels de l'issue, sur la forge.

| Label | Signification | À faire |
|---|---|---|
| `lcars-in-flight` | un agent travaille | rien |
| `wait/ci` | la CI tourne | rien |
| `wait/depends` | un autre ticket doit finir avant | rien |
| `wait/capacity`, `wait/role` | trop de tickets, ou agent occupé | rien |
| `stage/review` | les juges examinent | rien |
| `lcars-awaits-arch` | une décision est attendue | parler à l'architecte |
| `lcars-awaits-toolchain` | un outil est à installer | approuver ou refuser la demande |
| `stage/merged` | livré | relire si vous voulez |
| `stage/explored` | exploration finie, gardée sur sa branche | lire la note de résultat |
| `stage/retired` | abandonné ou remplacé | rien |

Les avis des juges sont des reviews de la pull request. Vous pouvez y ajouter la vôtre.

## 6. Quand la fleet s'arrête sur un ticket

| Cause | Ce que fait l'architecte |
|---|---|
| Le ticket ne peut pas être exécuté | il le réécrit, ou vous pose une question |
| Deux reprises sans accord | il tranche, ou vous demande |
| La CI échoue pour une raison extérieure | il la relance |

Les autres tickets continuent.

## 7. Dépannage

| Symptôme | Cause probable | Remède |
|---|---|---|
| `fleet start` refuse, ou aucun agent ne répond | login Claude absent ou expiré | `CLAUDE_CONFIG_DIR=~/.claude-pods claude auth login`, puis `fleet restart` |
| `fleet start` refuse le compte | vous êtes l'administrateur | se connecter en `captain` |
| Un ticket ne part pas | ticket bloquant, ou capacité atteinte | lire le label `wait/…` |
| La CI ne démarre pas | aucun runner enregistré | page Actions de la forge |
| Le tableau de bord ne répond pas | conteneur arrêté | `deploy/container status` |

| Diagnostic | Commande |
|---|---|
| Conteneur | `deploy/container status` : 0 sain, 1 dégradé, 2 en panne |
| Journal du conteneur | `deploy/container logs` |
| Installation dans le système | `deploy/workstation doctor`, par `sudo` |
| Avertissements et erreurs de la fleet | fichier `~/.lcars/log/fleet.log` |

Les commandes `deploy/…` se lancent depuis le dossier d'[installation](setup.fr.md), § 6.

## 8. Défauts connus

| Réf. | Défaut | Contournement |
|---|---|---|
| E1 | v0.9-beta8 : `lcars catalogue install` échoue | corrigé dans le code du dépôt ; les catalogues livrés n'en dépendent pas |
| E2 | les agents peuvent joindre internet et le réseau local | réseau de confiance, machine dédiée |

La liste complète est au paragraphe « Errata » du [README](../../README.fr.md).

## 9. Référence

Une fleet installée sert sa propre documentation, construite depuis son code : `Doc` dans le tableau de
bord. Elle liste les commandes, les outils des agents et les cartes de votre version. Ses pages de référence
sont en français.
