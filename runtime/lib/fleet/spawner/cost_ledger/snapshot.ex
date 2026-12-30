defmodule Fleet.Spawner.CostLedger.Snapshot do
  @moduledoc """
  Reads the cost a pod's CLI last showed its status line: `<pod_dir>/.lcars/statusline.json`, as
  `bin/pod_statusline.sh` keeps it — `session_id` and `cost` (`total_cost_usd`, the `/cost` figure,
  cumulated over the session; `total_duration_ms`, `total_api_duration_ms`, `total_lines_added`,
  `total_lines_removed`).

  ⚠ THE SNAPSHOT IS WRITTEN INSIDE THE POD, BY WHATEVER RUNS THERE — the agent included. Same rules
  as `Fleet.Observation.ClaudeUsage`: a regular file only (a FIFO would hang the read, a link would
  aim it elsewhere), bounded in size and in time. Only bounded numbers and a session id of UUID
  shape (`Fleet.Spawner.SessionId.cast/1`) come out of it; anything else reads as absent.
  """

  require Logger

  alias Fleet.Spawner.SessionId

  @snapshot Path.join(".lcars", "statusline.json")
  @max_bytes 65_536
  @read_ms 300

  # A session's dollars, milliseconds and lines stay far below these; above, the number is not one
  # the CLI wrote.
  @max_usd 1_000_000
  @max_count 1_000_000_000_000

  @type cost :: %{
          usd: float(),
          total_ms: non_neg_integer() | nil,
          api_ms: non_neg_integer() | nil,
          added: non_neg_integer() | nil,
          removed: non_neg_integer() | nil
        }
  @type t :: %{mtime: integer(), session_id: String.t() | nil, cost: cost() | nil}

  @doc """
  The snapshot of `pod_dir`, or nil when there is none that can be read within the bounds. A field
  that does not pass its bound is nil; a cost without a valid `total_cost_usd` is nil as a whole.
  """
  @spec read(Path.t()) :: t() | nil
  def read(pod_dir) when is_binary(pod_dir) do
    path = Path.join(pod_dir, @snapshot)

    with true <- Fleet.Slug.link_free_under?(path, pod_dir),
         {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}} when size <= @max_bytes <-
           File.lstat(path, time: :posix),
         {:ok, body} <- bounded_read(path),
         {:ok, %{} = json} <- Jason.decode(body) do
      %{mtime: mtime, session_id: session_id(json["session_id"]), cost: cost(json["cost"])}
    else
      _ -> nil
    end
  end

  defp session_id(sid) do
    case SessionId.cast(sid) do
      {:ok, uuid} -> uuid
      {:error, _} -> nil
    end
  end

  defp cost(%{"total_cost_usd" => usd} = c)
       when is_number(usd) and usd >= 0 and usd <= @max_usd do
    %{
      usd: usd / 1,
      total_ms: count(c["total_duration_ms"]),
      api_ms: count(c["total_api_duration_ms"]),
      added: count(c["total_lines_added"]),
      removed: count(c["total_lines_removed"])
    }
  end

  defp cost(_), do: nil

  defp count(n) when is_number(n) and n >= 0 and n <= @max_count, do: trunc(n)
  defp count(_), do: nil

  # The lstat above and the open below are two steps: a FIFO swapped in between would block the
  # open. The read runs in a task nobody waits on past @read_ms.
  defp bounded_read(path) do
    task = Task.async(fn -> File.read(path) end)

    case Task.yield(task, @read_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, body}} when byte_size(body) <= @max_bytes ->
        {:ok, body}

      nil ->
        Logger.warning("CostLedger: #{path} not read within #{@read_ms} ms — read as absent")
        :error

      _ ->
        :error
    end
  end
end
