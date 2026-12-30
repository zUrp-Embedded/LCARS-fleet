# catalogues/ — les catalogues métier

**Date** : 2026-08-10
**Dernière révision** : 2026-11-23
**Statut** : actif
**Référencé par** : `deploy/installer-constants.env` (`PROV_EMBEDDED_ROOT`), `runtime/services/forge-gestures.sh` (`apply`)

## Ce que c'est

Un **catalogue** est le métier que la flotte exécute : les rôles, ce qu'ils ont le droit de faire,
les pipelines, qui juge quoi, et les prompts qui donnent à chaque rôle sa compétence. Le runtime
n'en connaît aucun : il exécute celui qu'on lui désigne.

```
LCARS_CATALOGUE_ROOT=/chemin/vers/un/catalogue
```

Une variable, un catalogue entier. Chaque arbre en dérive son sous-chemin.

## Ce qu'il y a ici

| Dossier | Ce que c'est |
|---|---|
| `embedded/` | Catalogue **µC** de la release — **généré**, jamais écrit à la main : le soft sans système d'exploitation entre le code livré et le matériel (bare metal, ou un RTOS lié dans le binaire). |
| `embedded-overlay/` | Ce qui sépare `embedded` de `fleet`, et son générateur. |
| `web-demo/` | Catalogue **dev web** de démonstration — quatre rôles, trois pipelines, ses avatars. Écrit pour être lu et repris : chaque fichier explique ses choix. |

Il s'appelle `web-demo` et non `web` parce que le déploiement le **repose à chaque apply** dans
l'espace personnel du compte master, et que `web` est le nom qu'un vrai catalogue métier voudra
prendre. Un nom qui dit « démonstration » pousse au fork plutôt qu'à l'installation.

Le catalogue **de référence** de LCARS n'est pas ici : il vit dans `priv/catalogue/`, parce qu'il
est celui que le release embarque. C'est ce qui le rend insupprimable, et c'est un choix — garantir
qu'un catalogue valide existe toujours. Une garantie de disponibilité, pas une autorité : il reste
un pair, et un rôle ou une carte d'un autre catalogue ne s'y résout jamais.

## Deux classes de catalogues

**Les catalogues de la release** : `fleet` (`priv/catalogue/`) et `embedded`. Chaque déploiement
les installe (`apply`) — leur org, leurs comptes de rôle, leurs teams, leur source sur leur
branche du magasin `lcars/_catalogues` — depuis l'arbre que la release porte, et les met à jour
avec elle. Personne n'a à les installer, ni à les réinstaller : ils suivent la release.

**Les catalogues d'un opérateur**, et `web-demo` en est un : une graine. Ce que l'image transporte
ici en dehors d'`embedded` est déposé sur la forge à chaque apply et **installé par personne**. Un
catalogue devient installé quand un admin joue `lcars catalogue install <nom>` : le geste crée son
org et ses comptes de rôle, et pousse sa source sur sa branche du magasin. **C'est cette
branche-là qui signe l'installation** — le matériel présent sur un conteneur n'en est qu'un cache,
reconvergé à chaque démarrage.

Pour eux, un seul verbe : réinstaller, c'est mettre à jour. Et jamais de mise à jour automatique.

## `embedded`, un catalogue généré

`embedded` est un catalogue ordinaire, lu seul : le runtime, `verify` et l'installation ne savent
pas qu'il est dérivé, et un catalogue n'hérite jamais d'un voisin. Il est produit depuis `fleet`
et l'overlay `embedded-overlay/` :

- `embedded-overlay/files/` porte les fichiers qui s'**ajoutent** à `fleet` et ceux qui en
  **remplacent** un en entier — aucune fusion clé par clé ;
- `embedded-overlay/overlay.yaml` liste les chemins **retirés**, et **épingle** chaque
  remplacement par l'empreinte du fichier de `fleet` qu'il remplace.

Ses projets prennent, pour l'instant, le gabarit de projet de `fleet` : `embedded` ne porte pas de
`project_template/`, et un catalogue sans gabarit fait naître ses projets de celui de la release.

### Changer `embedded`

On ne touche jamais `embedded/` : on change `fleet` ou l'overlay, puis on régénère, et l'on commite
les deux dans la même PR. Depuis la racine du dépôt :

```bash
cd runtime && LCARS_TOOL_EVAL=1 mix run --no-start ../catalogues/embedded-overlay/generate.exs
```

