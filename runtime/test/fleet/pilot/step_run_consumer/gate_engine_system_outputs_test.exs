defmodule Fleet.Pilot.StepRunConsumer.GateEngineSystemOutputsTest do
  @moduledoc """
  Exercises system output derivation through GateEngine.resolve_next rather than
  reproducing the map merge in the test. The facts are judged on the delivered listing the
  consumer puts in the payload: a missing or empty delivered file overrides positive pod claims.
  """
  use ExUnit.Case, async: true

  alias Fleet.Pilot.StepRunConsumer.GateEngine

  defmodule ForgeStub do
    @moduledoc false
    # Stub the marker write and budget read; the assertions isolate the outputs gate decisions.
    def post_comment(_repo, _n, _body, _opts), do: {:ok, %{}}
    def count_signed_step_runs(_repo, _n, _opts), do: {:ok, 0}
  end

  # Loaded cards expose steps directly; YAML spec nesting has already been removed.
  @card %{
    "max_rework_rounds" => 2,
    "steps" => %{
      "audit" => %{
        "role" => "scribe",
        "needs" => [],
        "outputs" => ["audits/scribe-{date}.json"],
        "gate" => %{
          "type" => "terminal",
          "rules" => ["outputs_exist AND outputs_non_empty"]
        }
      }
    }
  }

  # The same card, its step declaring nothing, and its rule still citing the facts.
  @undeclared update_in(@card, ["steps", "audit"], &Map.delete(&1, "outputs"))

  defp seams(card \\ @card) do
    %GateEngine.Seams{
      loader: fn _name -> card end,
      deliverable_mode_fun: fn _role, _root -> {:ok, "git_native"} end,
      repo: "fleet/probe",
      forge_opts: [],
      forge_client: ForgeStub,
      escalation: nil
    }
  end

  defp payload(delivered, result) do
    %{
      "workflow_map" => "audit-card",
      "step" => "audit",
      "role" => "scribe",
      "workspace" => "/nonexistent/pod/tree",
      "delivered" => delivered,
      "result" => result
    }
  end

  defp delivered(files), do: %{"head" => String.duplicate("b", 40), "files" => files}

  @lying %{"outputs_exist" => true, "outputs_non_empty" => true}

  test "a pod that claims both facts and delivered NOTHING is bounced" do
    assert {:ok, :rework, _routing} =
             GateEngine.resolve_next(payload(delivered([]), @lying), 7, seams())
  end

  test "the same claim passes once the declared output is really delivered" do
    files = [["audits/scribe-20260813.json", 15]]

    assert {:ok, :review, {nil, nil}} =
             GateEngine.resolve_next(payload(delivered(files), @lying), 7, seams())
  end

  test "an HONEST pod that delivered the document passes without claiming anything" do
    files = [["audits/scribe-2026-08-13.json", 15]]

    assert {:ok, :review, {nil, nil}} =
             GateEngine.resolve_next(payload(delivered(files), %{}), 7, seams())
  end

  test "an EMPTY document is delivered and still fails — the second fact is not decoration" do
    files = [["audits/scribe-2026-08-13.json", 0]]

    assert {:ok, :rework, _} =
             GateEngine.resolve_next(payload(delivered(files), @lying), 7, seams())
  end

  test "a step that declares no outputs: the pod claim is dropped, the rule fails" do
    assert {:ok, :rework, _} =
             GateEngine.resolve_next(payload(nil, @lying), 7, seams(@undeclared))
  end

  test "judged_outputs/2 names the patterns of a mapped worker step, nothing else" do
    assert GateEngine.judged_outputs(payload(nil, %{}), seams()) == ["audits/scribe-{date}.json"]
    assert GateEngine.judged_outputs(payload(nil, %{}), seams(@undeclared)) == nil

    judge = Map.put(payload(nil, %{}), "brief_kind", "judge")
    assert GateEngine.judged_outputs(judge, seams()) == nil

    other_role = Map.put(payload(nil, %{}), "role", "reviewer")
    assert GateEngine.judged_outputs(other_role, seams()) == nil

    no_map = Map.delete(payload(nil, %{}), "workflow_map")
    assert GateEngine.judged_outputs(no_map, seams()) == nil

    unread = put_in(@card, ["steps", "audit", "gate", "rules"], ["ok"])
    assert GateEngine.judged_outputs(payload(nil, %{}), seams(unread)) == nil
  end

  test "declared outputs no rule reads: nothing derived, nothing said about a missing view" do
    # `outputs_exist_or_not` is a key of the pod, not a system fact.
    unread = put_in(@card, ["steps", "audit", "gate", "rules"], ["outputs_exist_or_not"])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, :review, _} =
                 GateEngine.resolve_next(
                   payload(nil, %{"outputs_exist_or_not" => true}),
                   7,
                   seams(unread)
                 )
      end)

    refute log =~ "StepOutputs"
  end

  test "no view of the delivery bounces the claim, it never lets it through" do
    for none <- [nil, %{"error" => "{:delivery_unavailable, ...}"}] do
      assert {:ok, :rework, _} = GateEngine.resolve_next(payload(none, @lying), 7, seams())
    end
  end

  describe "a failure on the declared outputs is signed with what the gate expected" do
    defmodule SigningForge do
      @moduledoc false
      def post_comment(_repo, n, body, _opts) do
        send(self(), {:gate_fail, n, body})
        {:ok, %{}}
      end

      def count_signed_step_runs(_repo, _n, _opts), do: {:ok, 0}
    end

    # The exploration card's step: one note, `{n}` judged as a glob.
    @note_card %{
      "max_rework_rounds" => 2,
      "steps" => %{
        "audit" => %{
          "role" => "scribe",
          "needs" => [],
          "outputs" => ["explorations/issue-{n}.md"],
          "gate" => %{"type" => "terminal", "rules" => ["outputs_exist AND outputs_non_empty"]}
        }
      }
    }

    defp signed(card, delivered) do
      seams = %{seams(card) | forge_client: SigningForge}
      assert {:ok, :rework, _} = GateEngine.resolve_next(payload(delivered, @lying), 391, seams)
      assert_received {:gate_fail, 391, body}
      body
    end

    test "a note not delivered: the rule and the note, resolved for the ticket, absent" do
      body = signed(@note_card, delivered([["bench/reports/decoupage-entree.md", 900]]))

      assert body =~ "unsatisfied string rule `outputs_exist AND outputs_non_empty`"
      assert body =~ "- `explorations/issue-391.md` : absent"
      # Only what the card declares is named, never what the producer delivered.
      refute body =~ "bench/reports"
      refute body =~ "{n}"
      assert {:ok, outputs} = Fleet.Forge.Protocol.gate_outputs_refusal(body, 391)
      assert outputs =~ "`explorations/issue-391.md` : absent"
      # The budget still counts this run under its unchanged marker, last in the comment.
      assert String.ends_with?(body, Fleet.Forge.Protocol.step_run_marker("scribe", "gate-fail"))
    end

    test "an empty note delivered: vide" do
      body = signed(@note_card, delivered([["explorations/issue-391.md", 0]]))

      assert body =~ "- `explorations/issue-391.md` : vide"
      refute body =~ ": absent"
    end

    test "a failure on another rule names it, and carries no outputs paragraph" do
      card = put_in(@note_card, ["steps", "audit", "gate", "rules"], ["all_tests_pass"])
      body = signed(card, delivered([]))

      assert body =~ "terminal gate: unsatisfied string rule `all_tests_pass`"
      assert Fleet.Forge.Protocol.gate_outputs_refusal(body, 391) == :none
    end
  end
end
