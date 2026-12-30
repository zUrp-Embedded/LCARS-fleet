# The bench's forge without the dependency read: a seam that predates it.
defmodule Fleet.Pilot.DispatcherBench.NoDependencyForge do
  @moduledoc false
  for {name, arity} <- Fleet.Pilot.DispatcherBench.StubForge.__info__(:functions),
      name != :issue_dependencies do
    args = Macro.generate_arguments(arity, __MODULE__)

    def unquote(name)(unquote_splicing(args)),
      do: Fleet.Pilot.DispatcherBench.StubForge.unquote(name)(unquote_splicing(args))
  end
end

defmodule Fleet.Pilot.StepDispatcher.ReviewLifecycle.CiRedParkedTest do
  @moduledoc """
  A CI-red escalation (`:ci_red_unchanged`, `:ci_red_loop`, `:ci_red_infra`) is parked while the
  PR's ticket declares an OPEN blocker on the forge, and comes back unchanged once it is closed.

  Ticket #124 — cyclops#534 (issue #533), red on a job whose package the Raspberry Pi archive had
  dropped; the fix was #536, and the edge « #533 depends on #536 » was on the forge. The rail
  re-emitted `:ci_red_unchanged` about every 5 minutes on the same head: a label and an
  arbitration mandate each time.
  """
  # Shared fixtures use a global role-token directory; keep access serialized.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Fleet.Pilot.DispatcherBench

  alias Fleet.Labels
  alias Fleet.Pilot.Poller.Admission
  alias Fleet.Pilot.Poller.Lease
  alias Fleet.Pilot.StepDispatcher

  @sha "abcdef0123456789abcdef0123456789abcdef01"
  @infra_log "E: Failed to fetch http://deb.debian.org/debian/Packages.xz  Hash Sum mismatch\n"
  @awaits_arch Labels.awaits_arch()

  @open [%{"number" => 536, "state" => "open"}]
  @closed [%{"number" => 536, "state" => "closed"}]

  defp red_opts(extra_forge, extra) do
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
            {:ok, [%{"id" => 2093, "event" => "pull_request", "conclusion" => "failure"}]}
          end,
          run_jobs_fun: fn _repo, _run, _o ->
            {:ok, [%{"id" => 7001, "name" => "pi-camera", "conclusion" => "failure"}]}
          end,
          job_logs_fun: fn _repo, 7001, _o -> {:ok, @infra_log} end,
          rerun_fun: fn _repo, _id, _scope, _o -> {:ok, :rerun} end,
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

  defp marker(body, ago_sec) do
    at = DateTime.utc_now() |> DateTime.add(-ago_sec, :second) |> DateTime.to_iso8601()
    %{"body" => body, "created_at" => at}
  end

  # The situation that leads to each class, as `Remediation.ci_red_step` reads it.
  defp situation(:ci_red_unchanged) do
    {[
       _test_comments:
         {:ok, [%{"body" => "[ci-rerun:pr-6:abcdef01]"}, %{"body" => "[ci-red:pr-6:abcdef01]"}]}
     ], []}
  end

  defp situation(:ci_red_loop) do
    {[
       _test_comments:
         {:ok, [%{"body" => "[ci-red:pr-6:11111111]"}, %{"body" => "[ci-red:pr-6:22222222]"}]}
     ], []}
  end

  # Both paced re-runs spent, still infrastructure.
  defp situation(:ci_red_infra_exhausted) do
    {[
       _test_comments:
         {:ok,
          [
            marker("[ci-infra:pr-6:abcdef01]", 3 * 3600),
            marker("[ci-infra-rerun-1:pr-6:abcdef01]", 2 * 3600),
            marker("[ci-infra-rerun-2:pr-6:abcdef01]", 60)
          ]}
     ], []}
  end

  # The forge refuses the first paced re-run.
  defp situation(:ci_red_infra_refused) do
    {[_test_comments: {:ok, [marker("[ci-infra:pr-6:abcdef01]", 20 * 60)]}],
     [rerun_fun: fn _repo, _id, _scope, _o -> {:error, {:http, 403, "forbidden"}} end]}
  end

  @situations [:ci_red_unchanged, :ci_red_loop, :ci_red_infra_exhausted, :ci_red_infra_refused]

  defp opts_for(situation, dependencies) do
    {forge, extra} = situation(situation)
    red_opts([{:_test_dependencies, dependencies} | forge], extra)
  end

  defp review(opts), do: StepDispatcher.dispatch_review(pr(%{"number" => 6}), opts)

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end

  # The escalation body of a ticket with no blocker at all: today's behaviour.
  defp baseline_body(situation) do
    assert {:skipped, {:merge_blocked_escalated, 6}} = review(opts_for(situation, {:ok, []}))
    assert_received {:merge_blocked_escalation, 42, body}
    flush()
    body
  end

  defp refute_escalated do
    refute_received {:merge_blocked_escalation, _, _}
    refute_received {:added_label, _, @awaits_arch}
    refute_received {:removed_label, _}
  end

  defp parked_passes(situation, passes) do
    capture_log(fn ->
      for _ <- 1..passes do
        assert {:skipped, {:ci_red_parked, 536}} = review(opts_for(situation, {:ok, @open}))
        refute_escalated()
      end
    end)
  end

  # One pass of the poller's PR path: the dispatch, then its wait-label convergence on #42.
  defp admit(opts), do: Admission.admit(fn -> review(opts) end, opts, 42, nil, Lease.zero_tally())

  defp parked_traces(log), do: length(Regex.scan(~r/PARKED/, log))

  describe "parked behind an open blocker" do
    for situation <- @situations do
      @situation situation

      test "#{situation}: no escalation over several passes, one trace" do
        log = parked_passes(@situation, 4)

        assert parked_traces(log) == 1
        assert log =~ "PR lordzurp/lcars-test#6"
        assert log =~ "abcdef01"
        assert log =~ "#536"
      end

      test "#{situation}: the blocker closed, the next pass escalates as today" do
        expected = baseline_body(@situation)
        _ = parked_passes(@situation, 2)

        assert {:skipped, {:merge_blocked_escalated, 6}} =
                 review(opts_for(@situation, {:ok, @closed}))

        assert_received {:merge_blocked_escalation, 42, body}
        assert body == expected
        assert_received {:added_label, 42, @awaits_arch}
      end
    end

    test "the first open blocker parks; a closed one beside it holds nothing" do
      deps = {:ok, @closed ++ [%{"number" => 540, "state" => "open"}]}

      capture_log(fn ->
        assert {:skipped, {:ci_red_parked, 540}} = review(opts_for(:ci_red_unchanged, deps))
      end)

      refute_escalated()
    end

    test "another blocker on the same head is traced again — once" do
      other = {:ok, [%{"number" => 537, "state" => "open"}]}

      log =
        capture_log(fn ->
          for _ <- 1..2, do: review(opts_for(:ci_red_unchanged, {:ok, @open}))
          for _ <- 1..2, do: review(opts_for(:ci_red_unchanged, other))
        end)

      assert parked_traces(log) == 2
    end
  end

  describe "no blocker, or only closed ones: today's path" do
    for situation <- @situations do
      @situation situation

      test "#{situation}: closed blockers only escalate exactly as with none" do
        expected = baseline_body(@situation)

        assert {:skipped, {:merge_blocked_escalated, 6}} =
                 review(opts_for(@situation, {:ok, @closed}))

        assert_received {:merge_blocked_escalation, 42, ^expected}
      end
    end
  end

  describe "unreadable dependencies escalate" do
    for {name, answer} <- [
          forge_error: {:error, {:http, 500, "boom"}},
          unexpected_shape: {:ok, %{"unexpected" => true}},
          unexpected_entries: {:ok, ["536"]}
        ] do
      @answer answer

      test "#{name}: escalated, the unreadable read logged" do
        expected = baseline_body(:ci_red_unchanged)

        log =
          capture_log(fn ->
            assert {:skipped, {:merge_blocked_escalated, 6}} =
                     review(opts_for(:ci_red_unchanged, @answer))
          end)

        assert_received {:merge_blocked_escalation, 42, ^expected}
        assert log =~ "UNREADABLE"
      end
    end

    test "a forge seam without the dependency read escalates" do
      capture_log(fn ->
        assert {:skipped, {:merge_blocked_escalated, 6}} =
                 review(
                   Keyword.put(
                     opts_for(:ci_red_unchanged, {:ok, @open}),
                     :forge_client,
                     Fleet.Pilot.DispatcherBench.NoDependencyForge
                   )
                 )
      end)

      assert_received {:merge_blocked_escalation, 42, _}
    end
  end

  describe "nothing false on the forge" do
    test "the parked wait writes no label and no comment; the resumed escalation its own" do
      opts = opts_for(:ci_red_unchanged, {:ok, @open})

      capture_log(fn ->
        for _ <- 1..3 do
          {_tally, false} = admit(opts)
        end
      end)

      assert Labels.wait_for({:ci_red_parked, 536}) == nil
      refute_received {:added_label, _, _}
      refute_received {:removed_label, _}
      refute_received {:merge_blocked_escalation, _, _}

      released = opts_for(:ci_red_unchanged, {:ok, @closed})
      _ = admit(released)

      assert_received {:added_label, 42, @awaits_arch}
      assert_received {:merge_blocked_escalation, 42, _}
    end
  end

  describe "the architect is told how to park" do
    for situation <- [:ci_red_unchanged, :ci_red_loop, :ci_red_infra_exhausted] do
      @situation situation

      test "#{situation}: the escalation text names the dependency gesture" do
        body = baseline_body(@situation)

        assert body =~ "`dependency_add`"
        assert body =~ "`depends_on` d'`issue_create`"
        assert body =~ "l'escalade CI rouge est garée tant que ce bloqueur reste ouvert"
        assert body =~ "revient à sa fermeture"
      end
    end
  end
end
