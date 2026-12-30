# Faire tourner ce catalogue, et en faire le vôtre

**Date** : 2026-08-10
**Dernière révision** : 2026-11-22
**Statut** : actif — guide d'accompagnement du catalogue `web-demo`
**Référencé par** : `catalogues/README.md`

Vous savez utiliser git et vous avez déjà travaillé avec un agent. Vous n'avez pas besoin de
connaître le fonctionnement interne de LCARS pour lire cette page — ni pour modifier ce catalogue.

---

## 1. Ce que vous avez entre les mains

Une **équipe** : quatre rôles et trois façons de traiter un ticket. Le runtime n'en connaît aucun.
Il exécute le catalogue qu'on lui désigne, et ce catalogue-ci décrit une petite équipe de
développement web.

Ce n'est pas un exemple réduit du catalogue de LCARS : c'est un autre métier. Chaque fichier
commente ses choix, et là où deux fichiers ne diffèrent que par une clé, cette différence est
l'explication.

**Quatre rôles seulement, et c'est le point.** Une flotte en fait tourner huit : les quatre d'ici,
plus quatre autres qui viennent du **catalogue système** — l'accueil, le délégué de projet, le
signataire des fusions, l'arbitre des blocages. Ceux-là ne sont pas de votre métier : ce sont les
pièces de la mécanique, ils sont livrés avec le runtime, et vous ne les écrivez pas.

C'est ce qui rend ce catalogue petit. Les quatre rôles qui restent sont ceux dont une équipe web
discute vraiment : qui écrit le code, qui rédige, qui relit la demande, qui relit le diff.

## 2. Le modèle, en une phrase

> **Le rôle dit ce qu'un agent a le droit de faire et combien de temps il vit.
> La carte dit qui fait quoi, dans quel ordre, sur quelle branche, et qui juge quoi.**

C'est la seule chose à retenir avant d'ouvrir un fichier, et c'est ce qui surprend au début :
beaucoup de ce qu'on croit être une propriété du rôle appartient en fait à la carte.

Le `writer` de ce catalogue n'est pas « le rédacteur d'atelier ». C'est un rédacteur — et la carte
`content` l'envoie travailler dans l'atelier. Une autre carte pourrait l'envoyer produire de la
documentation qui part avec le produit, sur la branche principale, avec une relecture.

Conséquence pratique : **quand vous voulez changer un comportement, demandez-vous d'abord si c'est
une propriété de l'agent ou une propriété du traitement.** La réponse vous dit quel fichier ouvrir.

## 2 bis. Ce qu'un rôle n'est pas

C'est le contresens le plus coûteux, et il se fait dans la première heure.

**Un rôle n'est pas un modèle spécialisé.** Il n'y a pas un « modèle relecteur » plus doué pour la
revue et un « modèle développeur » plus doué pour le code. C'est **le même modèle sous tous**.
Ce qui les distingue est entièrement dans le catalogue : des outils différents, un prompt différent,
une place différente dans le pipeline, une durée de vie différente.

**Les noms sont donc là pour vous.** `dev`, `writer`, `code-reviewer` disent à un humain qui regarde un
ticket avancer ce que fait l'agent qui le tient. C'est de la lisibilité, pas de la capacité.
Renommer `code-reviewer` en `relecteur` ne change strictement rien à ce qu'il sait faire.

**Corollaire, et c'est ce qui vous fera écrire de bons profils** : un cap-profile décrit **ce qu'un
rôle fait et comment il opère** — ce qu'il a le droit de toucher, ce qu'il reçoit, ce qu'il rend,
combien de temps il vit. Il ne décrit **jamais** ce dont le modèle est capable.

Alors quand un résultat vous déçoit, l'ordre des questions est :

1. **Le prompt** (`agent-<rôle>-base.md`) — lui ai-je dit ce que j'attends ? C'est presque toujours
   là.
2. **Le brief** — le ticket disait-il assez pour qu'on n'ait pas à deviner ?
3. **Les outils** — a-t-il eu de quoi vérifier ce qu'il affirmait ? Un relecteur sans terminal juge
   à la lecture.
4. **`effort` et `model`** — en dernier. C'est la manette qu'on tourne en premier par réflexe, et
   celle qui rattrape le moins un rôle mal décrit.

