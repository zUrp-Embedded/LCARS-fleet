# La CI de ce dépôt : le gabarit, ses recettes, et comment poser sa suite

**Date** : ${YEAR}-${MONTH}-${DAY}
**Dernière révision** : ${YEAR}-${MONTH}-${DAY}
**Statut** : actif — mode d'emploi du gabarit de CI que la fleet a posé dans ce dépôt, chaîne par chaîne
**Référencé par** : `.gitea/workflows/ci.yml`, `scripts/ci/socle.sh`, `scripts/ci/recettes/`, `scripts/ci/amorce.sh`

La fleet a posé dans ce dépôt un gabarit de CI : `.gitea/workflows/ci.yml`, l'instrument de mesure
que ses steps appellent, et une recette par chaîne d'outils. Ce document dit comment s'en servir :
quels steps coller dans le `ci.yml`, entre quelles marques, ce que le projet déclare pour chaque
chaîne, et ce qu'il retire d'un `ci.yml` d'avant. Il est écrit pour l'agent qui pose la CI du projet.

Le gabarit vient de ci-banc, le banc de la fleet où chaque recette a été éprouvée sur le runner de
code de LCARS : au froid, au chaud, et à deux jobs en course. Les chiffres de ce document sont ses
mesures, lues dans les lignes `BANC-MESURE` de ses runs, sauf ceux que le texte attribue à
lcars-fleet, le dépôt de la fleet. **Un run cité ici (« run 6580 ») est un run de ci-banc**, sauf
quand le texte le nomme « run de lcars-fleet » (la cible de Rust, section 4.1) : une mesure faite
dans l'un de ces deux dépôts, sur le même runner, qu'aucun fichier de ce dépôt ne rejoue. Ce dépôt
ne dépend ni de ci-banc ni de lcars-fleet : aucun `uses:`, aucune URL, aucun sous-module n'y mène.

## 1. Le gabarit

| Fichier | Ce qu'il est | Ce que le projet en fait |
|---|---|---|
| `.gitea/workflows/ci.yml` | le workflow `CI`, un job | il écrit entre ses marques, et seulement là |
| `scripts/ci/mesure.sh` | l'instrument de mesure : chaque step l'appelle par son `shell:` | rien : il le garde tel quel |
| `scripts/ci/socle.sh` | ce que les recettes partagent : l'entrée immuable du cache, publiée par `mv -T` | rien : il le garde tel quel |
| `scripts/ci/recettes/<chaîne>.sh` | une recette par chaîne d'outils (section 4) | il appelle celles dont sa suite a besoin |
| `scripts/ci/amorce.sh` | l'amorce : le step qui installe par apt les outils de base d'une image nue, avant le checkout (section 4.12) ; aucun step ne joue ce fichier | il en colle le texte dans son `ci.yml` si son image n'a ni node ni git |

Le socle, les recettes, l'amorce et l'instrument se gardent **tels quels**. Ils ne portent aucune version,
aucune somme et aucun chemin propre à un projet : ce que le projet déclare, il le déclare dans ses
propres fichiers. Une mise à jour du gabarit se recopie par-dessus. Une recette dont le projet n'a
pas l'usage ne coûte rien : aucun step ne l'appelle.

Le `ci.yml` est le même pour tous les projets **hors des parties du projet**. Une partie va de la
marque `# >>> projet : <partie>` à la marque `# <<< projet : <partie>`. Le projet n'écrit qu'entre
ces marques, et une mise à jour du gabarit se recopie autour d'elles. Les six parties :

| Partie | Ce que le projet y met |
|---|---|
| `steps mesurés` | la liste des `<step>` de ses lignes de mesure, dans l'ordre du job (un commentaire) |
| `job` | le nom du job (`no-harness-yet`, puis le sien), et son `container:` |
| `avant le checkout` | un step qui doit précéder le checkout : l'amorce d'une image sans node ni git (section 4.12), ou le node des actions d'une image qui n'a que node en moins (section 4.8) |
| `chaînes` | les steps de ses chaînes d'outils, dans l'ordre de la section 4 |
| `suite` | le `run:` de « Suite » : la commande de `## Test` de son CLAUDE.md, à l'identique |
| `après la suite` | ce qui suit la suite : une vérification d'après la suite, un build, un artefact |

Deux steps du gabarit lisent le projet sans qu'il y écrive :

- **« Ce que ce vert veut dire »** imprime la posture de la carte du projet, que le scaffold de la
  fleet a écrite dans le `ci.yml` à sa pose. Sous une carte `ci: ignore`, ce vert est un reçu, et le
  projet n'y pose pas de suite. Le step dit aussi ce que vaut le vert selon le nom du job ;
- **« Garde des actions »** rougit le job quand un workflow de `.gitea/workflows/` porte un `uses:`
  vers `actions/cache`, une action `setup-*` (`actions/setup-node`, `erlef/setup-beam`,
  `gradle/actions/setup-gradle`…) ou `dtolnay/rust-toolchain`. Elle nomme le fichier et la ligne.
  Elle joue sur chaque run, diff de documentation compris : elle lit les workflows, pas le diff.

### Quand la suite ne joue pas, et ce que vaut alors le vert

Deux steps du gabarit peuvent sauter « Suite », et avec elle chaque step qui porte son `if:`. Le
job sort alors vert, et le statut `CI / *` que la protection de `main` exige est rendu :

- **« Portée du diff »**, le chemin court de la documentation. Sous `pull_request` et
  `workflow_dispatch`, quand chaque chemin que la branche change depuis sa merge-base avec `main`
  est de la documentation, il rend `doc_only=true`, et « Documentation seule » le dit dans le
  journal ;
- **« Déjà vert sur ce commit »**, sous tout déclencheur (`pull_request`, `workflow_dispatch`,
  `schedule`). Il lit, avec le jeton du job, les runs que la forge connaît sur le commit testé
  (`GET …/actions/runs?head_sha=<commit>`, toute branche). Il rend `already_green=true` quand le
  plus récent des **autres** runs de `ci.yml` sur ce commit est terminé en `success`, quels que
  soient son déclencheur et sa branche. Le run reprend ce vert tel quel, et son journal nomme le run
  repris : `Déjà vert : <commit> a son vert — run <id> (<déclencheur>, branche <branche>) …`.
  L'essai `ci_trial` d'un producteur est vert : le run `pull_request` de sa PR, sur la même tête,
  ne rejoue pas la suite. La pointe de `main` a déjà son vert : le run quotidien ne la rejoue pas.

« Déjà vert » laisse jouer la suite dans tous les autres cas : aucun autre run de `ci.yml` sur ce
commit ; le plus récent est rouge, annulé, en cours ou en file, même s'il suit un vert du même
commit ; le seul vert est celui d'un autre workflow (`trial-*.yml`, `probe-*.yml` : ils ne jouent
pas la suite de `ci.yml`) ; la page de l'API ne porte pas tous les runs du commit ; l'API ne répond
pas ou sa réponse est illisible. Un run ne se reprend jamais lui-même. Dans le doute, la suite joue :
un faux vert coûte plus que du temps de runner.

**Ce qu'un vert de `ci.yml` garantit, donc** : qu'un run de `ci.yml` a conclu en `success` sur ce
commit, et rien de plus. Un vert repris remonte, de run repris en run repris, à un run qui a soit
joué la suite, soit pris le chemin court de la documentation sur le diff de **sa** branche. Un vert,
celui de `main` compris, ne dit donc pas à lui seul qu'une suite a passé sur ce commit : le journal
le dit. Un run qui n'imprime ni `Déjà vert :` ni « Documentation seule » a joué sa suite.

Ni l'un ni l'autre de ces sauts ne se fait par un `paths-ignore:` sur `on:` ou un `if:` sur le
job : un job sauté ne rend aucun statut, et la PR reste bloquée. Le saut reste au niveau des steps.

## 2. Un projet neuf

Le job s'appelle `no-harness-yet` : c'est le signal que lit la fleet, « ce projet n'a pas encore de
suite ». « Suite » n'imprime qu'une ligne, et « Ce que ce vert veut dire » dit que ce vert est un
reçu, pas une preuve. Le projet n'a pas de `## Test`, et aucun step n'appelle de recette.

Ce que ce job paie à chaque run, mesuré dans ci-banc (run 6578, job `no-harness-yet`, le `ci.yml`
type seul) : le checkout reçoit 355 142 octets, « Portée du diff » en reçoit 98 420 (l'histoire des
commits) et en écrit 163 840, et les autres steps rien. Le job dure 0,9 s, plus 1,3 s de mise en
place (le conteneur et les actions).

### Quand « Portée du diff » écrit la taille du checkout

D'ordinaire, « Portée du diff » écrit quelques centaines de Ko : dans ci-banc, 176 128 octets
(run 6644 ; run 6719, job `cas-b`). Le step en écrit plus quand l'histoire qu'il rapatrie contient
un commit qui nomme un objet du checkout. Il écrit alors en plus **une copie de l'arbre du
checkout**, tous ses arbres et tous ses fichiers. Deux cas déclenchent cette copie :

- **un commit de l'histoire a le même arbre racine que le commit testé**. Un commit vide a l'arbre
  de son parent. Le revert d'un mutant revient à l'arbre d'avant le mutant. Le merge d'une PR dans
  un `main` qui n'a pas bougé depuis sa base a l'arbre de la tête de la PR ;
- **un commit reçu a pour parent le commit testé**, c'est-à-dire que le commit testé est un ancêtre
  de `main`.

**Le mécanisme.** Le `git fetch --filter=tree:0 --unshallow` du step reçoit les commits sans leurs
arbres. Son `index-pack --fix-thin --promisor` lance ensuite un `git pack-objects
--exclude-promisor-objects-best-effort`. Celui-ci recopie dans un nouveau pack promisor les objets
locaux que nomment les commits reçus, et tout ce qu'ils atteignent. Un commit nomme son arbre
racine et ses parents. Si l'un d'eux est l'arbre ou le commit du checkout, tout l'arbre du checkout
est recopié. Cette copie est écrite par le `git fetch`, et non par le diff qui suit. Joués un par
step dans ci-banc (run 6719), le fetch écrit 528 384 octets et le diff 16 384 sur un revert (job
`diag-a-revert`), contre 143 360 et 28 672 sur un arbre neuf (job `diag-b`). La trace `GIT_TRACE`
du fetch de `diag-a-revert` montre le `pack-objects`.

**La borne : une copie du pack du checkout, une fois par job.** La copie a les arbres et les
fichiers du pack du checkout, à 200 octets près de sa taille. Le step écrit alors à peu près ce
qu'il écrit d'ordinaire, plus cette copie. Les têtes testées sont des commits de ci-banc (run 6719,
git 2.55.0 sur le runner) :

| Commit testé | Job | Écrits | Reçus | Pack du checkout | Copie (pack promisor) |
|---|---|---|---|---|---|
| arbre neuf (cas B) | `cas-b` | 176 128 | 111 144 | 371 939 | aucune |
| revert d'un mutant | `cas-a-revert` | 548 864 | 109 974 | 369 721 | 369 570 : 60 arbres, 124 blobs |
| commit vide | `cas-a-vide` | 561 152 | 109 892 | 369 714 | 369 570 : 60 arbres, 124 blobs |
| merge de `main` | `cas-a-main` | 516 096 | 101 076 | 366 040 | 365 876 : 60 arbres, 123 blobs |
| ancêtre de `main` | `cas-ancetre` | 520 192 | 99 010 | 367 885 | 368 009 : son commit, 60 arbres, 123 blobs |

Aux runs 6718, 6720 et 6721, chaque copie est la même, à l'octet, et chaque cas écrit les mêmes
octets, avec deux exceptions. Le commit vide écrit 548 864 octets au run 6718. Le cas B du run 6718
testait une autre tête (plus bas).

**Ce n'est pas la maintenance.** Le revert, rejoué avec `-c gc.auto=0 -c maintenance.auto=false` sur
chacune des sept commandes git du step, écrit les mêmes 548 864 octets et la même copie (run 6719,
job `maintenance`). `actions/checkout` pose d'ailleurs déjà `gc.auto 0` dans le dépôt (« Disabling
automatic garbage collection », dans son journal).

**Une PR ordinaire n'est pas concernée.** Sa tête a un arbre qu'aucun commit de son histoire n'a, et
aucun commit de `main` ne la nomme pour parent. La copie arrive quand on teste l'une de ces têtes :

- un commit vide poussé pour forcer un run ;
- le revert d'un mutant, qui revient à l'arbre d'avant ;
- un `workflow_dispatch` sur `main` juste après un merge qui n'a apporté que la PR ;
- un `workflow_dispatch` sur une branche déjà fusionnée dans `main`.

Le run quotidien (`schedule`) n'est jamais concerné : la portée en sort avant le fetch.

**Mesuré par lcars-fleet**, sur asterion, als-app, zurp-astro-site et zurp-embedded-site : le run
chaud écrit 10 à 44 Mo dans cette ligne, pour 30 à 80 Ko reçus. Les runs froids écrivent 86 à
286 Ko. Le protocole de preuve de la fleet produit justement ce cas : un commit sans changement
d'arbre force un run chaud, et un mutant suivi de son revert revient à l'arbre d'avant.
L'architecte de lcars-fleet a rejoué les commandes du step sur sa machine, contre sa forge, pour
asterion. Le fetch y écrit 15 388 672 octets, dont un pack de 15,1 Mo qui porte 411 blobs et
173 arbres : la copie du checkout d'asterion. Ces chiffres sont ceux de lcars-fleet, pas ceux d'un
run de ci-banc.

**Un cas B a écrit plus, sans copie entière.** Sur une autre tête d'un essai de ci-banc, la portée
écrit 409 600 octets (runs 6718, 6720 et 6721). Le fetch n'y recopie rien. C'est le `pack-objects`
qui suit le rapatriement des arbres de la base, pendant le diff, qui écrit un pack promisor de
231 155 octets : 43 arbres et 68 blobs du checkout (run 6721, trace du job `cas-b-0eff87a-trace`).
Les mêmes commandes, jouées une par step sur la même tête, ne l'écrivent pas : 143 360 octets pour
le fetch, 28 672 pour le diff, avec ou sans `GIT_TRACE` (run 6721, jobs `diag-b-0eff87a` et
`diag-b-0eff87a-sans-trace`). La cause de cet écart n'est pas établie. Il reste sous la borne : une
partie de l'arbre du checkout.

Ce coût n'est pas corrigé : il est borné, et il ne vient que de ces têtes-là. Le `run:` du step est
celui du gabarit, que les projets de la fleet ont adopté tel quel.

## 3. Poser sa suite

Le jour où le projet a une suite :

1. il écrit sa commande de test dans la section `## Test` de son CLAUDE.md ;
2. il met la même commande, **à l'identique**, dans la partie `suite` du `ci.yml` : le `run:` de
   « Suite ». Le producteur la joue chez lui, le runner sur le commit livré : deux commandes
   différentes feraient deux verts qui ne se prédisent pas ;
3. pour chaque chaîne dont sa suite a besoin, il colle les steps de sa recette dans la partie
   `chaînes`, et déclare ce qu'elle lit (section 4) ;
4. il renomme le job, dans la partie `job` (`test`, par exemple) : la disparition de
   `no-harness-yet` est le signal que le projet a posé sa suite ;
5. il ajoute à la partie `steps mesurés` le `<step>` de chaque step qu'il a posé.

`## Test` ne nomme ni `scripts/ci/mesure.sh`, ni `LCARS_CI_CACHE_DIR`, ni une variable `GITHUB_*`,
ni un chemin qu'un step a posé (un répertoire de l'entrée d'une recette, par exemple). Une variable
qu'une recette pose par `$GITHUB_ENV` peut y être lue, à une condition : la ligne qui la lit sort en
75 quand elle manque. La raison : un pod de la fleet joue `## Test` chez lui, sans réseau et sans
les steps des chaînes. Un prérequis absent doit y sortir en 75 (« prérequis indisponible »), et non
en rouge. Chaque chaîne de la section 4 donne ses lignes, prérequis compris.

Chaque step qu'un projet ajoute suit la règle de mesure du gabarit :

- un `run:` a pour `shell:` l'enveloppe de mesure, `bash scripts/ci/mesure.sh run <step> {0}`, sous
  un `<step>` unique dans le job ;
- une action `uses:` est suivie d'un step « Mesure — <action> » (`bash scripts/ci/mesure.sh apres
  <action>`), avec le même `if:` qu'elle ;
- un step qui pose des outils porte le `if:` de « Suite » :
  `steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'`.

### Les chaînes et la sonde de pertinence

