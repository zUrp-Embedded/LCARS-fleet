defmodule Fleet.Pilot.StepDispatcher.ReviewLifecycle.Remediation.ConflictLadderTest do
  use ExUnit.Case, async: true

  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Remediation.ConflictLadder

  defp diag(totals), do: %{files: %{}, totals: totals}

  describe "tier0_decision (pure routing)" do
    test "no hunk recognised -> :report_to_producer — reported, then the producer's rounds, not the chief" do
      totals = %{trivial: 0, complex: 2, total: 2, all_trivial?: false, none_trivial?: true}

      # The pure router only names the route; the dispatch it leads to is tested through
      # dispatch_review (merge_failure_dispatch_test.exs).
      assert ConflictLadder.tier0_decision(diag(totals)) == :report_to_producer
    end

    test "all-WRITABLE -> :apply (auto-resolve)" do
      totals = %{
        trivial: 2,
        complex: 0,
        total: 2,
        writable: 2,
        all_trivial?: true,
        all_writable?: true,
        none_trivial?: false
      }

      assert ConflictLadder.tier0_decision(diag(totals)) == :apply
    end

    test "all-trivial but NOT all-writable -> :fall_through, not :apply" do
      # Trivial classification alone does not authorize machine writes; this tests only routing.
      totals = %{
        trivial: 2,
        complex: 0,
        total: 2,
        writable: 0,
        all_trivial?: true,
        all_writable?: false,
        none_trivial?: false
      }

      assert ConflictLadder.tier0_decision(diag(totals)) == :fall_through
    end

    test "mixed -> :fall_through (producer conflict-rework)" do
      totals = %{
        trivial: 1,
        complex: 1,
        total: 2,
        writable: 1,
        all_trivial?: false,
        all_writable?: false,
        none_trivial?: false
      }

      assert ConflictLadder.tier0_decision(diag(totals)) == :fall_through
    end

    test "no conflicts -> :fall_through" do
      totals = %{
        trivial: 0,
        complex: 0,
        total: 0,
        writable: 0,
        all_trivial?: false,
        all_writable?: false,
        none_trivial?: false
      }

      assert ConflictLadder.tier0_decision(diag(totals)) == :fall_through
    end
  end

  describe "exception_stage_decision (tier-2 gate before the arch)" do
    test "no gatekeeper pass yet -> :dispatch" do
      assert ConflictLadder.exception_stage_decision({:ok, 0}) == :dispatch
    end

    test "gatekeeper already tried -> :escalate" do
      assert ConflictLadder.exception_stage_decision({:ok, 1}) == :escalate
    end

    test "unreadable count -> :escalate (never a blind loop)" do
      assert ConflictLadder.exception_stage_decision({:error, :boom}) == :escalate
    end
  end

  describe "ledger/2 — the conflict in progress, read from the PR's markers and head" do
    alias Fleet.Forge.Protocol
    alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Ctx

    @x String.duplicate("1", 40)
    @y String.duplicate("2", 40)
    @head String.duplicate("a", 40)

    # `held` answers by `{ref, sha}`, or by `sha` for the head. Unnamed, the head holds nothing and
    # the base branch's history holds every base.
    defmodule ThreadForge do
      def get_pull(_repo, _n, opts), do: Keyword.fetch!(opts, :pull)
      def list_comments(_repo, _n, opts), do: Keyword.fetch!(opts, :comments)

      def contains_commit(_repo, ref, sha, opts) do
        send(self(), {:contains, ref, sha})
        held = Keyword.fetch!(opts, :held)
        head? = ref == String.duplicate("a", 40)

        cond do
          Map.has_key?(held, {ref, sha}) -> Map.fetch!(held, {ref, sha})
          head? -> Map.get(held, sha, {:ok, false})
          true -> {:ok, true}
        end
      end
    end

    defp ledger(bodies, held, pull \\ nil) do
      pull =
        pull ||
          {:ok, %{"head" => %{"sha" => @head}, "base" => %{"sha" => @y, "ref" => "main"}}}

      thread = if is_list(bodies), do: {:ok, Enum.map(bodies, &%{"body" => &1})}, else: bodies

      ctx = %Ctx{
        forge: ThreadForge,
        loader: nil,
        workflow_map_loader: nil,
        spawner: nil,
        task_queue: nil,
        resolver: nil,
        repo: "fleet/p",
        wake_recovery: nil,
        opts: [],
        forge_opts: [pull: pull, comments: thread, held: held]
      }

      ConflictLadder.ledger(31, ctx)
    end

    defp m(stage, round, base), do: Protocol.conflict_pass_marker(stage, 31, round, base)

    test "a pass closes once the head holds its base; the one it does not hold stays open" do
      assert {:ok, l} = ledger([m(:rework, 1, @x), m(:chief, 1, @y)], %{@x => {:ok, true}})

      assert %{rework: 0, chief: 1, resolved: 1, episodes: 1, base: @y, branch: "main"} = l
      assert l.head == @head
      assert l.episode == "22222222"
      refute l.base_held?
      assert_received {:contains, @head, @x}
    end

    test "a head that holds the base's tip says so: the forge's flag is not a conflict against it" do
      assert {:ok, %{base_held?: true}} = ledger([], %{@y => {:ok, true}})
    end

    test "legacy markers are closed, and each counts as one resolved conflict toward the ceiling" do
      assert {:ok, %{rework: 0, chief: 0, resolved: 0, legacy: 2, episodes: 2}} =
               ledger(["[conflict-rework:pr-31:round-1]", "[conflict-chief:pr-31:round-1]"], %{})

      # The only read is the head against the base's tip: a legacy marker has no base to read.
      assert_received {:contains, @head, @y}
      refute_received {:contains, _, _}
    end

    test "an unknown base never closes: it was not recorded, its integration cannot be shown" do
      assert {:ok, %{rework: 1}} = ledger([m(:rework, 1, :unknown)], %{})
    end

    test "a base out of the base branch's history closes its pass, without resolving it" do
      assert {:ok, %{rework: 0, stale: 1, resolved: 0, episodes: 0}} =
               ledger([m(:rework, 1, @x)], %{{@y, @x} => {:ok, false}})
    end

    test "a base the forge no longer knows (404) left the history; another failure keeps it open" do
      assert {:ok, %{rework: 0, stale: 1}} =
               ledger([m(:rework, 1, @x)], %{{@y, @x} => {:error, {:http, 404, %{}}}})

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, %{rework: 1, stale: 0}} =
                 ledger([m(:rework, 1, @x)], %{{@y, @x} => {:error, :timeout}})
      end)
    end

    test "another PR's markers are not this PR's — pr-3 is not pr-31, nor pr-311" do
      bodies = [
        Protocol.conflict_pass_marker(:rework, 3, 1, @x),
        Protocol.conflict_pass_marker(:rework, 311, 1, @x),
        m(:rework, 1, @x)
      ]

      assert {:ok, %{rework: 1}} = ledger(bodies, %{})
    end

    test "the same marker quoted twice is one pass" do
      assert {:ok, %{rework: 1}} =
               ledger([m(:rework, 1, @x), "l'arch cite #{m(:rework, 1, @x)}"], %{})
    end

    test "an integration the head cannot be read for leaves its passes open, logged" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, %{rework: 2, resolved: 0}} =
                   ledger([m(:rework, 1, @x), m(:rework, 2, @x)], %{@x => {:error, :boom}})
        end)

      assert log =~ "is unreadable"
    end

    test "a PR without a head SHA, or an unreadable thread, is an error — never an empty ledger" do
      assert {:error, :no_head_sha} = ledger([], %{}, {:ok, %{}})
      assert {:error, :boom} = ledger({:error, :boom}, %{})
    end

    test "a PR read that gives no base tip records the next pass under an unknown base" do
      assert {:ok, %{base: :unknown, base_held?: false, branch: "la base"}} =
               ledger([], %{}, {:ok, %{"head" => %{"sha" => @head}}})
    end
  end
end