(Le jour où un autre fournisseur de modèle est câblé, cette page gagnera une nuance. Elle n'en a pas
besoin aujourd'hui.)

## 2 ter. Fonction, agent, compte

Trois mots qu'on emploie l'un pour l'autre, et que le runtime sépare.

- **La fonction** est ce qu'une carte nomme : produire, relire la demande, relire le diff, décider
  de la fusion. Dans un fichier, c'est un nom de rôle dans `steps` ou dans `jury`.
- **L'agent** est ce qui tient la fonction : un profil (`cap-profiles/<rôle>.yaml`) lancé dans un
  pod. Une fonction ne l'appelle pas toujours : le signataire des fusions et l'arbitre des blocages
  travaillent d'abord mécaniquement, et leur agent n'est lancé que quand la mécanique ne sait pas
  trancher.
- **Le compte** est ce qui signe la fonction sur la forge. Chaque rôle a le sien :
  `<catalogue>_<rôle>` pour les vôtres (`web-demo_dev`), `system_<rôle>` pour ceux du système — y
  compris quand votre catalogue surcharge l'un d'eux (§8). L'accueil n'en a pas : ses gestes sont
  ceux du système.

**Le pod ne tient aucun compte** : dans son bac à sable, il ne porte aucun identifiant de forge. Ce
sont les gestes du moteur qui portent le compte du rôle. La proposition de fusion s'ouvre sous le
compte du producteur, un avis se rend sous celui du juge ; le signataire des fusions scelle la
décision (commentaire de promotion, clôture du ticket) sous le sien, et la fusion elle-même
s'exécute sous le compte de l'arbitre des blocages.

Dans les commits d'un projet, trois champs, trois questions :

| Champ | Répond à | Commit d'un pod | Commit créé par le moteur (conflit résolu mécaniquement, note d'atelier) |
|---|---|---|---|
| auteur | pour qui | l'humain de la flotte, sous son `user.email` git (à défaut, l'adresse de son compte forge) | le système |
| committer | qui a créé l'objet | le pod, donc son humain | le système |
| trailer | quelle fonction | `Co-authored-by: LCARS-<rôle> <<rôle>@lcars.local>`, posé par un hook que le moteur installe ; la garde de livraison refuse un commit sans le bon trailer | celui du rôle quand le moteur agit pour lui (note d'atelier), sinon aucun |

Le commit de fusion, lui, est créé par la forge : auteur et committer sont le compte de l'arbitre
des blocages, sous lequel la fusion s'exécute. Et le push est toujours fait par le système, après
le plancher mécanique (§8).

Ce que ça change pour vous :

- **Vous nommez des fonctions, jamais des personnes.** Personne ne se loge dans `dev` : un humain
  qui lance la flotte signe ses commits en son nom, et `dev` dit seulement à quel titre.
- **Deux catalogues peuvent avoir chacun leur `dev`.** Ce sont deux comptes (`web-demo_dev`,
  `mon-metier_dev`) et deux jurys, qui ne se croisent pas. Dans l'historique git, en revanche, le
  trailer ne porte que le nom du rôle (`LCARS-dev`) : c'est le dépôt, rangé sous l'organisation de
  son catalogue, qui dit lequel.
- **Renommer un rôle, c'est un nouveau compte** à enrôler (§9). L'historique garde l'ancien nom
  dans ses trailers, et c'est juste : c'est sous ce nom que le travail a été fait.

## 3. Le faire tourner

Ce catalogue est **livré avec l'image et installé par personne**. C'est délibéré, et c'est la
démonstration du mécanisme : ce que l'image transporte est une **graine**, pas une installation.
Le déploiement la dépose sur la forge, dans l'espace personnel du compte master, où elle devient
`available` — exactement comme un catalogue qu'un humain aurait poussé depuis son portable.

```bash
lcars catalogue list                 # ce que la forge porte : installés, disponibles, à jour ou non
lcars catalogue verify web-demo      # les contrôles du démarrage, sans démarrer
lcars catalogue install web-demo     # ADMIN : crée son org, ses comptes, et installe sa source
```

**Un seul verbe.** Installer, c'est aussi mettre à jour : rejouez la commande et le catalogue
reconverge depuis sa source. Il n'y a pas d'activation à côté — installé veut dire servi, pour tout
le monde. Et il n'y a **jamais de mise à jour automatique** : rien ne bouge sans cette commande.

`install` est réservé aux **admins de la forge** : le service des catalogues vérifie que votre compte
l'est, puis joue le geste avec l'autorité de la machine. Déposer un catalogue, en revanche, n'est réservé à personne
— c'est un `git push` vers votre espace personnel sur la forge.

`install` **refuse** un catalogue que `verify` ne passe pas, et il refuse **avant** de toucher la
forge : rien n'est posé à moitié.

### Le vôtre, à partir de celui-ci

⚠ **Ce dépôt est reposé par le déploiement à chaque apply.** Ne l'éditez pas sur la forge : forkez.

```bash
git clone <forge>/<master>/web-demo && cd web-demo
sed -i 's/^name: web-demo/name: mon-metier/' catalogue.yaml
git remote set-url origin <forge>/<vous>/mon-metier && git push -u origin main
```

Puis demandez à un admin de l'installer. Si vous ne le voyez pas dans `list`, votre dépôt est
**privé** : LCARS ne poll que sa propre forge et ne voit que ce qui est visible. Repassez-le public.

Et si deux personnes déposent un catalogue portant le même `name`, la liste **refuse et nomme les
deux** plutôt que d'en choisir un : personne ne peut deviner lequel est le bon.

**Pour l'essayer sans rien installer**, une variable suffit et n'engage rien :

```bash
LCARS_CATALOGUE_ROOT=/opt/lcars/catalogues/web-demo
```

Elle apporte le catalogue entier — chaque arbre en dérive son chemin. C'est la grosse molette : un
catalogue, une variable. La déclaration ci-dessus est ce qui permet d'en faire tourner **plusieurs**.

Et c'est **tout** : il n'y a pas de seconde variable. Chaque chose que ce catalogue apporte se
résout par une **propriété**, jamais par un nom qu'il faudrait configurer — les rôles par leur
capacité (§6), la carte d'atelier par la face de son producteur (§5).

> ⚠ Ce guide a longtemps demandé ici une variable `LCARS_WORKSHOP_CARD=content`, avec un paragraphe
> expliquant pourquoi elle était inévitable. Elle n'existe nulle part dans le runtime : le rail
> d'atelier se résolvait autrefois par un nom configuré, ce réglage a été supprimé (« un seul
> réglage ne peut pas nommer N cartes »), et le texte est resté. Si vous écrivez un catalogue,
> c'est la leçon la plus rentable de cette page : **une consigne qui survit à ce qu'elle décrivait
> coûte plus cher que son absence** — elle fait poser un geste inutile et tait le vrai mécanisme.

Avant de démarrer quoi que ce soit — `lcars catalogue verify <nom>` depuis le conteneur, ou, depuis le
dépôt, sur un chemin quelconque :

```bash
mix lcars.catalogue.verify /chemin/vers/le/catalogue
```

