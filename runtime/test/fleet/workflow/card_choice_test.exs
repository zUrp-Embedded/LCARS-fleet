defmodule Fleet.Workflow.CardChoiceTest do
  # Serialized: the catalogue root and the published card images are global.
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  alias Fleet.Test.CardChoiceFixture
  alias Fleet.Workflow.{CardChoice, Loader}

  @repo "choix/demo"
  @op "0123456789abcdef"
  @shipped Path.expand("../../../priv/catalogue/workflow/workflow_maps", __DIR__)

  setup %{tmp_dir: tmp} do
    maps = CardChoiceFixture.install!(tmp, "choix")
    on_exit(fn -> Loader.unpublish_all_images() end)
    {:ok, maps: maps, lopts: Loader.card_opts_for_repo(@repo)}
  end

  describe "several workshop-face cards in one catalogue" do
    test "the publication accepts choice-only workshop cards beside the one rail", %{maps: maps} do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :workflow_workflow_maps_root, maps)
      assert :ok = Loader.publish_image!()

      # The rail is the workshop card that is not choice-only.
      assert Loader.workshop_card_name() == "workshop-direct"
    end

    test "two RAILS are still refused at publication", %{maps: maps} do
      File.write!(
        Path.join(maps, "workshop-other.yaml"),
        String.replace(
          CardChoiceFixture.cards()["workshop-direct"],
          "workshop-direct",
          "workshop-other"
        )
      )

      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :workflow_workflow_maps_root, maps)
      assert_raise RuntimeError, ~r/One card per catalogue/, fn -> Loader.publish_image!() end
    end

    test "choice_only with an explicit `scope: project` is refused at publication", %{maps: maps} do
      File.write!(
        Path.join(maps, "light.yaml"),
        """
        kind: WorkflowMap
        metadata:
          name: light
          scope: project
          choice_only: true
        spec:
          max_rework_rounds: 1
          jury: []
          ci: ignore
          steps:
            quick:
              role: engineer
        """
      )

      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :workflow_workflow_maps_root, maps)
      assert_raise RuntimeError, ~r/choice_only: true` AND/, fn -> Loader.publish_image!() end
    end

    test "choice_only derives `scope: ticket`; an undeclared card keeps the historical scope", %{
      lopts: lopts
    } do
      assert %{"scope" => "ticket", "choice_only" => true} = Loader.load!("workshop-notes", lopts)

      assert %{"scope" => "ticket", "choice_only" => false} =
               Loader.load!("workshop-direct", lopts)

      assert %{"scope" => "project", "choice_only" => false} = Loader.load!("brief-gate", lopts)
    end

    test "the shipped catalogues resolve the same workshop rail as before" do
      runtime = Path.expand("../../..", __DIR__)
      priv = Path.join(runtime, "priv/catalogue/workflow/workflow_maps")
      web_demo = Path.join(runtime, "../catalogues/web-demo/workflow/workflow_maps")

      assert Loader.workshop_card_name(workflow_maps_root: priv) == "workshop-direct"
      assert Loader.workshop_card_name(workflow_maps_root: web_demo) == "content"
    end
  end

  describe "choosable/3" do
    test "a ticket-scoped card on the ticket's face is choosable", %{lopts: lopts} do
      assert {:ok, "light"} = CardChoice.choosable("light", :code, lopts)
      assert {:ok, "workshop-notes"} = CardChoice.choosable("workshop-notes", :workshop, lopts)
      assert {:ok, "workshop-direct"} = CardChoice.choosable("workshop-direct", :workshop, lopts)
    end

    test "an unknown card is refused, the refusal naming the choosable ones", %{lopts: lopts} do
      assert {:error, {:card_unknown, "nope", message}} =
               CardChoice.choosable("nope", :code, lopts)

      assert message =~ "no card `nope`"
      assert message =~ "`light`"
    end

    test "a project-scoped card is choosable on its face, as any other", %{lopts: lopts} do
      assert %{"scope" => "project"} = Loader.load!("deep-gate", lopts)
      assert {:ok, "brief-gate"} = CardChoice.choosable("brief-gate", :code, lopts)
      assert {:ok, "deep-gate"} = CardChoice.choosable("deep-gate", :code, lopts)
    end

    test "a project-scoped card for a workshop ticket is refused by its face", %{lopts: lopts} do
      assert {:error, {:card_face_mismatch, "brief-gate", message}} =
               CardChoice.choosable("brief-gate", :workshop, lopts)

      assert message =~ "code face"
    end

    test "the cards offered are every card of the face, whatever its scope", %{lopts: lopts} do
      assert CardChoice.choosable_names(:code, lopts) == ["brief-gate", "deep-gate", "light"]

      assert CardChoice.choosable_names(:workshop, lopts) == [
               "workshop-direct",
               "workshop-notes"
             ]

      assert {:error, {:card_unknown, "nope", message}} =
               CardChoice.choosable("nope", :code, lopts)

      assert message =~ "`brief-gate`, `deep-gate`, `light`"
    end

    test "the shipped catalogue: every card is choosable on its own face" do
      lopts = [workflow_maps_root: @shipped]

      assert {:ok, "brief-gate"} = CardChoice.choosable("brief-gate", :code, lopts)

      assert {:error, {:card_face_mismatch, "brief-gate", _}} =
               CardChoice.choosable("brief-gate", :workshop, lopts)

      assert {:ok, "workshop-direct"} = CardChoice.choosable("workshop-direct", :workshop, lopts)

      assert {:error, {:card_face_mismatch, "workshop-direct", _}} =
               CardChoice.choosable("workshop-direct", :code, lopts)

      assert {:ok, "code"} = CardChoice.choosable("code", :code, lopts)

      assert {:error, {:card_face_mismatch, "code", _}} =
               CardChoice.choosable("code", :workshop, lopts)

      assert CardChoice.choosable_names(:code, lopts) == [
               "brief-gate",
               "code",
               "doc",
               "exploration"
             ]

      assert CardChoice.choosable_names(:workshop, lopts) == ["ressources", "workshop-direct"]
    end

    test "a workshop card for a code ticket, and the reverse, are refused", %{lopts: lopts} do
      assert {:error, {:card_face_mismatch, "workshop-notes", m1}} =
               CardChoice.choosable("workshop-notes", :code, lopts)

      assert m1 =~ "workshop face"

      assert {:error, {:card_face_mismatch, "light", m2}} =
               CardChoice.choosable("light", :workshop, lopts)

      assert m2 =~ "code face"
    end
  end

  describe "record/4 and read/3 — only a choice the system recorded is honoured" do
    setup %{tmp_dir: tmp} do
      {:ok, ops: [ops_root: CardChoiceFixture.ops!(tmp, @repo)]}
    end

    defp body(lines), do: Enum.join(["le résumé du ticket" | lines], "\n")

    test "a body with no trace of a choice reads :none" do
      assert :none = CardChoice.read(body(["<!-- lcars-op:#{@op} -->"]), @repo, [])
      assert :none = CardChoice.read(nil, @repo, [])
    end

    test "a recorded choice is proven", %{ops: ops} do
      assert {:ok, sha} = CardChoice.record(@repo, "light", @op, ops)
      b = body([CardChoice.line("light", sha), "<!-- lcars-op:#{@op} -->"])

      assert {:ok, "light"} = CardChoice.read(b, @repo, ops)

      # The system records the choice: it is its author as well as its committer.
      work_dir = Path.join(ops[:ops_root], Fleet.Layout.project_name(@repo))
      {ids, 0} = System.cmd("git", ["show", "-s", "--format=%an|%cn", sha], cd: work_dir)
      sys = Fleet.Credentials.ForgeIdentity.system_identity()
      assert String.trim(ids) == "#{sys.name}|#{sys.name}"
    end

    test "a line written by hand, with no record, is unproven", %{ops: ops} do
      b = body([CardChoice.line("light", String.duplicate("a", 40)), "<!-- lcars-op:#{@op} -->"])

      assert {:unproven, "light", _why} = CardChoice.read(b, @repo, ops)
    end

    test "a recorded line whose card was edited on the forge is unproven", %{ops: ops} do
      {:ok, sha} = CardChoice.record(@repo, "light", @op, ops)
      b = body([CardChoice.line("workshop-notes", sha), "<!-- lcars-op:#{@op} -->"])

      assert {:unproven, "workshop-notes", why} = CardChoice.read(b, @repo, ops)
      assert why =~ "does not name this card"
    end

    test "a recorded line copied onto another ticket is unproven", %{ops: ops} do
      {:ok, sha} = CardChoice.record(@repo, "light", @op, ops)
      b = body([CardChoice.line("light", sha), "<!-- lcars-op:fedcba9876543210 -->"])

      assert {:unproven, "light", _} = CardChoice.read(b, @repo, ops)
    end

    test "a line on a body without an op marker is unproven", %{ops: ops} do
      {:ok, sha} = CardChoice.record(@repo, "light", @op, ops)

      assert {:unproven, "light", why} =
               CardChoice.read(body([CardChoice.line("light", sha)]), @repo, ops)

      assert why =~ "op marker"
    end

    test "a malformed mention of the vocabulary is unproven, not ignored", %{ops: ops} do
      assert {:unproven, nil, _} =
               CardChoice.read(
                 body(["lcars:card-choice light", "<!-- lcars-op:#{@op} -->"]),
                 @repo,
                 ops
               )
    end
  end
end
