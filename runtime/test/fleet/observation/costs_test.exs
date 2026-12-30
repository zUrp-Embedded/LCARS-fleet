defmodule Fleet.Observation.CostsTest do
  @moduledoc """
  The cost cache against a fake Gitea (`Fleet.Observation.CostsForge`), through the real forge
  client: every project of the orgs served (one without records included), every human's directory
  counted, reads only — GETs — and only the blobs not read before.
  """
  use ExUnit.Case, async: true

  alias Fleet.Observation.Costs
  alias Fleet.Observation.CostsForge

  @now ~U[2026-11-29 10:00:00Z]

  defp path(dir, pod, file), do: "metrics/sessions/#{dir}/#{pod}/#{file}"

  defp start(forge_state) do
    agent = CostsForge.start(forge_state)
    table = :"costs_test_#{System.unique_integer([:positive])}"

    server =
      start_supervised!(
        {Costs,
         name: nil,
         table: table,
         first_ms: 3_600_000,
         interval_ms: 3_600_000,
         forge_opts: CostsForge.forge_opts(agent),
         orgs: fn -> ["acme"] end,
         now: fn -> @now end}
      )

    {agent, server, table}
  end

  defp project(report, name), do: Enum.find(report["projects"], &(&1["project"] == name))

  test "every repo of the orgs is served — one without records with zeros; both humans counted" do
    files = %{
      path("alice@m1", "acme-a-issue-1-engineer", "s1-1.json") =>
        CostsForge.record(%{"cost_usd" => 1.5, "cost_by_day" => %{"2026-11-29" => 1.5}}),
      path("bob@m2", "acme-a-architect", "s2-1.json") =>
        CostsForge.record(%{
          "human" => "bob",
          "host" => "m2",
          "role" => "architect",
          "issue" => nil,
          "cost_usd" => 0.25,
          "cost_by_day" => %{"2026-11-28" => 0.25}
        })
    }

    {agent, server, table} =
      start(%{orgs: %{"acme" => ["acme/a", "acme/b"]}, files: %{"acme/a" => files}})

    report = Costs.refresh_now(server)
    assert report == Costs.cached(table)

    assert %{
             "generated_at" => "2026-11-29T10:00:00Z",
             "status" => "ready",
             "currency" => "USD",
             "basis" => "api_equivalent",
             "day_basis" => "UTC"
           } = report

    assert Enum.map(report["projects"], & &1["project"]) == ["acme/a", "acme/b"]

    a = project(report, "acme/a")
    assert a["sessions"] == 2
    assert a["total_usd"] == 1.75
    assert a["by_human"] == %{"alice@m1" => 1.5, "bob@m2" => 0.25}
    assert a["generated_at"] == "2026-11-29T10:00:00Z"

    b = project(report, "acme/b")
    assert b["sessions"] == 0
    assert b["total_usd"] == 0
    assert b["generated_at"] == "2026-11-29T10:00:00Z"
    refute Map.has_key?(b, "error")

    # Read-only: every request a GET.
    calls = CostsForge.take_calls(agent)
    assert calls != []
    assert Enum.all?(calls, fn {method, _} -> method == "GET" end)
  end

  test "the project a record is filed under is the registry's, not the one it declares" do
    files = %{
      path("alice@m1", "p", "s-1.json") => CostsForge.record(%{"project" => "acme/elsewhere"})
    }

    {_agent, server, _table} =
      start(%{orgs: %{"acme" => ["acme/a"]}, files: %{"acme/a" => files}})

    assert [%{"project" => "acme/a", "sessions" => 1}] = Costs.refresh_now(server)["projects"]
  end

  test "a record read once is not fetched again; a new one is, alone" do
    first = CostsForge.record(%{"cost_usd" => 1.0})
    files = %{path("alice@m1", "p", "s-1.json") => first}
    {agent, server, _table} = start(%{orgs: %{"acme" => ["acme/a"]}, files: %{"acme/a" => files}})

    _ = Costs.refresh_now(server)
    assert blob_reads(CostsForge.take_calls(agent)) == [CostsForge.blob_sha(first)]

    _ = Costs.refresh_now(server)
    assert blob_reads(CostsForge.take_calls(agent)) == []

    second = CostsForge.record(%{"cost_usd" => 2.0, "segment" => 2})

    CostsForge.update(agent, fn s ->
      put_in(s.files["acme/a"][path("alice@m1", "p", "s-2.json")], second)
    end)

    report = Costs.refresh_now(server)
    assert blob_reads(CostsForge.take_calls(agent)) == [CostsForge.blob_sha(second)]
    assert [%{"sessions" => 2, "total_usd" => 3.0}] = report["projects"]
  end

  test "a tree over several pages — truncated on every one — is read whole" do
    files =
      Map.new(1..5, fn n ->
        {path("alice@m1", "p", "s-#{n}.json"), CostsForge.record(%{"segment" => n})}
      end)

    {agent, server, _table} =
      start(%{orgs: %{"acme" => ["acme/a"]}, files: %{"acme/a" => files}, page_cap: 2})

    assert [%{"sessions" => 5}] = Costs.refresh_now(server)["projects"]

    tree_pages =
      agent |> CostsForge.take_calls() |> Enum.count(fn {_, p} -> p =~ "/git/trees/" end)

    # 5 blobs + 2 subtrees (alice@m1, alice@m1/p) = 7 entries: 4 pages of 2, every one truncated.
    assert tree_pages == 4
  end

  test "a bad record is skipped alone: invalid JSON, a stray directory, an oversized blob unread" do
    big = CostsForge.record(%{"pod_id" => String.duplicate("p", 70_000)})

    files = %{
      path("alice@m1", "p", "s-1.json") => CostsForge.record(%{"cost_usd" => 1.0}),
      path("alice@m1", "p", "s-2.json") => "{not json",
      path("nobody", "p", "s-3.json") => CostsForge.record(%{"cost_usd" => 5.0}),
      path("alice@m1", "p", "s-4.json") => big,
      path("alice@m1", "p", "notes.txt") => "not a record"
    }

    {agent, server, _table} = start(%{orgs: %{"acme" => ["acme/a"]}, files: %{"acme/a" => files}})

    assert [%{"sessions" => 1, "skipped" => 3, "total_usd" => 1.0}] =
             Costs.refresh_now(server)["projects"]

    read = blob_reads(CostsForge.take_calls(agent))
    refute CostsForge.blob_sha(big) in read
    refute CostsForge.blob_sha(files[path("nobody", "p", "s-3.json")]) in read
  end

  test "a read that fails keeps the previous entry, marked stale; never read, it says unreadable" do
    files = %{path("alice@m1", "p", "s-1.json") => CostsForge.record(%{"cost_usd" => 1.0})}

    {agent, server, _table} =
      start(%{
        orgs: %{"acme" => ["acme/a", "acme/c"]},
        files: %{"acme/a" => files, "acme/c" => files},
        fail: %{"acme/c" => 500}
      })

    first = Costs.refresh_now(server)
    c = project(first, "acme/c")
    assert c["error"] == "unreadable"
    assert c["generated_at"] == nil
    assert c["sessions"] == 0

    CostsForge.update(agent, fn s -> %{s | fail: %{"acme/a" => 502}} end)
    second = Costs.refresh_now(server)

    a = project(second, "acme/a")
    assert a["stale"] == true
    assert a["sessions"] == 1
    assert a["generated_at"] == "2026-11-29T10:00:00Z"
    assert project(second, "acme/c")["sessions"] == 1
  end

  test "before the first pass the cache is pending; without a process, too" do
    {_agent, _server, table} = start(%{})

    assert %{"status" => "pending", "generated_at" => nil, "projects" => []} = Costs.cached(table)
    assert %{"status" => "pending"} = Costs.cached(:no_such_costs_table)
  end

  test "the default cadence — the read of ops and the sums, one pass — is at most 15 min" do
    assert Costs.default_interval_ms() <= 15 * 60_000
    assert Costs.interval_ms() <= 15 * 60_000
  end

  defp blob_reads(calls) do
    for {"GET", p} <- calls, [_, sha] <- [String.split(p, "/git/blobs/")], do: sha
  end
end