La sonde `.gitea/workflows/probe-test-relevance.yml` joue `## Test` deux fois, sur la tête puis sur
la base. Avant, elle pose les chaînes du projet : elle lit la partie `chaînes` du `ci.yml` de la
tête et y joue les mêmes recettes, dans le même ordre. Ce que les recettes publient
(`$GITHUB_PATH`, `$GITHUB_ENV`, et ce qu'elles posent dans `$HOME`) arrive à la suite aux deux
passes, et rien d'autre de l'environnement du job. Les entrées sont celles de la CI : une entrée
déjà publiée sous `$LCARS_CI_CACHE_DIR` est relue. Le projet n'a donc **rien à déclarer pour la
sonde** quand il ajoute une chaîne : il colle ses steps dans la partie `chaînes`, et la sonde les
joue. Une seule règle de forme, dans cette partie :

- chaque step a un `run:` d'une ligne, `bash scripts/ci/recettes/<recette>.sh <arguments>`, aux
  arguments faits de lettres, de chiffres et de `. _ / -` : c'est la forme des blocs de la
  section 4 ;
- un step n'y porte que `name`, `if`, `shell`, `id` et `timeout-minutes` en plus ; ni `env:`, ni
  `uses:`, ni `run: |` sur plusieurs lignes.

Ce que la sonde ne rejoue pas à l'identique, elle le dit (`verdict=inapplicable
reason=toolchain-unreadable line=<n>`, la ligne du `ci.yml`), au lieu de mesurer sous une autre CI.
Un step qui ne pose pas d'outil pour « Suite » va dans une autre partie, `après la suite` par
exemple. Une recette en échec rend `reason=toolchain-failed chain=<recette>:<commande>`, une recette
qui sort en 75 `reason=prerequisite-unavailable pass=toolchain` : son journal est dans celui de la
sonde. Le détail est en tête de la sonde, section « LES CHAÎNES D'OUTILS DU PROJET ».

### Ce que le projet retire de son `ci.yml` d'avant

Un projet qui avait déjà une CI la remplace par ce gabarit. Il en retire :

- toute action de setup : `actions/setup-node`, `actions/setup-python`, `actions/setup-go`,
  `actions/setup-java`, `erlef/setup-beam`, `dtolnay/rust-toolchain`, `gradle/actions/setup-gradle` ;
- tout `actions/cache` ;
- les `apt-get update` et `apt-get install` du job ; ceux qui posaient, avant le checkout, les
  outils de base d'une image nue passent dans l'amorce (section 4.12) ;
- un `container:` propre à une chaîne (`espressif/idf:<version>`), et ce qu'il imposait (le
  téléchargement de node à chaque run, le `. $IDF_PATH/export.sh`) ;
- les installeurs joués dans un step de test (rustup, `pip install uv` puis `uv python install`,
  `npx playwright install --with-deps`) ;
- `fetch-depth: 0` sur le checkout : le gabarit prend le commit testé seul, et « Portée du diff »
  rapatrie l'histoire des commits dont elle a besoin (en tête du `ci.yml`, pourquoi).

Ce que chaque chaîne retire en plus est dans sa section. Tant qu'un workflow du dépôt porte une
action de setup ou un `actions/cache`, « Garde des actions » rougit le job.

### L'ordre des chaînes

Dans la partie `chaînes`, l'ordre est celui de la section 4 : Rust, bats, Elixir, Python, Go,
Java et Gradle, apt, Node, Astro, ESP-IDF, le sysroot. Trois contraintes le fixent, les autres
chaînes sont libres entre elles (le sysroot ne pose rien sur le `PATH` : sa place est libre) :

- **Python avant ESP-IDF.** Le venv d'IDF prend le `python3` du `PATH` : celui de « Outils —
  Python » quand il le précède, sinon celui de l'image ;
- **apt après les autres chaînes, Node après son jeu apt.** Un jeu apt met ses `bin/` sur le `PATH`
  et pose `LD_LIBRARY_PATH` pour TOUS les steps qui le suivent. « Outils — Playwright » vérifie
  par `ldd` que Chromium trouve ses bibliothèques sous le `LD_LIBRARY_PATH` du job : le jeu apt
  de Node passe avant lui. ESP-IDF ne met rien sur le `PATH` (son cmake n'est pas celui d'un jeu
  apt) : il peut suivre ;
- **Astro après « Outils — Node ».** Ses dépendances sont préparées sur le node du `PATH`, celui
  que « Outils — Node » y a mis.

Dans « Suite », l'ordre des lignes entre chaînes est libre. Mettre les prérequis des chaînes en
tête fait sortir en 75 une suite sans ses outils, avant de rien construire. Dans la partie
`après la suite`, les vérifications suivent l'ordre des chaînes : Astro, puis ESP-IDF.

### Les volumes

Aucune chaîne ne demande de volume pour être juste. Toutes rangent leurs entrées sous
`$LCARS_CI_CACHE_DIR`. Deux volumes du runner sont lus, aux préparations seulement :

- `~/.cache/pip`, par Python et par ESP-IDF ;
- `~/.npm`, par Node.

Go en lit un troisième, `~/.cache/go-build`, pour aller plus vite et écrire moins : le runner de
code de LCARS le monte (section 4.5). Sans lui, Go recompile sa bibliothèque standard à chaque job.

Sans `LCARS_CI_CACHE_DIR` utilisable, chaque recette prépare son entrée dans le temporaire du job
et le dit dans le journal : le job reste vert, et retélécharge à chaque run.

## 4. Les chaînes

Pour chaque chaîne : la recette qu'elle appelle, les steps que le projet colle dans la partie
`chaînes`, ce qu'il déclare, ses lignes de « Suite », ce qu'il retire et ce qu'il paie. Le détail
de la méthode est en tête de la recette, avec les runs qui la prouvent : ceux de ci-banc, et, pour
la cible de Rust, ceux de lcars-fleet.

**Les blocs sont ceux de ci-banc, à l'octet, et ils nomment ses sous-projets** (`rust`, `qt`,
`python`, `node`, `astro`, `idf`, `java`, `gradle-kts`, `elixir`, `go`, `scripts/tests` pour
bats). Ces répertoires ne sont pas dans ce dépôt : le projet y met les siens, `.` pour la racine,
dans le dernier argument de la recette, dans les commentaires du step et dans ses lignes de
« Suite ». Seuls les blocs de la cible de Rust (section 4.1), ceux du sysroot (section 4.11) et
l'amorce (section 4.12) ne viennent pas de ci-banc : ils sont écrits par lcars-fleet, et nomment
ses sous-projets d'essai.

Les coûts sont en octets écrits sur le disque et reçus par le réseau, lus dans les lignes
`BANC-MESURE` des runs cités : ceux de ci-banc, et, pour la cible de Rust (section 4.1), le
sysroot (section 4.11) et l'amorce (section 4.12), ceux de lcars-fleet. **Le froid** est le premier job d'un projet : aucune entrée
de la chaîne n'existe. **Le chaud** est chaque job d'après. Au froid, toutes les chaînes ont été
mesurées ensemble, dans un même job (section 5 : les neuf premières au run 6580, les dix, Astro
compris, au run 6610) ; au chaud, chaque chaîne a été assemblée seule, depuis le document
d'adoption de ci-banc dont ce mode d'emploi est tiré, dans un job à elle (run 6578, et Astro au
run 6610).

### 4.1 Rust

Les toolchains d'une crate : celle de `rust-toolchain.toml` pour les tests (`clippy` compris), et la
MSRV du `rust-version` de son `Cargo.toml` ; puis les crates de son `Cargo.lock`. Ni rustup, ni
`~/.rustup`, ni `~/.cargo/registry`.

**Recettes**, dans le dépôt, à garder telles quelles : `scripts/ci/socle.sh`, `scripts/ci/recettes/rust.sh`.

**Steps**, dans cet ordre :

```yaml
      # Les toolchains Rust de la crate `rust/` : celle de `rust-toolchain.toml` (les tests, et
      # `clippy`), sur le `PATH`, et la MSRV du `rust-version` de `rust/Cargo.toml`, par
      # `RUST_MSRV_TOOLCHAIN` ; chaque composant pris sur static.rust-lang.org, vérifié contre
      # `rust/sommes-ci`. Ni rustup, ni le volume `~/.rustup`.
      - name: Outils — Rust
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run rust {0}
        run: bash scripts/ci/recettes/rust.sh rust rust
```

```yaml
      # Les crates de `rust/Cargo.lock`, prises une fois par `Cargo.lock` et version de cargo
      # (`cargo vendor`), rangées de même, lues par la configuration de cargo du job (un lien) sous
      # `CARGO_NET_OFFLINE=true` : « Suite » et « Build » ne téléchargent rien, et le volume
      # `~/.cargo/registry` n'est pas écrit.
      - name: Dépendances — Rust
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run rust-deps {0}
        run: bash scripts/ci/recettes/rust.sh rust-deps rust
```

**Déclare** :

- `rust-toolchain.toml`, dans la crate ou au-dessus : `channel = "<version>"` daté (jamais
  `stable`), `profile = "minimal"`, et `components = ["clippy", …]` s'il en a ;
- `<crate>/Cargo.toml`, avec son `rust-version` s'il a une MSRV, et `<crate>/Cargo.lock` commité ;
- `<crate>/sommes-ci`, une ligne par composant de chaque toolchain et par architecture :
  `rust <version> <triple> <composant> <sha256>`. La somme est le `xz_hash` du composant dans
  `https://static.rust-lang.org/dist/channel-rust-<version>.toml`. La MSRV demande `rustc`, `cargo`
  et `rust-std`, à sa version complète (`1.85.1` pour un `rust-version = "1.85"`).

**Pose** : le `bin/` des tests sur le `PATH`, `RUST_MSRV_TOOLCHAIN` (la racine de la MSRV),
`CARGO_NET_OFFLINE=true`, et le lien `~/.cargo/config.toml` vers les crates de l'entrée.

**« Suite »** :

```sh
command -v cargo >/dev/null && v=$(sed -n 's/^channel *= *"\(.*\)"$/\1/p' rust-toolchain.toml) && [ "$(cargo -V | cut -d' ' -f2)" = "$v" ] && [ "$(rustc -V | cut -d' ' -f2)" = "$v" ] && command -v cargo-clippy >/dev/null || { echo "Prérequis absent : cargo, rustc et clippy (la toolchain de rust-toolchain.toml)."; exit 75; }
[ -x "${RUST_MSRV_TOOLCHAIN:-}/bin/cargo" ] && rv=$(sed -n 's/^rust-version *= *"\(.*\)"$/\1/p' rust/Cargo.toml) && [ -n "$rv" ] && case "$("$RUST_MSRV_TOOLCHAIN/bin/rustc" -V | cut -d' ' -f2)" in "$rv" | "$rv".*) ;; *) false ;; esac || { echo "Prérequis absent : la MSRV (le rust-version de rust/Cargo.toml, par RUST_MSRV_TOOLCHAIN)."; exit 75; }
cargo fetch --locked --manifest-path rust/Cargo.toml || { echo "Prérequis absent : les crates de rust/Cargo.lock."; exit 75; }
env PATH="$RUST_MSRV_TOOLCHAIN/bin:$PATH" cargo check --locked --all-targets --manifest-path rust/Cargo.toml --target-dir rust/target/msrv
cargo clippy --locked --all-targets --manifest-path rust/Cargo.toml -- -D warnings
cargo test --locked --manifest-path rust/Cargo.toml
```

**Retire** : `dtolnay/rust-toolchain` et toute installation de rustup ou d'une toolchain dans un
step, et l'`actions/cache` de `~/.cargo` ou de `target/`.

**Volume** : aucun.

**Ce qu'il paie**, en octets écrits / octets reçus / durée :

| Step | Au froid (run 6580) | À chaud (run 6578, job `rust`) |
|---|---|---|
| « Outils — Rust » | 2 573 352 960 / 254 117 425 / 37,4 s | 8 192 / 0 / 64 ms |
| « Dépendances — Rust » | 450 560 / 35 636 / 426 ms | 4 096 / 0 / 27 ms |
| « Suite », ses lignes | | 30 208 000 écrits, 200 reçus (run 6578) : `cargo test` 28 831 744, la MSRV 950 272, `clippy` 360 448, `cargo fetch` 65 536 (run 6580) |

Les entrées publiées au froid (run 6580) : 1 162 915 834 octets pour les deux toolchains, 44 338 pour les crates. Le job `rust` dure 2,1 s à chaud (run 6578).

Au froid, « Outils — Rust » écrit chaque arbre deux fois : il l'extrait, puis le `install.sh` de son
archive le copie sous l'entrée. 1 289 662 464 octets sont annulés avant d'atteindre le disque (run
6580).

#### Une cible : compiler pour le Pi (`aarch64-unknown-linux-gnu`)

Cette sous-section ne vient pas de ci-banc : elle est écrite par lcars-fleet, et ses runs sont des
runs de lcars-fleet.

**Déclare**, en plus : la cible, dans `rust-toolchain.toml`, sur une ligne,

```toml
targets = ["aarch64-unknown-linux-gnu"]
```

et, dans `<crate>/sommes-ci`, la `rust-std` de la cible à la version des tests (celle du
`channel`) :

```text
rust 1.100.0 aarch64-unknown-linux-gnu rust-std <sha256>
```

La somme est le `xz_hash` de `[pkg.rust-std.target.aarch64-unknown-linux-gnu]` dans
`channel-rust-<version>.toml`. C'est la ligne qu'un runner aarch64 lit pour son hôte : un projet
qui déclare déjà ses deux architectures l'a. Une cible sans sa ligne est refusée, et le journal dit
laquelle ajouter.

**Pose** : la `rust-std` de la cible dans la toolchain des tests, sous
`lib/rustlib/aarch64-unknown-linux-gnu/`, là où `rustc` la cherche. `cargo check`, `cargo clippy`
et `cargo build --target aarch64-unknown-linux-gnu` la trouvent, sans rustup. La toolchain et ses
cibles sont une seule entrée. Déclarer une cible change donc l'entrée de la toolchain des tests :
le premier job d'après la prépare entière, une fois, puis tous la relisent. Sans `targets`, l'entrée
reste celle d'avant. La MSRV ne reçoit pas la cible, comme sous rustup : elle vérifie le code sur
l'hôte. Sur un runner aarch64, la cible est l'hôte, et elle n'ajoute rien.

**Ne pose pas** l'éditeur de liens de la cible ni ses bibliothèques système : une libcamera arm64,
sa libc, un `pkg-config` qui les lit. Un `cargo build` qui lie un binaire pour la cible, ou une
crate dont le script de build compile du C pour elle, les demande. Ils ne sont pas Rust : le
sysroot de la cible les porte (section 4.11), et clang et lld, d'un jeu apt de l'hôte, les lisent.
`cargo check` et `cargo clippy` ne lient rien pour la cible.

**Retire** : le `rustup target add --toolchain "$RUST_TOOLCHAIN" aarch64-unknown-linux-gnu` d'un
script de build (celui du job `pi-camera` de cyclops, dans `ci/build-pi.sh`), et l'installation de
rustup qui le précède. Le job doit porter ce que les steps du gabarit appellent : bash, curl, tar
et xz pour la recette, et python3 pour l'instrument (en tête du `ci.yml`, « TU CHANGES QUAND MÊME
D'IMAGE ? »). L'image
`debian:trixie` de `pi-camera` n'a ni curl ni python3. Un job croisé garde l'image du gabarit : le
sysroot de la cible ne lit pas l'image (section 4.11).

**Ce qu'il paie**, en octets écrits / octets reçus / durée, pour une crate sans dépendance,
`clippy` et la cible, sans MSRV (run 6727 de lcars-fleet, hôte x86_64) :

| Step | Au froid (job `froid`) | À chaud (job `chaud`) |
|---|---|---|
| « Outils — Rust » | 1 795 072 000 / 171 107 162 / 817,5 s | 4 096 / 0 / 37 ms |
| `cargo check` et `cargo clippy`, `--target aarch64-unknown-linux-gnu` | 172 032 / 0 / 186 ms | 172 032 / 0 / 178 ms |

À chaud, le journal de « Outils — Rust » dit :

```text
outils : Rust 1.100.0 (cargo clippy rust-std rust-std:aarch64-unknown-linux-gnu rustc) en cache, rien de téléchargé : …
```

L'entrée publiée fait 814 597 884 octets, dont la `rust-std` de la cible. Le froid de 817,5 s est
celui d'un soir lent : c'est le débit des sources, pas les octets (section 5, le run 6610 de
ci-banc). Deux jobs partis sans entrée en même temps (jobs `course (a)` et `course (b)`, sous une
racine neuve) : `a` publie à 20:02:01.35 ; `b` finit sa préparation à 20:02:13.55 et dit « un autre
job a publié l'entrée entre-temps : la sienne est lue, la mienne jetée ». Une entrée `rust/`, aucun
`.prepa.*` restant, les deux jobs verts.

### 4.2 bats

bats, à la version que le projet déclare : le `.deb` d'Ubuntu, extrait sans dpkg. La recette appelle
`apt-helper`, le téléchargeur d'apt : l'image doit porter apt.

**Recettes**, dans le dépôt, à garder telles quelles : `scripts/ci/socle.sh`, `scripts/ci/recettes/bats.sh`.

**Step** :

```yaml
      # bats, à la version de `scripts/tests/sommes-ci` : le `.deb` d'Ubuntu, téléchargé une fois
      # par version et somme, extrait sans dpkg, rangé sous `$LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/`,
      # relu ensuite.
      - name: Outils — bats
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run bats {0}
        run: bash scripts/ci/recettes/bats.sh bats scripts/tests
```

**Déclare** : `<répertoire des suites>/sommes-ci`, une ligne `bats <version du paquet Ubuntu>
<sha256 du .deb>`. Le `.deb` est
`http://archive.ubuntu.com/ubuntu/pool/universe/b/bats/bats_<version>_all.deb`, et sa somme le
`SHA256` du paquet dans l'index `Packages` de la release qui le porte.

**Pose** : le `usr/bin/` de l'entrée sur le `PATH`.

**« Suite »** : le prérequis en tête, la suite où il veut :

```sh
command -v bats >/dev/null || { echo "Prérequis absent : bats."; exit 75; }
bats scripts/tests
```

**Retire** : l'`apt-get install bats` du job.

**Volume** : aucun.

**Ce qu'il paie**, en octets écrits / octets reçus / durée :

| Step | Au froid (run 6580) | À chaud (run 6578, job `bats`) |
|---|---|---|
| « Outils — bats » | 245 760 / 46 503 / 144 ms | 4 096 / 0 / 16 ms |
| « Suite », ses lignes | | 57 344 écrits, 110 reçus (run 6578, un seul fichier de tests bats) |

Les entrées publiées au froid (run 6580) : 139 810 octets. Le job `bats` dure 1,2 s à chaud (run 6578).

### 4.3 Elixir

Erlang/OTP, Elixir et Hex, puis les dépendances hex de `mix.lock`, récupérées et compilées une fois
par verrou et par version d'OTP et d'Elixir, liées dans `deps/` et `_build/test/lib/`.

**Recettes**, dans le dépôt, à garder telles quelles : `scripts/ci/socle.sh`, `scripts/ci/recettes/elixir.sh`.

**Steps**, dans cet ordre :

```yaml
      # Erlang/OTP et Elixir de `elixir/.tool-versions`, et Hex : chacun téléchargé une fois par
      # version, rangé sous `$LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/`, relu ensuite ; Hex est lu par
      # `MIX_ARCHIVES`, `~/.mix` n'est jamais écrit.
      - name: Outils — Elixir
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run elixir {0}
        run: bash scripts/ci/recettes/elixir.sh elixir elixir
```

```yaml
      # Les dépendances hex de `elixir/mix.lock`, récupérées et compilées une fois par `mix.lock`
      # et par version d'OTP et d'Elixir, rangées de même, puis liées dans `elixir/deps` et
      # `elixir/_build/test/lib` : « Suite » ne les récupère ni ne les compile.
      - name: Dépendances — Elixir
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run elixir-deps {0}
        run: bash scripts/ci/recettes/elixir.sh elixir-deps elixir
```

**Déclare**, dans le projet mix :

- `.tool-versions` : `erlang <version>` et `elixir <version>-otp-<majeur d'OTP>` ;
- `mix.lock`, commité ;
- `sommes-ci`, trois lignes : `otp <version> <cible de l'image> <sha256>`, `elixir <version>
  <sha256>` (la 4e colonne de `https://builds.hex.pm/builds/otp/<cible>/builds.txt` et de
  `https://builds.hex.pm/builds/elixir/builds.txt`), et `hex <version> <Elixir mineur> <OTP majeur>
  <sha512>` (`https://builds.hex.pm/installs/hex.csv`).

**Pose** : les `bin/` d'OTP et d'Elixir sur le `PATH`, `MIX_ARCHIVES` (Hex), et les liens de
`deps/` et de `_build/test/lib/`.

**« Suite »** :

```sh
command -v mix >/dev/null || { echo "Prérequis absent : mix (l'Elixir de elixir/.tool-versions)."; exit 75; }
(cd elixir && { MIX_ENV=test mix deps.loadpaths >/dev/null 2>&1 || mix deps.get; }) || { echo "Prérequis absent : les dépendances hex de elixir/mix.lock."; exit 75; }
(cd elixir && mix test)
```

**Retire** : `erlef/setup-beam`, l'`actions/cache` de `deps/` et de `_build/`, le `mix local.hex`
du job.

**Volume** : aucun.

**Ce qu'il paie**, en octets écrits / octets reçus / durée :

| Step | Au froid (run 6580) | À chaud (run 6578, job `elixir`) |
|---|---|---|
| « Outils — Elixir » | 292 818 944 / 90 042 871 / 9,7 s | 8 192 / 0 / 209 ms |
| « Dépendances — Elixir » | 671 744 / 125 800 / 2,9 s | 0 / 310 / 602 ms |
| « Suite », ses lignes | | 163 840 écrits, 0 reçu (run 6578) : la compilation du projet et `mix test` (run 6580) |

Les entrées publiées au froid (run 6580) : OTP 178 853 097 octets, Elixir 15 638 233, Hex 2 008 082, les dépendances 429 484. Le job `elixir` dure 2,9 s à chaud (run 6578).

### 4.4 Python

L'interpréteur de `.python-version`, que l'image n'a pas : l'archive de python-build-standalone.
Puis l'environnement de son fichier de dépendances, créé une fois par contenu de ce fichier et par
interpréteur, lié en `.venv`. « Outils — Python » met l'interpréteur sur le `PATH` de TOUS les steps
qui le suivent : un `python3` qu'ils appellent est le sien.

**Recettes**, dans le dépôt, à garder telles quelles : `scripts/ci/socle.sh`, `scripts/ci/recettes/python.sh`.

**Steps**, dans cet ordre (le second prend le fichier de dépendances et le lien du venv) :

```yaml
      # L'interpréteur de `python/.python-version`, que l'image n'a pas : l'archive de
      # python-build-standalone, vérifiée contre `python/sommes-ci`, téléchargée une fois par
      # version, rangée sous `$LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/`, relue ensuite. Son `bin/`
      # est mis sur le `PATH` : c'est le `python3` de tous les steps qui suivent.
      - name: Outils — Python
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run python {0}
        run: bash scripts/ci/recettes/python.sh python python
```

```yaml
      # L'environnement Python de `python/requirements.txt`, sur cet interpréteur : créé et installé
      # une fois par contenu de ce fichier et par interpréteur, rangé de même, puis lié en `.venv`.
      # « Suite » le prend tel quel (son `.pret` vaut pour son python3 et ses dépendances) : rien
      # n'y est recréé, recopié ni réinstallé.
      - name: Dépendances — Python
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run python-deps {0}
        run: bash scripts/ci/recettes/python.sh python-deps python/requirements.txt .venv
```

**Déclare** :

- `<projet>/.python-version`, la version exacte, seule sur sa ligne ;
- `<projet>/sommes-ci`, une ligne par architecture : `python <version> <triple> <publication>
  <sha256>`. La somme est celle de
  `cpython-<version>+<publication>-<triple>-install_only_stripped.tar.gz` dans le `SHA256SUMS` de la
  publication de python-build-standalone ;
- le fichier de dépendances, qui épingle chaque paquet ET ses dépendances transitives à une version
  exacte (il est installé en `--no-deps`, puis `pip check`) ;
- `.venv` dans son `.gitignore`, sans `/` : c'est un lien.

**Pose** : le `bin/` de l'interpréteur sur le `PATH`, et le lien `.venv`.

**« Suite »** :

```sh
command -v python3 >/dev/null && [ "$(python3 -V 2>&1)" = "Python $(cat python/.python-version)" ] || { echo "Prérequis absent : python3 (la version de python/.python-version)."; exit 75; }
{ python3 -VV && cat python/requirements.txt; } | cmp -s - .venv/.pret || { rm -rf .venv && python3 -m venv .venv && .venv/bin/python -m pip install --disable-pip-version-check --no-deps -r python/requirements.txt && { python3 -VV && cat python/requirements.txt; } >.venv/.pret; } || { echo "Prérequis absent : l'environnement Python de python/requirements.txt."; exit 75; }
.venv/bin/python -c 'import platform, sys; print("Python de la suite : " + sys.version); sys.exit(platform.python_version() != open("python/.python-version").read().strip())'
.venv/bin/python -m pytest -q python
```

**Retire** : `actions/setup-python`, l'installation de uv et de son Python dans le job, l'`actions/cache`
de `~/.cache/pip`.

**Volume** : aucun de plus. La préparation de l'environnement lit `~/.cache/pip`.

**Ce qu'il paie**, en octets écrits / octets reçus / durée :

| Step | Au froid (run 6580) | À chaud (run 6578, job `python`) |
|---|---|---|
| « Outils — Python » | 144 785 408 / 36 943 903 / 4,6 s | 4 096 / 0 / 108 ms |
| « Dépendances — Python » | 104 341 504 / 11 469 / 7,4 s | 0 / 0 / 228 ms |
| « Suite », ses lignes | | 49 152 écrits, 110 reçus (run 6578) : pytest (run 6580) |

Les entrées publiées au froid (run 6580) : l'interpréteur 117 768 908 octets, l'environnement 79 648 954. Le job `python` dure 1,6 s à chaud (run 6578).

Au froid, « Dépendances — Python » ne reçoit que 11 469 octets : la roue de numpy était déjà sur
le volume `~/.cache/pip` (run 6580). Un runner neuf la télécharge en plus, environ 16 Mo (16 796 290
octets reçus au run 6385, en tête de `python.sh`).

### 4.5 Go

La toolchain de la ligne `go` de `go.mod`, puis les modules de `go.sum`, lus par `GOMODCACHE` sous
`GOPROXY=off`. `go` tourne sous `GOTOOLCHAIN=local` : il ne télécharge jamais lui-même une autre
toolchain.

**Recettes**, dans le dépôt, à garder telles quelles : `scripts/ci/socle.sh`, `scripts/ci/recettes/go.sh`.

**Steps**, dans cet ordre :

```yaml
      # La toolchain Go de la ligne `go` de `go/go.mod` : téléchargée une fois par version, rangée
      # sous `$LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/`, relue ensuite ; son `go.env` dit
      # `GOTOOLCHAIN=local` : `go` ne télécharge jamais lui-même une autre toolchain.
      - name: Outils — Go
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run go {0}
        run: bash scripts/ci/recettes/go.sh go go
```

```yaml
      # Les modules de `go/go.sum`, téléchargés une fois par `go.mod`, `go.sum` et version de Go,
      # rangés de même, lus par `GOMODCACHE` sous `GOPROXY=off` : « Suite » ne télécharge rien. Le
      # cache de build (`GOCACHE`) n'est pas là : en tête de `scripts/ci/recettes/go.sh`.
      - name: Dépendances — Go
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run go-deps {0}
        run: bash scripts/ci/recettes/go.sh go-deps go
```

**Déclare**, dans le module :

- `go.mod`, dont la ligne `go` est la version exacte, sans ligne `toolchain` qui en dirait une
  autre ; `go.sum` commité ;
- `sommes-ci`, une ligne par architecture : `go <version> linux-<arch> <sha256>`, le `sha256` du
  fichier `go<version>.linux-<arch>.tar.gz` dans `https://go.dev/dl/?mode=json`.

**Pose** : le `bin/` de la toolchain sur le `PATH`, `GOMODCACHE` et `GOPROXY=off`.

**« Suite »**, chaque ligne sous `GOTOOLCHAIN=local`, et `go test` sous `-count=1` (sur un cache de
build qui survit, sans elle, `go test` rend `(cached)` sans jouer de test) :

```sh
command -v go >/dev/null && [ "$(GOTOOLCHAIN=local go env GOVERSION)" = "go$(sed -n 's/^go //p' go/go.mod)" ] || { echo "Prérequis absent : go (la version de go/go.mod)."; exit 75; }
(cd go && GOTOOLCHAIN=local go mod download) || { echo "Prérequis absent : les modules de go/go.sum."; exit 75; }
(cd go && GOTOOLCHAIN=local go test -count=1 ./...)
```

**Retire** : `actions/setup-go` et son cache.

**Volume** : `~/.cache/go-build`, le `GOCACHE` par défaut de Go. ci-banc l'a demandé à lcars-fleet,
qui le monte depuis sur son runner de code (le volume `lcars-ci-go-build`) ; l'en-tête de
`scripts/ci/recettes/go.sh`, écrit avant, dit encore qu'il n'est pas monté. Sur un runner qui ne
le monte pas, le job reste vert, mais il recompile la bibliothèque standard et les dépendances à
chaque run (en tête de `scripts/ci/recettes/go.sh`, avec les runs).

**Ce qu'il paie**, en octets écrits / octets reçus / durée :

| Step | Au froid (run 6580) | À chaud (run 6578, job `go`) |
|---|---|---|
| « Outils — Go » | 359 378 944 / 73 127 366 / 8,7 s | 16 384 / 0 / 22 ms |
| « Dépendances — Go » | 2 641 920 / 52 758 / 325 ms | 4 096 / 0 / 20 ms |
| « Suite », ses lignes | | 132 997 120 écrits, 200 reçus (run 6578) : `go test` 133 005 312 (run 6580) |

Les entrées publiées au froid (run 6580) : la toolchain 244 338 523 octets, les modules 123 652. Le job `go` dure 4,9 s à chaud (run 6578).

À chaud, `go test` écrit 133 Mo : sur un `GOCACHE` neuf, Go recompile sa bibliothèque standard et la
dépendance. C'est la part que le volume `~/.cache/go-build` épargnerait. « Outils — Go » écrit
16 384 octets à chaud : le compteur de télémétrie que `go version` crée sous `~/.config/go` (en tête
de `go.sh`).

### 4.6 Java et Gradle, build-logic en Kotlin DSL compris

Le JDK Temurin de `.tool-versions`, la distribution Gradle de son wrapper, puis les dépendances de
ses verrous, lues par `GRADLE_RO_DEP_CACHE`. Un projet à build-logic en Kotlin DSL ajoute une
entrée : ce que Gradle écrit en compilant son build-logic et ses scripts, liée dans le `~/.gradle`
neuf du job. Ses tâches en sortent `FROM-CACHE`, et aucun script n'est recompilé. ci-banc porte les
deux formes : `java/` (un projet Gradle simple) et `gradle-kts/` (à build-logic).

**Recettes**, dans le dépôt, à garder telles quelles : `scripts/ci/socle.sh`, `scripts/ci/recettes/java.sh`.

**Steps**, dans cet ordre. `java` et `java-deps` nomment tous les projets Gradle du dépôt (un seul
JDK par job), et `gradle` se joue une fois par projet. Un projet sans build-logic n'a pas le dernier :

```yaml
      # Le JDK Temurin de `java/.tool-versions`, le même que celui de `gradle-kts/.tool-versions` (un
      # seul JDK par job, celui de `JAVA_HOME` : la recette refuse deux versions) : téléchargé une fois
      # par version, rangé sous `$LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/`, relu ensuite ; posé sur le
      # `PATH` et en `JAVA_HOME`.
      - name: Outils — Java
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run java {0}
        run: bash scripts/ci/recettes/java.sh java java gradle-kts
```

```yaml
      # La distribution Gradle de `java/gradle/wrapper/gradle-wrapper.properties` : téléchargée une
      # fois par version, rangée de même, puis LIÉE là où le wrapper la cherche (`~/.gradle/wrapper/
      # dists/…`) : `gradlew` la prend sans rien télécharger, ce que le step prouve.
      - name: Outils — Gradle
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run gradle {0}
        run: bash scripts/ci/recettes/java.sh gradle java
```

```yaml
      # La distribution Gradle du wrapper de `gradle-kts/`, le projet Gradle à build-logic : la même
      # entrée, liée de même, et la preuve que CE wrapper la prend sans rien télécharger.
      - name: Outils — Gradle (gradle-kts)
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run gradle-kts {0}
        run: bash scripts/ci/recettes/java.sh gradle gradle-kts
```

```yaml
      # Les dépendances de `java/gradle.lockfile` et de `gradle-kts/` (son verrou, et ceux de son
      # build-logic : le plugin `kotlin-dsl`, ce qu'il tire, le compilateur Kotlin), téléchargées une
      # fois par verrous, scripts des builds et version de Gradle, rangées de même dans UNE entrée
      # (`GRADLE_RO_DEP_CACHE` est une variable du job), lues par `GRADLE_RO_DEP_CACHE` (le cache en
      # lecture seule de Gradle) : « Suite » ne télécharge rien. Le reste de `~/.gradle` : en tête de
      # `scripts/ci/recettes/java.sh`.
      - name: Dépendances — Java
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run java-deps {0}
        run: bash scripts/ci/recettes/java.sh java-deps java gradle-kts
```

```yaml
      # Ce que Gradle écrit en compilant le build-logic de `gradle-kts/` et ses scripts Kotlin DSL (les
      # sorties des tâches du build-logic dans le cache de build, les scripts compilés, leurs
      # accesseurs, le classpath instrumenté, l'API de Gradle générée) : produit une fois par contenu
      # du build-logic et des scripts, rangé de même, puis LIÉ dans le `~/.gradle` neuf du job.
      # « Suite » en sort le build-logic `FROM-CACHE` et ne recompile aucun script.
      - name: Build-logic — Gradle (gradle-kts)
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run build-logic {0}
        run: bash scripts/ci/recettes/java.sh build-logic gradle-kts
```

**Déclare**, dans chaque projet Gradle :

- `.tool-versions` : `java temurin-<version>+<build>`, le seul JDK (le build ne déclare pas de
  `toolchain`) ;
- `sommes-ci`, une ligne par architecture : `temurin <version>+<build> linux-<arch> <sha256>`, la
  somme du `<archive>.sha256.txt` de la release d'Adoptium ;
- le wrapper commité : `gradlew`, `gradle/wrapper/gradle-wrapper.jar`, et
  `gradle-wrapper.properties` avec sa `distributionSha256Sum` et les chemins par défaut du
  wrapper ;
- dans `gradle.properties`, `org.gradle.daemon=false` ;
- dans le build, `dependencyLocking { lockAllConfigurations() }` et son `gradle.lockfile` commité,
  la tâche `resoudre` (elle résout toutes les configurations) et `outputs.upToDateWhen { false }`
  sur `test` ; `.gradle/` dans le `.gitignore` ;
- un projet à build-logic, en plus :
  - `org.gradle.caching=true` (la recette le refuse sans) ;
  - `outputs.cacheIf { false }` sur `test` et sur la compilation du projet ;
  - les verrous du build-logic commités : son `gradle.lockfile` et le
    `buildscript-gradle.lockfile` de son classpath ;
  - `kotlin.compiler.execution.strategy=in-process` dans son `gradle.properties` ;
  - `.kotlin/` dans le `.gitignore`.

  Dans ci-banc, `gradle-kts/` en est l'exemple ; l'en-tête de `scripts/ci/recettes/java.sh` donne
  les commandes qui écrivent les verrous.

**Pose** : le `bin/` du JDK sur le `PATH`, `JAVA_HOME`, `GRADLE_RO_DEP_CACHE`. Dans le `~/.gradle`
neuf du job, il pose le lien de la distribution, et pour un build-logic les liens de ses unités.

**« Suite »**, pour un projet simple puis pour un projet à build-logic. La ligne `resoudre` de ce
dernier sort en 75 sur une dépendance introuvable, et rend le code de Gradle sur un build-logic
cassé :

```sh
command -v java >/dev/null && [ "$(java -XshowSettings:properties -version 2>&1 | sed -n 's/^ *java\.vendor\.version = //p')" = "Temurin-$(sed -n 's/^java temurin-//p' java/.tool-versions)" ] || { echo "Prérequis absent : java (le Temurin de java/.tool-versions)."; exit 75; }
(cd java && ./gradlew --version >/dev/null) || { echo "Prérequis absent : le Gradle de java/gradle/wrapper/gradle-wrapper.properties."; exit 75; }
(cd java && ./gradlew -q resoudre) || { echo "Prérequis absent : les dépendances de java/gradle.lockfile."; exit 75; }
(cd java && ./gradlew --offline test)
```

```sh
command -v java >/dev/null && [ "$(java -XshowSettings:properties -version 2>&1 | sed -n 's/^ *java\.vendor\.version = //p')" = "Temurin-$(sed -n 's/^java temurin-//p' gradle-kts/.tool-versions)" ] || { echo "Prérequis absent : java (le Temurin de gradle-kts/.tool-versions)."; exit 75; }
(cd gradle-kts && ./gradlew --version >/dev/null) || { echo "Prérequis absent : le Gradle de gradle-kts/gradle/wrapper/gradle-wrapper.properties."; exit 75; }
r=0; o=$(cd gradle-kts && ./gradlew --console=plain resoudre 2>&1) || r=$?; printf '%s\n' "$o"; [ "$r" -eq 0 ] || { ! printf '%s\n' "$o" | grep -qE 'Could not (resolve|download|GET|HEAD)|No cached version|was not found in any of the following sources' || { echo "Prérequis absent : les dépendances de gradle-kts/gradle.lockfile et de son build-logic."; exit 75; }; exit "$r"; }
(cd gradle-kts && ./gradlew --offline --console=plain test)
```

**Retire** : `actions/setup-java`, `gradle/actions/setup-gradle`, l'`actions/cache` de `~/.gradle`.

**Volume** : aucun.

**Ce qu'il paie**, en octets écrits / octets reçus / durée :

| Step | Au froid (run 6580) | À chaud (run 6578, job `java`) |
|---|---|---|
| « Outils — Java » | 458 395 648 / 146 463 870 / 13,3 s | 8 192 / 0 / 43 ms |
| « Outils — Gradle » | 289 243 136 / 139 798 650 / 12,2 s | 155 648 / 200 / 485 ms |
| « Outils — Gradle (gradle-kts) » | 32 768 / 0 / 426 ms | 32 768 / 0 / 457 ms |
| « Dépendances — Java » | 1 324 232 704 / 118 848 500 / 89,1 s | 4 096 / 0 / 132 ms |
| « Build-logic — Gradle (gradle-kts) » | 1 090 629 632 / 0 / 48,4 s | 0 / 0 / 1,5 s |
| « Suite », ses lignes | | 6 787 072 écrits, 252 reçus (run 6578) : `java/` 1 847 296, `gradle-kts/` 4 935 680, dont 4 513 792 pour `resoudre` (run 6580) |

Les entrées publiées au froid (run 6580) : le JDK 316 681 384 octets, la distribution 152 004 407, les dépendances des deux projets 114 875 242, le build-logic 535 649 091. Le job `java` dure 33,2 s à chaud (run 6578).

Au froid, les dépendances et le build-logic coûtent le plus : « Dépendances — Java » résout deux
fois, en ligne puis hors ligne, et chaque résolution compile le build-logic dans un `~/.gradle` neuf
(89,1 s, run 6580). Un projet sans build-logic paie quelques secondes (en tête de `java.sh`). À chaud,
« Outils — Gradle » écrit 155 648 octets : le lien, et `gradlew --version`, qui extrait les
bibliothèques natives du client dans le `~/.gradle` neuf du job.

### 4.7 apt : un jeu de paquets système

Les paquets que le projet déclare, et leurs dépendances, d'Ubuntu ou d'un dépôt tiers déclaré. Ils
sont résolus, téléchargés et extraits une fois par contenu de la déclaration et par identité de
l'image, puis relus sans index apt, sans `apt-get` ni `dpkg`. ci-banc en a deux : Qt 6, CMake et fish
d'un PPA pour `qt/`, et les bibliothèques de Chromium pour `node/` (section 4.8).

**Recettes**, dans le dépôt, à garder telles quelles : `scripts/ci/socle.sh`, `scripts/ci/recettes/apt.sh`.

**Step**, un par jeu, après les autres chaînes (ses variables valent pour TOUS les steps qui le
suivent) :

```yaml
      # Le jeu apt de `qt/paquets-ci` (CMake, Qt 6, son greffon `offscreen` et ses modules QML, et
      # fish d'un PPA déclaré en http://) : résolu, téléchargé et extrait une fois par contenu de la
      # déclaration et identité de l'image, rangé de même, relu ensuite sans index apt, sans
      # apt-get ni dpkg. Ses `bin/` sur le `PATH`, et `LD_LIBRARY_PATH`, `CMAKE_PREFIX_PATH`,
      # `PKG_CONFIG_PATH`, `QT_PLUGIN_PATH` et `QML_IMPORT_PATH` vers l'entrée : pour tous les steps
      # qui suivent, d'où sa place après les autres chaînes, avec les steps de Node qui le suivent.
      - name: Outils — apt
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run apt {0}
        run: bash scripts/ci/recettes/apt.sh apt qt
```

**Déclare**, dans `<projet>/paquets-ci`, une ligne par élément :

- `paquet <nom>[=<version>]` ;
- `depot <clé> <url> <suite> <composant>…`, un dépôt tiers en `http://` seulement (le proxy apt du
  runner ne sert pas `https://`), signé par `<clé>`, le fichier `.asc` de sa clé publique, dans
  `<projet>` ;
