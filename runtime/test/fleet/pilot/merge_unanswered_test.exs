defmodule Fleet.Pilot.MergeUnansweredTest do
  @moduledoc """
  A merge call that gets no answer — `{:transport, %Req.TransportError{reason: :timeout}}`, the
  shape the real client returns — while the forge may have written the merge (asterion PR #80,
  2026-11-29; cyclops PR #649, 2026-11-30: the commit landed on `main`, the PR stayed
  `merged: false`, the rail escalated a branch-protection block).

  Two forge doubles. `StubForge` (DispatcherBench) cannot mark a PR: the routing of an unanswered
  merge is read alone. `MemoryForge` keeps its PR, its base and its ticket between calls, in a
  named agent: a merge it is told to « write » puts the head into the base and still answers the
  timeout, so the base check, the marking, the convergence, the escalation and its lifting are
  played pass after pass — the next pass of the poller included, and `issue_status` after it.

  Serial: the agent's name, role tokens, the worktree sync, the reaper's spawner and the MCP seams
  are global.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Fleet.Pilot.DispatcherBench

  alias Fleet.MCP.PodTools
  alias Fleet.Pilot.Poller
  alias Fleet.Pilot.PollerBench.{StepStubLoader, StepStubSpawner}
  alias Fleet.Pilot.StepDispatcher
  alias Fleet.TestEnv

  @repo "lordzurp/lcars-test"
  @pr 6
  @issue 42
  @head String.duplicate("a", 40)
  @head2 String.duplicate("c", 40)
  @main0 String.duplicate("1", 40)
  @awaits_arch "lcars-awaits-arch"
  @timeout {:error, {:transport, %Req.TransportError{reason: :timeout}}}

  defmodule MemoryForge do
    @moduledoc false
    alias Fleet.Pilot.DispatcherBench.StubForge
    alias Fleet.Pilot.PollerBench.StepStubForge

    @state __MODULE__.State
    @timeout {:error, {:transport, %Req.TransportError{reason: :timeout}}}

    @own [
      get_pull: 3,
      merge_pr: 3,
      branch_head: 3,
      contains_commit: 4,
      mark_pr_merged_manually: 4,
      set_stage: 4,
      close_issue: 3,
      add_label: 4,
      remove_label: 4,
      post_comment: 4,
      list_comments: 3,
      get_issue: 3,
      pr_review_state: 3,
      list_open_issues: 2,
      list_open_pulls: 2,
      list_pulls: 2,
      list_org_repos: 2,
      closed_pulls_since: 3,
      issue_dependencies: 3,
      commit_ci_state: 3,
      system_route: 3,
      get_route: 3,
      set_assignee: 4
    ]

    for {name, arity} <- StubForge.__info__(:functions), {name, arity} not in @own do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(name)(unquote_splicing(args)),
        do: StubForge.unquote(name)(unquote_splicing(args))
    end

    def start!(pid, facts) do
      state = %{
        pid: pid,
        pull: %{
          "number" => 6,
          "state" => "open",
          "merged" => false,
          "mergeable" => true,
          "draft" => false,
          "head" => %{"ref" => "lcars/issue-42-engineer", "sha" => facts.head},
          "base" => %{"ref" => "main"},
          "requested_reviewers" => [%{"login" => "Qualifier"}, %{"login" => "Reviewer"}],
          "assignees" => [%{"login" => "lordzurp"}],
          "labels" => []
        },
        base: facts.base,
        holds: MapSet.new([facts.base]),
        merges: facts.merges,
        mark: Map.get(facts, :mark, :ok),
        issue: %{
          "number" => 42,
          "state" => "open",
          "title" => "la brique",
          "body" => "x",
          "labels" => ["stage/review"]
        },
        comments: %{}
      }

      # Unlinked from the test: a stale agent of an earlier test is stopped first.
      if stale = Process.whereis(@state), do: Agent.stop(stale)
      {:ok, _} = Agent.start(fn -> state end, name: @state)
      :ok
    end

    def state, do: Agent.get(@state, & &1)
    def update(fun), do: Agent.update(@state, fun)
    defp tell(msg), do: send(state().pid, msg)

    # The forge wrote the merge (`:written`): the base moves to a merge commit that holds the head.
    def write_merge do
      update(fn st ->
        merge_commit =
          :crypto.hash(:sha, "merge-#{MapSet.size(st.holds)}") |> Base.encode16(case: :lower)

        head = get_in(st.pull, ["head", "sha"])

        %{
          st
          | base: merge_commit,
            holds: st.holds |> MapSet.put(head) |> MapSet.put(merge_commit)
        }
      end)
    end

    def get_pull(_repo, 6, _opts), do: {:ok, state().pull}
    def get_pull(_repo, n, _opts), do: {:error, {:http, 404, "no PR #{n}"}}

    def merge_pr(_repo, n, _opts) do
      tell({:merge, n})
      {next, rest} = List.pop_at(state().merges, 0, :lost)
      update(&%{&1 | merges: rest})

      case next do
        :written ->
          write_merge()
          @timeout

        :lost ->
          @timeout
      end
    end

    def branch_head(_repo, "main", _opts) do
      tell({:base_read, state().base})
      {:ok, state().base}
    end

    def branch_head(_repo, _feature, _opts), do: {:ok, get_in(state().pull, ["head", "sha"])}

    def contains_commit(_repo, ref, sha, _opts) do
      tell({:contains, ref, sha})
      %{base: base, holds: holds} = state()
      {:ok, ref == base and MapSet.member?(holds, sha)}
    end

    def mark_pr_merged_manually(_repo, n, commit, _opts) do
      tell({:mark, n, commit})

      case state().mark do
        :ok ->
          update(fn st ->
            %{st | pull: Map.merge(st.pull, %{"state" => "closed", "merged" => true})}
          end)

          :ok

        {:error, _} = refused ->
          refused
      end
    end

    def set_stage(_repo, n, stage, _opts) do
      tell({:set_stage, n, stage})

      update_issue(fn issue ->
        kept = Enum.reject(issue["labels"], &String.starts_with?(&1, "stage/"))
        %{issue | "labels" => kept ++ ["stage/" <> stage]}
      end)

      {:ok, :set}
    end

    def close_issue(_repo, n, opts) do
      tell({:close_issue, n, Keyword.get(opts, :closure)})
      update_issue(&%{&1 | "state" => "closed"})
      {:ok, :closed}
    end

    def add_label(_repo, n, label, _opts) do
      tell({:add_label, n, label})
      if n == 42, do: update_issue(&%{&1 | "labels" => Enum.uniq(&1["labels"] ++ [label])})
      {:ok, :added}
    end

    def remove_label(_repo, n, label, _opts) do
      tell({:remove_label, n, label})
      if n == 42, do: update_issue(&%{&1 | "labels" => &1["labels"] -- [label]})
      {:ok, :removed}
    end

    # A dedup signature the thread already carries answers `:already` and posts nothing.
    def post_comment(_repo, n, body, opts) do
      sig = Keyword.get(opts, :dedup_signature)

      if is_binary(sig) and Enum.any?(thread(n), &String.contains?(&1, sig)) do
        {:ok, :already}
      else
        tell({:posted, n, body})
        update(fn st -> %{st | comments: Map.update(st.comments, n, [body], &(&1 ++ [body]))} end)
        {:ok, :posted}
      end
    end

    def list_comments(_repo, n, _opts), do: {:ok, Enum.map(thread(n), &%{"body" => &1})}

    def get_issue(_repo, 42, _opts) do
      issue = state().issue
      {:ok, %{issue | "labels" => Enum.map(issue["labels"], &%{"name" => &1})}}
    end

    def get_issue(_repo, n, _opts), do: {:error, {:http, 404, "no issue #{n}"}}

    def pr_review_state(_repo, _n, opts) do
      {:ok,
       %{
         verdicts: Keyword.get(opts, :_test_verdicts, %{}),
         reviewers: [],
         records: [],
         outcome: :no_jury
       }}
    end

    def list_open_issues(_repo, _opts) do
      issue = state().issue

      if issue["state"] == "open",
        do: {:ok, [%{issue | "labels" => Enum.map(issue["labels"], &%{"name" => &1})}]},
        else: {:ok, []}
    end

    def list_open_pulls(_repo, opts) do
      tell({:listed_pulls, Keyword.get(opts, :assigned_by)})
      pull = state().pull
      if pull["state"] == "open", do: {:ok, [pull]}, else: {:ok, []}
    end

    def list_pulls(_repo, _opts), do: {:ok, [state().pull]}
    def list_org_repos(_org, opts), do: {:ok, [Keyword.fetch!(opts, :_test_repo)]}

    def closed_pulls_since(_repo, _since, _opts) do
      pull = state().pull
      if pull["state"] == "closed", do: {:ok, [pull]}, else: {:ok, []}
    end

    defdelegate issue_dependencies(repo, n, opts), to: StepStubForge
    defdelegate commit_ci_state(repo, sha, opts), to: StepStubForge
    defdelegate set_assignee(repo, n, login, opts), to: StepStubForge
    defdelegate route_from_labels(labels), to: StepStubForge

    def system_route(_repo, _n, _opts), do: :none
    def get_route(_repo, _n, _opts), do: :none

    # The rest of the MCP forge seam (`Delegation.ForgeClient`), for `issue_status`.
    def create_issue(_repo, _title, _body, _opts), do: {:error, :memory_forge_creates_nothing}
    def repo_label_id(_repo, _name, _opts), do: {:error, :memory_forge_has_no_label_ids}
    def parse_feature_branch(head), do: Fleet.Forge.Protocol.parse_feature_branch(head)
    def close_pr(_repo, _n, _opts), do: {:error, :memory_forge_closes_nothing}
    def merged_pr_of_issue(_repo, _n, _opts), do: :none

    def labels, do: state().issue["labels"]

    defp thread(n), do: Map.get(state().comments, n, [])

    defp update_issue(fun), do: update(&%{&1 | issue: fun.(&1.issue)})
  end

  defmodule SpySync do
    @moduledoc false
    def sync(_repo, _branch), do: :ok
  end

  defmodule GonePodSpawner do
    @moduledoc false
    def kill_pod(_pod_id), do: {:error, :not_found}
  end

  defmodule NoJudgeCard do
    @moduledoc false
    def load!(_name),
      do: %{
        "name" => "no-judge",
        "ci" => "ignore",
        "jury" => [],
        "steps" => %{"build" => %{"role" => "engineer", "needs" => []}}
      }
  end

  setup do
    TestEnv.put_env_restoring(:lcars_fleet, :pilot_worktree_sync, SpySync)
    TestEnv.put_env_restoring(:lcars_fleet, :pilot_spawner, GonePodSpawner)
    :ok
  end

  defp drain(acc \\ []) do
    receive do
      msg -> drain([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp merges(msgs), do: for({:merge, n} <- msgs, do: n)
  defp posted(msgs, n), do: for({:posted, ^n, body} <- msgs, do: body)

  # One pass of the PR path, as the poller runs it: the ticket's `lcars-awaits-arch` keeps the PR
  # off dispatch (`awaits_arch_ids`), the PR is the one the forge holds now.
  defp pass do
    awaits = if @awaits_arch in MemoryForge.labels(), do: MapSet.new([@issue]), else: MapSet.new()

    opts =
      dispatch_opts(
        forge_client: MemoryForge,
        awaits_arch_ids: awaits,
        forge_opts: [_test_verdicts: %{"qualifier" => :approved, "reviewer" => :approved}]
      )

    {result, log} =
      with_log(fn -> StepDispatcher.dispatch_review(MemoryForge.state().pull, opts) end)

    {result, drain(), log}
  end

  defp lift do
    MemoryForge.update(fn st ->
      put_in(st.issue["labels"], st.issue["labels"] -- [@awaits_arch])
    end)
  end

  defp timeout_s, do: div(Fleet.Forge.Client.merge_receive_timeout([]), 1000)

  describe "criterion 1 — an unanswered merge is never a protection block" do
    # The routing alone: StubForge cannot mark, so the seal keeps its path and returns the error.
    # Before this ticket each of these went to `:policy` — a re-dispatched judge, a CI rework, or
    # the « branch-protection » escalation.
    for {name, extra} <- [
          {"no CI status, no re-request", []},
          {"a red CI", [_test_ci: :failure]},
          {"a re-requested judge", [_test_rerequested: ["qualifier"]]}
        ] do
      test "the real shape, PR `merged: false` and `mergeable: true`, #{name} → escalated as unanswered" do
        opts =
          dispatch_opts(
            forge_opts:
              [
                _test_verdicts: %{"qualifier" => :approved, "reviewer" => :approved},
                _test_merge_result: @timeout,
                _test_pull: %{
                  "number" => 6,
                  "state" => "open",
                  "draft" => false,
                  "merged" => false,
                  "mergeable" => true,
                  "head" => %{"sha" => @head}
                }
              ] ++ unquote(extra)
          )

        pr = pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}, %{"login" => "Reviewer"}]})

        capture_log(fn ->
          assert {:skipped, {:merge_blocked_escalated, 6}} =
                   StepDispatcher.dispatch_review(pr, opts)
        end)

        assert_received {:merge_blocked_escalation, 42, body}
        assert body =~ "délai dépassé sur la fusion"
        assert body =~ "#{timeout_s()} s"
        assert body =~ "[merge-blocked-escalation:pr-6:merge_unanswered:aaaaaaaa]"
        refute body =~ "branch-protection"
        refute body =~ ":policy"
        refute_received {:spawned, _, _}
        refute_received {:ci_rework_marked, _}
      end
    end

    test "a transport error other than the delay is said as such, never as a protection block" do
      opts =
        dispatch_opts(
          forge_opts: [
            _test_verdicts: %{"qualifier" => :approved, "reviewer" => :approved},
            _test_merge_result: {:error, {:transport, %Req.TransportError{reason: :closed}}},
            _test_pull: %{"number" => 6, "state" => "open", "draft" => false, "mergeable" => true}
          ]
        )

      pr = pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}, %{"login" => "Reviewer"}]})

      capture_log(fn ->
        assert {:skipped, {:merge_blocked_escalated, 6}} =
                 StepDispatcher.dispatch_review(pr, opts)
      end)

      assert_received {:merge_blocked_escalation, 42, body}
      assert body =~ "erreur de transport sur la fusion"
      refute body =~ "branch-protection"
    end

    test "INVERSE TWIN — a refusal with an answer (HTTP 405) keeps its policy routing" do
      opts =
        dispatch_opts(
          forge_opts: [
            _test_verdicts: %{"qualifier" => :approved, "reviewer" => :approved},
            _test_merge_result: {:error, {:http, 405, "Does not have enough approvals"}},
            _test_pull: %{"number" => 6, "state" => "open", "draft" => false, "mergeable" => true},
            _test_rerequested: []
          ]
        )

      pr = pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}, %{"login" => "Reviewer"}]})

      capture_log(fn ->
        assert {:skipped, {:merge_blocked_escalated, 6}} =
                 StepDispatcher.dispatch_review(pr, opts)
      end)

      assert_received {:merge_blocked_escalation, 42, body}
      assert body =~ "branch-protection"
    end
  end

  describe "criteria 2 and 3 — the base holds the head: the PR is marked, the ticket converges" do
    test "#80's shape: the POST times out, the forge wrote it → marked on the base commit, converged, no seal" do
      :ok = MemoryForge.start!(self(), %{head: @head, base: @main0, merges: [:written]})

      {result, msgs, log} = pass()

      assert {:ok, {:merged, @pr}} = result
      assert merges(msgs) == [@pr]

      merged_base = MemoryForge.state().base
      assert merged_base != @main0
      assert {:mark, @pr, merged_base} in msgs
      assert {:contains, merged_base, @head} in msgs
      assert {:set_stage, @issue, "merged"} in msgs
      assert {:close_issue, @issue, :delivered} in msgs

      # No seal comment (the rail cannot prove its POST wrote the commit), no escalation.
      assert posted(msgs, @issue) == []
      refute {:add_label, @issue, @awaits_arch} in msgs
      assert log =~ "ALREADY in `main`"

      # Criterion 3: the forge reads the PR merged, the ticket `merged` with its PR…
      assert %{"merged" => true, "state" => "closed"} = MemoryForge.state().pull
      status = issue_status(@issue)
      assert status["outcome"] == "merged"
      assert %{"number" => @pr, "merged" => true} = status["pr"]

      # …and the poller's next pass makes no merge call for it.
      poll_once()
      msgs = drain()
      assert Enum.any?(msgs, &match?({:listed_pulls, _}, &1))
      assert merges(msgs) == []
      refute Enum.any?(msgs, &match?({:mark, _, _}, &1))
    end

    test "the marking refused: escalated ONCE with the forge's answer, nothing converged" do
      refusal = {:http, 405, %{"message" => "Invalid merge style"}}

      :ok =
        MemoryForge.start!(self(), %{
          head: @head,
          base: @main0,
          merges: [:written],
          mark: {:error, refusal}
        })

      {result, msgs, _log} = pass()

      assert {:skipped, {:merge_blocked_escalated, @pr}} = result
      assert merges(msgs) == [@pr]
      assert [body] = posted(msgs, @issue)
      assert body =~ "la base porte la tête, la PR ne peut pas être marquée fusionnée"
      assert body =~ "Invalid merge style"
      assert body =~ "manually-merged"
      refute Enum.any?(msgs, &match?({:set_stage, _, _}, &1))
      refute Enum.any?(msgs, &match?({:close_issue, _, _}, &1))

      # Lifted, the next pass finds the head in the base before any POST, is refused again: the
      # label comes back, the comment is not repeated, and nothing is merged again.
      lift()
      {result, msgs, _log} = pass()
      assert {:skipped, {:merge_blocked_escalated, @pr}} = result
      assert merges(msgs) == []
      assert posted(msgs, @issue) == []
      assert {:add_label, @issue, @awaits_arch} in msgs
    end
  end

  describe "criterion 5 — the escalation says the cause, and comes back only for a reason" do
    test "head not in the base: escalated once; held while not lifted; one attempt per lifting" do
      :ok =
        MemoryForge.start!(self(), %{head: @head, base: @main0, merges: [:lost, :lost, :lost]})

      # Pass 1: the base read before the POST, the POST, the base read again, the escalation.
      {result, msgs, _log} = pass()
      assert {:skipped, {:merge_blocked_escalated, @pr}} = result
      assert merges(msgs) == [@pr]

      assert [{:contains, @main0, @head}, {:merge, @pr}, {:contains, @main0, @head}] =
               Enum.filter(msgs, &(match?({:contains, _, _}, &1) or match?({:merge, _}, &1)))

      assert [body] = posted(msgs, @issue)
      assert body =~ "délai dépassé sur la fusion"
      assert body =~ "#{timeout_s()} s"
      assert body =~ "vérifie la PR"
      assert body =~ "exactement UNE nouvelle tentative"
      assert body =~ "[merge-blocked-escalation:pr-6:merge_unanswered:aaaaaaaa]"
      refute body =~ "branch-protection"
      assert @awaits_arch in MemoryForge.labels()

      # Not lifted: nothing is tried.
      {result, msgs, _log} = pass()
      assert {:skipped, :awaits_arch} = result
      assert merges(msgs) == []

      # Lifted: exactly one new attempt, preceded by the base check; failing again, the
      # escalation comes back — the label, under the same comment.
      lift()
      {result, msgs, _log} = pass()
      assert {:skipped, {:merge_blocked_escalated, @pr}} = result

      assert [{:contains, @main0, @head}, {:merge, @pr} | _] =
               Enum.filter(msgs, &(match?({:contains, _, _}, &1) or match?({:merge, _}, &1)))

      assert merges(msgs) == [@pr]
      assert posted(msgs, @issue) == []
      assert {:add_label, @issue, @awaits_arch} in msgs

      # A new head: its failure is a new escalation, with its own comment.
      MemoryForge.update(&put_in(&1.pull["head"]["sha"], @head2))
      lift()
      {_result, msgs, _log} = pass()
      assert merges(msgs) == [@pr]
      assert [body] = posted(msgs, @issue)
      assert body =~ "[merge-blocked-escalation:pr-6:merge_unanswered:cccccccc]"
    end

    test "lifted after the forge wrote the merge late: the base check marks it, no POST at all" do
      :ok = MemoryForge.start!(self(), %{head: @head, base: @main0, merges: [:lost]})

      {_result, msgs, _log} = pass()
      assert merges(msgs) == [@pr]
      assert @awaits_arch in MemoryForge.labels()

      # The merge lands after the escalation.
      MemoryForge.write_merge()
      lift()

      {result, msgs, _log} = pass()
      assert {:ok, {:merged, @pr}} = result
      assert merges(msgs) == []
      assert {:mark, @pr, MemoryForge.state().base} in msgs
      assert {:close_issue, @issue, :delivered} in msgs
      assert posted(msgs, @issue) == []
    end
  end

  defp issue_status(n) do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_forge_client, MemoryForge)

    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _pod_id ->
      {:ok, %{role: "architect", repo: @repo}}
    end)

    pod = "pod-arch-#{System.unique_integer([:positive])}"

    {{:ok, %{content: [%{"text" => txt}]}, _}, _log} =
      with_log(fn ->
        PodTools.handle_tool_call("issue_status", %{"number" => n}, %{pod_id: pod})
      end)

    Jason.decode!(txt)
  end

  defp poll_once do
    name = :"P_merge_unanswered_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      Poller.start_link(
        name: name,
        repo: @repo,
        human: "lordzurp",
        start_tick?: false,
        protection_reconciler: fn _repo, _opts -> :ok end,
        forge_client: MemoryForge,
        forge_opts: [_test_repo: @repo],
        loader: StepStubLoader,
        workflow_map_loader: NoJudgeCard,
        spawner: StepStubSpawner,
        architect_keeper: fn _repo, _opts -> {:ok, :stub} end
      )

    capture_log(fn -> Poller.force_poll(name) end)
    GenServer.stop(pid)
  end
end
