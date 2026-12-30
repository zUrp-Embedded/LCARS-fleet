defmodule Fleet.MCP.PodTools.Delegation.ProjectCiTest do
  @moduledoc """
  `project_ci_runs` / `project_ci_log` / `project_ci_rerun`, through the tool dispatch: a pod reads
  the CI of the project its channel is bound to, and of no other — a `repo` on the wire decides
  nothing — and only the architect reruns a run, its failed jobs. The reads themselves (bounds,
  rendering, partial answers) are the operator's, pinned by `FleetOpsTest`.
  """
  use ExUnit.Case, async: false

  alias Fleet.MCP.PodTools
  alias Fleet.TestEnv

  defmodule Forge do
    @moduledoc false
    @behaviour Fleet.MCP.PodTools.Delegation.OpsForge

    @impl true
    def list_runs(repo, filters, _opts) do
      send(self(), {:list_runs, repo, filters})
      {:ok, %{runs: [], total: 0}}
    end

    @impl true
    def run_jobs(repo, run, _opts) do
      send(self(), {:run_jobs, repo, run})

      {:ok,
       [
         %{id: 1, name: "build", status: "completed", conclusion: "success"},
         %{id: 2, name: "test", status: "completed", conclusion: "failure"}
       ]}
    end

    @impl true
    def job_logs(repo, job, _opts) do
      send(self(), {:job_logs, repo, job})
      {:ok, "compiling\nerror: undefined function foo/1\n"}
    end

    @impl true
    def list_open_issues(_r, _o), do: {:ok, []}
    @impl true
    def list_open_pulls(_r, _o), do: {:ok, []}
    @impl true
    def get_pull(_r, _n, _o), do: {:error, :unused}
    @impl true
    def pull_reviews(_r, _n, _o), do: {:ok, []}
    @impl true
    def rerun_run(repo, run, scope, _opts) do
      send(self(), {:rerun, repo, run, scope})
      {:ok, :rerun}
    end

    @impl true
    def remove_label(_r, _n, _l, _o), do: {:error, :unused}
    @impl true
    def post_comment(_r, _n, _b, _o), do: {:error, :unused}
  end

  setup do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_ops_forge, Forge)

    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
      {:ok, %{role: "architect", repo: "fleet/demo"}}
    end)

    :ok
  end

  defp call(tool, args), do: PodTools.handle_tool_call(tool, args, %{pod_id: "pod-arch"})

  defp ok(tool, args) do
    assert {:ok, %{content: [%{"text" => txt}]}, _} = call(tool, args)
    Jason.decode!(txt)
  end

  test "the runs read are those of the pod's project, filtered as asked" do
    r = ok("project_ci_runs", %{"status" => "failure", "branch" => "main"})
    assert_received {:list_runs, "fleet/demo", filters}
    assert filters[:status] == "failure" and filters[:branch] == "main"
    assert r["repo"] == "fleet/demo"
  end

  test "a `repo` on the wire decides nothing: the channel's project is read" do
    _ = ok("project_ci_runs", %{"repo" => "autre/projet"})
    assert_received {:list_runs, "fleet/demo", _}
    refute_received {:list_runs, "autre/projet", _}

    _ = ok("project_ci_log", %{"repo" => "autre/projet", "run_id" => 5})
    assert_received {:run_jobs, "fleet/demo", 5}
    refute_received {:run_jobs, "autre/projet", _}
  end

  test "a run's log: the failed job's end, read in the pod's project" do
    r = ok("project_ci_log", %{"run_id" => 5})
    assert_received {:job_logs, "fleet/demo", 2}
    refute_received {:job_logs, _, 1}
    assert [%{"job_id" => 2, "name" => "test", "tail" => tail}] = r["logs"]
    assert tail =~ "undefined function foo/1"
  end

  test "a log without a run id is refused by name" do
    assert {:error, {:invalid_number, "run_id", _}, _} = call("project_ci_log", %{})
  end

  test "a pod bound to no project reads nothing" do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
      {:ok, %{role: "starfleet"}}
    end)

    assert {:error, :repo_unbound, _} = call("project_ci_runs", %{})
    refute_received {:list_runs, _, _}
  end

  test "an unknown pod reads nothing" do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ -> {:error, :nope} end)
    assert {:error, :pod_unknown, _} = call("project_ci_log", %{"run_id" => 5})
  end

  test "no channel identity, no read" do
    assert {:error, :pod_id_required, _} =
             PodTools.handle_tool_call("project_ci_runs", %{}, %{})
  end

  describe "project_ci_rerun" do
    test "the architect reruns the failed jobs of a run of its project, and only those" do
      r = ok("project_ci_rerun", %{"run_id" => 2496, "reason" => "the INDI PPA answers again"})
      assert_received {:rerun, "fleet/demo", 2496, :failed}

      assert r == %{
               "repo" => "fleet/demo",
               "run_id" => 2496,
               "scope" => "failed",
               "rerun" => true
             }
    end

    test "neither a `repo` nor a `scope` on the wire decides anything" do
      _ =
        ok("project_ci_rerun", %{
          "repo" => "autre/projet",
          "run_id" => 7,
          "scope" => "all",
          "reason" => "r"
        })

      assert_received {:rerun, "fleet/demo", 7, :failed}
      refute_received {:rerun, "autre/projet", _, _}
    end

    test "a rerun without a reason, or without a run, is refused before the forge" do
      assert {:error, {:reason_required, _}, _} = call("project_ci_rerun", %{"run_id" => 7})

      assert {:error, {:invalid_number, "run_id", _}, _} =
               call("project_ci_rerun", %{"reason" => "r"})

      refute_received {:rerun, _, _, _}
    end

    test "a pod without the delegation capability reruns nothing — the engineer reads, it does not rerun" do
      TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
        {:ok, %{role: "engineer", repo: "fleet/demo"}}
      end)

      assert {:error, :forbidden_not_architect, _} =
               call("project_ci_rerun", %{"run_id" => 7, "reason" => "r"})

      refute_received {:rerun, _, _, _}
    end

    test "an architect bound to no project reruns nothing" do
      TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
        {:ok, %{role: "architect"}}
      end)

      assert {:error, :repo_unbound, _} =
               call("project_ci_rerun", %{"run_id" => 7, "reason" => "r"})

      refute_received {:rerun, _, _, _}
    end

    test "no channel identity, no rerun" do
      assert {:error, :pod_id_required, _} =
               PodTools.handle_tool_call(
                 "project_ci_rerun",
                 %{"run_id" => 7, "reason" => "r"},
                 %{}
               )
    end
  end
end
