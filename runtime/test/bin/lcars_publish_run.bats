#!/usr/bin/env bats
# bats tests for `lcars publish run` — un commit par publication, le tag en option, jamais une reecriture
#
# Real git end to end: the forge and the destination are bare repositories on disk;
# `https://github.com/` reaches the destination through an `insteadOf` in the test HOME's gitconfig
# (the human's config is kept by the gesture: no production seam). The release is doubled for its
# three doors (`tool roles`, `tool code-branch`, `tool secret-scan` — the scan's own logic is
# witnessed in ExUnit); `forge-cli.sh` is doubled (it talks to GitHub).

load ../support/refute

setup() {
  T="$BATS_TEST_TMPDIR"
  HOMEDIR="$T/home"; mkdir -p "$HOMEDIR/.lcars/publish" "$HOMEDIR/.lcars/forges"
  export HOME="$HOMEDIR"
  export GIT_CONFIG_NOSYSTEM=1
  git config --global url."file://$T/dest/".insteadOf "https://github.com/"
  git config --global init.defaultBranch main

  BIN="$T/bin"; mkdir -p "$BIN"
  cp "$BATS_TEST_DIRNAME/../../bin/lcars" "$BIN/lcars"
  cp "$BATS_TEST_DIRNAME/../../bin/publish-rules.sh" "$BIN/publish-rules.sh"
  export LCARS_FACTS_SH="$BATS_TEST_DIRNAME/../../services/lib/facts.sh"
  SUT="$BIN/lcars"
  CALLS="$T/calls"; : > "$CALLS"

  # the forge: a code face with a merged PR, as Gitea words it
  FORGE="$T/forge"; mkdir -p "$FORGE/fleet"
  git init -q --bare "$FORGE/fleet/demo.git"
  W="$T/work"; git clone -q "$FORGE/fleet/demo.git" "$W"
  _commit "$W" README.md "demo" "init"
  git -C "$W" checkout -q -b feat
  _commit "$W" a.txt "a" "ajoute a"
  git -C "$W" checkout -q main
  git -C "$W" -c user.name=g -c user.email=g@g merge -q --no-ff feat \
    -m "Merge pull request 'Ajoute A' (#12) from feat into main"
  git -C "$W" push -q origin main
  printf 'FORGE_BASE_URL=file://%s\nFORGE_BOT_LOGIN=system_starfleet\n' "$FORGE" > "$HOMEDIR/fleet.env"
  export LCARS_FLEET_ENV="$HOMEDIR/fleet.env"
  export LCARS_AUTHORITY_ASK_BIN="$T/ask"
  printf '#!/usr/bin/env bash\nprintf "t\\n"\n' > "$LCARS_AUTHORITY_ASK_BIN"; chmod +x "$LCARS_AUTHORITY_ASK_BIN"

  # the destination, empty
  DEST="$T/dest/zurp/widget.git"; mkdir -p "$(dirname "$DEST")"
  git init -q --bare "$DEST"

  _binding '"identity_source":"named"'

  # the release's three doors
  cat > "$T/release" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *Roster.eval_main*) printf '%s\n' system_architect fleet_engineer ;;
  *code_branch*) echo main ;;
  *SecretScan*)
    echo "SCAN FROM=\${LCARS_SCAN_FROM:-} TO=\$LCARS_SCAN_TO ADMIT=\$(printf '%s' "\${LCARS_SCAN_ADMIT:-}" | tr '\n' ',')" >> "$CALLS"
    [[ -z "\${STUB_SCAN_OUT:-}" ]] || echo "\$STUB_SCAN_OUT"
    exit "\${STUB_SCAN_RC:-0}" ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$T/release"
  export LCARS_FLEET_BIN="$T/release"

  cat > "$BIN/forge-cli.sh" <<EOF
#!/usr/bin/env bash
printf 'FC %s\n' "\$*" >> "$CALLS"
case "\$1" in
  auth-ok) exit "\${STUB_AUTH:-0}" ;;
  release-find) exit 1 ;;
  release-create) [[ -e "$T/release-fails" ]] && { rm -f "$T/release-fails"; echo boom >&2; exit 3; }
                  echo "https://github.com/zurp/widget/releases/tag/X" ;;
  release-url) echo "https://github.com/zurp/widget/releases/new" ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$BIN/forge-cli.sh"
}

