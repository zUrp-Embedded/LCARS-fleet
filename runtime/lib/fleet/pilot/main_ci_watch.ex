defmodule Fleet.Pilot.MainCiWatch do
  @moduledoc """
  Reads, on a regular tick, the last finished run of `ci.yml` on each project's `main`, and tells
  the project's architect when it is red: one line in its `fleet.feed` and an « info » wake
  (`"info : " <> line`, the channel `ArchFeed` uses — never a mandate, so no arbitration queue is
  consumed). The line names the run (`run_id`, the id `project_ci_log` takes), the short commit
  and the failed jobs. A run is told once; a green run after a told red adds one line, « `main`
  revenu au vert », without a wake. Nothing is decided on a red: no ticket, no rerun, no block.

  A run is known by its id, and the forge's ids grow: a finished `ci.yml` run on `main` older
  than the newest one already read for the project is never news — neither a red to tell nor a
  green that clears one. That is what a rerun needs: the rerun run keeps its id and goes back to
  queued or in flight, so the first finished run of the list becomes an older one, already
  overtaken; it is passed over, and the told red stays told. When the rerun finishes, it is read
  like any run under the same id rule: green, one « revenu au vert » line; red again, nothing,
  since a run is told once and this one already was. Only a `ci.yml` run on `main` raises that
  mark — a probe or an image workflow finishing above a red never hides it — and a run in flight
  above a red never read does not either: only finished runs are read.

  The trigger does not count (`push`, `schedule`, a dispatch): the run is selected by its workflow
  (`path`, `ci.yml@<ref>`) and its branch, never by its event. A run that is not a verdict
  (in flight, queued, cancelled, skipped) is no news. Projects come from the orgs of the installed
  catalogues (`list_org_repos`, as the Poller discovers them); a project whose architect is not
  in the registry (`pod_info` without a `pod_dir`) is skipped before its runs are read.

  Reads are read-only, under the runtime's own forge identity: at most ONE run listing per
  project per pass (`list_runs`, filtered by branch, one page of 50 — the forge cannot filter by
  workflow), plus the jobs of a red run not yet told. A failed read writes nothing, logs, and the
  next pass tries again. The memory of told reds lives in the process only: after a restart a red
  may be told once more (a duplicate of an information is harmless).

  Cadence: `:pilot_main_ci_watch_interval_ms` (config), default 15 min. Options (seams): `name`,
  `interval_ms`, `forge` (`list_org_repos/2`, `list_runs/3`, `run_jobs/3`), `forge_opts`,
  `projects` (`(-> {:ok, [repo]} | {:error, term})`), `architect_pod_id` (`(repo -> pod_id)`,
  default `Fleet.Project.Architect.pod_id_for/1`, which resolves the delegate role from the
  catalogue), `pod_info`, `notify`.
  """

  use GenServer
  require Logger

  alias Fleet.PeriodicCheck
  alias Fleet.Pilot.PodFeed
  alias Fleet.Project.Architect, as: ProjectArchitect

  @default_interval_ms 15 * 60_000
  @branch "main"
  @workflow "ci.yml"
  # The forge's page ceiling: the run list is read once, the widest it can be.
  @page 50

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: PeriodicCheck.start_link(__MODULE__, opts)

  @doc "Runs one pass now, without re-arming the timer; returns the reds currently told, by repo."
  @spec check_now(GenServer.server()) :: %{String.t() => integer()}
  def check_now(server \\ __MODULE__), do: GenServer.call(server, :check_now)

  @impl GenServer
  def init(opts) do
    forge = Keyword.get(opts, :forge, Fleet.Forge.Client)
    forge_opts = Keyword.get(opts, :forge_opts, [])

    interval_ms =
      Keyword.get(opts, :interval_ms) ||
        Application.get_env(:lcars_fleet, :pilot_main_ci_watch_interval_ms, @default_interval_ms)

    state = %{
      interval_ms: interval_ms,
      forge: forge,
      forge_opts: forge_opts,
      projects: Keyword.get(opts, :projects) || fn -> discover(forge, forge_opts) end,
      architect_pod_id: Keyword.get(opts, :architect_pod_id, &ProjectArchitect.pod_id_for/1),
      pod_info: Keyword.get(opts, :pod_info, &Fleet.Spawner.pod_info/1),
      notify: Keyword.get(opts, :notify, &Fleet.Spawner.notify_pod/2),
      # repo => run id of the red told and not yet followed by a green.
      told: %{},
      # repo => id of the newest finished `ci.yml` run on `main` read: an older one is no news.
      read: %{}
    }

    _ = PeriodicCheck.schedule(:check_main_ci, state.interval_ms)
    {:ok, state}
  end

  @impl GenServer
  def handle_info(:check_main_ci, state),
    do: PeriodicCheck.tick(state, :check_main_ci, &do_check/1)

  def handle_info(_other, state), do: {:noreply, state}

  @impl GenServer
  def handle_call(:check_now, _from, state),
    do: PeriodicCheck.check_now(state, &do_check/1, & &1.told)

  defp do_check(state) do
    case state.projects.() do
      {:ok, repos} ->
        Enum.reduce(repos, state, &check_repo/2)

      {:error, reason} ->
        Logger.warning(
          "MainCiWatch: project discovery failed (#{inspect(reason)}) — nothing told, " <>
            "next pass in #{state.interval_ms}ms"
        )

        state
    end
  end

  # Discovery is the Poller's: the orgs of the installed catalogues, an absent org (404) skipped.
  defp discover(forge, forge_opts) do
    Enum.reduce_while(Fleet.Catalogue.installed_names(), {:ok, []}, fn org, {:ok, acc} ->
      case forge.list_org_repos(org, forge_opts) do
        {:ok, repos} -> {:cont, {:ok, acc ++ repos}}
        {:error, {:http, 404, _}} -> {:cont, {:ok, acc}}
        {:error, reason} -> {:halt, {:error, {org, reason}}}
      end
    end)
  end

  defp check_repo(repo, state) do
    pod_id = state.architect_pod_id.(repo)

    case state.pod_info.(pod_id) do
      {:ok, %{pod_dir: pod_dir}} when is_binary(pod_dir) ->
        read_main(repo, pod_id, pod_dir, state)

      # No architect: nobody to tell, and nothing is read for it.
      _ ->
        state
    end
  end

  defp read_main(repo, pod_id, pod_dir, state) do
    case state.forge.list_runs(repo, [branch: @branch, limit: @page], state.forge_opts) do
      {:ok, %{runs: runs}} ->
        case runs |> last_finished_ci() |> newer(repo, state) do
          nil -> state
          run -> verdict(run, repo, pod_id, pod_dir, mark_read(state, repo, run))
        end

      {:error, reason} ->
        unreadable(repo, "runs", reason, state)
    end
  end

  # Newest first, as the forge lists them: the first finished run of `ci.yml` on `main`.
  defp last_finished_ci(runs) do
    Enum.find(runs, fn run ->
      run.branch == @branch and run.status == "completed" and ci_workflow?(run.workflow)
    end)
  end

  # A run older than the newest one read (a rerun sent the newest back in flight) is no news.
  defp newer(%{id: id} = run, repo, state) when is_integer(id) do
    case Map.get(state.read, repo) do
      newest when is_integer(newest) and id < newest -> nil
      _ -> run
    end
  end

  defp newer(run, _repo, _state), do: run

  defp mark_read(state, repo, %{id: id}) when is_integer(id),
    do: %{state | read: Map.put(state.read, repo, id)}

  defp mark_read(state, _repo, _run), do: state

  # `path` reads `<workflow file>@<ref>` (`ci.yml@refs/heads/main`); a directory prefix is
  # tolerated.
  defp ci_workflow?(path) when is_binary(path),
    do: path |> String.split("@", parts: 2) |> hd() |> Path.basename() == @workflow

  defp ci_workflow?(_), do: false

  defp verdict(%{conclusion: "failure", id: id} = run, repo, pod_id, pod_dir, state)
       when is_integer(id) do
    if Map.get(state.told, repo) == id do
      state
    else
      case state.forge.run_jobs(repo, id, state.forge_opts) do
        {:ok, jobs} ->
          line = red_line(run, jobs)
          _ = append(pod_dir, line)
          _ = state.notify.(pod_id, "info : " <> line)
          %{state | told: Map.put(state.told, repo, id)}

        {:error, reason} ->
          unreadable(repo, "jobs of run #{id}", reason, state)
      end
    end
  end

  defp verdict(%{conclusion: "success"} = run, repo, _pod_id, pod_dir, state) do
    if Map.has_key?(state.told, repo) do
      _ = append(pod_dir, green_line(run))
      %{state | told: Map.delete(state.told, repo)}
    else
      state
    end
  end

  # No finished run, or one that is not a verdict (cancelled, skipped): nothing to say.
  defp verdict(_run, _repo, _pod_id, _pod_dir, state), do: state

  defp unreadable(repo, what, reason, state) do
    Logger.warning(
      "MainCiWatch: #{repo} — #{what} unreadable (#{inspect(reason)}) — nothing told, " <>
        "next pass in #{state.interval_ms}ms"
    )

    state
  end

  defp red_line(run, jobs) do
    failed =
      jobs
      |> Enum.filter(&(&1.conclusion == "failure"))
      |> Enum.map(&clean(&1.name))
      |> case do
        [] -> "aucun job nommé"
        names -> Enum.join(names, ", ")
      end

    "⚠ CI de `main` ROUGE — run_id #{run.id} (#{@workflow}, #{clean(run.event)}) sur " <>
      "#{short(run.head_sha)} ; jobs en échec : #{failed}. Le log : `project_ci_log` " <>
      "run_id #{run.id}"
  end

  defp green_line(run),
    do: "`main` revenu au vert — run_id #{run.id} (#{@workflow}) sur #{short(run.head_sha)}"

  defp short(sha) when is_binary(sha), do: sha |> clean() |> String.slice(0, 7)
  defp short(_), do: "?"

  # Job names and events are forge text: only what could break the line is dropped.
  defp clean(text) when is_binary(text), do: String.replace(text, ~r/[[:cntrl:]]/u, "")
  defp clean(_), do: "?"

  defp append(pod_dir, line) do
    case PodFeed.append(pod_dir, line) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "MainCiWatch: feed write failed (#{inspect(reason)}) — line dropped (lossy by doctrine)"
        )
    end
  end
end
