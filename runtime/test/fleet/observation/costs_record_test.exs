defmodule Fleet.Observation.Costs.RecordTest do
  @moduledoc """
  One cost record read as untrusted input: what is skipped (not JSON, another schema, a key schema 1
  always writes absent, a value out of shape or bounds) and what is NOT — the `null`s a real record
  carries (`cost_usd`, `issue`, under `duration_ms` and `lines`) and an empty `cost_by_day`.
  """
  use ExUnit.Case, async: true

  alias Fleet.Observation.Costs.Record
  alias Fleet.Observation.CostsForge

  defp raw(overrides \\ %{}), do: overrides |> CostsForge.record() |> Jason.decode!()

  defp parse_map(map), do: map |> Jason.encode!() |> Record.parse()

  test "a record gives its cost, its days, its role, its issue and its models — nothing else" do
    models = %{
      "claude-opus-5-5" => %{
        "requests" => 2,
        "input" => 10,
        "output" => 20,
        "cache_read" => 30,
        "cache_write" => 40,
        "extra" => 9
      }
    }

    assert {:ok, rec} =
             Record.parse(
               CostsForge.record(%{"cost_usd" => 1.5, "issue" => 448, "models" => models})
             )

    assert rec == %{
             cost: 1.5,
             by_day: %{"2026-11-29" => 1.0},
             role: "engineer",
             issue: 448,
             models: %{
               "claude-opus-5-5" => %{
                 "requests" => 2,
                 "input" => 10,
                 "output" => 20,
                 "cache_read" => 30,
                 "cache_write" => 40
               }
             }
           }
  end

  test "the nulls of a real record are values, not absent keys: the record is read" do
    assert {:ok, %{cost: nil, by_day: %{}, issue: nil}} =
             Record.parse(
               CostsForge.record(%{
                 "cost_usd" => nil,
                 "cost_source" => "absent",
                 "cost_by_day" => %{},
                 "issue" => nil,
                 "duration_ms" => %{"total" => nil, "api" => nil},
                 "lines" => %{"added" => nil, "removed" => nil}
               })
             )

    assert {:ok, %{cost: 2.0, by_day: %{}}} =
             Record.parse(CostsForge.record(%{"cost_usd" => 2.0, "cost_by_day" => %{}}))
  end

  test "a record without a cost carries no day, whatever its cost_by_day says" do
    assert {:ok, %{cost: nil, by_day: %{}}} =
             Record.parse(
               CostsForge.record(%{"cost_usd" => nil, "cost_by_day" => %{"2026-11-29" => 9.0}})
             )
  end

  test "invalid JSON, a JSON that is not an object, an unknown or absent schema: skipped" do
    assert Record.parse("{not json") == :skip
    assert Record.parse("[1, 2]") == :skip
    assert Record.parse("") == :skip
    assert parse_map(raw(%{"schema" => 2})) == :skip
    assert parse_map(raw(%{"schema" => "1"})) == :skip
    assert parse_map(Map.delete(raw(), "schema")) == :skip
  end

  test "each key schema 1 writes, absent, skips the record" do
    assert length(Record.required_keys()) == 19

    for key <- Record.required_keys() do
      assert parse_map(Map.delete(raw(), key)) == :skip, "absent #{key} should skip the record"
    end
  end

  test "a value out of shape or out of bounds skips the record" do
    bad = [
      %{"cost_usd" => -0.5},
      %{"cost_usd" => "1.0"},
      %{"cost_usd" => 2_000_000},
      %{"cost_by_day" => %{"2026-13-40" => 1.0}},
      %{"cost_by_day" => %{"yesterday" => 1.0}},
      %{"cost_by_day" => %{"2026-11-29" => -1}},
      %{"cost_by_day" => [1.0]},
      %{"role" => nil},
      %{"role" => "engineer\n<script>"},
      %{"role" => String.duplicate("r", 65)},
      %{"issue" => 0},
      %{"issue" => "448"},
      %{"issue" => 1.5},
      %{"models" => %{"model with spaces" => %{}}},
      %{
        "models" => %{
          "claude" => %{
            "requests" => -1,
            "input" => 0,
            "output" => 0,
            "cache_read" => 0,
            "cache_write" => 0
          }
        }
      },
      %{"models" => %{"claude" => %{"requests" => 1}}},
      %{"models" => []}
    ]

    for overrides <- bad do
      assert Record.parse(CostsForge.record(overrides)) == :skip,
             "#{inspect(overrides)} should skip the record"
    end
  end

  test "a record larger than the bound is skipped unread" do
    big = CostsForge.record(%{"pod_id" => String.duplicate("p", Record.max_bytes())})
    assert byte_size(big) > Record.max_bytes()
    assert Record.parse(big) == :skip
  end
end
