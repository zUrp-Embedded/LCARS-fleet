defmodule Fleet.HarnessMaterialTest do
  @moduledoc """
  The instruction material a repository brings is found without ever following a link: what
  lies behind a link is outside the repository (the human's home, `/`), and a walk that enters
  it reads, removes or loops on what is there.
  """
  use ExUnit.Case, async: true

  alias Fleet.HarnessMaterial

  @moduletag :tmp_dir

  defp paths({:ok, found}, root),
    do: Enum.map(found, fn {k, p} -> {k, Path.relative_to(p, root)} end)

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "repo")
    File.mkdir_p!(root)
    %{root: root, tmp: tmp}
  end

  test "each kind is found at any depth, hidden directories included", %{root: root} do
    File.mkdir_p!(Path.join([root, ".hidden", ".claude"]))
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join([root, "lib", "CLAUDE.md"]), "x")
    File.write!(Path.join(root, "CLAUDE.md"), "root")
    File.write!(Path.join(root, "CLAUDE.local.md"), "local")

    assert paths(HarnessMaterial.find(root), root) == [
             {:claude_dir, ".hidden/.claude"},
             {:claude_local_md, "CLAUDE.local.md"},
             {:claude_md, "CLAUDE.md"},
             {:claude_md, "lib/CLAUDE.md"}
           ]
  end

  test "a symlinked directory, however deep, is not entered", %{root: root, tmp: tmp} do
    outside = Path.join(tmp, "outside")
    File.mkdir_p!(Path.join(outside, "notes"))
    File.write!(Path.join([outside, "notes", "CLAUDE.md"]), "the human's own")
    File.mkdir_p!(Path.join([root, "a", "b"]))
    File.ln_s!(outside, Path.join([root, "a", "b", "link"]))

    assert HarnessMaterial.find(root) == {:ok, []}
  end

  test "a .claude or CLAUDE.md that is itself a link is found as an entry, dangling or not", %{
    root: root
  } do
    File.ln_s!("/nonexistent", Path.join(root, ".claude"))
    File.mkdir_p!(Path.join(root, "doc"))
    File.ln_s!("/etc/hostname", Path.join([root, "doc", "CLAUDE.md"]))

    assert paths(HarnessMaterial.find(root), root) == [
             {:claude_dir, ".claude"},
             {:claude_md, "doc/CLAUDE.md"}
           ]
  end

  test "Git internals are left alone, at any depth", %{root: root} do
    File.mkdir_p!(Path.join([root, ".git", ".claude"]))
    File.mkdir_p!(Path.join([root, "sub", ".git", ".claude"]))
    assert HarnessMaterial.find(root) == {:ok, []}
  end

  test "a regular file named .claude is not material; a directory named CLAUDE.md is", %{
    root: root
  } do
    File.write!(Path.join(root, ".claude"), "a file")
    File.mkdir_p!(Path.join([root, "x", "CLAUDE.md"]))
    assert paths(HarnessMaterial.find(root), root) == [{:claude_md, "x/CLAUDE.md"}]
  end

  test "a name that is not valid UTF-8 cannot hide material", %{root: root} do
    raw = Path.join(root, <<"x", 0xFE>>)
    File.mkdir_p!(Path.join(raw, ".claude"))
    assert {:ok, [{:claude_dir, found}]} = HarnessMaterial.find(root)
    assert found == Path.join(raw, ".claude")
  end

  test "a directory that cannot be read fails the walk, it is not skipped", %{root: root} do
    locked = Path.join(root, "locked")
    File.mkdir_p!(locked)
    File.chmod!(locked, 0o000)
    on_exit(fn -> File.chmod(locked, 0o700) end)

    assert {:error, {:walk, ^locked, :eacces}} = HarnessMaterial.find(root)
  end

  test "links that loop do not loop the walk" do
    # Built OUTSIDE the repository's tmp tree: other tools walk that tree following links, and a
    # looping pair there explodes their glob (it did: the contracts walls timed out), even for the
    # moment this test lives.
    root = Path.join(System.tmp_dir!(), "harness-loop-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    File.ln_s!(".", Path.join(root, "a"))
    File.ln_s!(".", Path.join(root, "b"))
    File.mkdir_p!(Path.join(root, ".claude"))
    assert paths(HarnessMaterial.find(root), root) == [{:claude_dir, ".claude"}]
  end

  describe "no_symlink_below?/2 — the re-check before acting on a found path" do
    test "a plain path under the root passes", %{root: root} do
      File.mkdir_p!(Path.join([root, "a", "b"]))
      assert HarnessMaterial.no_symlink_below?(root, Path.join([root, "a", "b"]))
    end

    test "a directory swapped for a link since the walk is caught", %{root: root, tmp: tmp} do
      File.mkdir_p!(Path.join(tmp, "elsewhere"))
      File.ln_s!(Path.join(tmp, "elsewhere"), Path.join(root, "a"))
      refute HarnessMaterial.no_symlink_below?(root, Path.join([root, "a", ".claude"]))
    end

    test "a path outside the root, or the root itself, is refused", %{root: root, tmp: tmp} do
      refute HarnessMaterial.no_symlink_below?(root, Path.join(tmp, "other"))
      refute HarnessMaterial.no_symlink_below?(root, root)
    end
  end
end
