defmodule Fleet.Observation.Costs.Aggregate do
  @moduledoc """
  Sums the records of ONE project into the entry `/api/costs` serves for it. Pure: the records come
  already read (`Fleet.Observation.Costs.Record`), each with the `<human>@<machine>` directory it
  lies in, and the day is given.

  The rules, the ones T3 reads:

    * `sessions` counts the records read, a record being one SEGMENT of a session
      (`Fleet.Spawner.CostLedger`): a session cut in N segments counts N. `uncosted_sessions` counts
      those with `cost_usd: null`; they are in no amount. `skipped` counts the records left out.
    * `total_usd` sums the `cost_usd` that are not null; `by_human` (by directory), `by_role` and
      `by_issue` split that same sum. `by_issue` has a key only for a record with an issue number;
      the cost of the records with `issue: null` (architects, pods without a ticket) is
      `unticketed_usd`, so `by_issue` plus `unticketed_usd` is `total_usd`.
    * `by_day` adds the records' `cost_by_day`, day by day. A record dates its cost only there: each
      increase of a segment's cumul goes to the UTC day of the reading that saw it — never to the
      record's `updated_at`. `today_usd` is `by_day` of the UTC day `today`, `last_7d_usd` the sum
      of `by_day` over the seven UTC days ending on `today`, `today` included.
    * `by_model` adds the tokens of every record read, costed or not: tokens are not amounts.
    * `tokens` sums the tokens of those same records — costed or not, like `by_model` — in four
      counters, `input`, `cache_write`, `cache_read`, `output`, over all their models;
      `tokens_by_role`, `tokens_by_issue` and `unticketed_tokens` (the records with `issue: null`)
      split that sum. `tokens` and `unticketed_tokens` are always there (zeros without tokens). A
      role or an issue has a key in its split only once one of its records carries at least one
      model: a role or an issue none of whose records names a model has unknown tokens, not zero.
      Tokens are not dated: `cost_by_day` dates only dollars, so there are no tokens by day.

  The sums follow the records' order: two orders can differ in the last bits of a float, and no
  rounding is imposed.
  """

  alias Fleet.Observation.Costs.Record

  @type entry :: {String.t(), {:ok, Record.t()} | :skip}

  # The four token counters of the splits: `requests` counts calls, not tokens.
  @token_counters ~w(input cache_write cache_read output)
  @zero_tokens Map.new(@token_counters, &{&1, 0})

  @doc """
  The aggregate of `project` from its `entries`, as of the UTC day `today`. `generated_at` is the
  pass's ISO 8601 instant, or nil for a project never read (`Fleet.Observation.Costs`).
  """
  @spec project(String.t(), [entry()], Date.t(), String.t() | nil) :: map()
  def project(project, entries, %Date{} = today, generated_at) do
    sums =
      Enum.reduce(entries, empty(), fn
        {_dir, :skip}, sums -> %{sums | skipped: sums.skipped + 1}
        {dir, {:ok, rec}}, sums -> add(sums, dir, rec)
      end)

    week = for d <- 0..6, do: today |> Date.add(-d) |> Date.to_iso8601()

    %{
      "project" => project,
      "generated_at" => generated_at,
      "sessions" => sums.sessions,
      "uncosted_sessions" => sums.uncosted,
      "skipped" => sums.skipped,
      "total_usd" => sums.total,
      "last_7d_usd" => Enum.reduce(week, 0, &(Map.get(sums.by_day, &1, 0) + &2)),
      "today_usd" => Map.get(sums.by_day, Date.to_iso8601(today), 0),
      "unticketed_usd" => sums.unticketed,
      "by_day" => sums.by_day,
      "by_human" => sums.by_human,
      "by_role" => sums.by_role,
      "by_issue" => sums.by_issue,
      "by_model" => sums.by_model,
      "tokens" => sums.tokens,
      "tokens_by_role" => sums.tokens_by_role,
      "tokens_by_issue" => sums.tokens_by_issue,
      "unticketed_tokens" => sums.unticketed_tokens
    }
  end

  defp empty do
    %{
      sessions: 0,
      uncosted: 0,
      skipped: 0,
      total: 0,
      unticketed: 0,
      by_day: %{},
      by_human: %{},
      by_role: %{},
      by_issue: %{},
      by_model: %{},
      tokens: @zero_tokens,
      tokens_by_role: %{},
      tokens_by_issue: %{},
      unticketed_tokens: @zero_tokens
    }
  end

  defp add(sums, dir, rec) do
    sums = %{sums | sessions: sums.sessions + 1, by_model: add_models(sums.by_model, rec.models)}
    sums = add_tokens(sums, rec)

    case rec.cost do
      nil ->
        %{sums | uncosted: sums.uncosted + 1}

      usd ->
        %{
          sums
          | total: sums.total + usd,
            by_day: Enum.reduce(rec.by_day, sums.by_day, fn {d, x}, m -> plus(m, d, x) end),
            by_human: plus(sums.by_human, dir, usd),
            by_role: plus(sums.by_role, rec.role, usd)
        }
        |> add_issue(rec.issue, usd)
    end
  end

  defp add_issue(sums, nil, usd), do: %{sums | unticketed: sums.unticketed + usd}

  defp add_issue(sums, n, usd),
    do: %{sums | by_issue: plus(sums.by_issue, Integer.to_string(n), usd)}

  # The record's tokens, costed or not. Without a model, its tokens are unknown: it gives a role
  # or an issue no key — zeros would say « no tokens ».
  defp add_tokens(sums, %{models: models}) when map_size(models) == 0, do: sums

  defp add_tokens(sums, rec) do
    t = record_tokens(rec.models)
    sums = %{sums | tokens: add_counts(sums.tokens, t)}
    sums = %{sums | tokens_by_role: plus_tokens(sums.tokens_by_role, rec.role, t)}

    case rec.issue do
      nil ->
        %{sums | unticketed_tokens: add_counts(sums.unticketed_tokens, t)}

      n ->
        %{sums | tokens_by_issue: plus_tokens(sums.tokens_by_issue, Integer.to_string(n), t)}
    end
  end

  defp record_tokens(models) do
    Enum.reduce(models, @zero_tokens, fn {_id, counts}, acc ->
      add_counts(acc, Map.take(counts, @token_counters))
    end)
  end

  defp plus_tokens(map, key, t), do: Map.update(map, key, t, &add_counts(&1, t))

  defp add_models(by_model, models) do
    Enum.reduce(models, by_model, fn {id, counts}, m ->
      Map.update(m, id, counts, &add_counts(&1, counts))
    end)
  end

  defp add_counts(prev, counts), do: Map.merge(prev, counts, fn _field, a, b -> a + b end)

  defp plus(map, key, x), do: Map.update(map, key, x, &(&1 + x))
end
