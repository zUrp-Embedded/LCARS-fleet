defmodule Fleet.Pilot.ReviewEngravedJuryTest do
  @moduledoc """
  The jury `StepDispatcher.dispatch_review/2` keeps when it reads a PR's review state (F-C061) is
  the jury of the card engraved on the PR's ticket, else the project's: the same jury the adoption
  of a judge-less PR reads (`ReviewLifecycle.issue_card_jury_of/2`).

  The bench's project (`lordzurp/lcars-test`, no declaration) has the default card's jury,
  `qualifier` and `reviewer`. The test cards are served by the workflow-map loader; none of them
  sets `:reviewer_roles`, which would hide the engraved card behind the project's jury.
  """
  use ExUnit.Case, async: false

  import Fleet.Pilot.DispatcherBench

  alias Fleet.Pilot.RouteForge
  alias Fleet.Pilot.StepDispatcher
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle

  @head "lcars/issue-42-engineer"

  # A jury wider than the project's: `consultant` is a judge the project card has not.
  @wide %{
    "steps" => %{"build" => %{"role" => "engineer", "needs" => []}},
    "jury" => ["qualifier", "reviewer", "consultant"],
    "max_rework_rounds" => 2,
    "ci" => "ignore"
  }

  # A card whose jury the project card has not at all.
  @other %{@wide | "jury" => ["consultant"]}

  # Every other name (the project's default card among them) reads a card without a jury key, so
  # its jury is the project's.
  @generic %{
    "steps" => %{"build" => %{"role" => "engineer", "needs" => []}},
    "max_rework_rounds" => 2,
    "ci" => "ignore"
  }

  defp loader do
    fn
      "wide" -> @wide
      "other" -> @other
      _name -> @generic
    end
  end

  defp opts(forge_opts, extra \\ []) do
    dispatch_opts(
      Keyword.merge(
        [
          forge_opts: [_test_issue_body: "implémente le décodeur morse"] ++ forge_opts,
          workflow_map_loader: loader()
        ],
        extra
      )
    )
  end

  defp review(forge_opts, extra \\ []) do
    pr = pr(%{"requested_reviewers" => []})
    o = opts(forge_opts, extra)

    ExUnit.CaptureLog.with_log(fn -> StepDispatcher.dispatch_review(pr, o) end)
  end

  defp foreign_logged?(log, role), do: log =~ "F-C061" and log =~ inspect([role])

  describe "the engraved card's jury is the PR's (criteria 1, 2)" do
    test "a wider jury: its extra judge is kept, and its missing verdict holds the merge" do
      {outcome, log} =
        review(
          _test_route: {:ok, {"wide", "review"}},
          _test_reviewers: ["qualifier", "reviewer", "consultant"],
          _test_verdicts: %{"qualifier" => :approved, "reviewer" => :approved}
        )

      assert {:ok, {:spawned, "lordzurp-lcars-test-pr-6-consultant", "consultant"}} = outcome
      refute log =~ "F-C061"
      refute_received {:merged, _}
    end

    test "a wider jury: the extra judge's approval is counted with the others" do
      {outcome, log} =
        review(
          _test_route: {:ok, {"wide", "review"}},
          _test_reviewers: ["qualifier", "reviewer", "consultant"],
          _test_verdicts: %{
            "qualifier" => :approved,
            "reviewer" => :approved,
            "consultant" => :approved
          }
        )

      assert {:ok, {:merged, 6}} = outcome
      refute log =~ "F-C061"
    end

    test "a different jury: the engraved card's judges are kept, the project's are foreign" do
      {outcome, log} =
        review(
          _test_route: {:ok, {"other", "review"}},
          _test_reviewers: ["consultant", "qualifier"],
          _test_verdicts: %{"consultant" => :approved}
        )

      # `qualifier` is the project's judge, not this card's: its pending request holds nothing.
      assert {:ok, {:merged, 6}} = outcome
      assert foreign_logged?(log, "qualifier")
      refute_received {:spawned, _, _}
    end
  end

  describe "a reviewer of no card stays foreign (criterion 3)" do
    test "under the engraved card" do
      {outcome, log} =
        review(
          _test_route: {:ok, {"wide", "review"}},
          _test_reviewers: ["qualifier", "reviewer", "lordzurp"],
          _test_verdicts: %{
            "qualifier" => :approved,
            "reviewer" => :approved,
            "lordzurp" => :changes_requested
          }
        )

      assert {:ok, {:merged, 6}} = outcome
      assert foreign_logged?(log, "lordzurp")
    end

    test "under the project's card, when the engraved one does not load" do
      {outcome, log} =
        review(
          [
            _test_route: {:ok, {"broken", "review"}},
            _test_reviewers: ["qualifier", "reviewer", "lordzurp"],
            _test_verdicts: %{
              "qualifier" => :approved,
              "reviewer" => :approved,
              "lordzurp" => :changes_requested
            }
          ],
          workflow_map_loader: fn
            "broken" -> raise File.Error, reason: :enoent, action: "read file", path: "broken"
            _name -> @generic
          end,
          card_names: fn _repo -> ["broken"] end
        )

      assert {:ok, {:merged, 6}} = outcome
      assert foreign_logged?(log, "lordzurp")
    end
  end

  describe "the project's jury stands in for an engraved card it cannot follow (criterion 4)" do
    @consultant_pending [
      _test_reviewers: ["qualifier", "reviewer", "consultant"],
      _test_verdicts: %{"qualifier" => :approved, "reviewer" => :approved}
    ]

    test "no route" do
      {outcome, log} = review([_test_route: :none] ++ @consultant_pending)

      assert {:ok, {:merged, 6}} = outcome
      assert foreign_logged?(log, "consultant")
    end

    test "an engraved card that does not load" do
      {outcome, log} =
        review(
          [_test_route: {:ok, {"broken", "review"}}] ++ @consultant_pending,
          workflow_map_loader: fn
            "broken" -> raise File.Error, reason: :enoent, action: "read file", path: "broken"
            _name -> @generic
          end,
          card_names: fn _repo -> ["broken"] end
        )

      assert {:ok, {:merged, 6}} = outcome
      assert foreign_logged?(log, "consultant")
    end

    test "a wfmap/ posted by hand is not followed: the default card's jury is read" do
      RouteForge.seed_by_system(42, ["wfmap/g", "stage/review"])
      RouteForge.by_hand(42, "wfmap/wide")

      {outcome, log} = review(@consultant_pending, forge_client: RouteForge)

      assert {:ok, {:merged, 6}} = outcome
      assert foreign_logged?(log, "consultant")
    end
  end

  describe "one jury per ticket (criterion 5)" do
    test "the filter keeps exactly the jury the adoption reads" do
      route = {:ok, {"wide", "review"}}
      o = opts(_test_route: route)

      ctx = %ReviewLifecycle.Ctx{
        forge: o[:forge_client],
        loader: o[:loader],
        workflow_map_loader: o[:workflow_map_loader],
        spawner: o[:spawner],
        task_queue: o[:task_queue],
        resolver: o[:project_resolver],
        repo: o[:repo],
        forge_opts: o[:forge_opts],
        wake_recovery: &Fleet.Pilot.WakeRecovery.wake/3,
        opts: o
      }

      assert ReviewLifecycle.issue_card_jury_of(@head, ctx) == @wide["jury"]

      # Every judge of that jury is kept by the filter, none is logged foreign.
      {outcome, log} =
        review(
          _test_route: route,
          _test_reviewers: @wide["jury"],
          _test_verdicts: Map.new(@wide["jury"], &{&1, :approved})
        )

      assert {:ok, {:merged, 6}} = outcome
      refute log =~ "F-C061"
    end
  end
end