Cette commande **rejoue les contrôles de catalogue que le démarrage exécute**, sans démarrer de
flotte. Ce sont, dans l'ordre, les étapes que son refus nomme (`x <étape>: <l'erreur>`) :

<!-- catalogue-verify-stages : la liste des étapes de runtime/lib/fleet/application/catalogue_verify.ex,
tenue égale à celle-ci par runtime/test/fleet/application/catalogue_verify_docs_test.exs -->
- `catalogue manifest` — le manifeste, `catalogue.yaml`. S'il est refusé, rien d'autre ne tourne ;
- `cap-profile image` — vos rôles, validés et gelés en image par-dessus ceux du système ;
- `sp-builder image` — leurs prompts, gelés de même. Si l'une des deux images est refusée, les
  étapes suivantes ne tournent pas ;
- `canon spawn-proof` — la preuve que chaque rôle peut être lancé, et qu'il reçoit le socle de
  posture sans qu'un fichier du catalogue le remplace ;
- `cards + structural roles` — les cartes (jury et son seuil, chaîne d'étapes, carte d'atelier,
  carte par défaut, borne doc) et les capacités à porteur unique du §6 ;
- `cards -> roles` — chaque rôle qu'une carte nomme existe, dans ce catalogue ou dans le système ;
- `business catalogue advice` — un avis, pas un refus : il prévient, dans le journal, quand aucun
  de vos rôles n'est un juge. Il ne refuse qu'un dossier de rôles illisible.
<!-- /catalogue-verify-stages -->

Elle rend `0` ou `1`.

C'est votre contrat de sortie. **Si elle passe, la flotte démarre dessus.** Lancez-la après chaque
modification : elle est instantanée et elle vous évite de découvrir une faute de frappe trois heures
plus tard, dans un pod.

## 4. Les quatre rôles — et les quatre que vous héritez

**Les vôtres**, dans ce catalogue :

| Rôle | Ce qu'il fait | Vit |
|---|---|---|
| `dev` | écrit le code | le temps d'un ticket |
| `writer` | rédige la documentation et les notes | le temps d'un ticket |
| `spec-reviewer` | relit la **demande**, avant qu'on code | le temps d'un verdict |
| `code-reviewer` | relit le **code livré** | le temps d'un verdict |

**Ceux du catalogue système**, que toute flotte porte et que vous n'écrivez pas :

| Rôle | Ce qu'il fait | Pourquoi il n'est pas à vous |
|---|---|---|
| `starfleet` | l'accueil : ouvre les projets, parle à l'humain | il doit exister **avant** tout dépôt — aucun projet ne peut le porter |
| `architect` | le délégué d'un projet : arbitre, rédige les tickets | le runtime le crée par dépôt ; aucune carte ne le nomme |
| `gatekeeper` | décide de la fusion et la scelle | **exactement un** par flotte, rien ne le sélectionne |
| `chief` | tranche un blocage épuisé ; la fusion s'exécute sous son compte | **exactement un**, atteint par escalade |

La règle qui les sépare des vôtres se teste seule : **est-ce qu'une carte le nomme ?** Un rôle qu'une
carte nomme est du métier — c'est un producteur, c'est un juge. Un rôle que le runtime va chercher
tout seul, pour tenir sa propre mécanique, est du système.

Ordre de lecture conseillé : **`dev.yaml` en entier** (il commente chaque clé une fois), puis les
trois autres — chacun ne commente que ce qui change chez lui.

Chaque rôle a deux fichiers, et la distinction compte :

- `cap_profile/cap-profiles/<rôle>.yaml` — ses **permissions** et son cycle de vie ;
- `sp_builder/sp_drafts/agent-<rôle>-base.md` — sa **compétence**, en français, adressée à lui.

`dev` et `writer` ont des permissions presque identiques. Ce qui en fait deux métiers, c'est le
second fichier.

## 5. Les cartes — deux au choix du projet, une atteinte par le ticket

**Un projet choisit entre DEUX cartes** :

| Carte | Étapes | Jury | Intégration continue | Pour |
|---|---|---|---|---|
| `quick-fix` | `dev` | aucun | ignorée | ce qu'on refait sans regret |
| `standard` | `spec-reviewer` → `dev` | `code-reviewer` | exigée | tout ce qui vit |

**Le niveau d'exigence est le contenu de ces colonnes**, pas un réglage du runtime. Un projet a une
carte (`pipeline_default` de son `.lcars.json`) : c'est celle que ses tickets suivent **par défaut**.
Changer le niveau de soin de tout le projet, c'est demander à l'accueil de changer cette carte.

L'architecte du projet peut aussi choisir une autre carte **pour un ticket**, au moment où il le
crée (`issue_create`, champ `card`) : n'importe quelle carte de ce catalogue, pourvu qu'elle soit de
la face où le ticket atterrit — une carte de production pour un ticket de code, une carte d'atelier
pour un ticket d'atelier. Deux bornes, posées par le code (`Fleet.Workflow.CardChoice`) :

- **le choix ne contourne pas le jury.** La protection de `main` exige autant d'approbations que le
  jury de la carte **du projet**. Un ticket `quick-fix` (aucun juge) sur un projet `standard` reste
  donc bloqué à la fusion : le choix par ticket sert à durcir un ticket, pas à l'alléger ;
- **seul l'architecte choisit.** Une ligne de choix écrite ou recopiée à la main sur la forge est
  ignorée : le ticket prend sa carte par défaut, et il le dit.

**La troisième carte ne se choisit pas** — elle s'atteint :

| Carte | Étapes | Jury | Intégration continue | Comment on l'atteint |
|---|---|---|---|---|
| `content` | `writer` (atelier) | aucun | ignorée | le **genre du ticket** (`destination/workshop`) |

Elle porte une étape en `face: workshop`, et c'est cette propriété qui fait d'elle le rail d'atelier
du catalogue — son nom n'a aucune importance. Le runtime **refuse** qu'un projet la déclare, et le
refus est mérité : un projet qui l'aurait déclarée aurait envoyé **tout** son travail de production
sur la branche d'atelier, sans jury, sans intégration continue, sans jamais atteindre `main`.

> ⚠ Ce tableau a longtemps compté « les trois cartes » sur une seule ligne, comme si un projet
> choisissait parmi elles — et le runtime le permettait, parce que le champ qui l'en empêche
> (`scope`) était à écrire à la main et avait été oublié ici. Il se DÉRIVE désormais de la face :
> il n'y a plus rien à penser à écrire, et un catalogue qui affirmerait le contraire est refusé au
> démarrage. Deuxième leçon rentable de cette page : **ce qu'un auteur doit penser à écrire finit
> par manquer** — quand la propriété existe déjà, c'est elle qui doit décider.

Comparez `quick-fix` et `standard` : quatre lignes changent, et rien d'autre.

### Concevoir une carte : les règles

Le démarrage (et `verify`) **refuse** une carte qui enfreint l'une des six premières, en la
nommant :

1. **Chaque rôle nommé existe** — dans votre catalogue ou dans le système, jamais dans un catalogue
   voisin. Une faute de frappe bloquerait le ticket au moment de le distribuer : elle est refusée
   avant.
2. **Le jury ne contient que des juges.** Un rôle qui produit n'y a pas sa place.
3. **Le producteur ne siège pas au jury de sa propre carte.** Son approbation compterait pour la
   fusion, et rien en aval ne saurait la distinguer d'une vraie relecture.
4. **Les étapes forment une chaîne** : une seule étape de départ, pas de cycle, pas d'étape
   inatteignable, et pas d'embranchement — le moteur avance d'un successeur à la fois.
5. **Une seule carte d'atelier par catalogue, et elle ne porte pas `scope: project`.** Elle
   s'atteint par le genre du ticket (ci-dessus) ; un projet qui la déclarerait est refusé, lui, au
   moment où il la déclare.
6. **Une carte qui a un jury déclare son seuil, à `important` ou plus strict.** C'est
   `verdict_policy.block_at` : un constat du juge au moins aussi sévère refuse la fusion, même quand
   ce juge l'approuve (la proposition part en arbitrage). `minor` durcit ; `critical`, ou aucune
   politique, est refusé — le plancher est celui de la flotte, pas un réglage du catalogue. Une
   carte sans jury n'a pas de seuil à tenir.

Et une règle que rien ne vérifie, parce que c'est une règle de conception :

7. **Une carte, un producteur.** Un ticket a une branche et une seule proposition de fusion — le
   moteur refuse de choisir entre deux propositions ouvertes pour le même ticket. Les étapes avant
   le producteur jugent la demande, le jury juge ce qu'il a livré. Toutes les cartes livrées
   suivent cette forme ; deux producteurs sur une carte ne sont pas refusés, mais c'est un chemin
   que personne n'a éprouvé.

## 6. Les capacités — celle qui est à vous, et les quatre qui ne le sont pas

Le runtime ne connaît aucun nom de rôle. Quand il a besoin de savoir qui produit ou qui décide, il
cherche le rôle qui **déclare la capacité** correspondante. Il y en a cinq, et elles se répartissent
exactement comme les rôles :

| Capacité | Répond à | À qui |
|---|---|---|
| `producer` | qui fabrique le livrable | **à vous** — au moins un, plusieurs est normal, les cartes choisissent |
| `onboarder` | qui peut accueillir un projet | système |
| `project_delegate` | qui arbitre pour un projet | système, **exactement un** |
| `exception_judge` | qui décide de la fusion | système, **exactement un** |
| `conflict_resolver` | qui tranche un blocage épuisé, et exécute la fusion | système, **exactement un** |

**`producer` est la seule capacité qu'une carte sélectionne. C'est ce qui en fait la seule qui vous
appartienne.** Les quatre autres, le runtime les résout tout seul, à l'échelle de la flotte, et
chacune doit avoir **exactement un** porteur.

Rien ne vous les interdit *par principe*. Ce qui est refusé, c'est le **résultat** : si votre
`code-reviewer` déclare `exception_judge`, le `gatekeeper` du système la déclare aussi, et plus
personne ne sait qui signe. Le démarrage s'arrête, et il nomme les deux :

```
Fleet.Project.Roles: 2 catalogue roles declare the gatekeeper capability
(:exception_judge): ["code-reviewer", "gatekeeper"] — this one is unique BY DESIGN
```

Même chose pour `role_index`, qui est l'emplacement du rôle dans l'identifiant de session : son
dernier chiffre hexadécimal (`<R>`, `Fleet.Spawner.SessionId`). Deux rôles sur un même emplacement
ne se distinguent plus dans cet identifiant, et le démarrage le refuse :

```
CapProfile.Image: <catalogue>: role_index 0 claimed by starfleet, vitrine — a slot is a kill class,
and two roles sharing one make `pkill` reach both. This is checked PER CATALOGUE (its own profiles
over the system's), …
```

> ⚠ Le message dit « a slot is a kill class » : c'est le texte du runtime, et il ne dit pas ce que
> fait le code. L'emplacement n'est **pas** la classe de kill. La classe de kill est le **premier**
> chiffre de l'identifiant — le `1` de `1badcafe` —, et le runtime la dérive à part
> (`Fleet.CapProfile.kill_class/1`) : `0` pour `role_index: 0` et les sièges de la flotte, puis selon
> la portée et la mission du rôle. Deux champs distincts ; ce guide décrit le comportement, le
> message relève d'un ticket du runtime.

### Choisir un `role_index`

Il en existe **seize, de 0 à 15, par catalogue** — vos rôles par-dessus ceux du catalogue système.
Ce n'est pas un réglage : c'est la largeur du champ `<R>` dans l'identifiant de session.

L'unicité est vérifiée **catalogue par catalogue** (`Fleet.CapProfile.Image`) : chaque catalogue
installé est publié en une image à lui, faite de ses rôles et de ceux du système, et c'est dans
cette image que deux rôles ne peuvent pas partager un emplacement. Le catalogue système en occupe
quelques-uns, et ceux-là comptent pour vous. Ceux d'un catalogue **voisin** — celui de LCARS
compris — ne comptent pas : ce catalogue-ci prend `3` à `6`, que le catalogue de LCARS prend
aussi, et les deux passent. **Ne recopiez pas ici la liste de ce qui est pris** — elle sera fausse
le jour où un rôle bouge. Posez un numéro, démarrez, et lisez le refus : il **nomme les deux rôles
et le slot**, ce qui est plus fiable qu'une liste dans un guide.

Deux conséquences pratiques :

- un rôle de plus dans votre catalogue, c'est un slot de moins **dans votre catalogue**, et dans
  lui seul. Ce que le système occupe reste pris : une très grosse équipe se heurte à cette limite,
  pas aux catalogues voisins ;
- `role_index: 0` n'est pas un numéro comme les autres : il **signifie** « niveau flotte, jamais
  moissonné » (classe de kill `0`). C'est le seul endroit où un chiffre de votre catalogue a un sens
  fixé par le code.

La nuance a un usage, et c'est la porte de sortie si vous voulez vraiment votre propre signataire :
vous ne l'**ajoutez** pas, vous **remplacez** le sien. Un fichier nommé `gatekeeper.yaml` dans
votre catalogue prend la place de celui du système — un seul porteur, un seul emplacement, ça
passe. Le nom est le contrat ; le fichier système n'est qu'un défaut. Voyez §8.

**Vos juges n'ont besoin d'aucune capacité.** Regardez `code-reviewer.yaml` : il n'en déclare pas.
Ce sont les cartes qui le nomment, dans leur liste `jury`. Une capacité sert à répondre à une
question que le RUNTIME se pose ; en déclarer une décorative n'ajoute que des façons de casser le
démarrage.

**La bonne nouvelle du modèle : renommer un rôle ne casse rien.** `dev` peut devenir `frontend` tant
que `producer` reste déclaré. Il faut renommer aussi son fichier de prompt et les cartes qui
l'appellent — `verify` vous dira si vous en avez oublié.

## 7. Les gestes courants

**Ajouter un juge sur une carte** — un nom dans `jury`. Le rôle doit exister ; le démarrage vérifie.
Une carte qui n'avait pas de jury doit alors déclarer son seuil (règle 6 du §5) :

```yaml
jury: [code-reviewer, securite]
verdict_policy:
  block_at: important
```

**Durcir un projet** — changez la carte que ses tickets prennent, pas le runtime.

**Renommer un rôle** — trois endroits : `metadata.name`, le nom du fichier de prompt
(`agent-<nom>-base.md`), et les cartes qui le nomment. Puis `verify`. Et, hors du catalogue, le
nouveau compte forge du rôle à enrôler (§2 ter, §9).

**Ajouter un mode opératoire** — deux fichiers, aucun code :
`cap_profile/cap-profiles/modop/<nom>/profile.yaml` (contenant `{}`) et
`cap_profile/modop-bundles/<nom>/sp.md` (le texte). Puis listez-le dans le `modop_set.optional`
d'un rôle, et demandez-le par étape dans une carte (`modops: [<nom>]`).

**Changer le modèle ou l'effort d'un rôle** — `invocation.model` et `invocation.effort`. Ce sont les
deux premières manettes à bouger si le coût ou la qualité ne conviennent pas.

**Retirer une étape** — supprimez-la des `steps` et retirez-la des `needs` de ses successeurs. Le
rôle reste dans le catalogue, simplement plus personne ne l'appelle. Rien à supprimer par ailleurs.

## 7 bis. Modern Web Guidance — une skill qu'on n'a pas écrite

`dev` et `code-reviewer` déclarent une skill, `modern-web-guidance` (`knowledge.skills`) : les
bonnes pratiques actuelles du web — HTML, CSS, JS côté client —, maintenues par les équipes Chrome,
Edge, Firefox et MDN. `dev` cherche le guide avant d'écrire ; `code-reviewer` relit le diff contre
les mêmes guides. Dans le pod, elle s'appelle `lcars-catalogue:modern-web-guidance`.

### Comment elle est installée

**Telle quelle, épinglée, hors ligne.** On ne réinvente pas la roue, et un pod ne tire jamais le
paquet du registre.

- `skills/modern-web-guidance/` est le `package/skills/modern-web-guidance/` de l'archive npm
  `modern-web-guidance` **1.0.0**, à l'octet. Trois fichiers s'y ajoutent : le `LICENSE` et le
  `THIRD_PARTY_NOTICES` de `package/`, et un `.go7-exempt` vide (le hook d'en-têtes du dépôt ne
  réécrit ni ne refuse le vendor). Son `SKILL.md` porte les modifications listées ci-dessous, et
  aucune autre.
- `vendor/modern-web-guidance/` porte ce que la copie reproduit : l'archive elle-même
  (`modern-web-guidance-1.0.0.tgz`), son épingle (`pin` : le sha1 et l'intégrité sha512 du champ
  `dist` du registre), les modifications du `SKILL.md` (`SKILL.md.diff`) et l'outil qui tient le
  tout, `vendor.sh`.
- `vendor.sh verify` refuse une archive qui ne porte pas l'épingle, et une copie qui n'est pas
  l'archive — un octet, un fichier en plus ou en moins, un bit d'exécution, un lien, ou une
  modification du `SKILL.md` que le `.diff` ne déclare pas. La CI le joue
  (`runtime/test/crosscutting/web_demo_modern_web_guidance.bats`) : une copie altérée ne passe pas.
- **Le binaire tourne par `node`, sans réseau.** Il n'a aucune dépendance, et ses guides sont dans
  le dossier. Le `node` est celui des pods, `/usr/bin/node`, posé par le paquet `nodejs` du
  déploiement (`deploy/modules.d/10-packages.sh`, dont la sonde exige node ≥ 22, l'`engines` du
  paquet). Le `node` épinglé sous `/opt` n'est pas visible dans un pod.
- **La télémétrie est coupée sur chaque appel, jamais sur le pod.** Active par défaut, elle
  enverrait à Google (`play.googleapis.com`) le texte de chaque recherche. Chaque appel du
  `SKILL.md` commence donc par `DISABLE_TELEMETRY=1`. Le pod, lui, n'en porte pas : Claude Code lit
  la même variable, et la couper sur le pod couperait aussi la sienne.
- Le paquet porte une seconde skill, `chrome-extensions`, qui n'est pas reprise.

Poids : la copie fait 16,5 Mo, l'archive 8,8 Mo. L'archive reste là parce qu'elle est la preuve :
sans elle, « la copie est le vendor » serait une affirmation, pas une vérification.

### Les modifications du `SKILL.md`, ligne à ligne

Les numéros sont ceux du `SKILL.md` de l'archive. Le chemin du binaire passe par
`LCARS_SKILLS_PLUGIN_DIR`, que les deux lanceurs de pods posent sur le plugin où la skill est montée.

| Ligne | Avant | Après | Pourquoi |
|---|---|---|---|
| après 7 | — | un commentaire `<!-- LCARS: modified from modern-web-guidance 1.0.0 … -->` | Apache-2.0 §4(b) : un fichier modifié le dit |
| 17 | « Run … directly with `npx` » | « Run … with `node`, from the binary installed with this skill » | `npx` tirerait le paquet du registre |
| 23 | `npx -y modern-web-guidance@latest search …` | `DISABLE_TELEMETRY=1 node "$LCARS_SKILLS_PLUGIN_DIR/skills/modern-web-guidance/modern-web.mjs" search …` | le binaire installé, et la télémétrie coupée sur l'appel |
| 36 | `npx -y modern-web-guidance@latest retrieve "<id>"` | la même forme, `retrieve "<id>"` | idem |
| 63 | `npx -y modern-web-guidance@latest legacy-scan <path> --json` | la même forme, `legacy-scan <path> --json` | idem, pour « Alternative flow » ; `legacy-scan` reste tel que le vendor le livre |
| 72 | `## Using npx / pnpx` | `## Running the installed binary` | la section ne parle plus de `npx` |
| 74 | préférer `pnpx`, mettre `npx -y modern-web-guidance@latest *` en liste blanche | lancer par `node`, jamais par `npx`/`pnpx` ; la liste blanche est la commande installée | la liste blanche doit nommer ce qui tourne vraiment |
| 75 | demander l'accès réseau avant le premier appel | aucun accès réseau à demander | il n'en a pas besoin, et le pod n'en donne pas |
| 76 | hors ligne, réessayer par `npx --offline` | garder `DISABLE_TELEMETRY=1` sur chaque appel, et pourquoi | sans la raison, un agent « simplifierait » le préfixe |

### Changer de version

1. Téléchargez la nouvelle archive dans `vendor/modern-web-guidance/`, et retirez l'ancienne :
   `curl -fsSLO https://registry.npmjs.org/modern-web-guidance/-/modern-web-guidance-<v>.tgz`.
2. **La nouvelle épingle** : dans `pin`, `VERSION`, `TARBALL`, `ARCHIVE`, puis `SHA1` et
   `INTEGRITY`, recopiés du registre (`curl -s https://registry.npmjs.org/modern-web-guidance/<v> | jq .dist`),
   jamais calculés sur le fichier que vous venez de télécharger.
3. `vendor/modern-web-guidance/vendor.sh install vendor/modern-web-guidance/modern-web-guidance-<v>.tgz`
   pose la copie et rejoue les modifications. S'il dit qu'elles ne s'appliquent plus, la copie est
   posée telle que le vendor la livre : **mettez à jour les lignes modifiées du `SKILL.md`** à la
   main — les mêmes, pour les mêmes raisons —, puis
   `vendor.sh edits > vendor/modern-web-guidance/SKILL.md.diff`.
4. Si l'appel `search` du `SKILL.md` porte un `--skill-version`, il doit valoir le
   `skill-version.txt` de la nouvelle copie. Mettez à jour le tableau ci-dessus, et la version
   épinglée dans le témoin.
5. `vendor.sh verify`, puis la CI.

### La licence

Le contenu de `skills/modern-web-guidance/` est sous **licence Apache-2.0** (le `license` du
paquet ; le code porte « Copyright 2026 Google LLC »), pas sous celle de ce dépôt. Son `LICENSE` et
son `THIRD_PARTY_NOTICES` voyagent avec lui, à l'octet, et le `SKILL.md` modifié le dit en tête. Le
README du paquet précise qu'une partie de la documentation dérive de MDN Web Docs et des
spécifications du W3C, du WHATWG et de l'IETF.

## 8. Ce qui n'est PAS à vous

Quatre choses restent au runtime et ne se remplacent pas :

- les **schémas** — les contrats contre lesquels votre catalogue est validé ;
- la **base de sécurité** — les planchers qu'un catalogue ne peut pas abaisser ;
- le **catalogue système** — les quatre rôles de la mécanique (§4) et les modes opératoires qu'ils
  déclarent ;
- le **socle de posture** — ce que tout prompt reçoit, quel que soit son catalogue : les blocs
  `core/evidence` (tout rôle), `core/judge-verdict` (tout rôle qui juge) et `core/producer-output`
  (tout rôle de capacité `producer`), et le mode opératoire `adresser-un-agent` (tout rôle). Le
  catalogue système le déclare (`sp_builder/socle.yaml`).

Même règle pour les quatre : *ce qu'un opérateur ne doit pas pouvoir remplacer est un contrat, et un
contrat qu'on peut remplacer ne contraint rien.*

Le catalogue système n'a **pas de variable** : il est embarqué, comme les schémas. Vous apportez
votre métier ; vous ne choisissez pas votre mécanique. C'est aussi ce qui rend vérifiable la phrase
« ce catalogue est complet » — le système est présent et intact, le vôtre est conforme, et les deux
questions se posent séparément.

**« Ne se remplacent pas » parle des FICHIERS.** Vous ne pouvez pas éditer le catalogue système :
il part avec le conteneur, personne n'y touche, et c'est ce qui fait qu'il contraint. Mais ce que le
runtime **lit** n'est pas un dossier, c'est un chemin de recherche : le vôtre d'abord, le sien
ensuite. Un nom porté des deux côtés n'est donc pas un conflit — c'est une **surcharge**, et c'est
le vôtre qui gagne.

C'est un mécanisme, pas une permission spéciale : le même qu'un `.htaccess` à côté de la conf
d'Apache, ou qu'un thème enfant WordPress. Il gagne en existant au même chemin relatif. Rien n'est
écrit sur le disque du système, rien n'est effacé — la résolution se fait à la lecture, et si vous
retirez votre fichier, le sien réapparaît intact.

**Le socle de posture est l'exception, et elle est voulue.** Ses éléments ne sont pas sur le chemin
de recherche : le runtime les lit dans le système, et nulle part ailleurs. Un fichier de votre
catalogue au même chemin qu'eux (`sp_builder/sp_blocks/core/evidence.md`,
`cap_profile/modop-bundles/adresser-un-agent/sp.md`…) n'est pas une surcharge : `verify` et le
démarrage refusent le catalogue, et le message nomme le catalogue, le rôle et l'élément. Retirer le
socle à un rôle est refusé de même : nommer `adresser-un-agent` dans un `incompatible:`, ou livrer un
`sp_template.eex` qui ne rend plus `@modop_fragments` (c'est par là que le mode opératoire du socle
entre dans le prompt).

