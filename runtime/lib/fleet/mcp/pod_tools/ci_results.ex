defmodule Fleet.MCP.PodTools.CiResults do
  @moduledoc """
  What the CI proved on the head a judge is judging: the forge's aggregate verdict for that SHA,
  each workflow run with its outcome, and the end of the log of every run that failed.

  The CI is the environment of record. A suite that needs system packages (a browser, a toolchain)
  runs there, never in a pod: a judge reads its result instead of replaying it, and does not have to
  conclude « proved by reading » (2026-09-23: judges could not run `test_app.js`, the CI ran it on
  every push). Probe runs (`probe-*`) are left out: they measure the suite, they are not the suite.

  A head whose green comes from a `ci_trial` essay carries `pr_ci`: the essay IS the PR's CI, by
  design (`Fleet.Forge.TrialProof`), and a judge who sees a `workflow_dispatch` run and no
  `pull_request` one must not have to guess it. The key is there only when all of these hold — the
  head's `verdict` is `success`; `TrialProof.proof_run/2` recognises a run among the head's runs
  (the rule is TrialProof's, never copied here); the head carries the statuses the system posts for
  it, `… (workflow_dispatch)`; and the head carries no status of its own PR run (`… (pull_request)`):
  when the PR ran its CI, that run is its CI and there is nothing to explain. Red, pending, or
  green from a PR run: no `pr_ci`. The other keys are unchanged by it.

  Read-only. The PR comes from the pod's identity (`JudgeTarget`), never from the arguments.
  """

  alias Fleet.Forge.TrialProof
  alias Fleet.MCP.PodTools.JudgeTarget

  @log_tail_lines 80

  @doc "Reads the CI results of the head of the PR the pod judges."
  @spec run(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(pod_id, opts \\ []) when is_binary(pod_id) do
    fopts = Keyword.get(opts, :forge_opts, [])

    with {:ok, %{repo: repo, pr: pr, refs: %{head_sha: head}}} <-
           JudgeTarget.resolve(pod_id, forge(), fopts),
         {:ok, {verdict, contexts}} <- forge().commit_ci_report(repo, head, fopts),
         {:ok, runs} <- actions().runs_for_sha(repo, head, [], fopts) do
      report = %{
        "pr" => pr,
        "head_sha" => head,
        "verdict" => Atom.to_string(verdict),
        "contexts" => contexts,
        "runs" => runs |> Enum.reject(&probe?/1) |> Enum.map(&describe(repo, &1, fopts))
      }

      {:ok, put_pr_ci(report, trial_pr_ci(verdict, contexts, runs, head))}
    end
  end

  @dispatch_suffix " (workflow_dispatch)"
  @pr_suffixes [" (pull_request)", " (pull_request_target)"]

  # The green of the head comes from a recognised essay: its statuses are the ones on the head, and
  # no PR run posted any.
  defp trial_pr_ci(:success, contexts, runs, head) when is_list(contexts) and is_list(runs) do
    trial_contexts = Enum.filter(contexts, &String.ends_with?(&1, @dispatch_suffix))
    pr_run_contexts? = Enum.any?(contexts, &String.ends_with?(&1, @pr_suffixes))

    case {trial_contexts, pr_run_contexts?, TrialProof.proof_run(runs, head)} do
      {[_ | _], false, {:ok, run}} -> pr_ci(run, trial_contexts)
      _ -> nil
    end
  end

  defp trial_pr_ci(_verdict, _contexts, _runs, _head), do: nil

  defp pr_ci(run, trial_contexts) do
    %{
      "source" => "ci_trial",
      "run_id" => run["id"],
      "workflow" => run["path"],
      "event" => run["event"],
      "contexts" => trial_contexts,
      "note" =>
        "Le run #{run["id"]} de #{Fleet.Layout.ci_workflow()}, lancé par `workflow_dispatch` " <>
          "(le `ci_trial` du producteur) et fini vert sur le sha exact de cette tête, EST la " <>
          "CI de cette PR. Ses statuts `(workflow_dispatch)` ont été posés par le système, et " <>
          "la PR a été ouverte sans rejouer la même CI : l'absence de run `pull_request` sur " <>
          "ce sha est voulue, pas un écart (`Fleet.Forge.TrialProof`)."
    }
  end

  defp put_pr_ci(report, nil), do: report
  defp put_pr_ci(report, pr_ci), do: Map.put(report, "pr_ci", pr_ci)

  defp probe?(%{"path" => path}) when is_binary(path), do: String.contains?(path, "probe-")
  defp probe?(_), do: false

  defp describe(repo, run, fopts) do
    base = %{
      "run_id" => run["id"],
      "workflow" => run["path"],
      "event" => run["event"],
      "status" => run["status"],
      "conclusion" => run["conclusion"]
    }

    if run["conclusion"] == "failure" and is_integer(run["id"]),
      do: Map.put(base, "log_tail", log_tail(repo, run["id"], fopts)),
      else: base
  end

  # The end of the log is where a CI failure says why; the whole log would drown the judge.
  defp log_tail(repo, run_id, fopts) do
    case actions().run_logs(repo, run_id, fopts) do
      {:ok, logs} ->
        logs |> String.split("\n") |> Enum.take(-@log_tail_lines) |> Enum.join("\n")

      {:error, reason} ->
        "journal illisible : #{inspect(reason)}"
    end
  end

  defp forge, do: Application.get_env(:lcars_fleet, :mcp_probe_forge_client, Fleet.Forge.Client)

  defp actions,
    do: Application.get_env(:lcars_fleet, :forge_actions, Fleet.Forge.Client.Actions)
end
