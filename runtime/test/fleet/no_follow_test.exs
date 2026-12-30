defmodule Fleet.NoFollowTest do
  @moduledoc """
  The engine's writes and reads under a directory a pod writes, against the links a pod leaves
  there: the file a link names is never written, read or removed, and nothing lands outside.
  """
  use ExUnit.Case, async: true

  alias Fleet.NoFollow

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "pod")
    File.mkdir_p!(root)
    human = Path.join(tmp, "human")
    File.mkdir_p!(human)
    bashrc = Path.join(human, ".bashrc")
    File.write!(bashrc, "ORIGINAL\n")
    %{root: root, human: human, bashrc: bashrc}
  end

  test "a link at the target is replaced, the file it names untouched", ctx do
    File.ln_s!(ctx.bashrc, Path.join(ctx.root, "turn.flag"))

    assert :ok = NoFollow.write(ctx.root, "turn.flag", "token\n")
    assert File.read!(ctx.bashrc) == "ORIGINAL\n"
    assert {:ok, %File.Stat{type: :regular}} = File.lstat(Path.join(ctx.root, "turn.flag"))
    assert File.read!(Path.join(ctx.root, "turn.flag")) == "token\n"
  end

  test "a link on the way is refused, nothing written beyond it", ctx do
    File.ln_s!(ctx.human, Path.join(ctx.root, ".lcars"))

    assert {:error, {:not_a_directory, _, :symlink}} =
             NoFollow.write(ctx.root, ".lcars/settings.json", "{}")

    refute File.exists?(Path.join(ctx.human, "settings.json"))
  end

  test "missing levels are made real directories, the mode set before the name", ctx do
    assert :ok = NoFollow.write(ctx.root, ".lcars/bin/bridge.py", "print()", mode: 0o755)
    path = Path.join(ctx.root, ".lcars/bin/bridge.py")
    assert {:ok, %File.Stat{type: :regular, mode: mode}} = File.lstat(path)
    assert Bitwise.band(mode, 0o777) == 0o755
    assert :ok = NoFollow.ensure_dir(ctx.root, ".claude/projects")
    assert File.dir?(Path.join(ctx.root, ".claude/projects"))
  end

  # An executable resolved by the conflict ladder stays one: the rename keeps the target's mode.
  test "a regular file rewritten keeps its permissions", ctx do
    script = Path.join(ctx.root, "run.sh")
    File.write!(script, "#!/bin/sh\n")
    File.chmod!(script, 0o750)

    assert :ok = NoFollow.write(ctx.root, "run.sh", "#!/bin/sh\necho merged\n")
    assert {:ok, %File.Stat{mode: mode}} = File.lstat(script)
    assert Bitwise.band(mode, 0o777) == 0o750
  end

  test "a read never goes through a link, at the file or on the way", ctx do
    File.ln_s!(ctx.bashrc, Path.join(ctx.root, "CLAUDE.md.repo-source"))

    assert {:error, {:not_a_regular_file, _, :symlink}} =
             NoFollow.read(ctx.root, "CLAUDE.md.repo-source")

    File.ln_s!(ctx.human, Path.join(ctx.root, "issues"))
    assert {:error, {:not_a_directory, _, :symlink}} = NoFollow.read(ctx.root, "issues/.bashrc")

    assert {:error, :enoent} = NoFollow.read(ctx.root, ".git/info/exclude")
  end

  # Checked by lstat before any open: a FIFO planted by a pod never blocks the engine's read.
  test "a FIFO is refused without being opened", ctx do
    {_, 0} = System.cmd("mkfifo", [Path.join(ctx.root, "turn.flag.seen")])
    assert {:error, {:not_a_regular_file, _, :other}} = NoFollow.read(ctx.root, "turn.flag.seen")
  end

  test "an in-place write keeps the inode of a regular file, and refuses a link", ctx do
    feed = Path.join(ctx.root, "fleet.feed")
    File.write!(feed, "a\n")
    {:ok, %File.Stat{inode: inode}} = File.lstat(feed)

    assert :ok = NoFollow.write_in_place(ctx.root, "fleet.feed", "a\nb\n")
    assert {:ok, %File.Stat{inode: ^inode}} = File.lstat(feed)
    assert File.read!(feed) == "a\nb\n"

    File.rm!(feed)
    File.ln_s!(ctx.bashrc, feed)

    assert {:error, {:not_a_regular_file, _, :symlink}} =
             NoFollow.write_in_place(ctx.root, "fleet.feed", "x\n")

    assert File.read!(ctx.bashrc) == "ORIGINAL\n"
  end

  test "a fresh directory replaces a link standing there, the directory it named untouched",
       ctx do
    File.ln_s!(ctx.human, Path.join(ctx.root, "ref"))

    assert {:ok, dest} = NoFollow.fresh_dir(ctx.root, "ref")
    assert {:ok, %File.Stat{type: :directory}} = File.lstat(dest)
    assert File.read!(ctx.bashrc) == "ORIGINAL\n"
  end

  test "a path that climbs, is absolute, or a root that is a link: refused", ctx do
    assert {:error, {:unsafe_path, "../x"}} = NoFollow.write(ctx.root, "../x", "")
    assert {:error, {:unsafe_path, "/etc/x"}} = NoFollow.write(ctx.root, "/etc/x", "")

    link_root = Path.join(ctx.tmp_dir, "root-link")
    File.ln_s!(ctx.human, link_root)
    assert {:error, {:not_a_directory, ^link_root}} = NoFollow.write(link_root, "x", "")
    refute File.exists?(Path.join(ctx.human, "x"))
  end
end
