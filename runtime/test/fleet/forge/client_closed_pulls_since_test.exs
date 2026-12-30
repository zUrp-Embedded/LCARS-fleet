defmodule Fleet.Forge.ClientClosedPullsSinceTest do
  @moduledoc """
  `closed_pulls_since/3`: the closed PRs, most recently updated first, read down to a date and no
  further. The forge below serves 150 closed PRs by pages of 50, each 1 h older than the one before,
  with the collection's size in `X-Total-Count`, and records the query of every request.
  """
  use ExUnit.Case, async: true

  alias Fleet.Forge.Client, as: ForgeClient

  defmodule ClosedPulls do
    @moduledoc false
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, %{agent: agent, pulls: pulls}) do
      conn = Plug.Conn.fetch_query_params(conn)
      Agent.update(agent, &(&1 ++ [{conn.request_path, conn.query_params}]))
      page = String.to_integer(conn.query_params["page"] || "1")
      limit = min(String.to_integer(conn.query_params["limit"] || "50"), 50)
      served = pulls |> Enum.drop((page - 1) * limit) |> Enum.take(limit)

      conn
      |> Plug.Conn.put_resp_header("x-total-count", Integer.to_string(length(pulls)))
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.send_resp(200, JSON.encode!(served))
    end
  end

  @newest ~U[2026-11-30 12:00:00Z]

  # PR 150 updated at @newest, then one hour older for each lower number.
  defp pulls(updated_at \\ &DateTime.to_iso8601/1) do
    for i <- 0..149 do
      %{
        "number" => 150 - i,
        "state" => "closed",
        "updated_at" => updated_at.(DateTime.add(@newest, -i * 3600, :second))
      }
    end
  end

  defp run(since, pulls \\ pulls()) do
    {:ok, agent} = Agent.start_link(fn -> [] end)

    opts = [
      base_url: "http://fake.test",
      token: "t",
      req_options: [plug: {ClosedPulls, %{agent: agent, pulls: pulls}}]
    ]

    result = ForgeClient.closed_pulls_since("fleet/p", since, opts)
    {result, Agent.get(agent, & &1)}
  end

  test "asks the closed PRs, most recently updated first" do
    {{:ok, _}, [{path, query} | _]} = run(@newest)

    assert path == "/api/v1/repos/fleet/p/pulls"
    assert query["state"] == "closed"
    assert query["sort"] == "recentupdate"
  end

  test "stops after the first page wholly older than `since`: that page is read, no later one" do
    # 40 h back: page 1 (0-49 h) reaches it, page 2 (50-99 h) is wholly older — page 3 is not read.
    {{:ok, got}, requests} = run(DateTime.add(@newest, -40 * 3600, :second))

    assert length(requests) == 2
    assert length(got) == 100
  end

  test "a `since` newer than every PR: the first page alone" do
    {{:ok, got}, requests} = run(DateTime.add(@newest, 3600, :second))

    assert length(requests) == 1
    assert length(got) == 50
  end

  test "`since` nil reads every page" do
    {{:ok, got}, requests} = run(nil)

    assert length(requests) == 3
    assert length(got) == 150
  end

  test "an `updated_at` that does not parse never stops the read" do
    {{:ok, got}, requests} = run(@newest, pulls(fn _ -> "hier" end))

    assert length(requests) == 3
    assert length(got) == 150
  end
end
