defmodule Fleet.Pilot.Poller.LeaseWaitTest do
  @moduledoc """
  Checks that a tick converges each listed ticket's wait label through the lease, on
  every path that reaches Admission: dispatched, refused for a dependency, engaged,
  open PR, at capacity. The number and current wait must come from the listed issue
  (captured shape), not from the dispatch wrapper, which nests it under "issue".
  Forge writes are observed as messages; the dispatcher result is set per test.
  """
  use ExUnit.Case, async: true

  alias Fleet.Forge.PayloadFixture
  alias Fleet.Pilot.Poller.Lease

  @repo "fleet/demo"

  defmodule Forge do
    # #10 blocked by an OPEN #7 ; #20 blocked by a CLOSED #8 ; any other ticket has no edge.
    def issue_dependencies(_repo, 10, _opts),
      do: {:ok, [PayloadFixture.issue(number: 7, state: "open")]}

    def issue_dependencies(_repo, 20, _opts),
      do: {:ok, [PayloadFixture.issue(number: 8, state: "closed")]}

    def issue_dependencies(_repo, _n, _opts), do: {:ok, []}

    def route_from_labels(_labels), do: :none

    def add_label(repo, n, label, _opts) do
      send(self(), {:add_label, repo, n, label})
      {:ok, :added}
    end

    def remove_label(repo, n, label, _opts) do
      send(self(), {:remove_label, repo, n, label})
      {:ok, :removed}
    end
  end

  # The lease calls the dispatcher in the test process: the result is read from its dictionary.
  defmodule Dispatcher do
    def dispatch_issue(payload, _opts) do
      send(self(), {:dispatched, get_in(payload, ["issue", "number"])})
      Process.get(:dispatch_result, {:ok, {:spawned, "pod", "engineer"}})
    end
  end

  defp seams do
    %Lease.Seams{
      forge: Forge,
      repo: @repo,
      forge_opts: [],
      workflow_map_loader: nil,
      incident_fun: fn _, _, _, _ -> :ok end,
      dispatcher: Dispatcher
    }
  end

  defp opts, do: [forge_client: Forge, repo: @repo, forge_opts: []]

  defp issue(n, labels), do: PayloadFixture.issue(number: n, label_names: labels)

  defp run(issues, pr_ids \\ MapSet.new()),
    do: Lease.process_issues(issues, pr_ids, opts(), seams())

  # Open-PR seats of tickets outside the listing: 15 is the max_fan ceiling, so every
  # queued candidate meets a full project whatever the configured budget.
  defp full_project, do: MapSet.new(900..914)

  defp refute_label_write do
    refute_received {:add_label, _, _, _}
    refute_received {:remove_label, _, _, _}
  end

  describe "the dispatch path" do
    test "a ticket whose blockers all closed starts, and loses its wait/depends" do
      tally = run([issue(20, ["wait/depends"])])

      assert tally.dispatched == 1
      assert_received {:dispatched, 20}
      assert_received {:remove_label, @repo, 20, "wait/depends"}
      refute_received {:add_label, _, _, _}
    end

    test "a ticket that starts with no wait label gets no label write" do
      run([issue(30, [])])

      assert_received {:dispatched, 30}
      refute_label_write()
    end

    test "a dispatch error neither lays nor lifts a wait label — the :keep rule" do
      Process.put(:dispatch_result, {:error, :spawn_failed})

      tally = run([issue(20, ["wait/depends"]), issue(30, [])])

      assert tally.errors == 2
      assert_received {:dispatched, 20}
      assert_received {:dispatched, 30}
      refute_label_write()
    end
  end

  describe "the dependency refusal" do
    test "a ticket held by an open blocker, with no wait yet, gets wait/depends" do
      run([issue(10, [])])

      refute_received {:dispatched, 10}
      assert_received {:add_label, @repo, 10, "wait/depends"}
      refute_received {:remove_label, _, _, _}
    end

    test "the same ticket already carrying wait/depends gets no write on the next tick" do
      run([issue(10, ["wait/depends"])])

      refute_received {:dispatched, 10}
      refute_label_write()
    end
  end

  describe "the other paths sharing the lease" do
    test "an engaged ticket that advances loses a stale wait label, on its own number" do
      run([issue(40, [Fleet.Labels.in_flight(), "wait/depends"])])

      assert_received {:dispatched, 40}
      assert_received {:remove_label, @repo, 40, "wait/depends"}
      refute_received {:add_label, _, _, _}
    end

    test "an open-PR ticket loses a stale wait label" do
      run([issue(50, ["wait/depends"])], MapSet.new([50]))

      refute_received {:dispatched, 50}
      assert_received {:remove_label, @repo, 50, "wait/depends"}
      refute_received {:add_label, _, _, _}
    end

    test "a capacity refusal lays wait/capacity on a bare ticket" do
      run([issue(60, [])], full_project())

      refute_received {:dispatched, 60}
      assert_received {:add_label, @repo, 60, "wait/capacity"}
    end

    test "a capacity refusal on a ticket already carrying wait/capacity writes nothing" do
      run([issue(60, ["wait/capacity"])], full_project())

      refute_received {:dispatched, 60}
      refute_label_write()
    end
  end
end
