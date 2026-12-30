#!/usr/bin/env bash
# RECETTE JAVA (GRADLE) : le JDK Temurin, la distribution Gradle du wrapper, puis les dépendances
# du build, chacun téléchargé une fois, rangé sous `$LCARS_CI_CACHE_DIR`, relu ensuite ; et, pour
# un projet dont les conventions sont un build-logic en Kotlin DSL, ce que Gradle écrit en les
# compilant, produit une fois par contenu et lié.
#
#   bash scripts/ci/recettes/java.sh java <projet>…
#                                     le JDK Temurin de `<projet>/.tool-versions` : une entrée
#                                     immuable par version (plusieurs projets : le même JDK)
#   bash scripts/ci/recettes/java.sh gradle <projet>
#                                     la distribution Gradle du wrapper de `<projet>` : une entrée
#                                     immuable par version, liée là où le wrapper la cherche
#   bash scripts/ci/recettes/java.sh java-deps <projet>…
#                                     les dépendances de `<projet>/gradle.lockfile` (et des verrous
#                                     de ses builds inclus), téléchargées une fois, rangées de même
#                                     dans UNE entrée pour tous les projets, lues par
#                                     `GRADLE_RO_DEP_CACHE`
#   bash scripts/ci/recettes/java.sh build-logic <projet>
#                                     ce que Gradle écrit en compilant le build-logic de `<projet>`
#                                     et ses scripts Kotlin DSL : une entrée immuable par contenu,
#                                     liée dans le `~/.gradle` du job
#
# `projet` est le répertoire du projet Gradle (`.` s'il est à la racine du dépôt). `JAVA_HOME` et
# `GRADLE_RO_DEP_CACHE` sont des variables du job : un dépôt à plusieurs projets Gradle les pose une
# fois pour tous (`java` et `java-deps` les prennent tous, et refusent deux JDK ou deux versions de
# Gradle) ; la distribution et le build-logic sont propres à chaque projet (un step chacun).
#
# LA MÉTHODE. Aucun volume du runner ne porte un JDK ni `~/.gradle`, et l'image n'a pas de `java`
# (son étiquette bouge : un JDK qu'elle porterait pourrait changer de version sans que le dépôt
# change). Trois parties sont immuables, et se rangent comme le dit le socle, par
# `entree_immuable` :
#
#   jdk/<version>-linux-<arch>-<sha256, 16>/  l'archive officielle de Temurin (les releases GitHub
#                                             d'Adoptium), extraite : un JAVA_HOME, posé sur le
#                                             `PATH` et en `JAVA_HOME` (`$GITHUB_ENV`)
#   gradle/<version>-<sha256, 16>/gradle-<v>/ la distribution `distributionUrl` du wrapper, dézippée
#   java-deps/<clé>/modules-2/                le cache des dépendances de Gradle, lu par
#                                             `GRADLE_RO_DEP_CACHE` (son cache en lecture seule)
#
# Les versions se lisent chacune à un seul endroit : le JDK dans `<projet>/.tool-versions`
# (`java temurin-<version>+<build>`), Gradle dans la `distributionUrl` de
# `<projet>/gradle/wrapper/gradle-wrapper.properties`. La somme du JDK, publiée par Adoptium, est
# dans `<projet>/sommes-ci` ; celle de Gradle est la `distributionSha256Sum` du même fichier que sa
# version, que le wrapper vérifie lui aussi. Une version sans somme est refusée, le journal dit où
# la lire.
# LE WRAPPER NE TÉLÉCHARGE RIEN. Il cherche sa distribution dans `<GRADLE_USER_HOME>/wrapper/dists/
# <nom du zip>/<hash de l'URL>/`, et la prend telle quelle si elle y est avec le marqueur `<zip>.ok`.
# `gradle` y LIE l'entrée (un lien vers `gradle-<v>/`, dans le `~/.gradle` neuf du job) et pose le
# marqueur ; le hash est celui du wrapper (`hash_wrapper`). Puis il le prouve : `gradlew --version`
# derrière un proxy qui ne répond pas, qui ferait échouer tout téléchargement. Le `GRADLE_USER_HOME`
# est celui du wrapper : la variable, sinon `<user.home>/.gradle`, où `user.home` est celui que dit
# Java (passwd), pas `$HOME`. `## Test` appelle `gradlew`, jamais `gradle` : un pod ou la sonde, sans
# l'entrée, le voient télécharger sa distribution, ou échouer sans réseau (`networkTimeout`, aucune
# reprise : il ne pend pas) et sortir en 75.
# LES DÉPENDANCES. La clé est la somme de la version de Gradle (le format de son cache), des scripts
# du build et de `gradle.lockfile` (le verrou de toutes les configurations, transitives comprises),
# et de ceux de ses builds inclus et sous-projets (scripts, verrous, propriétés, hors `src/`), pour
# chaque projet : changer une dépendance change l'entrée (un seul projet sans build inclus garde la
# clé d'avant les builds inclus). La préparation résout tout (`gradle resoudre`, une tâche du build),
# projet par projet, sur une copie neuve de chacun (rien n'est écrit dans le dépôt, et un build
# inclus y est compilé, ce qui résout ses plugins et son compilateur), dans un `GRADLE_USER_HOME`
# jetable, n'en garde que `caches/modules-2`, sans ses verrous ni l'état de son nettoyage, puis
# prouve qu'il suffit : hors ligne, sur un `GRADLE_USER_HOME` neuf et des copies neuves, ce seul
# cache. Le job pose `GRADLE_RO_DEP_CACHE` : Gradle y lit les dépendances sans les recopier
# ni les télécharger, et n'y écrit pas. L'entrée porte la somme de son contenu (`.contenu`),
# recalculée à chaque lecture : une entrée modifiée depuis sa publication est refusée, rouge.
# `## Test` résout (`gradlew resoudre`, 75 s'il échoue : un pod sans réseau), puis teste sous
# `--offline` : une dépendance absente y est une erreur, pas un téléchargement. Un projet sans
# build-logic (`java/`) n'a aucun plugin hors du cœur de Gradle (`java`) : rien à résoudre sur un
# portail de plugins. Un build-logic en Kotlin DSL (`gradle-kts/`) en a : `kotlin-dsl` et ce qu'il
# tire (le plugin Kotlin) se résolvent sur le portail des plugins (`gradlePluginPortal()`), et se
# verrouillent à part (`build-logic/buildscript-gradle.lockfile`), le compilateur Kotlin dans le
# `gradle.lockfile` du build-logic ; la préparation les résout en compilant le build-logic, et ils
# sont dans l'entrée comme le reste (« Dépendances — Java » à chaud : 0 octet reçu, run 6563).
# AUCUN DÉMON NE SURVIT À SON STEP. `org.gradle.daemon=false` (`<projet>/gradle.properties`) : chaque
# `gradlew` lance un démon à usage unique et l'attend, donc ce qu'il écrit est compté par l'enveloppe
# de mesure du step (mesuré sous un subreaper : aucun processus orphelin et aucun `java` restant
# après chaque commande, runs 6478 et 6481).
#
# CE QUE GRADLE RÉÉCRIT À CHAQUE JOB, ET POURQUOI AUCUN VOLUME N'EST DEMANDÉ. Ce qui reste dans
# `~/.gradle` n'est pas une entrée immuable : Gradle y écrit à chaque build ses bibliothèques
# natives (extraites dans un `~/.gradle` neuf), les journaux du démon, les métadonnées des
# dépendances résolues, les scripts du build compilés, les empreintes des fichiers. Rien de cela ne
# va sous `$LCARS_CI_CACHE_DIR` : `~/.gradle` reste celui du job, neuf à chaque job. Les quatre
# lignes Java de « Suite », à chaud, chacune sous sa propre enveloppe (run 6481, entrées isolées),
# écrivent 32 768 (le prérequis), 32 768 (`--version`), 1 069 056 (`resoudre`) et 708 608 (`test`)
# octets, et ne reçoivent rien. Leur part se mesure par différence, sur le même projet remis à
# neuf : un `~/.gradle` qui porte déjà ce que Gradle écrit pour lui-même (B), puis aussi ce qui
# dérive des dépendances (C). Ce que Java ajoute à un run chaud se décompose ainsi (run 6481) :
#   · la pose du JDK : 40 960 (le step, 8 192, et le prérequis, 32 768 : `hsperfdata` de la JVM) ;
#   · la pose de Gradle : 925 696 — le step (155 648), `--version` (32 768), les bibliothèques
#     natives que le démon extrait dans un `~/.gradle` neuf et `workerMain` (A − B : 589 824 dans
#     `resoudre`, 45 056 dans `test`), les journaux du démon (77 824) et son journal d'accès aux
#     caches (24 576, compté entier) ;
#   · les dépendances : 323 584 — le step (4 096), les métadonnées des modules et l'analyse des jars
#     par la compilation incrémentale (B − C : 16 384 et 303 104) ; aucun octet n'est téléchargé ni
#     recopié, Gradle les lit dans `GRADLE_RO_DEP_CACHE` (« Shared read-only dependency cache is an
#     incubating feature. » dans le journal : il le prend) ;
#   · la compilation et les tests du projet : 720 896 (C, moins les journaux) — le build compilé,
#     les empreintes des fichiers, `<projet>/.gradle`, `<projet>/build`, les JVM du test.
# Chacune des trois premières reste sous 1 048 576 : rien n'impose un volume. Ce que coûte de
# n'en avoir pas : les bibliothèques natives (589 824 et 45 056 octets, run 6481, ci-dessus) se
# réextraient à chaque job ; elles ne peuvent pas être une entrée immuable (Gradle ouvre leurs
# verrous en écriture : sur un répertoire en lecture seule, « Could not initialize native
# services »), et aucune propriété ne coupe leur
# extraction (`org.gradle.native=false`, `org.gradle.vfs.watch=false` : sans effet) — essayé hors du
# runner, sur ce JDK et ce Gradle. Si un jour un volume `~/.gradle` était posé : deux jobs
# simultanés sur un même `GRADLE_USER_HOME` partagé (run 6482, simulé dans
# `$LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/essai-24-course-6482/gradle-home`, retiré à la fin),
# partis vides, ont résolu, compilé et testé ensemble (10:48:00.140 → 14.146 et 00.088 → 10.376),
# verts tous deux, sans attente de verrou dans leurs journaux. À froid comme à chaud, les tests
# jouent : `test` n'est jamais `UP-TO-DATE` (une seconde fois sur le même arbre : « 1 executed,
# 2 up-to-date », la compilation seule est reprise, runs 6478 et 6481).
#
# UN BUILD-LOGIC EN KOTLIN DSL (`build-logic`). Un projet dont les conventions sont un build inclus
# en Kotlin DSL (le plugin `kotlin-dsl`, des plugins de convention précompilés) et dont les scripts
# sont en Kotlin DSL refait, à la configuration, dans un `~/.gradle` neuf, tout ce qui précède ses
# propres tâches : le build-logic (`compilePluginsBlocks`,
# `generatePrecompiledScriptPluginAccessors`, `compileKotlin`…), chaque script Kotlin DSL et ses
# accesseurs, l'instrumentation du classpath des scripts (`kotlin-dsl`, le plugin Kotlin, son
# compilateur, le build-logic) et l'API de Gradle (`gradleApi()`, générée). Mesuré sur
# `gradle-kts/`, `~/.gradle` neuf et sans l'entrée, les dépendances de `GRADLE_RO_DEP_CACHE` (run
# 6566) : `gradlew resoudre` exécute toutes les tâches du build-logic et écrit 545 878 016 octets en
# 31,4 s (`~/.gradle` porte ensuite 532 244 Ko, dont 7 scripts compilés et 275
# transformations du classpath), `gradlew --offline test` 704 512 en 6,7 s ; à chaque job, puisque
# son `~/.gradle` est neuf.
# LA MÉTHODE. Ce que Gradle écrit là pour lui-même est fait d'UNITÉS, chacune nommée par l'empreinte
# de ce qui l'a produite, qu'il ne modifie plus une fois écrite (ses verrous, son journal d'accès et
# l'état de son nettoyage sont à côté : `.internal/`, `*.lock`, `gc.properties`, `journal-1/`) ; leur
# liste est en tête de `unites_bl`. La préparation les produit une fois, et l'entrée ne garde
# qu'elles, en lecture seule (`chmod a-w` sur chaque fichier) :
#   build-logic/<clé>/caches/<chemin de l'unité sous caches/>
# Le step LIE chaque unité à sa place dans le `~/.gradle` neuf du job (462 liens pour
# `gradle-kts/`) : Gradle y trouve les sorties des tâches du build-logic dans son cache de build
# local (`caches/build-cache-1`, que `org.gradle.caching=true` lui fait lire : elles sortent
# `FROM-CACHE`), et les scripts compilés, leurs accesseurs, le classpath instrumenté et l'API là où
# il les cherche, et ne les refait pas. Il ne les écrit pas : l'entrée est en lecture seule, sa somme
# (`.contenu`) est recalculée à chaque lecture (1,06 s pour 535 Mo, run 6563), et elle n'a jamais
# bougé (« .contenu inchangé », « écrits depuis la publication : 0 », runs 6561 et 6564). Ce qui
# reste mutable (le journal, les empreintes des fichiers, les verrous, les bibliothèques natives, les
# sorties des tâches dans le projet) Gradle l'écrit dans le `~/.gradle` du job, à côté des liens. Une
# unité que ce `~/.gradle` a déjà en propre n'est pas remplacée.
# LA CLÉ : les versions de Gradle et du JDK, l'architecture, le nom de l'entrée des dépendances (le
# classpath instrumenté vient de ses fichiers), les fichiers Gradle du projet (scripts, verrous,
# propriétés, catalogues, ceux des sous-projets) et TOUT le contenu de ses builds inclus (un
# répertoire qui a son propre script de settings, et `buildSrc`), sources comprises ; pas le code du
# projet (le changer ne refait pas l'entrée). La clé ne décide que du moment où une entrée se
# prépare : ce que Gradle reprend, il le choisit par ses propres clés. Un build-logic changé qui
# trouverait encore l'ancienne entrée serait recompilé par la suite, jamais repris périmé.
# LA PRÉPARATION, PUIS SA PREUVE. Sur une copie neuve du projet, un `GRADLE_USER_HOME` jetable, hors
# ligne et sur les seules dépendances de `GRADLE_RO_DEP_CACHE` : `gradle help`, la configuration,
# qui compile le build-logic et tous les scripts (ses tâches sont dans le journal du step). Puis,
# comme un job à chaud : une autre copie neuve et un `GRADLE_USER_HOME` neuf qui ne porte que les
# liens, et `gradle help` encore, qui ne doit exécuter aucune tâche de compilation du build-logic
# (ni `UP-TO-DATE` ni `FROM-CACHE` : refusé), créer aucune unité en propre, ni modifier l'entrée.
# Sinon rien n'est publié, rouge, et le journal dit ce que Gradle a refait : un Gradle qui changerait
# sa disposition se voit à la préparation de sa première entrée, pas en silence à chaque job. Après
# le build, aucun démon du compilateur Kotlin ne doit rester (plus bas). À froid (run 6562) : 44,3 s,
# 1 090 486 272 octets écrits (les deux builds et l'entrée), 0 reçu ; l'entrée fait 535 649 213
# octets (dont l'API de Gradle, 174 Mo, et le classpath instrumenté, 321 Mo, mesurés hors runner sur
# le même projet par le ticket #38 de ci-banc), en 462 unités.
# À CHAUD, CE QUI N'EST PAS REFAIT, ET COMMENT ON LE CONSTATE (runs 6561, 6563 et 6564). Le step
# écrit 0 octet et ne reçoit rien (1,06 s, la somme de l'entrée). `gradlew resoudre` montre les
# tâches de compilation du build-logic `FROM-CACHE` (`generateExternalPluginSpecBuilders`,
# `extractPrecompiledScriptPluginPlugins`, `compilePluginsBlocks`,
# `generatePrecompiledScriptPluginAccessors`, `generateScriptPluginAdapters`, `compileKotlin` :
# « 11 actionable tasks: 5 executed, 6 from cache », les cinq exécutées étant
# `checkKotlinCompilerVersion`, `pluginDescriptors`, `processResources`, `classes` et `jar`, des
# vérifications, des copies et un zip) ; `gradlew --offline test` les voit `UP-TO-DATE`, puis
# exécute `compileJava`, `compileTestJava` et `test` (« 13 actionable tasks: 4 executed, 9
# up-to-date »). Après les deux, sous `~/.gradle/caches/9.9.2/`, `kotlin-dsl/scripts` porte 7 liens
# et aucun répertoire en propre, `kotlin-dsl/accessors` 4 et aucun, `transforms` 275 et aucun,
# `generated-gradle-jars` son lien seul : aucun script Kotlin DSL recompilé, aucun accesseur
# régénéré, rien réinstrumenté. Les quatre lignes gradle-kts de « Suite » écrivent 36 864 (le
# prérequis), 36 864 (`--version`), 5 201 920 (`resoudre` : le build-logic sorti du cache dans le
# projet, les bibliothèques natives du démon, les empreintes) et 745 472 octets (`test`), et ne
# reçoivent rien (run 6561). Dans un même run (6566), sur un `~/.gradle` neuf : avec l'entrée,
# `resoudre` écrit 5 189 632 octets en 9,5 s (dont 4 044 Ko, le build-logic sorti du cache dans
# `build-logic/build`) et `test` 733 184 en 6,6 s ; sans elle, 545 878 016 en 31,4 s et 704 512 en
# 6,7 s.
# POURQUOI AUCUN VOLUME. Ce qui coûte est immuable une fois écrit : une entrée par contenu le porte,
# lue par des liens, et ce que Gradle écrit encore à chaud (ci-dessus) est petit et propre au job.
# Un `~/.gradle` partagé n'épargnerait que ces quelques Mo, au prix d'un état commun que deux jobs
# écrivent ensemble ; rien ne le demande.
# LE COMPILATEUR KOTLIN, DANS LE DÉMON DE GRADLE. Le plugin Kotlin lance par défaut un démon du
# compilateur, qui survit au build, donc au step : ses écritures ne seraient comptées par aucune
# enveloppe. `kotlin.compiler.execution.strategy=in-process`, dans le `gradle.properties` du
# build-logic (c'est là que le plugin Kotlin le lit), le garde dans le démon à usage unique de
# Gradle (« Finished executing kotlin compiler using IN_PROCESS strategy » ; sans la ligne, « using
# DAEMON strategy » et un `java` qui reste, essayé hors runner sur ce projet). La préparation refuse
# de publier si un démon du compilateur Kotlin reste après son build (run 6565, job `mutants` :
# sans la ligne, la préparation finit avec un `org.jetbrains.kotlin.daemon.KotlinCompileDaemon`
# vivant, et le step est rouge, « un démon du compilateur Kotlin survit au build », rien de
# publié).
# Sous un subreaper, la préparation et chaque ligne gradle-kts de « Suite », à froid et à chaud :
# aucun orphelin, aucun `java` restant (run 6561 : « FAUCHEUR rc=0 orphelins=0 », « JAVA-RESTANTS …
# n=0 »).
# UNE MODIFICATION DU BUILD-LOGIC EST PRISE (run 6565, job `modif`, chaque fois sur un `~/.gradle`
# neuf et un projet remis à neuf, comme le job suivant). Le build-logic du dépôt (la convention pose
# `banc.convention=kts-1`) : relu de l'entrée du cache du projet, `FROM-CACHE`, `ConventionTest`
# vert. La convention et son test passés à kts-2 : une autre clé, donc une préparation, qui
# recompile le build-logic (`compilePluginsBlocks`, `generatePrecompiledScriptPluginAccessors`,
# `compileKotlin` exécutées dans son journal), puis la suite qui le prend de la nouvelle entrée
# (`FROM-CACHE`) et `ConventionTest` vert sur kts-2. La convention seule passée à kts-3 : recompilée
# de même, et la suite rouge, « expected: <kts-2> but was: <kts-3> » : les tests reçoivent le
# build-logic changé, jamais l'ancien.
#
# CE QU'UN PROJET JAVA (GRADLE) COPIE POUR AVOIR LA MÊME CI. Pas d'action `setup-java` ni
# `gradle/actions`, pas d'`actions/cache` :
#   · `scripts/ci/socle.sh` et cette recette, tels quels, au même endroit l'un de l'autre ;
#   · les steps « Outils — Java », « Outils — Gradle » et « Dépendances — Java » du `ci.yml`, avant
#     son step de test, avec le `if:` de ce step et leur `shell:` de mesure :
#     `bash scripts/ci/recettes/java.sh java <projet>`, `… gradle <projet>` et
#     `… java-deps <projet>` (plusieurs projets Gradle : `java` et `java-deps` les nomment tous, un
#     step `gradle` par projet) ;
#   · un projet à build-logic en Kotlin DSL, en plus, après « Dépendances — Java » : le step
#     « Build-logic — Gradle », `bash scripts/ci/recettes/java.sh build-logic <projet>`.
# CE QU'IL DÉCLARE, dans son projet Gradle :
#   · `.tool-versions`, qui épingle `java temurin-<version>+<build>` (la seule version du JDK : le
#     build ne déclare pas de `toolchain`) ;
#   · `sommes-ci`, une ligne par architecture du runner :
#       temurin <version>+<build> linux-<arch> <sha256>
#     où `<arch>` est celle d'Adoptium (`x64`) et la somme celle du `<archive>.sha256.txt` de la
#     release (le journal d'un refus donne son adresse) ;
#   · le wrapper commité (`gradlew`, `gradle/wrapper/gradle-wrapper.jar`, et
#     `gradle-wrapper.properties` avec sa `distributionSha256Sum`, et les `distributionBase`,
#     `distributionPath`, `zipStoreBase`, `zipStorePath` du défaut du wrapper) ;
#   · `org.gradle.daemon=false` dans `gradle.properties` ; dans le build,
#     `dependencyLocking { lockAllConfigurations() }` et son `gradle.lockfile` commité, la tâche
#     `resoudre` (qui résout toutes les configurations), et `outputs.upToDateWhen { false }` sur
#     `test` ; `.gradle/` dans son `.gitignore` ;
#   · un projet à build-logic, en plus : `org.gradle.caching=true` dans `gradle.properties` (la
#     recette le refuse sans), et `outputs.cacheIf { false }` sur `test` et sur la compilation du
#     projet (la convention de `gradle-kts/` le pose : ils jouent à chaque run, et le cache ne sert
#     qu'au build-logic et aux scripts) ; dans le build-logic, `dependencyLocking {
#     lockAllConfigurations() }` et son `gradle.lockfile`, le verrou de son classpath
#     (`buildscript { configurations.classpath { resolutionStrategy.activateDependencyLocking() } }`
#     et `buildscript-gradle.lockfile`), tous commités (`./gradlew -p build-logic dependencies
#     --write-locks`, puis `./gradlew dependencies --write-locks`), et
#     `kotlin.compiler.execution.strategy=in-process` dans son `gradle.properties` ; `.kotlin/`
#     dans le `.gitignore` (le plugin Kotlin y écrit).
# CE QUE LA RECETTE POSE pour les steps suivants : le `bin/` du JDK sur le `PATH`, `JAVA_HOME` et
# `GRADLE_RO_DEP_CACHE` (l'entrée des dépendances). Rien d'autre : `~/.gradle` reste au défaut,
# neuf dans chaque job, et n'y sont posés que le lien de la distribution et son marqueur, et, pour un
# build-logic, les liens de ses unités sous `caches/`. Elle LIT `LCARS_CI_CACHE_DIR`,
# `GITHUB_REPOSITORY`, `GITHUB_PATH`, `GITHUB_ENV` et `RUNNER_TEMP` (et `GRADLE_USER_HOME` s'il est
# posé ; `build-logic` lit aussi `GRADLE_RO_DEP_CACHE`).
# LES LIGNES DE `## Test` QUI VONT AVEC, dans son step de test : le prérequis (le `java` du `PATH`
# est le Temurin de `.tool-versions`, sinon 75), `gradlew --version` (75 s'il échoue : la
# distribution manque et le réseau aussi), `gradlew -q resoudre` (75 s'il échoue : un pod sans
# réseau), puis `gradlew --offline test` :
#   command -v java >/dev/null && [ "$(java -XshowSettings:properties -version 2>&1 | sed -n 's/^ *java\.vendor\.version = //p')" = "Temurin-$(sed -n 's/^java temurin-//p' <projet>/.tool-versions)" ] || { echo "Prérequis absent : java (le Temurin de <projet>/.tool-versions)."; exit 75; }
#   (cd <projet> && ./gradlew --version >/dev/null) || { echo "Prérequis absent : le Gradle de <projet>/gradle/wrapper/gradle-wrapper.properties."; exit 75; }
#   (cd <projet> && ./gradlew -q resoudre) || { echo "Prérequis absent : les dépendances de <projet>/gradle.lockfile."; exit 75; }
#   (cd <projet> && ./gradlew --offline test)
# Pour un projet à build-logic, la ligne `resoudre` n'est pas un simple prérequis : la configuration
# compile le build-logic, et un build-logic cassé ne doit pas sortir en 75 (la sonde le prendrait
# pour un prérequis absent). Elle sort en 75 sur une dépendance introuvable (le journal de Gradle le
# dit), et rend sinon le code de Gradle ; elle montre ses tâches (`--console=plain`), et le test
# aussi :
#   r=0; o=$(cd <projet> && ./gradlew --console=plain resoudre 2>&1) || r=$?; printf '%s\n' "$o"; [ "$r" -eq 0 ] || { ! printf '%s\n' "$o" | grep -qE 'Could not (resolve|download|GET|HEAD)|No cached version|was not found in any of the following sources' || { echo "Prérequis absent : les dépendances de <projet>/gradle.lockfile et de son build-logic."; exit 75; }; exit "$r"; }
#   (cd <projet> && ./gradlew --offline --console=plain test)
# Sans l'entrée (un pod, la sonde), le build-logic et les scripts se compilent, et la suite reste
# juste. AUCUN VOLUME n'est demandé (ci-dessus, pourquoi : pour Java, puis pour un build-logic).
# LES RUNS QUI LA PROUVENT. Mesuré, le `ci.yml` de ci-banc à `name:` et `on:` près, même tête : à
# froid (run 6483, aucune entrée Java), « Outils — Java » reçoit 146 491 819 octets et en écrit
# 458 395 648 en 12,8 s (l'archive fait 141 Mo, le JDK posé 303 Mo), « Outils — Gradle » reçoit
# 139 893 368 octets et en écrit 289 243 136 en 11,4 s, « Dépendances — Java » reçoit 2 308 251
# octets et en écrit 7 319 552 en 9,3 s, le job dure 71,8 s ; à chaud (run 6484), le premier reçoit
# 0 octet et en écrit 8 192, le deuxième 0 et 155 648 (le lien, et `gradlew --version` qui extrait
# les bibliothèques natives du client dans le `~/.gradle` neuf), le troisième 0 et 4 096 ; « Suite »
# reçoit 252 octets, le job dure 35,1 s. Base actuelle, à chaud (run 6485, puis 6505 sur cette
# recette) : les mêmes octets. Seule avec le socle, dans un répertoire qui ne porte que lui, elle et
# le projet Gradle (`sommes-ci` compris) : 12 288 écrits et 0 reçu, 159 744 et 380, 8 192 et 90, puis
# `gradlew --offline test` vert (run 6509, job `java`).
# DEUX JOBS QUI PRÉPARENT LA MÊME VERSION (run 6482, les deux partis sans entrée Java, dans une
# racine propre à l'essai) : le JDK, préparé de 10:47:13.141 à 26.338 et de 13.066 à 25.549 ; la
# distribution, de 26.387 à 38.307 et de 26.404 à 38.454 ; les dépendances, de 38.559 à 49.280 et
# de 38.503 à 49.208. Chaque fois, le perdant du `mv -T` le dit (« un autre job a publié l'entrée
# entre-temps : la sienne est lue, la mienne jetée ») ; une entrée de chaque, aucun `.prepa.*`
# restant, les deux jobs verts et leurs tests aussi.
# UN BUILD-LOGIC, MESURÉ, le `ci.yml` de ci-banc à `name:` et `on:` près, même tête : à froid (run
# 6562, sans l'entrée des dépendances des deux projets ni celle du build-logic), « Outils — Gradle
# (gradle-kts) » écrit 32 768 octets et ne reçoit rien (0,4 s), « Dépendances — Java » reçoit
# 118 772 867 octets et en écrit 1 324 118 016 en 83,4 s (deux résolutions, en ligne puis hors
# ligne, qui compilent chacune le build-logic dans un `~/.gradle` neuf ; l'entrée fait 114 875 242
# octets), « Build-logic — Gradle » ne reçoit rien et écrit 1 090 486 272 octets en 44,3 s
# (l'entrée : 535 649 213 octets) ; le job dure 210,5 s. À chaud (run 6563) : 32 768 et 0, 4 096
# et 0, 0 et 0 (1,06 s) ; « Suite » reçoit 322 octets, le job dure 79,2 s, et les autres steps
# d'outils restent à leur valeur de la base (run 6554).
# DEUX JOBS QUI PRÉPARENT LES ENTRÉES DE `gradle-kts/` (run 6564, partis sans entrée de dépendances
# ni de build-logic, dans une racine propre à l'essai, le JDK et la distribution lus du cache du
# projet) : les dépendances, de 16:01:17.236 à 03:07.852 et de 17.166 à 02:55.304 ; le build-logic,
# de 16:03:07.951 à 04:04.881 et de 08.024 à 04:06.584. Le perdant du `mv -T` le dit chaque fois ;
# une entrée de chaque, aucun `.prepa.*`, rien d'écrit dans les entrées depuis leur publication, les
# deux jobs verts, et leurs lignes gradle-kts aussi, le build-logic `FROM-CACHE`.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../socle.sh"

