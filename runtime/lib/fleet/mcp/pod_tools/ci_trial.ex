defmodule Fleet.MCP.PodTools.CiTrial do
  @moduledoc """
  A producer runs its project's CI on its work before it delivers.

  The pod's current commit is published on its delivery branch through the delivery gate, with
  the options its completion will use (`Fleet.Spawner.completion_context/2`, then
  `Fleet.Workflow.Deliverable.publish/1`: quarantine, secret and identity checks, never forced),
  and no PR is opened. The project's `.gitea/workflows/ci.yml` is dispatched on that branch; the
  call waits for the run and returns its conclusion, each job's conclusion and the end of the log
  of every failed job. The run's artifacts are then deleted: an essay publishes no build, the runs
  of a PR and of `main` keep theirs. The delivery that follows extends the same branch.

  On a ticket whose card delivers on its branch without a PR (`delivery: branch`, the
  `exploration` card — `Fleet.Workflow.Loader.branch_delivery?/1`), the full CI's artifacts are
  KEPT: that branch is the delivery itself and survives the ticket, so a build made to be taken by
  the human (a firmware to flash) stays downloadable from the run's page, within the forge's
  retention. A card that cannot be read deletes them, as before. A trial's artifacts are deleted on
  every card.

  Only a ticket producer can run it: the issue comes from its pod identity, never from arguments.

  With `opts[:workflow]`, a TRIAL: one of the producer's own `trial-*.yml`, committed in its work —
  a module built or a test run in the image of its choice, without the project's whole CI and
  without installing a toolchain anywhere. The commit goes to a throwaway branch
  (`Fleet.Forge.Protocol.trial_branch/2`, recreated for each trial, deleted after it): a trial
  never runs the PR's CI, never shows on its timeline, and a reworded commit is never a forced
  push. The file is read at that commit and must be dispatch-only and never named `CI`, or the
  trial is refused with what to fix. Every job's log tail comes back: a green build says things
  too. A dispatched run posts no commit status (measured, Gitea 1.26): a red trial cannot fail
  the delivery that follows, and a trial never counts for the PR.

  A commit ALREADY GREEN is not run again: when the last run of `ci.yml` on the published sha —
  dispatched by an earlier essay, or the PR's `pull_request` run on that head — is finished
  `success` (`Fleet.Forge.TrialProof.last_ci_run/2`), nothing is dispatched nor awaited, and that
  run is reported, `reused: true`, its note saying so; a reused PR run keeps its artifacts, as any
  PR run. A last run red, cancelled or unfinished, or an unreadable list of runs, leaves the call
  as below: only the green is reused, a relaunch after a red is often what turns it green.

  The full CI, green, counts for the PR whose head is still that commit: the PR opening and the
  CI gate find it and post its statuses (`Fleet.Forge.TrialProof`), and the PR does not run the
  same CI again. The report says so (`counts_for_pr`); a red, unfinished or cancelled run, or a
  commit added after it, leaves the PR to run its own CI.

  A REWORK — the PR of that branch is already open — is not dispatched: the publish pushed onto
  the PR's head, and Gitea runs the PR's `pull_request` run of `ci.yml` on that commit by itself.
  The call awaits THAT run and reports it (`pr_run`: the PR's number), so a commit runs the full CI
  once: its statuses are the PR's own, the PR is left as it is, and the run's artifacts stay, as
  every PR run's do. A resume (`run_id`) takes that run too. What is not certain goes on as without
  a PR, a dispatch: no open PR on the branch, an unreadable forge, a `ci.yml` no pull request
  triggers, or no such run within `@default_pr_run_wait_ms` (`opts[:pr_run_wait_ms]`) — then the PR
  may run it twice, as before, and a warning says so.

  A run not finished when the call's wait runs out answers `status: pending`, with its `phase`
  (`queued`: waiting its turn on the runner; `in_progress`) and its `run_id`. Nothing is an error:
  the queue is not a fault, and the run's own time is bounded by the forge. `opts[:run_id]` resumes
  waiting on a run of THIS pod's branches, and reports it as the first call would have — a trial's
  throwaway branch is deleted only then, once the run that reads it is over.
  """

  require Logger

  alias Fleet.Forge.{Protocol, TrialProof}
  alias Fleet.MCP.PodTools.RunWait
  alias Fleet.Workflow.Loader

  @workflow Fleet.Layout.ci_workflow()
  # The search for the PR run a push just created stays tight: it appears within seconds. The wait
  # for a run, which lasts up to hours, follows `RunWait`'s rhythm instead.
  @pr_poll_ms 2_000
  # How long a rework looks for the PR run its push created before dispatching instead. Gitea
  # creates it within seconds (`.gitea/probes/ci-trial-rework/REPONSES.md`, M2 and M4).
  @default_pr_run_wait_ms 90 * 1000
  # What ONE call waits before answering `pending`: a bound on the tool call, not on the run.
  @default_max_wait_ms 25 * 60 * 1000
  # Gitea 1.26.1 (banc 2005): a run waiting for a runner reads `queued`, a running one `in_progress`.
  @queued_statuses ["queued", "waiting", "blocked"]
  @live_statuses @queued_statuses ++ ["in_progress", "running"]
  @log_tail_lines 80

  @doc """
  How long a call waits for its run by default. The pod's MCP bridge must wait longer for the
  answer (`LCARS_MCP_READ_TIMEOUT`), or the agent gets an error while the run goes on.
  """
  @spec default_max_wait_ms() :: pos_integer()
  def default_max_wait_ms, do: @default_max_wait_ms

  @doc "The project workflow file an essay dispatches."
  @spec workflow() :: String.t()
  def workflow, do: @workflow

  @doc """
  Publishes the pod's commit on its delivery branch, runs the project's CI, reports it — or, with
  `opts[:workflow]`, runs that trial workflow on a throwaway branch.
  """
  @spec run(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(pod_id, opts \\ []) when is_binary(pod_id) do
    case {Keyword.get(opts, :run_id), Keyword.get(opts, :workflow)} do
      {run_id, _} when not is_nil(run_id) -> resume(pod_id, run_id, opts)
      {nil, nil} -> run_ci(pod_id, opts)
      {nil, workflow} -> run_trial(pod_id, workflow, opts)
    end
  end

  defp run_ci(pod_id, opts) do
    with {:ok, payload} <- spawner().completion_context(pod_id),
         {:ok, target} <- target(pod_id, payload),
         {:ok, %{commit_sha: sha}} <- deliverable().publish(publication(target)) do
      case green_of_sha(target, sha, opts) do
        {:reuse, run} -> {:ok, reused_report(target, sha, run, opts)}
        :none -> run_ci_again(target, sha, opts)
      end
    end
  end

  defp run_ci_again(target, sha, opts) do
    case pr_run_of_push(target, sha, opts) do
      {:ok, pr, run_id, stats} ->
        await_ci(target, sha, run_id, stats_opts(pr_opts(opts, pr), stats))

      {:dispatch, stats} ->
        dispatch_ci(target, sha, stats_opts(opts, stats))
    end
  end

  defp dispatch_ci(target, sha, opts) do
    with {:ok, %{run_id: run_id}} <-
           forge_actions().dispatch_workflow(
             target.repo,
             @workflow,
             target.branch,
             %{},
             fopts(opts)
           ) do
      await_ci(target, sha, run_id, opts)
    end
  end

  defp await_ci(target, sha, run_id, opts) do
    case await(target.repo, run_id, deadline(opts), opts) do
      {:ok, run, stats} ->
        {:ok, target |> report(sha, run_id, run, opts) |> RunWait.report(stats)}

      {:pending, ^run_id, phase, stats} ->
        {:ok, target |> pending(run_id, phase) |> put_pr_run(opts) |> RunWait.report(stats)}

      other ->
        other
    end
  end

  # ── A commit already green: its run is reported, none is started ─────────────────────────────────
  #
  # The commit pins the code: a run of ci.yml on that exact sha, finished `success`, proves what a new
  # one would (`Fleet.Forge.TrialProof`). The LAST such run decides, dispatched or `pull_request`
  # alike (`TrialProof.last_ci_run/2`): a red, cancelled or unfinished one after a green one leaves the
  # gesture as before, and so does an unreadable list — a relaunch after a red is often what turns it
  # green (an unstable test, the infrastructure).
  defp green_of_sha(target, sha, opts) do
    case forge_actions().runs_for_sha(target.repo, sha, [], fopts(opts)) do
      {:ok, runs} when is_list(runs) ->
        case TrialProof.last_ci_run(runs, sha) do
          %{"status" => "completed", "conclusion" => "success"} = run -> {:reuse, run}
          _none_or_not_green -> :none
        end

      _unreadable ->
        :none
    end
  end

  # A reused PR run is the PR's: reported as a rework reports it (its number when the PR is open), its
  # artifacts kept. A reused dispatched run follows the essay's rule.
  defp reused_report(target, sha, %{"id" => run_id} = run, opts) do
    Logger.info(
      "CiTrial: #{target.repo} #{String.slice(sha, 0, 8)} — run #{run_id} of #{@workflow} is " <>
        "already green on this commit; reused, nothing dispatched."
    )

    opts = reused_opts(target, run, opts)
    report = report(target, sha, run_id, run, opts)

    report
    |> Map.put("reused", true)
    |> Map.put("note", reused_detail(run_id, sha) <> report["note"])
  end

  defp reused_opts(target, %{"event" => "pull_request"}, opts) do
    opts = Keyword.put(opts, :pr_owned, true)

    case open_pr(target, opts) do
      {:ok, %{number: n}} when is_integer(n) -> pr_opts(opts, n)
      _no_open_pr -> opts
    end
  end

  defp reused_opts(_target, _dispatched, opts), do: opts

  defp reused_detail(run_id, sha),
    do:
      "Ce commit (`#{short(sha)}`) a déjà un run VERT de `#{@workflow}` (run #{run_id}), et c'est " <>
        "le dernier : rien n'est relancé, c'est CE run qui t'est rendu (`reused`). "

  # ── A rework: the PR is open, the push ran its CI ────────────────────────────────────────────────
  #
  # The publish pushed `sha` onto the head of an open PR: Gitea creates that PR's `pull_request` run
  # of ci.yml by itself (`.gitea/probes/ci-trial-rework/`). That run IS the essay — awaited, not
  # doubled by a dispatch; its statuses are the PR's own, and nothing of the PR is touched. Any doubt
  # (no open PR, an unreadable forge, a ci.yml no PR triggers, no such run within the wait) goes on
  # as without a PR: a dispatch, whose green `Fleet.Forge.TrialProof` attests.
  defp pr_run_of_push(target, sha, opts) do
    with {:ok, %{number: number}} <- open_pr(target, opts),
         true <- TrialProof.ci_pr_triggered?(target.repo, sha, proof_seams(opts)) != false do
      case appeared_pr_run(target.repo, sha, pr_run_deadline(opts), opts) do
        {:ok, run_id, stats} ->
          {:ok, number, run_id, stats}

        {why, stats} ->
          Logger.warning(
            "CiTrial: #{target.repo} PR ##{number} — no pull_request run of #{@workflow} on " <>
              "#{String.slice(sha, 0, 8)} (#{inspect(why)}); ci.yml is dispatched, the PR may " <>
              "run it twice."
          )

          {:dispatch, stats}
      end
    else
      _no_pr_or_no_pr_ci -> {:dispatch, RunWait.new_stats()}
    end
  end

  # `open_pr_for_head/3` is an optional callback of the forge seam; the module is loaded first, as
  # `function_exported?/3` alone answers false for a seam not yet loaded.
  defp open_pr(target, opts) do
    forge = forge()

    if Code.ensure_loaded?(forge) and function_exported?(forge, :open_pr_for_head, 3),
      do: forge.open_pr_for_head(target.repo, target.branch, fopts(opts)),
      else: {:error, :no_pr_lookup}
  end

  # Runs are created asynchronously after the push: looked for until the deadline, then given up. A
  # list the forge did not answer for is looked for again; any other answer gives up at once.
  defp appeared_pr_run(repo, sha, deadline, opts) do
    step = fn ->
      case forge_actions().runs_for_sha(repo, sha, [event: "pull_request"], fopts(opts)) do
        {:ok, runs} when is_list(runs) -> pr_run_found(TrialProof.pr_run(runs, sha))
        {:ok, other} -> {:error, {:unexpected_runs_shape, other}}
        {:error, reason} -> {:error, reason}
      end
    end

    case RunWait.until(step, deadline, Keyword.put_new(opts, :poll_ms, @pr_poll_ms)) do
      {:done, run_id, stats} -> {:ok, run_id, stats}
      {:pending, _phase, stats} -> {:no_pr_run, stats}
      {:error, _reason, stats} -> {:runs_unreadable, stats}
    end
  end

  defp pr_run_found(%{"id" => run_id}), do: {:done, run_id}
  defp pr_run_found(nil), do: {:wait, "searching"}

  defp pr_run_deadline(opts) do
    wait =
      Keyword.get(opts, :pr_run_wait_ms) ||
        Application.get_env(:lcars_fleet, :mcp_ci_trial_pr_run_wait_ms, @default_pr_run_wait_ms)

    RunWait.deadline(wait, opts)
  end

  # What a step of the call already absorbed, carried to the wait that follows it.
  defp stats_opts(opts, stats), do: Keyword.put(opts, :forge_stats, stats)
  defp stats_of(opts), do: Keyword.get(opts, :forge_stats) || RunWait.new_stats()

  defp proof_seams(opts),
    do: [
      forge_opts: fopts(opts),
      get_file_fun: fn repo, path, o -> forge().get_file(repo, path, o) end
    ]

  defp pr_opts(opts, number), do: Keyword.put(opts, :pr_run, number)

  defp pr_run(opts), do: Keyword.get(opts, :pr_run)

  defp put_pr_run(map, opts) do
    case pr_run(opts) do
      nil -> map
      n -> map |> Map.put("pr_run", n) |> Map.update!("detail", &(pr_run_detail(n) <> &1))
    end
  end

  defp pr_run_detail(n),
    do: "C'est le run `pull_request` de ta PR ##{n} : sa CI, aucun second run n'est lancé. "

  defp run_trial(pod_id, workflow, opts) do
    with :ok <- trial_name(workflow),
         {:ok, payload} <- spawner().completion_context(pod_id),
         {:ok, target} <- target(pod_id, payload),
         target = %{target | branch: Protocol.trial_branch(target.n, target.role)},
         :ok <- no_trial_in_flight(target, opts),
         {:ok, _} <- clear_branch(target, opts),
         {:ok, %{commit_sha: sha}} <- deliverable().publish(publication(target)) do
      # Once published, the branch goes whatever happens next: refused or finished — except a run
      # still waiting or running on it, whose checkout reads it; the resume that sees it end clears it.
      finish_trial(target, workflow, trial_on_branch(target, workflow, sha, opts), opts)
    end
  end

  defp finish_trial(target, workflow, {:pending, run_id, phase, stats}, _opts),
    do:
      {:ok,
       target |> pending(run_id, phase) |> Map.put("workflow", workflow) |> RunWait.report(stats)}

  defp finish_trial(target, _workflow, outcome, opts) do
    cleared = branch_deleted(clear_branch(target, opts))

    case outcome do
      {:ok, report} -> {:ok, Map.put(report, "branch_deleted", cleared)}
      {:error, _} = err -> err
    end
  end

  # A trial still queued or running reads its branch at checkout: a new one would delete it under it.
  # The refusal names the run to resume. An unreadable list is not a run in flight.
  defp no_trial_in_flight(target, opts) do
    case forge_actions().list_runs(target.repo, [branch: target.branch, limit: 5], fopts(opts)) do
      {:ok, %{runs: runs}} ->
        case Enum.find(runs, &live?(&1[:status])) do
          nil ->
            :ok

          run ->
            refuse(
              "ton essai précédent (run #{run[:id]}) est encore #{run_phase(%{"status" => run[:status]})} " <>
                "sur `#{target.branch}` : le relancer supprimerait la branche qu'il lit. Reprends-le " <>
                "avec {\"run_id\": #{run[:id]}}."
            )
        end

      _unreadable ->
        :ok
    end
  end

  # A run of THIS pod's branches, resumed where a `pending` left it, reported as the first call would.
  #
  # The run is read first to know whose it is, under the call's one deadline: a forge that does not
  # answer that read leaves the call `pending` on the same run_id, as the wait itself would.
  defp resume(pod_id, run_id, opts) when is_integer(run_id) and run_id > 0 do
    with {:ok, payload} <- spawner().completion_context(pod_id),
         {:ok, target} <- target(pod_id, payload) do
      deadline = deadline(opts)

      case first_read(target.repo, run_id, deadline, opts) do
        {:ok, run, stats} ->
          resume_run(target, run_id, run, deadline, stats_opts(opts, stats))

        {:pending, phase, stats} ->
          {:ok, target |> pending(run_id, phase) |> RunWait.report(stats)}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp resume(_pod_id, run_id, _opts),
    do: refuse("`run_id` doit être l'entier qu'un `pending` t'a rendu, reçu #{inspect(run_id)}")

  defp first_read(repo, run_id, deadline, opts) do
    step = fn ->
      case forge_actions().run(repo, run_id, fopts(opts)) do
        {:ok, run} -> {:done, run}
        {:error, reason} -> {:error, reason}
      end
    end

    case RunWait.until(step, deadline, opts) do
      {:done, run, stats} -> {:ok, run, stats}
      {:pending, phase, stats} -> {:pending, phase, stats}
      {:error, reason, _stats} -> {:error, reason}
    end
  end

  defp resume_run(target, run_id, run, deadline, opts) do
    with {:ok, target, kind} <- own_run(target, run, opts) do
      opts = kind_opts(opts, kind)

      case await_from(target.repo, run_id, run, deadline, opts) do
        {:ok, done, stats} ->
          {:ok,
           target
           |> resumed_report(run, run_id, done, kind == :trial, opts)
           |> RunWait.report(stats)}

        {:pending, ^run_id, phase, stats} ->
          {:ok, target |> pending(run_id, phase) |> put_pr_run(opts) |> RunWait.report(stats)}

        other ->
          other
      end
    end
  end

  # A run the first read already shows finished is not read again.
  defp await_from(_repo, _run_id, %{"status" => "completed"} = run, _deadline, opts),
    do: {:ok, run, stats_of(opts)}

  defp await_from(repo, run_id, _run, deadline, opts), do: await(repo, run_id, deadline, opts)

  # A run this tool dispatches (`workflow_dispatch`) is resumed, and so is the PR run a rework
  # awaits — the `pull_request` run of ci.yml on the head of this pod's open PR, whose artifacts the
  # resume keeps. A push run, or any other, keeps its own and is not resumed.
  defp own_run(target, %{"event" => "pull_request"} = run, opts) do
    with true <- workflow_of(run) == @workflow,
         {:ok, %{number: n} = pr} <- open_pr(target, opts),
         true <- run["head_sha"] == pr.head_sha or run["head_branch"] == target.branch do
      {:ok, target, {:pr, n}}
    else
      _ ->
        refuse(
          "le run #{run["id"]} n'est pas le run `pull_request` de `#{@workflow}` sur la tête de " <>
            "ta PR ouverte"
        )
    end
  end

  defp own_run(_target, %{"event" => event} = run, _opts) when event != "workflow_dispatch",
    do: refuse("le run #{run["id"]} n'a pas été lancé par `ci_trial` (événement `#{event}`)")

  defp own_run(target, run, _opts), do: own_branch(target, run)

  defp kind_opts(opts, {:pr, n}), do: pr_opts(opts, n)
  defp kind_opts(opts, _ci_or_trial), do: opts

  defp own_branch(target, run) do
    trial = Protocol.trial_branch(target.n, target.role)

    case run["head_branch"] do
      b when b == target.branch ->
        {:ok, target, :ci}

      ^trial ->
        {:ok, %{target | branch: trial}, :trial}

      other ->
        refuse(
          "le run #{run["id"]} tourne sur `#{other}` : ce n'est ni ta branche de livraison ni ton essai"
        )
    end
  end

  defp resumed_report(target, run, run_id, done, true, opts) do
    report = report(target, run["head_sha"], run_id, done, trial_opts(opts))

    report
    |> Map.put("workflow", workflow_of(run))
    |> Map.put("branch_deleted", branch_deleted(clear_branch(target, opts)))
  end

  defp resumed_report(target, run, run_id, done, false, opts),
    do: report(target, run["head_sha"], run_id, done, opts)

  # `path` reads `.gitea/workflows/<file>@<ref>` (Gitea 1.26.1).
  defp workflow_of(%{"path" => path}) when is_binary(path),
    do: path |> String.split("@", parts: 2) |> hd() |> Path.basename()

  defp workflow_of(_run), do: nil

  defp pending(target, run_id, phase) do
    %{
      "status" => "pending",
      "phase" => phase,
      "run_id" => run_id,
      "branch" => target.branch,
      "detail" => pending_detail(phase) <> resume_hint(run_id)
    }
  end

  defp pending_detail("queued"),
    do:
      "le run attend son tour sur le runner, derrière les jobs d'autres projets : ce n'est pas " <>
        "une panne."

  defp pending_detail("unknown"),
    do:
      "la forge n'a répondu à aucune lecture du run pendant cet appel (erreurs de transport, " <>
        "comptées dans `forge_errors`) : le run n'est pas perdu, il n'est simplement pas relu."

  defp pending_detail(_in_progress),
    do: "le run tourne ; son temps est borné par la forge, pas par cet appel."

  defp resume_hint(run_id),
    do:
      " Rappelle `ci_trial` avec {\"run_id\": #{run_id}} pour reprendre l'attente de CE run — " <>
        "ne relance pas l'essai."

  defp trial_on_branch(target, workflow, sha, opts) do
    with :ok <- trial_safe(target.repo, workflow, sha, opts),
         {:ok, %{run_id: run_id}} <-
           forge_actions().dispatch_workflow(
             target.repo,
             workflow,
             target.branch,
             %{},
             fopts(opts)
           ),
         {:ok, run, stats} <- await(target.repo, run_id, deadline(opts), opts) do
      report = report(target, sha, run_id, run, trial_opts(opts))
      {:ok, report |> Map.put("workflow", workflow) |> RunWait.report(stats)}
    end
  end

  # ── The trial's guards ─────────────────────────────────────────────────────────────────────────

  @trial_name_rx Regex.compile!(
                   "\\A" <>
                     Regex.escape(Fleet.Layout.trial_workflow_prefix()) <>
                     "[A-Za-z0-9][A-Za-z0-9._-]*\\.ya?ml\\z"
                 )

  defp trial_name(workflow) when is_binary(workflow) do
    if Regex.match?(@trial_name_rx, workflow),
      do: :ok,
      else:
        refuse(
          "`#{workflow}` n'est pas un workflow d'essai : un essai lance un fichier " <>
            "`#{Fleet.Layout.trial_workflow_prefix()}<nom>.yml` de `#{Fleet.Layout.workflows_dir()}`. " <>
            "La CI complète du projet se lance sans argument."
        )
  end

  defp trial_name(other),
    do: refuse("`workflow` doit être un nom de fichier, reçu #{inspect(other)}")

  # Read at the published commit: what is dispatched is what was checked.
  defp trial_safe(repo, workflow, sha, opts) do
    path = Path.join(Fleet.Layout.workflows_dir(), workflow)

    case forge().get_file(repo, path, Keyword.put(fopts(opts), :ref, sha)) do
      {:ok, %{content: yaml}} -> trial_shape(yaml, path)
      {:error, :not_found} -> refuse("`#{path}` est absent de ton commit : commite-le d'abord.")
      {:error, reason} -> {:error, {:trial_unreadable, reason}}
    end
  end

  defp trial_shape(yaml, path) do
    case YamlElixir.read_from_string(yaml) do
      {:ok, %{} = wf} ->
        triggers = Fleet.Forge.TrialProof.triggers(wf)

        cond do
          triggers != ["workflow_dispatch"] ->
            refuse(
              "`#{path}` doit se déclencher par `on: workflow_dispatch` et rien d'autre (il porte " <>
                "#{inspect(triggers)}) : un essai qui part sur un push ou une PR tournerait sur " <>
                "chacun, pour toujours."
            )

          ci_named?(wf["name"]) ->
            refuse(
              "`#{path}` s'appelle `#{wf["name"]}` : un workflow nommé `CI…` deviendrait un statut " <>
                "exigé sur `main`. Nomme-le `trial-…`."
            )

          true ->
            :ok
        end

      _ ->
        refuse("`#{path}` n'est pas un YAML lisible.")
    end
  end

  defp ci_named?(name) when is_binary(name), do: Regex.match?(~r/\A\s*CI\b/i, name)
  defp ci_named?(_), do: false

  defp refuse(message), do: {:error, {:trial_refused, message}}

  # The branch is the trial's alone: gone before (a leftover would refuse a reworded commit) and
  # after (nothing of a trial stays on the forge).
  defp clear_branch(target, opts) do
    case forge().delete_branch(target.repo, target.branch, fopts(opts)) do
      {:ok, _} = ok -> ok
      {:error, reason} -> {:error, {:trial_branch_not_cleared, target.branch, reason}}
    end
  end

  defp branch_deleted({:ok, _}), do: true
  defp branch_deleted({:error, _}), do: false

  # ── What the completion would publish ──────────────────────────────────────────────────────────

  defp target(pod_id, payload) do
    repo = Fleet.Forge.Payload.repository_full_name(payload)

    with true <-
           is_binary(repo) and is_binary(payload["workspace"]) and is_binary(payload["remote"]),
         "git_native" <- to_string(payload["deliverable_mode"]),
         {:ok, {:issue, n}} <- Fleet.PodId.parse_ref(pod_id, repo) do
      role = payload["role"]
      # The completion's rule, read once (`Deliverable.gate_base/1`): a resumed branch is judged
      # from :root against its PR's base.
      {gate_base, reference} = Fleet.Workflow.Deliverable.gate_base(payload)

      {:ok,
       %{
         repo: repo,
         n: n,
         role: role,
         card: payload["workflow_map"],
         branch: delivery_branch(payload["base_branch"], n, role),
         workspace: payload["workspace"],
         base_sha: gate_base,
         reference_branch: reference,
         remote: payload["remote"]
       }}
    else
      _ -> {:error, :not_a_ticket_producer}
    end
  end

  # Same rule as the completion: a producer that took over an existing feature branch delivers
  # back onto it; otherwise its own role's branch for the ticket.
  defp delivery_branch(base, n, role) do
    case is_binary(base) && Protocol.parse_feature_branch(base) do
      {:ok, _} -> base
      _ -> Protocol.feature_branch(n, role)
    end
  end

  defp publication(t) do
    %{
      mode: :git_native,
      workspace: t.workspace,
      base_sha: t.base_sha,
      allowed_emails: allowed_emails(t.role),
      coauthor_role: t.role,
      remote: t.remote,
      target_branch: t.branch,
      push?: true,
      local_ref: "HEAD"
    }
    |> put_reference(t.reference_branch)
  end

  # Only a resumed branch names the branch « nothing to deliver » is read against (as the completion).
  defp put_reference(publication, nil), do: publication

  defp put_reference(publication, reference),
    do: Map.put(publication, :reference_branch, reference)

  # A native deliverable is the human's work: the human alone commits it (as the completion).
  defp allowed_emails(role) do
    case Fleet.Credentials.ForgeIdentity.for_role(role) do
      {:ok, id} -> [id.author_email]
      {:error, _} -> []
    end
  end

  # ── The run ────────────────────────────────────────────────────────────────────────────────────

  defp deadline(opts) do
    max_wait =
      Keyword.get(opts, :max_wait_ms) ||
        Application.get_env(:lcars_fleet, :mcp_ci_trial_max_wait_ms, @default_max_wait_ms)

    RunWait.deadline(max_wait, opts)
  end

  # Gitea 1.26.1 reports a finished run as `status: "completed"`, its outcome in `conclusion`. Read
  # at `RunWait`'s rhythm (a CI runs up to hours): a read the forge did not answer is absorbed and
  # counted, any other answer ends the wait as it is.
  defp await(repo, run_id, deadline, opts) do
    step = fn ->
      case forge_actions().run(repo, run_id, fopts(opts)) do
        {:ok, %{"status" => "completed"} = run} -> {:done, run}
        {:ok, still_going} -> {:wait, run_phase(still_going)}
        {:error, reason} -> {:error, reason}
      end
    end

    case RunWait.until(step, deadline, opts, stats_of(opts)) do
      {:done, run, stats} -> {:ok, run, stats}
      {:pending, phase, stats} -> {:pending, run_id, phase, stats}
      {:error, reason, _stats} -> {:error, reason}
    end
  end

  # A guard, never `in` an expression: cover under OTP 27 crashes on the latter (mix.exs).
  defp live?(status) when status in @live_statuses, do: true
  defp live?(_status), do: false

  defp run_phase(%{"status" => status}) when status in @queued_statuses, do: "queued"
  defp run_phase(_run), do: "in_progress"

  # A trial reports every job's log, and never counts for the PR.
  defp trial_opts(opts), do: opts |> Keyword.put(:every_log, true) |> Keyword.put(:trial, true)

  @trial_note "Un essai `trial-*.yml` n'écrit AUCUN statut et ne compte jamais pour ta PR : seul " <>
                "un run vert de `ci.yml` sur la tête de ta PR tient lieu de sa CI."

  @red_note "Ce run ne compte pas pour ta PR : seul un run VERT de `ci.yml` sur la tête de ta PR " <>
              "tient lieu de sa CI, et ta PR jouera la sienne (son run `pull_request`). Un essai " <>
              "rouge ne rend pas verte une PR — si un job échoue sur un test instable, dis-le " <>
              "dans ta note, ne conclus pas au vert."

  # The commit is the one the essay published: the green counts for a PR whose head is still it.
  defp green_note(sha) do
    short = sha |> to_string() |> String.slice(0, 8)

    "Ce run vert compte pour ta PR TANT QUE SA TÊTE EST CE COMMIT (`#{short}`) : le système " <>
      "pose ses statuts `CI / …` sur ce commit et la PR ne rejoue pas la même CI. Un commit de " <>
      "plus après cet essai, et la PR joue sa CI comme avant."
  end

  # A rework's essay is its PR's own run: its conclusion is the PR's CI on that commit.
  defp pr_note(n, sha, "success") do
    "Ce run est le run `pull_request` de ta PR ##{n} sur ce commit (`#{short(sha)}`) : c'est SA " <>
      "CI, verte, et elle ne se rejoue pas. Un commit de plus, et la PR joue sa CI sur la " <>
      "nouvelle tête."
  end

  defp pr_note(n, sha, _red_or_cancelled) do
    "Ce run est le run `pull_request` de ta PR ##{n} sur ce commit (`#{short(sha)}`) : c'est SA " <>
      "CI, et elle n'est pas verte — corrige, commite, relance `ci_trial`. Si un job échoue sur " <>
      "un test instable, dis-le dans ta note, ne conclus pas au vert."
  end

  defp short(sha), do: sha |> to_string() |> String.slice(0, 8)

  defp counts_for_pr?(opts, run),
    do: not Keyword.get(opts, :trial, false) and run["conclusion"] == "success"

  defp note(opts, run, sha) do
    cond do
      Keyword.get(opts, :trial, false) -> @trial_note
      pr_run(opts) -> pr_note(pr_run(opts), sha, run["conclusion"])
      counts_for_pr?(opts, run) -> green_note(sha)
      true -> @red_note
    end
  end

  defp report(t, sha, run_id, run, opts) do
    jobs =
      case forge_actions().jobs(t.repo, run_id, fopts(opts)) do
        {:ok, jobs} -> Enum.map(jobs, &job(t.repo, &1, opts))
        {:error, reason} -> [%{"unreadable" => inspect(reason)}]
      end

    %{
      "branch" => t.branch,
      "commit" => sha,
      "run_id" => run_id,
      "conclusion" => run["conclusion"],
      "jobs" => jobs,
      "artifacts_deleted" => artifacts(t, run_id, opts),
      "artifacts_kept" => keeps_artifacts?(t, opts),
      # cyclops#177, 2026-10-18 : un engineer a lu un essai vert comme « la CI de ma PR est verte »,
      # et la PR est restee rouge (un job instable) un jour durant. Depuis, un vert de ci.yml compte
      # bel et bien — sur ce commit-la seulement, et la note le dit.
      "counts_for_pr" => counts_for_pr?(opts, run),
      "reused" => false,
      "note" => note(opts, run, sha)
    }
    |> put_pr_run_key(opts)
  end

  defp put_pr_run_key(report, opts) do
    case pr_run(opts) do
      nil -> report
      n -> Map.put(report, "pr_run", n)
    end
  end

  # The full CI reports why it failed; a trial reports every job, a green build says things too.
  defp job(repo, job, opts) do
    base = %{"name" => job["name"], "conclusion" => job["conclusion"]}
    wanted? = Keyword.get(opts, :every_log, false) or job["conclusion"] == "failure"

    if wanted? and is_integer(job["id"]),
      do: Map.put(base, "log_tail", log_tail(repo, job["id"], opts)),
      else: base
  end

  # The end of a failed job's log is where it says why; the whole log would drown the pod.
  defp log_tail(repo, job_id, opts) do
    case forge_actions().job_logs(repo, job_id, fopts(opts)) do
      {:ok, text} -> text |> String.split("\n") |> Enum.take(-@log_tail_lines) |> Enum.join("\n")
      {:error, reason} -> "<< log unreadable: #{inspect(reason)} >>"
    end
  end

  # An essay publishes no build — except the full CI of a card delivering on its branch, which is
  # the delivery itself (the moduledoc): nothing is deleted then.
  defp artifacts(t, run_id, opts) do
    if keeps_artifacts?(t, opts), do: [], else: drop_artifacts(t.repo, run_id, opts)
  end

  # A PR run is the PR's: its artifacts stay, as every PR run's do — a reused one too, even with no
  # open PR to name.
  defp keeps_artifacts?(t, opts),
    do:
      pr_run(opts) != nil or Keyword.get(opts, :pr_owned, false) or
        (not Keyword.get(opts, :trial, false) and branch_delivery?(t))

  # The ticket's card, in its project's catalogue. Unreadable: not a branch delivery (deleted).
  defp branch_delivery?(%{card: card, repo: repo}) when is_binary(card) and card != "" do
    loader().(card, Loader.card_opts_for_repo(repo))
    |> Loader.branch_delivery?()
  rescue
    _ -> false
  end

  defp branch_delivery?(_target), do: false

  # An essay publishes no build: whatever the run uploaded is deleted; what resists is said.
  defp drop_artifacts(repo, run_id, opts) do
    case forge_actions().run_artifacts(repo, run_id, fopts(opts)) do
      {:ok, artifacts} -> Enum.map(artifacts, &drop_artifact(repo, &1, opts))
      {:error, reason} -> ["artifacts unreadable: #{inspect(reason)}"]
    end
  end

  defp drop_artifact(repo, artifact, opts) do
    case forge_actions().delete_artifact(repo, artifact["id"], fopts(opts)) do
      {:ok, _} -> artifact["name"]
      {:error, reason} -> "#{artifact["name"]} NOT deleted: #{inspect(reason)}"
    end
  end

  # ── Seams ──────────────────────────────────────────────────────────────────────────────────────

  defp spawner, do: Application.get_env(:lcars_fleet, :mcp_ci_trial_spawner, Fleet.Spawner)

  defp deliverable,
    do: Application.get_env(:lcars_fleet, :mcp_ci_trial_deliverable, Fleet.Workflow.Deliverable)

  defp forge_actions,
    do: Application.get_env(:lcars_fleet, :forge_actions, Fleet.Forge.Client.Actions)

  defp forge, do: Application.get_env(:lcars_fleet, :mcp_ci_trial_forge, Fleet.Forge.Client)

  defp loader, do: Application.get_env(:lcars_fleet, :mcp_ci_trial_loader, &Loader.load!/2)

  defp fopts(opts), do: Keyword.get(opts, :forge_opts, [])
end