Vous n'avez rien à déclarer pour le recevoir. Vos quatre prompts sont écrits à la main et ne nomment
aucun bloc, vos rôles ont `modop_set.default: []` : la composition de chaque prompt ajoute ce qui
revient au rôle et qu'il ne porte pas — entre l'en-tête du gabarit et votre prompt pour un bloc,
parmi les modes opératoires actifs pour `adresser-un-agent`. Qui juge et qui produit se lit sur vos
profils (`brief_kind: judge`, la capacité `producer`) et sur vos cartes, jamais sur le nom d'un rôle.
Vous ajoutez par-dessus ce que vous voulez ; le socle, lui, ne descend pas.

Ce que ça vous ouvre : reprendre un prompt de la mécanique et le réécrire — dans votre langue, à
votre ton — sans toucher à un octet du runtime. Ce que ça vous coûte : un nom recopié par erreur
prend silencieusement la place du sien. Un nom doit vouloir dire une seule chose.

Dans l'autre sens, l'héritage est généreux : les modes opératoires du système sont **visibles depuis
votre catalogue** sans que vous ayez à les recopier. Vous ajoutez les vôtres à côté.

De la même façon, une carte gouverne le **jugement** — combien de relecteurs, quelle exigence — mais
jamais le **plancher mécanique** : identité de l'auteur, absence de secrets, la branche descend bien
de sa base. `jury: []` ne désactive rien de tout ça.

