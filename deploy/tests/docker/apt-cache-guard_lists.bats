#!/usr/bin/env bats
# bats file_tags=integration
# témoins de la garde du cache apt des jobs face à une liste périmée — un dépôt apt et un cache factices (apt_cache_double.py), un vrai apt-get avec la configuration apt des jobs, la garde jouée entière

load ../refute

GARDE="$BATS_TEST_DIRNAME/../../docker/apt-cache-guard.sh"
COMPOSE="$BATS_TEST_DIRNAME/../../docker/runner-compose.yml"
DOUBLE="$BATS_TEST_DIRNAME/../support/apt_cache_double.py"

# double <rôle> <nom> <racine> — un serveur sous $BATS_TEST_TMPDIR/<nom>, borné à 10 min, tué au teardown
double() {
  local d="$BATS_TEST_TMPDIR/$2" _
  mkdir -p "$d" "$3"; : > "$d/requests.jsonl"
  # fd 3 fermé : bats attend la fin de tout processus qui garde son descripteur
  timeout 600 python3 "$DOUBLE" "$1" "$d" "$3" 3>&- &
  echo $! >> "$BATS_TEST_TMPDIR/a-tuer"
  for _ in $(seq 1 50); do [[ -s "$d/port" ]] && break; sleep 0.1; done
  [[ -s "$d/port" ]] || { echo "double $2 : pas de port" >&2; return 1; }
}

# config_job <nom> → le contenu de configs.<nom> de runner-compose.yml, `$$` rendu `$` comme le fait compose
config_job() {
  python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["configs"][sys.argv[2]]["content"].replace("$$", "$"), end="")' "$COMPOSE" "$1"
}

# publier <version> — le dépôt de l'amont à cette version : un paquet, sa liste, et le Release qui
# annonce la taille et le SHA256 de chaque liste
publier() {
  local r="$REPO/dists/stable" deb="pool/l/lcars-temoin_$1_all.deb" f
  mkdir -p "$r/main/binary-amd64" "$REPO/pool/l"
  printf 'le paquet lcars-temoin, version %s\n' "$1" > "$REPO/$deb"
  printf 'Package: lcars-temoin\nVersion: %s\nArchitecture: all\nMaintainer: lcars <lcars@invalid>\nFilename: %s\nSize: %s\nSHA256: %s\nDescription: témoin, version %s\n\n' \
    "$1" "$deb" "$(stat -c %s "$REPO/$deb")" "$(sha256sum < "$REPO/$deb" | cut -d' ' -f1)" "$1" > "$r/main/binary-amd64/Packages"
  gzip -9nc "$r/main/binary-amd64/Packages" > "$r/main/binary-amd64/Packages.gz"
  { printf 'Origin: lcars\nSuite: stable\nCodename: stable\nDate: %s\nArchitectures: amd64\nComponents: main\nSHA256:\n' "$(date -uR)"
    for f in main/binary-amd64/Packages main/binary-amd64/Packages.gz; do
      printf ' %s %16d %s\n' "$(sha256sum < "$r/$f" | cut -d' ' -f1)" "$(stat -c %s "$r/$f")" "$f"
    done
  } > "$r/Release.tmp"
  mv "$r/Release.tmp" "$r/Release"
}

