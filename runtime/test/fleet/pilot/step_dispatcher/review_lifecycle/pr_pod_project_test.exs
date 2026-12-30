defmodule Fleet.Pilot.StepDispatcher.ReviewLifecycle.PrPodProjectTest do
  @moduledoc """
  A pod launched by a PR's review cycle — the producer's rework, a judge — knows its project
  through its channel, as a pod launched from a ticket does.

  The chain is the real one past the spawner seam: the options `dispatch_review/2` hands the
  spawner are the options of a pod double registered where `Fleet.Spawner.pod_info/1` looks, and
  that double answers `:info` with `Fleet.Spawner.Pod`'s own handler. The delegation then resolves
  the pod through its default resolver (`Gate.resolve_identity/1`), and `project_ci_runs` reads
  the CI of that project — never of a `repo` sent on the wire. `project_ci_log` reads a run IN
  that project's repository: a run id of another project yields none of that project's jobs or
  logs, for the producer and for the judge alike.
  """
  # Serial: DispatcherBench reads shared role-token files, and the resolver env is global.
  use ExUnit.Case, async: false

  import Fleet.Pilot.DispatcherBench

  alias Fleet.MCP.PodTools
  alias Fleet.MCP.PodTools.Delegation.Gate
  alias Fleet.Pilot.StepDispatcher

  @repo "lordzurp/lcars-test"

  # Answers `:info` as a live pod does: by `Fleet.Spawner.Pod`'s handler, over the options the
  # dispatch gave the spawner.
  defmodule PodDouble do
    @moduledoc false
    use GenServer

    def start_link({pod_id, role, issue_id, spawn_opts}),
      do: GenServer.start_link(__MODULE__, {pod_id, role, issue_id, spawn_opts})

    @impl true
    def init({pod_id, role, issue_id, spawn_opts}) do
      {:ok, _} = Registry.register(Fleet.Spawner.Registry, pod_id, nil)

      {:ok,
       %{
         pod_id: pod_id,
         issue_id: issue_id,
         cap_profile: %Fleet.CapProfile{
           kind: "CapabilityProfile",
           metadata: %{"name" => role},
           spec: %{}
         },
         opts: spawn_opts,
         conditions: MapSet.new(),
         session_id: nil,
         pod_dir: nil,
         state_fs_path: nil,
         last_error: nil,
         last_result: nil,
         tmux_session: nil
       }}
    end

    @impl true
    def handle_call(:info, from, data) do
      {:keep_state_and_data, [{:reply, ^from, info}]} =
        Fleet.Spawner.Pod.handle_event({:call, from}, :info, :monitoring, data)

      {:reply, info, data}
    end
  end

  defmodule OpsForge do
    @moduledoc false
    @behaviour Fleet.MCP.PodTools.Delegation.OpsForge

    @impl true
    def list_runs(repo, filters, _opts) do
      send(self(), {:list_runs, repo, filters})
      {:ok, %{runs: [], total: 0}}
    end

    # Run 41 is a run of ANOTHER project: only that project's repository has it, with a failed
    # job whose log is the other project's.
    @impl true
    def run_jobs(repo, run, _o) do
      send(self(), {:run_jobs, repo, run})

      if repo == "someone/else" and run == 41,
        do: {:ok, [%{id: 9, name: "their-test", status: "completed", conclusion: "failure"}]},
        else: {:ok, []}
    end

    @impl true
    def job_logs(repo, job, _o) do
      send(self(), {:job_logs, repo, job})
      {:ok, "THE OTHER PROJECT'S LOG"}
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
    def rerun_run(_r, _run, _scope, _o), do: {:error, :unused}
    @impl true
    def remove_label(_r, _n, _l, _o), do: {:error, :unused}
    @impl true
    def post_comment(_r, _n, _b, _o), do: {:error, :unused}
  end

  setup do
    # The default resolver — the spawner's registry — is the one under test.
    Fleet.TestEnv.restore_env_on_exit(:lcars_fleet, :mcp_pod_resolver)
    Application.delete_env(:lcars_fleet, :mcp_pod_resolver)
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_ops_forge, OpsForge)
    :ok
  end

  # The producer's rework: a judge asked for changes on its PR.
  defp rework do
    pr = pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}]})

    opts =
      dispatch_opts(
        forge_opts: [
          _test_verdicts: %{"qualifier" => :changes_requested},
          _test_route: {:ok, {"poc", "build"}}
        ]
      )

    assert {:ok, {:spawned, pod_id, "engineer"}} = StepDispatcher.dispatch_review(pr, opts)
    {pod_id, "engineer"}
  end

  # A judge of the PR: its review is requested.
  defp judge do
    opts = dispatch_opts(forge_opts: [_test_route: {:ok, {"poc", "spec-review"}}])

    assert {:ok, {:spawned, pod_id, "qualifier"}} = StepDispatcher.dispatch_review(pr(), opts)
    {pod_id, "qualifier"}
  end

  # Launch the pod the dispatch asked for, on the very options the spawner received.
  defp launched(dispatch) do
    {pod_id, role} = dispatch.()
    assert_received {:spawned, issue_id, spawn_opts}
    start_supervised!({PodDouble, {pod_id, role, issue_id, spawn_opts}})
    pod_id
  end

  for {name, kind} <- [rework: :rework, judge: :judge] do
    describe "a #{name} pod launched from the PR" do
      test "keeps its PR identity: its id is the one the review cycle derives" do
        pod_id = launched(fn -> dispatch(unquote(kind)) end)

        expected =
          case unquote(kind) do
            :rework -> "lordzurp-lcars-test-engineer"
            :judge -> Fleet.PodId.for_pr(@repo, 6, "qualifier")
          end

        assert pod_id == expected
      end

      test "resolves its project through its channel" do
        pod_id = launched(fn -> dispatch(unquote(kind)) end)

        assert {:ok, %{repo: @repo}} = Gate.resolve_identity(pod_id)
      end

      test "reads its project's CI with project_ci_runs, not a repo sent on the wire" do
        pod_id = launched(fn -> dispatch(unquote(kind)) end)

        assert {:ok, %{content: [%{"text" => txt}]}, _} =
                 PodTools.handle_tool_call(
                   "project_ci_runs",
                   %{"repo" => "someone/else", "status" => "failure"},
                   %{pod_id: pod_id}
                 )

        assert Jason.decode!(txt)["repo"] == @repo
        assert_received {:list_runs, @repo, filters}
        assert filters[:status] == "failure"
        refute_received {:list_runs, "someone/else", _}
      end

      test "reads a run with project_ci_log in its project, never in another project" do
        pod_id = launched(fn -> dispatch(unquote(kind)) end)

        assert {:ok, %{content: [%{"text" => txt}]}, _} =
                 PodTools.handle_tool_call(
                   "project_ci_log",
                   %{"repo" => "someone/else", "run_id" => 41},
                   %{pod_id: pod_id}
                 )

        read = Jason.decode!(txt)
        assert %{"repo" => @repo, "run_id" => 41, "jobs" => [], "logs" => []} = read

        refute txt =~ "THE OTHER PROJECT'S LOG"
        assert_received {:run_jobs, @repo, 41}
        refute_received {:run_jobs, "someone/else", _}
        refute_received {:job_logs, _, _}
      end
    end
  end

  @doc false
  def dispatch(:rework), do: rework()
  def dispatch(:judge), do: judge()
end
