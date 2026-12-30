defmodule Fleet.Pilot.Poller.ReconciliationBudgetTest do
  @moduledoc """
  The per-ticket reclaim budget. Beta, 2026-10-04: the judge of basilisk PR #402 died at each
  launch for the same reason, and each reclaim of its orphan lock launched it again — 165 times
  in four hours. A lock with no live pod is reclaimed at most twice an hour; past that it is kept
  until the hour has passed, and the log says once when, and how to re-dispatch now.

  Most cases call `reconcile/6` directly in the test process, which holds the count as the
  poller's process does, with the suspect already confirmed so every call acts; the last one goes
  through a real Poller and its two-tick grace. Serialized: the Poller bench is shared.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Fleet.Forge.PayloadFixture
  alias Fleet.Pilot.Poller
  alias Fleet.Pilot.Poller.Reconciliation
  alias Fleet.Pilot.Poller.Reconciliation.Seams

  @repo "o/r"
  @ref {@repo, :issue, 8}

  defmodule Forge do
    def remove_label(_r, n, l, _o) do
      send(self(), {:remove_label, n, l})
      {:ok, :removed}
    end

    def stop_stopwatch(_r, _n, _o), do: :ok
  end

  defmodule FailingForge do
    def remove_label(_r, n, l, _o) do
      send(self(), {:remove_label, n, l})
      {:error, :forge_down}
    end

    def stop_stopwatch(_r, _n, _o), do: :ok
  end

  defmodule NoPods do
    def list_pods, do: []
  end

  defmodule LivePod do
    # A pod of the ticket's number, alive, without a pulled task: the lock is orphaned all the same.
    def list_pods, do: [%{pod_id: "o-r-issue-8-engineer"}]
  end

  defmodule TqIdle do
    def list_active, do: []
    def pod_active_issue_id(_), do: {:ok, nil}
    def pod_status(_), do: {:ok, nil}
  end

  defp issue(labels),
    do: PayloadFixture.issue(number: 8, body: "x", label_names: labels, assignee_logins: ["h"])

  defp pass(spawner, labels \\ ["lcars-in-flight"], forge \\ Forge) do
    seams = %Seams{
      forge: forge,
      spawner: spawner,
      task_queue: TqIdle,
      repo: @repo,
      forge_opts: []
    }

    pods = Reconciliation.snapshot_pods(spawner)

    capture_log(fn ->
      Reconciliation.reconcile([issue(labels)], [], MapSet.new(), MapSet.new([@ref]), seams, pods)
    end)
  end

  test "no live pod: reclaimed twice, KEPT the third time — said once, with when and the way out" do
    for _ <- 1..2 do
      pass(NoPods)
      assert_received {:remove_label, 8, "lcars-in-flight"}
    end

    log = pass(NoPods)
    refute_received {:remove_label, 8, _}
    assert log =~ "o/r#8 KEPT"
    assert log =~ ~r/re-dispatched in about 6\d min/
    assert log =~ "Remove `lcars-in-flight` from o/r#8 to re-dispatch it now"

    # Orphaned again at every pass: kept, and not said again.
    log = pass(NoPods)
    refute_received {:remove_label, 8, _}
    refute log =~ "KEPT"
  end

  test "the hour passes while kept: reclaimed again by itself, and the next hold is said again" do
    for _ <- 1..3, do: pass(NoPods)
    flush_removals()

    # The count the poller's process holds, as if both reclaims were more than an hour ago.
    old = System.monotonic_time(:millisecond) - 3_700_000
    Process.put({Reconciliation, :reclaims, @ref}, [old, old])

    pass(NoPods)
    assert_received {:remove_label, 8, "lcars-in-flight"}

    pass(NoPods)
    assert_received {:remove_label, 8, "lcars-in-flight"}

    log = pass(NoPods)
    refute_received {:remove_label, 8, _}
    assert log =~ "o/r#8 KEPT"
  end

  test "a kept lock stays a confirmed suspect (re-read at every pass); expired counts are dropped" do
    seams = %Seams{forge: Forge, spawner: NoPods, task_queue: TqIdle, repo: @repo, forge_opts: []}

    run = fn labels ->
      Reconciliation.reconcile([issue(labels)], [], MapSet.new(), MapSet.new([@ref]), seams, [])
    end

    capture_log(fn ->
      for _ <- 1..2, do: run.(["lcars-in-flight"])
      assert MapSet.member?(run.(["lcars-in-flight"]), @ref)
    end)

    # Both reclaims more than an hour ago, and the ticket no longer locked: nothing is kept for it.
    old = System.monotonic_time(:millisecond) - 3_700_000
    Process.put({Reconciliation, :reclaims, @ref}, [old, old])
    run.([])
    assert Process.get({Reconciliation, :reclaims, @ref}) == nil
    assert Process.get({Reconciliation, :held, @ref}) == nil
  end

  test "released by hand, then no live pod again: kept at once (the hour is not over), SAID again" do
    for _ <- 1..3, do: pass(NoPods)
    flush_removals()

    # The human removed the label: no lock, no orphan — the hold is forgotten.
    pass(NoPods, [])
    refute_received {:remove_label, 8, _}

    log = pass(NoPods)
    refute_received {:remove_label, 8, _}
    assert log =~ "o/r#8 KEPT"
  end

  test "a LIVE pod of the ticket does not spend the budget: its lock is reclaimed every time" do
    for _ <- 1..4 do
      log = pass(LivePod)
      assert_received {:remove_label, 8, "lcars-in-flight"}
      refute log =~ "KEPT"
    end
  end

  test "a removal the forge refused is no reclaim: it spends nothing, and is tried again" do
    for _ <- 1..3 do
      pass(NoPods, ["lcars-in-flight"], FailingForge)
      assert_received {:remove_label, 8, "lcars-in-flight"}
    end

    for _ <- 1..2 do
      pass(NoPods)
      assert_received {:remove_label, 8, "lcars-in-flight"}
    end
  end

  test "a PR's lock (the judge's) has its own budget" do
    pr = PayloadFixture.pull(number: 402, label_names: ["lcars-in-flight"])
    ref = {@repo, :pr, 402}
    seams = %Seams{forge: Forge, spawner: NoPods, task_queue: TqIdle, repo: @repo, forge_opts: []}

    removals =
      for _ <- 1..3 do
        capture_log(fn ->
          Reconciliation.reconcile([], [pr], MapSet.new(), MapSet.new([ref]), seams, [])
        end)

        receive do
          {:remove_label, 402, _} -> :removed
        after
          0 -> :kept
        end
      end

    assert removals == [:removed, :removed, :kept]
  end

  # Through a real Poller: the count must live where the reconciliation runs, across ticks and
  # through the two-tick grace (StepStubSpawner lists no pod; the stub forge keeps the label on).
  test "through the Poller: two reclaims over the ticks, then none" do
    issues = [
      PayloadFixture.issue(
        number: 8,
        body: "x",
        label_names: ["lcars-in-flight"],
        assignee_logins: ["lordzurp"]
      )
    ]

    {name, pid} = Fleet.Pilot.PollerBench.start_step_poller({:ok, issues})

    capture_log(fn -> for _ <- 1..8, do: Poller.force_poll(name) end)
    GenServer.stop(pid)

    assert count_removals(8) == 2
  end

  defp count_removals(n, acc \\ 0) do
    receive do
      {:remove_label, ^n, "lcars-in-flight"} -> count_removals(n, acc + 1)
    after
      0 -> acc
    end
  end

  defp flush_removals do
    receive do
      {:remove_label, _, _} -> flush_removals()
    after
      0 -> :ok
    end
  end
end