- `env <variable> <chemin>[:<chemin>…]`, une variable posée pour les steps suivants, ses chemins
  relatifs à l'entrée (`QT_PLUGIN_PATH`, `QML_IMPORT_PATH` pour Qt) ;
- `revision <texte>` : la changer, c'est résoudre de nouveau, et reprendre les mises à jour de
  sécurité.

**Pose** : les `bin/` du jeu sur le `PATH` ; `LD_LIBRARY_PATH`, `CMAKE_PREFIX_PATH`,
`PKG_CONFIG_PATH` et les `env` déclarées, devant leur valeur courante.

**Ce qu'un job peut faire de l'entrée** : en lire tout, et en exécuter les programmes. Un module
python importé depuis l'entrée (par un `PYTHONPATH` déclaré en `env`, ou par un programme du jeu)
y écrit son `__pycache__/`, et le job suivant relit l'entrée sans la repréparer : la somme de
l'entrée (`.contenu`) ne lit aucun répertoire `__pycache__`. Le projet n'a rien à poser pour
cela, ni `PYTHONDONTWRITEBYTECODE`, ni précompilation.

**Ce qui la rend invalide** : tout autre fichier, lien ou répertoire écrit, modifié ou retiré dans
l'entrée depuis sa publication, `.paquets` et `.env` compris, et un `.pyc` posé à côté de son
source (hors d'un `__pycache__/`). Le job suivant la refuse, rouge (« … existe mais n'est pas une
entrée valide ») : il ne la reprépare pas, et ne la réécrit pas. Réglage du cache : l'effacer. Ce
que la somme ne voit pas : ce qui est écrit dans un `__pycache__/` autrement que par
l'interpréteur, qui y réécrit un `.pyc` dès qu'il ne correspond plus à la date et à la taille de
son source. Les entrées publiées avant cette règle sont relues telles quelles : leur clé n'a pas
changé, et leur somme est la même quand leurs paquets ne livrent aucun `__pycache__/`.