_commit() { # _commit <dir> <file> <content> <message>
  printf '%s\n' "$3" > "$1/$2"
  git -C "$1" add "$2"
  git -C "$1" -c user.name=g -c user.email=g@g commit -q -m "$4"
}

_binding() { # _binding <extra json fields>
  printf '{"host":"github","dest_host":"github.com","dest_repo":"zurp/widget","base":"main","publish_name":"Lord Zurp","publish_email":"lord@example.org","signe":false,%s}' "$1" \
    > "$HOMEDIR/.lcars/publish/fleet__demo.json"
}

forge_main() { git -C "$FORGE/fleet/demo.git" rev-parse main; }
dest() { git -C "$DEST" "$@"; }

@test "premier jalon sur une destination VIDE : un commit sans parent, l'arbre de la face code, sous l'identite de l'humain, tag et release" {
  run "$SUT" publish run fleet/demo --tag v1.0.0 --titre "Premiere"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local J; J="$(dest rev-parse main)"
  [ "$(dest rev-list --count main)" -eq 1 ]
  [ "$(dest rev-parse "$J^{tree}")" = "$(git -C "$FORGE/fleet/demo.git" rev-parse "main^{tree}")" ]
  [ "$(dest log -1 --format='%an <%ae>|%cn <%ce>' main)" = "Lord Zurp <lord@example.org>|Lord Zurp <lord@example.org>" ]
  [ "$(dest log -1 --format=%s main)" = "v1.0.0 — Premiere" ]
  [ "$(dest log -1 --format='%(trailers:key=LCARS-Jalon-Source,valueonly)' main | awk NF)" = "$(forge_main)" ]
  [ "$(dest rev-parse v1.0.0)" = "$J" ]
  grep -q "^FC release-create .*--tag v1.0.0" "$CALLS"
  # the scan judged the tree against the EMPTY tree, then the message
  [ "$(grep -c '^SCAN FROM= ' "$CALLS")" -eq 2 ]
}

@test "jalon SUIVANT : parent = le jalon precedent, notes = les PR fusionnees depuis, sans « # »" {
  "$SUT" publish run fleet/demo --tag v1.0.0 >/dev/null
  local J1; J1="$(dest rev-parse main)"
  git -C "$W" checkout -q -b feat2
  _commit "$W" b.txt "b" "ajoute b"
  git -C "$W" checkout -q main
  git -C "$W" -c user.name=g -c user.email=g@g merge -q --no-ff feat2 \
    -m "Merge pull request 'Ajoute B, corrige #7' (#13) from feat2 into main"
  git -C "$W" push -q origin main

  run "$SUT" publish run fleet/demo --tag v1.1.0
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(dest rev-parse main^)" = "$J1" ]
  local body; body="$(dest log -1 --format=%B main)"
  [[ "$body" == *"- Ajoute B, corrige 7 (PR interne 13)"* ]]
  [[ "$body" != *"Ajoute A"* ]]
  [[ "$body" != *"#"* ]]
  # the scan judged what CHANGED: from the previous jalon's tree
  grep -q "^SCAN FROM=$(dest rev-parse "$J1^{tree}") " "$CALLS"
}

@test "rien a publier : sans tag, la tete publique porte deja l'arbre — ni commit ni tag" {
  "$SUT" publish run fleet/demo >/dev/null
  run "$SUT" publish run fleet/demo
  [ "$status" -eq 0 ]
  [[ "$output" == *"rien a publier"* ]]
  [ "$(dest rev-list --count main)" -eq 1 ]
  [ -z "$(dest tag -l)" ]
}

# Relecture hostile, 2026-10-22 : l'architecte publie sans tag, l'humain dit ensuite « c'est la v1 »
# — le tag ne trouvait « rien a publier », et pack.sh poussait son image vers une release sans tag.
@test "un tag sur ce qui est DEJA publie : la version de la tete — le tag seul, sans commit neuf, et sa release" {
  "$SUT" publish run fleet/demo >/dev/null
  local J; J="$(dest rev-parse main)"
  run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(dest rev-parse main)" = "$J" ]
  [ "$(dest rev-list --count main)" -eq 1 ]
  [ "$(dest rev-parse v1.0.0)" = "$J" ]
  grep -q "^FC release-create .*--tag v1.0.0" "$CALLS"
  [[ "$(tail -2 <<<"$output")" == *"(tag v1.0.0) -> https://github.com/zurp/widget/commit/$J"* ]]
}

