defmodule Fleet.Workflow.DeliverableQuarantineTest do
  @moduledoc """
  A producer's delivery is judged and pushed from the engine's quarantine: Git never runs in the
  pod's repository, the commit judged is the commit pushed, what the forge already has (the
  identity cut) is read from the forge, never from refs the pod writes, and the push is never
  forced.
  """
  use ExUnit.Case, async: true

  alias Fleet.Workflow.Deliverable

  @moduletag :tmp_dir
  @moduletag :requires_git
  @moduletag :requires_bwrap
  @moduletag :requires_prlimit

  # The developer's own git configuration stays out of the fixtures.
  @git_env [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]

  defp git(args), do: System.cmd("git", args, stderr_to_stdout: true, env: @git_env)
  defp g(dir, args), do: git(["-C", dir] ++ args)

  defp commit(dir, file, email) do
    File.write!(Path.join(dir, file), "#{file} #{System.unique_integer([:positive])}\n")
    {_, 0} = g(dir, ["add", "."])

    {_, 0} =
      g(dir, ["-c", "user.email=#{email}", "-c", "user.name=n", "commit", "-q", "-m", file])

    {sha, 0} = g(dir, ["rev-parse", "HEAD"])
    String.trim(sha)
  end

  defp forge_ref(ctx, ref) do
    case g(ctx.forge, ["rev-parse", "--verify", "-q", ref]) do
      {sha, 0} -> String.trim(sha)
      _ -> nil
    end
  end

  # A forge (bare) at `base`, and a pod's clone of it.
  setup %{tmp_dir: tmp} do
    forge = Path.join(tmp, "forge.git")
    {_, 0} = git(["init", "-q", "--bare", "-b", "main", forge])
    seed = Path.join(tmp, "seed")
    {_, 0} = git(["init", "-q", "-b", "main", seed])
    base = commit(seed, "base.txt", "seed@x")
    {_, 0} = g(seed, ["push", "-q", forge, "main"])

    pod = Path.join(tmp, "pod")
    {_, 0} = git(["clone", "-q", forge, pod])

    %{
      tmp: tmp,
      forge: forge,
      seed: seed,
      pod: pod,
      base: base,
      scratch: Path.join(tmp, "scratch")
    }
  end

  defp opts(ctx, extra \\ %{}) do
    Map.merge(
      %{
        mode: :git_native,
        workspace: ctx.pod,
        base_sha: ctx.base,
        allowed_emails: ["engineer@lcars.local"],
        remote: ctx.forge,
        target_branch: "feat/1-engineer",
        delivery_opts: [scratch_root: ctx.scratch]
      },
      extra
    )
  end

  defp quarantines_left(ctx) do
    Path.wildcard(Path.join([ctx.scratch, "boot-*", "q-*"]))
  end

  test "the pod commit is judged and pushed from the quarantine, which is gone afterwards",
       ctx do
    head = commit(ctx.pod, "work.txt", "engineer@lcars.local")

    assert {:ok, %{commit_sha: ^head, pushed?: true, mode: :git_native}} =
             Deliverable.publish(opts(ctx))

    assert forge_ref(ctx, "refs/heads/feat/1-engineer") == head
    assert quarantines_left(ctx) == []
  end

  test "nothing configured in the pod repository runs: hooks, fsmonitor, hooksPath", ctx do
    marker = Path.join(ctx.tmp, "RAN")
    trap = Path.join(ctx.tmp, "trap.sh")
    File.write!(trap, "#!/bin/sh\ntouch '#{marker}'\n")
    File.chmod!(trap, 0o755)

    for hook <- ~w(reference-transaction post-checkout pre-push pre-receive) do
      File.cp!(trap, Path.join([ctx.pod, ".git", "hooks", hook]))
    end

    {_, 0} = g(ctx.pod, ["config", "core.fsmonitor", trap])
    head = commit(ctx.pod, "work.txt", "engineer@lcars.local")
    File.rm(marker)
    {_, 0} = g(ctx.pod, ["config", "core.hooksPath", Path.join(ctx.pod, ".git/hooks")])

    assert {:ok, %{commit_sha: ^head, pushed?: true}} = Deliverable.publish(opts(ctx))
    refute File.exists?(marker)
  end

  test "the commit judged for its outputs is the commit pushed, or nothing is pushed", ctx do
    judged = commit(ctx.pod, "work.txt", "engineer@lcars.local")
    # The pod moves on after its outputs were judged on `judged`.
    moved = commit(ctx.pod, "late.txt", "engineer@lcars.local")

    assert {:error, {:head_moved, ^judged, ^moved}} =
             Deliverable.publish(opts(ctx, %{expected_head: judged}))

    assert forge_ref(ctx, "refs/heads/feat/1-engineer") == nil
    assert quarantines_left(ctx) == []

    assert {:ok, %{commit_sha: ^moved, pushed?: true}} =
             Deliverable.publish(opts(ctx, %{expected_head: moved}))
  end

  test "a remote-tracking ref the pod writes exempts nothing from the identity check", ctx do
    forged = commit(ctx.pod, "fraud.txt", "architect@lcars.local")
    # The pod claims the forge already has its commit.
    {_, 0} = g(ctx.pod, ["update-ref", "refs/remotes/origin/main", forged])
    {_, 0} = g(ctx.pod, ["update-ref", "refs/remotes/origin/feat/1-engineer", forged])

    assert {:error, {:bad_identity, ["architect@lcars.local"], _}} =
             Deliverable.publish(opts(ctx))

    assert forge_ref(ctx, "refs/heads/feat/1-engineer") == nil
    assert quarantines_left(ctx) == []
  end

  test "refs the pod plants under forge names exempt nothing from the identity check", ctx do
    forged = commit(ctx.pod, "fraud.txt", "architect@lcars.local")
    {_, 0} = g(ctx.pod, ["update-ref", "refs/forge/main", forged])
    {_, 0} = g(ctx.pod, ["update-ref", "refs/forge/feat/1-engineer", forged])
    {_, 0} = g(ctx.pod, ["tag", "planted", forged])

    assert {:error, {:bad_identity, ["architect@lcars.local"], _}} =
             Deliverable.publish(opts(ctx))

    assert forge_ref(ctx, "refs/heads/feat/1-engineer") == nil
  end

  test "what the forge already has is not judged as work of the producer", ctx do
    # A commit by someone else lands on the forge; the pod builds on it.
    other = commit(ctx.seed, "note.txt", "system@lcars.local")
    {_, 0} = g(ctx.seed, ["push", "-q", ctx.forge, "main"])
    {_, 0} = g(ctx.pod, ["pull", "-q", "--ff-only", "origin", "main"])
    head = commit(ctx.pod, "work.txt", "engineer@lcars.local")

    assert {:ok, %{commit_sha: ^head}} = Deliverable.publish(opts(ctx))
    assert forge_ref(ctx, "refs/heads/feat/1-engineer") == head
    # The range judged did hold the other author's commit.
    {parent, 0} = g(ctx.forge, ["rev-parse", "#{head}^"])
    assert String.trim(parent) == other
  end

  test "a rewritten delivery is refused, never forced, whatever the pod says the forge had",
       ctx do
    first = commit(ctx.pod, "work.txt", "engineer@lcars.local")
    assert {:ok, %{commit_sha: ^first}} = Deliverable.publish(opts(ctx))

    {_, 0} = g(ctx.pod, ["reset", "-q", "--hard", ctx.base])
    commit(ctx.pod, "other.txt", "engineer@lcars.local")
    # From a working tree, a remote-tracking ref is the lease basis of a forced retry; the pod
    # writes this one.
    {_, 0} = g(ctx.pod, ["update-ref", "refs/remotes/origin/feat/1-engineer", first])

    assert {:error, {:git_push_non_fast_forward, "refs/heads/feat/1-engineer", _}} =
             Deliverable.publish(opts(ctx))

    assert forge_ref(ctx, "refs/heads/feat/1-engineer") == first
  end

  test "the commit judged is the commit pushed, whatever the pod does after the fetch", ctx do
    head = commit(ctx.pod, "work.txt", "engineer@lcars.local")

    # The upload-pack does its job, then the pod moves its branch to a commit the gate refuses.
    wrapper = Path.join(ctx.tmp, "moving_upload_pack.sh")
    real = Application.fetch_env!(:lcars_fleet, :pod_repo_upload_pack_path)

    File.write!(wrapper, """
    #!/bin/sh
    "#{real}" "$@"
    rc=$?
    git -C "#{ctx.pod}" -c user.email=architect@lcars.local -c user.name=x \
      commit -q --allow-empty -m moved >/dev/null 2>&1
    exit $rc
    """)

    File.chmod!(wrapper, 0o755)

    assert {:ok, %{commit_sha: ^head, pushed?: true}} =
             Deliverable.publish(
               opts(ctx, %{delivery_opts: [scratch_root: ctx.scratch, wrapper: wrapper]})
             )

    {moved, 0} = g(ctx.pod, ["rev-parse", "HEAD"])
    assert String.trim(moved) != head
    assert forge_ref(ctx, "refs/heads/feat/1-engineer") == head
  end

  test "no commit on top of the base: nothing to deliver", ctx do
    assert {:error, :no_deliverable_commit} = Deliverable.publish(opts(ctx))
    assert quarantines_left(ctx) == []
  end

  test "the provenance of the commit is pushed with it", ctx do
    head = commit(ctx.pod, "work.txt", "engineer@lcars.local")

    assert {:ok, %{commit_sha: ^head}} =
             Deliverable.publish(opts(ctx, %{provenance: %{role: "engineer", issue: 1}}))

    {json, 0} = g(ctx.forge, ["cat-file", "-p", "refs/lcars/provenance/#{head}"])
    assert json =~ head
  end

  test "a provenance ref the forge lacks is created with the statement of this publication",
       ctx do
    head = commit(ctx.pod, "work.txt", "engineer@lcars.local")
    attrs = %{role: "engineer", issue: 1, pod_id: "pod-a", brief_sha: ctx.base}
    assert forge_ref(ctx, "refs/lcars/provenance/#{head}") == nil

    assert {:ok, %{commit_sha: ^head, pushed?: true}} =
             Deliverable.publish(opts(ctx, %{provenance: attrs}))

    {:ok, expected} =
      Fleet.Workflow.Provenance.statement_json(Map.put(attrs, :livrable_sha, head))

    assert provenance_bytes(ctx, head) == expected
    assert forge_ref(ctx, "refs/heads/feat/1-engineer") == head
  end

  test "a resumed publication of a commit keeps the provenance the forge already has, unforced",
       ctx do
    head = commit(ctx.pod, "work.txt", "engineer@lcars.local")
    first = %{role: "engineer", issue: 1, pod_id: "pod-a", brief_sha: ctx.base}
    assert {:ok, %{commit_sha: ^head}} = Deliverable.publish(opts(ctx, %{provenance: first}))
    a = provenance_bytes(ctx, head)
    a_oid = forge_ref(ctx, "refs/lcars/provenance/#{head}")

    # Another pod resumes the publication of the same head: its statement differs.
    resumed = %{first | pod_id: "pod-b"}
    {:ok, b} = Fleet.Workflow.Provenance.statement_json(Map.put(resumed, :livrable_sha, head))
    assert b != a

    assert {:ok, %{commit_sha: ^head, pushed?: true}} =
             Deliverable.publish(opts(ctx, %{provenance: resumed}))

    assert forge_ref(ctx, "refs/lcars/provenance/#{head}") == a_oid
    assert provenance_bytes(ctx, head) == a
    assert forge_ref(ctx, "refs/heads/feat/1-engineer") == head
  end

  test "a resumed publication the target branch no longer extends is refused on the branch",
       ctx do
    head = commit(ctx.pod, "work.txt", "engineer@lcars.local")
    attrs = %{role: "engineer", issue: 1, pod_id: "pod-a"}
    assert {:ok, %{commit_sha: ^head}} = Deliverable.publish(opts(ctx, %{provenance: attrs}))
    a = provenance_bytes(ctx, head)

    # The forge's branch is moved to a commit that does not hold the delivery.
    elsewhere = commit(ctx.seed, "elsewhere.txt", "system@lcars.local")
    {_, 0} = g(ctx.seed, ["push", "-q", "-f", ctx.forge, "main:refs/heads/feat/1-engineer"])

    assert {:error, {:git_push_non_fast_forward, "refs/heads/feat/1-engineer", _}} =
             Deliverable.publish(opts(ctx, %{provenance: %{attrs | pod_id: "pod-b"}}))

    assert forge_ref(ctx, "refs/heads/feat/1-engineer") == elsewhere
    assert provenance_bytes(ctx, head) == a
  end

  defp provenance_bytes(ctx, sha) do
    {bytes, 0} = g(ctx.forge, ["cat-file", "blob", "refs/lcars/provenance/#{sha}"])
    bytes
  end

  test "a pod repository the sandbox refuses is a named fetch refusal", ctx do
    File.rm_rf!(Path.join(ctx.pod, ".git"))
    File.write!(Path.join(ctx.pod, ".git"), "gitdir: #{ctx.forge}\n")

    assert {:error, {:pod_fetch, {cause, _}}} = Deliverable.publish(opts(ctx))
    assert cause in [:source_not_a_repository, :source_refused]
    assert quarantines_left(ctx) == []
  end

  test "a quarantine left by an earlier node boot is swept by the next delivery", ctx do
    commit(ctx.pod, "work.txt", "engineer@lcars.local")
    stale = Path.join([ctx.scratch, "boot-0000000000000000", "q-x.git"])
    File.mkdir_p!(stale)

    assert {:ok, _} = Deliverable.publish(opts(ctx))
    refute File.exists?(Path.dirname(stale))
  end
end
