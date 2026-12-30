# Site vitrine LCARS

**Date** : 2026-08-05
**Dernière révision** : 2026-12-30
**Statut** : actif — la doc du deck, construite depuis le code du produit
**Référencé par** : `deploy/modules.d/44-media.sh`, `deploy/pack.sh`, `assets/github.io/src/pages/_README.md`

La doc du deck : treize pages, construites par Astro, servies par le deck sous `/doc/`. Le site est
**bilingue** : les cinq pages de présentation existent en français et en anglais, les trois pages de
référence (manuel, outils, catalogues) en français seul.

## La pile

Trois choses, et rien d'autre :

| | |
|---|---|
| **Astro 5** | générateur statique — zéro JS envoyé au navigateur, pas de framework d'interface |
| **js-yaml** | pour lire les YAML du catalogue |
| **Node 24** | la version que l'installeur épingle (`PROV_NODE_PIN`, `deploy/installer-constants.env`) |

Pas de CMS, pas de base, pas d'API : le build lit des fichiers du dépôt et écrit du HTML.

## Ce qu'il LIT — dans le vrai code, jamais recopié

C'est la propriété qui justifie que ce site vive dans le dépôt du produit : **même arbre, même
commit**, donc il ne peut pas décrire une autre version que celle qui est là. Pas d'épinglage à
tenir, pas de snapshot à resynchroniser, pas d'affichage de fraîcheur à maintenir.

| source | ce qu'on en tire |
|---|---|
| `runtime/priv/catalogue/workflow/workflow_maps/` | les cartes, avec la `presentation:` que le catalogue écrit déjà pour un humain |
| `runtime/priv/catalogue/cap_profile/cap-profiles/` | les sièges — champs **structurels** seulement |
| `runtime/priv/catalogue-system/cap_profile/cap-profiles/` | les rôles de mécanique, comptés |
| `runtime/priv/workflow/schema/gate-decision.json` | les verdicts, lus dans l'`enum` |
| `runtime/lib/fleet/catalogue.ex` | les 13 arbres d'un catalogue, les générations d'API, le nom réservé, les surcharges fines |
| `runtime/lib/fleet/layout.ex` | où vivent les catalogues |
| `runtime/bin/lcars`, `runtime/bin/fleet` | les verbes de la console, et les trois états d'un catalogue |
| `runtime/lib/fleet/mcp/pod_tools*.ex` | les outils, par porteur |
| `runtime/bin/claude_launch.sh` | la frontière vendor |

**Ce qui n'est JAMAIS lu** : le texte de prompt des cap-profiles. C'est du package SP, écrit en
français pour calibrer un comportement agentique, explicitement hors périmètre de publication.

### Les gardes — le build ÉCHOUE plutôt que de mentir

Elles ne sont pas décoratives : elles ont attrapé trois dérives réelles le 2026-08-18, sur un site
que personne ne construisait plus.

- un **arbre** ajouté à `Fleet.Catalogue` sans libellé ici → build rouge, plutôt qu'un nom d'atome
  affiché en public ;
- un **verbe** de la console sans prose, ou une prose sans verbe → build rouge, dans les deux sens ;
- un **attribut** disparu du code (`@active_catalogues_basename`, mort avec le modèle d'activité)
  → build rouge, avec le nom de ce qui manque.

Corollaire assumé : déplacer ou renommer le catalogue **casse ce build**. C'est voulu. Une plaquette
qui ne trouve plus ce qu'elle décrit doit échouer bruyamment, pas servir la version d'avant.

## Ce qu'il CRÉE

`dist/` — 13 pages HTML statiques, une URL par dossier. En français, sous la base du build (`/doc/` sur le deck) :

    /            l'entrée            /catalogues/     machine et métier
    /equipage/   les sièges          /mecaniques/     du brief au livrable
    /manuel/     la console          /outils/         les outils par porteur
    /mettre-en-route/                /travailler-avec/

En anglais, sous `/en/`, les cinq pages de présentation :

    /en/                 l'entrée     /en/how-it-works/    du brief au livrable
    /en/crew/            les sièges   /en/working-with/    travailler avec
    /en/getting-started/ mettre en route

Chaque page de présentation porte, dans le rail, le lien vers sa jumelle de l'autre langue. Depuis
une page anglaise, le rail mène aussi aux trois pages de référence, et leur libellé dit qu'elles sont
en français. Les textes lus dans le catalogue (présentation des cartes, des sièges) sont écrits en
français dans leur source, que la fleet lit elle-même : une page anglaise les **cite** tels quels,
marqués `lang="fr"`, et le dit.

`public/` est **entièrement généré** par `scripts/collect-assets.mjs`, qui recopie
`assets/avatars/`, `assets/favicon/` et la feuille depuis leurs propriétaires. Les dupliquer sous le
site en ferait un second exemplaire, qui divergerait le jour où l'un des deux serait corrigé.

`node_modules/`, `dist/` et `public/` sont gitignorés.

## Ajouter une page

Le mode d'emploi complet vit dans [`src/pages/_README.md`](src/pages/_README.md) — là où le geste se
fait. En deux lignes : **poser le fichier** (`src/pages/machin.astro` → `/machin/`, aucune liste de
pages à construire nulle part ; sa version anglaise sous `src/pages/en/`), puis **le ranger dans le
rail** (`src/layouts/Site.astro`, `PAGES` avec ses deux langues ou `MANUAL`). Le second geste
n'est pas optionnel et le build le vérifie dans les deux sens : le rail porte le groupe et l'ordre de
lecture, qu'un nom de fichier ne dit pas.

## Où il se bâtit

Deux gestes le bâtissent, par `npm ci` puis `npm run build`, à la base `LCARS_SITE_BASE` (`/doc/` par
défaut) :

- **`deploy/modules.d/44-media.sh`**, à l'installation depuis les sources, avec le node que
  `16-node.sh` pose ; il pose ensuite `dist/` là où le deck le sert ;
- **`deploy/pack.sh`**, quand il assemble un kit : le kit emporte `dist/`, et `44-media.sh` le pose
  sans rien rebâtir.

## Comment le faire tourner en local

    cd assets/github.io
    npm ci
    npm run build      # -> dist/
    npm run preview    # sert dist/ localement

    npm run dev        # rechargement à chaud pendant l'écriture

`prebuild`/`predev` jouent `collect-assets.mjs` : rien à copier à la main.