@test "une source en RETARD sur la publication en tete : sa vraie cause, pas « projet recree »" {
  local ancien; ancien="$(git -C "$W" rev-parse main)"
  _commit "$W" n.txt "n" "n"; git -C "$W" push -q origin main
  "$SUT" publish run fleet/demo >/dev/null
  run "$SUT" publish run fleet/demo --tag v1.0.0 --source "$ancien"
  [ "$status" -ne 0 ]
  [[ "$output" == *"est en RETARD sur la publication en tete"*"sans --source"* ]]
  [[ "$output" != *"projet recree"* ]]
  run dest rev-parse -q --verify v1.0.0
  [ "$status" -ne 0 ]
}

@test "REPRISE apres une publication sans tag intercalee : la release de la version se cree encore" {
  touch "$T/release-fails"
  run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -ne 0 ]
  local V; V="$(dest rev-parse v1.0.0)"
  _commit "$W" p.txt "p" "p"; git -C "$W" push -q origin main
  "$SUT" publish run fleet/demo >/dev/null
  [ "$(dest rev-parse main^)" = "$V" ]
  run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"reprise — le tag v1.0.0 est pose ($V)"* ]]
  [ "$(dest rev-parse v1.0.0)" = "$V" ]
  [ "$(grep -c '^FC release-create .*--tag v1.0.0' "$CALLS")" -eq 2 ]
}

# ⚖ 2026-10-05 : NOTE.md, fait a la main sur la destination, n'est pas dans le projet — la publication
# l'effacerait. Refus ; rien n'est touche.
@test "la tete publique a AVANCE par un contenu hors projet (edition web) : refus, rien n'est touche" {
  "$SUT" publish run fleet/demo --tag v1.0.0 >/dev/null
  local pub="$T/pub"; git clone -q "$DEST" "$pub"
  _commit "$pub" NOTE.md "fait a la main" "edition web"
  git -C "$pub" push -q origin main
  local P; P="$(dest rev-parse main)"
  _commit "$W" c.txt "c" "c"; git -C "$W" push -q origin main

  run "$SUT" publish run fleet/demo --tag v1.1.0
  [ "$status" -ne 0 ]
  [[ "$output" == *"n'est pas une publication de LCARS"*"porte un contenu que le projet n'a pas"* ]]
  [ "$(dest rev-parse main)" = "$P" ]
  run dest rev-parse -q --verify v1.1.0
  [ "$status" -ne 0 ]
}

# ⚖ capitaine, 2026-10-22 : « je publie rien, je paye des agents pour ça ». Un historique publie
# autrement (l'ancien rail brut, un import) dont la tete est un ETAT du projet se franchit seul : rien
# ne s'y perd, et aucun geste humain n'est attendu.
@test "un historique public EXISTANT dont la tete est un etat du projet : la publication se pose dessus, sans geste humain" {
  # the public head carries an EARLIER state of the code face, under another identity (an import,
  # a publication of before): nothing of it is lost under the publication
  _commit "$W" d.txt "d" "d"; git -C "$W" push -q origin main
  local avant; avant="$(git -C "$W" rev-parse 'HEAD^^{tree}')"
  git -C "$W" push -q "$DEST" "HEAD^:refs/tmp/objets"
  local P
  P="$(dest -c user.name=old -c user.email=old@x.org commit-tree "$avant" -m "historique d'avant")"
  dest update-ref refs/heads/main "$P"
  dest update-ref -d refs/tmp/objets
  run "$SUT" publish run fleet/demo
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"la tete publique $P n'est pas une publication de LCARS ; son contenu est un etat"*"rien n'est efface"* ]]
  [ "$(dest rev-parse main^)" = "$P" ]
  [ "$(dest rev-list --count main)" -eq 2 ]
}

@test "un historique public EXISTANT qui porte un contenu hors projet : REFUS, rien n'est efface" {
  local pub="$T/pub"; git clone -q "$DEST" "$pub" 2>/dev/null
  _commit "$pub" OLD.md "ancien" "historique d'avant"
  git -C "$pub" push -q origin main
  local P; P="$(dest rev-parse main)"
  run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -ne 0 ]
  [[ "$output" == *"porte un contenu que le projet n'a pas"*"rien n'est publie"* ]]
  [ "$(dest rev-parse main)" = "$P" ]
}