**Une consigne n'est pas une barrière.** `git_ops_denied: [push]` interdit à l'outil de l'agent les
commandes qui commencent par `git push`. C'est une consigne : `git -C . push`, un script ou
n'importe quel client HTTP font la même opération sans commencer par ces mots. Ce qui empêche
réellement un pod d'écrire sur la forge, c'est que son bac à sable ne lui donne **aucun
identifiant** ; et un rôle sans clé `network` n'atteint que les hôtes du fournisseur du modèle. Un
rôle en `network: open` atteint tout hôte, forge comprise : pour lui, l'absence d'identifiant est la
seule barrière. Gardez `git_ops_denied` — il dit la règle à l'agent —, mais ne donnez jamais un
jeton de forge à un pod en comptant sur lui, et ne montez jamais dans un pod (`mounts:`) un chemin
hors de votre projet dont vous ignorez le contenu — une socket de `/run/lcars/`, un répertoire
personnel : c'est par là qu'un identifiant entrerait, même en lecture seule.

## 9. Les limites, aujourd'hui

Deux, nommées plutôt que découvertes.

**~~Le socle des prompts est recopié dans chaque rôle.~~** ✅ **Levée.** C'était la limite la plus
coûteuse du lot, et sa forme exacte vaut d'être dite parce qu'elle explique le mécanisme.

