defmodule Fleet.Pilot.Poller.ReconciliationCompletionInFlightTest do
  @moduledoc """
  A ticket whose completion is still publishing keeps its lock, and its pod is not reaped — even
  when the task queue says `:completed` and the pod is gone. Replays beta, teenastro#61,
  2026-10-18: the lock was taken back during the publication, the ticket re-dispatched, and the
  new incarnation moved the workspace being fetched to its morgue (`{:unsafe_path, …/tree}`).
  """
  use ExUnit.Case, async: false

  alias Fleet.Forge.PayloadFixture
  alias Fleet.Pilot.Poller
  alias Fleet.Pilot.PollerBench.{StepStubForge, StepStubLoader}
  alias Fleet.Test.CompletionHolder

  @repo "lordzurp/lcars-test"
  @pod "lordzurp-lcars-test-issue-61-engineer"

  defmodule GoneSpawner do
    @moduledoc false
    def spawn_pod(_profile, _issue_id, _opts), do: {:ok, self()}
    def list_pods, do: []
    def wake_pod(_pod_id), do: :ok
  end

  defmodule IdleSpawner do
    @moduledoc false
    def spawn_pod(_profile, _issue_id, _opts), do: {:ok, self()}
    def list_pods, do: [%{pod_id: "lordzurp-lcars-test-issue-61-engineer"}]
    def wake_pod(_pod_id), do: :ok
    # The kill runs in the poller: the test is reached by its registered name.
    def kill_pod(pod_id) do
      send(:reconciliation_in_flight_test, {:killed, pod_id})
      :ok
    end
  end

  defmodule CompletedQueue do
    @moduledoc false
    # The result was submitted: the queue no longer counts the task as the lock's owner.
    def pod_status(_pod_id), do: {:ok, :idle}
    def pod_active_issue_id(_pod_id), do: {:ok, nil}
    def list_active, do: []
  end

  setup do
    Process.register(self(), :reconciliation_in_flight_test)
    CompletionHolder.ensure_registry()
  end

  defp run_two_ticks(spawner, issues) do
    name = :"P_inflight_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      Poller.start_link(
        name: name,
        human: "lordzurp",
        start_tick?: false,
        protection_reconciler: fn _repo, _opts -> :ok end,
        architect_keeper: fn _repo, _opts -> {:ok, :stub} end,
        step_dispatch?: true,
        forge_client: StepStubForge,
        forge_opts: [_test_issues: {:ok, issues}, _test_pulls: {:ok, []}, _test_pid: self()],
        loader: StepStubLoader,
        spawner: spawner,
        task_queue: CompletedQueue
      )

    Poller.force_poll(name)
    Poller.force_poll(name)
    GenServer.stop(pid)
  end

  defp locked_61,
    do: [PayloadFixture.issue(number: 61, state: "open", label_names: ["lcars-in-flight"])]

  test "a completion still publishing keeps its ticket's lock across two ticks, its pod gone" do
    holder = CompletionHolder.hold(@repo, 61, @pod)
    run_two_ticks(GoneSpawner, locked_61())
    refute_received {:remove_label, 61, "lcars-in-flight"}
    CompletionHolder.release(holder)
  end

  test "INVERSE TWIN — once the completion has left, the orphan lock is taken back as before" do
    run_two_ticks(GoneSpawner, locked_61())
    assert_received {:remove_label, 61, "lcars-in-flight"}
  end

  test "a pod whose completion is still publishing is not reaped, though nothing locks it" do
    holder = CompletionHolder.hold(@repo, 61, @pod)
    run_two_ticks(IdleSpawner, [])
    refute_received {:killed, @pod}
    CompletionHolder.release(holder)
  end

  test "INVERSE TWIN — the same idle, unlocked pod without a completion IS reaped" do
    run_two_ticks(IdleSpawner, [])
    assert_received {:killed, @pod}
  end
end
