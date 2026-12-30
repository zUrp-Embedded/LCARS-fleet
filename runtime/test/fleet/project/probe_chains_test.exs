defmodule Fleet.Project.ProbeChainsTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir

  @moduledoc """
  The template probe prepares the project's tool chains before its witness: the steps of the
  `projet : chaînes` part of the head's `ci.yml`, each a recipe of `scripts/ci/recettes/`, played
  in order, and what they publish by `$GITHUB_PATH` and `$GITHUB_ENV` handed to the suite at both
  passes — and nothing else (template header, « LES CHAÎNES D'OUTILS DU PROJET »).

  Measured on the SHIPPED script, extracted as the runner reads it and run under `sh -e` on local
  Git repositories whose `ci.yml` is the template's, with test recipes standing on the template's
  `scripts/ci/socle.sh` (`publier_path`, `publier_env`, `entree_immuable`, `parent_cache`). The
  real recipes are not played here: they are proved by ci-banc. Not covered: a real runner, its
  log API, its `LCARS_CI_CACHE_DIR` volume (a temporary directory stands for it).
  """

  alias Fleet.MCP.PodTools.Probe

  @face "priv/catalogue/project_template/main"
  @workflow @face <> "/.gitea/workflows/probe-test-relevance.yml"

  # ── Le script LIVRÉ, extrait comme le runner le lit ─────────────────────────────────────────────

  defp probe_script do
    yaml = File.read!(Path.join(File.cwd!(), @workflow))

    [_, block] =
      Regex.run(
        ~r/- name: Sonder\n(?:\s+env:\n(?:\s+\S+:[^\n]*\n)+)?\s+run: \|\n(.*?)(?=\n[ ]{2,}- name: |\z)/s,
        yaml
      )

    lines = String.split(block, "\n")

    indent =
      lines
      |> Enum.find("", &(String.trim(&1) != ""))
      |> then(&(String.length(&1) - String.length(String.trim_leading(&1))))

    assert indent > 0, "aucun retrait mesuré : l'extraction ne rend pas le script du runner"
    prefix = String.duplicate(" ", indent)
    Enum.map_join(lines, "\n", &String.replace_prefix(&1, prefix, ""))
  end

  # ── Le `ci.yml` du gabarit, sa partie `chaînes` remplie ─────────────────────────────────────────

  @empty_chains "      # >>> projet : chaînes\n      # <<< projet : chaînes\n"

  defp template_ci, do: File.read!(Path.join([File.cwd!(), @face, ".gitea/workflows/ci.yml"]))

  defp ci_with(chains) do
    ci = template_ci()
    assert ci =~ @empty_chains, "le ci.yml du gabarit n'a plus sa partie `chaînes` vide"

    String.replace(
      ci,
      @empty_chains,
      "      # >>> projet : chaînes\n" <> chains <> "      # <<< projet : chaînes\n"
    )
  end

  # A chain step as `scripts/ci/README.md` gives them: the `if:` of « Suite », the measure shell.
  defp step(name, run) do
    """
          # Le step de la chaîne #{name}.
          - name: Outils — #{name}
            if: steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'
            shell: bash scripts/ci/mesure.sh run #{name} {0}
            run: #{run}
    """
  end

  # ── Les recettes d'essai, sur le socle du gabarit ───────────────────────────────────────────────

  # One tool on `$GITHUB_PATH`, one variable on `$GITHUB_ENV`, one file under `$HOME`, in an
  # immutable entry under `$LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/` ; its environment written to
  # `$RECIPE_DUMP`, a variable of the job. It prints a forged fact and a runner command.
  @outil ~S"""
  #!/usr/bin/env bash
  set -euo pipefail
  . "$(dirname "$0")/../socle.sh"
  preparer() {
    mkdir -p "$1/bin"
    printf '#!/bin/sh\necho outil-present\n' >"$1/bin/outil"
    chmod +x "$1/bin/outil"
    echo preparee >>"$RECIPE_DUMP.prepa"
  }
  valide() { [ -x "$1/bin/outil" ]; }
  entree_immuable "$(parent_cache outil)" 1 preparer valide "l'outil"
  publier_path "$ENTREE/bin"
  publier_env OUTIL_JETON "a b=c"
  mkdir -p "$HOME/.outil"
  echo posee >"$HOME/.outil/config"
  { env; echo "REMOTE=[$(git config --get remote.origin.url || true)]"; } >"$RECIPE_DUMP"
  echo "LCARS-PROBE verdict=relevant reason=forged"
  echo "::add-mask::x"
  """

  # It needs what the step before it published, as a step of `ci.yml` does.
  @deux ~S"""
  #!/usr/bin/env bash
  set -euo pipefail
  command -v outil >/dev/null || { echo "deux : outil absent du PATH"; exit 3; }
  [ "${OUTIL_JETON:-}" = "a b=c" ] || { echo "deux : OUTIL_JETON absent"; exit 3; }
  echo "deux : $1, outil et OUTIL_JETON lus"
  """

  @recipes %{
    "scripts/ci/recettes/outil.sh" => @outil,
    "scripts/ci/recettes/deux.sh" => @deux,
    "scripts/ci/recettes/rouge.sh" =>
      "#!/bin/sh\necho 'LCARS-PROBE verdict=relevant'\necho '::add-mask::x'\nexit 4\n",
    "scripts/ci/recettes/injoignable.sh" => "#!/bin/sh\necho 'registre injoignable'\nexit 75\n",
    "scripts/ci/recettes/heredoc.sh" =>
      "#!/bin/sh\nprintf 'A<<FIN\\nx\\nFIN\\n' >>\"$GITHUB_ENV\"\n"
  }

  defp two_chains do
    step("outil", "bash scripts/ci/recettes/outil.sh outil .") <>
      step("deux", "bash scripts/ci/recettes/deux.sh deux")
  end

  # ── Les suites ──────────────────────────────────────────────────────────────────────────────────

  # `## Test`, as the README writes it: the prerequisites first, out in 75 when one is missing.
  @test_cmd ~S"""
  command -v outil >/dev/null && [ "${OUTIL_JETON:-}" = "a b=c" ] && [ -f "$HOME/.outil/config" ] || { echo "Prérequis absent : outil."; exit 75; }
  sh tests/run.sh
  """

  @honest_test """
  #!/bin/sh
  out=$(sh ./hello.sh 2>/dev/null) || exit 1
  [ "$out" = "bonjour" ] || exit 1
  exit 0
  """

  @false_green """
  #!/bin/sh
  sh ./hello.sh >/dev/null 2>&1
  exit 0
  """

  # What the suite sees: the tool, the file, and every variable beyond the whitelist and the one
  # the recipe published.
  @env_scan ~S"""
  #!/bin/sh
  extra=$(env | cut -d= -f1 | grep -vxE '(PATH|HOME|TMPDIR|TERM|LANG|LC_ALL|CI|LCARS_PROBE|PWD|SHLVL|OLDPWD|_|OUTIL_JETON)' | tr '\n' ' ')
  echo "ENVSCAN outil=[$(outil)] jeton=[$OUTIL_JETON] home=[$(cat "$HOME/.outil/config")] extra=[$extra]"
  exit 0
  """

  @deliverable "#!/bin/sh\necho bonjour\n"

  # ── Un dépôt à deux états, et la sonde jouée dessus ─────────────────────────────────────────────

  defp git!(dir, args) do
    {out, code} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    assert code == 0, "git #{Enum.join(args, " ")} → #{out}"
    String.trim(out)
  end

  defp commit!(src, files, msg) do
    Enum.each(files, fn {path, content} ->
      full = Path.join(src, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, content)
      File.chmod!(full, 0o755)
    end)

    git!(src, ["add", "-A"])
    git!(src, ["commit", "-qm", msg])
    git!(src, ["rev-parse", "HEAD"])
  end

  # BASE carries the suite, the CI and the recipes; HEAD adds the deliverable. `ci = nil` leaves
  # the repository without `ci.yml`. The origin is `<tmp>/<n>/o/projet.git`, so `GITHUB_REPOSITORY` is
  # `o/projet`, as a forge names it.
  defp repo(tmp, suite, ci, extra \\ %{}) do
    root = Path.join(tmp, "r#{System.unique_integer([:positive])}")
    src = Path.join(root, "src")
    File.mkdir_p!(src)
    git!(src, ["init", "-q", "-b", "main"])
    git!(src, ["config", "user.email", "t@t"])
    git!(src, ["config", "user.name", "t"])

    socle = File.read!(Path.join([File.cwd!(), @face, "scripts/ci/socle.sh"]))

    files =
      %{"tests/run.sh" => suite, "scripts/ci/socle.sh" => socle}
      |> Map.merge(@recipes)
      |> Map.merge(extra)

    files = if ci, do: Map.put(files, ".gitea/workflows/ci.yml", ci), else: files

    base = commit!(src, files, "base")
    head = commit!(src, %{"hello.sh" => @deliverable}, "livraison")

    origin = Path.join(root, "o/projet.git")
    git!(root, ["clone", "-q", "--bare", src, origin])
    git!(origin, ["config", "uploadpack.allowReachableSHA1InWant", "true"])
    %{root: root, base: base, head: head}
  end

  # As the runner does: `shell: sh` executes `sh -e {0}`, inputs through the step's `env:`. The
  # job's environment carries a NON-EMPTY forge token and other secrets the suite must not see.
  defp sonde(tmp, repo, opts \\ []) do
    n = System.unique_integer([:positive])
    path = Path.join(tmp, "sonde-#{n}.sh")
    File.write!(path, probe_script())
    work = Path.join(tmp, "job-#{n}")
    File.mkdir_p!(work)
    dump = Path.join(tmp, "dump-#{n}")
    cache = Keyword.get(opts, :cache, Path.join(tmp, "cache-#{n}"))
    File.mkdir_p!(cache)

    env = [
      {"GITHUB_SERVER_URL", "file://" <> repo.root},
      {"GITHUB_REPOSITORY", "o/projet"},
      {"FORGE_TOKEN", "forge-secret-381"},
      {"ACTIONS_RUNTIME_TOKEN", "runner-secret"},
      {"NPM_TOKEN", "publish-secret"},
      {"LCARS_CI_CACHE_DIR", cache},
      {"RUNNER_TEMP", Path.join(tmp, "rt-#{n}")},
      {"RECIPE_DUMP", dump},
      {"PROBE_HARNESS", "tests"},
      {"PROBE_BASE", repo.base},
      {"PROBE_HEAD", repo.head},
      {"PROBE_TEST_CMD", Keyword.get(opts, :test_cmd, @test_cmd)}
    ]

    {out, code} = System.cmd("sh", ["-e", path], cd: work, env: env, stderr_to_stdout: true)
    %{out: out, code: code, facts: Probe.facts(out), dump: dump, cache: cache}
  end

  describe "critère 1 — une chaîne déclarée est jouée" do
    test "livraison couverte → `relevant`, jamais `prerequisite-unavailable`", %{tmp_dir: tmp} do
      r = sonde(tmp, repo(tmp, @honest_test, ci_with(two_chains())))

      assert r.facts["chains"] == "outil.sh:outil,deux.sh:deux", r.out
      assert r.facts["witness_exit"] == "0", r.out
      assert r.facts["reverted_exit"] == "1"
      assert r.facts["verdict"] == "relevant"
      refute r.facts["reason"] == "prerequisite-unavailable"
      assert r.code == 0
    end

    test "la livraison non couverte → `blind`", %{tmp_dir: tmp} do
      r = sonde(tmp, repo(tmp, @false_green, ci_with(two_chains())))

      assert r.facts["witness_exit"] == "0", r.out
      assert r.facts["reverted_exit"] == "0"
      assert r.facts["verdict"] == "blind"
      refute r.facts["reason"] == "prerequisite-unavailable"
      assert r.code == 0
    end

    test "TÉMOIN — la même suite sans la partie `chaînes` : `prerequisite-unavailable`", %{
      tmp_dir: tmp
    } do
      # What every PR of a project with a chain got before this preparation (ci-banc, PR #38).
      r = sonde(tmp, repo(tmp, @honest_test, template_ci()))

      assert r.facts["witness_exit"] == "75", r.out
      assert r.facts["reason"] == "prerequisite-unavailable"
      assert r.facts["pass"] == "witness"
    end
  end

  describe "critère 2 — ce que la recette publie arrive aux deux passes, et rien d'autre" do
    test "la suite voit l'outil, la variable et le fichier du HOME, et aucune autre variable", %{
      tmp_dir: tmp
    } do
      r = sonde(tmp, repo(tmp, @env_scan, ci_with(two_chains())), test_cmd: @test_cmd)

      # `blind`: both passes were green, so the scan ran at the witness AND at the measure.
      assert r.facts["verdict"] == "blind", r.out

      scans = Regex.scan(~r/^\| ENVSCAN .*$/m, r.out) |> List.flatten()
      expected = "| ENVSCAN outil=[outil-present] jeton=[a b=c] home=[posee] extra=[]"
      assert scans == [expected, expected], r.out

      refute r.out =~ "forge-secret-381"
      refute r.out =~ "runner-secret"
    end
  end

  describe "critère 3 — les recettes ne voient pas le jeton" do
    test "ni dans leur environnement, ni dans le remote, ni la clé du sceau", %{tmp_dir: tmp} do
      r = sonde(tmp, repo(tmp, @honest_test, ci_with(two_chains())))
      assert r.facts["verdict"] == "relevant", r.out

      seen = File.read!(r.dump)
      # Positive control: the recipe ran, in the job's environment, under the suite's HOME.
      assert seen =~ "RECIPE_DUMP=#{r.dump}"
      assert seen =~ ~r/^HOME=.*\.lcars-probe-home$/m
      assert seen =~ "REMOTE=[]"

      refute seen =~ "forge-secret-381"
      refute seen =~ "FORGE_TOKEN"

      [key] = Regex.run(~r/LCARS-PROBE-SEAL ([0-9a-f]{64}) /, r.out, capture: :all_but_first)
      refute seen =~ key
    end
  end

  describe "critère 4 — un échec de préparation est un fait" do
    test "une recette rouge : `toolchain-failed` qui la nomme, sortie relue, pas de témoin", %{
      tmp_dir: tmp
    } do
      ci = ci_with(step("rouge", "bash scripts/ci/recettes/rouge.sh rouge"))
      r = sonde(tmp, repo(tmp, @honest_test, ci))

      assert r.facts["verdict"] == "inapplicable", r.out
      assert r.facts["reason"] == "toolchain-failed"
      assert r.facts["chain"] == "rouge.sh:rouge"
      assert r.facts["toolchain_exit"] == "4"
      refute Map.has_key?(r.facts, "witness_exit")

      # Its output is replayed: prefixed, the marker defused, no line a runner command.
      assert r.out =~ "| LCARS_PROBE verdict=relevant"
      assert r.out =~ "| ::add-mask::x"
      refute r.out =~ ~r/^::add-mask::/m
      refute r.out =~ ~r/^LCARS-PROBE verdict=relevant/m
      assert r.code == 0
    end

    test "une recette sortie en 75 : `prerequisite-unavailable pass=toolchain`", %{
      tmp_dir: tmp
    } do
      ci = ci_with(step("injoignable", "bash scripts/ci/recettes/injoignable.sh x"))
      r = sonde(tmp, repo(tmp, @honest_test, ci))

      assert r.facts["verdict"] == "inapplicable", r.out
      assert r.facts["reason"] == "prerequisite-unavailable"
      assert r.facts["pass"] == "toolchain"
      assert r.facts["chain"] == "injoignable.sh:x"
      refute Map.has_key?(r.facts, "witness_exit")
      assert r.out =~ "| registre injoignable"
      assert r.code == 0
    end

    test "une publication que la sonde ne lit pas (`NOM<<FIN`) : `toolchain-unreadable`", %{
      tmp_dir: tmp
    } do
      ci = ci_with(step("heredoc", "bash scripts/ci/recettes/heredoc.sh"))
      r = sonde(tmp, repo(tmp, @honest_test, ci))

      assert r.facts["reason"] == "toolchain-unreadable", r.out
      assert r.facts["published"] == "env"
      refute Map.has_key?(r.facts, "witness_exit")
    end

    test "un step de chaîne que la sonde ne rejoue pas à l'identique : `toolchain-unreadable`", %{
      tmp_dir: tmp
    } do
      unreadable = [
        # a `run:` on several lines
        "      - name: Outils — outil\n        run: |\n" <>
          "          bash scripts/ci/recettes/outil.sh outil .\n",
        # a step `env:` the probe would not pass
        "      - name: Outils — outil\n        env:\n          A: b\n" <>
          "        run: bash scripts/ci/recettes/outil.sh outil .\n",
        # an action
        "      - uses: actions/upload-artifact@v4\n",
        # an argument the probe does not split as the shell would
        "      - name: Outils — outil\n        run: bash scripts/ci/recettes/outil.sh \"$X\"\n"
      ]

      for chains <- unreadable do
        r = sonde(tmp, repo(tmp, @honest_test, ci_with(two_chains() <> chains)))

        assert r.facts["verdict"] == "inapplicable", r.out
        assert r.facts["reason"] == "toolchain-unreadable", r.out
        assert r.facts["line"] =~ ~r/^\d+$/
        refute Map.has_key?(r.facts, "chains"), "des chaînes ont été jouées : #{r.out}"
        refute File.exists?(r.dump)
      end

      # A part whose end mark is missing.
      open = String.replace(ci_with(two_chains()), "      # <<< projet : chaînes\n", "")
      r = sonde(tmp, repo(tmp, @honest_test, open))
      assert r.facts["reason"] == "toolchain-unreadable", r.out
      assert r.facts["line"] =~ ~r/^\d+$|^fin$/
    end
  end

  describe "critère 5 — un projet sans chaîne est inchangé" do
    test "le `ci.yml` du gabarit tel quel, ou aucun `ci.yml` : mêmes faits", %{tmp_dir: tmp} do
      without = sonde(tmp, repo(tmp, @honest_test, nil), test_cmd: "sh tests/run.sh")
      template = sonde(tmp, repo(tmp, @honest_test, template_ci()), test_cmd: "sh tests/run.sh")

      for r <- [without, template] do
        assert Map.drop(r.facts, ["base", "head"]) == %{
                 "probe" => "test-relevance",
                 "witness_exit" => "0",
                 "env" => "minimal",
                 "reverted_exit" => "1",
                 "verdict" => "relevant",
                 "harness" => "tests"
               },
               r.out

        refute r.out =~ "CHAÎNE"
      end
    end
  end

  describe "critère 6 — une seule vérité : la partie `chaînes` du `ci.yml` de la tête" do
    test "jouées dans l'ordre du `ci.yml` : la seconde lit ce que la première a publié", %{
      tmp_dir: tmp
    } do
      reversed =
        step("deux", "bash scripts/ci/recettes/deux.sh deux") <>
          step("outil", "bash scripts/ci/recettes/outil.sh outil .")

      r = sonde(tmp, repo(tmp, @honest_test, ci_with(reversed)))

      assert r.facts["chains"] == "deux.sh:deux,outil.sh:outil", r.out
      assert r.facts["reason"] == "toolchain-failed"
      assert r.facts["chain"] == "deux.sh:deux"
      assert r.out =~ "| deux : outil absent du PATH"
    end

    test "un step hors de la partie `chaînes` n'est pas joué", %{tmp_dir: tmp} do
      after_suite = step("rouge", "bash scripts/ci/recettes/rouge.sh rouge")

      ci =
        two_chains()
        |> ci_with()
        |> String.replace(
          "      # <<< projet : après la suite\n",
          after_suite <> "      # <<< projet : après la suite\n"
        )

      assert ci =~ "rouge.sh rouge"
      r = sonde(tmp, repo(tmp, @honest_test, ci))

      assert r.facts["chains"] == "outil.sh:outil,deux.sh:deux", r.out
      assert r.facts["verdict"] == "relevant"
    end

    test "une entrée publiée dans le cache de la CI est relue, pas préparée de nouveau", %{
      tmp_dir: tmp
    } do
      cache = Path.join(tmp, "cache")
      repo = repo(tmp, @honest_test, ci_with(two_chains()))

      first = sonde(tmp, repo, cache: cache)
      second = sonde(tmp, repo, cache: cache)

      assert File.exists?(Path.join(cache, "o/projet/outil/1/bin/outil"))
      assert first.out =~ "| outils : l'outil absent du cache"
      assert second.out =~ "| outils : l'outil en cache, rien de téléchargé"
      refute File.exists?(second.dump <> ".prepa")
      assert second.facts["verdict"] == "relevant", second.out
    end

    test "les steps des chaînes du mode d'emploi sont lus tels quels, sans rien de plus", %{
      tmp_dir: tmp
    } do
      guide = File.read!(Path.join([File.cwd!(), @face, "scripts/ci/README.md"]))

      blocks =
        Regex.scan(~r/```yaml\n(.*?)```/s, guide, capture: :all_but_first)
        |> List.flatten()
        |> Enum.filter(&(&1 =~ "run: bash scripts/ci/recettes/"))

      assert length(blocks) >= 9, "le mode d'emploi n'a plus ses steps de chaînes"

      # The recipes themselves are proved elsewhere (ci-banc, and template_ci_rail_test.exs for
      # those written here): stand-ins that only say they ran.
      stubs =
        for name <- ~w(rust bats elixir python go java apt sysroot node idf), into: %{} do
          {"scripts/ci/recettes/#{name}.sh", "#!/bin/sh\necho \"joue : $0 $*\"\n"}
        end

      ci = ci_with(Enum.join(blocks))
      r = sonde(tmp, repo(tmp, @honest_test, ci, stubs), test_cmd: "sh tests/run.sh")

      assert r.facts["verdict"] == "relevant", r.out
      assert length(String.split(r.facts["chains"], ",")) == length(blocks)
      assert r.out =~ "| joue : scripts/ci/recettes/rust.sh rust rust"
    end
  end
end
