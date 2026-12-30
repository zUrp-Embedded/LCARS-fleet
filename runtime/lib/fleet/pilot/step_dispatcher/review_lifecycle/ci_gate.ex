defmodule Fleet.Pilot.StepDispatcher.ReviewLifecycle.CiGate do
  @moduledoc """
  Checks CI before summoning a pending judge when the supplied policy is :required.
  Success passes its SHA and named contexts to BriefBuilder; it does not attest test
  coverage or proof. Failure requests rework. Pending and absent statuses never pass — with one
  exception: a head with NO status at all and a green `ci_trial` run of `ci.yml` on that exact
  sha passes, once that run's statuses are posted (`Fleet.Forge.TrialProof`). A red, running or
  cancelled essay, one on another sha, or a `trial-*.yml` changes nothing.

  A QUEUE IS NOT A BLOCKAGE. The runner plays one job at a time for every project (capacity 1,
  installer-constants.env), and a pass over all projects at once queues for long: a run of this
  head that is `queued` or `in_progress` is waited on WITHOUT a deadline — its own time is bounded
  by the forge (`timeout-minutes`, the runner's ceiling, Gitea's task timeouts), and a run the
  forge kills ends red. Before 2026-10-15 the PR's age alone escalated `ci_stalled` at 45 minutes,
  and half of a pass over every project's README escalated behind the queue.

  What still escalates, for a `pending` status as for none: no workflow (at once); a job waiting
  for a label no runner has ever served (the runner's labels, set by the installer, or a label a
  runner took in this repository) after 5 minutes — only when the repository's recent runs and
  their jobs were READ: a history that cannot be read whole shows no label unserved, and the gate
  falls back on its other bounds (below); after 45 minutes of PR age, a CI with no run
  of the PR behind it, neither live nor finished, and still no verdict at a second reading; and,
  after those same 45 minutes, a queue that does not move (every live run of the head still
  `queued`) on a runner idle for 6 hours.

  A RUN THAT ENDS BETWEEN TWO READS IS NOT A MISSING RUN. The status and the runs are two reads,
  not one instant: a run that finishes after the status read `pending` is gone from the live runs,
  and its final status comes a second later (PR #526, 2026-12-06: run 8781 done 08:13:46Z, status
  08:13:47Z, escalated « AUCUN run » at 08:13:47Z). So no live run is not yet nothing: a finished
  run of the PR's own CI (event `pull_request`/`pull_request_target`) on the head is waited on —
  its status is coming; else the report is read once more, and a CI that settled meanwhile is
  judged on that reading. A finished `workflow_dispatch` run (a `ci_trial` essay, a probe) is no
  witness: it is not the PR's CI. ⚠ LIMIT: a head whose PR run finished and whose status the forge
  never posts waits without bound — the forge posts it when the run ends, and the gate does not
  second-guess it.

  THE 6 HOURS MEASURE THE RUNNER, NOT THE PR. A runner gone is what a stuck queue means, and the
  runtime cannot see a runner — it reads what the runner did: the runner is ACTIVE when a job is in
  progress, or when a job started less than 6 hours ago, in any repository. Only an idle runner
  makes the queue stalled. The PR's age is no witness: after a stop of the fleet every PR has aged
  through the stop while the runner was frozen with it, and the queue starts again at wake-up — the
  PR clock escalated each of them (9 escalations « EN FILE > 6 h », 2026-10-29..31, every one just
  after a wake-up). A job frozen IN PROGRESS through the stop counts as activity: it resumes at
  wake-up, and a job that never ends is bounded by the forge, as above. The PR's age keeps one role
  here, the 45-minute floor: under it the rule is not read, so a head queued a few seconds after a
  quiet spell never escalates.

  The reading: `GET /orgs/{org}/actions/jobs` with the gate's own identity, for the org of the PR's
  repository — an `in_progress` job, else a `completed` job whose `started_at` is in the window.
  ⚠ LIMIT: the forge-wide list (`/admin/actions/jobs`) asks for a site-admin scope the system
  account has not, so the activity read is that of the PR's ORG, every repository in it: a runner
  busy only for repositories outside that org reads as idle; and a job of the org counts whatever
  runner took it, so a head waiting for a runner of its own (`lcars-ci`) reads the shared runner's
  activity too. The rule waits in that second case rather than escalates.

  An unreadable date leaves the wait unbounded with a distinct reason; an unreadable run list
  waits under its own (`{:ci_unreadable, {:runs, _}}`), an unreadable second reading of the report
  as the first does (`{:ci_unreadable, _}`), and an unreadable runner activity under
  its own (`{:ci_runner_unreadable, _}`) — never under a normal queue's, and never escalated. An
  unreadable history of served labels, with a job waiting on a label it does not show served,
  waits under `{:ci_unreadable, {:served_labels, _}}` where the other bounds would wait, and
  escalates only where they do — past 45 minutes, a CI with nothing live or a queue on an idle
  runner — never as `:unclaimed`: under load the forge times out by the thousand, and a question
  to the architect on a read that failed is a false alarm (2026-12-07, PR #542).
  """

  alias Fleet.Forge.Payload
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Ctx

  # Operational waiting threshold; exceeding it does not prove a run is orphaned.
  @pending_deadline_sec 45 * 60

  # Probe unclaimed jobs sooner than unfinished CI; a busy runner pool can look unclaimed too.
  @unclaimed_deadline_sec 5 * 60

  # A runner that has neither run nor started a job for this long is gone, and a queue behind it is
  # not a queue. The one place the 6 hours live: both readers of the rule read them here.
  @queue_deadline_sec 6 * 60 * 60

  # One page of the org's jobs, as the forge bounds it.
  @jobs_page 50

  # Labels served BY CONTRACT: the runner's own (`PROV_RUNNER_LABELS`, deploy/installer-constants.env),
  # which deploy/accept checks a live runner serves; the template's `runs-on` are among them. A
  # single source with the installer (witness in the tests).
  @contract_labels ["shell", "dood", "ubuntu-latest"]

  # A run of the head in one of these is live: the forge bounds it, the gate waits on it.
  @live_statuses ["queued", "waiting", "blocked", "in_progress", "running"]
  # …of which these have not started (Gitea 1.26.1, banc 2005: a run waiting for a runner reads `queued`).
  @queued_statuses ["queued", "waiting", "blocked"]

  # Inspect both workflow locations to avoid declaring a rail absent after checking only one.
  @workflow_dirs [".gitea/workflows", ".github/workflows"]

  # Keep distinct reasons in the type and callers for source-based wait-label contracts.
  @type wait_reason ::
          :ci_pending
          | {:ci_head_unreadable, term()}
          | {:ci_unreadable, term()}
          | {:ci_deadline_unreachable, term()}
          | {:ci_runner_unreadable, term()}

  @type decision ::
          {:proceed, ci_fact :: map() | nil}
          | {:refuse, :ci_red, String.t()}
          | {:wait, wait_reason()}
          | {:escalate, {:ci_stalled, atom()} | {:ci_impossible, :no_workflow}, String.t()}

  @doc """
  Only :required invokes the gate; every other policy value returns {:proceed, nil}.
  The policy callback must validate its vocabulary. Successful required CI returns
  a SHA/context fact for the judge, without proving which harness should have run.
  """
  @spec decide(integer(), String.t(), Ctx.t(), (-> :required | :ignore)) :: decision()
  def decide(pr_number, head, %Ctx{} = ctx, policy_fun) do
    case policy_fun.() do
      :required -> gate(pr_number, head, ctx)
      _ -> {:proceed, nil}
    end
  end

  defp gate(pr_number, head, %Ctx{} = ctx) do
    case head_commit(pr_number, head, ctx) do
      {:ok, sha, committed_at} ->
        classify(sha, committed_at, pr_number, ctx)

      {:error, reason} ->
        {:wait, {:ci_head_unreadable, reason}}
    end
  end

  # Report supplied contexts; this module cannot verify they cover the project's intended proof.
  defp classify(sha, committed_at, pr_number, %Ctx{} = ctx) do
    case ci_report(sha, ctx) do
      {:ok, settled, contexts} when settled in [:success, :failure] ->
        settled(settled, sha, contexts)

      {:ok, :pending, _} ->
        unclaimed_or_wait(:pending, sha, committed_at, pr_number, ctx)

      {:ok, :none, _} ->
        trial_or_no_status(sha, committed_at, pr_number, ctx)

      {:error, reason} ->
        {:wait, {:ci_unreadable, reason}}
    end
  end

  # A CI that has ruled, at the first reading or at the second (`past_floor`).
  defp settled(:success, sha, contexts),
    do: {:proceed, %{state: :success, sha: sha, contexts: contexts}}

  defp settled(:failure, sha, _contexts) do
    {:refuse, :ci_red,
     "CI ROUGE sur #{String.slice(sha, 0, 8)} — aucun juge n'est convoqué sur du rouge. " <>
       "Le rail machine a rendu son verdict avant le jury : corrige, pousse, la CI se relance."}
  end

  # Prefer the report API; legacy clients lacking it return the status with empty contexts.
  defp ci_report(sha, %Ctx{} = ctx) do
    if Fleet.Opts.exported?(ctx.forge, :commit_ci_report, 3) do
      case ctx.forge.commit_ci_report(ctx.repo, sha, ctx.forge_opts) do
        {:ok, {state, contexts}} -> {:ok, state, contexts}
        {:error, _} = err -> err
      end
    else
      case ctx.forge.commit_ci_state(ctx.repo, sha, ctx.forge_opts) do
        {:ok, state} -> {:ok, state, []}
        {:error, _} = err -> err
      end
    end
  end

  # No status at all: a green `ci_trial` run of ci.yml on this very sha stands for the PR's CI
  # (`Fleet.Forge.TrialProof`) — its statuses are posted, and the jury is summoned on them. A
  # proof found but not posted waits under its own reason (the next pass posts it); no proof, or
  # an unreadable run list, goes on as before.
  defp trial_or_no_status(sha, committed_at, pr_number, %Ctx{} = ctx) do
    case Fleet.Forge.TrialProof.stand_in(ctx.repo, sha, trial_seams(ctx)) do
      {:ok, %{contexts: contexts}} ->
        {:proceed, %{state: :success, sha: sha, contexts: contexts}}

      {:error, reason} ->
        {:wait, {:ci_unreadable, {:trial_attest, reason}}}

      {:none, _why} ->
        no_status_yet_or_never(sha, committed_at, pr_number, ctx)
    end
  end

  @trial_seams [:runs_for_sha_fun, :run_jobs_fun, :list_dir_fun, :get_file_fun, :post_status_fun]

  # The gate's own run readers (its :forge_actions seam) unless the context injects others.
  defp trial_seams(%Ctx{} = ctx) do
    [
      forge_opts: ctx.forge_opts,
      runs_for_sha_fun: &default_runs_for_sha/4,
      run_jobs_fun: &default_run_jobs/3
    ]
    |> Keyword.merge(Keyword.take(ctx.opts, @trial_seams))
  end

  # No YAML workflow names in either readable directory is an immediate missing-rail diagnosis.
  # Failed listings preserve uncertainty; the generic deadline can still expire afterward.
  defp no_status_yet_or_never(sha, committed_at, pr_number, %Ctx{} = ctx) do
    case declares_workflow?(sha, ctx) do
      :no ->
        {:escalate, {:ci_impossible, :no_workflow},
         "AUCUN WORKFLOW dans ce depot (#{Enum.join(@workflow_dirs, " ni ")}) au sha " <>
           "#{String.slice(sha, 0, 8)} (PR ##{pr_number}), et la carte de ce projet exige la CI. " <>
           "Aucun statut ne viendra jamais : ce n'est pas une attente, c'est une impasse. " <>
           "Ajoute un workflow, ou declare une carte dont `ci` vaut `ignore`."}

      _yes_or_unknown ->
        unclaimed_or_wait(:none, sha, committed_at, pr_number, ctx)
    end
  end

  # After the short PR-age threshold, a job waiting for a label that a SUCCESSFUL read shows no
  # runner has served justifies an actionable question. A job waiting for a served label is in the
  # queue, behind other projects.
  defp unclaimed_or_wait(state, sha, committed_at, pr_number, %Ctx{} = ctx) do
    with true <- past?(committed_at, @unclaimed_deadline_sec),
         {:ok, [_ | _] = waiting} <- unclaimed_labels(sha, ctx),
         [_ | _] = beyond_contract <- waiting -- @contract_labels do
      bounds = fn -> stalled_or_wait(state, sha, committed_at, pr_number, ctx) end

      case served_labels(ctx) do
        {:read, served} -> unserved_or_bounds(beyond_contract -- served, sha, pr_number, bounds)
        {:unread, served, reason} -> unread_bounds(beyond_contract -- served, reason, bounds)
      end
    else
      _ -> stalled_or_wait(state, sha, committed_at, pr_number, ctx)
    end
  end

  defp unserved_or_bounds([], _sha, _pr_number, bounds), do: bounds.()
  defp unserved_or_bounds(labels, sha, pr_number, _bounds), do: unclaimed(sha, pr_number, labels)

  # The history could not be read whole: a label it does not show served is not shown unserved.
  # No `:unclaimed` question then — the gate falls back on its other bounds, and the wait they
  # return under the 45-minute floor names the unreadable read.
  defp unread_bounds([], _reason, bounds), do: bounds.()

  defp unread_bounds([_ | _], reason, bounds) do
    case bounds.() do
      {:wait, :ci_pending} -> {:wait, {:ci_unreadable, {:served_labels, reason}}}
      decision -> decision
    end
  end

  defp unclaimed(sha, pr_number, labels) do
    {:escalate, {:ci_stalled, :unclaimed},
     "AUCUN RUNNER n'a reclame ce job depuis plus de " <>
       "#{div(@unclaimed_deadline_sec, 60)} min sur #{String.slice(sha, 0, 8)} " <>
       "(PR ##{pr_number}) — il demande #{inspect(labels)}. Un runner sert-il ce label ? " <>
       "Un job jamais reclame ne rougit jamais : il bloque la fusion en ressemblant a du travail."}
  end

  # The template's labels, and every label a runner took in this repository's recent runs:
  # `{:read, labels}` when the run list and every run's jobs were read, `{:unread, labels, reason}`
  # otherwise, with the labels the readable runs did show. A read that fails is no evidence that a
  # label is unserved: under load the forge times out by the thousand (2026-12-07, PR #542
  # escalated « AUCUN RUNNER » on a 10 s timeout of this very read, its label served by runner 7).
  defp served_labels(%Ctx{} = ctx) do
    runs_fun = Keyword.get(ctx.opts, :recent_runs_fun, &default_recent_runs/3)
    jobs_fun = Keyword.get(ctx.opts, :run_jobs_fun, &default_run_jobs/3)

    case runs_fun.(ctx.repo, [status: "completed", limit: 5], ctx.forge_opts) do
      {:ok, %{runs: runs}} when is_list(runs) ->
        runs
        |> Enum.filter(&is_integer(&1[:id]))
        |> Enum.map(&{&1[:id], jobs_fun.(ctx.repo, &1[:id], ctx.forge_opts)})
        |> history_labels()

      {:error, reason} ->
        {:unread, @contract_labels, {:runs, reason}}

      other ->
        {:unread, @contract_labels, {:runs, other}}
    end
  end

  # Each recent run read as `{id, jobs_read}`: the labels its readable jobs show taken, and the
  # first run whose jobs could not be read — a label seen served in a readable run stays served.
  defp history_labels(reads) do
    seen =
      for {_id, {:ok, jobs}} when is_list(jobs) <- reads,
          job <- jobs,
          taken?(job),
          label <- Payload.labels(job),
          do: label

    served = Enum.uniq(@contract_labels ++ seen)

    case Enum.reject(reads, &match?({_id, {:ok, jobs}} when is_list(jobs), &1)) do
      [] -> {:read, served}
      [{id, failed} | _] -> {:unread, served, {:jobs, id, failed}}
    end
  end

  defp taken?(job), do: Map.get(job, "runner_id") not in [nil, 0]

  defp default_recent_runs(repo, filters, opts),
    do: forge_actions().list_runs(repo, filters, opts)

  # The live runs of this head: `:running` (one has started), `:queued` (all still wait for the
  # runner), `:finished` (none live, but a run of the PR's CI has ended — its status is on its way),
  # `:none`, or `{:unknown, reason}` on a failed read.
  defp live_runs(sha, %Ctx{} = ctx) do
    runs_fun = Keyword.get(ctx.opts, :runs_for_sha_fun, &default_runs_for_sha/4)

    case runs_fun.(ctx.repo, sha, [], ctx.forge_opts) do
      {:ok, runs} ->
        statuses =
          runs |> Enum.map(&Map.get(&1, "status")) |> Enum.filter(&(&1 in @live_statuses))

        cond do
          statuses == [] and Enum.any?(runs, &finished_pr_run?/1) -> :finished
          statuses == [] -> :none
          Enum.all?(statuses, &(&1 in @queued_statuses)) -> :queued
          true -> :running
        end

      {:error, reason} ->
        {:unknown, reason}

      other ->
        {:unknown, other}
    end
  end

  # The PR's own CI, ended: an essay or a probe (`workflow_dispatch`) on the same sha is not it.
  @pr_events ["pull_request", "pull_request_target"]

  defp finished_pr_run?(run) do
    status = Map.get(run, "status")
    Map.get(run, "event") in @pr_events and is_binary(status) and status not in @live_statuses
  end

  # Empty results can mean claimed jobs, no runs, unreadable jobs or missing job labels.
  defp unclaimed_labels(sha, %Ctx{} = ctx) do
    runs_fun = Keyword.get(ctx.opts, :runs_for_sha_fun, &default_runs_for_sha/4)
    jobs_fun = Keyword.get(ctx.opts, :run_jobs_fun, &default_run_jobs/3)

    with {:ok, runs} <- runs_fun.(ctx.repo, sha, [], ctx.forge_opts) do
      labels =
        runs
        |> Enum.flat_map(&jobs_of_run(&1, jobs_fun, ctx))
        |> Enum.filter(&unclaimed?/1)
        |> Enum.flat_map(&Payload.labels/1)
        |> Enum.uniq()

      {:ok, labels}
    end
  end

  # Bench API responses used queued; retain waiting for compatibility with the internal spelling.
  @unclaimed_statuses ["queued", "waiting"]

  defp unclaimed?(job) do
    Map.get(job, "status") in @unclaimed_statuses and Map.get(job, "runner_id") in [nil, 0]
  end

  defp past?(nil, _sec), do: false
  defp past?(committed_at, sec), do: age_sec(committed_at) > sec

  # Use the shared :forge_actions runtime seam also used by probe/seal paths;
  # Actions is not a direct compile-time boundary export.
  defp forge_actions,
    do: Application.get_env(:lcars_fleet, :forge_actions, Fleet.Forge.Client.Actions)

  # An unreadable run contributes no jobs but does not discard observations from other runs.
  defp jobs_of_run(run, jobs_fun, %Ctx{} = ctx) do
    case jobs_fun.(ctx.repo, Map.get(run, "id"), ctx.forge_opts) do
      {:ok, jobs} -> jobs
      _ -> []
    end
  end

  defp default_runs_for_sha(repo, sha, filters, opts),
    do: forge_actions().runs_for_sha(repo, sha, filters, opts)

  defp default_run_jobs(repo, run_id, opts), do: forge_actions().jobs(repo, run_id, opts)

  defp declares_workflow?(ref, %Ctx{} = ctx) do
    lister = Keyword.get(ctx.opts, :list_dir_fun, &Fleet.Forge.Client.Files.list_dir/3)
    opts = Keyword.put(ctx.forge_opts, :ref, ref)

    Enum.reduce_while(@workflow_dirs, :no, fn dir, acc ->
      workflow_dir_verdict(lister.(ctx.repo, dir, opts), acc)
    end)
  end

  defp workflow_dir_verdict({:ok, names}, acc),
    do: if(Enum.any?(names, &workflow_file?/1), do: {:halt, :yes}, else: {:cont, acc})

  # The directory is absent — that is an ANSWER, and it is "not here".
  defp workflow_dir_verdict({:error, :not_found}, acc), do: {:cont, acc}

  # Anything else is a forge we could not read. Unknown, and unknown is not absent.
  defp workflow_dir_verdict({:error, _}, _acc), do: {:cont, :unknown}

  defp workflow_file?(name) when is_binary(name),
    do: String.ends_with?(name, ".yml") or String.ends_with?(name, ".yaml")

  defp workflow_file?(_), do: false

  # Missing date returns a distinct wait/ci reason rather than an invented age or escalation.
  # No persistent first-seen clock exists here, so this wait can remain unbounded.
  defp stalled_or_wait(_state, _sha, nil, _pr_number, _ctx),
    do: {:wait, {:ci_deadline_unreachable, :no_pull_date}}

  defp stalled_or_wait(state, sha, committed_at, pr_number, ctx) do
    case past_floor(sha, committed_at, ctx) do
      :waiting -> {:wait, :ci_pending}
      :nothing_live -> nothing_live(state, sha, pr_number)
      {:settled, settled, contexts} -> settled(settled, sha, contexts)
      {:queue_stalled, org} -> queue_stalled(sha, pr_number, org)
      {:unknown, {:runs, reason}} -> {:wait, {:ci_unreadable, {:runs, reason}}}
      {:unknown, {:report, reason}} -> {:wait, {:ci_unreadable, reason}}
      {:unknown, {:runner, reason}} -> {:wait, {:ci_runner_unreadable, reason}}
    end
  end

  # THE rule both readers apply (the gate, `pending_stalled?/3`): under the 45-minute floor of PR
  # age nothing is read. Past it, a run that has started is a queue the forge bounds — waited on; a
  # head whose live runs all still queue is stalled only on an idle runner. No live run is not yet
  # nothing (moduledoc: a run that ends between two reads): a finished run of the PR's CI is waited
  # on, else the report is read again — `{:settled, state, contexts}` if the CI ruled meanwhile,
  # `:nothing_live` if it still has not. An unreadable run list, report, or runner activity is no
  # evidence either way.
  defp past_floor(sha, committed_at, %Ctx{} = ctx) do
    case age_sec(committed_at) > @pending_deadline_sec and live_runs(sha, ctx) do
      false -> :waiting
      :running -> :waiting
      :finished -> :waiting
      :none -> settled_meanwhile(sha, ctx)
      {:unknown, reason} -> {:unknown, {:runs, reason}}
      :queued -> queue_on_runner(ctx)
    end
  end

  # The second reading of the report, on the one path that would escalate — never in the common
  # case, where the first reading already ruled.
  defp settled_meanwhile(sha, %Ctx{} = ctx) do
    case ci_report(sha, ctx) do
      {:ok, state, contexts} when state in [:success, :failure] -> {:settled, state, contexts}
      {:ok, _pending_or_none, _} -> :nothing_live
      {:error, reason} -> {:unknown, {:report, reason}}
    end
  end

  defp queue_on_runner(%Ctx{} = ctx) do
    case runner_activity(ctx) do
      {:active, _org} -> :waiting
      {:idle, org} -> {:queue_stalled, org}
      {:unknown, reason} -> {:unknown, {:runner, reason}}
    end
  end

  # What the runner did in the PR's org (moduledoc: why the org, and what that leaves out):
  # `{:active, org}` — a job in progress, or a job started within @queue_deadline_sec; `{:idle, org}`;
  # `{:unknown, reason}` on any read that fails. In progress first: it is the frozen job of a stop,
  # and the common case of a queue that moves — one request.
  defp runner_activity(%Ctx{} = ctx) do
    jobs_fun = Keyword.get(ctx.opts, :org_jobs_fun, &default_org_jobs/3)

    with {:ok, org} <- repo_org(ctx.repo),
         {:ok, running} <- jobs_page(jobs_fun, org, [status: "in_progress", limit: 1], ctx),
         {:ok, active?} <- running?(running) || started_recently?(jobs_fun, org, ctx) do
      {if(active?, do: :active, else: :idle), org}
    else
      {:error, reason} -> {:unknown, reason}
    end
  end

  defp running?(%{total: total, jobs: jobs}),
    do: if((is_integer(total) and total > 0) or jobs != [], do: {:ok, true})

  # The forge orders the org's jobs by nothing it promises: the first page and, past it, the last
  # page — the newest jobs on either order.
  defp started_recently?(jobs_fun, org, ctx) do
    filters = [status: "completed", limit: @jobs_page]

    with {:ok, %{jobs: first} = page} <- jobs_page(jobs_fun, org, filters, ctx) do
      if Enum.any?(first, &started_in_window?/1),
        do: {:ok, true},
        else: last_page_recent?(page, {jobs_fun, org, filters}, ctx)
    end
  end

  defp last_page_recent?(%{total: total}, {jobs_fun, org, filters}, ctx)
       when is_integer(total) and total > @jobs_page do
    last = Keyword.merge(filters, page: div(total + @jobs_page - 1, @jobs_page))

    case jobs_page(jobs_fun, org, last, ctx) do
      {:ok, %{jobs: jobs}} -> {:ok, Enum.any?(jobs, &started_in_window?/1)}
      {:error, _} = err -> err
    end
  end

  defp last_page_recent?(_first_is_all, _reader, _ctx), do: {:ok, false}

  defp jobs_page(jobs_fun, org, filters, %Ctx{} = ctx) do
    case jobs_fun.(org, filters, ctx.forge_opts) do
      {:ok, %{jobs: jobs} = page} when is_list(jobs) -> {:ok, page}
      {:error, reason} -> {:error, {:org_jobs, reason}}
      other -> {:error, {:org_jobs, other}}
    end
  end

  # A job never started reads the epoch; an unreadable date is no activity.
  defp started_in_window?(job) do
    with str when is_binary(str) <- Map.get(job, "started_at"),
         {:ok, dt, _} <- DateTime.from_iso8601(str) do
      age_sec(dt) <= @queue_deadline_sec
    else
      _ -> false
    end
  end

  defp repo_org(repo) do
    case String.split(repo, "/") do
      [org, _name] when org != "" -> {:ok, org}
      _ -> {:error, {:no_org, repo}}
    end
  end

  defp default_org_jobs(org, filters, opts), do: forge_actions().org_jobs(org, filters, opts)

  defp queue_stalled(sha, pr_number, org) do
    {:escalate, {:ci_stalled, :queue},
     "La CI de #{String.slice(sha, 0, 8)} (PR ##{pr_number}) est EN FILE, et le runner n'a rien " <>
       "démarré ni exécuté depuis plus de #{div(@queue_deadline_sec, 3600)} h (aucun job en cours, " <>
       "aucun job démarré dans l'org `#{org}`) : la file ne bouge plus. Un runner tourne-t-il " <>
       "encore ? (`lcars` : l'état de la forge et de son runner.)"}
  end

  defp nothing_live(state, sha, pr_number) do
    {:escalate, {:ci_stalled, state},
     "CI #{state} depuis plus de #{div(@pending_deadline_sec, 60)} min sur " <>
       "#{String.slice(sha, 0, 8)} (PR ##{pr_number}), et AUCUN run de ce commit en file ni en " <>
       "cours derrière — un runner sert-il ce label ? Le gate n'attend pas indéfiniment : il le DIT."}
  end

  # Read head SHA and PR updated_at together; there is no fallback to the branch ref here.
  # Missing SHA is an error; missing date flows to the deadline-unreachable wait.
  defp head_commit(pr_number, head, %Ctx{} = ctx) do
    case ctx.forge.get_pull(ctx.repo, pr_number, ctx.forge_opts) do
      {:ok, pull} ->
        # Unexpected outer return shapes raise instead of being mislabeled as a missing SHA.
        case Payload.head_sha(pull) do
          sha when is_binary(sha) -> {:ok, sha, pull_updated_at(pull)}
          _ -> {:error, {:no_head_sha, head}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # PR updated_at is the clock proxy; it is not restricted to changes of head SHA.
  defp pull_updated_at(pull) do
    with str when is_binary(str) <- Payload.updated_at(pull),
         {:ok, dt, _} <- DateTime.from_iso8601(str) do
      dt
    else
      _ -> nil
    end
  end

  # Handle missing dates before age calculation so they cannot silently become age zero.
  defp age_sec(%DateTime{} = dt), do: DateTime.diff(DateTime.utc_now(), dt, :second)

  @doc "The labels served by contract: the shipped template's `runs-on` (single source, witnessed)."
  @spec contract_labels() :: [String.t()]
  def contract_labels, do: @contract_labels

  @doc """
  Whether a run's `status` (as `runs_for_sha` serves it) is live — not finished, bounded by the
  forge. The one list the gate waits on, read by `Remediation.ci_red_rework/4` too.
  """
  @spec live_status?(term()) :: boolean()
  def live_status?(status), do: status in @live_statuses

  @doc """
  The gate's rule, for post-merge-failure remediation — the same function, not a copy. Under the
  45-minute floor of PR age the head is `:waiting`. Past it: `:stalled` when no run of the head is
  live, none of the PR's CI has finished, and a second reading of the report still finds no
  verdict; or when its live runs all still queue on a runner that has neither a job in progress nor
  started one in the last 6 hours, in the PR's org (the moduledoc says what the 6 hours measure);
  `:waiting` while a run has started, while the runner is active, when a run of the PR's CI has
  finished or the report has ruled since (moduledoc: a run that ends between two reads), and when
  runs, report or runner activity cannot be read. Returns :unknown when the head/date cannot be
  read; the caller chooses its wait.
  """
  @spec pending_stalled?(integer(), String.t(), Ctx.t()) :: :stalled | :waiting | :unknown
  def pending_stalled?(pr_number, head, %Ctx{} = ctx) do
    case head_commit(pr_number, head, ctx) do
      {:ok, sha, %DateTime{} = committed_at} ->
        case past_floor(sha, committed_at, ctx) do
          :nothing_live -> :stalled
          {:queue_stalled, _org} -> :stalled
          # a CI that ruled since the caller's reading is no stall: its next pass reads it
          _waiting_settled_or_unknown -> :waiting
        end

      _ ->
        :unknown
    end
  end

  @doc """
  Exposes the threshold for an independent assertion. Test fixtures must use their
  own expected duration: deriving fixture ages from this value would hide threshold drift.
  """
  @spec pending_deadline_sec() :: pos_integer()
  def pending_deadline_sec, do: @pending_deadline_sec
end
