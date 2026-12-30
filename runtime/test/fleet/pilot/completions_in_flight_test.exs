defmodule Fleet.Pilot.CompletionsInFlightTest do
  @moduledoc """
  A completion owns its ticket and its pod for exactly as long as it runs: registered at the
  start, gone when it returns, when it raises, and when its process dies.
  """
  use ExUnit.Case, async: false

  alias Fleet.Pilot.CompletionsInFlight
  alias Fleet.Test.CompletionHolder

  setup do
    CompletionHolder.ensure_registry()
  end

  test "while it runs, its ticket and its pod are in flight; after it returns, neither is" do
    me = self()

    result =
      CompletionsInFlight.track("fleet/demo", 61, "fleet-demo-issue-61-engineer", fn ->
        send(
          me,
          {:inside, CompletionsInFlight.ticket_refs("fleet/demo"),
           CompletionsInFlight.pod?("fleet-demo-issue-61-engineer")}
        )

        :published
      end)

    assert result == :published
    assert_received {:inside, refs, true}
    assert MapSet.member?(refs, {"fleet/demo", :issue, 61})

    refute MapSet.member?(
             CompletionsInFlight.ticket_refs("fleet/demo"),
             {"fleet/demo", :issue, 61}
           )

    refute CompletionsInFlight.pod?("fleet-demo-issue-61-engineer")
  end

  test "a completion that raises leaves too" do
    assert_raise RuntimeError, fn ->
      CompletionsInFlight.track("fleet/demo", 62, "pod-62", fn -> raise "boom" end)
    end

    refute CompletionsInFlight.pod?("pod-62")
    assert CompletionsInFlight.ticket_refs("fleet/demo") == MapSet.new()
  end

  test "a completion whose process dies leaves with it" do
    holder = CompletionHolder.hold("fleet/demo", 63, "pod-63")
    assert CompletionsInFlight.pod?("pod-63")
    ref = Process.monitor(holder)
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^ref, :process, ^holder, :killed}

    # The registry removes a dead process's keys asynchronously.
    assert Enum.any?(1..50, fn _ ->
             Process.sleep(10)
             not CompletionsInFlight.pod?("pod-63")
           end)
  end

  test "refs are those of the repository asked, nothing else" do
    holder = CompletionHolder.hold("fleet/autre", 7, "pod-autre-7")
    assert CompletionsInFlight.ticket_refs("fleet/demo") == MapSet.new()

    assert CompletionsInFlight.ticket_refs("fleet/autre") ==
             MapSet.new([{"fleet/autre", :issue, 7}])

    CompletionHolder.release(holder)
  end

  test "past its CEILING a completion holds nothing, and says so" do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_completion_ceiling_ms, -1)
    holder = CompletionHolder.hold_unchecked("fleet/demo", 64, "pod-64")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        refute CompletionsInFlight.pod?("pod-64")
        assert CompletionsInFlight.ticket_refs("fleet/demo") == MapSet.new()
      end)

    assert log =~ "past its ceiling"
    CompletionHolder.release(holder)
  end

  test "no pod named, no pod in flight" do
    refute CompletionsInFlight.pod?(nil)
  end
end
