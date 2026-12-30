defmodule Fleet.Forge.TrialProofTest do
  @moduledoc """
  Which run of a commit stands for its PR CI, the statuses that report it, and when the PR's
  duplicate run can be skipped. Every forge read and write goes through injected seams.
  """
  use ExUnit.Case, async: true

  alias Fleet.Forge.TrialProof

  @repo "fleet/demo"
  @sha "c0ffee0000000000000000000000000000000001"
  @other "beef000000000000000000000000000000000002"

  @ci_yaml """
  name: CI
  on:
    pull_request:
    workflow_dispatch:
  jobs:
    test:
      runs-on: shell
      steps:
        - run: true
  """

  defp run(fields) do
    Map.merge(
      %{
        "id" => 10,
        "event" => "workflow_dispatch",
        "path" => "ci.yml@refs/heads/lcars/issue-7-engineer",
        "head_sha" => @sha,
        "status" => "completed",
        "conclusion" => "success"
      },
      Map.new(fields, fn {k, v} -> {to_string(k), v} end)
    )
  end

  defp seams(extra \\ []) do
    me = self()

    Keyword.merge(
      [
        forge_opts: [token: "system"],
        runs_for_sha_fun: fn @repo, sha, filters, _o ->
          send(me, {:runs_for_sha, sha, filters})
          {:ok, Process.get(:runs, [])}
        end,
        run_jobs_fun: fn @repo, _id, _o -> {:ok, Process.get(:jobs, [])} end,
        get_file_fun: fn @repo, path, o ->
          case Map.fetch(Process.get(:files, %{}), path) do
            {:ok, yaml} ->
              send(me, {:get_file, path, o[:ref]})
              {:ok, %{content: yaml, sha: "blob"}}

            :error ->
              {:error, :not_found}
          end
        end,
        list_dir_fun: fn @repo, ".gitea/workflows", o ->
          send(me, {:list_dir, o[:ref]})
          Process.get(:dir, {:ok, ["ci.yml"]})
        end,
        post_status_fun: fn @repo, sha, attrs, o ->
          send(me, {:status, sha, attrs, o})
          Process.get(:post, {:ok, %{}})
        end
      ],
      extra
    )
  end

  describe "proof_run/2 — what counts" do
    test "a completed green dispatched ci.yml run on the exact sha" do
      assert {:ok, %{"id" => 10}} = TrialProof.proof_run([run([])], @sha)
    end

    test "the path may carry the workflows directory" do
      r = run(path: ".gitea/workflows/ci.yml@refs/heads/x")
      assert {:ok, _} = TrialProof.proof_run([r], @sha)
    end

    test "red, cancelled, running: no proof" do
      assert {:none, {:trial_not_green, 10, "failure"}} =
               TrialProof.proof_run([run(conclusion: "failure")], @sha)

      assert {:none, {:trial_not_green, 10, "cancelled"}} =
               TrialProof.proof_run([run(conclusion: "cancelled")], @sha)

      assert {:none, {:trial_not_finished, 10}} =
               TrialProof.proof_run([run(status: "in_progress", conclusion: nil)], @sha)

      assert {:none, {:trial_not_finished, 10}} =
               TrialProof.proof_run([run(status: "queued", conclusion: nil)], @sha)
    end

    test "another sha, a trial-*.yml, a pull_request run: no proof" do
      assert {:none, :no_trial} = TrialProof.proof_run([run(head_sha: @other)], @sha)

      assert {:none, :no_trial} =
               TrialProof.proof_run([run(path: "trial-uart.yml@refs/heads/x")], @sha)

      assert {:none, :no_trial} = TrialProof.proof_run([run(event: "pull_request")], @sha)
    end

    test "the LATEST run decides: a red one after a green one leaves no proof" do
      runs = [run(id: 10), run(id: 11, conclusion: "failure")]
      assert {:none, {:trial_not_green, 11, "failure"}} = TrialProof.proof_run(runs, @sha)

      runs = [run(id: 12, status: "in_progress", conclusion: nil), run(id: 11)]
      assert {:none, {:trial_not_finished, 12}} = TrialProof.proof_run(runs, @sha)
    end

    test "a green run after a red one is a proof" do
      runs = [run(id: 10, conclusion: "failure"), run(id: 11)]
      assert {:ok, %{"id" => 11}} = TrialProof.proof_run(runs, @sha)
    end
  end

  describe "find/3" do
    test "asks the forge for the dispatched runs of that sha" do
      Process.put(:runs, [run([])])
      assert {:ok, %{"id" => 10}} = TrialProof.find(@repo, @sha, seams())
      assert_received {:runs_for_sha, @sha, [event: "workflow_dispatch"]}
    end

    test "an unreadable run list is no proof, never an error" do
      s = seams(runs_for_sha_fun: fn _r, _s, _f, _o -> {:error, {:http, 500, "boom"}} end)
      assert {:none, {:runs_unreadable, {:http, 500, "boom"}}} = TrialProof.find(@repo, @sha, s)
    end
  end

  describe "attest/4 — the statuses" do
    setup do
      Process.put(:files, %{".gitea/workflows/ci.yml" => @ci_yaml})

      Process.put(:jobs, [
        %{"id" => 1, "name" => "test", "conclusion" => "success"},
        %{"id" => 2, "name" => "lint", "conclusion" => "skipped"}
      ])

      :ok
    end

    test "one success status per green job, under Gitea's own context shape, signed by the caller" do
      assert {:ok, ["CI / test (workflow_dispatch)"]} =
               TrialProof.attest(@repo, @sha, run([]), seams())

      assert_received {:get_file, ".gitea/workflows/ci.yml", @sha}
      assert_received {:status, @sha, attrs, [token: "system"]}
      assert attrs.state == "success"
      assert attrs.context == "CI / test (workflow_dispatch)"
      assert attrs.description =~ "run 10"
      refute_received {:status, _, _, _}

      # The protection of main requires `CI / *`: the context this rail posts is under that glob.
      assert ["CI / *"] == Fleet.Project.Onboard.Faces.main_status_check_contexts()
      assert String.starts_with?(attrs.context, "CI / ")
    end

    test "a workflow without a name is named after its file, as Gitea does" do
      Process.put(:files, %{
        ".gitea/workflows/ci.yml" => String.replace(@ci_yaml, "name: CI\n", "")
      })

      assert {:ok, ["ci.yml / test (workflow_dispatch)"]} =
               TrialProof.attest(@repo, @sha, run([]), seams())
    end

    test "no green job, an unreadable workflow, a refused status: errors, said" do
      Process.put(:jobs, [%{"name" => "lint", "conclusion" => "skipped"}])
      assert {:error, {:no_green_job, 10}} = TrialProof.attest(@repo, @sha, run([]), seams())

      Process.put(:jobs, [%{"name" => "test", "conclusion" => "success"}])
      Process.put(:files, %{})

      assert {:error, {:workflow_unreadable, :not_found}} =
               TrialProof.attest(@repo, @sha, run([]), seams())

      Process.put(:files, %{".gitea/workflows/ci.yml" => @ci_yaml})
      Process.put(:post, {:error, {:http, 403, "forbidden"}})

      assert {:error, {:status_not_posted, "CI / test (workflow_dispatch)", {:http, 403, _}}} =
               TrialProof.attest(@repo, @sha, run([]), seams())
    end

    test "stand_in/3 = find, then attest" do
      Process.put(:runs, [run([])])

      assert {:ok, %{run_id: 10, contexts: ["CI / test (workflow_dispatch)"]}} =
               TrialProof.stand_in(@repo, @sha, seams())

      Process.put(:runs, [run(conclusion: "failure")])

      assert {:none, {:trial_not_green, 10, "failure"}} =
               TrialProof.stand_in(@repo, @sha, seams())
    end
  end

  describe "pr_run_skippable?/3 — the duplicate" do
    @trial_yaml """
    name: trial uart
    on: workflow_dispatch
    jobs: {}
    """

    @lint_yaml """
    name: Lint
    on: [pull_request]
    jobs: {}
    """

    test "ci.yml and dispatch-only essays: skippable, read at the commit" do
      Process.put(:dir, {:ok, ["ci.yml", "trial-uart.yml", "README.md"]})
      Process.put(:files, %{".gitea/workflows/trial-uart.yml" => @trial_yaml})

      assert TrialProof.pr_run_skippable?(@repo, @sha, seams())
      assert_received {:list_dir, @sha}
      assert_received {:get_file, ".gitea/workflows/trial-uart.yml", @sha}
    end

    test "another workflow a PR triggers: the skip would lose it — not skippable" do
      Process.put(:dir, {:ok, ["ci.yml", "lint.yml"]})
      Process.put(:files, %{".gitea/workflows/lint.yml" => @lint_yaml})
      refute TrialProof.pr_run_skippable?(@repo, @sha, seams())

      target = String.replace(@lint_yaml, "[pull_request]", "[pull_request_target]")
      Process.put(:files, %{".gitea/workflows/lint.yml" => target})
      refute TrialProof.pr_run_skippable?(@repo, @sha, seams())
    end

    test "anything unreadable, or no ci.yml: not skippable" do
      Process.put(:dir, {:ok, ["ci.yml", "lint.yml"]})
      Process.put(:files, %{})
      refute TrialProof.pr_run_skippable?(@repo, @sha, seams())

      Process.put(:dir, {:error, {:http, 500, "boom"}})
      refute TrialProof.pr_run_skippable?(@repo, @sha, seams())

      Process.put(:dir, {:ok, ["build.yml"]})
      refute TrialProof.pr_run_skippable?(@repo, @sha, seams())
    end

    test "the skip string is Gitea's default, at the end of the title" do
      assert TrialProof.mark_skip("Livrable #7") == "Livrable #7 [skip ci]"
      assert TrialProof.skip_marker() == "[skip ci]"
    end
  end

  # Ticket 210 : sur une reprise, l'essai est le run `pull_request` que le push a créé.
  describe "pr_run/2 — the PR run a rework's push created" do
    defp pr(fields), do: run([event: "pull_request", path: "ci.yml@refs/pull/12/head"] ++ fields)

    test "the latest pull_request run of ci.yml on the exact sha, whatever its status" do
      assert %{"id" => 11} = TrialProof.pr_run([pr(id: 10), pr(id: 11, status: "queued")], @sha)
      assert %{"id" => 12} = TrialProof.pr_run([pr(id: 12, conclusion: "failure")], @sha)
    end

    test "critère 4 — another workflow a PR triggers keeps its own run, and is never taken for the CI" do
      lint = pr(id: 20, path: ".gitea/workflows/lint.yml@refs/pull/12/head")
      ci = pr(id: 19, path: ".gitea/workflows/ci.yml@refs/pull/12/head")

      assert %{"id" => 19} = TrialProof.pr_run([lint, ci], @sha)
      assert TrialProof.pr_run([lint], @sha) == nil
    end

    test "a dispatched run, a push run, another sha: not the PR run" do
      assert TrialProof.pr_run([run([])], @sha) == nil
      assert TrialProof.pr_run([run(event: "push")], @sha) == nil
      assert TrialProof.pr_run([pr(head_sha: @other)], @sha) == nil
      assert TrialProof.pr_run([%{"event" => "pull_request"}, :junk], @sha) == nil
    end
  end

  # Ticket 227 : un commit déjà vert n'est pas rejoué par `ci_trial` — le dernier run de ci.yml décide.
  describe "last_ci_run/2 — the last full CI of a commit, whatever its origin" do
    defp pr_ci(fields),
      do: run([event: "pull_request", path: "ci.yml@refs/pull/12/head"] ++ fields)

    test "the most recent ci.yml run on the exact sha, dispatched or pull_request, whatever its status" do
      assert %{"id" => 11} = TrialProof.last_ci_run([run(id: 10), pr_ci(id: 11)], @sha)
      assert %{"id" => 11} = TrialProof.last_ci_run([pr_ci(id: 10), run(id: 11)], @sha)

      assert %{"id" => 12, "conclusion" => "failure"} =
               TrialProof.last_ci_run([run(id: 10), pr_ci(id: 12, conclusion: "failure")], @sha)

      assert %{"id" => 13, "status" => "queued"} =
               TrialProof.last_ci_run([run(id: 10), run(id: 13, status: "queued")], @sha)
    end

    test "a trial-*.yml, a push run, another sha, junk: never the CI" do
      assert TrialProof.last_ci_run([run(path: "trial-uart.yml@refs/heads/x")], @sha) == nil
      assert TrialProof.last_ci_run([run(event: "push")], @sha) == nil
      assert TrialProof.last_ci_run([run(head_sha: @other)], @sha) == nil
      assert TrialProof.last_ci_run([%{"event" => "workflow_dispatch"}, :junk], @sha) == nil
      assert TrialProof.last_ci_run([], @sha) == nil
    end
  end

  describe "ci_pr_triggered?/3" do
    test "read at the commit: true for a ci.yml a pull request triggers, false otherwise" do
      Process.put(:files, %{".gitea/workflows/ci.yml" => @ci_yaml})
      assert TrialProof.ci_pr_triggered?(@repo, @sha, seams()) == true
      assert_received {:get_file, ".gitea/workflows/ci.yml", @sha}

      dispatch_only = String.replace(@ci_yaml, "  pull_request:\n", "")
      Process.put(:files, %{".gitea/workflows/ci.yml" => dispatch_only})
      assert TrialProof.ci_pr_triggered?(@repo, @sha, seams()) == false
    end

    test "unreadable: :unknown, never false" do
      Process.put(:files, %{})
      assert TrialProof.ci_pr_triggered?(@repo, @sha, seams()) == :unknown
    end
  end
end
