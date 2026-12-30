defmodule Fleet.Workflow.ExplorationCardTest do
  @moduledoc """
  The shipped `exploration` card: a PoC of the engineer, without a judge, delivered on the ticket's
  branch without a PR, closed as an exploration once its result note is delivered. Chosen per
  ticket by the architect only. Everything at blank: the shipped catalogue, or a fixture catalogue
  that copies its cards, a stub forge, local Git repositories — never a real project.
  """
  # Serialized: the catalogue root and the published card images are global.
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  alias Fleet.MCP.PodTools
  alias Fleet.Pilot.StepRunConsumer.GateEngine
  alias Fleet.Project.Declaration, as: ProjectDeclaration
  alias Fleet.Test.CardChoiceFixture
  alias Fleet.TestEnv
  alias Fleet.Workflow.{CardChoice, Loader, StepOutputs}

  @shipped Path.expand("../../../priv/catalogue/workflow/workflow_maps", __DIR__)
  @note ["explorations/issue-{n}.md"]

  setup do
    on_exit(fn -> Loader.unpublish_all_images() end)
  end

  # A fixture catalogue carrying the SHIPPED cards, unchanged, named after `owner` so the repo's
  # catalogue resolves to it (`Loader.card_opts_for_repo/1`).
  defp install_shipped!(tmp, owner) do
    root = Path.join(tmp, "catalogue")
    maps = Path.join(root, Fleet.Catalogue.rel(:workflow_maps))
    File.mkdir_p!(maps)

    File.write!(
      Path.join(root, "catalogue.yaml"),
      "api_version: 1\nname: #{owner}\ndefault_card: brief-gate\n"
    )

    for card <- Path.wildcard(Path.join(@shipped, "*.yaml")),
        do: File.cp!(card, Path.join(maps, Path.basename(card)))

    TestEnv.put_env_restoring(:lcars_fleet, :catalogue_root, root)
    maps
  end

  defp card, do: Loader.load!("exploration", workflow_maps_root: @shipped)

  describe "the shipped catalogue" do
    test "carries the card, and publishes with it" do
      assert "exploration" in Loader.canon_names(workflow_maps_root: @shipped)

      TestEnv.put_env_restoring(:lcars_fleet, :workflow_workflow_maps_root, @shipped)
      assert :ok = Loader.publish_image!()
      assert "exploration" in Loader.canon_names()
    end
  end

  describe "the card as loaded" do
    test "choice-only, ticket-scoped, on the code face" do
      assert %{"name" => "exploration", "choice_only" => true, "scope" => "ticket"} = card()
      refute Loader.workshop_face?(card())
    end

    test "it delivers on the ticket's branch, without a PR; every other shipped card by PR" do
      assert card()["delivery"] == "branch"
      assert Loader.branch_delivery?(card())

      for name <- Loader.canon_names(workflow_maps_root: @shipped), name != "exploration" do
        loaded = Loader.load!(name, workflow_maps_root: @shipped)
        assert loaded["delivery"] == "pr", "#{name} must keep its PR delivery"
        refute Loader.branch_delivery?(loaded)
      end
    end

    test "no scoper, an empty jury, no CI required, a bounded budget" do
      assert %{"jury" => [], "ci" => "ignore", "max_rework_rounds" => 2, "steps" => steps} =
               card()

      assert %{"build" => %{"role" => "engineer", "needs" => []} = build} = steps
      assert map_size(steps) == 1
      refute Map.has_key?(build, "brief_kind")
      refute Map.has_key?(build, "judge_target")
      refute Map.has_key?(build, "face")
      assert card()["merge"] == "judged"
    end

    test "the result note is a declared output, judged by a terminal gate" do
      step = card()["steps"]["build"]

      assert StepOutputs.patterns(step) == {:ok, @note}
      assert StepOutputs.judged_patterns(step) == {:ok, @note}

      assert %{"type" => "terminal", "rules" => ["outputs_exist AND outputs_non_empty"]} =
               step["gate"]
    end

    test "its voice tells the architect what it does, what it does not, and how it closes" do
      %{"description" => description, "presentation" => presentation} = card()

      assert description =~ "explorations/issue-<n>.md"

      for word <- [
            "explorations/issue-<n>.md",
            "AUCUNE PR, AUCUN MERGE",
            "PAS DE SCOPER, PAS DE JURY, PAS DE CI EXIGÉE",
            "`.gitea/workflows/`",
            "`explored`",
            "ne chaîne pas un ticket `code`",
            "`card: exploration`"
          ] do
        assert presentation =~ word, "the presentation does not say #{word}"
      end
    end
  end

  describe "the publication refuses a branch delivery that could route around the rail" do
    # One fixture card per flaw, the shipped card's shape otherwise. Each edit replaces a whole
    # key line (the header comments name the same keys).
    @flaws %{
      "a jury" => {"\n  jury: []\n", "\n  jury: [qualifier]\n", "its jury is not empty"},
      "a CI required" => {"\n  ci: ignore\n", "\n  ci: required\n", "its `ci` is not `ignore`"},
      "a project scope" =>
        {"\n  choice_only: true\n", "\n  choice_only: false\n", "not `choice_only`"},
      "a forced merge" =>
        {"\n  delivery: branch\n", "\n  delivery: branch\n  merge: forced_within_bound\n",
         "`merge: forced_within_bound`"},
      "a workshop producer" =>
        {"\n      role: engineer\n", "\n      role: engineer\n      face: workshop\n",
         "`face: workshop`"}
    }

    for {flaw, {from, to, said}} <- @flaws do
      @tag flaw_from: from, flaw_to: to, flaw_said: said
      test "#{flaw}", %{tmp_dir: tmp, flaw_from: from, flaw_to: to, flaw_said: said} do
        yaml = File.read!(Path.join(@shipped, "exploration.yaml"))
        assert length(String.split(yaml, from)) == 2, "the edit must hit exactly one line"

        dir = Path.join(tmp, "maps")
        File.mkdir_p!(dir)
        flawed = String.replace(yaml, from, to, global: false)
        File.write!(Path.join(dir, "exploration.yaml"), flawed)
        TestEnv.put_env_restoring(:lcars_fleet, :workflow_workflow_maps_root, dir)

        error = assert_raise RuntimeError, fn -> Loader.publish_image!() end
        assert error.message =~ said
      end
    end

    test "the shipped shape publishes", %{tmp_dir: tmp} do
      dir = Path.join(tmp, "maps")
      File.mkdir_p!(dir)
      File.cp!(Path.join(@shipped, "exploration.yaml"), Path.join(dir, "exploration.yaml"))
      TestEnv.put_env_restoring(:lcars_fleet, :workflow_workflow_maps_root, dir)

      assert :ok = Loader.publish_image!()
    end
  end

  describe "chosen per ticket only" do
    setup %{tmp_dir: tmp} do
      install_shipped!(tmp, "choix")
      {:ok, lopts: Loader.card_opts_for_repo("choix/demo")}
    end

    test "choosable for a code ticket, refused for a workshop ticket", %{lopts: lopts} do
      assert {:ok, "exploration"} = CardChoice.choosable("exploration", :code, lopts)

      assert {:error, {:card_face_mismatch, "exploration", message}} =
               CardChoice.choosable("exploration", :workshop, lopts)

      assert message =~ "code face"
      assert "exploration" in CardChoice.choosable_names(:code, lopts)
    end
  end

  describe "no project declares it" do
    test "the declaration refuses it, as every ticket-scoped card", %{tmp_dir: tmp} do
      assert {:error, {:card_not_project_scoped, "exploration", "ticket"}} =
               ProjectDeclaration.write(tmp, justification: "x", workflow_map: "exploration")

      refute File.exists?(Path.join(tmp, Fleet.Layout.project_declaration_file()))

      assert {:error, {:card_not_project_scoped, "exploration", "ticket"}} =
               ProjectDeclaration.declarable_card("exploration", nil,
                 workflow_maps_root: @shipped
               )
    end
  end

  describe "issue_create with `card: exploration`" do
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

      TestEnv.put_env_restoring(:lcars_fleet, :mcp_forge_client, StubForge)
      TestEnv.put_env_restoring(:lcars_fleet, :mcp_brief_ops_root, ops_root)

      TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _pod_id ->
        {:ok, %{role: "architect", repo: @repo}}
      end)

      TestEnv.put_env_restoring(:lcars_fleet, :credentials_role_tokens_dir, tmp)
      TestEnv.put_role_token!("architect", "ARCH_TOKEN\n")

      {:ok, ops_root: ops_root}
    end

    defp create(args) do
      base = %{"title" => "PoC UART", "brief" => "essaie le pilote UART", "criteria" => "X"}
      pod = "pod-arch-#{System.unique_integer([:positive])}"
      PodTools.handle_tool_call("issue_create", Map.merge(base, args), %{pod_id: pod})
    end

    test "a code ticket is accepted, its choice proven by its ops record", %{ops_root: ops_root} do
      assert {:ok, %{content: [%{"text" => txt}]}, _} =
               create(%{"card" => "exploration", "destination" => "code"})

      assert {:ok, %{"issue" => 77}} = Jason.decode(txt)
      assert_received {:create_issue, @repo, "PoC UART", body, _opts}
      assert {:ok, "exploration"} = CardChoice.read(body, @repo, ops_root: ops_root)
    end

    test "a workshop ticket is refused with the named refusal, before anything is written" do
      assert {:error, {:card_face_mismatch, "exploration", _}, _} =
               create(%{"card" => "exploration", "destination" => "workshop"})

      refute_received {:create_issue, _, _, _, _}
      refute_received {:forge_write, _, _, _, _}
    end
  end

  describe "the terminal intent" do
    test "a passing engineer closes the exploration: `:explore`, never `:review`" do
      assert {:ok, :explore, {nil, nil}} = GateEngine.advance_intent(card(), "build", true)
    end

    test "INVERSE TWIN — the same engineer on a PR card goes to review" do
      code = Loader.load!("code", workflow_maps_root: @shipped)
      assert {:ok, :review, {nil, nil}} = GateEngine.advance_intent(code, "build", true)
    end
  end

  describe "the gate on a delivered commit" do
    @describetag :requires_git
    @describetag :requires_bwrap
    @describetag :requires_prlimit

    defmodule GateForge do
      @moduledoc false
      def post_comment(_repo, n, body, _opts) do
        send(self(), {:gate_fail, n, body})
        {:ok, %{}}
      end

      def count_signed_step_runs(_repo, _n, _opts), do: {:ok, Process.get(:runs, 0)}
    end

    @git_env [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
    @who ["-c", "user.email=a@b", "-c", "user.name=a"]
    defp git(args), do: System.cmd("git", args, stderr_to_stdout: true, env: @git_env)

    # A forge whose `main` carries code and no note; each pod clones `main`, as an engineer does.
    setup %{tmp_dir: tmp} do
      forge = Path.join(tmp, "forge.git")
      {_, 0} = git(["init", "-q", "--bare", "-b", "main", forge])

      seed = Path.join(tmp, "seed")
      {_, 0} = git(["init", "-q", "-b", "main", seed])
      File.mkdir_p!(Path.join(seed, "src"))
      File.write!(Path.join(seed, "src/uart.c"), "int baud = 9600;\n")
      {_, 0} = git(["-C", seed, "add", "."])
      {_, 0} = git(["-C", seed | @who] ++ ["commit", "-qm", "code"])
      {_, 0} = git(["-C", seed, "push", "-q", forge, "main"])

      %{tmp: tmp, forge: forge}
    end

    # A pod on the code face that commits `files` (path => content) and delivers that commit.
    defp deliver(ctx, name, files) do
      pod = Path.join(ctx.tmp, name)
      {_, 0} = git(["clone", "-q", "-b", "main", ctx.forge, pod])

      for {path, content} <- files do
        File.mkdir_p!(Path.dirname(Path.join(pod, path)))
        File.write!(Path.join(pod, path), content)
      end

      {_, 0} = git(["-C", pod, "add", "."])
      {_, 0} = git(["-C", pod | @who] ++ ["commit", "-qm", "poc"])
      {head, 0} = git(["-C", pod, "rev-parse", "HEAD"])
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

    defp payload(pod, delivered, result \\ %{}) do
      %{
        "workflow_map" => "exploration",
        "step" => "build",
        "role" => "engineer",
        "workspace" => pod,
        "delivered" => delivered,
        "result" => result
      }
    end

    # What the consumer does for a producer whose gate judges outputs: the patterns, the view of
    # the delivered commit, then the gate on that view.
    defp judge(ctx, pod, head, result \\ %{}) do
      patterns = GateEngine.judged_outputs(payload(pod, nil), seams())
      assert patterns == @note

      view_opts = [scratch_root: Path.join(ctx.tmp, "s")]

      assert {:ok, %{"head" => ^head} = view} =
               StepOutputs.view(pod, ctx.forge, patterns, view_opts)

      GateEngine.resolve_next(payload(pod, view, result), 7, seams())
    end

    test "no note delivered → the engineer reworks, whatever it claims", ctx do
      {pod, head} = deliver(ctx, "absent", %{"src/uart.c" => "int baud = 115200;\n"})
      lying = %{"outputs_exist" => true, "outputs_non_empty" => true}

      assert {:ok, :rework, {"engineer", "build"}} = judge(ctx, pod, head, lying)
      assert_received {:gate_fail, 7, body}
      assert body =~ "- `explorations/issue-7.md` : absent"
    end

    test "an empty note → rework", ctx do
      {pod, head} = deliver(ctx, "empty", %{"explorations/issue-7.md" => ""})

      assert {:ok, :rework, _} = judge(ctx, pod, head)
      assert_received {:gate_fail, 7, body}
      assert body =~ "- `explorations/issue-7.md` : vide"
    end

    test "the budget spent (1 step × (2 + 1) runs) → no rework: the architect", ctx do
      Process.put(:runs, 3)
      {pod, head} = deliver(ctx, "spent", %{"src/uart.c" => "int baud = 115200;\n"})

      assert {:error, {:rework_exhausted, %{budget: 3}}} = judge(ctx, pod, head)
    end

    test "a delivered, nonempty note passes, and the exploration closes (no PR)", ctx do
      {pod, head} =
        deliver(ctx, "present", %{
          "explorations/issue-7.md" => "# PoC UART\n\n115200 bauds : ça répond.\n",
          "src/uart.c" => "int baud = 115200;\n"
        })

      assert {:ok, :explore, {nil, nil}} = judge(ctx, pod, head)
    end
  end
end