Mesuré sur les quatre prompts de ce catalogue (432 lignes) : **27 lignes de fond sont partagées, par
DEUX ou TROIS d'entre eux — aucune par les quatre.** Le sanctuaire est dans trois, l'armement du
réveil dans deux (les juges ne vivent pas assez longtemps pour être réveillés), le contrat de
livrable dans deux (seuls les producteurs rendent du code).

C'est pour ça que `sp-map.yaml` est une **liste par rôle** et pas un préambule global : la
duplication n'a jamais eu la forme d'un socle unique recopié quatre fois, elle a la forme de
plusieurs blocs partagés par des sous-ensembles différents. La carte des blocs épouse cette forme —
chaque rôle nomme les siens.

Et modifier l'une de ces 27 lignes dans un seul prompt ne déclenchait rien.

Le composeur ne sert plus seulement au catalogue de LCARS :

```bash
mix lcars.sp.gen --catalogue /chemin/vers/mon-catalogue
```

Il lit `sp_builder/sp_blocks/sp-map.yaml` (rôle → liste ordonnée de blocs) et écrit les
`agent-<rôle>-base.md`. Et les sept blocs `core/` sont **livrés par le système** : vous ne les
recopiez pas, vous les héritez. Quatre décrivent le contrat du runtime avec son pod
(`pod-sanctuary`, `runtime-contract`, `wake-longlived`, `judge-code-input`) : pour en réécrire un,
posez un fichier du même nom relatif dans votre catalogue ; le vôtre gagne, sans qu'un octet du
système bouge. Les trois autres (`evidence`, `judge-verdict`, `producer-output`) sont le **socle**
(§8) : ils ne se réécrivent pas, et le composeur refuse un fichier du vôtre à leur chemin. Les
lister dans `sp-map.yaml` choisit leur place dans le prompt généré ; ne pas les lister ne les retire
pas.

