defmodule Fleet.PodRepo.FaceGitFollowTest do
  @moduledoc """
  The follow of a workshop face by the forge (`FaceGit.fetch_forge/4`) costs what is new, not the
  face's history: the engine's copy for the face outlives the follow. Measured on both sides of
  the engine: what the face's sandboxed upload-pack sends (a wrapper around the real one counts
  its bytes) and the objects that enter the engine's repositories under the follow's scratch
  root. A follow that copies the face whole says so in the log, once, with its cause.

  Not async: the upload-pack the engine runs is a configuration of the application, swapped here
  for a counting wrapper around the real one (it serves the same, other tests included).
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Fleet.PodRepo.{FaceGit, Fetch}

  @moduletag :tmp_dir
  @moduletag :requires_git
  @moduletag :requires_bwrap
  @moduletag :requires_prlimit

  # Incompressible: whoever copies the face's history copies at least this.
  @history_bytes 1_048_576

  setup %{tmp_dir: tmp} do
    tmp = canonical(tmp)
    forge = Path.join(tmp, "forge.git")
    git!(["init", "-q", "--bare", "-b", "workshop", forge])
    face = Path.join(tmp, "face")
    git!(["clone", "-q", forge, face])
    git!(["-C", face, "checkout", "-q", "-b", "workshop"])
    File.write!(Path.join(face, "archive.bin"), :crypto.strong_rand_bytes(@history_bytes))
    File.write!(Path.join(face, "a.md"), "a\n")
    git!(["-C", face, "add", "-A"])
    commit!(face, "history")
    git!(["-C", face, "push", "-q", "origin", "workshop"])

    sent = Path.join(tmp, "sent-by-the-face")
    File.write!(sent, "")
    real = Application.fetch_env!(:lcars_fleet, :pod_repo_upload_pack_path)
    counting = Path.join(tmp, "counting_upload_pack.sh")

    File.write!(counting, """
    #!/usr/bin/env bash
    set -o pipefail
    '#{real}' "$@" | tee -a '#{sent}'
    """)

    File.chmod!(counting, 0o755)
    Application.put_env(:lcars_fleet, :pod_repo_upload_pack_path, counting)
    on_exit(fn -> Application.put_env(:lcars_fleet, :pod_repo_upload_pack_path, real) end)

    %{tmp: tmp, forge: forge, face: face, sent: sent, root: Path.join(tmp, "scratch")}
  end

  test "a face the engine followed before costs the new commit of the forge, not its history",
       ctx do
    first = deposit!(ctx, "first.md")
    capture_log(fn -> assert {:ok, ^first} = follow(ctx) end)
    # The control: the first follow copies the history, and the measure sees it.
    assert File.stat!(ctx.sent).size > @history_bytes

    tip = deposit!(ctx, "second.md")
    File.write!(ctx.sent, "")
    before = engine_objects(ctx.root)

    log = capture_log(fn -> assert {:ok, ^tip} = follow(ctx) end)

    assert git_out(ctx.face, ["rev-parse", "refs/remotes/origin/workshop"]) == tip
    refute log =~ "FULL COPY"
    sent = File.stat!(ctx.sent).size

    assert sent < div(@history_bytes, 16),
           "the face's upload-pack sent #{sent} bytes: its history again, not what is new"

    # The commit, its tree and its one blob: nothing of the history.
    assert MapSet.size(MapSet.difference(engine_objects(ctx.root), before)) == 3
  end

  test "a first follow says it copies the face whole, once, with its cause", ctx do
    tip = deposit!(ctx, "first.md")
    # The face's HEAD names no commit: it cannot be read, and the forge sends the whole branch.
    git!(["-C", ctx.face, "symbolic-ref", "HEAD", "refs/heads/unborn"])

    log = capture_log(fn -> assert {:ok, ^tip} = follow(ctx) end)
    assert count(log, "FULL COPY") == 1
    assert log =~ "first follow of this face"
    assert log =~ "the face could not be read"
    assert log =~ "the forge sends the whole branch"

    tip = deposit!(ctx, "second.md")
    log = capture_log(fn -> assert {:ok, ^tip} = follow(ctx) end)
    assert git_out(ctx.face, ["rev-parse", "refs/remotes/origin/workshop"]) == tip
    refute log =~ "FULL COPY"
  end

  test "a face whose history was replaced still follows the forge, and says why", ctx do
    capture_log(fn -> assert {:ok, _} = follow(ctx) end)
    known = git_out(ctx.face, ["rev-parse", "HEAD"])

    # Recreated in place, from another history: the commit the engine read is gone from it.
    File.rm_rf!(ctx.face)
    git!(["init", "-q", "-b", "workshop", ctx.face])
    File.write!(Path.join(ctx.face, "other.md"), "another history\n")
    git!(["-C", ctx.face, "add", "-A"])
    commit!(ctx.face, "another history")

    tip = deposit!(ctx, "deposit.md")
    log = capture_log(fn -> assert {:ok, ^tip} = follow(ctx) end)

    assert git_out(ctx.face, ["rev-parse", "refs/remotes/origin/workshop"]) == tip
    assert count(log, "FULL COPY") == 1
    assert log =~ "the face no longer holds #{known}"
    assert log =~ "its history was replaced"
    # What the engine now holds of the face is the new face's HEAD.
    assert [copy] = Path.wildcard(Path.join([ctx.root, "lasting", "*.git"]))
    face_head = git_out(ctx.face, ["rev-parse", "HEAD"])
    assert git_out(copy, ["rev-parse", "refs/pod/head"]) == face_head
  end

  test "a copy that is no repository is made again, and said", ctx do
    capture_log(fn -> assert {:ok, _} = follow(ctx) end)
    assert [copy] = Path.wildcard(Path.join([ctx.root, "lasting", "*.git"]))
    File.rm_rf!(copy)
    File.mkdir_p!(Path.join(copy, "junk"))

    tip = deposit!(ctx, "deposit.md")
    log = capture_log(fn -> assert {:ok, ^tip} = follow(ctx) end)

    assert git_out(ctx.face, ["rev-parse", "refs/remotes/origin/workshop"]) == tip
    assert log =~ "FULL COPY"
    assert log =~ "its copy was unusable"
  end

  describe "the lasting copies of the engine" do
    test "keeps the copy between two gestures; a name that is no copy is refused", ctx do
      name = String.duplicate("a", 64)

      opened = fn _copy, opened -> opened end
      assert {:made, :absent} = Fetch.with_lasting_copy(ctx.root, name, opened)
      assert :kept = Fetch.with_lasting_copy(ctx.root, name, opened)

      assert {:error, {:copy_unavailable, {:invalid_name, "../x"}}} =
               Fetch.with_lasting_copy(ctx.root, "../x", fn _, _ -> :ran end)

      assert {:error, {:copy_unavailable, {:not_a_lasting_copy, _}}} =
               Fetch.renew_lasting_copy(ctx.tmp)
    end

    test "removes the copies no gesture opened for 30 days, never the one it opens", ctx do
      old = String.duplicate("b", 64)
      recent = String.duplicate("c", 64)
      for name <- [old, recent], do: Fetch.with_lasting_copy(ctx.root, name, fn _, _ -> :ok end)

      old_copy = Path.join([ctx.root, "lasting", old <> ".git"])
      long_ago = System.os_time(:second) - 31 * 24 * 3600
      File.touch!(Path.join(old_copy, "lcars-opened"), long_ago)

      assert :kept = Fetch.with_lasting_copy(ctx.root, recent, fn _, opened -> opened end)
      refute File.exists?(old_copy)
      assert File.dir?(Path.join([ctx.root, "lasting", recent <> ".git"]))
    end
  end

  defp follow(ctx),
    do: FaceGit.fetch_forge(ctx.face, ctx.forge, "workshop", scratch_root: ctx.root)

  # A deposit on the forge's branch, by another clone (the human through the deck).
  defp deposit!(ctx, file) do
    other = Path.join(ctx.tmp, "other-" <> file)
    git!(["clone", "-q", "-b", "workshop", ctx.forge, other])
    File.write!(Path.join(other, file), "#{file}\n")
    git!(["-C", other, "add", "-A"])
    commit!(other, file)
    git!(["-C", other, "push", "-q", "origin", "workshop"])
    git_out(other, ["rev-parse", "HEAD"])
  end

  # The objects held by the repositories of the engine under the scratch root, each once (a pack
  # completed on reception repeats a base the copy already had).
  defp engine_objects(root) do
    root
    |> Path.join("**/objects")
    |> Path.wildcard()
    |> Enum.flat_map(fn objects ->
      listing = ["cat-file", "--batch-all-objects", "--batch-check=%(objectname)"]
      {out, 0} = System.cmd("git", ["--git-dir", Path.dirname(objects) | listing], env: git_env())
      String.split(out, "\n", trim: true)
    end)
    |> MapSet.new()
  end

  defp count(log, text), do: length(String.split(log, text)) - 1

  defp canonical(path) do
    {out, 0} = System.cmd("readlink", ["-f", path])
    String.trim(out)
  end

  defp commit!(dir, msg),
    do: git!(["-C", dir, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", msg])

  defp git!(args), do: {_, 0} = System.cmd("git", args, stderr_to_stdout: true, env: git_env())

  defp git_out(dir, args),
    do: System.cmd("git", ["-C", dir | args], env: git_env()) |> elem(0) |> String.trim()

  defp git_env, do: [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
end
