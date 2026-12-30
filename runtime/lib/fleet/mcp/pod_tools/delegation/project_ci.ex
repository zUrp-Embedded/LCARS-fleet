defmodule Fleet.MCP.PodTools.Delegation.ProjectCi do
  @moduledoc """
  `project_ci_runs` / `project_ci_log`: a pod reads the CI of ITS project — the runs, their jobs,
  the end of their logs — where a red build says why. Before these, the human pasted the log for
  the architect to know what broke. `project_ci_rerun`: the architect reruns the failed jobs of one
  finished run of its project.

  THE PROJECT COMES FROM THE CHANNEL, never from the wire: the pod's bound repository
  (`Gate.resolve_identity/1`), so a pod reads its own project's CI and no other. The reads are the
  operator's (`FleetOps.runs_of/2`, `FleetOps.log_of/2`): the same bounds, the same rendering, under
  the system identity. A run id of another project is read IN this project's repository, where the
  forge does not have it.

  The rerun is the architect's alone (`Gate.require_architect/1`, the delegation capability): a red
  that comes from outside the code (a third-party service down, a runner lost) leaves the producer
  nothing to fix, and the pilot re-escalates the same red head to the architect until its run is
  rerun (cyclops#201). Failed jobs only: a green job is not run twice. A producer that wants its
  work judged plays `ci_trial`.
  """

  alias Fleet.MCP.PodTools.Delegation.{FleetOps, Gate}

  @doc "The CI runs of the pod's project, newest first, filtered like `fleet_ci_runs`."
  @spec runs(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def runs(args, pod_id) do
    with {:ok, repo} <- bound_repo(pod_id), do: FleetOps.runs_of(repo, without_repo(args))
  end

  @doc "The jobs of one run of the pod's project and the end of their logs, like `fleet_ci_log`."
  @spec log(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def log(args, pod_id) do
    with {:ok, repo} <- bound_repo(pod_id), do: FleetOps.log_of(repo, without_repo(args))
  end

  @doc "Reruns the failed jobs of one finished run of the architect's project, `reason` required."
  @spec rerun(map(), map()) :: {:ok, map()} | {:error, term()}
  def rerun(args, state) do
    with {:ok, %{role: role, repo: repo}} <- Gate.require_architect(state) do
      args = args |> without_repo() |> Map.put("scope", "failed")
      FleetOps.rerun_of(repo, args, role)
    end
  end

  defp bound_repo(pod_id) do
    case Gate.resolve_identity(pod_id) do
      {:ok, %{repo: repo}} when is_binary(repo) and repo != "" -> {:ok, repo}
      {:ok, _unbound} -> {:error, :repo_unbound}
      {:error, _} = err -> err
    end
  end

  # A `repo` sent by habit (the operator's tools take one) decides nothing here.
  defp without_repo(args) when is_map(args), do: Map.delete(args, "repo")
  defp without_repo(_args), do: %{}
end
