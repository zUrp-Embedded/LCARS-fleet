# Certificat d'étalonnage AN-001 : chauffage d'un bureau

[English](certificate-heating.md) · Français

Bureau des mesures, zUrp Embedded. Certificat délivré le 30/12/2026 à 01:28 UTC.

## 1. Objet

| Élément | Valeur |
|---|---|
| Instrument | LCARS-fleet, commit `8dceb81ac` |
| Grandeur certifiée | chauffage d'un bureau individuel |
| Mesurande | jetons consommés |
| Durée | 2 mois |
| Opérateur | en hamac |

## 2. Mesure

| Composante | Sessions | Jetons | Incertitude |
|---|---:|---:|---|
| Agents de la fleet, projet starust | 1 922 | 21 846 471 767 | ± 1 jeton |
| Bancs de test | n.c. | 40 000 000 000 | non déclarée (1) |
| **Total** | | **61 846 471 767** | voir (1) |

(1) Source : l'opérateur, de mémoire.

## 3. Comparaison à l'étalon

| | Valeur | Unité |
|---|---:|---|
| LCARS-fleet | 61,846471767 | Gt |
| Étalon : un agent seul (2) | 12,060 | Gt |
| Rapport | 5,128 | |
| Température du bureau | non mesurée | °C |

(2) 603 milliards de jetons pour 100 agents en un mois, d'après
[Tom's Hardware](https://www.tomshardware.com/tech-industry/artificial-intelligence/openclaw-creator-burns-through-1-3-million-in-openai-api-tokens-in-a-single-month),
rapportés à un agent et deux mois. Titre de l'article : « OpenClaw creator burned through $1.3 million
in OpenAI API tokens in a single month ».

Gt : gigajeton, un milliard de jetons, lecture du cache comprise. Ne pas confondre avec la gigatonne.

## 4. Conformité

L'instrument est déclaré **conforme** pour le chauffage d'un bureau. Il dépasse l'étalon de 412,8 %.

## 5. Réserves

- L'essentiel de la chaleur est dissipé dans le centre de données du fournisseur.
- L'instrument n'a pas de thermostat. Il fonctionne aussi en été.
- Ce certificat ne dit rien des performances de LCARS-fleet.
