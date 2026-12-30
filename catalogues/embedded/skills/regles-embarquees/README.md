# regles-embarquees — le moteur de Modern Web Guidance, servant nos règles

**Date** : 2026-11-22
**Dernière révision** : 2026-11-22
**Statut** : actif — l'outil est livré ; son corpus est un jeu de fixtures, et aucun rôle ne déclare la skill
**Référencé par** : `SKILL.md`, `../../vendor/modern-web-guidance/vendor.sh`, `runtime/test/crosscutting/fleet_regles_embarquees.bats`

Une skill du catalogue `fleet` qui sert des **unités de règle** à nous, hors ligne, par le moteur
d'exécution de Modern Web Guidance (MWG) : les commandes `search`, `retrieve` et `list` du
`SKILL.md`. Le moteur est l'archive npm de Google, reprise telle quelle ; ce qu'il sert est
construit par un générateur à nous, `genere-index.mjs`. Le build de MWG n'est pas repris (chemin (b)
de `05-CLONE-EMBARQUE.md` §2.6, décision de l'architecte du 2026-11-22).

## 1. Ce qui est où

| chemin | quoi | à qui |
|---|---|---|
| `SKILL.md` | ce que l'agent lit : les trois commandes, et comment s'en servir | à nous |
| `modern-web.mjs`, `search.mjs`, `package.json` | le moteur : le CLI, la recherche, sa version | MWG 1.0.0, à l'octet |
| `LICENSE`, `THIRD_PARTY_NOTICES` | la licence Apache-2.0 et les avis tiers du paquet | MWG 1.0.0, à l'octet |
| `guides/<couche>/<name>.md` | les unités, telles qu'elles sont écrites : ce que `retrieve` rend | à nous |
| `gen/` | l'index que le moteur lit, construit depuis les unités | généré |
| `../../vendor/modern-web-guidance/pin` | l'épingle : version, sha1 et intégrité sha512 du registre, fichiers repris | à nous |
| `../../vendor/modern-web-guidance/vendor.sh` | tient le moteur contre l'archive épinglée | à nous |
| `../../vendor/modern-web-guidance/genere-index.mjs` | le générateur de `gen/` et `guides/` | à nous |

**Le corpus d'ici est un jeu de fixtures** : six unités écrites pour éprouver le générateur et le
moteur (leur `**Statut**` le dit). Ce n'est pas le corpus réel du ticket #188, que le capitaine n'a
pas validé. Le jour où il l'est, l'index se régénère depuis lui (§3), et un rôle peut déclarer la
skill (§6).

## 2. Ce qu'est une unité

Un fichier par règle, `<couche>/<name>.md`, au format de `05-CLONE-EMBARQUE.md` §3.4 (atelier,
`beyond_#8/chantier-skills-catalogue-2026-11-12/`). `<couche>` vaut `metier`, `plateforme` ou
`projet`.

- **Le frontmatter**, ces quatre champs et aucun autre : `name` (le nom du fichier, l'identifiant que
  le juge cite), `description` (une ligne : ce que `search` et `list` rendent), `preuve` (`M`, `T`
  ou `L`), `plateformes` (une liste, `[]` pour une règle de `metier`).
- **Le corps** : ses sections de niveau 2 sont `## Énoncé`, `## Raison` et `## Vérification`, dans
  cet ordre, chacune non vide. Ce qui les précède (un titre, un en-tête `**Date**` / `**Statut**`)
  est libre.

Le générateur refuse une unité qui s'en écarte, la nomme avec la raison, et n'écrit rien.

## 3. Régénérer l'index depuis un dossier d'unités

```sh
node runtime/priv/catalogue/vendor/modern-web-guidance/genere-index.mjs <dossier d'unités> runtime/priv/catalogue/skills/regles-embarquees
```

- `<dossier d'unités>` porte les sous-dossiers `metier/`, `plateforme/`, `projet/`. Les fichiers à sa
  racine (un `README.md`) ne sont pas des unités, et sont ignorés ; un autre sous-dossier est refusé.
- Le générateur réécrit `gen/` et **remplace `guides/`** par la copie des unités, à l'octet. Pour
  reconstruire l'index des unités déjà en place, donnez-lui `guides/` lui-même : rien n'est copié.
- Il ne lit que des fichiers, sans réseau ni dépendance : `node` ≥ 22, celui des pods
  (`/usr/bin/node`, le paquet `nodejs` du déploiement, `deploy/modules.d/10-packages.sh`).
- Puis commitez `gen/` et `guides/` ensemble. Le témoin
  (`runtime/test/crosscutting/fleet_regles_embarquees.bats`) régénère l'index depuis `guides/` et
  refuse un `gen/` qui n'est pas celui des unités.

Exemple, le corpus de #188 : `node …/genere-index.mjs "<atelier>/beyond_#8/chantier-skills-catalogue-2026-11-12/corpus" runtime/priv/catalogue/skills/regles-embarquees`.

## 4. La recherche est en BM25 seul

- **Pas de vecteurs denses.** MWG classe en hybride : BM25, plus des vecteurs calculés au build par
  l'API Gemini, une clé que nous n'avons pas. Ici, chaque unité est un seul morceau dont le vecteur
  est d'échelle nulle : le moteur le saute (`search.mjs`, `vector.length===0`), et le classement est
  celui de BM25. La table des mots des requêtes (`gen/query-words.*`) est vide : elle ne sert que le
  dense, et celle de MWG (7,5 Mo, apprise sur le vocabulaire du web) ne rencontrerait ici aucun
  vecteur.
