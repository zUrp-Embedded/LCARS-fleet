defmodule Fleet.Pilot.StepDispatcher.ReviewLifecycle.Remediation.CiInfra do
  @moduledoc """
  Recognises a pre-jury CI red caused by external infrastructure, and paces its re-runs.

  A red is infrastructure when the END of the log of one failed job of a failed `pull_request` run
  of the head carries one of `signatures/0` — the six failures measured in production (cyclops,
  basilisk, als-app, 2026-09 → 2026-11: a Debian mirror mid-sync, `Hash Sum mismatch`, a Launchpad
  PPA answering 503, the forge's artifact service, the network, the runner's apt cache answering
  500). Nothing else classifies: no heuristic, no per-project list. Only the last
  `log_tail_bytes/0` bytes of each log are compared: the failing step ends a failed job, followed
  by the runner's post steps, which stay well below that size.

  Such a red is not producer work. It is re-run LATER, in two steps, then handed to the architect
  (`Remediation.ci_red_rework/4`):

    * `[ci-infra:pr-N:sha8]` — first sighting on this head: nothing is re-run yet, the marker's
      own forge timestamp starts the clock;
    * `[ci-infra-rerun-1:pr-N:sha8]` — at least `first_rerun_after_sec/0` after the first
      sighting;
    * `[ci-infra-rerun-2:pr-N:sha8]` — red again, at least `second_rerun_after_sec/0` after the
      first re-run;
    * both re-runs spent and still infrastructure: architect, `:ci_red_infra`.

  Every delay is measured on the `created_at` the forge stamped on the markers, never on the
  pilot's memory: the pilot restarts, the fleet stops for hours, and a delay only has to be
  reached, not exact. `stage/4` reads the progression from the thread on every call.

  The classification is a shortcut, never a condition: a read that fails or answers an unexpected
  shape (jobs, logs, a marker's timestamp) returns `{:ordinary, why}`, and the red takes the
  ordinary path. Known forge limit: a re-run job whose log the forge does not serve reads as
  ordinary, and the red goes back to the immediate re-run then to the producer.
  """

  alias Fleet.Forge.Payload
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Ctx

  # The failures measured in production, each in the exact casing its tool prints.
  @signatures [
    # Debian/Ubuntu mirror rsync in progress (cyclops #310, security mirror).
    "Mirror sync in progress",
    # apt reading an index the mirror is replacing (basilisk #689).
    "Hash Sum mismatch",
    # A Launchpad PPA, or any HTTP service, down.
    "503 Service Unavailable",
    # The forge's artifact service refusing an `upload-artifact`.
    "Failed to CreateArtifact",
    # Go's network timeout (the runner, a registry pull).
    "context deadline exceeded",
    # The runner's apt cache answering 500 to every fetch (als-app #167, 2026-11-10: `W: Failed
    # to fetch …/InRelease  500  Remote or cache error [IP: 198.18.0.1 3142]`, then `E: Unable to
    # locate package libgl1`). The cache's own reason, not the missing package it causes: a
    # package name wrong on its own is the producer's.
    "Remote or cache error"
  ]

  @log_tail_bytes 64 * 1024

  # Decided by the architect (ticket #40): 15 min, then 1 h, then the architect.
  @first_rerun_after_sec 15 * 60
  @second_rerun_after_sec 60 * 60

  @doc "The infrastructure signatures — the only place they are defined."
  @spec signatures() :: [String.t()]
  def signatures, do: @signatures

  @doc "How many bytes from the end of a job's log are compared with the signatures."
  @spec log_tail_bytes() :: pos_integer()
  def log_tail_bytes, do: @log_tail_bytes

  @doc "Minimum delay between the first sighting of an infrastructure red and its first re-run."
  @spec first_rerun_after_sec() :: pos_integer()
  def first_rerun_after_sec, do: @first_rerun_after_sec

  @doc "Minimum delay between the first re-run and the second one."
  @spec second_rerun_after_sec() :: pos_integer()
  def second_rerun_after_sec, do: @second_rerun_after_sec

  @doc "The first signature found in the end of `log`, or nil."
  @spec match(String.t()) :: String.t() | nil
  def match(log) when is_binary(log) do
    skip = max(byte_size(log) - @log_tail_bytes, 0)
    tail = binary_part(log, skip, byte_size(log) - skip)
    Enum.find(@signatures, &String.contains?(tail, &1))
  end

  @doc """
  Reads the failed jobs of the given failed `pull_request` runs and their logs, stopping at the
  first signature. `{:infra, signature, job_name}`, or `{:ordinary, why}` — no signature, or a
  read that failed before one was found.
  """
  @spec classify([pos_integer()], Ctx.t()) ::
          {:infra, String.t(), String.t()} | {:ordinary, term()}
  def classify(run_ids, %Ctx{} = ctx) when is_list(run_ids) do
    jobs_fun = Keyword.get(ctx.opts, :run_jobs_fun, &default_run_jobs/3)
    logs_fun = Keyword.get(ctx.opts, :job_logs_fun, &default_job_logs/3)

    Enum.reduce_while(run_ids, {:ordinary, :no_signature}, fn run_id, acc ->
      case scan_run(run_id, jobs_fun, logs_fun, ctx) do
        :none -> {:cont, acc}
        found_or_error -> {:halt, found_or_error}
      end
    end)
  end

  defp scan_run(run_id, jobs_fun, logs_fun, %Ctx{} = ctx) do
    case jobs_fun.(ctx.repo, run_id, ctx.forge_opts) do
      {:ok, jobs} when is_list(jobs) -> scan_jobs(jobs, logs_fun, ctx)
      {:error, why} -> {:ordinary, {:jobs_unreadable, run_id, why}}
      other -> {:ordinary, {:unexpected_jobs, run_id, other}}
    end
  end

  defp scan_jobs(jobs, logs_fun, %Ctx{} = ctx) do
    jobs
    |> Enum.filter(&(is_map(&1) and Map.get(&1, "conclusion") == "failure"))
    |> Enum.reduce_while(:none, fn job, :none -> scan_job(job, logs_fun, ctx) end)
  end

  defp scan_job(job, logs_fun, %Ctx{} = ctx) do
    with {:ok, log} <- read_log(job, logs_fun, ctx),
         signature when is_binary(signature) <- match(log) do
      {:halt, {:infra, signature, Map.get(job, "name", "job")}}
    else
      nil -> {:cont, :none}
      {:error, why} -> {:halt, {:ordinary, why}}
    end
  end

  defp read_log(%{"id" => id}, logs_fun, %Ctx{} = ctx) when is_integer(id) do
    case logs_fun.(ctx.repo, id, ctx.forge_opts) do
      {:ok, log} when is_binary(log) -> {:ok, log}
      {:error, why} -> {:error, {:log_unreadable, id, why}}
      other -> {:error, {:unexpected_log, id, other}}
    end
  end

  defp read_log(job, _logs_fun, _ctx), do: {:error, {:job_without_id, job}}

  @doc "The marker of the first sighting of an infrastructure red on this head."
  @spec seen_marker(integer(), String.t()) :: String.t()
  def seen_marker(pr_number, sha8), do: "[ci-infra:pr-#{pr_number}:#{sha8}]"

  @doc "The marker of the `n`-th paced re-run of this head (1 or 2)."
  @spec rerun_marker(integer(), String.t(), 1 | 2) :: String.t()
  def rerun_marker(pr_number, sha8, n), do: "[ci-infra-rerun-#{n}:pr-#{pr_number}:#{sha8}]"

  @doc """
  Where this head's infrastructure red stands, read from the PR's comments and `now`:

    * `:first_sighting` — no marker yet;
    * `{:wait, step}` — the delay before re-run `step` is not reached;
    * `{:rerun, step}` — re-run `step` is due;
    * `:exhausted` — both re-runs are spent;
    * `{:ordinary, why}` — a marker is there but its forge timestamp cannot be read.
  """
  @spec stage([map()], integer(), String.t(), DateTime.t()) ::
          :first_sighting
          | {:wait, 1 | 2}
          | {:rerun, 1 | 2}
          | :exhausted
          | {:ordinary, term()}
  def stage(comments, pr_number, sha8, %DateTime{} = now) do
    find = fn marker ->
      Enum.find(comments, &String.contains?(Map.get(&1, "body") || "", marker))
    end

    cond do
      find.(rerun_marker(pr_number, sha8, 2)) ->
        :exhausted

      first = find.(rerun_marker(pr_number, sha8, 1)) ->
        due(first, 2, @second_rerun_after_sec, now)

      seen = find.(seen_marker(pr_number, sha8)) ->
        due(seen, 1, @first_rerun_after_sec, now)

      true ->
        :first_sighting
    end
  end

  defp due(comment, step, delay_sec, now) do
    with at when is_binary(at) <- Payload.created_at(comment) || {:error, :no_created_at},
         {:ok, dt, _} <- DateTime.from_iso8601(at) do
      if DateTime.diff(now, dt, :second) >= delay_sec, do: {:rerun, step}, else: {:wait, step}
    else
      {:error, why} -> {:ordinary, {:marker_clock_unreadable, why}}
    end
  end

  # Same runtime seam as CiGate and Remediation: Actions is not a compile-time export of the
  # pilot.
  defp forge_actions,
    do: Application.get_env(:lcars_fleet, :forge_actions, Fleet.Forge.Client.Actions)

  defp default_run_jobs(repo, run_id, opts), do: forge_actions().jobs(repo, run_id, opts)
  defp default_job_logs(repo, job_id, opts), do: forge_actions().job_logs(repo, job_id, opts)
end
