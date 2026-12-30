# `src/pages/` — une page = un fichier

**Date** : 2026-08-18
**Dernière révision** : 2026-12-04
**Statut** : actif — le mode d'emploi, AVANT l'échec de build
**Référencé par** : `assets/github.io/README.md`

> Ce fichier commence par `_` **volontairement**. Astro route tout ce qui est ici — un `README.md`
> nu deviendrait la page `/README/`. Un nom préfixé `_` n'est pas routé : c'est la seule forme sous
> laquelle une note peut vivre dans ce dossier. (Mesuré : un `.md` déposé ici sort bien en page.)

## Ajouter une page

**Deux gestes, et le second n'est pas optionnel.**

1. **Poser le fichier.** `machin.astro` ici devient `/machin/`. Rien à déclarer pour ça : Astro
   route par fichier, il n'existe aucune liste de pages à construire. `.astro`, `.md`, `.mdx` et
   `.html` sont routés pareil.

2. **Le ranger dans le rail** — `../layouts/Site.astro`, tableau `PAGES` ou `MANUAL`. Le rail
   tient des **chemins du site**, pas des liens : le gabarit les compose lui-même par `u()`.

   ```js
   // une page de présentation : ses deux langues, et un libellé par langue
   { fr: '/machin/', en: '/en/thing/', label: { fr: 'Le machin', en: 'The thing' } }
   // une page de référence : en français seul, et le libellé anglais le dit
   { fr: '/machin/', label: { fr: 'Le machin', en: 'The thing (in French)' } }
   ```

   `PAGES` = ce qu'on **présente** (on déroule, le lecteur découvre).
   `MANUAL` = ce qu'on **référence** (le lecteur arrive avec une question précise).
   L'ordre du tableau est l'ordre de lecture.

**Pourquoi ce second geste existe** : le rail porte deux choses qu'un nom de fichier ne dit pas — le
groupe et l'ordre. Il reste donc écrit. Ce qui est mécanique, c'est sa **couverture** : le build
refuse dans les deux sens, une page sans entrée de rail et une entrée de rail sans page. Sans ça, la
page serait construite, servie à son URL, et absente de toute navigation — publiée et introuvable.

**Un lien interne passe TOUJOURS par `u()`** (`../lib/href.js`) — celui du rail, que le gabarit
compose, comme celui qu'une page écrit dans son corps. Le même source produit deux sites : celui de
GitHub Pages, servi sous `/LCARS-fleet/`, et celui qui part dans l'image, que le deck sert sous
`/doc/`. Un `href="/machin/"` écrit en dur est juste à la racine et faux sous une base, en silence.

## Les deux langues

Les pages de **présentation** existent en français, ici, et en anglais, sous `en/` — avec des noms
anglais (`en/crew.astro` → `/en/crew/`). Les pages de **référence** sont en français seul. Le
build tient les deux langues ensemble :

- la couverture vaut pour **tous** les dossiers : une page sous `en/` sans entrée de rail, ou une
  entrée sans page, casse le build comme une page française ;
- une entrée de `PAGES` sans sa jumelle anglaise, ou de `MANUAL` avec une, casse le build ;
- la langue, la page courante et sa jumelle sont lues dans l'URL servie, pas déclarées : le
  `current` qu'une page passe doit être son propre chemin, sinon le build casse. C'est ce qui garantit
  que la bascule de langue mène à la bonne page.

Le gabarit traduit ses propres libellés (rail, thème, pied de page) et pose `<html lang>`. Une page
anglaise qui affiche un texte lu dans le catalogue — présentation d'une carte, d'un siège — le
**cite** en français, marqué `lang="fr"` (`Seat` a la prop `lang`), et le dit : ces textes sont
écrits en français dans le catalogue, que la fleet lit elle-même, et on ne les traduit pas ici.

## Ce qu'une page peut lire

`../lib/` expose les lecteurs du vrai code — `catalogue.js` (cartes, sièges, arbres, états),
`cli.js` (les verbes de la console), `tools.js` (les outils par porteur). **Une page n'écrit jamais
un fait énumérable à la main** : elle le lit. Si la source bouge, le build casse — c'est le
comportement voulu.

## Le squelette

```astro
---
import Site from '../layouts/Site.astro';
import SectionHead from '../components/SectionHead.astro';

const sections = [{ id: 'un', label: 'Le premier point' }];
---
<Site title="LCARS — Le machin" current={/* laisser vide */ undefined} sections={sections}>
  <section id="un">
    <SectionHead id="un" title="Le premier point" cap="la ligne de sous-titre" />
    <p class="intro">…</p>
  </section>
</Site>
```

`sections` alimente le troisième groupe du rail (« Cette page »), numéroté automatiquement.
