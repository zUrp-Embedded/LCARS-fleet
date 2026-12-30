defmodule Fleet.Workflow.CatalogueGuardsTest do
  @moduledoc """
  Direct checks of the bundled catalogue, a non-judge jury rejection and the verdict floor of a
  card with a jury.
  Fleet.Pilot.ApplicationTest covers additional broken cards through the boot seam.
  """
  use ExUnit.Case, async: false

  alias Fleet.Workflow.CatalogueGuards

  test "the bundled catalogue passes the five guards" do
    assert :ok = CatalogueGuards.validate_card_juries!()
    assert :ok = CatalogueGuards.validate_card_steps!()
    assert :ok = CatalogueGuards.validate_default_card_loads!()
    assert :ok = CatalogueGuards.validate_workshop_card!()
    assert :ok = CatalogueGuards.validate_doc_bound!()
  end

  @tag :tmp_dir
  test "a jury naming a non-judge is refused, and the refusal names the card and the role",
       %{tmp_dir: tmp} do
    File.write!(Path.join(tmp, "odd.yaml"), """
    kind: WorkflowMap
    metadata:
      name: odd
      description: "jury of workers"
    spec:
      jury: [engineer]
      ci: ignore
      max_rework_rounds: 1
      steps:
        build:
          role: scribe
          needs: []
          inputs:
            - ticket.body
    """)

    assert_raise RuntimeError,
                 ~r/odd jury contains "engineer" whose cap-profile is NOT a judge/,
                 fn ->
                   CatalogueGuards.validate_card_juries!(workflow_maps_root: tmp)
                 end
  end

  describe "the verdict floor of a card with a jury" do
    @describetag :tmp_dir

    defp policy_card!(dir, jury, policy) do
      spec =
        %{
          "max_rework_rounds" => 1,
          "jury" => jury,
          "ci" => "ignore",
          "steps" => %{"build" => %{"role" => "engineer", "needs" => []}}
        }
        |> then(&if(policy, do: Map.put(&1, "verdict_policy", policy), else: &1))

      card = %{"kind" => "WorkflowMap", "metadata" => %{"name" => "floored"}, "spec" => spec}
      File.write!(Path.join(dir, "floored.yaml"), Jason.encode!(card))
    end

    defp juries!(dir), do: CatalogueGuards.validate_card_juries!(workflow_maps_root: dir)

    test "the floor is `important`" do
      assert CatalogueGuards.jury_floor() == "important"
    end

    test "a card with a jury at `critical` is refused, naming the card and the floor", %{
      tmp_dir: tmp
    } do
      policy_card!(tmp, ["qualifier"], %{"block_at" => "critical"})

      error = assert_raise RuntimeError, fn -> juries!(tmp) end
      assert error.message =~ ~s(workflow map floored has a jury ["qualifier"])
      assert error.message =~ "declares `block_at: critical`"
      assert error.message =~ "`verdict_policy.block_at` at `important` or stricter"
    end

    test "a card with a jury and no policy is refused, naming the card and the floor", %{
      tmp_dir: tmp
    } do
      policy_card!(tmp, ["qualifier"], nil)

      error = assert_raise RuntimeError, fn -> juries!(tmp) end
      assert error.message =~ "workflow map floored"
      assert error.message =~ "declares no `verdict_policy`"
      assert error.message =~ "at `important` or stricter"
    end

    test "a card with a jury at `important` passes, and so does one at `minor`", %{tmp_dir: tmp} do
      for at <- ["important", "minor"] do
        policy_card!(tmp, ["qualifier"], %{"block_at" => at})
        assert :ok = juries!(tmp), "a jury card at #{at} must pass"
      end
    end

    test "a card without a jury holds no threshold: no policy, or `critical`, passes", %{
      tmp_dir: tmp
    } do
      for policy <- [nil, %{"block_at" => "critical"}] do
        policy_card!(tmp, [], policy)
        assert :ok = juries!(tmp)
      end
    end

    test "the boot's seam refuses it too", %{tmp_dir: tmp} do
      # `step_children!` and `verify_cards_and_roles!` call the Application delegate.
      policy_card!(tmp, ["qualifier"], %{"block_at" => "critical"})

      assert_raise RuntimeError, ~r/workflow map floored has a jury/, fn ->
        Fleet.Pilot.Application.validate_card_juries!(workflow_maps_root: tmp)
      end
    end
  end

  describe "a gate's rules on a role that is never judged on them" do
    @describetag :tmp_dir

    defp step_card!(dir, step) do
      card = %{
        "kind" => "WorkflowMap",
        "metadata" => %{"name" => "gated"},
        "spec" => %{
          "max_rework_rounds" => 1,
          "jury" => [],
          "ci" => "ignore",
          "steps" => %{"s" => step}
        }
      }

      File.write!(Path.join(dir, "gated.yaml"), Jason.encode!(card))
    end

    @bound %{"gate" => %{"type" => "terminal", "rules" => ["diff_within_bound"]}}

    test "a judge role is refused, and the refusal names the card, the step and the role", %{
      tmp_dir: tmp
    } do
      step_card!(tmp, Map.put(@bound, "role", "scoper"))

      error =
        assert_raise RuntimeError, fn ->
          CatalogueGuards.validate_card_steps!(workflow_maps_root: tmp)
        end

      assert error.message =~ ~s(workflow map gated step "s" gates on ["diff_within_bound"])
      assert error.message =~ ~s(its role "scoper" runs as a judge)
    end

    test "a role that delivers no commit is refused, even run as a worker", %{tmp_dir: tmp} do
      step_card!(tmp, Map.merge(@bound, %{"role" => "scoper", "brief_kind" => "worker"}))

      error =
        assert_raise RuntimeError, fn ->
          CatalogueGuards.validate_card_steps!(workflow_maps_root: tmp)
        end

      assert error.message =~ ~s(its role "scoper" is no producer)
      assert error.message =~ "deliverable_mode="
    end

    test "a producer role passes, and so does a judge whose gate has no rules", %{tmp_dir: tmp} do
      for step <- [
            Map.put(@bound, "role", "engineer"),
            %{"role" => "scoper", "gate" => %{"type" => "terminal"}},
            %{"role" => "scoper", "gate" => %{"type" => "soft", "rules" => ["diff_within_bound"]}}
          ] do
        step_card!(tmp, step)
        assert :ok = CatalogueGuards.validate_card_steps!(workflow_maps_root: tmp)
      end
    end
  end
end