**« Suite »** : un prérequis qui sort en 75 si le jeu n'est pas posé, puis la suite. Pour `qt/` :

```sh
command -v cmake >/dev/null && command -v ctest >/dev/null && command -v fish >/dev/null && [ -f "${QML_IMPORT_PATH%%:*}/QtQuick/qmldir" ] && [ -f "${QT_PLUGIN_PATH%%:*}/platforms/libqoffscreen.so" ] || { echo "Prérequis absent : le jeu apt de qt/paquets-ci (CMake, Qt 6, ses greffons et ses modules QML, fish)."; exit 75; }
cmake -S qt -B qt/build
cmake --build qt/build --parallel
ctest --test-dir qt/build --output-on-failure
```

**Retire** : les `apt-get update` et `apt-get install` du job. Une image de CI propre au projet n'a
plus de raison d'être, sauf pour un programme qui ne lit qu'un chemin compilé en lui, sans variable
pour le déplacer (en tête de `apt.sh`).

**Volume** : aucun. Le cache apt du runner (apt-cacher-ng, par le proxy) sert les `.deb` à la
préparation seulement.

**Ce qu'il paie**, en octets écrits / octets reçus / durée :

| Step | Au froid (run 6580) | À chaud (run 6578, job `apt`) |
|---|---|---|
| « Outils — apt » | 646 090 752 / 127 386 380 / 13,2 s | 8 192 / 380 / 1,1 s |
| « Suite », ses lignes | | 3 944 448 écrits, 112 reçus (run 6578) : la configuration et la construction CMake, CTest (run 6580) |

Les entrées publiées au froid (run 6580) : les deux jeux de ci-banc, celui de `qt/` et celui de `node/`, 611 658 387 octets. Le job `apt` dure 5,9 s à chaud (run 6578).

### 4.8 Node, npm et Playwright, et le node d'une image sans node

node à la version exacte de `.node-version`, puis les dépendances npm de `package-lock.json` (`npm
ci` une fois par verrou et par node, lié en `node_modules`). S'il joue Playwright, viennent ensuite
les bibliothèques que Chromium demande à l'image, un jeu apt (section 4.7), puis le navigateur, lu
par `PLAYWRIGHT_BROWSERS_PATH`. **Node avec Playwright demande la chaîne apt.**

**Recettes**, dans le dépôt, à garder telles quelles : `scripts/ci/socle.sh`, `scripts/ci/recettes/node.sh`, et pour Playwright
`scripts/ci/recettes/apt.sh`.

**Steps**, dans cet ordre (sans Playwright, les deux du milieu seuls) :

```yaml
      # Le jeu apt de `node/paquets-ci` : les bibliothèques que le Chromium headless de Playwright
      # demande et que l'image n'a pas (NSS, NSPR, ATK, AT-SPI, X, GBM, xkbcommon, ALSA), posé
      # comme celui de Qt ; son `LD_LIBRARY_PATH` vaut pour « Outils — Playwright », qui vérifie
      # par `ldd` que Chromium trouve tout, et pour « Suite ».
      - name: Outils — apt (node)
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run apt-node {0}
        run: bash scripts/ci/recettes/apt.sh apt node
```

```yaml
      # node de `node/.node-version` : l'archive de nodejs.org, vérifiée contre `node/sommes-ci`,
      # téléchargée une fois par version, rangée sous `$LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/`,
      # relue ensuite. Son `bin/` passe devant le node de l'image sur le `PATH` des steps suivants.
      - name: Outils — Node
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run node {0}
        run: bash scripts/ci/recettes/node.sh node node
```

```yaml
      # Les dépendances npm de `node/package-lock.json` : `npm ci` une fois par verrou et par node
      # (ses archives viennent du volume `~/.npm`), rangé de même, puis lié en `node/node_modules` :
      # « Suite » le prend tel quel (son `.pret` vaut pour son node et son verrou), rien n'est
      # effacé ni réécrit.
      - name: Dépendances — Node
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run node-deps {0}
        run: bash scripts/ci/recettes/node.sh node-deps node
```

```yaml
      # Le Chromium headless de Playwright, à la version de `playwright-core` que verrouille
      # `node/package-lock.json` : téléchargé une fois par version, rangé de même, lu par
      # `PLAYWRIGHT_BROWSERS_PATH`.
      - name: Outils — Playwright
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run playwright {0}
        run: bash scripts/ci/recettes/node.sh playwright node chromium-headless-shell
```

**Déclare**, dans `<projet>` :

- `.node-version`, la version exacte, sans `v`, seule sur sa ligne ;
- `sommes-ci`, une ligne par architecture : `node <version> linux-<arch> <sha256>`, la somme de
  `node-v<version>-linux-<arch>.tar.gz` dans `https://nodejs.org/dist/v<version>/SHASUMS256.txt` ;
- `package.json` et `package-lock.json` commités, et `node_modules` dans le `.gitignore`, sans `/` :
  c'est un lien ;
- pour Playwright, `@playwright/test` verrouillé, et `paquets-ci` avec les bibliothèques que le
  navigateur demande sur son image. Quand il en manque une, le journal de « Outils — Playwright » la
  nomme, par `ldd`.

