defmodule Fleet.Project.TemplateCiRailTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir

  @moduledoc """
  Le rail CI du gabarit de projet : `.gitea/workflows/ci.yml` et `scripts/ci/` (l'instrument de
  mesure, le socle, les recettes venues de ci-banc, leur mode d'emploi). Les scripts sont ceux de
  ci-banc `83f8ac9` aux seules directives shellcheck près, sauf `recettes/rust.sh`, dont la
  référence est ce gabarit depuis #396 (la cible déclarée de `rust-toolchain.toml`, décision de
  l'architecte du 27/11), `recettes/apt.sh`, depuis #420 (la somme de l'entrée ne lit pas ses
  `__pycache__/`), `recettes/sysroot.sh`, écrite par lcars-fleet depuis #446, et `amorce.sh`, le
  step d'avant le checkout écrit par lcars-fleet depuis #474, qui n'ont pas de référence dans
  ci-banc ; `rust.sh` accepte telles quelles les déclarations Rust en service (asterion, als-app)
  et range la `rust-std` d'une cible déclarée ; l'entrée d'`apt.sh` reste valide après l'import
  d'un de ses modules python, toute autre écriture la rend invalide, et sa clé et sa somme sont
  celles d'avant pour un jeu sans `__pycache__/` ; l'entrée de `sysroot.sh` a une clé qui ne lit
  pas l'image, se relit à chaud sans apt-get, dpkg-deb ni curl, reste inerte pour l'hôte, n'est
  publiée qu'une fois par deux préparations en course, et chacune de ses gardes rougit ; l'entrée
  de l'amorce a une clé qui lit les versions de l'image et la déclaration, se pose à chaud sans
  index ni téléchargement, par les `.deb` de l'entrée et sans source, n'est publiée qu'une fois
  par deux préparations en course, et chacune de ses gardes rougit ; chaque chemin qui pose le
  `ci.yml` pose aussi `scripts/ci/` ; la garde du `ci.yml` rougit sur une action de setup ou
  `actions/cache` ; la posture de la carte est imprimée sous les deux cartes. Les steps sont joués
  par leur `shell:` dans le dépôt posé, `rust.sh` derrière des doublures du réseau et de l'hôte,
  `apt.sh` et `sysroot.sh` derrière celles d'apt-get, de dpkg-deb (et de curl pour `sysroot.sh`)
  et de l'hôte, sur de fausses images, et le step de l'amorce, le texte entre ses marques,
  derrière celles d'apt-get, d'apt-cache, de dpkg-deb et de dpkg : ce harnais ne reproduit pas le
  runner, ni ce que la forge répond, ni la résolution d'apt, ni dpkg.
  """

  alias Fleet.Project.Onboard.Scaffold

  @face "priv/catalogue/project_template/main"

  # Les empreintes des scripts livrés, et celles de ci-banc 83f8ac9 (son `SHA256SUMS`, copié
  # dans l'atelier de lcars-fleet). L'écart entre les deux : les lignes de directive shellcheck
  # ajoutées pour le plancher de `runtime/test/shell_gate.sh` (arbitrage de l'architecte sur
  # #380), données ici telles qu'elles commencent, indentation comprise ; et les scripts de
  # `@own_reference`, dont la référence est l'empreinte livrée, celle de ce gabarit. Un script de
  # `@not_in_ci_banc` n'a pas de ligne ici : ci-banc ne l'a jamais porté.
  @shipped """
  8a4715b52331782b5513ff90d252e2389d21042fee8de202fa9d46567832f031  scripts/ci/mesure.sh
  bb740d024ba5b32105763933733fa7a235160fc4f6cceb1c75d3cf594807f39b  scripts/ci/socle.sh
  994076d5ec109c441c8788e79dcc9e3e450f1a37c52ffeb7fcb5a0441fdc585b  scripts/ci/recettes/apt.sh
  130437704c177f2a2c4bbc1249cb2042ffbd1ff487987a29099ff883e318c476  scripts/ci/recettes/bats.sh
  abffed67b513e33132428e5737838412fa232c21ee81e615c89dff5a7fedbc63  scripts/ci/recettes/elixir.sh
  2e3b6678d3cf827b066d86e63b5cbc3b043911e361dae8b59c31c2ebfa28b04a  scripts/ci/recettes/go.sh
  ead245093904d60a93bd7b0e9e5e86d09512f249a75e29791f154e886a34242a  scripts/ci/recettes/idf.sh
  006cf42bc93cd6abebf6e54fa0ec54d1c460cf2e8840d9d1b27dc28c7ac1cc02  scripts/ci/recettes/java.sh
  7c5ec224606b29cd2ef2b70c9c62ac1ed258901d3543ef3f0406af3c4c06f046  scripts/ci/recettes/node.sh
  aee711da5b02c021dba0b4ce9b2c136d27713c61dd89b13fe7f21abcfa058bfd  scripts/ci/recettes/python.sh
  32ae61b539e82e58a6909c96f281f9b07f51cf33918b7a9a86c4bb79f1084ab1  scripts/ci/recettes/rust.sh
  ba9ed15265c0644ae0136e5f04c58148de1929f2f5326307dec34b25736a1cda  scripts/ci/recettes/sysroot.sh
  a0c2f6a0288353626e3c159e94dd8ae60d61987157730b44a01c343647014345  scripts/ci/amorce.sh
  """

  @ci_banc_83f8ac9 """
  8a4715b52331782b5513ff90d252e2389d21042fee8de202fa9d46567832f031  scripts/ci/mesure.sh
  618cfa929c3050c7561b81851dc8974dba8a472551f78e1460cf68b9893610a7  scripts/ci/socle.sh
  7924ad3339ea593c0833797d05dd3c35e21d12aa9642c78897f45950ed6971e5  scripts/ci/recettes/apt.sh
  130437704c177f2a2c4bbc1249cb2042ffbd1ff487987a29099ff883e318c476  scripts/ci/recettes/bats.sh
  883cddc8282524e0427d2295e61c377cfd96a6ff4cadc19cfaa54189d02d96fd  scripts/ci/recettes/elixir.sh
  2e3b6678d3cf827b066d86e63b5cbc3b043911e361dae8b59c31c2ebfa28b04a  scripts/ci/recettes/go.sh
  820e5fccfba81575b45c5c48143088a887d9ca21f76d0fdec47fc5b319b9a7d0  scripts/ci/recettes/idf.sh
  006cf42bc93cd6abebf6e54fa0ec54d1c460cf2e8840d9d1b27dc28c7ac1cc02  scripts/ci/recettes/java.sh
  7c5ec224606b29cd2ef2b70c9c62ac1ed258901d3543ef3f0406af3c4c06f046  scripts/ci/recettes/node.sh
  aee711da5b02c021dba0b4ce9b2c136d27713c61dd89b13fe7f21abcfa058bfd  scripts/ci/recettes/python.sh
  5794f1eb86058ee28a3ab3d0b8f739e3b50a0e0f0139d1a64b2b8763a684c290  scripts/ci/recettes/rust.sh
  """

  @added %{
    "scripts/ci/socle.sh" => ["# shellcheck shell=bash #", "    # shellcheck disable=SC2164 #"],
    "scripts/ci/recettes/elixir.sh" => [
      "    # shellcheck source=/dev/null #",
      "  # shellcheck disable=SC2209 #"
    ],
    "scripts/ci/recettes/idf.sh" => ["  # shellcheck disable=SC2034 #"]
  }

  # Les scripts qui divergent de ci-banc 83f8ac9 : `rust.sh` pose la cible déclarée de
  # `rust-toolchain.toml` depuis #396 (décision de l'architecte du 27/11, sur l'ordre du
  # capitaine ; l'architecte transmet le diff à ci-banc) ; `apt.sh` ne compte plus les
  # `__pycache__/` dans la somme de son entrée depuis #420 (l'architecte en informe ci-banc après
  # la fusion). Leur ligne de `@ci_banc_83f8ac9` reste celle de ci-banc : le point de départ.
  # `sysroot.sh` est écrite par lcars-fleet (#446, depuis la preuve de concept de l'exploration
  # #397) : sa référence est ce gabarit dès sa première ligne, et elle n'a pas de point de départ
  # dans ci-banc (`@not_in_ci_banc`). `amorce.sh`, le step d'avant le checkout, est écrit par
  # lcars-fleet (#474, depuis le travail de #450) : de même.
  @own_reference [
    "scripts/ci/recettes/apt.sh",
    "scripts/ci/recettes/rust.sh",
    "scripts/ci/recettes/sysroot.sh",
    "scripts/ci/amorce.sh"
  ]
  @not_in_ci_banc ["scripts/ci/recettes/sysroot.sh", "scripts/ci/amorce.sh"]

  defp sums(text) do
    for line <- String.split(text, "\n", trim: true), into: %{} do
      [sum, rel] = String.split(line, "  ", parts: 2)
      {rel, sum}
    end
  end

  @guide "scripts/ci/README.md"

  defp face_path(rel), do: Path.join([File.cwd!(), @face, rel])
  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp template_rail_files do
    root = Path.join(File.cwd!(), @face)

    root
    |> Path.join("scripts/ci/**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, root))
    |> Enum.sort()
  end

  defp read_wf(dir) do
    {:ok, wf} = YamlElixir.read_from_file(Path.join(dir, ".gitea/workflows/ci.yml"))
    wf
  end

  defp steps(wf), do: get_in(wf, ["jobs", "no-harness-yet", "steps"])
  defp step(wf, name), do: Enum.find(steps(wf), &(&1["name"] == name))

  defp rail(tmp, name, opts \\ []) do
    dir = Path.join(tmp, name)
    File.mkdir_p!(dir)
    assert {:ok, _} = Scaffold.ci_workflows(dir, name, opts)
    dir
  end

  # Un step joué comme le runner le joue : son `shell:` (`{0}` est le fichier du script), depuis
  # la racine du dépôt posé. `BANC_MESURE_DIR` garde les points de mesure hors de `/dev/shm`.
  defp run_step(tmp, dir, step, env \\ []) do
    script = Path.join(tmp, "step-#{System.unique_integer([:positive])}.sh")
    File.write!(script, step["run"])
    [cmd | args] = step["shell"] |> String.replace("{0}", script) |> String.split(" ", trim: true)

    base = [
      {"GITHUB_REPOSITORY", "o/p"},
      {"GITHUB_JOB", "no-harness-yet"},
      {"BANC_MESURE_DIR", script <> ".mesure"}
    ]

    System.cmd(cmd, args, cd: dir, env: base ++ env, stderr_to_stdout: true)
  end

  # Une ligne de shell qui n'est pas un commentaire.
  defp code_lines(text) do
    text
    |> String.split("\n")
    |> Enum.reject(&(String.trim_leading(&1) |> String.starts_with?("#")))
  end

  describe "scripts/ci : ceux de ci-banc 83f8ac9, sauf rust.sh, apt.sh, sysroot.sh, amorce.sh" do
    test "scripts/ci : instrument, socle, dix recettes, amorce, mode d'emploi, rien d'autre" do
      assert template_rail_files() == Enum.sort([@guide | Map.keys(sums(@shipped))])
    end

    test "chaque script : son empreinte, et celle de sa référence sans les directives ajoutées" do
      ci_banc = sums(@ci_banc_83f8ac9)
      assert Map.keys(ci_banc) == Map.keys(sums(@shipped)) -- @not_in_ci_banc

      for rel <- @not_in_ci_banc do
        assert rel in @own_reference,
               "#{rel} n'a pas de ligne ci-banc : sa référence est ce gabarit"

        refute Map.has_key?(ci_banc, rel)
      end

      for rel <- @own_reference -- @not_in_ci_banc do
        assert sha256(File.read!(face_path(rel))) != ci_banc[rel],
               "#{rel} est revenu à ci-banc 83f8ac9 : le retirer de @own_reference"
      end

      for {rel, shipped} <- sums(@shipped) do
        bytes = File.read!(face_path(rel))
        assert sha256(bytes) == shipped, "#{rel} : empreinte changée"
      end

      for {rel, _} <- sums(@shipped), rel not in @own_reference do
        added = Map.get(@added, rel, [])
        bytes = File.read!(face_path(rel))

        lines = String.split(bytes, "\n")
        kept = Enum.reject(lines, fn l -> Enum.any?(added, &String.starts_with?(l, &1)) end)

        assert length(lines) - length(kept) == length(added),
               "#{rel} : les directives ajoutées ne sont pas exactement celles-ci"

        assert sha256(Enum.join(kept, "\n")) == ci_banc[rel],
               "#{rel} : hors des directives shellcheck, le script s'écarte de ci-banc 83f8ac9"
      end
    end

    test "aucun script ne nomme ci-banc hors de ses commentaires : rien n'en vient au run" do
      for rel <- Map.keys(sums(@shipped)) do
        lines = rel |> face_path() |> File.read!() |> code_lines()
        offenders = Enum.filter(lines, &(&1 =~ "ci-banc"))
        assert offenders == [], "#{rel} : #{inspect(offenders)}"
      end
    end
  end

  # ── rust.sh : la cible déclarée, et les déclarations Rust en service ──
  #
  # Les déclarations d'asterion (`rusterion/`, à `7cb535b03`) et d'als-app (`proto/`, à
  # `7f65b8b6c`), copiées par lcars-fleet le 27/11 (`sources/formes-rust-2026-11-27/` de son
  # atelier ; le premier test vérifie leurs empreintes, celles de son `SHA256SUMS`). Leur
  # `rust-version` est le même, `@rust_version`. La recette doit les accepter telles quelles et
  # poser les entrées qu'elle posait avant les cibles.
  @asterion_toolchain ~S"""
  # The toolchain of the tests of the workspace, with clippy and rustfmt: the CI takes it from here
  # (`scripts/ci/recettes/rust.sh`), with the minimum version of `rust-version` in `Cargo.toml`, each
  # component checked against `sommes-ci`. A cargo of rustup reads it too: in a pod, whose toolchain
  # has neither clippy nor rustfmt, cargo runs under RUSTUP_AUTO_INSTALL=0 (CLAUDE.md).
  [toolchain]
  channel = "1.100.0"
  profile = "minimal"
  components = ["clippy", "rustfmt"]
  """

  @asterion_sommes ~S"""
  # The checksums of the Rust toolchains which the CI takes (scripts/ci/recettes/rust.sh): the one of
  # rust-toolchain.toml, and the minimum version of the rust-version of Cargo.toml. One line per
  # component, `rust <version> <triple> <component> <sha256>`: the xz_hash of the component in
  # https://static.rust-lang.org/dist/channel-rust-<version>.toml (clippy and rustfmt are named
  # clippy-preview and rustfmt-preview there).
  rust 1.100.0 x86_64-unknown-linux-gnu rustc f1d0b1dec81dab6f523cd098507763487b0d4bd7fd2c87582f154128719be03b
  rust 1.100.0 x86_64-unknown-linux-gnu cargo 7e29ce07d7c6e92d1826870575ba27d57fff6cb3e754aa57d99099cb88fab35d
  rust 1.100.0 x86_64-unknown-linux-gnu rust-std 4591b6486594ded52ecd6135db95bf9355bbd3ca7a380888b141528bbcf9a5d4
  rust 1.100.0 x86_64-unknown-linux-gnu clippy 0d18df3bff6c852ef8243727fed075ecb33dbf93b8ab8c138c2f45e3f270102a
  rust 1.100.0 x86_64-unknown-linux-gnu rustfmt 4c9389e4722b16499e5d47d89837ec84a4ef755f105ed2a84c038156064e01ab
  rust 1.85.0 x86_64-unknown-linux-gnu rustc 7436f13797475082cd87aa65547449e01659d6a810b4cd5f8aedc48bb9f89dfb
  rust 1.85.0 x86_64-unknown-linux-gnu cargo 0aff33b57b0e0b102d762a2b53042846c1ca346cff4b7bd96b5c03c9e8e51d81
  rust 1.85.0 x86_64-unknown-linux-gnu rust-std 285e105d25ebdf501341238d4c0594ecdda50ec9078f45095f793a736b1f1ac2
  """

  @als_toolchain ~S"""
  [toolchain]
  channel = "1.100.0"
  profile = "minimal"
  components = ["clippy"]
  """

  @als_sommes ~S"""
  # Les composants des toolchains Rust que la recette de la CI (scripts/ci/recettes/rust.sh) télécharge pour proto/ : une
  # ligne par composant et par architecture du runner. La somme est le `xz_hash` du composant dans
  # https://static.rust-lang.org/dist/channel-rust-<version>.toml.
  #
  # Les tests et clippy : le `channel` de rust-toolchain.toml.
  rust 1.100.0 x86_64-unknown-linux-gnu rustc f1d0b1dec81dab6f523cd098507763487b0d4bd7fd2c87582f154128719be03b
  rust 1.100.0 x86_64-unknown-linux-gnu cargo 7e29ce07d7c6e92d1826870575ba27d57fff6cb3e754aa57d99099cb88fab35d
  rust 1.100.0 x86_64-unknown-linux-gnu rust-std 4591b6486594ded52ecd6135db95bf9355bbd3ca7a380888b141528bbcf9a5d4
  rust 1.100.0 x86_64-unknown-linux-gnu clippy 0d18df3bff6c852ef8243727fed075ecb33dbf93b8ab8c138c2f45e3f270102a
  rust 1.100.0 aarch64-unknown-linux-gnu rustc fcbfa5b8a0cb28f0c4edfb6dda6910ee910993db31f05258613f5cd5b851263a
  rust 1.100.0 aarch64-unknown-linux-gnu cargo d07ee80eb6ba3c5845c554ac88086e1ff5d63f83d99c3c09cb32504cbedd6844
  rust 1.100.0 aarch64-unknown-linux-gnu rust-std c73f62fbe5d837f9807ed9e0076575dd8d3475c79af2b30e3570d328e6713f8f
  rust 1.100.0 aarch64-unknown-linux-gnu clippy 941f71acaf2a181d66776b3b889b72d64a90cc405b8f6c41a4b5ac8cd99a36b1
  # La MSRV, le `rust-version = "1.85"` de Cargo.toml, à sa dernière version corrective.
  rust 1.85.1 x86_64-unknown-linux-gnu rustc 92a5c532b9e87912190128704e0d65825912e3b08a6ee9203c4068d6d1df62c4
  rust 1.85.1 x86_64-unknown-linux-gnu cargo 7373132c13e394755d15f01bda4374af59b4daef01b12a83cb3df3f3be38e289
  rust 1.85.1 x86_64-unknown-linux-gnu rust-std 0aaeffba85359503f874315cd08e0ae8490275d14b41470d36d4fa57fd085916
  rust 1.85.1 aarch64-unknown-linux-gnu rustc 43442726ae9549bdff87984322dd0cc48207584ece41e4b042f64f919bbe96b4
  rust 1.85.1 aarch64-unknown-linux-gnu cargo 87063b4fae710c282e778dfe80effb77ca4bc6c0b94080e7b6b635a13f111ebf
  rust 1.85.1 aarch64-unknown-linux-gnu rust-std 760fa132058ed45a67d0cd7d04638fde86fd26adc563dff1a3e6d97d300446ff
  """

  @rust_version ~s(rust-version = "1.85"\n)
  @pi_target ~s(targets = ["aarch64-unknown-linux-gnu"]\n)

  # Les doublures de la recette, en tête de son `PATH` : le réseau et l'hôte. Le faux curl rend,
  # pour `<composant>-<version>-<triple>.tar.xz`, une archive dont l'`install.sh` pose sous le
  # `--prefix` le témoin `lib/rustlib/<triple>/lib/<composant>`, et un `bin/rustc` ou `bin/cargo`
  # qui dit sa version ; il note l'URL. Son archive n'est pas compressée : le faux xz la passe
  # telle quelle. Le faux sha256sum note chaque somme que la recette vérifie (`-c`) et la tient
  # pour bonne : une somme déclarée ne peut pas être celle d'une fausse archive. `FAUX_VIDE` nomme
  # le paquet dont l'`install.sh` ne pose rien.
  @fake_rust_curl ~S"""
  #!/usr/bin/env bash
  set -eu
  out="" url=""
  while [ $# -gt 0 ]; do
    case "$1" in
      -o) out="$2"; shift 2 ;;
      --retry | --max-time) shift 2 ;;
      -*) shift ;;
      *) url="$1"; shift ;;
    esac
  done
  printf '%s\n' "$url" >>"$FAUX_JOURNAL/curl"
  p=$(basename "$url" .tar.xz)
  [[ "$p" =~ ^(.+)-([0-9]+\.[0-9]+\.[0-9]+)-(.+)$ ]] || exit 22
  comp="${BASH_REMATCH[1]}" v="${BASH_REMATCH[2]}" t="${BASH_REMATCH[3]}"
  w=$(mktemp -d "$FAUX_JOURNAL/archive.XXXXXX")
  mkdir "$w/$p"
  if [ "$p" = "${FAUX_VIDE:-}" ]; then
    echo 'exit 0' >"$w/$p/install.sh"
  else
    cat >"$w/$p/install.sh" <<FIN
  for a in "\$@"; do case "\$a" in --prefix=*) d="\${a#--prefix=}" ;; esac; done
  mkdir -p "\$d/bin" "\$d/lib/rustlib/$t/lib"
  touch "\$d/lib/rustlib/$t/lib/$comp"
  case "$comp" in
    rustc | cargo)
      printf '#!/bin/sh\necho "$comp $v (faux)"\n' >"\$d/bin/$comp"
      chmod +x "\$d/bin/$comp"
      ;;
  esac
  FIN
  fi
  tar -cf "$out" -C "$w" "$p"
  rm -rf "$w"
  """

  @fake_xz ~S"""
  #!/bin/sh
  exec cat
  """

  @fake_sha256sum ~S"""
  #!/usr/bin/env bash
  case " $* " in
    *" -c "*) cat >>"$FAUX_JOURNAL/sommes" ;;
    *) exec "$VRAI_SHA256SUM" "$@" ;;
  esac
  """

  @fake_uname ~S"""
  #!/bin/sh
  echo "$FAUX_ARCH"
  """

  @dist "https://static.rust-lang.org/dist/"
  @x86 "x86_64-unknown-linux-gnu"
  @pi "aarch64-unknown-linux-gnu"
  @minimal ~w(rustc cargo rust-std)

  # Les empreintes des copies (le `SHA256SUMS` de `sources/formes-rust-2026-11-27/`).
  @formes_sha256sums """
  dc83b1b8fc5908221d0c51ce480f48083d8a975ca2e23bd6cc0cd6cb6db912a7  asterion-rust-toolchain.toml
  91be7afeef1a9cfb2e532e5402d00a8183f1e47c5982c203ba9d9d3375c03df1  asterion-rust-version.txt
  f7859169f9da6efc09f1608c1b2205b84839e8ba43e6527a13d22d69c01f86d1  asterion-sommes-ci
  c2becc26376045534528ba597a4ab19da5a9723581667df84adbeef4eb1fe7f0  als-app-rust-toolchain.toml
  91be7afeef1a9cfb2e532e5402d00a8183f1e47c5982c203ba9d9d3375c03df1  als-app-rust-version.txt
  dc74524d6f88e069d0c549e2470360b2275a73be3b2913829e7988416e8af659  als-app-sommes-ci
  """

  # Une forme en service : son `rust-toolchain.toml`, son `sommes-ci`, et les composants de sa
  # toolchain des tests.
  defp forme("asterion") do
    {@asterion_toolchain, @asterion_sommes, ~w(rustc cargo rust-std clippy rustfmt)}
  end

  defp forme("als-app"), do: {@als_toolchain, @als_sommes, ~w(rustc cargo rust-std clippy)}

  defp fake_bin(tmp) do
    bin = Path.join(tmp, "faux-bin")
    File.mkdir_p!(bin)

    for {name, body} <- [
          {"curl", @fake_rust_curl},
          {"xz", @fake_xz},
          {"sha256sum", @fake_sha256sum},
          {"uname", @fake_uname}
        ] do
      path = Path.join(bin, name)
      File.write!(path, body)
      File.chmod!(path, 0o755)
    end

    bin
  end

  defp crate(tmp, name, toolchain, sommes) do
    dir = Path.join(tmp, name)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "rust-toolchain.toml"), toolchain)
    cargo = ~s([package]\nname = "essai"\nversion = "0.1.0"\n) <> @rust_version
    File.write!(Path.join(dir, "Cargo.toml"), cargo)
    File.write!(Path.join(dir, "sommes-ci"), sommes)
    dir
  end

  # `rust.sh rust <crate>`, joué comme le step « Outils — Rust » sur un hôte `arch`, sous la
  # racine de cache `cache`, avec les doublures : sa sortie, son code, les URL demandées, les
  # sommes vérifiées, et ce qu'il a publié par `$GITHUB_PATH` et `$GITHUB_ENV`.
  defp rust_recipe(tmp, crate, arch, cache, opts \\ []) do
    j = Path.join(tmp, "journal-#{System.unique_integer([:positive])}")
    files = for f <- ~w(curl sommes path env), into: %{}, do: {f, Path.join(j, f)}
    File.mkdir_p!(j)
    File.mkdir_p!(cache)
    Enum.each(files, fn {_, path} -> File.write!(path, "") end)
    real_sha256sum = System.find_executable("sha256sum")

    env = [
      {"PATH", fake_bin(tmp) <> ":" <> System.get_env("PATH")},
      {"HOME", tmp},
      {"FAUX_JOURNAL", j},
      {"FAUX_ARCH", arch},
      {"FAUX_VIDE", Keyword.get(opts, :empty, "")},
      {"VRAI_SHA256SUM", real_sha256sum},
      {"LCARS_CI_CACHE_DIR", cache},
      {"GITHUB_REPOSITORY", "o/p"},
      {"GITHUB_PATH", files["path"]},
      {"GITHUB_ENV", files["env"]},
      {"RUNNER_TEMP", tmp},
      {"CARGO_HOME", nil}
    ]

    recipe = face_path("scripts/ci/recettes/rust.sh")
    {out, code} = System.cmd("bash", [recipe, "rust", crate], env: env, stderr_to_stdout: true)
    read = fn f -> files[f] |> File.read!() |> String.split("\n", trim: true) end

    %{
      out: out,
      code: code,
      curl: read.("curl"),
      sommes: read.("sommes"),
      path: read.("path"),
      env: read.("env")
    }
  end

  # La somme que `sommes` déclare pour ce composant.
  defp declared(sommes, version, triple, comp) do
    found =
      Enum.find_value(String.split(sommes, "\n"), fn line ->
        case String.split(line) do
          ["rust", ^version, ^triple, ^comp, sha] -> sha
          _ -> nil
        end
      end)

    found || flunk("pas de rust #{version} #{triple} #{comp} déclaré")
  end

  # Le nom de l'entrée d'une toolchain de l'hôte telle que la recette la nommait avant les cibles,
  # et son témoin `.sommes` : `<version>-<triple>-<16>`, les 16 premiers chiffres de la somme de
  # la liste triée des lignes « <composant> <sha256> », fin de ligne comprise.
  defp toolchain_entry(sommes, version, triple, comps) do
    lines = Enum.map(comps, &"#{&1} #{declared(sommes, version, triple, &1)}")
    body = (lines |> Enum.sort() |> Enum.join("\n")) <> "\n"
    {"#{version}-#{triple}-#{binary_part(sha256(body), 0, 16)}", body}
  end

  # Les archives de ces composants, chacune avec sa somme déclarée.
  defp archives(sommes, version, triple, comps) do
    for c <- comps, into: %{} do
      {"#{c}-#{version}-#{triple}.tar.xz", declared(sommes, version, triple, c)}
    end
  end

  # Ce que le run a téléchargé est exactement `expected`, chaque archive vérifiée contre sa somme.
  defp assert_fetched(run, expected) do
    assert Enum.all?(run.curl, &String.starts_with?(&1, @dist)), run.out
    assert Enum.sort(Enum.map(run.curl, &Path.basename/1)) == Enum.sort(Map.keys(expected))
    checked = Enum.map(run.sommes, &(&1 |> String.split("  ", parts: 2) |> hd()))
    assert Enum.sort(checked) == Enum.sort(Map.values(expected))
  end

  describe "rust.sh : les déclarations en service, et la cible déclarée" do
    test "les déclarations d'asterion et d'als-app sont les copies du 27/11, à l'octet" do
      copies = %{
        "asterion-rust-toolchain.toml" => @asterion_toolchain,
        "asterion-rust-version.txt" => @rust_version,
        "asterion-sommes-ci" => @asterion_sommes,
        "als-app-rust-toolchain.toml" => @als_toolchain,
        "als-app-rust-version.txt" => @rust_version,
        "als-app-sommes-ci" => @als_sommes
      }

      for {name, sum} <- sums(@formes_sha256sums), do: assert(sha256(copies[name]) == sum, name)
    end

    test "asterion et als-app, telles quelles : les entrées d'avant les cibles, puis relues", %{
      tmp_dir: tmp
    } do
      for {name, arch, msrv} <- [
            {"asterion", "x86_64", "1.85.0"},
            {"als-app", "x86_64", "1.85.1"},
            {"als-app", "aarch64", "1.85.1"}
          ] do
        {toolchain, sommes, comps} = forme(name)
        triple = "#{arch}-unknown-linux-gnu"
        dir = crate(tmp, "#{name}-#{arch}", toolchain, sommes)
        cache = Path.join(tmp, "cache-#{name}-#{arch}")
        root = Path.join(cache, "o/p/rust")
        {tests, tests_sommes} = toolchain_entry(sommes, "1.100.0", triple, comps)
        {min, _} = toolchain_entry(sommes, msrv, triple, @minimal)
        tests_archives = archives(sommes, "1.100.0", triple, comps)
        min_archives = archives(sommes, msrv, triple, @minimal)

        cold = rust_recipe(tmp, dir, arch, cache)
        assert cold.code == 0, cold.out
        assert_fetched(cold, Map.merge(tests_archives, min_archives))
        assert cold.path == [Path.join([root, tests, "bin"])], cold.out
        assert cold.env == ["RUST_MSRV_TOOLCHAIN=" <> Path.join(root, min)]
        assert File.read!(Path.join([root, tests, ".sommes"])) == tests_sommes
        assert Enum.sort(File.ls!(root)) == Enum.sort([tests, min])

        warm = rust_recipe(tmp, dir, arch, cache)
        assert warm.code == 0, warm.out
        assert warm.curl == []
        assert length(String.split(warm.out, "en cache, rien de téléchargé")) == 3, warm.out
        assert {warm.path, warm.env} == {cold.path, cold.env}
      end
    end

    test "une cible déclarée : sa rust-std dans la toolchain des tests, rangée une fois", %{
      tmp_dir: tmp
    } do
      {toolchain, sommes, comps} = forme("als-app")
      dir = crate(tmp, "pi", toolchain <> @pi_target, sommes)
      cache = Path.join(tmp, "cache")
      root = Path.join(cache, "o/p/rust")
      {host_only, _} = toolchain_entry(sommes, "1.100.0", @x86, comps)
      {min, _} = toolchain_entry(sommes, "1.85.1", @x86, @minimal)

      expected =
        archives(sommes, "1.100.0", @x86, comps)
        |> Map.merge(archives(sommes, "1.100.0", @pi, ["rust-std"]))
        |> Map.merge(archives(sommes, "1.85.1", @x86, @minimal))

      cold = rust_recipe(tmp, dir, "x86_64", cache)
      assert cold.code == 0, cold.out
      assert_fetched(cold, expected)

      [bin] = cold.path
      tests = Path.dirname(bin)
      pi_std = declared(sommes, "1.100.0", @pi, "rust-std")
      assert Path.dirname(tests) == root
      assert Path.basename(tests) =~ ~r/^1\.100\.0-x86_64-unknown-linux-gnu-[0-9a-f]{16}$/
      refute Path.basename(tests) == host_only, "la cible n'a pas changé l'entrée"
      assert File.exists?(Path.join(tests, "lib/rustlib/#{@pi}/lib/rust-std"))
      assert File.exists?(Path.join(tests, "lib/rustlib/#{@x86}/lib/rust-std"))
      assert File.read!(Path.join(tests, ".sommes")) =~ pi_std
      said = "cible #{@pi} (rust-toolchain.toml) : sa rust-std est dans #{tests}/lib/rustlib/"
      assert cold.out =~ said <> "#{@pi}."

      # La MSRV ne reçoit pas la cible : son entrée est celle d'une crate sans cible.
      assert cold.env == ["RUST_MSRV_TOOLCHAIN=" <> Path.join(root, min)]
      refute File.exists?(Path.join([root, min, "lib/rustlib", @pi]))
      assert Enum.sort(File.ls!(root)) == Enum.sort([Path.basename(tests), min])

      warm = rust_recipe(tmp, dir, "x86_64", cache)
      assert warm.code == 0, warm.out
      assert warm.curl == []
      listed = "cargo clippy rust-std rust-std:#{@pi} rustc"
      assert warm.out =~ "Rust 1.100.0 (#{listed}) en cache, rien de téléchargé : #{tests}"
      assert warm.path == cold.path
    end

    test "la cible de l'hôte : la toolchain de l'hôte, sans rien de plus", %{tmp_dir: tmp} do
      {toolchain, sommes, _} = forme("als-app")
      {c1, c2} = {Path.join(tmp, "c1"), Path.join(tmp, "c2")}
      plain = rust_recipe(tmp, crate(tmp, "sans", toolchain, sommes), "aarch64", c1)
      pi = crate(tmp, "avec", toolchain <> @pi_target, sommes)
      targeted = rust_recipe(tmp, pi, "aarch64", c2)

      assert plain.code == 0, plain.out
      assert targeted.code == 0, targeted.out
      assert targeted.curl == plain.curl
      checked = fn run -> Enum.map(run.sommes, &(&1 |> String.split("  ") |> hd())) end
      assert checked.(targeted) == checked.(plain)
      relative = fn run, cache -> Enum.map(run.path, &Path.relative_to(&1, cache)) end
      assert relative.(targeted, c2) == relative.(plain, c1)
      assert targeted.out =~ "cible #{@pi} (rust-toolchain.toml) : celle de l'hôte"
    end

    test "une cible sans sa ligne de sommes-ci, ou mal déclarée : rouge, rien de téléchargé", %{
      tmp_dir: tmp
    } do
      {toolchain, sommes, _} = forme("als-app")
      cache = Path.join(tmp, "c")

      sans =
        sommes
        |> String.split("\n")
        |> Enum.reject(&(&1 =~ "1.100.0 #{@pi} rust-std"))
        |> Enum.join("\n")

      dir = crate(tmp, "sans-somme", toolchain <> @pi_target, sans)
      run = rust_recipe(tmp, dir, "x86_64", cache)
      assert run.code == 1, run.out
      assert run.out =~ "rust 1.100.0 #{@pi} rust-std <sha256>"
      assert run.curl == []

      for {line, said} <- [
            {~s(targets = ["aarch64-unknown-linux-gnu",\n), "targets se déclare sur une ligne"},
            {~s(targets = ["aarch64;x"]\n), "targets illisible : 'aarch64;x'"}
          ] do
        run = rust_recipe(tmp, crate(tmp, "mal", toolchain <> line, sommes), "x86_64", cache)
        assert run.code == 1, run.out
        assert run.out =~ said
        assert run.curl == []
      end

      refute File.exists?(Path.join(cache, "o/p/rust"))
    end

    test "une rust-std de cible qui ne pose pas sa bibliothèque : l'entrée n'est pas publiée", %{
      tmp_dir: tmp
    } do
      {toolchain, sommes, _} = forme("als-app")
      cache = Path.join(tmp, "c")
      dir = crate(tmp, "pi", toolchain <> @pi_target, sommes)
      run = rust_recipe(tmp, dir, "x86_64", cache, empty: "rust-std-1.100.0-#{@pi}")

      assert run.code == 1, run.out
      assert run.out =~ "n'a pas posé lib/rustlib/#{@pi}/lib : l'entrée n'est pas publiée."
      assert File.ls!(Path.join(cache, "o/p/rust")) == []
    end
  end

  # ── apt.sh : ce qu'un job fait de l'entrée, ce qui la rend invalide ──
  #
  # La recette jouée comme le step « Outils — apt », sur une fausse image (`APT_RACINE_IMAGE`),
  # derrière des doublures d'apt-get, de dpkg-deb et d'uname : le faux apt-get note ses arguments
  # et, pour `--download-only`, pose dans le cache d'archives de l'état apt privé (lu de
  # `APT_CONFIG`) les `.deb` de `FAUX_DEBS` ; un faux `.deb` est un tar, que le faux dpkg-deb
  # extrait (`-x`), et dont il dit le paquet par son nom, `<nom>_<version>_<architecture>.deb`.
  # La résolution d'apt n'est pas reproduite : la clé, la somme, la publication et la relecture le
  # sont, et elles seules sont en cause ici.
  @fake_apt_get ~S"""
  #!/usr/bin/env bash
  set -eu
  printf '%s\n' "$*" >>"$FAUX_JOURNAL/apt-get"
  case " $* " in
    *" update "* | *" -s install "*) exit 0 ;;
    *" --download-only "*)
      a=$(sed -n 's/^Dir::Cache::archives "\(.*\)";$/\1/p' "$APT_CONFIG")
      cp "$FAUX_DEBS"/*.deb "$a/"
      ;;
    *) exit 2 ;;
  esac
  """

  @fake_dpkg_deb ~S"""
  #!/usr/bin/env bash
  set -eu
  case "$1" in
    --show) b=$(basename "${!#}" .deb); echo "${b//_/ }" ;;
    -x) tar -xf "$2" -C "$3" ;;
    *) exit 2 ;;
  esac
  """

  @apt_os_release ~s(ID=ubuntu\nVERSION_ID="26.04"\nVERSION_CODENAME=resolute\n)
  @apt_sources """
  Types: deb
  URIs: http://archive.ubuntu.com/ubuntu
  Suites: resolute
  Components: main
  """
  @apt_status "Package: libc6\nStatus: install ok installed\nArchitecture: amd64\n\n"
  @apt_decl "paquet essai\nenv PYTHONPATH usr/lib/python3/dist-packages\n"
  @apt_module "usr/lib/python3/dist-packages/essai/__init__.py"

  defp apt_bin(tmp) do
    bin = Path.join(tmp, "faux-bin-apt")
    File.mkdir_p!(bin)

    for {name, body} <- [
          {"apt-get", @fake_apt_get},
          {"dpkg-deb", @fake_dpkg_deb},
          {"uname", @fake_uname}
        ] do
      path = Path.join(bin, name)
      File.write!(path, body)
      File.chmod!(path, 0o755)
    end

    bin
  end

  # Une image, un projet qui déclare le jeu `essai`, et son `.deb`, qui porte `files` (chemin
  # relatif → contenu) ; une racine de cache neuve.
  defp apt_set(tmp, name, files) do
    base = Path.join(tmp, name)
    image = Path.join(base, "image")
    File.mkdir_p!(Path.join(image, "etc/apt/sources.list.d"))
    File.mkdir_p!(Path.join(image, "var/lib/dpkg"))
    File.write!(Path.join(image, "etc/os-release"), @apt_os_release)
    File.write!(Path.join(image, "etc/apt/sources.list.d/ubuntu.sources"), @apt_sources)
    File.write!(Path.join(image, "var/lib/dpkg/status"), @apt_status)

    projet = Path.join(base, "jeu")
    File.mkdir_p!(projet)
    File.write!(Path.join(projet, "paquets-ci"), @apt_decl)

    src = Path.join(base, "deb-src")
    debs = Path.join(base, "debs")
    File.mkdir_p!(debs)

    for {rel, body} <- files do
      File.mkdir_p!(Path.dirname(Path.join(src, rel)))
      File.write!(Path.join(src, rel), body)
    end

    deb = Path.join(debs, "essai_1.0_amd64.deb")
    {_, 0} = System.cmd("tar", ["-cf", deb, "-C", src, "."])

    %{base: base, image: image, projet: projet, debs: debs, cache: Path.join(base, "cache")}
  end

  # `apt.sh apt <projet>`, joué comme le step : sa sortie, son code, les appels d'apt-get, et ce
  # qu'il a publié par `$GITHUB_ENV`.
  defp apt_recipe(tmp, set) do
    j = Path.join(set.base, "journal-#{System.unique_integer([:positive])}")
    File.mkdir_p!(j)
    File.mkdir_p!(set.cache)
    files = for f <- ~w(apt-get path env), into: %{}, do: {f, Path.join(j, f)}
    Enum.each(files, fn {_, path} -> File.write!(path, "") end)

    env = [
      {"PATH", apt_bin(tmp) <> ":" <> System.get_env("PATH")},
      {"APT_RACINE_IMAGE", set.image},
      {"APT_CONFIG", nil},
      {"PYTHONPATH", nil},
      {"FAUX_JOURNAL", j},
      {"FAUX_DEBS", set.debs},
      {"FAUX_ARCH", "x86_64"},
      {"LCARS_CI_CACHE_DIR", set.cache},
      {"GITHUB_REPOSITORY", "o/p"},
      {"GITHUB_PATH", files["path"]},
      {"GITHUB_ENV", files["env"]},
      {"RUNNER_TEMP", set.base}
    ]

    recipe = face_path("scripts/ci/recettes/apt.sh")

    {out, code} =
      System.cmd("bash", [recipe, "apt", set.projet], env: env, stderr_to_stdout: true)

    read = fn f -> files[f] |> File.read!() |> String.split("\n", trim: true) end
    %{out: out, code: code, apt_get: read.("apt-get"), env: read.("env")}
  end

  defp apt_root(set), do: Path.join(set.cache, "o/p/apt")

  # La clé que la recette donnait à ce jeu, sur cette image, avant #420 : `cle_jeu` d'`apt.sh`
  # (format 1), recomposée ici de ses entrées, dans son ordre.
  defp apt_key do
    body =
      "apt.sh format 1\nx86_64\n" <>
        @apt_os_release <>
        "== /etc/apt/sources.list.d/ubuntu.sources\n" <>
        @apt_sources <>
        "== paquets de l'image\nlibc6:amd64\n== paquets-ci\n" <>
        @apt_decl

    binary_part(sha256(body), 0, 16)
  end

  # Un step suivant du job : `import essai` par le `PYTHONPATH` que la recette a posé, sous un
  # interpréteur qui écrit ses `.pyc` (sans `PYTHONDONTWRITEBYTECODE`), comme dans un job.
  defp import_from_entry(set, run) do
    [pythonpath] = for "PYTHONPATH=" <> v <- run.env, do: v

    System.cmd("python3", ["-c", "import essai; print(essai.VALEUR)"],
      cd: set.base,
      env: [
        {"PYTHONPATH", pythonpath},
        {"PYTHONDONTWRITEBYTECODE", nil},
        {"PYTHONPYCACHEPREFIX", nil}
      ],
      stderr_to_stdout: true
    )
  end

  # La somme du socle, `somme_contenu` : celle qu'`apt.sh` écrivait dans `.contenu` avant #420.
  defp socle_sum(entry) do
    socle = face_path("scripts/ci/socle.sh")

    {sum, 0} =
      System.cmd("bash", ["-c", ~S(. "$0"; somme_contenu "$1"), socle, entry],
        stderr_to_stdout: true
      )

    String.trim(sum)
  end

  # Ce qu'un job peut faire à l'entrée hors d'un `__pycache__/` : `{nom, altération, témoin}`, le
  # témoin vrai si l'altération est toujours là après la lecture de la recette.
  defp apt_alterations do
    module = @apt_module
    pkg = Path.dirname(module)
    at = fn entry, rel -> Path.join(entry, rel) end

    [
      {"modifie", fn e -> File.write!(at.(e, module), "VALEUR = 43\n") end,
       fn e -> File.read!(at.(e, module)) == "VALEUR = 43\n" end},
      {"ajoute", fn e -> File.write!(at.(e, pkg <> "/ajout.py"), "X = 1\n") end,
       fn e -> File.exists?(at.(e, pkg <> "/ajout.py")) end},
      {"pyc-a-cote", fn e -> File.write!(at.(e, pkg <> "/__init__.pyc"), "faux") end,
       fn e -> File.exists?(at.(e, pkg <> "/__init__.pyc")) end},
      {"retire", fn e -> File.rm!(at.(e, module)) end,
       fn e -> not File.exists?(at.(e, module)) end},
      {"lien", fn e -> File.ln_s!("__init__.py", at.(e, pkg <> "/lien.py")) end,
       fn e -> File.exists?(at.(e, pkg <> "/lien.py")) end},
      {"paquets", fn e -> File.write!(at.(e, ".paquets"), "essai 2.0 amd64\n") end,
       fn e -> File.read!(at.(e, ".paquets")) == "essai 2.0 amd64\n" end}
    ]
  end

  defp assert_invalid_untouched(run, set, key) do
    assert run.code == 1, run.out
    assert run.out =~ "existe mais n'est pas une entrée valide", run.out
    assert run.apt_get == [], "l'entrée invalide a été repréparée\n#{run.out}"
    assert File.ls!(apt_root(set)) == [key]
  end

  describe "apt.sh : ce qu'un job fait de l'entrée, et ce qui la rend invalide" do
    test "un module python importé de l'entrée : le job suivant la relit", %{tmp_dir: tmp} do
      set = apt_set(tmp, "python", %{@apt_module => "VALEUR = 42\n"})
      entry = Path.join(apt_root(set), apt_key())

      cold = apt_recipe(tmp, set)
      assert cold.code == 0, cold.out
      assert length(cold.apt_get) == 3, cold.out

      assert {"42\n", 0} = import_from_entry(set, cold)
      # Le job a bien écrit dans l'entrée : sans ce `.pyc`, le test ne prouverait rien.
      assert [_ | _] = Path.wildcard(Path.join(entry, "usr/**/__pycache__/*.pyc"))

      warm = apt_recipe(tmp, set)
      assert warm.code == 0, warm.out
      assert warm.out =~ "en cache, rien de téléchargé : #{entry}"
      assert warm.apt_get == []
      assert warm.env == cold.env
      assert File.ls!(apt_root(set)) == [apt_key()]

      # Et encore au job d'après, le module réimporté par-dessus ses `.pyc`.
      assert {"42\n", 0} = import_from_entry(set, warm)
      again = apt_recipe(tmp, set)
      assert again.code == 0, again.out
      assert again.apt_get == []
    end

    test "une autre écriture : rouge, l'entrée ni repréparée ni touchée", %{tmp_dir: tmp} do
      for {name, alter, kept} <- apt_alterations() do
        set = apt_set(tmp, "altere-#{name}", %{@apt_module => "VALEUR = 42\n"})
        entry = Path.join(apt_root(set), apt_key())
        cold = apt_recipe(tmp, set)
        assert cold.code == 0, cold.out

        # Importé d'abord : le `__pycache__` d'un import ne masque pas l'altération qui le suit.
        assert {"42\n", 0} = import_from_entry(set, cold)

        alter.(entry)
        assert_invalid_untouched(apt_recipe(tmp, set), set, apt_key())
        assert kept.(entry), "#{name} : l'entrée a été réécrite"
      end
    end

    test "les entrées d'avant : même clé, même somme, relues telles quelles", %{tmp_dir: tmp} do
      # Un jeu sans `__pycache__` : la clé est celle de `cle_jeu` au format 1, et `.contenu` la
      # somme du socle, celle qu'écrivait la recette d'avant.
      set = apt_set(tmp, "avant", %{@apt_module => "VALEUR = 42\n"})
      cold = apt_recipe(tmp, set)
      assert cold.code == 0, cold.out
      assert File.ls!(apt_root(set)) == [apt_key()]
      entry = Path.join(apt_root(set), apt_key())
      assert File.read!(Path.join(entry, ".contenu")) == socle_sum(entry) <> "\n"

      # Un jeu dont le paquet livre un `__pycache__/`, publié par la recette d'avant : sa
      # `.contenu` est la somme du socle, qui le compte. Il est relu tel quel.
      shipped = "usr/lib/python3/dist-packages/essai/__pycache__/__init__.cpython-99.pyc"
      set = apt_set(tmp, "avant-pyc", %{@apt_module => "VALEUR = 42\n", shipped => "livré"})
      cold = apt_recipe(tmp, set)
      assert cold.code == 0, cold.out
      entry = Path.join(apt_root(set), apt_key())
      legacy = socle_sum(entry)
      refute File.read!(Path.join(entry, ".contenu")) == legacy <> "\n"
      File.write!(Path.join(entry, ".contenu"), legacy <> "\n")

      warm = apt_recipe(tmp, set)
      assert warm.code == 0, warm.out
      assert warm.out =~ "en cache, rien de téléchargé : #{entry}"
      assert warm.apt_get == []

      # Le même, son `__pycache__` livré altéré : la somme du socle le voit, rouge.
      File.write!(Path.join(entry, shipped), "altéré")
      assert_invalid_untouched(apt_recipe(tmp, set), set, apt_key())
    end
  end

  # ── sysroot.sh : une entrée hors de l'image, inerte pour l'hôte, et ses gardes ──
  #
  # La recette jouée comme le step « Outils — sysroot », derrière des doublures d'apt-get, de
  # dpkg-deb, de curl et d'uname, sur une fausse image (`SYSROOT_RACINE_IMAGE` : sa configuration
  # apt, et rien d'autre que la recette lise). Le faux apt-get note ses arguments, simule
  # (`-s install` : une ligne `Inst` par `.deb` de `FAUX_DEBS`) et, pour `--download-only`, pose
  # ces `.deb` dans le cache d'archives de l'état apt privé (lu de `APT_CONFIG`) ; avec
  # `FAUX_BARRIERE`, il attend là qu'une seconde préparation l'ait rejoint. Le faux curl rend,
  # pour une url, le fichier de `FAUX_URLS` qui porte son nom, et la note. Un faux `.deb` est un
  # tar, que le faux dpkg-deb extrait (`-x`), et dont il dit le paquet par son nom,
  # `<nom>_<version>_<architecture>.deb`. La résolution d'apt n'est pas reproduite : la clé, la
  # vérification des `.deb` déclarés, l'arbre publié, sa somme, sa relecture et les gardes, si.
  @fake_sysroot_apt_get ~S"""
  #!/usr/bin/env bash
  set -eu
  printf '%s\n' "$*" >>"$FAUX_JOURNAL/apt-get"
  case " $* " in
    *" update "*) exit 0 ;;
    *" -s install "*)
      for f in "$FAUX_DEBS"/*.deb; do
        IFS=_ read -r p v a <<<"$(basename "$f" .deb)"
        echo "Inst $p ($v faux [$a])"
      done
      ;;
    *" --download-only "*)
      if [ -n "${FAUX_BARRIERE:-}" ]; then
        touch "$FAUX_BARRIERE/$$"
        for _ in $(seq 1 300); do
          [ "$(ls "$FAUX_BARRIERE" | wc -l)" -ge 2 ] && break
          sleep 0.1
        done
      fi
      a=$(sed -n 's/^Dir::Cache::archives "\(.*\)";$/\1/p' "$APT_CONFIG")
      cp "$FAUX_DEBS"/*.deb "$a/"
      ;;
    *) exit 2 ;;
  esac
  """

  @fake_sysroot_dpkg_deb ~S"""
  #!/usr/bin/env bash
  set -eu
  printf '%s\n' "$*" >>"$FAUX_JOURNAL/dpkg-deb"
  case "$1" in
    --show)
      f="${2#--showformat=}"
      IFS=_ read -r p v a <<<"$(basename "$3" .deb)"
      f="${f//\$\{Package\}/$p}"
      f="${f//\$\{Version\}/$v}"
      f="${f//\$\{Architecture\}/$a}"
      printf '%b' "$f"
      ;;
    -x) tar -xf "$2" -C "$3" ;;
    *) exit 2 ;;
  esac
  """

  @fake_sysroot_curl ~S"""
  #!/usr/bin/env bash
  set -eu
  out="" url=""
  while [ $# -gt 0 ]; do
    case "$1" in
      -o) out="$2"; shift 2 ;;
      --retry | --max-time | --proxy) shift 2 ;;
      -*) shift ;;
      *) url="$1"; shift ;;
    esac
  done
  printf '%s\n' "$url" >>"$FAUX_JOURNAL/curl"
  cp "$FAUX_URLS/$(basename "$url")" "$out"
  """

  @rpi_url "http://archive.raspberrypi.com/debian"
  @camera_deb "libcamera0.7_0.7.2+rpt20261009-1_arm64.deb"
  @camera_url "#{@rpi_url}/pool/main/libc/libcamera/#{@camera_deb}"
  @rpi_key "-----BEGIN PGP PUBLIC KEY BLOCK-----\nfausse clé de Raspberry Pi\n"
  @aarch64 "usr/lib/aarch64-linux-gnu"

  # L'en-tête d'un ELF 64 bits petit-boutiste dont l'`e_machine` est `machine` (183 : aarch64,
  # 62 : x86-64), assez pour que la recette lise son architecture.
  defp elf(machine) do
    pad = fn n -> :binary.copy(<<0>>, n) end
    <<0x7F, "ELF", 2, 1, 1>> <> pad.(11) <> <<machine::little-16>> <> pad.(40)
  end

  # Les paquets des dépôts déclarés (`FAUX_DEBS`), chemin → contenu ou `{:lien, cible}` : la libc
  # de la cible, un script d'édition des liens et un `.pc` aux chemins absolus (qui doivent rester
  # tels quels), des fichiers sous `/lib`, `/bin` et `/sbin` (qui vont sous `usr/`), et un lien
  # absolu (qui devient relatif).
  defp sysroot_repo_debs(libc_machine) do
    %{
      "libc6-dev_2.41-12_arm64.deb" => %{
        "#{@aarch64}/libc.so.6" => elf(libc_machine),
        "#{@aarch64}/libc.so" =>
          "GROUP ( /lib/aarch64-linux-gnu/libc.so.6 /#{@aarch64}/libc.a )\n",
        "lib/ld-linux-aarch64.so.1" => elf(libc_machine),
        "lib/aarch64-linux-gnu/libm.so.6" => elf(libc_machine),
        "#{@aarch64}/libm.so" => {:lien, "/lib/aarch64-linux-gnu/libm.so.6"},
        "bin/sh" => "#!/bin/sh\n",
        "sbin/ldconfig" => elf(libc_machine),
        "usr/share/doc/libc6-dev/copyright" => "doc\n"
      },
      "libcamera-dev_0.7.2+rpt20261009-1_arm64.deb" => %{
        "#{@aarch64}/pkgconfig/libcamera.pc" =>
          "prefix=/usr\nlibdir=${prefix}/lib/aarch64-linux-gnu\nLibs: -L${libdir} -lcamera\n",
        "usr/include/libcamera/camera.h" => "#pragma once\n"
      }
    }
  end

  # Le `.deb` pris à son url (`deb`), hors des index du dépôt.
  defp sysroot_url_deb, do: %{"#{@aarch64}/libcamera.so.0.7" => elf(183)}

  defp sysroot_bin(tmp) do
    bin = Path.join(tmp, "faux-bin-sysroot")
    File.mkdir_p!(bin)

    # Écrites une fois : deux préparations en course les exécutent en même temps.
    for {name, body} <- [
          {"apt-get", @fake_sysroot_apt_get},
          {"dpkg-deb", @fake_sysroot_dpkg_deb},
          {"curl", @fake_sysroot_curl},
          {"uname", @fake_uname}
        ],
        path = Path.join(bin, name),
        not File.exists?(path) do
      File.write!(path, body)
      File.chmod!(path, 0o755)
    end

    bin
  end

  # Un faux `.deb` : le tar de `files`.
  defp fake_deb(path, files) do
    src = path <> ".src"

    for {rel, body} <- files do
      dest = Path.join(src, rel)
      File.mkdir_p!(Path.dirname(dest))

      case body do
        {:lien, target} -> File.ln_s!(target, dest)
        bytes -> File.write!(dest, bytes)
      end
    end

    {_, 0} = System.cmd("tar", ["-cf", path, "-C", src, "."])
    File.rm_rf!(src)
    path
  end

  # Une image (`os` : ses `/etc/os-release` et sa configuration apt), sans rien de commun avec une
  # autre image que ce que la recette ne lit pas.
  defp sysroot_image(base, name, os, arch) do
    image = Path.join(base, name)
    File.mkdir_p!(Path.join(image, "etc/apt/apt.conf.d"))
    File.write!(Path.join(image, "etc/os-release"), "ID=#{os}\nVERSION_CODENAME=#{os}\n")
    proxy = ~s(Acquire::http::Proxy "http://#{name}:3142";\n)
    File.write!(Path.join(image, "etc/apt/apt.conf.d/01proxy"), proxy)
    %{root: image, arch: arch}
  end

  # Un projet qui déclare un sysroot arm64 : un dépôt signé par `rpi.gpg`, un `.deb` pris à son
  # url, deux paquets, la ligne `direct` ; les `.deb` des dépôts et de l'url ; deux images ; une
  # racine de cache neuve. `opts` : `decl` (une autre déclaration), `libc` (l'`e_machine` de la
  # libc), `sans_libc` (les dépôts n'ont pas la libc).
  defp sysroot_set(tmp, name, opts \\ []) do
    base = Path.join(tmp, name)
    projet = Path.join(base, "pi")
    debs = Path.join(base, "debs")
    urls = Path.join(base, "urls")
    Enum.each([projet, debs, urls], &File.mkdir_p!/1)
    File.write!(Path.join(projet, "rpi.gpg"), @rpi_key)

    url_deb = fake_deb(Path.join(urls, @camera_deb), sysroot_url_deb())
    sha = sha256(File.read!(url_deb))

    repo = sysroot_repo_debs(Keyword.get(opts, :libc, 183))

    repo = if opts[:sans_libc], do: Map.delete(repo, "libc6-dev_2.41-12_arm64.deb"), else: repo

    for {deb, files} <- repo, do: fake_deb(Path.join(debs, deb), files)

    decl =
      Keyword.get(opts, :decl, """
      # Le sysroot du Pi : Raspberry Pi OS trixie arm64.
      architecture arm64
      depot rpi.gpg #{@rpi_url} trixie main
      deb #{@camera_url} #{sha}
      paquet libc6-dev
      paquet libcamera-dev
      direct archive.raspberrypi.com
      revision 1
      """)

    File.write!(Path.join(projet, "sysroot-ci"), decl)

    %{
      base: base,
      projet: projet,
      decl: decl,
      debs: debs,
      urls: urls,
      sha: sha,
      repo: repo,
      cache: Path.join(base, "cache"),
      noble: sysroot_image(base, "noble", "ubuntu", "x86_64"),
      trixie: sysroot_image(base, "trixie", "debian", "aarch64")
    }
  end

  # `sysroot.sh sysroot <projet>`, joué comme le step sur l'image `image` : sa sortie, son code,
  # les appels d'apt-get, de dpkg-deb et de curl, et ce qu'il a publié par `$GITHUB_PATH` et
  # `$GITHUB_ENV`.
  defp sysroot_recipe(tmp, set, image, opts \\ []) do
    j = Path.join(set.base, "journal-#{System.unique_integer([:positive])}")
    File.mkdir_p!(j)
    File.mkdir_p!(set.cache)
    files = for f <- ~w(apt-get dpkg-deb curl path env), into: %{}, do: {f, Path.join(j, f)}
    Enum.each(files, fn {_, path} -> File.write!(path, "") end)

    env = [
      {"PATH", sysroot_bin(tmp) <> ":" <> System.get_env("PATH")},
      {"SYSROOT_RACINE_IMAGE", image.root},
      {"APT_CONFIG", nil},
      {"FAUX_JOURNAL", j},
      {"FAUX_DEBS", set.debs},
      {"FAUX_URLS", set.urls},
      {"FAUX_ARCH", image.arch},
      {"FAUX_BARRIERE", Keyword.get(opts, :barriere)},
      {"LCARS_CI_CACHE_DIR", set.cache},
      {"GITHUB_REPOSITORY", "o/p"},
      {"GITHUB_PATH", files["path"]},
      {"GITHUB_ENV", files["env"]},
      {"RUNNER_TEMP", j}
    ]

    recipe = face_path("scripts/ci/recettes/sysroot.sh")

    {out, code} =
      System.cmd("bash", [recipe, "sysroot", set.projet], env: env, stderr_to_stdout: true)

    read = fn f -> files[f] |> File.read!() |> String.split("\n", trim: true) end

    %{
      out: out,
      code: code,
      apt_get: read.("apt-get"),
      dpkg_deb: read.("dpkg-deb"),
      curl: read.("curl"),
      path: read.("path"),
      env: read.("env")
    }
  end

  defp sysroot_root(set), do: Path.join(set.cache, "o/p/sysroot")

  # Une des deux préparations en course : la même image, la même racine, la barrière.
  defp race(tmp, set, barrier), do: sysroot_recipe(tmp, set, set.noble, barriere: barrier)

  # La clé que la recette doit donner : la déclaration et sa clé de signature, à l'octet, et le
  # format de la recette. Rien de l'image.
  defp sysroot_key(set) do
    body = "sysroot.sh format 1\n== sysroot-ci\n" <> set.decl <> "== rpi.gpg\n" <> @rpi_key
    "arm64-" <> binary_part(sha256(body), 0, 16)
  end

  defp sysroot_entry(set), do: Path.join(sysroot_root(set), sysroot_key(set))

  # Les chemins de l'arbre `dir` du type `type` de find (`f` : fichier, `l` : lien), relatifs à
  # lui, sans suivre un lien.
  defp tree(dir, type) do
    args = [".", "-mindepth", "1", "-type", type, "-printf", "%P\n"]
    {out, 0} = System.cmd("find", args, cd: dir)
    out |> String.split("\n", trim: true) |> Enum.sort()
  end

  # Le chemin d'un fichier de paquet dans un `/usr` fusionné.
  defp merged("lib/" <> rest), do: "usr/lib/" <> rest
  defp merged("bin/" <> rest), do: "usr/bin/" <> rest
  defp merged("sbin/" <> rest), do: "usr/sbin/" <> rest
  defp merged(rel), do: rel

  # Le sysroot n'est pas publié : ni entrée, ni préparation laissée.
  defp assert_unpublished(run, set, said) do
    assert run.code == 1, run.out
    assert run.out =~ said, run.out

    case File.ls(sysroot_root(set)) do
      {:ok, left} -> assert left == [], "publié ou laissé : #{inspect(left)}\n#{run.out}"
      {:error, :enoent} -> :ok
    end
  end

  describe "sysroot.sh : l'entrée, sa clé, sa relecture, et ce qu'elle laisse à l'hôte" do
    test "la clé ne lit pas l'image : préparé sur noble, relu sur trixie sans rien rejouer", %{
      tmp_dir: tmp
    } do
      set = sysroot_set(tmp, "deux-images")
      entry = sysroot_entry(set)

      cold = sysroot_recipe(tmp, set, set.noble)
      assert cold.code == 0, cold.out
      assert File.ls!(sysroot_root(set)) == [sysroot_key(set)]
      assert cold.env == ["SYSROOT_ARM64=" <> entry]
      assert cold.curl == [@camera_url]
      assert Enum.any?(cold.apt_get, &(&1 =~ "update")), cold.out
      assert Enum.any?(cold.apt_get, &(&1 =~ "--download-only")), cold.out
      assert cold.out =~ "lus en direct, sans le proxy apt du runner"
      assert cold.out =~ "archive.raspberrypi.com"

      warm = sysroot_recipe(tmp, set, set.trixie)
      assert warm.code == 0, warm.out
      assert warm.out =~ "en cache, rien de téléchargé : #{entry}"
      assert warm.out =~ "à chaud : aucun index apt lu, ni apt-get ni dpkg-deb joués"
      assert {warm.apt_get, warm.dpkg_deb, warm.curl} == {[], [], []}
      assert warm.env == cold.env
      assert File.ls!(sysroot_root(set)) == [sysroot_key(set)]

      # Une autre déclaration (sa `revision`) ou une autre clé de signature : une autre entrée.
      File.write!(Path.join(set.projet, "sysroot-ci"), set.decl <> "revision 2\n")
      again = sysroot_recipe(tmp, set, set.trixie)
      assert again.code == 0, again.out
      assert length(File.ls!(sysroot_root(set))) == 2
      File.write!(Path.join(set.projet, "rpi.gpg"), @rpi_key <> "autre\n")
      other = sysroot_recipe(tmp, set, set.trixie)
      assert other.code == 0, other.out
      assert length(File.ls!(sysroot_root(set))) == 3
    end

    test "inerte pour l'hôte : ni PATH ni LD_LIBRARY_PATH, rien de réécrit, /usr fusionné", %{
      tmp_dir: tmp
    } do
      set = sysroot_set(tmp, "inerte")
      entry = sysroot_entry(set)
      run = sysroot_recipe(tmp, set, set.noble)
      assert run.code == 0, run.out
      assert run.path == []
      assert run.env == ["SYSROOT_ARM64=" <> entry]

      # Chaque fichier des paquets est dans l'entrée, à l'octet, à son chemin de `/usr` fusionné ;
      # la documentation n'y est pas.
      shipped =
        for {_, files} <- Map.put(set.repo, @camera_deb, sysroot_url_deb()),
            {rel, body} <- files,
            is_binary(body),
            not String.starts_with?(rel, "usr/share/doc/"),
            into: %{},
            do: {merged(rel), body}

      for {rel, body} <- shipped do
        assert File.read!(Path.join(entry, rel)) == body, "#{rel} réécrit ou absent"
      end

      witnesses = ~w(.contenu .paquets .resolution)
      assert tree(entry, "f") -- witnesses == Enum.sort(Map.keys(shipped))
      refute File.exists?(Path.join(entry, "usr/share/doc"))

      # `lib`, `bin`, `sbin` : les liens d'un `/usr` fusionné.
      for l <- ~w(lib bin sbin) do
        assert File.read_link(Path.join(entry, l)) == {:ok, "usr/" <> l}
      end

      # Aucun lien absolu, et chacun mène dans l'entrée.
      links = tree(entry, "l")
      assert Enum.sort(links) == Enum.sort(~w(bin lib sbin) ++ ["#{@aarch64}/libm.so"])

      for rel <- links do
        {:ok, target} = File.read_link(Path.join(entry, rel))
        refute String.starts_with?(target, "/"), "#{rel} -> #{target}"
        assert File.exists?(Path.join(Path.dirname(Path.join(entry, rel)), target)), rel
      end

      {:ok, libm} = File.read_link(Path.join(entry, "#{@aarch64}/libm.so"))
      libm_target = Path.join(entry, "lib/aarch64-linux-gnu/libm.so.6")
      assert Path.expand(libm, Path.join(entry, @aarch64)) == libm_target

      assert File.read!(Path.join(entry, ".paquets")) ==
               "libc6-dev 2.41-12 arm64\nlibcamera-dev 0.7.2+rpt20261009-1 arm64\n" <>
                 "libcamera0.7 0.7.2+rpt20261009-1 arm64\n"
    end

    test "une entrée modifiée depuis sa publication : rouge, ni repréparée ni touchée", %{
      tmp_dir: tmp
    } do
      for {name, alter, kept} <- [
            {"modifie", fn e -> File.write!(Path.join(e, "#{@aarch64}/libc.so"), "x") end,
             fn e -> File.read!(Path.join(e, "#{@aarch64}/libc.so")) == "x" end},
            {"ajoute", fn e -> File.write!(Path.join(e, "usr/ajout.h"), "x") end,
             fn e -> File.exists?(Path.join(e, "usr/ajout.h")) end},
            {"retire", fn e -> File.rm!(Path.join(e, "usr/include/libcamera/camera.h")) end,
             fn e -> not File.exists?(Path.join(e, "usr/include/libcamera/camera.h")) end},
            {"lien", fn e -> File.ln_s!("libc.so.6", Path.join(e, "#{@aarch64}/libc.so.7")) end,
             fn e -> File.exists?(Path.join(e, "#{@aarch64}/libc.so.7")) end}
          ] do
        set = sysroot_set(tmp, "altere-#{name}")
        entry = sysroot_entry(set)
        cold = sysroot_recipe(tmp, set, set.noble)
        assert cold.code == 0, cold.out

        alter.(entry)
        run = sysroot_recipe(tmp, set, set.noble)
        assert run.code == 1, "#{name} : #{run.out}"
        assert run.out =~ "existe mais n'est pas une entrée valide"
        assert {run.apt_get, run.dpkg_deb, run.curl} == {[], [], []}, run.out
        assert run.env == []
        assert File.ls!(sysroot_root(set)) == [sysroot_key(set)]
        assert kept.(entry), "#{name} : l'entrée a été réécrite"
      end
    end

    test "deux préparations en course : une seule publie, l'autre lit l'entrée publiée", %{
      tmp_dir: tmp
    } do
      set = sysroot_set(tmp, "course")
      barrier = Path.join(set.base, "barriere")
      File.mkdir_p!(barrier)

      sysroot_bin(tmp)
      tasks = for _ <- 1..2, do: Task.async(fn -> race(tmp, set, barrier) end)
      [a, b] = Task.await_many(tasks, 60_000)

      assert a.code == 0, a.out
      assert b.code == 0, b.out
      # Les deux ont préparé : la barrière les a tenus ensemble au téléchargement.
      assert length(File.ls!(barrier)) == 2
      lost = "un autre job a publié l'entrée entre-temps : la sienne est lue, la mienne jetée."
      assert Enum.count([a, b], &(&1.out =~ lost)) == 1, a.out <> b.out
      assert File.ls!(sysroot_root(set)) == [sysroot_key(set)]
      assert a.env == b.env
      assert a.env == ["SYSROOT_ARM64=" <> sysroot_entry(set)]

      warm = sysroot_recipe(tmp, set, set.trixie)
      assert warm.code == 0, warm.out
      assert warm.apt_get == []
    end
  end

  describe "sysroot.sh : chaque garde rougit, sans rien publier" do
    test "un dépôt en https:// : refusé, rien de résolu ni de téléchargé", %{tmp_dir: tmp} do
      https = "https://archive.raspberrypi.com/debian"
      decl = "architecture arm64\ndepot rpi.gpg #{https} trixie main\npaquet libc6-dev\n"
      set = sysroot_set(tmp, "https", decl: decl)
      run = sysroot_recipe(tmp, set, set.noble)
      assert_unpublished(run, set, "déclare le dépôt #{https} en https:// : refusé.")
      assert {run.apt_get, run.curl} == {[], []}
    end

    test "une clé hors du projet, ou d'une autre extension que .asc ou .gpg : refusée", %{
      tmp_dir: tmp
    } do
      set = sysroot_set(tmp, "cles")
      outside = Path.join(set.base, "dehors.gpg")
      File.write!(outside, @rpi_key)
      File.ln_s!(outside, Path.join(set.projet, "lien.gpg"))
      File.write!(Path.join(set.projet, "rpi.key"), @rpi_key)

      for {key, said} <- [
            {"../dehors.gpg", "n'est pas un fichier du projet"},
            {outside, "n'est pas un fichier du projet"},
            {"lien.gpg", "n'est pas un fichier du projet"},
            {"absente.gpg", "n'est pas un fichier du projet"},
            {"rpi.key", "doit finir en .asc (armure) ou .gpg (binaire)"}
          ] do
        decl = "architecture arm64\ndepot #{key} #{@rpi_url} trixie main\npaquet libc6-dev\n"
        File.write!(Path.join(set.projet, "sysroot-ci"), decl)
        run = sysroot_recipe(tmp, set, set.noble)
        assert_unpublished(run, set, said)
        assert {run.apt_get, run.curl} == {[], []}, "#{key} : #{run.out}"
      end
    end

    test "un .deb qui n'a pas sa somme déclarée : refusé avant qu'apt ou dpkg-deb le lisent", %{
      tmp_dir: tmp
    } do
      set = sysroot_set(tmp, "somme")
      wrong = sha256("pas ce paquet")
      File.write!(Path.join(set.projet, "sysroot-ci"), String.replace(set.decl, set.sha, wrong))
      run = sysroot_recipe(tmp, set, set.noble)
      said = "#{@camera_url} ne porte pas sa somme déclarée (#{wrong}) : #{set.sha}."
      assert_unpublished(run, set, said)
      assert run.curl == [@camera_url]
      assert {run.apt_get, run.dpkg_deb} == {[], []}, run.out
    end

    test "une architecture non portée : refusée", %{tmp_dir: tmp} do
      set = sysroot_set(tmp, "arch")
      decl = String.replace(set.decl, "architecture arm64", "architecture riscv64")
      File.write!(Path.join(set.projet, "sysroot-ci"), decl)
      run = sysroot_recipe(tmp, set, set.noble)
      assert_unpublished(run, set, "architecture « riscv64 » non portée (arm64, armhf, amd64).")
      assert {run.apt_get, run.curl} == {[], []}
    end

    test "un sysroot sans la libc de sa cible : l'entrée n'est pas publiée", %{tmp_dir: tmp} do
      said = "le sysroot ne porte pas la libc arm64 (usr/lib/aarch64-linux-gnu/libc.so.6)"

      for {name, opts} <- [{"sans-libc", [sans_libc: true]}, {"libc-x86", [libc: 62]}] do
        set = sysroot_set(tmp, name, opts)
        run = sysroot_recipe(tmp, set, set.noble)
        assert_unpublished(run, set, said)
      end
    end
  end

  # ── amorce.sh : le step d'avant le checkout, son entrée, sa pose, ses gardes ──
  #
  # Le step est le texte d'`amorce.sh` entre ses marques, joué tel quel par bash, depuis un
  # répertoire vide (le dépôt n'est pas encore là), derrière des doublures d'apt-get, d'apt-cache,
  # de dpkg-deb et de dpkg, sur une fausse image (`AMORCE_RACINE` : son `/etc/os-release`, ses
  # sources apt et son état dpkg, recopiés pour chaque job, comme le conteneur jetable d'un job).
  # Le faux apt-get note ses arguments ; pour `--print-uris`, il donne une ligne par `.deb` de
  # `FAUX_DEBS` ; pour `--download-only`, il les pose dans le cache d'archives qu'on lui nomme
  # (avec `FAUX_BARRIERE`, il attend d'abord qu'une seconde préparation l'ait rejoint) ; pour la
  # pose, il refuse une liste de sources qui ne serait pas vide, et écrit chaque `.deb` nommé par
  # son chemin dans l'état dpkg de l'image. Le faux apt-cache donne la somme SHA256 de chaque
  # `.deb` de `FAUX_DEBS`, celle que porterait l'index signé. Un faux `.deb` dit son paquet par
  # son nom, `<nom>_<version>_<architecture>.deb`. Ni la résolution d'apt, ni ses signatures, ni
  # dpkg ne sont reproduits : la clé, la vérification de chaque `.deb`, l'entrée publiée, sa
  # relecture, la pose sans source ni réseau, et les gardes, si.
  @fake_amorce_apt_get ~S"""
  #!/usr/bin/env bash
  set -eu
  printf '%s\n' "$*" >>"$FAUX_JOURNAL/apt-get"
  archives="" liste=""
  for a in "$@"; do
    case "$a" in
      Dir::Cache::archives=*) archives="${a#*=}" ;;
      Dir::Etc::SourceList=*) liste="${a#*=}" ;;
    esac
  done
  case " $* " in
    *" update "*) [ -z "${FAUX_UPDATE_ROUGE:-}" ] || exit 100 ;;
    *" --print-uris install "*)
      for f in "$FAUX_DEBS"/*.deb; do
        b=$(basename "$f")
        echo "'http://deb.faux/pool/$b' $b $(stat -c %s "$f") MD5Sum:0123"
      done
      ;;
    *" --download-only "*)
      if [ -n "${FAUX_BARRIERE:-}" ]; then
        touch "$FAUX_BARRIERE/$$"
        for _ in $(seq 1 300); do
          [ "$(ls "$FAUX_BARRIERE" | wc -l)" -ge 2 ] && break
          sleep 0.1
        done
      fi
      cp "$FAUX_DEBS"/*.deb "$archives/"
      [ -z "${FAUX_MANQUE:-}" ] || rm -f "$archives/$FAUX_MANQUE"
      [ -z "${FAUX_HORS:-}" ] || echo "hors" >"$archives/$FAUX_HORS"
      ;;
    *" install "*)
      [ -n "$liste" ] && [ ! -s "$liste" ] || exit 3
      s="$AMORCE_RACINE/var/lib/dpkg/status"
      for f in "$@"; do
        case "$f" in /*.deb) ;; *) continue ;; esac
        [ -f "$f" ] || exit 4
        IFS=_ read -r p v a <<<"$(basename "$f" .deb)"
        [ "$p" != "${FAUX_POSE_OUBLIE:-}" ] || continue
        awk -v p="$p" 'BEGIN { RS = ""; ORS = "\n\n" } $0 !~ ("^Package: " p "\n") { print }' "$s" >"$s.n"
        printf 'Package: %s\nStatus: install ok installed\nArchitecture: %s\nVersion: %s\n\n' "$p" "$a" "$v" >>"$s.n"
        mv "$s.n" "$s"
        echo "Setting up $p ($v) ..."
      done
      ;;
    *) exit 2 ;;
  esac
  """

  @fake_amorce_apt_cache ~S"""
  #!/usr/bin/env bash
  set -eu
  printf '%s\n' "$*" >>"$FAUX_JOURNAL/apt-cache"
  for a in "$@"; do
    case "$a" in Dir::* | APT::* | -*) continue ;; *=*) ;; *) continue ;; esac
    n="${a%%=*}" v="${a#*=}"
    for f in "$FAUX_DEBS"/"${n}_${v}"_*.deb; do
      IFS=_ read -r _ _ ar <<<"$(basename "$f" .deb)"
      s=$(sha256sum "$f" | cut -d' ' -f1)
      [ "$n" != "${FAUX_SOMME_AUTRE:-}" ] || s=$(printf autre | sha256sum | cut -d' ' -f1)
      printf 'Package: %s\nVersion: %s\nArchitecture: %s\nSHA256: %s\n\n' "$n" "$v" "$ar" "$s"
    done
  done
  """

  @fake_amorce_dpkg ~S"""
  #!/bin/sh
  [ "$1" = --print-architecture ] || exit 2
  echo amd64
  """

  @amorce "scripts/ci/amorce.sh"

  # Les paquets de la résolution : la déclaration (`git curl libc6-dev`) et ce qu'elle tire, dont
  # une libc plus récente que celle de l'image.
  @amorce_debs ~w(
    git_2.47.3-0+deb13u1_amd64
    curl_8.14.1-2+deb13u7_amd64
    libc6-dev_2.41-12+deb13u5_amd64
    libc6_2.41-12+deb13u5_amd64
  )

  @amorce_os_release """
  PRETTY_NAME="Debian GNU/Linux 13 (trixie)"
  ID=debian
  VERSION_ID="13"
  VERSION_CODENAME=trixie
  """

  @amorce_sources "Types: deb\nURIs: http://deb.debian.org/debian\nSuites: trixie\n"

  @amorce_lost "un autre job a publié l'entrée entre-temps : la sienne est lue, la mienne jetée."

  # Le texte du step : les lignes d'`amorce.sh` entre ses marques, sans elles.
  defp amorce_step do
    text = File.read!(face_path(@amorce))
    [_, rest] = String.split(text, "\n# >>> amorce\n", parts: 2)
    [step, _] = String.split(rest, "\n# <<< amorce\n", parts: 2)
    step <> "\n"
  end

  defp amorce_bin(tmp) do
    bin = Path.join(tmp, "faux-bin-amorce")
    File.mkdir_p!(bin)

    # Écrites une fois : deux préparations en course les exécutent en même temps.
    for {name, body} <- [
          {"apt-get", @fake_amorce_apt_get},
          {"apt-cache", @fake_amorce_apt_cache},
          {"dpkg-deb", @fake_sysroot_dpkg_deb},
          {"dpkg", @fake_amorce_dpkg}
        ],
        path = Path.join(bin, name),
        not File.exists?(path) do
      File.write!(path, body)
      File.chmod!(path, 0o755)
    end

    bin
  end

  # L'état dpkg de l'image : sa libc, à la version `libc`, et un paquet retiré dont il ne reste
  # que la configuration (il n'est pas installé).
  defp amorce_status(libc) do
    "Package: libc6\nStatus: install ok installed\nArchitecture: amd64\nVersion: #{libc}\n\n" <>
      "Package: ancien\nStatus: deinstall ok config-files\nArchitecture: amd64\nVersion: 1\n\n"
  end

  # Une image `debian:trixie` dont la libc est plus ancienne que celle de l'index, les `.deb` de
  # la résolution, et une racine de cache neuve.
  defp amorce_set(tmp, name) do
    base = Path.join(tmp, name)
    debs = Path.join(base, "debs")
    image = Path.join(base, "image")
    cache = Path.join(base, "cache")
    Enum.each([debs, cache], &File.mkdir_p!/1)
    for d <- @amorce_debs, do: File.write!(Path.join(debs, d <> ".deb"), "le paquet #{d}\n")
    File.mkdir_p!(Path.join(image, "etc/apt/sources.list.d"))
    File.mkdir_p!(Path.join(image, "var/lib/dpkg"))
    File.write!(Path.join(image, "etc/os-release"), @amorce_os_release)
    File.write!(Path.join(image, "etc/apt/sources.list.d/debian.sources"), @amorce_sources)
    File.write!(Path.join(image, "var/lib/dpkg/status"), amorce_status("2.41-12"))
    %{base: base, debs: debs, image: image, cache: cache}
  end

  # Le step, joué dans un job neuf : une copie de l'image, un répertoire de travail vide. Sa
  # sortie, son code, les appels des doublures, l'état dpkg de l'image après lui, et les lignes de
  # mesure qu'il a rangées. `opts` : `paquets` (la déclaration), `revision`, `cache` (la racine
  # du cache), `env` (des variables de plus, celles des doublures).
  defp amorce_run(tmp, set, opts \\ []) do
    j = Path.join(set.base, "job-#{System.unique_integer([:positive])}")
    root = Path.join(j, "racine")
    work = Path.join(j, "travail")
    mesure = Path.join(j, "mesure")
    temp = Path.join(j, "temp")
    Enum.each([work, mesure, temp], &File.mkdir_p!/1)
    {_, 0} = System.cmd("cp", ["-a", set.image, root])
    for f <- ~w(apt-get apt-cache dpkg-deb), do: File.write!(Path.join(j, f), "")
    script = Path.join(j, "amorce-step.sh")
    File.write!(script, amorce_step())

    env =
      [
        {"PATH", amorce_bin(tmp) <> ":" <> System.get_env("PATH")},
        {"AMORCE_RACINE", root},
        {"AMORCE_PAQUETS", Keyword.get(opts, :paquets, "git curl libc6-dev")},
        {"AMORCE_REVISION", Keyword.get(opts, :revision, "1")},
        {"AMORCE_BORNE", nil},
        {"APT_CONFIG", nil},
        {"BANC_MESURE_DIR", mesure},
        {"FAUX_JOURNAL", j},
        {"FAUX_DEBS", set.debs},
        {"LCARS_CI_CACHE_DIR", Keyword.get(opts, :cache, set.cache)},
        {"GITHUB_REPOSITORY", "o/p"},
        {"RUNNER_TEMP", temp}
      ] ++ Keyword.get(opts, :env, [])

    {out, code} = System.cmd("bash", [script], cd: work, env: env, stderr_to_stdout: true)
    read = fn f -> j |> Path.join(f) |> File.read!() |> String.split("\n", trim: true) end

    %{
      out: out,
      code: code,
      apt_get: read.("apt-get"),
      apt_cache: read.("apt-cache"),
      dpkg_deb: read.("dpkg-deb"),
      status: read_or_empty(Path.join(root, "var/lib/dpkg/status")),
      mesure: read_or_empty(Path.join(mesure, "lignes")),
      temp: temp
    }
  end

  defp read_or_empty(path) do
    case File.read(path) do
      {:ok, bytes} -> bytes
      {:error, :enoent} -> ""
    end
  end

  defp amorce_root(set), do: Path.join(set.cache, "o/p/amorce")

  # L'unique entrée publiée sous la racine du cache, sans préparation laissée à côté.
  defp amorce_entry(set) do
    assert [key] = File.ls!(amorce_root(set))
    Path.join(amorce_root(set), key)
  end

  # Le contenu d'une entrée, fichier par fichier : ce qui doit rester tel que publié.
  defp amorce_files(entry) do
    for rel <- tree(entry, "f"), into: %{}, do: {rel, File.read!(Path.join(entry, rel))}
  end

  # La pose : un appel d'apt-get qui nomme une liste de sources (vide : la doublure refuse une
  # liste qui ne l'est pas).
  defp pose?(line), do: line =~ "Dir::Etc::SourceList="

  # La pose a installé, depuis l'entrée et par leur chemin, ses `.deb` et rien d'autre, sans
  # source, sans index et le réseau fermé ; l'image porte ensuite la déclaration et la nouvelle
  # libc.
  defp assert_posed(run, entry) do
    assert [pose] = Enum.filter(run.apt_get, &pose?/1)
    debs = for d <- @amorce_debs, do: Path.join([entry, "debs", d <> ".deb"])
    paths = pose |> String.split(" ") |> Enum.filter(&String.ends_with?(&1, ".deb"))
    assert Enum.sort(paths) == Enum.sort(debs), pose
    assert pose =~ "-qq "
    assert pose =~ "-o Dir::State::Lists=#{run.temp}/"
    assert pose =~ "-o Acquire::http::Proxy-Auto-Detect= "
    assert pose =~ "-o Acquire::http::Proxy=http://127.0.0.1:9 "
    assert pose =~ "-o Acquire::https::Proxy=http://127.0.0.1:9 "

    for {p, v} <- [{"git", "2.47.3-0+deb13u1"}, {"libc6", "2.41-12+deb13u5"}] do
      stanza = "Package: #{p}\nStatus: install ok installed\nArchitecture: amd64\nVersion: #{v}\n"
      assert run.status =~ stanza, run.status
    end

    assert run.out =~ "         libc6:amd64 2.41-12 -> 2.41-12+deb13u5\n"
  end

  # Rouge, et rien de publié : ni entrée, ni préparation laissée, ni pose.
  defp assert_amorce_unpublished(run, set, said) do
    assert run.code == 1, run.out
    assert run.out =~ said, run.out
    refute Enum.any?(run.apt_get, &pose?/1), run.out

    case File.ls(amorce_root(set)) do
      {:ok, left} -> assert left == [], "publié ou laissé : #{inspect(left)}\n#{run.out}"
      {:error, :enoent} -> :ok
    end
  end

  describe "amorce.sh : le step d'avant le checkout, son entrée et sa pose" do
    test "le step : entre ses deux marques, sans expression d'Actions, sans rien lire du dépôt" do
      text = File.read!(face_path(@amorce))
      assert length(String.split(text, "\n# >>> amorce\n")) == 2
      assert length(String.split(text, "\n# <<< amorce\n")) == 2
      step = amorce_step()
      assert step =~ ~r/\Aset -euo pipefail\n/
      refute step =~ "${{"

      for word <- ["scripts/", "socle", "recettes", "mesure.sh", "GITHUB_WORKSPACE"] do
        offenders = Enum.filter(code_lines(step), &(&1 =~ word))
        assert offenders == [], "le step lit #{word} : #{inspect(offenders)}"
      end
    end

    test "à froid : résolu, vérifié, publié, posé ; à chaud : la pose seule, depuis l'entrée", %{
      tmp_dir: tmp
    } do
      set = amorce_set(tmp, "froid-chaud")

      cold = amorce_run(tmp, set)
      assert cold.code == 0, cold.out
      entry = amorce_entry(set)
      assert cold.out =~ "absent du cache : résolution, téléchargement, puis publication dans"
      assert cold.out =~ "puis publication dans #{entry}\n"
      assert Enum.any?(cold.apt_get, &(&1 =~ ~r/ update --error-on=any$/)), cold.out
      assert Enum.any?(cold.apt_get, &(&1 =~ "--print-uris install git curl libc6-dev")), cold.out
      assert Enum.any?(cold.apt_get, &(&1 =~ "install -y --download-only git curl libc6-dev"))
      assert [show] = cold.apt_cache
      assert show =~ " show "
      assert_posed(cold, entry)

      # L'entrée : les `.deb` de la résolution, et pour chacun sa ligne, sa somme comprise.
      debs = Enum.sort(for d <- @amorce_debs, do: "debs/#{d}.deb")
      assert tree(entry, "f") -- [".contenu", ".paquets"] == debs

      paquets =
        for d <- @amorce_debs do
          [n, v, a] = String.split(d, "_")
          sum = sha256(File.read!(Path.join(set.debs, d <> ".deb")))
          "#{n} #{v} #{a} #{d}.deb SHA256:#{sum}\n"
        end

      assert File.read!(Path.join(entry, ".paquets")) == paquets |> Enum.sort() |> Enum.join()
      published = amorce_files(entry)

      # Sa ligne de mesure, au format de l'instrument, rangée pour le bilan du job.
      assert cold.mesure =~ ~r/\ABANC-MESURE v1 step=amorce type=run ecrits_octets=-?\d+ /
      assert cold.mesure =~ ~r/ duree_ms=\d+ code_sortie=0\n\z/

      warm = amorce_run(tmp, set)
      assert warm.code == 0, warm.out
      assert warm.out =~ "amorce : paquets en cache, rien de téléchargé : #{entry}\n"
      assert warm.out =~ "à chaud : aucun index apt lu ni téléchargé, aucun paquet téléchargé."
      assert [_pose] = warm.apt_get
      assert {warm.apt_cache, warm.dpkg_deb} == {[], []}
      assert_posed(warm, entry)
      assert amorce_entry(set) == entry
      assert amorce_files(entry) == published
    end

    test "la clé : les versions de l'image, ses sources, la déclaration ; pas son ordre", %{
      tmp_dir: tmp
    } do
      set = amorce_set(tmp, "cle")
      cold = amorce_run(tmp, set)
      assert cold.code == 0, cold.out
      first = amorce_entry(set)
      published = amorce_files(first)

      # Les mêmes paquets, dans un autre ordre : la même entrée, relue.
      same = amorce_run(tmp, set, paquets: "libc6-dev  curl\ngit git")
      assert same.code == 0, same.out
      assert same.out =~ "paquets en cache, rien de téléchargé : #{first}\n"

      # Chaque changement de ce dont l'installation dépend : une nouvelle entrée, résolue de
      # nouveau ; les précédentes ni relues ni réécrites. La première : une `debian:trixie`
      # réémise avec une libc plus récente, dont le nom de paquet n'a pas changé.
      image = fn rel, body ->
        fn ->
          File.write!(Path.join(set.image, rel), body)
          []
        end
      end

      changes = [
        image.("var/lib/dpkg/status", amorce_status("2.41-12+deb13u1")),
        image.("etc/apt/sources.list.d/autre.sources", "Types: deb\n"),
        image.("etc/os-release", @amorce_os_release <> "VERSION_ID=\"13.2\"\n"),
        fn -> [paquets: "git curl"] end,
        fn -> [revision: "2"] end
      ]

      for {change, n} <- Enum.with_index(changes, 2) do
        run = amorce_run(tmp, set, change.())
        assert run.code == 0, run.out
        assert run.out =~ "absent du cache", run.out
        assert Enum.any?(run.apt_get, &(&1 =~ " update ")), run.out
        assert length(File.ls!(amorce_root(set))) == n
      end

      assert amorce_files(first) == published
    end

    test "une entrée modifiée depuis sa publication : rouge, ni relue, ni repréparée, intacte", %{
      tmp_dir: tmp
    } do
      git = "debs/git_2.47.3-0+deb13u1_amd64.deb"

      for {name, alter} <- [
            {"modifie", fn e -> File.write!(Path.join(e, git), "un autre git\n") end},
            {"ajoute", fn e -> File.write!(Path.join(e, "debs/intrus_1_amd64.deb"), "x") end},
            {"retire", fn e -> File.rm!(Path.join(e, git)) end},
            {"paquets", fn e -> File.write!(Path.join(e, ".paquets"), "") end},
            {"sans-somme", fn e -> File.rm!(Path.join(e, ".contenu")) end}
          ] do
        set = amorce_set(tmp, "altere-#{name}")
        cold = amorce_run(tmp, set)
        assert cold.code == 0, cold.out
        entry = amorce_entry(set)

        alter.(entry)
        altered = amorce_files(entry)
        run = amorce_run(tmp, set)
        assert run.code == 1, "#{name} : #{run.out}"
        assert run.out =~ "#{entry} existe mais n'est pas une entrée valide", run.out
        assert {run.apt_get, run.apt_cache} == {[], []}, "#{name} : #{run.out}"
        assert amorce_entry(set) == entry
        assert amorce_files(entry) == altered, "#{name} : l'entrée a été réécrite"
      end
    end

    test "deux préparations en course : une seule publie, l'autre pose l'entrée publiée", %{
      tmp_dir: tmp
    } do
      set = amorce_set(tmp, "course")
      barrier = Path.join(set.base, "barriere")
      File.mkdir_p!(barrier)
      amorce_bin(tmp)

      tasks =
        for _ <- 1..2 do
          Task.async(fn -> amorce_run(tmp, set, env: [{"FAUX_BARRIERE", barrier}]) end)
        end

      [a, b] = Task.await_many(tasks, 60_000)
      assert a.code == 0, a.out
      assert b.code == 0, b.out
      # Les deux ont préparé : la barrière les a tenus ensemble au téléchargement.
      assert length(File.ls!(barrier)) == 2
      assert Enum.count([a, b], &(&1.out =~ @amorce_lost)) == 1, a.out <> b.out
      entry = amorce_entry(set)
      assert_posed(a, entry)
      assert_posed(b, entry)

      warm = amorce_run(tmp, set)
      assert warm.code == 0, warm.out
      assert [_pose] = warm.apt_get
    end

    test "sans cache utilisable : préparé dans le temporaire du job, vert, le journal le dit", %{
      tmp_dir: tmp
    } do
      set = amorce_set(tmp, "sans-cache")
      run = amorce_run(tmp, set, cache: Path.join(set.base, "absent"))
      assert run.code == 0, run.out
      assert run.out =~ "LCARS_CI_CACHE_DIR inutilisable"
      assert [key] = File.ls!(Path.join(run.temp, "outils-sans-cache/amorce"))
      assert_posed(run, Path.join(run.temp, "outils-sans-cache/amorce/#{key}"))
      assert File.ls!(set.cache) == []
    end
  end

  describe "amorce.sh : chaque garde rougit, sans rien publier" do
    test "une déclaration vide ou qui n'est pas un paquet : refusée avant tout apt-get", %{
      tmp_dir: tmp
    } do
      set = amorce_set(tmp, "declaration")

      for {paquets, said} <- [
            {"", "AMORCE_PAQUETS ne déclare aucun paquet."},
            {"git;id", "« git;id » n'est pas un paquet"},
            {"git $(id)", "« $(id) » n'est pas un paquet"},
            {"Git", "« Git » n'est pas un paquet"}
          ] do
        run = amorce_run(tmp, set, paquets: paquets)
        assert_amorce_unpublished(run, set, said)
        assert run.apt_get == [], run.out
      end
    end

    test "une image sans état dpkg : ce n'est pas une Debian ou une Ubuntu, refusée", %{
      tmp_dir: tmp
    } do
      set = amorce_set(tmp, "pas-debian")
      File.rm!(Path.join(set.image, "var/lib/dpkg/status"))
      run = amorce_run(tmp, set)
      assert_amorce_unpublished(run, set, "ce n'est pas une image Debian ou Ubuntu.")
      assert run.apt_get == [], run.out
    end

    test "un .deb qui ne porte pas la somme SHA256 de l'index signé : rien de publié ni posé", %{
      tmp_dir: tmp
    } do
      set = amorce_set(tmp, "somme")
      run = amorce_run(tmp, set, env: [{"FAUX_SOMME_AUTRE", "git"}])
      said = "git_2.47.3-0+deb13u1_amd64.deb ne porte pas la somme SHA256 que donne l'index signé"
      assert_amorce_unpublished(run, set, said)
    end

    test "un .deb de la résolution absent, ou un .deb hors d'elle : rien de publié ni posé", %{
      tmp_dir: tmp
    } do
      curl = "curl_8.14.1-2+deb13u7_amd64.deb"
      intrus = "intrus_1_amd64.deb"

      for {name, env, said} <- [
            {"manque", [{"FAUX_MANQUE", curl}], "#{curl}, dans la résolution, n'a pas"},
            {"hors", [{"FAUX_HORS", intrus}], "téléchargés hors de la résolution : #{intrus}"}
          ] do
        set = amorce_set(tmp, name)
        run = amorce_run(tmp, set, env: env)
        assert_amorce_unpublished(run, set, said)
      end
    end

    test "un index qui ne se met pas à jour : trois essais, puis rouge, rien de publié", %{
      tmp_dir: tmp
    } do
      set = amorce_set(tmp, "index")
      run = amorce_run(tmp, set, env: [{"FAUX_UPDATE_ROUGE", "1"}])
      assert_amorce_unpublished(run, set, "apt-get update n'a pas abouti en trois essais")
      assert length(run.apt_get) == 3, run.out
      assert Enum.all?(run.apt_get, &(&1 =~ ~r/ update --error-on=any$/)), run.out
    end

    test "un paquet déclaré que la pose n'a pas installé : rouge", %{tmp_dir: tmp} do
      set = amorce_set(tmp, "pose")
      run = amorce_run(tmp, set, env: [{"FAUX_POSE_OUBLIE", "curl"}])
      assert run.code == 1, run.out
      assert run.out =~ "amorce : curl n'est pas installé après la pose.", run.out
      assert run.mesure =~ " code_sortie=1\n"
    end
  end

  describe "le ci.yml du gabarit ne dépend de rien hors du dépôt" do
    test "ses seuls `uses:` sont actions/checkout@v4 et actions/upload-artifact@v4", %{
      tmp_dir: tmp
    } do
      wf = tmp |> rail("p") |> read_wf()
      uses = for s <- steps(wf), is_binary(s["uses"]), uniq: true, do: s["uses"]
      assert uses != []
      assert uses -- ["actions/checkout@v4", "actions/upload-artifact@v4"] == []

      for s <- steps(wf), field <- ["run", "shell"], is_binary(s[field]) do
        refute Enum.any?(code_lines(s[field]), &(&1 =~ "ci-banc")), "#{s["name"]} nomme ci-banc"
      end
    end
  end

  describe "un projet neuf, face complète" do
    test "porte ci.yml et scripts/ci au complet, et le ci.yml n'appelle aucun fichier absent", %{
      tmp_dir: tmp
    } do
      dir = Path.join(tmp, "neuf")
      assert :ok = Scaffold.main(dir, "neuf", today: "2026-11-27")

      for rel <- template_rail_files() -- [@guide] do
        assert File.read!(Path.join(dir, rel)) == File.read!(face_path(rel)),
               "#{rel} n'arrive pas intact dans le dépôt"
      end

      guide = File.read!(Path.join(dir, @guide))
      assert guide =~ "**Date** : 2026-11-27"
      refute guide =~ ~r/\$\{(REPO_NAME|CI_STANCE|REPO_DESCRIPTION|YEAR|MONTH|DAY)\}/

      called =
        for s <- steps(read_wf(dir)),
            field <- ["run", "shell"],
            is_binary(s[field]),
            path <- Regex.scan(~r{scripts/ci/[A-Za-z0-9_./-]+\.sh}, s[field]) |> List.flatten(),
            uniq: true,
            do: path

      assert "scripts/ci/mesure.sh" in called
      for path <- called, do: assert(File.regular?(Path.join(dir, path)), "#{path} absent")
    end
  end

  describe "adoption, import et changement de carte posent aussi scripts/ci" do
    test "ci_workflows/3 pose scripts/ci au complet, et ne remplace aucun fichier présent", %{
      tmp_dir: tmp
    } do
      dir = Path.join(tmp, "adopte")
      mine = Path.join(dir, "scripts/ci/recettes/rust.sh")
      File.mkdir_p!(Path.dirname(mine))
      File.write!(mine, "# la recette du projet\n")

      assert {:ok, added} = Scaffold.ci_workflows(dir, "adopte", [])
      expected = template_rail_files() -- ["scripts/ci/recettes/rust.sh"]

      for rel <- expected do
        assert rel in added, "#{rel} n'est pas posé par ci_workflows/3"
        assert File.regular?(Path.join(dir, rel))
      end

      refute "scripts/ci/recettes/rust.sh" in added
      assert File.read!(mine) == "# la recette du projet\n"
    end

    test "reset_ci_workflows/3 remet scripts/ci à l'état livré, garde ce qu'il ne nomme pas", %{
      tmp_dir: tmp
    } do
      dir = Path.join(tmp, "repare")
      mine = Path.join(dir, "scripts/ci/recettes/rust.sh")
      other = Path.join(dir, "scripts/ci/le-mien.sh")
      File.mkdir_p!(Path.dirname(mine))
      File.write!(mine, "# cassée\n")
      File.write!(other, "# à moi\n")

      assert {:ok, written} = Scaffold.reset_ci_workflows(dir, "repare", [])

      for rel <- template_rail_files() do
        assert rel in written, "#{rel} n'est pas posé par reset_ci_workflows/3"
      end

      assert File.read!(mine) == File.read!(face_path("scripts/ci/recettes/rust.sh"))
      refute "scripts/ci/le-mien.sh" in written
      assert File.read!(other) == "# à moi\n"
    end
  end

  describe "la garde des actions" do
    setup %{tmp_dir: tmp} do
      dir = rail(tmp, "garde")
      guard = step(read_wf(dir), "Garde des actions")
      assert guard, "le step « Garde des actions » a disparu"
      %{dir: dir, guard: guard}
    end

    test "elle joue sur chaque run : sans `if:`, avant la portée, lisant les workflows", %{
      guard: guard,
      dir: dir
    } do
      refute Map.has_key?(guard, "if")
      names = Enum.map(steps(read_wf(dir)), & &1["name"])
      i = fn name -> Enum.find_index(names, &(&1 == name)) end
      assert i.("Garde des actions") < i.("Portée du diff")
      assert guard["run"] =~ ".gitea/workflows/"
      refute guard["run"] =~ "${{"
    end

    test "verte sur le gabarit lui-même, et sur une action en commentaire", %{
      tmp_dir: tmp,
      dir: dir,
      guard: guard
    } do
      File.write!(
        Path.join(dir, ".gitea/workflows/autre.yaml"),
        "jobs:\n  t:\n    steps:\n      # - uses: actions/cache@v4\n" <>
          "      - uses: actions/checkout@v4\n      - uses: actions/upload-artifact@v4\n"
      )

      {out, code} = run_step(tmp, dir, guard)
      assert code == 0, out
      assert out =~ "3 workflow(s) lu(s)"
    end

    test "rouge sur actions/cache, setup-* ou dtolnay/rust-toolchain, en nommant le fichier", %{
      tmp_dir: tmp,
      dir: dir,
      guard: guard
    } do
      for {file, uses} <- [
            {"cache.yml", "actions/cache@v4"},
            {"node.yml", "actions/setup-node@v4"},
            {"beam.yaml", "erlef/setup-beam@v1"},
            {"gradle.yml", "gradle/actions/setup-gradle@v4"},
            {"rust.yml", "dtolnay/rust-toolchain@stable"},
            {"url.yml", "https://github.com/actions/cache@v4"}
          ] do
        path = Path.join(dir, ".gitea/workflows/#{file}")
        File.write!(path, "jobs:\n  t:\n    steps:\n      - name: x\n        uses: #{uses}\n")

        {out, code} = run_step(tmp, dir, guard)
        assert code != 0, "#{uses} : la garde est restée verte\n#{out}"
        assert out =~ ".gitea/workflows/#{file}:5 — uses: #{uses}"
        assert out =~ "scripts/ci/recettes/"
        assert out =~ "scripts/ci/README.md"
        File.rm!(path)
      end
    end
  end

  describe "la posture de la carte" do
    test "imprimée sous les deux cartes ; sous `ci: ignore`, un reçu et pas de suite", %{
      tmp_dir: tmp
    } do
      ignore = ["recu du plancher", "N'y pose pas de suite", "un REÇU"]
      required = ["Pose ta commande de test", "recettes de scripts/ci", "un REÇU"]

      for {stance, expected, absent} <- [
            {:ignore, ignore, "Pose ta commande de test"},
            {:required, required, "recu du plancher"}
          ] do
        dir = rail(tmp, "carte-#{stance}", ci_stance: stance)
        posture = step(read_wf(dir), "Ce que ce vert veut dire")
        refute Map.has_key?(posture, "if")

        {out, code} = run_step(tmp, dir, posture)
        assert code == 0, out
        for e <- expected, do: assert(out =~ e, "#{stance} : « #{e} » absent\n#{out}")
        refute out =~ absent
        refute out =~ "CI_STANCE"
        refute out =~ "porte deja ta toolchain"
      end
    end
  end
end
