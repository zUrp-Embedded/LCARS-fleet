defmodule Fleet.PodRepo.FetchEnvTest do
  @moduledoc """
  Git variables in the node's environment never reach the engine's commands: a GIT_DIR inherited
  by the BEAM would otherwise point every one of them at another repository. Synchronous: the test
  changes the node's environment.
  """
  use ExUnit.Case, async: false

  alias Fleet.PodRepo.Fetch, as: PodFetch

  @moduletag :tmp_dir
  @moduletag :requires_git
  @moduletag :requires_bwrap
  @moduletag :requires_prlimit

  # The fixtures run before GIT_DIR is set, and without the developer's own git configuration.
  defp git(args) do
    System.cmd("git", args,
      stderr_to_stdout: true,
      env: [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
    )
  end

  test "an inherited GIT_DIR does not redirect the fetch", %{tmp_dir: tmp} do
    forge = Path.join(tmp, "forge.git")
    {_, 0} = git(["init", "-q", "--bare", "-b", "main", forge])
    pod = Path.join(tmp, "pod")
    {_, 0} = git(["init", "-q", "-b", "main", pod])
    File.write!(Path.join(pod, "a.txt"), "a\n")
    {_, 0} = git(["-C", pod, "add", "."])

    {_, 0} =
      git(["-C", pod, "-c", "user.email=a@b", "-c", "user.name=a", "commit", "-q", "-m", "a"])

    {head, 0} = git(["-C", pod, "rev-parse", "HEAD"])

    previous = System.get_env("GIT_DIR")
    System.put_env("GIT_DIR", Path.join(tmp, "elsewhere"))

    on_exit(fn ->
      if previous, do: System.put_env("GIT_DIR", previous), else: System.delete_env("GIT_DIR")
    end)

    assert {:ok, sha} =
             PodFetch.with_quarantine(Path.join(tmp, "quarantine"), fn q ->
               :ok = PodFetch.fetch_forge(q, forge, auth: false, allow_file: true)
               PodFetch.fetch(q, pod, "HEAD")
             end)

    assert sha == String.trim(head)
    refute File.exists?(Path.join(tmp, "elsewhere"))
  end
end
