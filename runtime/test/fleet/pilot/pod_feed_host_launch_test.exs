defmodule Fleet.Pilot.PodFeedHostLaunchTest do
  @moduledoc """
  The fleet's seat runs on the host, launched by `bin/host_launch.sh`: the feed `PodFeed.append/2`
  writes in place must be there once that launcher has prepared the pod dir. The launcher is
  played for real, up to `tmux new-session`, by a tmux that refuses the session, so what it lays
  down before the pod starts is what the fleet then writes into.
  """
  use ExUnit.Case, async: true

  alias Fleet.Pilot.PodFeed

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    pod_dir = Path.join(tmp, "pod")
    socks = Path.join(tmp, "socks")
    claude_dir = Path.join([tmp, "human", ".claude"])
    tmux = Path.join(tmp, "tmux")
    Enum.each([pod_dir, socks, claude_dir], &File.mkdir_p!/1)
    File.write!(Path.join(claude_dir, ".credentials.json"), "{}\n")
    File.write!(tmux, "#!/usr/bin/env bash\nexit 1\n")
    File.chmod!(tmux, 0o755)

    env = [
      {"HOME", pod_dir},
      {"CLAUDE_DIR", claude_dir},
      {"LCARS_POD_OWN_HOME", "1"},
      {"LCARS_SYSTEM_SEAT", "1"},
      {"LCARS_TMUX_BIN", tmux},
      {"LCARS_TMUX_SOCK_BASE", socks},
      {"LCARS_POD_SESSION_ID", "test-session-uuid"},
      {"LCARS_POD_SESSION_NAME_PREFIX", "lordzurp_architect"},
      {"LCARS_POD_CWD", nil},
      {"LCARS_SKILLS_PLUGINS", nil},
      {"LCARS_SKILLS_PATHS", nil}
    ]

    %{pod_dir: pod_dir, env: env, feed: Path.join(pod_dir, PodFeed.file_name())}
  end

  defp launch(ctx) do
    script = Path.join(File.cwd!(), "bin/host_launch.sh")
    assert File.regular?(script), "bin/host_launch.sh not found from #{File.cwd!()}"

    System.cmd(
      "bash",
      [script, "architect", "architect-lcars-fleet", ctx.pod_dir, "/bin/true"],
      env: ctx.env,
      stderr_to_stdout: true
    )
  end

  test "after the host launcher, the seat's feed takes the fleet's lines in place", ctx do
    refute File.exists?(ctx.feed)
    {output, _status} = launch(ctx)
    assert {:ok, %File.Stat{type: :regular, inode: inode}} = File.lstat(ctx.feed), output

    assert :ok = PodFeed.append(ctx.pod_dir, "étape franchie")
    assert :ok = PodFeed.append(ctx.pod_dir, "seconde étape")
    assert {:ok, %File.Stat{inode: ^inode}} = File.lstat(ctx.feed)
    assert [first, second] = String.split(File.read!(ctx.feed), "\n", trim: true)
    assert first =~ "étape franchie"
    assert second =~ "seconde étape"
  end

  test "a relaunch keeps the lines already written, on the same inode", ctx do
    launch(ctx)
    assert :ok = PodFeed.append(ctx.pod_dir, "avant relance")
    {:ok, %File.Stat{inode: inode}} = File.lstat(ctx.feed)

    launch(ctx)
    assert {:ok, %File.Stat{inode: ^inode}} = File.lstat(ctx.feed)
    assert :ok = PodFeed.append(ctx.pod_dir, "après relance")
    assert [first, second] = String.split(File.read!(ctx.feed), "\n", trim: true)
    assert first =~ "avant relance"
    assert second =~ "après relance"
  end
end