@test "une publication dont la source n'est PAS dans l'historique de la face code (projet recree, autre contenu) : refus" {
  "$SUT" publish run fleet/demo --tag v1.0.0 >/dev/null
  # the forge's code face is re-created: a history that does not contain the previous source
  rm -rf "$FORGE/fleet/demo.git" "$W"; git init -q --bare "$FORGE/fleet/demo.git"
  git clone -q "$FORGE/fleet/demo.git" "$W" 2>/dev/null
  _commit "$W" NEW.md "autre projet" "init"; git -C "$W" push -q origin main
  run "$SUT" publish run fleet/demo --tag v2.0.0
  [ "$status" -ne 0 ]
  [[ "$output" == *"PAS dans l'historique"*"porte un contenu que le projet n'a pas"* ]]
}

@test "la garde REFUSE (constat) ou ne peut pas juger : rien n'est pousse, ni base ni tag" {
  STUB_SCAN_RC=3 STUB_SCAN_OUT=$'REFUS\tlib/a.ex\tgithub_token\t3\tghp_A1…' run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -ne 0 ]
  [[ "$output" == *"REFUS"*"lib/a.ex"* && "$output" == *"la garde REFUSE"* ]]
  run dest rev-parse -q --verify main
  [ "$status" -ne 0 ]
  STUB_SCAN_RC=1 run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -ne 0 ]
  [[ "$output" == *"n'a pas pu juger"* ]]
  run dest rev-parse -q --verify v1.0.0
  [ "$status" -ne 0 ]
}

@test "les admissions voyagent vers la garde, chemins exacts, par --admettre et par fichier" {
  printf '# fixtures\ntest/fx.exs\n\n' > "$T/admis"
  run "$SUT" publish run fleet/demo --tag v1.0.0 --admettre vendor/x.py --admissions "$T/admis"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q "ADMIT=vendor/x.py,test/fx.exs$" "$CALLS"
}

@test "--essai construit le jalon et le montre : RIEN n'est pousse, ni release" {
  run "$SUT" publish run fleet/demo --tag v1.0.0 --essai
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"ESSAI"* && "$output" == *"Lord Zurp"* ]]
  run dest rev-parse -q --verify main
  [ "$status" -ne 0 ]
  refute grep -q "^FC release-create" "$CALLS"
}

@test "REPRISE : la release a echoue apres la poussee — relancer a l'identique ne cree que la release" {
  touch "$T/release-fails"
  run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -ne 0 ]
  [[ "$output" == *"sont POSES"* ]]
  local J; J="$(dest rev-parse main)"
  [ "$(dest rev-parse v1.0.0)" = "$J" ]
  run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"reprise"* ]]
  [ "$(dest rev-parse main)" = "$J" ]
  [ "$(grep -c '^FC release-create' "$CALLS")" -eq 2 ]
}

@test "le tag de la publication EN TETE redemande apres un avancement de la face code : il le DIT, et ne publie rien de neuf" {
  "$SUT" publish run fleet/demo --tag v1.0.0 >/dev/null
  local J; J="$(dest rev-parse main)"
  _commit "$W" d.txt "d" "d"; git -C "$W" push -q origin main
  run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -eq 0 ]
  [[ "$output" == *"N'EST PAS dans cette version"*"nouveau tag"* ]]
  [ "$(dest rev-parse main)" = "$J" ]
}

@test "un tag deja pose sur ce qui n'est pas une publication de LCARS de la base : refus" {
  "$SUT" publish run fleet/demo --tag v1.0.0 >/dev/null
  # un commit fait a la main, hors de la base, et tague sur la destination
  dest tag v-main-humaine "$(dest -c user.name=g -c user.email=g@g commit-tree "$(dest rev-parse 'main^{tree}')" -m "a la main")"
  _commit "$W" d.txt "d" "d"; git -C "$W" push -q origin main
  run "$SUT" publish run fleet/demo --tag v-main-humaine
  [ "$status" -ne 0 ]
  [[ "$output" == *"existe deja"*"pas sur une publication de LCARS"* ]]
}

@test "--source : l'arbre d'un commit ANTERIEUR de la face code, jamais d'ailleurs" {
  local first; first="$(git -C "$W" rev-list --max-parents=0 main)"
  run "$SUT" publish run fleet/demo --tag v0.9.0 --source "$first"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(dest rev-parse "main^{tree}")" = "$(git -C "$W" rev-parse "$first^{tree}")" ]
  run "$SUT" publish run fleet/demo --tag v0.9.1 --source 0123456789abcdef0123456789abcdef01234567
  [ "$status" -ne 0 ]
}

