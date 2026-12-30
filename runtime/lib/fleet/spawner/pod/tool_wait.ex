defmodule Fleet.Spawner.Pod.ToolWait do
  @moduledoc """
  Reads from a session JSONL what its agent is waiting on. `Fleet.Spawner.Pod.Liveness` says what
  counts as a wait and what closes one; this module holds the forms and the read.

  **The forms belong to Claude Code's harness, not to this fleet** (read off its 2.1.318 binary),
  and may change with any version. A form not recognized here falls back on silence: a moved call
  whose text changed reads as a resolved call, which is the response deadline. A wait never lives
  past its bound, whatever is read: nothing here can make a pod immortal.

  **The read is incremental and capped.** A task outlives the tail of a session by far: a judge's
  session passes 800 KiB in two minutes, with 200 KiB lines. Each session keeps a cursor, in the
  process dictionary of its caller (the pod's own process, the only one to sample it; the cursor
  dies with the pod): a tick reads only the bytes written since the last one, and never more than
  `@read_cap_bytes`. A fresh cursor therefore starts from the last 16 MiB of a long session, about
  what a session writes over the longest bound: a task launched before that is missed, which is
  silence again, never a wait without end.
  """

  @read_cap_bytes 16 * 1024 * 1024

  # Compared around the cursor on each tick. A session is append-only, so this should never differ;
  # if it does, the file is not the one the cursor read, and it is read anew.
  @fingerprint_bytes 4096

  # The bound of a call, whatever its input says, so a hung tool cannot keep a pod alive past it:
  # Claude Code's own ceiling on a Bash call (`timeout` ≤ 600 s) for any tool but this fleet's;
  # a `mcp__*` call goes through the MCP bridge, whose read is bounded by its READ_TIMEOUT
  # (bin/fleet_mcp_stdio_bridge.py, 2100 s — above the 25 min one call of `ci_trial` or `run_probe`
  # waits before answering `pending`), moved to the background or not.
  @tool_wait_ceiling_ms 600_000
  @mcp_wait_ceiling_ms 2_100_000
  # A background Bash has no bound of its own: the deadline already admitted for the chief
  # (chief.yaml, `timeouts`), counted from the launch of its `tool_use`.
  @background_bash_ceiling_ms 1_800_000
  @tool_wait_grace_ms 60_000

  # Past the longest bound and its grace, neither a call nor a closure can matter any more.
  @memory_ms @mcp_wait_ceiling_ms + @tool_wait_grace_ms

  @cursors {__MODULE__, :cursors}

  @fresh %{offset: 0, fingerprint: nil, calls: %{}, closed: %{}}

  # Anchored on the start of the result: a `cat` of a document citing a form is no moved call.
  @mcp_moved ~r/\A(?:MCP\ tool\ "[^"\n]*"\ )?
    (?:is\ still\ running\ after\ \d+s\.\ It\ was|was)
    \ moved\ to\ the\ background\ as\ task\ ([\w-]+)/x
  @bash_moved ~r/\A(?:Command\ )?(?:
    running\ in\ background\ with\ ID:\ |
    (?:was\ )?manually\ backgrounded\ by\ user(?:\ with\ ID:\ )?|
    (?:was\ )?moved\ to\ the\ background\ \(ID:\ |
    did\ not\ complete\ within\ its\ \d+s\ timeout\ and\ was\ moved\ to\ the\ background\ \(ID:\ )
    ([\w-]*)/x

  # The ids are the head of the record: a `<result>` further down may cite another task.
  @notification ~r{\A<task-notification>\s*<task-id>([^<\s]+)</task-id>
    (?:\s*<tool-use-id>([^<\s]+)</tool-use-id>)?}x

  @doc false
  # The MCP bound, read by a witness against the bridge's own default (one value, two languages).
  @spec mcp_wait_ceiling_ms() :: pos_integer()
  def mcp_wait_ceiling_ms, do: @mcp_wait_ceiling_ms

  @doc """
  Advances the cursor of each session and tells whether any call is still waited on at `now` (ms):
  a `tool_use` without its result, or a task in the background without its notification, within
  its own bound plus a grace.
  """
  @spec waiting?([Path.t()], integer()) :: boolean()
  def waiting?(paths, now) do
    cursors = Process.get(@cursors, %{})

    advanced =
      Map.new(paths, fn path ->
        {path, path |> read_new(Map.get(cursors, path, @fresh), now) |> forget_old(now)}
      end)

    # Rebuilt from `paths`: the cursor of a session the pod left is dropped with it.
    Process.put(@cursors, advanced)

    Enum.any?(advanced, fn {_path, cursor} -> pending?(cursor, now) end)
  end

  defp pending?(%{calls: calls}, now) do
    Enum.any?(calls, fn {_id, call} -> now < call.started + call.bound + @tool_wait_grace_ms end)
  end

  defp forget_old(cursor, now) do
    %{
      cursor
      | calls: Map.filter(cursor.calls, fn {_id, call} -> now - call.started < @memory_ms end),
        closed: Map.filter(cursor.closed, fn {_key, at} -> now - at < @memory_ms end)
    }
  end

  # An unreadable tick changes nothing: what was read stays read, and its bounds keep running.
  defp read_new(path, cursor, now) do
    with {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, io} <- File.open(path, [:read, :binary, :raw]) do
      try do
        read_from(io, size, cursor, now)
      after
        File.close(io)
      end
    else
      _ -> cursor
    end
  end

  defp read_from(io, size, cursor, now) do
    kept = if same_file?(io, size, cursor), do: cursor, else: @fresh
    start = max(kept.offset, size - @read_cap_bytes)

    case pread(io, start, size - start) do
      "" ->
        kept

      chunk ->
        {records, consumed} = complete_records(chunk)
        offset = start + consumed
        read = Enum.reduce(records, kept, &absorb(&1, &2, now))
        %{read | offset: offset, fingerprint: fingerprint(io, offset)}
    end
  end

  defp same_file?(_io, _size, %{offset: 0}), do: true
  defp same_file?(_io, size, %{offset: offset}) when size < offset, do: false

  defp same_file?(io, _size, %{offset: offset, fingerprint: fingerprint}),
    do: fingerprint(io, offset) == fingerprint

  defp fingerprint(io, offset) do
    span = min(offset, @fingerprint_bytes)
    :erlang.phash2({pread(io, 0, span), pread(io, offset - span, span)})
  end

  defp pread(_io, _at, 0), do: ""

  defp pread(io, at, bytes) do
    case :file.pread(io, at, bytes) do
      {:ok, bin} when is_binary(bin) -> bin
      _ -> ""
    end
  end

  # A line cut by the cap decodes to nothing: its end alone is not an object. The last line stays
  # to be read whole next tick unless it already is a complete record.
  defp complete_records(chunk) do
    {lines, [last]} = chunk |> :binary.split("\n", [:global]) |> Enum.split(-1)
    records = Enum.flat_map(lines, &decode/1)

    case decode(last) do
      [] -> {records, byte_size(chunk) - byte_size(last)}
      record -> {records ++ record, byte_size(chunk)}
    end
  end

  defp decode(line) do
    case JSON.decode(line) do
      {:ok, %{} = record} -> [record]
      _ -> []
    end
  end

  # Only these structures are read. The same blocks and the same texts circulate quoted elsewhere
  # (`api-request-blob`, `system-reminder`, the output of a tool), where they prove nothing.
  defp absorb(%{"type" => type, "message" => %{"content" => blocks}} = record, cursor, now)
       when type in ["assistant", "user"] and is_list(blocks) do
    Enum.reduce(blocks, cursor, &absorb_block(&1, record, &2, now))
  end

  # The notification of a task, agent at rest.
  defp absorb(
         %{
           "type" => "user",
           "origin" => %{"kind" => "task-notification"},
           "message" => %{"content" => text}
         },
         cursor,
         now
       )
       when is_binary(text),
       do: notified(text, cursor, now)

  # The same, agent in mid-turn: no `user` record is written.
  defp absorb(
         %{
           "type" => "attachment",
           "attachment" => %{
             "type" => "queued_command",
             "commandMode" => "task-notification",
             "prompt" => text
           }
         },
         cursor,
         now
       )
       when is_binary(text),
       do: notified(text, cursor, now)

  # The same, in both cases.
  defp absorb(
         %{"type" => "queue-operation", "operation" => "enqueue", "content" => text},
         cursor,
         now
       )
       when is_binary(text),
       do: notified(text, cursor, now)

  defp absorb(_record, cursor, _now), do: cursor

  defp absorb_block(%{"type" => "tool_use", "id" => id} = block, record, cursor, now)
       when is_binary(id) do
    started = started_ms(record)

    if is_integer(started) and not is_map_key(cursor.closed, {:tool_use, id}) do
      # A start written in the future counts from the moment it is read, once: a line the pod
      # writes buys one bound, not forever.
      call = %{
        started: min(started, now),
        bound: call_bound(block),
        kind: call_kind(block),
        task: nil
      }

      %{cursor | calls: Map.put_new(cursor.calls, own(id), call)}
    else
      cursor
    end
  end

  defp absorb_block(%{"type" => "tool_result", "tool_use_id" => id} = block, record, cursor, now)
       when is_binary(id) do
    call = Map.get(cursor.calls, id)

    case call && moved_task(call.kind, record, block) do
      {:moved, task} -> moved(cursor, id, call, task, now)
      _ -> close(cursor, [{:tool_use, id}], now)
    end
  end

  defp absorb_block(_block, _record, cursor, _now), do: cursor

  # A notification may be written before the result announcing the move: the task is already over.
  defp moved(cursor, id, call, task, now) do
    if is_map_key(cursor.closed, {:task, task}) do
      close(cursor, [{:tool_use, id}], now)
    else
      waiting = %{call | bound: background_bound(call.kind), task: task && own(task)}
      %{cursor | calls: Map.put(cursor.calls, id, waiting)}
    end
  end

  defp background_bound(:mcp), do: @mcp_wait_ceiling_ms
  defp background_bound(:bash), do: @background_bash_ceiling_ms

  # The structured field first, when present: the harness says the command runs in the background,
  # or that this is the output of a finished one, whose text may cite a form (`cat` of a brief).
  defp moved_task(:bash, %{"toolUseResult" => %{"backgroundTaskId" => task}}, _block)
       when is_binary(task),
       do: {:moved, task}

  defp moved_task(:bash, %{"toolUseResult" => %{"stdout" => _}}, _block), do: nil
  defp moved_task(:bash, _record, block), do: moved_text(@bash_moved, block)
  defp moved_task(:mcp, _record, block), do: moved_text(@mcp_moved, block)
  defp moved_task(:other, _record, _block), do: nil

  defp moved_text(form, block) do
    case Regex.run(form, result_text(block), capture: :all_but_first) do
      [""] -> {:moved, nil}
      [task] -> {:moved, task}
      nil -> nil
    end
  end

  defp result_text(%{"content" => text}) when is_binary(text), do: text
  defp result_text(%{"content" => [%{"text" => text} | _]}) when is_binary(text), do: text
  defp result_text(_block), do: ""

  defp notified(text, cursor, now) do
    case Regex.run(@notification, text, capture: :all_but_first) do
      [task, tool_use] -> close(cursor, [{:task, task}, {:tool_use, tool_use}], now)
      [task] -> close(cursor, [{:task, task}], now)
      nil -> cursor
    end
  end

  # Remembered, not only applied: a call or a move written after its closure must not reopen it.
  defp close(cursor, keys, now) do
    keys = Enum.map(keys, fn {kind, id} -> {kind, own(id)} end)

    calls =
      Map.reject(cursor.calls, fn {id, call} ->
        {:tool_use, id} in keys or {:task, call.task} in keys
      end)

    closed = Enum.reduce(keys, cursor.closed, &Map.put(&2, &1, now))
    %{cursor | calls: calls, closed: closed}
  end

  # A decoded string is a slice of its chunk, up to 16 MiB: what the cursor keeps is not.
  defp own(id), do: :binary.copy(id)

  defp started_ms(%{"timestamp" => ts}) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp started_ms(_record), do: nil

  defp call_kind(%{"name" => "mcp__" <> _}), do: :mcp
  defp call_kind(%{"name" => "Bash"}), do: :bash
  defp call_kind(_block), do: :other

  defp call_bound(%{"name" => "mcp__" <> _}), do: @mcp_wait_ceiling_ms

  defp call_bound(%{"input" => %{"timeout" => ms}}) when is_integer(ms) and ms > 0,
    do: min(ms, @tool_wait_ceiling_ms)

  defp call_bound(_block), do: @tool_wait_ceiling_ms
end
