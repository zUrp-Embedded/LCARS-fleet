defmodule Fleet.Spawner.Pod.TurnFlagTest do
  @moduledoc """
  Hook delivery acknowledgements, the one-slot flag and per-launch reset, distinct from an agent's work pull.
  """
  use ExUnit.Case, async: true

  alias Fleet.Spawner.Pod.TurnFlag

  @tag :tmp_dir
  test "delivered? is true iff turn.flag.seen matches the live turn.flag", %{tmp_dir: dir} do
    flag = Path.join(dir, "turn.flag")
    seen = Path.join(dir, "turn.flag.seen")

    refute TurnFlag.delivered?(dir)

    TurnFlag.write(dir, nil)
    refute TurnFlag.delivered?(dir)

    # wake_hook.sh delivered THIS token (it copies the flag content into .seen) -> delivered.
    File.write!(seen, File.read!(flag))
    assert TurnFlag.delivered?(dir)

    # A fresh token invalidates the previous acknowledgement.
    TurnFlag.write(dir, nil)
    refute TurnFlag.delivered?(dir)

    # Trailing-whitespace tolerance: flag and seen differ only by a trailing newline -> delivered.
    File.write!(seen, File.read!(flag) <> "\n")
    assert TurnFlag.delivered?(dir)
  end

  # The running pod writes its pod_dir: a link it plants as turn.flag is replaced by the flag,
  # the file it names left as it was.
  @tag :tmp_dir
  test "a link planted as turn.flag is replaced, never written through", %{tmp_dir: dir} do
    bashrc = Path.join(dir, "bashrc")
    File.write!(bashrc, "ORIGINAL\n")
    pod_dir = Path.join(dir, "pod")
    File.mkdir_p!(pod_dir)
    File.ln_s!(bashrc, Path.join(pod_dir, "turn.flag"))

    assert :ok = TurnFlag.write(pod_dir, "wake up")
    assert File.read!(bashrc) == "ORIGINAL\n"
    assert File.read!(Path.join(pod_dir, "turn.flag")) =~ "wake up"
  end

  # The pod writes .seen: a link it plants there is never read through (a link to turn.flag would
  # acknowledge a wake nobody saw; to a host file, read it). Only a regular file is opened, so a
  # FIFO is refused unopened too (Fleet.NoFollowTest).
  @tag :tmp_dir
  test "a link planted as turn.flag.seen is not an acknowledgement", %{tmp_dir: dir} do
    TurnFlag.write(dir, nil)
    File.ln_s!(Path.join(dir, "turn.flag"), Path.join(dir, "turn.flag.seen"))

    refute TurnFlag.delivered?(dir)
  end

  test "delivered? never raises on a bad or nil path -> false" do
    refute TurnFlag.delivered?("/no/such/pod/dir/xyz-#{System.unique_integer([:positive])}")
    refute TurnFlag.delivered?(nil)
  end

  @tag :tmp_dir
  test "reset clears the per-life rail (flag and its acknowledgement)", %{tmp_dir: dir} do
    seen = Path.join(dir, "turn.flag.seen")
    TurnFlag.write(dir, nil)
    File.write!(seen, "tok\n")

    :ok = TurnFlag.reset(dir)
    refute File.exists?(Path.join(dir, "turn.flag"))
    refute File.exists?(seen)
  end

  test "reset on a bad or nil path -> :ok (never raises)" do
    assert :ok = TurnFlag.reset(nil)
    assert :ok = TurnFlag.reset("/no/such/dir-#{System.unique_integer([:positive])}")
  end

  # One slot: an info written over a turn the hook has not delivered yet must not erase it.
  @tag :tmp_dir
  test "an info over an UNDELIVERED turn carries the turn first", %{tmp_dir: dir} do
    TurnFlag.write(dir, nil)
    TurnFlag.write(dir, "info : brique LIVRÉE")

    assert [_tok, "ton tour — info : brique LIVRÉE"] =
             dir
             |> Path.join("turn.flag")
             |> File.read!()
             |> String.trim()
             |> String.split(" ", parts: 2)
  end

  @tag :tmp_dir
  test "an info over a DELIVERED turn, or over another info, carries nothing more", %{
    tmp_dir: dir
  } do
    flag = Path.join(dir, "turn.flag")
    TurnFlag.write(dir, nil)
    File.write!(Path.join(dir, "turn.flag.seen"), File.read!(flag))
    TurnFlag.write(dir, "info : un")
    assert [_, "info : un"] = flag |> File.read!() |> String.trim() |> String.split(" ", parts: 2)

    TurnFlag.write(dir, "info : deux")

    assert [_, "info : deux"] =
             flag |> File.read!() |> String.trim() |> String.split(" ", parts: 2)
  end

  # ── wake_hook.sh, run for real ──
  # The harness runs it: SessionStart declares the flag as watched, FileChanged (asyncRewake) wakes
  # the agent with exit 2 and its stderr. It writes the delivery trace (.seen) the server reads;
  # never when arming.
  describe "wake_hook.sh" do
    @hook Path.expand("priv/spawner/wake_hook.sh", File.cwd!())

    # {exit code, stdout, stderr}
    defp hook(dir, mode) do
      err = Path.join(dir, "hook.err")
      flag = Path.join(dir, "turn.flag")

      {out, rc} =
        System.cmd("bash", [
          "-c",
          ~s(bash "$0" "$1" "$2" < /dev/null 2> "$3"),
          @hook,
          mode,
          flag,
          err
        ])

      {rc, out, File.read!(err)}
    end

    @tag :tmp_dir
    test "a fresh token wakes the agent (exit 2, stderr reminder) and is marked delivered", %{
      tmp_dir: dir
    } do
      File.write!(Path.join(dir, "turn.flag.seen"), "tok-1\n")
      File.write!(Path.join(dir, "turn.flag"), "tok-2\n")

      assert {2, "", reminder} = hook(dir, "file-changed")
      assert reminder =~ ~r/^RÉVEIL LCARS \(\d\d:\d\d:\d\d\) : ton tour\n$/u
      assert TurnFlag.delivered?(dir)
    end

    @tag :tmp_dir
    test "an INFO is delivered verbatim behind the prefix", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "turn.flag"), "tok-2 info : brique #21 LIVRÉE\n")

      assert {2, _, reminder} = hook(dir, "file-changed")
      assert reminder =~ ~r/^RÉVEIL LCARS \(\d\d:\d\d:\d\d\) : info : brique #21 LIVRÉE\n$/u
    end

    @tag :tmp_dir
    test "nothing new since the last delivery: silent exit 0, no wake", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "turn.flag.seen"), "tok-1\n")
      File.write!(Path.join(dir, "turn.flag"), "tok-1\n")

      assert {0, "", ""} = hook(dir, "file-changed")
    end

    @tag :tmp_dir
    test "session start declares the flag as watched and does NOT mark the rail armed", %{
      tmp_dir: dir
    } do
      File.write!(Path.join(dir, "turn.flag"), "boot-kick\n")

      {0, out, ""} = hook(dir, "session-start")

      assert %{
               "hookSpecificOutput" => %{
                 "hookEventName" => "SessionStart",
                 "watchPaths" => [watched]
               }
             } = Jason.decode!(out)

      assert watched == Path.join(dir, "turn.flag")
      # arming is not a delivery: the pending token stays undelivered for FileChanged
      refute File.exists?(Path.join(dir, "turn.flag.seen"))
    end

    # The harness watch ignores what is there when it starts: a token written during the cold
    # start is touched once the watch is up, so FileChanged delivers it. Its content is untouched.
    @tag :tmp_dir
    test "session start re-touches a PENDING token, and only a pending one", %{tmp_dir: dir} do
      flag = Path.join(dir, "turn.flag")
      File.write!(flag, "tok-2\n")
      File.write!(Path.join(dir, "turn.flag.seen"), "tok-1\n")
      File.touch!(flag, 1_000_000_000)

      {0, _, ""} = hook(dir, "session-start")
      Process.sleep(4_500)
      assert File.stat!(flag, time: :posix).mtime > 1_000_000_000
      assert File.read!(flag) == "tok-2\n"

      File.write!(Path.join(dir, "turn.flag.seen"), "tok-2\n")
      File.touch!(flag, 1_000_000_000)
      {0, _, ""} = hook(dir, "session-start")
      Process.sleep(4_500)
      assert File.stat!(flag, time: :posix).mtime == 1_000_000_000
    end

    # bench 2026-10-15: after `cd runtime`, no CwdChanged answer -> both later wakes were lost
    @tag :tmp_dir
    test "a cd re-declares the flag as watched (CwdChanged replaces the watch list)", %{
      tmp_dir: dir
    } do
      {0, out, ""} = hook(dir, "cwd-changed")

      assert %{
               "hookSpecificOutput" => %{
                 "hookEventName" => "CwdChanged",
                 "watchPaths" => [watched]
               }
             } = Jason.decode!(out)

      assert watched == Path.join(dir, "turn.flag")
    end

    # 2026-12-08 (zurp-astro-site, als-app): a token written during the Bash command that did
    # the `cd` lost its FileChanged event while the harness replaced the watch, and stayed pending
    # until the next fleet write. The watch itself held: a bare touch delivered it. The cd hook
    # now touches a token still pending once the new watch is up (~3 s): FileChanged delivers it.

    @old 1_000_000_000

    defp mtime(flag), do: File.stat!(flag, time: :posix).mtime

    # a bounded poll on the condition, never a fixed wait: true as soon as it holds (20 s at most)
    defp eventually(check, tries \\ 400)

    defp eventually(check, tries) when tries > 0 do
      if check.() do
        true
      else
        Process.sleep(50)
        eventually(check, tries - 1)
      end
    end

    defp eventually(check, _tries), do: check.()

    defp pending_flag(dir, token) do
      flag = Path.join(dir, "turn.flag")
      File.write!(flag, token)
      File.write!(Path.join(dir, "turn.flag.seen"), "tok-1\n")
      File.touch!(flag, @old)
      flag
    end

    @tag :tmp_dir
    test "a cd with a PENDING token touches it once the watch is up: FileChanged delivers it", %{
      tmp_dir: dir
    } do
      flag = pending_flag(dir, "tok-2 info : #561 LIVRÉE\n")

      # the answer comes at once, the touch comes later
      assert {0, out, ""} = hook(dir, "cwd-changed")
      assert %{"hookSpecificOutput" => %{"hookEventName" => "CwdChanged"}} = Jason.decode!(out)

      assert eventually(fn -> mtime(flag) > @old end), "the pending token was never touched"
      assert File.read!(flag) == "tok-2 info : #561 LIVRÉE\n"

      assert {2, "", reminder} = hook(dir, "file-changed")
      assert reminder =~ ~r/^RÉVEIL LCARS \(\d\d:\d\d:\d\d\) : info : #561 LIVRÉE\n$/u
      assert TurnFlag.delivered?(dir)
      assert {0, "", ""} = hook(dir, "file-changed")
    end

    # the token lands while the hook runs: it holds the hook on its stdin until the write is done
    @tag :tmp_dir
    test "a token written WHILE the cd hook runs is touched too", %{tmp_dir: dir} do
      flag = Path.join(dir, "turn.flag")
      File.write!(Path.join(dir, "turn.flag.seen"), "tok-1\n")

      {out, 0} =
        System.cmd("bash", [
          "-c",
          ~s({ printf 'tok-3\\n' > "$1.tmp" && mv -f -- "$1.tmp" "$1"; } | bash "$0" "$2" "$1"),
          @hook,
          flag,
          "cwd-changed"
        ])

      assert %{"hookSpecificOutput" => %{"hookEventName" => "CwdChanged"}} = Jason.decode!(out)
      written = mtime(flag)

      assert eventually(fn -> mtime(flag) > written end), "the token was never touched"
      assert File.read!(flag) == "tok-3\n"
      assert {2, "", _} = hook(dir, "file-changed")
    end

    # Nothing pending, nothing touched. The witness, a pending flag whose cd ran AFTER this one,
    # bounds the wait: once it is touched, the hook's delay is over for the earlier one as well.
    @tag :tmp_dir
    test "a cd with NO pending token leaves the flag alone (and creates none)", %{tmp_dir: dir} do
      idle = Path.join(dir, "idle")
      none = Path.join(dir, "none")
      witness = Path.join(dir, "witness")
      Enum.each([idle, none, witness], &File.mkdir_p!/1)

      flag = Path.join(idle, "turn.flag")
      File.write!(flag, "tok-1\n")
      File.write!(Path.join(idle, "turn.flag.seen"), "tok-1\n")
      File.touch!(flag, @old)
      witness_flag = pending_flag(witness, "tok-2\n")

      assert {0, _, ""} = hook(idle, "cwd-changed")
      assert {0, _, ""} = hook(none, "cwd-changed")
      assert {0, _, ""} = hook(witness, "cwd-changed")

      assert eventually(fn -> mtime(witness_flag) > @old end), "the witness was never touched"
      assert mtime(flag) == @old
      refute File.exists?(Path.join(none, "turn.flag"))
      assert {0, "", ""} = hook(idle, "file-changed")
    end

    # cd after cd: every run may touch, the content stays, the token is delivered once
    @tag :tmp_dir
    test "a token pending across several cds is delivered ONCE, its content intact", %{
      tmp_dir: dir
    } do
      flag = pending_flag(dir, "tok-4\n")

      for _ <- 1..3, do: assert({0, _, ""} = hook(dir, "cwd-changed"))

      assert eventually(fn -> mtime(flag) > @old end), "the pending token was never touched"
      assert File.read!(flag) == "tok-4\n"

      rcs =
        1..4
        |> Enum.map(fn _ -> Task.async(fn -> elem(hook_isolated(dir), 0) end) end)
        |> Enum.map(&Task.await(&1, 15_000))

      assert Enum.count(rcs, &(&1 == 2)) == 1, "rcs: #{inspect(rcs)}"
      assert File.read!(flag) == "tok-4\n"
      assert {:ok, "tok-4\n"} = File.read(Path.join(dir, "turn.flag.seen"))
    end

    @tag :tmp_dir
    test "a burst of concurrent runs on one token wakes ONCE", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "turn.flag"), "tok-9\n")

      rcs =
        1..6
        |> Enum.map(fn _ -> Task.async(fn -> elem(hook_isolated(dir), 0) end) end)
        |> Enum.map(&Task.await(&1, 15_000))

      assert Enum.count(rcs, &(&1 == 2)) == 1, "rcs: #{inspect(rcs)}"
      assert Enum.all?(rcs, &(&1 in [0, 2]))
    end

    @tag :tmp_dir
    test "the watched path is valid JSON whatever the pod dir holds", %{tmp_dir: dir} do
      odd = Path.join(dir, ~s(a"b\\c))
      File.mkdir_p!(odd)
      {0, out, ""} = hook(odd, "session-start")
      assert %{"hookSpecificOutput" => %{"watchPaths" => [watched]}} = Jason.decode!(out)
      assert watched == Path.join(odd, "turn.flag")
    end

    # ── a conversation continued in another session (als-app architect, 2026-11-28) ──
    # Claude Code continued session A in B (`--fork-session`): A's process stays alive with the
    # same hooks, watching the same flag, parked. Its transcript ends on a `continued-in` record.
    # The live session is B: it alone takes the token, and A never marks it delivered.

    @parked "aaaaaaaa-0000-4000-8000-00000000000a"
    @live "bbbbbbbb-0000-4000-8000-00000000000b"

    # a finished exchange: a user prompt, an assistant message with its stop_reason
    defp turns(id) do
      user = ~s({"parentUuid":null,"type":"user","message":{"role":"user","content":"bonjour"})
      done = ~s({"role":"assistant","stop_reason":"end_turn","content":[]})
      assistant = ~s({"parentUuid":"p1","type":"assistant","message":#{done})

      [~s(#{user},"sessionId":"#{id}"}), ~s(#{assistant},"sessionId":"#{id}"})]
    end

    # parked continued in live: its transcript ends on the record, then on its queue writes only
    defp continued(dir) do
      projects = Path.join(dir, "projects/-home-x")
      File.mkdir_p!(projects)
      at = ~s("timestamp":"2026-11-28T20:55:49.000Z","sessionId":"#{@parked}")
      record = ~s({"type":"continued-in",#{at},"continuedInSessionId":"#{@live}"})
      queued = ~s({"type":"queue-operation","operation":"enqueue",#{at},"content":"x"})
      parked = turns(@parked) ++ [record, queued]

      File.write!(Path.join(projects, "#{@parked}.jsonl"), Enum.join(parked, "\n") <> "\n")
      File.write!(Path.join(projects, "#{@live}.jsonl"), Enum.join(turns(@live), "\n") <> "\n")
      projects
    end

    # the FileChanged run of one session: the event Claude Code writes on its stdin
    defp hook_of(dir, projects, session) do
      hook_event(dir, session, Path.join(projects, "#{session}.jsonl"))
    end

    defp hook_event(dir, session, transcript) do
      evt = Path.join(dir, "evt-#{session}.json")
      err = Path.join(dir, "hook.err")
      flag = Path.join(dir, "turn.flag")

      File.write!(
        evt,
        Jason.encode!(%{
          "session_id" => session,
          "transcript_path" => transcript,
          "cwd" => dir,
          "hook_event_name" => "FileChanged",
          "file_path" => flag,
          "event" => "change"
        })
      )

      {out, rc} =
        System.cmd("bash", [
          "-c",
          ~s(bash "$0" file-changed "$1" < "$2" 2> "$3"),
          @hook,
          flag,
          evt,
          err
        ])

      {rc, out, File.read!(err)}
    end

    defp seen(dir), do: File.read(Path.join(dir, "turn.flag.seen"))

    @tag :tmp_dir
    test "continued conversation, the parked session FIRST: the live one takes the token", %{
      tmp_dir: dir
    } do
      projects = continued(dir)
      File.write!(Path.join(dir, "turn.flag"), "tok-1\n")

      assert {0, "", ""} = hook_of(dir, projects, @parked)
      assert {:error, :enoent} = seen(dir)
      assert {2, "", reminder} = hook_of(dir, projects, @live)
      assert reminder =~ ~r/^RÉVEIL LCARS \(\d\d:\d\d:\d\d\) : ton tour\n$/u
      assert {:ok, "tok-1\n"} = seen(dir)
    end

    @tag :tmp_dir
    test "continued conversation, the live session first: the parked one gets nothing after", %{
      tmp_dir: dir
    } do
      projects = continued(dir)
      File.write!(Path.join(dir, "turn.flag"), "tok-2 info : #543 LIVRÉE\n")

      assert {2, "", reminder} = hook_of(dir, projects, @live)
      assert reminder =~ ~r/^RÉVEIL LCARS \(\d\d:\d\d:\d\d\) : info : #543 LIVRÉE\n$/u
      assert {0, "", ""} = hook_of(dir, projects, @parked)
      assert {:ok, "tok-2 info : #543 LIVRÉE\n"} = seen(dir)
    end

    @tag :tmp_dir
    test "only the parked session sees the token: nothing is marked delivered", %{tmp_dir: dir} do
      projects = continued(dir)
      File.write!(Path.join(dir, "turn.flag.seen"), "tok-1\n")
      File.write!(Path.join(dir, "turn.flag"), "tok-2\n")

      assert {0, "", ""} = hook_of(dir, projects, @parked)
      assert {:ok, "tok-1\n"} = seen(dir)
      refute TurnFlag.delivered?(dir)
    end

    # Claude Code's own rule: a finished turn after the record means the session was resumed
    # since (`--resume`), it lives again
    @tag :tmp_dir
    test "a continued session resumed since, a finished turn after the record, wakes", %{
      tmp_dir: dir
    } do
      projects = continued(dir)
      resumed = Enum.join(turns(@parked), "\n") <> "\n"
      File.write!(Path.join(projects, "#{@parked}.jsonl"), resumed, [:append])
      File.write!(Path.join(dir, "turn.flag"), "tok-3\n")

      assert {2, "", _} = hook_of(dir, projects, @parked)
      assert {:ok, "tok-3\n"} = seen(dir)
    end

    # the record names a continuation whose transcript is not there: not superseded (Claude Code
    # checks it exists too), and a session is never left without its wake on a dangling record
    @tag :tmp_dir
    test "a continued-in naming no transcript does not park the session", %{tmp_dir: dir} do
      projects = continued(dir)
      File.rm!(Path.join(projects, "#{@live}.jsonl"))
      File.write!(Path.join(dir, "turn.flag"), "tok-4\n")

      assert {2, "", _} = hook_of(dir, projects, @parked)
      assert {:ok, "tok-4\n"} = seen(dir)
    end

    @tag :tmp_dir
    test "one session, or an event naming no transcript: delivered as ever", %{tmp_dir: dir} do
      projects = continued(dir)
      File.write!(Path.join(dir, "turn.flag"), "tok-5\n")
      assert {2, "", _} = hook_of(dir, projects, @live)

      # session persistence off: Claude Code sends an empty transcript_path
      File.write!(Path.join(dir, "turn.flag"), "tok-6\n")
      assert {2, "", _} = hook_event(dir, @parked, "")
      assert {:ok, "tok-6\n"} = seen(dir)
    end

    # concurrent runs must not share the stderr capture file
    defp hook_isolated(dir) do
      err = Path.join(dir, "hook-#{System.unique_integer([:positive])}.err")

      System.cmd("bash", [
        "-c",
        ~s(bash "$0" file-changed "$1" < /dev/null 2> "$2"),
        @hook,
        Path.join(dir, "turn.flag"),
        err
      ])
      |> then(fn {_out, rc} -> {rc} end)
    end
  end
end
