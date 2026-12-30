---
name: regles-embarquees
description: |
  Les règles du métier de l'embarqué (firmware, image, plateforme comme ESP-IDF) : chacune dit ce qu'il faut faire (énoncé), d'où vient la règle (raison) et comment on décide qu'elle est tenue (vérification). À chercher AVANT d'écrire, de briefer ou de juger un changement de firmware ou d'image.
  Ne sert pas pour : le web, le backend, l'outillage sans lien avec une cible embarquée.
---

# Règles embarquées

Un corpus de règles, une par unité, servi hors ligne par un moteur installé avec cette skill.
Chaque unité porte un `name` (l'identifiant à citer), une `description` (sa ligne d'index), le
niveau de preuve attendu (`preuve` : `M` une garde mécanique, `T` des tests, `L` la lecture d'un
juge) et les `plateformes` qu'elle vise (aucune pour une règle de métier).

## 1. Chercher

Une requête de **2 à 5 mots**, sur ce que le changement touche : un mécanisme, un composant, un
risque (`watchdog panic`, `nvs flash`, `etat sur`, `artefact cible`). Les accents sont facultatifs ;
les mots-clés des descriptions sont en français et en anglais.

```sh
DISABLE_TELEMETRY=1 node "$LCARS_SKILLS_PLUGIN_DIR/skills/regles-embarquees/modern-web.mjs" search "<requête>"
```

Le moteur rend `[{ "id", "description" }, ...]`, la plus pertinente d'abord. Jugez par la
`description`. Un `[]`, ou des descriptions sans rapport : reformulez une fois avec le nom du
composant ou du mécanisme, puis passez à la liste complète.

```sh
DISABLE_TELEMETRY=1 node "$LCARS_SKILLS_PLUGIN_DIR/skills/regles-embarquees/modern-web.mjs" list
```

## 2. Lire la règle

```sh
DISABLE_TELEMETRY=1 node "$LCARS_SKILLS_PLUGIN_DIR/skills/regles-embarquees/modern-web.mjs" retrieve "<name>"
```

Plusieurs `name` se passent séparés par des virgules. Le moteur rend l'unité telle qu'elle est
écrite : son frontmatter, puis `## Énoncé`, `## Raison` et `## Vérification`. Si la sortie dépasse
9,5 Ko, il l'écrit dans un fichier temporaire et donne son chemin : lisez ce fichier en entier.

## 3. S'en servir

- **Pour produire** : l'énoncé dit ce que le changement doit tenir, la vérification dit sur quoi il
  sera jugé. Un livrable qui applique une règle la cite par son `name`.
- **Pour juger** : chaque puce de `## Vérification` est un critère décidable ; la `preuve` dit le
  niveau qu'on attend du livrable.
- Une règle qui ne s'applique pas au changement ne s'applique pas : ne l'invoquez pas pour la forme,
  et n'inventez pas une règle qu'aucune `retrieve` n'a rendue.

## Lancer le moteur

- **Toujours par `node`, tel qu'écrit ci-dessus**, jamais par `npx` ni `pnpx` : ils tireraient un
  autre paquet du registre. En demandant une permission, nommez cette commande, jamais `node *`.
- **Aucun réseau** : le moteur et ses règles sont installés avec la skill. N'en demandez pas.
- **Gardez `DISABLE_TELEMETRY=1` sur chaque appel.** Sans lui, le moteur tente d'envoyer à Google
  (`play.googleapis.com`) des données d'usage, dont le texte de chaque recherche.
