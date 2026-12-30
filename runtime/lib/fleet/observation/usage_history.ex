defmodule Fleet.Observation.UsageHistory do
  @moduledoc """
  The recent history of what the fleet of this seat consumed, as the deck draws it under a quota
  gauge: 300 cases of one minute (5 h) and 336 cases of thirty minutes (7 days).

  ## What a case holds

  A case is `%{usd, five_hour, seven_day, tokens}`, keyed by its start (epoch seconds, a multiple
  of its span): the dollars the pods of this seat spent during it, the quota percentages read last
  in it, and the tokens the same pods consumed during it. The dollars are the CLI's
  (`cost.total_cost_usd`, an API equivalent — no price grid here), because the quota is an integer
  percentage: 1 % of the week is about 1 h 40 of steady use, bars drawn on it would be flat. The
  percentages stay, as a landmark. The tokens are `[input, cache_write, cache_read, output]`,
  counts read in the pods' transcripts (`Fleet.Observation.UsageHistory.Tokens`), never converted
  from the dollars nor estimated; a case opened by a server that did not count them (before this
  version) has none, never zeros.

  ## What the bars draw: one setting

  The deck draws the cases in TOKENS by default — the sum of the four counters, the part that is
  not a cache read set apart. `:observation_usage_history_bars` (`LCARS_USAGE_BARS=quota` in
  `~/.lcars/fleet.env`, read at the runtime's start) brings back the bars of tickets #445 and
  #460: in % of the weekly quota through `k`, in $ while `k` is unknown. It is served with the
  rings (`view/2`, `bars/0`) and only chooses the drawing: the cases keep the dollars and the
  tokens whatever it says, and `k` is measured all the same — switching back loses no history.
  The page has no control for it.

  A case exists once a reading ran in it; a case where none ran (the runtime was stopped) is
  EMPTY, never zero and never invented. Its dollars are the sum of the parts that could be read: a pod
  whose snapshot is absent or unreadable has no part in it, and the case is not skewed for it.

  ## One reading a minute

  Every `:observation_usage_history_ms` (one minute), a reading — folded in by `step/6` — takes
  the status line snapshot of EVERY pod of the seat (`Fleet.Spawner.list_pods/1`, starfleet and pods without a project
  included) through `Fleet.Spawner.CostLedger.Snapshot.read/1` — bounded numbers and a UUID only —
  and the quotas through `Fleet.Observation.ClaudeUsage.current_and_highest/3` (what `current/2`
  reads, and the highest fresh weekly percentage, from one read). Nothing more is asked of the
  vendor. `Fleet.Spawner.CostLedger` is not read: its segments cover only the long-lived pods of a
  project between two records. The same pods' transcripts give the tokens, read where the previous
  reading stopped (`Tokens.read/4`: what it counts, and what it does not).

  What a pod spent since the previous reading is computed per pod and per session id, from the
  cumul the CLI shows. No case ever receives a negative amount or an amount counted twice:

    * same session, cumul up: the difference;
    * a session id this pod showed before (a remote-control pod alternating conversations): the
      difference from ITS last cumul — the last 8 ids of each pod are kept;
    * a new pod, a new session id (a new session, a `/clear`), or a cumul that fell under the same
      id: the whole cumul when the session visibly began after the previous reading (the
      snapshot's `mtime` minus its `total_duration_ms`), which no reading can have counted; else
      nothing, the cumul is only the base of the next reading. A session resumed with a past cumul
      is thus never counted again; the price is an undercount — a fresh session whose age the
      snapshot does not carry, or a session reusing a pod's deterministic id whose new cumul
      already passed the old one, counts from its next reading;
    * a pod that disappears takes its bases with it; if it comes back, it is a new pod.

  ## The calibration: what 1 % of the weekly quota costs

  The deck draws the bars in percent of the weekly quota, which the CLI gives only as an integer.
  So the history holds `k`, in points of the weekly quota per dollar, measured on the PASSAGES of
  the quota from one point to the next: at each reading, the weekly percentage is the highest
  among the snapshots written in the last five minutes (`ClaudeUsage.current_and_highest/3`),
  and the dollars of all readings add up into a running cumul. A reading where the percentage
  went up records a passage `{percentage, cumul}`; between the first and the last passage,
  `k = (points gained) / (dollars spent)` — only the pods of this seat are counted, so a use of
  the quota outside the fleet (claude.ai, the app, `claude` run by hand) skews it upward.

    * a percentage one to four points below the last one is a snapshot late on the others: it
      changes nothing, neither the passages nor `k`;
    * five points or more below is a renewal of the quota: the passages start over;
    * a reading after a gap (the runtime stopped, a reading that failed, a restart) starts the
      passages over too: its cumul has a hole.

  Starting over never drops `k`: the last one known is served until two new passages make
  another. A `k` outside 1.0e-6..100 (1 % for a million dollars, for a cent) is never served nor kept.

  ## What is kept

  The two rings (the tokens of their cases beside them), the time of the last reading and `k`, in
  ONE file (`:observation_usage_history_path`, default `Layout.state_dir()/usage-history.json`),
  rewritten whole after each reading: at most 636 cases, whatever the runtime's uptime, and one
  write a minute. The per-pod bases are not kept, nor the transcripts' offsets: after a restart
  every pod is new. So the spend made while the runtime was stopped is lost — except, for a stop
  shorter than 150 s, the dollars of a session born during it, counted in the first case after the
  restart — and the cases of the stop stay empty. Nor are the passages kept: their cumul would
  have a hole, they start over, and the `k` kept is served meanwhile.

  The deck reads the rings from an ETS table the server owns (`view/2`): a reading in progress
  never delays it.
  """

  use GenServer

  require Logger

  alias Fleet.Observation.ClaudeUsage
  alias Fleet.Observation.UsageHistory.Tokens
  alias Fleet.Spawner.CostLedger.Snapshot

  @minute {60, 300}
  @half_hour {1_800, 336}
  @default_interval_ms 60_000
  # Past this gap since the last reading, no session is taken as born after it.
  @max_gap_s 150
  @max_sessions 8
  @pod_answer_ms 500
  @max_file_bytes 262_144
  @max_usd 1.0e9
  # A counter of a case above this is not one the server wrote.
  @max_case_tokens 1_000_000_000_000_000
  @epoch_floor 1_577_836_800
  @epoch_ceiling 4_102_444_800
  @schema 1
  # A snapshot older than this does not say the weekly percentage of a reading.
  @fresh_s 300
  # A renewal of the weekly quota: the percentage falls by at least this many points.
  @renewal_drop 5
  # Bounds of k (points of the weekly quota per dollar): 1 % for a million dollars, 1 % for a cent.
  @min_k 1.0e-6
  @max_k 100.0

  @type case_ :: %{
          required(:usd) => float(),
          required(:five_hour) => 0..100 | nil,
          required(:seven_day) => 0..100 | nil,
          optional(:tokens) => Tokens.counts()
        }
  @type ring :: %{integer() => case_()}
  @type t :: %{
          last_at: integer() | nil,
          pods: %{String.t() => [{String.t(), float()}]},
          minute: ring(),
          half_hour: ring(),
          cal: cal()
        }
  @type reading :: {String.t(), Snapshot.t() | nil}
  @type passage :: {0..100, float()}
  @type cal :: %{
          k: float() | nil,
          pct: 0..100 | nil,
          cum: float(),
          first: passage() | nil,
          last: passage() | nil
        }

  # ── The server ──

  @doc """
  Options: `:name` and `:table` (default this module), `:path`, `:interval_ms`, `:pods_fun` (the
  pods, maps carrying `:pod_id` and `:pod_dir`), `:now_fun` (epoch seconds).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "The file the rings are kept in (`:observation_usage_history_path`)."
  @spec path() :: Path.t()
  def path do
    Application.get_env(:lcars_fleet, :observation_usage_history_path) ||
      Path.join(Fleet.Layout.state_dir(), "usage-history.json")
  end

  @doc """
  What the deck's bars draw (`:observation_usage_history_bars`, `LCARS_USAGE_BARS`): `:tokens`, the
  default, or `:quota` — the bars of tickets #445 and #460, in % of the weekly quota with `k`, in $
  without. The cases hold both whatever it says: it chooses the drawing, never what is recorded.
  """
  @spec bars() :: :tokens | :quota
  def bars do
    case Application.get_env(:lcars_fleet, :observation_usage_history_bars, :tokens) do
      :quota -> :quota
      _ -> :tokens
    end
  end

  @doc "Period of a reading (`:observation_usage_history_ms`, one minute)."
  @spec interval_ms() :: pos_integer()
  def interval_ms,
    do: Application.get_env(:lcars_fleet, :observation_usage_history_ms, @default_interval_ms)

  @doc "Runs a reading now, and waits for it."
  @spec read_now(GenServer.server()) :: :ok
  def read_now(server \\ __MODULE__), do: GenServer.call(server, :read_now, 30_000)

  @doc """
  The rings as the deck serves them (`render/2`) with what its bars draw (`bars/0`, as `"tokens"`
  or `"quota"`), or `:unavailable` when no server holds them.
  """
  @spec view(atom(), integer()) :: {:ok, map()} | :unavailable
  def view(table \\ __MODULE__, now \\ System.os_time(:second)) do
    case :ets.lookup(table, :history) do
      [{:history, hist}] -> {:ok, Map.put(render(hist, now), :bars, bars())}
      [] -> :unavailable
    end
  rescue
    ArgumentError -> :unavailable
  end

  @impl GenServer
  def init(opts) do
    table = Keyword.get(opts, :table, __MODULE__)
    now_fun = Keyword.get(opts, :now_fun, fn -> System.os_time(:second) end)
    path = Keyword.get(opts, :path) || path()
    ^table = :ets.new(table, [:named_table, :protected, read_concurrency: true])
    hist = load(path, now_fun.())
    true = :ets.insert(table, {:history, hist})

    state = %{
      hist: hist,
      table: table,
      path: path,
      now_fun: now_fun,
      pods_fun: Keyword.get(opts, :pods_fun, &list_pods/0),
      tokens: Tokens.new(),
      interval_ms: Keyword.get(opts, :interval_ms) || interval_ms()
    }

    Process.send_after(self(), :read, state.interval_ms)
    {:ok, state}
  end

  @impl GenServer
  def handle_info(:read, state) do
    state = safe_read(state)
    Process.send_after(self(), :read, state.interval_ms)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl GenServer
  def handle_call(:read_now, _from, state), do: {:reply, :ok, safe_read(state)}

  defp safe_read(state) do
    now = state.now_fun.()
    pods = Enum.filter(state.pods_fun.(), &is_map/1)
    readings = for %{pod_id: id} = pod when is_binary(id) <- pods, do: {id, snapshot(pod)}
    {quotas, highest} = ClaudeUsage.current_and_highest(pods, now, @fresh_s)
    {tokens, tok} = Tokens.read(state.tokens, pods, since(state.hist.last_at, now), now)
    hist = step(state.hist, readings, quotas, now, highest.seven_day, tokens)
    true = :ets.insert(state.table, {:history, hist})
    save(state.path, hist)
    %{state | hist: hist, tokens: tok}
  rescue
    e ->
      Logger.warning(
        "UsageHistory: reading FAILED (#{Exception.message(e)}) — this minute has no case"
      )

      state
  catch
    kind, value ->
      Logger.warning(
        "UsageHistory: reading FAILED (#{kind}: #{inspect(value)}) — this minute has no case"
      )

      state
  end

  defp list_pods, do: Fleet.Spawner.list_pods(timeout_ms: @pod_answer_ms)

  defp snapshot(%{pod_dir: dir}) when is_binary(dir), do: Snapshot.read(dir)
  defp snapshot(_pod), do: nil

  # ── A reading ──

  @doc "An empty history."
  @spec new() :: t()
  def new, do: %{last_at: nil, pods: %{}, minute: %{}, half_hour: %{}, cal: new_cal(nil)}

  defp new_cal(k), do: %{k: k, pct: nil, cum: 0.0, first: nil, last: nil}

  @doc """
  The history after a reading at `now` (epoch seconds): `readings` are the pods seen, each with
  its snapshot (`Snapshot.read/1`, nil when unreadable), `quotas` what `ClaudeUsage.current/2` read,
  `weekly` the weekly percentage the calibration reads (the highest of the fresh snapshots, nil
  when none is fresh), `tokens` what the pods' transcripts took since the previous reading
  (`Tokens.read/4`; nil when not read, and the reading's cases then get no tokens).
  """
  @spec step(t(), [reading()], ClaudeUsage.t(), integer(), 0..100 | nil, Tokens.counts() | nil) ::
          t()
  def step(hist, readings, quotas, now, weekly \\ nil, tokens \\ nil) do
    since = since(hist.last_at, now)

    {pods, spent} =
      readings
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.reduce({%{}, 0.0}, fn {id, snap}, {pods, spent} ->
        {sessions, d} = pod_step(Map.get(hist.pods, id), snap, since)
        pods = if sessions, do: Map.put(pods, id, sessions), else: pods
        {pods, spent + d}
      end)

    pcts = %{five_hour: pct(quotas, :five_hour), seven_day: pct(quotas, :seven_day)}

    %{
      last_at: now,
      pods: pods,
      minute: add(hist.minute, @minute, now, spent, pcts, tokens),
      half_hour: add(hist.half_hour, @half_hour, now, spent, pcts, tokens),
      cal: calibrate(hist.cal, since, spent, weekly)
    }
  end

  # ── The calibration ──

  # A reading after a gap: the cumul has a hole, the passages start over from this percentage.
  defp calibrate(cal, nil, _spent, weekly), do: %{new_cal(cal.k) | pct: pct_or_nil(weekly)}

  defp calibrate(%{pct: last_pct} = cal, _since, spent, weekly) do
    cal = %{cal | cum: cal.cum + spent}

    case pct_or_nil(weekly) do
      nil ->
        cal

      p when last_pct == nil ->
        %{cal | pct: p}

      p when p <= last_pct - @renewal_drop ->
        %{new_cal(cal.k) | pct: p, cum: cal.cum}

      p when p > last_pct ->
        passage = {p, cal.cum}
        measure(%{cal | pct: p, first: cal.first || passage, last: passage})

      _late_or_same ->
        cal
    end
  end

  defp pct_or_nil(p) when is_integer(p) and p in 0..100, do: p
  defp pct_or_nil(_p), do: nil

  defp measure(%{first: {p0, c0}, last: {p1, c1}} = cal) when c1 > c0 do
    k = (p1 - p0) / (c1 - c0)
    if k?(k), do: %{cal | k: k}, else: cal
  end

  defp measure(cal), do: cal

  # `k` is always the result of a `/`, so a float: only its bounds are checked.
  defp k?(k), do: k >= @min_k and k <= @max_k

  defp since(last, now) when is_integer(last) and now >= last and now - last <= @max_gap_s,
    do: last

  defp since(_last, _now), do: nil

  # A snapshot without a cost or a session id has no part, and leaves the pod's bases as they were.
  defp pod_step(sessions, %{session_id: sid, cost: %{usd: usd}} = snap, since)
       when is_binary(sid) and is_number(usd) do
    sessions = sessions || []

    d =
      case List.keyfind(sessions, sid, 0) do
        {^sid, last} when usd >= last -> usd - last
        _new_or_fallen -> fresh(snap, since)
      end

    {Enum.take([{sid, usd} | List.keydelete(sessions, sid, 0)], @max_sessions), d}
  end

  defp pod_step(sessions, _snap, _since), do: {sessions, 0.0}

  # The whole cumul, when the session began after the previous reading: no reading counted any of it.
  defp fresh(%{mtime: mtime, cost: %{usd: usd, total_ms: ms}}, since)
       when is_integer(since) and is_integer(mtime) and is_integer(ms) do
    if mtime - div(ms, 1000) >= since - 1, do: usd / 1, else: 0.0
  end

  defp fresh(_snap, _since), do: 0.0

  defp pct(quotas, key) do
    case Map.get(quotas, key) do
      %{pct: p} when is_integer(p) and p in 0..100 -> p
      _ -> nil
    end
  end

  # A case gets its tokens from the reading that opens it: a case opened without (by a server that
  # did not count them) never gets any — a part of its span would pass for the whole.
  defp add(ring, {span, _size} = shape, now, spent, pcts, tokens) do
    start = div(now, span) * span
    opened = pcts |> Map.put(:usd, spent) |> put_tokens(tokens)

    ring
    |> Map.update(start, opened, fn c ->
      %{
        c
        | usd: c.usd + spent,
          five_hour: pcts.five_hour || c.five_hour,
          seven_day: pcts.seven_day || c.seven_day
      }
      |> add_tokens(tokens)
    end)
    |> prune(shape, now)
  end

  defp put_tokens(c, tokens) when is_list(tokens), do: Map.put(c, :tokens, tokens)
  defp put_tokens(c, nil), do: c

  defp add_tokens(%{tokens: t} = c, tokens) when is_list(tokens),
    do: %{c | tokens: Enum.zip_with(t, tokens, &+/2)}

  defp add_tokens(c, _tokens), do: c

  # Only the cases of the window ending at `now`: the ring's size never depends on the uptime.
  defp prune(ring, {span, size}, now) do
    last = div(now, span) * span
    first = last - (size - 1) * span
    Map.filter(ring, fn {start, _c} -> start >= first and start <= last end)
  end

  # ── What the deck serves ──

  @doc """
  The two rings as of `now`, dense, oldest case first: `%{minute: r, half_hour: r, k: k}`, each
  ring `%{step, size, start, usd, five_hour, seven_day, tokens}` — `start` the first case's start,
  and four lists of `size` entries, nil for an empty case (or a percentage not read in it, or a
  case without tokens), a case's tokens `[input, cache_write, cache_read, output]` —, and `k` the
  points of the weekly quota per dollar, nil until two passages measured it.
  """
  @spec render(t(), integer()) :: %{minute: map(), half_hour: map(), k: float() | nil}
  def render(hist, now) do
    %{
      minute: ring_view(hist.minute, @minute, now),
      half_hour: ring_view(hist.half_hour, @half_hour, now),
      k: hist.cal.k
    }
  end

  defp ring_view(ring, {span, size}, now) do
    first = div(now, span) * span - (size - 1) * span
    cases = for i <- 0..(size - 1), do: Map.get(ring, first + i * span)

    %{
      step: span,
      size: size,
      start: first,
      usd: Enum.map(cases, &(&1 && Float.round(&1.usd / 1, 4))),
      five_hour: Enum.map(cases, &(&1 && &1.five_hour)),
      seven_day: Enum.map(cases, &(&1 && &1.seven_day)),
      tokens: Enum.map(cases, &(&1 && Map.get(&1, :tokens)))
    }
  end

  # ── The file ──

  @doc """
  The file's content for `hist`: the rings, the last reading and `k`, never the per-pod bases nor
  the passages. A case's tokens go in a list of their own beside its ring (`minute_tokens`,
  `half_hour_tokens`: `[start, input, cache_write, cache_read, output]`), so that a file of this
  version stays one a server of the previous version reads — it ignores them.
  """
  @spec encode(t()) :: String.t()
  def encode(hist) do
    Jason.encode!(%{
      "schema" => @schema,
      "last_at" => hist.last_at,
      "k" => hist.cal.k,
      "minute" => cases_out(hist.minute),
      "half_hour" => cases_out(hist.half_hour),
      "minute_tokens" => tokens_out(hist.minute),
      "half_hour_tokens" => tokens_out(hist.half_hour)
    })
  end

  defp cases_out(ring) do
    ring
    |> Enum.sort()
    |> Enum.map(fn {start, c} -> [start, c.usd, c.five_hour, c.seven_day] end)
  end

  defp tokens_out(ring) do
    for {start, %{tokens: t}} <- Enum.sort(ring), do: [start | t]
  end

  @doc """
  The history a file's content holds as of `now`: only the cases of the windows ending at `now`,
  each checked; an unreadable content is an empty history. The per-pod bases start empty, and the
  calibration starts over from the `k` kept (a file without one has none). A file without tokens
  (written before they were counted) has cases without tokens; a case's tokens without the case
  are not a file the server wrote.
  """
  @spec decode(binary(), integer()) :: {:ok, t()} | :error
  def decode(body, now) do
    with {:ok, %{"schema" => @schema} = json} <- Jason.decode(body),
         {:ok, last_at} <- last_at(json["last_at"]),
         {:ok, minute} <- cases_in(json["minute"], @minute),
         {:ok, half_hour} <- cases_in(json["half_hour"], @half_hour),
         {:ok, minute} <- tokens_in(json["minute_tokens"], minute),
         {:ok, half_hour} <- tokens_in(json["half_hour_tokens"], half_hour),
         {:ok, k} <- k_in(json["k"]) do
      {:ok,
       %{
         last_at: last_at,
         pods: %{},
         minute: prune(minute, @minute, now),
         half_hour: prune(half_hour, @half_hour, now),
         cal: new_cal(k)
       }}
    else
      _ -> :error
    end
  end

  defp k_in(nil), do: {:ok, nil}
  defp k_in(k) when is_number(k), do: if(k?(k / 1), do: {:ok, k / 1}, else: :error)
  defp k_in(_k), do: :error

  defp last_at(nil), do: {:ok, nil}
  defp last_at(t) when is_integer(t) and t > @epoch_floor and t < @epoch_ceiling, do: {:ok, t}
  defp last_at(_), do: :error

  defp cases_in(list, {span, size}) when is_list(list) and length(list) <= size do
    Enum.reduce_while(list, {:ok, %{}}, fn entry, {:ok, acc} ->
      case case_in(entry, span) do
        {:ok, start, c} -> {:cont, {:ok, Map.put(acc, start, c)}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp cases_in(_list, _shape), do: :error

  defp case_in([start, usd, fh, sd], span) do
    if start?(start, span) and usd?(usd) and pct?(fh) and pct?(sd),
      do: {:ok, start, %{usd: usd / 1, five_hour: fh, seven_day: sd}},
      else: :error
  end

  defp case_in(_entry, _span), do: :error

  defp tokens_in(nil, ring), do: {:ok, ring}

  defp tokens_in(list, ring) when is_list(list) and length(list) <= map_size(ring) do
    Enum.reduce_while(list, {:ok, ring}, fn entry, {:ok, acc} ->
      case token_in(entry, acc) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp tokens_in(_list, _ring), do: :error

  # A case's tokens, put in its case: a case the file does not hold has none to receive.
  defp token_in([start | [_, _, _, _] = t], ring) when is_map_key(ring, start) do
    if Enum.all?(t, &case_tokens?/1),
      do: {:ok, Map.update!(ring, start, &Map.put(&1, :tokens, t))},
      else: :error
  end

  defp token_in(_entry, _ring), do: :error

  defp case_tokens?(n), do: is_integer(n) and n >= 0 and n <= @max_case_tokens

  defp start?(s, span),
    do: is_integer(s) and s > @epoch_floor and s < @epoch_ceiling and rem(s, span) == 0

  defp usd?(u), do: is_number(u) and u >= 0 and u <= @max_usd

  defp pct?(nil), do: true
  defp pct?(p), do: is_integer(p) and p in 0..100

  defp load(path, now) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_file_bytes <-
           File.lstat(path),
         {:ok, body} <- File.read(path),
         {:ok, hist} <- decode(body, now) do
      hist
    else
      {:error, :enoent} ->
        new()

      other ->
        Logger.warning(
          "UsageHistory: #{path} unreadable (#{inspect(other)}) — the history starts empty"
        )

        new()
    end
  end

  defp save(path, hist) do
    tmp = "#{path}.tmp-#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, encode(hist), [:sync]),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      error ->
        _ = File.rm(tmp)

        Logger.warning(
          "UsageHistory: #{path} NOT saved (#{inspect(error)}) — a restart would lose this minute"
        )
    end
  end
end
