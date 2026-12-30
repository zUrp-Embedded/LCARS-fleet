defmodule Fleet.Probe.DoorTest do
  @moduledoc """
  The probe door, `POST /poll`: its refusals through Plug.Test, then the deck's request — the
  fixture `test/fixtures/probe_door/poll.json`, the very body `console-deck_probe_test.py` proves
  the deck sends — over a real AF_UNIX listener, down to `GET /api/probes` on the observation deck.

  Then the exchange of an enrollment code, `/enroll/check`, `/enroll/redeem`, `/enroll/void`, with
  the requests of `test/fixtures/probe_door/enroll.json` (those `console-deck_probe_enroll_test.py`
  proves the deck sends), against a real `Fleet.Probe.Enrollment` whose mint is the real
  `Fleet.Probe.TokenDoor` talking to a double of `probe-token.sock`.

  Does not prove cross-UID access: the group comes from the directory, which the deploy suite owns.
  """
  use ExUnit.Case, async: false
  import Plug.Test

  alias Fleet.EventRouter.UnixListener
  alias Fleet.Probe.{Door, Enrollment, Registry}
  alias Fleet.Test.ProbeTokenDouble

  @fixture Path.expand("../../fixtures/probe_door/poll.json", __DIR__)
  @enroll_fixture Path.expand("../../fixtures/probe_door/enroll.json", __DIR__)
  @by "lcars-fleet-architect-0d"

  setup do
    reg = start_supervised!({Registry, name: nil})
    {:ok, reg: reg, fix: @fixture |> File.read!() |> Jason.decode!()}
  end

  defp post(reg, body) do
    raw = if is_binary(body), do: body, else: Jason.encode!(body)

    conn(:post, "/poll", raw)
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Door.call(Door.init(registry: reg))
  end

  defp request(fix, changes), do: Map.merge(fix["request"], Map.merge(%{"wait_ms" => 0}, changes))

  describe "refusals, each named" do
    test "a malformed call is refused before the list", %{reg: reg, fix: fix} do
      one = %{"id" => "a", "ok" => true, "sortie" => ""}

      cases = [
        {"not json", "bad_request"},
        {"[1, 2]", "bad_request"},
        {request(fix, %{"name" => "Pi_Bench"}), "bad_name"},
        {request(fix, %{"name" => String.duplicate("x", 33)}), "bad_name"},
        {request(fix, %{"name" => nil}), "bad_name"},
        {request(fix, %{"description" => "pi"}), "bad_description"},
        {request(fix, %{"results" => %{}}), "bad_results"},
        {request(fix, %{"results" => [%{one | "ok" => "yes"}]}), "bad_results"},
        {request(fix, %{"results" => [%{one | "id" => ""}]}), "bad_results"},
        {request(fix, %{"results" => [%{one | "sortie" => String.duplicate("s", 16_385)}]}),
         "bad_results"},
        {request(fix, %{"results" => List.duplicate(one, 17)}), "bad_results"},
        {request(fix, %{"wait_ms" => 55_001}), "bad_wait"},
        {request(fix, %{"wait_ms" => -1}), "bad_wait"}
      ]

      for {body, cause} <- cases do
        conn = post(reg, body)
        assert conn.status == 400, "#{inspect(body)} → #{conn.status}"
        assert Jason.decode!(conn.resp_body) == %{"error" => cause}
      end

      assert Registry.list(reg) == []
    end

    test "a body over 1 MiB is refused with 413", %{reg: reg} do
      conn = post(reg, String.duplicate(" ", 1_048_577))
      assert conn.status == 413
      assert Jason.decode!(conn.resp_body) == %{"error" => "too_big"}
    end

    test "a full list answers 429", %{reg: reg, fix: fix} do
      for i <- 1..64, do: assert(post(reg, request(fix, %{"name" => "p#{i}"})).status == 200)
      conn = post(reg, request(fix, %{"name" => "p65"}))
      assert conn.status == 429
      assert Jason.decode!(conn.resp_body) == %{"error" => "too_many_probes"}
    end

    test "nothing but /poll and the code exchange is served: no order is deposited here", ctx do
      %{reg: reg} = ctx

      for {method, path} <- [
            {:post, "/enqueue"},
            {:post, "/orders"},
            {:get, "/poll"},
            {:get, "/enroll/check"},
            {:post, "/enroll/issue"},
            {:post, "/enroll"}
          ] do
        conn = conn(method, path, "{}") |> Door.call(Door.init(registry: reg))
        assert conn.status == 404
      end
    end
  end

  describe "the deck's request, over the real socket" do
    setup %{reg: reg} do
      root = Path.join("/tmp", "pd#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf(root) end)
      sock = Path.join(root, "probe.sock")

      start_supervised!(%{
        id: {UnixListener, :probe_door_test},
        start: {UnixListener, :start_link, [[plug: {Door, registry: reg}, socket: sock]]}
      })

      {:ok, sock: sock}
    end

    test "the socket opens to the group, 0660", %{sock: sock} do
      assert Bitwise.band(File.stat!(sock).mode, 0o777) == 0o660
    end

    test "a call without order comes back empty, and the probe is in /api/probes", ctx do
      body = Map.put(ctx.fix["request"], "wait_ms", 300)
      t0 = System.monotonic_time(:millisecond)
      assert {200, %{"orders" => []}} = post_over(ctx.sock, body)
      assert System.monotonic_time(:millisecond) - t0 >= 300

      [probe] = api_probes(ctx.reg)
      assert probe["name"] == ctx.fix["request"]["name"]
      assert probe["description"] == ctx.fix["request"]["description"]
      assert probe["expires_at_ms"] - probe["seen_at_ms"] == 150_000
      assert probe["pending"] == [] and probe["results"] == []
    end

    test "an order deposited during the call answers it in under a second", ctx do
      name = ctx.fix["request"]["name"]
      body = Map.put(ctx.fix["request"], "wait_ms", 10_000)
      task = Task.async(fn -> {post_over(ctx.sock, body), System.monotonic_time()} end)
      wait_until_open(ctx.reg, name)

      t0 = System.monotonic_time()
      {:ok, order} = Registry.enqueue(ctx.reg, name, "status", %{}, @by)
      {{200, %{"orders" => [got]}}, t1} = Task.await(task, 5_000)

      assert System.convert_time_unit(t1 - t0, :native, :millisecond) < 1_000
      [fixture_order] = ctx.fix["response"]["orders"]
      assert Map.keys(got) |> Enum.sort() == Map.keys(fixture_order) |> Enum.sort()
      assert got == %{"id" => order.id, "verb" => "status", "args" => %{}}

      [%{"pending" => [pending]}] = api_probes(ctx.reg)
      assert pending["id"] == order.id and is_integer(pending["delivered_at_ms"])
    end

    test "the result returned at the next call leaves pending for results", ctx do
      name = ctx.fix["request"]["name"]
      assert {200, _} = post_over(ctx.sock, Map.put(ctx.fix["request"], "wait_ms", 0))
      {:ok, %{id: id}} = Registry.enqueue(ctx.reg, name, "restart", %{}, @by)

      assert {200, %{"orders" => [%{"id" => ^id}]}} =
               post_over(ctx.sock, Map.put(ctx.fix["request"], "wait_ms", 0))

      result = %{"id" => id, "ok" => false, "sortie" => "unit failed"}
      next = Map.merge(ctx.fix["request"], %{"wait_ms" => 0, "results" => [result]})
      assert {200, %{"orders" => []}} = post_over(ctx.sock, next)

      [probe] = api_probes(ctx.reg)
      assert probe["pending"] == []

      assert [%{"id" => ^id, "verb" => "restart", "ok" => false, "sortie" => "unit failed"}] =
               probe["results"]
    end
  end

  describe "the Syncthing peers, in the answer to every call" do
    @a "AAAAAAA-BONSGYC-YLTMRWG-C43ENR5-QXGZDMM-FZWI3DP-BONSGYY-LTMRWAD"
    @b "BBBBBBB-BONSGYC-YLTMRWG-C43ENR5-QXGZDMM-FZWI3DP-BONSGYY-LTMRWAD"
    @c "CCCCCCC-BONSGYC-YLTMRWG-C43ENR5-QXGZDMM-FZWI3DP-BONSGYY-LTMRWAD"
    @human "P56IOI7-MZJNU2Y-IQGDREY-DM2MGTI-MGL3BXN-PQ6W5BM-TBBZ4TJ-XZWICQ2"

    setup do
      Fleet.TestEnv.put_env_restoring(
        :lcars_fleet,
        :probe_syncthing_folder,
        "dossier-de-la-fleet"
      )

      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :probe_syncthing_devices, "laptop=#{@human}")
      :ok
    end

    defp call_of(fix, name, device) do
      description = put_in(fix["request"]["description"], ["syncthing", "appareil"], device)
      request(fix, %{"name" => name, "description" => description})
    end

    defp peers(reg, fix, name, device) do
      conn = post(reg, call_of(fix, name, device))
      assert conn.status == 200

      %{"syncthing" => %{"dossier" => "dossier-de-la-fleet", "pairs" => pairs}} =
        Jason.decode!(conn.resp_body)

      Map.new(pairs, &{&1["nom"], &1["appareil"]})
    end

    test "the answer has the shape of the fixture the deck relays", %{reg: reg, fix: fix} do
      said = reg |> post(request(fix, %{})) |> Map.fetch!(:resp_body) |> Jason.decode!()
      assert Map.keys(said) |> Enum.sort() == Map.keys(fix["response"]) |> Enum.sort()
      assert Map.keys(said["syncthing"]) == Map.keys(fix["response"]["syncthing"])
      assert said["syncthing"]["pairs"] == fix["response"]["syncthing"]["pairs"]
    end

    test "three probes registered: each one shares the folder with the two others and the human's device",
         %{reg: reg, fix: fix} do
      for {n, d} <- [{"a", @a}, {"b", @b}, {"c", @c}], do: peers(reg, fix, n, d)

      assert peers(reg, fix, "a", @a) == %{"probe-b" => @b, "probe-c" => @c, "laptop" => @human}
      assert peers(reg, fix, "b", @b) == %{"probe-a" => @a, "probe-c" => @c, "laptop" => @human}
      assert peers(reg, fix, "c", @c) == %{"probe-a" => @a, "probe-b" => @b, "laptop" => @human}
    end

    test "a probe already registered learns of a new one at its next call, with no gesture",
         %{reg: reg, fix: fix} do
      assert peers(reg, fix, "a", @a) == %{"laptop" => @human}
      assert peers(reg, fix, "b", @b) == %{"probe-a" => @a, "laptop" => @human}
      assert peers(reg, fix, "a", @a) == %{"probe-b" => @b, "laptop" => @human}
    end

    test "an open call answered later carries the peers of that moment", %{reg: reg, fix: fix} do
      task = Task.async(fn -> post(reg, Map.put(call_of(fix, "a", @a), "wait_ms", 2_000)) end)
      wait_until_open(reg, "a")
      peers(reg, fix, "b", @b)
      conn = Task.await(task, 5_000)
      pairs = Jason.decode!(conn.resp_body)["syncthing"]["pairs"]
      assert %{"nom" => "probe-b", "appareil" => @b} in pairs
    end

    test "a probe without a device ID is nobody's peer; without a folder configured, dossier is null",
         %{reg: reg, fix: fix} do
      no_device = request(fix, %{"name" => "nue", "description" => %{"hostname" => "nue"}})
      assert post(reg, no_device).status == 200
      refute Map.has_key?(peers(reg, fix, "a", @a), "probe-nue")

      Application.delete_env(:lcars_fleet, :probe_syncthing_folder)
      said = reg |> post(call_of(fix, "a", @a)) |> Map.fetch!(:resp_body) |> Jason.decode!()
      assert said["syncthing"]["dossier"] == nil
    end
  end

  describe "the master of the fleet, in the answer to every call" do
    defp master_call(fix, name, role) do
      description = Map.put(fix["request"]["description"], "master", role)
      request(fix, %{"name" => name, "description" => description})
    end

    defp master_of(reg, body) do
      conn = post(reg, body)
      assert conn.status == 200
      Jason.decode!(conn.resp_body)["master"]
    end

    @url_m "http://192.168.1.20:10090/depot/"
    @url_n "http://192.168.1.30:10090/depot/"

    test "no probe declares the role: every probe learns there is no master, in the fixture's shape",
         %{reg: reg, fix: fix} do
      said = reg |> post(request(fix, %{})) |> Map.fetch!(:resp_body) |> Jason.decode!()
      assert said["master"] == fix["response"]["master"]
      assert said["master"] == %{"probe" => nil, "url" => nil, "autres" => []}
    end

    test "the probe declaring the role is the master all others learn, a probe without mDNS too",
         %{reg: reg, fix: fix} do
      role = %{"role" => true, "url" => @url_m, "depuis_epoch" => 100}
      assert master_of(reg, master_call(fix, "m", role))["probe"] == "m"

      mdns = %{"mdns" => %{"absent" => "Windows"}}
      windows = %{"superviseur" => mdns, "master" => %{"role" => false}}
      body = request(fix, %{"name" => "win", "description" => windows})
      assert master_of(reg, body) == %{"probe" => "m", "url" => @url_m, "autres" => []}
    end

    test "two probes declaring it: the oldest taking is the master, the other is named under autres",
         %{reg: reg, fix: fix} do
      later = %{"role" => true, "url" => @url_n, "depuis_epoch" => 2}
      earlier = %{"role" => true, "url" => @url_m, "depuis_epoch" => 1}
      master_of(reg, master_call(fix, "n", later))
      master_of(reg, master_call(fix, "m", earlier))

      assert master_of(reg, request(fix, %{"name" => "c"})) ==
               %{"probe" => "m", "url" => @url_m, "autres" => ["n"]}
    end

    test "the role lifted, or a URL not of the depot's form, is no master",
         %{reg: reg, fix: fix} do
      master_of(reg, master_call(fix, "m", %{"role" => true, "url" => @url_m}))
      master_of(reg, master_call(fix, "m", %{"role" => false}))
      master_of(reg, master_call(fix, "x", %{"role" => true, "url" => "http://evil/upload"}))
      assert master_of(reg, request(fix, %{"name" => "c"}))["probe"] == nil
    end
  end

  describe "the exchange of an enrollment code" do
    setup do
      token_sock = Fleet.TestEnv.tmp_path("pdt") <> ".sock"
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :probe_token_socket, token_sock)
      listen = ProbeTokenDouble.start(token_sock)

      on_exit(fn ->
        ProbeTokenDouble.stop(listen)
        File.rm(token_sock)
      end)

      enr = start_supervised!({Enrollment, name: nil, fleet: "zoe"})
      fix = @enroll_fixture |> File.read!() |> Jason.decode!()
      {:ok, %{code: code}} = Enrollment.issue(enr)
      {:ok, enr: enr, efix: fix, code: code}
    end

    test "check: the code's state, in the fixture's shape, touching nothing", ctx do
      assert {200, %{"state" => "live"} = said} = enroll(ctx, "check", req(ctx, "check"))
      assert keys(said) == keys(ctx.efix["check"]["response"])
      assert {200, %{"state" => "live"}} = enroll(ctx, "check", req(ctx, "check"))
      assert {200, %{"state" => "unknown"}} = enroll(ctx, "check", %{"code" => other(ctx)})
      refute_received {:probe_token_asked, _}
    end

    test "redeem: the token probe-token.sock forged for that name, and this fleet", ctx do
      assert {200, said} = enroll(ctx, "redeem", req(ctx, "redeem"))
      assert keys(said) == keys(ctx.efix["redeem"]["response"])

      assert said == %{
               "token" => ProbeTokenDouble.token("pi-bench", 0),
               "fleet" => "zoe",
               "name" => "pi-bench"
             }

      assert_received {:probe_token_asked, "pi-bench"}
    end

    test "redeem twice: 409 code_used, the door not asked again", ctx do
      assert {200, _} = enroll(ctx, "redeem", req(ctx, "redeem"))
      assert_received {:probe_token_asked, "pi-bench"}

      assert {409, %{"error" => "code_used"}} = enroll(ctx, "redeem", req(ctx, "redeem"))
      assert {200, %{"state" => "used"}} = enroll(ctx, "check", req(ctx, "check"))
      refute_received {:probe_token_asked, _}
    end

    test "a wrong code: 404 unknown_code, nothing minted", ctx do
      assert {404, %{"error" => "unknown_code"}} =
               enroll(ctx, "redeem", req(ctx, "redeem", %{"code" => other(ctx)}))

      refute_received {:probe_token_asked, _}
    end

    test "void: the code is refused ever after, nothing minted", ctx do
      assert {200, %{"state" => "live"} = said} = enroll(ctx, "void", req(ctx, "void"))
      assert keys(said) == keys(ctx.efix["void"]["response"])
      assert {410, %{"error" => "code_void"}} = enroll(ctx, "redeem", req(ctx, "redeem"))
      refute_received {:probe_token_asked, _}
    end

    test "malformed requests are refused before the codes", ctx do
      for {step, body, cause} <- [
            {"check", %{"code" => "427"}, "bad_code"},
            {"check", %{"code" => 427}, "bad_code"},
            {"check", %{}, "bad_code"},
            {"redeem", %{"code" => "04a7", "name" => "pi"}, "bad_code"},
            {"redeem", %{"code" => ctx.code, "name" => "Pi_Bench"}, "bad_name"},
            {"redeem", %{"code" => ctx.code}, "bad_name"},
            {"void", %{"code" => "00000"}, "bad_code"}
          ] do
        assert {400, %{"error" => ^cause}} = enroll(ctx, step, body)
      end

      assert {200, %{"state" => "live"}} = enroll(ctx, "check", req(ctx, "check"))
      refute_received {:probe_token_asked, _}
    end

    test "the deck's request over the real socket: the token leaves once, outward", ctx do
      root = Path.join("/tmp", "pe#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf(root) end)
      sock = Path.join(root, "probe.sock")

      start_supervised!(%{
        id: {UnixListener, :probe_enroll_test},
        start: {UnixListener, :start_link, [[plug: {Door, enrollment: ctx.enr}, socket: sock]]}
      })

      assert {200, %{"state" => "live"}} = post_over(sock, req(ctx, "check"), "/enroll/check")

      assert {200, %{"token" => token, "fleet" => "zoe"}} =
               post_over(sock, req(ctx, "redeem"), "/enroll/redeem")

      assert token == ProbeTokenDouble.token("pi-bench", 0)

      assert {409, %{"error" => "code_used"}} =
               post_over(sock, req(ctx, "redeem"), "/enroll/redeem")
    end
  end

  describe "a mint that fails" do
    setup do
      token_sock = Fleet.TestEnv.tmp_path("pdf") <> ".sock"
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :probe_token_socket, token_sock)
      listen = ProbeTokenDouble.start(token_sock, fail: "not_a_worker")

      on_exit(fn ->
        ProbeTokenDouble.stop(listen)
        File.rm(token_sock)
      end)

      enr = start_supervised!({Enrollment, name: nil, fleet: "zoe"})
      {:ok, %{code: code}} = Enrollment.issue(enr)
      {:ok, enr: enr, code: code}
    end

    test "502 mint_failed with the door's cause, and the code stays live", ctx do
      assert {502, said} = enroll(ctx, "redeem", %{"code" => ctx.code, "name" => "pi-bench"})
      assert said == %{"error" => "mint_failed", "detail" => "not_a_worker"}
      assert Enrollment.check(ctx.enr, ctx.code) == :live
    end
  end

  # One step of the exchange through Plug.Test, against this test's codes.
  defp enroll(ctx, step, body) do
    conn =
      conn(:post, "/enroll/#{step}", Jason.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Door.call(Door.init(enrollment: ctx.enr))

    {conn.status, Jason.decode!(conn.resp_body)}
  end

  # The fixture's request for `step`, with the code this test issued.
  defp req(ctx, step, changes \\ %{}),
    do: Map.merge(ctx.efix[step]["request"], Map.merge(%{"code" => ctx.code}, changes))

  defp keys(map), do: map |> Map.keys() |> Enum.sort()

  defp other(ctx), do: if(ctx.code == "9999", do: "0000", else: "9999")

  # GET /api/probes as the observation deck serves it, pointed at this test's registry.
  defp api_probes(reg) do
    prev = Application.get_env(:lcars_fleet, :probe_registry)
    Application.put_env(:lcars_fleet, :probe_registry, reg)

    try do
      conn = conn(:get, "/api/probes") |> Fleet.Observation.Deck.call([])
      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert body["count"] == length(body["probes"])
      body["probes"]
    after
      if prev,
        do: Application.put_env(:lcars_fleet, :probe_registry, prev),
        else: Application.delete_env(:lcars_fleet, :probe_registry)
    end
  end

  # A raw HTTP/1.1 POST over AF_UNIX, as the deck's `probe_relay` and `enroll_ask` write it.
  defp post_over(sock, body, path \\ "/poll") do
    raw = Jason.encode!(body)
    {:ok, s} = :gen_tcp.connect({:local, sock}, 0, [:binary, active: false, packet: :raw])

    :ok =
      :gen_tcp.send(s, [
        "POST #{path} HTTP/1.1\r\nHost: lcars\r\nContent-Type: application/json\r\n",
        "Content-Length: #{byte_size(raw)}\r\nConnection: close\r\n\r\n",
        raw
      ])

    data = recv_all(s, "")
    :gen_tcp.close(s)
    [head, resp] = String.split(data, "\r\n\r\n", parts: 2)
    [_, status | _] = String.split(head, " ", parts: 3)
    {String.to_integer(status), Jason.decode!(resp)}
  end

  defp recv_all(s, acc) do
    case :gen_tcp.recv(s, 0, 15_000) do
      {:ok, more} -> recv_all(s, acc <> more)
      {:error, :closed} -> acc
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