Ce catalogue-ci reste écrit à la main, et c'est légitime : **un catalogue sans `sp_blocks/` du tout
est valide**, `verify` le dit, et ses rôles reçoivent quand même le socle (§8). Le composeur est un
outil, pas une obligation — mais il est là le jour où quatre copies deviennent huit.

**Passer un rôle du prompt à la main aux blocs, concrètement** — et il y a une marche, que l'outil
vous met sous le nez plutôt que de vous l'écraser :

```bash
# 1. les blocs qui vous appartiennent (core/ vient du système, ne le recopiez pas)
mkdir -p sp_builder/sp_blocks/role
$EDITOR sp_builder/sp_blocks/role/dev.md
cat > sp_builder/sp_blocks/sp-map.yaml <<'MAP'
dev:
  - core/runtime-contract
  - core/producer-output
  - role/dev
MAP

# 2. RETIRER le prompt écrit à la main de ce rôle — sinon l'outil REFUSE, pour ne pas l'écraser
rm sp_builder/sp_drafts/agent-dev-base.md

# 3. composer
mix lcars.sp.gen --catalogue "$PWD"
```

Le `agent-dev-base.md` régénéré porte les deux blocs du **système** puis le vôtre, dans l'ordre de
la liste. Vous n'avez écrit que la partie qui est de vous.

