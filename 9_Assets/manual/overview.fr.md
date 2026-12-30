## 1. Fonction

LCARS-fleet fait travailler des agents Claude Code sur vos projets, et contrôle leur travail avant de
le fusionner.

| Élément | Valeur |
|---|---|
| Entrée | une demande, dictée en langage courant |
| Sortie | une pull request fusionnée, ou une question qui vous est posée |
| Lieu | votre machine, votre forge Gitea |
| Agents | Claude Code, sur votre compte Anthropic |

## 2. Différence avec un agent seul

| Un agent seul peut | Ici | Limite |
|---|---|---|
| casser une fonction qui marchait | la CI rejoue les tests du projet avant la fusion | il faut des tests |
| annoncer un test qu'il n'a pas joué | un juge vérifie les preuves, et peut faire rejouer les tests sans le changement | il faut des tests |
| modifier ce qu'on ne lui a pas demandé | un juge compare le résultat à la demande | c'est un jugement, pas un verrou |
| oublier une décision d'une session passée | les décisions sont écrites dans les tickets et les notes du projet | ce qui n'est pas dit n'est pas écrit |

En contrepartie, un ticket demande plus de temps et plus de jetons qu'un agent seul.

## 3. Vocabulaire

Ces mots suffisent pour se servir de LCARS-fleet.

| Mot | Sens |
|---|---|
| Forge | le site web, installé chez vous, qui garde le code et l'historique ; l'équivalent de GitHub |
| Ticket | un travail à faire, écrit par l'architecte d'après votre demande |
| Pull request | le travail terminé, présenté pour contrôle avant d'entrer dans le projet |
| CI | la compilation et les tests, lancés automatiquement |
| Runner | le programme qui exécute la CI sur votre machine |
| Carte | la liste des contrôles que suit un ticket |
| Architecte | l'agent à qui vous parlez |

Le reste se lit dans [la documentation du code](../../docs/architecture.fr.md), sans obligation.

## 4. Schéma fonctionnel

```
          demande                 ticket
 VOUS ------------> ARCHITECTE ------------> SCOPER
   ^                     ^                     |
   |                     |  refus              | accord
   |                     +---------------------+
   |                     |                     v
   |                     |  2 reprises      ENGINEER
   |                     |  sans accord        |
   |                     |                     v
   |                     +------------- CI + 2 JUGES
   |                                           |
   |            pull request fusionnée         | accord
   +-------------------------------------------+
```

| Bloc | Fonction |
|---|---|
| Architecte | parle avec vous, écrit les tickets, vous appelle en cas de décision |
| Scoper | renvoie un ticket trop flou, avant toute production |
| Engineer | écrit le code et ses tests |
| CI | joue les tests du projet, sur le runner de votre forge |
| Juges | l'un vérifie les preuves, l'autre la conformité à la demande |

Ce parcours est celui d'une carte. Une carte fixe les étapes, les juges et la CI. D'autres sont livrées :
documentation, exploration, notes de travail. Elles n'ont pas de juge. Vous choisissez la carte du projet à
sa création.

## 5. Caractéristiques de fonctionnement

| Paramètre | Min | Typ | Max | Unité |
|---|---:|---:|---:|---|
| Durée d'un ticket livré (1) | 0,5 | 3,3 | 19 | h |
| Tickets simultanés par projet | 1 | 5 | 15 | |
| Reprises avant de vous appeler | | | 2 | |
| Jetons consommés par ticket | | n.c. | | |

(1) De l'ouverture à la fusion, attentes comprises : 10e, 50e et 90e centiles de 599 tickets de 4
projets, relevés le 30/12/2026 sur une machine.

n.c. : non caractérisé. La consommation est imputée à votre compte Anthropic.

## 6. Garanties

| Propriété | Mécanisme |
|---|---|
| L'auteur ne fusionne pas son travail (1) | il n'a ni jeton de forge, ni droit de pousser |
| L'auteur ne se juge pas | les juges sont d'autres agents, sous d'autres comptes |
| Un juge en désaccord bloque la fusion | l'accord de tous les juges de la carte est exigé |
| Une coupure ne perd pas l'état d'un ticket | il est écrit sur la forge |
| La fleet publie seulement où vous l'autorisez | vous liez vous-même chaque dépôt GitHub ou GitLab |

(1) Sauf l'architecte du projet `lcars-fleet`, le code de la fleet elle-même : [isolation](../../docs/isolation.fr.md).

## 7. Valeurs limites

Au-delà, le comportement n'est pas garanti.

| Limite | Conséquence |
|---|---|
| Machine partagée ou exposée à internet | déconseillé : réseau de confiance seulement |
| Machine qui contient vos données personnelles | déconseillé : préférez une machine ou une distribution dédiée |
| Projet sans tests | la CI et le juge des preuves n'ont rien à mesurer |
| Demande sans critère de fin | le scoper la renvoie |

Les agents peuvent joindre internet et votre réseau local, et lire le login Claude qu'ils utilisent.

## 8. Ce qu'il ne fait pas

- Il ne garantit pas un code sans défaut. Sur une carte avec juges, d'autres agents que l'auteur l'ont jugé.
- Il ne fonctionne qu'avec Claude Code et Gitea.
- Il ne s'installe pas directement sous Windows ou macOS. Windows passe par WSL 2.

## 9. Suite

- [Exemple : un ticket réel, du début à la fin](example.fr.md)
- [Installation](setup.fr.md)
- [Utilisation](usage.fr.md)
- [Le code et sa documentation](../../README.fr.md)
