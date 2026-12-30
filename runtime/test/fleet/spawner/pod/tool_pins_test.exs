defmodule Fleet.Spawner.Pod.ToolPinsTest do
  # Serial: the MCP provider override (one case) is application-global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Fleet.Spawner.Pod.ToolPins

  @moduletag :tmp_dir

  # Two transcripts at the shape Claude Code 2.1.327 writes them, built from the records of a real
  # pod's transcript (shortened, identifiers replaced): `eager` records the fleet's tools in
  # `prompt_snapshot.tools` (they are `alwaysLoad`), `deferred` in `deferred_tools_record.entries`
  # once ToolSearch loaded them. Both carry `get_work_item` and `submit_result` as recorded.
  @fixtures Path.expand("../../../fixtures/tool_pins", __DIR__)
  @modes ["eager", "deferred"]
  @session "0e5f1a2b-3c4d-4e5f-8a6b-7c8d9e0f1a2b"

  # Those two tools as the server serves them. `submit_result` carries `…` where the transcript
  # recorded `...`: the client rewrites it.
  @get_work_item %{
    "name" => "get_work_item",
    "description" =>
      ~s(Fetch your next task from the LCARS fleet. Returns {"done":true} when there is no task ) <>
        ~s[left (you then stop), otherwise {"done":false,"work_item":{...}}.],
    "inputSchema" => %{"type" => "object", "properties" => %{}}
  }

  @submit_result %{
    "name" => "submit_result",
    "description" =>
      "Return a task's structured result to the LCARS fleet, in `payload`. `work_item_id` " <>
        "REQUIRED = the `work_item_id` returned by `get_work_item` (the task you are closing): " <>
        "the fleet correlates your deliverable to THIS specific task, never to \"the most " <>
        "recent one\".",
    "inputSchema" => %{
      "type" => "object",
      "properties" => %{
        "payload" => %{
          "type" => "object",
          "description" =>
            "Le résultat structuré de ta tâche. SI TU ES UN JUGE : l'enveloppe de verdict " <>
              "(`decision`, `reason`, …) ET, sous `details.findings`, la charge MACHINE de tes " <>
              ~s(findings — `%{"findings" => [%{"severity" => "critical"|"important"|) <>
              ~s("minor", "category" => …, "description" => …}, …]}`. Ta prose est lue par ) <>
              "des humains ; cette charge est lue par le RAIL : c'est elle qui permet à la carte " <>
              "du projet de peser ton verdict au lieu de seulement le compter. L'omettre ne " <>
              "casse rien et ne perd que ça — mais elle est perdue pour de bon."
        },
        "work_item_id" => %{
          "type" => "string",
          "description" =>
            "OBLIGATOIRE : l'identifiant reçu de get_work_item, rappelé ICI, au premier niveau."
        }
      },
      "required" => ["payload"]
    }
  }

  # A served tool the transcript never recorded: it changes nothing.
  @ci_trial %{
    "name" => "ci_trial",
    "description" => "Joue la CI.",
    "inputSchema" => %{"type" => "object", "properties" => %{}}
  }

  @served [@get_work_item, @submit_result, @ci_trial]

  # The change #308 measured on `toolchain_request`: a property added to a served schema.
  @changed [
    @get_work_item,
    put_in(@submit_result, ["inputSchema", "properties", "run"], %{"type" => "string"}),
    @ci_trial
  ]

  defp install(tmp_dir, mode) do
    pod_dir = Path.join(tmp_dir, "pod_#{mode}")
    dir = Path.join([pod_dir, ".claude", "projects", "-home-pod"])
    File.mkdir_p!(dir)
    path = Path.join(dir, "#{@session}.jsonl")
    File.cp!(Path.join(@fixtures, "#{mode}.jsonl"), path)
    {pod_dir, path}
  end

  defp sha(path), do: :crypto.hash(:sha256, File.read!(path))

  defp lines(path), do: path |> File.read!() |> String.split("\n")

  defp records(path) do
    for line <- lines(path),
        line != "",
        %{"type" => "attachment", "attachment" => %{"type" => type} = att} <- [
          Jason.decode!(line)
        ],
        type in ["prompt_snapshot", "deferred_tools_record"],
        do: att
  end

  defp definitions(path) do
    path
    |> records()
    |> Enum.flat_map(&(Map.get(&1, "tools", []) ++ Map.get(&1, "entries", [])))
  end

  defp data(pod_dir, resume, pod_id \\ "pod-pins") do
    %{
      resume: resume,
      pod_id: pod_id,
      pod_dir: pod_dir,
      session_id: @session,
      cap_profile: %Fleet.CapProfile{kind: "CapabilityProfile", metadata: %{}, spec: %{}}
    }
  end

  describe "a changed definition passes (critère 1)" do
    for mode <- @modes do
      test "#{mode}: a served definition that changed retires every tool record",
           %{tmp_dir: tmp_dir} do
        {pod_dir, path} = install(tmp_dir, unquote(mode))
        assert definitions(path) != [], "the fixture must record definitions to begin with"

        assert {:retired, records, defs, :changed} =
                 ToolPins.retire(pod_dir, path, {:ok, @changed})

        assert records > 0 and defs > 0

        # The fixture's records are all still there, every one emptied of its definitions.
        assert definitions(path) == []

        for att <- records(path) do
          case att["type"] do
            "prompt_snapshot" -> assert att["tools"] in [nil, []]
            "deferred_tools_record" -> assert att["entries"] == []
          end
        end
      end
    end

    test "a recorded fleet tool the server no longer serves counts as changed",
         %{tmp_dir: tmp_dir} do
      {pod_dir, path} = install(tmp_dir, "eager")

      assert {:retired, _, _, :changed} =
               ToolPins.retire(pod_dir, path, {:ok, [@get_work_item, @ci_trial]})

      assert definitions(path) == []
    end
  end

  describe "the conversation is intact (critère 2)" do
    for mode <- @modes do
      test "#{mode}: no line added or removed, only the two fields change", %{tmp_dir: tmp_dir} do
        {pod_dir, path} = install(tmp_dir, unquote(mode))
        before = lines(path)

        assert {:retired, _, _, :changed} = ToolPins.retire(pod_dir, path, {:ok, @changed})
        after_ = lines(path)

        assert length(after_) == length(before)

        rewritten =
          for {{old, new}, n} <- Enum.with_index(Enum.zip(before, after_), 1), old != new do
            old_obj = Jason.decode!(old, objects: :ordered_objects)
            new_obj = Jason.decode!(new, objects: :ordered_objects)

            # same keys in the same order, at the top and in the attachment
            assert keys(old_obj) == keys(new_obj), "line #{n}: keys changed"
            assert keys(old_obj["attachment"]) == keys(new_obj["attachment"])

            old_map = Jason.decode!(old)
            new_map = Jason.decode!(new)
            field = record_field(old_map["attachment"]["type"])

            assert new_map["attachment"][field] == []
            assert Map.delete(old_map, "attachment") == Map.delete(new_map, "attachment")

            assert Map.delete(old_map["attachment"], field) ==
                     Map.delete(new_map["attachment"], field)

            n
          end

        assert rewritten != []

        # Every other line — messages, tool calls — is byte for byte, and the chain holds.
        chain = fn ls ->
          for l <- ls,
              l != "",
              %{"uuid" => uuid} = obj <- [Jason.decode!(l)],
              do: {uuid, obj["parentUuid"]}
        end

        assert chain.(after_) == chain.(before)
      end
    end

    test "a record already empty is not rewritten", %{tmp_dir: tmp_dir} do
      {pod_dir, path} = install(tmp_dir, "eager")
      # The first snapshot (line 4, written before the first request) is given an empty field.
      alter(path, fn raw ->
        String.replace(
          raw,
          ~s("type":"prompt_snapshot",),
          ~s("type":"prompt_snapshot","tools":[],),
          global: false
        )
      end)

      empty_snapshot = Enum.at(lines(path), 3)
      assert empty_snapshot =~ ~s("tools":[])

      assert {:retired, 1, 4, :changed} = ToolPins.retire(pod_dir, path, {:ok, @changed})
      assert Enum.at(lines(path), 3) == empty_snapshot
    end
  end

  describe "nothing changed, nothing touched (critère 3)" do
    for mode <- @modes do
      test "#{mode}: recorded = served (`…` read as `...`) → the file is the same, byte for byte",
           %{tmp_dir: tmp_dir} do
        {pod_dir, path} = install(tmp_dir, unquote(mode))
        before = sha(path)
        %File.Stat{mtime: mtime, inode: inode} = File.stat!(path)

        assert ToolPins.retire(pod_dir, path, {:ok, @served}) == {:unchanged, :current}
        assert sha(path) == before
        assert %File.Stat{mtime: ^mtime, inode: ^inode} = File.stat!(path)
      end
    end

    test "the native tools recorded alongside are not compared", %{tmp_dir: tmp_dir} do
      # Bash, ToolSearch and TaskList are recorded and never served by the fleet.
      {pod_dir, path} = install(tmp_dir, "deferred")
      names = path |> definitions() |> Enum.map(& &1["name"])
      assert "Bash" in names and "TaskList" in names

      assert ToolPins.retire(pod_dir, path, {:ok, @served}) == {:unchanged, :current}
    end
  end

  describe "in doubt, retire (critère 4)" do
    for mode <- @modes do
      test "#{mode}: the current definitions cannot be read → retired", %{tmp_dir: tmp_dir} do
        {pod_dir, path} = install(tmp_dir, unquote(mode))

        assert {:retired, _, _, {:unreadable, :econnrefused}} =
                 ToolPins.retire(pod_dir, path, {:error, :econnrefused})

        assert definitions(path) == []
      end
    end

    test "a provider that does not serve its definitions is unreadable: the pass retires",
         %{tmp_dir: tmp_dir} do
      # The test provider (MCPSocketStub) has no served_tools/1.
      {pod_dir, path} = install(tmp_dir, "eager")

      log = capture_log([level: :info], fn -> ToolPins.before_resume(data(pod_dir, true)) end)

      assert definitions(path) == []
      assert log =~ "pod pod-pins resume: 1 tool definition record(s) retired"
      assert log =~ "served_tools_not_provided"
    end
  end

  describe "a transcript not understood stays intact, and says so (critère 5)" do
    for mode <- @modes do
      test "#{mode}: a line that is not JSON (a write cut short)", %{tmp_dir: tmp_dir} do
        # the cut line comes after the fixture's last newline
        last =
          length(String.split(File.read!(Path.join(@fixtures, "#{unquote(mode)}.jsonl")), "\n"))

        edit = &(&1 <> ~s({"type":"user","mess))

        log = assert_intact(tmp_dir, unquote(mode), edit, {:not_json, last})
        assert log =~ "line #{last} is not JSON"
      end
    end

    test "a line in the middle that is not JSON", %{tmp_dir: tmp_dir} do
      edit = fn raw -> String.replace(raw, "\n", "\nnot json\n", global: false) end
      log = assert_intact(tmp_dir, "eager", edit, {:not_json, 2})
      assert log =~ "line 2 is not JSON"
    end

    for mode <- @modes do
      test "#{mode}: records renamed by a new binary — turns, and no record expected",
           %{tmp_dir: tmp_dir} do
        edit = fn raw ->
          raw
          |> String.replace(~s("type":"prompt_snapshot"), ~s("type":"prompt_snapshot_v2"))
          |> String.replace(~s("type":"deferred_tools_record"), ~s("type":"tool_records_v2"))
        end

        log = assert_intact(tmp_dir, unquote(mode), edit, :no_tool_record)

        assert log =~
                 "a session with turns and no prompt_snapshot.tools nor deferred_tools_record"
      end
    end

    test "a record field of an unexpected shape", %{tmp_dir: tmp_dir} do
      edit = &String.replace(&1, ~s("tools":[), ~s("tools":{"v2":[), global: false)
      # keep it JSON: close the object where the array closed (the snapshot's last key follows)
      edit = fn raw ->
        raw
        |> edit.()
        |> String.replace(~s(],"cliPrefix"), ~s(]},"cliPrefix"), global: false)
      end

      log = assert_intact(tmp_dir, "eager", edit, {:unexpected_record, "prompt_snapshot", 5})
      assert log =~ "prompt_snapshot of an unexpected shape"
    end

    test "every resume logs how many records it retired, none included", %{tmp_dir: tmp_dir} do
      {pod_dir, path} = install(tmp_dir, "eager")
      before = sha(path)

      Application.put_env(:lcars_fleet, :spawner_mcp_socket_provisioner, __MODULE__.Serving)
      Application.put_env(:lcars_fleet, :tool_pins_test_served, @served)

      on_exit(fn ->
        Application.put_env(
          :lcars_fleet,
          :spawner_mcp_socket_provisioner,
          Fleet.Spawner.MCPSocketStub
        )

        Application.delete_env(:lcars_fleet, :tool_pins_test_served)
      end)

      log = capture_log([level: :info], fn -> ToolPins.before_resume(data(pod_dir, true)) end)
      assert log =~ "pod pod-pins resume: 0 tool definition record(s) retired"
      assert sha(path) == before

      Application.put_env(:lcars_fleet, :tool_pins_test_served, @changed)
      log = capture_log([level: :info], fn -> ToolPins.before_resume(data(pod_dir, true)) end)
      assert log =~ "pod pod-pins resume: 1 tool definition record(s) retired"
      assert log =~ "a served definition changed"
      refute log =~ "[warning]"
    end
  end

  describe "never on a live session (critère 6)" do
    test "a creation (no resume) is not read: stale definitions stay", %{tmp_dir: tmp_dir} do
      {pod_dir, path} = install(tmp_dir, "eager")
      before = sha(path)

      log = capture_log([level: :info], fn -> ToolPins.before_resume(data(pod_dir, false)) end)

      assert sha(path) == before
      refute log =~ "tool definition"
    end

    test "a launcher still alive after the reap: not touched, said", %{tmp_dir: tmp_dir} do
      {pod_dir, path} = install(tmp_dir, "eager")
      before = sha(path)

      log =
        capture_log([level: :info], fn ->
          ToolPins.before_resume(data(pod_dir, true), fn "pod-pins" -> true end)
        end)

      assert sha(path) == before
      assert log =~ "pod pod-pins resume: its launcher is still alive"
    end
  end

  describe "what is not a conversation" do
    test "no turn, no record: nothing to do", %{tmp_dir: tmp_dir} do
      {pod_dir, path} = install(tmp_dir, "eager")
      File.write!(path, ~s({"type":"mode","mode":"normal"}\n))

      assert ToolPins.retire(pod_dir, path, {:ok, @changed}) == {:unchanged, :no_conversation}
    end

    test "records without any fleet tool (the probe's): left alone", %{tmp_dir: tmp_dir} do
      {pod_dir, path} = install(tmp_dir, "eager")

      alter(path, fn raw ->
        raw
        |> String.split("\n")
        |> Enum.map_join("\n", fn
          "" ->
            ""

          line ->
            case Jason.decode!(line) do
              %{"attachment" => %{"type" => "prompt_snapshot", "tools" => tools}} = obj ->
                natives = Enum.reject(tools, &(&1["server"] == "fleet"))
                Jason.encode!(put_in(obj, ["attachment", "tools"], natives))

              _ ->
                line
            end
        end)
      end)

      before = sha(path)

      assert ToolPins.retire(pod_dir, path, {:error, :no_server}) ==
               {:unchanged, :no_fleet_definition}

      assert sha(path) == before
    end
  end

  defp keys(%Jason.OrderedObject{values: values}), do: Enum.map(values, &elem(&1, 0))

  defp record_field("prompt_snapshot"), do: "tools"
  defp record_field("deferred_tools_record"), do: "entries"

  defp alter(path, fun), do: File.write!(path, fun.(File.read!(path)))

  defp assert_intact(tmp_dir, mode, edit, cause) do
    {pod_dir, path} = install(tmp_dir, mode)
    alter(path, edit)
    before = sha(path)

    assert {:intact, ^cause} = ToolPins.retire(pod_dir, path, {:ok, @changed})
    assert sha(path) == before

    log =
      capture_log([level: :info], fn ->
        assert :ok = ToolPins.before_resume(data(pod_dir, true, "pod-x-#{mode}"))
      end)

    assert sha(path) == before
    assert log =~ "[warning]"
    assert log =~ "pod pod-x-#{mode} resume: transcript #{@session}.jsonl NOT understood"
    log
  end

  defmodule Serving do
    @moduledoc false
    # A provider that serves the definitions the case put in the application env.
    alias Fleet.Spawner.MCPSocketStub

    def ensure_pod_socket(pod_id, tools), do: MCPSocketStub.ensure_pod_socket(pod_id, tools)
    def release_pod_socket(pod_id), do: MCPSocketStub.release_pod_socket(pod_id)

    def served_tools(_tools),
      do: {:ok, Application.fetch_env!(:lcars_fleet, :tool_pins_test_served)}
  end
end
