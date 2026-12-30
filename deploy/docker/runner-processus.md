# Les processus des jobs : init en PID 1, plafonds de tâches et de mémoire par runner

**Date** : 2026-11-21
**Dernière révision** : 2026-12-02
**Statut** : actif — ce que chaque runner garantit aux processus de ses jobs, et comment le vérifier sur un runner en service
**Référencé par** : `deploy/docker/runner-compose.yml`, `deploy/docker/runner-lcars.md`, `deploy/docker/runner-images.md`, `deploy/README.md`

Les trois runners d'une forge LCARS (`lcars-runner`, `lcars-runner-images`, `lcars-runner-lcars` :
[runner-lcars.md](runner-lcars.md)) sortent du même `runner-compose.yml`. Il leur pose, sans réglage
par runner :

- **un init en PID 1 de chaque conteneur de job** : `--init` en tête de `container.options`. Les
  options propres à un runner (`forge-runner.sh --job-options`) s'ajoutent après, elles ne le
  retirent pas ;
- **un plafond de tâches par runner** : `pids_limit` du service `act`. Il compte les processus et les
  threads du runner entier : son daemon embarqué et tous ses conteneurs de job. La valeur et son
  calcul sont commentés dans le compose ;
- **un plafond de mémoire par runner, swap compris** : `mem_limit` et `memswap_limit` du service `act`,
  à la même valeur (le runner ne swappe pas). Comme pour les tâches, il compte le runner entier. La
  valeur n'est pas écrite dans le compose : `forge-runner.sh` la calcule à chaque pose sur la mémoire de
  la machine du daemon (3/8), et le compose refuse de se rendre sans elle. Le calcul et sa garantie sont
  commentés dans le compose ;
- **une image épinglée par digest** (`gitea/runner:6.0.0-dind-rootless@sha256:…`) : chaque pose
  pose la même version.

## Pourquoi

Le runner fait de chaque conteneur de job un `sleep 10800` en PID 1 (gitea/runner 5.4.1 comme
6.0.0). `sleep` ne ramasse pas les orphelins : les processus d'un job long qui perdent leur parent
(`git`, `sh`, `bwrap`, `sed`…) restent zombies jusqu'à la fin du conteneur. Le 2026-11-21, on en a
compté ~10 900 dans `lcars-runner-lcars-act-1` et 12 324 dans `lcars-runner-act-1`.

Chaque zombie garde son PID dans l'espace de noms PID **racine** de la VM WSL, borné à 32 768
(`pid_max`). Quand cet espace est plein, plus aucun `fork` ne passe sur la VM (`Resource temporarily
unavailable`), que ce soit systemd, l'init de WSL ou la CI elle-même, et la VM s'éteint. C'est arrivé
six fois entre le 19 et le 21/11.

- Avec `--init`, le PID 1 du job est `docker-init` (tini, fourni par le dind), qui ramasse les
  orphelins.
- Le plafond est le filet : un runner qui l'atteint voit les `fork` de ses jobs échouer et ses jobs
  rougir, mais la VM reste debout.

## Pourquoi un plafond de mémoire

Le 2026-12-01, un binaire de test d'asterion (un mutant) a pris 18,7 puis 19,7 Gio dans
`lcars-runner-act-1`, qui n'avait pas de plafond (`HostConfig.Memory=0`, mesuré le 2026-12-02 sur les
trois runners). La VM WSL a 23,2 Gio de RAM et 11 Gio de swap, partagés avec la forge, le runtime et
les pods. Le noyau a fait deux OOM **globaux** (`dmesg` : `constraint=CONSTRAINT_NONE … global_oom`) :
dans ce cas, il peut tuer n'importe quel processus de la VM.

Avec un plafond, le noyau tue dans le cgroup du runner (`constraint=CONSTRAINT_MEMCG`) : le plus gros
processus de ce cgroup, en pratique celui du job qui déborde. Le job rougit, le runner reste en service pour le job suivant,
et la VM reste debout.

Ce que le plafond garantit, et ce qu'il ne garantit pas :

- **Couvert** : deux runners à leur plafond au même instant. Chacun a 3/8 de la mémoire, deux font les
  trois quarts, et le reste de la VM garde son quart et tout le swap. Un runner fautif, seul ou à côté
  d'un runner chargé, ne provoque donc pas d'OOM global.
- **Pas couvert** : trois ou quatre runners à leur plafond au même instant (les trois de la forge, plus
  le runner d'un banc s'il tourne sur la même VM). La mémoire ne se partage pas en quatre comme les PID :
  la CI de LCARS fait tourner deux jobs à la fois ([runner-lcars.md](runner-lcars.md)), et ils ne
  tiennent pas dans un quart des trois quarts (4,3 Gio sur 23,2 Gio).