setup() {
  command -v apt-get >/dev/null || skip "apt-get absent de ce poste : le témoin joue un vrai apt-get"
  : > "$BATS_TEST_TMPDIR/a-tuer"
  REPO="$BATS_TEST_TMPDIR/depot"
  RANGES="$BATS_TEST_TMPDIR/ranges"
  publier 1
  double amont amont "$REPO"
  double cache cache "$RANGES"
  AMONT="http://127.0.0.1:$(cat "$BATS_TEST_TMPDIR/amont/port")"
  PORT_CACHE="$(cat "$BATS_TEST_TMPDIR/cache/port")"
  CACHE="http://127.0.0.1:$PORT_CACHE"
  # la configuration apt des jobs, telle que runner-compose.yml la pose — seule l'adresse du cache change :
  # lcars-apt-cache:3142 est ici la doublure, et le script de repli vit sous le dossier du témoin
  local apt="$BATS_TEST_TMPDIR/apt"
  mkdir -p "$apt/apt.conf.d" "$apt/lists/partial" "$apt/cache/archives/partial" "$BATS_TEST_TMPDIR/dl"
  : > "$apt/status"
  config_job apt-proxy-detect \
    | sed -e "s|/dev/tcp/lcars-apt-cache/3142|/dev/tcp/127.0.0.1/$PORT_CACHE|" -e "s|http://lcars-apt-cache:3142|$CACHE|" > "$apt/lcars-proxy-detect"
  chmod +x "$apt/lcars-proxy-detect"
  config_job apt-proxy | sed "s|\"/etc/apt/lcars-proxy-detect\"|\"$apt/lcars-proxy-detect\"|" > "$apt/apt.conf.d/01lcars-proxy"
  # ce qui est réécrit l'a bien été : sinon le témoin jouerait une autre configuration que celle des jobs
  grep -qxF "Acquire::http::Proxy-Auto-Detect \"$apt/lcars-proxy-detect\";" "$apt/apt.conf.d/01lcars-proxy"
  grep -qF "/dev/tcp/127.0.0.1/$PORT_CACHE" "$apt/lcars-proxy-detect"
  grep -qxF "  echo $CACHE" "$apt/lcars-proxy-detect"
  refute grep -q lcars-apt-cache "$apt/lcars-proxy-detect"
  # un apt à part : ses listes, son état et ses sources sous le dossier du témoin, rien de /etc/apt
  cat > "$apt/apt.conf" <<EOF
Dir::Etc::parts "$apt/apt.conf.d";
Dir::Etc::main "/nonexistent";
Dir::Etc::sourcelist "$apt/sources.list";
Dir::Etc::sourceparts "/nonexistent";
Dir::Etc::preferencesparts "/nonexistent";
Dir::State::Lists "$apt/lists";
Dir::State::status "$apt/status";
Dir::Cache "$apt/cache";
Debug::NoLocking "true";
Acquire::Languages "none";
APT::Architecture "amd64";
APT::Architectures { "amd64"; };
EOF
  echo "deb [trusted=yes] $AMONT/ stable main" > "$apt/sources.list"
  APT_CONFIG="$apt/apt.conf"
  SORTIE="$BATS_TEST_TMPDIR/garde.log"
  FAUX_CACHE="$BATS_TEST_TMPDIR/faux-cache"
  printf '#!/usr/bin/env bash\nexec sleep 300\n' > "$FAUX_CACHE"
  chmod +x "$FAUX_CACHE"
  GARDE_PID=""
}

teardown() {
  [[ -z "${GARDE_PID:-}" ]] || kill "$GARDE_PID" 2>/dev/null || true
  [[ -z "${GARDE_PID:-}" ]] || wait "$GARDE_PID" 2>/dev/null || true
  local p
  while read -r p; do kill "$p" 2>/dev/null || true; done < "$BATS_TEST_TMPDIR/a-tuer"
}

# apt_job <arguments d'apt-get…> — un apt-get avec la configuration des jobs, borné ; l'apt du poste
# n'a aucun proxy à lui (celui d'un pod ne sert que CONNECT, et détournerait la doublure)
apt_job() {
  env -u http_proxy -u HTTP_PROXY -u https_proxy -u HTTPS_PROXY -u no_proxy -u NO_PROXY APT_CONFIG="$APT_CONFIG" \
    timeout 60 apt-get -q "$@" 3>&- 2>&1
}

# garde_en_fond — la garde, un contrôle par seconde, ses requêtes bornées à 1 s
EVERY=1
TIMEOUT=1
garde_en_fond() {
  env LCARS_APT_CACHE_RUNNER="lcars-runner (lcars-runner-act-1)" LCARS_APT_CACHE_GUARD_URLS="$AMONT/dists/stable/Release" \
      LCARS_APT_CACHE_PROXY="$CACHE" LCARS_APT_CACHE_DIR="$RANGES" LCARS_APT_CACHE_GUARD_EVERY="$EVERY" \
      LCARS_APT_CACHE_GUARD_TIMEOUT="$TIMEOUT" LCARS_APT_CACHE_GUARD_PAUSE=300 \
      timeout 120 bash "$GARDE" "$FAUX_CACHE" > "$SORTIE" 2>&1 3>&- &
  GARDE_PID=$!
  echo "$GARDE_PID" >> "$BATS_TEST_TMPDIR/a-tuer"
}

# la borne écrite (apt-cache-guard.sh, runner-caches.md) : EVERY + TIMEOUT × (2 × requêtes de contrôle
# + suites rangées) secondes après que l'amont sert le bon fichier — ici une requête, une suite
borne() { echo $((EVERY + TIMEOUT * (2 * 1 + 1))); }

rangee() { echo "$RANGES/127.0.0.1:${AMONT##*:}/dists/stable/main/binary-amd64/Packages.gz"; }