# Les archives officielles d'Eclipse Temurin : les releases GitHub d'Adoptium.
TEMURIN_DL="https://github.com/adoptium"

# Les valeurs que lisent la préparation et la validité du JDK.
JDK_VERSION="" JDK_ARCH="" JDK_SHA=""

jdk_valide() {
  [ -x "$1/bin/java" ] && [ -x "$1/bin/javac" ] && [ "$(cat "$1/.sha256" 2>/dev/null)" = "$JDK_SHA" ]
}

# L'archive officielle de Temurin pour `JDK_VERSION` (`<version>+<build>`) et `JDK_ARCH` : la
# release `jdk-<version>+<build>` du dépôt `temurin<majeur>-binaries`.
jdk_url() {
  local majeur="${JDK_VERSION%%.*}"
  majeur="${majeur%%+*}"
  printf '%s/temurin%s-binaries/releases/download/jdk-%s/OpenJDK%sU-jdk_%s_linux_hotspot_%s.tar.gz' \
    "$TEMURIN_DL" "$majeur" "${JDK_VERSION//+/%2B}" "$majeur" "$JDK_ARCH" "${JDK_VERSION//+/_}"
}

preparer_jdk() {
  local d="$1"
  telecharger "$(jdk_url)" "$d/jdk.tar.gz" sha256 "$JDK_SHA"
  tar -xzf "$d/jdk.tar.gz" -C "$d" --strip-components=1 --no-same-owner
  rm -f "$d/jdk.tar.gz"
  printf '%s\n' "$JDK_SHA" >"$d/.sha256"
}

