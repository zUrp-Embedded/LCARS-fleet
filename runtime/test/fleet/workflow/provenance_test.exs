defmodule Fleet.Workflow.ProvenanceTest do
  @moduledoc """
  Tests statement fields and local ops commits. Missing brief digest and debug
  visibility stay omitted. JSON decoding and type labels do not establish SLSA
  schema compliance; idempotency here repeats all attributes, not just the SHA.
  """
  use ExUnit.Case, async: true

  alias Fleet.Workflow.Provenance

  @moduletag :tmp_dir

  defp git_init(dir) do
    {_, 0} = System.cmd("git", ["init", "-q"], cd: dir)
    :ok
  end

  test "statement: full triplet (subject=livrable_sha, configSource.digest=brief_sha, input_sha)" do
    s =
      Provenance.statement(%{
        livrable_sha: "LSHA",
        brief_sha: "BSHA",
        brief_ref: "briefs/BSHA.md",
        input_sha: "ISHA",
        pod_id: "p1",
        role: "engineer",
        issue: 4
      })

    # Both declared anchors use gitCommit.
    assert [%{"digest" => %{"gitCommit" => "LSHA"}}] = s["subject"]
    assert get_in(s, ["predicate", "invocation", "configSource", "digest", "gitCommit"]) == "BSHA"
    assert get_in(s, ["predicate", "invocation", "configSource", "uri"]) == "briefs/BSHA.md"
    assert get_in(s, ["predicate", "buildConfig", "input_sha"]) == "ISHA"
    assert get_in(s, ["predicate", "buildConfig", "pod_id"]) == "p1"
    assert s["predicate"]["buildType"] == "lcars-fleet-pipeline"
  end

  test "DEGRADED statement: absent brief_sha → configSource WITHOUT digest (never an invented brief_sha)" do
    s =
      Provenance.statement(%{
        livrable_sha: "LSHA",
        input_sha: "ISHA",
        brief_ref: "briefs/unknown.md"
      })

    cs = get_in(s, ["predicate", "invocation", "configSource"])

    refute Map.has_key?(cs, "digest")
    assert cs["uri"] == "briefs/unknown.md"
    # Other supplied anchors survive the omitted brief digest.
    assert get_in(s, ["predicate", "buildConfig", "input_sha"]) == "ISHA"
  end

  test "statement: the DEBUG mode is stamped in invocation.environment (a builder property)" do
    # Record the caller's explicit debug flag as builder context.
    on = Provenance.statement(%{livrable_sha: "LSHA", debug_visibility: true})
    off = Provenance.statement(%{livrable_sha: "LSHA", debug_visibility: false})

    assert get_in(on, ["predicate", "invocation", "environment", "debug_visibility"]) == true
    # `false` is a CLAIM (the fleet was NOT in debug), so it is written, not dropped as falsy.
    assert get_in(off, ["predicate", "invocation", "environment", "debug_visibility"]) == false
  end

  test "statement: an UNSTATED debug mode is omitted, never certified clean" do
    # Missing debug information must not become an invented false claim.
    s = Provenance.statement(%{livrable_sha: "LSHA", input_sha: "ISHA"})

    refute Map.has_key?(s["predicate"]["invocation"], "environment")
    # ...and the rest of the invocation is untouched by the omission.
    assert Map.has_key?(s["predicate"]["invocation"], "configSource")
  end

  test "emit: issue number known → human-first name provenance/issue-<n>-<sha7>.json",
       %{tmp_dir: tmp} do
    git_init(tmp)
    attrs = %{livrable_sha: "abc123def456", issue: 3, input_sha: "ghi"}

    assert {:ok, %{ref: ref}} = Provenance.emit(tmp, attrs)
    assert ref == "provenance/issue-3-abc123d.json"
  end

  test "emit: writes provenance/<livrable_sha>.json (valid in-toto) + commits, idempotent",
       %{tmp_dir: tmp} do
    git_init(tmp)

    attrs = %{
      livrable_sha: "abc123",
      brief_sha: "def",
      input_sha: "ghi",
      subject_name: "report-engineer.md"
    }

    assert {:ok, %{ref: ref, path: path}} = Provenance.emit(tmp, attrs)
    assert ref == "provenance/abc123.json"

    decoded = path |> File.read!() |> Jason.decode!()
    assert decoded["_type"] == "https://in-toto.io/Statement/v0.1"

    assert [%{"name" => "report-engineer.md", "digest" => %{"gitCommit" => "abc123"}}] =
             decoded["subject"]

    assert {_, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: tmp)

    # The system composes the provenance: it authors it as it commits it.
    sys = Fleet.Credentials.ForgeIdentity.system_identity()
    {ids, 0} = System.cmd("git", ["log", "-1", "--format=%an <%ae>|%cn <%ce>"], cd: tmp)
    assert String.trim(ids) == "#{sys.name} <#{sys.email}>|#{sys.name} <#{sys.email}>"

    {n1, 0} = System.cmd("git", ["rev-list", "--count", "HEAD"], cd: tmp)
    assert {:ok, _} = Provenance.emit(tmp, attrs)
    {n2, 0} = System.cmd("git", ["rev-list", "--count", "HEAD"], cd: tmp)
    assert n1 == n2, "same livrable_sha → no-op, no 2nd commit (content-address)"
  end

  test "emit: work_dir missing → {:error, {:work_dir_missing, _}}", %{tmp_dir: tmp} do
    ghost = Path.join(tmp, "nope")
    assert {:error, {:work_dir_missing, ^ghost}} = Provenance.emit(ghost, %{livrable_sha: "x"})
  end

  describe "emit: the subject checked on the forge" do
    @describetag :requires_git
    @describetag :requires_prlimit

    # An ops face and, beside it, a forge whose branch `feat/1` points at a commit.
    setup %{tmp_dir: tmp} do
      ops = Path.join(tmp, "ops")
      File.mkdir_p!(ops)
      git_init(ops)
      forge = Path.join(tmp, "forge.git")
      {_, 0} = System.cmd("git", ["init", "-q", "--bare", forge])
      src = Path.join(tmp, "src")
      File.mkdir_p!(src)
      git_init(src)

      {_, 0} =
        System.cmd(
          "git",
          [
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t",
            "commit",
            "-q",
            "--allow-empty",
            "-m",
            "c"
          ],
          cd: src
        )

      {_, 0} = System.cmd("git", ["push", "-q", forge, "HEAD:refs/heads/feat/1"], cd: src)
      {sha, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: src)
      %{ops: ops, forge: forge, sha: String.trim(sha), tmp: tmp}
    end

    # Quarantines go to the configured test scratch root: they are this node's, and removed.
    defp checked(ctx, sha, branch, forge \\ nil) do
      Provenance.emit(ctx.ops, %{livrable_sha: sha},
        subject_forge: forge || ctx.forge,
        subject_branch: branch
      )
    end

    test "the head of the branch is attested", ctx do
      assert {:ok, %{ref: ref}} = checked(ctx, ctx.sha, "feat/1")
      assert File.exists?(Path.join(ctx.ops, ref))
    end

    test "another commit, or a branch the forge lacks, is refused and nothing is written", ctx do
      other = String.duplicate("a", 40)
      assert {:error, {:subject_unreachable, _, "feat/1"}} = checked(ctx, other, "feat/1")
      assert {:error, {:subject_unreachable, _, "feat/2"}} = checked(ctx, ctx.sha, "feat/2")
      refute File.exists?(Path.join(ctx.ops, "provenance"))
    end

    test "a forge that cannot be read leaves the subject unverifiable", ctx do
      absent = Path.join(ctx.tmp, "absent.git")

      assert {:error, {:subject_unverifiable, {:forge_ls_remote_failed, _, _}}} =
               checked(ctx, ctx.sha, "feat/1", absent)
    end

    test "a forge without a branch is a malformed request, never a skipped check", ctx do
      assert {:error, {:subject_unverifiable, {:bad_opt, _}}} = checked(ctx, ctx.sha, nil)
    end
  end

  test "BND-120 : livrable_sha with a separator/traversal → refused (never interpolated as a path segment)",
       %{tmp_dir: tmp} do
    # Reject these path fragments before writing; this is not full SHA validation.
    for hostile <- ["../../etc/passwd", "a/b", "..", "x/../y"] do
      assert {:error, {:invalid_livrable_sha, ^hostile}} =
               Provenance.emit(tmp, %{livrable_sha: hostile}),
             "livrable_sha #{inspect(hostile)} should have been refused (path-safety BND-120)"
    end
  end
end