# ⚖ 2026-11-23/24 : le cache a resservi des heures un Packages.gz que l'amont avait remplacé — « File has
# unexpected size (1125135 != 1125455). Mirror sync in progress? » sur les PR #339, #346, #347, #348 de
# lcars-fleet, « Hash Sum mismatch » sur la PR #504 d'als-app — jusqu'à ce qu'un humain retire l'entrée
# du cache à la main, runner par runner. La garde retire désormais d'elle-même ce que l'amont n'annonce plus.
@test "liste périmée dans le cache (l'amont sert le bon fichier) : un apt-get update des jobs lancé après la borne passe, sans humain ; la garde le trace, le .deb passe par le cache" {
  run apt_job update
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -f "$(rangee)" ]
  [ -f "$(rangee).head" ]
  # l'amont publie une nouvelle version : le cache garde l'ancienne liste, et la resert
  publier 1.1
  rm -rf "$BATS_TEST_TMPDIR/apt/lists/"*; mkdir -p "$BATS_TEST_TMPDIR/apt/lists/partial"
  run apt_job update
  [ "$status" -ne 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"File has unexpected size"* ]] || { echo "$output"; return 1; }
  [ "$(jq -r 'select(.path | endswith("/Packages.gz")) | .served' "$BATS_TEST_TMPDIR/cache/requests.jsonl" | tail -n 1)" = cache ]
  # la garde, sans personne ; le second update, après la borne
  garde_en_fond
  sleep "$(borne)"
  run apt_job update
  [ "$status" -eq 0 ] || { echo "$output"; echo "--- garde :"; cat "$SORTIE"; return 1; }
  [ "$(jq -r 'select(.path | endswith("/Packages.gz")) | .served' "$BATS_TEST_TMPDIR/cache/requests.jsonl" | tail -n 1)" = amont ]
  cmp -s "$(rangee)" "$REPO/dists/stable/main/binary-amd64/Packages.gz"
  # la trace : la date, le runner, l'URL du fichier, ce que le cache tenait et ce que l'amont annonce
  local avant apres
  avant="$(stat -c %s "$REPO/dists/stable/main/binary-amd64/Packages.gz")"
  grep -qE "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z lcars-apt-cache, runner lcars-runner \(lcars-runner-act-1\) : $AMONT/dists/stable/main/binary-amd64/Packages.gz : [0-9]+ octets, sha256 [0-9a-f]{64} dans le cache, l'amont annonce $avant octets, sha256 [0-9a-f]{64} — retiré du cache" "$SORTIE" \
    || { cat "$SORTIE"; return 1; }
  # retirée une fois : la liste reprise à l'amont n'est plus touchée
  apres="$(grep -c 'retiré du cache' "$SORTIE")"
  sleep "$(borne)"
  [ "$(grep -c 'retiré du cache' "$SORTIE")" -eq "$apres" ]
  # rien de plus en direct : le paquet passe par le cache, et l'amont n'a vu aucune requête d'apt lui-même
  cd "$BATS_TEST_TMPDIR/dl" || return 1
  run apt_job download lcars-temoin
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -f "$BATS_TEST_TMPDIR/dl/lcars-temoin_1.1_all.deb" ]
  [ "$(jq -r 'select(.path | endswith(".deb")) | .path' "$BATS_TEST_TMPDIR/cache/requests.jsonl")" = "$AMONT/pool/l/lcars-temoin_1.1_all.deb" ]
  [ "$(jq -r 'select(.agent | test("APT")) | .path' "$BATS_TEST_TMPDIR/amont/requests.jsonl")" = "" ]
}

@test "l'amont ne sert plus la suite : la garde ne retire rien du cache" {
  run apt_job update
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  publier 1.1
  # l'amont répond 404 : le Release que la garde lirait en direct n'est plus servi
  rm -rf "$REPO/dists"
  local avant; avant="$(find "$RANGES" -type f | sort | xargs sha256sum)"
  garde_en_fond
  sleep "$(borne)"
  [ "$(find "$RANGES" -type f | sort | xargs sha256sum)" = "$avant" ]
  refute grep -q 'retiré du cache' "$SORTIE"
}

@test "une liste que le cache écrit encore (plus courte que son .head) est laissée au cache" {
  run apt_job update
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  publier 1.1
  # le cache en reçoit la nouvelle version : son .head la dit déjà entière, le fichier n'en a qu'une part
  local f; f="$(rangee)"
  printf 'HTTP/1.1 200 OK\r\nContent-Length: %s\r\nX-Original-Source: %s\r\n\r\n' \
    "$(stat -c %s "$REPO/dists/stable/main/binary-amd64/Packages.gz")" "$AMONT/dists/stable/main/binary-amd64/Packages.gz" > "$f.head"
  head -c 10 "$REPO/dists/stable/main/binary-amd64/Packages.gz" > "$f"
  garde_en_fond
  sleep "$(borne)"
  [ -f "$f" ]
  [ "$(stat -c %s "$f")" -eq 10 ]
  refute grep -q 'binary-amd64/Packages.gz : .* retiré du cache' "$SORTIE"
}

@test "une annonce de l'amont qui sortirait de la suite n'est pas suivie" {
  run apt_job update
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local hors="$RANGES/127.0.0.1:${AMONT##*:}/dists/temoin-hors-suite"
  printf 'à garder\n' > "$hors"
  printf ' %064d %16d ../temoin-hors-suite\n' 0 1 >> "$REPO/dists/stable/Release"
  garde_en_fond
  sleep "$(borne)"
  [ "$(cat "$hors")" = "à garder" ]
}
