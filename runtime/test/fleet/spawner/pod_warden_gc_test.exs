defmodule Fleet.Spawner.PodWardenGCTest do
  # Serial: these tests change the node-global filesystem roots.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  alias Fleet.Spawner.PodWarden, as: W

  setup %{tmp_dir: tmp} do
    state_root = Path.join(tmp, "state")
    pod_root = Path.join(tmp, "pods")
    Application.put_env(:lcars_fleet, :spawner_state_fs_root, state_root)
    Application.put_env(:lcars_fleet, :spawner_pod_dir_root, pod_root)

    on_exit(fn ->
      Application.delete_env(:lcars_fleet, :spawner_state_fs_root)
      Application.delete_env(:lcars_fleet, :spawner_pod_dir_root)
    end)

    %{state_root: state_root, pod_root: pod_root}
  end

  # Returns the state directory; fixtures cover each scope scanned by the warden.
  defp write_state!(root, scope, pod_id, phase) do
    dir = Path.join([root, scope, pod_id])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "state.json"), Jason.encode!(%{"phase" => phase, "v" => 1}))
    dir
  end

  defp write_pod_dir!(pod_root, pod_id) do
    dir = Path.join(pod_root, "pod_#{pod_id}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "clone_marker"), "stale")
    dir
  end

  test "GC erases ONLY the terminal-orphan tombstone; spares non-terminal + live, 2-tick grace",
       %{state_root: sr, pod_root: pr} do
    done_state = write_state!(sr, "pods", "done", "succeeded")
    done_pod = write_pod_dir!(pr, "done")

    # Failed orphan tombstones are GC candidates too, even without redispatch — a bounded pod's
    # (#220): the fixture names its profile, as every state.json `write_state_fs/1` writes does.
    failed_state =
      write_snapshot!(sr, "pods", "failed-orphan", phase: "failed", profile: "engineer", age_s: 0)

    failed_pod = write_pod_dir!(pr, "failed-orphan")
    inflight_state = write_state!(sr, "runs", "inflight", "monitoring")
    inflight_pod = write_pod_dir!(pr, "inflight")
    # Keep terminal-but-live pods to avoid racing a respawn.
    liveterm_state = write_state!(sr, "pipes", "live-term", "succeeded")
    liveterm_pod = write_pod_dir!(pr, "live-term")

    live = MapSet.new(["live-term"])

    suspects1 = W.sweep_pod_dir_gc(live, MapSet.new())
    assert MapSet.equal?(suspects1, MapSet.new(["done", "failed-orphan"]))
    assert File.exists?(done_pod)
    assert File.exists?(done_state)
    assert File.exists?(failed_pod)
    assert File.exists?(failed_state)

    suspects2 = W.sweep_pod_dir_gc(live, suspects1)
    assert MapSet.equal?(suspects2, MapSet.new())

    refute File.exists?(done_pod)
    refute File.exists?(done_state)
    refute File.exists?(failed_pod)
    refute File.exists?(failed_state)

    assert File.exists?(inflight_pod)
    assert File.exists?(inflight_state)
    assert File.exists?(liveterm_pod)
    assert File.exists?(liveterm_state)
  end

  # #220: the 25/10 and 16/11 incidents — an architect failed for an empty login was reclaimed two
  # ticks later, its state.json with it, and the keeper read its project as never opened.
  describe "a failed pod of a long-lived role (#220)" do
    setup %{tmp_dir: tmp} do
      archive = Path.join(tmp, "transcripts")
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :spawner_transcript_archive_root, archive)
      :ok
    end

    defmodule AliveTmux do
      def alive?(_pod_id), do: true
    end

    test "a failed architect is never reclaimed: its project stays open for the keeper",
         %{state_root: sr, pod_root: pr} do
      arch =
        write_snapshot!(sr, "pods", "architect-demo",
          phase: "failed",
          profile: "architect",
          age_s: 0
        )

      tree = write_pod_tree!(pr, "architect-demo", 0)

      for _ <- 1..3, do: two_sweeps()

      assert File.exists?(Path.join(arch, "state.json"))

      assert File.exists?(
               Path.join([tree.pod_dir, ".claude", "projects", "-home-proj", "sess-1.jsonl"])
             )

      assert Fleet.Project.Architect.on_record?("fleet/demo")

      assert {:ok, :alive} =
               Fleet.Project.Architect.ensure_alive("fleet/demo", pod_tmux: AliveTmux)
    end

    test "a failed permanent, or a failed pod of an unresolvable profile, is kept too",
         %{state_root: sr} do
      kept = [
        write_snapshot!(sr, "pods", "permanent-starfleet",
          phase: "failed",
          profile: "starfleet",
          age_s: 0
        ),
        write_snapshot!(sr, "pods", "ghost-role",
          phase: "failed",
          profile: "no-such-role",
          age_s: 0
        ),
        write_snapshot!(sr, "pods", "nameless", phase: "failed", profile: nil, age_s: 0)
      ]

      {first, second} = two_sweeps()

      assert MapSet.equal?(first, MapSet.new())
      assert MapSet.equal?(second, MapSet.new())
      for dir <- kept, do: assert(File.exists?(dir), "#{dir} reclaimed")
    end

    test "the control: a failed one-shot pod (engineer, judge) is reclaimed as before",
         %{state_root: sr, pod_root: pr} do
      eng =
        write_snapshot!(sr, "pods", "issue-9-engineer",
          phase: "failed",
          profile: "engineer",
          age_s: 0
        )

      judge =
        write_snapshot!(sr, "pods", "issue-9-qualifier",
          phase: "failed",
          profile: "qualifier",
          age_s: 0
        )

      eng_tree = write_pod_tree!(pr, "issue-9-engineer", 0)

      {first, _second} = two_sweeps()

      assert MapSet.equal?(first, MapSet.new(["issue-9-engineer", "issue-9-qualifier"]))
      refute File.exists?(eng)
      refute File.exists?(judge)
      refute File.exists?(eng_tree.pod_dir)
    end
  end

  test "R1-33: a dir whose NAME is not a valid pod_id (`.hidden-evil`) is NEVER scanned/GC'd",
       %{state_root: sr, pod_root: pr} do
    # An invalid pod ID is not evidence of an owned directory; leave it untouched.
    foreign_state = write_state!(sr, "pods", ".hidden-evil", "succeeded")
    foreign_pod = write_pod_dir!(pr, ".hidden-evil")

    valid_state = write_state!(sr, "pods", "issue-9-engineer", "succeeded")
    valid_pod = write_pod_dir!(pr, "issue-9-engineer")

    live = MapSet.new()
    suspects1 = W.sweep_pod_dir_gc(live, MapSet.new())
    assert MapSet.equal?(suspects1, MapSet.new(["issue-9-engineer"]))

    _ = W.sweep_pod_dir_gc(live, suspects1)

    assert File.exists?(foreign_state), "a non-pod_id dir must NEVER be GC'd (R1-33)"
    assert File.exists?(foreign_pod)
    refute File.exists?(valid_state)
    refute File.exists?(valid_pod)
  end

  @day 24 * 3600

  # A snapshot as `StateFs.write_state_fs/1` leaves it, last written `age_s` ago. A nil option
  # leaves its key out.
  defp write_snapshot!(root, scope, pod_id, opts) do
    dir = Path.join([root, scope, pod_id])
    File.mkdir_p!(dir)
    path = Path.join(dir, "state.json")

    snap =
      Map.reject(
        %{
          "v" => 1,
          "phase" => Keyword.get(opts, :phase, "monitoring"),
          "cap_profile_name" => Keyword.get(opts, :profile, "engineer"),
          "boot_id" => Keyword.get(opts, :boot_id, "boot-previous-life")
        },
        fn {_k, v} -> is_nil(v) end
      )

    File.write!(path, Keyword.get_lazy(opts, :raw, fn -> Jason.encode!(snap) end))
    File.touch!(path, System.os_time(:second) - Keyword.fetch!(opts, :age_s))
    dir
  end

  # A pod directory holding a session transcript, beside its workspace and its salvage copy.
  defp write_pod_tree!(pod_root, pod_id, transcript_age_s) do
    pod_dir = write_pod_dir!(pod_root, pod_id)
    transcript = Path.join([pod_dir, ".claude", "projects", "-home-proj", "sess-1.jsonl"])
    File.mkdir_p!(Path.dirname(transcript))
    File.write!(transcript, ~s({"type":"user"}\n))
    File.touch!(transcript, System.os_time(:second) - transcript_age_s)
    ws = Fleet.Layout.pod_workspace_path(pod_dir)
    File.mkdir_p!(Path.join(ws, ".git"))
    morgue = Fleet.Layout.pod_workspace_morgue_path(pod_dir)
    File.mkdir_p!(morgue)
    %{pod_dir: pod_dir, ws: ws, morgue: morgue, home: Fleet.Layout.pod_workspace_home(pod_dir)}
  end

  defp sweep(live, prev, []), do: W.sweep_pod_dir_gc(live, prev)
  defp sweep(live, prev, opts), do: W.sweep_pod_dir_gc(live, prev, opts)

  # Two consecutive ticks: the second is where a confirmed candidate is removed.
  defp two_sweeps(live \\ MapSet.new(), opts \\ []) do
    {first, _log} = ExUnit.CaptureLog.with_log(fn -> sweep(live, MapSet.new(), opts) end)
    {second, _log} = ExUnit.CaptureLog.with_log(fn -> sweep(live, first, opts) end)
    {first, second}
  end

  describe "stale-epoch pods — killed by an engine stop, never terminal" do
    setup %{tmp_dir: tmp} do
      archive = Path.join(tmp, "transcripts")
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :spawner_transcript_archive_root, archive)
      %{archive: archive}
    end

    test "a previous life's pod idle for 7 days is reclaimed like a terminal one, transcript first",
         %{state_root: sr, pod_root: pr, archive: archive} do
      state = write_snapshot!(sr, "pipes", "issue-310-engineer", age_s: 8 * @day)
      tree = write_pod_tree!(pr, "issue-310-engineer", 8 * @day)

      {first, _log} =
        ExUnit.CaptureLog.with_log(fn -> W.sweep_pod_dir_gc(MapSet.new(), MapSet.new()) end)

      # The same two-tick grace as a terminal pod: seen once, nothing removed yet.
      assert MapSet.equal?(first, MapSet.new(["issue-310-engineer"]))
      assert File.exists?(state)
      assert File.exists?(tree.pod_dir)

      {second, _log} =
        ExUnit.CaptureLog.with_log(fn -> W.sweep_pod_dir_gc(MapSet.new(), first) end)

      assert MapSet.equal?(second, MapSet.new())
      refute File.exists?(state)
      refute File.exists?(tree.pod_dir)
      refute File.exists?(tree.home)
      refute File.exists?(tree.morgue)

      assert [kept] =
               Path.wildcard(Path.join([archive, "pod_issue-310-engineer-*", "sess-1.jsonl"]))

      assert File.read!(kept) == ~s({"type":"user"}\n)
    end

    test "a previous life's pod written less than 7 days ago is not reclaimed",
         %{state_root: sr, pod_root: pr} do
      state = write_snapshot!(sr, "pipes", "issue-376-engineer", age_s: 6 * @day)
      tree = write_pod_tree!(pr, "issue-376-engineer", 6 * @day)

      {first, second} = two_sweeps()

      assert MapSet.equal?(first, MapSet.new())
      assert MapSet.equal?(second, MapSet.new())
      assert File.exists?(state)
      assert File.exists?(tree.pod_dir)
      assert File.exists?(tree.ws)
      assert File.exists?(tree.morgue)
    end

    test "an old state beside a recent transcript is not idle: not reclaimed",
         %{state_root: sr, pod_root: pr} do
      # The state is written at a phase change only, the transcript at every turn.
      state = write_snapshot!(sr, "pipes", "issue-11-engineer", age_s: 30 * @day)
      tree = write_pod_tree!(pr, "issue-11-engineer", 1 * @day)

      {first, _second} = two_sweeps()

      assert MapSet.equal?(first, MapSet.new())
      assert File.exists?(state)
      assert File.exists?(tree.pod_dir)
    end

    test "a permanent pod is never reclaimed, however old; a one-shot pod of pods/ is",
         %{state_root: sr} do
      old = 400 * @day

      # Resolved in the real catalogues: architect and starfleet are `forever`.
      kept = [
        write_snapshot!(sr, "pods", "lcars-fleet-architect", profile: "architect", age_s: old),
        write_snapshot!(sr, "pods", "starfleet", profile: "starfleet", age_s: old),
        write_snapshot!(sr, "pods", "permanent-qualifier", profile: "qualifier", age_s: old),
        write_snapshot!(sr, "pods", "ghost-role", profile: "no-such-role", age_s: old),
        write_snapshot!(sr, "pods", "nameless", profile: nil, age_s: old)
      ]

      # The control: the same lookup bounds a one-shot judge, which goes.
      judge = write_snapshot!(sr, "pods", "issue-63-qualifier", profile: "qualifier", age_s: old)

      {first, _second} = two_sweeps()

      assert MapSet.equal?(first, MapSet.new(["issue-63-qualifier"]))
      refute File.exists?(judge)
      for dir <- kept, do: assert(File.exists?(dir), "#{dir} reclaimed")
    end

    test "any profile whose lifetime is `forever` is kept, whatever its name", %{state_root: sr} do
      dev = write_snapshot!(sr, "pods", "web-demo-dev", profile: "dev", age_s: 400 * @day)

      {first, _second} = two_sweeps(MapSet.new(), lifetime_fun: fn "dev" -> "forever" end)

      assert MapSet.equal?(first, MapSet.new())
      assert File.exists?(dev)
    end

    test "a pod of the current life is not reclaimed, however old its state",
         %{state_root: sr, pod_root: pr} do
      epoch = Fleet.Spawner.BootEpoch.id()
      state = write_snapshot!(sr, "pipes", "issue-74-engineer", boot_id: epoch, age_s: 400 * @day)
      tree = write_pod_tree!(pr, "issue-74-engineer", 400 * @day)

      {first, _second} = two_sweeps()

      assert MapSet.equal?(first, MapSet.new())
      assert File.exists?(state)
      assert File.exists?(tree.pod_dir)
    end

    test "a previous life's pod registered live again is not reclaimed", %{state_root: sr} do
      state = write_snapshot!(sr, "pipes", "issue-75-engineer", age_s: 400 * @day)

      {first, _second} = two_sweeps(MapSet.new(["issue-75-engineer"]))

      assert MapSet.equal?(first, MapSet.new())
      assert File.exists?(state)
    end

    test "an unreadable state, or one without boot_id, is not reclaimed", %{state_root: sr} do
      old = 400 * @day

      kept = [
        write_snapshot!(sr, "pipes", "issue-80-engineer", raw: "{not json", age_s: old),
        write_snapshot!(sr, "pipes", "issue-81-engineer", boot_id: nil, age_s: old),
        write_snapshot!(sr, "runs", "issue-82-run", boot_id: "", age_s: old)
      ]

      {first, _second} = two_sweeps()

      assert MapSet.equal?(first, MapSet.new())
      for dir <- kept, do: assert(File.exists?(dir), "#{dir} reclaimed")
    end
  end

  # #551: workspaces whose state had gone were never seen by a sweep that starts from the states —
  # eight scoper workspaces of 50 to 770 MB, the oldest seven weeks old, removed by hand on a full
  # disk (2026-12-07).
  describe "orphan workspaces — no state of the id in any scope, no live pod" do
    setup %{state_root: sr} do
      File.mkdir_p!(sr)
      :ok
    end

    # A workspace as the engine leaves it: its tree, and the engine's directory beside it.
    defp write_workspace!(pod_root, pod_id) do
      pod_dir = Path.join(pod_root, "pod_#{pod_id}")
      home = Fleet.Layout.pod_workspace_home(pod_dir)
      ws = Fleet.Layout.pod_workspace_path(pod_dir)
      File.mkdir_p!(Path.join(ws, ".git"))
      File.write!(Path.join(ws, "README.md"), "work")
      engine = Fleet.PodRepo.Workspace.engine_dir(home)
      File.mkdir_p!(engine)
      File.write!(Path.join(engine, "original-CLAUDE.md"), "kept by the engine")
      %{pod_dir: pod_dir, home: home, ws: ws, engine: engine}
    end

    defp write_morgue!(pod_root, pod_id) do
      morgue = Fleet.Layout.pod_workspace_morgue_path(Path.join(pod_root, "pod_#{pod_id}"))
      File.mkdir_p!(Path.join(morgue, "tree"))
      File.write!(Path.join([morgue, "tree", "README.md"]), "salvaged")
      morgue
    end

    defp start_disk_warden(live_fun) do
      start_supervised!(
        {W,
         name: nil,
         interval_ms: 3_600_000,
         live_fun: live_fun,
         socks_fun: fn -> {:ok, MapSet.new()} end,
         reap_fun: fn _pod_id -> :ok end}
      )
    end

    # Two consecutive disk sweeps of the tick (`sweep_disk/2`), no pod live; their journal too.
    defp two_disk_sweeps do
      none = MapSet.new()
      {first, log1} = ExUnit.CaptureLog.with_log(fn -> W.sweep_disk(none, none) end)
      {second, log2} = ExUnit.CaptureLog.with_log(fn -> W.sweep_disk(none, first) end)
      {first, second, log1 <> log2}
    end

    defp check_now!(warden) do
      {:ok, %{gc_suspects: gc_suspects}} = W.check_now(warden)
      gc_suspects
    end

    # Workspace, .engine and morgue go; a live pod's workspace, a stated pod's and the pod
    # directory stay.
    test "the warden's tick reclaims an orphan workspace after two observations",
         %{state_root: sr, pod_root: pr} do
      orphan = write_workspace!(pr, "issue-64-scoper")
      orphan_pod_dir = write_pod_dir!(pr, "issue-64-scoper")
      orphan_morgue = write_morgue!(pr, "issue-64-scoper")
      # A salvage copy alone is an orphan too.
      morgue_only = write_morgue!(pr, "issue-70-scoper")

      live = write_workspace!(pr, "issue-551-engineer")

      # A state in any scope keeps the workspace: non-terminal ones, so the tombstone sweep leaves
      # them too.
      stated =
        for {scope, id} <- [{"pods", "issue-71-scoper"}, {"pipes", "issue-72-engineer"}] do
          write_state!(sr, scope, id, "monitoring")
          write_workspace!(pr, id)
        end

      run_state = write_state!(sr, "runs", "issue-73-run", "monitoring")
      run_ws = write_workspace!(pr, "issue-73-run")

      warden = start_disk_warden(fn -> {:ok, MapSet.new(["issue-551-engineer"])} end)

      {first, _log} = ExUnit.CaptureLog.with_log(fn -> check_now!(warden) end)

      assert MapSet.equal?(
               first,
               MapSet.new([{:orphan, "issue-64-scoper"}, {:orphan, "issue-70-scoper"}])
             )

      assert File.exists?(orphan.ws)
      assert File.exists?(morgue_only)

      {second, log} = ExUnit.CaptureLog.with_log(fn -> check_now!(warden) end)

      assert MapSet.equal?(second, MapSet.new())
      refute File.exists?(orphan.home)
      refute File.exists?(orphan.engine)
      refute File.exists?(orphan_morgue)
      refute File.exists?(morgue_only)

      # The conversation a relaunch under the same id resumes is not the warden's to take.
      assert File.exists?(Path.join(orphan_pod_dir, "clone_marker"))

      for kept <- [live | stated] ++ [run_ws] do
        assert File.exists?(Path.join(kept.ws, "README.md")), "#{kept.ws} reclaimed"
        assert File.exists?(kept.engine), "#{kept.engine} reclaimed"
      end

      assert File.exists?(Path.join(run_state, "state.json"))

      # The journal names each reclaimed orphan and says why.
      for id <- ["issue-64-scoper", "issue-70-scoper"] do
        assert log =~
                 "orphan workspace GC: pod_#{id} — no state directory in pods, pipes, runs, " <>
                   "no live pod;"
      end

      refute log =~ "pod_issue-551-engineer"
      refute log =~ "pod_issue-71-scoper"
    end

    test "a state directory whose state.json cannot be read is a state: the workspace stays",
         %{state_root: sr, pod_root: pr} do
      dir = Path.join([sr, "pipes", "issue-80-engineer"])
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "state.json"), "{not json")
      # And a state directory without any state.json.
      File.mkdir_p!(Path.join([sr, "runs", "issue-81-run"]))

      kept = [write_workspace!(pr, "issue-80-engineer"), write_workspace!(pr, "issue-81-run")]

      for _ <- 1..2, do: two_disk_sweeps()

      for ws <- kept do
        assert File.exists?(Path.join(ws.ws, "README.md")), "#{ws.ws} reclaimed"
      end

      assert File.exists?(Path.join(dir, "state.json"))
    end

    test "an unavailable list of live pods freezes the orphan's grace", %{pod_root: pr} do
      orphan = write_workspace!(pr, "issue-90-scoper")
      counter = :counters.new(1, [])

      warden =
        start_disk_warden(fn ->
          :counters.add(counter, 1, 1)

          if :counters.get(counter, 1) in [2, 3],
            do: :unavailable,
            else: {:ok, MapSet.new()}
        end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert MapSet.equal?(check_now!(warden), MapSet.new([{:orphan, "issue-90-scoper"}]))

        for _ <- 1..2 do
          # Neither forgotten nor confirmed while the list is unknown.
          assert MapSet.equal?(check_now!(warden), MapSet.new([{:orphan, "issue-90-scoper"}]))
          assert File.exists?(orphan.ws)
        end

        assert MapSet.equal?(check_now!(warden), MapSet.new())
      end)

      refute File.exists?(orphan.home)
    end

    # A scope that cannot be searched, or no state root at all, keeps every workspace.
    test "only a proven absence of state counts", %{state_root: sr, pod_root: pr} do
      orphan = write_workspace!(pr, "issue-91-scoper")
      pipes = Path.join(sr, "pipes")
      File.mkdir_p!(pipes)
      File.chmod!(pipes, 0o000)
      on_exit(fn -> File.chmod(pipes, 0o755) end)

      {first, second, _log} = two_disk_sweeps()
      assert MapSet.equal?(first, MapSet.new())
      assert MapSet.equal?(second, MapSet.new())
      assert File.exists?(orphan.ws)

      File.chmod!(pipes, 0o755)
      File.rm_rf!(sr)

      {first, second, log} = two_disk_sweeps()
      assert MapSet.equal?(first, MapSet.new())
      assert MapSet.equal?(second, MapSet.new())
      assert File.exists?(orphan.ws)
      assert log =~ "state root #{sr} unreadable"
    end

    test "a pod dispatched under the id between the confirmation and the removal keeps it",
         %{pod_root: pr} do
      orphan = write_workspace!(pr, "issue-92-scoper")
      first = W.sweep_orphan_workspaces(MapSet.new(), MapSet.new())
      assert MapSet.equal?(first, MapSet.new(["issue-92-scoper"]))

      ExUnit.CaptureLog.capture_log(fn ->
        W.sweep_orphan_workspaces(MapSet.new(), first,
          live_fun: fn -> {:ok, MapSet.new(["issue-92-scoper"])} end
        )
      end)

      assert File.exists?(orphan.ws)
    end

    test "only pod_<id> directories are candidates, and no removal follows a link",
         %{tmp_dir: tmp, pod_root: pr} do
      outside = Path.join(tmp, "outside")
      File.mkdir_p!(outside)
      File.write!(Path.join(outside, "keep.txt"), "not the pod's")

      # An orphan holding a link out of its workspace.
      orphan = write_workspace!(pr, "issue-93-scoper")
      File.ln_s!(outside, Path.join(orphan.ws, "escape"))

      workspaces = Path.dirname(orphan.home)
      not_a_pod = Path.join(workspaces, "not-a-pod")
      invalid_id = Path.join(workspaces, "pod_.hidden")
      for dir <- [not_a_pod, invalid_id], do: File.mkdir_p!(dir)
      linked = Path.join(workspaces, "pod_linked")
      File.ln_s!(outside, linked)

      {first, _second, _log} = two_disk_sweeps()

      assert MapSet.equal?(first, MapSet.new([{:orphan, "issue-93-scoper"}]))
      refute File.exists?(orphan.home)
      assert File.read!(Path.join(outside, "keep.txt")) == "not the pod's"

      # `.engine` is the engine's, never a workspace.
      assert File.dir?(Path.join(workspaces, ".engine"))
      for dir <- [not_a_pod, invalid_id], do: assert(File.dir?(dir), "#{dir} reclaimed")
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(linked)
    end
  end
end
