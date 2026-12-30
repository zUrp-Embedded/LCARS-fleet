defmodule Fleet.ProjectBootstrap.MorguePruneTimeoutTest do
  # The sort of a morgue (what its repository ignores leaves it) runs on a deadline of its own,
  # the clone's git_timeout_ms: past it, the sort is abandoned and the respawn goes on. A stand-in
  # for the sandbox script makes the sort hang; the configuration change makes this module
  # synchronous.
  use ExUnit.Case, async: false

  alias Fleet.ProjectBootstrap.Phase.Clone

  @moduletag :tmp_dir

  defp git(args, dir), do: System.cmd("git", ["-C", dir] ++ args, stderr_to_stdout: true)

  defp ignoring_repo(dir) do
    File.mkdir_p!(dir)
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", dir], stderr_to_stdout: true)
    File.write!(Path.join(dir, "src.txt"), "code")
    File.write!(Path.join(dir, ".gitignore"), "target/\n")
    {_, 0} = git(["add", "."], dir)
    identity = ["-c", "user.email=t@lcars.local", "-c", "user.name=t"]
    {_, 0} = git(identity ++ ["commit", "-qm", "c"], dir)
    dir
  end

  # The real script, except its sort, which hangs past any deadline of this test.
  defp hanging_sort(tmp) do
    real = Application.fetch_env!(:lcars_fleet, :pod_repo_provision_path)
    path = Path.join(tmp, "sort-hangs.sh")

    File.write!(path, """
    #!/bin/sh
    if [ "$3" = prune-ignored ]; then sleep 60; fi
    exec "#{real}" "$@"
    """)

    File.chmod!(path, 0o755)
    path
  end

  test "a sort past the clone's deadline is abandoned: the morgue is whole, the respawn goes on",
       %{tmp_dir: tmp} do
    src = ignoring_repo(Path.join(tmp, "src"))
    pod_dir = Path.join(tmp, "pod")

    profile = %Fleet.CapProfile{
      kind: "CapabilityProfile",
      spec: %{"project" => %{"repo_path" => src, "base_branch" => "main"}},
      metadata: %{"name" => "engineer"}
    }

    {:ok, ws, _} = Clone.clone_or_skip(pod_dir, profile, [])
    File.write!(Path.join(ws, "notes.md"), "work")
    File.mkdir_p!(Path.join(ws, "target"))
    File.write!(Path.join([ws, "target", "out"]), "ignored")

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pod_repo_provision_path, hanging_sort(tmp))
    started = System.monotonic_time(:millisecond)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, ^ws, _} = Clone.clone_or_skip(pod_dir, profile, git_timeout_ms: 12_000)
      end)

    # Cut at the deadline, not at the stand-in's 60 s; the clone then had a budget of its own.
    assert System.monotonic_time(:millisecond) - started < 40_000
    assert File.read!(Path.join(ws, "src.txt")) == "code"
    refute File.exists?(Path.join(ws, "notes.md"))

    morgue = Fleet.Layout.pod_workspace_morgue_path(pod_dir)
    assert File.read!(Path.join(morgue, "notes.md")) == "work"
    assert File.read!(Path.join([morgue, "target", "out"])) == "ignored"
    assert File.dir?(Path.join(morgue, ".git"))
    assert log =~ "salvage any uncommitted work there; replaced at the next respawn"
    # The milliseconds are what was left of the deadline when the sort started, measured: under
    # load they read 11999 as well as 12000. The abandon is what is asserted, not the clock.
    assert log =~ ~r/ABANDONED after \d+ ms: its work is whole/
  end
end
