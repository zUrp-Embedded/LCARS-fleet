defmodule Fleet.Spawner.Pod.InputTakenTest do
  @moduledoc """
  What, in a session JSONL, shows an input typed by the kick loop taken — and what does not.
  The records are written by hand in the harness's forms; the terminal side is
  `Fleet.Spawner.PodKickInputTakenTest`.
  """
  use ExUnit.Case, async: true

  alias Fleet.Spawner.Pod.InputTaken

  @moduletag :tmp_dir

  @sid "0badcafe-1001-4dad-babe-0003dec0de99"

  setup %{tmp_dir: dir} do
    jsonl = Path.join([dir, ".claude", "projects", "-home-x", "#{@sid}.jsonl"])
    File.mkdir_p!(Path.dirname(jsonl))
    %{dir: dir, jsonl: jsonl}
  end

  defp append(jsonl, record), do: File.write!(jsonl, JSON.encode!(record) <> "\n", [:append])

  defp prompt(text), do: %{"type" => "user", "message" => %{"role" => "user", "content" => text}}

  defp scan_after(dir, key, write) do
    mark = InputTaken.mark(nil, dir, @sid, key)
    write.()
    {taken?, _mark} = InputTaken.scan(mark, dir, @sid)
    taken?
  end

  test "nothing typed yet: no mark, never taken", %{dir: dir, jsonl: jsonl} do
    append(jsonl, prompt("engage"))
    assert {false, nil} = InputTaken.scan(nil, dir, @sid)
  end

  test "the typed prompt written after the mark → taken", %{dir: dir, jsonl: jsonl} do
    assert scan_after(dir, "engage", fn -> append(jsonl, prompt("engage")) end)
  end

  test "a session file created after the mark is read from its start", %{dir: dir, jsonl: jsonl} do
    refute File.exists?(jsonl)
    assert scan_after(dir, "engage", fn -> append(jsonl, prompt("engage")) end)
  end

  test "resumed conversation: an engage of an earlier life does not count", %{
    dir: dir,
    jsonl: jsonl
  } do
    append(jsonl, prompt("engage"))
    append(jsonl, %{"type" => "queue-operation", "operation" => "enqueue", "content" => "engage"})

    refute scan_after(dir, "engage", fn ->
             append(jsonl, %{"type" => "assistant", "message" => %{"content" => []}})
           end)
  end

  test "queued while a turn runs (queue-operation enqueue) → taken", %{dir: dir, jsonl: jsonl} do
    assert scan_after(dir, "engage", fn ->
             append(jsonl, %{
               "type" => "queue-operation",
               "operation" => "enqueue",
               "content" => "engage"
             })
           end)
  end

  test "handed to a turn in progress (queued_command attachment) → taken", %{
    dir: dir,
    jsonl: jsonl
  } do
    assert scan_after(dir, "wake", fn ->
             append(jsonl, %{
               "type" => "attachment",
               "attachment" => %{"type" => "queued_command", "prompt" => "wake"}
             })
           end)
  end

  test "queued prompts joined into one, and text blocks, are still the typed input", %{
    dir: dir,
    jsonl: jsonl
  } do
    assert scan_after(dir, "engage", fn -> append(jsonl, prompt("engage\n\nengage")) end)

    assert scan_after(dir, "engage", fn ->
             append(jsonl, prompt([%{"type" => "text", "text" => "engage"}]))
           end)
  end

  test "an info delivered by the hook, a task notification, a tool result: not the typed input",
       %{dir: dir, jsonl: jsonl} do
    refute scan_after(dir, "engage", fn ->
             append(jsonl, prompt("RÉVEIL LCARS (20:44:43) : info : step unlocked"))

             append(jsonl, %{
               "type" => "user",
               "origin" => %{"kind" => "task-notification"},
               "message" => %{"content" => "engage"}
             })

             append(jsonl, %{
               "type" => "attachment",
               "attachment" => %{
                 "type" => "queued_command",
                 "commandMode" => "task-notification",
                 "prompt" => "engage"
               }
             })

             append(
               jsonl,
               prompt([%{"type" => "tool_result", "tool_use_id" => "t1", "content" => "engage"}])
             )

             append(jsonl, prompt("engage the next step"))
           end)
  end

  test "only the keywords typed in this loop count", %{dir: dir, jsonl: jsonl} do
    refute scan_after(dir, "wake", fn -> append(jsonl, prompt("engage")) end)

    mark = InputTaken.mark(nil, dir, @sid, "engage") |> InputTaken.mark(dir, @sid, "wake")
    append(jsonl, prompt("wake"))
    assert {true, _} = InputTaken.scan(mark, dir, @sid)
  end

  test "a line still being written counts once complete, and is not read twice", %{
    dir: dir,
    jsonl: jsonl
  } do
    mark = InputTaken.mark(nil, dir, @sid, "engage")
    line = JSON.encode!(prompt("engage"))
    {head, tail} = String.split_at(line, 20)

    File.write!(jsonl, head, [:append])
    assert {false, mark} = InputTaken.scan(mark, dir, @sid)

    File.write!(jsonl, tail <> "\n", [:append])
    assert {true, mark} = InputTaken.scan(mark, dir, @sid)

    # The cursor moved past it: the next tick reads only what follows.
    append(jsonl, %{"type" => "assistant", "message" => %{"content" => []}})
    assert {false, _} = InputTaken.scan(mark, dir, @sid)
  end

  test "no pod dir or no session id: nothing to read, never taken", %{dir: dir, jsonl: jsonl} do
    append(jsonl, prompt("engage"))
    mark = InputTaken.mark(nil, nil, nil, "engage")
    assert {false, _} = InputTaken.scan(mark, nil, nil)
    assert {false, _} = InputTaken.scan(mark, dir, nil)
  end
end
