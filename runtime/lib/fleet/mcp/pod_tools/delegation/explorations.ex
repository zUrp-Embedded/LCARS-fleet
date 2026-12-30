defmodule Fleet.MCP.PodTools.Delegation.Explorations do
  @moduledoc """
  `exploration_snapshot`: the architect reads the kept branch of a CLOSED EXPLORATION of its
  project. The `exploration` card closes a ticket on its delivery branch, without a PR
  (`issue_status`: `explored`, with its `branch`), and nothing enters `main`: the result note and
  the proof of concept live on that branch only, which no face mounted in a pod holds and which no
  pod can read on the forge. The system copies it into the architect's workshop face
  (`Fleet.Project.ExplorationSnapshot`), out of the face's history: the architect alone reads it.

  THE PROJECT COMES FROM THE CHANNEL (`Gate.require_architect/1`). A `repo` argument naming
  another project is refused (`{:not_your_project, repo}`), never silently swapped. The target is
  named by its ticket number — its delivery branches read on the forge, as `issue_status` reads
  them; several are listed in the refusal, and the call is made again with the branch — or by the
  branch itself, which must be a ticket's delivery branch (`lcars/issue-<n>-<role>`). Either way
  the ticket must be a closed exploration (closed, `stage/explored`, not merged).
  """

  require Logger

  alias Fleet.Forge.Payload
  alias Fleet.Labels
  alias Fleet.MCP.PodTools.Delegation.Gate

  @explored_label Labels.stage_prefix() <> Labels.stage_explored()
  @merged_label Labels.stage_prefix() <> Labels.stage_merged()

  @doc """
  Takes the copy of the kept branch of a closed exploration of the architect's project. Arguments:
  `number` (the ticket) or `branch` (its delivery branch), `path` (optional sub-path), `repo`
  (optional: the bound project only).

  Refusals: `{:not_your_project, repo}`, `{:number_or_branch, _}` (neither or both),
  `{:not_an_exploration_branch, branch}`, `{:no_branch, number}`,
  `{:several_branches, number, branches}`, `{:not_a_closed_exploration, number, why}`,
  `{:forge_unreachable, what}`, and those of `Fleet.Project.ExplorationSnapshot.take/3`.
  """
  @spec snapshot(map(), map()) :: {:ok, map()} | {:error, term()}
  def snapshot(args, state) do
    with {:ok, %{role: role, repo: bound}} <- Gate.require_architect(state),
         {:ok, repo} <- own_project(Map.get(args, "repo"), bound),
         {:ok, target} <- target(args),
         {:ok, path} <- sub_path(Map.get(args, "path")),
         {:ok, forge} <- Gate.conforming_forge(),
         {:ok, number} <- ticket_of(target, forge),
         :ok <- closed_exploration(forge, repo, number),
         {:ok, branch} <- branch_of(target, forge, repo),
         {:ok, taken} <- snapshotter().(repo, branch, path: path) do
      Logger.info(
        "Delegation: #{role} of #{repo} took the exploration #{branch} into its workshop face"
      )

      {:ok, render(number, taken)}
    end
  end

  # An architect's project is its channel's: naming another one is refused, never silently swapped.
  defp own_project(named, bound) when named in [nil, "", bound], do: {:ok, bound}
  defp own_project(named, _bound), do: {:error, {:not_your_project, named}}

  defp target(%{"number" => n, "branch" => b}) when is_integer(n) and is_binary(b) and b != "",
    do: {:error, {:number_or_branch, "name the exploration ONE way: `number` or `branch`"}}

  defp target(%{"number" => n}) when is_integer(n) and n > 0, do: {:ok, {:number, n}}
  defp target(%{"branch" => b}) when is_binary(b) and b != "", do: {:ok, {:branch, b}}

  defp target(_args),
    do: {:error, {:number_or_branch, "name the exploration: `number` (its ticket) or `branch`"}}

  # An empty path is the whole tree; the snapshot judges what the path may be.
  defp sub_path(nil), do: {:ok, nil}
  defp sub_path(""), do: {:ok, nil}
  defp sub_path(path), do: {:ok, path}

  # The ticket a branch belongs to: only a ticket's delivery branch names one.
  defp ticket_of({:number, number}, _forge), do: {:ok, number}

  defp ticket_of({:branch, branch}, forge) do
    case forge.parse_feature_branch(branch) do
      {:ok, {number, _role}} -> {:ok, number}
      :error -> {:error, {:not_an_exploration_branch, branch}}
    end
  end

  # The ticket's delivery branches, read on the forge: the one that exists, never a formula.
  defp branch_of({:branch, branch}, _forge, _repo), do: {:ok, branch}

  defp branch_of({:number, number}, forge, repo) do
    with true <- function_exported?(forge, :list_branches, 2),
         {:ok, branches} <- forge.list_branches(repo, []) do
      ticket_branches =
        branches
        |> Enum.map(& &1.name)
        |> Enum.filter(&match?({:ok, {^number, _role}}, forge.parse_feature_branch(&1)))
        |> Enum.sort()

      case ticket_branches do
        [branch] -> {:ok, branch}
        [] -> {:error, {:no_branch, number}}
        several -> {:error, {:several_branches, number, several}}
      end
    else
      false -> {:error, {:forge_unreachable, :list_branches_unsupported}}
      {:error, reason} -> {:error, {:forge_unreachable, {:list_branches, reason}}}
    end
  end

  # Closed, labelled explored, not merged: what `issue_status` reads `explored`.
  defp closed_exploration(forge, repo, number) do
    case forge.get_issue(repo, number, []) do
      {:ok, issue} ->
        labels = Payload.label_names(issue)

        cond do
          Map.get(issue, "state") != "closed" ->
            {:error, {:not_a_closed_exploration, number, "the ticket is not closed"}}

          @merged_label in labels ->
            {:error, {:not_a_closed_exploration, number, "the ticket was merged, read main"}}

          @explored_label in labels ->
            :ok

          true ->
            {:error,
             {:not_a_closed_exploration, number,
              "the ticket is not an exploration closed explored"}}
        end

      other ->
        {:error, {:forge_unreachable, {:get_issue, other}}}
    end
  end

  defp snapshotter,
    do:
      Application.get_env(
        :lcars_fleet,
        :mcp_exploration_snapshotter,
        &Fleet.Project.ExplorationSnapshot.take/3
      )

  defp render(number, taken) do
    %{
      "issue" => number,
      "branch" => taken.branch,
      "commit" => taken.commit,
      "base" => taken.base,
      "path" => taken.path,
      "subpath" => taken.subpath,
      "files" => taken.files,
      "bytes" => taken.bytes,
      "quarantined" => taken.quarantined,
      "links_removed" => taken.links_removed,
      "replaced" => taken.replaced,
      "log" =>
        Enum.map(taken.log, fn c ->
          %{"sha" => c.sha, "title" => c.title, "author" => c.author, "date" => c.date}
        end),
      "log_truncated" => taken.log_truncated,
      "readers" =>
        "Cette copie n'est vue que de toi : elle est hors de l'historique de ton atelier, " <>
          "`workshop_publish` ne la pousse pas, et un producteur ou un juge ne reçoit de " <>
          "l'atelier que ses commits. Ce qu'un ticket doit lire, commite-le dans ton atelier " <>
          "ou passe-le en `lot`."
    }
  end
end
