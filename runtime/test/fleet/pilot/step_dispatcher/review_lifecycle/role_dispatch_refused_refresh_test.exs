defmodule Fleet.Pilot.StepDispatcher.ReviewLifecycle.RoleDispatchRefusedRefreshTest do
  @moduledoc """
  A step of the dispatch `with` that skips must come back as a skip, never as a `WithClauseError`
  that freezes every PR of the repository. A refused base refresh defers the ticket under
  wait/role, runs nothing and reports on the incident rail.

  Each "nothing ran" case has a control on the same doubles, where the refresh succeeds and the
  brief read, the lock and the queued order are all observed: the refutes are not vacuous.
  """
  # Serial: a dispatch that goes through reads DispatcherBench's shared role-token files.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Fleet.Pilot.DispatcherBench

  alias Fleet.Pilot.DispatcherBench.StubForge
  alias Fleet.Pilot.IncidentRegistry
  alias Fleet.Pilot.Poller.Admission
  alias Fleet.Pilot.Poller.Lease
  alias Fleet.Pilot.StepDispatcher
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Ctx
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.RoleDispatch
  alias Fleet.Pilot.StubTaskQueue

  # Spies on what a dispatch that went through would do; the rest of the forge is StubForge's.
  defmodule SpyForge do
    @spied [add_label: 4, change_request_feedback: 3]

    for {name, arity} <- StubForge.__info__(:functions), {name, arity} not in @spied do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(name)(unquote_splicing(args)),
        do: StubForge.unquote(name)(unquote_splicing(args))
    end

    def add_label(_repo, n, label, _opts) do
      send(self(), {:label_added, n, label})
      {:ok, :added}
    end

    def change_request_feedback(_repo, _n, _opts) do
      send(self(), :brief_read)
      {:ok, [%{"login" => "reviewer", "body" => "feedback"}]}
    end
  end

  # A pod the dispatch finds alive; the process dictionary scripts its state and answers.
  defmodule PodSpawner do
    def pod_info(_pod_id) do
      case Process.get(:pod_state, :ready) do
        :ready -> {:ok, %{conditions: [], has_active_task: false}}
        :busy -> {:ok, %{conditions: [], has_active_task: true}}
      end
    end

    def refresh_work_base(pod_id, project) do
      send(self(), {:refresh_asked, pod_id, project["pr_base_branch"]})
      Process.get(:refresh_result, :ok)
    end

    def reprovision_pipe_workspace(pod_id, _project, _opts) do
      send(self(), {:reprovision_asked, pod_id})
      Process.get(:reprovision_result, :ok)
    end

    def spawn_pod(_profile, issue_id, _opts) do
      send(self(), {:spawned, issue_id})
      {:ok, self()}
    end

    def wake_pod(_pod_id), do: :ok
    def kill_pod(_pod_id), do: :ok
  end

  # The same pod without a live seat: `dispatch_review/2` reaches the refresh on `:proceed`.
  defmodule UnseenPodSpawner do
    def refresh_work_base(_pod_id, _project), do: Process.get(:refresh_result, :ok)

    def spawn_pod(_profile, issue_id, _opts) do
      send(self(), {:spawned, issue_id})
      {:ok, self()}
    end

    def wake_pod(_pod_id), do: :ok
    def kill_pod(_pod_id), do: :ok
  end

  defmodule ScopedLoader do
    defp profile(slot) do
      %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{},
        spec: %{
          "brief_kind" => "worker",
          "invocation" => %{"lifetime_scope" => "pipe", "slot_scope" => slot}
        }
      }
    end

    # A ticket's pod: reused in place, it is the one whose base is refreshed.
    def load("engineer"), do: {:ok, profile("instance")}
    # A project's pod: found ready, it is reprovisioned.
    def load("architect"), do: {:ok, profile("project")}
    def load(_), do: {:error, :not_found}
  end

  @repo "acme/widget"
  @head "lcars/issue-42-engineer"
  @pr 7
  @issue 42
  @refusal {:refresh_failed, {128, "fatal: boom"}}
  @rework_kinds [:rework, :conflict_rework, :conflict_rework_exception]

  defp ctx(opts \\ []) do
    %Ctx{
      forge: SpyForge,
      loader: ScopedLoader,
      workflow_map_loader: fn _ -> %{} end,
      spawner: PodSpawner,
      task_queue: StubTaskQueue,
      resolver: fn repo, _opts -> {:ok, %{"repo" => repo, "repo_path" => "https://f/w.git"}} end,
      repo: @repo,
      forge_opts: [_test_route: {:ok, {"g", "build"}}],
      wake_recovery: fn _, _, _ -> :ok end,
      opts: Keyword.merge([pr_base_branch: "main", incident_fun: spy()], opts)
    }
  end

  defp spy,
    do: fn op, subject, reason, opts -> send(self(), {:incident, op, subject, reason, opts}) end

  defp refuse_refresh(why \\ @refusal), do: Process.put(:refresh_result, {:error, why})

  defp refute_anything_ran do
    refute_received :brief_read
    refute_received {:label_added, _, _}
    refute_received {:spawned, _}
    refute_received {:enqueued, _, _}
  end

  describe "a refused refresh on a reused pod" do
    for kind <- @rework_kinds do
      test "#{kind} comes back as a skip, it does not raise" do
        refuse_refresh()

        assert {:skipped, :stale_base_unrefreshed} =
                 RoleDispatch.dispatch(unquote(kind), @pr, @head, "engineer", ctx())

        assert_received {:refresh_asked, _pod, "main"}
      end

      test "#{kind} builds no brief, spawns nothing, takes no lock" do
        refuse_refresh()

        RoleDispatch.dispatch(unquote(kind), @pr, @head, "engineer", ctx())

        refute_anything_ran()
      end

      test "control: #{kind} with a refresh that succeeds reads, locks and queues, without incident" do
        assert {:ok, {:spawned, pod, "engineer"}} =
                 RoleDispatch.dispatch(unquote(kind), @pr, @head, "engineer", ctx())

        assert_received :brief_read
        assert_received {:label_added, @pr, "lcars-in-flight"}
        assert_received {:enqueued, ^pod, _}
        refute_received {:incident, _, _, _, _}
      end
    end

    test "the pod's absence is not a refusal: a fresh spawn pins its own base, no incident" do
      refuse_refresh(:not_found)

      assert {:ok, {:spawned, _, "engineer"}} =
               RoleDispatch.dispatch(:rework, @pr, @head, "engineer", ctx())

      refute_received {:incident, _, _, _, _}
    end

    test "the incident names the ticket; its detail carries the repository and the refusal" do
      refuse_refresh()

      RoleDispatch.dispatch(:rework, @pr, @head, "engineer", ctx())

      assert_received {:incident, "rework_base_refresh", "acme/widget#42",
                       {:stale_base_unrefreshed, @refusal}, opts}

      detail = Keyword.fetch!(opts, :reason_detail)
      assert detail =~ @repo
      assert detail =~ "#42"
      assert detail =~ inspect(@refusal)
    end

    test "a permanent refusal is reported the same way" do
      refuse_refresh({:base_missing, "main"})

      assert {:skipped, :stale_base_unrefreshed} =
               RoleDispatch.dispatch(:rework, @pr, @head, "engineer", ctx())

      assert_received {:incident, _, _, {:stale_base_unrefreshed, {:base_missing, "main"}}, _}
    end

    test "the rail folds tickets and causes into one signature: its recurrence is the repository's" do
      sig = fn subject, why ->
        IncidentRegistry.signature(
          "rework_base_refresh",
          subject,
          {:stale_base_unrefreshed, why}
        )
      end

      assert sig.("acme/widget#42", {:refresh_failed, {128, "a"}}) ==
               sig.("acme/widget#43", {:base_missing, "main"})

      refute sig.("acme/widget#42", :x) == sig.("acme/gadget#42", :x)
    end

    for {kind, boom} <- [
          raise: quote(do: raise("registre indisponible")),
          exit: quote(do: exit(:registre_indisponible)),
          throw: quote(do: throw(:registre_indisponible))
        ] do
      test "a rail that dies by #{kind} leaves the skip standing, and says the trace is lost" do
        refuse_refresh()
        boom = fn _op, _subject, _reason, _opts -> unquote(boom) end

        log =
          capture_log(fn ->
            assert {:skipped, :stale_base_unrefreshed} =
                     RoleDispatch.dispatch(
                       :rework,
                       @pr,
                       @head,
                       "engineer",
                       ctx(incident_fun: boom)
                     )
          end)

        assert log =~ "StepDispatcher: incident rail unavailable"
        assert log =~ "acme/widget#42"
        refute_anything_ran()
      end
    end
  end

  # The steps that can skip: the scope gate and the reprovision (`:role_busy`), then the refresh
  # (`:stale_base_unrefreshed`). The route and project reads return phase-tagged errors instead.
  describe "every skip of the dispatch `with` comes back as it is" do
    test "the scope gate: a busy pod" do
      Process.put(:pod_state, :busy)

      assert {:skipped, :role_busy} =
               RoleDispatch.dispatch(:rework, @pr, @head, "engineer", ctx())

      refute_received {:refresh_asked, _, _}
      refute_anything_ran()
    end

    test "the reprovision: a ready project pod whose reset is refused" do
      Process.put(:reprovision_result, {:error, :busy})

      assert {:skipped, :role_busy} =
               RoleDispatch.dispatch(:rework, @pr, @head, "architect", ctx())

      assert_received {:reprovision_asked, _}
      refute_received {:refresh_asked, _, _}
      refute_anything_ran()
    end

    test "the refresh: a refused one" do
      refuse_refresh()

      assert {:skipped, :stale_base_unrefreshed} =
               RoleDispatch.dispatch(:rework, @pr, @head, "engineer", ctx())

      refute_anything_ran()
    end
  end

  describe "through the poller's admission" do
    test "the skip sets wait/role on the parent issue, and counts as a skip with no start" do
      refuse_refresh()

      assert {tally, false} =
               Admission.admit(
                 fn -> RoleDispatch.dispatch(:rework, @pr, @head, "engineer", ctx()) end,
                 [forge_client: SpyForge, repo: @repo, forge_opts: []],
                 @issue,
                 nil,
                 Lease.zero_tally()
               )

      assert tally.skipped == 1
      assert tally.errors == 0
      assert_received {:label_added, @issue, "wait/role"}
      refute_received {:label_added, @pr, _}
    end
  end

  describe "through dispatch_review/2" do
    setup do
      refuse_refresh()

      %{
        opts: [
          spawner: UnseenPodSpawner,
          project_resolver: fn repo, _opts ->
            {:ok, %{"repo" => repo, "repo_path" => "https://f/w.git"}}
          end,
          incident_fun: spy()
        ]
      }
    end

    test "a rework under budget defers the ticket and raises no further", %{opts: opts} do
      pr = pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}]})

      opts =
        dispatch_opts(
          opts ++
            [
              forge_opts: [
                _test_verdicts: %{"qualifier" => :changes_requested},
                _test_route: {:ok, {"poc", "build"}}
              ]
            ]
        )

      assert {:skipped, :stale_base_unrefreshed} = StepDispatcher.dispatch_review(pr, opts)

      assert_received {:incident, "rework_base_refresh", "lordzurp/lcars-test#42", _, _}
      refute_received {:spawned, _}
    end

    test "a conflict pass that did not start is not recorded: it spends no budget", %{opts: opts} do
      pr = pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}]})

      opts =
        dispatch_opts(
          opts ++
            [
              forge_opts: [
                _test_verdicts: %{"qualifier" => :approved},
                _test_route: {:ok, {"g", "build"}},
                _test_merge_result: {:error, {:http, 409, "conflict"}},
                _test_pull: %{
                  "number" => 6,
                  "state" => "open",
                  "draft" => false,
                  "mergeable" => false,
                  "head" => %{"sha" => String.duplicate("a", 40)},
                  "base" => %{"ref" => "main", "sha" => String.duplicate("b", 40)}
                }
              ]
            ]
        )

      assert {:skipped, :stale_base_unrefreshed} = StepDispatcher.dispatch_review(pr, opts)

      assert_received {:incident, "rework_base_refresh", _, _, _}
      refute_received {:conflict_marked, _, _}
      refute_received {:spawned, _}
    end
  end

  # A review's round is counted from the verdicts the forge holds: no dispatch writes it. A red CI
  # leaves no verdict, so the rounds it asks for are the markers its dispatch posts once started.
  describe "a rework asked by a red CI" do
    @red_sha "abcdef0123456789abcdef0123456789abcdef01"

    test "control, merge refused by policy: the refresh succeeds, the ci-rework round is counted" do
      assert {:ok, _} = StepDispatcher.dispatch_review(ci_pr(), post_merge_red_opts())

      assert_received {:spawned, _}
      assert_received {:ci_rework_marked, 42}
    end

    test "merge refused by policy: a refused refresh skips and counts no ci-rework round" do
      refuse_refresh()

      assert {:skipped, :stale_base_unrefreshed} =
               StepDispatcher.dispatch_review(ci_pr(), post_merge_red_opts())

      assert_received {:incident, "rework_base_refresh", _, _, _}
      refute_received {:ci_rework_marked, _}
      refute_received {:spawned, _}
    end

    test "control, before the jury: the refresh succeeds, the ci-red marker is posted" do
      assert {:ok, _} = StepDispatcher.dispatch_review(ci_pr(), pre_jury_red_opts())

      assert_received {:spawned, _}
      assert_received {:ci_red_marked, 6, _}
    end

    test "before the jury: a refused refresh skips and posts no ci-red marker" do
      refuse_refresh()

      assert {:skipped, :stale_base_unrefreshed} =
               StepDispatcher.dispatch_review(ci_pr(), pre_jury_red_opts())

      assert_received {:incident, "rework_base_refresh", _, _, _}
      refute_received {:ci_red_marked, _, _}
      refute_received {:merge_blocked_escalation, _, _}
      refute_received {:spawned, _}
    end
  end

  defp ci_pr, do: pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}], "number" => 6})

  defp ci_pull(mergeable) do
    %{
      "number" => 6,
      "state" => "open",
      "draft" => false,
      "mergeable" => mergeable,
      "head" => %{"sha" => @red_sha},
      "updated_at" => DateTime.utc_now() |> DateTime.to_iso8601()
    }
  end

  defp refreshing_opts(extra) do
    dispatch_opts(
      [
        spawner: UnseenPodSpawner,
        project_resolver: fn repo, _opts ->
          {:ok, %{"repo" => repo, "repo_path" => "https://f/w.git"}}
        end,
        incident_fun: spy()
      ] ++ extra
    )
  end

  defp post_merge_red_opts do
    refreshing_opts(
      forge_opts: [
        _test_verdicts: %{"qualifier" => :approved},
        _test_merge_result: {:error, {:http, 405, "policy"}},
        _test_pull: ci_pull(true),
        _test_rerequested: [],
        _test_route: {:ok, {"g", "build"}},
        _test_ci: :failure,
        _test_ci_reworks: {:ok, 0}
      ]
    )
  end

  # The re-run already happened on this head: the next step of a red CI is the producer's rework.
  defp pre_jury_red_opts do
    refreshing_opts(
      workflow_map_loader: fn _name ->
        %{
          "steps" => %{"build" => %{"role" => "engineer", "needs" => []}},
          "max_rework_rounds" => 2,
          "ci" => "required"
        }
      end,
      runs_for_sha_fun: fn _repo, _sha, _f, _o ->
        {:ok, [%{"id" => 2093, "event" => "pull_request", "conclusion" => "failure"}]}
      end,
      run_jobs_fun: fn _repo, _run, _o ->
        {:ok, [%{"id" => 7001, "name" => "gate", "conclusion" => "failure"}]}
      end,
      job_logs_fun: fn _repo, 7001, _o -> {:ok, "1 test, 1 failure\nmix test failed"} end,
      forge_opts: [
        _test_route: {:ok, {"g", "build"}},
        _test_ci: :failure,
        _test_pull: ci_pull(true),
        _test_comments: {:ok, [%{"body" => "[ci-rerun:pr-6:abcdef01]"}]}
      ]
    )
  end
end
