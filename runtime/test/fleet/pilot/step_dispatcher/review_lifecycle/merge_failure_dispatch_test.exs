defmodule Fleet.Pilot.StepDispatcher.ReviewLifecycle.MergeFailureDispatchTest do
  @moduledoc """
  Checks merge-failure routing through dispatch_review/2 with injected forge and
  conflict engine results. Covers producer/exception/escalation paths and the PR
  face passed to diagnosis; these doubles do not perform a real merge or conflict resolution.
  """
  # Serialized: tests change global conflict flags, implementation modules and credentials settings.
  use ExUnit.Case, async: false

  alias Fleet.Pilot.StepDispatcher

  import Fleet.Pilot.DispatcherBench

  alias Fleet.Forge.Protocol

  @base String.duplicate("b", 40)
  @head_sha String.duplicate("a", 40)

  defp markers(passes) do
    for {stage, round, base} <- passes,
        do: %{"body" => "⚠ passe\n\n" <> Protocol.conflict_pass_marker(stage, 6, round, base)}
  end

  describe "dispatch_review/2 — merge failure routing and the conflict ladder" do
    # Classify fresh PR fields rather than treating every merge refusal as Git conflict.

    test "merge failure + REAL git conflict, budget available → producer CONFLICT-REWORK (tier 1), no escalation" do
      pr =
        pr(%{
          "requested_reviewers" => [%{"login" => "Qualifier"}, %{"login" => "Reviewer"}],
          "number" => 6
        })

      opts =
        dispatch_opts(
          forge_opts: [
            _test_verdicts: %{"qualifier" => :approved, "reviewer" => :approved},
            _test_route: {:ok, {"g", "build"}},
            _test_merge_result: {:error, {:http, 409, "conflict"}},
            _test_pull: %{
              "number" => 6,
              "state" => "open",
              "draft" => false,
              "mergeable" => false,
              "head" => %{"sha" => @head_sha},
              "base" => %{"ref" => "main", "sha" => @base}
            }
          ]
        )

      assert {:ok, _} = StepDispatcher.dispatch_review(pr, opts)

      # Observe a spawn request without merge; role/brief detail is tested elsewhere.
      assert_received {:spawned, _, _}
      refute_received {:merged, _}
    end

    test "merge failure + REAL conflict, budget EXHAUSTED → honest arch escalation (tier 3)" do
      # Supply chief credentials so the attempted merge can reach the injected conflict failure.
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_resolver_role, "chief")
      Fleet.TestEnv.put_role_token!("chief", "CHIEF-TOKEN")

      pr =
        pr(%{
          "requested_reviewers" => [%{"login" => "Qualifier"}, %{"login" => "Reviewer"}],
          "number" => 6
        })

      opts =
        dispatch_opts(
          forge_opts: [
            _test_verdicts: %{"qualifier" => :approved, "reviewer" => :approved},
            _test_merge_result: {:error, {:http, 409, "conflict"}},
            _test_route: {:ok, {"g", "build"}},
            # Open rounds ≥ budget (2, default loader) and the chief's pass spent, on one base the
            # head does not hold → no more automatic pass.
            _test_comments:
              {:ok, markers([{:rework, 1, @base}, {:rework, 2, @base}, {:chief, 1, @base}])},
            _test_pull: %{
              "number" => 6,
              "state" => "open",
              "draft" => false,
              "mergeable" => false,
              "head" => %{"sha" => @head_sha},
              "base" => %{"ref" => "main", "sha" => @base}
            }
          ]
        )

      assert {:skipped, {:merge_blocked_escalated, 6}} = StepDispatcher.dispatch_review(pr, opts)
      refute_received {:spawned, _, _}
      refute_received {:merged, _}
    end

    test "merge failure + PR mergeable:true (POLICY: human re-request) → re-dispatches the re-requested judge" do
      # A protection refusal with a re-request should summon that judge.
      pr =
        pr(%{
          "requested_reviewers" => [%{"login" => "Qualifier"}, %{"login" => "Reviewer"}],
          "number" => 6,
          "head" => %{"ref" => "lcars/issue-42-engineer"}
        })

      opts =
        dispatch_opts(
          forge_opts: [
            _test_verdicts: %{"qualifier" => :approved, "reviewer" => :approved},
            _test_merge_result: {:error, {:http, 405, "Does not have enough approvals"}},
            _test_pull: %{"number" => 6, "state" => "open", "draft" => false, "mergeable" => true},
            _test_rerequested: ["qualifier"]
          ]
        )

      assert {:ok, {:spawned, _pod, "qualifier"}} = StepDispatcher.dispatch_review(pr, opts)
      refute_received {:merged, _}
    end

    # The forge re-requests ACCOUNTS: the juror is redispatched by its role, a human or any
    # login that is not a juror of the project is not a role to spawn.
    test "a re-requested ACCOUNT is redispatched as its role; a non-juror login is skipped" do
      pr = pr(%{"number" => 6, "head" => %{"ref" => "lcars/issue-42-engineer"}})

      opts =
        dispatch_opts(
          forge_opts: [
            _test_verdicts: %{"qualifier" => :approved, "reviewer" => :approved},
            _test_merge_result: {:error, {:http, 405, "Does not have enough approvals"}},
            _test_pull: %{"number" => 6, "state" => "open", "draft" => false, "mergeable" => true},
            _test_rerequested: ["lordzurp", "fleet_qualifier"]
          ]
        )

      assert {:ok, {:spawned, _pod, "qualifier"}} = StepDispatcher.dispatch_review(pr, opts)
    end

    test "merge failure + PR mergeable:true WITHOUT re-request → honest escalation (unliftable policy, no silent wedge)" do
      pr =
        pr(%{
          "requested_reviewers" => [%{"login" => "Qualifier"}, %{"login" => "Reviewer"}],
          "number" => 6
        })

      opts =
        dispatch_opts(
          forge_opts: [
            _test_verdicts: %{"qualifier" => :approved, "reviewer" => :approved},
            _test_merge_result: {:error, {:http, 405, "policy"}},
            _test_pull: %{"number" => 6, "state" => "open", "draft" => false, "mergeable" => true},
            _test_rerequested: []
          ]
        )

      assert {:skipped, {:merge_blocked_escalated, 6}} = StepDispatcher.dispatch_review(pr, opts)
    end

    # Inject full diagnostic shapes, including files/hunks and totals, so report rendering
    # as well as routing can consume them.
    defmodule AllSemanticProbe do
      def probe(_repo, _ref, _opts) do
        {:ok,
         %{
           files: %{
             "lib/a.ex" => %{
               hunks: [
                 %Fleet.Conflict.Hunk{
                   base_lines: [],
                   ours_lines: ["a"],
                   theirs_lines: ["b"],
                   start_line: 12,
                   type: :complex,
                   confidence: %Fleet.Conflict.ConfidenceScore{score: 10, label: :low},
                   explanation: "deux intentions distinctes",
                   trace: %Fleet.Conflict.DecisionTrace{
                     selected: :complex,
                     summary: "aucun motif trivial ne s'applique",
                     has_base: false
                   },
                   zdiff3: false
                 }
               ]
             }
           },
           totals: %{none_trivial?: true, total: 1, trivial: 0, complex: 1, writable: 0}
         }}
      end
    end

    defmodule AllWritableProbe do
      def probe(_repo, _ref, _opts) do
        {:ok,
         %{
           files: %{
             "lib/b.ex" => %{
               hunks: [
                 %Fleet.Conflict.Hunk{
                   base_lines: ["x"],
                   ours_lines: ["x", "y"],
                   theirs_lines: ["x"],
                   start_line: 3,
                   type: :one_side_change,
                   confidence: %Fleet.Conflict.ConfidenceScore{score: 90, label: :high},
                   explanation: "un seul cote a bouge",
                   trace: %Fleet.Conflict.DecisionTrace{
                     selected: :one_side_change,
                     summary: "la base prouve que seul `ours` a change",
                     has_base: true
                   },
                   zdiff3: false
                 }
               ]
             }
           },
           totals: %{all_writable?: true, total: 1, trivial: 1, complex: 0, writable: 1}
         }}
      end
    end

    defmodule BlindProbe do
      def probe(_repo, _ref, _opts), do: {:error, :cannot_diagnose}
    end

    defmodule ResolvingApplier do
      def apply(_repo, _ref, _opts), do: {:ok, :auto_resolved}
    end

    defp conflict_pr,
      do:
        pr(%{
          "requested_reviewers" => [%{"login" => "Qualifier"}, %{"login" => "Reviewer"}],
          "number" => 6,
          # Dispatch overwrites pr_base_branch from the PR object; configure the fixture there.
          "base" => %{"ref" => "main"}
        })

    defp conflict_opts(extra) do
      dispatch_opts(
        Keyword.merge(
          [
            forge_opts: [
              _test_verdicts: %{"qualifier" => :approved, "reviewer" => :approved},
              _test_merge_result: {:error, {:http, 405, "conflit"}},
              _test_pull: %{
                "number" => 6,
                "state" => "open",
                "draft" => false,
                "mergeable" => false,
                "head" => %{"sha" => @head_sha},
                "base" => %{"ref" => "main", "sha" => @base}
              }
            ]
          ],
          extra
        )
      )
    end

    # Observe diagnosis options independently from downstream fallback routing.
    defmodule DirCapturingProbe do
      def probe(_repo, _ref, opts) do
        send(self(), {:probe_opts, opts})
        {:error, :captured}
      end
    end

    # The conflict is read from the forge, on the PR's own base: no face is named, none touched
    # (the workshop face is a pod's repository, the code face the human's working tree).
    test "la BASE de la PR decide contre quoi son conflit est juge, sans aucune face" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_diagnosis?, true)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_diagnoser, DirCapturingProbe)

      ops_pr = Map.put(conflict_pr(), "base", %{"ref" => "ops"})
      _ = StepDispatcher.dispatch_review(ops_pr, conflict_opts([]))
      assert_received {:probe_opts, ops_opts}
      assert ops_opts == [base_branch: "ops"]

      # Include code as a counterexample so routing every PR to ops cannot pass.
      _ = StepDispatcher.dispatch_review(conflict_pr(), conflict_opts([]))
      assert_received {:probe_opts, code_opts}
      assert code_opts == [base_branch: "main"]
    end

    # The conflict_opts above carry no route: the producer's budget is unreadable there. These carry
    # one, and the PR's conflict passes so far, so the ladder's own stages are what decides.
    defp routed_conflict_opts(comments) do
      dispatch_opts(
        forge_opts: [
          _test_verdicts: %{"qualifier" => :approved, "reviewer" => :approved},
          _test_route: {:ok, {"g", "build"}},
          _test_merge_result: {:error, {:http, 405, "conflit"}},
          _test_comments: {:ok, comments},
          _test_pull: %{
            "number" => 6,
            "state" => "open",
            "draft" => false,
            "mergeable" => false,
            "head" => %{"sha" => @head_sha},
            "base" => %{"ref" => "main", "sha" => @base}
          }
        ]
      )
    end

    test "tier-0 : un conflit dont le moteur ne reconnait AUCUN hunk part au producteur, pas au chief" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_diagnosis?, true)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_exception_pass?, true)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_diagnoser, AllSemanticProbe)
      # The report is posted under the conflict resolver's identity: give it one.
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_resolver_role, "chief")
      Fleet.TestEnv.put_role_token!("chief", "CHIEF-TOKEN")

      assert {:ok, _} = StepDispatcher.dispatch_review(conflict_pr(), routed_conflict_opts([]))

      # The engine's report is still posted, and says where the conflict goes.
      assert_received {:conflict_reported, 6, report}
      assert report =~ "[conflict-engine:pr-6:all_semantic]"
      assert report =~ "part au producteur"

      # The pass dispatched is the producer's first round, not the chief's.
      assert_received {:spawned, _issue, _opts}
      assert_received {:conflict_marked, 6, body}
      assert body =~ Protocol.conflict_pass_marker(:rework, 6, 1, @base)
      assert body =~ "round 1/2"
      refute body =~ "[conflict-chief:"
      refute_received {:conflict_marked, 6, _}
    end

    test "tier-0 : aucun hunk reconnu, rounds du producteur epuises → la passe chief, puis rien d'autre" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_diagnosis?, true)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_exception_pass?, true)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_diagnoser, AllSemanticProbe)
      # A resolver role the bench's loader resolves, so the chief's pass can be dispatched.
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_resolver_role, "qualifier")

      comments = markers([{:rework, 1, @base}, {:rework, 2, @base}])

      assert {:ok, _} =
               StepDispatcher.dispatch_review(conflict_pr(), routed_conflict_opts(comments))

      assert_received {:spawned, _issue, _opts}
      assert_received {:conflict_marked, 6, body}
      assert body =~ Protocol.conflict_pass_marker(:chief, 6, 1, @base)
    end

    test "A1 : aucun hunk reconnu, rounds du producteur epuises, passe chief DESARMEE → escalade, AUCUN dispatch" do
      # Diagnosis and exception dispatch have independent flags.
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_diagnosis?, true)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_exception_pass?, false)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_diagnoser, AllSemanticProbe)

      comments = markers([{:rework, 1, @base}, {:rework, 2, @base}])

      # Capture only suppresses log output; its text is not asserted.
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:skipped, {:merge_blocked_escalated, 6}} =
                 StepDispatcher.dispatch_review(conflict_pr(), routed_conflict_opts(comments))
      end)

      refute_received {:spawned, _issue, _opts}
      refute_received {:conflict_marked, 6, _}
      assert_received {:merge_blocked_escalation, 42, _body}
    end

    test "tier-0 : un conflit TOUT-ECRIVABLE est resolu par le runtime, sans pod" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_diagnosis?, true)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_diagnoser, AllWritableProbe)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_applier, ResolvingApplier)

      # The injected applier permits exercising wiring without a real conflict worktree.
      assert {:ok, {:auto_resolved, 6}} =
               StepDispatcher.dispatch_review(conflict_pr(), conflict_opts([]))
    end

    test "A0 : sans jeton du rail MERGE, le rail conflit ne fait RIEN — il ne resout pas a moitie" do
      # Missing chief credentials stop the merge attempt before conflict diagnosis can be reached.
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_diagnosis?, true)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_diagnoser, AllWritableProbe)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_applier, ResolvingApplier)

      # Use a token directory containing only gatekeeper to force the missing-chief path.
      Fleet.TestEnv.put_env_restoring(
        :lcars_fleet,
        :credentials_role_tokens_dir,
        Fleet.TestEnv.tmp_path("lcars-gk-only")
      )

      Fleet.TestEnv.put_role_token!("gatekeeper", "GK-TOKEN")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :role_token_unavailable} =
                   StepDispatcher.dispatch_review(conflict_pr(), conflict_opts([]))
        end)

      # The error log must identify the missing role.
      assert log =~ "chief"
      assert log =~ "fail-closed"

      # These log refutes are not a direct spy on diagnosis/application calls.
      refute log =~ "auto-resolved"
      refute log =~ "conflict-engine:pr-6"
    end

    # Coverage gap: no discriminating unreadable-probe fallback test here.
    # It needs a fixture where legacy producer dispatch differs from direct escalation.

    test "flag OFF : le diagnoser n'est meme pas consulte (le defaut reste le chemin legacy)" do
      # This rejects auto-resolution with diagnosis disabled; it does not directly observe probe calls.
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_diagnosis?, false)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_diagnoser, AllWritableProbe)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_applier, ResolvingApplier)

      refute match?(
               {:ok, {:auto_resolved, 6}},
               StepDispatcher.dispatch_review(conflict_pr(), conflict_opts([]))
             )
    end
  end

  # cyclops#310, 2026-10-23: three conflicts on PR #317, each resolved, then main moved on again.
  # The PR-lifetime count read the three as a budget spent without convergence and escalated a
  # conflict nobody had tried yet, with nothing the architect could do about it.
  describe "a conflict's budget belongs to the conflict, not to the PR" do
    @other String.duplicate("c", 40)

    defp episode_opts(comments, contains, extra \\ []) do
      dispatch_opts(
        forge_opts:
          [
            _test_verdicts: %{"qualifier" => :approved, "reviewer" => :approved},
            _test_route: {:ok, {"g", "build"}},
            _test_merge_result: {:error, {:http, 405, "Please try again later"}},
            _test_comments: {:ok, comments},
            _test_contains: contains,
            _test_pull: %{
              "number" => 6,
              "state" => "open",
              "draft" => false,
              "mergeable" => false,
              "head" => %{"sha" => @head_sha},
              "base" => %{"ref" => "main", "sha" => @base}
            }
          ] ++ extra
      )
    end

    defp approved_pr,
      do: pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}, %{"login" => "Reviewer"}]})

    defp sha(i), do: String.duplicate(Integer.to_string(i), 40)

    test "the passes of a PR's earlier conflicts, recorded before bases were, leave the budget whole" do
      legacy =
        for sig <-
              ~w([conflict-rework:pr-6:round-1] [conflict-rework:pr-6:round-2] [conflict-chief:pr-6:round-1]),
            do: %{"body" => "⚠\n\n" <> sig}

      assert {:ok, _} = StepDispatcher.dispatch_review(approved_pr(), episode_opts(legacy, %{}))

      assert_received {:spawned, _, _}
      assert_received {:conflict_marked, 6, body}
      assert body =~ Protocol.conflict_pass_marker(:rework, 6, 1, @base)
      assert body =~ "round 1/2"
    end

    test "passes whose base the head holds are closed: main moved on, the new conflict starts whole" do
      comments = markers([{:rework, 1, @other}, {:rework, 2, @other}, {:chief, 1, @other}])

      assert {:ok, _} =
               StepDispatcher.dispatch_review(
                 approved_pr(),
                 episode_opts(comments, %{@other => {:ok, true}})
               )

      assert_received {:conflict_marked, 6, body}
      assert body =~ Protocol.conflict_pass_marker(:rework, 6, 1, @base)
    end

    test "an open pass spends one round: the next one is round 2/2, on the same conflict" do
      comments = markers([{:rework, 1, @other}])

      assert {:ok, _} = StepDispatcher.dispatch_review(approved_pr(), episode_opts(comments, %{}))

      assert_received {:conflict_marked, 6, body}
      assert body =~ Protocol.conflict_pass_marker(:rework, 6, 2, @base)
      assert body =~ "round 2/2"
    end

    test "passes whose base the head lacks spend the budget: the conflict that does not converge escalates" do
      comments = markers([{:rework, 1, @base}, {:rework, 2, @base}, {:chief, 1, @base}])

      assert {:skipped, {:merge_blocked_escalated, 6}} =
               StepDispatcher.dispatch_review(approved_pr(), episode_opts(comments, %{}))

      refute_received {:spawned, _, _}
      assert_received {:merge_blocked_escalation, 42, body}
      assert body =~ "ce conflit-ci ne converge pas"
      assert body =~ "conflit git avec `main`"
      assert body =~ "[merge-blocked-escalation:pr-6:conflict:bbbbbbbb]"
      refute body =~ "Please try again later"
    end

    test "the producer's budget spent, the chief's pass runs, and is recorded once dispatched" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_conflict_resolver_role, "qualifier")
      comments = markers([{:rework, 1, @other}, {:rework, 2, @other}])

      assert {:ok, _} = StepDispatcher.dispatch_review(approved_pr(), episode_opts(comments, %{}))

      assert_received {:spawned, _, _}
      assert_received {:conflict_marked, 6, body}
      assert body =~ Protocol.conflict_pass_marker(:chief, 6, 1, @base)
    end

    test "a pass that did not run is not recorded: an undispatchable chief keeps its budget" do
      comments = markers([{:rework, 1, @other}, {:rework, 2, @other}])

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:skipped, {:merge_blocked_escalated, 6}} =
                 StepDispatcher.dispatch_review(approved_pr(), episode_opts(comments, %{}))
      end)

      refute_received {:conflict_marked, 6, _}
      assert_received {:merge_blocked_escalation, 42, body}
      assert body =~ "la passe chief n'a pas pu être lancée"
    end

    test "a head that already holds its base's tip is no conflict: nothing is dispatched" do
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:skipped, {:conflict_unconfirmed, 6}} =
                 StepDispatcher.dispatch_review(
                   approved_pr(),
                   episode_opts([], %{@base => {:ok, true}})
                 )
      end)

      refute_received {:spawned, _, _}
      refute_received {:conflict_marked, 6, _}
      refute_received {:merge_blocked_escalation, _, _}
    end

    test "a pass whose base left the base branch's history is closed, without counting as resolved" do
      comments = markers([{:rework, 1, @other}, {:rework, 2, @other}, {:chief, 1, @other}])

      assert {:ok, _} =
               StepDispatcher.dispatch_review(
                 approved_pr(),
                 episode_opts(comments, %{{@base, @other} => {:error, {:http, 404, %{}}}})
               )

      assert_received {:conflict_marked, 6, body}
      assert body =~ Protocol.conflict_pass_marker(:rework, 6, 1, @base)
    end

    test "an integration the forge cannot read is not one: the pass stays open" do
      comments = markers([{:rework, 1, @other}, {:rework, 2, @other}, {:chief, 1, @other}])

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:skipped, {:merge_blocked_escalated, 6}} =
                 StepDispatcher.dispatch_review(
                   approved_pr(),
                   episode_opts(comments, %{@other => {:error, :boom}})
                 )
      end)

      refute_received {:spawned, _, _}
    end

    test "the ceiling stops a PR its siblings keep overtaking, once it has resolved six conflicts" do
      comments = markers(for i <- 1..6, do: {:rework, 1, sha(i)})
      held = Map.new(1..6, &{sha(&1), {:ok, true}})

      assert {:skipped, {:merge_blocked_escalated, 6}} =
               StepDispatcher.dispatch_review(approved_pr(), episode_opts(comments, held))

      refute_received {:spawned, _, _}
      assert_received {:merge_blocked_escalation, 42, body}
      assert body =~ "elle a déjà résolu 6 conflit(s) (plafond 6)"
      assert body =~ "[merge-blocked-escalation:pr-6:conflict:ceiling-6]"
    end

    test "the ceiling is checked when a conflict opens, never in the middle of one" do
      comments = markers(for(i <- 1..6, do: {:rework, 1, sha(i)}) ++ [{:rework, 1, @other}])
      held = Map.new(1..6, &{sha(&1), {:ok, true}})

      assert {:ok, _} =
               StepDispatcher.dispatch_review(approved_pr(), episode_opts(comments, held))

      assert_received {:conflict_marked, 6, body}
      assert body =~ Protocol.conflict_pass_marker(:rework, 6, 2, @base)
    end
  end
end
