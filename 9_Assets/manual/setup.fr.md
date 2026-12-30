## 1. Conditions requises

| Paramètre | Min | Recommandé | Unité |
|---|---:|---:|---|
| Mémoire vive (1) | 1,5 | 3 | Go |
| Disque libre (1) | 2 | 5 | Go |
| Architecture | x86_64 | | |

(1) Pour LCARS-fleet seul. Ajoutez ce que demandent vos projets et leur CI. Sous le minimum,
l'installation dans le système est refusée.

| Élément | Condition |
|---|---|
| Système | Ubuntu ou Debian, natif ou sous WSL 2. WSL 1 est refusé |
| Docker | avec le plugin compose. Sous Windows : Docker Desktop, intégration WSL 2 activée (2) |
| Outils | en conteneur : `git`, `curl`, `jq`. Dans le système : `curl`, `sudo` |
| Compte | Anthropic, avec accès à Claude Code |

(2) Sur une machine Linux dédiée, l'installation dans le système pose Docker s'il manque.

Un processeur aarch64 demande une [installation depuis les sources](../../docs/building.fr.md).

## 2. Choix du mode

| | Conteneur | Système |
|---|---|---|
| Option | aucune | `--workstation` |
| Droits root | non | oui, une fois |
| Modifie la machine | non, hors de Docker et de `~/.lcars` | oui : `/etc`, comptes, paquets |
| Retrait | une commande | la distribution se supprime, ou la machine se réinstalle |
| Pour | essayer | un usage durable, sur une machine dédiée |

`--bench` ajoute une forge Gitea, un runner de CI et deux comptes d'essai. Sans cette option, il faut
une forge existante.

Pour un premier essai : conteneur et `--bench`.

## 3. Installation

En conteneur :

```bash
REPO=https://github.com/zUrp-Embedded/LCARS-fleet
curl -fsSL $REPO/releases/latest/download/install.sh \
  | bash -s -- --bench
```

Dans le système, sous WSL 2 :

```bash
REPO=https://github.com/zUrp-Embedded/LCARS-fleet
curl -fsSL $REPO/releases/latest/download/install.sh \
  | bash -s -- --workstation --bench
```

Sur une machine Linux dédiée, placez `LCARS_ALLOW_ANY_HOST=1` devant `bash`.

Séquence :

1. L'installeur télécharge sa version dans `~/.lcars/kits`, puis mesure la machine.
2. Il affiche ce qu'il va poser et les ports retenus.
3. Il attend Entrée. Ctrl+C annule.
4. Il installe, puis affiche les adresses et les comptes.

En conteneur avec `--bench`, le verdict attendu est `banc PRÊT`. Tout autre verdict nomme ce qui manque.
L'installeur refuse une instance déjà présente, et donne la commande de mise à jour.

Dans le système, relancer l'installeur reprend depuis la mesure. Sous WSL 2, la première installation se
termine ainsi : `wsl --shutdown` depuis PowerShell, rouvrir la distribution, relancer l'installeur.

La dernière version empaquetée est la v0.9-beta8. Ce manuel décrit le code du dépôt, plus récent : un
détail peut différer. L'écart est dans l'[historique](../../CHANGELOG.md).

## 4. Options

| Option | Effet |
|---|---|
| `--check` | mesure et affiche, n'installe rien (1) |
| `--dry-run` | montre la commande finale, n'exécute rien (1) |
| `--port-deck N` | port du tableau de bord (20999) |
| `--port-forge N` | port de la forge, avec `--bench` (21000) |
| `--port-ssh N` | port SSH du conteneur (2222) |
| `--language CODE` | langue des agents qui vous parlent (`fr`, `en`) |
| `--forge-project N` | préfixe des projets Docker (`lcars`) |

(1) Après `curl`, et si la version n'est pas déjà dans `~/.lcars/kits` : rien n'est mesuré, seule la
commande prévue est affichée.

La liste complète : `install.sh --help`.

## 5. Première mise sous tension

| Compte (avec `--bench`) | Mot de passe | Usage |
|---|---|---|
| `captain` | `toto32toto32` | le vôtre |
| `admiral` (1) | `toto123456` | administrateur de la forge et du conteneur |

(1) Dans le système, il n'y a pas d'`admiral`. L'administrateur de la forge est le compte qui a lancé
l'installation, avec ce mot de passe.

Ces mots de passe sont publics. N'exposez pas le banc hors de votre réseau.

1. Ouvrez `http://<adresse>:20999` et connectez-vous en `captain`.
2. Ouvrez votre `Console` et connectez Claude Code pour les agents (2) :

   ```bash
   CLAUDE_CONFIG_DIR=~/.claude-pods claude auth login
   ```

3. Relancez la fleet, que `--bench` a déjà démarrée :

   ```bash
   fleet restart
   fleet status
   ```

(2) Étape inutile si le compte qui installe avait déjà un login Claude Code : `--bench` l'a copié.

Suite : [utilisation](usage.fr.md).

## 6. Brancher une forge existante

La forge est un Gitea que vous administrez.

| Variable | Contenu |
|---|---|
| `FORGE_BASE_URL` | adresse de la forge, vue du conteneur |
| `FORGE_PUBLIC_URL` | adresse de la forge, vue du navigateur |
| `FORGE_ADMIN_TOKEN` | jeton d'un compte administrateur, portée « all » |
| `FORGE_SEED_PASSWORD` | mot de passe donné aux comptes des rôles à leur création |

En conteneur, exportez ces quatre variables, puis :

```bash
deploy/container config        # enregistre les quatre valeurs
deploy/container forge-check   # vérifie la forge, sans la modifier
deploy/container up            # démarre le conteneur
deploy/container forge-apply   # crée organisations et comptes
deploy/container up --force-recreate
```

Dans le système, et pour le détail : [`deploy/README.md`](../../deploy/README.md), « Une forge fournie ».

Les commandes `deploy/…` se lancent depuis `~/.lcars/kits/<version>/lcars_install`, ou depuis votre
clone.

## 7. Mise à jour

| Mode | Commande |
|---|---|
| Conteneur avec `--bench` | `deploy/docker/bench/bench-swap-image.sh --image <image> --forge-project lcars` (1) |
| Conteneur | `deploy/container up`, avec `LCARS_IMAGE=<image>` (1) |
| Système | relancer l'installeur de la nouvelle version |

(1) D'abord `LCARS_IMAGE=<image> deploy/container pull`. Ensuite `fleet start` : la fleet n'est pas
redémarrée. Les agents en cours sont arrêtés, et leur étape reprend au démarrage.

Les projets et la forge ne sont pas touchés.

## 8. Retrait

Conteneur avec `--bench` ; la forge et ses dépôts sont détruits aussi :

```bash
deploy/docker/bench/bench-down.sh --project lcars --yes
```

Conteneur seul ; la forge reste :

```bash
deploy/container reset
```

Système : il n'y a pas de désinstalleur. Supprimez la distribution WSL, ou réinstallez la machine. Sous
WSL, retirez d'abord la forge et le runner, qui vivent dans Docker Desktop :

```bash
docker compose -p lcars-forge down -v
docker compose -p lcars-runner down -v
```
