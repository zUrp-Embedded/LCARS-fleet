defmodule Fleet.Observation.DeckCostsTest do
  @moduledoc """
  `GET /api/costs` on the observation deck: the cost cache served as it is, in the format T3 reads,
  and nothing computed at request time — no forge request, no sum, no call to the cache's process,
  even while a pass is in flight. Plug.Test against the cache's default table (hence not async).
  """
  use ExUnit.Case, async: false
  import Plug.Test

  alias Fleet.Observation.Costs
  alias Fleet.Observation.CostsForge
  alias Fleet.Observation.Deck

  @top ~w(generated_at currency basis day_basis projects)
  @per_project ~w(project generated_at sessions uncosted_sessions skipped total_usd last_7d_usd
                  today_usd by_day by_human by_role by_issue by_model tokens tokens_by_role
                  tokens_by_issue unticketed_tokens)

  defp get_costs do
    conn = conn(:get, "/api/costs") |> Deck.call(Deck.init([]))
    assert conn.status == 200
    assert ["application/json" <> _] = Plug.Conn.get_resp_header(conn, "content-type")
    Jason.decode!(conn.resp_body)
  end

  defp start(agent) do
    start_supervised!(
      {Costs,
       name: nil,
       first_ms: 3_600_000,
       interval_ms: 3_600_000,
       forge_opts: CostsForge.forge_opts(agent),
       orgs: fn -> ["acme"] end,
       now: fn -> ~U[2026-11-29 10:00:00Z] end}
    )
  end

  test "without a cache process the route answers, pending" do
    assert %{"status" => "pending", "generated_at" => nil, "projects" => []} = get_costs()
  end

  test "the route serves the cache, in the fixed format, and no request reaches the forge" do
    files = %{
      "metrics/sessions/alice@m1/p/s-1.json" =>
        CostsForge.record(%{"cost_usd" => 1.5, "issue" => 448}),
      "metrics/sessions/bob@m2/q/s-1.json" =>
        CostsForge.record(%{"cost_usd" => 0.5, "issue" => nil, "role" => "architect"})
    }

    agent =
      CostsForge.start(%{orgs: %{"acme" => ["acme/a", "acme/b"]}, files: %{"acme/a" => files}})

    server = start(agent)

    assert %{"status" => "pending"} = get_costs()
    assert CostsForge.take_calls(agent) == []

    cached = Costs.refresh_now(server)
    assert CostsForge.take_calls(agent) != []

    served = get_costs()
    assert served == cached
    assert CostsForge.take_calls(agent) == []

    for key <- @top, do: assert(Map.has_key?(served, key), "top-level #{key}")
    assert %{"currency" => "USD", "basis" => "api_equivalent", "day_basis" => "UTC"} = served
    assert {:ok, _, 0} = DateTime.from_iso8601(served["generated_at"])

    for p <- served["projects"], key <- @per_project do
      assert Map.has_key?(p, key), "#{p["project"]}: #{key}"
    end

    assert [%{"project" => "acme/a"} = a, %{"project" => "acme/b", "sessions" => 0}] =
             served["projects"]

    assert a["total_usd"] == 2.0
    assert a["by_human"] == %{"alice@m1" => 1.5, "bob@m2" => 0.5}
    assert a["by_issue"] == %{"448" => 1.5}
    assert a["unticketed_usd"] == 0.5
  end

  test "a pass in flight does not hold the route: it answers at once, from the previous cache" do
    files = %{"metrics/sessions/alice@m1/p/s-1.json" => CostsForge.record(%{"cost_usd" => 1.0})}
    agent = CostsForge.start(%{orgs: %{"acme" => ["acme/a"]}, files: %{"acme/a" => files}})
    server = start(agent)
    before = Costs.refresh_now(server)

    second = CostsForge.record(%{"cost_usd" => 2.0, "segment" => 2})
    me = self()

    CostsForge.update(agent, fn s ->
      s
      |> put_in([:files, "acme/a", "metrics/sessions/alice@m1/p/s-2.json"], second)
      |> Map.put(:hold, me)
    end)

    pass = Task.async(fn -> Costs.refresh_now(server) end)
    assert_receive {:holding, blob_reader}, 5_000

    {micros, served} = :timer.tc(&get_costs/0)
    assert served == before
    # The landing cuts at 2 s; the route reads a table.
    assert micros < 2_000_000

    send(blob_reader, :release)
    after_pass = Task.await(pass, 10_000)
    assert [%{"total_usd" => 3.0}] = after_pass["projects"]
    assert get_costs() == after_pass
  end
end
