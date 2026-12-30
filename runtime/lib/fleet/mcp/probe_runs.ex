defmodule Fleet.MCP.ProbeRuns do
  @moduledoc """
  The probe runs in flight, keyed by what was asked (repository, workflow, the inputs that name the
  measure). A later identical call — a retry after a timeout, a concurrent call whose single-flight
  wait gave up — waits on that run instead of dispatching another one.

  A run is remembered when it is dispatched and forgotten when its call reaches an end: the run read
  to completion, or a run the forge no longer knows. A transient forge error keeps it — the run goes
  on. An entry older than `@ttl_ms` is dropped when read: a run nobody came back for is not resumed
  hours later with stale facts.

  Successive identical calls dispatched one run each before this module (beta, basilisk runs
  629-631, 2026-10-03: each call timed out, the judge called again).

  A run that reached its END leaves its RESULT behind (`done/2`), kept `@result_ttl_ms`: the same
  request — same repository, workflow and measure inputs, the head among them — is answered with
  it, never measured again. A judge that called again after a run ended dispatched a fresh run of
  the same head each time (beta, basilisk, 2026-10-08 and -10: 31 runs of 8-9 minutes in a day on
  the single runner, every other project's CI queued behind them).

  Memory only: a restart forgets, and the next call dispatches. Without this process, nothing is
  remembered and every call dispatches — the behaviour before it existed, never a refusal.
  """

  use Agent

  # Past this without a call, the run is not the one the caller means. A judge re-calling on
  # `pending` (one call waits 25 min) renews it each time.
  @ttl_ms 60 * 60_000
  # A measure of one head does not change: kept for a working day, then measured afresh.
  @result_ttl_ms 8 * 60 * 60_000

  @doc false
  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(opts \\ []) do
    Agent.start_link(fn -> %{} end, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "The run in flight for this request, or nil (absent, or older than the TTL — then dropped)."
  @spec in_flight(term()) :: pos_integer() | nil
  def in_flight(key) do
    now = System.monotonic_time(:millisecond)

    with_agent(nil, &Agent.get_and_update(&1, fn runs -> lookup(runs, key, now) end))
  end

  defp lookup(runs, key, now) do
    case Map.get(runs, key) do
      {run_id, at} when now - at < @ttl_ms -> {run_id, runs}
      {_run_id, _at} -> {nil, Map.delete(runs, key)}
      _absent_or_done -> {nil, runs}
    end
  end

  @doc "The result this request's run ended with, or nil (none, or older than its TTL — dropped)."
  @spec result(term()) :: map() | nil
  def result(key) do
    now = System.monotonic_time(:millisecond)

    with_agent(nil, &Agent.get_and_update(&1, fn runs -> lookup_result(runs, key, now) end))
  end

  defp lookup_result(runs, key, now) do
    case Map.get(runs, key) do
      {:done, facts, at} when now - at < @result_ttl_ms -> {facts, runs}
      {:done, _facts, _at} -> {nil, Map.delete(runs, key)}
      _other -> {nil, runs}
    end
  end

  @doc "Records the result the request's run ended with, in place of the run in flight."
  @spec done(term(), map()) :: :ok
  def done(key, facts) when is_map(facts) do
    at = System.monotonic_time(:millisecond)
    with_agent(:ok, &Agent.update(&1, fn runs -> Map.put(runs, key, {:done, facts, at}) end))
  end

  @doc "Remembers the run dispatched for this request."
  @spec remember(term(), pos_integer()) :: :ok
  def remember(key, run_id) do
    at = System.monotonic_time(:millisecond)
    with_agent(:ok, &Agent.update(&1, fn runs -> Map.put(runs, key, {run_id, at}) end))
  end

  @doc "Forgets the request once its run has reached an end."
  @spec forget(term()) :: :ok
  def forget(key), do: with_agent(:ok, &Agent.update(&1, fn runs -> Map.delete(runs, key) end))

  @doc false
  @spec reset() :: :ok
  def reset, do: with_agent(:ok, &Agent.update(&1, fn _ -> %{} end))

  defp with_agent(absent, fun) do
    case Process.whereis(__MODULE__) do
      nil -> absent
      pid -> fun.(pid)
    end
  catch
    :exit, _ -> absent
  end
end
