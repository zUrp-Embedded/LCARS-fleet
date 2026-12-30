defmodule Fleet.Probe.TokenDoorTest do
  @moduledoc """
  The runtime's client of `probe-token.sock`: one line out, the probe's name; one line back, the
  token or `FAIL:<cause>`. Against `Fleet.Test.ProbeTokenDouble` on a real AF_UNIX socket; the real
  service is pinned by `runtime/test/services/catalogue-executor_probe_test.py`.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Fleet.Probe.TokenDoor
  alias Fleet.Test.ProbeTokenDouble

  setup do
    path = Fleet.TestEnv.tmp_path("ptd") <> ".sock"
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :probe_token_socket, path)
    on_exit(fn -> File.rm(path) end)
    {:ok, path: path}
  end

  test "the token the door forged for that name", %{path: path} do
    listen = ProbeTokenDouble.start(path)
    on_exit(fn -> ProbeTokenDouble.stop(listen) end)

    assert {:ok, token} = TokenDoor.mint("pi-bench")
    assert token == ProbeTokenDouble.token("pi-bench", 0)
    assert_received {:probe_token_asked, "pi-bench"}
  end

  test "a refusal of the door comes back with its cause", %{path: path} do
    listen = ProbeTokenDouble.start(path, fail: "not_a_worker")
    on_exit(fn -> ProbeTokenDouble.stop(listen) end)

    assert {:error, {:refused, "not_a_worker"}} = TokenDoor.mint("pi-bench")
  end

  test "no door: the cause is named" do
    log = capture_log(fn -> send(self(), TokenDoor.mint("pi-bench")) end)
    assert_received {:error, :token_door_off}
    assert log =~ "no probe token minted"
  end

  test "the default path is the authority's socket, as the deploy manifest declares it" do
    Application.delete_env(:lcars_fleet, :probe_token_socket)
    assert TokenDoor.socket_path() == "/run/lcars/authority/probe-token.sock"

    manifest = Path.expand("../../../../deploy/system.manifest", __DIR__)
    assert File.read!(manifest) =~ ~r/^runtime\s+#{TokenDoor.socket_path()}\s/m
  end
end
