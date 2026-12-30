defmodule Fleet.Pilot.StepRunCompleter.AwaitArchKindTest do
  # Serial: changes credentials_role_tokens_dir globally.
  use ExUnit.Case, async: false

  alias Fleet.Pilot.StepRunCompleter

  @moduletag :tmp_dir

  # Records the comment and every label write, in order.
  defmodule RecordingForge do
    def count_comments_marked(_repo, _n, _prefix, _opts), do: {:ok, 0}

    def post_comment(_repo, _n, body, _opts) do
      send(self(), {:comment, body})
      {:ok, :posted}
    end

    def add_label(_repo, _n, label, _opts) do
      send(self(), {:add_label, label})
      {:ok, :added}
    end

    def remove_label(_repo, n, label, _opts) do
      send(self(), {:remove_label, n, label})
      {:ok, :removed}
    end

    def stop_stopwatch(_repo, _n, _opts), do: :ok

    def get_pr_for_branch(_repo, _head, _base, _opts), do: {:ok, 7}

    def post_review(_repo, pr, event, _body, _opts) do
      send(self(), {:review, pr, event})
      :ok
    end
  end

  setup %{tmp_dir: tmp} do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :credentials_role_tokens_dir, tmp)
    Fleet.TestEnv.put_role_token!("scoper", "tok-scoper")
    :ok
  end

  defp await(decision) do
    step_run = %{
      repo: "fleet/poc",
      issue_number: 3,
      role: "scoper",
      decision: decision,
      comment_body: "Verdict du scoper"
    }

    assert {:ok, :awaiting_arch} =
             StepRunCompleter.await_arch(step_run, forge_client: RecordingForge, forge_opts: [])

    assert_received {:comment, body}
    body
  end

  defp labels_added do
    receive do
      {:add_label, label} -> [label | labels_added()]
    after
      0 -> []
    end
  end

  test "a brief sent back gets its kind label BEFORE awaits-arch, and a rewrite gesture" do
    body = await(:brief_redirect)

    assert labels_added() == ["lcars-awaits-arch-redirect", "lcars-awaits-arch"]
    assert body =~ "Réécris ce brief"
    assert body =~ "[step_run:scoper:await:brief_redirect]"
    refute body =~ "tranche avec ton humain"
  end

  test "a juror's unreadable envelope: no review, its issue awaits the architect, its PR lock goes" do
    Fleet.TestEnv.put_role_token!("qualifier", "tok-qualifier")

    step_run = %{
      repo: "fleet/poc",
      base_branch: "main",
      issue_number: 3,
      role: "qualifier",
      pr_role: :judge,
      intent: :reviewed,
      producer_branch: "lcars/issue-3-engineer",
      next_assignee: nil,
      invalid_verdict: "Verdict du **qualifier** — décision : `halt_invalid`."
    }

    assert {:ok, :awaiting_arch} =
             StepRunCompleter.complete_pr(step_run, forge_client: RecordingForge, forge_opts: [])

    refute_received {:review, _, _}
    assert_received {:comment, body}
    assert body =~ "ni le brief ni le livrable n'ont été jugés"
    assert labels_added() == ["lcars-awaits-arch"]
    assert_received {:remove_label, 7, "lcars-in-flight"}
  end

  test "INVERSE TWIN — an escalation gets awaits-arch alone, and the human's gesture" do
    body = await("escalate_user")

    assert labels_added() == ["lcars-awaits-arch"]
    assert body =~ "tranche avec ton humain"
  end
end