cmd_java() {
  local projet tv decl v sha version="" premier=""
  case "$(uname -m)" in
    x86_64) JDK_ARCH=x64 ;;
    *) JDK_ARCH=$(uname -m) ;;
  esac
  # Un seul JDK par job (`JAVA_HOME`, le `java` du `PATH`) : plusieurs projets Gradle du même dépôt
  # épinglent le même, à la même somme.
  for projet in "$@"; do
    tv="$projet/.tool-versions"
    decl="$projet/sommes-ci"
    v=$(version_outil java "$tv")
    JDK_VERSION="${v#temurin-}"
    if [ "$v" = "$JDK_VERSION" ] || ! [[ "$JDK_VERSION" =~ ^[0-9]+(\.[0-9]+)*\+[0-9]+$ ]]; then
      echo "outils : $tv doit épingler un Temurin exact (java temurin-<version>+<build>, lu : '${v}')."
      exit 1
    fi
    sha=$(declaration "$decl" temurin "$JDK_VERSION" "linux-$JDK_ARCH") && [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || {
      echo "outils : pas de somme déclarée pour Temurin ${JDK_VERSION} (linux-${JDK_ARCH}) : ajouter à $decl"
      echo "         la ligne « temurin ${JDK_VERSION} linux-${JDK_ARCH} <sha256> », depuis $(jdk_url).sha256.txt"
      exit 1
    }
    if [ -z "$premier" ]; then
      premier="$projet" version="$JDK_VERSION" JDK_SHA="$sha"
    elif [ "$JDK_VERSION" != "$version" ] || [ "$sha" != "$JDK_SHA" ]; then
      echo "outils : $projet épingle Temurin ${JDK_VERSION} (${sha:0:16}), $premier Temurin ${version} (${JDK_SHA:0:16}) :"
      echo "         un seul JDK par job, celui de JAVA_HOME."
      exit 1
    fi
  done
  JDK_VERSION="$version"

  entree_immuable "$(parent_cache jdk)" "${JDK_VERSION}-linux-${JDK_ARCH}-${JDK_SHA:0:16}" \
    preparer_jdk jdk_valide "Temurin ${JDK_VERSION}"
  publier_path "$ENTREE/bin"
  publier_env JAVA_HOME "$ENTREE"
  "$ENTREE/bin/java" -XX:-UsePerfData -version
}

