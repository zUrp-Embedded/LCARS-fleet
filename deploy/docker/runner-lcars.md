<!-- Date: 2026-10-19 · Statut: procédure, hors installeur · Référencé par: README.md, deploy/docker/runner-compose.yml, .gitea/workflows/ci.yml -->

# Le runner de la CI de LCARS

Le troisième runner d'une forge LCARS (arbitrage du capitaine, 2026-10-19) :

| Runner | Posé par | Sert | Particularité |
|---|---|---|---|
| `lcars-runner` | l'installeur | la CI du code de **tous** les projets (`shell`, `ubuntu-latest`, `dood`) | ne lève aucune protection des jobs |
| `lcars-runner-images` | à la main ([runner-images.md](runner-images.md)) | les builds longs, à la demande (`images`) : images buildroot, et tout build lourd | un job à la fois, cœurs bornés, caches de build |
| `lcars-runner-lcars` | à la main (ici) | la CI de LCARS **seule** (`lcars-ci`), enregistré sur son dépôt | jobs en `privileged` dans son daemon rootless, pour bwrap et `unshare -Ur` |

La CI de LCARS (`.gitea/workflows/ci.yml`) teste des bacs à sable : ses suites montent des espaces de
noms (`unshare -Ur`) et font tourner les gestes Git sous `bwrap --disable-userns`. Dans un conteneur
docker par défaut, les deux sont refusés : le seccomp de docker interdit `unshare(CLONE_NEWUSER)` à un
compte sans capacité, et `/proc/sys` est en lecture seule — bwrap ne peut pas y écrire la borne
d'espaces de noms que `--disable-userns` pose (« cannot open /proc/sys/user/max_user_namespaces:
Read-only file system »).

**Un workflow ne peut pas lever ces protections** : le runner retire les `--security-opt` du
`container.options` d'un job (« not allowed when privileged mode is disabled »). Seule **la config du
runner** les lève, et elle vaut pour **chaque job qu'il sert**. Le runner du code (`lcars-runner`) sert
tous les projets de la forge — du code d'agents, des amonts GitHub : il ne lève rien.

**Et la config ne peut pas le faire par options** : `--security-opt systempaths=unconfined` dans
`container.options` n'atteint pas le job. Le runner (gitea/runner 5.2.1) fusionne les options parsées
dans la config du conteneur en sautant les valeurs vides (`mergo.WithOverride`), et `systempaths=
unconfined` n'est que deux listes vides (`MaskedPaths`, `ReadonlyPaths`) : docker remet son masque. Seul
`container.privileged: true` le lève (`--job-privileged`), et il lève aussi le seccomp.

D'où ce runner à part, **enregistré sur le seul dépôt de LCARS**. La forge ne lui donne que les jobs de
ce dépôt : un autre projet qui écrirait `runs-on: lcars-ci` attendrait en file, il ne tournerait pas ici.
Un label ne cloisonne rien ; la portée d'enregistrement, si.

## Ce qu'il lève, et ce qu'il garde

- Il met les jobs de LCARS, et eux seuls, en `privileged` **dans le daemon embarqué** du runner : ni
  seccomp, ni masque de `/proc`, toutes les capacités et les périphériques **de ce daemon**. Ce daemon
  tourne sans root (variante dind rootless) : un job reste root d'un espace de noms dont l'hôte voit un
  compte ordinaire, ses capacités ne valent que dans cet espace, et le socket docker de l'hôte n'est
  monté nulle part. Les gates tournent sous `su ci`, sans capacité.
- `privileged` n'est pas un choix de confort : c'est le seul réglage de la config qui atteint le job
  (ci-dessus). Le portée d'enregistrement le borne au dépôt de LCARS — `forge-runner.sh` refuse
  `--job-privileged` sans `--repo`.
- ⚠ Mesuré le 2026-10-19 **à côté** du runner — un `docker run` direct dans son daemon, avec les deux
  `--security-opt` — et pas par un job : la mesure passait, la CI non. Le premier job réel qui a joué
  bwrap (run 2687 de `fleet/lcars-fleet`, 2026-10-23) a gardé `/proc/sys` en lecture seule, 99 tests
  rouges. Mesuré ce jour-là dans le même daemon, sous un compte ordinaire comme `su ci` : avec les deux
  options, `unshare -Ur` et `bwrap --disable-userns` passent ; avec `seccomp=unconfined` seul, l'erreur
  exacte de la CI ; en `privileged` seul, ils passent. **La preuve du runner est un run vert de la CI**,
  pas une sonde.

