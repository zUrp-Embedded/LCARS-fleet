defmodule Fleet.MCP.PodTools.Delegation.ProbesTest do
  @moduledoc """
  `probe_list` / `probe_order`, through the tool dispatch, against an isolated probe registry
  with an injected clock. The probe is simulated by calls to the probe door (`Fleet.Probe.Door`,
  Plug.Test): it appears in the list, receives the orders the tool deposits in its answer, and
  leaves the list 150 s after its last call. The refusals carry the causes of
  `Fleet.Probe.enqueue/4` and deposit nothing; the giver of an order is the channel's pod, in the
  list, in `GET /api/probes` and in the log line. Only the delegation capability passes the gate.

  The socket's own wall (an engineer's socket does not even reach the handler) is pinned in
  `Fleet.MCP.PodSocketTest`; the profiles' declarations in `Fleet.CapProfile.ConformanceTest`.
  """
  use ExUnit.Case, async: false
  import Plug.Test
  import ExUnit.CaptureLog

  alias Fleet.MCP.PodTools
  alias Fleet.Probe.{Door, Registry}
  alias Fleet.TestEnv

  @pod "lcars-fleet-architect-0d"

  setup do
    {:ok, clock} = Agent.start_link(fn -> 1_000_000 end)
    reg = start_supervised!({Registry, name: nil, clock: fn -> Agent.get(clock, & &1) end})
    TestEnv.put_env_restoring(:lcars_fleet, :probe_registry, reg)

    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
      {:ok, %{role: "architect", repo: "fleet/demo"}}
    end)

    {:ok, reg: reg, clock: clock}
  end

  defp advance(clock, ms), do: Agent.update(clock, &(&1 + ms))

  defp call(tool, args, pod \\ @pod), do: PodTools.handle_tool_call(tool, args, %{pod_id: pod})

  defp ok(tool, args) do
    assert {:ok, %{content: [%{"text" => txt}]}, _} = call(tool, args)
    Jason.decode!(txt)
  end

  # One call of the simulated probe on its door: what it receives in answer.
  defp probe_calls(reg, name, wait_ms \\ 0) do
    body = %{"name" => name, "description" => %{"hostname" => name}, "wait_ms" => wait_ms}

    conn =
      conn(:post, "/poll", Jason.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Door.call(Door.init(registry: reg))

    assert conn.status == 200
    Jason.decode!(conn.resp_body)["orders"]
  end

  defp pending(name), do: Enum.find(Fleet.Probe.list(), &(&1.name == name)).pending

  # A refused order: its cause, once its sentence is checked present.
  defp refused(args) do
    assert {:error, {cause, why}, _} = call("probe_order", args)
    assert is_binary(why) and why != ""
    cause
  end

  describe "probe_list" do
    test "a probe that called is listed; once expired, it is not", %{reg: reg, clock: clock} do
      assert ok("probe_list", %{}) == %{"count" => 0, "probes" => []}

      assert [] = probe_calls(reg, "pi-bench")

      assert %{"count" => 1, "probes" => [probe]} = ok("probe_list", %{})
      assert probe["name"] == "pi-bench"
      assert probe["description"] == %{"hostname" => "pi-bench"}
      assert probe["seen_at_ms"] == 1_000_000 and probe["expires_at_ms"] == 1_150_000
      assert probe["pending"] == [] and probe["results"] == []

      advance(clock, 149_999)
      assert %{"count" => 1} = ok("probe_list", %{})

      advance(clock, 1)
      assert ok("probe_list", %{}) == %{"count" => 0, "probes" => []}
    end

    test "it serves what Fleet.Probe.list/0 serves: orders waiting and latest results", ctx do
      probe_calls(ctx.reg, "pi-bench")
      %{"id" => done} = ok("probe_order", %{"name" => "pi-bench", "verb" => "status"})
      [%{"id" => ^done}] = probe_calls(ctx.reg, "pi-bench")
      Registry.poll(ctx.reg, "pi-bench", %{}, [%{id: done, ok: true, sortie: "up"}], 0)
      %{"id" => waiting} = ok("probe_order", %{"name" => "pi-bench", "verb" => "restart"})

      assert %{"probes" => [probe]} = ok("probe_list", %{})
      assert [%{"id" => ^waiting, "verb" => "restart", "ordered_by" => @pod}] = probe["pending"]

      assert [%{"id" => ^done, "ok" => true, "sortie" => "up", "ordered_by" => @pod}] =
               probe["results"]

      assert probe == Fleet.Probe.list() |> hd() |> Jason.encode!() |> Jason.decode!()
    end
  end

  describe "probe_order" do
    test "for each of the five verbs, the order deposited comes back to the probe", %{reg: reg} do
      probe_calls(reg, "pi-bench")

      for verb <- ~w(start stop restart status update) do
        assert %{"id" => id, "verb" => ^verb, "args" => %{}, "probe" => "pi-bench"} =
                 ok("probe_order", %{"name" => "pi-bench", "verb" => verb})

        assert is_binary(id) and id != ""
        assert probe_calls(reg, "pi-bench") == [%{"id" => id, "verb" => verb, "args" => %{}}]
      end
    end

    test "args go to the probe as they were given", %{reg: reg} do
      probe_calls(reg, "pi-bench")
      args = %{"ref" => "main"}

      %{"id" => id} =
        ok("probe_order", %{"name" => "pi-bench", "verb" => "update", "args" => args})

      assert probe_calls(reg, "pi-bench") == [%{"id" => id, "verb" => "update", "args" => args}]
    end

    test "a probe whose call is open receives the order at once", %{reg: reg} do
      task = Task.async(fn -> probe_calls(reg, "pi-bench", 10_000) end)
      wait_until_open(reg, "pi-bench")

      %{"id" => id} = ok("probe_order", %{"name" => "pi-bench", "verb" => "restart"})
      assert Task.await(task, 5_000) == [%{"id" => id, "verb" => "restart", "args" => %{}}]
    end

    test "the tool does not wait for the result: the order stays pending", %{reg: reg} do
      probe_calls(reg, "pi-bench")
      %{"id" => id} = ok("probe_order", %{"name" => "pi-bench", "verb" => "status"})
      assert [%{id: ^id, delivered_at_ms: nil}] = pending("pi-bench")
    end
  end

  describe "probe_order — the refusals, each named, nothing deposited" do
    setup %{reg: reg} do
      probe_calls(reg, "pi-bench")
      :ok
    end

    test "an unknown name" do
      assert refused(%{"name" => "nowhere", "verb" => "status"}) == :unknown_probe
      assert pending("pi-bench") == []
    end

    test "an expired probe", %{clock: clock} do
      advance(clock, 150_000)
      assert refused(%{"name" => "pi-bench", "verb" => "status"}) == :probe_expired
      assert Fleet.Probe.list() == []
    end

    test "a verb outside the five" do
      for verb <- ["reboot", "say", "new", "attach", "credentials", ""] do
        assert refused(%{"name" => "pi-bench", "verb" => verb}) == :unknown_verb
      end

      assert pending("pi-bench") == []
    end

    test "args that are not a small JSON object" do
      big = %{"blob" => String.duplicate("a", 5_000)}

      for args <- ["x", [1, 2], 3, big] do
        assert refused(%{"name" => "pi-bench", "verb" => "update", "args" => args}) == :bad_args
      end

      assert pending("pi-bench") == []
    end

    test "a full queue" do
      for _ <- 1..16, do: ok("probe_order", %{"name" => "pi-bench", "verb" => "status"})
      assert refused(%{"name" => "pi-bench", "verb" => "status"}) == :queue_full
      assert length(pending("pi-bench")) == 16
    end

    test "the sentence of each cause is the one Fleet.Probe gives" do
      assert {:error, {:unknown_verb, why}, _} =
               call("probe_order", %{"name" => "pi-bench", "verb" => "reboot"})

      assert why == Fleet.Probe.why(:unknown_verb)
      assert why =~ "start, stop, restart, status, update"
    end

    test "a call without a name or a verb is refused before the registry" do
      assert {:error, :invalid_arguments, _} = call("probe_order", %{"verb" => "status"})
      assert {:error, :invalid_arguments, _} = call("probe_order", %{"name" => "pi-bench"})
      assert {:error, :invalid_arguments, _} = call("probe_order", "pi-bench")
      assert pending("pi-bench") == []
    end
  end

  describe "the giver of the order is the calling architect's pod" do
    test "in the list, in GET /api/probes, and in the log line", %{reg: reg} do
      probe_calls(reg, "pi-bench")

      log =
        capture_log([level: :info], fn ->
          send(self(), ok("probe_order", %{"name" => "pi-bench", "verb" => "restart"}))
        end)

      assert_received %{"id" => id, "ordered_by" => @pod}

      assert [%{id: ^id, verb: "restart", ordered_by: @pod}] = pending("pi-bench")

      conn = conn(:get, "/api/probes") |> Fleet.Observation.Deck.call([])
      assert conn.status == 200
      assert %{"probes" => [%{"pending" => [deck_order]}]} = Jason.decode!(conn.resp_body)
      assert deck_order["id"] == id and deck_order["ordered_by"] == @pod

      assert log =~ "Probe: order #{id} restart deposited for probe pi-bench by #{@pod}"
    end

    test "a `ordered_by` sent on the wire decides nothing", %{reg: reg} do
      probe_calls(reg, "pi-bench")

      %{"id" => id} =
        ok("probe_order", %{"name" => "pi-bench", "verb" => "stop", "ordered_by" => "human"})

      assert [%{id: ^id, ordered_by: @pod}] = pending("pi-bench")
    end
  end

  describe "only the delegation capability passes the gate" do
    setup %{reg: reg} do
      probe_calls(reg, "pi-bench")
      :ok
    end

    for role <- ["engineer", "reviewer", "qualifier", "scoper", "starfleet"] do
      test "#{role}: neither tool, nothing deposited" do
        TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
          {:ok, %{role: unquote(role), repo: "fleet/demo"}}
        end)

        assert {:error, :forbidden_not_architect, _} = call("probe_list", %{})

        assert {:error, :forbidden_not_architect, _} =
                 call("probe_order", %{"name" => "pi-bench", "verb" => "restart"})

        assert pending("pi-bench") == []
      end
    end

    test "an unknown pod, or no channel identity: nothing" do
      TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ -> {:error, :nope} end)
      assert {:error, :pod_unknown, _} = call("probe_list", %{})

      assert {:error, :pod_id_required, _} = PodTools.handle_tool_call("probe_list", %{}, %{})

      assert {:error, :pod_id_required, _} =
               PodTools.handle_tool_call(
                 "probe_order",
                 %{"name" => "pi-bench", "verb" => "restart"},
                 %{}
               )

      assert pending("pi-bench") == []
    end
  end

  describe "the tools' declarations" do
    test "probe_list reads, probe_order mutates" do
      assert PodTools.tool_effect("probe_list") == :read
      assert PodTools.tool_effect("probe_order") == :mutation
    end

    test "run_probe is still the test-relevance probe, beside them" do
      tools = PodTools.get_tools()
      assert %{input_schema: %{"required" => ["probe"]}} = tools["run_probe"]
      assert PodTools.tool_effect("run_probe") == :mutation
      assert Map.has_key?(tools, "probe_list") and Map.has_key?(tools, "probe_order")
      refute Map.has_key?(tools, "probe")
    end
  end

  defp wait_until_open(reg, name, tries \\ 400) do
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
