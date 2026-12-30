defmodule Fleet.Pilot.StepDispatcher.ReviewLifecycle.ReworkBudgetDispatchTest do
  @moduledoc """
  Exercises producer rework, the card's round budget and the separate publish-failure brake
  through dispatch_review. Error cases here inject unreadable counters, not a missing card budget.
  """
  # Serial: DispatcherBench uses shared role-token files; parallel safety is not established here.
  use ExUnit.Case, async: false

  alias Fleet.Forge.Protocol
  alias Fleet.Pilot.StepDispatcher

  import Fleet.Pilot.DispatcherBench

  describe "dispatch_review/2 — the rework budget and the publish brake" do
    test "②.1d: one judge requested changes (the others approve) -> re-spawns the PRODUCER" do
      pr =
        pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}, %{"login" => "Reviewer"}]})

      opts =
        dispatch_opts(
          forge_opts: [
            _test_verdicts: %{"qualifier" => :approved, "reviewer" => :changes_requested},
            _test_route: {:ok, {"poc", "build"}},
            _test_feedback: [
              %{"login" => "reviewer", "body" => "le timing des points/traits est faux"}
            ]
          ]
        )

      # The feature branch identifies the producer; the PR carries the dispatch lock.
      assert {:ok, {:spawned, "lordzurp-lcars-test-engineer", "engineer"}} =
               StepDispatcher.dispatch_review(pr, opts)

      assert_received {:spawned, "issue-42", spawn_opts}
      assert spawn_opts[:brief] =~ "REWORK"

      # Include the refusing review's body and author so the producer has actionable feedback.
      assert spawn_opts[:brief] =~ "le timing des points/traits est faux"
      assert spawn_opts[:brief] =~ "reviewer"

      # The rework brief asks for a response summary on the PR.
      assert spawn_opts[:brief] =~ "summary"
      assert_received {:enqueued, "lordzurp-lcars-test-engineer", attrs}
      assert attrs.role == "engineer"
    end

    test "MA-06: rework UNDER budget (rounds <= max) -> producer re-spawn (no escalation)" do
      pr = pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}]})

      opts =
        dispatch_opts(
          forge_opts: [
            _test_verdicts: %{"qualifier" => :changes_requested},
            _test_rework_rounds: {:ok, 2},
            _test_route: {:ok, {"poc", "build"}}
          ]
        )

      assert {:ok, {:spawned, "lordzurp-lcars-test-engineer", "engineer"}} =
               StepDispatcher.dispatch_review(pr, opts)
    end

    test "frein-publish P2: publish streak > budget -> PUBLISH-BRAKE escalation, no re-spawn (the verdict counter is frozen)" do
      # Failed publication yields no new verdict, so the verdict counter can stay below budget
      # while the separate publish streak exhausts it.
      pr = pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}]})

      opts =
        dispatch_opts(
          forge_opts: [
            _test_verdicts: %{"qualifier" => :changes_requested},
            _test_route: {:ok, {"g", "build"}},
            # Verdicts remain within budget while publication failures exceed it.
            _test_rework_rounds: {:ok, 1},
            _test_publish_fails: {:ok, 3}
          ]
        )

      assert {:skipped, {:publish_brake_escalated, 6}} = StepDispatcher.dispatch_review(pr, opts)
      refute_received {:spawned, _, _}
    end

    test "frein-publish P2: streak AT budget -> rework proceeds (the brake bounds, it does not preempt)" do
      pr = pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}]})

      opts =
        dispatch_opts(
          forge_opts: [
            _test_verdicts: %{"qualifier" => :changes_requested},
            _test_route: {:ok, {"g", "build"}},
            _test_rework_rounds: {:ok, 1},
            _test_publish_fails: {:ok, 2}
          ]
        )

      assert {:ok, {:spawned, "lordzurp-lcars-test-engineer", "engineer"}} =
               StepDispatcher.dispatch_review(pr, opts)
    end

    test "frein-publish P2: unreadable publish counter -> escalation, never a blind loop" do
      pr = pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}]})

      opts =
        dispatch_opts(
          forge_opts: [
            _test_verdicts: %{"qualifier" => :changes_requested},
            _test_route: {:ok, {"g", "build"}},
            _test_rework_rounds: {:ok, 1},
            _test_publish_fails: {:error, {:http, 500, "boom"}}
          ]
        )

      assert {:skipped, {:rework_exhausted_escalated, 6}} =
               StepDispatcher.dispatch_review(pr, opts)

      refute_received {:spawned, _, _}
    end

    test "MA-06: N PR rework rounds (rounds > budget) -> ARCH ESCALATION (bounded, no infinite churn)" do
      # Review remediation does not use the workflow rebound brake; the forge counter bounds it.
      # This test observes the skip and absence of spawn, not the awaits-arch label.
      pr = pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}]})

      opts =
        dispatch_opts(
          forge_opts: [
            _test_verdicts: %{"qualifier" => :changes_requested},
            # Readable budget 2 distinguishes exhaustion at 3 from a budget-read error.
            _test_route: {:ok, {"g", "build"}},
            _test_rework_rounds: {:ok, 3}
          ]
        )

      assert {:skipped, {:rework_exhausted_escalated, 6}} =
               StepDispatcher.dispatch_review(pr, opts)

      refute_received {:spawned, _, _}
    end

    test "MA-06: unreadable budget (forge {:error}) -> escalation (no blind re-spawn)" do
      pr = pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}]})

      opts =
        dispatch_opts(
          forge_opts: [
            _test_verdicts: %{"qualifier" => :changes_requested},
            # The route/budget is readable; only the counter fails.
            _test_route: {:ok, {"g", "build"}},
            _test_rework_rounds: {:error, {:http, 500, "boom"}}
          ]
        )

      assert {:skipped, {:rework_exhausted_escalated, 6}} =
               StepDispatcher.dispatch_review(pr, opts)

      refute_received {:spawned, _, _}
    end

    test "map-level PR budget HONORED: max_rework_rounds:5 bounces at 4 rounds (the default 2 would escalate)" do
      # A nondefault budget distinguishes card data from a hardcoded limit.
      pr = pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}]})

      opts =
        dispatch_opts(
          forge_opts: [
            _test_verdicts: %{"qualifier" => :changes_requested},
            _test_route: {:ok, {"budget5", "build"}},
            _test_rework_rounds: {:ok, 4}
          ],
          workflow_map_loader: fn "budget5" ->
            %{
              "steps" => %{"build" => %{"role" => "engineer", "needs" => []}},
              "max_rework_rounds" => 5
            }
          end
        )

      assert {:ok, {:spawned, "lordzurp-lcars-test-engineer", "engineer"}} =
               StepDispatcher.dispatch_review(pr, opts)
    end
  end

  # The thread of issue 42 as the forge lists it, served over HTTP to the real client (the bench's
  # `_test_publish_forge`), the system account `lcars-bot`. Budget 2 (card "g"): six refusals on
  # one base exhaust it.
  defmodule ThreadPlug do
    @moduledoc false
    @behaviour Plug

    @impl Plug
    def init(thread), do: thread

    @impl Plug
    def call(conn, thread) do
      conn
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.send_resp(200, JSON.encode!(thread))
    end
  end

  defp thread_forge(thread),
    do: [
      base_url: "http://bench.test",
      token: "bench-token",
      forge_bot_login: "lcars-bot",
      req_options: [plug: {ThreadPlug, thread}]
    ]

  defp refused(base),
    do: %{
      "user" => %{"login" => "lcars-bot"},
      "body" => "⚠ Publication du livrable REFUSÉE.\n\n" <> Protocol.publish_fail_marker(42, base)
    }

  defp published(sha),
    do: %{
      "user" => %{"login" => "lcars-bot"},
      "body" => "✓ Livrable publié.\n\n" <> Protocol.publish_ok_marker(42, sha)
    }

  @base "daac6f93932a0000000000000000000000000000"
  @head "c7a13694f0000000000000000000000000000000"

  defp six_refusals, do: List.duplicate(refused(@base), 6)

  defp review_red(thread) do
    dispatch_opts(
      forge_opts: [
        _test_verdicts: %{"qualifier" => :changes_requested},
        _test_route: {:ok, {"g", "build"}},
        _test_rework_rounds: {:ok, 1},
        _test_publish_forge: thread_forge(thread)
      ]
    )
  end

  defp ci_red(thread) do
    dispatch_opts(
      forge_opts: [
        _test_verdicts: %{"qualifier" => :approved, "reviewer" => :approved},
        _test_merge_result: {:error, {:http, 405, "policy"}},
        _test_pull: %{
          "number" => 6,
          "state" => "open",
          "draft" => false,
          "mergeable" => true,
          "head" => %{"sha" => "abcdef0123456789abcdef0123456789abcdef01"}
        },
        _test_rerequested: [],
        _test_route: {:ok, {"g", "build"}},
        _test_ci: :failure,
        _test_ci_reworks: {:ok, 0},
        _test_publish_forge: thread_forge(thread)
      ]
    )
  end

  defp ci_pr, do: pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}], "number" => 6})

  describe "a publication that succeeded closes the publish-failure series (#514)" do
    test "six refusals, then a publication: a review red reworks, no publish-brake escalation" do
      pr = pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}]})
      opts = review_red(six_refusals() ++ [published(@head)])

      assert {:ok, {:spawned, "lordzurp-lcars-test-engineer", "engineer"}} =
               StepDispatcher.dispatch_review(pr, opts)
    end

    test "six refusals, then a publication: a CI red reworks, no publish-brake escalation" do
      opts = ci_red(six_refusals() ++ [published(@head)])

      assert {:ok, _} = StepDispatcher.dispatch_review(ci_pr(), opts)

      assert_received {:spawned, _issue, _opts}
      assert_received {:ci_rework_marked, 42}
    end

    test "six refusals and no publication after them: the brake escalates as before" do
      pr = pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}]})

      assert {:skipped, {:publish_brake_escalated, 6}} =
               StepDispatcher.dispatch_review(pr, review_red(six_refusals()))

      refute_received {:spawned, _, _}

      assert {:skipped, {:publish_brake_escalated, 6}} =
               StepDispatcher.dispatch_review(ci_pr(), ci_red(six_refusals()))

      refute_received {:spawned, _, _}
    end

    test "refusals after the last publication count, and beyond the budget they escalate" do
      pr = pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}]})
      thread = six_refusals() ++ [published(@head)] ++ List.duplicate(refused(@head), 3)

      assert {:skipped, {:publish_brake_escalated, 6}} =
               StepDispatcher.dispatch_review(pr, review_red(thread))

      refute_received {:spawned, _, _}
    end

    test "a publish-ok marker another account posted does not close the series" do
      pr = pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}]})
      forged = put_in(published(@head), ["user", "login"], "someone")

      assert {:skipped, {:publish_brake_escalated, 6}} =
               StepDispatcher.dispatch_review(pr, review_red(six_refusals() ++ [forged]))
    end
  end
end
