defmodule Fleet.Observation.UsageHistory.Tokens do
  @moduledoc """
  The tokens the pods of this seat consumed between two readings of
  `Fleet.Observation.UsageHistory`, as `[input, cache_write, cache_read, output]`: counts read in
  their transcripts, never estimated.

  The status line does not carry a cumul of tokens per session (its `context_window` is the size of
  the current context), so the counts come from the transcripts the CLI writes in the pod —
  `<pod_dir>/.claude/projects/<slug>/<session>.jsonl` and its sub-agents'
  `<slug>/<session>/subagents/agent-*.jsonl` —, the same records
  `Fleet.Spawner.CostLedger.Transcripts` counts: each `usage` of a model response
  (`"type":"assistant"`), its four counters.

  ## Read by offsets, never counted twice

  Each file is read from where the previous reading stopped, up to its last complete line. What a
  reading counts was written since the previous one; nothing is counted twice:

    * the CLI writes one record per content block of a response, each repeating its usage: a
      response is keyed by `message.id` and `requestId`, and a repeat counts only what it adds to
      the largest counters already counted for its key (a key without either id counts on its own);
    * the keys are kept across readings and across pods (the last `2 × @seen_max` responses): a
      recall seed that copies records of another session, of this pod or another, is not counted
      again;
    * a file this reading did not know (a new session, a pod that appeared, a file replaced or
      truncated) is read from its start, but only its records written after the previous reading
      count — after its time minus `@margin_s`, the keys covering that margin. A record without a
      readable time is left out there. A seed's copies carry their original time.

  The first reading of the server, and a reading after a gap (`since` nil, as the dollars), only
  takes the files' ends as their bases: nothing written before is counted, so the spend of a stop
  is lost — the dollars count a session born during a stop shorter than 150 s, the tokens do not.

  ## The price: a bounded undercount

    * a pod that disappears from the list takes its offsets with it; back, its files are unknown and
      what they took between its last reading and the previous one is lost;
    * a file read to its byte budget (`@max_chunk_bytes` a file, `@max_read_bytes` a reading)
      continues at the next reading; a line longer than `@max_chunk_bytes` is skipped;
    * past `@max_files` transcripts in a pod, the others are not read.

  ⚠ THE TRANSCRIPTS ARE WRITTEN INSIDE THE POD, BY WHATEVER RUNS THERE. Files are found under the pod
  directory only, never through a link (`Fleet.Slug.link_free_under?/2`), regular files only, read
  within `@max_read_bytes` a reading; only bounded integers come out — no id, no path, no model.
  """

  # The transcripts considered in one pod.
  @max_files 1_024
  # Bytes read in one reading, all pods together: past it, files wait for the next reading.
  @max_read_bytes 67_108_864
  # Bytes read of one file in one reading: a line longer than this is skipped.
  @max_chunk_bytes 16_777_216
  # A counter of one response above this is not one the CLI wrote.
  @max_tokens 1_000_000_000
  # Responses kept to recognise a repeat: two generations of this many.
  @seen_max 10_000
  # How far before the previous reading the records of a new file are counted.
  @margin_s 120

  @typedoc "`[input, cache_write, cache_read, output]`."
  @type counts :: [non_neg_integer()]
  @typedoc "A file's inode, the offset read up to, the time before which its records don't count."
  @type file :: {non_neg_integer(), non_neg_integer(), integer() | nil}
  @type t :: %{
          primed: boolean(),
          files: %{String.t() => %{Path.t() => file()}},
          seen: {map(), map()}
        }

  @doc "No base yet: the next reading only takes the files' ends."
  @spec new() :: t()
  def new, do: %{primed: false, files: %{}, seen: {%{}, %{}}}

  @doc """
  What the pods' transcripts took since the previous reading (`since`, epoch seconds, nil after a
  gap) as of `now`, and the state of the next reading. `pods` are maps carrying `:pod_id` and
  `:pod_dir`.
  """
  @spec read(t(), [map()], integer() | nil, integer()) :: {counts(), t()}
  def read(state, pods, since, now) do
    floor = if state.primed and is_integer(since), do: since - @margin_s, else: nil
    acc = %{counts: [0, 0, 0, 0], seen: state.seen, budget: @max_read_bytes}

    {files, acc} =
      pods
      |> Enum.filter(&(is_map(&1) and is_binary(&1[:pod_id]) and is_binary(&1[:pod_dir])))
      |> Enum.uniq_by(& &1.pod_id)
      |> Enum.reduce({%{}, acc}, fn %{pod_id: id, pod_dir: dir}, {files, acc} ->
        {known, acc} = pod_files(dir, Map.get(state.files, id, %{}), floor, now, acc)
        {Map.put(files, id, known), acc}
      end)

    {acc.counts, %{primed: true, files: files, seen: acc.seen}}
  end

  defp paths(dir) do
    root = Path.join([dir, ".claude", "projects"])

    (Path.wildcard(Path.join([root, "*", "*.jsonl"])) ++
       Path.wildcard(Path.join([root, "*", "*", "subagents", "agent-*.jsonl"])))
    |> Enum.take(@max_files)
  end

  defp pod_files(dir, known, floor, now, acc) do
    Enum.reduce(paths(dir), {%{}, acc}, fn path, {files, acc} ->
      case path_step(dir, path, Map.get(known, path), floor, now, acc) do
        {nil, acc} -> {files, acc}
        {file, acc} -> {Map.put(files, path, file), acc}
      end
    end)
  end

  defp path_step(dir, path, known, floor, now, acc) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular} = st} -> file_step(dir, path, known, st, floor, now, acc)
      _ -> {nil, acc}
    end
  end

  # A file known as this inode, not shorter than what was read of it: what was added since.
  defp file_step(dir, path, {ino, off, f}, %{inode: ino, size: size}, _floor, _now, acc)
       when size >= off do
    if size > off, do: read_file(dir, path, {ino, off, f}, acc), else: {{ino, off, f}, acc}
  end

  # After a gap, or at the first reading: the end of a file written lately is its base; an older
  # file has nothing to base — written to again, it is read from its start, its old records left out.
  defp file_step(_dir, _path, _known, %{inode: ino, size: size, mtime: mtime}, nil, now, acc) do
    if mtime >= now - @margin_s, do: {{ino, size, nil}, acc}, else: {nil, acc}
  end

  # A file not written since well before the previous reading holds nothing to count.
  defp file_step(_dir, _path, _known, %{mtime: mtime}, floor, _now, acc) when mtime < floor,
    do: {nil, acc}

  defp file_step(dir, path, _known, %{inode: ino}, floor, _now, acc),
    do: read_file(dir, path, {ino, 0, floor}, acc)

  # Past the budget the file waits, its place kept: the next reading reads it from there.
  defp read_file(_dir, _path, file, %{budget: budget} = acc) when budget <= 0, do: {file, acc}

  defp read_file(dir, path, {ino, off, floor}, acc) do
    with true <- Fleet.Slug.link_free_under?(path, dir),
         {:ok, data} <- pread(path, off, min(acc.budget, @max_chunk_bytes)) do
      {lines, used} = complete_lines(data)
      budget = acc.budget - byte_size(data)
      acc = Enum.reduce(lines, %{acc | budget: budget}, &record(&1, floor, &2))
      {{ino, off + used, floor}, acc}
    else
      _ -> {nil, acc}
    end
  end

  defp pread(path, off, n) do
    case :file.open(path, [:read, :raw, :binary]) do
      {:ok, io} ->
        try do
          case :file.pread(io, off, n) do
            {:ok, data} -> {:ok, data}
            :eof -> {:ok, ""}
            {:error, _} = e -> e
          end
        after
          :file.close(io)
        end

      error ->
        error
    end
  end

  # The complete lines of `data`, and the bytes they take: a line still being written waits for the
  # next reading, unless it alone fills a whole chunk — then it is skipped.
  defp complete_lines(data) do
    {lines, [tail]} = data |> :binary.split("\n", [:global]) |> Enum.split(-1)

    if lines == [] and byte_size(data) >= @max_chunk_bytes,
      do: {[], byte_size(data)},
      else: {lines, byte_size(data) - byte_size(tail)}
  end

  defp record(line, floor, acc) do
    with true <- :binary.match(line, "\"usage\"") != :nomatch,
         {:ok, %{"type" => "assistant", "message" => %{} = msg} = rec} <- Jason.decode(line),
         true <- after_floor?(rec["timestamp"], floor),
         {:ok, usage} <- usage(msg["usage"]) do
      count(acc, key(msg["id"], rec["requestId"]), usage)
    else
      _ -> acc
    end
  end

  defp after_floor?(_ts, nil), do: true

  defp after_floor?(ts, floor) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _offset} -> DateTime.to_unix(dt) >= floor
      _ -> false
    end
  end

  defp after_floor?(_ts, _floor), do: false

  defp key(id, req) when is_binary(id) or is_binary(req), do: {id, req}
  defp key(_id, _req), do: nil

  defp count(acc, nil, usage), do: %{acc | counts: add(acc.counts, usage)}

  defp count(%{seen: {cur, old}} = acc, key, usage) do
    prev = Map.get(cur, key) || Map.get(old, key) || [0, 0, 0, 0]
    added = Enum.zip_with(usage, prev, &max(&1 - &2, 0))
    kept = Enum.zip_with(usage, prev, &max/2)

    seen =
      if map_size(cur) >= @seen_max,
        do: {%{key => kept}, cur},
        else: {Map.put(cur, key, kept), old}

    %{acc | counts: add(acc.counts, added), seen: seen}
  end

  defp add(a, b), do: Enum.zip_with(a, b, &+/2)

  defp usage(%{} = u) do
    values = [
      u["input_tokens"],
      u["cache_creation_input_tokens"],
      u["cache_read_input_tokens"],
      u["output_tokens"]
    ]

    if Enum.all?(values, &(is_nil(&1) or tokens?(&1))),
      do: {:ok, Enum.map(values, &(&1 || 0))},
      else: :error
  end

  defp usage(_u), do: :error

  defp tokens?(v), do: is_integer(v) and v >= 0 and v <= @max_tokens
end
