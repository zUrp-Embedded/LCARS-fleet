defmodule Fleet.ProjectBootstrap.CloneResumeTest do
  @moduledoc """
  A resumption of a pull request (rework, conflict rework, conflict exception) starts from the
  head the PR's branch has ON THE FORGE, reused pod or fresh one — what the judges saw, and what
  the next push must extend.

  The scar (#315, PR #335): the producer pushed H1; the system's conflict pass merged the base
  into the branch on the forge (H2, a descendant of H1); the base moved again and the producer was
  resumed on its REUSED pod, whose refresh moved `refs/lcars/base` only. Its workspace stayed at
  H1, its merge of the base went on H1, and the push was refused as a non-fast-forward of H2.

  Real Git fixtures: the forge is a local repository, the PR branch is `lcars/issue-1-engineer`,
  the base `main`. The forge keeps `main` checked out, so a push to the PR branch is accepted when
  — and only when — it fast-forwards it: the push that closes each case is the oracle.
  """
  use ExUnit.Case, async: true

  alias Fleet.ProjectBootstrap.Phase.Clone

  @moduletag :tmp_dir

  @pr "lcars/issue-1-engineer"
  @who ["-c", "user.email=t@lcars.local", "-c", "user.name=t"]

  defp git(args, dir), do: System.cmd("git", ["-C", dir] ++ args, stderr_to_stdout: true)

  defp sha(rev, dir) do
    {out, 0} = git(["rev-parse", rev], dir)
    String.trim(out)
  end

  defp commit(dir, file, content) do
    File.write!(Path.join(dir, file), content)
    {_, 0} = git(["add", "-A"], dir)
    {_, 0} = git(@who ++ ["commit", "-qm", file], dir)
    sha("HEAD", dir)
  end

  defp ancestor?(a, b, dir), do: match?({_, 0}, git(["merge-base", "--is-ancestor", a, b], dir))

  defp cap(project) do
    %Fleet.CapProfile{
      kind: "CapabilityProfile",
      spec: %{"project" => project},
      metadata: %{"name" => "engineer"}
    }
  end

  # The PR's project as the dispatcher resolves it for a resumption: the PR's branch, its head on
  # the forge (`ProjectResolver` reads it there), the PR's target base stamped beside it.
  defp pr_project(src, head) do
    %{
      "repo" => "fleet/resume-demo",
      "repo_path" => src,
      "base_branch" => @pr,
      "base_sha" => head,
      "gate_base_sha" => head,
      "pr_base_branch" => "main"
    }
  end

  # The forge: `main` at C0, the PR branch with the producer's H1 on top of it.
  defp forge(tmp) do
    src = Path.join(tmp, "src")
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", src], stderr_to_stdout: true)
    _c0 = commit(src, "src.txt", "the base\n")
    {_, 0} = git(["checkout", "-q", "-b", @pr], src)
    h1 = commit(src, "work.txt", "the producer's delivery\n")
    {_, 0} = git(["checkout", "-q", "main"], src)
    {src, h1}
  end

  # The base moves, then the system merges it into the PR branch on the forge (`ConflictApply`'s
  # level 0, under its own identity): H2, a descendant of H1.
  defp system_merge(src) do
    _m = commit(src, "base-moved.txt", "the base moved\n")
    {_, 0} = git(["checkout", "-q", @pr], src)
    {_, 0} = git(@who ++ ["merge", "-q", "--no-ff", "-m", "system merge", "main"], src)
    h2 = sha("HEAD", src)
    {_, 0} = git(["checkout", "-q", "main"], src)
    h2
  end

  # The producer's pod, spawned on the PR at H1 (its first resumption, or its delivery's pod).
  defp pod_at(tmp, src, h1) do
    pod_dir = Path.join(tmp, "pod")
    {:ok, ws, "feature/work"} = Clone.clone_or_skip(pod_dir, cap(pr_project(src, h1)), [])
    assert sha("HEAD", ws) == h1
    ws
  end

  # The gesture compares the pod's HEAD only when the engine can fetch it, and a path the engine
  # refuses (an apostrophe, say: test directories are named after their test) silently skips the
  # comparison. Each case proves the comparison ran.
  defp resume(ws, project) do
    {result, log} =
      ExUnit.CaptureLog.with_log(fn ->
        Clone.refresh_work_base(ws, project, cap_profile: cap(project))
      end)

    refute log =~ "could not be fetched", log
    result
  end

  # The producer's next commit, pushed as the delivery would be: never forced.
  defp push(ws, src), do: git(["push", "-q", src, "HEAD:refs/heads/#{@pr}"], ws)

  describe "a REUSED pod resumed after the forge moved its PR branch" do
    test "the workspace starts from the forge head H2, and the next push fast-forwards it", %{
      tmp_dir: tmp
    } do
      {src, h1} = forge(tmp)
      ws = pod_at(tmp, src, h1)
      h2 = system_merge(src)
      main_tip = sha("main", src)

      assert {:ok, {:reseeded, :behind, ^h1}} = resume(ws, pr_project(src, h2))

      assert sha("HEAD", ws) == h2
      assert sha("refs/lcars/base", ws) == main_tip
      assert File.exists?(Path.join(ws, "base-moved.txt"))

      mine = commit(ws, "resolution.txt", "the producer's resolution\n")
      assert {_, 0} = push(ws, src)
      assert sha(@pr, src) == mine
      assert ancestor?(h2, mine, src)
    end

    test "commits the forge never had are not pushed over its head: the workspace restarts there",
         %{tmp_dir: tmp} do
      {src, h1} = forge(tmp)
      ws = pod_at(tmp, src, h1)
      # The pod committed on H1 and never delivered it; meanwhile the forge's branch went to H2.
      local = commit(ws, "unpushed.txt", "never delivered\n")
      h2 = system_merge(src)

      assert {:ok, {:reseeded, :diverged, ^local}} = resume(ws, pr_project(src, h2))

      # The forge's head is untouched; the workspace is on it, without the unpushed commit.
      assert sha(@pr, src) == h2
      assert sha("HEAD", ws) == h2
      refute File.exists?(Path.join(ws, "unpushed.txt"))

      mine = commit(ws, "resolution.txt", "again, from the forge's head\n")
      assert {_, 0} = push(ws, src)
      assert ancestor?(h2, mine, src)
    end
  end

  describe "a REUSED pod resumed while the forge head is still what it pushed" do
    test "the workspace stays as it is; only refs/lcars/base moves", %{tmp_dir: tmp} do
      {src, h1} = forge(tmp)
      ws = pod_at(tmp, src, h1)
      File.write!(Path.join(ws, "wip.txt"), "the pod's own, untouched")
      main_tip = commit(src, "base-moved.txt", "the base moved\n")

      assert {:ok, :refreshed} = resume(ws, pr_project(src, h1))

      assert sha("HEAD", ws) == h1
      assert sha("refs/lcars/base", ws) == main_tip
      assert File.read!(Path.join(ws, "wip.txt")) == "the pod's own, untouched"
    end

    test "commits of the pod on top of the forge head stay", %{tmp_dir: tmp} do
      {src, h1} = forge(tmp)
      ws = pod_at(tmp, src, h1)
      local = commit(ws, "ahead.txt", "on top of H1\n")

      assert {:ok, :refreshed} = resume(ws, pr_project(src, h1))

      assert sha("HEAD", ws) == local
      assert {_, 0} = push(ws, src)
      assert sha(@pr, src) == local
    end

    test "a head the forge does not have refuses, the workspace as it was", %{tmp_dir: tmp} do
      {src, h1} = forge(tmp)
      ws = pod_at(tmp, src, h1)
      File.write!(Path.join(ws, "wip.txt"), "kept")
      ghost = String.duplicate("ab", 20)

      assert {:error, {:head_missing, ^ghost}} = resume(ws, pr_project(src, ghost))
      assert sha("HEAD", ws) == h1
      assert File.read!(Path.join(ws, "wip.txt")) == "kept"
    end
  end

  describe "a FRESH pod resumed after the forge moved its PR branch" do
    test "its workspace is seeded at the forge head H2", %{tmp_dir: tmp} do
      {src, _h1} = forge(tmp)
      h2 = system_merge(src)
      pod_dir = Path.join(tmp, "fresh-pod")

      assert {:ok, ws, "feature/work"} =
               Clone.clone_or_skip(pod_dir, cap(pr_project(src, h2)), [])

      assert sha("HEAD", ws) == h2
      assert sha("refs/lcars/base", ws) == sha("main", src)

      mine = commit(ws, "resolution.txt", "from a fresh pod\n")
      assert {_, 0} = push(ws, src)
      assert ancestor?(h2, mine, src)
    end
  end
end
