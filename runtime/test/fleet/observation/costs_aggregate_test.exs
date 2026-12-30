defmodule Fleet.Observation.Costs.AggregateTest do
  @moduledoc """
  The sums of one project, on fixtures whose expected values are written by hand below (every
  amount a binary-exact float, so the sums are exact whatever their order). Today is 2026-11-29
  UTC: the seven days are 2026-11-23 … 2026-11-29.
  """
  use ExUnit.Case, async: true

  alias Fleet.Observation.Costs.Aggregate
  alias Fleet.Observation.Costs.Record
  alias Fleet.Observation.CostsForge

  @today ~D[2026-11-29]
  @at "2026-11-29T10:00:00Z"
  @no_tokens %{"input" => 0, "cache_write" => 0, "cache_read" => 0, "output" => 0}

  defp read(overrides) do
    {:ok, rec} = overrides |> CostsForge.record() |> Record.parse()
    {:ok, rec}
  end

  defp tokens(r, i, o, cr, cw),
    do: %{"requests" => r, "input" => i, "output" => o, "cache_read" => cr, "cache_write" => cw}

  setup do
    entries = [
      # r1 — alice, engineer #448: 1.5, of which 0.5 today and 1.0 yesterday.
      {"alice@m1",
       read(%{
         "role" => "engineer",
         "issue" => 448,
         "cost_usd" => 1.5,
         "cost_by_day" => %{"2026-11-29" => 0.5, "2026-11-28" => 1.0},
         "models" => %{"claude-opus-5-5" => tokens(2, 10, 20, 30, 40)}
       })},
      # r2 — bob on another machine, an architect (no issue): 2.25, of which 2.0 on 11-22 (outside
      # the seven days) and 0.25 on 11-23 (the first of them).
      {"bob@m2",
       read(%{
         "role" => "architect",
         "issue" => nil,
         "cost_usd" => 2.25,
         "cost_by_day" => %{"2026-11-22" => 2.0, "2026-11-23" => 0.25}
       })},
      # r3 — alice, no readable cost: in sessions and uncosted, in no amount; its tokens count.
      {"alice@m1",
       read(%{
         "role" => "engineer",
         "issue" => 448,
         "cost_usd" => nil,
         "cost_by_day" => %{"2026-11-29" => 9.0},
         "models" => %{
           "claude-opus-5-5" => tokens(1, 1, 1, 1, 1),
           "claude-haiku-4-5" => tokens(3, 4, 5, 6, 7)
         }
       })},
      # r4 — alice, scoper #12: 0.75 today.
      {"alice@m1",
       read(%{
         "role" => "scoper",
         "issue" => 12,
         "cost_usd" => 0.75,
         "cost_by_day" => %{"2026-11-29" => 0.75}
       })},
      # r5 — unreadable.
      {"alice@m1", :skip}
    ]

    {:ok, entries: entries}
  end

  test "counts: sessions are the records read, uncosted the null costs, skipped the others",
       %{entries: entries} do
    agg = Aggregate.project("acme/a", entries, @today, @at)

    assert agg["project"] == "acme/a"
    assert agg["generated_at"] == @at
    assert agg["sessions"] == 4
    assert agg["uncosted_sessions"] == 1
    assert agg["skipped"] == 1
  end

  test "amounts: total, seven days, today, by day — computed by hand", %{entries: entries} do
    agg = Aggregate.project("acme/a", entries, @today, @at)

    # 1.5 + 2.25 + 0.75 (r3's null is in no amount)
    assert agg["total_usd"] == 4.5
    # 11-29: 0.5 + 0.75 · 11-28: 1.0 · 11-23: 0.25 · 11-22: 2.0 (r3's 9.0 nowhere)
    assert agg["by_day"] == %{
             "2026-11-29" => 1.25,
             "2026-11-28" => 1.0,
             "2026-11-23" => 0.25,
             "2026-11-22" => 2.0
           }

    assert agg["today_usd"] == 1.25
    # 1.25 + 1.0 + 0.25 — 11-23 is in, 11-22 is out
    assert agg["last_7d_usd"] == 2.5
  end

  test "splits: by human (both humans), by role, by issue (null issue apart)",
       %{entries: entries} do
    agg = Aggregate.project("acme/a", entries, @today, @at)

    assert agg["by_human"] == %{"alice@m1" => 2.25, "bob@m2" => 2.25}
    assert agg["by_role"] == %{"engineer" => 1.5, "architect" => 2.25, "scoper" => 0.75}
    assert agg["by_issue"] == %{"448" => 1.5, "12" => 0.75}
    assert agg["unticketed_usd"] == 2.25
  end

  test "tokens by model: every record read, costed or not", %{entries: entries} do
    agg = Aggregate.project("acme/a", entries, @today, @at)

    assert agg["by_model"] == %{
             "claude-opus-5-5" => tokens(3, 11, 21, 31, 41),
             "claude-haiku-4-5" => tokens(3, 4, 5, 6, 7)
           }
  end

  # The four counters split by role and by issue: input, cache_write, cache_read, output.
  defp four(i, cw, cr, o),
    do: %{"input" => i, "cache_write" => cw, "cache_read" => cr, "output" => o}

  test "tokens by role and by issue: the records of the dollars, uncosted included, all models",
       %{entries: entries} do
    # r6 — bob, a costed architect without an issue, two models: its tokens are unticketed.
    r6 =
      {"bob@m2",
       read(%{
         "role" => "architect",
         "issue" => nil,
         "cost_usd" => 0.5,
         "cost_by_day" => %{"2026-11-29" => 0.5},
         "models" => %{
           "claude-opus-5-5" => tokens(9, 100, 200, 300, 400),
           "claude-haiku-4-5" => tokens(9, 1000, 2000, 3000, 4000)
         }
       })}

    agg = Aggregate.project("acme/a", entries ++ [r6], @today, @at)

    # engineer #448: r1 (costed, opus 10/20/30/40) + r3 (uncosted, opus 1/1/1/1 + haiku 4/5/6/7).
    # input 10+1+4 · cache_write 40+1+7 · cache_read 30+1+6 · output 20+1+5
    engineer = four(15, 48, 37, 26)
    # architect: r2 names no model (unknown, no zeros added) + r6 (opus + haiku).
    architect = four(1100, 4400, 3300, 2200)

    # scoper (r4) names no model: its tokens are unknown, it has no key.
    assert agg["tokens_by_role"] == %{"engineer" => engineer, "architect" => architect}
    assert agg["tokens_by_issue"] == %{"448" => engineer}
    assert agg["unticketed_tokens"] == architect
    assert agg["tokens"] == four(1115, 4448, 3337, 2226)
    # The dollars of the same records are unchanged by r6's tokens.
    assert agg["by_role"] == %{"engineer" => 1.5, "architect" => 2.75, "scoper" => 0.75}
  end

  test "tokens: the project total is by_model's, requests aside", %{entries: entries} do
    agg = Aggregate.project("acme/a", entries, @today, @at)

    sum = fn f -> agg["by_model"] |> Map.values() |> Enum.map(& &1[f]) |> Enum.sum() end
    assert agg["tokens"] == Map.new(~w(input cache_write cache_read output), &{&1, sum.(&1)})
    assert agg["unticketed_tokens"] == @no_tokens
  end

  test "a project without records: zeros and empty splits" do
    agg = Aggregate.project("acme/b", [], @today, @at)

    assert %{
             "sessions" => 0,
             "uncosted_sessions" => 0,
             "skipped" => 0,
             "total_usd" => 0,
             "last_7d_usd" => 0,
             "today_usd" => 0,
             "by_day" => %{},
             "by_human" => %{},
             "by_role" => %{},
             "by_issue" => %{},
             "by_model" => %{},
             "tokens" => @no_tokens,
             "tokens_by_role" => %{},
             "tokens_by_issue" => %{},
             "unticketed_tokens" => @no_tokens
           } = agg
  end
end
