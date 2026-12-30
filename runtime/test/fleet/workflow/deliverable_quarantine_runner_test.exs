defmodule Fleet.Workflow.DeliverableQuarantineRunnerTest do
  @moduledoc """
  From the quarantine, the commands the injectable runners see — the gate's log and scan
  commands, the writing of its content scan's patch, the push — run in the quarantine and never name the pod's
  repository. Other commands
  of the sequence (ancestry, provenance) call Git without a seam and are not seen here: their
  workspace is the same argument. Global runner seams: not async.
  """
  use ExUnit.Case, async: false

  alias Fleet.Credentials.Shell
  alias Fleet.Workflow.Deliverable

  @moduletag :tmp_dir
  @moduletag :requires_git
  @moduletag :requires_bwrap
  @moduletag :requires_prlimit

  @git_env [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
  @seams [
    :workflow_deliverable_gate_git_runner,
    :workflow_git_push_runner,
    :workflow_deliverable_gate_patch_writer
  ]

  defp git(args), do: System.cmd("git", args, stderr_to_stdout: true, env: @git_env)
  defp g(dir, args), do: git(["-C", dir] ++ args)

  setup %{tmp_dir: tmp} do
    previous = Map.new(@seams, &{&1, Application.fetch_env(:lcars_fleet, &1)})

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, v} -> Application.put_env(:lcars_fleet, key, v)
          :error -> Application.delete_env(:lcars_fleet, key)
        end
      end
    end)

    forge = Path.join(tmp, "forge.git")
    {_, 0} = git(["init", "-q", "--bare", "-b", "main", forge])
    pod = Path.join(tmp, "pod")
    {_, 0} = git(["init", "-q", "-b", "main", pod])
    File.write!(Path.join(pod, "base.txt"), "base\n")
    {_, 0} = g(pod, ["add", "."])
    {_, 0} = g(pod, ["-c", "user.email=s@x", "-c", "user.name=s", "commit", "-q", "-m", "base"])
    {_, 0} = g(pod, ["push", "-q", forge, "main"])
    {base, 0} = g(pod, ["rev-parse", "HEAD"])
    File.write!(Path.join(pod, "work.txt"), "work\n")
    {_, 0} = g(pod, ["add", "."])

    {_, 0} =
      g(pod, [
        "-c",
        "user.email=engineer@lcars.local",
        "-c",
        "user.name=e",
        "commit",
        "-q",
        "-m",
        "work"
      ])

    %{tmp: tmp, forge: forge, pod: pod, base: String.trim(base)}
  end

  test "every gate and push command runs in the quarantine, none in the pod repository", ctx do
    test_pid = self()

    recorder = fn args, opts ->
      send(test_pid, {:git, args, opts})
      Shell.git(args, opts)
    end

    writer = fn args, opts ->
      send(test_pid, :patch_written)
      recorder.(args, opts)
    end

    Application.put_env(:lcars_fleet, :workflow_deliverable_gate_git_runner, recorder)
    Application.put_env(:lcars_fleet, :workflow_git_push_runner, recorder)
    Application.put_env(:lcars_fleet, :workflow_deliverable_gate_patch_writer, writer)

    assert {:ok, %{pushed?: true}} =
             Deliverable.publish(%{
               mode: :git_native,
               workspace: ctx.pod,
               base_sha: ctx.base,
               allowed_emails: ["engineer@lcars.local"],
               remote: ctx.forge,
               target_branch: "feat/1-engineer",
               delivery_opts: [scratch_root: Path.join(ctx.tmp, "scratch")]
             })

    # the content scan's patch writing is among them
    assert_received :patch_written
    calls = drain([])
    assert length(calls) >= 4

    for {args, opts} <- calls do
      where = Keyword.get(opts, :cd) || dash_c(args) || flunk("no cd nor -C: #{inspect(args)}")

      assert where =~ ~r|/scratch/boot-[0-9a-f]+/q-[0-9a-f]{32}\.git\z|,
             "ran in #{inspect(where)}: #{inspect(args)}"

      refute Enum.any?(args, &String.starts_with?(&1, ctx.pod <> "/")), inspect(args)
      refute Enum.member?(args, ctx.pod), inspect(args)
    end
  end

  defp dash_c(args) do
    case Enum.find_index(args, &(&1 == "-C")) do
      nil -> nil
      i -> Enum.at(args, i + 1)
    end
  end

  defp drain(acc) do
    receive do
      {:git, args, opts} -> drain([{args, opts} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
