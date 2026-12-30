defmodule Fleet.Spawner.Pod.InputTaken do
  @moduledoc """
  Whether an input the kick loop typed (`engage`, `wake`) has been taken by the pod's harness,
  read from the session JSONL. `Pod` stops the loop on it: typed again while the turn it started
  runs, the same input is only queued behind it and handed to the agent in a block afterwards.
  Beta, 2026-11-19: resumed architects took their first `engage` at once, ran a 9-minute first
  turn, and received 29 more `engage` with a false `wake.failed` because none had polled yet.

  An input is taken when the session writes, after the first send of the loop:
  - a `user` record whose prompt is made of the typed keywords only (the harness may join queued
    prompts into one);
  - a `queue-operation` `enqueue` of that prompt (typed while a turn runs);
  - an `attachment` `queued_command` of that prompt (handed to a turn in progress).
  An informational wake delivered by the hook is none of these: it never stops an `engage`.

  **The forms belong to Claude Code's harness** (the same ones `Fleet.Spawner.Pod.ToolWait`
  reads). A form not recognized here proves nothing: the loop keeps its retries and its
  `wake.failed`, as without this module. So does an input typed before the session accepts one —
  it is lost, never written.

  **Nothing written before the mark counts.** A resumed conversation already holds the `engage`
  of its earlier lives: `mark/4` records each session file's size before the first send, and the
  read starts there. A file created after the mark is read from its start. Each read advances the
  cursor over complete lines only, at most `@read_cap_bytes` a tick.
  """

  alias Fleet.Spawner.Pod.SessionFiles

  @read_cap_bytes 4 * 1024 * 1024

  @typedoc "The keywords typed by the current loop and, per session file, how far it was read."
  @type mark :: %{keys: [String.t()], cursors: %{Path.t() => non_neg_integer()}}

  @doc """
  The mark before sending `key`: on the loop's first send, the size of each session file now;
  afterwards, the same cursors with `key` added.
  """
  @spec mark(mark() | nil, Path.t() | nil, String.t() | nil, String.t()) :: mark()
  def mark(nil, pod_dir, session_id, key) when is_binary(key) do
    cursors =
      pod_dir
      |> paths(session_id)
      |> Map.new(fn path -> {path, size(path)} end)

    %{keys: [key], cursors: cursors}
  end

  def mark(%{keys: keys} = mark, _pod_dir, _session_id, key) when is_binary(key),
    do: %{mark | keys: Enum.uniq(keys ++ [key])}

  @doc """
  Reads what the session wrote since the last read. Returns whether a typed keyword was taken,
  and the advanced mark. No mark (nothing typed yet) is never taken.
  """
  @spec scan(mark() | nil, Path.t() | nil, String.t() | nil) :: {boolean(), mark() | nil}
  def scan(nil, _pod_dir, _session_id), do: {false, nil}

  def scan(%{keys: keys, cursors: cursors} = mark, pod_dir, session_id) do
    {taken?, cursors} =
      pod_dir
      |> paths(session_id)
      |> Enum.reduce({false, cursors}, fn path, {taken?, acc} ->
        {found?, offset} = read(path, Map.get(acc, path, 0), keys)
        {taken? or found?, Map.put(acc, path, offset)}
      end)

    {taken?, %{mark | cursors: cursors}}
  end

  # The pod's own conversation only: another session file may carry the history of an earlier one.
  defp paths(pod_dir, session_id) when is_binary(pod_dir) and is_binary(session_id),
    do: SessionFiles.jsonl_paths(pod_dir, session_id)

  defp paths(_pod_dir, _session_id), do: []

  defp size(path) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} -> size
      _ -> 0
    end
  end

  # An unreadable tick keeps its cursor. A file shorter than its cursor is not the one read: anew.
  defp read(path, offset, keys) do
    with {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, io} <- File.open(path, [:read, :binary, :raw]) do
      start = if size < offset, do: 0, else: offset

      try do
        chunk = pread(io, start, min(size - start, @read_cap_bytes))
        {found?, consumed} = complete_lines(chunk, keys)
        {found?, start + consumed}
      after
        File.close(io)
      end
    else
      _ -> {false, offset}
    end
  end

  defp pread(_io, _at, 0), do: ""

  defp pread(io, at, bytes) do
    case :file.pread(io, at, bytes) do
      {:ok, bin} when is_binary(bin) -> bin
      _ -> ""
    end
  end

  # The last piece, without its newline, is read again next tick, whole. A full chunk with no
  # newline at all is one line longer than the cap: no prompt that small, skipped.
  defp complete_lines(chunk, keys) do
    {lines, [rest]} = chunk |> :binary.split("\n", [:global]) |> Enum.split(-1)

    consumed =
      if lines == [] and byte_size(chunk) == @read_cap_bytes,
        do: byte_size(chunk),
        else: byte_size(chunk) - byte_size(rest)

    {Enum.any?(lines, &proves?(&1, keys)), consumed}
  end

  defp proves?(line, keys) do
    case JSON.decode(line) do
      {:ok, %{} = record} -> taken?(record, keys)
      _ -> false
    end
  end

  defp taken?(%{"type" => "user", "origin" => %{"kind" => "task-notification"}}, _keys),
    do: false

  defp taken?(%{"type" => "user", "message" => %{"content" => content}}, keys),
    do: only_keys?(prompt(content), keys)

  defp taken?(%{"type" => "queue-operation", "operation" => "enqueue", "content" => t}, keys),
    do: only_keys?(t, keys)

  defp taken?(
         %{
           "type" => "attachment",
           "attachment" => %{"type" => "queued_command", "prompt" => t} = a
         },
         keys
       ),
       do: Map.get(a, "commandMode", "prompt") == "prompt" and only_keys?(t, keys)

  defp taken?(_record, _keys), do: false

  # A prompt is a string or text blocks; a tool result is not a prompt.
  defp prompt(text) when is_binary(text), do: text

  defp prompt(blocks) when is_list(blocks) do
    if Enum.all?(blocks, &match?(%{"type" => "text", "text" => t} when is_binary(t), &1)),
      do: Enum.map_join(blocks, "\n", & &1["text"]),
      else: nil
  end

  defp prompt(_content), do: nil

  defp only_keys?(text, keys) when is_binary(text) do
    case String.split(text) do
      [] -> false
      words -> Enum.all?(words, &(&1 in keys))
    end
  end

  defp only_keys?(_text, _keys), do: false
end
