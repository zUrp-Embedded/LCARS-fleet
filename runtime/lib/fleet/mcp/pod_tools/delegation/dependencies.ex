defmodule Fleet.MCP.PodTools.Delegation.Dependencies do
  @moduledoc """
  Adds/removes same-repository dependency edges and attaches creation-time blockers.
  Validates positive distinct ids for individual edits, then delegates to the forge;
  it does not provide a transaction. Retirement owns carry-over.

  An added edge never closes a cycle: the forge accepts one, and every ticket on it then waits on
  the others for good (`wait/depends`), with nothing to say why. Before writing `number` depends
  on `blocker`, `path/5` looks for `blocker` already depending on `number` through open tickets.

  Each edit first reads `number`'s blockers. An edge already there (added) or already gone
  (removed) is the state asked for: it is answered `already_present` / `already_absent` and
  nothing is written — Gitea 1.26.1 would answer either with an empty HTTP 500. A write the
  forge still refuses comes back naming the edit and its status, not the forge's bare body.

  What an org MANDATE waits on is the org's, not the member's (`Delegation.Mandates`): the
  member's architect neither blocks one behind a ticket of its own nor lifts its blockers.
  """

  require Logger

  alias Fleet.MCP.PodTools.Delegation.{DependencyForge, Gate, Mandates}

  # Public for testing partial-failure result shape without full issue creation fixtures.
  # The issue already exists: returned edge failures add a warning rather than losing its id.
  @doc false
  @spec attach_dependencies(module(), String.t(), map(), term()) :: map()
  def attach_dependencies(_forge, _repo, result, nil), do: result
  def attach_dependencies(_forge, _repo, result, []), do: result

  def attach_dependencies(forge, repo, result, blockers) when is_list(blockers) do
    n = Map.get(result, "issue")

    # Missing callbacks degrade the result. Callback exceptions are not caught here.
    case Gate.conforming(DependencyForge, forge) do
      {:ok, _} ->
        failed =
          Enum.reject(blockers, fn b ->
            match?({:ok, _}, forge.add_issue_dependency(repo, n, b, []))
          end)

        report_edges(result, blockers, failed)

      {:error, {:seam_misconfigured, mod, missing}} ->
        Logger.error(
          "Delegation: dependency seam #{inspect(mod)} is missing #{inspect(missing)} — " <>
            "no edge written for issue #{n}"
        )

        report_edges(result, blockers, blockers)
    end
  end

  defp report_edges(result, blockers, []), do: Map.put(result, "depends_on", blockers)

  defp report_edges(result, blockers, failed) do
    result
    |> Map.put("depends_on", blockers -- failed)
    |> Map.put(
      "depends_on_warning",
      "arêtes NON posées sur la forge : #{inspect(failed)} — la contrainte n'est portée que par " <>
        "la prose du brief, fais-la poser par ton humain"
    )
  end

  @doc """
  Adds number's blocker after creation. Does not stop work already admitted;
  admission reads dependencies when the step starts. The returned scope describes
  the forge's closure constraint, not a cancellation of running pods.
  """
  @spec add_dependency(integer(), integer(), map()) :: {:ok, map()} | {:error, term()}
  def add_dependency(number, blocker, state) do
    with {:ok, %{repo: repo}} <- Gate.require_architect(state),
         do: edge(:add, repo, number, blocker)
  end

  @doc """
  Removes number's blocker. Removing the last dependency releases that dependency
  constraint; it does not establish that every other closure condition is satisfied.
  """
  @spec remove_dependency(integer(), integer(), map()) :: {:ok, map()} | {:error, term()}
  def remove_dependency(number, blocker, state) do
    with {:ok, %{repo: repo}} <- Gate.require_architect(state),
         do: edge(:remove, repo, number, blocker)
  end

  # Keep gates visible in the public entry points for mcp.tools_gated's AST check.
  defp edge(op, repo, number, blocker)
       when is_integer(number) and number > 0 and is_integer(blocker) and blocker > 0 and
              number != blocker do
    with {:ok, forge} <- Gate.conforming_forge(),
         {:ok, _} <- Gate.conforming(DependencyForge, forge),
         :ok <- Mandates.refuse_member_hand(forge, repo, number),
         {:ok, present?} <- edge_present?(forge, repo, number, blocker) do
      settle_edge(op, present?, forge, repo, number, blocker)
    end
  end

  # Reject a self-edge locally to avoid an unresolvable dependency.
  defp edge(_op, _repo, number, blocker) when number == blocker,
    do: {:error, {:self_dependency, number}}

  defp edge(_op, _repo, _number, _blocker), do: {:error, :invalid_arguments}

  # Gitea 1.26.1 answers an empty HTTP 500 to an edge already there (`ErrDependencyExists`) or
  # already gone (`ErrDependencyNotExists`). The state the caller asks for is then already the
  # forge's: it is said, and nothing is written. Read in any state — the forge refuses a closed
  # blocker's edge as a duplicate just the same.
  defp edge_present?(forge, repo, number, blocker) do
    case forge.issue_dependencies(repo, number, []) do
      {:ok, deps} when is_list(deps) -> {:ok, depends_on?(deps, blocker)}
      {:ok, other} -> {:error, {:dependencies_unreadable, number, {:unexpected, other}}}
      {:error, reason} -> {:error, {:dependencies_unreadable, number, reason}}
    end
  end

  defp depends_on?(deps, n), do: Enum.any?(deps, &(Map.get(&1, "number") == n))

  defp settle_edge(:add, true, _forge, _repo, n, b),
    do: {:ok, result(n, b, "already_present", unchanged_scope(:add, n, b))}

  defp settle_edge(:remove, false, _forge, _repo, n, b),
    do: {:ok, result(n, b, "already_absent", unchanged_scope(:remove, n, b))}

  defp settle_edge(op, _present?, forge, repo, number, blocker) do
    with {:ok, _} <- apply_edge(op, forge, repo, number, blocker) do
      {:ok, result(number, blocker, written(op), edge_scope(op, number))}
    end
  end

  defp written(:add), do: "added"
  defp written(:remove), do: "removed"

  defp result(number, blocker, edge, scope),
    do: %{"issue" => number, "blocker" => blocker, "edge" => edge, "portee" => scope}

  defp apply_edge(:add, forge, repo, number, blocker) do
    case cycle_through(forge, repo, number, blocker) do
      {:ok, nil} ->
        result = forge.add_issue_dependency(repo, number, blocker, [])
        named_refusal(result, :add, number, blocker)

      {:ok, cycle} ->
        {:error, {:dependency_cycle, render_cycle([number | cycle])}}

      {:error, reason} ->
        {:error, {:dependency_graph_unreadable, reason}}
    end
  end

  defp apply_edge(:remove, forge, repo, number, blocker) do
    result = forge.remove_issue_dependency(repo, number, blocker, [])
    named_refusal(result, :remove, number, blocker)
  end

  # The inverse edge itself (`blocker` depends on `number`) is refused by the forge whatever
  # the tickets' state (`ErrCircularDependency`, an empty 500 again), so it is read here in any
  # state — unlike the longer chains `path/5` follows through open tickets only. That one read
  # of `blocker` seeds the walk, which does not read it again.
  defp cycle_through(forge, repo, number, blocker) do
    case forge.issue_dependencies(repo, blocker, []) do
      {:ok, deps} when is_list(deps) ->
        if depends_on?(deps, number),
          do: {:ok, [blocker, number]},
          else: seeded_path(forge, repo, blocker, number, open_of(deps, []))

      {:ok, other} ->
        {:error, {:dependencies_unreadable, blocker, {:unexpected, other}}}

      {:error, reason} ->
        {:error, {:dependencies_unreadable, blocker, reason}}
    end
  end

  # What the forge says, with what was asked: an empty HTTP body names nothing on its own.
  defp named_refusal({:ok, _} = ok, _op, _number, _blocker), do: ok

  defp named_refusal({:error, {:http, status, _body}}, op, number, blocker),
    do: {:error, {:dependency_write_refused, write_label(op, number, blocker), status}}

  defp named_refusal({:error, reason}, op, number, blocker),
    do: {:error, {:dependency_write_failed, write_label(op, number, blocker), reason}}

  defp write_label(:add, number, blocker), do: "dependency_add ##{number} ← ##{blocker}"
  defp write_label(:remove, number, blocker), do: "dependency_remove ##{number} ← ##{blocker}"

  @max_walk 500

  @doc """
  The chain of open dependencies leading from `from` to `to` (`[from, …, to]`), or nil.

  Walks `issue_dependencies` breadth first. A closed ticket blocks nothing, so it is not followed;
  an edge without a state is read as open. Tickets in `skip` are treated as gone (a ticket being
  retired). Stops at #{@max_walk} tickets with `{:error, :graph_too_large}`.
  """
  @spec path(module(), String.t(), pos_integer(), pos_integer(), [pos_integer()]) ::
          {:ok, [pos_integer()] | nil} | {:error, term()}
  def path(forge, repo, from, to, skip \\ []) do
    walk(forge, repo, :queue.from_list([from]), %{from => nil}, to, skip)
  end

  # `path/5` from `from` whose open blockers are already read (`from` != `to`).
  defp seeded_path(forge, repo, from, to, blockers) do
    next = Enum.reject(blockers, &(&1 == from))
    parents = Enum.reduce(next, %{from => nil}, &Map.put(&2, &1, from))
    walk(forge, repo, :queue.from_list(next), parents, to, [])
  end

  defp walk(forge, repo, queue, parents, to, skip) do
    case :queue.out(queue) do
      {:empty, _} ->
        {:ok, nil}

      {{:value, ^to}, _} ->
        {:ok, chain(parents, to, [])}

      {_, _} when map_size(parents) > @max_walk ->
        {:error, :graph_too_large}

      {{:value, n}, rest} ->
        case open_blockers(forge, repo, n, skip) do
          {:ok, blockers} ->
            next = Enum.reject(blockers, &Map.has_key?(parents, &1))
            parents = Enum.reduce(next, parents, &Map.put(&2, &1, n))
            walk(forge, repo, Enum.reduce(next, rest, &:queue.in/2), parents, to, skip)

          {:error, _} = err ->
            err
        end
    end
  end

  defp open_blockers(forge, repo, n, skip) do
    case forge.issue_dependencies(repo, n, []) do
      {:ok, deps} when is_list(deps) ->
        {:ok, open_of(deps, skip)}

      {:error, reason} ->
        {:error, {:dependencies_unreadable, n, reason}}
    end
  end

  defp open_of(deps, skip) do
    for d <- deps,
        Map.get(d, "state", "open") == "open",
        b <- [Map.get(d, "number")],
        is_integer(b),
        b not in skip,
        uniq: true,
        do: b
  end

  defp chain(_parents, nil, acc), do: acc
  defp chain(parents, n, acc), do: chain(parents, Map.get(parents, n), [n | acc])

  @doc "A cycle as the agent and the human read it: `#a → #b → #a`."
  @spec render_cycle([pos_integer()]) :: String.t()
  def render_cycle(numbers), do: Enum.map_join(numbers, " → ", &"##{&1}")

  defp edge_scope(:add, n),
    do:
      "L'arête est posée sur la forge. Si ##{n} est DÉJÀ en vol, elle ne l'arrête pas — la porte " <>
        "d'admission lit les bloqueurs au DÉMARRAGE du step, et cette lecture a eu lieu. Ce qu'elle " <>
        "bloque est la FERMETURE de ##{n} tant que le bloqueur est ouvert."

  defp edge_scope(:remove, n),
    do:
      "L'arête est levée. Si c'était le dernier bloqueur de ##{n}, il devient fermable " <>
        "immédiatement — la forge ne retient plus rien."

  defp unchanged_scope(:add, n, b),
    do:
      "Rien n'a été écrit : ##{n} dépendait DÉJÀ de ##{b} sur la forge (ouvert ou fermé). " <>
        "L'état demandé est celui de la forge — il n'y a rien à réparer."

  defp unchanged_scope(:remove, n, b),
    do:
      "Rien n'a été écrit : ##{n} ne dépendait DÉJÀ plus de ##{b} sur la forge. " <>
        "L'état demandé est celui de la forge — il n'y a rien à réparer."
end
