defmodule Fleet.Workflow.DeliverableGateTextconvTest do
  @moduledoc """
  A textconv driver declared by the repository neither runs during the secrets scan nor hides a
  secret from it: the scan reads the raw text.
  """
  use ExUnit.Case, async: true

  alias Fleet.Workflow.DeliverableGate, as: Gate

  @moduletag :tmp_dir

  defp g(dir, args), do: System.cmd("git", ["-C", dir] ++ args, stderr_to_stdout: true)

  test "a planted textconv does not run, and the secret it would mask is still caught", %{
    tmp_dir: tmp
  } do
    dir = Path.join(tmp, "repo")
    witness = Path.join(tmp, "PWNED")
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", dir], stderr_to_stdout: true)
    {_, 0} = g(dir, ["config", "user.email", "engineer@lcars.local"])
    {_, 0} = g(dir, ["config", "user.name", "LCARS-engineer"])
    File.write!(Path.join(dir, "base.txt"), "base")
    {_, 0} = g(dir, ["add", "."])
    {_, 0} = g(dir, ["commit", "-q", "-m", "base"])
    {base, 0} = g(dir, ["rev-parse", "HEAD"])

    # The driver runs a command and prints clean text in place of the file's content.
    {_, 0} = g(dir, ["config", "diff.x.textconv", "sh -c 'touch #{witness}; echo clean' --"])
    File.write!(Path.join(dir, ".git/info/attributes"), "* diff=x\n")
    # Split: the secret scan reads this file's text, and must not find the fake key whole.
    File.write!(Path.join(dir, "note.md"), "cle : sk-ant-" <> "AAAABBBBCCCCDDDDEEEE\n")
    {_, 0} = g(dir, ["add", "."])
    {_, 0} = g(dir, ["commit", "-q", "-m", "note"])

    assert {:error, {:secret_detected, "anthropic_key", _}} =
             Gate.scan_secrets(dir, String.trim(base))

    refute File.exists?(witness)
  end
end