# Ce que `<projet>/gradle/wrapper/gradle-wrapper.properties` dit de la distribution du wrapper.
GRADLE_PROPS="" GRADLE_URL="" GRADLE_ZIP="" GRADLE_VERSION="" GRADLE_SHA=""

# La valeur de la clé `$1` du fichier de propriétés `$2`, telle que le wrapper l'écrit (`clé=valeur`,
# `\:` pour `:`).
propriete() {
  sed -n "s/^$1=//p" "$2" | tail -n 1 | sed 's/\\\(.\)/\1/g'
}

gradle_lire() {
  local projet="$1" k
  GRADLE_PROPS="$projet/gradle/wrapper/gradle-wrapper.properties"
  [ -f "$GRADLE_PROPS" ] || { echo "outils : pas de $GRADLE_PROPS : rien à poser."; exit 1; }
  [ -x "$projet/gradlew" ] || { echo "outils : pas de $projet/gradlew exécutable : le wrapper n'est pas commité."; exit 1; }
  GRADLE_URL=$(propriete distributionUrl "$GRADLE_PROPS")
  GRADLE_ZIP="${GRADLE_URL##*/}"
  if ! [[ "$GRADLE_ZIP" =~ ^gradle-([0-9]+\.[0-9]+(\.[0-9]+)?)-(bin|all)\.zip$ ]]; then
    echo "outils : la distributionUrl de $GRADLE_PROPS doit nommer une version exacte de Gradle"
    echo "         (gradle-<version>-bin.zip, lu : '${GRADLE_URL}')."
    exit 1
  fi
  GRADLE_VERSION="${BASH_REMATCH[1]}"
  GRADLE_SHA=$(propriete distributionSha256Sum "$GRADLE_PROPS")
  if ! [[ "$GRADLE_SHA" =~ ^[0-9a-f]{64}$ ]]; then
    echo "outils : $GRADLE_PROPS doit porter distributionSha256Sum, la somme publiée de"
    echo "         ${GRADLE_ZIP} (${GRADLE_URL}.sha256)."
    exit 1
  fi
  # La distribution est liée là où le wrapper la cherche par défaut : ailleurs, il ne la verrait pas.
  for k in distributionBase zipStoreBase; do
    [ "$(propriete "$k" "$GRADLE_PROPS")" = GRADLE_USER_HOME ] ||
      { echo "outils : $GRADLE_PROPS doit dire $k=GRADLE_USER_HOME (le défaut du wrapper)."; exit 1; }
  done
  for k in distributionPath zipStorePath; do
    [ "$(propriete "$k" "$GRADLE_PROPS")" = wrapper/dists ] ||
      { echo "outils : $GRADLE_PROPS doit dire $k=wrapper/dists (le défaut du wrapper)."; exit 1; }
  done
}

