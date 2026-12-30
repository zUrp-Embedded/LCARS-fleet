defmodule Fleet.Pilot.TrialBranchesClosureTest do
  @moduledoc """
  #471 — a ticket's trial branches (`lcars/trial-<N>-*`) die with it, whatever closes it: the seal
  of a merge, a merge found out of band, an exploration's closure, a judge's `abandon` (closed as
  retired by `StepRunCompleter.complete/2`). The runs still queued or running on them are read
  before the branch goes — the forge has no API to cancel them (`.gitea/probes/run-cancel/`), so
  they are logged. The branch an exploration keeps (`lcars/issue-<N>-*`) is never
  touched, nor another ticket's trials, nor anything of a ticket that stays open.

  Forge and Actions are doubles recording each call in the test's mailbox, in order.
  """
  use ExUnit.Case, async: false

  alias Fleet.Pilot.{MergeAndPromote, StepRunCompleter}
  alias Fleet.TestEnv

  @moduletag :tmp_dir

  @repo "fleet/p"
  @branches [
    "main",
    "lcars/issue-42-engineer",
    "lcars/trial-42-engineer",
    "lcars/trial-42-architect",
    # another ticket, open: never touched
    "lcars/trial-7-engineer",
    "lcars/trial-420-engineer"
  ]

  # OkForge (the merge seal's double), plus the branch surface.
  defmodule TrialForge do
    alias Fleet.Pilot.ForgeStubs.OkForge

    defdelegate count_comments_marked(r, n, p, o), to: OkForge
    defdelegate post_comment(r, n, b, o), to: OkForge
    defdelegate merge_pr(r, pr, o), to: OkForge
    defdelegate pr_refs(r, pr, o), to: OkForge
    defdelegate get_route(r, n, o), to: OkForge
    defdelegate pr_review_state(r, n, o), to: OkForge
    defdelegate set_stage(r, n, s, o), to: OkForge

    def close_issue(repo, n, opts) do
      send(self(), {:close_issue, repo, n, opts[:closure]})

      case Process.get(:close_result) do
        nil -> {:ok, :closed}
        other -> other
      end
    end

    def remove_label(_repo, n, label, _opts) do
      send(self(), {:remove_label, n, label})
      {:ok, :removed}
    end

    def stop_stopwatch(_repo, _n, _opts), do: :ok

    def post_route(_repo, n, _map, step, _opts) do
      send(self(), {:post_route, n, step})
      {:ok, :posted}
    end

    def list_branches(_repo, _opts) do
      {:ok, Enum.map(Process.get(:branches), &%{name: &1, sha: "abc", message: ""})}
    end

    def delete_branch(_repo, branch, _opts) do
      send(self(), {:delete_branch, branch})
      {:ok, :deleted}
    end
  end

  defmodule Actions do
    def list_runs(_repo, filters, _opts) do
      send(self(), {:list_runs, filters[:branch]})

      runs =
        case filters[:branch] do
          "lcars/trial-42-engineer" ->
            [%{id: 11, status: "queued"}, %{id: 10, status: "completed"}]

          "lcars/trial-42-architect" ->
            [%{id: 20, status: "in_progress"}]

          "lcars/trial-7-engineer" ->
            [%{id: 70, status: "queued"}]

          _ ->
            []
        end

      {:ok, %{runs: runs, total: length(runs)}}
    end

    # The seal reads whether the head was probed when a jury approved; none here.
    def probed?(_repo, _sha, _opts), do: {:ok, true}
  end

  defmodule StubDeliverable do
    def publish(_opts), do: {:ok, %{commit_sha: "deadbeef", pushed?: true, mode: :git_native}}
  end

  setup %{tmp_dir: tmp} do
    TestEnv.put_env_restoring(:lcars_fleet, :credentials_role_tokens_dir, tmp)
    TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, Actions)

    for role <- ["gatekeeper", "chief", "engineer", "scoper"],
        do: TestEnv.put_role_token!(role, "tok-#{role}")

    Process.put(:branches, @branches)
    :ok
  end

  defp trace(acc \\ []) do
    receive do
      msg -> trace([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The ticket's trials gone, their runs read first; nothing else touched, nothing before the close.
  defp assert_trials_cleared(calls) do
    for branch <- ["lcars/trial-42-engineer", "lcars/trial-42-architect"] do
      read = Enum.find_index(calls, &(&1 == {:list_runs, branch}))
      delete = Enum.find_index(calls, &(&1 == {:delete_branch, branch}))

      assert is_integer(read) and is_integer(delete) and read < delete,
             "#{branch} : ses runs se lisent avant sa suppression : #{inspect(calls)}"
    end

    close = Enum.find_index(calls, &match?({:close_issue, _, 42, _}, &1))
    first = Enum.find_index(calls, &match?({:list_runs, _}, &1))
    assert is_integer(close) and close < first, "rien avant la fermeture : #{inspect(calls)}"

    refute_untouched(calls, ["main", "lcars/trial-7-engineer", "lcars/trial-420-engineer"])
  end

  defp refute_untouched(calls, branches) do
    for b <- branches do
      refute {:delete_branch, b} in calls, "#{b} supprimée : #{inspect(calls)}"
      refute {:list_runs, b} in calls
    end
  end

  describe "a delivered ticket — the merge" do
    test "the seal: closed, then its trial branches cleared — the merged PR's branch is not theirs" do
      assert :ok =
               MergeAndPromote.merge_and_promote(TrialForge, @repo, 7, 42, "engineer", [],
                 base_branch: "main"
               )

      calls = trace()
      assert {:close_issue, @repo, 42, :delivered} in calls
      assert_trials_cleared(calls)
      refute {:delete_branch, "lcars/issue-42-engineer"} in calls
    end

    test "a merge found out of band converges the same way" do
      assert :ok =
               MergeAndPromote.converge_out_of_band_merge(TrialForge, @repo, 7, 42, [],
                 base_branch: "main"
               )

      calls = trace()
      assert {:close_issue, @repo, 42, :delivered} in calls
      assert_trials_cleared(calls)
    end

    test "a close that fails leaves the ticket open — and its trials untouched" do
      Process.put(:close_result, {:error, {:http, 500, "boom"}})

      assert {:error, {:close_after_merge, _}} =
               MergeAndPromote.converge_out_of_band_merge(TrialForge, @repo, 7, 42, [],
                 base_branch: "main"
               )

      calls = trace()
      refute Enum.any?(calls, &match?({:delete_branch, _}, &1))
      refute Enum.any?(calls, &match?({:list_runs, _}, &1))
    end
  end

  describe "an explored ticket" do
    test "closed as explored: its trials go, the branch that carries the PoC stays", %{
      tmp_dir: tmp
    } do
      step_run = %{
        repo: @repo,
        issue_number: 42,
        role: "engineer",
        pr_role: :producer,
        intent: :explore,
        next_assignee: nil,
        workflow_map: "exploration",
        producer_branch: "lcars/issue-42-engineer",
        base_branch: "main",
        deliverable_opts: %{
          mode: :git_native,
          workspace: "/tmp/ws",
          base_sha: "cafe",
          target_branch: "lcars/issue-42-engineer"
        }
      }

      assert {:ok, :explored} =
               StepRunCompleter.complete_pr(step_run,
                 deliverable: StubDeliverable,
                 forge_client: TrialForge,
                 forge_opts: [],
                 ops_root: tmp
               )

      calls = trace()
      assert {:close_issue, @repo, 42, :explored} in calls
      assert_trials_cleared(calls)

      refute {:delete_branch, "lcars/issue-42-engineer"} in calls,
             "la branche d'une exploration porte son livrable : #{inspect(calls)}"
    end
  end

  describe "a ticket closed by a completion" do
    defp verdict_step_run(extra) do
      Map.merge(
        %{
          repo: @repo,
          issue_number: 42,
          role: "scoper",
          deliverable_opts: nil,
          step_run_sha: "gate-abandon",
          next_assignee: nil,
          comment_body: "Verdict du scoper — abandon"
        },
        extra
      )
    end

    test "a judge's abandon closes it as retired: its trials go", _ctx do
      assert {:ok, :completed} =
               StepRunCompleter.complete(verdict_step_run(%{closure: :retired}),
                 forge_client: TrialForge,
                 forge_opts: []
               )

      calls = trace()
      assert {:close_issue, @repo, 42, :retired} in calls
      assert_trials_cleared(calls)
      refute {:delete_branch, "lcars/issue-42-engineer"} in calls
    end

    test "a step that hands over keeps the ticket open: no trial branch is touched", _ctx do
      assert {:ok, :reassigned} =
               StepRunCompleter.complete(verdict_step_run(%{next_assignee: "engineer"}),
                 forge_client: TrialForge,
                 forge_opts: []
               )

      calls = trace()
      refute Enum.any?(calls, &match?({:close_issue, _, _, _}, &1))
      refute Enum.any?(calls, &match?({:delete_branch, _}, &1))
      refute Enum.any?(calls, &match?({:list_runs, _}, &1))
    end
  end
end
