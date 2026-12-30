defmodule Fleet.MCP.Idempotency do
  use GenServer

  @moduledoc """
  Single-flight coordinator for MCP mutations. Concurrent calls with one logical
  key share a result; completed results are never cached, so later intentions run
  against the current world. Rejected results and dead runners promote exactly one
  waiter. Callers execute effects; this process only arbitrates ownership.

  A waiter's wait is bounded HERE, not by its call's timeout: past `:wait_ms` this process takes it
  off the key and answers it `:busy`, and `run/3` returns `:on_busy`'s value — the call in flight
  goes on, unaware. Before, the waiter's `GenServer.call` timed out and the caller saw an exit,
  which the MCP acceptor rendered as a crash (PR #27, 2026-11-01: two `run_probe` calls of each
  judge "crashed" at 210 s while their identical first call waited 25 min for its run, by design).
  Deciding expiry in this process also makes it atomic with promotion: a waiter is promoted, served
  or expired, never two of them, and an expired waiter is never promoted to run.
  """

  @default_wait_ms 180_000

  @typep key :: term()

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Runs a function under per-key single-flight. `:succeeded?` controls whether
  waiters receive its result or one waiter is promoted to retry.

  A duplicate that waited `:wait_ms` (default #{@default_wait_ms} ms) without a result or a
  promotion returns `:on_busy.()` instead — `fun` is NOT run for it. The default `:on_busy`
  returns `{:error, :identical_call_in_flight}`.
  """
  @spec run(key(), (-> result), keyword()) :: result when result: term()
  def run(key, fun, opts \\ []) when is_function(fun, 0) do
    server = Keyword.get(opts, :server, __MODULE__)
    wait = Keyword.get(opts, :wait_ms) || @default_wait_ms
    succeeded? = Keyword.get(opts, :succeeded?, fn _ -> true end)
    on_busy = Keyword.get(opts, :on_busy, fn -> {:error, :identical_call_in_flight} end)

    # The call's timeout is only a backstop for a wedged server: expiry is this process's answer.
    case GenServer.call(server, {:claim, key, wait}, wait + 30_000) do
      :run -> run_and_publish(server, key, fun, succeeded?)
      {:done, result} -> result
      :busy -> on_busy.()
    end
  end

  defp run_and_publish(server, key, fun, succeeded?) do
    result = fun.()

    if succeeded?.(result),
      do: GenServer.cast(server, {:publish, key, result}),
      else: GenServer.cast(server, {:release, key})

    result
  rescue
    e ->
      GenServer.cast(server, {:release, key})
      reraise e, __STACKTRACE__
  catch
    kind, reason ->
      GenServer.cast(server, {:release, key})
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @impl true
  def init(_opts), do: {:ok, %{entries: %{}}}

  @impl true
  def handle_call({:claim, key, wait}, {pid, _} = from, state) do
    case Map.get(state.entries, key) do
      {:running, ref, runner, waiters} ->
        # A stale expiry (the waiter was served or promoted first) finds nothing and does nothing.
        Process.send_after(self(), {:expire_waiter, key, from}, wait)
        {:noreply, put_entry(state, key, {:running, ref, runner, waiters ++ [from]})}

      nil ->
        ref = Process.monitor(pid)
        {:reply, :run, put_entry(state, key, {:running, ref, pid, []})}
    end
  end

  @impl true
  def handle_cast({:publish, key, result}, state) do
    case Map.get(state.entries, key) do
      {:running, ref, _runner, waiters} ->
        Process.demonitor(ref, [:flush])
        Enum.each(waiters, &GenServer.reply(&1, {:done, result}))
        {:noreply, %{state | entries: Map.delete(state.entries, key)}}

      nil ->
        {:noreply, state}
    end
  end

  def handle_cast({:release, key}, state), do: {:noreply, release_entry(state, key)}

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Enum.find(state.entries, fn {_k, e} -> match?({:running, ^ref, _, _}, e) end) do
      {key, _} -> {:noreply, release_entry(state, key)}
      nil -> {:noreply, state}
    end
  end

  def handle_info({:expire_waiter, key, from}, state) do
    case Map.get(state.entries, key) do
      {:running, ref, runner, waiters} ->
        if from in waiters do
          GenServer.reply(from, :busy)
          {:noreply, put_entry(state, key, {:running, ref, runner, List.delete(waiters, from)})}
        else
          {:noreply, state}
        end

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # Promote one waiter on release; never create a retry stampede.
  defp release_entry(state, key) do
    case Map.get(state.entries, key) do
      {:running, ref, _runner, []} ->
        safe_demonitor(ref)
        %{state | entries: Map.delete(state.entries, key)}

      {:running, ref, _runner, [{next_pid, _} = next_from | rest]} ->
        safe_demonitor(ref)
        new_ref = Process.monitor(next_pid)
        GenServer.reply(next_from, :run)
        put_entry(state, key, {:running, new_ref, next_pid, rest})

      _ ->
        state
    end
  end

  defp put_entry(state, key, entry), do: %{state | entries: Map.put(state.entries, key, entry)}
  defp safe_demonitor(ref), do: Process.demonitor(ref, [:flush])
end