Ses jobs reçoivent les mêmes caches que ceux du runner du code, dans son propre daemon
([runner-caches.md](runner-caches.md)), et, comme les jobs de chaque runner, un init en PID 1 sous un
plafond de tâches ([runner-processus.md](runner-processus.md) : pourquoi, et comment le vérifier).

## Le poser

Sur la machine de la forge, depuis le clone de LCARS, en root (le jeton admin de la forge n'est lisible
que par root) :

```bash
BASE=lcars          # la base des projets compose : <base>-forge, <base>-runner
PORT=10010          # le port publié de la forge sur cette machine
REPO=fleet/lcars-fleet   # le dépôt de LCARS sur cette forge : <owner>/<nom> (beta : fleet/lcars-fleet)
# l'adresse de la forge vue d'un job : celle que porte déjà le runner du code
JOB_URL="$(docker inspect "$BASE-runner-act-1" --format '{{range .Config.Env}}{{println .}}{{end}}' \
           | sed -n 's/^GITEA_INSTANCE_URL=//p')"

sudo deploy/docker/forge-runner.sh \
  --forge-api "http://127.0.0.1:$PORT/api/v1" \
  --admin-token-file /opt/lcars/var/tokens/forge-master.token \
  --instance-url "$JOB_URL" \
  --network "$BASE-forge_default" \
  --project "$BASE-runner-lcars" \
  --name lcars-runner-lcars \
  --repo "$REPO" \
  --labels lcars-ci:docker://ubuntu:26.04 \
  --job-privileged \
  --cpus 6 \
  --capacity 2
```

- `--repo` : le jeton d'enregistrement se minte sur le dépôt, et la preuve d'enregistrement se lit dans
  la liste des runners **du dépôt**. La sortie finit sur
  `runner opérationnel — labels servis : lcars-ci:… — jobs du seul dépôt fleet/lcars-fleet`.
- `--capacity 2` : deux jobs tournent à la fois (décision du capitaine, 2026-11-23). La sonde de
  pertinence qu'un juge lance (`probe-test-relevance.yml`, quelques minutes) ne doit pas attendre la fin
  d'une CI complète (35 à 45 min) : en capacité 1, l'appel du juge expirait avant son tour, et le verdict
  partait sans mesure (runs 5951 et 5959). Le prix : deux CI simultanées se partagent les 6 cœurs, chacune
  plus lente, et prennent ~3 Go chacune. `--cpus` : en laisser au reste de la machine (les pods, la CI du
  code).
- Le label nomme `ubuntu:26.04`, l'image que le job déclare (`container:`) : elle est tirée et semée
  dans le daemon du runner à la pose.

Sans ce runner, un job de la CI de LCARS reste dans la file, sans erreur, jusqu'à ce que la forge
l'abandonne (24 h). Vérifier qu'il est en ligne : *Dépôt → Paramètres → Actions → Runners*.

## Le reconfigurer

L'installeur ne le suit pas (il compte le runner du code par son nom). Quand la config des jobs change
(`runner-compose.yml`), rejouer **la même commande, `--job-privileged` compris, avec `--reconfigure`** :
la config se pose entière — sans `--job-privileged`, le runner reviendrait sans privilège, et chaque job
de la CI rougirait de ses cas bwrap et `unshare -Ur`.

⚠ Sans `--reconfigure`, la commande repose le runner à neuf (`down -v`) : un nouvel enregistrement, et
les caches vidés.

## Le retirer

```bash
sudo env LCARS_RUNNER_NETWORK="$BASE-forge_default" LCARS_RUNNER_MEMORY=1 docker compose \
  --env-file deploy/installer-constants.env \
  -f deploy/docker/runner-compose.yml -f deploy/docker/runner-network.yml \
  -p "$BASE-runner-lcars" down -v
```

`LCARS_RUNNER_MEMORY` : le compose exige le plafond de mémoire du runner ([runner-processus.md](runner-processus.md)) ;
`down` ne s'en sert pas, une valeur quelconque suffit.

puis retirer son enregistrement, hors ligne, dans *Dépôt → Paramètres → Actions → Runners*. À faire
**avant** de retirer la forge ou un banc : il tient le réseau de la forge, et ni l'un ni l'autre ne le
connaît.
