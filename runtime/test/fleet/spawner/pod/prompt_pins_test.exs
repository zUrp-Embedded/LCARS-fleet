defmodule Fleet.Spawner.Pod.PromptPinsTest do
  # Serial: the cases capture the log, and pod cases elsewhere log the same lines.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Fleet.Spawner.Pod.PromptPins

  @moduletag :tmp_dir

  # Two transcripts at the shape Claude Code 2.1.327 writes them, built from real sessions created
  # under each mode of the launcher (only the user, assistant, prompt_snapshot and last-prompt
  # lines kept, identifiers replaced, the vendor's sections shortened). Each carries two
  # `prompt_snapshot` records, the second with `tools`, and the pod's prompt as one section of
  # `systemPrompt`: the first of 2 under `--system-prompt-file` (`replace`), the last of 12 under
  # `--append-system-prompt-file` (`append`).
  @fixtures Path.expand("../../../fixtures/prompt_pins", __DIR__)
  @modes ["replace", "append"]
  @session "5e1f0c2d-7a3b-4c5d-9e6f-0a1b2c3d4e5f"

  # The pod's prompt as the fixtures recorded it. `…` is kept: the client does not rewrite it here.
  @recorded "# System Prompt — fixture pod\n\nThe pod's system prompt, shortened … « fin ».\n"
  @changed "# System Prompt — fixture pod\n\nThe pod's system prompt, another doctrine.\n"

  defp install(tmp_dir, mode) do
    pod_dir = Path.join(tmp_dir, "pod_#{mode}")
    dir = Path.join([pod_dir, ".claude", "projects", "-home-pod"])
    File.mkdir_p!(dir)
    path = Path.join(dir, "#{@session}.jsonl")
    File.cp!(Path.join(@fixtures, "#{mode}.jsonl"), path)
    {pod_dir, path}
  end

  # What the spawner writes in :projecting and the launcher passes.
  defp compose(pod_dir, prompt) do
    File.mkdir_p!(Path.join(pod_dir, ".lcars"))
    File.write!(Path.join([pod_dir, ".lcars", "system-prompt.md"]), prompt)
  end

  defp sha(path), do: :crypto.hash(:sha256, File.read!(path))

  defp lines(path), do: path |> File.read!() |> String.split("\n")

  defp snapshots(path) do
    for line <- lines(path),
        line != "",
        %{"attachment" => %{"type" => "prompt_snapshot"} = att} <- [Jason.decode!(line)],
        do: att
  end

  defp prompts(path), do: path |> snapshots() |> Enum.map(&Map.get(&1, "systemPrompt"))

  defp data(pod_dir, resume, pod_id \\ "pod-prompt") do
    %{resume: resume, pod_id: pod_id, pod_dir: pod_dir, session_id: @session}
  end

  # A record as the client writes it on its next request: the launch's prompt rendered at the
  # mode's place among the vendor's sections, chained to the transcript's last line.
  defp client_records(path, mode, prompt) do
    last =
      path
      |> lines()
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&Jason.decode!/1)
      |> Enum.filter(&Map.has_key?(&1, "uuid"))
      |> List.last()

    sections =
      case mode do
        "replace" ->
          [prompt, "<vendor system prompt section 2, shortened>"]

        "append" ->
          for(k <- 1..11, do: "<vendor system prompt section #{k}, shortened>") ++ [prompt]
      end

    record = %{
      "parentUuid" => last["uuid"],
      "isSidechain" => false,
      "attachment" => %{"type" => "prompt_snapshot", "systemPrompt" => sections},
      "type" => "attachment",
      "uuid" => "00000000-0000-4000-8000-0000000000#{System.unique_integer([:positive])}",
      "sessionId" => @session
    }

    File.write!(path, File.read!(path) <> Jason.encode!(record) <> "\n")
  end

  test "the fixtures carry the recorded prompt where each mode puts it" do
    for {mode, at} <- [{"replace", 0}, {"append", 11}] do
      path = Path.join(@fixtures, "#{mode}.jsonl")
      recorded = prompts(path)
      assert length(recorded) == 2
      assert Enum.all?(recorded, &(Enum.at(&1, at) == @recorded))
    end
  end

  describe "the launch's prompt passes (critère 2)" do
    for mode <- @modes do
      test "#{mode}: a recorded prompt that is not the launch's is dropped from every record",
           %{tmp_dir: tmp_dir} do
        {pod_dir, path} = install(tmp_dir, unquote(mode))

        assert PromptPins.refresh(pod_dir, path, {:ok, @changed}) == {:refreshed, 2, :changed}

        # The records are all still there, without the key: never `[]`, which the client sends
        # as a prompt with no section.
        assert [_, _] = snapshots(path)
        assert Enum.all?(snapshots(path), &(not Map.has_key?(&1, "systemPrompt")))
      end

      test "#{mode}: refreshed, then recorded again by the client — intact while the prompt " <>
             "holds, refreshed again when it changes, and only the new record",
           %{tmp_dir: tmp_dir} do
        {pod_dir, path} = install(tmp_dir, unquote(mode))
        assert {:refreshed, 2, :changed} = PromptPins.refresh(pod_dir, path, {:ok, @changed})

        # The resume renders @changed and records it, as the client does on its first request.
        client_records(path, unquote(mode), @changed)
        before = sha(path)

        # The second resume, same prompt: nothing to do, byte for byte.
        assert PromptPins.refresh(pod_dir, path, {:ok, @changed}) == {:unchanged, :current}
        assert sha(path) == before

        # A third resume under a prompt changed again: the client's record is the stale one.
        again = @changed <> "\nOne more line.\n"
        assert PromptPins.refresh(pod_dir, path, {:ok, again}) == {:refreshed, 1, :changed}
        assert prompts(path) == [nil, nil, nil]
      end
    end

    test "the count is the stale records only", %{tmp_dir: tmp_dir} do
      {pod_dir, path} = install(tmp_dir, "replace")
      client_records(path, "replace", @changed)
      client_records(path, "replace", @changed)

      # two records of the fixture carry @recorded, two of the client carry @changed
      assert PromptPins.refresh(pod_dir, path, {:ok, @changed}) == {:refreshed, 2, :changed}
      assert [nil, nil, [@changed | _], [@changed | _]] = prompts(path)
    end

    test "the comparison is on the whole text: a prompt that differs by its Spawned at only",
         %{tmp_dir: tmp_dir} do
      # SPBuilder stamps every composition (`**Spawned at**`); the stable part is the same.
      at = fn t -> "# System Prompt — pod\n\n**Spawned at** : #{t}\n\nThe same doctrine.\n" end
      {pod_dir, path} = install(tmp_dir, "append")
      assert {:refreshed, 2, :changed} = PromptPins.refresh(pod_dir, path, {:ok, at.("t1")})
      client_records(path, "append", at.("t1"))

      assert PromptPins.refresh(pod_dir, path, {:ok, at.("t2")}) == {:refreshed, 1, :changed}
    end

    test "a section that only contains the launch's prompt is not the launch's prompt",
         %{tmp_dir: tmp_dir} do
      {pod_dir, path} = install(tmp_dir, "replace")
      # @recorded with its final newline cut: a part of the recorded section, not the section.
      assert {:refreshed, 2, :changed} =
               PromptPins.refresh(pod_dir, path, {:ok, String.trim_trailing(@recorded)})
    end

    for mode <- @modes do
      test "#{mode}: through before_resume, the prompt the spawner composed is the one compared",
           %{tmp_dir: tmp_dir} do
        {pod_dir, path} = install(tmp_dir, unquote(mode))
        compose(pod_dir, @recorded)
        before = sha(path)

        log = capture_log([level: :info], fn -> PromptPins.before_resume(data(pod_dir, true)) end)
        assert log =~ "pod pod-prompt resume: 0 system prompt record(s) refreshed in #{@session}"
        assert log =~ "the recorded prompt is this launch's"
        assert sha(path) == before

        compose(pod_dir, @changed)
        log = capture_log([level: :info], fn -> PromptPins.before_resume(data(pod_dir, true)) end)
        assert log =~ "pod pod-prompt resume: 2 system prompt record(s) refreshed in #{@session}"
        assert log =~ "the recorded prompt is not this launch's"
        refute log =~ "[warning]"
        assert prompts(path) == [nil, nil]
      end
    end

    test "in doubt, refresh: the launch's prompt cannot be read", %{tmp_dir: tmp_dir} do
      {pod_dir, path} = install(tmp_dir, "replace")

      log = capture_log([level: :info], fn -> PromptPins.before_resume(data(pod_dir, true)) end)

      assert log =~ "2 system prompt record(s) refreshed"
      assert log =~ "this launch's prompt could not be read: :enoent"
      assert prompts(path) == [nil, nil]
    end
  end

  describe "the conversation is intact (critère 3)" do
    for mode <- @modes do
      test "#{mode}: no line added or removed, only the prompt of the records goes",
           %{tmp_dir: tmp_dir} do
        {pod_dir, path} = install(tmp_dir, unquote(mode))
        before = lines(path)

        assert {:refreshed, 2, :changed} = PromptPins.refresh(pod_dir, path, {:ok, @changed})
        after_ = lines(path)

        assert length(after_) == length(before)

        rewritten =
          for {{old, new}, n} <- Enum.with_index(Enum.zip(before, after_), 1), old != new do
            old_obj = Jason.decode!(old, objects: :ordered_objects)
            new_obj = Jason.decode!(new, objects: :ordered_objects)

            # same keys in the same order, at the top and in the attachment, less the one key
            assert keys(old_obj) == keys(new_obj), "line #{n}: keys changed"
            assert keys(old_obj["attachment"]) -- ["systemPrompt"] == keys(new_obj["attachment"])

            old_map = Jason.decode!(old)
            new_map = Jason.decode!(new)
            assert Map.delete(old_map, "attachment") == Map.delete(new_map, "attachment")
            assert Map.delete(old_map["attachment"], "systemPrompt") == new_map["attachment"]

            n
          end

        # the two prompt_snapshot lines, and nothing else
        assert rewritten == [2, 6]

        # Every other line — the turns, the messages — is byte for byte, and the chain holds.
        for {old, new} <- Enum.zip(before, after_), not (old =~ ~s("prompt_snapshot")) do
          assert old == new
        end

        chain = fn ls ->
          for l <- ls,
              l != "",
              %{"uuid" => uuid} = obj <- [Jason.decode!(l)],
              do: {uuid, obj["parentUuid"]}
        end

        assert chain.(after_) == chain.(before)
      end
    end
  end

  describe "nothing changed, nothing touched (critère 4)" do
    for mode <- @modes do
      test "#{mode}: recorded = the launch's → the file is the same, byte for byte",
           %{tmp_dir: tmp_dir} do
        {pod_dir, path} = install(tmp_dir, unquote(mode))
        before = sha(path)
        %File.Stat{mtime: mtime, inode: inode} = File.stat!(path)

        assert PromptPins.refresh(pod_dir, path, {:ok, @recorded}) == {:unchanged, :current}
        assert sha(path) == before
        assert %File.Stat{mtime: ^mtime, inode: ^inode} = File.stat!(path)
      end
    end

    test "records already without a prompt: the client renders the launch's, nothing to do",
         %{tmp_dir: tmp_dir} do
      {pod_dir, path} = install(tmp_dir, "replace")
      assert {:refreshed, 2, :changed} = PromptPins.refresh(pod_dir, path, {:ok, @changed})
      before = sha(path)

      assert PromptPins.refresh(pod_dir, path, {:ok, @recorded}) == {:unchanged, :no_record}
      assert sha(path) == before
    end
  end

  describe "a transcript not understood stays intact, and says so (critère 5)" do
    for mode <- @modes do
      test "#{mode}: a line that is not JSON (a write cut short)", %{tmp_dir: tmp_dir} do
        last =
          length(String.split(File.read!(Path.join(@fixtures, "#{unquote(mode)}.jsonl")), "\n"))

        edit = &(&1 <> ~s({"type":"user","mess))

        log = assert_intact(tmp_dir, unquote(mode), edit, {:not_json, last})
        assert log =~ "line #{last} is not JSON"
      end
    end

    test "a line in the middle that is not JSON", %{tmp_dir: tmp_dir} do
      edit = fn raw -> String.replace(raw, "\n", "\nnot json\n", global: false) end
      log = assert_intact(tmp_dir, "replace", edit, {:not_json, 2})
      assert log =~ "line 2 is not JSON"
    end

    test "a line that is JSON and not an object", %{tmp_dir: tmp_dir} do
      edit = fn raw -> String.replace(raw, "\n", "\n[1,2]\n", global: false) end
      log = assert_intact(tmp_dir, "replace", edit, {:not_an_object, 2})
      assert log =~ "line 2 is not a JSON object"
    end

    test "a prompt that is one text, not a list of sections", %{tmp_dir: tmp_dir} do
      edit = &edit_first_snapshot(&1, fn att -> %{att | "systemPrompt" => @recorded} end)
      log = assert_intact(tmp_dir, "replace", edit, {:unexpected_record, 2})
      assert log =~ "line 2: prompt_snapshot.systemPrompt of an unexpected shape"
    end

    test "a section that is not a text", %{tmp_dir: tmp_dir} do
      edit =
        &String.replace(&1, ~s("systemPrompt":["<vendor), ~s("systemPrompt":[{"text":1},"<vendor),
          global: false
        )

      assert_intact(tmp_dir, "append", edit, {:unexpected_record, 2})
    end

    for mode <- @modes do
      test "#{mode}: records renamed by a new binary — turns, and no prompt_snapshot",
           %{tmp_dir: tmp_dir} do
        edit =
          &String.replace(&1, ~s("type":"prompt_snapshot"), ~s("type":"prompt_snapshot_v2"))

        log = assert_intact(tmp_dir, unquote(mode), edit, :no_snapshot)
        assert log =~ "a session with turns and no prompt_snapshot"
      end
    end
  end

  describe "never on a creation nor a live session (critère 6)" do
    test "a creation (no resume) is not read: the old prompt stays", %{tmp_dir: tmp_dir} do
      {pod_dir, path} = install(tmp_dir, "replace")
      compose(pod_dir, @changed)
      before = sha(path)

      log = capture_log([level: :info], fn -> PromptPins.before_resume(data(pod_dir, false)) end)

      assert sha(path) == before
      refute log =~ "system prompt"
    end

    test "a launcher still alive after the reap: not touched, said", %{tmp_dir: tmp_dir} do
      {pod_dir, path} = install(tmp_dir, "replace")
      compose(pod_dir, @changed)
      before = sha(path)

      log =
        capture_log([level: :info], fn ->
          PromptPins.before_resume(data(pod_dir, true), fn "pod-prompt" -> true end)
        end)

      assert sha(path) == before
      assert log =~ "pod pod-prompt resume: its launcher is still alive"
    end
  end

  describe "what is not a conversation" do
    test "no turn: nothing to do", %{tmp_dir: tmp_dir} do
      {pod_dir, path} = install(tmp_dir, "replace")
      File.write!(path, ~s({"type":"mode","mode":"normal"}\n))

      assert PromptPins.refresh(pod_dir, path, {:ok, @changed}) == {:unchanged, :no_conversation}
    end

    test "no transcript: nothing read, nothing said", %{tmp_dir: tmp_dir} do
      pod_dir = Path.join(tmp_dir, "pod_empty")
      compose(pod_dir, @changed)

      log = capture_log([level: :info], fn -> PromptPins.before_resume(data(pod_dir, true)) end)
      refute log =~ "system prompt"
    end
  end

  defp keys(%Jason.OrderedObject{values: values}), do: Enum.map(values, &elem(&1, 0))

  defp alter(path, fun), do: File.write!(path, fun.(File.read!(path)))

  # The first prompt_snapshot line, its attachment passed through `fun`.
  defp edit_first_snapshot(raw, fun) do
    {before, [line | rest]} =
      raw |> String.split("\n") |> Enum.split_while(&(not (&1 =~ ~s("prompt_snapshot"))))

    obj = Jason.decode!(line)
    Enum.join(before ++ [Jason.encode!(Map.update!(obj, "attachment", fun)) | rest], "\n")
  end

  defp assert_intact(tmp_dir, mode, edit, cause) do
    {pod_dir, path} = install(tmp_dir, mode)
    alter(path, edit)
    compose(pod_dir, @changed)
    before = sha(path)

    assert {:intact, ^cause} = PromptPins.refresh(pod_dir, path, {:ok, @changed})
    assert sha(path) == before

    log =
      capture_log([level: :info], fn ->
        assert :ok = PromptPins.before_resume(data(pod_dir, true, "pod-x-#{mode}"))
      end)

    assert sha(path) == before
    assert log =~ "[warning]"
    assert log =~ "pod pod-x-#{mode} resume: transcript #{@session}.jsonl NOT understood"
    log
  end
end
