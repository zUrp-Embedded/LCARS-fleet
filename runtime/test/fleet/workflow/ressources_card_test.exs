defmodule Fleet.Workflow.RessourcesCardTest do
  @moduledoc """
  The shipped `ressources` card: a constat of gaps between a project's code and its hardware
  sources, written by the scribe on the workshop face, chosen per ticket by the architect only.
  Everything at blank: the shipped catalogue, or a fixture catalogue that copies its cards, a stub
  forge, local Git repositories — never a real project.
  """
  # Serialized: the catalogue root and the published card images are global.
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  alias Fleet.MCP.PodTools
  alias Fleet.Pilot.StepDispatcher
  alias Fleet.Pilot.StepRunConsumer.GateEngine
  alias Fleet.Project.Declaration, as: ProjectDeclaration
  alias Fleet.Test.CardChoiceFixture
  alias Fleet.TestEnv
  alias Fleet.Workflow.{CardChoice, Loader, StepOutputs}

  import Fleet.Pilot.DispatcherBench

  @shipped Path.expand("../../../priv/catalogue/workflow/workflow_maps", __DIR__)
  @constat ["constats/ressources-{date}.md"]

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

  defp card, do: Loader.load!("ressources", workflow_maps_root: @shipped)

  describe "the shipped catalogue" do
    test "carries the card, and publishes with it" do
      assert "ressources" in Loader.canon_names(workflow_maps_root: @shipped)

      TestEnv.put_env_restoring(:lcars_fleet, :workflow_workflow_maps_root, @shipped)
      assert :ok = Loader.publish_image!()
      assert "ressources" in Loader.canon_names()
    end

    test "its workshop rail is unchanged: workshop-direct, as before" do
      assert Loader.workshop_card_name(workflow_maps_root: @shipped) == "workshop-direct"

      TestEnv.put_env_restoring(:lcars_fleet, :workflow_workflow_maps_root, @shipped)
      assert :ok = Loader.publish_image!()
      assert Loader.workshop_card_name() == "workshop-direct"
    end
  end

  describe "the card as loaded" do
    test "choice-only, ticket-scoped, on the workshop face" do
      assert %{"name" => "ressources", "choice_only" => true, "scope" => "ticket"} = card()
      assert Loader.workshop_face?(card())
    end

    test "one producer, the scribe, on the workshop face — no PR jury, no CI" do
      assert %{"jury" => [], "ci" => "ignore", "steps" => steps} = card()

      assert %{"constat" => %{"role" => "scribe", "face" => "workshop", "needs" => []}} = steps
      assert map_size(steps) == 1
    end

    test "the constat is a declared output under `constats/`, judged by a terminal gate" do
      step = card()["steps"]["constat"]

      assert StepOutputs.patterns(step) == {:ok, @constat}
      assert StepOutputs.judged_patterns(step) == {:ok, @constat}

      assert %{"type" => "terminal", "rules" => ["outputs_exist AND outputs_non_empty"]} =
               step["gate"]
    end

    test "its voice tells the architect what it is for, what a constat holds, who reads it" do
      %{"description" => description, "presentation" => presentation} = card()

      assert description =~ "constats/"

      for word <- [
            "constats/",
            "`manquant`",
            "`en trop`",
            "`divergent`",
            "`fichier:ligne`",
            "NON VÉRIFIABLE",
            "PAS DE JUGE",
            "TICKET CODE",
            "`card: ressources`"
          ] do
        assert presentation =~ word, "the presentation does not say #{word}"
      end
    end
  end

  describe "chosen per ticket only" do
    setup %{tmp_dir: tmp} do
      install_shipped!(tmp, "choix")
      {:ok, lopts: Loader.card_opts_for_repo("choix/demo")}
    end

    test "choosable for a workshop ticket, refused for a code ticket", %{lopts: lopts} do
      assert {:ok, "ressources"} = CardChoice.choosable("ressources", :workshop, lopts)

      assert {:error, {:card_face_mismatch, "ressources", message}} =
               CardChoice.choosable("ressources", :code, lopts)

      assert message =~ "workshop face"
      assert "ressources" in CardChoice.choosable_names(:workshop, lopts)
    end

    test "the fixture's rail is still workshop-direct", %{lopts: lopts} do
      assert Loader.workshop_card_name(lopts) == "workshop-direct"
    end
  end

  describe "no project declares it" do
    test "the declaration refuses it, as every ticket-scoped card", %{tmp_dir: tmp} do
      assert {:error, {:card_not_project_scoped, "ressources", "ticket"}} =
               ProjectDeclaration.write(tmp, justification: "x", workflow_map: "ressources")

      refute File.exists?(Path.join(tmp, Fleet.Layout.project_declaration_file()))

      assert {:error, {:card_not_project_scoped, "ressources", "ticket"}} =
               ProjectDeclaration.declarable_card("ressources", nil, workflow_maps_root: @shipped)
    end
  end

  describe "issue_create with `card: ressources`" do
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
      base = %{"title" => "Constat", "brief" => "compare pins.h au schéma", "criteria" => "X"}
      pod = "pod-arch-#{System.unique_integer([:positive])}"
      PodTools.handle_tool_call("issue_create", Map.merge(base, args), %{pod_id: pod})
    end

    test "a workshop ticket is accepted, its choice proven by its ops record", %{
      ops_root: ops_root
    } do
      assert {:ok, %{content: [%{"text" => txt}]}, _} =
               create(%{"card" => "ressources", "destination" => "workshop"})

      assert {:ok, %{"issue" => 77}} = Jason.decode(txt)
      assert_received {:create_issue, @repo, "Constat", body, _opts}
      assert {:ok, "ressources"} = CardChoice.read(body, @repo, ops_root: ops_root)
    end

    test "a code ticket is refused with the named refusal, before anything is written" do
      assert {:error, {:card_face_mismatch, "ressources", _}, _} =
               create(%{"card" => "ressources", "destination" => "code"})

      refute_received {:create_issue, _, _, _, _}
      refute_received {:forge_write, _, _, _, _}
    end
  end

  describe "admission" do
    # dispatch_opts/1's repository: the fixture catalogue is named after its owner.
    @admitted "lordzurp/lcars-test"
    @op "00112233aabbccdd"
    @workshop [%{"name" => "destination/workshop"}]

    setup %{tmp_dir: tmp} do
      install_shipped!(tmp, "lordzurp")
      ops_root = CardChoiceFixture.ops!(tmp, @admitted)

      opts =
        dispatch_opts(
          forge_opts: [_test_route: :none],
          workflow_map_loader: &Loader.load!/2,
          ops_root: ops_root
        )

      {:ok, opts: opts, ops_root: ops_root}
    end

    test "a workshop ticket that chose it is routed onto its producer step", %{
      opts: opts,
      ops_root: ops_root
    } do
      {:ok, sha} = CardChoice.record(@admitted, "ressources", @op, ops_root: ops_root)
      line = CardChoice.line("ressources", sha)
      body = Enum.join(["le résumé", line, "<!-- lcars-op:#{@op} -->"], "\n")

      assert {:skipped, :onboarded} =
               StepDispatcher.dispatch_issue(
                 eng_issue(%{"labels" => @workshop, "body" => body}),
                 opts
               )

      assert_received {:routed, 42, "ressources", "constat"}
      refute_received {:card_choice_unhonoured, _, _}
    end

    test "a workshop ticket without a choice still takes the rail", %{opts: opts} do
      assert {:skipped, :onboarded} =
               StepDispatcher.dispatch_issue(eng_issue(%{"labels" => @workshop}), opts)

      assert_received {:routed, 42, "workshop-direct", "build"}
    end
  end

  describe "the gate on a delivered workshop commit" do
    @describetag :requires_git
    @describetag :requires_bwrap
    @describetag :requires_prlimit

    defmodule GateForge do
      @moduledoc false
      def post_comment(_repo, _n, _body, _opts), do: {:ok, %{}}
      def count_signed_step_runs(_repo, _n, _opts), do: {:ok, 0}
    end

    @git_env [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
    @who ["-c", "user.email=a@b", "-c", "user.name=a"]
    defp git(args), do: System.cmd("git", args, stderr_to_stdout: true, env: @git_env)

    # A forge whose `workshop` branch already carries notes; each pod clones `workshop`, as the
    # workspace of a `face: workshop` producer does.
    setup %{tmp_dir: tmp} do
      forge = Path.join(tmp, "forge.git")
      {_, 0} = git(["init", "-q", "--bare", "-b", "main", forge])

      seed = Path.join(tmp, "seed")
      {_, 0} = git(["init", "-q", "-b", "main", seed])
      File.mkdir_p!(Path.join(seed, "src"))
      File.write!(Path.join(seed, "src/pins.h"), "#define LED 4\n")
      {_, 0} = git(["-C", seed, "add", "."])
      {_, 0} = git(["-C", seed | @who] ++ ["commit", "-qm", "code"])
      {_, 0} = git(["-C", seed, "push", "-q", forge, "main"])
      {_, 0} = git(["-C", seed, "checkout", "-q", "-b", "workshop"])
      File.mkdir_p!(Path.join(seed, "notes"))
      File.write!(Path.join(seed, "notes/plan.md"), "# plan\n")
      {_, 0} = git(["-C", seed, "add", "."])
      {_, 0} = git(["-C", seed | @who] ++ ["commit", "-qm", "atelier"])
      {_, 0} = git(["-C", seed, "push", "-q", forge, "workshop"])

      %{tmp: tmp, forge: forge}
    end

    # A pod on the workshop face that commits `files` (path => content) and delivers that commit.
    defp deliver(ctx, name, files) do
      pod = Path.join(ctx.tmp, name)
      {_, 0} = git(["clone", "-q", "-b", "workshop", ctx.forge, pod])

      for {path, content} <- files do
        File.mkdir_p!(Path.dirname(Path.join(pod, path)))
        File.write!(Path.join(pod, path), content)
      end

      {_, 0} = git(["-C", pod, "add", "."])
      {_, 0} = git(["-C", pod | @who] ++ ["commit", "-qm", "livraison"])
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
        "workflow_map" => "ressources",
        "step" => "constat",
        "role" => "scribe",
        "workspace" => pod,
        "delivered" => delivered,
        "result" => result
      }
    end

    # What the consumer does for a producer whose gate judges outputs: the patterns, the view of
    # the delivered commit, then the gate on that view.
    defp judge(ctx, pod, head, result \\ %{}) do
      patterns = GateEngine.judged_outputs(payload(pod, nil), seams())
      assert patterns == @constat

      view_opts = [scratch_root: Path.join(ctx.tmp, "s")]

      assert {:ok, %{"head" => ^head} = view} =
               StepOutputs.view(pod, ctx.forge, patterns, view_opts)

      GateEngine.resolve_next(payload(pod, view, result), 7, seams())
    end

    test "no constat delivered → rework, whatever the scribe claims", ctx do
      {pod, head} = deliver(ctx, "absent", %{"notes/autre.md" => "pas un constat\n"})
      lying = %{"outputs_exist" => true, "outputs_non_empty" => true}

      assert {:ok, :rework, _} = judge(ctx, pod, head, lying)
    end

    test "an empty constat → rework", ctx do
      {pod, head} = deliver(ctx, "empty", %{"constats/ressources-2026-11-01.md" => ""})

      assert {:ok, :rework, _} = judge(ctx, pod, head)
    end

    test "a constat written but not committed is not delivered → rework", ctx do
      {pod, head} = deliver(ctx, "uncommitted", %{"notes/autre.md" => "x\n"})
      File.mkdir_p!(Path.join(pod, "constats"))
      File.write!(Path.join(pod, "constats/ressources-2026-11-01.md"), "# Constat\n")

      assert {:ok, :rework, _} = judge(ctx, pod, head)
    end

    test "a delivered, nonempty constat passes, and the seal follows (no jury)", ctx do
      {pod, head} =
        deliver(ctx, "present", %{"constats/ressources-2026-11-01-pins.md" => "# Constat\n"})

      assert {:ok, :review, {nil, nil}} = judge(ctx, pod, head)
    end
  end
end
