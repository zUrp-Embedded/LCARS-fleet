defmodule Fleet.Pilot.CompletionsInFlight do
  @moduledoc """
  The end-of-step completions still running: which ticket and which pod each one is publishing.

  ⚠ A SUBMITTED RESULT OWNS NOTHING IN THE TASK QUEUE, AND ITS PUBLICATION IS STILL READING THE POD'S
  WORKSPACE. `submit_result` moves the task to `:completed`; the completion then runs in a task
  (copy of the forge, fetch of the workspace, gate, push, PR), for as long as that takes. The
  reconciliation counted only `:assigned` work as a lock's owner: past its grace it took the lock
  back, the kick re-dispatched the ticket, and the new incarnation moved the old workspace to its
  morgue — under the publication that was fetching it (beta, teenastro#61, 2026-10-18:
  `{:fetch, {:unsafe_path, …/tree}}`, then a delivery refused for good). This registry is the
  missing owner: while a completion runs, its ticket's lock is owned and its pod is busy.

  Entries live in the completing process (`Registry`, duplicate keys): a completion that returns
  or raises leaves through `track/4`'s `after`, one whose task dies leaves with it. Nothing to
  clean up, nothing that outlives the work. Without the registry (a node where the pilot's step
  mode is off), every read answers « nothing in flight » — the behaviour before it existed.

  ⚠ A CEILING, BECAUSE A STUCK COMPLETION MUST NOT HOLD ITS TICKET FOREVER. Before this registry the
  reclaim freed a ticket whose completion was lost; an entry that protected for ever would trade a
  destroyed delivery for a ticket frozen without a word. Past `@ceiling_ms` an entry protects
  nothing any more, and every read that meets it says so — the publication's own budget
  (`Fleet.PodRepo.Delivery`, 300 s a gesture) leaves room for a replacement and its listing.
  """

  require Logger

  @ceiling_ms 15 * 60_000

  @doc "The registry's child spec, under the pilot's step supervision."
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_arg), do: Registry.child_spec(keys: :duplicate, name: registry())

  @doc """
  Runs `fun` as the completion of ticket `n` of `repo` by `pod_id`, registered for its duration.
  """
  @spec track(String.t(), integer(), String.t() | nil, (-> result)) :: result when result: term()
  def track(repo, n, pod_id, fun) when is_function(fun, 0) do
    keys = keys(repo, n, pod_id)
    began = System.monotonic_time(:millisecond)
    registered = Enum.filter(keys, &register(&1, began))

    try do
      fun.()
    after
      Enum.each(registered, &unregister/1)
    end
  end

  @doc "The issue refs (`{repo, :issue, n}`) of `repo` whose completion is running."
  @spec ticket_refs(String.t()) :: MapSet.t()
  def ticket_refs(repo) when is_binary(repo) do
    registry()
    |> select([{{{:ticket, repo, :"$1"}, :_, :"$2"}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.filter(fn {n, began} -> protecting?({:ticket, repo, n}, began) end)
    |> MapSet.new(fn {n, _began} -> {repo, :issue, n} end)
  end

  @doc "Whether a completion of `pod_id` is running."
  @spec pod?(String.t() | nil) :: boolean()
  def pod?(pod_id) when is_binary(pod_id) do
    Enum.any?(lookup({:pod, pod_id}), fn {_pid, began} -> protecting?({:pod, pod_id}, began) end)
  end

  def pod?(_pod_id), do: false

  defp keys(repo, n, pod_id) do
    ticket = if is_binary(repo) and is_integer(n), do: [{:ticket, repo, n}], else: []
    pod = if is_binary(pod_id) and pod_id != "", do: [{:pod, pod_id}], else: []
    ticket ++ pod
  end

  defp register(key, began) do
    match?({:ok, _}, Registry.register(registry(), key, began))
  rescue
    ArgumentError -> false
  end

  # Within the ceiling it protects; past it, it says it no longer does.
  defp protecting?(key, began) when is_integer(began) do
    age = System.monotonic_time(:millisecond) - began

    if age <= ceiling_ms() do
      true
    else
      Logger.error(
        "CompletionsInFlight: #{inspect(key)} still completing after #{div(age, 1000)} s — " <>
          "past its ceiling, it no longer holds its ticket or its pod; the completion is stuck"
      )

      false
    end
  end

  defp protecting?(_key, _began), do: false

  # The registry's name: the module, on a node. The test suite gives its own (`config/test.exs`),
  # started once (`test_helper.exs`), so the step rail's name stays free for the tests that stand in
  # for its processes.
  defp registry, do: Application.get_env(:lcars_fleet, :pilot_completions_registry, __MODULE__)

  @doc false
  @spec ceiling_ms() :: integer()
  def ceiling_ms, do: Application.get_env(:lcars_fleet, :pilot_completion_ceiling_ms, @ceiling_ms)

  defp unregister(key), do: Registry.unregister(registry(), key)

  defp lookup(key) do
    Registry.lookup(registry(), key)
  rescue
    ArgumentError -> []
  end

  defp select(registry, spec) do
    Registry.select(registry, spec)
  rescue
    ArgumentError -> []
  end
end
