defmodule Fleet.MCP.SasWarden do
  @moduledoc """
  Time 2 of a contribution: every minute, reads each recorded sas and acts on the captain's word
  (`Fleet.MCP.PodTools.ProjectContribute.Sas.tick/1`) — sends J on his yes, deletes the sas on
  his refusal, retries a failed send without a new yes. Nobody's second gesture is needed: the
  yes reaches the third party within the minute, plus the send itself.

  One pass at a time, in this process: a send (up to 15 min) holds the next pass, so two passes
  never send the same sas. A pass that raises is logged by `Fleet.PeriodicCheck`, the chain goes
  on.

  Options: `:name` (the module by default), `:interval_ms` (60_000), `:sas_opts` (passed to
  `Sas.tick/1`; empty in production).
  """

  use GenServer

  alias Fleet.MCP.PodTools.ProjectContribute.Sas
  alias Fleet.PeriodicCheck

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: PeriodicCheck.start_link(__MODULE__, opts)

  @doc "Runs one pass now and returns its outcomes, without moving the timer."
  @spec check_now(GenServer.server()) :: [{String.t(), term()}]
  def check_now(server \\ __MODULE__), do: GenServer.call(server, :check_now, :infinity)

  @impl GenServer
  def init(opts) do
    state = %{
      interval_ms: Keyword.get(opts, :interval_ms, 60_000),
      sas_opts: Keyword.get(opts, :sas_opts, []),
      last: []
    }

    _ = PeriodicCheck.schedule(:sas_tick, state.interval_ms)
    {:ok, state}
  end

  @impl GenServer
  def handle_info(:sas_tick, state), do: PeriodicCheck.tick(state, :sas_tick, &do_check/1)
  def handle_info(_msg, state), do: {:noreply, state}

  @impl GenServer
  def handle_call(:check_now, _from, state),
    do: PeriodicCheck.check_now(state, &do_check/1, & &1.last)

  defp do_check(state), do: %{state | last: Sas.tick(state.sas_opts)}
end
