defmodule Fleet.MCP.PodTools.Delegation.Probes do
  @moduledoc """
  `probe_list` / `probe_order`: the architects pilot the probes of their fleet — machines of the
  LAN outside the fleet, which call the deck and fetch their orders from it (`Fleet.Probe`).

  EVERY ARCHITECT, EVERY PROBE, NO RESERVATION (D6). The gate is the delegation capability
  (`Gate.require_architect/1`), read from the channel identity. A probe belongs to the human's
  fleet, not to a project: the gate still wants the architect bound to its project, but that
  repository chooses nothing here. Starfleet, the producers and the judges carry neither tool,
  and the gate refuses them if they call anyway.

  THE GIVER IS THE CHANNEL'S POD_ID, never a wire argument: it is written in the order
  (`ordered_by`) and in the deposit's log line, so an architect who sees a `restart` waiting knows
  who put it there without reading the logs.

  Neither tool waits for a result: an order's result is read in the list, after the probe's next
  call. Not `run_probe`, which is a judge's test-relevance probe and has nothing to do with these
  machines.
  """

  alias Fleet.MCP.PodTools.Delegation.Gate

  @doc "The live probes of this fleet, as `GET /api/probes` serves them (`probes`, `count`)."
  @spec list(map()) :: {:ok, map()} | {:error, term()}
  def list(state) do
    with {:ok, _identity} <- Gate.require_architect(state) do
      probes = Fleet.Probe.list()
      {:ok, %{probes: probes, count: length(probes)}}
    end
  end

  @doc """
  Deposits one order (`name`, `verb`, optional `args`) given by the calling architect. Returns the
  order's id; a refusal carries the cause of `Fleet.Probe.enqueue/4` and its sentence, and
  deposits nothing.
  """
  @spec order(map(), map()) :: {:ok, map()} | {:error, term()}
  def order(args, state) do
    with {:ok, _identity} <- Gate.require_architect(state),
         {:ok, name, verb, order_args} <- read_order(args) do
      ordered_by = state.pod_id

      case Fleet.Probe.enqueue(name, verb, order_args, ordered_by) do
        {:ok, order} ->
          {:ok, Map.merge(order, %{probe: name, ordered_by: ordered_by})}

        {:error, cause} ->
          {:error, {cause, Fleet.Probe.why(cause)}}
      end
    end
  end

  defp read_order(%{"name" => name, "verb" => verb} = args)
       when is_binary(name) and is_binary(verb) do
    {:ok, name, verb, Map.get(args, "args", %{})}
  end

  defp read_order(_args), do: {:error, :invalid_arguments}
end
