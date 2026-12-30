defmodule Fleet.Spawner.CostLedger do
  @moduledoc """
  The cost of each session of a project's pod, as records the system writes in that project's `ops`
  registry, at `metrics/sessions/<human>@<machine>/<pod_id>/<session_id>-<segment>.json`.

  ## Where the numbers come from

  The dollars are the CLI's own (`/cost`), read from the pod's status line snapshot
  (`CostLedger.Snapshot`): `total_cost_usd` is cumulated over a session and continues on a
  `--resume`. No price grid is kept here, and nothing is estimated: without a readable cost the
  record says `cost_source: "absent"`. The tokens, by model, are counted from the session's
  transcripts, sub-agents included (`CostLedger.Transcripts`).

  ## Segments

  A record covers one SEGMENT of a session: one cumulated cost that only grows. A segment ends —
  its record composed with `closed: true` — and the next one opens:

    * when the runtime starts a new session in the pod that is not a resume (`session_start/3`,
      from the pod's `:cleaning`, before the previous transcript is set aside): the session id is
      deterministic and reused, the CLI's cumul starts again from zero;
    * when, in a remote-control pod, the snapshot carries another session id than the segment's
      (the human's `/clear`, a new conversation from the Desktop app): the cumul of the new id starts
      from zero (measured on 2.1.325). The new id is taken only if it has the shape of a UUID and its
      transcript exists under the pod directory, link-free; otherwise the snapshot reads as absent.
      In a pod that is not remote-control, a snapshot of another id always reads as absent;
    * when the cumul falls between two readings under the same id (a CLI relaunched without its
      `lastCost`, a resume the launcher turned into a fresh session);
    * when the pod ends (`session_end/2`, at its terminal phase).

  A new life of the same `pod_id` (judges and reworks reuse theirs) after its terminal state was
  erased is a new session reusing the id: it opens the NEXT segment. The number never comes from
  the pod directory or its state directory — both erased between two lives — but from this
  ledger's own state, from the `ops` face and from the records still pending: the largest number
  seen, plus one.

  Each record of a segment REPLACES the previous one: the file is rewritten, never merged.
  `cost_by_day` gives each increase of the cumul to the UTC day of the reading that saw it.

  ## Composing is local, writing comes after

  Every trigger composes synchronously — a bounded read of the snapshot and of the transcripts —
  and leaves the record in the local outbox (`CostLedger.Outbox`), outside the pod directory and
  the pod state directory: the two erasers of a terminal pod lose nothing, and a restart of the
  runtime loses nothing. `Fleet.Workflow.SessionCostWriter` writes the outbox into `ops`,
  asynchronously, and retries what it could not push. No trigger writes into `ops`.

  The segments' state lives at `<root>/pods/<pod_id>.json`, `<root>` being
  `:spawner_session_cost_root` (default `Layout.state_dir()/session-costs`).

  ## What is never recorded

  The pods of fleet scope (starfleet, a pod without a project) — `context/1` is nil for them. No
  record holds conversation content, a prompt, a secret or a file path: numbers, model ids
  (bounded), the project, the role, and identifiers.

  Every public function here returns `:ok` whatever happens: a record lost is logged, and never
  delays nor fails the pod's end, its reaping, a session start or the fleet's stop.
  """

  require Logger

  alias Fleet.CapProfile
  alias Fleet.Spawner.CostLedger.Outbox
  alias Fleet.Spawner.CostLedger.Snapshot
  alias Fleet.Spawner.CostLedger.Transcripts
  alias Fleet.Spawner.Pod.LaunchSpec
  alias Fleet.Spawner.Pod.SessionFiles
  alias Fleet.Spawner.SessionId

  @writer :lcars_session_cost_writer
  @default_interval_ms 3_600_000
  @default_observe_ms 60_000
  @default_read_ms 3_000
  @project_re ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\/[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z/
  @cost_keys %{
    usd: "usd",
    total_ms: "total_ms",
    api_ms: "api_ms",
    added: "added",
    removed: "removed"
  }

  @type ctx :: %{
          pod_id: String.t(),
          pod_dir: Path.t(),
          session_id: String.t(),
          project: String.t(),
          role: String.t(),
          issue: pos_integer() | nil,
          rc?: boolean(),
          long_lived?: boolean(),
          root: Path.t(),
          ops_root: Path.t(),
          human: String.t(),
          host: String.t()
        }

  @doc "The registered name of the writer the outbox wakes (`Fleet.Workflow.SessionCostWriter`)."
  @spec writer_name() :: atom()
  def writer_name, do: @writer

  @doc "The local root: segments' state and outbox (`:spawner_session_cost_root`)."
  @spec root() :: Path.t()
  def root do
    Application.get_env(:lcars_fleet, :spawner_session_cost_root) ||
      Path.join(Fleet.Layout.state_dir(), "session-costs")
  end

  @doc "Period of a long-lived pod's records (`:spawner_session_cost_interval_ms`, one hour)."
  @spec interval_ms() :: pos_integer()
  def interval_ms,
    do: Application.get_env(:lcars_fleet, :spawner_session_cost_interval_ms, @default_interval_ms)

  @doc """
  Period at which a long-lived pod's snapshot is looked at between two records
  (`:spawner_session_cost_observe_ms`, one minute): a change of session id or a fall of the cumul
  is seen within it, and the cumul a closed segment keeps is that recent.
  """
  @spec observe_ms() :: pos_integer()
  def observe_ms,
    do: Application.get_env(:lcars_fleet, :spawner_session_cost_observe_ms, @default_observe_ms)

  @doc "Time budget of one count of a session's tokens (`:spawner_session_cost_read_ms`)."
  @spec read_ms() :: pos_integer()
  def read_ms,
    do: Application.get_env(:lcars_fleet, :spawner_session_cost_read_ms, @default_read_ms)

  @doc """
  The ledger context of a pod (its callback data: `pod_id`, `pod_dir`, `session_id`, `cap_profile`,
  `issue_id`, `opts`), or nil for a pod that is not recorded: no project (`opts[:repo]`, an
  `org/name`), a pod of fleet scope (role index 0, starfleet), an id the spawner would not accept.

  Options read from `opts` (tests): `:session_cost_root`, `:session_cost_ops_root`,
  `:session_cost_human`, `:session_cost_host`.
  """
  @spec context(map()) :: ctx() | nil
  def context(
        %{pod_id: pod_id, pod_dir: pod_dir, session_id: sid, cap_profile: %CapProfile{} = cap} =
          data
      ) do
    opts = Map.get(data, :opts) || []
    repo = Keyword.get(opts, :repo)

    with true <- is_binary(repo) and Regex.match?(@project_re, repo),
         false <- String.contains?(repo, ".."),
         false <- fleet_scoped?(cap),
         true <- Fleet.Spawner.valid_pod_id?(pod_id) and is_binary(pod_dir),
         {:ok, sid} <- SessionId.cast(sid) do
      {human, host} = identity(opts)

      %{
        pod_id: pod_id,
        pod_dir: pod_dir,
        session_id: sid,
        project: repo,
        role: CapProfile.name(cap),
        issue: issue_number(Map.get(data, :issue_id)),
        rc?: LaunchSpec.remote_control?(cap),
        long_lived?: long_lived?(cap, pod_id),
        root: Keyword.get(opts, :session_cost_root) || root(),
        ops_root: Keyword.get(opts, :session_cost_ops_root) || Fleet.Layout.ops_root(),
        human: human,
        host: host
      }
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def context(_data), do: nil

  @doc "Whether the pod leaves records during its life (a `forever` or `permanent-*` pod)."
  @spec periodic?(ctx() | nil) :: boolean()
  def periodic?(%{long_lived?: true}), do: true
  def periodic?(_ctx), do: false

  @doc "The directory, in `ops`, of the pod's records."
  @spec dir_ref(ctx()) :: String.t()
  def dir_ref(ctx), do: Path.join(["metrics", "sessions", "#{ctx.human}@#{ctx.host}", ctx.pod_id])

  @doc "The path, in `ops`, of the record of segment `n` of `session_id`."
  @spec ref(ctx(), String.t(), pos_integer()) :: String.t()
  def ref(ctx, session_id, n), do: Path.join(dir_ref(ctx), "#{session_id}-#{n}.json")

  @doc """
  A session starts in the pod (its `:cleaning`, before a stale transcript is set aside). A resume
  of the segment's own session continues it; anything else first closes the segment in progress,
  then opens the next one for the runtime's session id.

  A fresh session ignores the snapshot the previous one left. A resume that finds no segment —
  the first life of the ledger, a pod whose state was lost — starts from the cumul the snapshot
  carries for that session: what came before is not this segment's. A snapshot of the format
  before session costs (neither `cost` nor `session_id`: the status line of a pod resumed across
  the upgrade that brought this ledger) carries no cumul: the first one seen is the start.

  Options: `:now` (a UTC `DateTime`), `:read_ms`.
  """
  @spec session_start(ctx() | nil, boolean(), keyword()) :: :ok
  def session_start(ctx, resume?, opts \\ [])
  def session_start(nil, _resume?, _opts), do: :ok

  def session_start(ctx, resume?, opts) do
    guarded(ctx, "session start", fn ->
      now = now(opts)
      snap = Snapshot.read(ctx.pod_dir)
      ledger = ctx |> load() |> observe_with(ctx, snap, now, opts)
      start = start_opts(resume?, snap, ctx, now)
      own = ctx.session_id

      ledger =
        case ledger["current"] do
          %{"session_id" => ^own} when resume? ->
            ledger

          nil ->
            open(ledger, ctx, ctx.session_id, now, start)

          _other ->
            ledger |> close(ctx, now, opts) |> open(ctx, ctx.session_id, now, start)
        end

      save(ctx, ledger)
    end)
  end

  @doc """
  The pod reaches a terminal phase: the segment in progress is composed now, with the last cumul
  and `closed: true`, and left in the outbox. Nothing when no segment is open (a pod that failed
  before its session started). Options as `session_start/3`.
  """
  @spec session_end(ctx() | nil, keyword()) :: :ok
  def session_end(ctx, opts \\ [])
  def session_end(nil, _opts), do: :ok

  def session_end(ctx, opts) do
    guarded(ctx, "session end", fn ->
      now = now(opts)

      ctx
      |> load()
      |> observe_with(ctx, Snapshot.read(ctx.pod_dir), now, opts)
      |> close(ctx, now, opts)
      |> then(&save(ctx, &1))
    end)
  end

  @doc """
  A record of the segment in progress, which stays open (a long-lived pod's period, the fleet's
  stop). Nothing when no segment is open. Options as `session_start/3`.
  """
  @spec reading(ctx() | nil, keyword()) :: :ok
  def reading(ctx, opts \\ [])
  def reading(nil, _opts), do: :ok

  def reading(ctx, opts) do
    guarded(ctx, "reading", fn ->
      now = now(opts)
      ledger = ctx |> load() |> observe_with(ctx, Snapshot.read(ctx.pod_dir), now, opts)

      case ledger["current"] do
        nil -> :ok
        _cur -> save(ctx, emit(ledger, ctx, now, false, opts))
      end
    end)
  end

  @doc """
  Looks at the snapshot without composing a record: the segment's cumul and its days follow it, and
  a change of session id or a fall of the cumul closes the segment (composing ITS record).
  Options as `session_start/3`.
  """
  @spec observe(ctx() | nil, keyword()) :: :ok
  def observe(ctx, opts \\ [])
  def observe(nil, _opts), do: :ok

  def observe(ctx, opts) do
    guarded(ctx, "observation", fn ->
      ledger = load(ctx)
      next = observe_with(ledger, ctx, Snapshot.read(ctx.pod_dir), now(opts), opts)
      if next != ledger, do: save(ctx, next)
    end)
  end

  # ── The outbox, for the writer ──

  @doc "The pending records under `root` (`CostLedger.Outbox.entries/1`)."
  @spec outbox_entries(Path.t()) :: [Outbox.entry()]
  defdelegate outbox_entries(root), to: Outbox, as: :entries

  @doc "Claims a pending record (`CostLedger.Outbox.claim/1`)."
  @spec outbox_claim(Path.t()) :: {:ok, Path.t(), String.t()} | :gone
  defdelegate outbox_claim(path), to: Outbox, as: :claim

  @doc "A claimed record is written (`CostLedger.Outbox.done/1`)."
  @spec outbox_done(Path.t()) :: :ok
  defdelegate outbox_done(claim), to: Outbox, as: :done

  @doc "A claimed record was not written (`CostLedger.Outbox.release/1`)."
  @spec outbox_release(Path.t()) :: :ok
  defdelegate outbox_release(claim), to: Outbox, as: :release

  @doc "Puts back the claims a previous writer left (`CostLedger.Outbox.recover/1`)."
  @spec outbox_recover(Path.t()) :: :ok
  defdelegate outbox_recover(root), to: Outbox, as: :recover

  # ── Segments ──

  defp start_opts(false, _snap, _ctx, now), do: [since: unix(now), after: unix(now)]

  defp start_opts(true, snap, ctx, now) do
    own = ctx.session_id

    base =
      case snap do
        %{session_id: ^own, cost: %{} = cost} -> cost_map(cost)
        %{session_id: nil, cost: nil} -> "first"
        _ -> nil
      end

    [since: unix(now), after: 0, base: base]
  end

  defp observe_with(%{"current" => nil} = ledger, _ctx, _snap, _now, _opts), do: ledger
  defp observe_with(ledger, _ctx, nil, _now, _opts), do: ledger
  defp observe_with(ledger, _ctx, %{session_id: nil}, _now, _opts), do: ledger

  defp observe_with(%{"current" => cur} = ledger, ctx, snap, now, opts) do
    cond do
      snap.mtime <= cur["after"] ->
        ledger

      snap.session_id == cur["session_id"] ->
        apply_cost(ledger, ctx, snap.cost, now, opts)

      ctx.rc? and transcript?(ctx, snap.session_id) ->
        # A session id seen before is resumed: only what comes after counts for the new segment.
        since = if Map.has_key?(ledger["next"], snap.session_id), do: unix(now)

        ledger
        |> close(ctx, now, opts)
        |> open(ctx, snap.session_id, now, since: since, after: 0)
        |> apply_cost(ctx, snap.cost, now, opts)

      true ->
        ledger
    end
  end

  defp transcript?(ctx, sid), do: SessionFiles.jsonl_paths(ctx.pod_dir, sid) != []

  defp apply_cost(ledger, _ctx, nil, _now, _opts), do: ledger

  # A resume whose start was not known: the first cumul seen is where the segment starts.
  defp apply_cost(%{"current" => %{"base" => "first"} = cur} = ledger, _ctx, cost, now, _opts) do
    seen = cost_map(cost)
    %{ledger | "current" => %{cur | "base" => seen, "cumul" => seen, "observed_at" => unix(now)}}
  end

  defp apply_cost(%{"current" => cur} = ledger, ctx, cost, now, opts) do
    seen = cost_map(cost)
    usd = seen["usd"]

    case cur["cumul"] do
      %{"usd" => last} when usd < last ->
        # The cumul fell under the same id: the CLI counts from another start. The segment keeps
        # what it had; the transcript it shares with the next one is split at its last reading.
        split = cur["observed_at"] || cur["since"]

        ledger
        |> put_in(["current", "until"], split)
        |> close(ctx, now, opts)
        |> open(ctx, cur["session_id"], now, since: split, after: 0)
        |> apply_cost(ctx, cost, now, opts)

      prev ->
        delta = usd - usd(prev || cur["base"])

        by_day =
          if delta > 0,
            do: Map.update(cur["by_day"], day(now), delta, &(&1 + delta)),
            else: cur["by_day"]

        cur = %{cur | "cumul" => seen, "by_day" => by_day, "observed_at" => unix(now)}
        %{ledger | "current" => cur}
    end
  end

  defp usd(%{"usd" => usd}) when is_number(usd), do: usd
  defp usd(_), do: 0.0

  defp cost_map(cost), do: Map.new(@cost_keys, fn {k, s} -> {s, Map.get(cost, k)} end)

  defp open(ledger, ctx, sid, now, kw) do
    n = next_segment(ledger, ctx, sid)
    base = Keyword.get(kw, :base)
    cumul = if is_map(base), do: base

    cur = %{
      "session_id" => sid,
      "segment" => n,
      "since" => Keyword.get(kw, :since),
      "until" => nil,
      "after" => Keyword.get(kw, :after, 0),
      "first_seen" => iso(now),
      "observed_at" => nil,
      "cumul" => cumul,
      "base" => base,
      "by_day" => %{},
      "models" => %{},
      "models_complete" => true
    }

    %{ledger | "current" => cur, "next" => Map.put(ledger["next"], sid, n)}
  end

  # The largest number this ledger, the `ops` face or the outbox has seen for the session, plus one.
  defp next_segment(ledger, ctx, sid) do
    local = Map.get(ledger["next"], sid, 0)
    pending = Outbox.segments(ctx.root, ctx.project, dir_ref(ctx), sid)
    Enum.max([local | ops_segments(ctx, sid) ++ pending]) + 1
  end

  defp ops_segments(ctx, sid) do
    [ctx.ops_root, Fleet.Layout.project_name(ctx.project), dir_ref(ctx)]
    |> Path.join()
    |> File.ls()
    |> case do
      {:ok, names} -> Enum.flat_map(names, &Outbox.segment_of(&1, sid))
      _ -> []
    end
  end

  defp close(%{"current" => nil} = ledger, _ctx, _now, _opts), do: ledger

  defp close(ledger, ctx, now, opts) do
    %{emit(ledger, ctx, now, true, opts) | "current" => nil}
  end

  # Composes the segment's record and leaves it in the outbox; the segment keeps the tokens counted.
  defp emit(%{"current" => cur} = ledger, ctx, now, closed?, opts) do
    cur = count_tokens(cur, ctx, opts)
    content = Jason.encode!(compose(cur, ctx, now, closed?), pretty: true) <> "\n"
    ref = ref(ctx, cur["session_id"], cur["segment"])

    case Outbox.put(ctx.root, ctx.project, ref, content) do
      :ok ->
        notify_writer()

      {:error, reason} ->
        Logger.error(
          "CostLedger: record #{ref} of #{ctx.project} NOT composed (#{inspect(reason)}) — " <>
            "the cost of this segment is lost"
        )
    end

    %{ledger | "current" => cur}
  end

  defp count_tokens(cur, ctx, opts) do
    window = {cur["since"], cur["until"]}
    budget = Keyword.get(opts, :read_ms, read_ms())

    case Transcripts.usage(ctx.pod_dir, cur["session_id"], window, budget) do
      {:ok, models, complete?} ->
        %{cur | "models" => models, "models_complete" => complete?}

      :timeout ->
        Logger.warning(
          "CostLedger: tokens of #{ctx.pod_id} (#{cur["session_id"]}) not counted within " <>
            "#{budget} ms — the record keeps the last count"
        )

        %{cur | "models_complete" => false}
    end
  end

  defp compose(cur, ctx, now, closed?) do
    cost = net(cur["cumul"], cur["base"])

    %{
      "schema" => 1,
      "project" => ctx.project,
      "human" => ctx.human,
      "host" => ctx.host,
      "pod_id" => ctx.pod_id,
      "role" => ctx.role,
      "issue" => ctx.issue,
      "session_id" => cur["session_id"],
      "segment" => cur["segment"],
      "first_seen" => cur["first_seen"],
      "updated_at" => iso(now),
      "closed" => closed?,
      "cost_usd" => field(cost, "usd"),
      "cost_source" => if(cost, do: "cli", else: "absent"),
      "cost_by_day" => if(cost, do: cur["by_day"], else: %{}),
      "duration_ms" => %{"total" => field(cost, "total_ms"), "api" => field(cost, "api_ms")},
      "lines" => %{"added" => field(cost, "added"), "removed" => field(cost, "removed")},
      "models" => cur["models"],
      "models_complete" => cur["models_complete"]
    }
  end

  defp field(nil, _key), do: nil
  defp field(cost, key), do: cost[key]

  # The segment's own share of a cumul that started from `base` (a resume found without segment).
  defp net(nil, _base), do: nil

  defp net(cumul, base) when is_map(base) do
    Map.new(cumul, fn
      {k, v} when is_number(v) -> {k, max(v - (num(base[k]) || 0), 0)}
      kv -> kv
    end)
  end

  defp net(cumul, _no_base), do: cumul

  defp num(n) when is_number(n), do: n
  defp num(_), do: nil

  defp notify_writer do
    case Process.whereis(@writer) do
      nil -> :ok
      pid -> send(pid, :flush_soon)
    end

    :ok
  end

  # ── The ledger's state ──

  defp ledger_path(ctx), do: Path.join([ctx.root, "pods", ctx.pod_id <> ".json"])

  defp load(ctx) do
    with {:ok, body} <- File.read(ledger_path(ctx)),
         {:ok, %{"next" => %{} = next} = state} <- Jason.decode(body) do
      %{"next" => next, "current" => current(state["current"])}
    else
      {:error, :enoent} ->
        empty()

      other ->
        Logger.warning(
          "CostLedger: state of #{ctx.pod_id} unreadable (#{inspect(other)}) — started again; " <>
            "segment numbers still follow ops and the outbox"
        )

        empty()
    end
  end

  defp empty, do: %{"next" => %{}, "current" => nil}

  defp current(%{"session_id" => sid, "segment" => n} = cur)
       when is_binary(sid) and is_integer(n),
       do: cur

  defp current(_), do: nil

  defp save(ctx, ledger) do
    path = ledger_path(ctx)
    tmp = "#{path}.tmp-#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, Jason.encode!(ledger), [:sync]),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      error ->
        _ = File.rm(tmp)

        Logger.error(
          "CostLedger: state of #{ctx.pod_id} NOT saved (#{inspect(error)}) — the next reading " <>
            "starts from the previous one"
        )
    end
  end

  # ── Identity and helpers ──

  defp fleet_scoped?(cap), do: CapProfile.catalogued?(cap) and CapProfile.role_index(cap) == 0

  defp long_lived?(cap, pod_id) do
    CapProfile.lifetime_scope(cap) == "forever" or
      match?({:ok, _}, Fleet.Spawner.PermanentBoot.parse_permanent(pod_id))
  end

  defp issue_number("issue-" <> rest) do
    case Integer.parse(rest) do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  defp issue_number(_), do: nil

  defp identity(opts) do
    {human, host} = machine_identity()

    {segment(Keyword.get(opts, :session_cost_human) || human),
     segment(Keyword.get(opts, :session_cost_host) || host)}
  end

  # Resolved once per VM life: neither the runtime's human nor its host changes under it.
  defp machine_identity do
    case :persistent_term.get({__MODULE__, :identity}, nil) do
      nil ->
        {:ok, host} = :inet.gethostname()

        case Fleet.Credentials.Human.current() do
          {:ok, human} ->
            identity = {human, List.to_string(host)}
            :persistent_term.put({__MODULE__, :identity}, identity)
            identity

          {:error, _} ->
            {"unknown", List.to_string(host)}
        end

      identity ->
        identity
    end
  end

  # One path segment: the name's characters a file name keeps, never a separator nor a dot first.
  defp segment(name) do
    name
    |> String.replace(~r/[^A-Za-z0-9._-]/, "-")
    |> String.trim_leading(".")
    |> String.slice(0, 64)
    |> case do
      "" -> "unknown"
      s -> s
    end
  end

  defp guarded(ctx, what, fun) do
    _ = fun.()
    :ok
  rescue
    e ->
      Logger.warning(
        "CostLedger: #{what} of pod #{ctx.pod_id} FAILED (#{Exception.message(e)}) — no record " <>
          "this time; the pod goes on"
      )

      :ok
  catch
    kind, value ->
      Logger.warning(
        "CostLedger: #{what} of pod #{ctx.pod_id} FAILED (#{kind}: #{inspect(value)}) — no " <>
          "record this time; the pod goes on"
      )

      :ok
  end

  defp now(opts), do: Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
  defp unix(dt), do: DateTime.to_unix(dt)
  defp iso(dt), do: dt |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  defp day(dt), do: dt |> DateTime.to_date() |> Date.to_iso8601()
end