- **Ce que BM25 lit** : la `description`, le titre et le texte des trois sections. Ni les intitulés
  de section, que toutes les unités portent, ni l'en-tête `**Date**`, que le hook `pre-commit`
  réécrit.
- **Les accents.** Le tokenizer du moteur est en ASCII anglais (`[a-z0-9][a-z0-9-]+`) :
  « vérification » y devient `rification`, « sûr » disparaît. Le morceau indexé porte donc, en plus
  du texte, la forme sans accents de chaque mot accentué. Une requête `verification` ou `etat sur`
  trouve la règle ; une requête accentuée la trouve toujours, par le texte. Ce morceau n'est jamais
  affiché. Le tokenizer lui-même n'est pas touché (décision de l'architecte : pas de fork de
  `bm25.ts`).
- Une requête sans aucun mot du corpus rend `[]`.

## 5. Le moteur : épinglé, hors ligne, télémétrie coupée

- **Les fichiers repris** sont ceux que `pin` nomme (`FILE=`), et eux seuls : `modern-web.mjs`,
  `search.mjs`, `package.json`, `LICENSE`, `THIRD_PARTY_NOTICES`. Aucun n'est modifié. Le reste du
  paquet n'est pas repris : le corpus web (`guides/`, `gen/` de MWG), `legacy-scan.mjs` (4,8 Mo, des
  scanners du web), `search.mjs.map`, `skill-version.txt` (la version du corpus web), et
  `watchdog/main.js`, l'émetteur de la télémétrie.
- **L'archive n'est pas dupliquée.** C'est le même paquet, à la même version, que celui de
  `catalogues/web-demo` (une seule épingle à suivre) : `vendor.sh` prend l'archive que `pin` nomme
  à côté de lui, sinon celle de `catalogues/web-demo/vendor/modern-web-guidance/`. Le témoin rougit
  si les deux épingles divergent.
- **`vendor.sh verify`** refuse une archive qui ne porte pas l'épingle, un fichier repris qui n'est
  pas celui de l'archive (un octet, un bit d'exécution), un lien, et tout fichier de la skill qui
  n'est ni repris ni à nous (§1) — un `watchdog/main.js` ou un `legacy-scan.mjs` réapparus compris.
- **Sans réseau** : le moteur n'importe que des modules de node, et ne lit que des fichiers de la
  skill (et un `.mwgrc`, s'il en trouve un en remontant du répertoire courant).
- **La télémétrie est coupée sur chaque appel**, par la commande même que le `SKILL.md` fait jouer :
  `DISABLE_TELEMETRY=1 node …`. Active par défaut, elle enverrait à Google (`play.googleapis.com`)
  le texte de chaque recherche. Elle n'est pas coupée sur le pod : Claude Code lit la même variable,
  et la poser sur le pod couperait aussi la sienne. Et l'émetteur n'est pas installé : un appel qui
  perdrait le préfixe lancerait un sous-processus qui ne trouve rien à exécuter.

## 6. Changer la version du moteur

Le moteur suit l'épingle de `catalogues/web-demo` : une nouvelle version se pose dans les deux
catalogues ensemble.

1. Posez la nouvelle archive et son épingle côté `web-demo`, comme le dit son `GUIDE.md`
   (« Changer de version »).
2. Ici, dans `../../vendor/modern-web-guidance/pin` : `VERSION`, `TARBALL`, `ARCHIVE`, `SHA1` et
   `INTEGRITY`, les mêmes que l'épingle de `web-demo`, recopiés du registre
   (`curl -s https://registry.npmjs.org/modern-web-guidance/<v> | jq .dist`), jamais calculés sur le
   fichier téléchargé.
3. `../../vendor/modern-web-guidance/vendor.sh install <archive>` pose les fichiers que `pin` nomme.
   Si la nouvelle version a déplacé ou ajouté un fichier dont le moteur a besoin, corrigez les
   lignes `FILE=`.
4. Regardez si la nouvelle version lit toujours le `gen/` de ce générateur : noms et forme des
   fichiers (`src/rag/data-dir.ts`, `search.ts`, `guides.ts` du dépôt source), dimension des
   vecteurs (256). Régénérez l'index (§3), puis `vendor.sh verify` et la CI : le témoin joue
   `search`, `retrieve` et `list` sur le moteur installé.

Une version qui ne conviendrait pas ici se garde en épinglant ce catalogue à part : `pin` reprend
alors sa propre archive, posée à côté de `vendor.sh`, et le témoin d'accord des épingles change avec
elle. Le message de commit dit pourquoi.

## 7. Déclarer la skill

Aucun rôle ne la déclare : le corpus n'est pas validé. Un rôle du catalogue `fleet` la reçoit en la
nommant dans sa liste blanche :

```yaml
knowledge:
  skills: [regles-embarquees]
```

Dans le pod, elle s'appelle `lcars-catalogue:regles-embarquees`, et le lanceur pose
`LCARS_SKILLS_PLUGIN_DIR` sur le plugin où elle est montée. Le témoin
`runtime/test/fleet/spawner/pod/assets_skills_regles_embarquees_test.exs` lance un tel profil.

## 8. La licence

`modern-web.mjs`, `search.mjs`, `package.json` sont sous **licence Apache-2.0** (le `license` du
paquet ; « Copyright 2026 Google LLC »), pas sous celle de ce dépôt. Leur `LICENSE` et leur
`THIRD_PARTY_NOTICES` voyagent avec eux, à l'octet. Aucun n'est modifié : Apache-2.0 §4(b) n'a rien
à déclarer.