gradle_valide() {
  [ -x "$1/gradle-$GRADLE_VERSION/bin/gradle" ] && [ "$(cat "$1/.sha256" 2>/dev/null)" = "$GRADLE_SHA" ]
}

preparer_gradle() {
  local d="$1"
  telecharger "$GRADLE_URL" "$d/gradle.zip" sha256 "$GRADLE_SHA"
  unzip -q "$d/gradle.zip" -d "$d"
  rm -f "$d/gradle.zip"
  [ -x "$d/gradle-$GRADLE_VERSION/bin/gradle" ] ||
    { echo "outils : $GRADLE_ZIP ne porte pas gradle-$GRADLE_VERSION/bin/gradle : l'entrée n'est pas publiée."; exit 1; }
  printf '%s\n' "$GRADLE_SHA" >"$d/.sha256"
}

# Le répertoire où le wrapper cherche la distribution de `$1` (sa `distributionUrl`) : son nom, puis
# la somme MD5 de l'URL écrite en base 36 (le `PathAssembler` du wrapper).
hash_wrapper() {
  python3 -I -c '
import hashlib, sys
n = int(hashlib.md5(sys.argv[1].encode()).hexdigest(), 16)
c, s = "0123456789abcdefghijklmnopqrstuvwxyz", ""
while n:
    n, r = divmod(n, 36)
    s = c[r] + s
print(s or "0")' "$1"
}