**Pose** : le `bin/` de node sur le `PATH` (devant le node de l'image), le lien `node_modules`,
`PLAYWRIGHT_BROWSERS_PATH`.

**« Suite »**, sans `npx` (il interroge le registre npm à chaque appel) :

```sh
command -v node >/dev/null && command -v npm >/dev/null && [ "$(node -v)" = "v$(cat node/.node-version)" ] || { echo "Prérequis absent : node et npm (la version de node/.node-version)."; exit 75; }
{ node -v && cat node/package-lock.json; } | cmp -s - node/node_modules/.pret || { rm -rf node/node_modules && (cd node && npm ci --no-audit --no-fund --no-update-notifier) && { node -v && cat node/package-lock.json; } >node/node_modules/.pret; } || { echo "Prérequis absent : les dépendances npm de node/package-lock.json."; exit 75; }
o=$(cd node && node_modules/.bin/playwright install --dry-run chromium-headless-shell) && d=$(printf '%s\n' "$o" | sed -n 's/^ *Install location: *//p' | head -n 1) && [ -f "$d/INSTALLATION_COMPLETE" ] && e=$(ls "$d"/*/chrome-headless-shell) && ! ldd "$e" | grep -q 'not found' || { echo "Prérequis absent : le Chromium headless de Playwright (la version de node/package-lock.json) et ses bibliothèques (node/paquets-ci)."; exit 75; }
(cd node && node --test 'tests/*.test.mjs')
(cd node && node_modules/.bin/playwright test)
```

**Retire** : `actions/setup-node`, l'`actions/cache` de `node_modules`, de `~/.npm` ou des
navigateurs de Playwright, `npx playwright install --with-deps` (son `--with-deps` joue
`apt-get`).

**Volume** : aucun de plus. `npm ci` lit `~/.npm` à la préparation.

**Une image sans node.** `actions/checkout` est joué par le node du conteneur. Un job dont l'image
n'en a pas (`espressif/idf:v5.3.2`, par exemple) pose le node des actions **avant le checkout**,
dans la partie `avant le checkout`. Le step à coller est en tête de `scripts/ci/recettes/node.sh`,
entre ses marques `# >>> node-des-actions` et `# <<< node-des-actions`, sans le `#` de tête. Il ne
lit ni la recette ni le socle, puisque le dépôt n'est pas encore là. Le projet y déclare
`NODE_VERSION` (le contenu de son `.node-version`) et `NODE_SHA256` (la somme `linux-x64` de son
`sommes-ci`). Avec la même version, c'est la même entrée que « Outils — Node ». Il retire de son
`ci.yml` le step qui téléchargeait node à chaque run. Ce step télécharge node par `curl` à froid :
une image qui n'a ni curl ni git (une Debian ou une Ubuntu nue, `debian:trixie`, `ubuntu:26.04`)
prend plutôt l'amorce (section 4.12), qui pose node par apt, avec git, curl et le reste.

**Ce qu'il paie**, en octets écrits / octets reçus / durée :

| Step | Au froid (run 6580) | À chaud (run 6578, job `node`) |
|---|---|---|
| « Outils — apt (node) » | 344 580 096 / 80 253 192 / 7,1 s | 4 096 / 270 / 812 ms |
| « Outils — Node » | 298 840 064 / 65 223 874 / 6,1 s | 4 096 / 0 / 53 ms |
| « Dépendances — Node » | 22 282 240 / 0 / 680 ms | 0 / 0 / 103 ms |
| « Outils — Playwright » | 434 241 536 / 138 823 518 / 15,4 s | 4 096 / 90 / 1,0 s |
| « Suite », ses lignes | | 339 968 écrits, 0 reçu (run 6578) : `playwright test` 331 776 (run 6580) |

Les entrées publiées au froid (run 6580) : node 224 474 581 octets, les dépendances 19 095 845, Chromium 299 138 926 ; le jeu apt de `node/` est compté avec celui de `qt/` (section 4.7). Le job `node` dure 4,6 s à chaud (run 6578).

Au froid, « Dépendances — Node » ne reçoit rien : les archives étaient déjà sur le volume `~/.npm`
(run 6580). Le node des actions, dans une image sans node (run 6579, `espressif/idf:v5.3.2`, le
`ci.yml` type et ce step) : « outils : node 26.13.1 en cache, rien de téléchargé », puis le checkout
y tourne et le job est vert. Ce step n'est pas mesuré : il précède le checkout, donc l'instrument.
À froid, il écrit 298 840 064 octets et en reçoit 65 205 145 en 6,0 s (run 6555, en tête de
`node.sh`).

### 4.9 Astro : un site statique sur la chaîne Node

Un site Astro, de la forme de zurp-astro-site : des pages statiques, des images locales traitées
par `astro:assets` et sharp, aucun réseau au build hors des dépendances. Il prend la chaîne Node
telle qu'elle est (section 4.8) : node à la version exacte de `.node-version`, puis `npm ci` une
fois par verrou et par node, lié en `node_modules`. Ce qu'Astro demande de plus se règle chez le
site, dans sa configuration et dans `## Test` : ses caches hors de `node_modules`, sa télémétrie
coupée, et une vérification après la suite. Le sous-projet de ci-banc qui le prouve est `astro/` :
Astro 7.3.5 et sharp 0.35.5, les versions de zurp-astro-site, sur node 26.13.1.

**Recettes**, dans le dépôt, à garder telles quelles : `scripts/ci/socle.sh`,
`scripts/ci/recettes/node.sh`. Astro n'a pas de recette à lui. Ni apt ni Playwright, sauf si le
site joue Playwright (section 4.8).

**Steps**, dans la partie `chaînes`, dans cet ordre : « Outils — Node » (son bloc de la
section 4.8, sur le `.node-version` du site : `node.sh node .` pour un site à la racine), puis ses
dépendances :

```yaml
      # Les dépendances npm du site Astro, `astro/package-lock.json` (Astro et sharp) : la recette
      # de `node/`, sur le node de « Outils — Node » (`astro/.node-version` déclare le même : un seul
      # node par job), `npm ci` une fois par verrou et par node, rangé de même, lié en
      # `astro/node_modules`. Astro et Vite n'y écrivent rien : leurs caches sont sous `astro/.cache/`
      # (`astro/astro.config.mjs`), refaits à chaque job ; « Entrées — Astro inchangées » le vérifie.
      - name: Dépendances — Astro
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run astro-deps {0}
        run: bash scripts/ci/recettes/node.sh node-deps astro
```

Puis, dans la partie `après la suite`, la vérification que la construction n'a rien écrit dans
l'entrée des dépendances :

```yaml
      # L'entrée des dépendances de `astro/` que le job a lue, après la construction du site : la
      # recette la relit, et sa somme de contenu doit être celle de sa publication. Sinon rouge, avec
      # ce qui y a été écrit depuis (le cache d'Astro ou de Vite, s'il est retourné dans
      # `node_modules`).
      - name: Entrées — Astro inchangées
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run astro-inchangees {0}
        run: |
          bash scripts/ci/recettes/node.sh node-deps astro || { e=$(dirname "$(readlink -f astro/node_modules)"); echo "Écrit dans $e depuis sa publication :"; find "$e" -newer "$e/.contenu" -printf '  %P\n' | head -n 50; exit 1; }
```

Ces deux steps rejouent la même recette : le second relit l'entrée, recalcule la somme de son
contenu et la compare à celle de sa publication. Le perdant d'une course, le job suivant et ce step
lisent la même chose ; seul ce step le dit dans le job qui a écrit.

**Un seul node par job.** « Outils — Node » met son node sur le `PATH` de tous les steps qui le
suivent. Dans ci-banc, `node/` et `astro/` sont dans le même job : `astro/.node-version` déclare le
node de `node/` (26.13.1), et « Dépendances — Astro » refuse un node qui n'est pas celui de son
`.node-version`. Un site seul déclare le sien.

**Déclare**, dans le site :

- `.node-version`, la version exacte, sans `v`, seule sur sa ligne, et `sommes-ci` avec sa somme
  (section 4.8). Quand ci-banc l'a lu, zurp-astro-site n'avait que `node-version: 24` dans son
  `ci.yml` et `engines: ">=24"` : un tel site déclare une version 24 exacte, et sa somme ;
- `package.json` et `package-lock.json` commités, et `node_modules` dans le `.gitignore`, sans `/` ;
- dans `astro.config.mjs`, les deux caches hors de `node_modules` :

  ```js
  export default defineConfig({
    cacheDir: "./.cache/astro/",
    vite: {
      cacheDir: "./.cache/vite/",
    },
  });
  ```

- dans le `.gitignore`, `.cache/` et `.astro/` (les types qu'Astro génère au build).

**Où va le cache d'Astro, et pourquoi.** Par défaut, Astro range son cache dans
`node_modules/.astro/` (`cacheDir` : les images traitées, sous `assets/`), et il fixe celui de Vite
à `node_modules/.vite/` (le `cacheDir` que pose `astro/dist/core/create-vite.js`) ; pendant `astro
build`, Vite y écrit le pré-assemblage de ses dépendances (`deps/`). Sur la chaîne Node,
`node_modules` est un lien vers l'entrée immuable des dépendances : le premier build écrirait donc
dans l'entrée. Sa somme de contenu ne serait plus celle de sa publication, et le job suivant la
refuserait, rouge, jusqu'à ce qu'on l'efface à la main ; deux jobs simultanés du même dépôt y
écriraient ensemble. Les deux caches vont donc dans le site, sous `.cache/` : ni entrée ni volume,
refaits à chaque job. Les deux réglages sont nécessaires, chacun pour son cache (run 6610, job
`mutants`, chaque mutant sur une entrée neuve) :

- sans `cacheDir`, le build écrit `node_modules/.astro/assets/banc.<empreinte>.webp` dans l'entrée,
  et « Entrées — Astro inchangées » rougit en le nommant ;
- sans `vite.cacheDir`, il y écrit `node_modules/.vite/deps/` (`_metadata.json` et les modules
  pré-assemblés de la barre d'outils d'Astro), et le step rougit de même ;
- avec les deux, le step est vert (le témoin).

Ce que le retraitement écrit à chaque job : le build de `astro/` écrit 1 978 368 octets la première
fois dans un job et 745 472 les suivantes (run 6610, job `telemetrie`) ; le cache d'Astro fait
1 024 octets (une image), celui de Vite 1 171 578. Un site qui traite beaucoup d'images retraite
chacune à chaque job : c'est ce chiffre qui grandit avec lui, et la raison de rouvrir la question
d'un cache conservé.

**La télémétrie.** Astro (`@astrojs/telemetry` 3.3.3) envoie à chaque `astro build` un
événement à `https://telemetry.astro.build/api/v1/record`, y compris en CI : `ci-info` y reconnaît
le job (`CI=true`), et l'événement part sous l'identifiant `CI.<nom>` au lieu de l'identifiant
anonyme. Le premier build écrit aussi `~/.config/astro/config.json` (125 octets). Mesuré sur
`astro/` (run 6610, job `telemetrie`, quatre builds de suite) : télémétrie laissée, 4 390 et
4 915 octets reçus, 3 162 et 3 108 envoyés ; coupée, 110 et 0 reçus, 42 et 0 envoyés. C'est du
réseau qui ne sert pas la suite : `ASTRO_TELEMETRY_DISABLED=1` la coupe, sur la ligne du build de
`## Test`. Coupée, elle n'écrit rien non plus sous `~/.config/astro` (constaté hors du runner, sur
la même version d'Astro : la variable est lue avant la configuration).

**« Suite »**, sans `npx` ni `npm run` (npm écrit un journal sous `~/.npm/_logs` à chaque appel,
sur le volume), la télémétrie coupée sur la ligne du build, puis ce que le site vérifie de `dist/` :

```sh
command -v node >/dev/null && command -v npm >/dev/null && [ "$(node -v)" = "v$(cat astro/.node-version)" ] || { echo "Prérequis absent : node et npm (la version de astro/.node-version)."; exit 75; }
{ node -v && cat astro/package-lock.json; } | cmp -s - astro/node_modules/.pret || { rm -rf astro/node_modules && (cd astro && npm ci --no-audit --no-fund --no-update-notifier) && { node -v && cat astro/package-lock.json; } >astro/node_modules/.pret; } || { echo "Prérequis absent : les dépendances npm de astro/package-lock.json."; exit 75; }
(cd astro && ASTRO_TELEMETRY_DISABLED=1 node_modules/.bin/astro build)
(cd astro && node --test 'tests/*.test.mjs')
```

Dans ci-banc, `astro/tests/dist.test.mjs` vérifie que la page est construite et que l'image locale y est traitée :
réencodée en WebP, à la largeur que la page demande (320, donc 320 × 240). La largeur passée à 300
dans `astro/src/pages/index.astro` le rougit (run 6610, mutant `largeur` : la ligne des tests sort
en erreur, « Entrées — Astro inchangées » reste verte). Un site y met sa propre vérification
(zurp-astro-site : `node scripts/check-dist.mjs`).

**Retire**, l'exemple de zurp-astro-site tel que ci-banc l'a lu :

- `actions/setup-node@v4` et son `node-version: 24` : « Outils — Node » pose le node de
  `.node-version` ;
- le `npm ci` brut de son `## Test` (`npm ci && ZURP_CATALOG=simulator npm run build && …`) : la
  ligne qui garde `node_modules` s'il vaut pour ce node et ce verrou le remplace, et `npm run build`
  devient `ZURP_CATALOG=simulator ASTRO_TELEMETRY_DISABLED=1 node_modules/.bin/astro build`. Ses
  autres `npm run` deviennent la commande de leur script (`npm test` : `node --test
  test/*.test.mjs`).

Son `astro.config.mjs` lit `GITHUB_SHA`, puis `git rev-parse HEAD` sans lui : l'image du gabarit
porte git, et `## Test` ne nomme pas `GITHUB_SHA`.

**Volume** : aucun de plus. `npm ci` lit `~/.npm` à la préparation. Le cache d'Astro n'a ni entrée
ni volume : il est refait à chaque job.

**Ce qu'il paie**, en octets écrits / octets reçus / durée :

| Step | Au froid (run 6610, job `froid`) | À chaud (run 6610, job `lignes`) |
|---|---|---|
| « Outils — Node » | 298 840 064 / 65 523 178 / 56,1 s | 4 096 / 0 / 484 ms |
| « Dépendances — Astro » | 160 706 560 / 0 / 2,3 s | 0 / 0 / 4,0 s |
| « Suite », ses quatre lignes Astro | — | 1 978 368 / 0 / 1,1 s, dont le build 1 978 368 / 0 / 991 ms |
| « Entrées — Astro inchangées » | 0 / 0 / 201 ms | 0 / 0 / 265 ms |

Assemblée seule à partir du document d'adoption de ci-banc (run 6610, job `assemblage-astro`, au
chaud) : « Outils — Node » 4 096 / 110 / 108 ms, « Dépendances — Astro » 0 / 110 / 3,1 s, « Suite »
(ses quatre lignes seules) 1 978 368 / 112 / 2,3 s, « Entrées — Astro inchangées » 0 / 0 / 274 ms ;
le job dure 7,6 s.

L'entrée des dépendances fait 133 822 215 octets (187 paquets, dont sharp et sa libvips, et la
liaison native de Rolldown, le moteur de Vite 8) ; celle de node, 224 474 581, est celle de `node/`.
Au froid du job `froid`, `npm ci` ne reçoit rien : les archives étaient sur `~/.npm`. Le premier job
de ci-banc qui a préparé cette entrée, sur un `~/.npm` qui ne les avait pas, écrit 181 653 504
octets, en reçoit 18 746 665, en 29,7 s (run 6601). Au froid, la « Suite » de ci-banc est un seul
step (1 600 315 392 / 0 / 100,4 s, toutes ses chaînes) : ses lignes Astro sont mesurées au chaud,
une par step, et elles ne lisent que l'entrée publiée. À chaud, la partie Astro de « Suite » ne
reçoit rien et n'écrit que ce que le build écrit : `dist/`, `.astro/` et les deux caches.

**La voie actuelle, en face.** `astro/` joué comme zurp-astro-site le jouait quand ci-banc l'a
mesuré (run 6610, job `voie-actuelle-2`, le second de deux : le chaud) : `actions/setup-node@v4` en
node 24, sans `cache:`, puis `npm ci`, puis `npm run build`, sur la configuration du site sans ses
deux caches.

| Step | La voie actuelle, à chaud | La chaîne Node, à chaud |
|---|---|---|
| node | `setup-node` : 61 207 145 reçus, 61,4 s (« Attempting to download 24... », node 24.22.3 de `github.com/actions/node-versions`) | « Outils — Node » : 4 096 / 0 / 484 ms |
| les dépendances | `npm ci` : 162 648 064 / 4 722 / 3,1 s | « Dépendances — Astro » : 0 / 0 / 4,0 s |
| le build | `npm run build` : 1 929 216 / 5 100 / 1,2 s, dont la télémétrie | 1 978 368 / 0 / 991 ms |
| les tests de `dist/` | 0 / 0 / 167 ms | 0 / 0 / 110 ms |
| ensemble | 164 577 280 écrits, 61 216 967 reçus, 65,9 s | 1 982 464 écrits, 0 reçu, 5,8 s, la vérification d'après la suite comprise |

`setup-node` retélécharge node à chaque job : il ne trouve pas de node 24 dans son cache d'outils
(le répertoire `hostedtoolcache` de l'image, neuf à chaque job ; le node 24.19.0 de l'image est
dans son répertoire `acttoolcache`). `npm ci` réécrit `node_modules` en entier à chaque job, même
quand `~/.npm` a toutes les archives. La durée de « Dépendances — Astro » à chaud est surtout la
somme du contenu de l'entrée, recalculée à chaque lecture ; « Entrées — Astro inchangées » la
recalcule encore.

