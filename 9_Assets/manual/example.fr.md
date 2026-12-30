## 1. Objet

Un ticket réel, de la demande à la pull request fusionnée. Projet : starminator. Date : 29/12/2026.
Carte : `code`.

La demande, telle que l'utilisateur l'a tapée à l'architecte du projet :

> on ajoute la licence GLPv3-or-later, et le README indique uniquement "blazing fast livestacking" sous
> starminator. on vire "installation usage etc"

## 2. Chronogramme

```
minutes     0     1     2     3     4     5
            |-----|-----|-----|-----|-----|
VOUS        #
ARCHITECTE  #######
SCOPER                 #####
ENGINEER                     ######
QUALIFIER                          ###
REVIEWER                              ##
FUSION                                   #
```

L'utilisateur est intervenu une fois, au début. Le reste s'est fait sans lui.

## 3. Déroulé

| Instant | Acteur | Action |
|---|---|---|
| 0:00 | vous | la demande |
| 1:07 | architecte | ouvre le ticket 19 |
| 1:52 | scoper | contrôle le ticket avant tout travail |
| 2:51 | engineer | commence |
| 3:44 | fleet | pousse la branche, ouvre la pull request 20 |
| 3:52 | qualifier | contrôle les preuves |
| 4:25 | reviewer | contrôle la conformité à la demande |
| 4:56 | fleet | fusionne |
| 5:02 | fleet | ferme le ticket |

## 4. Le ticket

L'architecte a lu le dépôt, puis traduit la demande. Résumé du ticket :

| Élément | Contenu |
|---|---|
| Quoi | poser la licence GPL-3.0-or-later ; réduire le README au titre et à la phrase |
| Pourquoi | le dépôt est public sans licence ; deux sections du README sont vides |
| Fini quand | `LICENSE` est le texte officiel à l'octet, `NOTICE` déclare « version 3 ou ultérieure », le README ne porte plus que le titre et la phrase |
| Limite | aucun autre fichier ne change |

Chaque critère se vérifie par une commande ou une lecture. Pour la licence : l'empreinte du fichier doit
être celle du texte publié par la Free Software Foundation.

## 5. Ce que le contrôle a relevé

Le scoper a accepté le ticket, avec une correction. L'architecte affirmait que le texte de la GPL, seul,
n'accorde pas les versions ultérieures. Le paragraphe 14 de la licence dit autre chose : si le projet ne
précise aucune version, chacun choisit celle qu'il veut. La déclaration reste nécessaire, pour une autre
raison.

L'engineer a vérifié la correction dans le texte, puis l'a suivie. Le résultat demandé n'a pas changé. La
raison écrite dans le commit est juste.

## 6. Ce que vous voyez sur la forge

| Où | Quoi |
|---|---|
| Ticket 19 | son label passe par `stage/brief-review`, `stage/build`, `stage/review`, `stage/merged` |
| Ticket 19 | l'avis du scoper, puis la note de l'engineer |
| Pull request 20 | trois fichiers : `LICENSE`, `NOTICE`, `README.md` |
| Pull request 20 | deux reviews, signées `qualifier` et `reviewer` |

Votre forge est privée. Ici, le projet est aussi publié sur GitHub :
[le commit public](https://github.com/zUrp-SoftWorks/starminator/commit/95d699a0999d391a85b1b11bc18e689294e00b37).

## 7. Ce qui change sur un autre ticket

Ce ticket est court : trois fichiers, aucun code, aucun test à jouer.

| Cas | Différence |
|---|---|
| Ticket ordinaire | 3,3 h en médiane, attentes comprises |
| Le projet a des tests | la CI les joue avant les juges, et doit être verte |
| Un juge refuse | l'engineer reprend, deux fois au plus |
| Toujours pas d'accord | l'architecte tranche, ou vous pose la question |
| Le ticket est trop flou | le scoper le renvoie à l'architecte, rien n'est produit |

Suite : [installation](setup.fr.md), puis [utilisation](usage.fr.md).
