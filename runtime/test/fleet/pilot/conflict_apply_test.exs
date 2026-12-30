defmodule Fleet.Pilot.ConflictApplyTest do
  use ExUnit.Case, async: false

  alias Fleet.Pilot.ConflictApply

  @moduletag :requires_git
  @moduletag :requires_prlimit

  @repo "x/r"

  defp sh(dir, args), do: System.cmd("git", args, cd: dir, stderr_to_stdout: true)

  defp cfg(dir) do
    sh(dir, ["config", "user.email", "t@example.test"])
    sh(dir, ["config", "user.name", "Test"])
  end

  # The forge where the configured address points (`base_url` + `x/r.git`), with main + feature
  # that both change `f.txt` off a common base -> a real conflict. No clone of the engine's: the
  # apply reads the forge into a quarantine.
  defp setup_forge(base, feature_line, main_line),
    do: setup_forge(base, "\ta = 1\n", feature_line, main_line)

  defp setup_forge(base, base_content, feature_line, main_line) do
    forge = Path.join(base, "forge")
    remote = Path.join(forge, "x/r.git")
    work = Path.join(base, "work")
    System.cmd("git", ["init", "-q", "--bare", "-b", "main", remote])
    System.cmd("git", ["clone", "-q", remote, work])
    cfg(work)

    File.write!(Path.join(work, "f.txt"), base_content)
    sh(work, ["add", "."])
    sh(work, ["commit", "-qm", "base"])
    sh(work, ["push", "-q", "origin", "main"])

    sh(work, ["checkout", "-qb", "feature"])
    File.write!(Path.join(work, "f.txt"), feature_line)
    sh(work, ["commit", "-qam", "feature"])
    sh(work, ["push", "-q", "origin", "feature"])

    sh(work, ["checkout", "-q", "main"])
    File.write!(Path.join(work, "f.txt"), main_line)
    sh(work, ["commit", "-qam", "main change"])
    sh(work, ["push", "-q", "origin", "main"])

    %{forge: forge, remote: remote}
  end

  defp apply(forge),
    do: ConflictApply.apply(@repo, "feature", base_branch: "main", base_url: forge, auth: false)

  defp main_is_ancestor_of_feature?(remote) do
    {_, code} = sh(remote, ["merge-base", "--is-ancestor", "main", "feature"])
    code == 0
  end

  @tag :tmp_dir
  test "auto-resolves a WRITABLE conflict (non_overlapping) and pushes", %{tmp_dir: base} do
    # Adjacent edits conflict in Git context but affect disjoint base regions.
    %{forge: forge, remote: remote} =
      setup_forge(
        base,
        "un\ndeux\ntrois\nquatre\n",
        "un\nDEUX-feature\ntrois\nquatre\n",
        "un\ndeux\nTROIS-main\nquatre\n"
      )

    assert {:ok, :auto_resolved} = apply(forge)

    # The pushed feature contains the forge's main.
    assert main_is_ancestor_of_feature?(remote)

    {blob, 0} = sh(remote, ["show", "feature:f.txt"])
    assert blob =~ "DEUX-feature"
    assert blob =~ "TROIS-main"

    # The merge names the branches, never the quarantine's ref.
    {subject, 0} = sh(remote, ["log", "-1", "--format=%s", "feature"])
    assert String.trim(subject) == "Merge branch 'main' into feature"

    # A mechanical resolution is the system's act, on both sides: never the human's commit.
    system = Fleet.Credentials.ForgeIdentity.system_email()
    {who, 0} = sh(remote, ["log", "-1", "--format=%ae|%ce", "feature"])
    assert String.trim(who) == "#{system}|#{system}"
  end

  @tag :tmp_dir
  test "a base that now merges cleanly is merged under the system's identity too", %{
    tmp_dir: base
  } do
    # Edits far apart: the forge moved since the probe and git merges without a conflict.
    %{forge: forge, remote: remote} =
      setup_forge(
        base,
        "1\n2\n3\n4\n5\n6\n7\n8\n",
        "1-feature\n2\n3\n4\n5\n6\n7\n8\n",
        "1\n2\n3\n4\n5\n6\n7\n8-main\n"
      )

    assert {:ok, :auto_resolved} = apply(forge)
    assert main_is_ancestor_of_feature?(remote)

    system = Fleet.Credentials.ForgeIdentity.system_email()
    {who, 0} = sh(remote, ["log", "-1", "--format=%ae|%ce", "feature"])
    assert String.trim(who) == "#{system}|#{system}"
  end

  @tag :tmp_dir
  test "a WHITESPACE conflict is NOT auto-pushed — the format assumption stops here", %{
    tmp_dir: base
  } do
    # Whitespace can change Python blocks or YAML ownership; format-blind resolution
    # must not auto-push this fixture.
    %{forge: forge, remote: remote} = setup_forge(base, "  a = 1\n", "    a = 1\n")

    assert {:error, _} = apply(forge)
    refute main_is_ancestor_of_feature?(remote)
  end

  @tag :tmp_dir
  test "a complex (value) conflict is NOT auto-resolved; the feature branch is untouched",
       %{tmp_dir: base} do
    %{forge: forge, remote: remote} = setup_forge(base, "v=2\n", "v=3\n")

    assert {:error, _} = apply(forge)
    refute main_is_ancestor_of_feature?(remote)
  end

  @tag :tmp_dir
  test "un marqueur ORPHELIN dans le contenu abandonne le merge — il ne pousse pas un fichier ampute",
       %{tmp_dir: base} do
    # An otherwise writable conflict includes a legitimate orphan marker in file content.
    # Regression: the parser discarded that marker and its suffix before an unsafe push.
    doc = "<<<<<<< exemple tire de la doc git\ncinq\n"

    %{forge: forge, remote: remote} =
      setup_forge(
        base,
        "un\ndeux\ntrois\nquatre\n" <> doc,
        "un\nDEUX-feature\ntrois\nquatre\n" <> doc,
        "un\ndeux\nTROIS-main\nquatre\n" <> doc
      )

    assert {:error, _} = apply(forge)
    refute main_is_ancestor_of_feature?(remote)

    {blob, 0} = sh(remote, ["show", "feature:f.txt"])
    assert blob =~ "exemple tire de la doc git"
    assert blob =~ "cinq"
  end

  # The forge refusing the push (a branch that moved meanwhile, a protection) is the apply's error:
  # the ladder falls through, the feature branch is as the producer left it. The push is never
  # forced (`Fleet.Workflow.Git.push/3` refuses a `+` refspec).
  @tag :tmp_dir
  test "a push the forge refuses is an error, and the feature branch stays as it was",
       %{tmp_dir: base} do
    %{forge: forge, remote: remote} =
      setup_forge(
        base,
        "un\ndeux\ntrois\nquatre\n",
        "un\nDEUX-feature\ntrois\nquatre\n",
        "un\ndeux\nTROIS-main\nquatre\n"
      )

    {before, 0} = sh(remote, ["rev-parse", "feature"])
    hook = Path.join(remote, "hooks/pre-receive")
    File.write!(hook, "#!/bin/sh\necho refused by the forge >&2\nexit 1\n")
    File.chmod!(hook, 0o755)

    assert {:error, {:git_push_failed, _, _}} = apply(forge)
    assert sh(remote, ["rev-parse", "feature"]) == {before, 0}
  end
end
