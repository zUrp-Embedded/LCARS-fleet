defmodule Fleet.Workflow.ForgeNoteTest do
  @moduledoc """
  The note's commit is built on the forge's tip and pushed alone; when the forge's branch moves
  between the read and the push, the gesture runs once more on a fresh copy. Only what it reads
  travels from the forge: a heavy file of the branch stays there, and the forge still serves it
  whole after the note.
  """
  # Serial: the push seam is application configuration.
  use ExUnit.Case, async: false

  alias Fleet.Workflow.ForgeNote

  @moduletag :tmp_dir
  @moduletag :requires_git
  @moduletag :requires_prlimit

  defp git(args), do: System.cmd("git", args, stderr_to_stdout: true)

  # Asked of the gesture's quarantine as it is: no configuration of the host, no lazy fetch.
  defp holds?(repo, oid) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_NO_LAZY_FETCH", "1"}]
    match?({_, 0}, System.cmd("git", ["-C", repo, "cat-file", "-e", oid], env: env))
  end

  defp rev(bare, name) do
    {out, 0} = git(["-C", bare, "rev-parse", "--verify", name])
    String.trim(out)
  end

  # A branch whose tip carries a heavy file besides the notes (a corpus of data, as an atelier
  # holds), on a forge that filters what it sends, as Gitea does (`uploadpack.allowFilter`).
  defp heavy_branch(bare, seed) do
    {_, 0} = git(["-C", bare, "config", "uploadpack.allowFilter", "true"])
    heavy = :crypto.strong_rand_bytes(3 * 1024 * 1024)
    File.mkdir_p!(Path.join(seed, "corpus/m101"))
    File.write!(Path.join(seed, "corpus/m101/frame.fits"), heavy)
    File.chmod!(Path.join(seed, "scratchpad.md"), 0o755)
    commit_and_push(seed, bare, "corpus")

    %{
      heavy: heavy,
      heavy_oid: rev(bare, "workshop:corpus/m101/frame.fits"),
      pad_oid: rev(bare, "workshop:scratchpad.md"),
      tip: rev(bare, "workshop")
    }
  end

  defp but_notes(ls_tree),
    do: ls_tree |> String.split("\n", trim: true) |> Enum.reject(&(&1 =~ "\tscratchpad.md"))

  # What the quarantine holds when the note leaves it, and what the push asks.
  defp watch_push(%{heavy_oid: heavy_oid, pad_oid: pad_oid, tip: tip}) do
    test = self()

    runner = fn args, opts ->
      q = Keyword.fetch!(opts, :cd)
      held = %{heavy: holds?(q, heavy_oid), pad: holds?(q, pad_oid), tip: holds?(q, tip)}
      send(test, {:quarantine, held})
      send(test, {:push_args, args})
      Fleet.Credentials.Shell.git(args, opts)
    end

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :workflow_git_push_runner, runner)
  end

  setup %{tmp_dir: tmp} do
    bare = Path.join(tmp, "forge.git")
    {_, 0} = git(["init", "-q", "--bare", "-b", "workshop", bare])
    seed = Path.join(tmp, "seed")
    {_, 0} = git(["init", "-q", "-b", "workshop", seed])
    File.write!(Path.join(seed, "scratchpad.md"), "\n#### ancienne\n\n---\n")
    commit_and_push(seed, bare, "base")
    %{bare: bare, seed: seed, scratch: Path.join(tmp, "scratch")}
  end

  defp commit_and_push(seed, bare, message) do
    {_, 0} = git(["-C", seed, "add", "-A"])

    {_, 0} =
      git(["-C", seed, "-c", "user.email=s@x", "-c", "user.name=s", "commit", "-qm", message])

    {_, 0} = git(["-C", seed, "push", "-q", bare, "HEAD:workshop"])
    :ok
  end

  test "a heavy file of the branch stays on the forge: the quarantine never holds its blob", %{
    bare: bare,
    seed: seed,
    scratch: scratch
  } do
    branch = heavy_branch(bare, seed)
    watch_push(branch)

    assert {:ok, _} =
             ForgeNote.append(bare, "workshop", "scratchpad.md", "\n#### note\n\n---\n", "note",
               scratch_root: scratch
             )

    # The tip and the notes' blob were read; the heavy blob never travelled.
    assert_received {:quarantine, %{heavy: false, pad: true, tip: true}}
  end

  # (No quote in test names here: the tmp dir takes the name, and a quoted path is refused.)
  test "the note is the same commit: on the forge tip, one file replaced, pushed unforced", %{
    bare: bare,
    seed: seed,
    scratch: scratch
  } do
    branch = heavy_branch(bare, seed)
    watch_push(branch)
    block = "\n#### note\n\n---\n"

    assert {:ok, %{commit: commit, content: content}} =
             ForgeNote.append(bare, "workshop", "scratchpad.md", block, "note",
               scratch_root: scratch
             )

    assert content == "\n#### ancienne\n\n---\n" <> block
    assert rev(bare, "workshop") == commit

    # One parent, the forge's tip: a fast-forward, and the push asked no force.
    {parents, 0} = git(["-C", bare, "rev-list", "--parents", "-n", "1", commit])
    assert String.split(String.trim(parents)) == [commit, branch.tip]
    assert_received {:push_args, args}
    refute Enum.any?(args, &String.starts_with?(&1, "+"))
    refute "--force" in args or "-f" in args

    # The tip's tree with only the notes file replaced, its mode kept.
    {changed, 0} = git(["-C", bare, "diff-tree", "-r", "--name-only", branch.tip, commit])
    assert String.split(String.trim(changed), "\n") == ["scratchpad.md"]
    {before, 0} = git(["-C", bare, "ls-tree", "-r", branch.tip])
    {after_note, 0} = git(["-C", bare, "ls-tree", "-r", commit])
    assert but_notes(after_note) == but_notes(before)
    assert after_note =~ ~r/^100755 blob [0-9a-f]+\tscratchpad\.md$/m
    {pad, 0} = git(["-C", bare, "show", "workshop:scratchpad.md"])
    assert pad == content

    # The forge still serves the other files, whole and identical, and holds every object.
    assert rev(bare, "workshop:corpus/m101/frame.fits") == branch.heavy_oid
    {served, 0} = System.cmd("git", ["-C", bare, "cat-file", "blob", branch.heavy_oid])
    assert served == branch.heavy
    assert {_, 0} = git(["-C", bare, "fsck", "--full", "--strict"])
  end

  test "the forge moved between the read and the push: one more attempt, the note on its tip", %{
    bare: bare,
    seed: seed,
    scratch: scratch
  } do
    test = self()
    moved? = :counters.new(1, [])

    # On the first push only, another publication lands on the forge first.
    runner = fn args, opts ->
      if :counters.get(moved?, 1) == 0 do
        :counters.add(moved?, 1, 1)
        File.write!(Path.join(seed, "autre.md"), "une autre publication\n")
        commit_and_push(seed, bare, "autre")
        send(test, :forge_moved)
      end

      Fleet.Credentials.Shell.git(args, opts)
    end

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :workflow_git_push_runner, runner)

    assert {:ok, %{commit: commit, content: content}} =
             ForgeNote.append(bare, "workshop", "scratchpad.md", "\n#### note\n\n---\n", "note",
               scratch_root: scratch
             )

    assert_received :forge_moved
    {tip, 0} = git(["-C", bare, "rev-parse", "workshop"])
    assert String.trim(tip) == commit
    {parent, 0} = git(["-C", bare, "log", "-1", "--format=%s", "workshop^"])
    assert String.trim(parent) == "autre"
    assert length(Regex.scan(~r/^#### note$/m, content)) == 1
    {forge_pad, 0} = git(["-C", bare, "show", "workshop:scratchpad.md"])
    assert length(Regex.scan(~r/^#### note$/m, forge_pad)) == 1
  end
end
