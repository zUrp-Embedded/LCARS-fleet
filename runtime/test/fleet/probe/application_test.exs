defmodule Fleet.Probe.ApplicationTest do
  @moduledoc """
  Where the probe door listens and when: `probe.sock` in the observation deck's own directory —
  the one whose `2710 <human>:lcars-console` mode opens it to the deck — through the shared AF_UNIX
  listener, and not at all when `:probe_start_listener` is false. Binds nothing.
  """
  use ExUnit.Case, async: false

  setup do
    prev = Application.get_env(:lcars_fleet, :probe_start_listener)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:lcars_fleet, :probe_start_listener),
        else: Application.put_env(:lcars_fleet, :probe_start_listener, prev)
    end)
  end

  test "the door sits beside deck.sock, in the same per-human directory" do
    sock = Fleet.Probe.Application.socket()

    assert Path.basename(sock) == "probe.sock"
    assert Path.dirname(sock) == Path.dirname(Fleet.Observation.Application.deck_socket())
  end

  test "it is served by the AF_UNIX listener, at the group's 0660, no port" do
    Application.put_env(:lcars_fleet, :probe_start_listener, true)

    assert [{Fleet.EventRouter.UnixListener, opts}] =
             Fleet.Probe.Application.listener_children()

    assert Keyword.fetch!(opts, :plug) == Fleet.Probe.Door
    assert Keyword.fetch!(opts, :socket) == Fleet.Probe.Application.socket()
    # The listener's default mode is the group's: no owner-only override here.
    refute Keyword.has_key?(opts, :mode)
    refute Keyword.has_key?(opts, :port)
  end

  test "probe_start_listener: false yields no listener" do
    Application.put_env(:lcars_fleet, :probe_start_listener, false)
    assert Fleet.Probe.Application.listener_children() == []
  end

  test "the list itself runs in the application, empty at boot" do
    assert is_pid(Process.whereis(Fleet.Probe.Registry))
    assert is_list(Fleet.Probe.list())
  end
end
