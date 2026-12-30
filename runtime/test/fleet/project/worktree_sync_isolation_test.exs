defmodule Fleet.Project.WorktreeSyncIsolationTest do
  @moduledoc """
  A face whose following is stuck holds back that face only. Measured on 2026-12-06: the workshop
  face of one project failed its following in ~150 s every tick, and the single server ran nothing
  else meanwhile — `fetch_issue_refs/3` for another project's arbitration exited on its 60 s, the
  other projects' faces waited behind it.

  The stuck following is a double of the face's sandbox (`:pod_repo_face_git_path`): for project
  A's workshop face, its first merge waits for the test's release (up to the merge's own 120 s
  deadline); every other gesture, and every other face, runs the real script. The environment
  key is the node's: this module is `async: false`.

  These tests use only the public functions, so they run as they are on the code before the
  change, where they fail: B's call waits behind A's merge, and every refresh cast is followed.
  """
  use ExUnit.Case, async: false

  alias Fleet.Project.WorktreeSync
  alias Fleet.Test.Await
  alias Fleet.TestEnv

  @moduletag :tmp_dir
  @moduletag :requires_git
  @moduletag :requires_bwrap
  @moduletag :requires_prlimit
  @moduletag timeout: 600_000

  # Past the calls' 60 s: the double holds A's merge longer than any call would wait.
  @held_ms 150_000
  # What an ordinary operation of another face is given here: a call's own budget.
  @ordinary_ms 60_000

  setup %{tmp_dir: tmp} do
    forge = Path.join(tmp, "forge")
    code = Path.join(tmp, "projects")
    docs = Path.join(tmp, "projects.doc")
    File.mkdir_p!(code)
    File.mkdir_p!(docs)

    a = project!(tmp, forge, code, docs, "proj-a")
    b = project!(tmp, forge, code, docs, "proj-b")

    marks = Path.join(tmp, "double")
    File.mkdir_p!(marks)

    double = %{
      blocked: Path.join(marks, "blocked"),
      release: Path.join(marks, "release"),
      follows: Path.join(marks, "follows")
    }

    # The double reads its paths from files beside it: a test's directory carries its name, quotes
    # included, which no path written into the script would survive.
    File.write!(Path.join(marks, "face"), a.doc)
    real = Application.fetch_env!(:lcars_fleet, :pod_repo_face_git_path)
    File.write!(Path.join(marks, "real"), real)
    script = Path.join(marks, "face_git_double.sh")

    File.write!(script, """
    #!/usr/bin/env bash
    # $1 is the face. Only project A's workshop face is doubled.
    here="$(dirname "$0")"
    if [ "$1" = "$(cat "$here/face")" ]; then
      for arg in "$@"; do
        # One following = one `merge-base --is-ancestor` against the forge's head.
        [ "$arg" = merge-base ] && echo x >> "$here/follows"
        # The first merge only: it is held until the test releases it.
        if [ "$arg" = --autostash ] && mkdir "$here/taken" 2>/dev/null; then
          : > "$here/blocked"
          i=0
          while [ ! -e "$here/release" ] && [ "$i" -lt #{div(@held_ms, 100)} ]; do
            sleep 0.1
            i=$((i + 1))
          done
        fi
      done
    fi
    exec "$(cat "$here/real")" "$@"
    """)

    File.chmod!(script, 0o755)
    TestEnv.put_env_restoring(:lcars_fleet, :pod_repo_face_git_path, script)
    on_exit(fn -> File.write(double.release, "") end)

    name = :"wt_iso_#{System.unique_integer([:positive])}"

    opts = [name: name, code_root: code, workshop_root: docs, forge_opts: [base_url: forge]]
    start_supervised!({WorktreeSync, opts})

    %{a: a, b: b, double: double, sync: name}
  end

  test "while A's face is stuck in its following, B's fetch_issue_refs and refresh go through",
       %{a: a, b: b, double: double, sync: sync} do
    hold_a!(a, double, sync)

    issue_branch!(b.seed, "lcars/issue-7-engineer")
    deposit!(b.seed, "ready-room/b.zip", "PK")

    fetched =
      try do
        WorktreeSync.fetch_issue_refs(sync, "fleet/proj-b", 7)
      catch
        :exit, reason ->
          flunk("B's fetch_issue_refs waited behind A's stuck face: #{inspect(reason)}")
      end

    assert {:ok, ["refs/lcars/pr/7/engineer"]} = fetched

    WorktreeSync.refresh(sync, "fleet/proj-b", "workshop")

    b_deposit = Path.join(b.doc, "ready-room/b.zip")

    assert Await.until(fn -> File.exists?(b_deposit) end, @ordinary_ms),
           "B's refresh did not bring its deposit down while A's face was stuck"

    # All of this happened while A was still held: nothing released it, its deposit is not there.
    refute File.exists?(double.release)
    refute File.exists?(Path.join(a.doc, "ready-room/a.zip"))

    release!(double)
  end

  test "K refreshes cast while one follows make at most one more following, not K",
       %{a: a, double: double, sync: sync} do
    hold_a!(a, double, sync)

    for _ <- 1..5, do: WorktreeSync.refresh(sync, "fleet/proj-a", "workshop")
    release!(double)

    # The call waits behind what A's face has queued: once it answers, those refreshes ran.
    assert :ok = WorktreeSync.sync_now(sync, "fleet/proj-a", "workshop")
    assert File.exists?(Path.join(a.doc, "ready-room/a.zip"))

    # The held one, then the one waiting when the others came: the forge read again, once.
    assert follows(double) == 2,
           "5 refreshes cast during a following made #{follows(double) - 1} more following(s)"
  end

  test "two operations on the same writer face run one after the other, never side by side",
       %{a: a, double: double, sync: sync} do
    hold_a!(a, double, sync)

    # Side by side, the merge would find the face held: {:error, {:face_held, _}} at once.
    merge = Task.async(fn -> WorktreeSync.sync_now(sync, "fleet/proj-a", "workshop") end)
    assert Task.yield(merge, 2_000) == nil, "an operation ran beside the one holding the face"

    release!(double)
    assert Task.await(merge, @ordinary_ms) == :ok
    assert File.exists?(Path.join(a.doc, "ready-room/a.zip"))
  end

  # A's workshop face is behind its forge, and its refresh is held in the merge by the double.
  defp hold_a!(a, double, sync) do
    deposit!(a.seed, "ready-room/a.zip", "PK")
    WorktreeSync.refresh(sync, "fleet/proj-a", "workshop")

    assert Await.until(fn -> File.exists?(double.blocked) end, @ordinary_ms),
           "A's refresh never reached its merge"
  end

  defp release!(double), do: File.write!(double.release, "")

  defp follows(double) do
    case File.read(double.follows) do
      {:ok, out} -> out |> String.split("\n", trim: true) |> length()
      {:error, :enoent} -> 0
    end
  end

  # A project as onboarded: its forge (main + workshop), its code face, its workshop face.
  defp project!(tmp, forge, code_root, workshop_root, name) do
    origin = Path.join(forge, "fleet/#{name}.git")
    seed = Path.join(tmp, "seed-#{name}")
    git!(["init", "--bare", "-q", "-b", "main", origin])
    git!(["clone", "-q", origin, seed])
    git_in!(seed, ["config", "user.email", "t@lcars"])
    git_in!(seed, ["config", "user.name", "t"])
    File.write!(Path.join(seed, "README.md"), "v0\n")
    git_in!(seed, ["add", "-A"])
    git_in!(seed, ["commit", "-qm", "init"])
    git_in!(seed, ["push", "-q", "origin", "main"])

    git_in!(seed, ["checkout", "-q", "--orphan", "workshop"])
    git_in!(seed, ["rm", "-rq", "--cached", "."])
    File.write!(Path.join(seed, "backlog.md"), "v0\n")
    git_in!(seed, ["add", "-A"])
    git_in!(seed, ["commit", "-qm", "init doc"])
    git_in!(seed, ["push", "-q", "origin", "workshop"])
    git_in!(seed, ["checkout", "-q", "main"])

    git!(["clone", "-q", origin, Path.join(code_root, name)])
    doc = Path.join(workshop_root, name)
    git!(["clone", "-q", "--branch", "workshop", origin, doc])

    %{seed: seed, doc: doc}
  end

  # What the deposit door does through the forge's content API: one commit on workshop, no PR.
  defp deposit!(seed, rel, content) do
    git_in!(seed, ["checkout", "-q", "workshop"])
    File.mkdir_p!(Path.dirname(Path.join(seed, rel)))
    File.write!(Path.join(seed, rel), content)
    git_in!(seed, ["add", "-A"])
    git_in!(seed, ["commit", "-qm", "depot(captain): " <> Path.basename(rel)])
    git_in!(seed, ["push", "-q", "origin", "workshop"])
    git_in!(seed, ["checkout", "-q", "main"])
  end

  defp issue_branch!(seed, branch) do
    git_in!(seed, ["checkout", "-q", "-b", branch])
    File.write!(Path.join(seed, "delivered.ex"), "def hello, do: :world\n")
    git_in!(seed, ["add", "-A"])
    git_in!(seed, ["commit", "-qm", "feat: the deliverable"])
    git_in!(seed, ["push", "-q", "origin", branch])
    git_in!(seed, ["checkout", "-q", "main"])
  end

  defp git!(args), do: {_, 0} = System.cmd("git", args, stderr_to_stdout: true)

  defp git_in!(dir, args),
    do: {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
end
