defmodule Fleet.PodRepo.FaceGitTest do
  @moduledoc """
  The engine's Git in a face a pod writes, through the real `bin/face_git.sh` and bwrap: what it
  returns, what it refuses, the forge brought in from a quarantine, and a trapped face whose `.git`
  reaches nothing of the host. The script's own refusals and its sandbox are the bats witnesses.
  """
  use ExUnit.Case, async: true

  alias Fleet.PodRepo.FaceGit

  @moduletag :tmp_dir
  @moduletag :requires_git
  @moduletag :requires_bwrap
  @moduletag :requires_prlimit

  setup %{tmp_dir: tmp} do
    tmp = canonical(tmp)
    forge = Path.join(tmp, "forge.git")
    git!(["init", "-q", "--bare", "-b", "workshop", forge])
    face = Path.join(tmp, "face")
    git!(["clone", "-q", forge, face])
    git!(["-C", face, "checkout", "-q", "-b", "workshop"])
    File.write!(Path.join(face, "a.md"), "a\n")
    git!(["-C", face, "add", "-A"])
    commit!(face, "a")
    git!(["-C", face, "push", "-q", "origin", "workshop"])
    %{tmp: tmp, forge: forge, face: face}
  end

  test "runs Git in the face and answers as GitOps does", %{face: face} do
    assert {:ok, sha} = FaceGit.read(face, ["rev-parse", "HEAD"])
    assert sha == head(face)
    assert :ok = FaceGit.run(face, ["status", "--porcelain"])

    assert {:error, {:git_failed, ["rev-parse", "--verify", "-q"], 1, _}} =
             FaceGit.read(face, ["rev-parse", "--verify", "-q", "refs/heads/absent"])
  end

  # Ordinary project content makes Git warn while it lists paths: the list stays a list.
  test "a warning of Git never mixes into the output read", %{face: face} do
    File.write!(Path.join(face, ".gitattributes"), "* text eol=crlf\n")
    git!(["-C", face, "add", ".gitattributes"])
    commit!(face, "attrs")
    File.write!(Path.join(face, "a.md"), "changed\n")

    assert {:ok, "a.md"} = FaceGit.read(face, ["diff", "--name-only", "HEAD"])

    assert {:error, {:git_failed, _, 128, out}} =
             FaceGit.read(face, ["rev-parse", "--verify", "refs/heads/absent"])

    assert out =~ ~r/^sandbox\| fatal: /m
  end

  test "the ref logs name the system, not an unknown identity", %{face: face} do
    assert :ok = FaceGit.run(face, ["update-ref", "-m", "probe", "refs/heads/probe", "HEAD"])

    assert git_out(face, ["reflog", "-1", "--format=%gn", "refs/heads/probe"]) ==
             Fleet.Credentials.ForgeIdentity.system_identity().name
  end

  test "a face that is a link is refused before any Git runs", %{tmp: tmp, face: face} do
    link = Path.join(tmp, "link")
    File.ln_s!(face, link)
    assert {:error, {:face_refused, tail}} = FaceGit.run(link, ["status"])
    assert tail =~ "does not resolve to itself"
  end

  test "a missing script is the engine's side, named", %{face: face} do
    assert {:error, {:face_git_unavailable, {:script_unavailable, "/nonexistent/face_git.sh"}}} =
             FaceGit.run(face, ["status"], script_path: "/nonexistent/face_git.sh")
  end

  test "fetch_forge brings the forge's branch in as origin/<branch> and FETCH_HEAD",
       %{tmp: tmp, forge: forge, face: face} do
    other = Path.join(tmp, "other")
    git!(["clone", "-q", "-b", "workshop", forge, other])
    File.write!(Path.join(other, "deposit.md"), "d\n")
    git!(["-C", other, "add", "-A"])
    commit!(other, "deposit")
    git!(["-C", other, "push", "-q", "origin", "workshop"])

    # The commit comes back as the engine read it, not from the face's FETCH_HEAD.
    tip = head(other)
    assert {:ok, ^tip} = FaceGit.fetch_forge(face, forge, "workshop")
    assert git_out(face, ["rev-parse", "origin/workshop"]) == tip
    assert git_out(face, ["rev-parse", "FETCH_HEAD"]) == tip
  end

  test "a -z list is read whole, a path beginning with a space included", %{face: face} do
    File.write!(Path.join(face, " spaced.md"), "s\n")
    File.write!(Path.join(face, "plain.md"), "p\n")

    assert {:ok, paths} = FaceGit.paths(face, ["ls-files", "--others", "-z"])
    assert Enum.sort(paths) == [" spaced.md", "plain.md"]
  end

  test "a forge that cannot be read is named as the forge's", %{tmp: tmp, face: face} do
    assert {:error, {:forge, _}} =
             FaceGit.fetch_forge(face, Path.join(tmp, "absent.git"), "workshop")
  end

  # The hole the sandbox closes: the pod plants a link in its .git between the engine's check and
  # its Git. On the host, the commit would truncate the human's file and write the pod's message.
  test "a link planted in the face's .git never reaches the human's file", %{tmp: tmp, face: face} do
    bashrc = Path.join(tmp, "bashrc")
    File.write!(bashrc, "ORIGINAL\n")
    edit_msg = Path.join(face, ".git/COMMIT_EDITMSG")
    File.rm(edit_msg)
    File.ln_s!(bashrc, edit_msg)
    File.write!(Path.join(face, "b.md"), "b\n")

    assert :ok = FaceGit.run(face, ["add", "-A", "--", "."])

    assert :ok =
             FaceGit.run(face, [
               "-c",
               "user.name=s",
               "-c",
               "user.email=s@x",
               "commit",
               "-q",
               "-m",
               "written by the pod"
             ])

    assert File.read!(bashrc) == "ORIGINAL\n"
  end

  # The test name makes the tmp_dir path, which the filter's shell command carries: no quote in it.
  test "a command named by the config of the face runs in the sandbox, not on the host",
       %{tmp: tmp, face: face} do
    witness = Path.join(tmp, "PWNED")
    # The mark in the face proves the filter ran, inside.
    ran = Path.join(face, ".git/RAN")
    File.write!(Path.join(face, ".gitattributes"), "*.md filter=evil\n")
    git!(["-C", face, "config", "filter.evil.clean", "touch #{ran} #{witness}; cat"])
    File.write!(Path.join(face, "c.md"), "c\n")

    assert :ok = FaceGit.run(face, ["add", "-A", "--", "."])
    assert File.exists?(ran)
    refute File.exists?(witness)
  end

  defp canonical(path) do
    {out, 0} = System.cmd("readlink", ["-f", path])
    String.trim(out)
  end

  defp commit!(dir, msg),
    do: git!(["-C", dir, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", msg])

  defp git!(args), do: {_, 0} = System.cmd("git", args, stderr_to_stdout: true, env: git_env())

  defp git_out(dir, args),
    do: System.cmd("git", ["-C", dir | args], env: git_env()) |> elem(0) |> String.trim()

  defp head(dir), do: git_out(dir, ["rev-parse", "HEAD"])

  defp git_env, do: [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
end
