defmodule Fleet.Spawner.WakeBootingPodTest do
  @moduledoc """
  A pod still in its boot answers no call: its wake is `:ok` (its launch's own kick delivers the
  queued order), and its dispatch is not reported « BUT wake UNREACHABLE ». Beta, 2026-11-09/10:
  345 such warnings, about one per spawn, each a pod still cloning. A pod past its boot that does
  not answer is still reported.

  The pods are stand-ins registered in `Fleet.Spawner.Registry` with the card a real pod posts
  (`Fleet.Spawner.Pod.publish_card/2`), and that never answer a call.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Fleet.Pilot.DispatcherBench

  alias Fleet.Pilot.StepDispatcher

  @pod_id "lordzurp-lcars-test-engineer"

  defmodule SpawnerOverRegistry do
    @moduledoc false
    # Spawns nothing (the stand-in is already registered); wakes through the real Fleet.Spawner.
    def spawn_pod(_profile, issue_id, _opts) do
      send(self(), {:spawned, issue_id})
      {:ok, self()}
    end

    def wake_pod(pod_id), do: Fleet.Spawner.wake_pod(pod_id)
    def kill_pod(_pod_id), do: :ok
  end

  # A registered process carrying `card`, deaf to every call, released when the test ends.
  defp stand_in(card) do
    pid = registered(card)
    on_exit(fn -> release(pid) end)
    pid
  end

  # A process registered under @pod_id with `card`, deaf to every message — calls and stops alike.
  # Its registration's outcome comes back whatever it is: a refusal fails the test with its reason
  # (`{:already_registered, holder}` names who still holds the name), not with an empty mailbox.
  defp registered(card) do
    test = self()

    pid =
      spawn(fn ->
        case Registry.register(Fleet.Spawner.Registry, @pod_id, %{card: card}) do
          {:ok, _} ->
            send(test, {:registered, self(), :ok})
            deaf()

          refused ->
            send(test, {:registered, self(), refused})
        end
      end)

    assert_receive {:registered, ^pid, outcome}
    assert outcome == :ok, "the stand-in could not register #{@pod_id}: #{inspect(outcome)}"
    pid
  end

  defp deaf do
    receive do
      :never_sent -> :ok
    end
  end

  # Returns once `pid` is dead, so the next test registers its stand-in under the same name. A
  # stop that is only sent returns while its holder may still run — still alive, it keeps the
  # name, and the next `Registry.register` is refused (run 7014 on main, 213a9d547). The kill does
  # not depend on the holder's cooperation, and a dead holder no longer counts: the registry takes
  # back the name of a dead process at the next registration.
  defp release(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    end
  end

  # The witness of `release/1`: a holder deaf to a stop message — the extreme of a stand-in still
  # running when the next test starts. Released as `on_exit` releases it, it leaves the name to the
  # next stand-in.
  test "a released holder leaves the name to the next stand-in, however late it would leave" do
    holder = registered(%{pod_id: @pod_id, phase: :monitoring})
    release(holder)

    stand_in(%{pod_id: @pod_id, phase: :projecting})
  end

  test "wake_pod on a pod in its boot → :ok at once, without calling it" do
    stand_in(%{pod_id: @pod_id, phase: :projecting})

    {micros, result} = :timer.tc(fn -> Fleet.Spawner.wake_pod(@pod_id) end)
    assert result == :ok
    # pod_info would have waited its 5 s for an answer that never comes.
    assert micros < 1_000_000
  end

  test "a dispatch onto a pod in its boot is a clean spawn — no « wake UNREACHABLE »" do
    stand_in(%{pod_id: @pod_id, phase: :launching})

    log =
      capture_log(fn ->
        assert {:ok, {:spawned, @pod_id, "engineer"}} =
                 StepDispatcher.dispatch_issue(
                   eng_issue(),
                   dispatch_opts(spawner: SpawnerOverRegistry)
                 )
      end)

    refute log =~ "UNREACHABLE"
  end

  test "INVERSE TWIN — a pod past its boot that does not answer is still reported unreachable" do
    stand_in(%{pod_id: @pod_id, phase: :monitoring})

    log =
      capture_log(fn ->
        assert {:error, {:wake_unreached, @pod_id, "engineer", :unreachable}} =
                 StepDispatcher.dispatch_issue(
                   eng_issue(),
                   dispatch_opts(spawner: SpawnerOverRegistry)
                 )
      end)

    assert log =~ "BUT wake UNREACHABLE"
  end
end