# ⚖ Une exploration vit sur la branche de son ticket, partie de `main`, jamais fusionnee.
# `project_publish` ne nomme aucune source (son argv est `publish run <repo> [--tag]`) : ce qui sort
# est la face code, et une branche d'exploration n'en est jamais la source, meme nommee.
@test "une branche d'EXPLORATION en avance sur main : la publication sort main, et sa tete n'est pas une source" {
  git -C "$W" checkout -q -b lcars/issue-9-engineer
  _commit "$W" poc.txt "poc" "PoC de l'exploration"
  mkdir -p "$W/explorations"; printf '# PoC\n' > "$W/explorations/issue-9.md"
  git -C "$W" add explorations; git -C "$W" -c user.name=g -c user.email=g@g commit -q -m "note"
  git -C "$W" push -q origin lcars/issue-9-engineer
  local poc; poc="$(git -C "$W" rev-parse HEAD)"
  git -C "$W" checkout -q main

  run "$SUT" publish run fleet/demo --tag v0.9.0 --source "$poc"
  [ "$status" -ne 0 ]
  refute dest rev-parse -q --verify main >/dev/null

  run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(dest rev-parse "main^{tree}")" = "$(git -C "$W" rev-parse "main^{tree}")" ]
  refute dest cat-file -e "main:poc.txt"
  refute dest cat-file -e "main:explorations/issue-9.md"
}

@test "une attribution INTERNE dans les notes (titre de PR) : refus, rien de publie" {
  "$SUT" publish run fleet/demo --tag v1.0.0 >/dev/null
  git -C "$W" checkout -q -b f3; _commit "$W" e.txt "e" "e"; git -C "$W" checkout -q main
  git -C "$W" -c user.name=g -c user.email=g@g merge -q --no-ff f3 \
    -m "Merge pull request 'fix par fleet_engineer@lcars.local' (#14) from f3 into main"
  git -C "$W" push -q origin main
  run "$SUT" publish run fleet/demo --tag v1.1.0
  [ "$status" -ne 0 ]
  [[ "$output" == *"attribution interne"* ]]
  run dest rev-parse -q --verify v1.1.0
  [ "$status" -ne 0 ]
}

@test "la liaison EXIGE la signature et git ne peut pas signer : refus, rien de publie" {
  _binding '"signe":true'
  sed -i 's/"signe":false,//' "$HOMEDIR/.lcars/publish/fleet__demo.json"
  git config --global gpg.program /bin/false
  run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -ne 0 ]
  [[ "$output" == *"le commit de publication a echoue (signature ?)"* ]]
  run dest rev-parse -q --verify main
  [ "$status" -ne 0 ]
}

_ssh_signing() { # une cle ssh de signature, et git qui sait la verifier
  ssh-keygen -q -t ed25519 -N '' -C lord -f "$T/cle" </dev/null
  git config --global gpg.format ssh
  git config --global user.signingkey "$T/cle.pub"
  printf 'lord@example.org %s\n' "$(cat "$T/cle.pub")" > "$T/allowed"
  git config --global gpg.ssh.allowedSignersFile "$T/allowed"
}

@test "la liaison EXIGE la signature et git sait signer : le commit est SIGNE, et la signature se verifie" {
  _binding '"signe":true'
  sed -i 's/"signe":false,//' "$HOMEDIR/.lcars/publish/fleet__demo.json"
  _ssh_signing
  run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  dest cat-file commit main | sed '/^$/q' | grep -q '^gpgsig'
  dest verify-commit main
}

@test "commit.gpgsign de l'humain : le jalon est signe meme si la liaison ne l'exige pas (commit-tree l'ignorerait)" {
  _ssh_signing
  git config --global commit.gpgsign true
  run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  dest cat-file commit main | sed '/^$/q' | grep -q '^gpgsig'
}

@test "aucun hook du core.hooksPath de l'humain ne tourne (il verrait le jeton de la forge)" {
  mkdir -p "$T/hooks"
  for h in reference-transaction pre-push post-checkout; do
    printf '#!/usr/bin/env bash\necho "HOOK %s $PWD $GIT_CONFIG_VALUE_0" >> "%s"\n' "$h" "$CALLS" > "$T/hooks/$h"
    chmod +x "$T/hooks/$h"
  done
  git config --global core.hooksPath "$T/hooks"
  run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # a SECOND jalon: the destination is now fetched too (every git call of the gesture is judged)
  _commit "$W" i.txt "i" "i"; git -C "$W" push -q origin main
  run "$SUT" publish run fleet/demo --tag v1.1.0
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # the destination's own hooks (receive side: GitHub's, in production) and the test's own git
  # (its commits and pushes to the forge) share this test's global config: only the gesture's
  # work repository — a fresh `<mktemp>/repo.git` — is judged
  refute grep -q "^HOOK .*/repo\.git " "$CALLS"
  grep -q "^HOOK reference-transaction $DEST " "$CALLS"   # premisse : les hooks tournent bien
}