- **Le runner d'un banc** a le même plafond que les autres et compte dans la garantie comme eux.

Le pic de mémoire d'un job complet de la CI de LCARS (le gate entier, sans portée), mesuré le
2026-12-02 dans le cgroup du job sur `lcars-runner-lcars` (essai `trial-483-pic-memoire.yml`, run 8049) :

- **2,13 Go de mémoire anonyme** (`anon` + `shmem` de `memory.stat`, relevés toutes les 2 s), et
  ~0,3 Go de mémoire noyau. C'est ce qu'un plafond ne peut pas reprendre ;
- `memory.peak` = 10,9 Go, mais le cache de pages en fait l'essentiel. Sous un plafond, le noyau le
  récupère avant de tuer quoi que ce soit.

Deux jobs à la fois prennent donc ~5 Go à eux deux, plus le daemon embarqué. Ils tiennent dans 3/8 de
23,2 Gio (8,7 Gio), pas dans un quart des trois quarts (4,3 Gio).

## Vérifier le plafond de mémoire d'un runner

Sur la machine de la forge, `R` étant le conteneur du runner (`<projet>-act-1`) :

```bash
docker inspect -f '{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}}' "$R"   # attendu : deux fois la même valeur, non nulle
docker exec "$R" cat /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory.peak   # le plafond vu du runner, et son pic
```

`0 0` veut dire que le runner a été posé avant le plafond. Il faut le reposer avec la même commande et
`--reconfigure` : pour `lcars-runner`, les arguments que lui passe `49-forge-runner`, et pour les deux
autres, leur commande ([runner-lcars.md](runner-lcars.md), [runner-images.md](runner-images.md)). La
passe de l'installeur ne voit pas ce manque : elle ne compare que la config des jobs. Le cgroup d'un
job ne porte pas cette limite : elle est posée sur le cgroup du runner, au-dessus du sien. Elle se lit
donc depuis le conteneur du runner, pas depuis un job.

Un dépassement se lit dans le journal du noyau de la VM : `dmesg | grep -i oom`. La ligne attendue
porte `CONSTRAINT_MEMCG` et le cgroup du runner. `global_oom` veut dire que la VM entière manquait de
mémoire.

## Vérifier qu'un job tourne sous init

Pendant qu'un job tourne, sur la machine de la forge. `R` est le conteneur du runner (`<projet>-act-1`),
et les conteneurs de job vivent dans **son** daemon embarqué :

```bash
R=lcars-runner-lcars-act-1
docker exec "$R" docker ps --format '{{.ID}} {{.Names}}'        # les conteneurs de job en cours
J=<id du conteneur de job>

docker exec "$R" docker inspect -f '{{.HostConfig.Init}}' "$J"   # attendu : true
docker exec "$R" docker exec "$J" sh -c 'tr "\0" " " </proc/1/cmdline; echo'
# attendu : /sbin/docker-init -- sleep 10800
```

`HostConfig.Init` à `<nil>` ou `false`, ou un PID 1 qui est `sleep 10800` seul, veulent dire que le
runner tourne avec une config d'avant `--init`. Il faut le reconfigurer :

- pour `lcars-runner`, la passe suivante de l'installeur le recrée (`49-forge-runner`) ;
- pour les deux autres, il faut rejouer leur commande avec `--reconfigure` ([runner-lcars.md](runner-lcars.md),
  [runner-images.md](runner-images.md)).

## Vérifier que les zombies restent bas pendant un job long

Sous init, le nombre de zombies d'un job reste proche de zéro tout au long du job. Sans init, il croît
sans fin. Pour l'échantillonner chaque minute pendant un job (ici la CI de LCARS, ~45 min) :

```bash
while sleep 60; do
  printf '%s zombies=%s ' "$(date +%T)" \
    "$(docker exec "$R" docker exec "$J" sh -c 'grep -s "^State:[[:space:]]*Z" /proc/[0-9]*/status | wc -l')"
  docker stats --no-stream --format 'tâches du runner={{.PIDs}}' "$R"
done
```

- `zombies` : les tâches du job à l'état `Z`. Quelques-unes passent, ramassées dans la seconde ; un
  compte qui monte de minute en minute est le symptôme du 21/11.
- `tâches du runner` : tout le runner, daemon et jobs compris. C'est ce que `pids_limit` borne. On lit
  le plafond avec `docker inspect -f '{{.HostConfig.PidsLimit}}' "$R"`.
