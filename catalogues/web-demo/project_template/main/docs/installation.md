# Installation

**Date** : a remplir
**Statut** : gabarit

<!-- Cette page est destinee a quelqu'un qui n'a jamais lance le projet. Elle part de zero :
     ce qu'il faut avoir installe, puis les commandes, dans l'ordre, copiables. -->

## Prerequis

- Un navigateur.
- Pour servir le dossier (facultatif) : `python3`.

## Installation

Rien a installer : le site est statique (`index.html`, `assets/styles.css`), sans dependance.

```bash
git clone <adresse du depot>
cd <depot>
python3 -m http.server 8000
```

## Verifier que ca marche

<!-- Une commande ou une URL, et ce qu'on doit voir. Sans ca, le lecteur ne sait pas s'il a
     reussi. -->

Ouvrir http://localhost:8000 : la page d'accueil du projet s'affiche, avec sa feuille de style.
