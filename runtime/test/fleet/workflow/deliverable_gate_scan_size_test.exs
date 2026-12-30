defmodule Fleet.Workflow.DeliverableGateScanSizeTest do
  @moduledoc """
  The secret scan of a delivery's content: streamed, so an addition of any size is read whole and
  never refused for its size; rendering only what it reads, the ADDED lines (a deleted file's
  content and a moved file's unchanged content stay out of git's output); giant lines read in
  overlapping windows. Real Git fixtures; the error paths through a stub of the gate's streamer.
  """
  # Serial: the gate's git runner and streamer are node-global configuration.
  use ExUnit.Case, async: false

  alias Fleet.Credentials.Shell
  alias Fleet.Workflow.DeliverableGate, as: Gate

  @moduletag :tmp_dir

  # Split: the secret scan reads this file's text, and must not find the fake key whole.
  @secret "sk-ant-" <> "api03-AbCdEf12345678"

  setup do
    on_exit(fn ->
      Application.delete_env(:lcars_fleet, :workflow_deliverable_gate_patch_writer)
      Application.delete_env(:lcars_fleet, :workflow_deliverable_gate_git_runner)
    end)
  end

  defp output_of(args) do
    Enum.find_value(args, fn
      "--output=" <> path -> path
      _ -> nil
    end)
  end

  # Real git writes the patch; its size is sent to the test process.
  defp measure_patch do
    test_pid = self()

    Application.put_env(:lcars_fleet, :workflow_deliverable_gate_patch_writer, fn args, opts ->
      result = Shell.git(args, opts)
      send(test_pid, {:patch_bytes, File.stat!(output_of(args)).size})
      result
    end)
  end

  # No git: the patch file is `content` (or none), the writer answers `result`. The steps before
  # the content scan (octopus refusal, file names) answer empty.
  defp stub_patch(content, result) do
    Application.put_env(:lcars_fleet, :workflow_deliverable_gate_git_runner, fn _args, _opts ->
      {:ok, {"", 0}}
    end)

    Application.put_env(:lcars_fleet, :workflow_deliverable_gate_patch_writer, fn args, _opts ->
      write_stub(output_of(args), content)
      result
    end)
  end

  defp write_stub(_path, nil), do: :ok
  defp write_stub(path, {:sparse, size}), do: sparse(path, size)
  defp write_stub(path, content), do: File.write!(path, content)

  # A file of `size` bytes holding one: what git leaves when the kernel cut it at the limit.
  defp sparse(path, size) do
    {:ok, fd} = :file.open(path, [:write, :raw, :binary])
    :ok = :file.pwrite(fd, size - 1, "x")
    :ok = :file.close(fd)
  end

  defp g(dir, args), do: System.cmd("git", ["-C", dir] ++ args, stderr_to_stdout: true)

  defp setup_repo(dir) do
    File.mkdir_p!(dir)
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", dir], stderr_to_stdout: true)
    {_, 0} = g(dir, ["config", "user.email", "engineer@lcars.local"])
    {_, 0} = g(dir, ["config", "user.name", "LCARS-engineer"])
    # A host that turned rename detection off must not change what the scan renders.
    {_, 0} = g(dir, ["config", "diff.renames", "false"])

    lines = for i <- 1..4_000, do: "#{i}=CARTESIAN_POINT('',(#{i}.0,0.5,0.25));\n"
    File.write!(Path.join(dir, "model.step"), lines)
    File.write!(Path.join(dir, "dup.f3d"), :crypto.strong_rand_bytes(200_000))
    {_, 0} = g(dir, ["add", "."])
    {_, 0} = g(dir, ["commit", "-q", "-m", "base"])
    {out, 0} = g(dir, ["rev-parse", "HEAD"])
    {dir, String.trim(out)}
  end

  defp commit_all(dir, msg) do
    {_, 0} = g(dir, ["add", "-A"])
    {_, 0} = g(dir, ["commit", "-q", "-m", msg])
  end

  # maelstrom#8 (beta, 2026-10-06): files moved by `git mv`, a duplicate binary removed, a README
  # added — refused for `output_overflow`, the deleted binary rendered in full under --text.
  test "moves and a deleted binary: scanned clean, and git writes neither's content",
       %{tmp_dir: tmp} do
    {dir, base} = setup_repo(Path.join(tmp, "moves"))
    measure_patch()
    File.mkdir_p!(Path.join(dir, "cad"))
    {_, 0} = g(dir, ["mv", "model.step", "cad/model.step"])
    {_, 0} = g(dir, ["rm", "-q", "dup.f3d"])
    File.write!(Path.join(dir, "README.md"), "# CAD\n")
    commit_all(dir, "move the CAD files")

    assert :ok = Gate.scan_secrets(dir, base)
    assert_received {:patch_bytes, bytes}
    # 200 kB moved, 200 kB deleted: what git wrote is headers and the README
    assert bytes < 2_000
  end

  test "a secret added in a moved file is still found", %{tmp_dir: tmp} do
    {dir, base} = setup_repo(Path.join(tmp, "moved-secret"))
    File.mkdir_p!(Path.join(dir, "cad"))
    {_, 0} = g(dir, ["mv", "model.step", "cad/model.step"])
    File.write!(Path.join(dir, "cad/model.step"), "key = #{@secret}\n", [:append])
    commit_all(dir, "move and touch")

    assert {:error, {:secret_detected, "anthropic_key", _}} = Gate.scan_secrets(dir, base)
  end

  test "a secret introduced then deleted in the chain is still found", %{tmp_dir: tmp} do
    {dir, base} = setup_repo(Path.join(tmp, "deleted-secret"))
    File.write!(Path.join(dir, "t.txt"), "key = #{@secret}\n")
    commit_all(dir, "oops")
    {_, 0} = g(dir, ["rm", "-q", "t.txt", "dup.f3d"])
    commit_all(dir, "remove")

    assert {:error, {:secret_detected, "anthropic_key", _}} = Gate.scan_secrets(dir, base)
  end

  # Past the old 8 MiB buffer, one commit: the secret is the LAST line git writes, so finding it
  # proves the whole addition was read.
  test "an addition larger than the old 8 MiB buffer is read whole: clean, or its last line found",
       %{tmp_dir: tmp} do
    {dir, base} = setup_repo(Path.join(tmp, "big-add"))
    big = String.duplicate("a line of text\n", 600_000)
    File.write!(Path.join(dir, "big.txt"), big)
    commit_all(dir, "big")

    assert :ok = Gate.scan_secrets(dir, base)

    {dir, base} = setup_repo(Path.join(tmp, "big-add-secret"))
    File.write!(Path.join(dir, "big.txt"), big <> "key = #{@secret}\n")
    commit_all(dir, "big, its last line a secret")

    assert {:error, {:secret_detected, "anthropic_key", _}} = Gate.scan_secrets(dir, base)
  end

  # One line of several MB (minified data): scanned in 1 MiB windows overlapping by 4 KiB.
  test "a secret straddling a window boundary of a giant line is found", %{tmp_dir: tmp} do
    {dir, base} = setup_repo(Path.join(tmp, "giant-line"))
    # The "+" of the added line precedes the content: the secret starts 10 bytes before 1 MiB.
    filler = String.duplicate("x", 1_048_576 - 10 - 1)

    File.write!(
      Path.join(dir, "data.min.json"),
      filler <> @secret <> String.duplicate("y", 3_000_000)
    )

    commit_all(dir, "data")

    assert {:error, {:secret_detected, "anthropic_key", _}} = Gate.scan_secrets(dir, base)
  end

  # A window starts mid-line: the JWT lookbehind must read the byte before it, not the window edge.
  test "a token-shaped run glued to letters at a window start is no JWT", %{tmp_dir: tmp} do
    {dir, base} = setup_repo(Path.join(tmp, "window-edge"))
    jwt_shaped = "eyJ" <> String.duplicate("b", 20) <> "." <> String.duplicate("c", 10)

    File.write!(
      Path.join(dir, "data.min.json"),
      String.duplicate("a", 1_048_576 - 1) <> jwt_shaped <> String.duplicate("y", 2_000_000)
    )

    commit_all(dir, "data")

    assert :ok = Gate.scan_secrets(dir, base)
  end

  describe "what the patch writer leaves" do
    test "a last line without its newline is scanned" do
      stub_patch("+key = " <> @secret, {:ok, {"", 0}})

      assert {:error, {:secret_detected, "anthropic_key", _}} =
               Gate.scan_secrets("ws-irrelevant", "cafe1234")
    end

    test "git's warning that it did not render a merge is a refusal, never a clean scan" do
      stub_patch(
        "+a\ndiff: warning: Skipping remerge-diff for octopus merges.\n+b\n",
        {:ok, {"", 0}}
      )

      assert {:error, {:git_error, "a merge was not rendered"}} =
               Gate.scan_secrets("ws-irrelevant", "cafe1234")
    end

    test "a failing git: its message in the error, never a clean scan" do
      stub_patch("+clean\n", {:ok, {"fatal: bad revision 'x'", 128}})

      assert {:error, {:git_error, "fatal: bad revision 'x'"}} =
               Gate.scan_secrets("ws-irrelevant", "cafe1234")
    end

    test "a timeout stays a typed git_timeout" do
      stub_patch(nil, {:error, {:timeout, 120_000}})

      assert {:error, {:git_timeout, msg}} = Gate.scan_secrets("ws-irrelevant", "cafe1234")
      assert msg =~ "timeout"
    end

    # The kernel cut git at the ceiling (SIGXFSZ, 128 + 25): a refusal that names the size, never
    # a scan of half a patch.
    test "a patch cut at the ceiling is refused for its size" do
      stub_patch({:sparse, 1_073_741_824}, {:ok, {"", 153}})

      assert {:error, {:git_error, msg}} = Gate.scan_secrets("ws-irrelevant", "cafe1234")
      assert msg =~ "too large to scan"
    end

    test "the scan's directory is the engine's, and gone afterwards" do
      before = scan_dirs()
      stub_patch("+clean\n", {:ok, {"", 0}})

      assert :ok = Gate.scan_secrets("ws-irrelevant", "cafe1234")
      assert scan_dirs() -- before == []
    end
  end

  defp scan_dirs,
    do: System.tmp_dir!() |> File.ls!() |> Enum.filter(&String.starts_with?(&1, "lcars-scan-"))
end