**Deux jobs simultanés** (run 6610, job `course`, a et b, partis sans entrée sous
`<cache>/fleet/ci-banc/essai-45-course-6610`, retirée à la fin) : node préparé par les deux, publié
par a, b le dit (« un autre job a publié l'entrée entre-temps ») ; les dépendances d'Astro
préparées de 00:31:54,910 à 57,854 (b) et de 54,997 à 58,115 (a), publiées par b, a le dit. Puis
dans chacun les quatre lignes Astro de « Suite » et la commande de « Entrées — Astro inchangées »,
telles quelles : vertes. Une entrée par clé, aucun `.prepa.*`, la somme de l'entrée inchangée et
aucun fichier plus récent que sa publication, dans les deux jobs.

**En bref — astro.** ci-banc résume chaque chaîne de son document d'adoption par un bloc `En
bref`, que son essai d'assemblage a lu tel quel (run 6610, job `assemblage-astro`) ; voici celui
d'Astro. `fichiers` nomme ce que la chaîne lit : les recettes du gabarit, ce que déclare le
sous-projet `node/` de ci-banc, dont « Outils — Node » pose le node, et son sous-projet `astro/`,
qui la prouve ; un site y met les siens. `steps` nomme, dans l'ordre, les `<step>` de mesure de ses
steps de la partie `chaînes`, et `apres` celui de son step de la partie `après la suite` : ce sont
les `<step>` que le projet ajoute à la partie `steps mesurés`. `suite` nomme son bloc de lignes de
« Suite » :

```text
fichiers  scripts/ci/socle.sh scripts/ci/recettes/node.sh node/.node-version node/sommes-ci astro
steps     node astro-deps
apres     astro-inchangees
suite     astro
```


### 4.10 ESP-IDF

IDF, cloné une fois par version à l'étiquette et au commit déclarés. Puis les outils de construction
de ses cibles (la chaîne de la cible, cmake, ninja, les ELF de la ROM ; ni openocd, ni gdb, ni qemu)
et l'environnement Python d'IDF, une fois par IDF, cibles et interpréteur. Puis les composants du
registre d'Espressif que verrouille `dependencies.lock`, dans un miroir partiel lu avant le
registre. Le job reste dans l'image par défaut. **ESP-IDF demande la chaîne Python** pour un
interpréteur épinglé : « Outils — Python » le précède. Sans lui, le venv d'IDF prend le `python3` de
l'image, qui doit porter `venv`.

**Recettes**, dans le dépôt, à garder telles quelles : `scripts/ci/socle.sh`, `scripts/ci/recettes/idf.sh`, et pour l'interpréteur
`scripts/ci/recettes/python.sh`.

**Steps**, dans la partie `chaînes`, dans cet ordre :

```yaml
      # L'interpréteur de `python/.python-version`, que l'image n'a pas : l'archive de
      # python-build-standalone, vérifiée contre `python/sommes-ci`, téléchargée une fois par
      # version, rangée sous `$LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/`, relue ensuite. Son `bin/`
      # est mis sur le `PATH` : c'est le `python3` de tous les steps qui suivent.
      - name: Outils — Python
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run python {0}
        run: bash scripts/ci/recettes/python.sh python python
```

```yaml
      # ESP-IDF à l'étiquette et au commit de `idf/sommes-ci` (et ses sous-modules), sans ses `.git`,
      # ses `.py` compilés pour le `python3` du `PATH` : cloné une fois par version, rangé sous
      # `$LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/`, relu ensuite ; `IDF_PATH` par `$GITHUB_ENV`. Ni
      # image d'Espressif, ni `container:` de plus : l'image du job.
      - name: Outils — ESP-IDF
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run idf {0}
        run: bash scripts/ci/recettes/idf.sh idf idf
```

```yaml
      # Les outils de construction des cibles de `idf/sommes-ci` (la chaîne de la cible, cmake,
      # ninja, les ELF de la ROM ; ni openocd, ni gdb, ni qemu), vérifiés par `idf_tools.py` contre
      # les sommes qu'Espressif publie, et l'environnement Python d'IDF : préparés une fois par IDF,
      # cibles et interpréteur, rangés de même ; `IDF_TOOLS_PATH` par `$GITHUB_ENV`, rien sur le
      # `PATH` (leur cmake n'est pas celui de Qt) : la suite lit `export-ci.sh` de l'entrée.
      - name: Outils — ESP-IDF (outils des cibles)
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run idf-outils {0}
        run: bash scripts/ci/recettes/idf.sh idf-outils idf
```

```yaml
      # Les composants du registre d'Espressif que verrouille `idf/dependencies.lock` : un miroir
      # partiel du registre, vérifié contre les `component_hash` du verrou, pris une fois par
      # verrou, rangé de même, lu par le gestionnaire de composants avant le registre
      # (`IDF_COMPONENT_LOCAL_STORAGE_URL`) : « Suite » n'interroge pas le registre.
      - name: Dépendances — ESP-IDF (composants)
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run idf-composants {0}
        run: bash scripts/ci/recettes/idf.sh idf-composants idf
```

Puis, dans la partie `après la suite`, la vérification que la suite n'a rien écrit dans les
entrées :

```yaml
      # Les entrées d'ESP-IDF que le job a lues, après la construction du firmware : leur somme de
      # contenu est celle de leur publication, sinon rouge, avec ce qui y a été écrit.
      - name: Entrées — ESP-IDF inchangées
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run idf-inchangees {0}
        run: bash scripts/ci/recettes/idf.sh inchangees
```

**Déclare**, dans `<projet>` :

- `sommes-ci`, deux lignes : `idf <étiquette> <commit>` (le commit que porte l'étiquette, `git
  ls-remote https://github.com/espressif/esp-idf.git '<étiquette>^{}'`) et `cibles <cible>…` ;
- `dependencies.lock` commité, et `idf_component.yml` qui épingle chaque composant ;
- dans le `.gitignore` : `sdkconfig`, `sdkconfig.old`, `managed_components/`, `build/` ;
- pour l'interpréteur : la déclaration de la chaîne Python, `.python-version` et `sommes-ci`
  (section 4.4), dans le répertoire que nomme « Outils — Python ».

**Pose**, par `$GITHUB_ENV` et rien sur le `PATH` : `IDF_PATH`, `IDF_TOOLS_PATH`,
`IDF_COMPONENT_LOCAL_STORAGE_URL`. « Suite » lit l'environnement d'IDF dans
`$IDF_TOOLS_PATH/export-ci.sh`, dans un sous-shell.

**« Suite »** (la dernière ligne finit par ce que le projet vérifie de son firmware) :

```sh
[ -r "${IDF_TOOLS_PATH:-}/export-ci.sh" ] && (. "$IDF_TOOLS_PATH/export-ci.sh" && [ "v$(sed -n 's/^set(IDF_VERSION_[A-Z]* \([0-9]*\))$/\1/p' "$IDF_PATH/tools/cmake/version.cmake" | paste -sd.)" = "$(sed -n 's/^idf \(v[^ ]*\) .*$/\1/p' idf/sommes-ci)" ]) || { echo "Prérequis absent : ESP-IDF (la version de idf/sommes-ci) et ses outils (export-ci.sh, par IDF_TOOLS_PATH)."; exit 75; }
r=0; o=$(. "$IDF_TOOLS_PATH/export-ci.sh" && cd idf && idf.py reconfigure 2>&1) || r=$?; printf '%s\n' "$o"; [ "$r" -eq 0 ] || { ! printf '%s\n' "$o" | grep -q 'Cannot establish a connection to the component registry' || { echo "Prérequis absent : les composants de idf/dependencies.lock."; exit 75; }; exit "$r"; }
(. "$IDF_TOOLS_PATH/export-ci.sh" && cd idf && idf.py build && bash tests/firmware.sh)
```

**Retire** : `container: espressif/idf:<version>` (le job reprend l'image par défaut, qui porte node :
le step qui téléchargeait node pour le checkout part aussi), et le `. $IDF_PATH/export.sh` de son
step de test, remplacé par `. "$IDF_TOOLS_PATH/export-ci.sh"`. Son `idf.py build` reste tel quel. Le
daemon du runner garde l'image : un projet qui la quitte demande à lcars-fleet de la retirer.

**Volume** : aucun, et pas de ccache (en tête de `idf.sh`, pourquoi). La préparation de
l'environnement d'IDF lit `~/.cache/pip`.

**Ce qu'il paie**, en octets écrits / octets reçus / durée :

| Step | Au froid (run 6580) | À chaud (run 6578, job `idf`) |
|---|---|---|
| « Outils — Python » | 144 785 408 / 36 943 903 / 4,6 s | 4 096 / 0 / 108 ms |
| « Outils — ESP-IDF » | 610 807 808 / 128 106 144 / 69,3 s | 4 096 / 380 / 764 ms |
| « Outils — ESP-IDF (outils des cibles) » | 1 521 131 520 / 209 894 529 / 45,1 s | 4 096 / 90 / 2,1 s |
| « Dépendances — ESP-IDF (composants) » | 217 088 / 94 831 / 2,3 s | 4 096 / 0 / 727 ms |
| « Entrées — ESP-IDF inchangées » | 0 / 0 / 1,3 s | 0 / 0 / 1,2 s |
| « Suite », ses lignes | | 499 523 584 écrits, 182 reçus (run 6578) : la configuration 26 476 544, la construction et la vérification du firmware 473 047 040 (run 6580) |

Les entrées publiées au froid (run 6580) : IDF 416 056 626 octets, ses outils 1 261 094 865, les composants 35 988 ; l'interpréteur, section 4.4. Le job `idf` dure 19,7 s à chaud (run 6578).

« Outils — Python » est au froid dans la section 4.4. Ce que la construction écrit est propre au job,
sans ccache. L'en-tête de `idf.sh` dit pourquoi aucun volume ne le réduit.

### 4.11 Un sysroot : compiler pour une autre architecture

L'arbre des bibliothèques d'une cible d'une autre architecture que le job : le Raspberry Pi OS
trixie arm64, par exemple, avec la libcamera du dépôt Raspberry Pi. Il est résolu sur les dépôts que
la cible emploie, téléchargé et extrait une fois par contenu de sa déclaration, puis relu sans
index, sans `apt-get` ni `dpkg-deb`. Un compilateur croisé le lit (`--sysroot`), et pkg-config : le
projet compile pour sa cible contre les bibliothèques de sa cible. Le sysroot n'est jamais exécuté
par l'hôte du job.

Cette section ne vient pas de ci-banc : elle est écrite par lcars-fleet (son ticket #446, depuis
son exploration #397), et ses runs sont des runs de lcars-fleet. Les blocs nomment le sous-projet
de l'essai, `pi/`.

**Recettes**, dans le dépôt, à garder telles quelles : `scripts/ci/socle.sh`,
`scripts/ci/recettes/sysroot.sh`. Le compilateur croisé vient d'un jeu apt de l'hôte
(`scripts/ci/recettes/apt.sh`, section 4.7), et la `rust-std` de la cible de la chaîne Rust
(section 4.1, « Une cible »).

**Steps**, dans la partie `chaînes` : Rust, le jeu apt du compilateur, puis le sysroot.

```yaml
      # Le compilateur croisé de l'hôte, `pi/hote/paquets-ci` : clang, lld, llvm, libclang (ce que
      # bindgen charge), pkg-config, et qemu-user pour jouer le binaire de la cible. Un jeu apt
      # (section 4.7) : clang et lld compilent et lient pour toute cible.
      - name: Outils — apt
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run apt {0}
        run: bash scripts/ci/recettes/apt.sh apt pi/hote
```

```yaml
      # Le sysroot arm64 de `pi/sysroot-ci` (Raspberry Pi OS trixie, et la libcamera du dépôt
      # Raspberry Pi) : résolu sur les dépôts de la cible, en http://, une fois par contenu de la
      # déclaration (la clé ne lit pas l'image), rangé sous `$LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/`,
      # relu ensuite sans index, sans apt-get ni dpkg-deb. `SYSROOT_ARM64` par `$GITHUB_ENV`, rien
      # sur le `PATH` ni sur `LD_LIBRARY_PATH` : il n'est jamais exécuté.
      - name: Outils — sysroot
        if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
        shell: bash scripts/ci/mesure.sh run sysroot {0}
        run: bash scripts/ci/recettes/sysroot.sh sysroot pi
```

**Déclare**, dans `<projet>/sysroot-ci`, une ligne par élément (`#` commence un commentaire) :

- `architecture <arch dpkg>`, une seule ligne : `arm64`, `armhf` ou `amd64`. Une autre est refusée ;
- `depot <clé> <url> <suite> <composant>…`, un dépôt de la cible, en `http://` seulement (le proxy
  apt du runner ne sert pas `https://` : refusé), signé par `<clé>`, un fichier du projet, en
  `.asc` (armure) ou en `.gpg` (binaire) : apt choisit sa lecture d'après l'extension. Une clé hors
  du projet, ou d'une autre extension, est refusée ;
- `deb <url> <sha256>`, un `.deb` pris à son url (une version que l'index du dépôt ne porte plus),
  vérifié contre sa somme avant qu'apt ou dpkg-deb le lisent ; ses dépendances viennent des
  dépôts ;
- `paquet <nom>[=<version>]`, un paquet du sysroot ; ses dépendances suivent. Un sysroot sans la libc
  de sa cible (`usr/lib/<triplet>/libc.so.6`, un ELF de son architecture) est refusé : `libc6-dev`
  y est, et, pour du C++, `libstdc++-<version>-dev` ;
- `direct <hôte>` : cet hôte est lu en direct, sans le cache apt du runner (index et `.deb`), et le
  journal du step le dit. C'est le recours quand le cache répond en erreur pour cet hôte seul : le
  28/11 et le 29/11, `503 Cannot allocate memory` pour `archive.raspberrypi.com`, qui répond 200 en
  direct ;
- `revision <texte>` : la changer, c'est résoudre de nouveau, et reprendre les mises à jour de la
  cible. À chaud, aucun index n'est lu : l'entrée garde les versions de sa résolution.

Le sysroot du Pi de l'essai (les sommes sont celles des trois `.deb` de libcamera du pool de
Raspberry Pi ; les deux clés, des fichiers du projet : le trousseau `debian-archive-keyring.pgp` de
l'image `debian:trixie`, et la clé du paquet `raspberrypi-archive-keyring`, binaires, nommées en
`.gpg`) :

```text
architecture arm64
direct archive.raspberrypi.com
depot debian-archive-keyring.gpg http://deb.debian.org/debian trixie main
depot debian-archive-keyring.gpg http://deb.debian.org/debian trixie-updates main
depot debian-archive-keyring.gpg http://deb.debian.org/debian-security trixie-security main
depot raspberrypi-archive-keyring.gpg http://archive.raspberrypi.com/debian trixie main
deb http://archive.raspberrypi.com/debian/pool/main/libc/libcamera/libcamera-dev_0.7.2+rpt20261009-1_arm64.deb 5761f70c4ce40f52b7c95eb95950914349f55720f99b84cbeacfffb5f3d8bc0a
deb http://archive.raspberrypi.com/debian/pool/main/libc/libcamera/libcamera0.7_0.7.2+rpt20261009-1_arm64.deb 371424b861f0a6611babab81561c66e7c8cb8160798fe31a2f011826673ff549
deb http://archive.raspberrypi.com/debian/pool/main/libc/libcamera/libcamera-ipa_0.7.2+rpt20261009-1_arm64.deb 0ee197e03669f755dc437d5a1784b10eb12369fad299f5ef87dbc1bbc43a386f
paquet libc6-dev
paquet libstdc++-14-dev
```

et le jeu apt de l'hôte, `pi/hote/paquets-ci` : `paquet clang-18`, `lld-18`, `llvm-18`,
`libclang1-18`, `python3-clang-18`, `pkg-config`, `file`, `qemu-user`, une ligne chacun.

**Pose**, par `$GITHUB_ENV` : `SYSROOT_<ARCH>` (`SYSROOT_ARM64`), le chemin de l'entrée. Rien sur le
`PATH`, rien sur `LD_LIBRARY_PATH`, et aucun fichier du sysroot n'est réécrit : ses `.pc`
(`prefix=/usr`) et ses scripts d'édition des liens (`libc.so` nomme
`/lib/aarch64-linux-gnu/libc.so.6`) gardent leurs chemins absolus, que le compilateur et pkg-config
lisent sous le sysroot. Ses liens absolus deviennent relatifs, et `lib`, `bin`, `sbin` deviennent
les liens d'un `/usr` fusionné, comme sur la cible.

**La clé ne lit pas l'image** : la déclaration, ses clés et le format de la recette, rien d'autre.
Deux images de job lisent la même entrée : préparée sous `catthehacker/ubuntu:act-latest` (noble),
elle est relue sous `debian:trixie`. L'image qui la prépare porte `apt-get`, `dpkg-deb` et curl ; à
chaud, la recette n'en joue aucun.

**Le build croisé**, que le projet règle dans un fichier à lui (`pi/env-croisee.sh`), lu par `.` dans
« Suite ». Pour Rust et une bibliothèque C ou C++ de la cible, avec clang et lld de l'hôte
(`S=$SYSROOT_ARM64`, `T=aarch64_unknown_linux_gnu`) :

```sh
S="${SYSROOT_ARM64:?SYSROOT_ARM64 absent : la recette sysroot ne l a pas posé}"
T=aarch64_unknown_linux_gnu
# pkg-config (et le crate `pkg-config`) : les .pc du sysroot, leurs chemins préfixés par lui.
export PKG_CONFIG_ALLOW_CROSS=1
export PKG_CONFIG_SYSROOT_DIR="$S"
export PKG_CONFIG_LIBDIR="$S/usr/lib/aarch64-linux-gnu/pkgconfig:$S/usr/share/pkgconfig"
unset PKG_CONFIG_PATH
# Le C++ que compile un script de build (le crate `cc`) : clang, pour la cible, sur le sysroot.
drapeaux="--target=aarch64-linux-gnu --sysroot=$S"
export "CXX_$T=clang++-18" "CXXFLAGS_$T=$drapeaux" "AR_$T=llvm-ar-18"
# L'édition des liens de cargo : clang, pour la cible, sur le sysroot, par lld.
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER=clang-18
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_RUSTFLAGS="-C link-arg=--target=aarch64-linux-gnu -C link-arg=--sysroot=$S -C link-arg=-fuse-ld=lld"
# bindgen : la libclang du jeu apt, pour la cible, sur le sysroot, avec le dossier de ressources de
# clang (sans lui, une libclang hors de `/usr` ne trouve pas `stddef.h`).
export "BINDGEN_EXTRA_CLANG_ARGS_$T=--target=aarch64-linux-gnu --sysroot=$S -resource-dir $(clang-18 -print-resource-dir)"
```

Le jeu apt met `clang-18`, `clang++-18`, `llvm-ar-18` et `ld.lld-18` sur le `PATH` (le paquet
`lld-18` d'Ubuntu n'y met pas de `ld.lld` sans version ; `-fuse-ld=lld` le trouve quand même, à
côté du clang qu'il appelle). Du C se règle de même (`CC_$T`, `CFLAGS_$T`,
`clang-18`), que l'essai n'a pas joué : son script de build ne compile que du C++. L'essai a joué
libclang avec les arguments de `BINDGEN_EXTRA_CLANG_ARGS_$T`, pas bindgen lui-même. Un gcc croisé
de l'hôte lit le même sysroot (`--sysroot=$S`, sans `--target`), mais il ne passe pas par
`apt.sh` : son paquet porte une libc (en tête d'`apt.sh`).

**« Suite »** : un prérequis qui sort en 75 si le sysroot ou le compilateur manque, puis le build
pour la cible, et ce que le projet vérifie de son binaire. Pour `pi/` :

```sh
[ -f "${SYSROOT_ARM64:-}/usr/lib/aarch64-linux-gnu/libc.so.6" ] && command -v clang-18 >/dev/null && command -v ld.lld-18 >/dev/null && command -v cargo >/dev/null || { echo "Prérequis absent : le sysroot arm64 de pi/sysroot-ci (SYSROOT_ARM64), clang-18 et lld (pi/hote/paquets-ci), cargo."; exit 75; }
(. pi/env-croisee.sh && cargo clippy --locked --manifest-path pi/Cargo.toml --target aarch64-unknown-linux-gnu --all-targets -- -D warnings)
(. pi/env-croisee.sh && cargo build --locked --release --manifest-path pi/Cargo.toml --target aarch64-unknown-linux-gnu)
timeout 60 qemu-aarch64 -L "$SYSROOT_ARM64" -U LD_LIBRARY_PATH pi/target/aarch64-unknown-linux-gnu/release/<binaire>
```

La dernière ligne joue le binaire sous qemu-user, contre le sysroot (`-L`) : elle n'est utile que
si le programme sait tourner sans son matériel.

**Retire** : `dpkg --add-architecture`, les `apt-get update` et `apt-get install` des paquets de la
cible et du compilateur croisé, le dépôt de la cible ajouté à l'image, et un `container:` propre au
job croisé (`debian:trixie`) : le job garde l'image du gabarit.

**Volume** : aucun. Le cache apt du runner sert les index et les `.deb` à la préparation seulement,
sauf pour un hôte `direct`.

**Ce qu'il paie**, en octets écrits / octets reçus / durée, pour le sysroot du Pi (54 paquets, dont
les trois de libcamera pris au pool et sept de l'index de Raspberry Pi, `libc6` 2.41-12+rpt1+deb13u5
compris) et une crate qui s'y lie (run 7282 de lcars-fleet, image `catthehacker/ubuntu:act-latest`,
hôte x86_64, sous une racine de cache neuve, effacée à la fin) :

