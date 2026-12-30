defmodule Fleet.Pilot.Poller.MergedReviewTest do
  @moduledoc """
  A ticket left open in `stage/review` after its fleet PR was merged — the projection after the
  merge cut by forge timeouts and a shutdown (zurp-o-matic #32, 2026-11-30). Against a forge
  double that keeps its issues and PRs between calls: the merge itself, interrupted as on the
  30/11, then a fresh process standing for the restarted runtime; and full poller passes, where
  the ticket is converged at the tick that sees it, whether the merge deleted its branch or not.
  A PR still open, or closed without merge, leaves the ticket alone; no seal comment is ever posted.

  Serial: role tokens, the worktree sync and the reaper's spawner are global configuration.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Fleet.Forge.PayloadFixture
  alias Fleet.Pilot.MergeAndPromote
  alias Fleet.Pilot.Poller
  alias Fleet.Pilot.Poller.MergedReview
  alias Fleet.Pilot.PollerBench.{StepStubLoader, StepStubSpawner}
  alias Fleet.Pilot.StepRunCompleter.Texts
  alias Fleet.TestEnv

  @moduletag :tmp_dir

  @human "lordzurp"
  @repo "lordzurp/lcars-test"
  @issue 42
  @pr 7
  @created "2026-11-30T09:00:00Z"
  @in_flight "lcars-in-flight"
  @awaits_arch "lcars-awaits-arch"

  defmodule MergedForge do
    @moduledoc false
    alias Fleet.Forge.Payload
    alias Fleet.Pilot.PollerBench.StepStubForge

    defdelegate issue_dependencies(repo, n, opts), to: StepStubForge
    defdelegate commit_ci_state(repo, sha, opts), to: StepStubForge
    defdelegate start_stopwatch(repo, n, opts), to: StepStubForge
    defdelegate stop_stopwatch(repo, n, opts), to: StepStubForge
    defdelegate route_from_labels(labels), to: StepStubForge
    defdelegate get_predecessor_result(repo, n, opts), to: StepStubForge
    defdelegate pr_review_verdicts(repo, n, opts), to: StepStubForge
    defdelegate request_review(repo, n, reviewers, opts), to: StepStubForge
    defdelegate count_change_request_rounds(repo, n, opts), to: StepStubForge
    defdelegate post_route(repo, n, map, step, opts), to: StepStubForge

    def list_org_repos(_org, opts), do: {:ok, [Keyword.fetch!(opts, :_test_repo)]}

    def list_open_issues(_repo, opts),
      do: {:ok, Enum.filter(state(opts).issues, &(&1["state"] == "open"))}

    # Filtered by assignee, as the forge's `assigned_by`.
    def list_open_pulls(_repo, opts) do
      scope = Keyword.get(opts, :assigned_by)
      tell(opts, {:listed_pulls, scope})
      open = Enum.filter(state(opts).pulls, &(&1["state"] == "open"))

      if scope,
        do: {:ok, Enum.filter(open, &(scope in Payload.assignee_logins(&1)))},
        else: {:ok, open}
    end

    def closed_pulls_since(_repo, since, opts) do
      tell(opts, {:closed_read, since, Keyword.get(opts, :assigned_by)})
      {:ok, Enum.filter(state(opts).pulls, &(&1["state"] == "closed"))}
    end

    def get_pull(_repo, n, opts) do
      case Enum.find(state(opts).pulls, &(&1["number"] == n)) do
        nil -> {:error, {:http, 404, "not found"}}
        pr -> {:ok, pr}
      end
    end

    def get_issue(_repo, n, opts) do
      case Enum.find(state(opts).issues, &(&1["number"] == n)) do
        nil -> {:error, {:http, 404, "not found"}}
        issue -> {:ok, issue}
      end
    end

    # The merge lands, and the forge deletes the head branch after it.
    def merge_pr(_repo, n, opts) do
      tell(opts, {:merge, n})

      update(opts, :pulls, n, fn pr ->
        pr
        |> Map.merge(%{"state" => "closed", "merged" => true})
        |> put_in(["head", "ref"], "refs/pull/#{n}/head")
      end)

      :ok
    end

    def pr_review_state(_repo, _n, _opts),
      do: {:ok, %{verdicts: %{}, reviewers: [], outcome: :no_jury}}

    def count_comments_marked(_repo, _n, _prefix, _opts), do: {:ok, 0}

    def post_comment(_repo, n, body, opts) do
      tell(opts, {:comment, n, body})
      if flaky?(opts), do: {:error, :timeout}, else: {:ok, :posted}
    end

    def set_stage(_repo, n, stage, opts) do
      tell(opts, {:set_stage, n, stage})

      if flaky?(opts) do
        {:error, :timeout}
      else
        update(opts, :issues, n, fn issue ->
          kept = Enum.reject(Payload.label_names(issue), &String.starts_with?(&1, "stage/"))
          Map.put(issue, "labels", Enum.map(kept ++ ["stage/" <> stage], &%{"name" => &1}))
        end)

        {:ok, :set}
      end
    end

    def close_issue(_repo, n, opts) do
      tell(opts, {:close_issue, n, Keyword.get(opts, :closure)})

      if flaky?(opts) do
        {:error, :timeout}
      else
        update(opts, :issues, n, &Map.put(&1, "state", "closed"))
        {:ok, :closed}
      end
    end

    def add_label(_repo, n, label, opts) do
      tell(opts, {:add_label, n, label})
      {:ok, :added}
    end

    def remove_label(_repo, n, label, opts) do
      tell(opts, {:remove_label, n, label})
      {:ok, :removed}
    end

    def set_assignee(_repo, n, login, opts) do
      tell(opts, {:set_assignee, n, login})
      {:ok, :set}
    end

    # The system wrote every route these fixtures carry.
    def system_route(_repo, n, opts) do
      case Enum.find(state(opts).issues, &(&1["number"] == n)) do
        %{"labels" => labels} -> route_from_labels(labels)
        _ -> :none
      end
    end

    def get_route(repo, n, opts), do: system_route(repo, n, opts)

    defp flaky?(opts), do: state(opts).flaky
    defp state(opts), do: Agent.get(Keyword.fetch!(opts, :_test_agent), & &1)
    defp tell(opts, msg), do: send(Keyword.fetch!(opts, :_test_pid), msg)

    defp update(opts, key, n, fun) do
      Agent.update(Keyword.fetch!(opts, :_test_agent), fn st ->
        Map.update!(st, key, &touch(&1, n, fun))
      end)
    end

    defp touch(items, n, fun),
      do: Enum.map(items, fn item -> if item["number"] == n, do: fun.(item), else: item end)
  end

  # The card of the incidents: no `review` step, so a review ticket reaching dispatch is skipped.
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

  defmodule FailingClosedRead do
    @moduledoc false
    def closed_pulls_since(_repo, _since, opts) do
      send(Keyword.fetch!(opts, :_test_pid), :closed_read_failed)
      {:error, :timeout}
    end
  end

  defmodule SpySync do
    @moduledoc false
    def sync(_repo, _branch), do: :ok
  end

  defmodule GonePodSpawner do
    @moduledoc false
    def kill_pod(_pod_id), do: {:error, :not_found}
  end

  setup %{tmp_dir: tmp} do
    TestEnv.put_env_restoring(:lcars_fleet, :credentials_role_tokens_dir, tmp)
    TestEnv.put_env_restoring(:lcars_fleet, :pilot_worktree_sync, SpySync)
    TestEnv.put_env_restoring(:lcars_fleet, :pilot_spawner, GonePodSpawner)
    TestEnv.put_role_token!("gatekeeper", "tok-gatekeeper")
    TestEnv.put_role_token!("chief", "tok-chief")
    :ok
  end

  defp review_ticket(extra_labels \\ []) do
    PayloadFixture.issue(
      number: @issue,
      state: "open",
      body: "x",
      created_at: @created,
      label_names: ["wfmap/brief-gate", "stage/review"] ++ extra_labels,
      assignee_logins: [@human]
    )
  end

  # The capture's head.label names another ticket: every PR here carries its own (as the forge
  # keeps it after the branch is deleted), or none with `head_label: nil`.
  defp fleet_pr(number, facts) do
    {label, facts} = Keyword.pop(facts, :head_label, "lcars/issue-#{@issue}-engineer")

    base = [
      number: number,
      state: "closed",
      merged: false,
      head_ref: "lcars/issue-#{@issue}-engineer",
      base_ref: "main",
      body: Texts.pr_body(@issue, "engineer", true),
      updated_at: "2026-11-30T11:31:47Z",
      assignee_logins: [@human]
    ]

    pr = PayloadFixture.pull(base ++ facts)

    if label,
      do: put_in(pr, ["head", "label"], label),
      else: update_in(pr, ["head"], &Map.delete(&1, "label"))
  end

  defp merged_pr(facts \\ []), do: fleet_pr(@pr, [merged: true] ++ facts)

  # Open, listed, a judge requested: the PR path takes it as in any review.
  defp open_pr(number, facts \\ []) do
    number
    |> fleet_pr([state: "open"] ++ facts)
    |> Map.put("requested_reviewers", [%{"login" => "qualifier"}])
  end

  # As the forge answers once the merge deleted the branch: head.ref rewritten, head.label kept.
  defp deleted_branch, do: [head_ref: "refs/pull/#{@pr}/head"]

  defp forge(issues, pulls, repo \\ @repo) do
    {:ok, agent} = Agent.start_link(fn -> %{issues: issues, pulls: pulls, flaky: false} end)
    {agent, [_test_agent: agent, _test_pid: self(), _test_repo: repo]}
  end

  defp issue_state(agent, n),
    do: Agent.get(agent, fn st -> Enum.find(st.issues, &(&1["number"] == n)) end)

  defp start_poller(forge_opts) do
    name = :"P_merged_review_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      Poller.start_link(
        name: name,
        repo: Keyword.fetch!(forge_opts, :_test_repo),
        human: @human,
        start_tick?: false,
        protection_reconciler: fn _repo, _opts -> :ok end,
        forge_client: MergedForge,
        forge_opts: forge_opts,
        loader: StepStubLoader,
        workflow_map_loader: BriefGateLoader,
        spawner: StepStubSpawner,
        architect_keeper: fn _repo, _opts -> {:ok, :stub} end
      )

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    {name, pid}
  end

  defp drain(acc \\ []) do
    receive do
      msg -> drain([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp comments(msgs), do: for({:comment, n, _body} <- msgs, do: n)

  describe "the merge interrupted after the forge merged, then a restart (criteria 1 and 4)" do
    test "the restarted runtime converges the ticket at its first pass, without a seal comment" do
      repo = "fleet/myproj"
      {agent, opts} = forge([review_ticket()], [open_pr(@pr)], repo)

      # The 30/11: the merge lands, then every write after it times out — seal comment,
      # stage/merged, close. Nothing in the rail replays them.
      Agent.update(agent, &Map.put(&1, :flaky, true))

      log =
        capture_log(fn ->
          assert {:error, {:close_after_merge, _}} =
                   MergeAndPromote.merge_and_promote(
                     MergedForge,
                     repo,
                     @pr,
                     @issue,
                     "engineer",
                     opts,
                     base_branch: "main"
                   )
        end)

      assert log =~ "stage/merged projection attempt 1/3 FAILED"
      assert_received {:merge, @pr}
      assert %{"state" => "open"} = ticket = issue_state(agent, @issue)
      assert "stage/review" in Fleet.Forge.Payload.label_names(ticket)
      assert {:ok, %{"merged" => true}} = MergedForge.get_pull(repo, @pr, opts)

      # The runtime restarts: a new process, nothing remembered, a forge that answers again.
      _ = drain()
      Agent.update(agent, &Map.put(&1, :flaky, false))
      seams = %MergedReview.Seams{forge: MergedForge, repo: repo, forge_opts: opts}
      {:ok, issues} = MergedForge.list_open_issues(repo, opts)

      restarted = Task.async(fn -> MergedReview.converge(issues, MapSet.new(), seams) end)
      converged = Task.await(restarted)

      assert converged == MapSet.new([@issue])
      msgs = drain()
      assert {:set_stage, @issue, "merged"} in msgs
      assert {:close_issue, @issue, :delivered} in msgs
      assert comments(msgs) == []
      refute Enum.any?(msgs, &match?({:merge, _}, &1))
      assert %{"state" => "closed"} = issue_state(agent, @issue)
    end
  end

  describe "a full pass on a ticket whose fleet PR is merged (criteria 1, 2 and 4)" do
    test "head branch deleted (head.ref = refs/pull/<n>/head): converged at the tick, never dispatched" do
      {agent, opts} = forge([review_ticket()], [merged_pr(deleted_branch())])
      {name, _pid} = start_poller(opts)

      log = capture_log(fn -> assert %{errors: 0} = Poller.force_poll(name) end)

      msgs = drain()
      assert {:closed_read, since, nil} = Enum.find(msgs, &match?({:closed_read, _, _}, &1))
      assert DateTime.compare(since, ~U[2026-11-30 09:00:00Z]) == :eq
      assert {:set_stage, @issue, "merged"} in msgs
      assert {:close_issue, @issue, :delivered} in msgs
      assert comments(msgs) == []
      refute Enum.any?(msgs, &match?({:merge, _}, &1))
      assert %{"state" => "closed"} = issue_state(agent, @issue)
      refute log =~ "workflow_map_step_unknown"

      # Closed, the ticket is no longer listed: nothing is read nor written again.
      Poller.force_poll(name)
      msgs = drain()
      refute Enum.any?(msgs, &match?({:closed_read, _, _}, &1))
      refute Enum.any?(msgs, &match?({:set_stage, _, _}, &1))
    end

    test "branch name gone from head.label too: the ticket is read from the body the rail wrote" do
      pr = merged_pr(deleted_branch() ++ [head_label: nil])
      {agent, opts} = forge([review_ticket()], [pr])
      {name, _pid} = start_poller(opts)

      Poller.force_poll(name)

      assert {:close_issue, @issue, :delivered} in drain()
      assert %{"state" => "closed"} = issue_state(agent, @issue)
    end

    test "no link left (no branch name, a body the rail did not write): not converged" do
      pr = merged_pr(deleted_branch() ++ [head_label: nil, body: "corps réécrit à la main"])
      {agent, opts} = forge([review_ticket()], [pr])
      {name, _pid} = start_poller(opts)

      capture_log(fn -> Poller.force_poll(name) end)

      refute Enum.any?(drain(), &match?({:close_issue, _, _}, &1))
      assert %{"state" => "open"} = issue_state(agent, @issue)
    end

    test "head branch still there: converged the same way" do
      {agent, opts} = forge([review_ticket()], [merged_pr()])
      {name, _pid} = start_poller(opts)

      Poller.force_poll(name)

      msgs = drain()
      assert {:set_stage, @issue, "merged"} in msgs
      assert {:close_issue, @issue, :delivered} in msgs
      assert comments(msgs) == []
      assert %{"state" => "closed"} = issue_state(agent, @issue)
    end

    test "a ticket awaiting its architect (a merge taken for a refusal, #456) is converged too" do
      {agent, opts} = forge([review_ticket([@awaits_arch])], [merged_pr(deleted_branch())])
      {name, _pid} = start_poller(opts)

      Poller.force_poll(name)

      assert {:close_issue, @issue, :delivered} in drain()
      assert %{"state" => "closed"} = issue_state(agent, @issue)
    end

    test "a ticket seen with an open PR is converged at the very next tick once that PR is merged" do
      {agent, opts} = forge([review_ticket()], [fleet_pr(5, [])])
      {name, _pid} = start_poller(opts)

      # Its earlier PR was closed without merge: looked at, nothing merged, remembered.
      capture_log(fn -> Poller.force_poll(name) end)
      assert Enum.any?(drain(), &match?({:closed_read, _, _}, &1))

      # A new PR is opened and listed: what the ticket had is forgotten.
      Agent.update(agent, fn st ->
        %{st | pulls: st.pulls ++ [open_pr(@pr)]}
      end)

      capture_log(fn -> Poller.force_poll(name) end)
      _ = drain()

      # It is merged, the projection lost: the next tick converges, the memory does not hold it.
      Agent.update(agent, fn st ->
        %{st | pulls: [fleet_pr(5, []), merged_pr(deleted_branch())]}
      end)

      Poller.force_poll(name)
      assert {:close_issue, @issue, :delivered} in drain()
      assert %{"state" => "closed"} = issue_state(agent, @issue)
    end
  end

  describe "a ticket whose PR is not merged is not touched (criterion 3)" do
    test "its PR open: not a candidate, no closed PR read, nothing written" do
      {agent, opts} = forge([review_ticket()], [open_pr(@pr)])
      {name, _pid} = start_poller(opts)

      capture_log(fn -> Poller.force_poll(name) end)

      msgs = drain()
      refute Enum.any?(msgs, &match?({:closed_read, _, _}, &1))
      refute Enum.any?(msgs, &match?({:set_stage, _, _}, &1))
      refute Enum.any?(msgs, &match?({:close_issue, _, _}, &1))
      assert %{"state" => "open"} = issue_state(agent, @issue)
    end

    test "its PR closed without merge: untouched, and not read again at every tick" do
      {agent, opts} = forge([review_ticket()], [fleet_pr(@pr, [])])
      {name, _pid} = start_poller(opts)

      log = capture_log(fn -> Poller.force_poll(name) end)

      msgs = drain()
      assert Enum.any?(msgs, &match?({:closed_read, _, _}, &1))
      refute Enum.any?(msgs, &match?({:set_stage, _, _}, &1))
      refute Enum.any?(msgs, &match?({:close_issue, _, _}, &1))
      assert %{"state" => "open"} = issue_state(agent, @issue)
      # The ticket still reaches its dispatch, as before this convergence existed.
      assert log =~ "workflow_map_step_unknown"

      capture_log(fn -> Poller.force_poll(name) end)
      refute Enum.any?(drain(), &match?({:closed_read, _, _}, &1))
    end

    test "an older PR merged, the latest closed without merge: untouched" do
      {agent, opts} = forge([review_ticket()], [merged_pr(deleted_branch()), fleet_pr(9, [])])
      {name, _pid} = start_poller(opts)

      capture_log(fn -> Poller.force_poll(name) end)

      msgs = drain()
      refute Enum.any?(msgs, &match?({:close_issue, _, _}, &1))
      assert %{"state" => "open"} = issue_state(agent, @issue)
    end

    test "a merged PR, but another fleet PR of the ticket still open outside the listing: untouched" do
      foreign_open = open_pr(9, assignee_logins: ["someone-else"])

      {agent, opts} =
        forge([review_ticket([@awaits_arch])], [merged_pr(deleted_branch()), foreign_open])

      {name, _pid} = start_poller(opts)

      capture_log(fn -> Poller.force_poll(name) end)

      msgs = drain()
      assert {:listed_pulls, nil} in msgs
      refute Enum.any?(msgs, &match?({:close_issue, _, _}, &1))
      assert %{"state" => "open"} = issue_state(agent, @issue)
    end

    test "a locked ticket (a rail still at work on it) is not a candidate: no closed PR read" do
      {agent, opts} = forge([review_ticket([@in_flight])], [merged_pr(deleted_branch())])

      seams = %MergedReview.Seams{forge: MergedForge, repo: @repo, forge_opts: opts}
      {:ok, issues} = MergedForge.list_open_issues(@repo, opts)

      assert MergedReview.converge(issues, MapSet.new(), seams) == MapSet.new()
      refute Enum.any?(drain(), &match?({:closed_read, _, _}, &1))
      assert %{"state" => "open"} = issue_state(agent, @issue)
    end
  end

  describe "the forge's load" do
    test "no review ticket without an open PR: no closed PR is read" do
      {_agent, opts} = forge([review_ticket()], [merged_pr(deleted_branch())])
      seams = %MergedReview.Seams{forge: MergedForge, repo: @repo, forge_opts: opts}
      {:ok, issues} = MergedForge.list_open_issues(@repo, opts)

      # The ticket's PR is in this pass's sight: no candidate.
      assert MergedReview.converge(issues, MapSet.new([@issue]), seams) == MapSet.new()
      assert drain() == []
    end

    test "a closed-PR read that fails remembers nothing: the next pass reads again" do
      {_agent, opts} = forge([review_ticket()], [])

      seams = %MergedReview.Seams{forge: FailingClosedRead, repo: @repo, forge_opts: opts}
      {:ok, issues} = MergedForge.list_open_issues(@repo, opts)

      capture_log(fn ->
        assert MergedReview.converge(issues, MapSet.new(), seams) == MapSet.new()
        assert MergedReview.converge(issues, MapSet.new(), seams) == MapSet.new()
      end)

      assert drain() == [:closed_read_failed, :closed_read_failed]
    end
  end
end