# Le `GRADLE_USER_HOME` du wrapper : la variable, sinon `<user.home>/.gradle`, où `user.home` est
# celui de Java (l'entrée de l'utilisateur dans passwd), pas `$HOME`.
gradle_user_home() {
  local h
  if [ -n "${GRADLE_USER_HOME:-}" ]; then
    printf '%s' "$GRADLE_USER_HOME"
    return 0
  fi
  h=$(java -XX:-UsePerfData -XshowSettings:properties -version 2>&1 | sed -n 's/^ *user\.home = //p')
  [ -n "$h" ] || { echo "outils : java ne dit pas son user.home." >&2; return 1; }
  printf '%s/.gradle' "$h"
}

cmd_gradle() {
  local projet="$1" dist
  gradle_lire "$projet"
  command -v java >/dev/null || { echo "outils : java absent du PATH (« java.sh java » d'abord)."; exit 1; }

  entree_immuable "$(parent_cache gradle)" "${GRADLE_VERSION}-${GRADLE_SHA:0:16}" \
    preparer_gradle gradle_valide "Gradle ${GRADLE_VERSION}"

  dist="$(gradle_user_home)/wrapper/dists/${GRADLE_ZIP%.zip}/$(hash_wrapper "$GRADLE_URL")"
  mkdir -p "$dist"
  if lier "$ENTREE/gradle-$GRADLE_VERSION" "$dist/gradle-$GRADLE_VERSION"; then
    : >"$dist/$GRADLE_ZIP.ok"
    echo "outils : la distribution du wrapper est l'entrée : $dist/gradle-$GRADLE_VERSION -> $ENTREE/gradle-$GRADLE_VERSION"
  else
    echo "outils : le wrapper a déjà sa propre distribution dans $dist : il la garde."
  fi
  # La preuve que le wrapper la prend telle quelle : derrière un proxy qui ne répond pas, tout
  # téléchargement échouerait.
  if ! (cd "$projet" && GRADLE_OPTS="-Dhttps.proxyHost=127.0.0.1 -Dhttps.proxyPort=9 -Dhttp.proxyHost=127.0.0.1 -Dhttp.proxyPort=9" \
    ./gradlew --version); then
    echo "outils : le wrapper de $projet ne démarre pas sur la distribution posée sans la télécharger."
    exit 1
  fi
}

# Copie le projet Gradle `$1` dans `$2`, sans `.git`, ni ce que Gradle a écrit dans ses builds
# (`build/`, `.gradle/`, `.kotlin/` à côté de chaque script de build ou de settings) : une
# préparation part d'un projet neuf, et n'écrit rien dans le dépôt.
copier_projet() {
  local src="$1" dst="$2" f
  local -a scripts
  mkdir -p "$dst"
  tar -C "$src" --exclude=./.git -cf - . | tar -C "$dst" -xf -
  mapfile -d '' scripts < <(find "$dst" \( -name build -o -name .gradle -o -name .kotlin \) -prune -o -type f \
    \( -name settings.gradle -o -name settings.gradle.kts -o -name build.gradle -o -name build.gradle.kts \) -print0)
  for f in "${scripts[@]}"; do
    rm -rf "${f%/*}/build" "${f%/*}/.gradle" "${f%/*}/.kotlin"
  done
  rm -rf "$dst/build" "$dst/.gradle" "$dst/.kotlin"
}

# Les fichiers Gradle de `$1` hors de sa racine (ses builds inclus, `buildSrc`, ses sous-projets) :
# scripts, verrous, propriétés, catalogues de versions ; ni les sources (`src/`), ni ce que Gradle
# écrit. Un chemin par ligne, relatif au projet, triés.
fichiers_gradle() {
  (cd "$1" && find . \( -name build -o -name .gradle -o -name .kotlin -o -name src -o -name .git -o -name node_modules \) -prune -o \
    -type f \( -name '*.gradle' -o -name '*.gradle.kts' -o -name '*.lockfile' -o -name '*.versions.toml' -o -name gradle.properties \) -print) |
    sed 's|^\./||' |
    grep -vxE 'settings\.gradle|settings\.gradle\.kts|build\.gradle|build\.gradle\.kts|gradle\.lockfile|gradle\.properties' |
    LC_ALL=C sort || true
}

# Les valeurs que lisent la préparation et la validité des dépendances Java.
JDEPS_GRADLE=""
JDEPS_PROJETS=()

jdeps_valide() {
  [ -d "$1/modules-2" ] && [ -f "$1/.contenu" ] && [ "$(cat "$1/.contenu")" = "$(somme_contenu "$1")" ]
}

# Joué avec le JDK de ce job sur le `PATH`, et le Gradle de l'entrée.
preparer_jdeps() {
  local d="$1" tmp p i
  tmp=$(mktemp -d "${RUNNER_TEMP:-/tmp}/gradle-deps.XXXXXX")
  # Un `GRADLE_USER_HOME` jetable : Gradle y télécharge, et seul son cache des modules est gardé. Les
  # projets sont des copies : rien n'est écrit dans le dépôt, et un build inclus (un build-logic) y
  # est compilé à neuf, ce qui résout aussi ses plugins et son compilateur.
  i=0
  for p in "${JDEPS_PROJETS[@]}"; do
    i=$((i + 1))
    copier_projet "$p" "$tmp/projet-$i"
    "$JDEPS_GRADLE" -p "$tmp/projet-$i" -g "$tmp/home" -q resoudre
  done
  cp -a "$tmp/home/caches/modules-2" "$d/modules-2"
  # Ce qu'un cache en lecture seule ne porte pas (la doc de Gradle) : ni verrous, ni l'état du
  # nettoyage.
  find "$d/modules-2" \( -name '*.lock' -o -name gc.properties \) -delete
  # Tout ce que la suite lira est là : hors ligne, sur un `GRADLE_USER_HOME` neuf et des projets
  # neufs, les dépendances se résolvent depuis ce seul cache.
  i=0
  for p in "${JDEPS_PROJETS[@]}"; do
    i=$((i + 1))
    copier_projet "$p" "$tmp/verif-$i"
    GRADLE_RO_DEP_CACHE="$d" "$JDEPS_GRADLE" -p "$tmp/verif-$i" -g "$tmp/verif" --offline -q resoudre
  done
  rm -rf "$tmp"
  somme_contenu "$d" >"$d/.contenu"
}

