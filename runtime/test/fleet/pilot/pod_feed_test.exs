defmodule Fleet.Pilot.PodFeedTest do
  @moduledoc """
  The architect's feed in its pod_dir: appended in place (the pod reads it through a read-only
  mount on its inode), and never written through a link a previous run left there.
  """
  use ExUnit.Case, async: true

  alias Fleet.Pilot.PodFeed

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    pod_dir = Path.join(tmp, "pod")
    File.mkdir_p!(pod_dir)
    %{pod_dir: pod_dir, feed: Path.join(pod_dir, PodFeed.file_name())}
  end

  test "lines are appended on the same inode, the pod's mount keeps seeing them", ctx do
    # The launcher makes the feed, the mount point, before the pod starts.
    File.write!(ctx.feed, "")
    assert :ok = PodFeed.append(ctx.pod_dir, "premier")
    {:ok, %File.Stat{inode: inode}} = File.lstat(ctx.feed)

    assert :ok = PodFeed.append(ctx.pod_dir, "second")
    assert {:ok, %File.Stat{inode: ^inode}} = File.lstat(ctx.feed)
    assert [first, second] = String.split(File.read!(ctx.feed), "\n", trim: true)
    assert first =~ "premier"
    assert second =~ "second"
  end

  test "a missing feed is not created: without its mount, nothing to write in place", ctx do
    assert {:error, :enoent} = PodFeed.append(ctx.pod_dir, "jalon")
    refute File.exists?(ctx.feed)
  end

  test "a link left as the feed is never read nor written through", ctx do
    bashrc = Path.join(ctx.tmp_dir, "bashrc")
    File.write!(bashrc, "ORIGINAL\n")
    File.ln_s!(bashrc, ctx.feed)

    assert {:error, {:not_a_regular_file, _, :symlink}} = PodFeed.append(ctx.pod_dir, "jalon")
    assert File.read!(bashrc) == "ORIGINAL\n"
  end
end
