defmodule Fleet.Pilot.StepDispatcher.ReviewLifecycle.CiRedStepsTest do
  @moduledoc """
  Pre-jury CI red, through dispatch_review/2: re-run the failed jobs of the PR's own run once, then
  rework the producer, then — the head handed back unchanged and still red — escalate.

  Beta, cyclops#177 (2026-10-18): a flaky job failed the PR's run, the producer reworked and could
  only hand back the same head, and every later poll skipped in silence for a day.
  """
  # Shared fixtures use a global role-token directory; keep access serialized.
  use ExUnit.Case, async: false

  alias Fleet.Pilot.StepDispatcher

  import Fleet.Pilot.DispatcherBench

  alias Fleet.Pilot.DispatcherBench.StubSpawnerAlive

  @sha "abcdef0123456789abcdef0123456789abcdef01"

  defp red_opts(extra_forge, extra \\ []) do
    me = self()

    dispatch_opts(
      Keyword.merge(
        [
          workflow_map_loader: fn _name ->
            %{
              "steps" => %{"build" => %{"role" => "engineer", "needs" => []}},
              "max_rework_rounds" => 2,
              "ci" => "required"
            }
          end,
          runs_for_sha_fun: fn _repo, sha, _f, _o ->
            send(me, {:runs_read, sha})

            {:ok,
             [
               %{
                 "id" => 2093,
                 "event" => "pull_request",
                 "status" => "completed",
                 "conclusion" => "failure"
               },
               %{
                 "id" => 2099,
                 "event" => "workflow_dispatch",
                 "status" => "completed",
                 "conclusion" => "success"
               }
             ]}
          end,
          # The failed job's log carries no infrastructure signature: an ordinary red
          # (`Remediation.CiInfra`, tested in ci_red_infra_test.exs).
          run_jobs_fun: fn _repo, _run, _o ->
            {:ok, [%{"id" => 7001, "name" => "gate", "conclusion" => "failure"}]}
          end,
          job_logs_fun: fn _repo, 7001, _o -> {:ok, "1 test, 1 failure\nmix test failed"} end,
          rerun_fun: fn repo, id, scope, _o ->
            send(me, {:rerun, repo, id, scope})
            {:ok, :rerun}
          end,
          forge_opts:
            Keyword.merge(
              [
                _test_route: {:ok, {"g", "build"}},
                _test_ci: :failure,
                _test_pull: %{
                  "number" => 6,
                  "state" => "open",
                  "draft" => false,
                  "mergeable" => true,
                  "head" => %{"sha" => @sha},
                  "updated_at" => DateTime.utc_now() |> DateTime.to_iso8601()
                }
              ],
              extra_forge
            )
        ],
        extra
      )
    )
  end

  defp review(opts), do: StepDispatcher.dispatch_review(pr(%{"number" => 6}), opts)

  defp comment(body), do: {:ok, [%{"body" => body}]}

  test "first red on a head: the failed jobs of its pull_request run are re-run, once — nobody reworks" do
    assert {:ok, {:ci_rerun, 6, [2093]}} = review(red_opts([]))

    assert_received {:runs_read, @sha}
    assert_received {:rerun, "lordzurp/lcars-test", 2093, :failed}
    # the ci_trial run (workflow_dispatch) posts no PR status: re-running it would clear nothing
    refute_received {:rerun, _, 2099, _}
    assert_received {:ci_rerun_marked, 6, body}
    assert body =~ "[ci-rerun:pr-6:abcdef01]"
    refute_received {:spawned, _issue, _opts}
    refute_received {:ci_red_marked, 6, _}
  end

  test "red again after the re-run: the producer reworks, and the ci-red marker is posted after the dispatch" do
    assert {:ok, _} =
             review(red_opts(_test_comments: comment("relancé [ci-rerun:pr-6:abcdef01]")))

    refute_received {:rerun, _, _, _}
    assert_received {:spawned, _issue, _opts}
    assert_received {:ci_red_marked, 6, body}
    assert body =~ "[ci-red:pr-6:abcdef01]"
  end

  test "the head came back unchanged and still red: escalated to the architect, not skipped in silence" do
    comments =
      {:ok,
       [
         %{"body" => "[ci-rerun:pr-6:abcdef01]"},
         %{"body" => "**CI** — CI ROUGE sur abcdef01 [ci-red:pr-6:abcdef01]"}
       ]}

    assert {:skipped, {:merge_blocked_escalated, 6}} = review(red_opts(_test_comments: comments))

    assert_received {:merge_blocked_escalation, _n, body}
    assert body =~ "SANS la changer"
    refute_received {:spawned, _issue, _opts}
    refute_received {:rerun, _, _, _}
  end

  test "nothing re-runnable (only a ci_trial run failed): straight to the producer's rework" do
    runs = fn _repo, _sha, _f, _o ->
      {:ok, [%{"id" => 2092, "event" => "workflow_dispatch", "conclusion" => "failure"}]}
    end

    assert {:ok, _} = review(red_opts([], runs_for_sha_fun: runs))

    refute_received {:rerun, _, _, _}
    assert_received {:spawned, _issue, _opts}
    assert_received {:ci_red_marked, 6, _}
    refute_received {:ci_rerun_marked, 6, _}
  end

  test "a re-run the forge refuses leaves the rework as before — the re-run is a shortcut, never a condition" do
    refused = fn _repo, _id, _scope, _o -> {:error, {:http, 403, "forbidden"}} end

    assert {:ok, _} = review(red_opts([], rerun_fun: refused))

    assert_received {:spawned, _issue, _opts}
    refute_received {:ci_rerun_marked, 6, _}
  end

  test "a producer too busy to rework gets no ci-red marker: the next poll must not read it as handed back" do
    opts =
      red_opts([_test_comments: comment("[ci-rerun:pr-6:abcdef01]")], spawner: StubSpawnerAlive)

    review(opts)

    refute_received {:spawned, _issue, _opts}
    refute_received {:ci_red_marked, 6, _}
    refute_received {:merge_blocked_escalation, _, _}
  end

  describe "a pull_request run still in flight (als-app #167, 2026-11-10)" do
    # A job of the run failed, another still runs: the head's status is red, the run has no
    # conclusion yet.
    defp in_flight_then(status, conclusion) do
      fn _repo, _sha, _f, _o -> {:ok, [run(2093, "pull_request", status, conclusion)]} end
    end

    defp run(id, event, status, conclusion \\ nil),
      do: %{"id" => id, "event" => event, "status" => status, "conclusion" => conclusion}

    test "nobody reworks, nothing is re-run, no marker — it waits for the run, by name" do
      assert {:skipped, {:ci_red_run_in_flight, "abcdef01"} = reason} =
               review(red_opts([], runs_for_sha_fun: in_flight_then("in_progress", nil)))

      assert Fleet.Labels.wait_for(reason) == "wait/ci"
      refute_received {:spawned, _issue, _opts}
      refute_received {:rerun, _, _, _}
      refute_received {:ci_rerun_marked, 6, _}
      refute_received {:ci_red_marked, 6, _}
      refute_received {:ci_infra_marked, 6, _}
      refute_received {:merge_blocked_escalation, _, _}
    end

    test "a queued run waits too, even beside a failed one of the same head" do
      runs = fn _repo, _sha, _f, _o ->
        {:ok,
         [
           run(2093, "pull_request", "completed", "failure"),
           run(2094, "pull_request", "queued")
         ]}
      end

      assert {:skipped, {:ci_red_run_in_flight, "abcdef01"}} =
               review(red_opts([], runs_for_sha_fun: runs))

      refute_received {:spawned, _issue, _opts}
      refute_received {:rerun, _, _, _}
    end

    test "a head already marked waits as well: the escalation waits for the run's end" do
      c = comment("[ci-rerun:pr-6:abcdef01] [ci-red:pr-6:abcdef01]")

      opts = red_opts([_test_comments: c], runs_for_sha_fun: in_flight_then("running", nil))

      assert {:skipped, {:ci_red_run_in_flight, "abcdef01"}} = review(opts)

      refute_received {:merge_blocked_escalation, _, _}
    end

    test "a ci_trial run in flight posts no PR status: it is not waited on" do
      runs = fn _repo, _sha, _f, _o ->
        {:ok,
         [
           run(2093, "pull_request", "completed", "failure"),
           run(2099, "workflow_dispatch", "in_progress")
         ]}
      end

      assert {:ok, {:ci_rerun, 6, [2093]}} = review(red_opts([], runs_for_sha_fun: runs))
    end

    test "next tick, the run ended red: the existing path resumes — the re-run, once" do
      assert {:skipped, {:ci_red_run_in_flight, _}} =
               review(red_opts([], runs_for_sha_fun: in_flight_then("in_progress", nil)))

      assert {:ok, {:ci_rerun, 6, [2093]}} =
               review(red_opts([], runs_for_sha_fun: in_flight_then("completed", "failure")))

      assert_received {:rerun, "lordzurp/lcars-test", 2093, :failed}
      assert_received {:ci_rerun_marked, 6, _}
    end

    test "an unreadable run list waits for nothing: the steps decide, as before" do
      runs = fn _repo, _sha, _f, _o -> {:error, {:http, 500, "boom"}} end

      c = comment("[ci-rerun:pr-6:abcdef01]")

      assert {:ok, _} = review(red_opts([_test_comments: c], runs_for_sha_fun: runs))

      assert_received {:spawned, _issue, _opts}
    end
  end

  describe "a rework whose wake is not confirmed (als-app #167, 2026-11-10)" do
    # The order is queued, then the wake answers unreachable: the pod pulls its order anyway.
    defp unreached_wake, do: fn _pod_id, _respawn, _opts -> {:error, {:escalated, :slow}} end

    test "it counts for the guards: marked, and the same head red again goes to the architect" do
      after_rerun = comment("relancé [ci-rerun:pr-6:abcdef01]")

      assert {:error, {:wake_unreached, _pod, "engineer", _}} =
               review(red_opts([_test_comments: after_rerun], wake_recovery: unreached_wake()))

      assert_received {:spawned, _issue, _opts}
      assert_received {:enqueued, _pod, _attrs}
      assert_received {:ci_red_marked, 6, marked}
      assert marked =~ "[ci-red:pr-6:abcdef01]"

      # Next tick: the thread now carries the marker just posted, the head is the same and red.
      thread = {:ok, [%{"body" => "relancé [ci-rerun:pr-6:abcdef01]"}, %{"body" => marked}]}

      assert {:skipped, {:merge_blocked_escalated, 6}} =
               review(red_opts([_test_comments: thread], wake_recovery: unreached_wake()))

      assert_received {:merge_blocked_escalation, _n, body}
      assert body =~ "SANS la changer"
      refute_received {:spawned, _issue, _opts}
    end
  end
end