@test "le jeton de la forge ne passe JAMAIS en argument d'une commande git" {
  mkdir -p "$T/espion"
  printf '#!/usr/bin/env bash\nprintf "ARGV %%s\\n" "$*" >> "%s"\nexec /usr/bin/git "$@"\n' "$CALLS" > "$T/espion/git"
  chmod +x "$T/espion/git"
  PATH="$T/espion:$PATH" run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q "^ARGV .*fetch" "$CALLS"
  refute grep -qi "authorization\|token t" <(grep "^ARGV" "$CALLS")
}

@test "une tete publique au trailer MALFORME n'est pas une publication : franchie, son arbre est un etat du projet" {
  _commit "$W" d.txt "d" "d"; git -C "$W" push -q origin main
  git -C "$W" push -q "$DEST" "HEAD^:refs/tmp/objets"
  dest update-ref refs/heads/main "$(dest -c user.name=g -c user.email=g@g commit-tree "$(git -C "$W" rev-parse 'HEAD^^{tree}')" -m $'bidouille\n\nLCARS-Jalon-Source: pas-un-sha')"
  dest update-ref -d refs/tmp/objets
  run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"malforme"*"rien n'est efface"* ]]
}

@test "--par-dessus n'existe plus : option inconnue, rien de publie" {
  run "$SUT" publish run fleet/demo --par-dessus 0123
  [ "$status" -ne 0 ]
  [[ "$output" == *"option inconnue --par-dessus"* ]]
  run dest rev-parse -q --verify main
  [ "$status" -ne 0 ]
}

@test "titre porteur d'un caractere de controle : refus ; titre de PR porteur d'un controle : nettoye" {
  local esc; esc="$(printf '\033')"
  run "$SUT" publish run fleet/demo --tag v1.0.0 --titre "Nouveau${esc}[2K"
  [ "$status" -ne 0 ]
  [[ "$output" == *"caractere de controle dans le titre"* ]]

  "$SUT" publish run fleet/demo --tag v1.0.0 >/dev/null
  git -C "$W" checkout -q -b f4; _commit "$W" g.txt "g" "g"; git -C "$W" checkout -q main
  git -C "$W" -c user.name=g -c user.email=g@g merge -q --no-ff f4 \
    -m "Merge pull request 'Titre${esc}[31m rouge' (#15) from f4 into main"
  git -C "$W" push -q origin main
  run "$SUT" publish run fleet/demo --tag v1.1.0
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local body; body="$(dest log -1 --format=%B main)"
  [[ "$body" == *"- Titre[31m rouge (PR interne 15)"* ]]
  [[ "$body" != *"$esc"* ]]
}

# Les titres de PR sont ecrits par des pods : un caractere invisible ne cache pas une attribution
# interne a la regle qui la refuse.
@test "un titre de PR qui cache une adresse interne derriere un caractere invisible : refus, rien de publie" {
  "$SUT" publish run fleet/demo --tag v1.0.0 >/dev/null
  local zwsp; zwsp="$(printf '\xe2\x80\x8b')"
  git -C "$W" checkout -q -b f6; _commit "$W" m.txt "m" "m"; git -C "$W" checkout -q main
  git -C "$W" -c user.name=g -c user.email=g@g merge -q --no-ff f6 \
    -m "Merge pull request 'Voir fleet_dev@lcars${zwsp}.local' (#17) from f6 into main"
  git -C "$W" push -q origin main
  local avant; avant="$(dest rev-parse main)"
  run "$SUT" publish run fleet/demo --tag v1.1.0
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"attribution interne"* ]]
  [ "$(dest rev-parse main)" = "$avant" ]
}

