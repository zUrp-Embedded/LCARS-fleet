defmodule Fleet.Pilot.CodeCardVerdictFloorTest do
  @moduledoc """
  The verdict floor of the shipped `code` card, at judgement: through
  `ReviewLifecycle.dispatch_by_verdicts/6`, with a double of the forge that records every write,
  a PR whose jury approves with an `important` finding is not promoted — it takes the gray-zone
  path (`VerdictException`) a PR blocked by the card's policy takes. A `minor` finding alone does
  not block: the PR is merged. The shipped card, read where the route names it; no real forge.
  """
  # Serialized: role tokens, the worktree-sync seam and the exception pass are global configuration.
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Ctx
  alias Fleet.TestEnv
  alias Fleet.Workflow.Loader

  @shipped Path.expand("../../../priv/catalogue/workflow/workflow_maps", __DIR__)
  @repo "fleet/demo"
  @pr 12
  @n 42
  @head "lcars/issue-42-engineer"
  @gray_zone "[verdict-gatekeeper:pr-12:round-1]"
  @escalation "[merge-blocked-escalation:pr-12:verdict_gray_zone]"

  defmodule SpySync do
    def sync(_repo, _branch), do: :ok
  end

  # A cap-profile loader that resolves nothing: the arbiter's dispatch stops at its profile, which
  # is where the gray zone escalates rather than leave a PR nobody owns.
  defmodule NoProfiles do
    def load(_role), do: {:error, :no_profile_in_this_test}
    def load(_role, _root), do: {:error, :no_profile_in_this_test}
  end

  # The forge: the issue sits at the review stage of the `code` card; every write is sent to the test.
  defmodule Forge do
    @sha String.duplicate("c0", 20)

    def get_route(_repo, 42, _opts), do: {:ok, {"code", "review"}}
    def get_route(_repo, _n, _opts), do: :none
    def system_route(repo, n, opts), do: get_route(repo, n, opts)

    def get_pull(_repo, n, _opts) do
      {:ok,
       %{
         "number" => n,
         "head" => %{"sha" => @sha, "ref" => "lcars/issue-42-engineer"},
         "base" => %{"ref" => "main"},
         "mergeable" => true,
         "updated_at" => DateTime.to_iso8601(DateTime.utc_now())
       }}
    end

    # The approved path never reads the CI: a read here is a path this test does not expect.
    def commit_ci_report(_repo, _sha, _opts), do: raise("the CI was read on the approved path")
    def commit_ci_state(_repo, _sha, _opts), do: raise("the CI was read on the approved path")

    def list_comments(_repo, _n, _opts), do: {:ok, []}
    def count_change_request_rounds(_repo, _pr, _opts), do: {:ok, 0}
    def count_comments_marked(_repo, _pr, _marker, _opts), do: {:ok, 0}

    def post_comment(_repo, n, body, opts) do
      send(self(), {:comment, n, body, Keyword.get(opts, :dedup_signature)})
      {:ok, %{}}
    end

    def merge_pr(_repo, pr, opts) do
      send(self(), {:merge, pr, opts})
      :ok
    end

    def pr_review_state(_repo, _pr, _opts),
      do: {:ok, %{verdicts: %{}, reviewers: [], outcome: :no_jury}}

    def add_label(_repo, n, label, _opts) do
      send(self(), {:label, n, label})
      {:ok, :added}
    end

    def remove_label(_repo, _n, _label, _opts), do: {:ok, :removed}
    def set_stage(_repo, _n, _stage, _opts), do: {:ok, :posted}
    def get_issue(_repo, n, _opts), do: {:ok, %{"number" => n, "state" => "open"}}

    def close_issue(_repo, n, _opts) do
      send(self(), {:closed, n})
      {:ok, :closed}
    end

    def stop_stopwatch(_repo, _n, _opts), do: {:ok, :stopped}
  end

  setup %{tmp_dir: tmp} do
    TestEnv.put_env_restoring(:lcars_fleet, :pilot_worktree_sync, SpySync)
    TestEnv.put_env_restoring(:lcars_fleet, :pilot_verdict_exception_pass?, true)
    TestEnv.put_env_restoring(:lcars_fleet, :credentials_role_tokens_dir, tmp)
    TestEnv.put_role_token!("chief", "CHIEF-TOKEN")
    TestEnv.put_role_token!("gatekeeper", "GK-TOKEN")

    # The project declares `code`: the route's card and the project's fallback are the same card.
    code_root = Path.join(tmp, "code")
    File.mkdir_p!(Path.join(code_root, "demo"))

    File.write!(
      Path.join([code_root, "demo", ".lcars.json"]),
      Jason.encode!(%{
        "declared_at" => "2026-11-22",
        "declared_by" => "human",
        "justification" => "x",
        "pipeline_default" => "code"
      })
    )

    {:ok, code_root: code_root}
  end

  defp ctx(code_root) do
    test = self()

    %Ctx{
      forge: Forge,
      loader: NoProfiles,
      workflow_map_loader: fn name, _opts -> Loader.load!(name, workflow_maps_root: @shipped) end,
      spawner: nil,
      task_queue: nil,
      resolver: fn _, _ -> {:ok, nil} end,
      repo: @repo,
      forge_opts: [token: "SYSTEM-TOKEN"],
      wake_recovery: fn _, f, _ -> f.() end,
      opts: [
        pr_base_branch: "main",
        code_root: code_root,
        incident_fun: fn kind, role, why, _opts ->
          send(test, {:incident, kind, role, why})
          :ok
        end
      ]
    }
  end

  defp jury, do: Loader.load!("code", workflow_maps_root: @shipped)["jury"]

  # Every juror approves; `qualifier` reports one finding of `severity`.
  defp judged(code_root, severity) do
    verdicts = Map.new(jury(), &{&1, :approved})

    findings = %{
      "qualifier" => %{"findings" => [%{"severity" => severity, "description" => "écart"}]},
      "reviewer" => %{"findings" => []}
    }

    ReviewLifecycle.dispatch_by_verdicts(jury(), verdicts, findings, @pr, @head, ctx(code_root))
  end

  test "the `code` card's policy, as the gate reads it on this route, is `important`", %{
    code_root: code_root
  } do
    assert jury() == ["qualifier", "reviewer"]

    assert Fleet.Project.Roles.verdict_policy_for(Forge, @repo, @n,
             forge_opts: [],
             code_root: code_root
           ) == %{"block_at" => "important"}
  end

  test "approved with an `important` finding: not promoted, sent to arbitration at `important`",
       %{code_root: code_root} do
    assert {:skipped, {:merge_blocked_escalated, @pr}} = judged(code_root, "important")

    refute_received {:merge, _, _}
    refute_received {:closed, _}

    # The gray zone's pass: its marker on the PR, citing the threshold the card declares.
    assert_received {:comment, @pr, body, @gray_zone}
    assert body =~ "Zone grise"
    assert body =~ "`important`"

    # No arbiter could be summoned here: the PR goes to the architect, not to the merge.
    assert_received {:comment, @n, _body, @escalation}
    assert_received {:label, @n, "lcars-awaits-arch"}
  end

  test "approved with a `minor` finding only: merged, no arbitration", %{code_root: code_root} do
    assert {:ok, {:merged, @pr}} = judged(code_root, "minor")

    assert_received {:merge, @pr, opts}
    assert opts[:token] == "CHIEF-TOKEN"
    refute_received {:comment, @pr, _, @gray_zone}
  end
end
