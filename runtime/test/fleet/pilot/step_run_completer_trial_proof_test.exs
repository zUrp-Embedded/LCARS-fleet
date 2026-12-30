defmodule Fleet.Pilot.StepRunCompleterTrialProofTest do
  @moduledoc """
  The PR opening on a green `ci_trial` run (ticket #25): the run's statuses posted before the PR,
  the PR opened under a skip title so Gitea does not run the same CI again, the title put back.
  Every other case opens the PR as before. The forge is a double recording its calls.
  """
  use ExUnit.Case, async: false

  alias Fleet.Pilot.StepRunCompleter

  @sha "deadbeef"

  defmodule Deliverable do
    def publish(_opts), do: {:ok, %{commit_sha: "deadbeef", pushed?: true, mode: :git_native}}
  end

  defmodule Forge do
    def get_pr_for_branch(_repo, head, base, _opts) do
      send(self(), {:pr_lookup, head, base})
      Process.get(:existing_pr, {:error, :pr_not_found})
    end

    def open_pr(_repo, head, base, title, _opts) do
      send(self(), {:open_pr, head, base, title})
      {:ok, 7}
    end

    def set_pr_title(_repo, pr, title, _opts) do
      send(self(), {:set_title, pr, title})
      Process.get(:set_title_result, :ok)
    end

    def post_comment(_repo, _n, _body, _opts), do: {:ok, :posted}
  end

  # The same forge without the title edit: the skip title could not be put back.
  defmodule ForgeWithoutTitleEdit do
    defdelegate get_pr_for_branch(repo, head, base, opts), to: Forge
    defdelegate open_pr(repo, head, base, title, opts), to: Forge
    defdelegate post_comment(repo, n, body, opts), to: Forge
  end

  @ci_yaml """
  name: CI
  on: [pull_request, workflow_dispatch]
  jobs:
    gates: {runs-on: shell, steps: [{run: "true"}]}
  """

  defp trial_run(fields \\ []) do
    Map.merge(
      %{
        "id" => 501,
        "event" => "workflow_dispatch",
        "path" => "ci.yml@refs/heads/feature/issue-42",
        "head_sha" => @sha,
        "status" => "completed",
        "conclusion" => "success"
      },
      Map.new(fields, fn {k, v} -> {to_string(k), v} end)
    )
  end

  defp seams do
    me = self()

    [
      runs_for_sha_fun: fn _repo, sha, _f, _o ->
        send(me, {:runs_read, sha})
        {:ok, Process.get(:runs, [])}
      end,
      run_jobs_fun: fn _repo, _id, _o ->
        {:ok, [%{"id" => 1, "name" => "gates", "conclusion" => "success"}]}
      end,
      get_file_fun: fn _repo, path, _o ->
        case Map.fetch(Process.get(:files, %{".gitea/workflows/ci.yml" => @ci_yaml}), path) do
          {:ok, yaml} -> {:ok, %{content: yaml, sha: "blob"}}
          :error -> {:error, :not_found}
        end
      end,
      list_dir_fun: fn _repo, ".gitea/workflows", _o ->
        {:ok, Process.get(:workflows, ["ci.yml"])}
      end,
      post_status_fun: fn _repo, sha, attrs, opts ->
        send(me, {:status, sha, attrs.context, opts})
        {:ok, %{}}
      end
    ]
  end

  defp step_run do
    %{
      repo: "lordzurp/lcars-test",
      issue_number: 42,
      role: "engineer",
      base_branch: "main",
      title: "Livrable #42",
      deliverable_opts: %{
        mode: :git_native,
        workspace: "/tmp/ws",
        base_sha: "cafe",
        target_branch: "feature/issue-42"
      }
    }
  end

  defp open(forge \\ Forge, extra \\ []) do
    # `extra` first: Keyword.get reads the first occurrence.
    opts =
      extra ++
        [
          deliverable: Deliverable,
          forge_client: forge,
          forge_opts: [token: "system"],
          trial_proof: seams()
        ]

    StepRunCompleter.open_deliverable_pr(step_run(), opts)
  end

  test "a green ci_trial run on the head: statuses posted, PR opened without its CI run, title put back" do
    Process.put(:runs, [trial_run()])

    assert {:ok, %{commit_sha: @sha, pr_number: 7}} = open()

    assert_received {:runs_read, @sha}
    # signed by the system's account, before the PR opens
    assert_received {:status, @sha, "CI / gates (workflow_dispatch)", [token: "system"]}
    assert_received {:pr_lookup, "feature/issue-42", "main"}
    assert_received {:open_pr, "feature/issue-42", "main", "Livrable #42 [skip ci]"}
    assert_received {:set_title, 7, "Livrable #42"}
  end

  test "the title edit fails: retried, then logged — the PR stays opened" do
    Process.put(:runs, [trial_run()])
    Process.put(:set_title_result, {:error, {:http, 500, "boom"}})

    log = ExUnit.CaptureLog.capture_log(fn -> assert {:ok, %{pr_number: 7}} = open() end)

    for _ <- 1..3, do: assert_received({:set_title, 7, "Livrable #42"})
    refute_received {:set_title, _, _}
    assert log =~ "[skip ci]"
  end

  test "no essay, or a red, unfinished, other-sha or trial-*.yml one: the PR opens as before" do
    for runs <- [
          [],
          [trial_run(conclusion: "failure")],
          [trial_run(status: "in_progress", conclusion: nil)],
          [trial_run(conclusion: "cancelled")],
          [trial_run(head_sha: "0ldc0ffee")],
          [trial_run(path: "trial-uart.yml@refs/heads/lcars/trial-42-engineer")]
        ] do
      Process.put(:runs, runs)
      assert {:ok, %{pr_number: 7}} = open()
      assert_received {:open_pr, "feature/issue-42", "main", "Livrable #42"}
      refute_received {:status, _, _, _}
      refute_received {:set_title, _, _}
    end
  end

  test "an existing PR (a rework: the push ran its CI): statuses posted, title untouched" do
    Process.put(:runs, [trial_run()])
    Process.put(:existing_pr, {:ok, 7})

    assert {:ok, %{pr_number: 7}} = open()
    assert_received {:status, @sha, "CI / gates (workflow_dispatch)", _}
    assert_received {:open_pr, _, _, "Livrable #42"}
    refute_received {:set_title, _, _}
  end

  test "another workflow a PR triggers: the skip would lose it — statuses posted, CI runs" do
    Process.put(:runs, [trial_run()])
    Process.put(:workflows, ["ci.yml", "lint.yml"])

    Process.put(:files, %{
      ".gitea/workflows/ci.yml" => @ci_yaml,
      ".gitea/workflows/lint.yml" => "name: Lint\non: [pull_request]\njobs: {}\n"
    })

    assert {:ok, _} = open()
    assert_received {:status, @sha, _, _}
    assert_received {:open_pr, _, _, "Livrable #42"}
  end

  test "a forge that cannot put the title back never opens under the skip title" do
    Process.put(:runs, [trial_run()])

    assert {:ok, _} = open(ForgeWithoutTitleEdit)
    assert_received {:status, @sha, _, _}
    assert_received {:open_pr, _, _, "Livrable #42"}
  end

  test "trial_proof: false — nothing read, the PR opens as before" do
    Process.put(:runs, [trial_run()])

    assert {:ok, _} = open(Forge, trial_proof: false)
    refute_received {:runs_read, _}
    assert_received {:open_pr, _, _, "Livrable #42"}
  end
end
