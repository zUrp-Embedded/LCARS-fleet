defmodule Fleet.Observation.UsageHistoryTest do
  @moduledoc """
  The usage history the deck draws under a quota gauge: what each reading counts (never negative,
  never twice), two rings of fixed size, a file that survives a restart without inventing a case,
  and snapshots read as untrusted input.
  """
  use ExUnit.Case, async: true

  alias Fleet.Observation.UsageHistory

  @t0 1_800_000_000
  @a "11111111-1111-4111-8111-111111111111"
  @b "22222222-2222-4222-8222-222222222222"
  @c "33333333-3333-4333-8333-333333333333"
  @quotas %{five_hour: %{pct: 15, resets_at: @t0 + 3_600}, seven_day: %{pct: 91, resets_at: @t0}}

  # A snapshot as `CostLedger.Snapshot.read/1` gives it: written at `mtime`, by a session `age` old.
  defp snap(sid, usd, mtime, age),
    do: %{mtime: mtime, session_id: sid, cost: %{usd: usd / 1, total_ms: age * 1_000}}

  # Readings, one a minute from @t0: each a list of {pod_id, snapshot}.
  defp run(readings) do
    readings
    |> Enum.with_index()
    |> Enum.reduce(UsageHistory.new(), fn {r, i}, h ->
      UsageHistory.step(h, r, @quotas, @t0 + 60 * i)
    end)
  end

  defp minute(hist, now), do: hist.minute[div(now, 60) * 60]
  defp spent(hist, now), do: minute(hist, now).usd

  describe "a reading counts what each pod spent since the previous one" do
    test "the first reading of all is only a base: what a pod shows was spent before" do
      hist = run([[{"p", snap(@a, 300, @t0, 7_200)}]])
      assert spent(hist, @t0) == 0.0
    end

    test "same session, cumul up: the difference, in both rings" do
      hist =
        run([
          [{"p", snap(@a, 10, @t0, 3_600)}],
          [{"p", snap(@a, 12.5, @t0 + 60, 3_660)}],
          [{"p", snap(@a, 13, @t0 + 120, 3_720)}]
        ])

      assert spent(hist, @t0 + 60) == 2.5
      assert spent(hist, @t0 + 120) == 0.5
      assert hist.half_hour[@t0].usd == 3.0
    end

    test "a pod that appears: a session born since the previous reading counts whole, an older one is a base" do
      hist =
        run([
          [{"old", snap(@a, 10, @t0, 3_600)}],
          [
            {"old", snap(@a, 10, @t0, 3_600)},
            # born 40 s ago, 20 s after the previous reading: no reading saw any of its $1.5
            {"new", snap(@b, 1.5, @t0 + 60, 40)},
            # already running 2 h ago, resumed or unseen: its $80 were spent before
            {"resumed", snap(@c, 80, @t0 + 60, 7_200)}
          ]
        ])

      assert spent(hist, @t0 + 60) == 1.5
    end

    test "a new session or a /clear: never negative, the old cumul never subtracted nor counted again" do
      hist =
        run([
          [{"p", snap(@a, 40, @t0, 3_600)}],
          [{"p", snap(@b, 0.75, @t0 + 60, 30)}],
          [{"p", snap(@b, 1.25, @t0 + 120, 90)}]
        ])

      assert spent(hist, @t0 + 60) == 0.75
      assert spent(hist, @t0 + 120) == 0.5
    end

    test "a cumul that falls under the same id: never negative; counted from zero only when the session restarted since" do
      fresh =
        run([
          [{"p", snap(@a, 40, @t0, 3_600)}],
          [{"p", snap(@a, 0.5, @t0 + 60, 20)}],
          [{"p", snap(@a, 1.5, @t0 + 120, 80)}]
        ])

      assert spent(fresh, @t0 + 60) == 0.5
      assert spent(fresh, @t0 + 120) == 1.0

      # A fall the snapshot does not date as a restart: a base, not a refund nor a guess.
      undated =
        run([
          [{"p", snap(@a, 40, @t0, 3_600)}],
          [{"p", snap(@a, 30, @t0 + 60, 3_660)}],
          [{"p", snap(@a, 31, @t0 + 120, 3_720)}]
        ])

      assert spent(undated, @t0 + 60) == 0.0
      assert spent(undated, @t0 + 120) == 1.0
    end

    test "a session this pod showed before (conversations alternating) counts from ITS last cumul" do
      hist =
        run([
          [{"p", snap(@a, 10, @t0, 3_600)}],
          [{"p", snap(@b, 3, @t0 + 60, 50)}],
          [{"p", snap(@a, 12, @t0 + 120, 3_720)}],
          [{"p", snap(@b, 4, @t0 + 180, 170)}]
        ])

      assert Enum.map([60, 120, 180], &spent(hist, @t0 + &1)) == [3.0, 2.0, 1.0]
    end

    test "a pod that disappears takes its bases; back with the same cumul, it counts nothing twice" do
      hist =
        run([
          [{"p", snap(@a, 10, @t0, 3_600)}],
          [{"p", snap(@a, 12, @t0 + 60, 3_660)}],
          [],
          [{"p", snap(@a, 15, @t0 + 180, 3_780)}],
          [{"p", snap(@a, 16, @t0 + 240, 3_840)}]
        ])

      assert Enum.map([60, 120, 180, 240], &spent(hist, @t0 + &1)) == [2.0, 0.0, 0.0, 1.0]
      assert Map.keys(hist.pods) == ["p"]
    end

    test "an unreadable snapshot has no part, and the pod's base waits for the next one" do
      hist =
        run([
          [{"p", snap(@a, 10, @t0, 3_600)}, {"q", snap(@b, 5, @t0, 3_600)}],
          [{"p", nil}, {"q", snap(@b, 6, @t0 + 60, 3_660)}],
          [{"p", %{mtime: @t0 + 120, session_id: @a, cost: nil}}, {"q", snap(@b, 6, @t0, 1)}],
          [{"p", snap(@a, 13, @t0 + 180, 3_780)}]
        ])

      assert Enum.map([60, 120, 180], &spent(hist, @t0 + &1)) == [1.0, 0.0, 3.0]
    end

    test "after a gap longer than a reading or two, no session is taken as born since" do
      hist = run([[{"p", snap(@a, 10, @t0, 3_600)}]])
      later = @t0 + 600
      hist = UsageHistory.step(hist, [{"n", snap(@b, 2, later, 100)}], @quotas, later)
      assert spent(hist, later) == 0.0
    end

    test "a case keeps the quota percentages read last in it, and the dollars of all its readings" do
      hist =
        UsageHistory.new()
        |> UsageHistory.step([{"p", snap(@a, 1, @t0, 3_600)}], @quotas, @t0)
        |> UsageHistory.step([{"p", snap(@a, 2, @t0 + 20, 3_620)}], @quotas, @t0 + 20)
        |> UsageHistory.step(
          [{"p", snap(@a, 4, @t0 + 40, 3_640)}],
          %{five_hour: %{pct: 16, resets_at: @t0 + 3_600}, seven_day: nil},
          @t0 + 40
        )

      assert minute(hist, @t0) == %{usd: 3.0, five_hour: 16, seven_day: 91}
      assert hist.half_hour[@t0] == %{usd: 3.0, five_hour: 16, seven_day: 91}
    end
  end

  describe "two rings of fixed size" do
    test "300 cases of a minute and 336 of half an hour, whatever the uptime" do
      readings = for i <- 0..(9 * 24 * 60), do: [{"p", snap(@a, i, @t0 + 60 * i, 3_600 + 60 * i)}]
      hist = run(readings)
      now = @t0 + 60 * 9 * 24 * 60

      assert map_size(hist.minute) == 300
      assert map_size(hist.half_hour) == 336

      view = UsageHistory.render(hist, now)
      assert %{step: 60, size: 300, start: start} = view.minute
      assert start == now - 299 * 60
      assert length(view.minute.usd) == 300 and Enum.all?(view.minute.usd, &(&1 == 1.0))
      assert %{step: 1_800, size: 336} = view.half_hour
      assert length(view.half_hour.usd) == 336 and length(view.half_hour.seven_day) == 336
      assert List.last(view.half_hour.usd) == 1.0
      assert Enum.at(view.half_hour.usd, 334) == 30.0
    end

    test "a case where no reading ran is empty (nil), not zero" do
      hist = run([[{"p", snap(@a, 1, @t0, 3_600)}], [{"p", snap(@a, 2, @t0 + 60, 3_660)}]])
      view = UsageHistory.render(hist, @t0 + 600)

      assert Enum.take(view.minute.usd, -11) ==
               [0.0, 1.0, nil, nil, nil, nil, nil, nil, nil, nil, nil]

      assert Enum.slice(view.minute.seven_day, -11, 2) == [91, 91]
      assert Enum.count(view.minute.usd, &is_nil/1) == 298
    end
  end

  # Ticket #460: the bars of the deck in % of the weekly quota, through k (points per dollar)
  # measured on the passages of the weekly quota from one point to the next.
  describe "the calibration" do
    # Readings a minute apart from minute `i0`, one pod in one long session: each `{cumul $, weekly %}`.
    defp cal_run(hist, i0, points) do
      points
      |> Enum.with_index(i0)
      |> Enum.reduce(hist, fn {{usd, weekly}, i}, h ->
        t = @t0 + 60 * i
        UsageHistory.step(h, [{"p", snap(@a, usd, t, 7_200 + 60 * i)}], @quotas, t, weekly)
      end)
    end

    # 2 $ a minute from 7 $, and 1 point of the weekly quota per 50 $ from 40 %: k = 0.02.
    defp steady(from, to), do: for(i <- from..to, do: {7 + 2 * i, 40 + div(7 + 2 * i, 50)})

    test "k = points gained / dollars spent between the first and the last passage" do
      # minute 22 is the first passage (41 %): one passage, no k yet
      one = cal_run(UsageHistory.new(), 0, steady(0, 30))
      assert {41, _} = one.cal.first
      assert one.cal.k == nil
      assert UsageHistory.render(one, @t0 + 60 * 30).k == nil

      hist = cal_run(one, 31, steady(31, 300))
      assert {41, _} = hist.cal.first
      assert {52, _} = hist.cal.last
      assert_in_delta hist.cal.k, 0.02, 0.002
      assert UsageHistory.render(hist, @t0 + 60 * 300).k == hist.cal.k
    end

    test "a snapshot one point late, downward, neither drops nor restarts the calibration" do
      before = cal_run(UsageHistory.new(), 0, steady(0, 100))
      assert {41, _} = before.cal.first
      k = before.cal.k
      assert is_float(k)

      # minute 101: the others say 44 %, the snapshot read says 43 %, late on them
      {usd, 44} = hd(steady(101, 101))
      late = cal_run(before, 101, [{usd, 43}])
      assert late.cal.first == before.cal.first and late.cal.k == k

      # back to 44 %: not a passage, the point was passed before
      again = cal_run(late, 102, steady(102, 102))
      assert again.cal.last == before.cal.last and again.cal.k == k

      assert cal_run(again, 103, steady(103, 300)).cal ==
               cal_run(before, 101, steady(101, 300)).cal
    end

    test "a renewal (back 5 points or more) restarts the passages; the last k stays served" do
      hist = cal_run(UsageHistory.new(), 0, steady(0, 300))
      assert_in_delta hist.cal.k, 0.02, 0.002

      # renewed at minute 301: 0 %, then 1 point per 25 $ (k = 0.04) at 2 $ a minute
      renewed = for i <- 301..600, do: {7 + 2 * i, div(2 * (i - 301), 25)}
      first_new = cal_run(hist, 301, Enum.take(renewed, 20))
      assert {1, _} = first_new.cal.first
      assert first_new.cal.last == first_new.cal.first
      assert first_new.cal.k == hist.cal.k
      assert UsageHistory.render(first_new, @t0 + 60 * 320).k == hist.cal.k

      after_renewal = cal_run(hist, 301, renewed)
      assert {1, _} = after_renewal.cal.first
      assert_in_delta after_renewal.cal.k, 0.04, 0.004
    end

    test "a reading that resumes after a stop restarts the passages: its cumul has a hole" do
      hist = cal_run(UsageHistory.new(), 0, steady(0, 100))
      k = hist.cal.k
      assert {41, _} = hist.cal.first

      # nothing read from minute 101 to 109: the reading of minute 110 resumes after the gap
      resumed = cal_run(hist, 110, steady(110, 110))
      assert resumed.cal.first == nil and resumed.cal.last == nil
      assert resumed.cal.k == k

      later = cal_run(resumed, 111, steady(111, 300))
      assert {p0, _} = later.cal.first
      assert p0 > elem(hd(steady(110, 110)), 1)
      assert_in_delta later.cal.k, 0.02, 0.002
    end

    test "a k outside its bounds is never kept: a point over a few cents is not a measure" do
      # 3 points gained over 0.01 $: k = 300, out of bounds
      hist = cal_run(UsageHistory.new(), 0, [{10, 50}, {10, 51}, {10.01, 54}])
      assert {51, _} = hist.cal.first
      assert {54, _} = hist.cal.last
      assert hist.cal.k == nil
    end
  end

  describe "the file" do
    @describetag :tmp_dir

    defp start(path, now, pods) do
      table = :"usage_history_#{System.unique_integer([:positive])}"

      pid =
        start_supervised!(
          {UsageHistory,
           name: table,
           table: table,
           path: path,
           interval_ms: 3_600_000,
           now_fun: fn -> Agent.get(now, & &1) end,
           pods_fun: fn -> Agent.get(pods, & &1) end},
          id: table
        )

      {pid, table}
    end

    defp statusline(dir, sid, usd, mtime, extra \\ %{}) do
      File.mkdir_p!(Path.join(dir, ".lcars"))
      path = Path.join(dir, ".lcars/statusline.json")

      body =
        Map.merge(
          %{
            "session_id" => sid,
            "cost" => %{"total_cost_usd" => usd, "total_duration_ms" => 3_600_000},
            "rate_limits" => %{
              "seven_day" => %{"used_percentage" => 91, "resets_at" => @t0 + 86_400}
            }
          },
          extra
        )

      File.write!(path, Jason.encode!(body))
      File.touch!(path, mtime)
    end

    test "it survives a restart: the cases of the stop are empty, none invented, nothing counted twice",
         %{tmp_dir: tmp} do
      path = Path.join(tmp, "state/usage-history.json")
      pod_dir = Path.join(tmp, "pod")
      {:ok, now} = Agent.start_link(fn -> @t0 end)
      {:ok, pods} = Agent.start_link(fn -> [%{pod_id: "p", pod_dir: pod_dir}] end)

      {pid, table} = start(path, now, pods)
      statusline(pod_dir, @a, 10, @t0)
      :ok = UsageHistory.read_now(pid)
      statusline(pod_dir, @a, 12, @t0 + 60)
      Agent.update(now, fn _ -> @t0 + 60 end)
      :ok = UsageHistory.read_now(pid)
      before = File.read!(path)
      stop_supervised!(table)

      # An hour later the pod still runs the same session: what it spent meanwhile is not counted.
      restart = @t0 + 3_600
      Agent.update(now, fn _ -> restart end)
      {pid, table} = start(path, now, pods)

      assert {:ok, view} = UsageHistory.view(table, restart)
      assert length(view.minute.usd) == 300 and length(view.half_hour.usd) == 336
      kept = Enum.take(view.minute.usd, -61)
      assert Enum.take(kept, 2) == [0.0, 2.0]
      assert Enum.all?(Enum.drop(kept, 2), &is_nil/1)
      assert Enum.take(view.half_hour.usd, -3) == [2.0, nil, nil]

      statusline(pod_dir, @a, 30, restart)
      :ok = UsageHistory.read_now(pid)
      statusline(pod_dir, @a, 31, restart + 60)
      Agent.update(now, fn _ -> restart + 60 end)
      :ok = UsageHistory.read_now(pid)

      assert {:ok, view} = UsageHistory.view(table, restart + 60)
      assert Enum.take(view.minute.usd, -2) == [0.0, 1.0]
      assert Enum.count(view.minute.usd, &(&1 != nil)) == 4
      assert File.read!(path) != before
      assert byte_size(File.read!(path)) < 1_000
    end

    test "k survives a restart of the runtime, the passages start over", %{tmp_dir: tmp} do
      path = Path.join(tmp, "state/usage-history.json")
      pod_dir = Path.join(tmp, "pod")
      {:ok, now} = Agent.start_link(fn -> @t0 end)
      {:ok, pods} = Agent.start_link(fn -> [%{pod_id: "p", pod_dir: pod_dir}] end)
      {pid, table} = start(path, now, pods)

      # 2 $ a minute, 1 point of the weekly quota per 50 $: k = 0.02
      for i <- 0..200 do
        t = @t0 + 60 * i
        usd = 7 + 2 * i
        weekly = %{"used_percentage" => 40 + div(usd, 50), "resets_at" => @t0 + 8 * 86_400}
        Agent.update(now, fn _ -> t end)
        statusline(pod_dir, @a, usd, t, %{"rate_limits" => %{"seven_day" => weekly}})
        :ok = UsageHistory.read_now(pid)
      end

      assert {:ok, %{k: k}} = UsageHistory.view(table, @t0 + 60 * 200)
      assert_in_delta k, 0.02, 0.002
      assert Jason.decode!(File.read!(path))["k"] == k
      stop_supervised!(table)

      restart = @t0 + 60 * 230
      Agent.update(now, fn _ -> restart end)
      {pid, table} = start(path, now, pods)
      assert {:ok, %{k: ^k}} = UsageHistory.view(table, restart)

      :ok = UsageHistory.read_now(pid)
      assert {:ok, %{k: ^k}} = UsageHistory.view(table, restart)
    end

    test "the file keeps k only bounded: a k that is not a measure is not a file the server wrote" do
      file = fn k ->
        Jason.encode!(%{
          "schema" => 1,
          "last_at" => @t0,
          "k" => k,
          "minute" => [],
          "half_hour" => []
        })
      end

      assert {:ok, %{cal: %{k: 0.02, first: nil, last: nil, pct: nil}}} =
               UsageHistory.decode(file.(0.02), @t0)

      assert {:ok, %{cal: %{k: nil}}} = UsageHistory.decode(file.(nil), @t0)

      for bad <- [0, -0.02, 1.0e-9, 101, "0.02", true, [0.02]] do
        assert UsageHistory.decode(file.(bad), @t0) == :error, "accepted k = #{inspect(bad)}"
      end
    end

    test "the file holds the rings and the last reading, never a pod's bases nor its session" do
      hist = run([[{"pod-secret-id", snap(@a, 1, @t0, 3_600)}]])
      body = UsageHistory.encode(hist)

      refute body =~ "pod-secret-id"
      refute body =~ @a
      assert {:ok, back} = UsageHistory.decode(body, @t0)
      assert back == %{hist | pods: %{}}
    end

    test "a file that is not one the server wrote is an empty history" do
      ok = fn minute ->
        Jason.encode!(%{"schema" => 1, "last_at" => @t0, "minute" => minute, "half_hour" => []})
      end

      head = fn schema, last_at ->
        Jason.encode!(%{
          "schema" => schema,
          "last_at" => last_at,
          "minute" => [],
          "half_hour" => []
        })
      end

      assert {:ok, _} = UsageHistory.decode(ok.([[@t0, 1.5, 15, 91]]), @t0)

      for bad <- [
            ok.([[@t0 + 1, 1.5, 15, 91]]),
            ok.([[@t0, -1, 15, 91]]),
            ok.([[@t0, 2.0e9, 15, 91]]),
            ok.([[@t0, 1.5, 101, 91]]),
            ok.([[@t0, 1.5, 15.5, 91]]),
            ok.([[@t0, "1.5", 15, 91]]),
            ok.([[@t0, 1.5, 15]]),
            ok.(for(i <- 0..300, do: [@t0 + 60 * i, 1, nil, nil])),
            ok.(%{}),
            head.(2, @t0),
            head.(1, "now"),
            "not json"
          ] do
        assert UsageHistory.decode(bad, @t0) == :error, "accepted #{bad}"
      end
    end

    @tag :capture_log
    test "the server starts empty on a file it cannot read", %{tmp_dir: tmp} do
      path = Path.join(tmp, "usage-history.json")
      File.write!(path, "{\"schema\": 1, \"minute\": 12}")
      {:ok, now} = Agent.start_link(fn -> @t0 end)
      {:ok, pods} = Agent.start_link(fn -> [] end)

      {_pid, table} = start(path, now, pods)
      assert {:ok, view} = UsageHistory.view(table, @t0)
      assert Enum.all?(view.minute.usd, &is_nil/1)
    end

    test "only bounded numbers of a snapshot reach a case: an unbounded cost or a foreign id has no part",
         %{tmp_dir: tmp} do
      {:ok, now} = Agent.start_link(fn -> @t0 end)
      dirs = for n <- ~w(good huge foreign link), do: Path.join(tmp, n)
      listed = Enum.map(dirs, &%{pod_id: Path.basename(&1), pod_dir: &1})
      {:ok, pods} = Agent.start_link(fn -> listed end)
      [good, huge, foreign, link] = dirs

      {pid, table} = start(Path.join(tmp, "h.json"), now, pods)
      statusline(good, @a, 1, @t0)
      statusline(huge, @b, 1, @t0)
      statusline(foreign, "../../etc/passwd", 1, @t0)
      File.mkdir_p!(Path.join(link, ".lcars"))
      target = Path.join(good, ".lcars/statusline.json")
      File.ln_s!(target, Path.join(link, ".lcars/statusline.json"))
      :ok = UsageHistory.read_now(pid)

      statusline(good, @a, 2, @t0 + 60)
      statusline(huge, @b, 5.0e7, @t0 + 60)
      statusline(foreign, "../../etc/passwd", 9, @t0 + 60)
      Agent.update(now, fn _ -> @t0 + 60 end)
      :ok = UsageHistory.read_now(pid)

      assert {:ok, view} = UsageHistory.view(table, @t0 + 60)
      assert Enum.take(view.minute.usd, -2) == [0.0, 1.0]
      assert Enum.take(view.minute.seven_day, -1) == [91]
      refute Jason.encode!(view) =~ tmp
    end
  end

  # Ticket #494: each case carries the tokens the pods consumed during it, beside its dollars.
  describe "the tokens of a case" do
    test "a case adds the tokens of its readings; the half-hour ring too" do
      hist =
        UsageHistory.new()
        |> UsageHistory.step([], @quotas, @t0, nil, [1, 10, 100, 2])
        |> UsageHistory.step([], @quotas, @t0 + 20, nil, [0, 5, 50, 1])
        |> UsageHistory.step([], @quotas, @t0 + 60, nil, [3, 0, 0, 0])

      assert minute(hist, @t0).tokens == [1, 15, 150, 3]
      assert minute(hist, @t0 + 60).tokens == [3, 0, 0, 0]
      assert hist.half_hour[@t0].tokens == [4, 15, 150, 3]
      assert minute(hist, @t0).usd == 0.0
    end

    test "a case opened without tokens never gets any: a part of its span would pass for the whole" do
      hist =
        UsageHistory.new()
        |> UsageHistory.step([], @quotas, @t0)
        |> UsageHistory.step([], @quotas, @t0 + 20, nil, [1, 1, 1, 1])
        |> UsageHistory.step([], @quotas, @t0 + 60, nil, [2, 2, 2, 2])

      refute Map.has_key?(minute(hist, @t0), :tokens)
      refute Map.has_key?(hist.half_hour[@t0], :tokens)
      assert minute(hist, @t0 + 60).tokens == [2, 2, 2, 2]
    end

    test "the deck's view: a list of tokens per ring, nil for an empty case or one without tokens" do
      hist =
        UsageHistory.new()
        |> UsageHistory.step([], @quotas, @t0)
        |> UsageHistory.step([], @quotas, @t0 + 60, nil, [1, 2, 3, 4])

      view = UsageHistory.render(hist, @t0 + 120)
      assert length(view.minute.tokens) == 300 and length(view.half_hour.tokens) == 336
      assert Enum.take(view.minute.tokens, -3) == [nil, [1, 2, 3, 4], nil]
      assert List.last(view.half_hour.tokens) == nil
      assert Enum.take(view.minute.usd, -3) == [0.0, 0.0, nil]
    end

    test "the file keeps the tokens beside the rings, which stay as a previous server reads them" do
      hist =
        UsageHistory.new()
        |> UsageHistory.step([], @quotas, @t0)
        |> UsageHistory.step([], @quotas, @t0 + 60, nil, [1, 2, 3, 4])

      body = UsageHistory.encode(hist)
      json = Jason.decode!(body)
      assert json["schema"] == 1
      assert Enum.all?(json["minute"] ++ json["half_hour"], &(length(&1) == 4))
      assert json["minute_tokens"] == [[@t0 + 60, 1, 2, 3, 4]]
      assert json["half_hour_tokens"] == []
      assert {:ok, back} = UsageHistory.decode(body, @t0 + 60)
      assert back == %{hist | pods: %{}}
    end

    test "a file of the previous version, without tokens, reloads: its cases have none" do
      body =
        Jason.encode!(%{
          "schema" => 1,
          "last_at" => @t0 + 60,
          "k" => 0.02,
          "minute" => [[@t0, 1.5, 15, 91], [@t0 + 60, 0.5, nil, 91]],
          "half_hour" => [[@t0, 2.0, 15, 91]]
        })

      assert {:ok, hist} = UsageHistory.decode(body, @t0 + 60)
      assert minute(hist, @t0) == %{usd: 1.5, five_hour: 15, seven_day: 91}
      assert hist.cal.k == 0.02
      view = UsageHistory.render(hist, @t0 + 60)
      assert Enum.take(view.minute.usd, -2) == [1.5, 0.5]
      assert Enum.take(view.minute.tokens, -2) == [nil, nil]

      # Its next reading keeps the case it opened without tokens, and the next case has them.
      hist = UsageHistory.step(hist, [], @quotas, @t0 + 120, nil, [1, 0, 0, 0])
      refute Map.has_key?(minute(hist, @t0 + 60), :tokens)
      assert minute(hist, @t0 + 120).tokens == [1, 0, 0, 0]
    end

    test "tokens that are not a case's bounded counters are not a file the server wrote" do
      file = fn tokens ->
        Jason.encode!(%{
          "schema" => 1,
          "last_at" => @t0,
          "minute" => [[@t0, 1.5, 15, 91]],
          "half_hour" => [],
          "minute_tokens" => tokens
        })
      end

      assert {:ok, %{minute: %{@t0 => %{tokens: [1, 2, 3, 4]}}}} =
               UsageHistory.decode(file.([[@t0, 1, 2, 3, 4]]), @t0)

      for bad <- [
            [[@t0 + 60, 1, 2, 3, 4]],
            [[@t0, 1, 2, 3]],
            [[@t0, 1, 2, 3, 4, 5]],
            [[@t0, -1, 2, 3, 4]],
            [[@t0, 1.5, 2, 3, 4]],
            [[@t0, "1", 2, 3, 4]],
            [[@t0, 1_000_000_000_000_001, 0, 0, 0]],
            [[@t0, 1, 2, 3, 4], [@t0, 1, 2, 3, 4]],
            %{"0" => 1},
            "x"
          ] do
        assert UsageHistory.decode(file.(bad), @t0) == :error, "accepted #{inspect(bad)}"
      end
    end

    @tag :tmp_dir
    test "the server counts the pods' transcripts into the case of each reading",
         %{tmp_dir: tmp} do
      path = Path.join(tmp, "state/usage-history.json")
      pod_dir = Path.join(tmp, "pod")
      log = Path.join([pod_dir, ".claude", "projects", "-w", "s.jsonl"])
      {:ok, now} = Agent.start_link(fn -> @t0 end)
      {:ok, pods} = Agent.start_link(fn -> [%{pod_id: "p", pod_dir: pod_dir}] end)

      line = fn id, ts, u ->
        Jason.encode!(%{
          "type" => "assistant",
          "requestId" => "req-" <> id,
          "timestamp" => DateTime.to_iso8601(DateTime.from_unix!(ts)),
          "message" => %{"id" => id, "usage" => u}
        }) <> "\n"
      end

      append = fn body, ts ->
        File.mkdir_p!(Path.dirname(log))
        File.write!(log, body, [:append])
        File.touch!(log, ts)
      end

      statusline(pod_dir, @a, 10, @t0)
      append.(line.("before", @t0 - 10, %{"input_tokens" => 999}), @t0 - 10)
      {pid, table} = start(path, now, pods)
      :ok = UsageHistory.read_now(pid)

      u = %{
        "input_tokens" => 2,
        "cache_creation_input_tokens" => 300,
        "cache_read_input_tokens" => 40_000,
        "output_tokens" => 50
      }

      append.(line.("m1", @t0 + 30, u) <> line.("m1", @t0 + 31, u), @t0 + 31)
      statusline(pod_dir, @a, 12, @t0 + 60)
      Agent.update(now, fn _ -> @t0 + 60 end)
      :ok = UsageHistory.read_now(pid)

      assert {:ok, view} = UsageHistory.view(table, @t0 + 60)
      assert Enum.take(view.minute.tokens, -2) == [[0, 0, 0, 0], [2, 300, 40_000, 50]]
      assert Enum.take(view.minute.usd, -2) == [0.0, 2.0]
      assert List.last(view.half_hour.tokens) == [2, 300, 40_000, 50]
      assert view.bars == :tokens
      assert Jason.decode!(Jason.encode!(view))["bars"] == "tokens"
      refute Jason.encode!(view) =~ "m1"

      assert Jason.decode!(File.read!(path))["minute_tokens"] ==
               [[@t0, 0, 0, 0, 0], [@t0 + 60, 2, 300, 40_000, 50]]
    end
  end

  test "no server, no table: the history is unavailable, not empty" do
    assert UsageHistory.view(:"no_such_table_#{System.unique_integer([:positive])}", @t0) ==
             :unavailable
  end
end