@test "une fusion qui n'est PAS une PR de la forge (nom de branche, de role) ne part pas dans les notes" {
  "$SUT" publish run fleet/demo --tag v1.0.0 >/dev/null
  git -C "$W" checkout -q -b fleet_engineer/fix; _commit "$W" h.txt "h" "h"; git -C "$W" checkout -q main
  git -C "$W" -c user.name=g -c user.email=g@g merge -q --no-ff fleet_engineer/fix \
    -m "Merge branch 'fleet_engineer/fix'"
  git -C "$W" push -q origin main
  run "$SUT" publish run fleet/demo --tag v1.1.0
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  refute grep -q "fleet_engineer" <(dest log -1 --format=%B main)
}

@test "des CENTAINES de fusions et un grand arbre : ni SIGPIPE ni silence — notes bornees a 200, --essai qui parle" {
  "$SUT" publish run fleet/demo --tag v1.0.0 >/dev/null
  local i
  for i in $(seq 1 230); do
    git -C "$W" checkout -q -b "b$i"; printf '%s\n' "$i" > "$W/f$i.txt"; git -C "$W" add "f$i.txt"
    git -C "$W" -c user.name=g -c user.email=g@g commit -q -m "c$i"
    git -C "$W" checkout -q main
    git -C "$W" -c user.name=g -c user.email=g@g merge -q --no-ff "b$i" \
      -m "Merge pull request 'PR $i' (#$((100 + i))) from b$i into main"
  done
  mkdir -p "$W/gros"; for i in $(seq 1 3000); do : > "$W/gros/$i"; done
  git -C "$W" add gros; git -C "$W" -c user.name=g -c user.email=g@g commit -q -m gros
  git -C "$W" push -q origin main

  run "$SUT" publish run fleet/demo --tag v1.1.0 --essai
  [ "$status" -eq 0 ] || { echo "rc $status : $output" | tail -5; return 1; }
  [[ "$output" == *"ESSAI"* ]]
  run "$SUT" publish run fleet/demo --tag v1.1.0
  [ "$status" -eq 0 ] || { echo "rc $status"; return 1; }
  [ "$(dest log -1 --format=%B main | grep -c '^- PR ')" -eq 200 ]
}

# ⚖ capitaine, 2026-10-22 : un seul geste. Une liaison ecrite du temps des deux rails porte encore
# `mode` : il ne decide plus rien.
@test "une liaison qui porte encore un mode (brut ou jalon) publie comme les autres ; une liaison absente : refus nomme" {
  local m
  for m in brut jalon; do
    _binding "\"mode\":\"$m\""
    run "$SUT" publish run fleet/demo --essai
    [ "$status" -eq 0 ] || { echo "[$m] $output"; return 1; }
  done
  rm -f "$HOMEDIR/.lcars/publish/fleet__demo.json"
  run "$SUT" publish run fleet/demo
  [ "$status" -ne 0 ]
  [[ "$output" == *"n'est pas lie"* ]]
}

# ⚖ capitaine, 2026-10-22 : « on peut faire 100 commits internes et avoir un seul commit visible ».
# Sans tag, une publication est ce commit, et rien d'autre : ni tag, ni release.
@test "SANS tag : un commit sur la base, ni tag ni release, son titre date, son url en derniere ligne" {
  run "$SUT" publish run fleet/demo
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local J; J="$(dest rev-parse main)"
  [ "$(dest rev-list --count main)" -eq 1 ]
  [ "$(dest rev-parse "$J^{tree}")" = "$(git -C "$FORGE/fleet/demo.git" rev-parse "main^{tree}")" ]
  [ "$(dest log -1 --format=%s main)" = "Mise à jour du $(date -u +%F)" ]
  [ "$(dest log -1 --format='%(trailers:key=LCARS-Jalon-Source,valueonly)' main | awk NF)" = "$(forge_main)" ]
  [ -z "$(dest tag -l)" ]
  refute grep -q "^FC release-" "$CALLS"
  [[ "$(tail -1 <<<"$output")" == *"-> https://github.com/zurp/widget/commit/$J" ]]
}

@test "SANS tag, avec --titre : le titre est le sujet du commit, tel quel" {
  run "$SUT" publish run fleet/demo --titre "Doc publique en deux langues"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(dest log -1 --format=%s main)" = "Doc publique en deux langues" ]
}

@test "--sans-release sans --tag : refus, rien de publie" {
  run "$SUT" publish run fleet/demo --sans-release
  [ "$status" -ne 0 ]
  [[ "$output" == *"--sans-release ne vaut qu'avec --tag"* ]]
  run dest rev-parse -q --verify main
  [ "$status" -ne 0 ]
}

