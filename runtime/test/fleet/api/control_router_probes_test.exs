defmodule Fleet.API.ControlRouterProbesTest do
  @moduledoc """
  The human's probe routes on the control socket (`lcars probe`): `GET /api/probes`, the list as
  the observation deck serves it, and `POST /api/probes/<name>/orders`, one order given by
  `"human"` through `Fleet.Probe.enqueue/4`, and `POST /api/probes/enroll`, an enrollment code
  issued by THIS runtime (`Fleet.Probe.enroll/0`). Plug.Test against an isolated registry and an
  isolated set of codes, both on an injected clock; the probe is simulated by direct calls. The CLI's side, against
  a double of this socket, is `runtime/test/bin/lcars_probe.bats`.
  """
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn
  import ExUnit.CaptureLog

  alias Fleet.API.ControlRouter
  alias Fleet.Probe.{Enrollment, Registry}
  alias Fleet.TestEnv

  @opts ControlRouter.init([])

  setup do
    {:ok, clock} = Agent.start_link(fn -> 1_000_000 end)
    reg = start_supervised!({Registry, name: nil, clock: fn -> Agent.get(clock, & &1) end})
    TestEnv.put_env_restoring(:lcars_fleet, :probe_registry, reg)
    {:ok, []} = Registry.poll(reg, "pi-bench", %{"hostname" => "pi"}, [], 0)

    enr =
      start_supervised!(
        {Enrollment, name: nil, clock: fn -> Agent.get(clock, & &1) end, fleet: "zoe"}
      )

    TestEnv.put_env_restoring(:lcars_fleet, :probe_enrollment, enr)
    {:ok, reg: reg, clock: clock, enr: enr}
  end

  defp order(name, body) do
    conn =
      conn(:post, "/api/probes/#{name}/orders", Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> ControlRouter.call(@opts)

    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp list do
    conn = conn(:get, "/api/probes") |> ControlRouter.call(@opts)
    assert conn.status == 200
    Jason.decode!(conn.resp_body)
  end

  defp pending, do: hd(Fleet.Probe.list()).pending

  test "GET /api/probes: the list the observation deck serves, field for field", %{reg: reg} do
    {:ok, _} = Fleet.Probe.enqueue("pi-bench", "status", %{}, "human")
    body = list()
    assert body["count"] == 1

    deck = conn(:get, "/api/probes") |> Fleet.Observation.Deck.call([])
    assert body == Jason.decode!(deck.resp_body)

    [probe] = body["probes"]

    assert Map.keys(probe) |> Enum.sort() ==
             ~w(description expires_at_ms name pending results seen_at_ms)

    assert [%{"verb" => "status", "ordered_by" => "human"}] = probe["pending"]
    assert reg |> Registry.list() |> length() == 1
  end

  test "POST …/orders: the order is deposited, given by the human, and reaches the probe", ctx do
    log =
      capture_log([level: :info], fn ->
        send(self(), order("pi-bench", %{"verb" => "restart"}))
      end)

    assert_received {201, %{"id" => id} = body}

    assert body == %{
             "id" => id,
             "verb" => "restart",
             "args" => %{},
             "probe" => "pi-bench",
             "ordered_by" => "human"
           }

    assert [%{id: ^id, verb: "restart", ordered_by: "human"}] = pending()
    assert [%{"pending" => [%{"ordered_by" => "human"}]}] = list()["probes"]
    assert log =~ "Probe: order #{id} restart deposited for probe pi-bench by human"

    assert {:ok, [%{id: ^id, verb: "restart", args: %{}}]} =
             Registry.poll(ctx.reg, "pi-bench", %{}, [], 0)
  end

  test "each of the five verbs, and args, leave as given" do
    for verb <- ~w(start stop restart status update) do
      assert {201, %{"verb" => ^verb}} = order("pi-bench", %{"verb" => verb})
    end

    assert {201, %{"args" => %{"ref" => "main"}}} =
             order("pi-bench", %{"verb" => "update", "args" => %{"ref" => "main"}})

    assert length(pending()) == 6
  end

  describe "refusals: the cause of enqueue and its sentence, nothing deposited" do
    test "an unknown name → 404 unknown_probe" do
      assert {404, %{"error" => "unknown_probe", "why" => why}} =
               order("nowhere", %{"verb" => "status"})

      assert why == Fleet.Probe.why(:unknown_probe)
    end

    test "an expired probe → 410 probe_expired", %{clock: clock} do
      Agent.update(clock, &(&1 + 150_000))

      assert {410, %{"error" => "probe_expired", "why" => _}} =
               order("pi-bench", %{"verb" => "status"})

      assert list() == %{"count" => 0, "probes" => []}
    end

    test "a verb outside the five, or none → 400 unknown_verb" do
      for body <- [%{"verb" => "reboot"}, %{"verb" => "say"}, %{}, %{"verb" => 3}] do
        assert {400, %{"error" => "unknown_verb"}} = order("pi-bench", body)
      end

      assert pending() == []
    end

    test "args that are not a small object → 400 bad_args" do
      for args <- ["x", [1], %{"blob" => String.duplicate("a", 5_000)}] do
        assert {400, %{"error" => "bad_args"}} =
                 order("pi-bench", %{"verb" => "update", "args" => args})
      end

      assert pending() == []
    end

    test "a full queue → 429 queue_full" do
      for _ <- 1..16, do: assert({201, _} = order("pi-bench", %{"verb" => "status"}))
      assert {429, %{"error" => "queue_full"}} = order("pi-bench", %{"verb" => "status"})
      assert length(pending()) == 16
    end
  end

  describe "POST /api/probes/enroll" do
    test "a code of four digits, held by this runtime, expiring 15 minutes later", ctx do
      conn = conn(:post, "/api/probes/enroll", "") |> ControlRouter.call(@opts)
      assert conn.status == 201
      body = Jason.decode!(conn.resp_body)

      assert %{"code" => code, "issued_at_ms" => 1_000_000, "expires_at_ms" => 1_900_000} = body
      assert body["ttl_s"] == 900
      assert code =~ ~r/\A[0-9]{4}\z/
      assert Enrollment.check(ctx.enr, code) == :live
    end

    test "two requests, two codes, both held", ctx do
      codes =
        for _ <- 1..2 do
          conn = conn(:post, "/api/probes/enroll", "") |> ControlRouter.call(@opts)
          Jason.decode!(conn.resp_body)["code"]
        end

      assert length(Enum.uniq(codes)) == 2
      assert Enum.all?(codes, &(Enrollment.check(ctx.enr, &1) == :live))
    end

    test "the code is in no log line" do
      log =
        capture_log([level: :debug], fn ->
          conn = conn(:post, "/api/probes/enroll", "") |> ControlRouter.call(@opts)
          send(self(), {:code, Jason.decode!(conn.resp_body)["code"]})
        end)

      assert_received {:code, code}
      assert log =~ "enrollment code issued"
      refute log =~ ~r/(?<![0-9])#{code}(?![0-9])/
    end
  end

  test "nothing else is opened on the probes: other methods and paths stay 404" do
    for {method, path} <- [
          {:post, "/api/probes"},
          {:get, "/api/probes/pi-bench"},
          {:get, "/api/probes/pi-bench/orders"},
          {:delete, "/api/probes/pi-bench"},
          {:get, "/api/probes/enroll"}
        ] do
      conn = conn(method, path, "") |> ControlRouter.call(@opts)
      assert conn.status == 404, "#{method} #{path} → #{conn.status}"
    end

    assert pending() == []
  end
end
