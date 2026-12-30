# ready-room — ce que l'humain dépose pour les agents

**Statut** : actif — créé avec le projet

## Ce qu'est cet endroit

La **boîte de dépôt** du deck écrit ici. Un humain choisit ce projet dans l'onglet, envoie des
fichiers ou un dossier, et ils arrivent dans ce répertoire, sur la face atelier : un firmware à
décompiler, un jeu de données, une capture, une archive à examiner. Un dossier garde sa forme
(`ready-room/<dossier>/…`).

## Ce que le commit dit

L'**auteur** du commit est l'humain qui a déposé, avec l'adresse de son compte de forge. Le
committer est le compte système de la machine, parce que c'est lui qui pousse : ce conteneur n'a
pas de jeton personnel. Un fichier déposé est un commit ; le message porte une remorque
`Deposited-by:` et l'empreinte `sha256` du fichier.

`git log ready-room/` répond donc à « qui a déposé quoi, et quand », sans rien demander à personne.

## Ce qu'il faut savoir avant d'y compter

- **Un fichier du même nom est remplacé.** L'ancien contenu reste dans l'historique du dépôt.
- **Un nom peut changer en entrant.** Un espace devient `_`. Un `CLAUDE.md` ou un `AGENTS.md`, à
  toute profondeur, entre sous `<nom>.safety` : sous son vrai nom, l'agent le chargerait comme
  consignes. Ce qui est caché (`.git`, `.env`…) ne part pas.
- **Rien ne purge ce répertoire.** Ce qui est déposé pèse sur les clones du projet ; un fichier qui
  a servi se retire par un commit ordinaire.
- **Le dépôt est borné.** Le plafond par fichier est un réglage de la machine, 50 Mo par défaut.
