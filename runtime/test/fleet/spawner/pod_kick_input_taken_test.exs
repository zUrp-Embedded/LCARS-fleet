defmodule Fleet.Spawner.PodKickInputTakenTest do
  @moduledoc """
  The kick loop against a simulated session: a real tmux server at the pod's socket, whose pane
  runs a script standing for the harness. The script logs every line typed into it and, when it
  takes an input, writes the `user` record the harness writes into the session JSONL. The loop is
  driven tick by tick through `Pod.handle_event/4`, as the `:kick` timer would, threading the data
  the handler returns.

  The agent never polls during the loop: in the case lived on 2026-11-19, a resumed architect took
  its first `engage` and ran a 9-minute first turn, longer than the whole bootstrap budget.
  """
  use ExUnit.Case, async: false

  alias Fleet.Spawner.Pod
  alias Fleet.Spawner.PodTmux

  @moduletag :requires_tmux
  @moduletag :tmp_dir

  @cap 4
  @sid "0badcafe-1001-4dad-babe-0003dec0de98"

  # `take`: the first input starts a turn, written to the transcript; later ones are queued
  # behind it (not written here: the loop must not depend on them).
  # `deaf`: no turn ever starts. `lose-first`: the first input is lost (typed too early).
  # Lines starting with `__` are the test's own synchronisation marks.
  @session """
  mode="$1"; typed="$2"; jsonl="$3"; n=0; started=""
  while IFS= read -r line; do
    printf '%s\\n' "$line" >> "$typed"
    case "$line" in __*) continue ;; esac
    n=$((n + 1))
    [[ "$mode" == deaf ]] && continue
    [[ "$mode" == lose-first && $n -eq 1 ]] && continue
    [[ -n "$started" ]] && continue
    started=1
    printf '{"type":"user","message":{"role":"user","content":"%s"},"origin":{"kind":"human"}}\\n' \\
      "$line" >> "$jsonl"
  done
  """

  setup %{tmp_dir: dir} do
    for {key, value} <- [
          spawner_kick_retry_ms: 10,
          spawner_kick_max_attempts: @cap,
          spawner_kick_bootstrap_retry_ms: 10,
          spawner_kick_bootstrap_max: @cap,
          # A Unix socket path is bounded (108 bytes): the test's tmp_dir is too deep for it.
          spawner_tmux_sock_base:
            Path.join(System.tmp_dir!(), "lk-#{System.unique_integer([:positive])}")
        ] do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, key, value)
    end

    base = PodTmux.sock_base()
    on_exit(fn -> File.rm_rf(base) end)

    :ok = Fleet.EventRouter.Bus.subscribe()
    on_exit(fn -> Fleet.EventRouter.Bus.unsubscribe() end)

    %{dir: dir}
  end

  # A pod whose MCP is up (`repl_up?`) and whose pane runs the simulated session in `mode`.
  # `history` stands for a resumed conversation: records of earlier lives, before the loop.
  defp start_session(dir, mode, history \\ []) do
    pod = "kick-sim-#{System.unique_integer([:positive])}"
    typed = Path.join(dir, "typed.log")
    jsonl = Path.join([dir, ".claude", "projects", "-home-sim", "#{@sid}.jsonl"])
    script = Path.join(dir, "session.sh")

    File.mkdir_p!(Path.dirname(jsonl))
    File.write!(typed, "")
    File.write!(jsonl, Enum.map_join(history, "", &(JSON.encode!(&1) <> "\n")))
    File.write!(script, @session)

    sock = PodTmux.sock_path(pod)
    File.mkdir_p!(Path.dirname(sock))

    {_, 0} =
      System.cmd("tmux", [
        "-S",
        sock,
        "-f",
        "/dev/null",
        "new-session",
        "-d",
        "-s",
        PodTmux.session_name(pod),
        Enum.map_join(["bash", script, mode, typed, jsonl], " ", &sh_quote/1)
      ])

    on_exit(fn -> System.cmd("tmux", ["-S", sock, "kill-server"], stderr_to_stdout: true) end)

    :ok = Fleet.TaskQueue.mark_connected(pod)
    on_exit(fn -> Fleet.TaskQueue.clear_for_pod(pod) end)

    data = %{
      tmux_session: PodTmux.session_name(pod),
      pod_id: pod,
      issue_id: "issue-272",
      pod_dir: dir,
      session_id: @sid
    }

    %{pod: pod, typed: typed, data: data}
  end

  # Waits until the session has read everything typed before `mark`: tmux delivers in order.
  defp sync(%{pod: pod, typed: typed}, mark) do
    :ok = PodTmux.send_keys(pod, mark)
    wait_for(typed, mark, 250)
  end

  defp wait_for(_typed, mark, 0), do: flunk("the simulated session never read #{mark}")

  defp wait_for(typed, mark, left) do
    if mark in lines(typed) do
      :ok
    else
      Process.sleep(20)
      wait_for(typed, mark, left - 1)
    end
  end

  defp sh_quote(word), do: "'" <> String.replace(word, "'", ~S('\'')) <> "'"

  defp lines(typed), do: typed |> File.read!() |> String.split("\n", trim: true)

  defp typed_inputs(typed), do: typed |> lines() |> Enum.reject(&String.starts_with?(&1, "__"))

  # Fires the `:kick` timer from attempt 0, as launch and `arm_kick` schedule it, until the handler
  # cancels it (stop or abandon), letting the session read each tick's input before the next tick,
  # as the 8 s cadence does.
  defp drive(session) do
    Enum.reduce_while(0..@cap, session.data, fn n, data ->
      result = Pod.handle_event({:timeout, :kick}, {:attempt, n}, :monitoring, data)
      sync(session, "__tick#{n}")

      case result do
        {:keep_state_and_data, [{{:timeout, :kick}, :infinity, _}]} -> {:halt, {:canceled, n}}
        {:keep_state_and_data, [{{:timeout, :kick}, _, {:attempt, _}}]} -> {:cont, data}
        {:keep_state, next, [{{:timeout, :kick}, _, {:attempt, _}}]} -> {:cont, next}
      end
    end)
  end

  defp prompt(text), do: %{"type" => "user", "message" => %{"role" => "user", "content" => text}}

  test "bootstrap, first engage taken, no poll for longer than the whole budget: ONE engage, no wake.failed",
       %{dir: dir} do
    # A resumed conversation: its earlier lives already hold engages, which prove nothing now.
    session = start_session(dir, "take", [prompt("engage"), prompt("engage")])

    assert {:canceled, 1} = drive(session)
    assert typed_inputs(session.typed) == ["engage"]

    pod = session.pod
    refute_received %Fleet.Event{type: :"wake.failed", pod_id: ^pod}
    refute Fleet.Spawner.Pod.TaskProbe.polled?(session.data)
  end

  test "bootstrap, no turn ever starts: the retries and the wake.failed stay", %{dir: dir} do
    session = start_session(dir, "deaf", [prompt("engage")])

    assert {:canceled, @cap} = drive(session)
    assert typed_inputs(session.typed) == List.duplicate("engage", @cap)

    pod = session.pod
    assert_received %Fleet.Event{type: :"wake.failed", pod_id: ^pod}
  end

  test "cold start: an engage typed too early and lost is typed again, then the loop stops", %{
    dir: dir
  } do
    session = start_session(dir, "lose-first")

    assert {:canceled, 2} = drive(session)
    assert typed_inputs(session.typed) == ["engage", "engage"]

    pod = session.pod
    refute_received %Fleet.Event{type: :"wake.failed", pod_id: ^pod}
  end

  test "wake fallback: the wake taken gets no duplicate during the turn it started", %{dir: dir} do
    session = start_session(dir, "take", [prompt("wake")])
    pod = session.pod

    # Polled once, then a brief left pending and a flag the hook never delivered: the fallback.
    _ = Fleet.TaskQueue.get_for_pod(pod)
    {:ok, _} = Fleet.TaskQueue.enqueue(pod, %{brief: "x"})

    assert {:canceled, 1} = drive(session)
    assert typed_inputs(session.typed) == ["wake"]
    refute_received %Fleet.Event{type: :"wake.failed", pod_id: ^pod}
  end

  test "a new loop (arm_kick) does not inherit the previous loop's mark", %{dir: dir} do
    session = start_session(dir, "take")
    data = Map.put(session.data, :kick_input, %{keys: ["engage"], cursors: %{}})

    assert {:keep_state, armed, [{{:timeout, :kick}, _, {:attempt, 0}}]} =
             Pod.handle_event(:cast, :arm_kick, :monitoring, data)

    refute Map.has_key?(armed, :kick_input)
  end
end
