defmodule Fleet.Observation.DeckProbesTest do
  @moduledoc """
  `GET /api/probes` on the observation deck: a read of the probe list, in the shape the landing
  and the pilots read, and no write beside it — the deck stays read-only, writes go through the
  probe door. Plug.Test against an isolated registry.
  """
  use ExUnit.Case, async: false
  import Plug.Test

  alias Fleet.Observation.Deck
  alias Fleet.Probe.Registry

  setup do
    reg = start_supervised!({Registry, name: nil})
    prev = Application.get_env(:lcars_fleet, :probe_registry)
    Application.put_env(:lcars_fleet, :probe_registry, reg)

    on_exit(fn ->
      if is_nil(prev),
        do: Application.delete_env(:lcars_fleet, :probe_registry),
        else: Application.put_env(:lcars_fleet, :probe_registry, prev)
    end)

    {:ok, reg: reg}
  end

  defp get_probes do
    conn = conn(:get, "/api/probes") |> Deck.call(Deck.init([]))
    assert conn.status == 200
    Jason.decode!(conn.resp_body)
  end

  test "an empty list is served as such" do
    assert get_probes() == %{"probes" => [], "count" => 0}
  end

  test "each probe: description, times, pending orders, results", %{reg: reg} do
    {:ok, []} = Registry.poll(reg, "pi-bench", %{"hostname" => "pi"}, [], 0)
    {:ok, order} = Fleet.Probe.enqueue("pi-bench", "status", %{}, "lcars-fleet-architect-0d")

    assert %{"count" => 1, "probes" => [probe]} = get_probes()

    assert Map.keys(probe) |> Enum.sort() ==
             ~w(description expires_at_ms name pending results seen_at_ms)

    assert probe["description"] == %{"hostname" => "pi"}

    assert [%{"id" => id, "verb" => "status", "delivered_at_ms" => nil} = pending] =
             probe["pending"]

    assert id == order.id
    assert pending["ordered_by"] == "lcars-fleet-architect-0d"
  end

  test "the deck has no write route for probes" do
    for path <- ["/api/probes", "/api/probes/pi-bench", "/poll"] do
      conn = conn(:post, path, "{}") |> Deck.call(Deck.init([]))
      assert conn.status == 404
    end
  end
end