L'audit refuse les trois désaccords : un rôle sans entrée **ni** prompt, une entrée pour un rôle que
le catalogue ne porte pas, et une entrée **plus** un prompt écrit à la main — le refus de l'étape 2,
et c'est la seule chose destructrice que cet outil pourrait faire.

**Les comptes forge de vos rôles se dérivent, mais il faut le demander.** Vos rôles ont besoin d'un
compte et d'un jeton sur la forge, sinon rien ne s'ouvre ni ne se rend à leur nom (§2 ter). Les comptes se lisent
depuis votre catalogue, pour la recette forge :

```bash
deploy/lib/enroll-catalogue.sh --catalogue /chemin/vers/mon-catalogue --tofu-dir <recette-forge>
```

Le script écrit les entrées de la recette forge (`roles.auto.tfvars.json`). Les jetons, eux, n'ont
pas de liste à poser : le minteur unit les rôles de la release et ceux de chaque catalogue installé,
au démarrage du conteneur ou, sur un poste, à chaque `deploy/workstation up`.
Vous pouvez aussi lire la liste seule :

```bash
mix lcars.catalogue.roles /chemin/vers/mon-catalogue
```

Ce que le script **n'écrit pas** : la recette elle-même. Ce qu'un compte a le droit d'être — créer
une organisation, poser un hook serveur, les équipes — appartient au runtime. Votre catalogue nomme
ses gens ; il ne décide pas de ce qu'être l'un d'eux permet.

**Le catalogue de référence part quand même avec le conteneur.** Ce qui est **livré** et ce qui est
**lu** sont deux questions distinctes : les deux catalogues coexistent dans l'image, et c'est la
déclaration d'activité (§3) qui tranche — ou `LCARS_CATALOGUE_ROOT` si vous n'en faites tourner
qu'un. Retirer la ligne `fleet` de la déclaration cesse de l'utiliser sans rien supprimer.

Vérifiez la ligne `Catalogue: verified (root=…)` dans les journaux de démarrage, et
`lcars catalogue list` à tout moment — elle dit ce qui tourne, dans l'ordre.

## 10. Où sont les fichiers

```
catalogue.yaml                              le manifeste (version de contrat)
cap_profile/cap-profiles/             vos quatre rôles
cap_profile/cap-profiles/modop/       les modes opératoires (déclaration)
cap_profile/modop-bundles/            les modes opératoires (le texte)
cap_profile/subagent-templates/       les sous-agents
cap_profile/config/                   le gabarit de criticité d'un projet
sp_builder/sp_drafts/                       vos prompts, un par rôle, + les protocoles
sp_builder/sp_blocks/                       (facultatif) les blocs, si vous composez — cf. §9
sp_builder/templates/                       les deux gabarits qui assemblent tout prompt
workflow/workflow_maps/               les trois cartes
workflow/brief_templates/                   ce qu'on remet aux agents et aux juges
project_template/{main,workshop,ops}        le squelette d'un projet accueilli
skills/                               les procédures montées à la demande (une ici, cf. §7 bis)
vendor/                               ce qu'une skill vendorisée reproduit : archive, épingle, outil
```

Et ce qui n'est **pas** ici, parce que ce n'est pas à vous — les quatre rôles de la mécanique, leurs
prompts et les modes opératoires qu'ils déclarent vivent dans le catalogue système, livré avec le
runtime. Vous les lisez si vous voulez comprendre ; vous ne les éditez pas.
