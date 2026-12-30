defmodule Fleet.Spawner.CostLedger.Transcripts do
  @moduledoc """
  Counts a session's tokens, by model, from its transcripts: the session's own
  `<pod_dir>/.claude/projects/<cwd-slug>/<session_id>.jsonl` and its sub-agents',
  `<pod_dir>/.claude/projects/<cwd-slug>/<session_id>/subagents/agent-*.jsonl`.

  The files are found under the pod directory only, never through a link (the rule of
  `Fleet.Slug.link_free_under?/2`, as `Fleet.Spawner.Pod.SessionFiles`), and never by a path the agent
  gives. Each `usage` of a model response (`"type":"assistant"`) is summed once per message and
  request (`message.id`, `requestId`): the CLI writes one record per content block of a response,
  each repeating its usage, and a recall seed copies records of another session into a transcript.
  When a key repeats, each field keeps its largest value.

  The window `{since, until}` (posix seconds, each possibly nil) leaves out the records written
  before `since` or from `until` on: a session started again under the same id keeps the previous
  session's sub-agent transcripts in place, a seed's copies carry their original time, and a segment
  closed because its cumulated cost fell (`Fleet.Spawner.CostLedger`) shares its transcript with
  the segment that follows it.

  ⚠ THE TRANSCRIPTS ARE WRITTEN INSIDE THE POD, BY WHATEVER RUNS THERE. Only bounded numbers and model
  ids come out: a model id outside its length, its character set or the number of models kept is
  left out with its records. Regular files only, each read up to `@max_file_bytes`, and the whole
  count in a task stopped at its time budget.
  """

  @max_file_bytes 536_870_912
  @max_files 512
  @max_models 32
  @max_tokens 1_000_000_000
  @model_re ~r/\A[A-Za-z0-9][A-Za-z0-9._:@\[\]-]{0,99}\z/
  @fields [:input, :output, :cache_read, :cache_write]

  @type models :: %{
          String.t() => %{
            String.t() => non_neg_integer()
          }
        }

  @doc """
  Counts the session's tokens within `budget_ms`: `{:ok, models, complete?}` (`complete?` false when
  a file was over its bound or could not be read), or `:timeout`.
  """
  @spec usage(Path.t(), String.t(), {integer() | nil, integer() | nil}, pos_integer()) ::
          {:ok, models(), boolean()} | :timeout
  def usage(pod_dir, session_id, {_since, _until} = window, budget_ms)
      when is_binary(pod_dir) and is_binary(session_id) do
    task = Task.async(fn -> count(paths(pod_dir, session_id), window) end)

    case Task.yield(task, budget_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> :timeout
    end
  end

  @doc "The session's transcripts and its sub-agents', link-free under `pod_dir`."
  @spec paths(Path.t(), String.t()) :: [Path.t()]
  def paths(pod_dir, session_id) when is_binary(pod_dir) and is_binary(session_id) do
    subagents =
      [pod_dir, ".claude", "projects", "*", session_id, "subagents", "agent-*.jsonl"]
      |> Path.join()
      |> Path.wildcard()
      |> Enum.filter(&Fleet.Slug.link_free_under?(&1, pod_dir))

    (Fleet.Spawner.Pod.SessionFiles.jsonl_paths(pod_dir, session_id) ++ subagents)
    |> Enum.take(@max_files)
  end

  defp count(paths, window) do
    init = %{by_key: %{}, models: MapSet.new()}

    {acc, complete?} =
      Enum.reduce(paths, {init, true}, fn path, {acc, complete?} ->
        case read_file(path, window, acc) do
          {:ok, acc} -> {acc, complete?}
          {:partial, acc} -> {acc, false}
        end
      end)

    {:ok, sum(acc.by_key), complete?}
  end

  defp sum(by_key) do
    Enum.reduce(by_key, %{}, fn {_key, {model, usage}}, models ->
      prev = Map.get(models, model, %{"requests" => 0})

      next =
        Enum.reduce(@fields, %{prev | "requests" => prev["requests"] + 1}, fn f, m ->
          Map.update(m, Atom.to_string(f), usage[f], &(&1 + usage[f]))
        end)

      Map.put(models, model, next)
    end)
  end

  defp read_file(path, window, acc) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         {:ok, io} <- :file.open(path, [:read, :raw, :binary, {:read_ahead, 1_048_576}]) do
      try do
        read_lines(io, window, acc, 0)
      after
        :file.close(io)
      end
    else
      _ -> {:partial, acc}
    end
  end

  defp read_lines(_io, _window, acc, read) when read > @max_file_bytes, do: {:partial, acc}

  defp read_lines(io, window, acc, read) do
    case :file.read_line(io) do
      {:ok, line} -> read_lines(io, window, record(line, window, acc), read + byte_size(line))
      :eof -> {:ok, acc}
      {:error, _} -> {:partial, acc}
    end
  end

  defp record(line, window, acc) do
    with true <- :binary.match(line, "\"usage\"") != :nomatch,
         {:ok, %{"type" => "assistant", "message" => %{} = msg} = rec} <- Jason.decode(line),
         {:ok, model} <- model(msg["model"], acc.models),
         true <- in_window?(rec["timestamp"], window),
         {:ok, usage} <- usage(msg["usage"]) do
      by_key =
        Map.update(acc.by_key, key(msg["id"], rec["requestId"]), {model, usage}, fn {m, prev} ->
          {m, Map.merge(prev, usage, fn _f, a, b -> max(a, b) end)}
        end)

      %{acc | by_key: by_key, models: MapSet.put(acc.models, model)}
    else
      _ -> acc
    end
  end

  # A response without either id cannot be matched with its repeats: it counts on its own.
  defp key(id, req) when is_binary(id) or is_binary(req), do: {id, req}
  defp key(_id, _req), do: make_ref()

  defp model(model, models) when is_binary(model) do
    cond do
      not Regex.match?(@model_re, model) -> :error
      MapSet.member?(models, model) -> {:ok, model}
      MapSet.size(models) >= @max_models -> :error
      true -> {:ok, model}
    end
  end

  defp model(_model, _models), do: :error

  # A record without a readable time is kept.
  defp in_window?(ts, {since, until}) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _offset} ->
        t = DateTime.to_unix(dt)
        (is_nil(since) or t >= since) and (is_nil(until) or t < until)

      _ ->
        true
    end
  end

  defp in_window?(_ts, _window), do: true

  defp usage(%{} = u) do
    values = [
      input: u["input_tokens"],
      output: u["output_tokens"],
      cache_read: u["cache_read_input_tokens"],
      cache_write: u["cache_creation_input_tokens"]
    ]

    if Enum.all?(values, fn {_f, v} -> is_nil(v) or tokens?(v) end),
      do: {:ok, Map.new(values, fn {f, v} -> {f, v || 0} end)},
      else: :error
  end

  defp usage(_), do: :error

  defp tokens?(v), do: is_integer(v) and v >= 0 and v <= @max_tokens
end
