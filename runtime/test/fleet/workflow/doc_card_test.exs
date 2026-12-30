defmodule Fleet.Workflow.DocCardTest do
  @moduledoc """
  The shipped `doc` card: prose on the code face, produced by the scribe, merged without a jury
  under the doc bound its project declares. Here: the card and its publish guard, the bound in the
  declaration, the refusal at `issue_create`, the bound's own judgement, and the delivery judged
  against it. Everything at blank — the shipped catalogue or a fixture copying it, a stub forge,
  local Git repositories; the merge side is `Fleet.Pilot.DocMergeTest`.
  """
  # Serialized: the catalogue root and the published card images are global.
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  alias Fleet.MCP.PodTools
  alias Fleet.Pilot.StepRunConsumer.GateEngine
  alias Fleet.Project.Declaration
  alias Fleet.Test.CardChoiceFixture
  alias Fleet.TestEnv
  alias Fleet.Workflow.{CardChoice, CatalogueGuards, DocBound, Loader}

  @shipped Path.expand("../../../priv/catalogue/workflow/workflow_maps", __DIR__)
  @shipped_root Path.expand("../../../priv/catalogue", __DIR__)
  @bound %{"paths" => ["README.md", "docs/**"], "max_lines" => 10}

  setup do
    on_exit(fn -> Loader.unpublish_all_images() end)
  end

  # A fixture catalogue carrying the SHIPPED cards, unchanged, named after `owner`, declaring
  # `bound` as its default doc bound (`nil`: none — the rule before #151).
  defp install_shipped!(tmp, owner, bound \\ nil) do
    root = Path.join(tmp, "catalogue")
    maps = Path.join(root, Fleet.Catalogue.rel(:workflow_maps))
    File.mkdir_p!(maps)
    File.write!(Path.join(root, "catalogue.yaml"), manifest(owner, bound))

    for card <- Path.wildcard(Path.join(@shipped, "*.yaml")),
        do: File.cp!(card, Path.join(maps, Path.basename(card)))

    TestEnv.put_env_restoring(:lcars_fleet, :catalogue_root, root)
    maps
  end

  defp manifest(owner, bound),
    do:
      "api_version: 1\nname: #{owner}\ndefault_card: brief-gate\n" <>
        if(bound, do: "doc_bound: #{Jason.encode!(bound)}\n", else: "")

  # A manifest-only catalogue (`fleet`) at `<tmp>/<dir>`, for `Declaration.doc_bound/2`'s
  # `:catalogue_root`.
  defp catalogue!(tmp, dir, bound) do
    root = Path.join(tmp, dir)
    File.mkdir_p!(root)
    File.write!(Path.join(root, "catalogue.yaml"), manifest("fleet", bound))
    root
  end

  # A project's code face with its `.lcars.json` (`nil`: no file at all).
  defp declare!(code_root, project, declaration) do
    dir = Path.join(code_root, project)
    File.mkdir_p!(dir)

    if declaration,
      do: File.write!(Path.join(dir, ".lcars.json"), Jason.encode!(declaration))

    dir
  end

  defp declaration(extra \\ %{}) do
    Map.merge(
      %{
        "declared_at" => "2026-11-01",
        "declared_by" => "human",
        "justification" => "x",
        "pipeline_default" => "brief-gate"
      },
      extra
    )
  end

  defp card, do: Loader.load!("doc", workflow_maps_root: @shipped)

  describe "the card as loaded (criterion 1)" do
    test "ticket-scoped and choice-only, no jury, CI required, the forced merge" do
      assert %{
               "name" => "doc",
               "scope" => "ticket",
               "choice_only" => true,
               "jury" => [],
               "ci" => "required",
               "merge" => "forced_within_bound",
               "max_rework_rounds" => 2
             } = card()

      assert Loader.forced_within_bound?(card())
      refute Loader.workshop_face?(card())
    end

    test "one step, produced by the scribe on the code face, its gate citing the bound" do
      steps = card()["steps"]
      assert map_size(steps) == 1

      assert %{"redaction" => %{"role" => "scribe", "face" => "code", "needs" => []} = step} =
               steps

      assert %{"type" => "terminal", "rules" => ["diff_within_bound"]} = step["gate"]
      assert DocBound.cited?(step["gate"])
    end

    test "the shipped catalogue publishes with it; the workshop rail is unchanged" do
      TestEnv.put_env_restoring(:lcars_fleet, :workflow_workflow_maps_root, @shipped)
      assert :ok = Loader.publish_image!()
      assert "doc" in Loader.canon_names()
      assert Loader.workshop_card_name() == "workshop-direct"
    end

    test "every other shipped card keeps the jury's merge" do
      for name <- Loader.canon_names(workflow_maps_root: @shipped), name != "doc" do
        card = Loader.load!(name, workflow_maps_root: @shipped)
        assert card["merge"] == "judged", "#{name} is not merged by its jury"
        refute Loader.forced_within_bound?(card)
      end
    end

    test "a project cannot declare it in pipeline_default", %{tmp_dir: tmp} do
      assert {:error, {:card_not_project_scoped, "doc", "ticket"}} =
               Declaration.declarable_card("doc", nil, workflow_maps_root: @shipped)

      assert {:error, {:card_not_project_scoped, "doc", "ticket"}} =
               Declaration.write(tmp, justification: "x", workflow_map: "doc")

      refute File.exists?(Path.join(tmp, ".lcars.json"))
    end

    test "chosen for a code ticket, refused for a workshop one", %{tmp_dir: tmp} do
      install_shipped!(tmp, "choix")
      lopts = Loader.card_opts_for_repo("choix/demo")

      assert {:ok, "doc"} = CardChoice.choosable("doc", :code, lopts)

      assert {:error, {:card_face_mismatch, "doc", _}} =
               CardChoice.choosable("doc", :workshop, lopts)
    end

    test "its voice tells the architect when to choose it, what the bound refuses, what follows (criterion 10)" do
      %{"description" => description, "presentation" => presentation} = card()
      assert description =~ "doc_bound"

      for word <- [
            "QUAND LA CHOISIR",
            "`doc_bound`",
            "LA BORNE REFUSE",
            "PLANCHER DUR",
            "`.gitea/`",
            "HORS BORNE À LA LIVRAISON",
            "AUCUN merge",
            "`lcars-awaits-arch`",
            "TICKET CODE",
            "`card: doc`"
          ] do
        assert presentation =~ word, "the presentation does not say #{word}"
      end
    end
  end

  describe "the publish guard: a forced merge only on a card that cannot route around a jury" do
    @base """
    kind: WorkflowMap
    metadata:
      name: forced
      choice_only: true
    spec:
      max_rework_rounds: 1
      jury: []
      ci: required
      merge: forced_within_bound
      steps:
        redaction:
          role: scribe
          face: code
          gate:
            type: terminal
            rules: ["diff_within_bound"]
    """

    defp publish(tmp, yaml) do
      dir = Path.join(tmp, "maps-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "forced.yaml"), yaml)
      TestEnv.put_env_restoring(:lcars_fleet, :workflow_workflow_maps_root, dir)
      Loader.publish_image!()
    end

    test "the well-formed card publishes", %{tmp_dir: tmp} do
      assert :ok = publish(tmp, @base)
    end

    for {flaw, from, to} <- [
          {"a jury", "jury: []", "jury: [reviewer]"},
          {"an ignored CI", "ci: required", "ci: ignore"},
          {"a project scope", "  choice_only: true\n", ""},
          {"a workshop producer", "face: code", "face: workshop"},
          # A terminal gate without rules: a rule citing anything else no longer loads.
          {"a gate that does not cite the bound", ~s(\n        rules: ["diff_within_bound"]), ""},
          {"declared outputs", "      face: code\n",
           "      face: code\n      outputs: [\"docs/x.md\"]\n"}
        ] do
      test "refused with #{flaw}", %{tmp_dir: tmp} do
        yaml = String.replace(@base, unquote(from), unquote(to))
        refute yaml == @base

        assert_raise RuntimeError, ~r/forced_within_bound/, fn -> publish(tmp, yaml) end
      end
    end
  end

  describe "the bound, declared by the project (criterion 2)" do
    test "a declaration carrying a bound validates, and reads", %{tmp_dir: tmp} do
      dir = declare!(tmp, "demo", nil)
      assert :ok = Declaration.write(dir, justification: "x", doc_bound: @bound)

      assert {:ok, %DocBound{paths: ["README.md", "docs/**"], max_lines: 10, max_files: nil}} =
               Declaration.doc_bound("fleet/demo", code_root: tmp)
    end

    test "a declaration without a bound, in a catalogue without one: no doc bound (#151 criterion 5)",
         %{tmp_dir: tmp} do
      dir = declare!(tmp, "demo", nil)
      assert :ok = Declaration.write(dir, justification: "x", workflow_map: "brief-gate")
      bare = catalogue!(tmp, "bare", nil)

      assert {:error, :absent} =
               Declaration.doc_bound("fleet/demo", code_root: tmp, catalogue_root: bare)

      assert Declaration.pipeline_default("fleet/demo", code_root: tmp) == "brief-gate"
    end

    test "no file, in a catalogue without a bound — never a default from the code", %{
      tmp_dir: tmp
    } do
      bare = catalogue!(tmp, "bare", nil)

      assert {:error, :no_declaration} =
               Declaration.doc_bound("fleet/none", code_root: tmp, catalogue_root: bare)
    end

    test "the schema refuses a malformed bound", %{tmp_dir: tmp} do
      dir = declare!(tmp, "demo", nil)

      for bad <- [
            %{"paths" => [], "max_lines" => 10},
            %{"paths" => ["docs/**"], "max_lines" => 0},
            %{"paths" => ["docs/**"]},
            %{"paths" => ["docs/**"], "max_lines" => 5, "wide" => true}
          ] do
        assert {:error, {:invalid_declaration, _}} =
                 Declaration.write(dir, justification: "x", doc_bound: bad)
      end
    end

    test "a bound written by hand outside the schema reads as invalid, not as a bound", %{
      tmp_dir: tmp
    } do
      declare!(
        tmp,
        "demo",
        declaration(%{"doc_bound" => %{"paths" => ["../x"], "max_lines" => 3}})
      )

      assert {:error, {:invalid, why}} = Declaration.doc_bound("fleet/demo", code_root: tmp)
      assert why =~ "../x"
    end
  end

  describe "the catalogue's default bound (#151)" do
    @cat_bound %{"paths" => ["README*", "docs/**"], "max_lines" => 40, "max_files" => 3}

    defp parsed(block), do: elem(DocBound.parse(block), 1)

    defp read(tmp, project, catalogue),
      do: Declaration.doc_bound("fleet/#{project}", code_root: tmp, catalogue_root: catalogue)

    test "the shipped catalogue `fleet` declares the decided bound, and its guard passes (criterion 7)" do
      assert {:ok, block} = Fleet.Catalogue.doc_bound(@shipped_root)

      assert {:ok, bound} = DocBound.parse(block)
      assert bound.paths == ["README*", "*.md", "docs/**"]
      assert bound.max_lines == 400
      assert bound.max_files == 20

      assert :ok = CatalogueGuards.validate_doc_bound!(catalogue_root: @shipped_root)
      assert :ok = Fleet.Pilot.Application.validate_doc_bound!(catalogue_root: @shipped_root)
    end

    test "a project of `fleet` without `doc_bound` takes the shipped catalogue's, found by its owner (criterion 1)",
         %{tmp_dir: tmp} do
      declare!(tmp, "demo", declaration())
      {:ok, shipped} = DocBound.parse(elem(Fleet.Catalogue.doc_bound(@shipped_root), 1))

      assert {:ok, ^shipped} = Declaration.doc_bound("fleet/demo", code_root: tmp)
    end

    test "a project without `doc_bound` takes its catalogue's, whole", %{tmp_dir: tmp} do
      declare!(tmp, "demo", declaration())
      cat = catalogue!(tmp, "cat", @cat_bound)

      assert {:ok, bound} = read(tmp, "demo", cat)
      assert bound == parsed(@cat_bound)
      assert :ok = DocBound.check(bound, [{"README.md", 3, 0}, {"docs/a.md", 1, 1}])
      assert {:error, {:outside, "src/x.c"}} = DocBound.check(bound, [{"src/x.c", 1, 0}])
    end

    test "a project without any `.lcars.json` takes it too — lcars-fleet, outside every catalogue org, the default catalogue's (criterion 2)",
         %{tmp_dir: tmp} do
      cat = catalogue!(tmp, "cat", @cat_bound)
      assert {:ok, bound} = read(tmp, "none", cat)
      assert bound == parsed(@cat_bound)

      # lcars-fleet lives in the system org, which no catalogue names: its card comes from the
      # default catalogue (`pipeline_default/2`), and so does its bound.
      TestEnv.put_env_restoring(:lcars_fleet, :catalogue_root, cat)
      assert Fleet.Catalogue.root_for_repo("lcars/lcars-fleet") == nil
      assert {:ok, ^bound} = Declaration.doc_bound("lcars/lcars-fleet", code_root: tmp)
    end

    test "a narrower project bound replaces the catalogue's: what only the catalogue allows is refused (criterion 3)",
         %{tmp_dir: tmp} do
      narrow = %{"paths" => ["docs/**"], "max_lines" => 10}
      declare!(tmp, "demo", declaration(%{"doc_bound" => narrow}))
      cat = catalogue!(tmp, "cat", @cat_bound)

      # Replaced whole: no `max_files` inherited from the catalogue.
      assert {:ok, %DocBound{paths: ["docs/**"], max_lines: 10, max_files: nil} = bound} =
               read(tmp, "demo", cat)

      assert {:error, {:outside, "README.md"}} = DocBound.check(bound, [{"README.md", 1, 0}])
      assert {:error, {:too_large, 20, 10}} = DocBound.check(bound, [{"docs/a.md", 20, 0}])
    end

    test "a wider project bound replaces the catalogue's: what the catalogue refuses is allowed (criterion 3)",
         %{tmp_dir: tmp} do
      wide = %{"paths" => ["**/*.md", "notes/**"], "max_lines" => 1000}
      declare!(tmp, "demo", declaration(%{"doc_bound" => wide}))
      cat = catalogue!(tmp, "cat", @cat_bound)

      assert {:ok, bound} = read(tmp, "demo", cat)
      assert bound == parsed(wide)

      entries = for i <- 1..5, do: {"notes/n#{i}.txt", 100, 0}
      # Outside the catalogue's paths, over its size and its file count…
      assert {:error, _} = DocBound.check(parsed(@cat_bound), entries)
      # …and within the project's.
      assert :ok = DocBound.check(bound, entries ++ [{"src/deep/x.md", 1, 0}])
    end

    test "an invalid declared bound, or an unreadable declaration, never falls back on the catalogue's (criterion 4)",
         %{tmp_dir: tmp} do
      cat = catalogue!(tmp, "cat", @cat_bound)

      declare!(tmp, "bad", declaration(%{"doc_bound" => %{"paths" => [], "max_lines" => 3}}))
      assert {:error, {:invalid, why}} = read(tmp, "bad", cat)
      assert DocBound.describe_absence({:invalid, why}) =~ "`doc_bound` invalide"

      File.mkdir_p!(Path.join(tmp, "garbled"))
      File.write!(Path.join([tmp, "garbled", ".lcars.json"]), "{not json")
      assert {:error, {:unreadable, :invalid_json}} = read(tmp, "garbled", cat)

      File.mkdir_p!(Path.join(tmp, "list"))
      File.write!(Path.join([tmp, "list", ".lcars.json"]), "[]")
      assert {:error, {:unreadable, :not_a_map}} = read(tmp, "list", cat)
    end

    test "a catalogue without a bound keeps today's rule: only a project bound (criterion 5)",
         %{tmp_dir: tmp} do
      bare = catalogue!(tmp, "bare", nil)
      declare!(tmp, "demo", declaration())

      assert {:error, :absent} = read(tmp, "demo", bare)
      assert {:error, :no_declaration} = read(tmp, "none", bare)
      assert :ok = CatalogueGuards.validate_doc_bound!(catalogue_root: bare)

      declare!(tmp, "own", declaration(%{"doc_bound" => @bound}))
      assert {:ok, %DocBound{paths: ["README.md", "docs/**"]}} = read(tmp, "own", bare)
    end

    test "the hard floor stands above a catalogue bound that names `.gitea/**` (criterion 6)",
         %{tmp_dir: tmp} do
      opening = %{"paths" => ["docs/**", ".gitea/**", "**"], "max_lines" => 50}
      cat = catalogue!(tmp, "cat", opening)
      assert {:ok, bound} = read(tmp, "none", cat)

      for path <- [".gitea/workflows/ci.yml", ".lcars.json", "CLAUDE.md", ".claude/x.json"] do
        entries = [{"docs/a.md", 1, 0}, {path, 1, 0}]
        assert {:error, {:floor, ^path}} = DocBound.check(bound, entries)
      end
    end

    test "an invalid catalogue bound is refused at boot with its cause, and refuses the card at runtime (criterion 7)",
         %{tmp_dir: tmp} do
      for {bad, cause} <- [
            {%{"paths" => ["../up"], "max_lines" => 5}, "../up"},
            {%{"paths" => ["docs/**"], "max_lines" => 0}, "max_lines"},
            {%{"paths" => ["docs/**"]}, "required"},
            {%{"paths" => ["docs/**"], "max_lines" => 5, "wide" => true}, "unknown key"},
            {"docs/**", "must be an object"}
          ] do
        cat = catalogue!(tmp, "bad-#{System.unique_integer([:positive])}", bad)

        error =
          assert_raise RuntimeError, fn ->
            CatalogueGuards.validate_doc_bound!(catalogue_root: cat)
          end

        assert error.message =~ "doc_bound"
        assert error.message =~ "boot refused"
        assert error.message =~ cause

        assert {:error, {:catalogue_invalid, why}} = read(tmp, "none", cat)
        assert why =~ cause
      end
    end
  end

  describe "the bound's judgement of a diff (criterion 4)" do
    defp bound(extra \\ %{}), do: elem(DocBound.parse(Map.merge(@bound, extra)), 1)

    test "(a) inside the paths and under the size: accepted" do
      assert :ok = DocBound.check(bound(), [{"README.md", 3, 1}, {"docs/guide/a.md", 4, 2}])
      assert :ok = DocBound.check(bound(), [])
    end

    test "(b) a path outside the paths: refused, the path named" do
      assert {:error, {:outside, "src/main.c"} = refusal} =
               DocBound.check(bound(), [{"README.md", 1, 0}, {"src/main.c", 1, 0}])

      assert DocBound.remedy(refusal) =~ "`src/main.c`"
      assert DocBound.describe(refusal) =~ "`src/main.c`"
    end

    test "(c) the hard floor, even when the paths cover it" do
      everything = bound(%{"paths" => ["**"]})

      for path <- [
            ".lcars.json",
            ".gitea/workflows/ci.yml",
            ".gitea/probes/x/probe.sh",
            "CLAUDE.md",
            "docs/CLAUDE.md",
            "docs/CLAUDE.local.md",
            ".claude/settings.json"
          ] do
        assert {:error, {:floor, ^path} = refusal} =
                 DocBound.check(everything, [{"README.md", 1, 0}, {path, 1, 0}])

        assert DocBound.remedy(refusal) =~ "`#{path}`"
      end

      # Not the floor: a nested declaration, a file merely named like the CI directory.
      assert :ok = DocBound.check(everything, [{"docs/.lcars.json", 1, 0}, {"docs/.gitea", 1, 0}])
    end

    test "(d) the size: lines added plus removed, against max_lines; files against max_files" do
      assert {:error, {:too_large, 13, 10} = refusal} =
               DocBound.check(bound(), [{"README.md", 8, 3}, {"docs/a.md", 2, 0}])

      assert DocBound.remedy(refusal) =~ "13 lignes"
      assert DocBound.remedy(refusal) =~ "10"

      assert {:error, {:too_many_files, 2, 1} = files} =
               DocBound.check(bound(%{"max_files" => 1}), [
                 {"README.md", 1, 0},
                 {"docs/a.md", 1, 0}
               ])

      assert DocBound.remedy(files) =~ "2 fichiers"
    end

    test "the system fact: within only on a view whose verdict is within; the pod's word is never read" do
      assert DocBound.derive(%{"bound" => %{"verdict" => "within"}}) == %{
               "diff_within_bound" => true
             }

      for other <- [nil, %{"error" => "pod_fetch/x"}, %{"bound" => %{"verdict" => "outside"}}] do
        assert DocBound.derive(other) == %{"diff_within_bound" => false}
      end

      assert "diff_within_bound" in DocBound.system_keys()
    end
  end

  describe "the diff, measured on a real repository" do
    @describetag :requires_git

    @git_env [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
    @who ["-c", "user.email=a@b", "-c", "user.name=a"]
    defp git(args), do: System.cmd("git", args, stderr_to_stdout: true, env: @git_env)

    test "every changed path, both sides of a move, binary files counting no line", %{
      tmp_dir: tmp
    } do
      repo = Path.join(tmp, "r")
      {_, 0} = git(["init", "-q", "-b", "main", repo])
      File.mkdir_p!(Path.join(repo, "docs"))
      File.write!(Path.join(repo, "README.md"), "a\nb\n")
      File.write!(Path.join(repo, "docs/old.md"), "x\ny\nz\n")
      {_, 0} = git(["-C", repo, "add", "."])
      {_, 0} = git(["-C", repo | @who] ++ ["commit", "-qm", "base"])
      {_, 0} = git(["-C", repo, "checkout", "-q", "-b", "work"])

      File.write!(Path.join(repo, "README.md"), "a\nB\nc\n")
      {_, 0} = git(["-C", repo, "mv", "docs/old.md", "docs/new.md"])
      File.write!(Path.join(repo, "docs/pic.png"), <<0, 1, 2, 0, 255>>)
      {_, 0} = git(["-C", repo, "add", "."])
      {_, 0} = git(["-C", repo | @who] ++ ["commit", "-qm", "work"])

      # main moves on after the fork: its own change is not the delivery's.
      {_, 0} = git(["-C", repo, "checkout", "-q", "main"])
      File.write!(Path.join(repo, "src.c"), "int x;\n")
      {_, 0} = git(["-C", repo, "add", "."])
      {_, 0} = git(["-C", repo | @who] ++ ["commit", "-qm", "main moves"])

      assert {:ok, entries} = DocBound.measure(repo, "main", "work", env: @git_env)

      assert Enum.sort(entries) == [
               {"README.md", 2, 1},
               {"docs/new.md", 3, 0},
               {"docs/old.md", 0, 3},
               {"docs/pic.png", 0, 0}
             ]
    end

    test "a revision git cannot read is an error, never an empty diff", %{tmp_dir: tmp} do
      repo = Path.join(tmp, "r")
      {_, 0} = git(["init", "-q", "-b", "main", repo])

      assert {:error, {:diff_failed, _, _}} =
               DocBound.measure(repo, "main", "nope", env: @git_env)
    end
  end

  describe "issue_create with `card: doc` (criterion 2)" do
    @repo "choix/demo"

    # Records every forge write; the reads answer an empty board.
    defmodule StubForge do
      def close_pr(_repo, _index, _opts), do: {:ok, :closed}
      def issue_dependencies(_repo, _n, _opts), do: {:ok, []}
      def issue_blocks(_repo, _n, _opts), do: {:ok, []}
      def add_issue_dependency(_repo, _n, _b, _opts), do: {:ok, %{}}
      def remove_issue_dependency(_repo, _n, _b, _opts), do: {:ok, %{}}
      def escalation_verdict(_repo, _n, _opts), do: {:ok, nil}
      def repo_label_id(_repo, name, _opts), do: {:ok, :erlang.phash2(name, 10_000)}

      def create_issue(repo, title, body, opts) do
        send(self(), {:create_issue, repo, title, body, opts})
        {:ok, 77}
      end

      def add_label(repo, n, label, _opts) do
        send(self(), {:forge_write, :add_label, repo, n, label})
        {:ok, :added}
      end

      def get_issue(_repo, _number, _opts), do: {:ok, %{"state" => "open"}}
      def list_pulls(_repo, _opts), do: {:ok, []}
      def list_open_issues(_repo, _opts), do: {:ok, []}
      def parse_feature_branch(_head), do: :error
      def get_route(_r, _n, _o), do: :none

      def pr_review_state(_repo, _index, _opts),
        do: {:ok, %{verdicts: %{}, reviewers: [], outcome: :no_jury}}

      def merged_pr_of_issue(_repo, _n, _opts), do: :none

      def post_comment(repo, n, _body, _opts) do
        send(self(), {:forge_write, :post_comment, repo, n, nil})
        {:ok, %{}}
      end

      def close_issue(repo, n, _opts) do
        send(self(), {:forge_write, :close_issue, repo, n, nil})
        {:ok, %{}}
      end
    end

    setup %{tmp_dir: tmp} do
      install_shipped!(tmp, "choix")
      ops_root = CardChoiceFixture.ops!(tmp, @repo)
      code_root = Path.join(tmp, "code")

      TestEnv.put_env_restoring(:lcars_fleet, :mcp_forge_client, StubForge)
      TestEnv.put_env_restoring(:lcars_fleet, :mcp_brief_ops_root, ops_root)
      TestEnv.put_env_restoring(:lcars_fleet, :mcp_ops_code_root, code_root)

      TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _pod_id ->
        {:ok, %{role: "architect", repo: @repo}}
      end)

      TestEnv.put_env_restoring(:lcars_fleet, :credentials_role_tokens_dir, tmp)
      TestEnv.put_role_token!("architect", "ARCH_TOKEN\n")

      {:ok, ops_root: ops_root, code_root: code_root}
    end

    defp create(args) do
      base = %{"title" => "Notice", "brief" => "corrige le README", "criteria" => "X"}
      pod = "pod-arch-#{System.unique_integer([:positive])}"
      PodTools.handle_tool_call("issue_create", Map.merge(base, args), %{pod_id: pod})
    end

    test "a project that declares its bound: the ticket is accepted, its choice proven", %{
      ops_root: ops_root,
      code_root: code_root
    } do
      declare!(code_root, "demo", declaration(%{"doc_bound" => @bound}))

      assert {:ok, %{content: [%{"text" => txt}]}, _} = create(%{"card" => "doc"})
      assert {:ok, %{"issue" => 77}} = Jason.decode(txt)
      assert_received {:create_issue, @repo, "Notice", body, _opts}
      assert {:ok, "doc"} = CardChoice.read(body, @repo, ops_root: ops_root)
    end

    for {what, decl} <- [
          {"declares no bound", :no_key},
          {"has no declaration", :no_file},
          {"declares a malformed bound", :malformed}
        ] do
      test "a project that #{what}: refused before anything is written", %{
        ops_root: ops_root,
        code_root: code_root
      } do
        case unquote(decl) do
          :no_key ->
            declare!(code_root, "demo", declaration())

          :no_file ->
            declare!(code_root, "demo", nil)

          :malformed ->
            declare!(code_root, "demo", declaration(%{"doc_bound" => %{"paths" => []}}))
        end

        assert {:error, {:card_bound_missing, "doc", message}, _} = create(%{"card" => "doc"})
        assert message =~ "doc_bound"
        assert message =~ "has none usable"
        assert message =~ "catalogue"

        refute_received {:create_issue, _, _, _, _}
        refute_received {:forge_write, _, _, _, _}
        # Nor in ops: the choice is recorded only once validated.
        assert Path.wildcard(Path.join([ops_root, "demo", "card-choices", "*"])) == []
      end
    end

    # The catalogue `choix` the setup installed, now declaring a default bound.
    defp catalogue_declares_bound! do
      root = Application.get_env(:lcars_fleet, :catalogue_root)
      File.write!(Path.join(root, "catalogue.yaml"), manifest("choix", @bound))
    end

    test "a project without `doc_bound`, in a catalogue that declares one: accepted (#151 criterion 1)",
         %{ops_root: ops_root, code_root: code_root} do
      catalogue_declares_bound!()
      declare!(code_root, "demo", declaration())

      assert {:ok, %{content: [%{"text" => txt}]}, _} = create(%{"card" => "doc"})
      assert {:ok, %{"issue" => 77}} = Jason.decode(txt)
      assert_received {:create_issue, @repo, "Notice", body, _opts}
      assert {:ok, "doc"} = CardChoice.read(body, @repo, ops_root: ops_root)
    end

    test "a project without `.lcars.json`, in a catalogue that declares a bound: accepted (#151 criterion 2)",
         %{code_root: code_root} do
      catalogue_declares_bound!()
      declare!(code_root, "demo", nil)

      assert {:ok, %{content: [%{"text" => txt}]}, _} = create(%{"card" => "doc"})
      assert {:ok, %{"issue" => 77}} = Jason.decode(txt)
    end

    for {what, content, cause} <- [
          {"declares an invalid bound",
           Jason.encode!(%{"doc_bound" => %{"paths" => [], "max_lines" => 3}}), "invalide"},
          {"has an unreadable `.lcars.json`", "{not json", "illisible"}
        ] do
      test "a project that #{what}, in a catalogue that declares one: still refused, with the cause (#151 criterion 4)",
           %{ops_root: ops_root, code_root: code_root} do
        catalogue_declares_bound!()
        dir = declare!(code_root, "demo", nil)
        File.write!(Path.join(dir, ".lcars.json"), unquote(content))

        assert {:error, {:card_bound_missing, "doc", message}, _} = create(%{"card" => "doc"})
        assert message =~ unquote(cause)
        assert message =~ "never falls back"

        refute_received {:create_issue, _, _, _, _}
        assert Path.wildcard(Path.join([ops_root, "demo", "card-choices", "*"])) == []
      end
    end

    test "another choosable card does not ask for a bound", %{code_root: code_root} do
      declare!(code_root, "demo", declaration())

      assert {:error, {:card_face_mismatch, "ressources", _}, _} =
               create(%{"card" => "ressources", "destination" => "code"})

      assert {:ok, _, _} = create(%{"card" => "ressources", "destination" => "workshop"})
    end
  end

  describe "the delivery of the scribe, judged against the bound (criterion 4)" do
    @describetag :requires_git
    @describetag :requires_bwrap
    @describetag :requires_prlimit

    defmodule GateForge do
      @moduledoc false
      def post_comment(_repo, n, body, _opts) do
        send(self(), {:gate_comment, n, body})
        {:ok, %{}}
      end

      def count_signed_step_runs(_repo, _n, _opts), do: {:ok, Process.get(:signed_runs, 0)}
    end

    @git_env [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
    @who ["-c", "user.email=a@b", "-c", "user.name=a"]
    defp g(args), do: System.cmd("git", args, stderr_to_stdout: true, env: @git_env)

    # A forge whose `main` carries prose and code; each pod clones `main`, as the scribe of a
    # `face: code` step does.
    setup %{tmp_dir: tmp} do
      forge = Path.join(tmp, "forge.git")
      {_, 0} = g(["init", "-q", "--bare", "-b", "main", forge])

      seed = Path.join(tmp, "seed")
      {_, 0} = g(["init", "-q", "-b", "main", seed])
      File.mkdir_p!(Path.join(seed, "docs"))
      File.mkdir_p!(Path.join(seed, "src"))
      File.write!(Path.join(seed, "README.md"), "# demo\n")
      File.write!(Path.join(seed, "docs/guide.md"), "guide\n")
      File.write!(Path.join(seed, "src/main.c"), "int main;\n")
      {_, 0} = g(["-C", seed, "add", "."])
      {_, 0} = g(["-C", seed | @who] ++ ["commit", "-qm", "seed"])
      {_, 0} = g(["-C", seed, "push", "-q", forge, "main"])

      %{tmp: tmp, forge: forge}
    end

    defp deliver(ctx, name, files) do
      pod = Path.join(ctx.tmp, name)
      {_, 0} = g(["clone", "-q", "-b", "main", ctx.forge, pod])

      for {path, content} <- files do
        File.mkdir_p!(Path.dirname(Path.join(pod, path)))
        File.write!(Path.join(pod, path), content)
      end

      {_, 0} = g(["-C", pod, "add", "."])
      {_, 0} = g(["-C", pod | @who] ++ ["commit", "-qm", "livraison"])
      {head, 0} = g(["-C", pod, "rev-parse", "HEAD"])
      {pod, String.trim(head)}
    end

    defp seams do
      card = card()

      %GateEngine.Seams{
        loader: fn _name -> card end,
        deliverable_mode_fun: fn _role, _root -> {:ok, "git_native"} end,
        repo: "fleet/probe",
        forge_opts: [],
        forge_client: GateForge,
        escalation: nil
      }
    end

    defp payload(pod, delivered, result) do
      %{
        "workflow_map" => "doc",
        "step" => "redaction",
        "role" => "scribe",
        "workspace" => pod,
        "delivered" => delivered,
        "result" => result
      }
    end

    # What the consumer does for a producer whose gate cites the bound: the view of the delivered
    # commit measured against the bound, then the gate on that view.
    defp judge(ctx, pod, bound, result \\ %{}) do
      assert GateEngine.judges_bound?(payload(pod, nil, %{}), seams())
      assert GateEngine.judged_outputs(payload(pod, nil, %{}), seams()) == nil

      assert {:ok, view} =
               DocBound.view(pod, ctx.forge, bound, scratch_root: Path.join(ctx.tmp, "s"))

      {view, GateEngine.resolve_next(payload(pod, view, result), 7, seams())}
    end

    defp the_bound(extra \\ %{}), do: DocBound.parse(Map.merge(@bound, extra))

    test "(a) inside the bound: the gate passes, the PR follows (no jury)", ctx do
      {pod, head} = deliver(ctx, "a", %{"README.md" => "# demo\n\nUsage.\n"})

      assert {%{"head" => ^head, "bound" => %{"verdict" => "within"}}, {:ok, :review, {nil, nil}}} =
               judge(ctx, pod, the_bound())

      refute_received {:gate_comment, _, _}
    end

    test "(b) a path outside the bound: the scribe reworks, told which path", ctx do
      {pod, _head} =
        deliver(ctx, "b", %{"docs/guide.md" => "mieux\n", "src/main.c" => "int x;\n"})

      # The pod's own claim is never read.
      claim = %{"diff_within_bound" => true}

      assert {_view, {:ok, :rework, {"scribe", "redaction"}}} =
               judge(ctx, pod, the_bound(), claim)

      assert_received {:gate_comment, 7, body}
      assert {:ok, remedy} = Fleet.Forge.Protocol.doc_bound_remedy(body, 7)
      assert remedy =~ "`src/main.c`"
    end

    test "(c) the hard floor, though the paths of the bound cover it: rework, the path named",
         ctx do
      {pod, _head} = deliver(ctx, "c", %{".gitea/workflows/ci.yml" => "name: CI\n"})

      covering = the_bound(%{"paths" => ["docs/**", ".gitea/**"]})
      assert {_view, {:ok, :rework, _}} = judge(ctx, pod, covering)

      assert_received {:gate_comment, 7, body}
      assert {:ok, remedy} = Fleet.Forge.Protocol.doc_bound_remedy(body, 7)
      assert remedy =~ "`.gitea/workflows/ci.yml`"
      assert remedy =~ "plancher dur"
    end

    test "(d) over the size: rework, the measured size against the permitted one", ctx do
      text = Enum.map_join(1..12, "", &"ligne #{&1}\n")
      {pod, _head} = deliver(ctx, "d", %{"docs/long.md" => text})

      assert {_view, {:ok, :rework, _}} = judge(ctx, pod, the_bound())

      assert_received {:gate_comment, 7, body}
      assert {:ok, remedy} = Fleet.Forge.Protocol.doc_bound_remedy(body, 7)
      assert remedy =~ "12 lignes"
      assert remedy =~ "10 permises"
    end

    test "the rework is bounded by the budget of the card: past it, no rebound", ctx do
      {pod, _head} = deliver(ctx, "budget", %{"src/main.c" => "int y;\n"})

      # One step, max_rework_rounds 2: three signed runs exhaust the budget.
      Process.put(:signed_runs, 3)

      assert {_view, {:error, {:rework_exhausted, %{budget: 3}}}} =
               judge(ctx, pod, the_bound())
    end

    # No `#` nor quote in this name: the quarantine refuses a workspace path that carries one.
    test "(e) a project that declares no bound: its delivery is judged against the bound of its catalogue",
         ctx do
      catalogue = catalogue!(ctx.tmp, "cat", %{"paths" => ["README*"], "max_lines" => 10})
      bound = Declaration.doc_bound("fleet/none", code_root: ctx.tmp, catalogue_root: catalogue)
      assert {:ok, %DocBound{paths: ["README*"]}} = bound

      {pod, head} = deliver(ctx, "e-in", %{"README.md" => "# demo\n\nUsage.\n"})

      assert {%{"head" => ^head, "bound" => %{"verdict" => "within"}}, {:ok, :review, _}} =
               judge(ctx, pod, bound)

      {pod, _head} = deliver(ctx, "e-out", %{"docs/guide.md" => "mieux\n"})
      assert {_view, {:ok, :rework, _}} = judge(ctx, pod, bound)
      assert_received {:gate_comment, 7, body}
      assert {:ok, remedy} = Fleet.Forge.Protocol.doc_bound_remedy(body, 7)
      assert remedy =~ "`docs/guide.md`"
      assert remedy =~ "catalogue"
    end

    test "a project whose bound is gone: rework, the scribe told it is not its to fix", ctx do
      {pod, _head} = deliver(ctx, "absent", %{"README.md" => "x\n"})

      assert {%{"bound" => %{"verdict" => "absent"}}, {:ok, :rework, _}} =
               judge(ctx, pod, {:error, :absent})

      assert_received {:gate_comment, 7, body}
      assert {:ok, remedy} = Fleet.Forge.Protocol.doc_bound_remedy(body, 7)
      assert remedy =~ "blocked"
    end
  end
end
