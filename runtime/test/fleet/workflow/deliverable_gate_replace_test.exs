defmodule Fleet.Workflow.DeliverableGateReplaceTest do
  @moduledoc """
  The gate judges the history that is pushed, not a replacement view of it: replacement refs are
  ignored by the engine's Git (`core.useReplaceRefs=false` in the shared safe overrides).
  """
  use ExUnit.Case, async: true

  alias Fleet.Workflow.DeliverableGate, as: Gate

  @moduletag :tmp_dir

  defp g(dir, args), do: System.cmd("git", ["-C", dir] ++ args, stderr_to_stdout: true)

  defp commit(dir, file, content, msg) do
    File.write!(Path.join(dir, file), content)
    {_, 0} = g(dir, ["add", "."])
    {_, 0} = g(dir, ["commit", "-q", "-m", msg])
    {sha, 0} = g(dir, ["rev-parse", "HEAD"])
    String.trim(sha)
  end

  test "a replacement object does not hide a secret from the scan", %{tmp_dir: tmp} do
    dir = Path.join(tmp, "repo")
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", dir], stderr_to_stdout: true)
    {_, 0} = g(dir, ["config", "user.email", "engineer@lcars.local"])
    {_, 0} = g(dir, ["config", "user.name", "LCARS-engineer"])
    base = commit(dir, "base.txt", "base", "base")

    # Split: the secret scan reads this file's text, and must not find the fake key whole.
    leaking = commit(dir, "note.md", "cle : sk-ant-" <> "AAAABBBBCCCCDDDDEEEE\n", "note")

    # A clean commit on the side, then presented in place of the leaking one.
    {_, 0} = g(dir, ["checkout", "-q", "-b", "side", base])
    clean = commit(dir, "note.md", "rien\n", "note")
    {_, 0} = g(dir, ["checkout", "-q", "main"])
    {_, 0} = g(dir, ["replace", leaking, clean])

    assert {:error, {:secret_detected, "anthropic_key", _}} = Gate.scan_secrets(dir, base)
  end
end
