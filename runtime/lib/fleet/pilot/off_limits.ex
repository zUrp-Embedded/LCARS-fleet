defmodule Fleet.Pilot.OffLimits do
  @moduledoc """
  What a pod's work on the ticket `n` of `repo` may not change: the paths the org of a member
  project holds there, unless the ticket is a mandate of that org (`Fleet.Project.Org.off_limits/3`,
  `Fleet.OrgMandate`). Read twice on the rail: at delivery (`StepRunConsumer.StepRunBuild`: the
  pod hears of it while its work is in hand) and at the merge seal (`MergeAndPromote`: the only
  point every path to the base branch goes through — a CI trial, a lot from the workshop, a branch
  the forge already had).

  `[]` while the guard is off and outside every org, without reading the ticket; the paths; or
  `{:unknown, reason}` when they cannot be told.
  """

  @doc """
  The paths held off limits for a pod's work on the ticket `n` of `repo` (the module's contract),
  the ticket read through `forge` only when it matters.
  """
  @spec for_ticket(module(), String.t(), pos_integer(), keyword()) ::
          [String.t()] | {:unknown, term()}
  def for_ticket(forge, repo, n, forge_opts) when is_binary(repo) and is_integer(n) do
    Fleet.Project.Org.off_limits(repo, fn -> provenance(forge, repo, n, forge_opts) end)
  end

  defp provenance(forge, repo, n, forge_opts) do
    case forge.get_issue(repo, n, forge_opts) do
      {:ok, issue} ->
        case Fleet.OrgMandate.parse(Map.get(issue, "body")) do
          {:ok, %{meta: meta}} -> {:ok, meta}
          :none -> :none
        end

      other ->
        {:error, {:ticket_unreadable, n, other}}
    end
  end

  @doc "The first of `paths` that lies at or under one of `off_limits`, or nil."
  @spec first_touched([String.t()], [String.t()]) :: String.t() | nil
  def first_touched(paths, off_limits),
    do:
      Enum.find(paths, fn p ->
        Enum.any?(off_limits, &(p == &1 or String.starts_with?(p, &1 <> "/")))
      end)
end
