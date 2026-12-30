defmodule Fleet.Test.Await do
  use Boundary, deps: [], exports: []

  @moduledoc """
  Polls a condition until it holds, against a ceiling measured on the monotonic clock.

  The condition is the event a test waits for; the ceiling only declares the failure. A loaded
  machine slows the success path down, it never turns it into a failure before the ceiling: unlike
  a count of tries times a sleep, the budget is time elapsed, not iterations made, and the
  condition is observed once more after the last sleep, so a condition that came true during it is
  seen.

  Use it for an event no message announces (a registry entry gone, an OS process dead, a file
  written by another process). For a message, `assert_receive` already waits for the message.
  """

  @default_ceiling_ms 30_000
  @interval_ms 10

  @doc "The default ceiling, in milliseconds."
  @spec default_ceiling_ms() :: pos_integer()
  def default_ceiling_ms, do: @default_ceiling_ms

  @doc """
  Returns true as soon as `fun` returns a truthy value, false if it has not by `ceiling_ms`.
  `fun` is called in the caller's process, at least once and once more after the ceiling's sleep.
  """
  @spec until((-> as_boolean(term())), non_neg_integer()) :: boolean()
  def until(fun, ceiling_ms \\ @default_ceiling_ms)
      when is_function(fun, 0) and is_integer(ceiling_ms) and ceiling_ms >= 0 do
    poll(fun, System.monotonic_time(:millisecond) + ceiling_ms)
  end

  defp poll(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(@interval_ms)
        poll(fun, deadline)
    end
  end
end
