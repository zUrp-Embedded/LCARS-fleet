defmodule Fleet.Workflow.DeliverableGateAttributesTest do
  @moduledoc """
  The delivery's own attributes never decide what the secrets scan reads: a committed `-diff` or
  `binary` would render every file as "Binary files differ" and hide its lines.
  """
  use ExUnit.Case, async: true

  alias Fleet.Workflow.DeliverableGate, as: Gate

  @moduletag :tmp_dir

  defp g(dir, args), do: System.cmd("git", ["-C", dir] ++ args, stderr_to_stdout: true)

  for attrs <- ["* -diff\n", "* binary\n"] do
    test "a committed `#{String.trim(attrs)}` does not blind the scan", %{tmp_dir: tmp} do
      dir = Path.join(tmp, "repo")
      {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", dir], stderr_to_stdout: true)
      {_, 0} = g(dir, ["config", "user.email", "engineer@lcars.local"])
      {_, 0} = g(dir, ["config", "user.name", "LCARS-engineer"])
      File.write!(Path.join(dir, "base.txt"), "base")
      {_, 0} = g(dir, ["add", "."])
      {_, 0} = g(dir, ["commit", "-q", "-m", "base"])
      {base, 0} = g(dir, ["rev-parse", "HEAD"])

      File.write!(Path.join(dir, ".gitattributes"), unquote(attrs))
      # Split: the secret scan reads this file's text, and must not find the fake key whole.
      File.write!(Path.join(dir, "note.md"), "cle : sk-ant-" <> "AAAABBBBCCCCDDDDEEEE\n")
      {_, 0} = g(dir, ["add", "."])
      {_, 0} = g(dir, ["commit", "-q", "-m", "note"])

      assert {:error, {:secret_detected, "anthropic_key", _}} =
               Gate.scan_secrets(dir, String.trim(base))
    end
  end
end
