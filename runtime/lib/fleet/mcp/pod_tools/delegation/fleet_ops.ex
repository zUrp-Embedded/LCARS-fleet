defmodule Fleet.MCP.PodTools.Delegation.FleetOps do
  @moduledoc """
  The fleet operator's surface, held by the `:onboarder` capability (starfleet): what the human at
  the front desk needs to see and nudge without leaving it — any project of this machine as the
  forge holds it (its tickets, its pull requests, its CI runs and their logs), and the fleet's own
  state (its live pods, its durable log).

  Every call is authorized by the channel's capability, never by the wire, and every target is a
  project of this machine (`{:error, {:not_on_machine, repo}}` otherwise). Reads go out under the
  system identity, through the `:mcp_ops_forge` seam (`Delegation.OpsForge`). What a read returns
  is bounded — a page, a log tail — and says when it is partial: a truncated answer is never
  presented as the whole.
  """

  alias Fleet.Forge.Payload
  alias Fleet.MCP.PodTools.Delegation.{Gate, Issues, OpsQueue, Render}
  alias Fleet.Workflow.Pinning

  require Logger

  @tickets_default 50
  @tickets_max 200
  @log_lines_default 150
  @log_lines_max 1500
  # A log is read from its end: this much of the file at most, whatever its size.
  @log_window_bytes 4_000_000
  # The failed jobs of a run whose log tails are returned without a job named.
  @failed_jobs_max 3

  @doc """
  The tickets of a project: `kind` `"issues"` (default; `state` open, closed or all) or `"pulls"`
  (open only, each with its head, base and mergeability), optionally only those carrying a label
  whose name contains `label`, newest first, at most `limit` (default 50, max 200).
  """
  @spec tickets(map(), map()) :: {:ok, map()} | {:error, term()}
  def tickets(args, state) do
    with {:ok, _role} <- Gate.require_onboarder(state),
         {:ok, repo} <- on_machine(args),
         {:ok, forge} <- Gate.conforming_ops_forge(),
         {:ok, kind, rows} <- read_tickets(forge, repo, args) do
      wanted = Map.get(args, "label")
      limit = bounded(Map.get(args, "limit"), @tickets_default, @tickets_max)
      matching = Enum.filter(rows, &label_matches?(&1, wanted))

      {:ok,
       %{
         "repo" => repo,
         "kind" => kind,
         "count" => length(matching),
         "tickets" => matching |> Enum.take(limit) |> Enum.map(&ticket_row(kind, &1))
       }
       |> partial(length(matching) > limit, "#{length(matching)} match, #{limit} shown")}
    end
  end

  defp read_tickets(forge, repo, %{"kind" => "pulls"}) do
    with {:ok, rows} <- forge.list_open_pulls(repo, []), do: {:ok, "pulls", rows}
  end

  defp read_tickets(forge, repo, args) do
    issue_state =
      case Map.get(args, "state") do
        s when s in ["open", "closed", "all"] -> s
        _ -> "open"
      end

    with {:ok, rows} <- forge.list_open_issues(repo, state: issue_state),
         do: {:ok, "issues", rows}
  end

  defp label_matches?(_row, wanted) when wanted in [nil, ""], do: true

  defp label_matches?(row, wanted),
    do: Enum.any?(Payload.label_names(row), &String.contains?(&1, wanted))

  defp ticket_row("pulls", pr) do
    ticket_row("issues", pr)
    |> Map.merge(%{"head" => Payload.head_ref(pr), "base" => Payload.base_ref(pr)})
    |> Render.put_present("mergeable", Payload.mergeable(pr))
    |> Render.put_present("draft", if(Payload.draft?(pr), do: true))
  end

  defp ticket_row(_kind, row) do
    %{
      "number" => Payload.number(row),
      "title" => Payload.title(row),
      "state" => Payload.state(row),
      "labels" => Payload.label_names(row),
      "assignees" => Payload.assignee_logins(row)
    }
    |> Render.put_present("updated_at", Payload.updated_at(row))
  end

  @doc """
  One ticket of a project in full — body and thread, as `issue_get` renders it — and, for a pull
  request, its head, base, merge state and its reviews, the jury's verdicts among them.

  A verdict the runtime pinned (`Fleet.Workflow.Pinning`) is read back from the project's ops face
  at the commit it cites — read here, by the runtime: the operator does not see ops, and before
  2026-10-12 the forge copy of a long verdict was its first eight lines (starfleet, #615: « il
  manquait 18 lignes que je n'ai pas vues »). `archived` names that version; `forge_copy` is kept
  when the forge text differs from it (someone wrote after the judge); `archive_error` says why the
  forge text is all there is.
  """
  @spec ticket(map(), map()) :: {:ok, map()} | {:error, term()}
  def ticket(args, state) do
    with {:ok, _role} <- Gate.require_onboarder(state),
         {:ok, repo} <- on_machine(args),
         {:ok, number} <- number(args, "number"),
         {:ok, forge} <- Gate.conforming_ops_forge(),
         {:ok, issue} <- Issues.read_issue(repo, number) do
      {:ok, issue |> Map.put("repo", repo) |> put_pull(forge, repo, number)}
    end
  end

  defp put_reviews(issue, forge, repo, number) do
    case forge.pull_reviews(repo, number, []) do
      {:ok, reviews} -> Map.put(issue, "reviews", read_reviews(reviews, repo))
      {:error, reason} -> Map.put(issue, "reviews_error", inspect(reason))
    end
  end

  # Newest first, at most @review_reads archives read: a PR anyone can review is not a fan-out.
  @review_reads 10

  defp read_reviews(reviews, repo) do
    {entries, _reads} =
      reviews
      |> Enum.reverse()
      |> Enum.map_reduce(0, fn review, reads ->
        if reads < @review_reads do
          {entry, used} = review_read(review, repo)
          {entry, reads + used}
        else
          {review_plain(review), reads}
        end
      end)

    Enum.reverse(entries)
  end

  defp review_plain(review),
    do:
      review
      |> Map.take(["login", "state", "submitted_at", "commit_id", "dismissed"])
      |> Map.put("body", review["body"] || "")

  defp review_read(review, repo) do
    {prose, findings} = Fleet.FindingsWire.split(review["body"] || "")

    base = review_plain(review)

    case Pinning.resolve(prose, repo, ops_root_opts()) do
      {:ok, %{text: text, ref: ref, sha: sha, surface: surface}} ->
        {base
         |> Map.put(
           "body",
           Pinning.read_bound(String.trim_trailing(text)) <> findings
         )
         |> Map.put("archived", "#{ref} @ #{sha}")
         |> put_forge_copy(surface), 1}

      :none ->
        {base, 0}

      {:error, reason} ->
        {Map.put(base, "archive_error", Pinning.read_failure(reason)), 1}
    end
  end

  defp put_forge_copy(review, {:edited, prose}),
    do: Map.put(review, "forge_copy", String.trim_trailing(prose))

  defp put_forge_copy(review, _same_or_cut), do: review

  defp ops_root_opts,
    do: [ops_root: Application.get_env(:lcars_fleet, :mcp_ops_root, Fleet.Layout.ops_root())]

  # An issue number that is no pull request reads as a 404 on /pulls: the ticket stays an issue.
  defp put_pull(issue, forge, repo, number) do
    case forge.get_pull(repo, number, []) do
      {:ok, pr} ->
        issue
        |> Map.put("pull", %{
          "head" => Payload.head_ref(pr),
          "head_sha" => Payload.head_sha(pr),
          "base" => Payload.base_ref(pr),
          "merged" => Payload.merged?(pr),
          "mergeable" => Payload.mergeable(pr)
        })
        |> put_reviews(forge, repo, number)

      {:error, {:http, 404, _}} ->
        issue

      {:error, reason} ->
        Map.put(issue, "pull_error", inspect(reason))
    end
  end

  @doc """
  The CI runs of a project, newest first, filtered by the forge on `status` (`failure`,
  `success`, `running`, `waiting`…), `branch` and `event`, at most `limit` (default 20, max 50).
  """
  @spec ci_runs(map(), map()) :: {:ok, map()} | {:error, term()}
  def ci_runs(args, state) do
    with {:ok, _role} <- Gate.require_onboarder(state),
         {:ok, repo} <- on_machine(args) do
      runs_of(repo, args)
    end
  end

  @doc """
  The read behind `ci_runs/2`, for a `repo` the caller has already authorized — the operator's
  any project, or the project a pod is bound to (`Delegation.ProjectCi`).
  """
  @spec runs_of(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def runs_of(repo, args) do
    with {:ok, forge} <- Gate.conforming_ops_forge() do
      filters =
        [
          status: Map.get(args, "status"),
          branch: Map.get(args, "branch"),
          event: Map.get(args, "event"),
          limit: bounded(Map.get(args, "limit"), 20, 50)
        ]

      case forge.list_runs(repo, filters, []) do
        {:ok, %{runs: runs, total: total}} ->
          {:ok,
           %{"repo" => repo, "runs" => Enum.map(runs, &run_row/1)}
           |> Render.put_present("total", total)
           |> partial(is_integer(total) and total > length(runs), "#{total} runs, newest shown")}

        {:error, _} = err ->
          err
      end
    end
  end

  defp run_row(run) do
    %{
      "run_id" => run.id,
      "workflow" => run.workflow,
      "event" => run.event,
      "status" => run.status,
      "conclusion" => run.conclusion,
      "branch" => run.branch,
      "head_sha" => short_sha(run.head_sha)
    }
    |> Render.put_present("started_at", run.started_at)
    |> Render.put_present("completed_at", run.completed_at)
  end

  defp short_sha(sha) when is_binary(sha), do: String.slice(sha, 0, 12)
  defp short_sha(_), do: nil

  @doc """
  The jobs of a CI run and the END of their logs: the job named by `job_id`, or else every failed
  job (at most three), `lines` lines each (default 150, max 1500) — where a failure says why.
  """
  @spec ci_log(map(), map()) :: {:ok, map()} | {:error, term()}
  def ci_log(args, state) do
    with {:ok, _role} <- Gate.require_onboarder(state),
         {:ok, repo} <- on_machine(args) do
      log_of(repo, args)
    end
  end

  @doc """
  The read behind `ci_log/2`, for a `repo` the caller has already authorized. The run is read IN
  that repository: a `run_id` of another project answers the forge's not-found, never its jobs.
  """
  @spec log_of(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def log_of(repo, args) do
    with {:ok, run_id} <- number(args, "run_id"),
         {:ok, forge} <- Gate.conforming_ops_forge(),
         {:ok, jobs} <- forge.run_jobs(repo, run_id, []) do
      lines = bounded(Map.get(args, "lines"), @log_lines_default, @log_lines_max)

      with {:ok, chosen} <- chosen_jobs(jobs, Map.get(args, "job_id")) do
        {:ok,
         %{
           "repo" => repo,
           "run_id" => run_id,
           "jobs" => Enum.map(jobs, &job_row/1),
           "logs" => Enum.map(chosen, &job_log(forge, repo, &1, lines))
         }}
      end
    end
  end

  defp chosen_jobs(jobs, nil) do
    failed = Enum.filter(jobs, &(&1.conclusion == "failure"))
    {:ok, Enum.take(failed, @failed_jobs_max)}
  end

  defp chosen_jobs(jobs, job_id) when is_integer(job_id) do
    case Enum.filter(jobs, &(&1.id == job_id)) do
      [] -> {:error, {:job_not_in_run, job_id}}
      found -> {:ok, found}
    end
  end

  defp chosen_jobs(_jobs, other), do: {:error, {:invalid_number, "job_id", inspect(other)}}

  defp job_row(job) do
    %{
      "job_id" => job.id,
      "name" => job.name,
      "status" => job.status,
      "conclusion" => job.conclusion
    }
  end

  defp job_log(forge, repo, job, lines) do
    case forge.job_logs(repo, job.id, []) do
      {:ok, text} ->
        all = String.split(text, "\n")

        %{"job_id" => job.id, "name" => job.name, "tail" => tail(all, lines)}
        |> partial(length(all) > lines, "last #{lines} of #{length(all)} lines")

      {:error, reason} ->
        %{"job_id" => job.id, "name" => job.name, "log_error" => inspect(reason)}
    end
  end

  @doc """
  The pods alive in this fleet, as the spawner lists them: id, role, project, ticket, phase, whether
  a task is running, the last error. A pod that did not answer in time is listed `unreachable`,
  never omitted.
  """
  @spec pods(map()) :: {:ok, map()} | {:error, term()}
  def pods(state) do
    with {:ok, _role} <- Gate.require_onboarder(state) do
      pods = pod_lister().([])
      {:ok, %{"count" => length(pods), "pods" => Enum.map(pods, &pod_row/1)}}
    end
  end

  defp pod_lister,
    do: Application.get_env(:lcars_fleet, :mcp_ops_pod_lister, &Fleet.Spawner.list_pods/1)

  defp pod_row(pod) do
    %{
      "pod_id" => pod[:pod_id],
      "role" => pod[:role],
      "repo" => pod[:repo],
      "phase" => if(pod[:phase], do: to_string(pod[:phase]))
    }
    |> Render.put_present("issue_id", pod[:issue_id])
    |> Render.put_present("has_active_task", pod[:has_active_task])
    |> Render.put_present("last_error", if(pod[:last_error], do: inspect(pod[:last_error])))
    |> Render.put_present("unreachable", if(pod[:unreachable], do: true))
  end

  @doc """
  The end of the fleet's durable log (warnings and errors, `:durable_log`), `lines` lines (default
  150, max 1500), only those containing `contains` (case aside) when given. The file is read from
  its end, a bounded window of it: a match older than the window is not seen, and the answer says
  the window was cut.
  """
  @spec fleet_log(map(), map()) :: {:ok, map()} | {:error, term()}
  def fleet_log(args, state) do
    with {:ok, _role} <- Gate.require_onboarder(state),
         {:ok, path} <- durable_log_path(),
         {:ok, {text, cut?}} <- read_end(path) do
      lines = bounded(Map.get(args, "lines"), @log_lines_default, @log_lines_max)

      matching =
        text
        |> String.split("\n", trim: true)
        |> drop_partial_first(cut?)
        |> filter_contains(Map.get(args, "contains"))

      {:ok,
       %{"path" => path, "lines" => tail(matching, lines)}
       |> partial(cut?, "only the last #{div(@log_window_bytes, 1_000_000)} MB of the file read")}
    end
  end

  defp durable_log_path do
    with opts when is_list(opts) <- Application.get_env(:lcars_fleet, :durable_log),
         path when is_binary(path) <- Keyword.get(opts, :path) do
      {:ok, path}
    else
      _ -> {:error, :durable_log_not_configured}
    end
  end

  defp read_end(path) do
    with {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, io} <- File.open(path, [:read, :binary]) do
      try do
        from = max(size - @log_window_bytes, 0)

        case :file.pread(io, from, size - from) do
          {:ok, data} -> {:ok, {data, from > 0}}
          :eof -> {:ok, {"", false}}
          {:error, _} = err -> err
        end
      after
        File.close(io)
      end
    else
      {:error, reason} -> {:error, {:durable_log_unreadable, path, reason}}
    end
  end

  # A window cut mid-file starts mid-line: that first fragment is no line.
  defp drop_partial_first([_fragment | rest], true), do: rest
  defp drop_partial_first(lines, _cut?), do: lines

  defp filter_contains(lines, needle) when needle in [nil, ""], do: lines

  defp filter_contains(lines, needle) do
    down = String.downcase(needle)
    Enum.filter(lines, &String.contains?(String.downcase(&1), down))
  end

  # -- gestures --------------------------------------------------------------------------------
  #
  # Each is what the human would do by hand in the forge, asked of starfleet by the human: named,
  # narrow, written under the system identity and TRACED — a line in the fleet's log, and for a
  # ticket a signed comment that says who asked and why. None rewrites history, deletes, merges or
  # publishes; none writes a protocol marker the runtime would re-read as its own.

  @doc """
  Reruns a finished CI run of a project: its failed jobs (`scope` `"failed"`, default) or all of
  them (`"all"`). `reason` is required and logged.
  """
  @spec ci_rerun(map(), map()) :: {:ok, map()} | {:error, term()}
  def ci_rerun(args, state) do
    with {:ok, role} <- Gate.require_onboarder(state),
         {:ok, repo} <- on_machine(args) do
      rerun_of(repo, args, "#{role} at the human's request")
    end
  end

  @doc """
  The gesture behind `ci_rerun/2`, for a `repo` the caller has already authorized — the operator's
  any project, or the architect's own (`Delegation.ProjectCi`). `actor` names who reran it in the
  trace. The run is rerun IN that repository: a `run_id` of another project answers the forge's
  not-found.
  """
  @spec rerun_of(String.t(), map(), String.t()) :: {:ok, map()} | {:error, term()}
  def rerun_of(repo, args, actor) do
    with {:ok, run_id} <- number(args, "run_id"),
         {:ok, reason} <- reason(args),
         {:ok, scope} <- rerun_scope(Map.get(args, "scope")),
         {:ok, forge} <- Gate.conforming_ops_forge(),
         {:ok, :rerun} <- forge.rerun_run(repo, run_id, scope, []) do
      # Warning, not info: the durable log keeps warnings, and a gesture's trace must outlive the
      # terminal it was asked in.
      Logger.warning("FleetOps: #{actor} reran run #{run_id} of #{repo} (#{scope}) — #{reason}")

      {:ok, %{"repo" => repo, "run_id" => run_id, "scope" => to_string(scope), "rerun" => true}}
    end
  end

  defp rerun_scope(nil), do: {:ok, :failed}
  defp rerun_scope("failed"), do: {:ok, :failed}
  defp rerun_scope("all"), do: {:ok, :all}
  defp rerun_scope(other), do: {:error, {:invalid_scope, other}}

  @doc """
  Lifts a lock the pilot holds on a ticket, at the human's request:

    * `"in-flight"` — `lcars-in-flight`, the dispatch lock: refused while a live pod works on the
      ticket (`{:error, {:pod_alive, pod_id}}`); lifted, the ticket is dispatched again at the next
      tick, without waiting for the reclaim budget;
    * `"awaits-arch"` — `lcars-awaits-arch` and `lcars-awaits-arch-redirect`: the ticket leaves its
      architect's hands and the pilot takes it back — what the escalation comment tells a human to
      do once the machine is fixed.

  `reason` is required: posted on the ticket, signed, and logged.
  """
  @spec release(map(), map()) :: {:ok, map()} | {:error, term()}
  def release(args, state) do
    with {:ok, role} <- Gate.require_onboarder(state),
         {:ok, repo} <- on_machine(args),
         {:ok, number} <- number(args, "number"),
         {:ok, reason} <- reason(args),
         {:ok, labels} <- lock_labels(Map.get(args, "lock")),
         {:ok, forge} <- Gate.conforming_ops_forge(),
         :ok <- no_live_pod(Map.get(args, "lock"), forge, repo, number),
         {:ok, removed} <- remove_all(forge, repo, number, labels) do
      trace(forge, repo, number, "verrou levé (`#{Enum.join(labels, "`, `")}`)", reason)

      Logger.warning(
        "FleetOps: #{role} lifted #{inspect(removed)} on #{repo}##{number} — #{reason}"
      )

      {:ok, %{"repo" => repo, "number" => number, "removed" => removed}}
    end
  end

  defp lock_labels("in-flight"), do: {:ok, [Fleet.Labels.in_flight()]}

  defp lock_labels("awaits-arch"),
    do: {:ok, [Fleet.Labels.awaits_arch_redirect(), Fleet.Labels.awaits_arch()]}

  defp lock_labels(other), do: {:error, {:invalid_lock, other, ["in-flight", "awaits-arch"]}}

  # The dispatch lock is a live pod's while one works on the ticket: lifting it would dispatch a
  # second one beside it. A pull request's lock is held by the pods of its PARENT issue (a judge on
  # `lcars/issue-<n>-<role>` carries `issue-<n>`): both ids are checked. A PR that cannot be read is
  # refused rather than guessed.
  defp no_live_pod("in-flight", forge, repo, number) do
    with {:ok, ids} <- ticket_issue_ids(forge, repo, number) do
      case Enum.find(pod_lister().([]), &(same_repo?(&1[:repo], repo) and &1[:issue_id] in ids)) do
        nil -> :ok
        pod -> {:error, {:pod_alive, pod[:pod_id]}}
      end
    end
  end

  # The architect's wait is an arbitration while its arbiter — the project's architect, or the
  # org's lead for a mandate — holds the work item of it: lifting the label then would dispatch the
  # ticket under an arbitration still being made. The work-item ids are the ones the pilot stamps
  # (`Fleet.Pilot.ArchWake`, above this layer).
  defp no_live_pod("awaits-arch", _forge, repo, number) do
    ids = ["issue-#{number}", "mandate-#{Fleet.Layout.project_name(repo)}-#{number}"]

    case Enum.find(arbiter_pods(repo), &holds?(&1, ids)) do
      nil -> :ok
      pod -> {:error, {:arbitration_pending, pod}}
    end
  end

  defp no_live_pod(_lock, _forge, _repo, _number), do: :ok

  defp arbiter_pods(repo) do
    lead =
      case Fleet.Project.Org.lead_pod_id() do
        {:ok, pod} -> [pod]
        {:error, _} -> []
      end

    [Fleet.Project.Architect.pod_id_for(repo) | lead]
  end

  defp holds?(pod, ids) do
    {:ok, queue} = Gate.conforming(OpsQueue, OpsQueue.resolved())

    with {:ok, status} when status in [:pending, :assigned] <- queue.pod_status(pod),
         {:ok, id} when is_binary(id) <- queue.pod_active_issue_id(pod) do
      id in ids
    else
      _ -> false
    end
  end

  # The step issue id the pilot stamps on a ticket's pod (`Fleet.Pilot.IssueId`, above this layer).
  defp ticket_issue_ids(forge, repo, number) do
    own = "issue-#{number}"

    case forge.get_pull(repo, number, []) do
      {:ok, pr} -> {:ok, [own | parent_issue_id(Payload.head_ref(pr))]}
      {:error, {:http, 404, _}} -> {:ok, [own]}
      {:error, reason} -> {:error, {:ticket_unreadable, number, inspect(reason)}}
    end
  end

  defp parent_issue_id(head) when is_binary(head) do
    case Fleet.Forge.Protocol.parse_feature_branch(head) do
      {:ok, {parent, _role}} -> ["issue-#{parent}"]
      :error -> []
    end
  end

  defp parent_issue_id(_head), do: []

  defp same_repo?(a, b) when is_binary(a) and is_binary(b),
    do: String.downcase(a) == String.downcase(b)

  defp same_repo?(_a, _b), do: false

  defp remove_all(forge, repo, number, labels) do
    Enum.reduce_while(labels, {:ok, []}, fn label, {:ok, acc} ->
      case forge.remove_label(repo, number, label, []) do
        {:ok, :removed} -> {:cont, {:ok, acc ++ [label]}}
        {:ok, :already_absent} -> {:cont, {:ok, acc}}
        {:error, reason} -> {:halt, {:error, {:label_not_removed, label, reason, acc}}}
      end
    end)
  end

  @doc """
  Posts the human's words on a ticket of any project, signed « **Starfleet** — à la demande de
  l'humain ». A body carrying a protocol marker (`[step_run:…]`, `[merge:…]`, `<!-- …`) is
  refused: written under the system identity, the runtime would read it as its own.
  """
  @spec comment(map(), map()) :: {:ok, map()} | {:error, term()}
  def comment(args, state) do
    with {:ok, role} <- Gate.require_onboarder(state),
         {:ok, repo} <- on_machine(args),
         {:ok, number} <- number(args, "number"),
         {:ok, body} <- body(args),
         :ok <- no_marker(body),
         {:ok, forge} <- Gate.conforming_ops_forge(),
         {:ok, _} <- forge.post_comment(repo, number, signed(body), []) do
      Logger.warning("FleetOps: #{role} commented on #{repo}##{number} at the human's request")
      {:ok, %{"repo" => repo, "number" => number, "posted" => true}}
    end
  end

  @doc false
  @spec no_marker(String.t()) :: :ok | {:error, term()}
  def no_marker(body) do
    case Fleet.Forge.Protocol.marker_in(body) do
      nil -> :ok
      found -> {:error, {:protocol_marker_in_body, found}}
    end
  end

  defp signed(body), do: "**Starfleet** — à la demande de l'humain\n\n" <> body

  # The trace of a gesture on its ticket: best effort — the gesture is done, its log line says so.
  defp trace(forge, repo, number, what, reason) do
    case forge.post_comment(repo, number, signed("#{what} : #{reason}"), []) do
      {:ok, _} ->
        :ok

      {:error, why} ->
        Logger.warning(
          "FleetOps: #{repo}##{number} #{what} — its trace comment failed (#{inspect(why)})"
        )
    end
  end

  @doc """
  A read copy of `ref` (branch or tag) of a project's upstream in its workshop face, under
  `ref/<ref>/` (`Fleet.Project.UpstreamSnapshot`): no history, nothing pushed, no CI.
  """
  @spec upstream_snapshot(map(), map()) :: {:ok, map()} | {:error, term()}
  def upstream_snapshot(args, state) do
    with {:ok, role} <- Gate.require_onboarder(state),
         {:ok, repo} <- on_machine(args),
         {:ok, ref} <- present(args, "ref"),
         {:ok, taken} <- snapshotter().(repo, ref) do
      Logger.warning("FleetOps: #{role} took #{ref} of #{repo}'s upstream into its workshop face")

      {:ok,
       %{
         "repo" => repo,
         "ref" => taken.ref,
         "commit" => taken.commit,
         "path" => taken.path,
         "files" => taken.files,
         "quarantined" => taken.quarantined,
         "links_removed" => taken.links_removed,
         "replaced" => taken.replaced
       }}
    end
  end

  defp snapshotter,
    do:
      Application.get_env(
        :lcars_fleet,
        :mcp_ops_snapshotter,
        &Fleet.Project.UpstreamSnapshot.take/2
      )

  defp reason(args) do
    case present(args, "reason") do
      {:ok, r} -> {:ok, r}
      {:error, _} -> {:error, {:reason_required, "say why, in one sentence: it is the trace"}}
    end
  end

  defp body(args), do: present(args, "body")

  defp present(args, key) do
    case Map.get(args, key) do
      s when is_binary(s) ->
        if String.trim(s) == "", do: {:error, {:missing, key}}, else: {:ok, String.trim(s)}

      _ ->
        {:error, {:missing, key}}
    end
  end

  # -- shared ----------------------------------------------------------------------------------

  # The target is a project of this machine: its code face exists.
  @doc false
  @spec on_machine(map()) :: {:ok, String.t()} | {:error, term()}
  def on_machine(%{"repo" => repo}) when is_binary(repo) do
    with :ok <- repo_ref(repo),
         :ok <-
           Fleet.Project.Onboard.require_on_machine(
             repo,
             Path.join(code_root(), Fleet.Layout.project_name(repo))
           ) do
      {:ok, repo}
    end
  end

  def on_machine(_args), do: {:error, {:invalid_arguments, "repo (owner/name) required"}}

  defp repo_ref(repo) do
    case String.split(repo, "/") do
      [owner, name] when owner != "" and name != "" ->
        if String.match?(repo, ~r/\s/) or String.contains?(repo, ".."),
          do: {:error, {:invalid_repo, repo}},
          else: :ok

      _ ->
        {:error, {:invalid_repo, repo}}
    end
  end

  defp code_root,
    do: Application.get_env(:lcars_fleet, :mcp_ops_code_root, Fleet.Layout.code_root())

  @doc false
  @spec number(map(), String.t()) :: {:ok, pos_integer()} | {:error, term()}
  def number(args, key) do
    case Map.get(args, key) do
      n when is_integer(n) and n > 0 -> {:ok, n}
      other -> {:error, {:invalid_number, key, inspect(other)}}
    end
  end

  defp bounded(n, _default, max) when is_integer(n) and n > 0, do: min(n, max)
  defp bounded(_n, default, _max), do: default

  defp tail(lines, n), do: lines |> Enum.take(-n) |> Enum.join("\n")

  defp partial(map, true, why), do: Map.merge(map, %{"partial" => true, "partial_why" => why})
  defp partial(map, _false, _why), do: map
end
