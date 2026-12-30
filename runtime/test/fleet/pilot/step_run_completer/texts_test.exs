defmodule Fleet.Pilot.StepRunCompleter.TextsTest do
  use ExUnit.Case, async: true

  alias Fleet.Pilot.StepRunCompleter.Texts

  # Keep the issue open for explicit sealing; a judge's favorable opinion is not acceptance.
  test "pr_body/2,3 names the role and the brick, links the note when asked, never `Closes #N`" do
    body = Texts.pr_body(42, "engineer")
    assert body =~ "#42"
    assert body =~ "**engineer**"
    refute body =~ "Closes #"
    refute body =~ "Note du producteur"

    assert Texts.pr_body(42, "engineer", true) =~ "Note du producteur **engineer**"
    # bench 2004 read « Note de l'dev »: the wording must hold for any role name
    assert Texts.pr_body(42, "dev", true) =~ "Note du producteur **dev**"
  end

  test "pr_body/2,3 opens on the lead that links the PR to its ticket once its branch is deleted" do
    for note? <- [false, true] do
      body = Texts.pr_body(42, "engineer", note?)
      assert {:ok, {42, "engineer"}} = Fleet.Forge.Protocol.parse_deliverable_pr_lead(body)
    end
  end

  test "review_body/2: approve is an OPINION, request_changes asks for a re-push, else pending" do
    assert Texts.review_body("reviewer", :approve) =~ "AVIS FAVORABLE"
    assert Texts.review_body("reviewer", :approve) =~ "ne vaut pas acceptation"
    assert Texts.review_body("reviewer", :request_changes) =~ "CHANGEMENTS DEMANDÉS"
    assert Texts.review_body("reviewer", :comment) =~ "non concluant"
  end

  test "step_run_comment/2 names the role and the source sha" do
    assert Texts.step_run_comment("engineer", "cafe1234") =~ "**engineer**"
    assert Texts.step_run_comment("engineer", "cafe1234") =~ "`cafe1234`"
  end
end
