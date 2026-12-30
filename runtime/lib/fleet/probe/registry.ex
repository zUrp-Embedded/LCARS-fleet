defmodule Fleet.Probe.Registry do
  @moduledoc """
  The probe list in memory: one entry per probe name, with its description, the time of its last
  call (the runtime's clock, never the probe's), its orders in waiting and its latest results —
  and, for a probe whose call is open, the caller to answer when an order arrives.

  ⚠ EXPIRY IS WRITTEN ONCE, BY THE WRITER, AND CHECKED ON READ. A call sets `seen_at_ms` and
  `expires_at_ms = seen_at_ms + 150 s` (three long calls of 50 s). Readers only compare
  `expires_at_ms` to the clock: `list/1` drops what has expired, `enqueue/5` refuses an expired
  name, `poll/5` starts an expired one afresh. No timer sweeps the list — the only timer here is
  the end of ONE open call's wait.

  An expired probe's orders leave with it. A probe that calls again after expiry starts with an
  empty queue: an order nobody fetched in 150 s describes a decision that is no longer current.

  WHAT A DELIVERED ORDER BECOMES. It stays in `pending`, marked `delivered_at_ms`, until the probe
  returns its result (`{id, ok, sortie}`) on a later call — then it moves to `results` and is no
  longer pending. It is never delivered twice: replaying `restart` because an answer got lost
  would restart twice. If the probe never answers, the order leaves when the probe expires. A
  result whose id matches no pending order (a runtime restarted in between) is dropped.

  WHO GAVE AN ORDER. Every order carries `ordered_by` — the pod_id of the architect that
  deposited it, or `"human"` for the human's CLI — in its `pending` entry and in its `results`
  entry, and each deposit writes one log line naming the probe, the verb, the id and the giver.
  The probe never sees it: what it receives is `id`, `verb` and `args` only.

  Bounds, because every name is declared by the caller: 64 probes, 16 pending orders per probe,
  the 10 latest results per probe, 4 KiB of encoded `args` per order.
  """

  use GenServer

  require Logger

  @verbs ~w(start stop restart status update)
  @ttl_ms 150_000
  @max_probes 64
  @max_pending 16
  @max_results 10
  @max_args_bytes 4_096

  @type order :: %{id: String.t(), verb: String.t(), args: map()}
  @type result :: %{id: String.t(), ok: boolean(), sortie: String.t()}
  @type entry :: %{
          name: String.t(),
          description: map(),
          seen_at_ms: integer(),
          expires_at_ms: integer(),
          pending: [map()],
          results: [map()]
        }

  @doc "The verbs an order may carry (D7)."
  @spec verbs() :: [String.t()]
  def verbs, do: @verbs

  @doc "How long an entry lives after its last call, in milliseconds."
  @spec ttl_ms() :: pos_integer()
  def ttl_ms, do: @ttl_ms

  @doc """
  Options: `:name` (default `#{inspect(__MODULE__)}`; `nil` for an unnamed instance) and
  `:clock` (a zero-arity function returning milliseconds, default `System.os_time/1`).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  One call of the probe `name`: records its description and the results it returns, then answers
  with its undelivered orders — at once if there are some, otherwise when one is deposited, or
  `[]` after `wait_ms`. Returns `{:ok, orders}` or `{:error, :too_many_probes}`.

  Inputs are trusted as validated by `Fleet.Probe.Door`. A newer call of the same name releases
  an older open one with `[]`.
  """
  @spec poll(GenServer.server(), String.t(), map(), [result()], non_neg_integer()) ::
          {:ok, [order()]} | {:error, :too_many_probes}
  def poll(server, name, description, results, wait_ms) do
    GenServer.call(server, {:poll, name, description, results, wait_ms}, wait_ms + 5_000)
  end

  @doc """
  Deposits an order given by `ordered_by`. See `Fleet.Probe.enqueue/4` for the causes of refusal.
  """
  @spec enqueue(GenServer.server(), String.t(), term(), term(), String.t()) ::
          {:ok, order()} | {:error, atom()}
  def enqueue(server, name, verb, args, ordered_by)
      when is_binary(ordered_by) and ordered_by != "" do
    with :ok <- check_verb(verb),
         :ok <- check_args(args),
         {:ok, order} <- GenServer.call(server, {:enqueue, name, verb, args, ordered_by}) do
      # Written by the depositor's process, once the registry holds the order.
      Logger.info("Probe: order #{order.id} #{verb} deposited for probe #{name} by #{ordered_by}")
      {:ok, order}
    end
  end

  @doc "The live entries, sorted by name."
  @spec list(GenServer.server()) :: [entry()]
  def list(server), do: GenServer.call(server, :list)

  defp check_verb(verb) when verb in @verbs, do: :ok
  defp check_verb(_verb), do: {:error, :unknown_verb}

  defp check_args(args) when is_map(args) do
    case Jason.encode(args) do
      {:ok, raw} when byte_size(raw) <= @max_args_bytes -> :ok
      _ -> {:error, :bad_args}
    end
  end

  defp check_args(_args), do: {:error, :bad_args}

  @impl GenServer
  def init(opts) do
    clock = Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end)
    {:ok, %{probes: %{}, waiters: %{}, clock: clock}}
  end

  @impl GenServer
  def handle_call({:poll, name, description, results, wait_ms}, from, state) do
    now = state.clock.()
    state = drop_expired(state, now)

    if Map.has_key?(state.probes, name) or map_size(state.probes) < @max_probes do
      entry =
        state.probes
        |> Map.get(name, %{orders: [], results: []})
        |> apply_results(results, now)
        |> Map.merge(%{description: description, seen_at_ms: now, expires_at_ms: now + @ttl_ms})

      state = state |> release_waiter(name) |> put_in([:probes, name], entry)

      case take_undelivered(state, name, now) do
        {[], state} when wait_ms > 0 -> {:noreply, add_waiter(state, name, from, wait_ms)}
        {orders, state} -> {:reply, {:ok, orders}, state}
      end
    else
      {:reply, {:error, :too_many_probes}, state}
    end
  end

  def handle_call({:enqueue, name, verb, args, ordered_by}, _from, state) do
    now = state.clock.()

    case Map.fetch(state.probes, name) do
      :error ->
        {:reply, {:error, :unknown_probe}, state}

      {:ok, %{expires_at_ms: exp}} when exp <= now ->
        {:reply, {:error, :probe_expired}, drop_expired(state, now)}

      {:ok, %{orders: orders}} when length(orders) >= @max_pending ->
        {:reply, {:error, :queue_full}, state}

      {:ok, entry} ->
        order = %{
          id: new_id(),
          verb: verb,
          args: args,
          queued_at_ms: now,
          delivered_at_ms: nil,
          ordered_by: ordered_by
        }

        state = put_in(state, [:probes, name], %{entry | orders: entry.orders ++ [order]})
        {:reply, {:ok, wire(order)}, wake(state, name, now)}
    end
  end

  def handle_call(:list, _from, state) do
    now = state.clock.()
    state = drop_expired(state, now)

    entries =
      state.probes
      |> Enum.sort_by(fn {name, _} -> name end)
      |> Enum.map(fn {name, e} ->
        %{
          name: name,
          description: e.description,
          seen_at_ms: e.seen_at_ms,
          expires_at_ms: e.expires_at_ms,
          pending: e.orders,
          results: e.results
        }
      end)

    {:reply, entries, state}
  end

  @impl GenServer
  def handle_info({:wait_over, name, ref}, state) do
    case state.waiters do
      %{^name => %{ref: ^ref}} -> {:noreply, release_waiter(state, name)}
      _ -> {:noreply, state}
    end
  end

  # The caller of an open call died (its connection was cut): nobody is left to hand an order to.
  def handle_info({:DOWN, mref, :process, _pid, _reason}, state) do
    case Enum.find(state.waiters, fn {_name, w} -> w.mref == mref end) do
      {name, w} ->
        _ = Process.cancel_timer(w.timer)
        {:noreply, %{state | waiters: Map.delete(state.waiters, name)}}

      nil ->
        {:noreply, state}
    end
  end

  # Expired entries leave on every read, with their orders; an open call cannot outlive its
  # entry (its wait is bounded well under the 150 s), so no waiter is orphaned here.
  defp drop_expired(state, now) do
    %{state | probes: Map.reject(state.probes, fn {_n, e} -> e.expires_at_ms <= now end)}
  end

  defp apply_results(entry, results, now) do
    Enum.reduce(results, entry, fn %{id: id} = r, acc ->
      case Enum.split_with(acc.orders, &(&1.id == id)) do
        {[order], rest} ->
          done = %{
            id: id,
            verb: order.verb,
            args: order.args,
            ok: r.ok,
            sortie: r.sortie,
            received_at_ms: now,
            ordered_by: order.ordered_by
          }

          %{acc | orders: rest, results: Enum.take([done | acc.results], @max_results)}

        {[], _} ->
          acc
      end
    end)
  end

  defp take_undelivered(state, name, now) do
    entry = state.probes[name]
    {fresh, _} = Enum.split_with(entry.orders, &is_nil(&1.delivered_at_ms))

    orders =
      Enum.map(entry.orders, fn o ->
        if is_nil(o.delivered_at_ms), do: %{o | delivered_at_ms: now}, else: o
      end)

    {Enum.map(fresh, &wire/1), put_in(state, [:probes, name, :orders], orders)}
  end

  defp add_waiter(state, name, {pid, _} = from, wait_ms) do
    ref = make_ref()
    timer = Process.send_after(self(), {:wait_over, name, ref}, wait_ms)
    w = %{from: from, ref: ref, timer: timer, mref: Process.monitor(pid)}
    put_in(state, [:waiters, name], w)
  end

  # Answers the open call of `name`, if any, with `[]` — its wait is over, or a newer call took
  # its place.
  defp release_waiter(state, name) do
    case Map.pop(state.waiters, name) do
      {nil, _} ->
        state

      {w, rest} ->
        finish(w)
        GenServer.reply(w.from, {:ok, []})
        %{state | waiters: rest}
    end
  end

  # An order arrived: the open call of `name`, if any, leaves with every undelivered order.
  defp wake(state, name, now) do
    case Map.pop(state.waiters, name) do
      {nil, _} ->
        state

      {w, rest} ->
        finish(w)
        {orders, state} = take_undelivered(%{state | waiters: rest}, name, now)
        GenServer.reply(w.from, {:ok, orders})
        state
    end
  end

  defp finish(w) do
    _ = Process.cancel_timer(w.timer)
    true = Process.demonitor(w.mref, [:flush])
    :ok
  end

  defp wire(order), do: Map.take(order, [:id, :verb, :args])

  defp new_id, do: 8 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
end
