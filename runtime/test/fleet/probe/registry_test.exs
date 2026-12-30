defmodule Fleet.Probe.RegistryTest do
  @moduledoc """
  The probe list on an isolated registry with an injected clock: the verbs, the named refusals
  of a deposit, expiry checked on read (150 s, orders leaving with the probe), the delivery of an
  order to an open call, and the result that takes it out of `pending`.
  """
  use ExUnit.Case, async: true

  alias Fleet.Probe.Registry

  import ExUnit.CaptureLog

  @by "lcars-fleet-architect-0d"

  setup do
    {:ok, clock} = Agent.start_link(fn -> 1_000_000 end)
    reg = start_supervised!({Registry, name: nil, clock: fn -> Agent.get(clock, & &1) end})
    {:ok, reg: reg, clock: clock}
  end

  defp advance(clock, ms), do: Agent.update(clock, &(&1 + ms))

  defp call(reg, name, results \\ [], wait_ms \\ 0),
    do: Registry.poll(reg, name, %{"hostname" => name}, results, wait_ms)

  defp entry(reg, name), do: Enum.find(Registry.list(reg), &(&1.name == name))

  describe "a call" do
    test "puts the probe in the list with its description and the runtime's clock", ctx do
      assert {:ok, []} = call(ctx.reg, "pi-bench")

      assert %{
               description: %{"hostname" => "pi-bench"},
               seen_at_ms: 1_000_000,
               expires_at_ms: 1_150_000,
               pending: [],
               results: []
             } = entry(ctx.reg, "pi-bench")
    end

    test "a later call refreshes the description and the time", ctx do
      call(ctx.reg, "pi")
      advance(ctx.clock, 40_000)
      Registry.poll(ctx.reg, "pi", %{"v" => 2}, [], 0)

      assert %{description: %{"v" => 2}, seen_at_ms: 1_040_000, expires_at_ms: 1_190_000} =
               entry(ctx.reg, "pi")
    end

    test "64 probes at most: the 65th name is refused, a known one still calls", ctx do
      for i <- 1..64, do: assert({:ok, []} = call(ctx.reg, "p#{i}"))
      assert {:error, :too_many_probes} = call(ctx.reg, "p65")
      assert {:ok, []} = call(ctx.reg, "p1")
    end
  end

  describe "enqueue/5 — the deposit, with named refusals" do
    test "the five verbs of D7 are admitted, and nothing else", ctx do
      call(ctx.reg, "pi")
      assert Registry.verbs() == ~w(start stop restart status update)

      for verb <- Registry.verbs() do
        assert {:ok, %{verb: ^verb, args: %{}, id: id}} =
                 Registry.enqueue(ctx.reg, "pi", verb, %{}, @by)

        assert is_binary(id) and id != ""
      end

      for verb <- ["reboot", "new", "say", "attach", "credentials", "", :status, nil] do
        assert {:error, :unknown_verb} = Registry.enqueue(ctx.reg, "pi", verb, %{}, @by)
      end
    end

    test "an unknown name is refused as such", ctx do
      assert {:error, :unknown_probe} = Registry.enqueue(ctx.reg, "nowhere", "status", %{}, @by)
    end

    test "an expired name is refused as expired, then forgotten", ctx do
      call(ctx.reg, "pi")
      advance(ctx.clock, 150_000)
      assert {:error, :probe_expired} = Registry.enqueue(ctx.reg, "pi", "status", %{}, @by)
      assert {:error, :unknown_probe} = Registry.enqueue(ctx.reg, "pi", "status", %{}, @by)
    end

    test "args must be a small JSON object", ctx do
      call(ctx.reg, "pi")
      assert {:error, :bad_args} = Registry.enqueue(ctx.reg, "pi", "status", "x", @by)
      assert {:error, :bad_args} = Registry.enqueue(ctx.reg, "pi", "status", %{"b" => {1}}, @by)

      big = %{"blob" => String.duplicate("a", 5_000)}
      assert {:error, :bad_args} = Registry.enqueue(ctx.reg, "pi", "update", big, @by)
      assert {:ok, _} = Registry.enqueue(ctx.reg, "pi", "update", %{"ref" => "main"}, @by)
    end

    test "16 pending orders at most", ctx do
      call(ctx.reg, "pi")
      for _ <- 1..16, do: assert({:ok, _} = Registry.enqueue(ctx.reg, "pi", "status", %{}, @by))
      assert {:error, :queue_full} = Registry.enqueue(ctx.reg, "pi", "status", %{}, @by)
    end
  end

  describe "the giver of an order" do
    test "is kept in the pending entry and in the result, never sent to the probe", ctx do
      call(ctx.reg, "pi")
      {:ok, %{id: id} = order} = Registry.enqueue(ctx.reg, "pi", "restart", %{}, @by)
      {:ok, %{id: id2}} = Registry.enqueue(ctx.reg, "pi", "status", %{}, "human")

      assert %{pending: [%{id: ^id, ordered_by: @by}, %{id: ^id2, ordered_by: "human"}]} =
               entry(ctx.reg, "pi")

      assert {:ok, [^order, delivered]} = call(ctx.reg, "pi")
      refute Map.has_key?(order, :ordered_by) or Map.has_key?(delivered, :ordered_by)

      call(ctx.reg, "pi", [%{id: id, ok: true, sortie: ""}])
      assert %{results: [%{id: ^id, ordered_by: @by}]} = entry(ctx.reg, "pi")
    end

    test "each deposit writes one log line: probe, verb, id and giver", ctx do
      call(ctx.reg, "pi")

      log =
        capture_log([level: :info], fn ->
          {:ok, %{id: id}} = Registry.enqueue(ctx.reg, "pi", "restart", %{}, @by)
          send(self(), {:id, id})
        end)

      assert_received {:id, id}
      assert [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ "Probe: order"))
      assert line =~ "order #{id} restart deposited for probe pi by #{@by}"
    end

    test "a refused order writes no line", ctx do
      log =
        capture_log([level: :info], fn ->
          assert {:error, :unknown_probe} = Registry.enqueue(ctx.reg, "pi", "restart", %{}, @by)
        end)

      refute log =~ "Probe: order"
    end

    test "an order without a giver is not deposited", ctx do
      call(ctx.reg, "pi")

      for by <- [nil, ""] do
        assert_raise FunctionClauseError, fn ->
          Registry.enqueue(ctx.reg, "pi", "restart", %{}, by)
        end
      end

      assert %{pending: []} = entry(ctx.reg, "pi")
    end
  end

  describe "expiry — checked on read, 150 s after the last call" do
    test "served at 149.999 s, gone at 150 s, with its orders", ctx do
      call(ctx.reg, "pi")
      {:ok, _} = Registry.enqueue(ctx.reg, "pi", "restart", %{}, @by)

      advance(ctx.clock, 149_999)
      assert %{pending: [%{verb: "restart"}]} = entry(ctx.reg, "pi")

      advance(ctx.clock, 1)
      assert Registry.list(ctx.reg) == []
    end

    test "a probe calling again after expiry starts with an empty queue", ctx do
      call(ctx.reg, "pi")
      {:ok, _} = Registry.enqueue(ctx.reg, "pi", "restart", %{}, @by)
      advance(ctx.clock, 200_000)

      assert {:ok, []} = call(ctx.reg, "pi")
      assert %{pending: []} = entry(ctx.reg, "pi")
    end

    test "only the stale entry leaves", ctx do
      call(ctx.reg, "old")
      advance(ctx.clock, 100_000)
      call(ctx.reg, "new")
      advance(ctx.clock, 60_000)

      assert [%{name: "new"}] = Registry.list(ctx.reg)
    end
  end

  describe "delivery and results" do
    test "an order is delivered once, then stays pending until its result", ctx do
      call(ctx.reg, "pi")
      {:ok, %{id: id} = order} = Registry.enqueue(ctx.reg, "pi", "status", %{}, @by)
      assert Map.keys(order) |> Enum.sort() == [:args, :id, :verb]

      assert {:ok, [^order]} = call(ctx.reg, "pi")
      assert %{pending: [%{id: ^id, delivered_at_ms: 1_000_000}]} = entry(ctx.reg, "pi")

      # Never twice: replaying a restart because an answer got lost would restart twice.
      assert {:ok, []} = call(ctx.reg, "pi")

      advance(ctx.clock, 3_000)
      assert {:ok, []} = call(ctx.reg, "pi", [%{id: id, ok: true, sortie: "active"}])

      assert %{
               pending: [],
               results: [
                 %{id: ^id, verb: "status", ok: true, sortie: "active", received_at_ms: 1_003_000}
               ]
             } = entry(ctx.reg, "pi")
    end

    test "a result for no pending order is dropped", ctx do
      call(ctx.reg, "pi")
      call(ctx.reg, "pi", [%{id: "gone", ok: false, sortie: ""}])
      assert %{results: []} = entry(ctx.reg, "pi")
    end

    test "the 10 latest results are kept, newest first", ctx do
      call(ctx.reg, "pi")

      ids =
        for _ <- 1..12 do
          {:ok, %{id: id}} = Registry.enqueue(ctx.reg, "pi", "status", %{}, @by)
          call(ctx.reg, "pi")
          call(ctx.reg, "pi", [%{id: id, ok: true, sortie: ""}])
          id
        end

      assert Enum.map(entry(ctx.reg, "pi").results, & &1.id) ==
               ids |> Enum.reverse() |> Enum.take(10)
    end

    test "an order deposited during an open call answers it in well under a second", ctx do
      call(ctx.reg, "pi")
      task = Task.async(fn -> {call(ctx.reg, "pi", [], 10_000), System.monotonic_time()} end)
      wait_until_open(ctx.reg, "pi")

      t0 = System.monotonic_time()
      {:ok, order} = Registry.enqueue(ctx.reg, "pi", "restart", %{}, @by)
      {{:ok, orders}, t1} = Task.await(task, 5_000)

      assert orders == [order]
      assert System.convert_time_unit(t1 - t0, :native, :millisecond) < 1_000
    end

    test "an open call without order comes back empty when its wait runs out", ctx do
      t0 = System.monotonic_time(:millisecond)
      assert {:ok, []} = call(ctx.reg, "pi", [], 200)
      assert System.monotonic_time(:millisecond) - t0 >= 200
    end

    test "a newer call of the same name releases the older one with []", ctx do
      task = Task.async(fn -> call(ctx.reg, "pi", [], 10_000) end)
      wait_until_open(ctx.reg, "pi")

      assert {:ok, []} = call(ctx.reg, "pi", [], 0)
      assert {:ok, []} = Task.await(task, 1_000)
    end

    test "a caller that died leaves its order undelivered for the next call", ctx do
      {pid, mref} = spawn_monitor(fn -> call(ctx.reg, "pi", [], 10_000) end)
      wait_until_open(ctx.reg, "pi")
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^mref, :process, _, _}

      # The registry handles the :DOWN before this call: its mailbox is ordered.
      _ = Registry.list(ctx.reg)
      {:ok, order} = Registry.enqueue(ctx.reg, "pi", "start", %{}, @by)
      assert %{pending: [%{delivered_at_ms: nil}]} = entry(ctx.reg, "pi")
      assert {:ok, [^order]} = call(ctx.reg, "pi")
    end
  end

  # The open call is registered once the registry has a waiter for `name`; its state is the
  # only witness of that, and :sys.get_state reads it without changing it.
  defp wait_until_open(reg, name, tries \\ 200) do
    cond do
      Map.has_key?(:sys.get_state(reg).waiters, name) ->
        :ok

      tries == 0 ->
        flunk("the call of #{name} never opened")

      true ->
        Process.sleep(5)
        wait_until_open(reg, name, tries - 1)
    end
  end
end
