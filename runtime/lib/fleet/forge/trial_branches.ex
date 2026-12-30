defmodule Fleet.Forge.TrialBranches do
  @moduledoc """
  A ticket's trial branches (`Fleet.Forge.Protocol.trial_branch/2`, `lcars/trial-<N>-<role>`) die
  with it. A trial is throwaway by construction: `ci_trial` deletes its branch once its run is
  over, but a ticket retired or closed while a trial waits in the runner's queue leaves both behind
  — asterion #121, 2026-11-30: retired at 12:30Z, its trial ran 16:05–16:33Z on the shared runner,
  its branch still there at 18:15.

  `clear_ticket/5` lists the repository's branches and, for each trial branch of ticket `n` (and
  of no other ticket), reads the runs still queued or running on it, then deletes it. A feature
  branch (`lcars/issue-<N>-*`) is never touched: an exploration's kept branch is its deliverable.

  ⚠ THE FORGE CANNOT CANCEL A RUN. Gitea 1.26.1, the deployed version, has no API for it: no
  `…/actions/runs/{run}/cancel` nor `…/jobs/{job}/cancel` (404), no `PATCH` of a run (405), and
  `DELETE …/actions/runs/{run}` refuses a run not done (400) — measured on the deployment's image,
  `.gitea/probes/run-cancel/REPONSES.md`. Deleting the branch does not cancel its queued run
  either. So a live run is not cancelled here: it is RETURNED (`runs_left`, its id, its phase and
  its branch), for the caller to report — a human cancels it from the run's page. Nothing calls a
  cancellation that does not exist; when the forge gains one, this is where it goes, before the
  branch is deleted.

  Best-effort and replayable: what resists is returned, never raised, and never undoes the
  closure that called it. The caller passes the forge module (`list_branches/2`,
  `delete_branch/3`) and the Actions module (`list_runs/3`, e.g. `Fleet.Forge.Client.Actions`); a
  seam without them is skipped, not an error.
  """

  alias Fleet.Forge.Protocol

  # Gitea 1.26.1: a run waiting for a runner reads `queued` (also `waiting`, `blocked`), a
  # running one `in_progress` (`running`) — the statuses `Fleet.MCP.PodTools.CiTrial` waits on.
  @queued_statuses ["queued", "waiting", "blocked"]
  @live_statuses @queued_statuses ++ ["in_progress", "running"]
  # More runs than this on ONE trial branch is not a trial: the newest page is what is read.
  @runs_page 50

  @typedoc """
  What is left: `branches_left` names each trial branch not deleted (or why the list could not be
  read), `runs_left` each run still queued or running on a cleared branch — the forge cannot
  cancel it — or why its runs could not be read.
  """
  @type outcome :: %{branches_left: [String.t()], runs_left: [String.t()]}

  @doc """
  The trial branches of ticket `n` among `names`, in their order.

      iex> Fleet.Forge.TrialBranches.of_ticket(
      ...>   ["main", "lcars/trial-7-engineer", "lcars/issue-7-engineer", "lcars/trial-71-engineer"],
      ...>   7
      ...> )
      ["lcars/trial-7-engineer"]
  """
  @spec of_ticket([String.t()], integer()) :: [String.t()]
  def of_ticket(names, n) when is_list(names) and is_integer(n),
    do: Enum.filter(names, &match?({:ok, {^n, _role}}, Protocol.parse_trial_branch(&1)))

  @doc """
  Reads the live runs of each trial branch of ticket `n`, then deletes the branch. A forge without
  `list_branches/2` clears nothing; an unreadable list is reported in `branches_left`.
  """
  @spec clear_ticket(module(), module(), String.t(), integer(), keyword()) :: outcome()
  def clear_ticket(forge, actions, repo, n, opts \\ []) do
    if Fleet.Opts.exported?(forge, :list_branches, 2) do
      case forge.list_branches(repo, opts) do
        {:ok, branches} ->
          clear(forge, actions, repo, of_ticket(Enum.map(branches, & &1.name), n), opts)

        {:error, reason} ->
          %{branches_left: ["unreadable branch list: #{inspect(reason)}"], runs_left: []}
      end
    else
      %{branches_left: [], runs_left: []}
    end
  end

  @doc """
  Reads the live runs of each branch of `trial_branches` — read BEFORE the deletion, while the
  branch still names them — then deletes it, live run or not: the branch is what the ticket
  leaves behind, and a run the forge cannot cancel does not keep it.
  """
  @spec clear(module(), module(), String.t(), [String.t()], keyword()) :: outcome()
  def clear(forge, actions, repo, trial_branches, opts \\ []) do
    Enum.reduce(trial_branches, %{branches_left: [], runs_left: []}, fn branch, acc ->
      runs_left = live_runs(actions, repo, branch, opts)

      branches_left =
        case forge.delete_branch(repo, branch, opts) do
          {:ok, _} -> []
          _refused -> [branch]
        end

      %{
        branches_left: acc.branches_left ++ branches_left,
        runs_left: acc.runs_left ++ runs_left
      }
    end)
  end

  defp live_runs(actions, repo, branch, opts) do
    if Fleet.Opts.exported?(actions, :list_runs, 3) do
      case actions.list_runs(repo, [branch: branch, limit: @runs_page], opts) do
        {:ok, %{runs: runs}} ->
          runs
          |> Enum.filter(&live?(&1[:status]))
          |> Enum.map(&left(&1, branch))

        {:error, reason} ->
          ["#{branch}: runs unreadable (#{inspect(reason)})"]
      end
    else
      []
    end
  end

  defp left(run, branch),
    do:
      "run #{run[:id]} (#{phase(run[:status])}) on #{branch}: the forge has no API to cancel " <>
        "it (Gitea 1.26.1) — cancel it from its page"

  # A guard, never `in` an expression: cover under OTP 27 crashes on the latter (mix.exs).
  defp live?(status) when status in @live_statuses, do: true
  defp live?(_status), do: false

  defp phase(status) when status in @queued_statuses, do: "queued"
  defp phase(_status), do: "in_progress"
end
