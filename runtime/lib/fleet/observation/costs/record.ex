defmodule Fleet.Observation.Costs.Record do
  @moduledoc """
  Reads ONE session cost record — the JSON `Fleet.Spawner.CostLedger` composes into a project's
  `ops` registry — into the few bounded values the aggregate sums, or `:skip`.

  ⚠ A RECORD IS UNTRUSTED INPUT. The system writes it, but from files the agent can write (the pod's
  status line snapshot, its transcripts), and another fleet writes its own records into the same
  branch. So: a bounded size, and only bounded numbers and bounded keys come out — a role, an
  issue number, model ids, UTC days. Neither the `project` the record declares nor its `human` or
  `host` come out: the aggregate files a record under the project whose registry it was read from,
  and under the `<human>@<machine>` directory it lies in.

  A record is skipped — and only that record — when it is not JSON, not an object, of another
  `schema` than 1, when one of the keys schema 1 always writes is ABSENT (`@required`, the 19 keys
  of `CostLedger`'s composition), or when a value it is summed by is out of shape or out of bounds.
  A `null` is not an absent key: `cost_usd: null` (no readable cost), `issue: null` (a pod without
  a ticket, an architect), `cost_by_day: {}`, and `null`s under `duration_ms` or `lines` are valid.
  `duration_ms`, `lines` and the identifiers are required present but not read.
  """

  @max_bytes 65_536
  @max_usd 1_000_000
  @max_days 3_660
  @max_models 32
  @max_tokens 1_000_000_000_000_000
  @max_issue 999_999_999

  @required ~w(schema project human host pod_id role issue session_id segment first_seen updated_at
               closed cost_usd cost_source cost_by_day duration_ms lines models models_complete)
  @token_fields ~w(requests input output cache_read cache_write)
  @role_re ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/
  # The model ids `CostLedger.Transcripts` keeps.
  @model_re ~r/\A[A-Za-z0-9][A-Za-z0-9._:@\[\]-]{0,99}\z/

  @type models :: %{String.t() => %{String.t() => non_neg_integer()}}
  @type t :: %{
          cost: number() | nil,
          by_day: %{String.t() => number()},
          role: String.t(),
          issue: pos_integer() | nil,
          models: models()
        }

  @doc "The largest record read, in bytes: a larger one is skipped without being fetched."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "The keys schema 1 always writes: one of them absent skips the record."
  @spec required_keys() :: [String.t()]
  def required_keys, do: @required

  @doc "The bounded values of a record's raw bytes, or `:skip`."
  @spec parse(binary()) :: {:ok, t()} | :skip
  def parse(bytes) when is_binary(bytes) and byte_size(bytes) <= @max_bytes do
    with {:ok, %{"schema" => 1} = rec} <- Jason.decode(bytes),
         true <- Enum.all?(@required, &Map.has_key?(rec, &1)),
         {:ok, cost} <- cost(rec["cost_usd"]),
         {:ok, by_day} <- by_day(rec["cost_by_day"]),
         {:ok, role} <- role(rec["role"]),
         {:ok, issue} <- issue(rec["issue"]),
         {:ok, models} <- models(rec["models"]) do
      # A record without a cost has no day either: its amounts are nowhere.
      {:ok,
       %{
         cost: cost,
         by_day: if(cost, do: by_day, else: %{}),
         role: role,
         issue: issue,
         models: models
       }}
    else
      _ -> :skip
    end
  end

  def parse(_bytes), do: :skip

  defp cost(nil), do: {:ok, nil}
  defp cost(usd) when is_number(usd) and usd >= 0 and usd <= @max_usd, do: {:ok, usd}
  defp cost(_), do: :error

  defp by_day(days) when is_map(days) and map_size(days) <= @max_days do
    if Enum.all?(days, fn {day, usd} -> day?(day) and amount?(usd) end),
      do: {:ok, days},
      else: :error
  end

  defp by_day(_), do: :error

  defp day?(day) when is_binary(day) and byte_size(day) == 10,
    do: match?({:ok, _}, Date.from_iso8601(day))

  defp day?(_), do: false

  defp amount?(usd), do: is_number(usd) and usd >= 0 and usd <= @max_usd

  defp role(role) when is_binary(role) do
    if Regex.match?(@role_re, role), do: {:ok, role}, else: :error
  end

  defp role(_), do: :error

  defp issue(nil), do: {:ok, nil}
  defp issue(n) when is_integer(n) and n > 0 and n <= @max_issue, do: {:ok, n}
  defp issue(_), do: :error

  defp models(models) when is_map(models) and map_size(models) <= @max_models do
    if Enum.all?(models, fn {id, counts} -> model_id?(id) and counts?(counts) end),
      do: {:ok, Map.new(models, fn {id, counts} -> {id, Map.take(counts, @token_fields)} end)},
      else: :error
  end

  defp models(_), do: :error

  defp model_id?(id), do: is_binary(id) and Regex.match?(@model_re, id)

  defp counts?(counts) when is_map(counts) do
    Enum.all?(@token_fields, fn f ->
      n = Map.get(counts, f)
      is_integer(n) and n >= 0 and n <= @max_tokens
    end)
  end

  defp counts?(_), do: false
end