# Ce qui décide des dépendances résolues, projet par projet : le verrou, les scripts qui déclarent
# les dépôts et les dépendances, ceux de ses builds inclus et sous-projets, et la version de Gradle
# (le format de son cache). Pour un seul projet sans build inclus, le flux est celui d'avant les
# builds inclus : son entrée reste la même.
cle_jdeps() {
  local projet f
  printf 'gradle %s\n' "$GRADLE_VERSION"
  for projet in "$@"; do
    [ "$#" -eq 1 ] || printf 'projet %s\n' "$projet"
    for f in settings.gradle settings.gradle.kts build.gradle build.gradle.kts gradle.lockfile; do
      [ ! -f "$projet/$f" ] || { printf '%s\n' "$f"; cat "$projet/$f"; }
    done
    while IFS= read -r f; do
      printf '%s\n' "$f"
      cat "$projet/$f"
    done < <(fichiers_gradle "$projet")
  done
}

cmd_java_deps() {
  local projet g cle v=""
  for projet in "$@"; do
    gradle_lire "$projet"
    [ -f "$projet/gradle.lockfile" ] || { echo "outils : pas de $projet/gradle.lockfile : rien à poser."; exit 1; }
    if [ -n "$v" ] && [ "$v" != "$GRADLE_VERSION" ]; then
      echo "outils : $projet est sur Gradle $GRADLE_VERSION, $1 sur $v : un seul cache de dépendances par job,"
      echo "         donc une seule version de Gradle (le format de son cache)."
      exit 1
    fi
    v="$GRADLE_VERSION"
  done
  command -v java >/dev/null || { echo "outils : java absent du PATH (« java.sh java » d'abord)."; exit 1; }
  g="$(parent_cache gradle)/${GRADLE_VERSION}-${GRADLE_SHA:0:16}"
  gradle_valide "$g" || { echo "outils : Gradle ${GRADLE_VERSION} n'est pas posé (« java.sh gradle » d'abord)."; exit 1; }
  JDEPS_GRADLE="$g/gradle-$GRADLE_VERSION/bin/gradle"
  JDEPS_PROJETS=("$@")
  cle=$(cle_jdeps "$@" | sha256sum | cut -c1-16)

  entree_immuable "$(parent_cache java-deps)" "$cle" preparer_jdeps jdeps_valide \
    "les dépendances de $(printf '%s/gradle.lockfile, ' "$@" | sed 's/, $//') (Gradle $GRADLE_VERSION)"
  publier_env GRADLE_RO_DEP_CACHE "$ENTREE"
  echo "outils : GRADLE_RO_DEP_CACHE=$ENTREE : la suite lit ses dépendances sans rien télécharger."
}

# Ce que Gradle écrit une fois pour toutes en compilant un build-logic et des scripts Kotlin DSL,
# sous `<GRADLE_USER_HOME>/caches/` : les « unités » de l'entrée du build-logic, un chemin relatif
# à `caches/` par ligne, triés. Chacune est nommée par l'empreinte de ce qui l'a produite, et Gradle
# ne la modifie plus une fois écrite (ses verrous et son état de nettoyage sont à côté, dans
# `.internal`, `*.lock` et `gc.properties`, qui n'en sont pas) :
#   build-cache-1/<clé>                           les sorties des tâches du build-logic, et des
#                                                 compilations de scripts (le cache de build local)
#   <v>/transforms/<empreinte>/                   le classpath des scripts instrumenté
#                                                 (`kotlin-dsl`, le plugin Kotlin et son
#                                                 compilateur, le build-logic)
#   <v>/kotlin-dsl/scripts/<empreinte>/           les scripts Kotlin DSL compilés
#   <v>/kotlin-dsl/accessors/<empreinte>/         leurs accesseurs générés
#   <v>/kotlin-dsl/classpath-snapshots/snapshots/ l'empreinte ABI de leur classpath
#   <v>/generated-gradle-jars/*.jar               l'API de Gradle (`gradleApi()`), générée
unites_bl() {
  local v="$GRADLE_VERSION"
  (
    cd "$1" 2>/dev/null || exit 0
    find build-cache-1 -mindepth 1 -maxdepth 1 -regextype posix-extended -type f -regex '.*/[0-9a-f]{32}' 2>/dev/null
    find "$v/transforms" "$v/kotlin-dsl/scripts" "$v/kotlin-dsl/accessors" -mindepth 1 -maxdepth 1 \
      -regextype posix-extended -type d -regex '.*/[0-9a-f]{32}(-[A-Z]+)?' 2>/dev/null
    find "$v/kotlin-dsl/classpath-snapshots/snapshots" -mindepth 1 -maxdepth 1 -type f 2>/dev/null
    find "$v/generated-gradle-jars" -mindepth 1 -maxdepth 1 -type f -name '*.jar' 2>/dev/null
  ) | LC_ALL=C sort || true
}

# Lie chaque unité de l'entrée `$1` à sa place dans le `GRADLE_USER_HOME` `$2` : Gradle les y trouve
# et ne les refait pas. Rend dans LIES le nombre de liens posés, dans GARDES celui des unités que ce
# `GRADLE_USER_HOME` avait déjà en propre (gardées, jamais remplacées).
LIES=0 GARDES=0
lier_bl() {
  local e="$1" h="$2" u
  LIES=0 GARDES=0
  while IFS= read -r u; do
    mkdir -p "$h/caches/${u%/*}"
    if lier "$e/caches/$u" "$h/caches/$u" >/dev/null; then
      LIES=$((LIES + 1))
    else
      GARDES=$((GARDES + 1))
    fi
  done < <(unites_bl "$e/caches")
}

# Ce qu'un build sur ces liens a refait lui-même : les tâches de compilation d'un build inclus qui
# ont tourné (ni `UP-TO-DATE` ni `FROM-CACHE`) dans le journal `$1` (`--console=plain`), et les
# unités qu'il a créées en propre, à côté des liens, dans le `GRADLE_USER_HOME` `$2`.
refait_bl() {
  local v="$GRADLE_VERSION"
  grep -E '^> Task :[^ ]+:(compile|generate)[A-Za-z]*$' "$1" || true
  (
    cd "$2/caches" 2>/dev/null || exit 0
    find "$v/transforms" "$v/kotlin-dsl/scripts" "$v/kotlin-dsl/accessors" -mindepth 1 -maxdepth 1 -type d ! -name '.*' 2>/dev/null
    find "$v/generated-gradle-jars" -mindepth 1 -maxdepth 1 -type f -name '*.jar' 2>/dev/null
  ) || true
}

# Les processus `java` de ce job qui sont un démon du compilateur Kotlin (sa classe principale est
# `org.jetbrains.kotlin.daemon.KotlinCompileDaemon`).
demons_kotlin() {
  local p
  command -v pgrep >/dev/null || return 0
  for p in $(pgrep -x java 2>/dev/null); do
    tr '\0' ' ' <"/proc/$p/cmdline" 2>/dev/null | grep -q 'kotlin\.daemon\.KotlinCompileDaemon' && echo "$p"
  done
  return 0
}

# Les valeurs que lisent la préparation et la validité du build-logic.
BL_PROJET="" BL_GRADLE=""

bl_valide() {
  [ -d "$1/caches" ] && [ -f "$1/.contenu" ] && [ "$(cat "$1/.contenu")" = "$(somme_contenu "$1")" ]
}

