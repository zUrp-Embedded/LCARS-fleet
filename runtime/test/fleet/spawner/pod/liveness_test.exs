defmodule Fleet.Spawner.Pod.LivenessTest do
  @moduledoc """
  Unobservable samples return true from liveness_moved?/2 so the deadline re-arms;
  a measurement gap must not count as inactivity.
  """
  use ExUnit.Case, async: true

  alias Fleet.Spawner.Pod.Liveness
  alias Fleet.Spawner.Pod.ToolWait

  test "no baseline (first tick) → moved (alive)" do
    assert Liveness.liveness_moved?(nil, {10, 5})
  end

  test "a growing signal → moved (jsonl OR cpu)" do
    assert Liveness.liveness_moved?({10, 5}, {11, 5})
    assert Liveness.liveness_moved?({10, 5}, {10, 6})
  end

  test "genuine silence (at least one signal readable, neither grew) → NOT moved" do
    refute Liveness.liveness_moved?({10, 5}, {10, 5})
    refute Liveness.liveness_moved?({10, nil}, {10, nil})
    refute Liveness.liveness_moved?({nil, 5}, {nil, 5})
  end

  test "UNOBSERVABLE new sample (both nil) → moved (re-probe), never counted as silence" do
    assert Liveness.liveness_moved?({10, 5}, {nil, nil})
    assert Liveness.liveness_moved?({nil, nil}, {nil, nil})
  end

  test "3-tuple probe (pane hash): a pane CHANGE alone is movement — the in-generation signal" do
    # jsonl frozen between message boundaries + holder cpu idle + TUI repainting = alive.
    assert Liveness.liveness_moved?({10, 5, 111}, {10, 5, 222})
    refute Liveness.liveness_moved?({10, 5, 111}, {10, 5, 111})
    # A nil hash on either side proves nothing (capture failure never counts as movement).
    refute Liveness.liveness_moved?({10, 5, nil}, {10, 5, 333})
    refute Liveness.liveness_moved?({10, 5, 111}, {10, 5, nil})
    assert Liveness.liveness_moved?({10, 5, 111}, {11, 5, 111})
    assert Liveness.liveness_moved?({10, 5, 111}, {nil, nil, nil})
    assert Liveness.unobservable?({nil, nil, nil})
  end

  test "unobservable?/1 flags the fully-nil sample (the tick handler logs the degrade)" do
    assert Liveness.unobservable?({nil, nil})
    refute Liveness.unobservable?({10, nil})
    refute Liveness.unobservable?({nil, 5})
    refute Liveness.unobservable?({10, 5})
  end

  test "4-tuple: the MCP marker ALONE is movement — a pod whose only sign of life is talking to us" do
    assert Liveness.liveness_moved?({10, 5, 42, 1_700_000_000}, {10, 5, 42, 1_700_000_030})
  end

  test "4-tuple: a marker that stops moving contributes NOTHING (an old call is not a live pod)" do
    # A recent but unchanged marker must not keep a pod alive indefinitely.
    refute Liveness.liveness_moved?({10, 5, 42, 1_700_000_000}, {10, 5, 42, 1_700_000_000})
  end

  test "4-tuple fully nil → UNOBSERVABLE, so moved (re-probe), and flagged for the degrade log" do
    assert Liveness.liveness_moved?({1, 1, 1, 1}, {nil, nil, nil, nil})
    assert Liveness.unobservable?({nil, nil, nil, nil})
  end

  test "4-tuple: a nil marker proves nothing either way (absence of MCP is not silence)" do
    refute Liveness.liveness_moved?({10, 5, 42, nil}, {10, 5, 42, nil})
    assert Liveness.liveness_moved?({10, 5, 42, nil}, {11, 5, 42, nil})
  end

  # An upgrade or injected probe can change tuple shape between ticks.
  test "sample shapes of DIFFERENT arity are UNKNOWN, not a crash and not silence" do
    assert Liveness.liveness_moved?({10, 5, 42}, {10, 5, 42, 1_700_000_000})
    assert Liveness.liveness_moved?({10, 5, 42, 1_700_000_000}, {10, 5, 42})
    assert Liveness.liveness_moved?({10, 5}, {10, 5, 42, 1_700_000_000})
    assert Liveness.liveness_moved?(:garbage, {10, 5, 42, 1_700_000_000})
  end

  test "the marker path is derived from the SOCKET path — one name, two domains" do
    # Layout shares the filename across domains that cannot call each other.
    assert Fleet.Layout.pod_mcp_activity_marker("/run/mcp/pod-7/sock") ==
             "/run/mcp/pod-7/last_tool_call"
  end

  @tag :tmp_dir
  test "liveness_sample/1 reads the marker's mtime, and answers nil when there is none",
       %{tmp_dir: dir} do
    # Exercise the on-disk signal crossing, including File.stat, without stubbing it.
    socket = Path.join(dir, "sock")
    # Supply the state needed by the other signals so their reads cannot fail on missing fields.
    state = %{
      mcp_socket_path: socket,
      pod_dir: dir,
      pod_id: "pod-liveness-marker",
      session_id: "0badcafe-0000-4000-8000-000000000001"
    }

    assert {_jsonl, _cpu, _pane, nil, _wait} = Liveness.liveness_sample(state)

    marker = Fleet.Layout.pod_mcp_activity_marker(socket)
    :ok = File.touch(marker, 1_700_000_000)

    assert {_jsonl2, _cpu2, _pane2, 1_700_000_000, _wait2} = Liveness.liveness_sample(state)
  end

  @tag :tmp_dir
  test "a pod with NO socket path recorded samples nil there, it does not raise", %{tmp_dir: dir} do
    assert {_j, _c, _p, nil, _w} =
             Liveness.liveness_sample(%{
               pod_dir: dir,
               pod_id: "pod-liveness-nosocket",
               session_id: "0badcafe-0000-4000-8000-000000000001"
             })
  end

  # Beta, 2026-10-04 : le qualifier de basilisk PR #406 attendait sa propre compilation (Bash,
  # `timeout` 600 s) ; aucun des quatre signaux ne bouge pendant une commande au premier plan, et
  # il a été tué à 300 s de « silence ».
  describe "an agent waiting on its own tool call is alive — within the call's own bound" do
    @session "0badcafe-0000-4000-8000-000000000002"

    test "5-tuple: :waiting ALONE is movement; :none with nothing else moving is silence" do
      assert Liveness.liveness_moved?({10, 5, 42, 7, :waiting}, {10, 5, 42, 7, :waiting})
      assert Liveness.liveness_moved?({10, 5, 42, 7, :none}, {10, 5, 42, 7, :waiting})
      refute Liveness.liveness_moved?({10, 5, 42, 7, :waiting}, {10, 5, 42, 7, :none})
      assert Liveness.liveness_moved?({10, 5, 42, 7, :none}, {11, 5, 42, 7, :none})
      assert Liveness.unobservable?({nil, nil, nil, nil, nil})
      # The upgrade tick (4 → 5) is UNKNOWN, never silence.
      assert Liveness.liveness_moved?({10, 5, 42, 7}, {10, 5, 42, 7, :none})
    end

    defp session_file(dir),
      do: Path.join([dir, ".claude", "projects", "-home-p", @session <> ".jsonl"])

    defp write_session(dir, records) do
      file = session_file(dir)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, Enum.map_join(records, "\n", &JSON.encode!/1) <> "\n")
      file
    end

    defp sample(dir) do
      Liveness.liveness_sample(%{pod_dir: dir, pod_id: "pod-liveness-wait", session_id: @session})
    end

    defp sample_with(dir, records) do
      write_session(dir, records)
      {_j, _c, _p, _m, wait} = sample(dir)
      wait
    end

    defp ago(ms),
      do: DateTime.utc_now() |> DateTime.add(-ms, :millisecond) |> DateTime.to_iso8601()

    defp call(id, ts, input, name \\ "Bash"),
      do: %{
        "type" => "assistant",
        "timestamp" => ts,
        "message" => %{
          "content" => [%{"type" => "tool_use", "id" => id, "name" => name, "input" => input}]
        }
      }

    defp result(id),
      do: %{
        "type" => "user",
        "timestamp" => ago(0),
        "message" => %{"content" => [%{"type" => "tool_result", "tool_use_id" => id}]}
      }

    @tag :tmp_dir
    test "a call without its result, younger than its timeout: :waiting", %{tmp_dir: dir} do
      assert sample_with(dir, [call("a", ago(400_000), %{"timeout" => 600_000})]) == :waiting
    end

    @tag :tmp_dir
    test "its result arrived: :none", %{tmp_dir: dir} do
      assert sample_with(dir, [call("a", ago(1000), %{}), result("a")]) == :none
    end

    @tag :tmp_dir
    test "past its own timeout and the grace: :none — a hung tool keeps nobody alive",
         %{tmp_dir: dir} do
      assert sample_with(dir, [call("a", ago(120_000), %{"timeout" => 30_000})]) == :none
    end

    @tag :tmp_dir
    test "a timeout above Claude Code's ceiling is capped at 600 s", %{tmp_dir: dir} do
      assert sample_with(dir, [call("a", ago(700_000), %{"timeout" => 3_600_000})]) == :none
    end

    @tag :tmp_dir
    test "a fleet MCP call (run_probe: up to 20 min) is bounded by the bridge, not by Bash's 600 s",
         %{tmp_dir: dir} do
      probe = call("p", ago(18 * 60_000), %{"probe" => "test-relevance"}, "mcp__fleet__run_probe")
      assert sample_with(dir, [probe]) == :waiting

      late = call("p", ago(40 * 60_000), %{}, "mcp__fleet__run_probe")
      assert sample_with(dir, [late]) == :none
    end

    @tag :tmp_dir
    test "calls in parallel: the LATEST bound of those still pending counts", %{tmp_dir: dir} do
      long = call("a", ago(400_000), %{"timeout" => 600_000})
      short = call("b", ago(100_000), %{"timeout" => 30_000})
      assert sample_with(dir, [long, short]) == :waiting
    end

    test "the MCP bound is the bridge's own read timeout — one value, two languages" do
      bridge = File.read!(Path.join(File.cwd!(), "bin/fleet_mcp_stdio_bridge.py"))

      [_, secs] =
        Regex.run(
          ~r/READ_TIMEOUT = float\(os\.environ\.get\("LCARS_MCP_READ_TIMEOUT", "(\d+)"\)\)/,
          bridge
        )

      assert Liveness.mcp_wait_ceiling_ms() == String.to_integer(secs) * 1000
    end

    @tag :tmp_dir
    test "no session file: nil (unobservable, not silence)", %{tmp_dir: dir} do
      state = %{pod_dir: dir, pod_id: "pod-liveness-nofile", session_id: @session}
      assert {_j, _c, _p, _m, nil} = Liveness.liveness_sample(state)
    end
  end

  # Les juges d'als-app PR 145, 2026-11-05 : `run_probe` déplacé en arrière-plan par le harnais, des
  # mutations en `run_in_background`. Le texte de déplacement EST un `tool_result` : l'appel passait
  # pour résolu, et le pod était tué à 300 s de « silence » en attendant sa propre tâche.
  describe "an agent waiting on a task passed to the background is alive — within the task's bound" do
    @mcp_bound_ms 2_100_000
    @bash_bound_ms 1_800_000
    @grace_ms 60_000
    @margin_ms 5_000
    @t 600_000

    # Les formes sont celles du harnais : Claude Code 2.1.318, relevées dans son binaire.
    @mcp_forms [
      {"after 120 s",
       ~s(MCP tool "fleet/run_probe" is still running after 120s. It was moved to the background as ) <>
         ~s(task kts86b32o and keeps running; you'll receive a notification with the result when it completes.)},
      {"to deliver a message",
       ~s(MCP tool "fleet/run_probe" was moved to the background as task kts86b32o so that a message ) <>
         "that arrived while it was running can reach you; it was not interrupted and keeps running"}
    ]

    @bash_forms [
      {"run_in_background",
       "Command running in background with ID: booidh9pw. Output is being written to: /tmp/t/booidh9pw.output."},
      {"manually backgrounded",
       "Command was manually backgrounded by user with ID: booidh9pw. Output is being written to: /tmp/t/o."},
      {"to deliver a message",
       "Command was moved to the background (ID: booidh9pw) so that a message that arrived while it was " <>
         "running can reach you; it was not interrupted. Output is being written to: /tmp/t/o."},
      {"after running for a while",
       "Command was moved to the background (ID: booidh9pw) after running for 600s. " <>
         "Output is being written to: /tmp/t/o."},
      {"past its timeout",
       "Command did not complete within its 600s timeout and was moved to the background (ID: booidh9pw). " <>
         "Output is being written to: /tmp/t/o."}
    ]

    @mcp_moved ~s(MCP tool "fleet/run_probe" is still running after 120s. It was moved to the background as task kts86b32o and keeps running.)
    @bash_moved "Command running in background with ID: booidh9pw. Output is being written to: /tmp/t/o."
    @bash_use "toolu_01Ti6LT7jerH2nVWCGSE84jz"
    @mcp_use "toolu_01mcp"

    defp mcp_call(id, ts),
      do: call(id, ts, %{"probe" => "test-relevance"}, "mcp__fleet__run_probe")

    defp bash_call(id, ts), do: call(id, ts, %{"command" => "./mutate.sh", "timeout" => 30_000})

    defp text_result(id, content, extra \\ %{}) do
      Map.merge(
        %{
          "type" => "user",
          "timestamp" => ago(0),
          "message" => %{
            "role" => "user",
            "content" => [%{"type" => "tool_result", "tool_use_id" => id, "content" => content}]
          }
        },
        extra
      )
    end

    defp bash_note(task, tool_use) do
      "<task-notification>\n<task-id>#{task}</task-id>\n<tool-use-id>#{tool_use}</tool-use-id>\n" <>
        "<output-file>/tmp/t/#{task}.output</output-file>\n<status>completed</status>\n" <>
        ~s(<summary>Background command "mutations" completed \(exit code 0\)</summary>\n) <>
        "</task-notification>"
    end

    defp mcp_note(task, result \\ "{}") do
      "<task-notification>\n<task-id>#{task}</task-id>\n<status>completed</status>\n" <>
        "<summary>MCP task #{task} (fleet/run_probe) completed.</summary>\n" <>
        "<result>#{result}</result>\n</task-notification>"
    end

    defp delivered(:user, xml) do
      %{
        "type" => "user",
        "timestamp" => ago(0),
        "origin" => %{"kind" => "task-notification"},
        "message" => %{"role" => "user", "content" => xml}
      }
    end

    defp delivered(:attachment, xml) do
      %{
        "type" => "attachment",
        "timestamp" => ago(0),
        "attachment" => %{
          "type" => "queued_command",
          "commandMode" => "task-notification",
          "prompt" => xml
        }
      }
    end

    defp delivered(:queue_operation, xml) do
      %{
        "type" => "queue-operation",
        "operation" => "enqueue",
        "timestamp" => ago(0),
        "content" => xml
      }
    end

    defp mcp_waiting(at \\ @t),
      do: [mcp_call(@mcp_use, ago(at)), text_result(@mcp_use, @mcp_moved)]

    defp bash_waiting(at \\ @t),
      do: [
        bash_call(@bash_use, ago(at)),
        text_result(@bash_use, @bash_moved, %{
          "toolUseResult" => %{"backgroundTaskId" => "booidh9pw"}
        })
      ]

    # Deux fois le même échantillon : aucun des quatre autres signaux ne peut bouger entre les deux.
    defp waiting_moves?(dir, records) do
      write_session(dir, records)
      now = sample(dir)
      Liveness.liveness_moved?(now, now)
    end

    defp append(dir, records) do
      lines = Enum.map_join(records, "", &(JSON.encode!(&1) <> "\n"))
      File.write!(session_file(dir), lines, [:append])
    end

    defp wait_of(dir) do
      {_j, _c, _p, _m, wait} = sample(dir)
      wait
    end

    # Le même échantillon par un processus neuf : ce que lit un pod qui découvre ce fichier.
    defp fresh_wait_of(dir), do: Task.await(Task.async(fn -> wait_of(dir) end))

    defp filler(lines, line_bytes) do
      for _ <- 1..lines do
        %{"type" => "api-request-blob", "pad" => String.duplicate("x", line_bytes)}
      end
    end

    # Critère 1
    for {form, text} <- @mcp_forms do
      @tag :tmp_dir
      test "an MCP call moved to the background (#{form}) is a wait", %{tmp_dir: dir} do
        records = [mcp_call(@mcp_use, ago(@t)), text_result(@mcp_use, unquote(text))]
        assert waiting_moves?(dir, records)
      end

      @tag :tmp_dir
      test "the same MCP form (#{form}) read from a list of text blocks", %{tmp_dir: dir} do
        blocks = [%{"type" => "text", "text" => unquote(text)}]
        assert waiting_moves?(dir, [mcp_call(@mcp_use, ago(@t)), text_result(@mcp_use, blocks)])
      end
    end

    # Critère 2
    for {form, text} <- @bash_forms do
      @tag :tmp_dir
      test "a Bash passed to the background (#{form}) is a wait", %{tmp_dir: dir} do
        records = [bash_call(@bash_use, ago(@t)), text_result(@bash_use, unquote(text))]
        assert waiting_moves?(dir, records)
      end
    end

    @tag :tmp_dir
    test "toolUseResult.backgroundTaskId is enough, whatever the text says", %{tmp_dir: dir} do
      moved =
        text_result(@bash_use, "Some wording of a later version.", %{
          "toolUseResult" => %{"stdout" => "", "backgroundTaskId" => "booidh9pw"}
        })

      assert waiting_moves?(dir, [bash_call(@bash_use, ago(@t)), moved])
      append(dir, [delivered(:queue_operation, mcp_note("booidh9pw"))])
      assert wait_of(dir) == :none
    end

    # Critère 3
    for form <- [:user, :attachment, :queue_operation] do
      @tag :tmp_dir
      test "the notification (#{form}) closes a Bash wait", %{tmp_dir: dir} do
        assert sample_with(dir, bash_waiting()) == :waiting
        append(dir, [delivered(unquote(form), bash_note("booidh9pw", @bash_use))])
        assert wait_of(dir) == :none
      end

      @tag :tmp_dir
      test "the notification (#{form}) closes an MCP wait, by its task-id alone", %{tmp_dir: dir} do
        assert sample_with(dir, mcp_waiting()) == :waiting
        append(dir, [delivered(unquote(form), mcp_note("kts86b32o"))])
        assert wait_of(dir) == :none
      end

      @tag :tmp_dir
      test "the notification (#{form}) read in one pass with its call closes it", %{tmp_dir: dir} do
        note = delivered(unquote(form), mcp_note("kts86b32o"))
        assert sample_with(dir, mcp_waiting() ++ [note]) == :none
      end

      @tag :tmp_dir
      test "the notification (#{form}) of another task closes nothing", %{tmp_dir: dir} do
        note = delivered(unquote(form), bash_note("other", "toolu_other"))
        assert sample_with(dir, bash_waiting() ++ mcp_waiting() ++ [note]) == :waiting
      end
    end

    @tag :tmp_dir
    test "a Bash pairs by its tool-use-id too", %{tmp_dir: dir} do
      note = delivered(:queue_operation, bash_note("renamed", @bash_use))
      assert sample_with(dir, bash_waiting() ++ [note]) == :none
    end

    @tag :tmp_dir
    test "two tasks: the wait lasts until the last one ends", %{tmp_dir: dir} do
      assert sample_with(dir, bash_waiting() ++ mcp_waiting()) == :waiting
      append(dir, [delivered(:attachment, bash_note("booidh9pw", @bash_use))])
      assert wait_of(dir) == :waiting
      append(dir, [delivered(:attachment, mcp_note("kts86b32o"))])
      assert wait_of(dir) == :none
    end

    @tag :tmp_dir
    test "the notification written before the move's own result still closes it", %{tmp_dir: dir} do
      [call, moved] = mcp_waiting()
      note = delivered(:queue_operation, mcp_note("kts86b32o"))
      assert sample_with(dir, [call, note, moved]) == :none
    end

    @tag :tmp_dir
    test "a call written again after its result is not pending again", %{tmp_dir: dir} do
      again = call("a", ago(1000), %{})
      assert sample_with(dir, [again, result("a"), again]) == :none
    end

    # Critère 4 : ces textes circulent cités ; seule la structure de l'enregistrement clôt.
    @tag :tmp_dir
    test "a citation inside a tool_result closes nothing", %{tmp_dir: dir} do
      citing = [
        call("c", ago(1000), %{"command" => "cat task.txt"}),
        text_result("c", bash_note("booidh9pw", @bash_use))
      ]

      assert sample_with(dir, bash_waiting() ++ citing) == :waiting
    end

    @tag :tmp_dir
    test "a citation inside a <system-reminder> closes nothing", %{tmp_dir: dir} do
      reminder = "<system-reminder>\n#{mcp_note("kts86b32o")}\n</system-reminder>"

      citing = [
        %{"type" => "user", "timestamp" => ago(0), "message" => %{"content" => reminder}},
        %{
          "type" => "user",
          "timestamp" => ago(0),
          "message" => %{"content" => [%{"type" => "text", "text" => reminder}]}
        },
        %{
          "type" => "attachment",
          "attachment" => %{"type" => "text", "content" => mcp_note("kts86b32o")}
        }
      ]

      assert sample_with(dir, mcp_waiting() ++ citing) == :waiting
    end

    @tag :tmp_dir
    test "a citation inside an api-request-blob closes nothing", %{tmp_dir: dir} do
      blob = %{
        "type" => "api-request-blob",
        "message" => %{
          "role" => "user",
          "content" => [
            %{"type" => "text", "text" => mcp_note("kts86b32o")},
            %{"type" => "tool_result", "tool_use_id" => @mcp_use, "content" => "[cleared]"}
          ]
        },
        "content" => mcp_note("kts86b32o")
      }

      assert sample_with(dir, mcp_waiting() ++ [blob]) == :waiting
    end

    @tag :tmp_dir
    test "a user record with the tag but not its origin closes nothing", %{tmp_dir: dir} do
      human = %{
        "type" => "user",
        "timestamp" => ago(0),
        "origin" => %{"kind" => "human"},
        "message" => %{"content" => mcp_note("kts86b32o")}
      }

      assert sample_with(dir, mcp_waiting() ++ [human]) == :waiting
    end

    @tag :tmp_dir
    test "a <result> citing another task closes only its own", %{tmp_dir: dir} do
      note = delivered(:queue_operation, mcp_note("other", mcp_note("kts86b32o")))
      assert sample_with(dir, mcp_waiting() ++ [note]) == :waiting
    end

    @tag :tmp_dir
    test "queue operations other than enqueue close nothing", %{tmp_dir: dir} do
      removed = %{delivered(:queue_operation, mcp_note("kts86b32o")) | "operation" => "remove"}
      assert sample_with(dir, mcp_waiting() ++ [removed]) == :waiting
    end

    # Le même risque dans l'autre sens : un `cat` du brief cite les formes de déplacement, et ne
    # déplace rien. Il achèterait 1800 s à un pod qui a fini sa commande.
    @tag :tmp_dir
    test "a finished Bash whose output cites a form is no wait", %{tmp_dir: dir} do
      output = @bash_moved <> "\nmore of the file"

      records = [
        bash_call("cat", ago(1000)),
        text_result("cat", output, %{"toolUseResult" => %{"stdout" => output, "stderr" => ""}})
      ]

      assert sample_with(dir, records) == :none
    end

    @tag :tmp_dir
    test "a form cited further down a result is no wait", %{tmp_dir: dir} do
      bash = [bash_call("g", ago(1000)), text_result("g", "brief.md:12: " <> @bash_moved)]
      assert sample_with(dir, bash) == :none

      mcp = [mcp_call("m", ago(1000)), text_result("m", ~s({"brief": "#{@mcp_moved}"}))]
      assert sample_with(dir, mcp) == :none
    end

    @tag :tmp_dir
    test "a form read on a tool that cannot be moved that way is no wait", %{tmp_dir: dir} do
      read = [call("r", ago(1000), %{}, "Read"), text_result("r", @bash_moved)]
      assert sample_with(dir, read) == :none

      mcp = [mcp_call("m", ago(1000)), text_result("m", @bash_moved)]
      assert sample_with(dir, mcp) == :none

      bash = [bash_call("b", ago(1000)), text_result("b", @mcp_moved)]
      assert sample_with(dir, bash) == :none
    end

    # Contrainte du §6 : un texte qui change ne rend personne immortel, il redevient du silence.
    @tag :tmp_dir
    test "an unknown form falls back on silence", %{tmp_dir: dir} do
      mcp = [
        mcp_call("m", ago(1000)),
        text_result("m", ~s(MCP tool "x" went for a walk as job zz))
      ]

      assert sample_with(dir, mcp) == :none

      bash = [bash_call("b", ago(1000)), text_result("b", "Command now lives elsewhere, job zz.")]
      assert sample_with(dir, bash) == :none
    end

    # Critère 5
    @tag :tmp_dir
    test "a moved MCP lives its start plus 2100 s plus the grace, no more", %{tmp_dir: dir} do
      limit = @mcp_bound_ms + @grace_ms
      assert sample_with(dir, mcp_waiting(limit - @margin_ms)) == :waiting
      assert sample_with(dir, mcp_waiting(limit + @margin_ms)) == :none
    end

    @tag :tmp_dir
    test "a background Bash lives its launch plus 1800 s plus the grace, no more", %{tmp_dir: dir} do
      limit = @bash_bound_ms + @grace_ms
      assert sample_with(dir, bash_waiting(limit - @margin_ms)) == :waiting
      assert sample_with(dir, bash_waiting(limit + @margin_ms)) == :none
    end

    for {form, text} <- @bash_forms do
      @tag :tmp_dir
      test "the 1800 s bound holds for every Bash form (#{form})", %{tmp_dir: dir} do
        limit = @bash_bound_ms + @grace_ms

        moved = text_result(@bash_use, unquote(text))

        late = [bash_call(@bash_use, ago(limit + @margin_ms)), moved]
        assert sample_with(dir, late) == :none

        live = [bash_call(@bash_use, ago(limit - @margin_ms)), moved]
        assert sample_with(dir, live) == :waiting
      end
    end

    @tag :tmp_dir
    test "a start dated in the future buys one bound, not forever", %{tmp_dir: dir} do
      future = 3_600_000
      file = write_session(dir, [call("a", ago(-future), %{})])
      now = System.os_time(:millisecond)

      assert ToolWait.waiting?([file], now)
      assert ToolWait.waiting?([file], now + 659_000)
      refute ToolWait.waiting?([file], now + 661_000)
    end

    # Critère 6 : une session de juge dépasse 800 Kio en deux minutes, avec des lignes de 200 Kio.
    @tag :tmp_dir
    test "past 256 KiB after the launch: the wait is seen at first sight", %{tmp_dir: dir} do
      assert sample_with(dir, bash_waiting() ++ mcp_waiting() ++ filler(5, 200_000)) == :waiting
      assert File.stat!(session_file(dir)).size > 800_000
    end

    @tag :tmp_dir
    test "past 256 KiB after the launch: seen from one tick to the next", %{tmp_dir: dir} do
      assert sample_with(dir, bash_waiting()) == :waiting
      append(dir, filler(5, 200_000))
      assert wait_of(dir) == :waiting

      append(dir, [delivered(:user, bash_note("booidh9pw", @bash_use))])
      assert wait_of(dir) == :none
    end

    @tag :tmp_dir
    test "a foreground call is no longer lost past the window either", %{tmp_dir: dir} do
      records = [call("a", ago(1000), %{"timeout" => 600_000})] ++ filler(2, 200_000)
      assert sample_with(dir, records) == :waiting
    end

    # §6 : le coût. Un tick lit ce qui est neuf ; aucun tick ne lit plus que le plafond.
    @tag :tmp_dir
    test "a tick reads only what is new: bytes already read are not read again", %{tmp_dir: dir} do
      [before_1, before_2] = bash_waiting()
      pad = filler(1, 16_000)
      file = write_session(dir, [before_1, before_2] ++ pad ++ pad ++ pad)
      assert wait_of(dir) == :waiting

      # La ligne du milieu devient, à longueur égale, la notification de fin : hors de ce qu'un tick
      # relit, début et fin du fichier sont intacts.
      [line_1, line_2, line_3 | _] = file |> File.read!() |> String.split("\n")
      at = byte_size(line_1) + byte_size(line_2) + byte_size(line_3) + 3
      middle = byte_size(JSON.encode!(hd(pad)))
      closing = delivered(:queue_operation, bash_note("booidh9pw", @bash_use))
      room = middle - byte_size(JSON.encode!(Map.put(closing, "pad", "")))
      in_place = JSON.encode!(Map.put(closing, "pad", String.duplicate("y", room)))

      {:ok, io} = File.open(file, [:read, :write, :binary])
      :ok = :file.pwrite(io, at, in_place)
      :ok = File.close(io)

      assert wait_of(dir) == :waiting, "a tick read again bytes it had already read"
      assert fresh_wait_of(dir) == :none, "the witness itself: read whole, this file closes it"
    end

    @tag :tmp_dir
    test "a tick never reads past its cap, and what it holds survives", %{tmp_dir: dir} do
      assert sample_with(dir, bash_waiting()) == :waiting
      append(dir, filler(90, 200_000))
      assert File.stat!(session_file(dir)).size > 16 * 1024 * 1024

      assert wait_of(dir) == :waiting, "the cursor forgot what it had read"
      assert fresh_wait_of(dir) == :none, "a first read went past the cap"
    end

    @tag :tmp_dir
    test "a line still being written is read once complete, not lost", %{tmp_dir: dir} do
      file = write_session(dir, bash_waiting())
      line = JSON.encode!(delivered(:user, bash_note("booidh9pw", @bash_use))) <> "\n"
      {head, rest} = String.split_at(line, 40)

      File.write!(file, head, [:append])
      assert wait_of(dir) == :waiting

      File.write!(file, rest, [:append])
      assert wait_of(dir) == :none
    end

    @tag :tmp_dir
    test "a complete last record without its newline counts", %{tmp_dir: dir} do
      file = write_session(dir, bash_waiting() ++ mcp_waiting())
      note = JSON.encode!(delivered(:user, bash_note("booidh9pw", @bash_use)))

      File.write!(file, note, [:append])
      assert wait_of(dir) == :waiting

      rest = JSON.encode!(delivered(:user, mcp_note("kts86b32o")))
      File.write!(file, "\n" <> rest <> "\n", [:append])
      assert wait_of(dir) == :none
    end

    @tag :tmp_dir
    test "a session rewritten in place is read anew, even at the same size", %{tmp_dir: dir} do
      assert sample_with(dir, bash_waiting(1_000)) == :waiting
      size = File.stat!(session_file(dir)).size

      assert sample_with(dir, bash_waiting(2_000_000)) == :none
      assert File.stat!(session_file(dir)).size == size
    end
  end
end
