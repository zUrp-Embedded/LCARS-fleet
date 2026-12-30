defmodule Fleet.Observation.ClaudeUsage do
  @moduledoc """
  The human's Claude quotas — the weekly window and the five-hour one — as the deck shows them.

  Claude Code hands each `statusLine` run a JSON on stdin; `rate_limits.five_hour` and
  `rate_limits.seven_day` carry `used_percentage` and `resets_at` (epoch seconds). Every pod keeps
  the last one it saw in `<pod_dir>/.lcars/statusline.json` (`bin/pod_statusline.sh`). The quotas
  belong to the account, not the pod: for each window, the freshest snapshot that carries it wins.

  A window whose `resets_at` has passed is reported at 0 %: it rolled over since the snapshot, and
  the value it held no longer describes anything.

  ⚠ THE SNAPSHOT IS WRITTEN INSIDE THE POD, BY WHATEVER RUNS THERE — the agent included. It is read
  as untrusted input: a regular file only (a FIFO would hang the read, a link would aim it
  elsewhere), bounded in size and in time, and only bounded numbers come out of it.
  """

  require Logger

  @snapshot Path.join(".lcars", "statusline.json")
  @max_bytes 65_536
  @read_ms 300
  @windows [five_hour: "five_hour", seven_day: "seven_day"]
  # resets_at sanity: after 2020, before 2100 — anything else is not a timestamp Claude Code wrote.
  @epoch_floor 1_577_836_800
  @epoch_ceiling 4_102_444_800

  @type window :: %{pct: 0..100, resets_at: pos_integer()} | nil
  @type t :: %{five_hour: window(), seven_day: window()}

  @doc "The quotas read from the snapshots of `pods` (maps carrying `:pod_dir`), as of `now`."
  @spec current([map()], integer()) :: t()
  def current(pods, now \\ System.os_time(:second)) when is_list(pods) do
    pods |> Enum.flat_map(&snapshot/1) |> quotas(now)
  end

  @doc """
  What `current/2` reads, and with it, from the same read of the snapshots, the HIGHEST percentage
  of each window among the snapshots written in the last `fresh_s` seconds (nil when none is).

  The highest and not the freshest: the quota only grows within a window, and a pod whose status
  line has not run since the last point carries a value one point behind — the freshest snapshot
  may be that one. A window rolled over since a snapshot counts 0 % for it, as in `current/2`.
  """
  @spec current_and_highest([map()], integer(), non_neg_integer()) ::
          {t(), %{five_hour: 0..100 | nil, seven_day: 0..100 | nil}}
  def current_and_highest(pods, now, fresh_s) when is_list(pods) do
    snapshots = Enum.flat_map(pods, &snapshot/1)
    fresh = Enum.filter(snapshots, fn {mtime, _limits} -> mtime >= now - fresh_s end)

    highest =
      Map.new(@windows, fn {key, field} ->
        pcts = Enum.flat_map(fresh, &window_pct(&1, field, now))
        {key, Enum.max(pcts, fn -> nil end)}
      end)

    {quotas(snapshots, now), highest}
  end

  defp window_pct({mtime, limits}, field, now) do
    case window(Map.get(limits, field)) do
      nil -> []
      w -> [rolled({mtime, w}, now).pct]
    end
  end

  defp quotas(snapshots, now) do
    Map.new(@windows, fn {key, field} ->
      {key, freshest_window(snapshots, field, now)}
    end)
  end

  defp freshest_window(snapshots, field, now) do
    snapshots
    |> Enum.flat_map(fn {mtime, limits} ->
      case window(Map.get(limits, field)) do
        nil -> []
        w -> [{mtime, w}]
      end
    end)
    |> Enum.max_by(fn {mtime, _w} -> mtime end, fn -> nil end)
    |> rolled(now)
  end

  defp rolled(nil, _now), do: nil
  defp rolled({_mtime, %{resets_at: r} = w}, now) when r <= now, do: %{w | pct: 0}
  defp rolled({_mtime, w}, _now), do: w

  @doc false
  @spec window(term()) :: window()
  def window(%{"used_percentage" => p, "resets_at" => r})
      when is_number(p) and p >= 0 and p <= 100 and is_number(r) and r > @epoch_floor and
             r < @epoch_ceiling,
      do: %{pct: round(p), resets_at: trunc(r)}

  def window(_), do: nil

  defp snapshot(pod) do
    with dir when is_binary(dir) <- Map.get(pod, :pod_dir),
         path = Path.join(dir, @snapshot),
         {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}} when size <= @max_bytes <-
           File.lstat(path, time: :posix),
         {:ok, body} <- bounded_read(path),
         {:ok, %{"rate_limits" => %{} = limits}} <- Jason.decode(body) do
      [{mtime, limits}]
    else
      _ -> []
    end
  end

  # The lstat above and the open below are two steps: a FIFO swapped in between would block the open.
  # The read runs in a task the deck does not wait on past @read_ms.
  defp bounded_read(path) do
    task = Task.async(fn -> File.read(path) end)

    case Task.yield(task, @read_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, body}} when byte_size(body) <= @max_bytes ->
        {:ok, body}

      nil ->
        Logger.warning("ClaudeUsage: #{path} not read within #{@read_ms} ms — skipped")
        :error

      _ ->
        :error
    end
  end
end