_fusion() { # _fusion <branche> <fichier> <titre de PR> <numero> — une PR fusionnee sur la face code
  git -C "$W" checkout -q -b "$1"; _commit "$W" "$2" "$2" "$2"; git -C "$W" checkout -q main
  git -C "$W" -c user.name=g -c user.email=g@g merge -q --no-ff "$1" \
    -m "Merge pull request '$3' (#$4) from $1 into main"
  git -C "$W" push -q origin main
}

# Une release dit tout ce qui a change depuis la precedente — les publications sans tag entre les deux
# comprises —, et une publication sans tag ce qui a change depuis la publication precedente.
@test "les notes : sans tag depuis la publication precedente ; avec un tag depuis la RELEASE precedente" {
  "$SUT" publish run fleet/demo --tag v1.0.0 >/dev/null
  _fusion f-b b.txt "Ajoute B" 13
  "$SUT" publish run fleet/demo >/dev/null
  _fusion f-c c.txt "Ajoute C" 14
  run "$SUT" publish run fleet/demo
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local body; body="$(dest log -1 --format=%B main)"
  [[ "$body" == *"- Ajoute C (PR interne 14)"* && "$body" != *"Ajoute B"* ]]
  _fusion f-d d.txt "Ajoute D" 15
  run "$SUT" publish run fleet/demo --tag v1.1.0
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  body="$(dest log -1 --format=%B main)"
  [[ "$body" == *"- Ajoute B (PR interne 13)"* && "$body" == *"- Ajoute C (PR interne 14)"* && "$body" == *"- Ajoute D (PR interne 15)"* ]]
  [[ "$body" != *"Ajoute A"* ]]
  [ "$(dest log -1 --format=%s main)" = "v1.1.0 — v1.1.0" ]
  [ "$(dest rev-list --count main)" -eq 4 ]
  grep -q "^FC release-create .*--tag v1.1.0" "$CALLS"
}

@test "un premier tag apres des publications sans tag : ses notes couvrent toutes les PR du projet" {
  "$SUT" publish run fleet/demo >/dev/null
  _fusion f-b b.txt "Ajoute B" 13
  run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local body; body="$(dest log -1 --format=%B main)"
  [[ "$body" == *"- Ajoute A (PR interne 12)"* && "$body" == *"- Ajoute B (PR interne 13)"* ]]
}

@test "un tag ANNOTE pose a la main sur une publication compte comme la release precedente" {
  "$SUT" publish run fleet/demo >/dev/null
  dest -c user.name=g -c user.email=g@g tag -a v0.9 -m "a la main" main
  _fusion f-b b.txt "Ajoute B" 13
  run "$SUT" publish run fleet/demo --tag v1.0.0
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local body; body="$(dest log -1 --format=%B main)"
  [[ "$body" == *"- Ajoute B (PR interne 13)"* && "$body" != *"Ajoute A"* ]]
}

@test "un tag invalide (tiret en tete, forme de ref) : refus" {
  for t in -rm v1..0 'v 1' v1.lock; do
    run "$SUT" publish run fleet/demo --tag "$t"
    [ "$status" -ne 0 ] || { echo "tag admis : $t"; return 1; }
  done
}

@test "MUR : le geste ne force rien — aucune forme de poussee forcee ou destructive dans son corps" {
  # continuation lines glued first: a `--force` on the line after `push … \` is still the push
  local body; body="$(sed -n '/^cmd_publish_run() {/,/^}/p' "$BATS_TEST_DIRNAME/../../bin/lcars" | sed -e ':a' -e '/\\$/N; s/\\\n//; ta')"
  [ -n "$body" ]
  refute grep -qE 'push[^|]*(-f\b|--force|--mirror|--delete|--prune|\+[^ ]*:refs|\+refs/(heads|tags))' <<<"$(grep -E 'push' <<<"$body")"
  # a DELETING refspec (`:refs/…`, empty source) is a destruction too
  refute grep -qE "push[^|]*(^|[[:space:]])[\"']?:refs/" <<<"$(grep -E 'push' <<<"$body")"
  grep -q 'push --atomic' <<<"$body"
  # the refspecs are an array: no element forces (`+src:dst`) nor deletes (`:dst`, empty source)
  grep -qE 'refs\+?=\(' <<<"$body"
  refute grep -qE 'refs\+?=\("?(\+|:refs/)' <<<"$body"
}
