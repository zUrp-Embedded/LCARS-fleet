defmodule Fleet.Workflow.ContractFloorTest do
  use ExUnit.Case, async: true

  alias Fleet.Workflow.ContractFloor
  alias Fleet.Workflow.GateDecision

  test "every judge kind is told the effect of every decision, and of an unreadable envelope" do
    for kind <- ContractFloor.judge_kinds() do
      floor = ContractFloor.judge(kind)

      for decision <- GateDecision.decisions(), do: assert(floor =~ "| `#{decision}` |")
      assert floor =~ "| enveloppe illisible |"
    end
  end

  @escalations ~w(escalate_user halt_wait_input abandon)

  test "a juror's redirect requests changes; its three escalations go to the architect" do
    effects = Map.new(ContractFloor.effects(:juror))

    assert effects["continue"] == :approve
    assert effects["redirect"] == :request_changes
    for d <- @escalations, do: assert(effects[d] == :escalated, d)
    assert effects[:invalid] == :unjudged
    assert Enum.sort(Map.keys(effects) -- [:invalid]) == Enum.sort(GateDecision.decisions())
  end

  test "the juror's table says an escalation posts no review and does not relaunch the producer" do
    floor = ContractFloor.judge(:juror)

    for d <- @escalations do
      [row] = Regex.run(~r/^\| `#{d}` \|.*$/m, floor)

      assert row =~ "aucune review n'est posée", row
      assert row =~ "remis à l'architecte, qui arbitre", row
      assert row =~ "le producteur n'est pas relancé", row
      refute row =~ "changements sont demandés", row
    end

    assert floor =~ "| `continue` | ton approbation est posée sur la PR |"

    assert floor =~
             "| `redirect` | des changements sont demandés sur la PR : le producteur reprend son " <>
               "travail avec ta revue pour consigne |"

    assert floor =~
             "| enveloppe illisible | rien n'est jugé : le ticket est remis à l'architecte, et le " <>
               "juge peut être relancé |"
  end

  test "INVERSE TWIN — the brief judge's and the step judge's tables are untouched by the juror's" do
    assert ContractFloor.effects(:brief_judge) == [
             {"continue", :advance},
             {"abandon", :closed},
             {"redirect", :rewrite},
             {"escalate_user", :frozen},
             {"halt_wait_input", :frozen},
             {:invalid, :unjudged}
           ]

    assert ContractFloor.effects(:step_judge) == [
             {"continue", :advance},
             {"abandon", :closed},
             {"redirect", :frozen},
             {"escalate_user", :frozen},
             {"halt_wait_input", :frozen},
             {:invalid, :unjudged}
           ]

    for kind <- [:brief_judge, :step_judge],
        do: refute(ContractFloor.judge(kind) =~ "aucune review n'est posée")
  end

  test "only the brief judge's redirect is a rewrite; a step judge's freezes" do
    assert Map.new(ContractFloor.effects(:brief_judge))["redirect"] == :rewrite
    assert Map.new(ContractFloor.effects(:step_judge))["redirect"] == :frozen
  end

  test "a juror is told its findings are weighed; a step judge that none of its details are read" do
    assert ContractFloor.judge(:juror) =~ "`block_at`"
    assert ContractFloor.judge(:step_judge) =~ "aucune clé de `details` n'est lue"
    refute ContractFloor.judge(:step_judge) =~ "`block_at`"
  end

  test "the producer floor names what a delivery may not carry, and the pending refusal" do
    floor = ContractFloor.producer(:build, "retire `.lcars.json` de ta livraison")

    assert floor =~ "`.claude`"
    assert floor =~ "`CLAUDE.local.md`"
    assert floor =~ "`#{Fleet.Layout.project_declaration_file()}`"
    assert floor =~ "Ta livraison précédente a été refusée"
    assert floor =~ "retire `.lcars.json` de ta livraison"
  end

  test "INVERSE TWIN — no pending refusal, no refusal section" do
    refute ContractFloor.producer(:rework) =~ "a été refusée"
  end

  test "a rework floor answers a review point by point only when the motive is a review" do
    assert ContractFloor.producer(:rework) == ContractFloor.producer({:rework, :review})
    assert ContractFloor.producer(:rework) =~ "chaque point de la revue"

    for motive <- [:conflict, :exception, :architect, :ci, :unknown] do
      floor = ContractFloor.producer({:rework, motive})
      refute floor =~ "chaque point de la revue", "#{motive}"
      assert floor =~ "met la PR à jour", "#{motive}"
    end
  end
end