| Step | Au froid (job `froid`) | À chaud (job `chaud`) |
|---|---|---|
| « Outils — sysroot » | 248 487 936 / 50 931 817 / 16,2 s | 4 096 / 0 / 5,4 s |
| « Outils — apt » (clang, lld, qemu-user) | 943 964 160 / 151 799 371 / 11,9 s | 8 192 / 0 / 380 ms |
| clippy et le build release, `--target aarch64-unknown-linux-gnu` | 7 430 144 / 0 / 1,8 s | 7 430 144 / 70 / 6,0 s |
| le binaire sous qemu-user | 0 / 0 / 397 ms | 0 / 0 / 242 ms |

L'entrée du sysroot fait 151 052 580 octets ; celle du jeu apt, 729 034 921 (run 6754 de
lcars-fleet, le même jeu). « Outils — Rust » est au froid dans la section 4.1. À chaud, le job
reçoit 24 316 464 octets, dont 24 250 604 pour le checkout de lcars-fleet, et dure 19,7 s. À chaud,
« Outils — sysroot » ne reçoit rien et n'écrit que 4 096 octets ; sa durée est celle de la
relecture de la somme de l'entrée (`.contenu`, recalculée sur ses 151 Mo à chaque lecture, la règle
du socle), qui dépend de ce que le runner garde en mémoire de ces fichiers : 126 ms au run 7166 de
lcars-fleet, 3,7 s au run 7194, 5,4 s ici.

Ce que l'essai a établi, run 7282 de lcars-fleet :

- **le binaire** : `ELF 64-bit LSB pie executable, ARM aarch64 … interpreter
  /lib/ld-linux-aarch64.so.1`, `NEEDED : libc.so.6 libcamera.so.0.7 libgcc_s.so.1 libstdc++.so.6`,
  le même sha256 au froid et au chaud (`cbf784dc…7ca9`). Sous `qemu-aarch64 -L $SYSROOT_ARM64`, il
  charge la libcamera du Pi : `libcamera v0.7.2+rpt20261009 : 0 caméra(s)`. libclang, avec les
  arguments de bindgen ci-dessus, analyse `libcamera.h` pour aarch64 : 411 inclusions, 0 erreur ;
- **le chaud** : « Outils — sysroot » dit `… en cache, rien de téléchargé` et `à chaud : aucun index
  apt lu, ni apt-get ni dpkg-deb joués, aucun paquet extrait` ;
- **une autre image** (job `autre-image`, `debian:trixie`) : la même entrée relue, `apt-get`,
  `dpkg-deb` et curl remplacés par des espions qui rougissent s'ils sont joués, et qui ne l'ont pas
  été ;
- **l'hôte** : ni `PATH` ni `LD_LIBRARY_PATH` ne nomment le sysroot ; aucun lien absolu, aucun lien
  qui ne mène à rien ; `libc.so` et `libcamera.pc` tels que leurs paquets les livrent ;
- **deux préparations en course** (job `course`, sous une racine neuve, parties à 00:29:25.987) :
  `b` publie et finit à 00:29:35.37 ; `a` finit à 00:29:36.71 et dit « un autre job a publié l'entrée
  entre-temps : la sienne est lue, la mienne jetée ». Une entrée, aucun `.prepa.*`, le même
  `SYSROOT_ARM64` pour les deux ;
- **les lignes de « Suite » ci-dessus**, extraites de cette section et jouées telles quelles (job
  `chaud`) : sans `SYSROOT_ARM64`, elles sortent en 75 sans rien construire ; avec, vertes, jusqu'au
  binaire sous qemu-user.

### 4.12 L'amorce : une image sans node ni git

Une Debian ou une Ubuntu nue (`debian:trixie`, `ubuntu:26.04`) n'a ni node, dont
`actions/checkout` a besoin, ni git, ni curl, ni python3. Un job qui la prend commençait par un
`apt-get update` et un `apt-get install` de ces outils, rejoués à chaque run : chez cyclops, à
chaud, 131 946 962 octets reçus avant les steps pour son job `corpus` (`debian:trixie`, gcc et
libc6-dev compris) et 176 326 902 pour son job `shc` (`ubuntu:26.04`, build-essential compris)
(run 6812 de cyclops). L'amorce fait la même installation, une vraie installation par apt dans
l'image du job, mais prend les paquets du cache de la CI : à chaud, elle ne retélécharge ni index
ni paquet.

