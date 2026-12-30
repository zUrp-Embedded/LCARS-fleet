defmodule Fleet.Pilot.RouteGuardReviewTest do
  @moduledoc """
  The route guard in review: a ticket whose `wfmap/` was posted by hand is judged by the jury,
  the rework budget and the verdict policy of its default card — never promoted without judges by
  the hand-posted card, its PR kept.
  """
  use ExUnit.Case, async: false

  alias Fleet.Pilot.RouteForge
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Ctx
  alias Fleet.Pilot.StubTaskQueue
  alias Fleet.Workflow.Loader

  @n 42
  @pr 6
  @head "lcars/issue-42-engineer"
  @repo "fleet/p"

  # No project declaration under this root: the project's card is the catalogue's default.
  @void Path.join(System.tmp_dir!(), "lcars-void-projects")

  @canon Application.app_dir(:lcars_fleet, "priv/catalogue/workflow/workflow_maps")

  # The default cards, named literally: no declaration under `@void`, so the project's card is the
  # catalogue's `default_card`; a `destination/workshop` ticket's is the catalogue's workshop card.
  @pipeline_default "brief-gate"
  @workshop_card "workshop-direct"

  defp ctx(loader, forge_opts \\ []) do
    %Ctx{
      forge: RouteForge,
      loader: nil,
      workflow_map_loader: loader,
      spawner: nil,
      task_queue: StubTaskQueue,
      resolver: fn _, _ -> {:ok, nil} end,
      repo: @repo,
      forge_opts: forge_opts,
      wake_recovery: fn _, f, _ -> f.() end,
      opts: [code_root: @void, pr_base_branch: "main"]
    }
  end

  defp canon_loader, do: fn name, _opts -> Loader.load!(name, workflow_maps_root: @canon) end

  # The fleet routed the ticket on its default card and opened the PR; a human then swapped the
  # card for one without judges (`workshop-direct`: `jury: []`).
  defp hand_swapped do
    RouteForge.seed_by_system(@n, [
      "wfmap/#{@pipeline_default}",
      "stage/brief-review",
      "stage/review"
    ])

    RouteForge.by_hand(@n, "wfmap/workshop-direct")
  end

  describe "a wfmap/ posted by hand is not followed in review (criterion 4)" do
    test "no observed jury: the default card's jury is adopted — no promotion, the PR kept" do
      hand_swapped()
      jury = Loader.load!(@pipeline_default, workflow_maps_root: @canon)["jury"]
      assert jury != []

      assert {:ok, {:adopted, @pr, ^jury}} =
               ReviewLifecycle.dispatch_by_verdicts([], %{}, %{}, @pr, @head, ctx(canon_loader()))

      assert_received {:requested_review, @pr, ^jury}
      refute_received {:merged, _}

      # The route is rewritten once, onto the default card at the review stage, and said.
      assert RouteForge.labels(@n) == ["wfmap/#{@pipeline_default}", "stage/review"]
      assert [comment] = RouteForge.comments(@n)
      assert comment =~ "`wfmap/workshop-direct` n'a pas été posé par la fleet"
    end

    test "the rework budget is the default card's" do
      hand_swapped()

      loader = fn
        "workshop-direct", _ -> %{"max_rework_rounds" => 9, "jury" => [], "steps" => %{}}
        _default, _ -> %{"max_rework_rounds" => 3, "jury" => ["qualifier"], "steps" => %{}}
      end

      assert {:ok, 3} = Ctx.rework_budget(ctx(loader), @n)
    end

    test "the verdict policy is the default card's" do
      hand_swapped()
      expected = Loader.load!(@pipeline_default, workflow_maps_root: @canon)["verdict_policy"]
      assert is_map(expected)

      assert Fleet.Project.Roles.verdict_policy_for(RouteForge, @repo, @n,
               forge_opts: [],
               code_root: @void
             ) == expected
    end
  end

  describe "on a destination/workshop ticket, the review falls back on the workshop card" do
    # The fleet routed the workshop ticket on the workshop card; a human swapped in the project's
    # card, which carries a jury.
    defp workshop_swapped do
      RouteForge.seed_by_system(@n, [
        "destination/workshop",
        "wfmap/#{@workshop_card}",
        "stage/brief-review",
        "stage/review"
      ])

      RouteForge.by_hand(@n, "wfmap/#{@pipeline_default}")
    end

    test "the jury is the workshop card's, and the route is rewritten onto it" do
      workshop_swapped()

      assert ReviewLifecycle.issue_card_jury_of(@head, ctx(canon_loader())) == []

      assert RouteForge.labels(@n) == [
               "destination/workshop",
               "wfmap/#{@workshop_card}",
               "stage/review"
             ]

      assert [comment] = RouteForge.comments(@n)
      assert comment =~ "`wfmap/#{@pipeline_default}` n'a pas été posé par la fleet"
      assert comment =~ "sa carte par défaut, `#{@workshop_card}`"
    end

    test "the rework budget is the workshop card's" do
      workshop_swapped()

      loader = fn
        @workshop_card, _ -> %{"max_rework_rounds" => 4, "jury" => [], "steps" => %{}}
        _other, _ -> %{"max_rework_rounds" => 3, "jury" => ["qualifier"], "steps" => %{}}
      end

      assert {:ok, 4} = Ctx.rework_budget(ctx(loader), @n)
    end
  end

  describe "an unreadable forge in review reads the default card (criterion 9, review)" do
    test "jury, budget and policy of the default card; the labels are not touched" do
      RouteForge.seed_by_system(@n, ["wfmap/workshop-direct", "stage/review"])
      down = [_test_timeline: {:error, :timeout}]
      jury = Loader.load!(@pipeline_default, workflow_maps_root: @canon)["jury"]

      assert ReviewLifecycle.issue_card_jury_of(@head, ctx(canon_loader(), down)) == jury

      assert Fleet.Project.Roles.verdict_policy_for(RouteForge, @repo, @n,
               forge_opts: down,
               code_root: @void
             ) == Loader.load!(@pipeline_default, workflow_maps_root: @canon)["verdict_policy"]

      assert RouteForge.labels(@n) == ["wfmap/workshop-direct", "stage/review"]
      assert RouteForge.comments(@n) == []
    end

    test "a role is not dispatched on an unverified route: it waits" do
      RouteForge.seed_by_system(@n, ["wfmap/workshop-direct", "stage/review"])

      c = %{
        ctx(canon_loader(), _test_timeline: {:error, :timeout})
        | loader: Fleet.Pilot.DispatcherBench.StubLoader
      }

      assert {:skipped, {:route_unverified, :timeout}} =
               ReviewLifecycle.RoleDispatch.dispatch(:judge, @pr, @head, "qualifier", c)
    end
  end

  describe "a route the fleet wrote is followed in review (criterion 1)" do
    test "the engraved card's jury, nothing rewritten" do
      RouteForge.seed_by_system(@n, ["wfmap/workshop-direct", "stage/review"])

      assert ReviewLifecycle.issue_card_jury_of(@head, ctx(canon_loader())) == []
      assert RouteForge.comments(@n) == []
    end
  end
end
