defmodule Fleet.Spawner.Pod.LaunchSpecRoleHooksTest do
  @moduledoc """
  The role's commit hook handed to a bwrap pod that writes a workshop face
  (`LaunchSpec.maybe_put_role_hooks/5`).

  WHAT THESE WITNESSES CLOSE. The architect commits in its workshop face, a repository the engine
  never writes: no clone hook there, and its commits left without the role's trailer once the
  publication stopped committing in its place. The hook now lives among the engine's files and
  reaches the pod through a read-only global config whose `includeIf` names it in the face ONLY
  (the launcher's side is in `bwrap_launch.bats`). What is measured here: where it is written and
  how, that a commit in the face through the pod's own mount carries the trailer the delivery gate
  demands to the character, that any other repository keeps its own hook, and that pods without a
  face, host pods and bad inputs get nothing.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Fleet.Credentials.ForgeIdentity
  alias Fleet.Spawner.Pod.LaunchSpec

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    scratch = Path.join(tmp, "scratch")
    workshop = Path.join(tmp, "workshop")
    face = Path.join(workshop, "demo")
    File.mkdir_p!(face)
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pod_repo_scratch_root, scratch)
    %{scratch: scratch, workshop: workshop, face: face}
  end

  defp profile(containment),
    do: %Fleet.CapProfile{
      kind: "CapabilityProfile",
      metadata: %{"name" => "architect", "containment" => containment},
      spec: %{}
    }

  # The architect's mounts (`Fleet.Project.Architect`): code and ops read-only, its face read-write.
  defp opts(ctx, rw \\ nil) do
    [
      workshop_root: ctx.workshop,
      mounts: [
        %{"mode" => "ro", "path" => Path.join(ctx.tmp_dir, "code/demo")},
        %{"mode" => "rw", "path" => rw || ctx.face}
      ]
    ]
  end

  defp put(ctx), do: put(profile("bwrap"), opts(ctx), "architect-demo")

  defp put(cap, opts, pod_id, role \\ "architect"),
    do: LaunchSpec.maybe_put_role_hooks(%{}, cap, opts, pod_id, role)

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  test "a pod writing a workshop face gets the engine's directory: hook and configs", ctx do
    env = put(ctx)

    dir = Path.join([ctx.scratch, "hooks", "architect-demo"])
    assert env == %{"LCARS_POD_HOOKS_DIR" => dir}

    hook = Path.join(dir, "prepare-commit-msg")
    assert File.read!(hook) == ForgeIdentity.trailer_hook("architect")
    assert mode(hook) == 0o755
    assert File.read!(Path.join(dir, "face.gitconfig")) == "[core]\n\thooksPath = /lcars/hooks\n"

    assert File.read!(Path.join(dir, "global.gitconfig")) ==
             "[includeIf \"gitdir:#{ctx.face}/\"]\n\tpath = /lcars/hooks/face.gitconfig\n"

    # among the engine's files, private to it; no pod sees them but through its own read-only
    # mount (a pod runs under the engine's uid: the mount is the fence, not the mode)
    assert mode(Path.join(ctx.scratch, "hooks")) == 0o700
    # replaced whole: no temporary is left beside them
    assert Enum.sort(File.ls!(dir)) ==
             ["face.gitconfig", "global.gitconfig", "prepare-commit-msg"]
  end

  test "the face is named as the pod sees it: normalised, at its destination", ctx do
    trailing = [
      workshop_root: ctx.workshop,
      mounts: [%{"mode" => "rw", "path" => ctx.face <> "/"}]
    ]

    %{"LCARS_POD_HOOKS_DIR" => dir} = put(profile("bwrap"), trailing, "architect-demo")
    global = File.read!(Path.join(dir, "global.gitconfig"))
    assert global =~ "gitdir:#{ctx.face}/\"]"
    refute global =~ "//"

    elsewhere = Path.join(ctx.tmp_dir, "in-pod/demo")

    moved = [
      workshop_root: ctx.workshop,
      mounts: [%{"mode" => "rw", "path" => ctx.face, "dst" => elsewhere}]
    ]

    %{"LCARS_POD_HOOKS_DIR" => dir} = put(profile("bwrap"), moved, "architect-demo")
    assert File.read!(Path.join(dir, "global.gitconfig")) =~ "gitdir:#{elsewhere}/\"]"
  end

  test "a face the cap-profile mounts read-write gets the hook as well", ctx do
    base = profile("bwrap")
    mounts = [%{"mode" => "rw", "path" => ctx.face}]
    cap = %{base | metadata: Map.put(base.metadata, "mounts", mounts)}

    assert %{"LCARS_POD_HOOKS_DIR" => _} =
             put(cap, [workshop_root: ctx.workshop], "architect-demo")
  end

  test "its files are replaced at each launch", ctx do
    hook = Path.join([ctx.scratch, "hooks", "architect-demo", "prepare-commit-msg"])
    _ = put(ctx)
    File.write!(hook, "#!/bin/sh\nexit 0\n")

    _ = put(ctx)
    assert File.read!(hook) == ForgeIdentity.trailer_hook("architect")
  end

  test "a pod writing no workshop face gets nothing: its clone has its own hook", ctx do
    producer = [
      workshop_root: ctx.workshop,
      mounts: [%{"mode" => "ro", "path" => ctx.face}, %{"mode" => "rw", "path" => ctx.tmp_dir}]
    ]

    assert put(profile("bwrap"), producer, "engineer-1") == %{}
    # the workshop root itself is not a face
    assert put(profile("bwrap"), opts(ctx, ctx.workshop), "architect-demo") == %{}
    refute File.exists?(ctx.scratch)
  end

  test "a host pod gets nothing: the launcher of the host mounts no hook", ctx do
    assert put(profile("none"), opts(ctx), "admiral") == %{}
    refute File.exists?(ctx.scratch)
  end

  test "a pod id, a face path or a role that cannot be written safely is said, and the pod goes on",
       ctx do
    cases = [
      {"..", ctx.face, "architect"},
      {"a/../../x", ctx.face, "architect"},
      {"architect-demo", Path.join(ctx.workshop, "de*mo"), "architect"},
      {"architect-demo", Path.join(ctx.workshop, ~S(de"mo)), "architect"},
      {"architect-demo", ctx.face, "\n"}
    ]

    for {pod_id, face, role} <- cases do
      log =
        capture_log(fn ->
          assert put(profile("bwrap"), opts(ctx, face), pod_id, role) == %{}
        end)

      assert log =~ "role hooks NOT prepared"
    end

    # refused before any directory is made: nothing written anywhere
    refute File.exists?(ctx.scratch)
  end

  # The hook as the pod runs it: the engine's directory mounted read-only at /lcars/hooks, its
  # config as the global one. In the face, the trailer the delivery gate demands; in any other
  # repository, that repository's own hook and nothing of the engine's.
  @tag :requires_bwrap
  test "through the pod's mount, the face gets the role's trailer and other repositories keep theirs",
       ctx do
    %{"LCARS_POD_HOOKS_DIR" => dir} = put(ctx)
    other = Path.join(ctx.tmp_dir, "other")
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "workshop", ctx.face])
    {_, 0} = System.cmd("git", ["init", "-q", other])
    own = Path.join([other, ".git", "hooks", "prepare-commit-msg"])
    File.write!(own, "#!/bin/sh\necho 'own hook' >> \"$1\"\n")
    File.chmod!(own, 0o755)

    # As `bwrap_launch.sh` assembles it (its arguments are the bats' witness): the repositories
    # read-write at their own path, the engine's directory read-only at /lcars/hooks and nowhere
    # else, its config as the global one.
    in_pod = fn repo, args ->
      System.cmd(
        "bwrap",
        ["--ro-bind", "/usr", "/usr", "--symlink", "usr/bin", "/bin"] ++
          ["--symlink", "usr/lib", "/lib", "--symlink", "usr/lib64", "/lib64"] ++
          ["--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp"] ++
          ["--bind", ctx.face, ctx.face, "--bind", other, other] ++
          ["--ro-bind", dir, "/lcars/hooks", "--clearenv", "--setenv", "PATH", "/usr/bin:/bin"] ++
          ["--setenv", "GIT_CONFIG_GLOBAL", "/lcars/hooks/global.gitconfig"] ++
          ["/usr/bin/git", "-C", repo, "-c", "user.email=h@x", "-c", "user.name=h" | args],
        stderr_to_stdout: true
      )
    end

    {_, 0} = in_pod.(ctx.face, ["commit", "-q", "--allow-empty", "-m", "base"])
    {base, 0} = System.cmd("git", ["-C", ctx.face, "rev-parse", "HEAD~0"])
    File.write!(Path.join(ctx.face, "plan.md"), "# plan\n")
    {_, 0} = in_pod.(ctx.face, ["add", "plan.md"])
    {_, 0} = in_pod.(ctx.face, ["commit", "-q", "--no-verify", "-m", "plan"])

    # the gate's range starts after `base`, whose own trailer is not judged
    assert :ok =
             Fleet.Workflow.DeliverableGate.check_coauthor_trailer(
               ctx.face,
               String.trim(base),
               "architect"
             )

    {_, 0} = in_pod.(other, ["commit", "-q", "--allow-empty", "-m", "ailleurs"])
    {body, 0} = System.cmd("git", ["-C", other, "log", "-1", "--format=%B"])
    assert body =~ "own hook"
    refute body =~ "LCARS-"

    # the pod cannot rewrite the config that names the hook, nor the hook itself
    assert {_, code} = in_pod.(ctx.face, ["config", "--global", "core.hooksPath", "/tmp"])
    assert code != 0

    assert File.read!(Path.join(dir, "prepare-commit-msg")) ==
             ForgeIdentity.trailer_hook("architect")
  end

  # A role is catalogue data: a quote in it must not break, or escape, the hook's shell.
  test "a quote in the role stays in the trailer, never in the shell", %{tmp_dir: tmp} do
    hook = Path.join(tmp, "prepare-commit-msg")
    File.write!(hook, ForgeIdentity.trailer_hook("o'brien"))
    File.chmod!(hook, 0o755)
    msg = Path.join(tmp, "MSG")
    File.write!(msg, "feat: x\n")

    assert {_, 0} = System.cmd(hook, [msg])

    assert File.read!(msg) ==
             "feat: x\n\n" <> ForgeIdentity.coauthor_trailer("o'brien") <> "\n"
  end
end
