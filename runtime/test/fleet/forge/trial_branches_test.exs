defmodule Fleet.Forge.TrialBranchesTest do
  @moduledoc """
  A ticket's trial branches die with it (#471): its live runs are read and returned — the forge
  has no API to cancel them (`.gitea/probes/run-cancel/REPONSES.md`) —, then the branch is deleted;
  nothing of another ticket, nor any feature branch, is touched. The forge and the Actions surface
  are doubles recording every call in the test's mailbox, in order.
  """
  use ExUnit.Case, async: true

  alias Fleet.Forge.TrialBranches

  doctest Fleet.Forge.TrialBranches

  @branches [
    "main",
    "lcars/issue-42-engineer",
    "lcars/trial-42-engineer",
    "lcars/trial-42-architect",
    "lcars/trial-7-engineer",
    "lcars/trial-420-engineer",
    "lcars/lot-trial-42"
  ]

  defmodule Forge do
    def list_branches(_repo, opts) do
      case Keyword.get(opts, :listing) do
        nil ->
          {:ok, Enum.map(Keyword.fetch!(opts, :names), &%{name: &1, sha: "abc", message: ""})}

        other ->
          other
      end
    end

    def delete_branch(_repo, branch, opts) do
      send(self(), {:delete_branch, branch})

      if branch in Keyword.get(opts, :resisting, []),
        do: {:error, {:http, 403, "forbidden"}},
        else: {:ok, :deleted}
    end
  end

  defmodule NoListForge do
    def delete_branch(_repo, branch, _opts) do
      send(self(), {:delete_branch, branch})
      {:ok, :deleted}
    end
  end

  defmodule Actions do
    def list_runs(_repo, filters, opts) do
      send(self(), {:list_runs, filters[:branch]})

      case Keyword.get(opts, :runs_listing) do
        nil ->
          runs = Map.get(Keyword.get(opts, :runs, %{}), filters[:branch], [])
          {:ok, %{runs: runs, total: length(runs)}}

        other ->
          other
      end
    end
  end

  defmodule NoRunsActions do
  end

  defp trace(acc \\ []) do
    receive do
      msg -> trace([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp opts(extra), do: Keyword.merge([names: @branches], extra)

  describe "of_ticket/2" do
    test "only the trial branches of THIS ticket — not 420's for 42, never a feature branch" do
      assert TrialBranches.of_ticket(@branches, 42) == [
               "lcars/trial-42-engineer",
               "lcars/trial-42-architect"
             ]

      assert TrialBranches.of_ticket(@branches, 7) == ["lcars/trial-7-engineer"]
      assert TrialBranches.of_ticket(@branches, 99) == []
    end
  end

  describe "clear_ticket/5" do
    test "reads each trial branch's runs BEFORE deleting it, and returns the live ones" do
      runs = %{
        "lcars/trial-42-engineer" => [
          %{id: 11, status: "queued"},
          %{id: 10, status: "completed"},
          %{id: 12, status: "in_progress"}
        ],
        "lcars/trial-42-architect" => [%{id: 20, status: "waiting"}]
      }

      outcome = TrialBranches.clear_ticket(Forge, Actions, "o/r", 42, opts(runs: runs))
      calls = trace()

      assert outcome.branches_left == []

      assert [r11, r12, r20] = outcome.runs_left
      assert r11 =~ "run 11 (queued) on lcars/trial-42-engineer"
      assert r12 =~ "run 12 (in_progress) on lcars/trial-42-engineer"
      assert r20 =~ "run 20 (queued) on lcars/trial-42-architect"
      assert r11 =~ "no API to cancel"
      refute Enum.any?(outcome.runs_left, &(&1 =~ "run 10 "))

      assert Enum.filter(calls, &match?({:delete_branch, _}, &1)) == [
               {:delete_branch, "lcars/trial-42-engineer"},
               {:delete_branch, "lcars/trial-42-architect"}
             ]

      for branch <- ["lcars/trial-42-engineer", "lcars/trial-42-architect"] do
        assert Enum.find_index(calls, &(&1 == {:list_runs, branch})) <
                 Enum.find_index(calls, &(&1 == {:delete_branch, branch})),
               "les runs de #{branch} lus après sa suppression : #{inspect(calls)}"
      end
    end

    test "no live run, nothing returned: only finished runs on the branch" do
      runs = %{"lcars/trial-42-engineer" => [%{id: 10, status: "completed"}]}

      assert %{branches_left: [], runs_left: []} =
               TrialBranches.clear_ticket(Forge, Actions, "o/r", 42, opts(runs: runs))
    end

    test "another ticket's trial branch, a feature branch, a lot are never touched" do
      TrialBranches.clear_ticket(Forge, Actions, "o/r", 42, opts([]))
      calls = trace()

      for b <- @branches -- ["lcars/trial-42-engineer", "lcars/trial-42-architect"] do
        refute {:delete_branch, b} in calls
        refute {:list_runs, b} in calls
      end
    end

    test "a branch that resists is returned; the branch goes even with a live run on it" do
      runs = %{"lcars/trial-42-engineer" => [%{id: 11, status: "queued"}]}

      outcome =
        TrialBranches.clear_ticket(
          Forge,
          Actions,
          "o/r",
          42,
          opts(runs: runs, resisting: ["lcars/trial-42-architect"])
        )

      assert outcome.branches_left == ["lcars/trial-42-architect"]
      assert [run_left] = outcome.runs_left
      assert run_left =~ "run 11 (queued) on lcars/trial-42-engineer"
      assert {:delete_branch, "lcars/trial-42-engineer"} in trace()
    end

    test "an unreadable run list is reported, and the branch still goes" do
      outcome =
        TrialBranches.clear_ticket(
          Forge,
          Actions,
          "o/r",
          42,
          opts(runs_listing: {:error, :timeout})
        )

      assert outcome.branches_left == []
      assert Enum.all?(outcome.runs_left, &(&1 =~ "runs unreadable"))
      assert length(outcome.runs_left) == 2
      assert {:delete_branch, "lcars/trial-42-engineer"} in trace()
    end

    test "an unreadable branch list touches nothing and says so" do
      outcome =
        TrialBranches.clear_ticket(Forge, Actions, "o/r", 42, listing: {:error, :timeout})

      assert [left] = outcome.branches_left
      assert left =~ "unreadable branch list"
      assert trace() == []
    end

    test "a forge seam without list_branches clears nothing, without error" do
      assert %{branches_left: [], runs_left: []} =
               TrialBranches.clear_ticket(NoListForge, Actions, "o/r", 42, [])

      assert trace() == []
    end

    test "an Actions seam without list_runs still deletes the branches" do
      assert %{branches_left: [], runs_left: []} =
               TrialBranches.clear_ticket(Forge, NoRunsActions, "o/r", 42, opts([]))

      assert {:delete_branch, "lcars/trial-42-engineer"} in trace()
    end
  end
end
