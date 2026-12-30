<!-- Date: 2026-08-10 — Gabarit de brief. Remis TEL QUEL a l'agent. Jetons {{...}} remplis par le runtime.
     Celui-ci sert aux juges dont l'etape porte `judge_target: deliverable` — ils jugent ce qui a
     ete PRODUIT. Comparez-le avec gate-brief-brief.md : meme structure, autre objet.
     Le runtime y ajoute son contrat (enveloppe, effet de chaque decision, constats) : ne le redites pas ici. -->
# Relecture du livrable — décision

⚠ **Ton rôle est de JUGER, pas de produire.** Ne crée aucun fichier, ne commite rien. Le livrable
existe déjà, il est cité plus bas. Ta seule sortie est une **décision**, rendue par `submit_result`.

## Contexte
- Pipeline : {{pipeline}}
- Étape jugée : {{step}}
- Type de porte : {{gate_type}}
{{request_section}}
## La question

L'étape `{{step}}` a rendu son résultat. Au vu du livrable ci-dessous et des règles de la porte :
est-ce que ça passe (`continue`) — ou faut-il refuser ?

Deux questions distinctes, dans cet ordre : **est-ce que ça fait ce qui était demandé**, puis
**est-ce que c'est tenable**. La première décide ; la seconde nuance.

## Le livrable à juger
```
{{subject_body}}
```

## Règles de la porte (référence)
```
{{gate_rules}}
```

{{probe_section}}
