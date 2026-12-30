defmodule Fleet.Pilot.CardChoiceAdmissionTest do
  # Serialized: the catalogue root is global.
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  alias Fleet.Pilot.StepDispatcher
  alias Fleet.Test.CardChoiceFixture
  alias Fleet.Workflow.{CardChoice, Loader}

  import Fleet.Pilot.DispatcherBench

  # dispatch_opts/1's repository: the fixture catalogue is named after its owner.
  @repo "lordzurp/lcars-test"
  @op "00112233aabbccdd"
  @workshop [%{"name" => "destination/workshop"}]

  setup %{tmp_dir: tmp} do
    CardChoiceFixture.install!(tmp, "lordzurp")
    ops_root = CardChoiceFixture.ops!(tmp, @repo)

    opts =
      dispatch_opts(
        forge_opts: [_test_route: :none],
        workflow_map_loader: &Loader.load!/2,
        ops_root: ops_root
      )

    {:ok, opts: opts, ops_root: ops_root}
  end

  defp admit(fields, opts) do
    assert {:skipped, :onboarded} = StepDispatcher.dispatch_issue(eng_issue(fields), opts)
  end

  # The body issue_create composes: the summary, the recorded choice's line, the op marker.
  defp chosen_body(card, ops_root) do
    {:ok, sha} = CardChoice.record(@repo, card, @op, ops_root: ops_root)
    "le résumé\n\n---\n" <> CardChoice.line(card, sha) <> "\n<!-- lcars-op:#{@op} -->"
  end

  describe "without a choice, admission routes exactly as before" do
    test "a code ticket takes the project's default card", %{opts: opts} do
      admit(%{"body" => "le résumé\n<!-- lcars-op:#{@op} -->"}, opts)

      assert_received {:routed, 42, "brief-gate", "brief-review"}
      refute_received {:card_choice_unhonoured, _, _}
    end

    test "a workshop ticket takes the rail, not a choice-only workshop card", %{opts: opts} do
      admit(%{"labels" => @workshop}, opts)

      assert_received {:routed, 42, "workshop-direct", "build"}
      refute_received {:card_choice_unhonoured, _, _}
    end
  end

  describe "a choice issue_create recorded is engraved" do
    test "a code ticket on the chosen ticket-scoped card", %{opts: opts, ops_root: ops_root} do
      admit(%{"body" => chosen_body("light", ops_root)}, opts)

      assert_received {:routed, 42, "light", "quick"}
      refute_received {:card_choice_unhonoured, _, _}
    end

    test "a code ticket on a chosen PROJECT-scoped card, not the default one", %{
      opts: opts,
      ops_root: ops_root
    } do
      # The catalogue's default is `brief-gate`: following `deep-gate` IS following the choice.
      admit(%{"body" => chosen_body("deep-gate", ops_root)}, opts)

      assert_received {:routed, 42, "deep-gate", "design"}
      refute_received {:card_choice_unhonoured, _, _}
    end

    test "a workshop ticket on a chosen choice-only workshop card", %{
      opts: opts,
      ops_root: ops_root
    } do
      admit(%{"labels" => @workshop, "body" => chosen_body("workshop-notes", ops_root)}, opts)

      assert_received {:routed, 42, "workshop-notes", "notes"}
      refute_received {:card_choice_unhonoured, _, _}
    end
  end

  describe "a choice that did not come from issue_create is not honoured" do
    test "a line written by hand on the forge → the default card, and the ticket says so", %{
      opts: opts
    } do
      forged = CardChoice.line("light", String.duplicate("a", 40))
      admit(%{"body" => "le résumé\n" <> forged <> "\n<!-- lcars-op:#{@op} -->"}, opts)

      assert_received {:routed, 42, "brief-gate", "brief-review"}
      assert_received {:card_choice_unhonoured, 42, comment}
      assert comment =~ "`light`"
      assert comment =~ "`brief-gate`"
      assert comment =~ "issue_create"
    end

    test "a recorded choice whose destination label changed since → the default card, said", %{
      opts: opts,
      ops_root: ops_root
    } do
      # workshop-notes was chosen for a workshop ticket; the label is gone at admission.
      admit(%{"body" => chosen_body("workshop-notes", ops_root)}, opts)

      assert_received {:routed, 42, "brief-gate", "brief-review"}
      assert_received {:card_choice_unhonoured, 42, comment}
      assert comment =~ "workshop face"
    end

    test "a recorded project-scoped code card on a workshop ticket → the rail, said", %{
      opts: opts,
      ops_root: ops_root
    } do
      admit(%{"labels" => @workshop, "body" => chosen_body("deep-gate", ops_root)}, opts)

      assert_received {:routed, 42, "workshop-direct", "build"}
      assert_received {:card_choice_unhonoured, 42, comment}
      assert comment =~ "`deep-gate`"
      assert comment =~ "code face"
    end
  end
end
