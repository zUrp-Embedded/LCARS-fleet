defmodule Fleet.Forge.Client.Actions do
  @moduledoc """
  Dispatches workflows on an existing ref and reads runs/jobs under /actions.
  The Gitea 1.26.1 API measured for this integration provides return_run_details=true to
  identify a dispatch immediately, head_sha filtering on runs, and logs by job (no run-log
  endpoint in that instance's schema). Keep these details when changing the transport.

  Probe workflow/context names must stay outside the configured required-check pattern CI / *.
  This module does not enforce naming or branch protection; workflow_dispatch alone is not
  established as suppressing commit statuses. A renamed probe can become a required check.
  """

  import Fleet.Forge.Client.Transport,
    only: [resolve_config: 1, http_get: 2, http_post: 3, http_delete: 2]

  import Fleet.Forge.Client.UrlSafe, only: [encode_repo: 1, encode_seg: 1]

  require Logger

  @typedoc """
  Trackable run id. Ignore run_url/html_url: their forge-internal host may be unusable by a
  browser. Callers construct links from the base URL appropriate to their destination.
  """
  @type run_ref :: %{run_id: pos_integer()}

  @doc """
  Dispatches a workflow filename (e.g. probe-test-relevance.yml) on ref, requesting run details
  to avoid guessing among concurrent runs on the same head. Inputs require binary values;
  invalid values return input_not_a_string before config/HTTP. Keys and ref syntax are not checked.
  A positive integer workflow_run_id returns {:ok, %{run_id: id}}. Other 2xx bodies, including
  empty 204, log and return dispatch_untrackable. A dispatch may already have occurred: this
  error neither proves a runner started nor makes a retry safe from duplicate dispatch.
  """
  @spec dispatch_workflow(
          String.t(),
          String.t(),
          String.t(),
          %{optional(String.t()) => String.t()},
          keyword()
        ) ::
          {:ok, run_ref()} | {:error, term()}
  def dispatch_workflow(repo, workflow_file, ref, inputs \\ %{}, opts \\ [])
      when is_binary(repo) and is_binary(workflow_file) and is_binary(ref) and is_map(inputs) do
    with :ok <- validate_inputs(inputs),
         {:ok, config} <- resolve_config(opts) do
      path =
        "/repos/#{encode_repo(repo)}/actions/workflows/#{encode_seg(workflow_file)}" <>
          "/dispatches?return_run_details=true"

      case http_post(config, path, %{"ref" => ref, "inputs" => inputs}) do
        # `run_url` et `html_url` sont dans la reponse et ne sont PAS lus — cf. `t:run_ref/0`.
        {:ok, %{"workflow_run_id" => id}} when is_integer(id) and id > 0 ->
          {:ok, %{run_id: id}}

        # HTTP success without an id is untrackable. The historical log overstates runner activity;
        # no job state is read here, and the side effect may be queued or otherwise uncertain.
        {:ok, body} ->
          Logger.error(
            "ForgeActions: #{repo} dispatched #{workflow_file} on #{ref} but the forge returned NO " <>
              "run details (#{inspect(body)}) — a runner is working and nothing can read its result. " <>
              "`return_run_details=true` was sent; an instance older than 1.26.1 or a proxy stripping " <>
              "the query would explain it."
          )

          {:error, {:dispatch_untrackable, workflow_file}}

        {:error, _} = err ->
          err
      end
    end
  end

  @doc """
  Reads a raw run response without shape validation. Consumers must distinguish lifecycle
  status from conclusion: absent conclusion alone does not distinguish unfinished from failed.
  """
  @spec run(String.t(), pos_integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(repo, run_id, opts \\ []) when is_binary(repo) and is_integer(run_id) do
    with {:ok, config} <- resolve_config(opts) do
      http_get(config, "/repos/#{encode_repo(repo)}/actions/runs/#{run_id}")
    end
  end

  @doc """
  Reads one server-ordered page filtered by head_sha plus caller filters, without pagination
  or local filtering. Expects workflow_runs as a list; total_count is optional and only warns
  when greater than the page length. The returned list does not carry a completeness flag.
  event: workflow_dispatch excludes push-triggered runs but also includes manual dispatches.
  """
  @spec runs_for_sha(String.t(), String.t(), keyword(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def runs_for_sha(repo, head_sha, filters \\ [], opts \\ [])
      when is_binary(repo) and is_binary(head_sha) and is_list(filters) do
    with {:ok, config} <- resolve_config(opts) do
      query =
        [
          {"head_sha", head_sha}
          | Enum.map(filters, fn {k, v} -> {to_string(k), to_string(v)} end)
        ]
        |> URI.encode_query()

      # Keep unexpected envelope shape distinct from a successful empty list.
      case http_get(config, "/repos/#{encode_repo(repo)}/actions/runs?#{query}") do
        {:ok, %{"workflow_runs" => runs} = body} when is_list(runs) ->
          warn_if_truncated(repo, head_sha, body, runs)
          {:ok, runs}

        {:ok, other} ->
          {:error, {:unexpected_runs_shape, other}}

        {:error, _} = err ->
          err
      end
    end
  end

  @doc """
  Cherche un run workflow_dispatch dont path contient probe- sur la page retournée pour cette tête.
  Ne vérifie ni exécution, ni résultat, ni acteur : le compte du rail ne distingue pas les juges.
  false peut manquer une sonde hors page ; une erreur de lecture reste une erreur.
  Usage prévu : annotation du verdict, sans faire de la sonde une condition d'avancement.
  """
  @spec probed?(String.t(), String.t(), keyword()) :: {:ok, boolean()} | {:error, term()}
  def probed?(repo, head_sha, opts \\ []) when is_binary(repo) and is_binary(head_sha) do
    case runs_for_sha(repo, head_sha, [event: "workflow_dispatch"], opts) do
      {:ok, runs} -> {:ok, Enum.any?(runs, &probe_run?/1)}
      {:error, _} = err -> err
    end
  end

  # Substring heuristic, not a filename-prefix check or proof that a judge initiated the run.
  defp probe_run?(%{"path" => path}) when is_binary(path), do: String.contains?(path, "probe-")
  defp probe_run?(_), do: false

  @doc """
  Reads one jobs page then each job's logs sequentially, concatenating named sections.
  Returned per-job errors become unreadable sections; missing ids get their own section.
  Exceptions/malformed job fields can still raise. No jobs returns {:ok, ""} without diagnosing
  the runner. Job pagination and total_count are not checked, so the log may be partial.

  `strict_job_logs: true` in `opts`: a job whose log got NO answer (`{:transport, _}`: a timeout, a
  refused or closed connection) fails the whole read with that error instead of becoming an
  unreadable section — a caller that reads a verdict in the log (`run_probe`) retries the read
  rather than judge a log with a hole in it. Any other per-job error stays a section.
  """
  @spec run_logs(String.t(), pos_integer(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def run_logs(repo, run_id, opts \\ []) when is_binary(repo) and is_integer(run_id) do
    strict? = Keyword.get(opts, :strict_job_logs, false)

    with {:ok, config} <- resolve_config(opts),
         {:ok, jobs} <- run_jobs(config, repo, run_id) do
      job_sections(config, repo, jobs, strict?)
    end
  end

  defp job_sections(config, repo, jobs, strict?) do
    read =
      Enum.reduce_while(jobs, [], fn job, acc ->
        case job_section(config, repo, job, strict?) do
          {:error, _} = err -> {:halt, err}
          section -> {:cont, [section | acc]}
        end
      end)

    case read do
      {:error, _} = err -> err
      sections -> {:ok, sections |> Enum.reverse() |> Enum.join("\n")}
    end
  end

  # Warning only: a caller can still mistake a run beyond the page for an absent run.
  defp warn_if_truncated(repo, head_sha, body, runs) do
    total = Map.get(body, "total_count")

    if is_integer(total) and total > length(runs) do
      Logger.warning(
        "ForgeActions: #{repo} head #{String.slice(head_sha, 0, 8)} — #{length(runs)} run(s) read " <>
          "of #{total} announced. The answer is built on a PARTIAL page; a run beyond it is " <>
          "indistinguishable from an absent one."
      )
    end

    :ok
  end

  @doc """
  Returns the raw jobs list from one response. Consumers inspect status, requested labels
  and runner identity to diagnose waiting work; field shapes and completeness are not validated.
  """
  @spec jobs(String.t(), pos_integer(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def jobs(repo, run_id, opts \\ []) when is_binary(repo) and is_integer(run_id) do
    with {:ok, config} <- resolve_config(opts), do: run_jobs(config, repo, run_id)
  end

  defp run_jobs(config, repo, run_id) do
    # Meme enveloppe declaree (`ActionWorkflowJobsResponse`), meme refus d'un repli complaisant.
    case http_get(config, "/repos/#{encode_repo(repo)}/actions/runs/#{run_id}/jobs") do
      {:ok, %{"jobs" => jobs}} when is_list(jobs) -> {:ok, jobs}
      {:ok, other} -> {:error, {:unexpected_jobs_shape, other}}
      {:error, _} = err -> err
    end
  end

  defp job_section(config, repo, job, strict?) do
    id = Map.get(job, "id")
    name = Map.get(job, "name", "job")

    body =
      case id && http_get(config, "/repos/#{encode_repo(repo)}/actions/jobs/#{id}/logs") do
        {:ok, text} when is_binary(text) -> text
        {:ok, other} -> inspect(other)
        {:error, {:transport, _}} = err when strict? -> err
        {:error, reason} -> "<< logs unreadable: #{inspect(reason)} >>"
        nil -> "<< job carries no id >>"
      end

    case body do
      {:error, _} = err -> err
      text -> "===== job #{name} (#{id}) =====\n" <> text
    end
  end

  @doc "Returns one job's log text (`GET …/actions/jobs/{job}/logs`)."
  @spec job_logs(String.t(), pos_integer(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def job_logs(repo, job_id, opts \\ []) when is_binary(repo) and is_integer(job_id) do
    with {:ok, config} <- resolve_config(opts) do
      case http_get(config, "/repos/#{encode_repo(repo)}/actions/jobs/#{job_id}/logs") do
        {:ok, text} when is_binary(text) -> {:ok, text}
        {:ok, other} -> {:ok, inspect(other)}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Lists the artifacts one run uploaded (`id`, `name`), from `GET …/actions/runs/{run}/artifacts`
  (measured on Gitea 1.26.1, bench 2004). An unexpected body is an error, not an empty list.
  """
  @spec run_artifacts(String.t(), pos_integer(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def run_artifacts(repo, run_id, opts \\ []) when is_binary(repo) and is_integer(run_id) do
    with {:ok, config} <- resolve_config(opts) do
      case http_get(config, "/repos/#{encode_repo(repo)}/actions/runs/#{run_id}/artifacts") do
        {:ok, %{"artifacts" => artifacts}} when is_list(artifacts) -> {:ok, artifacts}
        {:ok, other} -> {:error, {:unexpected_artifacts_shape, other}}
        {:error, _} = err -> err
      end
    end
  end

  @doc "Deletes one artifact → `{:ok, :deleted}`, `{:ok, :absent}` on 404; other errors propagate."
  @spec delete_artifact(String.t(), pos_integer(), keyword()) ::
          {:ok, :deleted | :absent} | {:error, term()}
  def delete_artifact(repo, artifact_id, opts \\ [])
      when is_binary(repo) and is_integer(artifact_id) do
    with {:ok, config} <- resolve_config(opts) do
      case http_delete(config, "/repos/#{encode_repo(repo)}/actions/artifacts/#{artifact_id}") do
        {:ok, _} -> {:ok, :deleted}
        {:error, {:http, 404, _}} -> {:ok, :absent}
        {:error, _} = err -> err
      end
    end
  end

  # The run filters the forge reads on `GET …/actions/runs` (Gitea 1.26.1 schema); any other key is
  # dropped rather than sent — a filter the forge ignores would read as a filtered answer.
  # A guard, never `in` an expression: cover under OTP 27 crashes on the latter (mix.exs).
  defp run_filter?(k) when k in [:status, :branch, :event, :head_sha, :actor], do: true
  defp run_filter?(_k), do: false

  defp given?(v) when v in [nil, ""], do: false
  defp given?(_v), do: true

  @typedoc """
  A run as the fleet operator reads it, projected HERE where the forge's shape is known (fields of
  `test/fixtures/forge/action_run.json`): a finished run is `status: "completed"` with its outcome
  in `conclusion`.
  """
  @type run_summary :: %{
          id: integer() | nil,
          workflow: String.t() | nil,
          event: String.t() | nil,
          status: String.t() | nil,
          conclusion: String.t() | nil,
          branch: String.t() | nil,
          head_sha: String.t() | nil,
          started_at: String.t() | nil,
          completed_at: String.t() | nil
        }

  @typedoc "A job of a run (`id`, `name`, `status`, `conclusion` — measured on Gitea 1.26.1)."
  @type job_summary :: %{
          id: integer() | nil,
          name: String.t() | nil,
          status: String.t() | nil,
          conclusion: String.t() | nil
        }

  @doc """
  Lists one page of a repository's runs, newest first, filtered server-side by the `filters` the
  forge knows (`status`, `branch`, `event`, `head_sha`, `actor`; others are dropped), at most
  `limit` (1..50, default 20), each as a `t:run_summary/0`. `total_count` is returned beside the
  runs: a page shorter than it is partial, and says so.
  """
  @spec list_runs(String.t(), keyword(), keyword()) ::
          {:ok, %{runs: [run_summary()], total: non_neg_integer() | nil}} | {:error, term()}
  def list_runs(repo, filters \\ [], opts \\ []) when is_binary(repo) and is_list(filters) do
    limit = filters |> Keyword.get(:limit, 20) |> min(50) |> max(1)

    query =
      filters
      |> Enum.filter(fn {k, v} -> run_filter?(k) and given?(v) end)
      |> Enum.map(fn {k, v} -> {to_string(k), to_string(v)} end)
      |> Kernel.++([{"limit", Integer.to_string(limit)}, {"page", "1"}])
      |> URI.encode_query()

    with {:ok, config} <- resolve_config(opts) do
      case http_get(config, "/repos/#{encode_repo(repo)}/actions/runs?#{query}") do
        {:ok, %{"workflow_runs" => runs} = body} when is_list(runs) ->
          total = Map.get(body, "total_count")

          {:ok, %{runs: Enum.map(runs, &run_summary/1), total: if(is_integer(total), do: total)}}

        {:ok, other} ->
          {:error, {:unexpected_runs_shape, other}}

        {:error, _} = err ->
          err
      end
    end
  end

  @doc """
  Lists one page of an organisation's Actions jobs, every repository of the org together —
  `GET /orgs/{org}/actions/jobs` (Gitea 1.26.1). `status` is the only filter sent, in the forge's
  vocabulary (`queued`, `in_progress`, `completed`, `success`, `failure`…; an unknown one is a 400,
  returned as it is); `limit` is bounded to 1..50, `page` starts at 1. Jobs come back as the forge
  sends them (`status`, `started_at`, `runner_id`, `labels`…; a job not started yet reads
  `started_at: "1970-01-01T00:00:00Z"`), with `total_count` beside them: the forge orders them by
  nothing it promises, so a caller looking for the newest reads the last page as well as the first.

  An org owner reads it with the system account's scopes (`write:organization`); the forge-wide
  `/admin/actions/jobs` asks for `read:admin`, which that account has not — measured by
  `.gitea/probes/runner-activity/probe.sh` on the deployment's image.
  """
  @spec org_jobs(String.t(), keyword(), keyword()) ::
          {:ok, %{jobs: [map()], total: non_neg_integer() | nil}} | {:error, term()}
  def org_jobs(org, filters \\ [], opts \\ []) when is_binary(org) and is_list(filters) do
    limit = filters |> Keyword.get(:limit, 20) |> min(50) |> max(1)
    page = filters |> Keyword.get(:page, 1) |> max(1)

    query =
      filters
      |> Keyword.take([:status])
      |> Enum.filter(fn {_k, v} -> given?(v) end)
      |> Enum.map(fn {k, v} -> {to_string(k), to_string(v)} end)
      |> Kernel.++([{"limit", Integer.to_string(limit)}, {"page", Integer.to_string(page)}])
      |> URI.encode_query()

    with {:ok, config} <- resolve_config(opts) do
      case http_get(config, "/orgs/#{encode_seg(org)}/actions/jobs?#{query}") do
        {:ok, %{"jobs" => jobs} = body} when is_list(jobs) ->
          total = Map.get(body, "total_count")
          {:ok, %{jobs: jobs, total: if(is_integer(total), do: total)}}

        {:ok, other} ->
          {:error, {:unexpected_jobs_shape, other}}

        {:error, _} = err ->
          err
      end
    end
  end

  defp run_summary(run) when is_map(run) do
    %{
      id: run["id"],
      workflow: run["path"],
      event: run["event"],
      status: run["status"],
      conclusion: run["conclusion"],
      branch: run["head_branch"],
      head_sha: run["head_sha"],
      started_at: run["started_at"],
      completed_at: run["completed_at"]
    }
  end

  @doc "The jobs of one run, each as a `t:job_summary/0`."
  @spec job_summaries(String.t(), pos_integer(), keyword()) ::
          {:ok, [job_summary()]} | {:error, term()}
  def job_summaries(repo, run_id, opts \\ []) when is_binary(repo) and is_integer(run_id) do
    with {:ok, jobs} <- jobs(repo, run_id, opts) do
      {:ok,
       Enum.map(jobs, fn job ->
         %{
           id: job["id"],
           name: job["name"],
           status: job["status"],
           conclusion: job["conclusion"]
         }
       end)}
    end
  end

  @doc """
  Reruns a finished run: every job (`:all`) or only its failed ones (`:failed`) —
  `POST …/actions/runs/{run}/rerun` and `…/rerun-failed-jobs`, in the Gitea 1.26.1 schema. A run
  still in flight is refused by the forge, and the refusal is returned as it is.
  """
  @spec rerun(String.t(), pos_integer(), :all | :failed, keyword()) ::
          {:ok, :rerun} | {:error, term()}
  def rerun(repo, run_id, scope, opts \\ [])
      when is_binary(repo) and is_integer(run_id) and scope in [:all, :failed] do
    path =
      "/repos/#{encode_repo(repo)}/actions/runs/#{run_id}/" <>
        if(scope == :all, do: "rerun", else: "rerun-failed-jobs")

    with {:ok, config} <- resolve_config(opts),
         {:ok, _body} <- http_post(config, path, %{}) do
      {:ok, :rerun}
    end
  end

  defp validate_inputs(inputs) do
    Enum.find_value(inputs, :ok, fn
      {_k, v} when is_binary(v) -> nil
      {k, v} -> {:error, {:input_not_a_string, k, v}}
    end)
  end
end
