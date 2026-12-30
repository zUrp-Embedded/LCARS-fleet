defmodule Fleet.Observation.Costs do
  @moduledoc """
  The cost of each project, as `/api/costs` serves it on the deck's socket: the sum of the session
  cost records every fleet writes into the project's `ops` registry
  (`metrics/sessions/<human>@<machine>/<pod_id>/<session_id>-<segment>.json`,
  `Fleet.Spawner.CostLedger`). Every human and every machine that wrote records is counted, so two
  humans see the same total for a project they share. The sums are `Fleet.Observation.Costs.Aggregate`'s.

  ## Read from the forge, never from a face

  A pass reads each project's records from the forge itself, read-only, under the runtime's forge
  identity: the `metrics` directory of the `ops` branch (contents API), the `sessions` tree under
  it, recursively (trees API, a few pages), then the blobs of the records not read before (blobs
  API) — a record is kept by its blob sha, so a pass reads only what changed since the last one.
  No local face is touched: the `ops` face is aligned only at a PR's merge, its writers
  (`OpsObject`) hold it without `WorktreeSync`'s lock, and a project onboarded on another machine
  has no face here at all — a copy made for it under `Layout.ops_root()` would make the fleet take
  the project for its own (the poller's `onboarded?/1`). Nothing is written, anywhere: no commit, no
  push, no forge write.

  Projects are the repositories of the orgs of the installed catalogues (`list_org_repos`, as the
  poller discovers them). A project without `ops` branch, `metrics` or `sessions` is served with
  zeros. A project whose read fails keeps its previous entry, marked `"stale": true` with its own
  `generated_at`; one never read is served with zeros, `"error": "unreadable"` and
  `generated_at: null`. A discovery that fails keeps the whole previous report.

  ## The cache

  The report lives in an ETS table this process owns and writes; the route reads it directly
  (`cached/1`) and never calls this process — a request never waits on a pass, never starts one.
  Before the first pass the report says `"status": "pending"`, `generated_at: null`, no project.

  Cadence: `:observation_costs_interval_ms` (config), default 10 min (`@default_interval_ms`)
  between the end of a pass and the start of the next — the read of `ops` from the forge and the
  sums are one pass, so the report is at most that cadence (plus one pass) behind the forge. The
  first pass runs `:observation_costs_first_ms` (default 30 s) after the start.

  Options (seams): `name`, `table`, `interval_ms`, `first_ms`, `forge` (`list_org_repos/2`,
  `list_dir_entries/3`, `tree_entries/3`, `get_blob/3`), `forge_opts`, `orgs` (`(-> [org])`), `now`
  (`(-> DateTime.t())`).
  """

  use GenServer
  require Logger

  alias Fleet.Observation.Costs.Aggregate
  alias Fleet.Observation.Costs.Record
  alias Fleet.PeriodicCheck

  @default_interval_ms 10 * 60_000
  @default_first_ms 30_000
  @table __MODULE__
  # `CostLedger.dir_ref/1`: metrics/sessions/<human>@<machine>/<pod_id>/<session>-<n>.json.
  @metrics "metrics"
  @sessions "sessions"
  # A `<human>@<machine>` directory as `CostLedger` names it: two path segments of its alphabet.
  @dir_re ~r/\A[A-Za-z0-9_-][A-Za-z0-9._-]{0,63}@[A-Za-z0-9_-][A-Za-z0-9._-]{0,63}\z/
  @blob_concurrency 4
  @blob_timeout_ms 15_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: PeriodicCheck.start_link(__MODULE__, opts)

  @doc "The default cadence of a pass, in ms — the read of `ops` and the sums together."
  @spec default_interval_ms() :: pos_integer()
  def default_interval_ms, do: @default_interval_ms

  @doc "The cadence of a pass (`:observation_costs_interval_ms`)."
  @spec interval_ms() :: pos_integer()
  def interval_ms,
    do: Application.get_env(:lcars_fleet, :observation_costs_interval_ms, @default_interval_ms)

  @doc """
  The report in the cache of `table` — what `/api/costs` serves. Reads the ETS table only: no
  call to the process, no forge read, no sum. The pending report when no pass has completed (or no
  process runs).
  """
  @spec cached(atom()) :: map()
  def cached(table \\ @table) do
    case :ets.whereis(table) do
      :undefined ->
        pending()

      _ref ->
        case :ets.lookup(table, :report) do
          [{:report, report}] -> report
          [] -> pending()
        end
    end
  rescue
    # The table went with its owner between the two reads.
    ArgumentError -> pending()
  end

  @doc "Runs one pass now, without re-arming the timer; returns the report it cached."
  @spec refresh_now(GenServer.server()) :: map()
  def refresh_now(server \\ __MODULE__), do: GenServer.call(server, :check_now, :infinity)

  @impl GenServer
  def init(opts) do
    table = Keyword.get(opts, :table, @table)
    _ = :ets.new(table, [:named_table, :protected, :set, read_concurrency: true])

    state = %{
      interval_ms: Keyword.get(opts, :interval_ms) || interval_ms(),
      table: table,
      forge: Keyword.get(opts, :forge, Fleet.Forge.Client),
      forge_opts: Keyword.get(opts, :forge_opts, []),
      orgs: Keyword.get(opts, :orgs, &Fleet.Catalogue.installed_names/0),
      now: Keyword.get(opts, :now, &DateTime.utc_now/0),
      # repo => %{blobs: %{blob_sha => {:ok, Record.t()} | :skip}, entry: map()}
      projects: %{}
    }

    first_ms =
      Keyword.get(opts, :first_ms) ||
        Application.get_env(:lcars_fleet, :observation_costs_first_ms, @default_first_ms)

    _ = PeriodicCheck.schedule(:refresh_costs, first_ms)
    {:ok, state}
  end

  @impl GenServer
  def handle_info(:refresh_costs, state),
    do: PeriodicCheck.tick(state, :refresh_costs, &do_refresh/1)

  def handle_info(_other, state), do: {:noreply, state}

  @impl GenServer
  def handle_call(:check_now, _from, state),
    do: PeriodicCheck.check_now(state, &do_refresh/1, fn s -> cached(s.table) end)

  # ── A pass ──

  defp do_refresh(state) do
    now = DateTime.truncate(state.now.(), :second)

    case discover(state) do
      {:ok, repos} ->
        projects =
          repos
          |> Enum.uniq()
          |> Map.new(fn repo ->
            {repo, refresh_project(repo, Map.get(state.projects, repo), now, state)}
          end)

        report =
          base_report(
            DateTime.to_iso8601(now),
            "ready",
            projects |> Map.values() |> Enum.map(& &1.entry) |> Enum.sort_by(& &1["project"])
          )

        true = :ets.insert(state.table, {:report, report})
        %{state | projects: projects}

      {:error, reason} ->
        Logger.warning(
          "Costs: project discovery failed (#{inspect(reason)}) — the previous report stays, " <>
            "next pass in #{state.interval_ms}ms"
        )

        state
    end
  end

  # Discovery is the Poller's: the orgs of the installed catalogues, an absent org (404) skipped.
  defp discover(state) do
    Enum.reduce_while(state.orgs.(), {:ok, []}, fn org, {:ok, acc} ->
      case state.forge.list_org_repos(org, state.forge_opts) do
        {:ok, repos} -> {:cont, {:ok, acc ++ Enum.filter(repos, &is_binary/1)}}
        {:error, {:http, 404, _}} -> {:cont, {:ok, acc}}
        {:error, reason} -> {:halt, {:error, {org, reason}}}
      end
    end)
  end

  defp refresh_project(repo, prev, now, state) do
    with {:ok, files} <- listing(repo, state),
         {:ok, blobs} <- read_blobs(repo, files, (prev && prev.blobs) || %{}, state) do
      entries = Enum.map(files, &{&1.dir, record_of(&1, blobs)})

      %{
        blobs: blobs,
        entry: Aggregate.project(repo, entries, DateTime.to_date(now), DateTime.to_iso8601(now))
      }
    else
      {:error, reason} -> unread(repo, prev, now, reason)
    end
  end

  # A record outside a `<human>@<machine>` directory is skipped unread.
  defp record_of(file, blobs) do
    if Regex.match?(@dir_re, file.dir), do: Map.fetch!(blobs, file.sha), else: :skip
  end

  defp unread(repo, prev, now, reason) do
    Logger.warning(
      "Costs: records of #{repo} not read (#{inspect(reason, limit: 5)}) — " <>
        if(prev, do: "its previous entry stays, marked stale", else: "served as unreadable")
    )

    case prev do
      %{entry: entry} ->
        %{prev | entry: Map.put(entry, "stale", true)}

      nil ->
        entry =
          repo
          |> Aggregate.project([], DateTime.to_date(now), nil)
          |> Map.put("error", "unreadable")

        %{blobs: %{}, entry: entry}
    end
  end

  # The record files of the `sessions` tree: blobs at `<dir>/<pod_id>/<file>.json`, nothing else.
  defp listing(repo, state) do
    ops = [ref: Fleet.Layout.ops_branch()] ++ state.forge_opts

    case state.forge.list_dir_entries(repo, @metrics, ops) do
      {:ok, entries} ->
        case Enum.find(entries, &(&1.name == @sessions and &1.type == "dir")) do
          nil -> {:ok, []}
          %{sha: sha} -> sessions(repo, sha, state)
        end

      # No `ops` branch, or no `metrics` in it: no record yet.
      {:error, :not_found} ->
        {:ok, []}

      {:error, :not_a_directory} ->
        {:ok, []}

      {:error, _} = err ->
        err
    end
  end

  defp sessions(repo, tree_sha, state) do
    with {:ok, tree} <- state.forge.tree_entries(repo, tree_sha, state.forge_opts) do
      files =
        for %{type: "blob", path: path, sha: sha} = e <- tree,
            [dir, _pod, file] <- [String.split(path, "/")],
            String.ends_with?(file, ".json"),
            do: %{dir: dir, sha: sha, size: e.size}

      {:ok, files}
    end
  end

  # The records already read are kept by blob sha; only the new ones are fetched, and a record
  # announced larger than the bound is skipped without being fetched.
  defp read_blobs(repo, files, known, state) do
    current = files |> Enum.filter(&Regex.match?(@dir_re, &1.dir)) |> Enum.uniq_by(& &1.sha)
    kept = Map.take(known, Enum.map(current, & &1.sha))
    fresh = Enum.reject(current, &Map.has_key?(kept, &1.sha))

    {oversized, to_fetch} =
      Enum.split_with(fresh, &(is_integer(&1.size) and &1.size > Record.max_bytes()))

    kept = Enum.reduce(oversized, kept, &Map.put(&2, &1.sha, :skip))

    to_fetch
    |> Task.async_stream(
      fn f -> {f.sha, state.forge.get_blob(repo, f.sha, state.forge_opts)} end,
      max_concurrency: @blob_concurrency,
      timeout: @blob_timeout_ms,
      on_timeout: :kill_task,
      ordered: false
    )
    |> Enum.reduce_while({:ok, kept}, &collect_blob/2)
  end

  # A blob that could not be read is no verdict on the record: the project's read fails, its
  # previous entry stays, and the next pass reads it again.
  defp collect_blob({:ok, {sha, {:ok, bytes}}}, {:ok, acc}),
    do: {:cont, {:ok, Map.put(acc, sha, Record.parse(bytes))}}

  defp collect_blob({:ok, {sha, {:error, reason}}}, _acc),
    do: {:halt, {:error, {:blob, sha, reason}}}

  defp collect_blob({:exit, reason}, _acc), do: {:halt, {:error, {:blob, reason}}}

  defp pending, do: base_report(nil, "pending", [])

  defp base_report(generated_at, status, projects) do
    %{
      "generated_at" => generated_at,
      "status" => status,
      "currency" => "USD",
      "basis" => "api_equivalent",
      "day_basis" => "UTC",
      "projects" => projects
    }
  end
end