# Joué avec le JDK de ce job sur le `PATH`, le Gradle de l'entrée et `GRADLE_RO_DEP_CACHE` posé.
preparer_bl() {
  local d="$1" tmp u n refait
  tmp=$(mktemp -d "${RUNNER_TEMP:-/tmp}/build-logic.XXXXXX")
  # Un projet neuf et un `GRADLE_USER_HOME` jetable, hors ligne : la configuration du build compile
  # le build-logic et tous les scripts, sur les seules dépendances de `GRADLE_RO_DEP_CACHE`.
  copier_projet "$BL_PROJET" "$tmp/projet"
  if ! "$BL_GRADLE" -p "$tmp/projet" -g "$tmp/home" --offline --console=plain help >"$tmp/projet.log" 2>&1; then
    cat "$tmp/projet.log"
    echo "outils : la configuration de $BL_PROJET échoue hors ligne : rien n'est publié."
    exit 1
  fi
  grep -E '^> Task ' "$tmp/projet.log" || true
  # Le compilateur Kotlin du build-logic tourne dans le démon de Gradle : un démon Kotlin à part
  # survivrait au step, et ce qu'il écrit ne serait pas compté.
  if [ -n "$(demons_kotlin)" ]; then
    echo "outils : un démon du compilateur Kotlin survit au build : il faut"
    echo "         kotlin.compiler.execution.strategy=in-process dans le gradle.properties du build-logic."
    exit 1
  fi
  n=0
  while IFS= read -r u; do
    mkdir -p "$d/caches/${u%/*}"
    cp -a "$tmp/home/caches/$u" "$d/caches/$u"
    n=$((n + 1))
  done < <(unites_bl "$tmp/home/caches")
  [ "$n" -gt 0 ] || { echo "outils : le build de $BL_PROJET n'a rien laissé à garder : rien n'est publié."; exit 1; }
  # Aucun fichier de l'entrée n'est réécrit en place : un build qui le tenterait échouerait.
  find "$d/caches" -type f -exec chmod a-w {} +
  somme_contenu "$d" >"$d/.contenu"
  # La preuve, comme un job à chaud : un autre projet neuf, un `GRADLE_USER_HOME` neuf qui ne porte
  # que les liens. Rien du build-logic ni des scripts n'est refait, et l'entrée n'a pas bougé.
  copier_projet "$BL_PROJET" "$tmp/verif"
  lier_bl "$d" "$tmp/verif-home"
  if ! "$BL_GRADLE" -p "$tmp/verif" -g "$tmp/verif-home" --offline --console=plain help >"$tmp/verif.log" 2>&1; then
    cat "$tmp/verif.log"
    echo "outils : sur les liens de l'entrée, la configuration de $BL_PROJET échoue : rien n'est publié."
    exit 1
  fi
  refait=$(refait_bl "$tmp/verif.log" "$tmp/verif-home")
  if [ -n "$refait" ]; then
    printf '%s\n' "$refait"
    echo "outils : sur les liens de l'entrée, Gradle refait ce qui précède : rien n'est publié."
    exit 1
  fi
  if [ "$(cat "$d/.contenu")" != "$(somme_contenu "$d")" ]; then
    echo "outils : un build sur les liens a écrit dans l'entrée : rien n'est publié."
    exit 1
  fi
  echo "outils : $n unités ; sur leurs liens, un build neuf ne recompile rien ($(grep -cE '^> Task .* FROM-CACHE$' "$tmp/verif.log") tâches FROM-CACHE)."
  rm -rf "$tmp"
}

# Ce qui décide de ce que produisent le build-logic et les scripts : les versions de Gradle et du
# JDK, l'architecture, l'entrée des dépendances (le classpath instrumenté vient de ses fichiers), les
# fichiers Gradle du projet (racine, sous-projets, builds inclus) et TOUT le contenu de ses builds
# inclus (un répertoire qui a son propre script de settings, et `buildSrc`), sources comprises.
cle_bl() {
  local projet="$1" f inc
  local -a inclus
  printf 'gradle %s\narch %s\ndeps %s\n' "$GRADLE_VERSION" "$(uname -m)" "${GRADLE_RO_DEP_CACHE##*/}"
  java -XX:-UsePerfData -version 2>&1
  for f in settings.gradle settings.gradle.kts build.gradle build.gradle.kts gradle.lockfile gradle.properties; do
    [ ! -f "$projet/$f" ] || { printf '%s\n' "$f"; cat "$projet/$f"; }
  done
  while IFS= read -r f; do
    printf '%s\n' "$f"
    cat "$projet/$f"
  done < <(fichiers_gradle "$projet")
  mapfile -t inclus < <(cd "$projet" && {
    find . \( -name build -o -name .gradle -o -name .kotlin -o -name src -o -name .git -o -name node_modules \) -prune -o \
      -mindepth 2 -type f \( -name settings.gradle -o -name settings.gradle.kts \) -printf '%h\n'
    [ ! -d buildSrc ] || echo ./buildSrc
  } | LC_ALL=C sort -u)
  for inc in "${inclus[@]}"; do
    while IFS= read -r f; do
      printf '%s\n' "$f"
      cat "$projet/$f"
    done < <(cd "$projet" && find "$inc" \( -name build -o -name .gradle -o -name .kotlin \) -prune -o -type f -print | LC_ALL=C sort)
  done
}

cmd_build_logic() {
  local projet="$1" g cle h
  gradle_lire "$projet"
  command -v java >/dev/null || { echo "outils : java absent du PATH (« java.sh java » d'abord)."; exit 1; }
  g="$(parent_cache gradle)/${GRADLE_VERSION}-${GRADLE_SHA:0:16}"
  gradle_valide "$g" || { echo "outils : Gradle ${GRADLE_VERSION} n'est pas posé (« java.sh gradle » d'abord)."; exit 1; }
  if [ -z "${GRADLE_RO_DEP_CACHE:-}" ] || [ ! -d "$GRADLE_RO_DEP_CACHE/modules-2" ]; then
    echo "outils : pas de GRADLE_RO_DEP_CACHE (« java.sh java-deps » d'abord) : le build-logic se compile"
    echo "         hors ligne, sur ces seules dépendances."
    exit 1
  fi
  grep -Eq '^[[:space:]]*org\.gradle\.caching[[:space:]]*=[[:space:]]*true[[:space:]]*$' "$projet/gradle.properties" 2>/dev/null || {
    echo "outils : $projet/gradle.properties doit dire org.gradle.caching=true : sans le cache de build,"
    echo "         les tâches du build-logic se recompilent à chaque build, liens ou non."
    exit 1
  }
  BL_GRADLE="$g/gradle-$GRADLE_VERSION/bin/gradle"
  BL_PROJET="$projet"
  cle=$(cle_bl "$projet" | sha256sum | cut -c1-16)

  entree_immuable "$(parent_cache build-logic)" "$cle" preparer_bl bl_valide \
    "le build-logic et les scripts Kotlin DSL de $projet (Gradle $GRADLE_VERSION)"
  h=$(gradle_user_home)
  lier_bl "$ENTREE" "$h"
  echo "outils : $LIES liens de $h/caches vers l'entrée ($GARDES unités que ce GRADLE_USER_HOME avait déjà, gardées) :"
  echo "         le build-logic et les scripts Kotlin DSL ne se recompilent pas."
}

usage() {
  echo "usage : $0 java <projet>… | gradle <projet> | java-deps <projet>… | build-logic <projet>" >&2
  exit 2
}

[ -n "${2:-}" ] || usage
case "${1:-}" in
  java)
    shift
    cmd_java "$@"
    ;;
  gradle) cmd_gradle "$2" ;;
  java-deps)
    shift
    cmd_java_deps "$@"
    ;;
  build-logic) cmd_build_logic "$2" ;;
  *) usage ;;
esac
