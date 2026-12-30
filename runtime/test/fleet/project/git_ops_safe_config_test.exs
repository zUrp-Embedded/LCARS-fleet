defmodule Fleet.Project.GitOpsSafeConfigTest do
  @moduledoc """
  GitOps runs every command with the shared safe overrides: a hook or a signing program planted in
  a repository the engine works in does not run on the host.
  """
  use ExUnit.Case, async: true

  alias Fleet.Credentials.ForgeIdentity
  alias Fleet.Project.GitOps

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    dir = Path.join(tmp, "repo")
    {_, 0} = System.cmd("git", ["init", "-q", dir])
    File.write!(Path.join(dir, "f"), "x\n")
    {_, 0} = System.cmd("git", ["-C", dir, "add", "f"])
    %{dir: dir, witness: Path.join(tmp, "PWNED")}
  end

  defp commit(dir) do
    GitOps.run(["-C", dir, "commit", "-qm", "note"],
      author: ForgeIdentity.system_identity(),
      committer: :author
    )
  end

  test "a planted pre-commit hook does not run", %{dir: dir, witness: witness} do
    hook = Path.join(dir, ".git/hooks/pre-commit")
    File.write!(hook, "#!/bin/sh\ntouch #{witness}\n")
    File.chmod!(hook, 0o755)

    assert :ok = commit(dir)
    refute File.exists?(witness)
  end

  # Git runs gpg.program as argv[0], without a shell: the planted program is a script path.
  test "a planted signing program does not run", %{dir: dir, witness: witness, tmp_dir: tmp} do
    program = Path.join(tmp, "gpg.sh")
    File.write!(program, "#!/bin/sh\ntouch #{witness}\nexit 1\n")
    File.chmod!(program, 0o755)
    {_, 0} = System.cmd("git", ["-C", dir, "config", "commit.gpgSign", "true"])
    {_, 0} = System.cmd("git", ["-C", dir, "config", "gpg.program", program])

    assert :ok = commit(dir)
    refute File.exists?(witness)
  end
end
