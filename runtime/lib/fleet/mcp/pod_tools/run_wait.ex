defmodule Fleet.MCP.PodTools.RunWait do
  @moduledoc """
  How a pod tool waits, within ONE call, for a run of the forge — `run_probe`
  (`Fleet.MCP.PodTools.Probe`) and `ci_trial` (`Fleet.MCP.PodTools.CiTrial`).

  The runs these tools wait on last from minutes to hours (a probe 20 to 57 min, a trial up to
  2 h). The forge is read at a rhythm that follows that length: the first read at once, the next
  after 5 s, each wait doubling up to 40 s, never longer — an end the forge shows is seen at most
  40 s (plus one read) after it, and an hour of run costs about a hundred reads, not thousands.
  The wait never sleeps past the call's deadline: the last read falls on it.

  A read that gets NO answer from the forge — the transport's `{:transport, _}`: a timeout, a refused
  or closed connection — is transient: it is counted, and the wait goes on at the same rhythm. Every
  other answer is the forge's word and ends the wait as it is (an HTTP status, a 404 for a run the
  forge no longer knows, a body of an unexpected shape): retrying it would only hide it. Transient
  errors do not lengthen the call: when they last to its deadline, the wait answers `pending` like a
  run still going, and the tool's next call reads the same run again — it never starts a second one.

  `opts[:poll_ms]` fixes the interval (a test's, or a search that must stay tight);
  `opts[:clock]` (milliseconds, monotonic) and `opts[:sleep]` stand in for the system's clock and
  `Process.sleep/1`, so a test runs an hour of waiting in no time.
  """

  # The moduledoc states these two: change them together.
  @first_interval_ms 5_000
  @max_interval_ms 40_000

  @typedoc "What the wait absorbed: the transient errors, and the last one."
  @type stats :: %{errors: non_neg_integer(), last_error: term()}

  @typedoc """
  One read of the forge: done (with its value), still going (with the phase the run reads), or an
  error — with the phase it leaves the run in when that is known (a finished run whose log could
  not be read is `completed`).
  """
  @type step_result ::
          {:done, term()} | {:wait, String.t()} | {:error, term()} | {:error, term(), String.t()}

  @type outcome ::
          {:done, term(), stats()} | {:pending, String.t(), stats()} | {:error, term(), stats()}

  @doc "Nothing absorbed yet."
  @spec new_stats() :: stats()
  def new_stats, do: %{errors: 0, last_error: nil}

  @doc "True for an answer the forge did not give: the transport's `{:transport, _}`."
  @spec transient?(term()) :: boolean()
  def transient?({:transport, _exception}), do: true
  def transient?(_answer), do: false

  @doc "Now, in monotonic milliseconds, on `opts[:clock]` when given."
  @spec now(keyword()) :: number()
  def now(opts) do
    case Keyword.get(opts, :clock) do
      nil -> System.monotonic_time(:millisecond)
      clock -> clock.()
    end
  end

  @doc "The deadline of a wait of `max_wait_ms` starting now."
  @spec deadline(non_neg_integer(), keyword()) :: number()
  def deadline(max_wait_ms, opts), do: now(opts) + max_wait_ms

  @doc """
  Plays `step` until it is done, until the forge answers something definitive, or until `deadline`
  — then `pending`, with the last phase read (`"unknown"` when no read of this wait got an answer).
  `stats` carries what an earlier wait of the same call absorbed.
  """
  @spec until((-> step_result()), number(), keyword(), stats()) :: outcome()
  def until(step, deadline, opts, stats \\ new_stats()) do
    loop(step, deadline, opts, first_interval(opts), "unknown", stats)
  end

  defp loop(step, deadline, opts, interval, phase, stats) do
    case step.() do
      {:done, value} ->
        {:done, value, stats}

      {:wait, phase} ->
        again(step, deadline, opts, interval, phase, stats)

      {:error, reason} ->
        failed(reason, phase, {step, deadline, opts, interval}, stats)

      {:error, reason, phase} ->
        failed(reason, phase, {step, deadline, opts, interval}, stats)
    end
  end

  defp failed(reason, phase, {step, deadline, opts, interval}, stats) do
    if transient?(reason) do
      stats = %{stats | errors: stats.errors + 1, last_error: reason}
      again(step, deadline, opts, interval, phase, stats)
    else
      {:error, reason, stats}
    end
  end

  defp again(step, deadline, opts, interval, phase, stats) do
    left = deadline - now(opts)

    if left <= 0 do
      {:pending, phase, stats}
    else
      sleep(min(interval, left), opts)
      loop(step, deadline, opts, next_interval(interval, opts), phase, stats)
    end
  end

  defp first_interval(opts), do: Keyword.get(opts, :poll_ms) || @first_interval_ms

  defp next_interval(interval, opts) do
    case Keyword.get(opts, :poll_ms) do
      nil -> min(interval * 2, @max_interval_ms)
      fixed -> fixed
    end
  end

  defp sleep(ms, opts) do
    case Keyword.get(opts, :sleep) do
      nil -> Process.sleep(ms)
      sleep -> sleep.(ms)
    end
  end

  @doc """
  What a tool's answer says of the errors absorbed: nothing when none, else their number and the
  last one (`forge_errors`, `forge_last_error`).
  """
  @spec report(map(), stats()) :: map()
  def report(answer, %{errors: 0}), do: answer

  def report(answer, %{errors: n, last_error: last}) do
    Map.merge(answer, %{"forge_errors" => n, "forge_last_error" => describe(last)})
  end

  @doc "The keys `report/2` adds."
  @spec report_keys() :: [String.t()]
  def report_keys, do: ["forge_errors", "forge_last_error"]

  defp describe({:transport, %{reason: reason}}), do: "transport: #{inspect(reason)}"
  defp describe(other), do: inspect(other)
end
