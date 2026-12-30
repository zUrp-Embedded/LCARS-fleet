defmodule Fleet.Pilot.Poller.ReconciliationAwaitedPullTest do
  @moduledoc """
  A pending admission is AWAITED while its pod boots and for a bounded wait after the launch of its
  agent: during that wait its lock is not reclaimed. Replays als-app#167 (beta, 2026-11-10): a
  qualifier still cloning had its PR lock reclaimed 70 s after its spawn, and its ticket re-dispatched
  every 90 s while it judged.

  Elapsed time is simulated: the broker is a real `TaskQueue.Server`, read through a proxy that ages
  its enqueue instants by the scenario's clock, and the pod's phase and launch come from the same
  clock. Each pass is a Poller tick (30 s); the suspects one pass returns are the next one's prior.
  """
  use ExUnit.Case, async: false

  alias Fleet.Forge.PayloadFixture
  alias Fleet.Pilot.Poller.Reconciliation
  alias Fleet.Pilot.Poller.Reconciliation.Seams
  alias Fleet.TaskQueue

  @repo "o/r"
  @pod_id "o-r-issue-7-engineer"
  @server :reconciliation_awaited_pull_tq
  @clock :reconciliation_awaited_pull_clock
  @tick_ms 30_000

  # The scenario: elapsed ms since the enqueue, and when the pod's agent is launched (nil: never,
  # the pod keeps booting).
  defp elapsed, do: Agent.get(@clock, & &1.elapsed)
  defp launch_ms, do: Agent.get(@clock, & &1.launch_ms)

  defmodule Tq do
    @moduledoc false
    @server :reconciliation_awaited_pull_tq
    @clock :reconciliation_awaited_pull_clock

    def pod_status(pod_id), do: TaskQueue.pod_status(@server, pod_id)
    def pod_active_issue_id(pod_id), do: TaskQueue.pod_active_issue_id(@server, pod_id)

    def list_active do
      elapsed = Agent.get(@clock, & &1.elapsed)

      for item <- TaskQueue.list_active(@server),
          do: %{item | enqueued_at: DateTime.add(item.enqueued_at, -elapsed, :millisecond)}
    end
  end

  defmodule Spawner do
    @moduledoc false
    @clock :reconciliation_awaited_pull_clock

    def list_pods do
      %{elapsed: elapsed, launch_ms: launch_ms} = Agent.get(@clock, & &1)

      if is_integer(launch_ms) and elapsed >= launch_ms do
        launched_at = DateTime.add(DateTime.utc_now(), launch_ms - elapsed, :millisecond)
        [%{pod_id: "o-r-issue-7-engineer", phase: :monitoring, launched_at: launched_at}]
      else
        # A pod busy in its boot: listed from its card, as Fleet.Spawner.list_pods does.
        [%{pod_id: "o-r-issue-7-engineer", phase: :projecting, unreachable: true}]
      end
    end

    def kill_pod(_pod_id), do: :ok
  end

  defmodule Forge do
    @moduledoc false
    def remove_label(_repo, n, label, _opts) do
      send(:reconciliation_awaited_pull_test, {:remove_label, n, label})
      {:ok, :removed}
    end

    def stop_stopwatch(_repo, _n, _opts), do: :ok
  end

  setup do
    start_supervised!({TaskQueue.Server, name: @server, topic: "fleet.events.test.awaited_pull"})

    start_supervised!(%{
      id: @clock,
      start: {Agent, :start_link, [fn -> %{elapsed: 0, launch_ms: nil} end, [name: @clock]]}
    })

    Process.register(self(), :reconciliation_awaited_pull_test)
    {:ok, item} = TaskQueue.enqueue(@server, @pod_id, %{issue_id: "issue-7", brief: "the order"})
    %{item: item}
  end

  defp seams,
    do: %Seams{forge: Forge, spawner: Spawner, task_queue: Tq, repo: @repo, forge_opts: []}

  defp issues,
    do: [PayloadFixture.issue(number: 7, body: "x", label_names: ["lcars-in-flight"])]

  # Plays one pass per tick at elapsed 0, 30 s, … up to `until_ms`; returns the elapsed instant of
  # the first lock reclaim, or nil.
  defp play_ticks(until_ms, launch_ms) do
    Agent.update(@clock, &%{&1 | launch_ms: launch_ms})

    Enum.reduce_while(0..div(until_ms, @tick_ms), MapSet.new(), fn tick, prior ->
      Agent.update(@clock, &%{&1 | elapsed: tick * @tick_ms})
      pods = Reconciliation.snapshot_pods(Spawner)
      suspects = Reconciliation.reconcile(issues(), [], MapSet.new(), prior, seams(), pods)

      receive do
        {:remove_label, 7, "lcars-in-flight"} -> {:halt, {:reclaimed_at, elapsed()}}
      after
        0 -> {:cont, suspects}
      end
    end)
    |> case do
      {:reclaimed_at, ms} -> ms
      %MapSet{} -> nil
    end
  end

  test "SLOW START — booting 2 min, launched, pulled at 3 min: the lock is never reclaimed, " <>
         "and the order the agent pulls is the one enqueued",
       %{item: item} do
    assert play_ticks(180_000, 120_000) == nil,
           "the lock of a pod still starting was reclaimed — its ticket would be re-dispatched"

    # Nothing re-dispatched: the broker still holds the one order, and that is what the agent pulls.
    assert [%{id: id}] = TaskQueue.list_active(@server)
    assert id == item.id
    assert {:ok, %{id: ^id, state: :assigned}} = TaskQueue.get_for_pod(@server, @pod_id)
    assert elapsed() == 180_000
    assert launch_ms() == 120_000
  end

  test "AGENT NEVER PULLS — the lock is reclaimed 10 min after the launch, not before, " <>
         "within the two-tick confirmation" do
    # Launched at 1 min: awaited until 11 min, suspected then, reclaimed at the next tick.
    reclaimed_at = play_ticks(20 * 60_000, 60_000)

    assert is_integer(reclaimed_at), "an admission never pulled kept its lock for good"
    assert reclaimed_at > 60_000 + 600_000
    assert reclaimed_at <= 60_000 + 600_000 + 2 * @tick_ms
  end

  test "BOOT NEVER ENDS — the wait is bounded by the 30 min boot ceiling" do
    reclaimed_at = play_ticks(40 * 60_000, nil)

    assert is_integer(reclaimed_at), "a pod stuck in its boot kept its lock for good"
    assert reclaimed_at > 1_800_000
    assert reclaimed_at <= 1_800_000 + 2 * @tick_ms
  end
end
