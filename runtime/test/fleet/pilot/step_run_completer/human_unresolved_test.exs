defmodule Fleet.Pilot.StepRunCompleter.HumanUnresolvedTest do
  @moduledoc """
  A producer's PR entering review is assigned to the human, or its issue waits for the architect
  with the cause: the human-scoped poller would never see an unassigned PR. The human's
  resolution is replaced through the completer's `:human_resolver` seam.

  Serial: the role token directory is global configuration.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Fleet.Pilot.StepRunCompleter

  @moduletag :tmp_dir

  defmodule ReviewForge do
    @moduledoc false
    def count_comments_marked(_repo, _n, _prefix, _opts), do: {:ok, 0}

    def pr_review_state(_repo, _n, _opts),
      do: {:ok, %{verdicts: %{}, reviewers: [], outcome: :no_jury}}

    def open_pr(_repo, _head, _base, _title, _opts), do: {:ok, 7}

    def request_review(_repo, pr, reviewers, _opts) do
      send(self(), {:request_review, pr, reviewers})
      :ok
    end

    def set_assignee(_repo, n, login, _opts) do
      send(self(), {:assignee, n, login})
      {:ok, :set}
    end

    def post_comment(_repo, n, body, _opts) do
      send(self(), {:comment, n, body})
      {:ok, :posted}
    end

    def add_label(_repo, n, label, _opts) do
      send(self(), {:add_label, n, label})
      {:ok, :added}
    end

    def remove_label(_repo, n, label, _opts) do
      send(self(), {:unlock, n, label})
      {:ok, :removed}
    end

    def stop_stopwatch(_repo, _n, _opts), do: :ok
    def set_stage(_repo, _n, _stage, _opts), do: {:ok, :posted}
  end

  defmodule StubDeliverable do
    @moduledoc false
    def publish(_opts), do: {:ok, %{commit_sha: "deadbeef", pushed?: true, mode: :git_native}}
  end

  setup %{tmp_dir: tmp} do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :credentials_role_tokens_dir, tmp)
    Fleet.TestEnv.put_role_token!("engineer", "tok-engineer")
    :ok
  end

  defp review_step_run do
    %{
      repo: "fleet/proj",
      issue_number: 42,
      role: "engineer",
      base_branch: "main",
      pr_role: :producer,
      intent: :review,
      next_assignee: nil,
      producer_branch: "lcars/issue-42-engineer",
      deliverable_opts: %{
        mode: :git_native,
        workspace: "/tmp/ws",
        base_sha: "cafe",
        target_branch: "lcars/issue-42-engineer"
      }
    }
  end

  # Each resolution is told to the test; the answers are served in order, the last one repeated.
  defp resolver(answers) do
    test = self()
    {:ok, agent} = Agent.start_link(fn -> answers end)

    fn ->
      send(test, :resolved)

      Agent.get_and_update(agent, fn
        [last] -> {last, [last]}
        [next | rest] -> {next, rest}
      end)
    end
  end

  defp complete(answers) do
    StepRunCompleter.complete_pr(review_step_run(),
      deliverable: StubDeliverable,
      forge_client: ReviewForge,
      forge_opts: [],
      trial_proof: false,
      reviewer_roles: ["qualifier"],
      human_resolver: resolver(answers)
    )
  end

  defp resolutions(count \\ 0) do
    receive do
      :resolved -> resolutions(count + 1)
    after
      0 -> count
    end
  end

  test "a human that never resolves: the issue waits for the architect, with the cause named" do
    log =
      capture_log(fn ->
        assert {:ok, :awaiting_arch} = complete([{:error, {:human_unresolved, :nss_down}}])
      end)

    # Tried again before giving up; nothing was assigned.
    assert resolutions() == 3
    refute_received {:assignee, _, _}

    # The judges were requested; the issue is escalated, the cause in its comment.
    assert_received {:request_review, 7, ["qualifier"]}
    assert_received {:add_label, 42, "lcars-awaits-arch"}
    assert_received {:comment, 42, body}
    assert body =~ "PR #7"
    assert body =~ "SANS assigné"
    assert body =~ ":nss_down"
    assert body =~ "lcars-awaits-arch"

    # The issue lock (await_arch) and the PR's are lifted, as on any escalation of a review.
    assert_received {:unlock, 42, "lcars-in-flight"}
    assert_received {:unlock, 7, "lcars-in-flight"}

    assert log =~ "WITHOUT an assignee"
  end

  test "a human that resolves at a later attempt: the PR is assigned, no escalation" do
    capture_log(fn ->
      assert {:ok, :review_requested} = complete([{:error, :eagain}, {:ok, "captain"}])
    end)

    assert resolutions() == 2
    assert_received {:assignee, 7, "captain"}
    refute_received {:add_label, 42, "lcars-awaits-arch"}
    refute_received {:unlock, 42, _}
    assert_received {:unlock, 7, "lcars-in-flight"}
  end
end
