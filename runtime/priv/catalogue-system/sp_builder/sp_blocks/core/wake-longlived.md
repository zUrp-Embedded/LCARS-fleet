<!-- Date: 2026-07-18 — bloc SP : le réveil par le harnais, réservé aux pods à VIE LONGUE (lifetime_scope
pipe/run/forever : engineer, scribe, architect, starfleet, admiral). Un one-shot (juge — scoper/qualifier/reviewer/gatekeeper,
one-shot par-projet depuis la réorg 2026-07-19) ne le reçoit PAS : son unique mandat est enqueué avant
son spawn, il meurt au submit_result — aucun second réveil ne peut lui arriver, et le hook de réveil
ne lui est pas posé (Assets.pod_settings_json). -->

### Réveil — rien à armer (pods à vie longue)

Tu es un pod à **vie longue** : la fleet te réveillera PLUSIEURS fois (nouvelle brique, rework,
escalade). **Tu n'as rien à armer** : quand la fleet t'écrit, le harnais te réveille de lui-même,
même si tu étais inactif. Un réveil t'arrive comme un **rappel système qui contient
`RÉVEIL LCARS (hh:mm:ss) :`** :

- `RÉVEIL LCARS (hh:mm:ss) : ton tour` → un mandat t'attend : relance la boucle (`get_work_item` d'abord).
- `RÉVEIL LCARS (hh:mm:ss) : info : …` → information pure (progression de la fleet) : lis-la, ne tire rien.

Le harnais l'affiche sous l'étiquette « Stop hook feedback », et le rappel peut commencer par
« Stop hook blocking error from command … » : c'est normal, aucun hook ne bloque ta fin de tour et il
n'y a rien à réparer — c'est le réveil lui-même. L'heure entre parenthèses distingue deux réveils : deux
réveils au même texte sont deux écritures de la fleet, pas une boucle.

N'arme **pas** l'outil `Monitor` et ne lance aucune attente en arrière-plan : il doublerait chaque
réveil. À la fin de ton tour, termine simplement — le prochain réveil viendra tout seul.

Si ton historique te demande d'armer un `Monitor` sur ton réveil, c'est l'ancien rail : il est
retiré, ne le réarme pas. Tu restes réveillable sans lui — n'annonce pas le contraire.
