defmodule Fleet.Project.CiDocScopeTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir

  @moduledoc """
  Joue sous bash le step « Portée du diff » du `ci.yml` du gabarit, tel que
  `Scaffold.ci_workflows/3` le pose sur un dépôt vide, sur des dépôts Git locaux témoins :
  il ne rend `doc_only=true` que pour un diff de documentation seule depuis la merge-base
  avec `main`, et la suite joue dans tous les autres cas — `push` compris, qui n'est plus un
  déclencheur du gabarit, et le run quotidien `schedule`, qui n'a pas de diff. La garde « Déjà
  vert », qui reprend sous tout déclencheur le vert d'un autre run de `ci.yml` sur le même
  commit, est jouée par `Fleet.Project.CiMainDailyTest`.
  Le checkout ne prend que le commit testé (`fetch-depth: 1`) : la portée rapatrie elle-même
  l'histoire des commits, et un clone superficiel ne joue la suite que si la forge ne la sert pas.
  Ce harnais ne reproduit pas le runner : le câblage `if:` des steps et la profondeur du
  checkout sont lus sur le YAML, pas exécutés.
  """

  alias Fleet.Project.Onboard.Scaffold
  alias Fleet.Workflow.{DocBound, StepOutputs}

  @template_ci "priv/catalogue/project_template/main/.gitea/workflows/ci.yml"

  # ── Le workflow tel qu'il arrive sur un dépôt importé ─────────────────────────────────────────

  # `ci_workflows/3` sur un dépôt vide : ce que le dépôt reçoit est ce que le test joue.
  defp scaffolded(tmp, opts \\ []) do
    dir = Path.join(tmp, "importe-#{Keyword.get(opts, :ci_stance, :defaut)}")
    File.mkdir_p!(dir)
    assert {:ok, added} = Scaffold.ci_workflows(dir, "importe", opts)
    assert ".gitea/workflows/ci.yml" in added
    {:ok, wf} = YamlElixir.read_from_file(Path.join(dir, ".gitea/workflows/ci.yml"))
    {dir, wf}
  end

  defp scaffolded_ci(tmp, opts \\ []), do: tmp |> scaffolded(opts) |> elem(1)

  defp steps(wf), do: get_in(wf, ["jobs", "no-harness-yet", "steps"])

  # A step runs on a path when its `if:` admits that value of `doc_only`; an `if:` this test does
  # not know fails it instead of being guessed.
  defp runs?(step, doc_only) do
    case Map.get(step, "if") do
      nil ->
        true

      "steps.scope.outputs.doc_only == 'true'" ->
        doc_only

      "steps.scope.outputs.doc_only != 'true'" ->
        not doc_only

      # Ces cas n'ont aucun autre run de `ci.yml` sur leur commit : « Déjà vert » ne rend rien,
      # seul `doc_only` décide (la garde est jouée par `Fleet.Project.CiMainDailyTest`).
      "steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'" ->
        not doc_only

      # « Mesure — job » : la ligne du job, même après un step rouge.
      "always()" ->
        true

      other ->
        flunk("`if:` non lu par ce test : #{other}")
    end
  end

  defp scope_step(wf), do: Enum.find(steps(wf), &(&1["id"] == "scope"))

  defp catalogue_paths do
    {:ok, %{"paths" => paths}} = Fleet.Catalogue.doc_bound(Fleet.Catalogue.root())
    paths
  end

  # ── Dépôts témoins ────────────────────────────────────────────────────────────────────────────

  defp git!(dir, args) do
    {out, code} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    assert code == 0, "git #{Enum.join(args, " ")} → #{out}"
    String.trim(out)
  end

  defp commit!(dir, files, msg) do
    Enum.each(files, fn
      {path, :delete} ->
        git!(dir, ["rm", "-q", path])

      {path, {:move, to}} ->
        File.mkdir_p!(Path.join(dir, Path.dirname(to)))
        git!(dir, ["mv", path, to])

      {path, content} ->
        full = Path.join(dir, path)
        File.mkdir_p!(Path.dirname(full))
        File.write!(full, content)
        git!(dir, ["add", "--", path])
    end)

    git!(dir, ["commit", "-q", "--allow-empty", "-m", msg])
    git!(dir, ["rev-parse", "HEAD"])
  end

  defp identity!(dir) do
    git!(dir, ["config", "user.email", "t@t"])
    git!(dir, ["config", "user.name", "t"])
  end

  # `main` porte `base` ; le clone du job est complet et a `origin/main` (la portée n'a rien à
  # rapatrier), et la branche `feat` porte les commits `branch`, l'un après l'autre.
  defp build_repo(tmp, branch_commits, opts \\ []) do
    src = Path.join(tmp, "src")
    File.mkdir_p!(src)
    git!(src, ["init", "-q", "-b", "main"])
    identity!(src)

    commit!(
      src,
      Keyword.get(opts, :base, [{"src/x.c", "int x;\n"}, {"README.md", "r\n"}]),
      "base"
    )

    origin = Path.join(tmp, "origin.git")
    git!(tmp, ["clone", "-q", "--bare", src, origin])

    work = Path.join(tmp, "job")
    git!(tmp, ["clone", "-q", "file://" <> origin, work])
    identity!(work)
    git!(work, ["checkout", "-q", "-b", "feat"])

    shas = Enum.with_index(branch_commits, fn files, i -> commit!(work, files, "c#{i}") end)
    %{work: work, origin: origin, shas: shas}
  end

  # Le step comme le runner le joue : son `shell:`, l'enveloppe de mesure, joue le script par
  # `bash --noprofile --norc -eo pipefail`, comme `shell: bash`, et rend son code de sortie.
  defp scope(tmp, wf, work, event, extra_env \\ []) do
    step = scope_step(wf)
    script = Path.join(tmp, "scope-#{System.unique_integer([:positive])}.sh")
    File.write!(script, step["run"])
    output = script <> ".out"
    File.write!(output, "")

    env =
      [
        {"GITHUB_EVENT_NAME", event},
        {"GITHUB_OUTPUT", output},
        {"DOC_PATHS", step["env"]["DOC_PATHS"]}
      ]
      |> Keyword.new(fn {k, v} -> {String.to_atom(k), v} end)
      |> Keyword.merge(extra_env)
      |> Enum.map(fn {k, v} -> {Atom.to_string(k), v} end)

    {out, code} =
      System.cmd("bash", ["--noprofile", "--norc", "-eo", "pipefail", script],
        cd: work,
        env: env,
        stderr_to_stdout: true
      )

    assert code == 0, "le step de portée a échoué (#{code}) — le job serait rouge :\n#{out}"
    %{doc_only: File.read!(output) =~ ~r/^doc_only=true$/m, out: out}
  end

  # Un step joué comme le runner le joue : son `shell:` (`{0}` est le fichier du script ; `bash`
  # seul donne `bash --noprofile --norc -eo pipefail`), depuis la racine du dépôt posé.
  defp run_step(tmp, dir, step) do
    script = Path.join(tmp, "step-#{System.unique_integer([:positive])}.sh")
    File.write!(script, step["run"])

    [cmd | args] =
      case step["shell"] do
        shell when shell in [nil, "bash"] ->
          ["bash", "--noprofile", "--norc", "-eo", "pipefail", script]

        shell ->
          shell |> String.replace("{0}", script) |> String.split(" ", trim: true)
      end

    System.cmd(cmd, args,
      cd: dir,
      env: [
        {"GITHUB_REPOSITORY", "o/importe"},
        {"GITHUB_JOB", "no-harness-yet"},
        {"BANC_MESURE_DIR", script <> ".mesure"}
      ],
      stderr_to_stdout: true
    )
  end

  defp doc_only?(tmp, wf, branch_commits, event \\ "pull_request") do
    %{work: work} = build_repo(tmp, branch_commits)
    scope(tmp, wf, work, event).doc_only
  end

  setup %{tmp_dir: tmp} do
    %{wf: scaffolded_ci(tmp)}
  end

  # ── Le chemin court : documentation seule ─────────────────────────────────────────────────────

  describe "un diff de documentation seule rend doc_only=true" do
    test "README, *.md racine et docs/** sous pull_request et workflow_dispatch", %{
      tmp_dir: tmp,
      wf: wf
    } do
      %{work: work} =
        build_repo(tmp, [
          [{"README.md", "nouveau\n"}, {"GUIDE.md", "g\n"}],
          [{"docs/a/b/c.txt", "c\n"}, {"README.fr", "fr\n"}, {"docs/un espace.md", "e\n"}]
        ])

      for event <- ~w(pull_request workflow_dispatch) do
        r = scope(tmp, wf, work, event)
        assert r.doc_only, "#{event} : #{r.out}"
        assert r.out =~ "documentation seule (5 fichier(s)"
      end
    end

    test "la suppression d'un fichier de documentation reste de la documentation", %{
      tmp_dir: tmp,
      wf: wf
    } do
      assert doc_only?(tmp, wf, [[{"README.md", :delete}]])
    end
  end

  # ── Tout le reste joue la suite ───────────────────────────────────────────────────────────────

  describe "un diff qui touche un fichier hors documentation joue la suite" do
    test "TÉMOIN TrialProof : dernier commit README, commit antérieur src/x.c → suite", %{
      tmp_dir: tmp,
      wf: wf
    } do
      %{work: work} =
        build_repo(tmp, [[{"src/x.c", "int y;\n"}], [{"README.md", "doc\n"}]])

      for event <- ~w(workflow_dispatch pull_request) do
        r = scope(tmp, wf, work, event)
        refute r.doc_only, "#{event} : seul le dernier commit est de la doc — #{r.out}"
        assert r.out =~ "src/x.c n'est pas de la documentation"
      end
    end

    test "src/notes.md : `*.md` ne couvre que la racine", %{tmp_dir: tmp, wf: wf} do
      refute doc_only?(tmp, wf, [[{"src/notes.md", "n\n"}]])
    end

    test "un renommage src/x.c → docs/x.md compte ses deux côtés", %{tmp_dir: tmp, wf: wf} do
      refute doc_only?(tmp, wf, [[{"src/x.c", {:move, "docs/x.md"}}]])
    end

    test "la suppression d'un fichier de code", %{tmp_dir: tmp, wf: wf} do
      refute doc_only?(tmp, wf, [[{"src/x.c", :delete}]])
    end

    test "documentation plus un fichier de code", %{tmp_dir: tmp, wf: wf} do
      refute doc_only?(tmp, wf, [[{"README.md", "x\n"}, {"lib/a.ex", "a\n"}]])
    end

    test "le plancher n'est jamais de la documentation, même couvert par un motif", %{
      tmp_dir: tmp,
      wf: wf
    } do
      for floor <- ["CLAUDE.md", "CLAUDE.local.md", "docs/CLAUDE.md", "docs/.claude/notes.md"] do
        File.rm_rf!(Path.join(tmp, "src"))
        File.rm_rf!(Path.join(tmp, "origin.git"))
        File.rm_rf!(Path.join(tmp, "job"))
        refute doc_only?(tmp, wf, [[{"README.md", "x\n"}, {floor, "f\n"}]]), floor
      end
    end

    test "un changement de CI joue la CI", %{tmp_dir: tmp, wf: wf} do
      refute doc_only?(tmp, wf, [[{".gitea/workflows/ci.yml", "name: CI\n"}]])
    end
  end

  # ── Dans le doute, la suite ───────────────────────────────────────────────────────────────────

  describe "dans le doute la CI joue la suite" do
    test "diff vide : la branche est main", %{tmp_dir: tmp, wf: wf} do
      %{work: work} = build_repo(tmp, [])
      r = scope(tmp, wf, work, "workflow_dispatch")
      refute r.doc_only
      assert r.out =~ "vide"
    end

    test "aucune merge-base avec main", %{tmp_dir: tmp, wf: wf} do
      %{work: work} = build_repo(tmp, [])
      git!(work, ["checkout", "-q", "--orphan", "orphelin"])
      git!(work, ["rm", "-rq", "--cached", "."])
      commit!(work, [{"README.md", "seul\n"}], "orphelin")
      r = scope(tmp, wf, work, "pull_request")
      refute r.doc_only
      assert r.out =~ "merge-base"
    end

    test "origin/main absent du clone : récupéré, sinon la suite", %{tmp_dir: tmp, wf: wf} do
      %{work: work, origin: origin} = build_repo(tmp, [[{"README.md", "x\n"}]])
      git!(work, ["update-ref", "-d", "refs/remotes/origin/main"])
      assert scope(tmp, wf, work, "pull_request").doc_only

      git!(work, ["update-ref", "-d", "refs/remotes/origin/main"])
      File.rm_rf!(origin)
      r = scope(tmp, wf, work, "pull_request")
      refute r.doc_only
      assert r.out =~ "main introuvable"
    end

    # Réécrit avec `fetch-depth: 1` (#380) : le clone superficiel est désormais le cas normal du job.
    # La portée en rapatrie l'histoire des commits, et ne joue la suite que si la forge ne la sert
    # pas — le clone reste alors superficiel.
    test "clone superficiel : l'histoire est rapatriée, sinon la suite", %{
      tmp_dir: tmp,
      wf: wf
    } do
      %{origin: origin} = build_repo(tmp, [])
      # La forge sert le filtre `tree:0` : l'histoire arrive sans arbres ni fichiers.
      git!(origin, ["config", "uploadpack.allowFilter", "true"])
      seed = Path.join(tmp, "seed")
      git!(tmp, ["clone", "-q", "file://" <> origin, seed])
      identity!(seed)
      git!(seed, ["checkout", "-q", "-b", "feat"])
      commit!(seed, [{"README.md", "x\n"}], "doc")
      git!(seed, ["push", "-q", "origin", "feat"])

      # Le checkout du job : le commit testé seul, sans `origin/main`.
      checkout = fn name ->
        dir = Path.join(tmp, name)
        git!(tmp, ["clone", "-q", "--depth=1", "--branch", "feat", "file://" <> origin, dir])
        assert git!(dir, ["rev-parse", "--is-shallow-repository"]) == "true"
        dir
      end

      shallow = checkout.("shallow")
      r = scope(tmp, wf, shallow, "pull_request")
      assert r.doc_only, r.out
      assert r.out =~ "histoire des commits de HEAD et de main"
      refute r.out =~ "ignore le filtre"
      assert git!(shallow, ["rev-parse", "--is-shallow-repository"]) == "false"

      # Une forge qui ignore le filtre envoie toute l'histoire : le verdict ne change pas.
      git!(origin, ["config", "uploadpack.allowFilter", "false"])
      r = scope(tmp, wf, checkout.("sans-filtre"), "pull_request")
      assert r.doc_only, r.out
      assert r.out =~ "la forge ignore le filtre"

      # Une forge qui ne sert pas l'histoire : le clone reste superficiel, la suite joue.
      unserved = checkout.("injoignable")
      git!(unserved, ["remote", "set-url", "origin", "file://" <> Path.join(tmp, "absent.git")])
      r = scope(tmp, wf, unserved, "pull_request")
      refute r.doc_only
      assert r.out =~ "n'a pas servi l'histoire des commits"
      assert r.out =~ "superficiel"
    end

    # `push` n'est plus un déclencheur du gabarit : s'il arrivait quand même, un commit d'avant de
    # documentation seule ne lui ouvre pas le chemin court.
    test "push : même avec un commit d'avant lisible, pas de base", %{tmp_dir: tmp, wf: wf} do
      %{work: work, shas: [before, _head]} =
        build_repo(tmp, [[{"src/x.c", "int y;\n"}], [{"docs/a.md", "a\n"}]])

      r = scope(tmp, wf, work, "push", PUSH_BEFORE: before)
      refute r.doc_only
      assert r.out =~ "déclencheur push"
    end

    test "un déclencheur sans base connue", %{tmp_dir: tmp, wf: wf} do
      %{work: work} = build_repo(tmp, [[{"README.md", "x\n"}]])
      refute scope(tmp, wf, work, "schedule").doc_only
      refute scope(tmp, wf, work, "").doc_only
    end

    test "un motif que le script ne sait pas lire, ou aucun motif", %{tmp_dir: tmp, wf: wf} do
      %{work: work} = build_repo(tmp, [[{"README.md", "x\n"}]])
      refute scope(tmp, wf, work, "pull_request", DOC_PATHS: "README* [ab].md").doc_only
      refute scope(tmp, wf, work, "pull_request", DOC_PATHS: "{README,x}.md").doc_only
      refute scope(tmp, wf, work, "pull_request", DOC_PATHS: "").doc_only
    end

    test "un chemin qui n'est pas de l'UTF-8 valide", %{tmp_dir: tmp, wf: wf} do
      %{work: work} = build_repo(tmp, [])
      name = <<0xFF, ".md">>
      File.write!(Path.join(work, name), "x\n")
      git!(work, ["add", "-A"])
      git!(work, ["commit", "-q", "-m", "bin"])
      refute StepOutputs.glob_match?("*.md", name)
      refute scope(tmp, wf, work, "pull_request").doc_only
    end
  end

  # ── Le même sens que la borne doc ─────────────────────────────────────────────────────────────

  describe "les motifs et le plancher de la borne doc, au même sens" do
    test "DOC_PATHS est la borne doc du catalogue, motif pour motif", %{wf: wf} do
      paths = String.split(scope_step(wf)["env"]["DOC_PATHS"])
      assert paths == catalogue_paths()
    end

    test "chaque chemin du corpus : doc_only ⇔ couvert par glob_match?/2 et hors floor?/1", %{
      tmp_dir: tmp,
      wf: wf
    } do
      harness = Fleet.Layout.harness_instruction_files()

      corpus =
        [
          "README",
          "README.md",
          "README.fr.txt",
          "a/README.md",
          "readme.md",
          "GUIDE.md",
          "x.md.bak",
          "src/notes.md",
          "docs/a.md",
          "docs/a/b/c.png",
          "docs",
          "docsx/a.md",
          "doc/a.md",
          "docs/.claude/x.md",
          ".claude/x.md",
          ".gitea/x.md",
          ".lcars.json",
          "a+b.md",
          "(x).md",
          "a.c"
        ] ++ harness ++ Enum.map(harness, &("docs/" <> &1))

      %{work: work} = build_repo(tmp, [], base: [{"seed", "s\n"}])
      globs = catalogue_paths()

      for path <- Enum.uniq(corpus) do
        git!(work, ["checkout", "-q", "-B", "feat", "origin/main"])
        commit!(work, [{path, "c\n"}], path)

        expected =
          not DocBound.floor?(path) and Enum.any?(globs, &StepOutputs.glob_match?(&1, path))

        assert scope(tmp, wf, work, "pull_request").doc_only == expected,
               "#{path} : la CI et la borne doc ne jugent pas pareil (attendu #{expected})"
      end
    end
  end

  # ── Le câblage, lu sur le YAML ────────────────────────────────────────────────────────────────

  describe "le câblage du workflow" do
    # Réécrit (#380) : le checkout ne prend plus toute l'histoire, la portée la rapatrie.
    test "le checkout ne prend que le commit testé : fetch-depth: 1, jamais 0", %{wf: wf} do
      checkout? = &(is_binary(&1["uses"]) and &1["uses"] =~ "actions/checkout@")
      checkouts = Enum.filter(steps(wf), checkout?)
      assert [checkout] = checkouts
      assert checkout["with"]["fetch-depth"] == 1
      refute Enum.any?(checkouts, &(get_in(&1, ["with", "fetch-depth"]) == 0))
    end

    # Adapté à la structure du gabarit de ci-banc (#380) : des steps de mesure s'intercalent, chaque
    # `run:` a l'enveloppe de mesure pour `shell:`, et le step de test s'appelle « Suite ». Le contrat
    # est le même : la portée et « Déjà vert » avant les steps qui lisent leurs sorties, la doc à
    # `== 'true'`, la suite à `!= 'true'` des deux.
    test "le step de test joue quand la portée n'a rien rendu, la doc ne joue qu'à `true`", %{
      wf: wf
    } do
      names = Enum.map(steps(wf), &(&1["id"] || &1["name"]))
      at = fn key -> Enum.find_index(names, &(&1 == key)) end

      [scope, green, doc, suite_step] =
        for key <- ["scope", "green", "Documentation seule", "Suite"] do
          assert at.(key), "step #{key} absent : #{inspect(names)}"
          Enum.at(steps(wf), at.(key))
        end

      assert at.("scope") < at.("green")
      assert at.("green") < at.("Documentation seule")
      assert at.("Documentation seule") < at.("Suite")

      assert scope["shell"] == "bash scripts/ci/mesure.sh run portee-du-diff {0}"
      assert green["shell"] == "bash scripts/ci/mesure.sh run deja-vert {0}"
      assert doc["if"] == "steps.scope.outputs.doc_only == 'true'"

      assert suite_step["if"] ==
               "steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'"
    end

    # Adapté (#380) : chaque step est joué par son `shell:` (l'enveloppe de mesure), dans le dépôt
    # posé, qui porte `scripts/ci/`. « Mesure — début » n'est pas joué : il écrit sous `/dev/shm`,
    # hors de `BANC_MESURE_DIR`.
    test "la ligne CI_STANCE expansée est imprimée sur un diff de doc comme sur un diff de code",
         %{tmp_dir: tmp} do
      for {stance, expected, absent} <- [
            {:required, "Pose ta commande de test", "recu du plancher"},
            {:ignore, "recu du plancher", "Pose ta commande de test"}
          ],
          {dir, wf} = scaffolded(tmp, ci_stance: stance),
          doc_only <- [true, false] do
        outputs =
          for step <- steps(wf),
              is_binary(step["run"]),
              step["id"] not in ["scope", "green"],
              step["name"] != "Mesure — début",
              runs?(step, doc_only) do
            {out, code} = run_step(tmp, dir, step)
            assert code == 0, "« #{step["name"]} » rouge (#{code}) :\n#{out}"
            out
          end

        printed = Enum.join(outputs)

        assert printed =~ expected,
               "#{stance}, doc_only=#{doc_only} : la posture n'est pas imprimée :\n#{printed}"

        refute printed =~ absent
        refute printed =~ "CI_STANCE"
      end
    end

    test "la ligne CI_STANCE ne dépend pas du step de test qu'un projet remplace", %{wf: wf} do
      has_stance = &(is_binary(&1["run"]) and &1["run"] =~ "Pose ta commande de test")
      [stance] = Enum.filter(steps(wf), has_stance)
      refute Map.has_key?(stance, "if")
      refute stance["name"] == "Suite"
    end

    test "le job tourne toujours : ni `if:` de job, ni filtre de chemins sur `on:`", %{wf: wf} do
      job = get_in(wf, ["jobs", "no-harness-yet"])
      assert job, "le job `no-harness-yet` a disparu — la fleet lit ce nom"
      refute Map.has_key?(job, "if")

      text = File.read!(Path.join(File.cwd!(), @template_ci))
      refute text =~ ~r/^\s+(paths|paths-ignore):/m

      for trigger <- ~w(schedule pull_request workflow_dispatch),
          do: assert(text =~ "  #{trigger}:")

      refute text =~ ~r/^\s+push:/m
    end

    # Actions interpolates expressions in the whole `run:` text, comments included: what the script
    # reads comes through its `env:`, each value one plain expression.
    test "le script de portée ne porte aucune expression d'Actions, son `env:` les porte", %{
      wf: wf
    } do
      step = scope_step(wf)
      refute step["run"] =~ "${{"
      assert Map.keys(step["env"]) == ["DOC_PATHS"]
      refute step["env"]["DOC_PATHS"] =~ "${{"
    end

    test "le step de portée est posé tel quel par ci_workflows/3 et reset_ci_workflows/3", %{
      tmp_dir: tmp,
      wf: wf
    } do
      {:ok, template} = YamlElixir.read_from_file(Path.join(File.cwd!(), @template_ci))
      assert scope_step(wf)["run"] == scope_step(template)["run"]

      dir = Path.join(tmp, "repare")
      File.mkdir_p!(dir)
      assert {:ok, written} = Scaffold.reset_ci_workflows(dir, "repare", [])
      # Le rail CI : les workflows, et `scripts/ci/` qu'ils appellent (#380) ; rien d'autre.
      assert Enum.all?(written, &String.starts_with?(&1, [".gitea/workflows/", "scripts/ci/"]))
      assert "scripts/ci/mesure.sh" in written
      {:ok, reset} = YamlElixir.read_from_file(Path.join(dir, ".gitea/workflows/ci.yml"))
      assert scope_step(reset)["run"] == scope_step(template)["run"]
    end
  end
end
