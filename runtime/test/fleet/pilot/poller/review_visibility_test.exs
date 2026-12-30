defmodule Fleet.Pilot.Poller.ReviewVisibilityTest do
  @moduledoc """
  A ticket in review whose fleet PR is outside the poller's human-scoped listing: through full
  polls against a forge double that keeps its issues, PRs and assignees between passes and filters
  the PR listing by assignee as the forge does. A PR without assignee is given the poller's human
  and processed at the next pass, its orphaned lock reclaimed after it; a PR of another human is
  escalated, never reassigned; the ticket stops reaching the dispatch of a step its card lacks.

  Serial: the gatekeeper token directory is global configuration.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Fleet.Forge.PayloadFixture
  alias Fleet.Pilot.Poller
  alias Fleet.Pilot.PollerBench.{StepStubLoader, StepStubSpawner}

  @moduletag :tmp_dir

  @human "lordzurp"
  @issue 42
  @pr 7
  @in_flight "lcars-in-flight"
  @awaits_arch "lcars-awaits-arch"

  # The forge's state lives in an Agent named by the options, so that what one pass writes (an
  # assignee, a label) is what the next pass reads. The rest is the shared stub's.
  defmodule VisibilityForge do
    @moduledoc false
    alias Fleet.Forge.Payload
    alias Fleet.Pilot.PollerBench.StepStubForge

    defdelegate list_org_repos(org, opts), to: StepStubForge
    defdelegate issue_dependencies(repo, n, opts), to: StepStubForge
    defdelegate get_pull(repo, n, opts), to: StepStubForge
    defdelegate commit_ci_state(repo, sha, opts), to: StepStubForge
    defdelegate start_stopwatch(repo, n, opts), to: StepStubForge
    defdelegate stop_stopwatch(repo, n, opts), to: StepStubForge
    defdelegate route_from_labels(labels), to: StepStubForge
    defdelegate get_predecessor_result(repo, n, opts), to: StepStubForge
    defdelegate get_issue(repo, n, opts), to: StepStubForge
    defdelegate pr_review_verdicts(repo, n, opts), to: StepStubForge
    defdelegate pr_review_state(repo, n, opts), to: StepStubForge
    defdelegate request_review(repo, n, reviewers, opts), to: StepStubForge
    defdelegate count_change_request_rounds(repo, n, opts), to: StepStubForge
    defdelegate post_route(repo, n, map, step, opts), to: StepStubForge

    def list_open_issues(_repo, opts), do: {:ok, state(opts).issues}

    # Filtered by assignee, as the forge's `assigned_by`.
    def list_open_pulls(_repo, opts) do
      scope = Keyword.get(opts, :assigned_by)
      tell(opts, {:listed_pulls, scope})
      pulls = state(opts).pulls

      if scope,
        do: {:ok, Enum.filter(pulls, &(scope in Payload.assignee_logins(&1)))},
        else: {:ok, pulls}
    end

    def set_assignee(_repo, n, login, opts) do
      tell(opts, {:set_assignee, n, login})
      update(opts, n, &Map.put(&1, "assignees", [%{"login" => login}]))
      {:ok, :set}
    end

    def add_label(_repo, n, label, opts) do
      tell(opts, {:add_label, n, label})
      update(opts, n, &labels(&1, fn names -> Enum.uniq(names ++ [label]) end))
      {:ok, :added}
    end

    def remove_label(_repo, n, label, opts) do
      tell(opts, {:remove_label, n, label})
      update(opts, n, &labels(&1, fn names -> names -- [label] end))
      {:ok, :removed}
    end

    def post_comment(_repo, n, body, opts) do
      tell(opts, {:comment, n, body})
      {:ok, :posted}
    end

    # The system wrote every route these fixtures carry.
    def system_route(_repo, n, opts) do
      case Enum.find(state(opts).issues, &(&1["number"] == n)) do
        %{"labels" => labels} -> route_from_labels(labels)
        _ -> :none
      end
    end

    def get_route(repo, n, opts), do: system_route(repo, n, opts)

    defp state(opts), do: Agent.get(Keyword.fetch!(opts, :_test_agent), & &1)
    defp tell(opts, msg), do: send(Keyword.fetch!(opts, :_test_pid), msg)

    defp update(opts, n, fun) do
      Agent.update(Keyword.fetch!(opts, :_test_agent), fn st ->
        %{issues: touch(st.issues, n, fun), pulls: touch(st.pulls, n, fun)}
      end)
    end

    defp touch(items, n, fun) do
      Enum.map(items, fn item ->
        if item["number"] == n, do: fun.(item), else: item
      end)
    end

    defp labels(item, fun) do
      names = fun.(Payload.label_names(item))
      Map.put(item, "labels", Enum.map(names, &%{"name" => &1}))
    end
  end

  # The card of the incident (#324): a brief gate, then a build — no `review` step.
  defmodule BriefGateLoader do
    @moduledoc false
    def load!("brief-gate") do
      %{
        "name" => "brief-gate",
        "ci" => "ignore",
        "steps" => %{
          "brief-review" => %{"role" => "qualifier", "needs" => []},
          "build" => %{"role" => "engineer", "needs" => ["brief-review"]}
        }
      }
    end
  end

  setup %{tmp_dir: tmp} do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :credentials_role_tokens_dir, tmp)
    Fleet.TestEnv.put_role_token!("gatekeeper", "tok-gatekeeper")
    :ok
  end

  defp review_ticket(extra_labels \\ []) do
    PayloadFixture.issue(
      number: @issue,
      body: "x",
      label_names: ["wfmap/brief-gate", "stage/review"] ++ extra_labels,
      assignee_logins: [@human]
    )
  end

  defp fleet_pr(assignees, labels \\ []) do
    %{
      "number" => @pr,
      "state" => "open",
      "assignees" => Enum.map(assignees, &%{"login" => &1}),
      "head" => %{"ref" => "lcars/issue-#{@issue}-engineer"},
      "requested_reviewers" => [%{"login" => "qualifier"}],
      "labels" => Enum.map(labels, &%{"name" => &1})
    }
  end

  defp start_poller(issues, pulls) do
    {:ok, agent} = Agent.start_link(fn -> %{issues: issues, pulls: pulls} end)
    name = :"P_visibility_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      Poller.start_link(
        name: name,
        repo: "lordzurp/lcars-test",
        human: @human,
        start_tick?: false,
        protection_reconciler: fn _repo, _opts -> :ok end,
        forge_client: VisibilityForge,
        forge_opts: [_test_agent: agent, _test_pid: self()],
        loader: StepStubLoader,
        workflow_map_loader: BriefGateLoader,
        spawner: StepStubSpawner,
        architect_keeper: fn _repo, _opts -> {:ok, :stub} end
      )

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    name
  end

  defp drain(acc \\ []) do
    receive do
      msg -> drain([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "a review PR without assignee (criterion 2, first case)" do
    test "is assigned to the poller's human, told to the architect's feed, and processed at the next pass" do
      :ok = Fleet.EventRouter.Bus.subscribe()
      name = start_poller([review_ticket()], [fleet_pr([])])

      # Pass 1: the scoped listing misses the PR; the ticket's repair assigns it, and the ticket
      # is held off producer dispatch as an open-PR ticket.
      assert %{dispatched: 0, errors: 0} = Poller.force_poll(name)
      assert_received {:listed_pulls, @human}
      assert_received {:listed_pulls, nil}
      assert_received {:set_assignee, @pr, @human}

      assert_receive %Fleet.Event{
        type: :"pr.reassigned",
        payload: %{"repo" => "lordzurp/lcars-test", "number" => @issue, "pr" => @pr} = payload
      }

      assert payload["human"] == @human
      refute_received {:add_label, @issue, @awaits_arch}

      # Pass 2: the PR is listed and its requested judge is dispatched; nothing more is repaired.
      _ = drain()
      assert %{dispatched: 1, errors: 0} = Poller.force_poll(name)
      refute_received {:listed_pulls, nil}
      refute_received {:set_assignee, _, _}
    end
  end

  describe "a review PR assigned to another human (criterion 2, second case)" do
    test "escalates the ticket to its architect with the cause, and reassigns nothing" do
      name = start_poller([review_ticket()], [fleet_pr(["someone-else"])])

      assert %{errors: 0} = Poller.force_poll(name)
      refute_received {:set_assignee, _, _}
      assert_received {:add_label, @issue, @awaits_arch}
      assert_received {:comment, @issue, body}
      assert body =~ "PR ##{@pr}"
      assert body =~ "`someone-else`"
      assert body =~ "`#{@human}`"

      # The ticket now awaits its architect: no new unscoped read, no second escalation.
      _ = drain()
      Poller.force_poll(name)
      refute_received {:listed_pulls, nil}
      refute_received {:add_label, @issue, @awaits_arch}
      refute_received {:set_assignee, _, _}
    end
  end

  describe "the noise of a review ticket whose PR is out of sight (criterion 3)" do
    test "no pass writes the workflow_map_step_unknown warning once the PR exists" do
      name = start_poller([review_ticket()], [fleet_pr([])])

      log =
        capture_log(fn ->
          Poller.force_poll(name)
          Poller.force_poll(name)
          Poller.force_poll(name)
        end)

      refute log =~ "workflow_map_step_unknown"
    end

    test "control: the same ticket with NO open PR still reaches that warning (the fixture bites)" do
      name = start_poller([review_ticket()], [])

      log = capture_log(fn -> Poller.force_poll(name) end)

      assert log =~ "workflow_map_step_unknown"
    end
  end

  describe "the orphaned lock of a repaired PR (criterion 4)" do
    test "is reclaimed by the reconciliation once the PR is back in the listing" do
      name = start_poller([review_ticket()], [fleet_pr([], [@in_flight])])

      # Pass 1: repair. The PR is not listed yet, nothing to reconcile on it.
      Poller.force_poll(name)
      assert_received {:set_assignee, @pr, @human}
      refute_received {:remove_label, @pr, _}

      # Pass 2: listed, its lock with no pod is a suspect; pass 3 confirms and reclaims it.
      Poller.force_poll(name)
      refute_received {:remove_label, @pr, _}

      Poller.force_poll(name)
      assert_received {:remove_label, @pr, @in_flight}
    end
  end
end
