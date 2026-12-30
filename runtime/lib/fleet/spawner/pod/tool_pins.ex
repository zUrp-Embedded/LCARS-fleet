defmodule Fleet.Spawner.Pod.ToolPins do
  @moduledoc """
  Before a `--resume`, retires the tool definitions a session's transcript has pinned, when the
  fleet's MCP server no longer serves them as recorded.

  Claude Code (measured on 2.1.327, exploration #308) records in the session's `.jsonl` the
  definition of every tool it has sent to the model — `prompt_snapshot.tools` and
  `deferred_tools_record.entries` — and sends that copy again on every request and every resume,
  whatever the server serves. A resumed pod keeps a tool schema the fleet has changed since.
  Emptying those two fields between two launches keeps the conversation and lets the current
  definitions through; the client records them again on its next request.

  The rules, each one a decision:

    * **Only the `fleet` server's tools are compared** (`server == "fleet"`, or a
      `mcp__fleet__<name>` entry of a deferred record, which carries no server), each against the
      tool `<name>` the server serves. The client's native tools are recorded alongside and never
      served by the fleet: they are not compared, they are emptied with their field when a retire
      happens. A transcript without any fleet entry is left alone.
    * **Nothing changed, nothing touched** — the file stays the same byte for byte. Rewriting the
      records makes the client rewrite the conversation's prompt cache on its first request, a real
      cost on a context of several days, and most resumes change no tool.
    * **In doubt, retire**: definitions that cannot be read count as changed. A stale definition is
      the defect; a cache rewritten for nothing is only a cost.
    * **A transcript it does not understand stays intact** — a line that is not a JSON object, a
      record field of an unexpected shape, or a session with turns and no record at all. The
      resume goes on as before, and a `warning` names the pod and the cause: these formats are the
      vendor's internals, and that warning is how a new binary that changed them shows up.
    * The client rewrites `…` as `...` in what it records: both sides are compared after that
      rewrite.

  Only the lines carrying a non-empty record are rewritten — re-encoded with their keys in their
  order, the one field emptied; every other line is written back as it was read, and no line is
  added or removed. The pass runs in the pod's `:launching`, after the orphan reap and before the
  client starts (`Fleet.Spawner.Pod`), and only for a resume: a fresh session is never read.
  """

  require Logger

  alias Fleet.CapProfile
  alias Fleet.Spawner.Pod.Fs
  alias Fleet.Spawner.Pod.McpProvision
  alias Fleet.Spawner.Pod.SessionFiles
  alias Fleet.Spawner.PodTmux

  @fleet_prefix "mcp__fleet__"

  @typedoc "What the pass did to one transcript."
  @type outcome ::
          {:retired, records :: pos_integer(), definitions :: non_neg_integer(),
           cause :: :changed | {:unreadable, term()}}
          | {:unchanged, :current | :no_fleet_definition | :no_conversation}
          | {:intact, term()}
          | {:error, term()}

  @doc """
  Runs the pass on the transcript a resuming pod is about to resume, logs what it did, and
  returns `:ok` whatever happened: it never stops a launch. A fresh session (`resume: false`) and
  a pod whose launcher is still alive are not touched.
  """
  @spec before_resume(map(), (String.t() -> boolean())) :: :ok
  def before_resume(data, alive? \\ &PodTmux.alive?/1)

  def before_resume(%{resume: true} = data, alive?) do
    paths = SessionFiles.jsonl_paths(data.pod_dir, data.session_id)

    cond do
      paths == [] ->
        :ok

      alive?.(data.pod_id) ->
        Logger.warning(
          "pod #{data.pod_id} resume: its launcher is still alive after the reap — tool " <>
            "definitions left as recorded (0 retired), a live session is never rewritten"
        )

      true ->
        current = McpProvision.served_tools(CapProfile.mcp_fleet_tools(data.cap_profile))
        Enum.each(paths, &log(data.pod_id, &1, retire(data.pod_dir, &1, current)))
    end

    :ok
  rescue
    e ->
      Logger.warning(
        "pod #{data.pod_id} resume: tool definition pass raised (#{Exception.message(e)}) — " <>
          "transcript left as it was, resumed as before"
      )

      :ok
  end

  def before_resume(_data, _alive?), do: :ok

  @doc """
  Runs the pass on the transcript at `path`, under `pod_dir`, against `current` — the definitions
  the server serves (`{:ok, wire_tools}`) or the reason they could not be read. Writes only on a
  retire. Does not log.
  """
  @spec retire(Path.t(), Path.t(), {:ok, [map()]} | {:error, term()}) :: outcome()
  def retire(pod_dir, path, current) do
    with {:ok, raw} <- read(path),
         lines = String.split(raw, "\n"),
         {:ok, scan} <- scan(lines) do
      case decide(scan, current) do
        {:retire, cause} -> write_retired(pod_dir, path, lines, scan, cause)
        other -> other
      end
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, raw} -> {:ok, raw}
      {:error, reason} -> {:error, {:read_failed, reason}}
    end
  end

  # ---- reading -------------------------------------------------------------------------------

  defp scan(lines) do
    last = length(lines) - 1

    lines
    |> Enum.with_index()
    |> Enum.reduce_while(%{turns?: false, records: []}, fn
      # the empty segment after the final newline is not a line
      {"", ^last}, acc -> {:halt, acc}
      {line, idx}, acc -> scan_line(line, idx, acc)
    end)
    |> case do
      {:intact, _} = intact -> intact
      acc -> {:ok, %{acc | records: Enum.reverse(acc.records)}}
    end
  end

  defp scan_line(line, idx, acc) do
    case Jason.decode(line) do
      {:ok, %{} = obj} -> classify(obj, idx, acc)
      {:ok, _} -> {:halt, {:intact, {:not_an_object, idx + 1}}}
      {:error, _} -> {:halt, {:intact, {:not_json, idx + 1}}}
    end
  end

  defp classify(%{"type" => "attachment", "attachment" => %{"type" => type} = att}, idx, acc)
       when type in ["prompt_snapshot", "deferred_tools_record"] do
    field = record_field(type)

    case Map.fetch(att, field) do
      # The client writes a snapshot before its first request, with no tool in it yet.
      :error when type == "prompt_snapshot" ->
        {:cont, acc}

      {:ok, entries} when is_list(entries) ->
        if Enum.all?(entries, &is_map/1) do
          record = %{line: idx, field: field, entries: entries}
          {:cont, %{acc | records: [record | acc.records]}}
        else
          {:halt, {:intact, {:unexpected_record, type, idx + 1}}}
        end

      _ ->
        {:halt, {:intact, {:unexpected_record, type, idx + 1}}}
    end
  end

  defp classify(%{"type" => type}, _idx, acc) when type in ["user", "assistant"],
    do: {:cont, %{acc | turns?: true}}

  defp classify(_obj, _idx, acc), do: {:cont, acc}

  defp record_field("prompt_snapshot"), do: "tools"
  defp record_field("deferred_tools_record"), do: "entries"

  # ---- deciding ------------------------------------------------------------------------------

  defp decide(%{records: [], turns?: true}, _current), do: {:intact, :no_tool_record}
  defp decide(%{records: []}, _current), do: {:unchanged, :no_conversation}

  defp decide(%{records: records}, current) do
    pinned = Enum.flat_map(records, fn r -> Enum.filter(r.entries, &fleet_entry?/1) end)

    cond do
      pinned == [] -> {:unchanged, :no_fleet_definition}
      match?({:error, _}, current) -> {:retire, {:unreadable, elem(current, 1)}}
      all_current?(pinned, served_index(current)) -> {:unchanged, :current}
      true -> {:retire, :changed}
    end
  end

  defp all_current?(pinned, served), do: Enum.all?(pinned, &current?(&1, served))

  defp fleet_entry?(%{"server" => "fleet"}), do: true
  defp fleet_entry?(%{"name" => @fleet_prefix <> _}), do: true
  defp fleet_entry?(_entry), do: false

  # name => {description, input schema}, each as the client records it.
  defp served_index({:ok, served}) do
    for %{"name" => name} = tool <- served, is_binary(name), into: %{} do
      {name, {client_form(tool["description"]), client_form(json_form(tool["inputSchema"]))}}
    end
  end

  # A snapshot entry carries `description` and `schema.{description, input_schema}`; the client
  # reads a snapshot entry without `schema` as a description only. A deferred entry carries
  # `description` and `input_schema` at its top.
  defp current?(%{"name" => @fleet_prefix <> name} = entry, served) do
    case Map.fetch(served, name) do
      {:ok, {description, input_schema}} ->
        client_form(entry["description"]) == description and
          schema_current?(entry, description, input_schema)

      :error ->
        false
    end
  end

  defp current?(_entry, _served), do: false

  defp schema_current?(%{"schema" => %{} = schema}, description, input_schema) do
    client_form(schema["description"]) == description and
      client_form(schema["input_schema"]) == input_schema
  end

  defp schema_current?(%{"schema" => _not_a_map}, _description, _input_schema), do: false

  defp schema_current?(%{"input_schema" => recorded}, _description, input_schema),
    do: client_form(recorded) == input_schema

  defp schema_current?(_description_only, _description, _input_schema), do: true

  # The served schema as JSON reads it back: string keys, no atom.
  defp json_form(term), do: term |> Jason.encode!() |> Jason.decode!()

  # The client records `…` as `...` (exploration #308, M10).
  defp client_form(s) when is_binary(s), do: String.replace(s, "…", "...")
  defp client_form(l) when is_list(l), do: Enum.map(l, &client_form/1)
  defp client_form(%{} = m), do: Map.new(m, fn {k, v} -> {client_form(k), client_form(v)} end)
  defp client_form(other), do: other

  # ---- writing -------------------------------------------------------------------------------

  defp write_retired(pod_dir, path, lines, scan, cause) do
    targets = Enum.reject(scan.records, &(&1.entries == []))
    by_line = Map.new(targets, &{&1.line, &1.field})

    content =
      lines
      |> Enum.with_index()
      |> Enum.map_join("\n", fn {line, idx} ->
        case Map.fetch(by_line, idx) do
          {:ok, field} -> empty_field(line, field)
          :error -> line
        end
      end)

    definitions = targets |> Enum.map(&length(&1.entries)) |> Enum.sum()

    case Fs.safe_write(pod_dir, path, content) do
      :ok -> {:retired, length(targets), definitions, cause}
      {:error, reason} -> {:error, reason}
    end
  end

  # Keys keep their order; only the record's field changes.
  defp empty_field(line, field) do
    line
    |> Jason.decode!(objects: :ordered_objects)
    |> update_ordered("attachment", &update_ordered(&1, field, fn _ -> [] end))
    |> Jason.encode!()
  end

  defp update_ordered(%Jason.OrderedObject{values: values} = obj, key, fun) do
    values = Enum.map(values, fn {k, v} -> if k == key, do: {k, fun.(v)}, else: {k, v} end)
    %{obj | values: values}
  end

  # ---- logging -------------------------------------------------------------------------------

  defp log(pod_id, path, {:retired, records, definitions, cause}) do
    Logger.info(
      "pod #{pod_id} resume: #{records} tool definition record(s) retired from " <>
        "#{Path.basename(path)} (#{definitions} definition(s); #{cause_text(cause)}) — the " <>
        "client sends the server's current definitions"
    )
  end

  defp log(pod_id, path, {:unchanged, why}) do
    Logger.info(
      "pod #{pod_id} resume: 0 tool definition record(s) retired from #{Path.basename(path)} " <>
        "(#{unchanged_text(why)}) — transcript untouched"
    )
  end

  defp log(pod_id, path, {:intact, cause}) do
    Logger.warning(
      "pod #{pod_id} resume: transcript #{Path.basename(path)} NOT understood " <>
        "(#{intact_text(cause)}) — left intact, 0 retired, resumed as before; its tool " <>
        "definitions stay as recorded. A new Claude Code binary may have changed the format " <>
        "of prompt_snapshot / deferred_tools_record"
    )
  end

  defp log(pod_id, path, {:error, reason}) do
    Logger.warning(
      "pod #{pod_id} resume: tool definition pass failed on #{Path.basename(path)} " <>
        "(#{inspect(reason)}) — transcript left as it was, 0 retired, resumed as before"
    )
  end

  defp cause_text(:changed), do: "a served definition changed"

  defp cause_text({:unreadable, reason}),
    do: "the current definitions could not be read: #{inspect(reason)}"

  defp unchanged_text(:current), do: "the recorded definitions are the served ones"
  defp unchanged_text(:no_fleet_definition), do: "no fleet tool definition recorded"
  defp unchanged_text(:no_conversation), do: "no conversation yet"

  defp intact_text({:not_json, line}), do: "line #{line} is not JSON"
  defp intact_text({:not_an_object, line}), do: "line #{line} is not a JSON object"

  defp intact_text({:unexpected_record, type, line}),
    do: "line #{line}: #{type} of an unexpected shape"

  defp intact_text(:no_tool_record),
    do: "a session with turns and no prompt_snapshot.tools nor deferred_tools_record"
end