- **Un fichier partagé** (une méthode, une carte générique) : on l'édite dans `fleet`, on régénère ;
  la PR montre le changement deux fois, dans `fleet` et dans `embedded`.
- **Un écart propre au µC** : on l'édite dans `embedded-overlay/files/` (ou `overlay.yaml` pour un
  retrait), on régénère.
- **Un fichier de `fleet` qu'`embedded` remplace** : le générateur **refuse** et n'écrit rien. Il
  nomme le fichier, l'empreinte épinglée et l'empreinte actuelle. On relit le remplacement, on y
  reporte ce qui doit l'être, puis on ré-épingle.

Le générateur refuse aussi toute matière de harnais dans sa sortie (`CLAUDE.md`, `CLAUDE.local.md`,
`.claude`, à toute profondeur) : aucune livraison ne peut la porter, et la seule sortie est un
retrait dans l'overlay. Oublier de régénérer n'est pas possible en silence : un témoin de la CI
(`runtime/test/fleet/catalogue_embedded_test.exs`) régénère et compare à l'arbre commité, à
l'octet près, et son refus donne la commande.

## Prendre celui-ci et en faire le sien

```bash
# depuis la RACINE du dépôt :
cp -r catalogues/web-demo /chemin/vers/mon-catalogue
# éditez, puis — depuis `runtime/`, la racine Mix :
mix lcars.catalogue.verify /chemin/vers/mon-catalogue
```

La commande rejoue les contrôles de catalogue que le démarrage exécute, sans démarrer de flotte.
Ce sont, dans l'ordre, les étapes que son refus nomme :

<!-- catalogue-verify-stages : la liste des étapes de runtime/lib/fleet/application/catalogue_verify.ex,
tenue égale à celle-ci par runtime/test/fleet/application/catalogue_verify_docs_test.exs -->
- `catalogue manifest` — le manifeste ; s'il est refusé, rien d'autre ne tourne ;
- `cap-profile image` — les rôles, gelés en image ;
- `sp-builder image` — leurs prompts, gelés de même ; si l'une des deux images est refusée, les
  étapes suivantes ne tournent pas ;
- `canon spawn-proof` — la preuve que chaque rôle peut être lancé, et qu'il reçoit le socle de
  posture sans qu'un fichier du catalogue le remplace ;
- `cards + structural roles` — la cohérence des cartes et des rôles structurels ;
- `cards -> roles` — chaque rôle qu'une carte nomme existe, dans le catalogue ou dans le système ;
- `business catalogue advice` — un avis, pas un refus, quand aucun rôle du catalogue n'est un juge.
<!-- /catalogue-verify-stages -->

Elle rend `0` ou `1`.

C'est le contrat de sortie : si elle passe, la flotte démarre dessus.

## Ce qui n'est PAS un catalogue

Sous `priv/`, trois choses restent au runtime et ne se remplacent pas :

- `priv/*/schema/` — les contrats contre lesquels un catalogue est validé ;
- `priv/cap_profile/baseline/` — les planchers qu'un catalogue ne peut pas abaisser ;
- le **socle de posture**, que déclare le catalogue système (`priv/catalogue-system/sp_builder/socle.yaml`) :
  - les blocs `core/evidence` (tout rôle), `core/judge-verdict` (tout rôle qui juge) et
    `core/producer-output` (tout rôle de capacité `producer`) ;
  - le mode opératoire `adresser-un-agent` (tout rôle).

La règle est la même pour les trois : **ce qu'un opérateur ne doit pas pouvoir remplacer est un
contrat, et un contrat qu'on peut remplacer ne contraint rien.**

Le socle atteint chaque rôle de chaque catalogue installé, brouillon écrit à la main compris :
la composition du prompt ajoute ce qui revient au rôle et qu'il ne porte pas. Ce que l'auteur d'un
catalogue ne peut pas faire, et que `verify` comme le démarrage refusent (étape `canon spawn-proof`,
le message nomme le catalogue, le rôle et l'élément) :

- poser un fichier au chemin d'un élément du socle (`sp_builder/sp_blocks/core/evidence.md`,
  `cap_profile/modop-bundles/adresser-un-agent/sp.md`…) — il ne serait jamais lu ;
- retirer le mode opératoire du socle à un rôle : le nommer dans un `incompatible:`, ou livrer un
  `sp_template.eex` qui ne rend pas `@modop_fragments`.

Il reste libre d'ajouter par-dessus : ses propres blocs, ses modes opératoires, ses brouillons. Un
catalogue durcit le socle, il ne l'assouplit pas.
