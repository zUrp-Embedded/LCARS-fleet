defmodule Fleet.Test.StatemProbe do
  use Boundary, deps: [], exports: []

  @moduledoc """
  Observes a live `:gen_statem` through OTP's `sys` interface, without touching its code: the
  time-outs it has armed, and the events it takes in.

  A test that must conclude that a time-out fired (or never fires) waits for that time-out, not
  for a duration: `pending_timeouts/1` reads what is armed, `forward_events/2` sends the test each
  event the machine receives that matches a predicate. Both are system messages, served between
  two events of the machine, never in the middle of one.
  """

  @call_ms 30_000

  @doc """
  The time-outs armed in the machine, as `{type, content}`: `{:state_timeout, msg}`,
  `{{:timeout, name}, msg}` or `{:timeout, msg}`. A time-out armed with `:infinity` is not armed.
  Exits if the machine is not alive.
  """
  @spec pending_timeouts(:gen_statem.server_ref()) :: [{term(), term()}]
  def pending_timeouts(statem) do
    {:status, _pid, _module, items} = :sys.get_status(statem, @call_ms)
    sections = for {:data, data} when is_list(data) <- List.last(items), do: data

    case Enum.find_value(sections, &List.keyfind(&1, ~c"Time-outs", 0)) do
      {_, {_count, timeouts}} -> timeouts
      nil -> raise ArgumentError, "no Time-outs entry in the status of #{inspect(statem)}"
    end
  end

  @doc "Whether `timeout` (`{type, content}`, as `pending_timeouts/1` lists them) is armed."
  @spec pending?(:gen_statem.server_ref(), {term(), term()}) :: boolean()
  def pending?(statem, timeout), do: timeout in pending_timeouts(statem)

  @doc """
  From now on, sends the caller `{ref, event}` for each event the machine takes in that `wanted?`
  accepts, and returns `ref`. `event` is the `sys` debug entry `{:in, {type, content}, state}`,
  logged when the event is received, before the machine handles it: a call the caller makes after
  the message is served once that event is handled.
  """
  @spec forward_events(:gen_statem.server_ref(), (term() -> as_boolean(term()))) :: reference()
  def forward_events(statem, wanted?) when is_function(wanted?, 1) do
    test = self()
    ref = make_ref()

    forward = fn func_state, event, _name ->
      if wanted?.(event), do: send(test, {ref, event})
      func_state
    end

    :ok = :sys.install(statem, {forward, nil}, @call_ms)
    ref
  end
end
