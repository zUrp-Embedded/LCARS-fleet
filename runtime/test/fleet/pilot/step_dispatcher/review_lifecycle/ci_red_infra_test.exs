defmodule Fleet.Pilot.StepDispatcher.ReviewLifecycle.CiRedInfraTest do
  @moduledoc """
  Pre-jury CI red caused by external infrastructure (`Remediation.CiInfra`), through
  dispatch_review/2: no producer rework, a first sighting that waits, two paced re-runs measured
  on the markers' forge timestamps, then the architect. A red whose log cannot be read stays
  ordinary.

  Ticket #40: 14 of 29 CI reworks in two months (cyclops, basilisk) were a Debian mirror mid-sync,
  a `Hash Sum mismatch`, a PPA in 503, the forge's artifact service or the network.
  """
  # Shared fixtures use a global role-token directory; keep access serialized.
  use ExUnit.Case, async: false

  alias Fleet.Labels
  alias Fleet.Pilot.StepDispatcher
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Remediation.CiInfra

  import Fleet.Pilot.DispatcherBench

  @sha "abcdef0123456789abcdef0123456789abcdef01"
  @infra_log """
  Get:12 http://deb.debian.org/debian bookworm/main amd64 Packages
  E: Failed to fetch http://deb.debian.org/debian/dists/bookworm/main/Packages.xz  Hash Sum mismatch
  E: Some index files failed to download.
  """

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
          runs_for_sha_fun: fn _repo, _sha, _f, _o ->
            {:ok,
             [
               %{"id" => 2093, "event" => "pull_request", "conclusion" => "failure"},
               %{"id" => 2099, "event" => "workflow_dispatch", "conclusion" => "failure"}
             ]}
          end,
          run_jobs_fun: fn _repo, run_id, _o ->
            send(me, {:jobs_read, run_id})

            {:ok,
             [
               %{"id" => 7000, "name" => "lint", "conclusion" => "success"},
               %{"id" => 7001, "name" => "build", "conclusion" => "failure"}
             ]}
          end,
          job_logs_fun: fn _repo, 7001, _o -> {:ok, @infra_log} end,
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

  # A marker comment the forge stamped `ago_sec` seconds ago.
  defp marker(body, ago_sec) do
    at = DateTime.utc_now() |> DateTime.add(-ago_sec, :second) |> DateTime.to_iso8601()
    %{"body" => body, "created_at" => at}
  end

  defp comments(list), do: {:ok, list}

  defp refute_producer_touched do
    refute_received {:spawned, _issue, _opts}
    refute_received {:ci_red_marked, 6, _}
  end

  describe "the signatures" do
    test "each production signature is recognised at the end of a log" do
      for signature <- [
            "Mirror sync in progress",
            "Hash Sum mismatch",
            "503 Service Unavailable",
            "Failed to CreateArtifact",
            "context deadline exceeded"
          ] do
        assert signature in CiInfra.signatures()
        assert CiInfra.match("step 3/7\n#{signature}\nexit 100\n") == signature
      end
    end

    test "a log with none of them is not infrastructure" do
      log = "1) test hello (HelloTest)\nAssertion with == failed\n1 failure\n"
      assert CiInfra.match(log) == nil
    end

    # The end of job 11855's log (als-app #167, head d73cdb84, 2026-11-10): the runner's apt cache
    # answered 500 to every fetch, and the missing package followed.
    @apt_in_release "http://archive.ubuntu.com/ubuntu/dists/noble/InRelease"
    @apt_cache_500_log """
    Ign:1 http://archive.ubuntu.com/ubuntu noble InRelease
    Err:1 http://archive.ubuntu.com/ubuntu noble InRelease
      500  Remote or cache error [IP: 198.18.0.1 3142]
    Reading package lists...
    W: Failed to fetch #{@apt_in_release}  500  Remote or cache error [IP: 198.18.0.1 3142]
    W: Some index files failed to download. They have been ignored, or old ones used instead.
    Reading package lists...
    Building dependency tree...
    Reading state information...
    E: Unable to locate package libgl1
    ❌  Failure - Main Install system packages
    exit status 100
    """

    defp classify_log(log) do
      ctx = %Fleet.Pilot.StepDispatcher.ReviewLifecycle.Ctx{
        forge: nil,
        loader: nil,
        workflow_map_loader: fn _ -> {:ok, %{}} end,
        spawner: nil,
        task_queue: nil,
        resolver: fn _, _ -> {:ok, %{}} end,
        repo: "fleet/als-app",
        forge_opts: [],
        wake_recovery: fn _, f, _ -> f.() end,
        opts: [
          run_jobs_fun: fn _repo, 4732, _o ->
            {:ok, [%{"id" => 11_855, "name" => "test", "conclusion" => "failure"}]}
          end,
          job_logs_fun: fn _repo, 11_855, _o -> {:ok, log} end
        ]
      }

      CiInfra.classify([4732], ctx)
    end

    test "the runner's apt cache answering 500 (als-app #167): infrastructure" do
      assert {:infra, "Remote or cache error", "test"} = classify_log(@apt_cache_500_log)
    end

    test "a package missing on its own is the producer's: ordinary" do
      log = """
      Reading package lists...
      Building dependency tree...
      E: Unable to locate package libgl1-mesa-glxx
      exit status 100
      """

      assert {:ordinary, :no_signature} = classify_log(log)
    end

    test "only the end of the log is compared: a signature far above its tail is not read" do
      long = "Hash Sum mismatch\n" <> String.duplicate("x", CiInfra.log_tail_bytes()) <> "\nok\n"
      assert CiInfra.match(long) == nil
    end
  end

  describe "an infrastructure red" do
    test "first sighting: no rework, no ci-red marker, no re-run — it waits, visibly" do
      assert {:skipped, {:ci_red_infra_wait, "abcdef01"} = reason} = review(red_opts([]))

      assert Labels.wait_for(reason) == "wait/ci"
      assert_received {:jobs_read, 2093}
      # the ci_trial run posts no PR status: its jobs are not the PR's red
      refute_received {:jobs_read, 2099}
      assert_received {:ci_infra_marked, 6, body}
      assert body =~ "[ci-infra:pr-6:abcdef01]"
      assert body =~ "Hash Sum mismatch"
      refute_received {:rerun, _, _, _}
      refute_received {:ci_rerun_marked, 6, _}
      refute_producer_touched()
    end

    test "a failed job without a signature beside one that has it: infrastructure" do
      jobs = fn _repo, _run, _o ->
        {:ok,
         [
           %{"id" => 7002, "name" => "test", "conclusion" => "failure"},
           %{"id" => 7001, "name" => "build", "conclusion" => "failure"}
         ]}
      end

      logs = fn
        _repo, 7002, _o -> {:ok, "1 failure"}
        _repo, 7001, _o -> {:ok, @infra_log}
      end

      assert {:skipped, {:ci_red_infra_wait, "abcdef01"}} =
               review(red_opts([], run_jobs_fun: jobs, job_logs_fun: logs))

      refute_producer_touched()
    end

    test "less than 15 min after the first sighting: still waiting, nothing re-run" do
      c = comments([marker("[ci-infra:pr-6:abcdef01]", 5 * 60)])

      assert {:skipped, {:ci_red_infra_wait, "abcdef01"}} = review(red_opts(_test_comments: c))

      refute_received {:rerun, _, _, _}
      refute_received {:ci_infra_marked, 6, _}
      refute_producer_touched()
    end

    test "15 min after the first sighting: the failed jobs are re-run, the re-run marked" do
      c = comments([marker("[ci-infra:pr-6:abcdef01]", 16 * 60)])

      assert {:ok, {:ci_infra_rerun, 6, 1, [2093]}} = review(red_opts(_test_comments: c))

      assert_received {:ci_infra_marked, 6, body}
      assert body =~ "[ci-infra-rerun-1:pr-6:abcdef01]"
      assert_received {:rerun, "lordzurp/lcars-test", 2093, :failed}
      refute_received {:rerun, _, 2099, _}
      refute_producer_touched()
    end

    test "red again less than 1 h after the first re-run: waiting — a step is never replayed" do
      c =
        comments([
          marker("[ci-infra:pr-6:abcdef01]", 3 * 3600),
          marker("[ci-infra-rerun-1:pr-6:abcdef01]", 10 * 60)
        ])

      assert {:skipped, {:ci_red_infra_wait, "abcdef01"}} = review(red_opts(_test_comments: c))

      refute_received {:rerun, _, _, _}
      refute_received {:ci_infra_marked, 6, _}
      refute_producer_touched()
    end

    test "red again 1 h after the first re-run: the second re-run, marked" do
      c =
        comments([
          marker("[ci-infra:pr-6:abcdef01]", 2 * 3600),
          marker("[ci-infra-rerun-1:pr-6:abcdef01]", 61 * 60)
        ])

      assert {:ok, {:ci_infra_rerun, 6, 2, [2093]}} = review(red_opts(_test_comments: c))

      assert_received {:ci_infra_marked, 6, body}
      assert body =~ "[ci-infra-rerun-2:pr-6:abcdef01]"
      assert_received {:rerun, _, 2093, :failed}
      refute_producer_touched()
    end

    test "both re-runs spent and still infrastructure: the architect, under :ci_red_infra" do
      c =
        comments([
          marker("[ci-infra:pr-6:abcdef01]", 3 * 3600),
          marker("[ci-infra-rerun-1:pr-6:abcdef01]", 2 * 3600),
          marker("[ci-infra-rerun-2:pr-6:abcdef01]", 60)
        ])

      assert {:skipped, {:merge_blocked_escalated, 6}} = review(red_opts(_test_comments: c))

      assert_received {:merge_blocked_escalation, 42, body}
      # the class, in the escalation's own marker
      assert body =~ "ci_red_infra"
      # the signature recognised
      assert body =~ "`Hash Sum mismatch`"
      # the re-runs already made
      assert body =~ "relancés 2 fois"
      # the gesture, before lifting the mandate
      assert body =~ "`project_ci_rerun` sur le run `pull_request`"
      assert body =~ "AVANT de lever le mandat"
      # the way out when the reading is wrong
      assert body =~ "Si la lecture est fausse"
      refute body =~ "non classifié"
      refute_received {:rerun, _, _, _}
      refute_producer_touched()
    end

    test "a paced re-run the forge refuses: the architect, told so — not the producer" do
      refused = fn _repo, _id, _scope, _o -> {:error, {:http, 403, "forbidden"}} end
      c = comments([marker("[ci-infra:pr-6:abcdef01]", 20 * 60)])

      assert {:skipped, {:merge_blocked_escalated, 6}} =
               review(red_opts([_test_comments: c], rerun_fun: refused))

      assert_received {:merge_blocked_escalation, 42, body}
      assert body =~ "relancés 0 fois"
      assert body =~ "REFUSÉ"
      refute_producer_touched()
    end

    test "a re-run marker the forge does not take: no re-run, the red waits for the next tick" do
      c = comments([marker("[ci-infra:pr-6:abcdef01]", 20 * 60)])

      assert {:skipped, {:ci_red_infra_unmarked, _} = reason} =
               review(red_opts(_test_comments: c, _test_infra_post: {:error, :timeout}))

      assert Labels.wait_for(reason) == "wait/ci"
      refute_received {:rerun, _, _, _}
      refute_producer_touched()
    end
  end

  describe "an already-marked red reads no log" do
    test "the head handed back unchanged keeps :ci_red_unchanged, even with an infra signature" do
      c =
        comments([
          %{"body" => "[ci-rerun:pr-6:abcdef01]"},
          %{"body" => "[ci-red:pr-6:abcdef01]"}
        ])

      assert {:skipped, {:merge_blocked_escalated, 6}} = review(red_opts(_test_comments: c))

      assert_received {:merge_blocked_escalation, _n, body}
      assert body =~ "SANS la changer"
      refute_received {:jobs_read, _}
    end

    test "two ci-red heads before keep :ci_red_loop" do
      c =
        comments([
          %{"body" => "[ci-red:pr-6:11111111]"},
          %{"body" => "[ci-red:pr-6:22222222]"}
        ])

      assert {:skipped, {:merge_blocked_escalated, 6}} = review(red_opts(_test_comments: c))

      assert_received {:merge_blocked_escalation, _n, body}
      assert body =~ "deux têtes successives"
      refute_received {:jobs_read, _}
    end
  end

  describe "the classification is a shortcut, never a condition" do
    test "unreadable jobs: the ordinary path — the immediate re-run, no wait, no escalation" do
      jobs = fn _repo, _run, _o -> {:error, {:http, 500, "boom"}} end

      assert {:ok, {:ci_rerun, 6, [2093]}} = review(red_opts([], run_jobs_fun: jobs))

      assert_received {:ci_rerun_marked, 6, _}
      refute_received {:ci_infra_marked, 6, _}
      refute_received {:merge_blocked_escalation, _, _}
    end

    test "an unreadable log after the immediate re-run: the producer reworks, as before" do
      logs = fn _repo, _job, _o -> {:error, {:http, 404, "no log"}} end
      c = comments([%{"body" => "[ci-rerun:pr-6:abcdef01]"}])

      assert {:ok, _} = review(red_opts([_test_comments: c], job_logs_fun: logs))

      assert_received {:spawned, _issue, _opts}
      assert_received {:ci_red_marked, 6, _}
      refute_received {:ci_infra_marked, 6, _}
    end

    test "jobs answering an unexpected shape: the ordinary path" do
      jobs = fn _repo, _run, _o -> {:ok, %{"unexpected" => true}} end

      assert {:ok, {:ci_rerun, 6, [2093]}} = review(red_opts([], run_jobs_fun: jobs))
      refute_received {:ci_infra_marked, 6, _}
    end

    test "a marker the forge stamped with no date: the ordinary path, not an endless wait" do
      c = comments([%{"body" => "[ci-infra:pr-6:abcdef01]"}])

      assert {:ok, {:ci_rerun, 6, [2093]}} = review(red_opts(_test_comments: c))
      refute_received {:ci_infra_marked, 6, _}
    end

    test "no failed pull_request run (only a ci_trial run failed): the ordinary rework" do
      runs = fn _repo, _sha, _f, _o ->
        {:ok, [%{"id" => 2092, "event" => "workflow_dispatch", "conclusion" => "failure"}]}
      end

      assert {:ok, _} = review(red_opts([], runs_for_sha_fun: runs))

      refute_received {:jobs_read, _}
      assert_received {:spawned, _issue, _opts}
      assert_received {:ci_red_marked, 6, _}
    end
  end

  test "the two delays are the architect's: 15 min, then 1 h" do
    assert CiInfra.first_rerun_after_sec() == 15 * 60
    assert CiInfra.second_rerun_after_sec() == 60 * 60
  end
end
