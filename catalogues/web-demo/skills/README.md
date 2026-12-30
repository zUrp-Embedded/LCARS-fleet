# skills — les procédures montées dans les pods

**Date** : 2026-08-10
**Dernière révision** : 2026-11-15
**Statut** : actif — une skill dans ce catalogue, vendorisée telle quelle

## Ce qu'est une skill

Une **procédure nommée** qu'un agent peut charger quand il en a besoin : un dossier
`<nom>/SKILL.md`, monté en lecture seule dans le pod.

Un rôle ne les reçoit pas toutes. Il déclare celles qu'il veut, par leur nom :

```yaml
knowledge:
  skills: [deploiement, revue-securite]
```

La liste est une **liste blanche** : `[]` — ce que font `writer` et `spec-reviewer` — veut dire
qu'aucune skill n'est montée. Un nom qui ne correspond à aucun dossier ici fait échouer le
lancement du pod, en le nommant.

## La seule skill d'ici : `modern-web-guidance`

Une skill est utile quand une procédure est **longue, exacte et rejouée** : une séquence de
déploiement, une grille de revue, un rituel de mise en production. Écrite dans le prompt d'un rôle,
elle occupe son contexte à chaque tâche même quand il n'en a pas besoin. Mise ici, elle est
disponible sans être imposée.

Ce catalogue en a **une**, et il ne l'a pas écrite : **Modern Web Guidance**, les bonnes pratiques
actuelles du web (HTML, CSS, JS client), maintenues par les équipes Chrome, Edge, Firefox et MDN,
sous licence Apache-2.0. `dev` la consulte avant d'écrire, `code-reviewer` relit le diff contre
les mêmes guides.

Elle est **vendorisée telle quelle** — on ne réinvente pas la roue —, et ce dossier n'est pas
celui où on l'édite :

- `modern-web-guidance/` est l'archive npm épinglée, à l'octet, plus sa licence, aux modifications
  près de son `SKILL.md` que [`../vendor/modern-web-guidance/SKILL.md.diff`](../vendor/modern-web-guidance/SKILL.md.diff)
  déclare ;
- elle tourne **hors ligne** : son binaire et ses guides sont dans le dossier, un pod ne tire rien
  du registre ;
- `../vendor/modern-web-guidance/vendor.sh verify` refuse toute autre copie.

Comment elle est installée, et comment changer de version : le [`GUIDE.md`](../GUIDE.md) du
catalogue, section « Modern Web Guidance ».

## Ce qui distingue une skill d'un mode opératoire

Les deux sont du texte ajouté à un agent, et on les confond au début.

| | mode opératoire (`modop-bundles/`) | skill (ici) |
|---|---|---|
| Change | la **manière** de travailler | ce que l'agent **sait faire** |
| Portée | tout le travail du rôle, ou une étape | chargée quand elle sert |
| Qui décide | le rôle, ou la carte | l'agent, dans sa liste blanche |
| Exemple | travailler en test-d'abord | la procédure de mise en production |

En cas de doute : si ça décrit **comment** travailler, c'est un mode opératoire ; si ça décrit une
**tâche précise** qu'on refait à l'identique, c'est une skill.
