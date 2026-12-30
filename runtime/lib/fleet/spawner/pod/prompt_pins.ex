defmodule Fleet.Spawner.Pod.PromptPins do
  @moduledoc """
  Before a `--resume`, drops from a session's transcript the system prompt it recorded, when that
  record does not carry the prompt of this launch — the one the spawner just composed into
  `.lcars/system-prompt.md`, which the launcher passes to the client.

  Claude Code (measured on 2.1.327, ticket #327) records the system prompt it renders on the
  conversation's first request in `prompt_snapshot.systemPrompt`, a list of text sections, and
  sends that record again on every later request and every resume, whatever the launch passes —
  until a compaction. A resumed pod would keep the doctrine of its creation. With the key gone,
  the client renders the prompt of the launch, sends it, and records it again: the next resume
  finds a record that carries the current prompt.

  The rules, each one a decision:

    * **The comparison is on the whole text.** The launch's prompt is current in a record when it
      is, byte for byte, one of the record's sections. The client keeps the file's text as one
      section in both modes of the launcher — the first under `--system-prompt-file` (`replace`),
      the last under `--append-system-prompt-file` (`append`), after the vendor's — and does not
      rewrite `…` in it. Membership needs neither the mode nor the vendor's sections.
    * **The key is removed, never emptied.** A `systemPrompt: []` is read as a prompt with no
      section: the client then sends a system prompt without the pod's (measured). This differs
      from `Fleet.Spawner.Pod.ToolPins`, which empties its fields on purpose.
    * **Only the stale records are rewritten.** A record that carries the current prompt, or no
      `systemPrompt` at all, stays as it is.
    * **Nothing changed, nothing touched** — the file stays the same byte for byte.
    * **In doubt, refresh**: a launch prompt that cannot be read makes every record stale. Without
      a record, the client renders what the launcher passes.
    * **A transcript it does not understand stays intact** — a line that is not a JSON object, a
      `systemPrompt` that is not a list of texts, or a session with turns and no
      `prompt_snapshot` at all. The resume goes on as before, and a `warning` names the pod and
      the cause: these formats are the vendor's internals, and that warning is how a new binary
      that changed them shows up.

  Only the stale records' lines are rewritten — re-encoded with their keys in their order, the
  one key removed; every other line is written back as it was read, and no line is added or
  removed. The pass runs in the pod's `:launching`, after the orphan reap and `ToolPins`, before
  the client starts (`Fleet.Spawner.Pod`), and only for a resume: a fresh session is never read.
  """

  require Logger

  alias Fleet.Spawner.Pod.Fs
  alias Fleet.Spawner.Pod.SessionFiles
  alias Fleet.Spawner.PodTmux

  @key "systemPrompt"

  @typedoc "What the pass did to one transcript."
  @type outcome ::
          {:refreshed, records :: pos_integer(), cause :: :changed | {:unreadable, term()}}
          | {:unchanged, :current | :no_record | :no_conversation}
          | {:intact, term()}
          | {:error, term()}

  @doc """
  Runs the pass on the transcript a resuming pod is about to resume, against the prompt the
  spawner composed for this launch, logs what it did, and returns `:ok` whatever happened: it
  never stops a launch. A fresh session (`resume: false`) and a pod whose launcher is still alive
  are not touched.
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
          "pod #{data.pod_id} resume: its launcher is still alive after the reap — system " <>
            "prompt left as recorded (0 refreshed), a live session is never rewritten"
        )

      true ->
        current = launch_prompt(data.pod_dir)
        Enum.each(paths, &log(data.pod_id, &1, refresh(data.pod_dir, &1, current)))
    end

    :ok
  rescue
    e ->
      Logger.warning(
        "pod #{data.pod_id} resume: system prompt pass raised (#{Exception.message(e)}) — " <>
          "transcript left as it was, resumed as before"
      )

      :ok
  end

  def before_resume(_data, _alive?), do: :ok

  @doc "The prompt of this launch: the file the spawner composed and the launcher passes."
  @spec launch_prompt(Path.t()) :: {:ok, String.t()} | {:error, term()}
  def launch_prompt(pod_dir), do: Fleet.NoFollow.read(pod_dir, ".lcars/system-prompt.md")

  @doc """
  Runs the pass on the transcript at `path`, under `pod_dir`, against `current` — the launch's
  prompt (`{:ok, text}`) or the reason it could not be read. Writes only on a refresh. Does not
  log.
  """
  @spec refresh(Path.t(), Path.t(), {:ok, String.t()} | {:error, term()}) :: outcome()
  def refresh(pod_dir, path, current) do
    with {:ok, raw} <- read(path),
         lines = String.split(raw, "\n"),
         {:ok, scan} <- scan(lines) do
      case decide(scan, current) do
        {:refresh, stale, cause} -> write_refreshed(pod_dir, path, lines, stale, cause)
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
    |> Enum.reduce_while(%{turns?: false, snapshots?: false, records: []}, fn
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

  defp classify(
         %{"type" => "attachment", "attachment" => %{"type" => "prompt_snapshot"} = att},
         idx,
         acc
       ) do
    acc = %{acc | snapshots?: true}

    case Map.fetch(att, @key) do
      # A record this pass (or the client) left without a prompt: the client renders the launch's.
      :error ->
        {:cont, acc}

      {:ok, sections} when is_list(sections) ->
        if Enum.all?(sections, &is_binary/1) do
          {:cont, %{acc | records: [%{line: idx, sections: sections} | acc.records]}}
        else
          {:halt, {:intact, {:unexpected_record, idx + 1}}}
        end

      _ ->
        {:halt, {:intact, {:unexpected_record, idx + 1}}}
    end
  end

  defp classify(%{"type" => type}, _idx, acc) when type in ["user", "assistant"],
    do: {:cont, %{acc | turns?: true}}

  defp classify(_obj, _idx, acc), do: {:cont, acc}

  # ---- deciding ------------------------------------------------------------------------------

  defp decide(%{turns?: false}, _current), do: {:unchanged, :no_conversation}
  defp decide(%{snapshots?: false}, _current), do: {:intact, :no_snapshot}
  defp decide(%{records: []}, _current), do: {:unchanged, :no_record}

  defp decide(%{records: records}, {:error, reason}),
    do: {:refresh, records, {:unreadable, reason}}

  defp decide(%{records: records}, {:ok, prompt}) do
    case Enum.reject(records, &(prompt in &1.sections)) do
      [] -> {:unchanged, :current}
      stale -> {:refresh, stale, :changed}
    end
  end

  # ---- writing -------------------------------------------------------------------------------

  defp write_refreshed(pod_dir, path, lines, stale, cause) do
    targets = MapSet.new(stale, & &1.line)

    content =
      lines
      |> Enum.with_index()
      |> Enum.map_join("\n", fn {line, idx} ->
        if MapSet.member?(targets, idx), do: drop_prompt(line), else: line
      end)

    case Fs.safe_write(pod_dir, path, content) do
      :ok -> {:refreshed, length(stale), cause}
      {:error, reason} -> {:error, reason}
    end
  end

  # Keys keep their order; only the record's prompt goes.
  defp drop_prompt(line) do
    %Jason.OrderedObject{values: values} = obj = Jason.decode!(line, objects: :ordered_objects)

    values =
      Enum.map(values, fn
        {"attachment", %Jason.OrderedObject{values: att} = a} ->
          {"attachment", %{a | values: Enum.reject(att, &match?({@key, _}, &1))}}

        kv ->
          kv
      end)

    Jason.encode!(%{obj | values: values})
  end

  # ---- logging -------------------------------------------------------------------------------

  defp log(pod_id, path, {:refreshed, records, cause}) do
    Logger.info(
      "pod #{pod_id} resume: #{records} system prompt record(s) refreshed in " <>
        "#{Path.basename(path)} (#{cause_text(cause)}) — the client sends the prompt of this launch"
    )
  end

  defp log(pod_id, path, {:unchanged, why}) do
    Logger.info(
      "pod #{pod_id} resume: 0 system prompt record(s) refreshed in #{Path.basename(path)} " <>
        "(#{unchanged_text(why)}) — transcript untouched"
    )
  end

  defp log(pod_id, path, {:intact, cause}) do
    Logger.warning(
      "pod #{pod_id} resume: transcript #{Path.basename(path)} NOT understood " <>
        "(#{intact_text(cause)}) — left intact, 0 system prompt record(s) refreshed, resumed as " <>
        "before; it may send the prompt it recorded. A new Claude Code binary may have changed " <>
        "the format of prompt_snapshot.systemPrompt"
    )
  end

  defp log(pod_id, path, {:error, reason}) do
    Logger.warning(
      "pod #{pod_id} resume: system prompt pass failed on #{Path.basename(path)} " <>
        "(#{inspect(reason)}) — transcript left as it was, 0 refreshed, resumed as before"
    )
  end

  defp cause_text(:changed), do: "the recorded prompt is not this launch's"

  defp cause_text({:unreadable, reason}),
    do: "this launch's prompt could not be read: #{inspect(reason)}"

  defp unchanged_text(:current), do: "the recorded prompt is this launch's"
  defp unchanged_text(:no_record), do: "no system prompt recorded"
  defp unchanged_text(:no_conversation), do: "no conversation yet"

  defp intact_text({:not_json, line}), do: "line #{line} is not JSON"
  defp intact_text({:not_an_object, line}), do: "line #{line} is not a JSON object"

  defp intact_text({:unexpected_record, line}),
    do: "line #{line}: prompt_snapshot.systemPrompt of an unexpected shape"

  defp intact_text(:no_snapshot), do: "a session with turns and no prompt_snapshot"
end
