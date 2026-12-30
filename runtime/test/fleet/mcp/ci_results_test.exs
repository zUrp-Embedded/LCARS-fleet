defmodule Fleet.MCP.PodTools.CiResultsTest do
  @moduledoc """
  What a judge reads of the CI: verdict for the judged head, runs with their outcome, the end of the
  log of each failed run, probe runs left out. Run payloads start from the real capture
  (test/fixtures/forge/action_run.json) and override only the fields a case is about.
  """
  use ExUnit.Case, async: false

  alias Fleet.MCP.PodTools.CiResults

  @capture Path.expand("../../fixtures/forge/action_run.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()
  @external_resource Path.expand("../../fixtures/forge/action_run.json", __DIR__)

  def capture, do: @capture

  @doc "A completed run of the capture on `sha`, overriding only what a case is about."
  def run(id, sha, path, event, conclusion \\ "success") do
    %{
      @capture
      | "id" => id,
        "head_sha" => sha,
        "path" => path,
        "event" => event,
        "status" => "completed",
        "conclusion" => conclusion
    }
  end

  defmodule Forge do
    @moduledoc false
    def repo_full_name(_id, _opts), do: {:ok, "fleet/chifoumi"}

    def pr_refs(_repo, 5, _opts),
      do:
        {:ok,
         %{base_ref: "main", base_sha: "b", head_ref: "lcars/issue-3-engineer", head_sha: "h5"}}

    def pr_refs(_repo, n, _opts) when n in 6..11,
      do: {:ok, %{base_ref: "main", base_sha: "b", head_ref: "lcars/#{n}", head_sha: "h#{n}"}}

    def commit_ci_report(_repo, "h5", _opts), do: {:ok, {:failure, ["CI / build", "CI / test"]}}

    # h6: green from a recognised essay — the system posted its statuses, no PR run.
    def commit_ci_report(_repo, "h6", _opts),
      do: {:ok, {:success, ["CI / gates (workflow_dispatch)"]}}

    # h7: green from the PR's own run, though a green essay sits on the same sha.
    def commit_ci_report(_repo, "h7", _opts),
      do: {:ok, {:success, ["CI / gates (pull_request)"]}}

    # h8: red — the essay's statuses are green, another check of the head is not.
    def commit_ci_report(_repo, "h8", _opts),
      do: {:ok, {:failure, ["CI / gates (workflow_dispatch)", "lint / check (push)"]}}

    # h9: dispatched statuses green, but the latest essay on the sha is red: TrialProof's rule.
    def commit_ci_report(_repo, "h9", _opts),
      do: {:ok, {:success, ["CI / gates (workflow_dispatch)"]}}

    # h10: a green essay, but its statuses are not on the head — the green comes from elsewhere.
    def commit_ci_report(_repo, "h10", _opts), do: {:ok, {:success, ["lint / check (push)"]}}

    # h11: a PR opened with the essay's statuses that still ran its own run: both are on the head.
    def commit_ci_report(_repo, "h11", _opts),
      do: {:ok, {:success, ["CI / gates (pull_request)", "CI / gates (workflow_dispatch)"]}}
  end

  defmodule Actions do
    @moduledoc false
    alias Fleet.MCP.PodTools.CiResultsTest

    def runs_for_sha(_repo, "h5", _filters, _opts) do
      c = CiResultsTest.capture()

      {:ok,
       [
         # a probe run: the suite's measurement, not the suite — left out
         c,
         %{
           c
           | "id" => 61,
             "path" => "ci.yml@refs/heads/lcars/issue-3-engineer",
             "event" => "push",
             "conclusion" => "failure"
         },
         %{
           c
           | "id" => 62,
             "path" => "ci.yml@refs/pull/5/head",
             "event" => "pull_request",
             "conclusion" => "success"
         }
       ]}
    end

    def runs_for_sha(_repo, "h6", _filters, _opts) do
      {:ok,
       [
         CiResultsTest.run(70, "h6", "ci.yml@refs/heads/lcars/issue-6", "workflow_dispatch"),
         # a later green trial-*.yml: another file, it never counts
         CiResultsTest.run(71, "h6", "trial-6-x.yml@refs/heads/trial-6", "workflow_dispatch")
       ]}
    end

    def runs_for_sha(_repo, "h7", _filters, _opts) do
      {:ok,
       [
         CiResultsTest.run(79, "h7", "ci.yml@refs/heads/lcars/issue-7", "workflow_dispatch"),
         CiResultsTest.run(80, "h7", "ci.yml@refs/pull/7/head", "pull_request")
       ]}
    end

    def runs_for_sha(_repo, "h8", _filters, _opts) do
      {:ok,
       [
         CiResultsTest.run(89, "h8", "ci.yml@refs/heads/lcars/issue-8", "workflow_dispatch"),
         CiResultsTest.run(90, "h8", "lint.yml@refs/heads/lcars/issue-8", "push", "failure")
       ]}
    end

    def runs_for_sha(_repo, "h9", _filters, _opts) do
      {:ok,
       [
         CiResultsTest.run(98, "h9", "ci.yml@refs/heads/lcars/9", "workflow_dispatch"),
         CiResultsTest.run(99, "h9", "ci.yml@refs/heads/lcars/9", "workflow_dispatch", "failure")
       ]}
    end

    def runs_for_sha(_repo, "h10", _filters, _opts) do
      {:ok, [CiResultsTest.run(100, "h10", "ci.yml@refs/heads/lcars/10", "workflow_dispatch")]}
    end

    def runs_for_sha(_repo, "h11", _filters, _opts) do
      {:ok,
       [
         CiResultsTest.run(110, "h11", "ci.yml@refs/heads/lcars/11", "workflow_dispatch"),
         CiResultsTest.run(111, "h11", "ci.yml@refs/pull/11/head", "pull_request")
       ]}
    end

    def run_logs(_repo, id, _opts) when id in [90, 99], do: {:ok, "ERROR: red"}

    def run_logs(_repo, 61, _opts) do
      {:ok, Enum.map_join(1..200, "\n", &"ligne #{&1}") <> "\nERROR: page error in test_app.js"}
    end
  end

  setup do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_probe_forge_client, Forge)
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, Actions)

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _pod ->
      {:ok, %{repo: "fleet/chifoumi"}}
    end)

    :ok
  end

  defp judge, do: Fleet.PodId.for_pr("fleet/chifoumi", 5, "qualifier")
  defp judge(pr), do: Fleet.PodId.for_pr("fleet/chifoumi", pr, "qualifier")

  test "the judged head's verdict and runs; the probe run is not the suite" do
    assert {:ok, r} = CiResults.run(judge())
    assert r["head_sha"] == "h5"
    assert r["verdict"] == "failure"
    assert r["contexts"] == ["CI / build", "CI / test"]
    assert Enum.map(r["runs"], & &1["run_id"]) == [61, 62]
  end

  test "a failed run carries the END of its log — where CI says why" do
    {:ok, r} = CiResults.run(judge())
    failed = Enum.find(r["runs"], &(&1["run_id"] == 61))
    assert failed["log_tail"] =~ "ERROR: page error in test_app.js"
    refute failed["log_tail"] =~ "ligne 1\n"
  end

  test "a successful run carries no log" do
    {:ok, r} = CiResults.run(judge())
    refute Map.has_key?(Enum.find(r["runs"], &(&1["run_id"] == 62)), "log_tail")
  end

  test "an issue-bound pod is not a deliverable judge" do
    assert {:error, :not_a_deliverable_judge} =
             CiResults.run(Fleet.PodId.for_issue("fleet/chifoumi", 3, "engineer"))
  end

  describe "a green essay on the head is the PR's CI (`pr_ci`)" do
    test "a recognised ci_trial run: the output names it as the PR's CI, and why" do
      assert {:ok, r} = CiResults.run(judge(6))
      # the existing keys keep their meaning
      assert r["verdict"] == "success"
      assert r["contexts"] == ["CI / gates (workflow_dispatch)"]
      assert Enum.map(r["runs"], & &1["run_id"]) == [70, 71]

      pr_ci = r["pr_ci"]
      assert pr_ci["run_id"] == 70
      assert pr_ci["workflow"] == "ci.yml@refs/heads/lcars/issue-6"
      assert pr_ci["event"] == "workflow_dispatch"
      assert pr_ci["contexts"] == ["CI / gates (workflow_dispatch)"]
      assert pr_ci["note"] =~ "EST la CI de cette PR"
      assert pr_ci["note"] =~ "voulue"
    end

    test "green from the PR's own pull_request run: no mention, even beside a green essay" do
      assert {:ok, r} = CiResults.run(judge(7))
      assert r["verdict"] == "success"
      refute Map.has_key?(r, "pr_ci")
    end

    test "the PR ran its own run beside the essay's statuses: that run is its CI, no mention" do
      assert {:ok, r} = CiResults.run(judge(11))
      assert r["verdict"] == "success"
      refute Map.has_key?(r, "pr_ci")
    end

    test "a red CI: no mention, even beside a green essay" do
      assert {:ok, r} = CiResults.run(judge(8))
      assert r["verdict"] == "failure"
      refute Map.has_key?(r, "pr_ci")
    end

    test "the latest essay on the sha is red: TrialProof's rule, no mention" do
      assert {:ok, r} = CiResults.run(judge(9))
      refute Map.has_key?(r, "pr_ci")
    end

    test "a green essay whose statuses are not on the head: the green is not its, no mention" do
      assert {:ok, r} = CiResults.run(judge(10))
      assert r["verdict"] == "success"
      refute Map.has_key?(r, "pr_ci")
    end

    test "the judged head with no essay carries no mention" do
      assert {:ok, r} = CiResults.run(judge())
      refute Map.has_key?(r, "pr_ci")
    end
  end
end
