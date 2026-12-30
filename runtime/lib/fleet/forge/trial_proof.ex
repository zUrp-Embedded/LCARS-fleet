defmodule Fleet.Forge.TrialProof do
  @moduledoc """
  A green `ci_trial` run of the project's CI on a commit stands for that commit's PR CI.

  `ci_trial` without a workflow dispatches the project's `ci.yml` (`Fleet.Layout.ci_workflow/0`)
  on the producer's delivery branch, and a dispatched run posts no commit status (measured, Gitea
  1.26). The PR's `pull_request` run would play the same file on the same commit: its head's
  `ci.yml` (measured, `.gitea/probes/ci-trial-proof/`). So a run of that file on that exact sha,
  finished `success`, proves what the PR run would prove, and nothing wider.

  What counts (`proof_run/2`) — the most recent run, by id, that is ALL of:
  - dispatched (`event: workflow_dispatch`): a probe or a human dispatch of `ci.yml` proves the
    same thing, a `trial-*.yml` is another file and never counts;
  - of `ci.yml`, read from the run's `path` (`<file>@<ref>`);
  - on the exact sha asked about: a head that moved after the essay has no proof.
  That run must be `completed` with conclusion `success`. A latest run still going, red or
  cancelled is no proof, even with an older green one beside it: the CI then runs as before.

  How it stands in (`attest/4`): one commit status per green job of that run, `success`, under the
  context Gitea composes for its own runs — `<workflow name> / <job> (workflow_dispatch)`, the
  workflow name read from `ci.yml` at that sha (its file name when it has none). Under the
  workflow name `CI` that is a `CI / *` context, which the protection of `main` requires
  (`Fleet.Project.Onboard.Faces.main_status_check_contexts/0`): the protection is unchanged, the
  statuses satisfy it because they report a real run. They are signed by the account of the
  caller's forge options — the system's, never a new credential.

  The duplicate run (`pr_run_skippable?/3`, `mark_skip/1`): Gitea runs no workflow for a
  `pull_request` event whose PR title carries a skip string (`[actions] SKIP_WORKFLOW_STRINGS`,
  `[skip ci]` among the defaults; the deployment does not override them). It skips EVERY workflow
  of that event, so it is only safe when `ci.yml` is the only workflow of the commit that a PR
  triggers: a project that runs other checks on its PRs keeps its duplicate rather than lose them.
  The title is restored once the PR exists; an edit runs nothing (default `pull_request` types),
  and the next push to the branch runs the CI as usual.

  Seams (keyword, every one optional): `:forge_opts` (the account that reads and signs),
  `:runs_for_sha_fun` (4), `:run_jobs_fun` (3), `:get_file_fun` (3), `:list_dir_fun` (3),
  `:post_status_fun` (4).
  """

  @skip_marker "[skip ci]"
  @pr_events ["pull_request", "pull_request_target"]

  @type none_reason ::
          :no_trial
          | {:trial_not_finished, integer()}
          | {:trial_not_green, integer(), String.t() | nil}
          | {:runs_unreadable, term()}

  @type proof :: %{run_id: integer(), contexts: [String.t()]}

  @doc "The skip string a PR title carries for Gitea to run no workflow on its opening."
  @spec skip_marker() :: String.t()
  def skip_marker, do: @skip_marker

  @doc "The title a PR is opened under when its CI run is skipped."
  @spec mark_skip(String.t()) :: String.t()
  def mark_skip(title) when is_binary(title), do: title <> " " <> @skip_marker

  @doc """
  The run that proves `sha`'s CI among `runs` (raw Gitea run maps), or why there is none. Pure.
  """
  @spec proof_run([map()], String.t()) :: {:ok, map()} | {:none, none_reason()}
  def proof_run(runs, sha) when is_list(runs) and is_binary(sha) do
    runs
    |> Enum.filter(&ci_dispatch_on?(&1, sha))
    |> Enum.max_by(& &1["id"], fn -> nil end)
    |> verdict()
  end

  @doc """
  Reads the dispatched runs of `sha` and picks the proof (`proof_run/2`). An unreadable list is
  no proof: `{:none, {:runs_unreadable, reason}}`, and the caller goes on as without one.
  """
  @spec find(String.t(), String.t(), keyword()) :: {:ok, map()} | {:none, none_reason()}
  def find(repo, sha, seams \\ []) when is_binary(repo) and is_binary(sha) do
    runs_fun = Keyword.get(seams, :runs_for_sha_fun, &default_runs_for_sha/4)

    case runs_fun.(repo, sha, [event: "workflow_dispatch"], fopts(seams)) do
      {:ok, runs} when is_list(runs) -> proof_run(runs, sha)
      {:error, reason} -> {:none, {:runs_unreadable, reason}}
      other -> {:none, {:runs_unreadable, other}}
    end
  end

  @doc """
  Posts the statuses that make `run` stand for `sha`'s CI. Returns the contexts posted, or the
  first refusal: `{:no_green_job, run_id}`, `{:jobs_unreadable, _}`, `{:workflow_unreadable, _}`,
  `{:status_not_posted, context, _}`.
  """
  @spec attest(String.t(), String.t(), map(), keyword()) ::
          {:ok, [String.t()]} | {:error, term()}
  def attest(repo, sha, %{"id" => run_id} = run, seams \\ []) when is_binary(repo) do
    with {:ok, jobs} <- green_jobs(repo, run_id, seams),
         {:ok, name} <- workflow_name(repo, sha, seams) do
      jobs
      |> Enum.map(&"#{name} / #{&1} (#{run["event"]})")
      |> post_all(repo, sha, run_id, seams)
    end
  end

  @doc "`find/3` then `attest/4`: the proof, posted, or why there is none."
  @spec stand_in(String.t(), String.t(), keyword()) ::
          {:ok, proof()} | {:none, none_reason()} | {:error, term()}
  def stand_in(repo, sha, seams \\ []) do
    with {:ok, %{"id" => run_id} = run} <- find(repo, sha, seams),
         {:ok, contexts} <- attest(repo, sha, run, seams) do
      {:ok, %{run_id: run_id, contexts: contexts}}
    end
  end

  @doc """
  Whether skipping the PR's opening run loses nothing: `ci.yml` is at `sha`, and no other workflow
  of the commit is triggered by a pull request. Anything unreadable answers false — the PR then
  runs its CI as before.
  """
  @spec pr_run_skippable?(String.t(), String.t(), keyword()) :: boolean()
  def pr_run_skippable?(repo, sha, seams \\ []) when is_binary(repo) and is_binary(sha) do
    list_dir = Keyword.get(seams, :list_dir_fun, &Fleet.Forge.Client.Files.list_dir/3)
    dir = Fleet.Layout.workflows_dir()
    ci = Fleet.Layout.ci_workflow()

    case list_dir.(repo, dir, Keyword.put(fopts(seams), :ref, sha)) do
      {:ok, names} when is_list(names) ->
        ci in names and
          names
          |> Enum.filter(&workflow_file?/1)
          |> Enum.reject(&(&1 == ci))
          |> Enum.all?(&(pr_triggered?(repo, Path.join(dir, &1), sha, seams) == false))

      _ ->
        false
    end
  end

  @doc """
  Whether `ci.yml` at `sha` is triggered by a pull request: `true`, `false`, or `:unknown` when it
  cannot be read. A push to an open PR's head then runs it by itself (`Fleet.MCP.PodTools.CiTrial`).
  """
  @spec ci_pr_triggered?(String.t(), String.t(), keyword()) :: boolean() | :unknown
  def ci_pr_triggered?(repo, sha, seams \\ []) when is_binary(repo) and is_binary(sha) do
    path = Path.join(Fleet.Layout.workflows_dir(), Fleet.Layout.ci_workflow())
    pr_triggered?(repo, path, sha, seams)
  end

  @doc """
  The PR run of `sha`'s CI among `runs` (raw Gitea run maps): the most recent, by id, of the runs
  that are `pull_request` runs of `ci.yml` on that exact sha — whatever their status. `nil` if none.
  Pure.
  """
  @spec pr_run([map()], String.t()) :: map() | nil
  def pr_run(runs, sha) when is_list(runs) and is_binary(sha),
    do: latest_ci_run(runs, sha, ["pull_request"])

  @doc """
  The last full CI of `sha` among `runs` (raw Gitea run maps): the most recent, by id, of the runs
  of `ci.yml` on that exact sha, dispatched or `pull_request` alike — whatever their status, so a
  red or unfinished one after a green one is the one returned. A `trial-*.yml`, a push run or
  another sha is never it. `nil` if none. Pure.
  """
  @spec last_ci_run([map()], String.t()) :: map() | nil
  def last_ci_run(runs, sha) when is_list(runs) and is_binary(sha),
    do: latest_ci_run(runs, sha, ["workflow_dispatch", "pull_request"])

  @doc """
  The events of a parsed workflow, sorted. `on` can be read as the boolean `true` by a YAML 1.1
  reader; either key carries them.
  """
  @spec triggers(map()) :: [String.t()]
  def triggers(wf) when is_map(wf) do
    case Map.get(wf, "on", Map.get(wf, true)) do
      t when is_binary(t) -> [t]
      t when is_list(t) -> Enum.map(t, &to_string/1)
      t when is_map(t) -> t |> Map.keys() |> Enum.map(&to_string/1)
      _ -> []
    end
    |> Enum.sort()
  end

  # ── What counts ──────────────────────────────────────────────────────────────────────────────

  defp ci_dispatch_on?(run, sha), do: ci_run_on?(run, sha, ["workflow_dispatch"])

  defp ci_run_on?(run, sha, events) do
    is_map(run) and is_integer(run["id"]) and Enum.member?(events, run["event"]) and
      run["head_sha"] == sha and workflow_file_of(run["path"]) == Fleet.Layout.ci_workflow()
  end

  defp latest_ci_run(runs, sha, events) do
    runs
    |> Enum.filter(&ci_run_on?(&1, sha, events))
    |> Enum.max_by(& &1["id"], fn -> nil end)
  end

  # `path` reads `<file>@<ref>` (Gitea 1.26.1, test/fixtures/forge/action_run.json).
  defp workflow_file_of(path) when is_binary(path),
    do: path |> String.split("@", parts: 2) |> hd() |> Path.basename()

  defp workflow_file_of(_path), do: nil

  defp verdict(nil), do: {:none, :no_trial}

  defp verdict(%{"status" => "completed", "conclusion" => "success"} = run), do: {:ok, run}

  defp verdict(%{"status" => "completed"} = run),
    do: {:none, {:trial_not_green, run["id"], run["conclusion"]}}

  defp verdict(run), do: {:none, {:trial_not_finished, run["id"]}}

  # ── How it stands in ─────────────────────────────────────────────────────────────────────────

  defp green_jobs(repo, run_id, seams) do
    jobs_fun = Keyword.get(seams, :run_jobs_fun, &default_run_jobs/3)

    case jobs_fun.(repo, run_id, fopts(seams)) do
      {:ok, jobs} when is_list(jobs) ->
        green_names(jobs, run_id)

      {:error, reason} ->
        {:error, {:jobs_unreadable, reason}}

      other ->
        {:error, {:jobs_unreadable, other}}
    end
  end

  defp green_names(jobs, run_id) do
    case for(%{"conclusion" => "success", "name" => n} <- jobs, is_binary(n), do: n) do
      [] -> {:error, {:no_green_job, run_id}}
      names -> {:ok, Enum.uniq(names)}
    end
  end

  # Gitea names a run's statuses after the workflow's `name:`, else its file.
  defp workflow_name(repo, sha, seams) do
    ci = Fleet.Layout.ci_workflow()

    case read_workflow(repo, Path.join(Fleet.Layout.workflows_dir(), ci), sha, seams) do
      {:ok, %{"name" => name}} when is_binary(name) and name != "" -> {:ok, name}
      {:ok, _} -> {:ok, ci}
      {:error, reason} -> {:error, {:workflow_unreadable, reason}}
    end
  end

  defp post_all(contexts, repo, sha, run_id, seams) do
    post = Keyword.get(seams, :post_status_fun, &Fleet.Forge.Client.create_commit_status/4)

    description =
      "ci_trial : run #{run_id} de #{Fleet.Layout.ci_workflow()}, vert sur ce commit — il tient " <>
        "lieu de la CI de la PR"

    Enum.reduce_while(contexts, {:ok, contexts}, fn context, acc ->
      attrs = %{state: "success", context: context, description: description}

      case post.(repo, sha, attrs, fopts(seams)) do
        {:ok, _} -> {:cont, acc}
        :ok -> {:cont, acc}
        {:error, reason} -> {:halt, {:error, {:status_not_posted, context, reason}}}
      end
    end)
  end

  # ── The duplicate run ────────────────────────────────────────────────────────────────────────

  defp pr_triggered?(repo, path, sha, seams) do
    case read_workflow(repo, path, sha, seams) do
      {:ok, wf} -> Enum.any?(triggers(wf), &(&1 in @pr_events))
      {:error, _} -> :unknown
    end
  end

  defp read_workflow(repo, path, sha, seams) do
    get_file = Keyword.get(seams, :get_file_fun, &Fleet.Forge.Client.Files.get_file/3)

    with {:ok, %{content: yaml}} <- get_file.(repo, path, Keyword.put(fopts(seams), :ref, sha)),
         {:ok, %{} = wf} <- YamlElixir.read_from_string(yaml) do
      {:ok, wf}
    else
      {:ok, other} -> {:error, {:not_a_workflow, other}}
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  end

  defp workflow_file?(name) when is_binary(name),
    do: String.ends_with?(name, ".yml") or String.ends_with?(name, ".yaml")

  defp workflow_file?(_name), do: false

  # ── Seams ────────────────────────────────────────────────────────────────────────────────────

  defp fopts(seams), do: Keyword.get(seams, :forge_opts, [])

  # No config read here: a caller with its own runtime seam (CiGate's :forge_actions) passes it.
  defp default_runs_for_sha(repo, sha, filters, opts),
    do: Fleet.Forge.Client.Actions.runs_for_sha(repo, sha, filters, opts)

  defp default_run_jobs(repo, run_id, opts),
    do: Fleet.Forge.Client.Actions.jobs(repo, run_id, opts)
end
