defmodule Fleet.Pilot.Poller.LeaseWaitFlapTest do
  @moduledoc """
  Runs the lease over successive ticks against a forge that keeps each ticket's labels and
  dependencies, and counts its label writes and dependency reads. A waiting ticket's wait label
  must change with the reason it waits, not with the seats that free and fill again: a blocked
  ticket on a project whose capacity oscillates used to alternate wait/capacity and wait/depends
  on every tick (#223: about a thousand label events in two days).

  Capacity is set by open-PR seats of tickets outside the listing, under max_fan 2. The forge
  applies the wait/ scope's exclusivity: adding a wait label replaces the previous one, as Gitea
  does, so the listing of the next tick carries what the previous tick wrote.
  """
  # Serialized: max_fan is global application configuration.
  use ExUnit.Case, async: false

  alias Fleet.Pilot.Poller.Lease
  alias Fleet.TestEnv

  @repo "fleet/flap"
  @max_fan 2

  defmodule Forge do
    @moduledoc false
    # Labels and dependencies live in the test process's dictionary: the lease calls the forge
    # from that process.

    def issue_dependencies(_repo, n, _opts) do
      bump(:reads, n)

      case Process.get({__MODULE__, :deps, n}, []) do
        {:error, _} = err -> err
        deps -> {:ok, deps}
      end
    end

    def route_from_labels(_labels), do: :none

    def add_label(_repo, n, label, _opts) do
      bump(:writes, n)
      send(self(), {:add_label, n, label})

      kept =
        if String.starts_with?(label, "wait/"),
          do: Enum.reject(labels(n), &String.starts_with?(&1, "wait/")),
          else: labels(n)

      Process.put({__MODULE__, :labels, n}, Enum.uniq(kept ++ [label]))
      {:ok, :added}
    end

    def remove_label(_repo, n, label, _opts) do
      bump(:writes, n)
      send(self(), {:remove_label, n, label})
      Process.put({__MODULE__, :labels, n}, List.delete(labels(n), label))
      {:ok, :removed}
    end

    def labels(n), do: Process.get({__MODULE__, :labels, n}, [])
    def count(kind, n), do: Process.get({__MODULE__, kind, n}, 0)

    defp bump(kind, n), do: Process.put({__MODULE__, kind, n}, count(kind, n) + 1)
  end

  defmodule Dispatcher do
    @moduledoc false
    def dispatch_issue(payload, _opts) do
      send(self(), {:dispatched, get_in(payload, ["issue", "number"])})
      {:ok, {:spawned, "pod", "engineer"}}
    end
  end

  setup do
    TestEnv.put_env_restoring(:lcars_fleet, :pilot_max_fan, @max_fan)
    :ok
  end

  defp blocked_by_open(n, blocker) do
    Process.put({Forge, :deps, n}, [%{"number" => blocker, "state" => "open"}])
  end

  defp close_blockers(n) do
    closed = Enum.map(Process.get({Forge, :deps, n}, []), &Map.put(&1, "state", "closed"))
    Process.put({Forge, :deps, n}, closed)
  end

  defp listed(n) do
    %{"number" => n, "labels" => Enum.map(Forge.labels(n), &%{"name" => &1})}
  end

  # One poller tick over these tickets; `seats` is how many seats are free when it begins.
  defp tick(numbers, seats) do
    occupied = MapSet.new(Enum.take(900..914, @max_fan - seats))

    Lease.process_issues(
      Enum.map(numbers, &listed/1),
      occupied,
      [forge_client: Forge, repo: @repo, forge_opts: []],
      %Lease.Seams{
        forge: Forge,
        repo: @repo,
        forge_opts: [],
        workflow_map_loader: nil,
        incident_fun: fn _, _, _, _ -> :ok end,
        dispatcher: Dispatcher
      }
    )
  end

  # full, one seat, full, one seat… — `n` ticks, beginning full.
  defp oscillating(n), do: for(i <- 1..n, do: if(rem(i, 2) == 1, do: 0, else: 1))

  describe "criterion 1 — a blocked ticket does not flap with the capacity" do
    test "a bare ticket with an open blocker: one wait write over N oscillating ticks" do
      blocked_by_open(10, 7)
      n = 8

      Enum.each(oscillating(n), &tick([10], &1))

      writes = Forge.count(:writes, 10)

      assert writes <= 1,
             "#{writes} wait writes over #{n} ticks of oscillating capacity — the label flaps"

      assert Forge.labels(10) == ["wait/depends"]
      refute_received {:dispatched, 10}
    end

    test "the free seat taken by a lower ticket each time: still one write" do
      blocked_by_open(10, 7)

      # 5 below it starts on every tick that has a seat; its run then sits outside the listing.
      Enum.each(oscillating(8), fn seats -> tick([5, 10], seats) end)

      assert Forge.count(:writes, 10) <= 1
      assert Forge.labels(10) == ["wait/depends"]
    end

    test "a full project from start to end of tick reads no dependency of a diagnosed ticket" do
      blocked_by_open(10, 7)
      tick([10, 11], 0)
      reads = Forge.count(:reads, 10) + Forge.count(:reads, 11)

      Enum.each(1..5, fn _ -> tick([10, 11], 0) end)

      assert Forge.count(:reads, 10) + Forge.count(:reads, 11) == reads,
             "a full tick re-read the dependencies of tickets already diagnosed"

      assert Forge.labels(10) == ["wait/depends"]
      assert Forge.labels(11) == ["wait/capacity"]
    end
  end

  describe "criterion 2 — the blocker closes" do
    test "a seat free at the next tick: the ticket starts and loses wait/depends" do
      blocked_by_open(10, 7)
      tick([10], 0)
      assert Forge.labels(10) == ["wait/depends"]

      close_blockers(10)
      tick([10], 1)

      assert_received {:dispatched, 10}
      assert Forge.labels(10) == []
    end

    test "the free seat goes to a lower ticket: wait/depends turns into wait/capacity" do
      blocked_by_open(10, 7)
      tick([10], 0)
      assert Forge.labels(10) == ["wait/depends"]

      close_blockers(10)
      # Still full the whole tick: the diagnosis may stay (it is not re-read).
      tick([10], 0)
      assert Forge.labels(10) == ["wait/depends"]

      # One seat at the start, taken by 5 (lower number): 10 meets a full project again.
      tick([5, 10], 1)

      assert_received {:dispatched, 5}
      refute_received {:dispatched, 10}
      assert Forge.labels(10) == ["wait/capacity"]

      # And it starts on the next seat.
      tick([10], 1)
      assert_received {:dispatched, 10}
      assert Forge.labels(10) == []
    end

    test "the blocker still open when the seat goes to a lower ticket: no write" do
      blocked_by_open(10, 7)
      tick([10], 0)
      writes = Forge.count(:writes, 10)

      tick([5, 10], 1)

      assert Forge.count(:writes, 10) == writes
      assert Forge.labels(10) == ["wait/depends"]
    end

    test "an unreadable answer on that tick keeps wait/depends rather than guessing" do
      blocked_by_open(10, 7)
      tick([10], 0)
      Process.put({Forge, :deps, 10}, {:error, :timeout})

      tick([5, 10], 1)

      assert Forge.labels(10) == ["wait/depends"]
    end
  end

  describe "criterion 3 — capacity alone" do
    test "a ticket with no blocker on a full project carries wait/capacity, then starts" do
      tick([20], 0)
      assert Forge.labels(20) == ["wait/capacity"]

      tick([20], 0)
      assert Forge.count(:writes, 20) == 1

      tick([20], 1)
      assert_received {:dispatched, 20}
      assert Forge.labels(20) == []
    end

    test "an unreadable answer on a first pass names capacity, the one certain reason" do
      Process.put({Forge, :deps, 20}, {:error, :timeout})
      tick([20], 0)

      assert Forge.labels(20) == ["wait/capacity"]
    end
  end

  describe "criterion 4 — order and seats unchanged" do
    test "ascending numbers take the seats, a blocked one gives its place to the next" do
      blocked_by_open(11, 7)

      tally = tick([13, 12, 11], 1)

      assert tally.dispatched == 1
      assert_received {:dispatched, 12}
      refute_received {:dispatched, 11}
      refute_received {:dispatched, 13}
      assert Forge.labels(11) == ["wait/depends"]
      assert Forge.labels(13) == ["wait/capacity"]
    end
  end
end
