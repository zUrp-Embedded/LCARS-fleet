defmodule Fleet.MCP.PodTools.CiTrialTest do
  @moduledoc """
  The CI essay publishes the producer's commit the way its completion will, dispatches the
  project's ci.yml on the delivery branch, reports the run, and deletes its artifacts. Seams are
  doubles recording their calls; no forge, runner or Git is touched.
  """
  use ExUnit.Case, async: false

  alias Fleet.MCP.PodTools.CiTrial
  alias Fleet.TestEnv

  @repo "fleet/demo"

  defmodule Spawner do
    def completion_context(_pod_id), do: {:ok, Process.get(:payload)}
  end

  defmodule Deliverable do
    def publish(opts) do
      send(self(), {:publish, opts})

      Process.get(
        :publish_result,
        {:ok, %{commit_sha: "c0ffee", pushed?: true, mode: :git_native}}
      )
    end
  end

  defmodule Actions do
    def dispatch_workflow(repo, file, ref, inputs, _opts) do
      send(self(), {:dispatch, repo, file, ref, inputs})
      {:ok, %{run_id: 77}}
    end

    # `:run` is the answer, or a function computing it at each read (#541: a clock, a flaky forge).
    def run(_repo, 77, _opts) do
      Process.put(:run_reads, Process.get(:run_reads, 0) + 1)

      case Process.get(:run, {:ok, %{"status" => "completed", "conclusion" => "failure"}}) do
        read when is_function(read, 0) -> read.()
        answer -> answer
      end
    end

    def jobs(_repo, 77, _opts) do
      {:ok,
       [
         %{"id" => 1, "name" => "test", "conclusion" => "success"},
         %{"id" => 2, "name" => "build", "conclusion" => "failure"}
       ]}
    end

    def job_logs(_repo, 2, _opts),
      do: {:ok, Enum.map_join(1..100, "\n", &"ligne #{&1}") <> "\nerror: undefined reference"}

    def job_logs(_repo, 1, _opts), do: {:ok, "build ok — 412 KiB"}

    # The runs of a sha, one answer per poll when a list of answers is given (the last one sticks).
    def runs_for_sha(_repo, sha, filters, _opts) do
      send(self(), {:runs_for_sha, sha, filters})

      case Process.get(:sha_runs, {:ok, []}) do
        read when is_function(read, 1) ->
          read.(filters)

        [last] ->
          last

        [next | rest] ->
          Process.put(:sha_runs, rest)
          next

        answer ->
          answer
      end
    end

    def list_runs(_repo, filters, _opts) do
      send(self(), {:list_runs, filters})
      {:ok, %{runs: Process.get(:branch_runs, []), total: nil}}
    end

    def run_artifacts(_repo, 77, _opts),
      do: {:ok, [%{"id" => 5, "name" => "firmware-a"}, %{"id" => 6, "name" => "firmware-b"}]}

    def delete_artifact(_repo, id, _opts) do
      send(self(), {:delete_artifact, id})
      if id == 6, do: {:error, :forbidden}, else: {:ok, :deleted}
    end
  end

  # The trial's forge: the throwaway branch and the workflow file read at the published commit.
  defmodule Forge do
    def delete_branch(repo, branch, _opts) do
      send(self(), {:delete_branch, repo, branch})
      {:ok, :absent}
    end

    def get_file(_repo, path, opts) do
      send(self(), {:get_file, path, opts[:ref]})

      yaml =
        if path == ".gitea/workflows/ci.yml",
          do: Process.get(:ci_yaml),
          else: Process.get(:trial_yaml)

      case yaml do
        nil -> {:error, :not_found}
        yaml -> {:ok, %{content: yaml, sha: "blob"}}
      end
    end

    # A rework: the open PR whose head is the delivery branch. None by default — a first round.
    def open_pr_for_head(repo, head, _opts) do
      send(self(), {:open_pr_for_head, repo, head})
      Process.get(:open_pr, {:error, :pr_not_found})
    end

    def set_pr_title(repo, n, title, _opts) do
      send(self(), {:set_pr_title, repo, n, title})
      :ok
    end
  end

  setup do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_ci_trial_forge, Forge)
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_ci_trial_spawner, Spawner)
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_ci_trial_deliverable, Deliverable)
    TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, Actions)

    Process.put(:payload, %{
      "pod_id" => "x",
      "workspace" => "/home/h/pods/.workspaces/pod_x/tree",
      "base_sha" => "base1",
      "gate_base_sha" => "base1",
      "base_branch" => "main",
      "role" => "engineer",
      "deliverable_mode" => "git_native",
      "repository" => %{"full_name" => @repo},
      "remote" => "http://forge.test/fleet/demo.git"
    })

    :ok
  end

  defp producer, do: Fleet.PodId.for_issue(@repo, 42, "engineer")

  test "publishes on the delivery branch like the completion, runs ci.yml there, reports, drops artifacts" do
    assert {:ok, report} = CiTrial.run(producer(), poll_ms: 0)

    assert_received {:publish, opts}
    assert opts.target_branch == Fleet.Forge.Protocol.feature_branch(42, "engineer")
    assert opts.workspace == "/home/h/pods/.workspaces/pod_x/tree"
    assert opts.base_sha == "base1"
    assert opts.remote == "http://forge.test/fleet/demo.git"
    assert opts.mode == :git_native
    assert opts.push? == true

    assert_received {:dispatch, @repo, "ci.yml", branch, %{}}
    assert branch == opts.target_branch

    assert report["conclusion"] == "failure"
    assert report["commit"] == "c0ffee"
    assert [%{"name" => "test"} = ok, %{"name" => "build"} = ko] = report["jobs"]
    refute Map.has_key?(ok, "log_tail")
    assert ko["log_tail"] =~ "error: undefined reference"
    assert length(String.split(ko["log_tail"], "\n")) == 80

    assert_received {:delete_artifact, 5}
    assert_received {:delete_artifact, 6}
    assert ["firmware-a", "firmware-b NOT deleted: :forbidden"] = report["artifacts_deleted"]

    # cyclops#177 (2026-10-18): a run read as « my PR's CI is green ». A red one never counts.
    assert report["counts_for_pr"] == false
    assert report["note"] =~ "ne compte pas pour ta PR"
    assert report["note"] =~ "pull_request"
  end

  test "a GREEN ci.yml run counts for the PR — on the commit it ran on, and the note names it" do
    Process.put(:run, {:ok, %{"status" => "completed", "conclusion" => "success"}})
    Process.put(:publish_result, {:ok, %{commit_sha: "c0ffee1234567", pushed?: true}})

    assert {:ok, report} = CiTrial.run(producer(), poll_ms: 0)
    assert report["counts_for_pr"] == true
    assert report["note"] =~ "TANT QUE SA TÊTE EST CE COMMIT (`c0ffee12`)"
  end

  test "a producer that took over a feature branch essays on it" do
    Process.put(:payload, Map.put(Process.get(:payload), "base_branch", "lcars/issue-42-writer"))
    assert {:ok, _} = CiTrial.run(producer(), poll_ms: 0)
    assert_received {:publish, %{target_branch: "lcars/issue-42-writer"}}
  end

  test "a judge's pod is not a ticket producer: nothing is published nor dispatched" do
    judge = Fleet.PodId.for_pr(@repo, 6, "reviewer")
    assert {:error, :not_a_ticket_producer} = CiTrial.run(judge, poll_ms: 0)
    refute_received {:publish, _}
    refute_received {:dispatch, _, _, _, _}
  end

  test "a gate refusal of the commit comes back as is, and no run is dispatched" do
    Process.put(:publish_result, {:error, {:secret_found, "config.env"}})
    assert {:error, {:secret_found, "config.env"}} = CiTrial.run(producer(), poll_ms: 0)
    refute_received {:dispatch, _, _, _, _}
  end

  # The exploration card's branch is its delivery and survives the ticket: the full CI's build
  # stays on the run's page (a firmware the human flashes). Every other case deletes, as before.
  describe "the artifacts of a card that delivers on its branch" do
    setup do
      TestEnv.put_env_restoring(:lcars_fleet, :mcp_ci_trial_loader, fn
        "exploration", _opts -> %{"name" => "exploration", "delivery" => "branch"}
        "code", _opts -> %{"name" => "code", "delivery" => "pr"}
        name, _opts -> raise "no card #{name}"
      end)

      :ok
    end

    defp on_card(card),
      do: Process.put(:payload, Map.put(Process.get(:payload), "workflow_map", card))

    test "an exploration's full CI keeps them, and says so" do
      on_card("exploration")

      assert {:ok, report} = CiTrial.run(producer(), poll_ms: 0)

      refute_received {:delete_artifact, _}
      assert report["artifacts_deleted"] == []
      assert report["artifacts_kept"] == true
    end

    test "resumed by run_id, an exploration's full CI still keeps them" do
      on_card("exploration")
      branch = Fleet.Forge.Protocol.feature_branch(42, "engineer")

      Process.put(
        :run,
        {:ok,
         %{
           "id" => 77,
           "status" => "completed",
           "conclusion" => "success",
           "event" => "workflow_dispatch",
           "head_branch" => branch,
           "head_sha" => "c0ffee"
         }}
      )

      assert {:ok, report} = CiTrial.run(producer(), run_id: 77, poll_ms: 0)
      refute_received {:delete_artifact, _}
      assert report["artifacts_kept"] == true
    end

    test "INVERSE TWIN — a PR card's full CI deletes them" do
      on_card("code")

      assert {:ok, report} = CiTrial.run(producer(), poll_ms: 0)

      assert_received {:delete_artifact, 5}
      assert report["artifacts_kept"] == false
    end

    test "a card that cannot be read deletes them, as before" do
      on_card("vanished")

      assert {:ok, report} = CiTrial.run(producer(), poll_ms: 0)

      assert_received {:delete_artifact, 5}
      assert report["artifacts_kept"] == false
    end

    test "an exploration's TRIAL deletes them: a trial publishes no build on any card" do
      on_card("exploration")

      Process.put(:trial_yaml, """
      name: trial-42-build
      on: workflow_dispatch
      jobs:
        build:
          runs-on: shell
          steps:
            - run: make
      """)

      assert {:ok, report} = CiTrial.run(producer(), workflow: "trial-build.yml", poll_ms: 0)

      assert_received {:delete_artifact, 5}
      assert report["artifacts_kept"] == false
    end
  end

  # Avant le 2026-10-15 : 30 min d'attente, file comprise, puis une ERREUR — une passe sur tous les
  # projets à la fois, et la moitié des essais mouraient derrière la CI des autres.
  describe "a run the call did not see end is `pending`, never an error" do
    test "queued: `pending`, phase `queued`, the run_id to resume with, and no error" do
      Process.put(:run, {:ok, %{"status" => "queued"}})

      assert {:ok, %{"status" => "pending", "phase" => "queued", "run_id" => 77} = r} =
               CiTrial.run(producer(), poll_ms: 0, max_wait_ms: 0)

      assert r["detail"] =~ "pas une panne"
      assert r["detail"] =~ ~s({"run_id": 77})
      refute Map.has_key?(r, "conclusion")
    end

    test "running: `pending`, phase `in_progress`" do
      Process.put(:run, {:ok, %{"status" => "in_progress"}})

      assert {:ok, %{"status" => "pending", "phase" => "in_progress"}} =
               CiTrial.run(producer(), poll_ms: 0, max_wait_ms: 0)
    end

    test "resumed by run_id on the delivery branch: reported as the first call would, nothing dispatched" do
      branch = Fleet.Forge.Protocol.feature_branch(42, "engineer")

      Process.put(
        :run,
        {:ok,
         %{
           "id" => 77,
           "status" => "completed",
           "conclusion" => "success",
           "head_branch" => branch,
           "head_sha" => "c0ffee"
         }}
      )

      assert {:ok, report} = CiTrial.run(producer(), run_id: 77, poll_ms: 0)
      refute_received {:publish, _}
      refute_received {:dispatch, _, _, _, _}
      assert report["conclusion"] == "success"
      assert report["commit"] == "c0ffee"
      refute_received {:delete_branch, _, _}
    end

    test "a run_id of another branch is refused: a pod resumes only its own runs" do
      Process.put(
        :run,
        {:ok, %{"id" => 77, "status" => "completed", "head_branch" => "lcars/issue-9-engineer"}}
      )

      assert {:error, {:trial_refused, message}} = CiTrial.run(producer(), run_id: 77, poll_ms: 0)
      assert message =~ "lcars/issue-9-engineer"
    end

    test "a run this tool did not dispatch (a push or PR run) is not resumed — its artifacts stay" do
      branch = Fleet.Forge.Protocol.feature_branch(42, "engineer")

      Process.put(
        :run,
        {:ok, %{"id" => 77, "event" => "push", "status" => "completed", "head_branch" => branch}}
      )

      assert {:error, {:trial_refused, message}} = CiTrial.run(producer(), run_id: 77, poll_ms: 0)
      assert message =~ "push"
      refute_received {:delete_artifact, _}
    end

    test "a run_id that is not a positive integer is refused" do
      assert {:error, {:trial_refused, _}} = CiTrial.run(producer(), run_id: "77", poll_ms: 0)
    end
  end

  describe "a trial — the producer's own workflow, on a throwaway branch" do
    @trial """
    name: trial-42-uart
    on: workflow_dispatch
    jobs:
      build:
        runs-on: shell
        container: espressif/idf:v5.3
        steps:
          - run: idf.py -C components/uart/test_apps build
    """

    defp trial(opts \\ []),
      do: CiTrial.run(producer(), [workflow: "trial-uart.yml", poll_ms: 0] ++ opts)

    test "runs its file on lcars/trial-<n>-<role>, checked at the published commit, then drops the branch" do
      Process.put(:trial_yaml, @trial)
      branch = Fleet.Forge.Protocol.trial_branch(42, "engineer")

      assert {:ok, report} = trial()

      assert_received {:delete_branch, @repo, ^branch}
      assert_received {:publish, %{target_branch: ^branch}}
      assert_received {:get_file, ".gitea/workflows/trial-uart.yml", "c0ffee"}
      assert_received {:dispatch, @repo, "trial-uart.yml", ^branch, %{}}
      assert_received {:delete_branch, @repo, ^branch}

      assert report["workflow"] == "trial-uart.yml"
      assert report["branch_deleted"] == true
      assert Enum.all?(report["jobs"], &Map.has_key?(&1, "log_tail"))
    end

    test "a GREEN trial never counts for the PR: it is not ci.yml" do
      Process.put(:trial_yaml, @trial)
      Process.put(:run, {:ok, %{"status" => "completed", "conclusion" => "success"}})

      assert {:ok, report} = trial()
      assert report["counts_for_pr"] == false
      assert report["note"] =~ "ne compte jamais pour ta PR"
    end

    # The run checks out its branch when its turn comes: deleted while it waits, the trial would read
    # nothing. The branch goes when the resume sees the run end.
    test "a trial still queued keeps its branch; the resume that sees it end reports it and drops it" do
      Process.put(:trial_yaml, @trial)
      branch = Fleet.Forge.Protocol.trial_branch(42, "engineer")
      Process.put(:run, {:ok, %{"status" => "queued"}})

      assert {:ok, %{"status" => "pending", "phase" => "queued", "workflow" => "trial-uart.yml"}} =
               trial(max_wait_ms: 0)

      # once before publishing (a leftover), never after: the run still needs it
      assert_received {:delete_branch, @repo, ^branch}
      refute_received {:delete_branch, _, _}

      Process.put(
        :run,
        {:ok,
         %{
           "id" => 77,
           "status" => "completed",
           "conclusion" => "success",
           "head_branch" => branch,
           "head_sha" => "c0ffee",
           "path" => ".gitea/workflows/trial-uart.yml@refs/heads/" <> branch
         }}
      )

      assert {:ok, report} = CiTrial.run(producer(), run_id: 77, poll_ms: 0)
      assert_received {:delete_branch, @repo, ^branch}
      assert report["branch_deleted"] == true
      assert report["workflow"] == "trial-uart.yml"
      assert Enum.all?(report["jobs"], &Map.has_key?(&1, "log_tail"))
    end

    # Relecture hostile, 2026-10-15 : un second essai supprimait la branche que le premier, encore en
    # file, lirait à son tour.
    test "a new trial while the previous one is still in flight is refused, naming the run to resume" do
      Process.put(:trial_yaml, @trial)
      branch = Fleet.Forge.Protocol.trial_branch(42, "engineer")
      Process.put(:branch_runs, [%{id: 76, status: "queued"}])

      assert {:error, {:trial_refused, message}} = trial()
      assert message =~ ~s({"run_id": 76})
      assert_received {:list_runs, filters}
      assert filters[:branch] == branch
      refute_received {:delete_branch, _, _}
      refute_received {:publish, _}
    end

    test "INVERSE TWIN — the full CI touches no trial branch and reads no workflow file" do
      assert {:ok, _} = CiTrial.run(producer(), poll_ms: 0)
      refute_received {:delete_branch, _, _}
      refute_received {:get_file, _, _}
    end

    test "a name that is not trial-*.yml is refused before anything is published" do
      for name <- ["ci.yml", "probe-test-relevance.yml", "../ci.yml", "trial-x.sh"] do
        assert {:error, {:trial_refused, message}} = CiTrial.run(producer(), workflow: name)
        assert message =~ "trial-"
      end

      refute_received {:publish, _}
    end

    test "a trial that would also run on push or PR is refused, and its branch still goes" do
      Process.put(
        :trial_yaml,
        String.replace(@trial, "on: workflow_dispatch", "on: [push, workflow_dispatch]")
      )

      assert {:error, {:trial_refused, message}} = trial()
      assert message =~ "workflow_dispatch"
      refute_received {:dispatch, _, _, _, _}
      assert_received {:delete_branch, @repo, _}
      assert_received {:delete_branch, @repo, _}
    end

    test "a trial named CI is refused: it would become a status required on main" do
      Process.put(:trial_yaml, String.replace(@trial, "name: trial-42-uart", "name: CI essai"))

      assert {:error, {:trial_refused, message}} = trial()
      assert message =~ "`CI"
      refute_received {:dispatch, _, _, _, _}
    end

    test "a trial file missing from the commit says to commit it" do
      assert {:error, {:trial_refused, message}} = trial()
      assert message =~ "commite-le"
    end
  end

  # Ticket 210 : sur une reprise, le push de l'essai lançait le run `pull_request` de la PR EN PLUS
  # du run dispatché — deux CI complètes sur le même commit (runs 5318/5319, 5358/5359, 2026-11-15).
  # L'essai d'une reprise est désormais le run de la PR lui-même.
  describe "a rework — the PR of the branch is open, its push runs the PR's CI" do
    @ci_yaml """
    name: CI
    on:
      pull_request:
      workflow_dispatch:
    jobs:
      gates:
        runs-on: shell
        steps: [{run: "true"}]
    """

    setup do
      Process.put(:open_pr, {:ok, %{number: 12, head_sha: "c0ffee"}})
      Process.put(:ci_yaml, @ci_yaml)
      :ok
    end

    defp pr_run(fields \\ []) do
      Map.merge(
        %{
          "id" => 77,
          "event" => "pull_request",
          "path" => ".gitea/workflows/ci.yml@refs/pull/12/head",
          "head_sha" => "c0ffee",
          "head_branch" => Fleet.Forge.Protocol.feature_branch(42, "engineer"),
          "status" => "queued"
        },
        Map.new(fields, fn {k, v} -> {to_string(k), v} end)
      )
    end

    defp rework(opts \\ []),
      do: CiTrial.run(producer(), Keyword.merge([poll_ms: 0, pr_run_wait_ms: 0], opts))

    test "critère 1 — the PR run its push created is awaited and reported; nothing is dispatched" do
      Process.put(:sha_runs, {:ok, [pr_run()]})
      Process.put(:run, {:ok, pr_run(status: "completed", conclusion: "success")})

      assert {:ok, report} = rework()

      branch = Fleet.Forge.Protocol.feature_branch(42, "engineer")
      assert_received {:publish, %{target_branch: ^branch}}
      assert_received {:open_pr_for_head, @repo, ^branch}
      assert_received {:runs_for_sha, "c0ffee", [event: "pull_request"]}
      refute_received {:dispatch, _, _, _, _}

      assert report["pr_run"] == 12
      assert report["run_id"] == 77
      assert report["conclusion"] == "success"
      assert report["counts_for_pr"] == true
      assert report["note"] =~ "run `pull_request` de ta PR #12"
      assert report["note"] =~ "SA CI, verte"
    end

    test "the PR run keeps its artifacts: they are the PR's" do
      Process.put(:sha_runs, {:ok, [pr_run()]})
      Process.put(:run, {:ok, pr_run(status: "completed", conclusion: "success")})

      assert {:ok, report} = rework()
      refute_received {:delete_artifact, _}
      assert report["artifacts_deleted"] == []
      assert report["artifacts_kept"] == true
    end

    test "the run created a few polls after the push is still the one taken" do
      Process.put(:sha_runs, [{:ok, []}, {:ok, []}, {:ok, [pr_run()]}])
      Process.put(:run, {:ok, pr_run(status: "completed", conclusion: "success")})

      assert {:ok, %{"pr_run" => 12}} = rework(pr_run_wait_ms: 60_000)
      refute_received {:dispatch, _, _, _, _}
    end

    test "critère 3 — red or cancelled: it is the PR's own CI, it does not count, the note says so" do
      for conclusion <- ["failure", "cancelled"] do
        Process.put(:sha_runs, {:ok, [pr_run()]})
        Process.put(:run, {:ok, pr_run(status: "completed", conclusion: conclusion)})

        assert {:ok, report} = rework()
        assert report["pr_run"] == 12
        assert report["counts_for_pr"] == false
        assert report["note"] =~ "n'est pas verte"
        refute_received {:dispatch, _, _, _, _}
      end
    end

    test "critère 3 — still running: `pending` names the PR run, and the resume takes it, artifacts kept" do
      Process.put(:sha_runs, {:ok, [pr_run()]})
      Process.put(:run, {:ok, pr_run(status: "in_progress")})

      assert {:ok, %{"status" => "pending", "run_id" => 77, "pr_run" => 12} = pending} =
               rework(max_wait_ms: 0)

      assert pending["detail"] =~ "run `pull_request` de ta PR #12"
      assert pending["detail"] =~ ~s({"run_id": 77})

      Process.put(:run, {:ok, pr_run(status: "completed", conclusion: "success")})
      assert {:ok, report} = CiTrial.run(producer(), run_id: 77, poll_ms: 0)

      assert report["pr_run"] == 12
      assert report["counts_for_pr"] == true
      refute_received {:delete_artifact, _}
      refute_received {:dispatch, _, _, _, _}
    end

    test "the resume refuses a pull_request run that is not ci.yml on the head of this pod's PR" do
      for run <- [
            pr_run(path: ".gitea/workflows/lint.yml@refs/pull/12/head"),
            pr_run(head_sha: "0ldc0ffee", head_branch: "lcars/issue-9-engineer")
          ] do
        Process.put(:run, {:ok, run})

        assert {:error, {:trial_refused, message}} =
                 CiTrial.run(producer(), run_id: 77, poll_ms: 0)

        assert message =~ "pull_request"
      end

      Process.put(:open_pr, {:error, :pr_not_found})
      Process.put(:run, {:ok, pr_run()})
      assert {:error, {:trial_refused, _}} = CiTrial.run(producer(), run_id: 77, poll_ms: 0)
      refute_received {:delete_artifact, _}
    end

    # Gardes du comportement conservé (critère 3, § 6) : dans le doute, la PR joue sa CI et l'essai
    # se dispatche comme avant — un doublon possible, jamais une CI perdue.
    test "GARDE — no PR run of ci.yml on THIS sha within the wait: dispatched, as before" do
      for runs <- [
            [],
            [pr_run(head_sha: "0ldc0ffee")],
            [pr_run(path: ".gitea/workflows/lint.yml@refs/pull/12/head")],
            [pr_run(event: "push", path: ".gitea/workflows/ci.yml@refs/heads/main")]
          ] do
        Process.put(:sha_runs, {:ok, runs})
        assert {:ok, report} = rework()
        assert_received {:dispatch, @repo, "ci.yml", _, %{}}
        refute Map.has_key?(report, "pr_run")
      end
    end

    test "GARDE — an unreadable forge (the PR, or its runs): dispatched, as before" do
      Process.put(:open_pr, {:error, {:http, 500, "boom"}})
      assert {:ok, _} = rework()
      assert_received {:dispatch, @repo, "ci.yml", _, %{}}
      refute_received {:runs_for_sha, _, [event: "pull_request"]}

      Process.put(:open_pr, {:ok, %{number: 12, head_sha: "c0ffee"}})
      Process.put(:sha_runs, {:error, {:http, 502, "bad gateway"}})
      assert {:ok, report} = rework(pr_run_wait_ms: 60_000)
      assert_received {:dispatch, @repo, "ci.yml", _, %{}}
      refute Map.has_key?(report, "pr_run")
    end

    test "GARDE — a ci.yml no pull request triggers: dispatched at once, no PR run looked for" do
      Process.put(:ci_yaml, String.replace(@ci_yaml, "  pull_request:\n", ""))
      assert {:ok, _} = rework(pr_run_wait_ms: 60_000)
      assert_received {:get_file, ".gitea/workflows/ci.yml", "c0ffee"}
      assert_received {:dispatch, @repo, "ci.yml", _, %{}}
      refute_received {:runs_for_sha, _, [event: "pull_request"]}
    end

    test "GARDE — a trial-*.yml on a rework runs on its throwaway branch, never as the PR's run" do
      Process.put(:trial_yaml, """
      name: trial-42-uart
      on: workflow_dispatch
      jobs:
        build:
          runs-on: shell
          steps: [{run: "true"}]
      """)

      Process.put(:sha_runs, {:ok, [pr_run()]})
      Process.put(:run, {:ok, %{"status" => "completed", "conclusion" => "success"}})

      assert {:ok, report} = rework(workflow: "trial-uart.yml")
      trial_branch = Fleet.Forge.Protocol.trial_branch(42, "engineer")
      assert_received {:dispatch, @repo, "trial-uart.yml", ^trial_branch, %{}}
      refute_received {:runs_for_sha, _, _}
      refute Map.has_key?(report, "pr_run")
      assert report["counts_for_pr"] == false
    end

    test "GARDE critère 5 — nothing of the PR is touched: no title, nothing to restore" do
      Process.put(:sha_runs, {:ok, [pr_run()]})
      Process.put(:run, {:ok, pr_run(status: "completed", conclusion: "success")})

      assert {:ok, _} = rework()
      refute_received {:set_pr_title, _, _, _}
    end
  end

  # Ticket 227 : 3 `ci_trial` rejouaient un commit déjà vert (2,6 h de runner, 11-15/11 ; cyclops
  # `2a2b45d5`, runs 5234 puis 5243, verts tous les deux). Le commit fige le code : son dernier run vert
  # de ci.yml est rendu, aucun n'est relancé. Après un rouge, rien ne change.
  describe "a commit already green — its last ci.yml run is reused, none is started" do
    @ci_yaml_pr """
    name: CI
    on:
      pull_request:
      workflow_dispatch:
    jobs:
      gates:
        runs-on: shell
        steps: [{run: "true"}]
    """

    defp ci_run(fields \\ []) do
      branch = Fleet.Forge.Protocol.feature_branch(42, "engineer")

      Map.merge(
        %{
          "id" => 77,
          "event" => "workflow_dispatch",
          "path" => ".gitea/workflows/ci.yml@refs/heads/" <> branch,
          "head_sha" => "c0ffee",
          "head_branch" => branch,
          "status" => "completed",
          "conclusion" => "success"
        },
        Map.new(fields, fn {k, v} -> {to_string(k), v} end)
      )
    end

    defp ci_pr_run(fields \\ []),
      do:
        ci_run(
          [event: "pull_request", path: ".gitea/workflows/ci.yml@refs/pull/12/head"] ++ fields
        )

    defp full_ci(opts \\ []),
      do: CiTrial.run(producer(), Keyword.merge([poll_ms: 0, pr_run_wait_ms: 0], opts))

    test "critère 1 — a green DISPATCHED run (an earlier essay): reported, reused, nothing dispatched" do
      Process.put(:sha_runs, {:ok, [ci_run()]})
      # Were the run awaited, it would read red: the report is the listed run's, not a new one's.
      Process.put(:run, {:ok, %{"status" => "completed", "conclusion" => "failure"}})

      assert {:ok, report} = full_ci()

      assert_received {:publish, _}
      assert_received {:runs_for_sha, "c0ffee", []}
      refute_received {:dispatch, _, _, _, _}
      refute_received {:runs_for_sha, _, [event: "pull_request"]}

      assert report["reused"] == true
      assert report["run_id"] == 77
      assert report["conclusion"] == "success"
      assert report["commit"] == "c0ffee"
      assert [%{"name" => "test"}, %{"name" => "build"}] = report["jobs"]
      assert report["counts_for_pr"] == true
      assert report["note"] =~ "rien n'est relancé"
      assert report["note"] =~ "run 77"
      assert report["note"] =~ "TANT QUE SA TÊTE EST CE COMMIT"
      refute Map.has_key?(report, "pr_run")

      # The essay's rule: a dispatched run publishes no build (here, on a card that is no branch delivery).
      assert_received {:delete_artifact, 5}
      assert report["artifacts_kept"] == false
    end

    test "critère 1 — the green PULL_REQUEST run on the head of the open PR: reused, not awaited, artifacts kept" do
      Process.put(:open_pr, {:ok, %{number: 12, head_sha: "c0ffee"}})
      Process.put(:ci_yaml, @ci_yaml_pr)
      Process.put(:sha_runs, {:ok, [ci_pr_run()]})
      Process.put(:run, {:ok, %{"status" => "completed", "conclusion" => "failure"}})

      assert {:ok, report} = full_ci()

      refute_received {:dispatch, _, _, _, _}
      refute_received {:runs_for_sha, _, [event: "pull_request"]}
      refute_received {:delete_artifact, _}

      assert report["reused"] == true
      assert report["run_id"] == 77
      assert report["conclusion"] == "success"
      assert report["pr_run"] == 12
      assert report["counts_for_pr"] == true
      assert report["artifacts_kept"] == true
      assert report["artifacts_deleted"] == []
      assert report["note"] =~ "rien n'est relancé"
      assert report["note"] =~ "SA CI, verte"
    end

    test "critère 1 — a reused pull_request run keeps its artifacts even with no open PR to name" do
      Process.put(:sha_runs, {:ok, [ci_pr_run()]})

      assert {:ok, report} = full_ci()
      refute_received {:dispatch, _, _, _, _}
      refute_received {:delete_artifact, _}
      assert report["reused"] == true
      assert report["artifacts_kept"] == true
      refute Map.has_key?(report, "pr_run")
    end

    test "critère 1 — the latest decides across origins: a green after a red is reused" do
      Process.put(:sha_runs, {:ok, [ci_pr_run(id: 70, conclusion: "failure"), ci_run(id: 77)]})

      assert {:ok, %{"reused" => true, "run_id" => 77}} = full_ci()
      refute_received {:dispatch, _, _, _, _}
    end

    test "critère 2 — an older green beside a later red or cancelled one: the CI runs as before" do
      for runs <- [
            [ci_run(id: 70), ci_run(id: 71, conclusion: "failure")],
            [ci_run(id: 70), ci_run(id: 71, conclusion: "cancelled")],
            [ci_run(id: 70), ci_pr_run(id: 71, conclusion: "failure")],
            [ci_pr_run(id: 70), ci_run(id: 71, conclusion: "cancelled")]
          ] do
        Process.put(:sha_runs, {:ok, runs})

        assert {:ok, report} = full_ci()
        assert_received {:dispatch, @repo, "ci.yml", _, %{}}
        assert report["reused"] == false
        assert report["run_id"] == 77
      end
    end

    test "GARDE critère 3 — a last run red or cancelled: dispatched again, as before" do
      for conclusion <- ["failure", "cancelled"] do
        Process.put(:sha_runs, {:ok, [ci_run(id: 70, conclusion: conclusion)]})

        assert {:ok, report} = full_ci()
        assert_received {:dispatch, @repo, "ci.yml", _, %{}}
        assert report["reused"] == false
      end
    end

    test "GARDE critère 4 — an unreadable list, or a last run not finished: as before" do
      for answer <- [
            {:error, {:http, 502, "bad gateway"}},
            {:ok, %{"unexpected" => "shape"}},
            {:ok, [ci_run(id: 70), ci_run(id: 71, status: "in_progress", conclusion: nil)]},
            {:ok, [ci_run(id: 70), ci_run(id: 71, status: "queued", conclusion: nil)]}
          ] do
        Process.put(:sha_runs, answer)

        assert {:ok, report} = full_ci()
        assert_received {:dispatch, @repo, "ci.yml", _, %{}}
        assert report["reused"] == false
      end
    end

    test "GARDE — only ci.yml on the exact sha counts: a trial, a push run, another sha are no green" do
      for run <- [
            ci_run(path: ".gitea/workflows/trial-uart.yml@refs/heads/lcars/trial-42-engineer"),
            ci_run(event: "push"),
            ci_run(head_sha: "0ldc0ffee")
          ] do
        Process.put(:sha_runs, {:ok, [run]})

        assert {:ok, report} = full_ci()
        assert_received {:dispatch, @repo, "ci.yml", _, %{}}
        assert report["reused"] == false
      end
    end

    test "GARDE critère 5 — a trial still runs on a green commit, and looks for no green" do
      Process.put(:trial_yaml, """
      name: trial-42-uart
      on: workflow_dispatch
      jobs:
        build:
          runs-on: shell
          steps: [{run: "true"}]
      """)

      Process.put(:sha_runs, {:ok, [ci_run()]})

      assert {:ok, report} = full_ci(workflow: "trial-uart.yml")
      trial_branch = Fleet.Forge.Protocol.trial_branch(42, "engineer")
      assert_received {:dispatch, @repo, "trial-uart.yml", ^trial_branch, %{}}
      refute_received {:runs_for_sha, _, _}
      assert report["reused"] == false
    end
  end

  # #541 — 2026-12-07 : l'attente relisait le run toutes les 2 s (des milliers de GET pour un essai
  # de deux heures) et la première expiration de la forge finissait l'appel en erreur, sans
  # `pending` ni conclusion. Horloge et forge sont des doubles : une heure se joue sans dormir.
  describe "#541 — the wait follows the run's length, and absorbs a forge that does not answer" do
    defp virtual_clock do
      Process.put(:now, 0)

      [
        clock: fn -> Process.get(:now) end,
        sleep: fn ms -> Process.put(:now, Process.get(:now) + ms) end
      ]
    end

    defp no_answer, do: {:error, {:transport, %Req.TransportError{reason: :timeout}}}

    # The run 77 on the delivery branch, as `GET /actions/runs/77` shows it.
    defp run_77(fields) do
      branch = Fleet.Forge.Protocol.feature_branch(42, "engineer")

      Map.merge(
        %{
          "id" => 77,
          "event" => "workflow_dispatch",
          "head_branch" => branch,
          "head_sha" => "c0ffee"
        },
        Map.new(fields, fn {k, v} -> {to_string(k), v} end)
      )
    end

    # A forge that ends the run at `ends_at` on the virtual clock, and drops the first `failures`
    # reads (`:always`: every read).
    defp clocked_run(ends_at, failures \\ 0) do
      Process.put(:failures, failures)
      fn -> clocked_answer(ends_at) end
    end

    defp clocked_answer(ends_at) do
      case Process.get(:failures) do
        :always ->
          no_answer()

        n when n > 0 ->
          Process.put(:failures, n - 1)
          no_answer()

        _ ->
          if Process.get(:now) >= ends_at,
            do: {:ok, run_77(status: "completed", conclusion: "success")},
            else: {:ok, run_77(status: "in_progress")}
      end
    end

    # Calls `ci_trial` again with the run_id while it answers `pending`, as a producer does.
    defp until_reported(opts, answer \\ nil, calls \\ 0)

    defp until_reported(opts, nil, 0),
      do: until_reported(opts, CiTrial.run(producer(), opts), 1)

    defp until_reported(opts, {:ok, %{"status" => "pending", "run_id" => id}}, calls)
         when calls < 10,
         do: until_reported(opts, CiTrial.run(producer(), [run_id: id] ++ opts), calls + 1)

    defp until_reported(_opts, answer, calls), do: {answer, calls}

    test "critère 1 — a run of an hour: at most 120 reads, its end seen within 60 s" do
      for offset_ms <- [0, 1_000, 4_999, 17_000, 33_333, 39_999, 59_000] do
        ends_at = 60 * 60_000 + offset_ms
        Process.put(:run, clocked_run(ends_at))
        Process.put(:run_reads, 0)
        opts = virtual_clock() ++ [max_wait_ms: CiTrial.default_max_wait_ms()]

        {{:ok, report}, calls} = until_reported(opts)

        assert report["conclusion"] == "success"
        assert report["run_id"] == 77
        # the hour spans several calls (each bounded at 25 min), one run for all of them
        assert calls >= 3
        assert_received {:dispatch, @repo, "ci.yml", _, %{}}
        refute_received {:dispatch, _, _, _, _}

        reads = Process.get(:run_reads)
        lag = Process.get(:now) - ends_at
        assert reads <= 120, "#{reads} reads of the run for an hour (end at +#{offset_ms} ms)"
        assert lag >= 0 and lag < 60_000, "end seen #{lag} ms after the forge"
      end
    end

    test "critère 2/5 — reads without an answer: the conclusion is reported, and counted" do
      Process.put(:run, clocked_run(0, 3))

      assert {:ok, report} = CiTrial.run(producer(), virtual_clock())

      assert report["conclusion"] == "success"
      assert report["run_id"] == 77
      assert report["forge_errors"] == 3
      assert report["forge_last_error"] =~ "timeout"
      assert_received {:dispatch, @repo, "ci.yml", _, %{}}
    end

    test "critère 2/5 — the resume's first read without an answer: read again, reported, counted" do
      Process.put(:run, clocked_run(0, 2))

      assert {:ok, report} = CiTrial.run(producer(), [run_id: 77] ++ virtual_clock())

      refute_received {:publish, _}
      refute_received {:dispatch, _, _, _, _}
      assert report["conclusion"] == "success"
      assert report["forge_errors"] == 2
    end

    test "critère 2 — a trial's reads without an answer: its report comes back, counted" do
      Process.put(:trial_yaml, """
      name: trial-42-uart
      on: workflow_dispatch
      jobs:
        build:
          runs-on: shell
          steps: [{run: "true"}]
      """)

      Process.put(:run, clocked_run(0, 2))

      assert {:ok, report} =
               CiTrial.run(producer(), [workflow: "trial-uart.yml"] ++ virtual_clock())

      assert report["conclusion"] == "success"
      assert report["workflow"] == "trial-uart.yml"
      assert report["forge_errors"] == 2
      assert report["branch_deleted"] == true
    end

    test "critère 2 — a rework's search for its PR run absorbs a forge without an answer" do
      Process.put(:open_pr, {:ok, %{number: 12, head_sha: "c0ffee"}})

      Process.put(:ci_yaml, """
      name: CI
      on:
        pull_request:
        workflow_dispatch:
      jobs:
        gates:
          runs-on: shell
          steps: [{run: "true"}]
      """)

      pr_run = run_77(event: "pull_request", path: ".gitea/workflows/ci.yml@refs/pull/12/head")
      Process.put(:search_failures, 2)

      # The commit's green is looked for first (no filter), then the PR run (`pull_request`).
      Process.put(:sha_runs, fn
        [event: "pull_request"] ->
          case Process.get(:search_failures) do
            0 ->
              {:ok, [Map.put(pr_run, "status", "queued")]}

            n ->
              Process.put(:search_failures, n - 1)
              no_answer()
          end

        [] ->
          {:ok, []}
      end)

      done = Map.merge(pr_run, %{"status" => "completed", "conclusion" => "success"})
      Process.put(:run, {:ok, done})

      assert {:ok, report} =
               CiTrial.run(producer(), [pr_run_wait_ms: 90_000] ++ virtual_clock())

      # the PR run is awaited, never doubled by a dispatch
      refute_received {:dispatch, _, _, _, _}
      assert report["pr_run"] == 12
      assert report["conclusion"] == "success"
      assert report["forge_errors"] == 2
    end

    test "critère 3 — a forge silent to the deadline: `pending` with the run_id; the resume takes it" do
      Process.put(:run, clocked_run(0, :always))
      opts = virtual_clock() ++ [max_wait_ms: 10 * 60_000]

      assert {:ok, %{"status" => "pending", "phase" => "unknown", "run_id" => 77} = pending} =
               CiTrial.run(producer(), opts)

      assert pending["forge_errors"] > 0
      assert pending["detail"] =~ ~s({"run_id": 77})
      # the call ended on its deadline, not past it
      assert Process.get(:now) == 10 * 60_000
      assert_received {:publish, _}
      assert_received {:dispatch, @repo, "ci.yml", _, %{}}

      # still silent: the resume answers `pending` on the same run, and dispatches nothing
      assert {:ok, %{"status" => "pending", "run_id" => 77}} =
               CiTrial.run(producer(), [run_id: 77] ++ opts)

      Process.put(:run, clocked_run(0))
      assert {:ok, report} = CiTrial.run(producer(), [run_id: 77] ++ virtual_clock())
      refute_received {:dispatch, _, _, _, _}
      refute_received {:publish, _}
      assert report["conclusion"] == "success"
      refute Map.has_key?(report, "forge_errors")
    end

    test "critère 4 — the forge's own answer stays final: an HTTP error ends the call at once" do
      Process.put(:run, {:error, {:http, 404, "not found"}})

      assert {:error, {:http, 404, _}} = CiTrial.run(producer(), virtual_clock())
      assert Process.get(:now) == 0
      assert Process.get(:run_reads) == 1

      assert {:error, {:http, 404, _}} = CiTrial.run(producer(), [run_id: 77] ++ virtual_clock())
    end
  end
end