Cette section ne vient pas de ci-banc : elle est écrite par lcars-fleet (ses tickets #450 et
#474), et ses runs sont des runs de lcars-fleet.

**Quand la coller** : l'image du job n'a pas node, ou pas git, et c'est une Debian ou une Ubuntu
(l'amorce lit son `/etc/os-release` et son `/var/lib/dpkg/status`, et refuse une autre image). Une
image qui n'a que node en moins (`espressif/idf:v5.3.2`) prend le node des actions (section 4.8).

**Script**, dans le dépôt, à garder tel quel : `scripts/ci/amorce.sh`. Aucun step ne le joue :
avant le checkout, le dépôt n'est pas là. Le step porte son propre texte, celui d'`amorce.sh` entre
ses marques `# >>> amorce` et `# <<< amorce`, copié tel quel, sans les marques, sous `run: |`. Il
ne lit ni le dépôt, ni une recette, ni le socle. Une mise à jour du gabarit qui change ce texte se
recopie de même.

**Step**, dans la partie `avant le checkout`, après « Mesure — début », sans `if:` (le checkout en
a besoin dans tous les cas) :

```yaml
      # L'amorce : les outils de base de l'image, installés par apt depuis le cache de la CI ; le
      # texte du `run:` est celui de scripts/ci/amorce.sh, entre ses marques.
      - name: Amorce
        shell: bash
        env:
          # Les paquets, séparés par des blancs : <nom>[:<architecture>][=<version>].
          AMORCE_PAQUETS: "nodejs git ca-certificates curl xz-utils python3 gcc libc6-dev"
          # N'agit que sur la clé : la changer, c'est résoudre de nouveau sur les index du jour.
          AMORCE_REVISION: "1"
        run: |
          set -euo pipefail
          …
```

Le texte ne porte aucune expression d'Actions (`${{ … }}`) : le moteur les interpolerait dans tout
le `run:`, commentaires compris.

**Déclare**, dans le step :

- `AMORCE_PAQUETS` : les paquets de son ancien `apt-get install` d'amorce, node compris
  (`nodejs`), et le compilateur s'il en faut un (`gcc` et `libc6-dev`, ou `build-essential`) ; au
  besoin la version d'un paquet, `<nom>=<version>`, que l'index doit alors porter. Les paquets
  recommandés ne sont pas pris, comme sous `--no-install-recommends` ;
- `AMORCE_REVISION` : une étiquette, lue par la clé seule (ci-dessous, « Rafraîchir »).

Le projet ajoute aussi `amorce` à sa partie `steps mesurés`, avant `checkout`.

**Pose** : les paquets, dans l'image du job, par `apt-get install`. Ils sont sous `/usr` : rien
sur `$GITHUB_PATH` ni `$GITHUB_ENV`. Les paquets de l'image dont la résolution demande une version
plus récente sont mis à jour, la libc comprise, et le journal les liste, « ancienne -> nouvelle ».
C'est ce qui sépare l'amorce de la chaîne apt (section 4.7) : un jeu apt est extrait à côté de
l'image et ne peut pas porter la libc, l'amorce installe dans l'image. Le conteneur du job est
jetable : l'installation n'en déborde pas.

**Retire** : le step qui jouait `apt-get update` et `apt-get install` avant le checkout, et le node
des actions s'il en avait un (node vient de `nodejs`).

**La mesure.** L'amorce précède l'instrument (`scripts/ci/mesure.sh` n'est pas encore là) : elle
imprime elle-même sa ligne, `BANC-MESURE v1 step=amorce type=run …`, au format de l'instrument, la
range pour le bilan de « Mesure — job », et pose le point d'où « Mesure — checkout » compte. Le
checkout ne porte pas ses octets.

**L'entrée, sa clé.** `$LCARS_CI_CACHE_DIR/<dépôt>/amorce/<clé>/` : les `.deb` de la résolution,
`.paquets` (une ligne par `.deb` : nom, version, architecture, fichier, sa somme SHA256) et
`.contenu` (la somme de l'entrée). Une entrée immuable au sens du socle : préparée à côté, publiée
par `mv -T`, jamais réécrite ; de deux jobs qui la préparent ensemble, un seul publie, l'autre pose
l'entrée publiée. La clé lit ce dont l'installation dépend, et jamais un index : l'architecture,
l'`ID`, la `VERSION_ID` et le `VERSION_CODENAME` de `/etc/os-release`, les sources et les
préférences d'apt de l'image, **chaque paquet installé dans l'image avec sa version**, et la
déclaration, triée. Une image réémise avec une libc plus récente donne une autre clé : l'entrée
résolue pour l'ancienne n'est ni relue ni réécrite.

**La sécurité.** À froid, la résolution se fait dans un état apt privé, sur les sources de l'image
(le proxy du runner compris) : `apt-get update` vérifie la signature de chaque index, et une erreur
ou un avertissement d'index rougit le job ; apt vérifie chaque `.deb` téléchargé contre l'index,
et l'amorce le revérifie contre la somme SHA256 que l'index signé donne de sa version (un `.deb`
qui ne la porte pas, qui manque, ou qui n'est pas de la résolution, et rien n'est publié). À chaud,
l'entrée n'est relue que si son contenu est celui de sa publication (`.contenu`, recalculé à chaque
lecture). La pose, la même au froid et au chaud, installe les `.deb` de l'entrée par leur chemin,
sans aucune source ni aucun index, le proxy d'apt fermé : apt ne connaît pas d'autre paquet que
ceux de l'entrée et de l'image, et rien ne peut venir du réseau. Les paquets posés à chaud sont
donc ceux qu'apt a vérifiés au froid. Une entrée altérée est refusée, rouge, ni relue ni réécrite :
le journal dit de l'effacer. Ce que cela ne couvre pas, comme pour toutes les entrées du gabarit :
qui peut écrire dans `$LCARS_CI_CACHE_DIR` peut réécrire une entrée et sa somme.

**Rafraîchir.** La clé ne lit aucun index : la même image et la même déclaration relisent la même
entrée, aux versions de sa résolution, tant que l'image n'est pas réémise. Une mise à jour de
l'index (une correction de sécurité) n'entre qu'avec une nouvelle `AMORCE_REVISION` ou une
nouvelle image.

**Volume** : aucun. Sans `LCARS_CI_CACHE_DIR` utilisable, l'amorce prépare dans le temporaire du job
et le dit : le job reste vert, et retélécharge à chaque run.

**Ce qu'elle paie**, en octets écrits / octets reçus / durée, sur le runner de code (runs 7896 et
7905 de lcars-fleet ; chaque froid sous une racine de cache neuve) :

| Image, déclaration (l'entrée) | Au froid | À chaud |
|---|---|---|
| `debian:trixie`, `nodejs git ca-certificates curl xz-utils python3 gcc libc6-dev` (99 paquets, 114 016 687 octets) | 771 420 160 / 124 442 993 / 60,0 s (run 7896) | 506 642 432 / 856 / 48,2 s (run 7896) |
| `ubuntu:26.04`, `nodejs git ca-certificates curl xz-utils python3 build-essential` (125 paquets, 145 949 375 octets) | 997 298 176 / 173 905 028 / 109,3 s (run 7905) | 624 603 136 / 880 / 60,6 s (run 7905) |
| `debian:13.0`, la déclaration de `debian:trixie` (105 paquets, 122 269 723 octets) | 868 737 024 / 134 547 390 / 104,0 s (run 7905) | 586 506 240 / 852 / 57,2 s (run 7905) |

À chaud, l'amorce ne reçoit que quelques centaines d'octets (le réseau du job, sans aucun
téléchargement : son journal ne porte ni index ni « Get: ») ; elle écrit encore, et prend encore
une minute : c'est dpkg qui installe une centaine de paquets dans l'image, ce que l'`apt-get
install` d'avant payait aussi. Ce qu'elle ne paie plus, c'est le réseau.

**Les runs qui la prouvent** (runs 7896 et 7905 de lcars-fleet, chacun sous une racine d'essai
neuve, retirée à la fin) :

- **le froid puis le chaud**, sur `debian:trixie` (run 7896, jobs `froid-trixie` et `chaud-trixie`)
  et sur `ubuntu:26.04` (run 7905, jobs `froid-ubuntu` et `chaud-ubuntu`), avec les déclarations
  des jobs `corpus` et `shc` de cyclops : au chaud, « paquets en cache, rien de téléchargé » et « à
  chaud : aucun index apt lu ni téléchargé, aucun paquet téléchargé », aucune ligne « Get: » dans
  le journal de l'amorce, 856 et 880 octets reçus. Puis `actions/checkout` tourne (node 20.19.2 sur
  trixie, 22.22.1 sur ubuntu), git, curl, xz et python3 répondent, gcc compile et lance un
  programme, et une recette du gabarit (`apt.sh`) prépare et relit son jeu ;
- **le compilateur sur une libc plus ancienne que l'index** : `debian:13.0` (run 7905, jobs
  `froid-ancienne` et `chaud-ancienne`) porte `libc6` 2.41-12 ; l'index en a 2.41-12+deb13u5. Avec
  gcc et libc6-dev, l'amorce passe au froid comme au chaud, et l'image porte ensuite `libc6`
  2.41-12+deb13u5 (avec elle `libc-bin`, `libssl3t64`, `perl-base`…, listés « ancienne ->
  nouvelle »). De même sur `ubuntu:26.04` avec build-essential : `libc6` 2.43-2ubuntu2.4, puis
  2.43-2ubuntu2.7 ;
- **deux préparations en course** (run 7905, jobs `course-a` et `course-b`, `debian:trixie`, tenus
  à une barrière jusqu'à 12:03:12) : les deux résolvent et téléchargent ; `course-a` publie
  (« l'entrée fait 114 016 687 octets » à 12:03:18.489), `course-b` dit à 12:03:18.538 « un autre job
  a publié l'entrée entre-temps : la sienne est lue, la mienne jetée », et pose l'entrée publiée.
  Une entrée, aucun `.prepa.*` ;
- **une liste d'index périmée** : au run 7896, le cache apt du runner a servi pour `ubuntu:26.04`
  une liste `resolute-updates/main` d'une autre taille que celle de son `InRelease` (« File has
  unexpected size … Mirror sync in progress? »). L'amorce a fait ses trois essais puis rougi, sans
  rien publier : une résolution sur un index qu'apt n'a pas vérifié n'est pas publiée. Le run
  suivant (7905), la liste remise d'aplomb, est vert. Un projet qui rencontre ce rouge relance le
  job : l'`apt-get update` d'avant l'amorce lisait la même liste, par le même cache.

## 5. La borne de temps

La borne du `ci.yml` est de **20 minutes**, sur le job (`timeout-minutes`). Sur ce runner, elle
coupe vraiment, à la borne (run 6349 de ci-banc, en tête du `ci.yml`).

Le job le plus long que ce gabarit connaisse est le premier d'un projet qui adopte toutes ses
chaînes en même temps. ci-banc l'a mesuré : ses neuf chaînes froides ensemble, sous une racine de
cache neuve.

- **Au froid** (run 6580) : 509,5 s, soit 8 min 30 s, plus 0,8 s de mise en place. Le job écrit
  12 120 342 528 octets et en reçoit 1 609 861 126. Ses entrées font 5 752 674 257 octets. Les
  steps les plus longs : « Suite » 110,8 s, « Dépendances — Java » 89,1 s, « Outils — ESP-IDF »
  69,3 s, « Build-logic — Gradle » 48,4 s, « Outils — ESP-IDF (outils des cibles) » 45,1 s, « Outils —
  Rust » 37,4 s.
- **À chaud** (run 6574) : 105,1 s.

20 minutes, c'est 2,4 fois ce froid et 11 fois ce chaud. Elle laisse de la marge pour un runner
chargé, et coûte des heures de moins qu'un job qui ne finit pas. Un projet dont la suite seule
approche la borne la relève ; il ne la retire pas.

**Le même froid, Astro compris, un soir où les téléchargements sont lents** (run 6610, job
`froid`, sous une racine d'essai neuve, retirée à la fin, aucun `.prepa.*`) : 1 999,4 s, soit
33 min 19 s, pour 12 283 940 864 octets écrits et 1 608 604 364 reçus, autant qu'au run 6580 ; ses
entrées font 5 886 496 366 octets. Ce ne sont pas les octets qui ont changé, c'est le débit des
sources : « Outils — Rust » reçoit 254 Mo en 510,5 s (37,4 s au run 6580), « Dépendances — Java »
prend 218,8 s, « Outils — ESP-IDF (outils des cibles) » 204,2 s. Sous la borne de 20 minutes, ce
job aurait été coupé ; l'essai de ci-banc la portait à 120. Astro n'y pèse presque rien :
« Dépendances — Astro » 2,3 s, sur un `~/.npm` qui avait déjà ses archives.

Le froid complet de 6580 tient sous la borne, celui de 6610 non : la borne suppose des sources au
débit de 6580. ci-banc l'a mesuré sans la changer, et ce gabarit la garde à 20 minutes. Un projet
n'adopte que ses propres chaînes, et leur froid est bien plus court que celui de ci-banc : celui de
Node et d'Astro prend une à deux minutes (sections 4.8 et 4.9). Les steps des chaînes passent avant
« Suite » : ce qu'un job coupé perd, c'est le plus souvent sa suite, pas ses entrées. Un projet qui
adopte d'un coup beaucoup de chaînes lourdes (Rust, Java, ESP-IDF) peut voir son premier job coupé
un soir lent ; le suivant relit ce que le premier a publié, et ne prépare que le reste. La règle
reste celle d'au-dessus : un projet dont la suite seule approche la borne la relève ; il ne la
retire pas.

Un job coupé quand même, au froid, laisse la préparation qu'il avait en cours (`.prepa.*`). Le job
suivant ne la lit jamais : il prépare sa propre entrée et la publie. Ce qui était déjà publié est
relu tel quel. La règle est en tête de `scripts/ci/socle.sh` ; ci-banc l'a prouvée sur un job tué
au milieu de sa préparation.

## 6. D'où viennent ces recettes

Les fichiers de `scripts/ci/` sont ceux de ci-banc à son commit `83f8ac9`, identiques à ceux de son
commit `1c8e4a2` (la chaîne Astro n'a changé aucun script de ci-banc), sauf
`scripts/ci/recettes/rust.sh` et `scripts/ci/recettes/apt.sh`, et sauf
`scripts/ci/recettes/sysroot.sh` et `scripts/ci/amorce.sh`, que ci-banc n'a pas. Dans les autres, seules des
directives `# shellcheck` ont été ajoutées, pour le plancher de lint de lcars-fleet ; aucune ligne
de code n'a changé.
`recettes/rust.sh` diverge de ci-banc `83f8ac9` depuis le ticket #396 de lcars-fleet, par décision
de son architecte : il pose la cible que déclare `rust-toolchain.toml` (section 4.1). Sa référence
est ce gabarit. Une crate sans `targets` y garde les entrées et les téléchargements de la recette
de `83f8ac9`. `recettes/apt.sh` diverge de ci-banc `83f8ac9` depuis le ticket #420 de
lcars-fleet : la somme de son entrée ne lit pas ses `__pycache__/` (section 4.7, « Ce qu'un job
peut faire de l'entrée »). Sa référence est ce gabarit. Un jeu y garde sa clé, et, sans
`__pycache__/` livré, la somme de la recette de `83f8ac9`. `recettes/sysroot.sh` est écrite par
lcars-fleet (ticket #446), depuis la preuve de concept de son exploration #397 : sa référence est
ce gabarit. `amorce.sh` est écrit par lcars-fleet (tickets #450 et #474) : sa référence est ce
gabarit. Le `ci.yml` est le `ci.yml` type de ci-banc, avec trois écarts : la ligne de posture de
la carte, la garde des actions, et des commentaires récrits pour rester vrais dans ce dépôt. Ce
mode d'emploi est repris du document d'adoption de ci-banc à `1c8e4a2`, sauf « Quand « Portée du
diff » écrit la taille du checkout » (section 2), repris de ci-banc à `4d9ae99`, comme le
commentaire au-dessus de ce step dans le `ci.yml`, et sauf « Une cible : compiler pour le Pi »
(section 4.1), « Un sysroot » (section 4.11) et « L'amorce » (section 4.12), écrits par
lcars-fleet. `4d9ae99` n'a changé aucun script de ci-banc :
ses scripts sont ceux de `83f8ac9`.

Ce que ci-banc a prouvé avec, sur le runner de code de LCARS :

- **chaque chaîne assemblée seule depuis son document d'adoption**, dont ce mode d'emploi reprend
  les blocs à l'octet (run 6578, vert, au chaud) : un job par chaîne, plus `no-harness-yet`, le
  `ci.yml` type seul. Les lignes `BANC-MESURE` à chaud de chaque assemblage sont dans les tableaux
  de la section 4 ;
- **le node d'une image sans node** (run 6579, vert) : le `ci.yml` type et le step du node des
  actions, dans `espressif/idf:v5.3.2` ;
- **le froid complet** (run 6580, vert) : section 5 ;
- **Astro** (run 6610, vert) : la chaîne assemblée seule depuis le document d'adoption (job
  `assemblage-astro`, au chaud) ; le froid complet, Astro compris (job `froid`, section 5), et
  « Suite » ligne par ligne (job `lignes`) ; la télémétrie, la voie actuelle de zurp-astro-site,
  les mutants des caches et de la vérification de `dist/`, et deux jobs simultanés partis sans
  entrée (jobs `telemetrie`, `voie-actuelle-1` et `-2`, `mutants`, `course`) : section 4.9 ;
- **le `ci.yml` de ci-banc livré avec Astro, à chaud** (run 6640, vert, sur `2d1aba7`) :
  « Dépendances — Astro » 0 / 0 / 354 ms, « Entrées — Astro inchangées » 0 / 0 / 183 ms ; chaque
  autre step d'outils écrit ce qu'il écrivait au run 6581 et reçoit 110 octets au plus ; « Suite »
  écrit 1 591 504 896 octets et en reçoit 140 ; le job dure 116,1 s ;
- **ce qu'écrit « Portée du diff », cas par cas** (runs 6718, 6719, 6720 et 6721, verts) : la copie
  de l'arbre du checkout quand un commit de l'histoire nomme l'arbre ou le commit testé, son absence
  sur un arbre neuf, le contrôle de la maintenance, et le diagnostic geste par geste (section 2,
  « Quand « Portée du diff » écrit la taille du checkout »).

Ce que lcars-fleet a prouvé, sur le même runner, pour `recettes/rust.sh` qui diverge de ci-banc :

- **la cible déclarée** (run 6727 de lcars-fleet, vert) : le froid sous une racine de cache neuve,
  le chaud qui ne retélécharge rien, `cargo check` et `cargo clippy` pour la cible, et deux jobs en
  course partis sans entrée (section 4.1, « Une cible : compiler pour le Pi ») ;
- **les crates sans cible gardent leurs entrées** : le test du rail de lcars-fleet
  (`runtime/test/fleet/project/template_ci_rail_test.exs`) joue la recette, derrière des doublures
  du réseau et de l'hôte, sur les déclarations d'asterion et d'als-app telles qu'elles sont en
  service. Il exige les entrées, les téléchargements et les sommes vérifiées de la recette de
  `83f8ac9`.

Ce que lcars-fleet prouve pour `recettes/apt.sh`, par le même test du rail, qui joue la recette
derrière des doublures d'apt-get, de dpkg-deb et de l'hôte, sur une fausse image (la résolution
d'apt n'y est pas reproduite) : un module du jeu importé par un job, l'entrée relue au job suivant
sans rien repréparer ; un fichier, un lien ou un `.pyc` écrit, modifié ou retiré hors d'un
`__pycache__/`, l'entrée refusée, rouge, ni repréparée ni réécrite ; la clé de la recette de
`83f8ac9`, sa somme pour un jeu sans `__pycache__/`, et une entrée qu'elle a publiée avec un
`__pycache__/` livré, relue telle quelle.

Ce que lcars-fleet prouve pour `recettes/sysroot.sh`, qu'il a écrite. Sur le runner de code (run
7282 de lcars-fleet, section 4.11) : le froid sous une racine de cache neuve, une crate Rust liée à
la libcamera du dépôt Raspberry Pi, le chaud qui ne lit ni index ni paquet, la même entrée relue
sous une autre image, et deux préparations en course. Par le test du rail, qui joue la recette
derrière des doublures d'apt-get, de dpkg-deb, de curl et de l'hôte, sur deux fausses images (la
résolution d'apt n'y est pas reproduite) : la clé, qui ne lit que la déclaration et ses clés ; le
chaud, sans apt-get, dpkg-deb ni curl ; l'entrée inerte pour l'hôte, aucun fichier réécrit ; une
entrée modifiée depuis sa publication, refusée ; la course ; et chaque garde, rouge sans rien
publier : un dépôt en `https://`, une clé hors du projet ou d'une autre extension, un `.deb` qui
n'a pas sa somme (refusé avant qu'apt ou dpkg-deb le lisent), une architecture non portée, un
sysroot sans la libc de sa cible.

Ce que lcars-fleet prouve pour `amorce.sh`, qu'il a écrit. Sur le runner de code (runs 7896 et
7905 de lcars-fleet, section 4.12) : le froid et le chaud sur `debian:trixie` et sur `ubuntu:26.04`, le
compilateur sur une debian plus ancienne que l'index, et deux préparations en course. Par le test
du rail, qui joue le texte du step entre ses marques derrière des doublures d'apt-get,
d'apt-cache, de dpkg-deb et de dpkg, sur une fausse image (ni la résolution d'apt, ni ses
signatures, ni dpkg n'y sont reproduits) : le froid qui résout, vérifie et publie ; le chaud, sans
index, sans téléchargement ni apt-cache, qui pose les `.deb` de l'entrée par leur chemin, sans
source et le réseau fermé ; la clé, qui change avec la version d'un paquet de l'image, ses
sources, son `/etc/os-release`, la déclaration ou sa révision, et pas avec l'ordre de la
déclaration ; une entrée modifiée depuis sa publication, refusée ; la course ; le cache
inutilisable ; et chaque garde, rouge sans rien publier : une déclaration vide ou qui n'est pas un
paquet, une image sans état dpkg, un `.deb` qui ne porte pas la somme de l'index signé, un `.deb`
de la résolution absent ou un `.deb` hors d'elle, un index qui ne se met pas à jour, et un paquet
déclaré que la pose n'a pas installé.

## 7. Les commandes des scripts

Chaque script se joue par `bash`, depuis la racine du dépôt. Ce que fait chaque commande, et ce
qu'elle lit, est en tête de son script.

L'instrument, `scripts/ci/mesure.sh` :

- `mesure.sh run <step> <script>` : l'enveloppe d'un `run:`, le `shell:` d'un step
  (`bash scripts/ci/mesure.sh run <step> {0}`) ;
- `mesure.sh apres <step>` : la ligne d'une action `uses:`, par différence avec le point d'avant ;
- `mesure.sh job` : la ligne du job, puis le bilan de toutes les lignes du run ;
- `mesure.sh verifie <step> <grandeur> <attendu> <min_ppm> <max_ppm> <marge>` : le calibrage, rouge
  si la mesure sort de l'intervalle. Aucun step du gabarit ne l'appelle.

Les recettes, `scripts/ci/recettes/<chaîne>.sh`, une commande par step (section 4) :

| Recette | Commandes |
|---|---|
| Rust | `rust.sh rust <crate>`, `rust.sh rust-deps <crate>` |
| bats | `bats.sh bats <projet>` |
| Elixir | `elixir.sh elixir <projet>`, `elixir.sh elixir-deps <projet>` |
| Python | `python.sh python <projet>`, `python.sh python-deps <requirements> [venv]` |
| Go | `go.sh go <module>`, `go.sh go-deps <module>` |
| Java et Gradle | `java.sh java <projet>…`, `java.sh gradle <projet>`, `java.sh java-deps <projet>…`, `java.sh build-logic <projet>` |
| apt | `apt.sh apt <projet>` |
| Node | `node.sh node <projet>`, `node.sh node-deps <projet>`, `node.sh playwright <projet> <navigateur>…` |
| Astro | celles de Node : `node.sh node <projet>`, `node.sh node-deps <site>` |
| ESP-IDF | `idf.sh idf <projet>`, `idf.sh idf-outils <projet>`, `idf.sh idf-composants <projet>`, `idf.sh inchangees` |
| sysroot | `sysroot.sh sysroot <projet>` |

L'amorce, `scripts/ci/amorce.sh`, n'a pas de commande : aucun step ne la joue, son texte se colle
dans le step « Amorce » (section 4.12).
