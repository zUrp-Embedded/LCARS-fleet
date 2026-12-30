defmodule Fleet.Pilot.DocMergeTest do
  @moduledoc """
  The doc card's merge, through `ReviewLifecycle.dispatch_by_verdicts/6` with a double of the forge
  that records every write: the CI of the head by state (green, red, pending, absent), the checks
  at merge time (bound, head, diff), the forced merge itself — and the other cards' merge, which
  does not change. The shipped cards, a fixture `.lcars.json` under a tmp code root, no real forge.
  """
  # Serialized: role tokens and the worktree-sync seam are global configuration.
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Ctx
  alias Fleet.TestEnv
  alias Fleet.Workflow.Loader

  @shipped Path.expand("../../../priv/catalogue/workflow/workflow_maps", __DIR__)
  @repo "fleet/demo"
  @pr 12
  @head "lcars/issue-42-scribe"
  @sha String.duplicate("c0", 20)
  @moved String.duplicate("d1", 20)
  @bound %{"paths" => ["README.md", "docs/**"], "max_lines" => 10}

  defmodule SpySync do
    def sync(_repo, _branch), do: :ok
  end

  # A cap-profile loader that resolves nothing: a rework dispatch stops at the producer's profile,
  # which is where these tests observe that the producer was the one sent back.
  defmodule NoProfiles do
    def load(_role), do: {:error, :no_profile_in_this_test}
    def load(_role, _root), do: {:error, :no_profile_in_this_test}
  end

  # The forge, as the test process configures it (`Process.put`): every write is sent to the test.
  defmodule Forge do
    @sha_default String.duplicate("c0", 20)

    # A PR in review: its issue sits at the review stage of the card under test.
    def get_route(_repo, 42, _opts), do: {:ok, {Process.get(:card), "review"}}
    def get_route(_repo, _n, _opts), do: :none
    def system_route(repo, n, opts), do: get_route(repo, n, opts)

    # Successive reads of the PR answer successive heads, the last one repeated.
    def get_pull(_repo, n, _opts) do
      sha =
        case Process.get(:heads, [@sha_default]) do
          [only] ->
            only

          [first | rest] ->
            Process.put(:heads, rest)
            first
        end

      {:ok,
       %{
         "number" => n,
         "head" => %{"sha" => sha, "ref" => "lcars/issue-42-scribe"},
         "base" => %{"ref" => "main"},
         "mergeable" => Process.get(:mergeable, true),
         "updated_at" => Process.get(:updated_at) || DateTime.to_iso8601(DateTime.utc_now())
       }}
    end

    def commit_ci_report(_repo, sha, _opts) do
      send(self(), {:ci_read, sha})

      case Process.get(:ci, :success) do
        :forbidden -> raise "the CI was read on a path that does not check it"
        state -> {:ok, {state, [%{"context" => "CI / gates (pull_request)", "state" => "x"}]}}
      end
    end

    def commit_ci_state(_repo, _sha, _opts), do: raise("commit_ci_report is the read")

    def list_comments(_repo, _n, _opts),
      do: {:ok, Enum.map(Process.get(:comments, []), &%{"body" => &1})}

    def count_change_request_rounds(_repo, _pr, _opts), do: {:ok, 0}

    def post_comment(_repo, n, body, opts) do
      send(self(), {:comment, n, body, opts})
      {:ok, %{}}
    end

    # `:merge_refusal` is what the forge answers instead of merging; it then reads the PR as not
    # mergeable while it recomputes, as Gitea 1.26.1 did after its 409 (measure Q7, run 3798).
    def merge_pr(_repo, pr, opts) do
      send(self(), {:merge, pr, opts})

      case Process.get(:merge_refusal) do
        nil ->
          :ok

        refusal ->
          Process.put(:mergeable, false)
          {:error, refusal}
      end
    end

    def pr_review_state(_repo, _pr, _opts),
      do: {:ok, %{verdicts: Process.get(:verdicts, %{}), reviewers: [], outcome: :no_jury}}

    def add_label(_repo, n, label, _opts) do
      send(self(), {:label, n, label})
      {:ok, :added}
    end

    def remove_label(_repo, _n, _label, _opts), do: {:ok, :removed}
    def set_stage(_repo, _n, _stage, _opts), do: {:ok, :posted}

    def close_issue(_repo, n, _opts) do
      send(self(), {:closed, n})
      {:ok, :closed}
    end

    def stop_stopwatch(_repo, _n, _opts), do: {:ok, :stopped}
  end

  setup %{tmp_dir: tmp} do
    TestEnv.put_env_restoring(:lcars_fleet, :pilot_worktree_sync, SpySync)
    TestEnv.put_env_restoring(:lcars_fleet, :credentials_role_tokens_dir, tmp)
    TestEnv.put_role_token!("chief", "CHIEF-TOKEN")
    TestEnv.put_role_token!("gatekeeper", "GK-TOKEN")

    code_root = Path.join(tmp, "code")
    File.mkdir_p!(Path.join(code_root, "demo"))
    Process.put(:card, "doc")

    {:ok, code_root: code_root}
  end

  defp declare!(code_root, bound) do
    declaration =
      %{
        "declared_at" => "2026-11-01",
        "declared_by" => "human",
        "justification" => "x",
        "pipeline_default" => "brief-gate"
      }
      |> then(&if(bound, do: Map.put(&1, "doc_bound", bound), else: &1))

    File.write!(Path.join([code_root, "demo", ".lcars.json"]), Jason.encode!(declaration))
  end

  # A catalogue manifest for the project's org, declaring `bound` as its default doc bound (`nil`:
  # none). Every test names its catalogue: the shipped one declares a default.
  defp catalogue!(code_root, bound) do
    root = Path.join(Path.dirname(code_root), "catalogue-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)

    File.write!(
      Path.join(root, "catalogue.yaml"),
      "api_version: 1\nname: fleet\ndefault_card: brief-gate\n" <>
        if(bound, do: "doc_bound: #{Jason.encode!(bound)}\n", else: "")
    )

    root
  end

  # The diff of a head, as the code clone would measure it: `diffs` maps a SHA to its entries.
  defp ctx(code_root, extra \\ []) do
    diffs = Keyword.get(extra, :diffs, %{@sha => [{"README.md", 2, 1}]})
    test = self()
    catalogue = Keyword.get_lazy(extra, :catalogue_root, fn -> catalogue!(code_root, nil) end)

    opts =
      [
        pr_base_branch: "main",
        code_root: code_root,
        catalogue_root: catalogue,
        doc_diff_fun: fn @repo, @head, "main", sha ->
          send(test, {:diff_measured, sha})

          case Map.fetch(diffs, sha) do
            {:ok, entries} -> {:ok, entries}
            :error -> {:error, :unknown_sha}
          end
        end,
        list_dir_fun: Keyword.get(extra, :list_dir_fun, fn _r, _d, _o -> {:ok, ["ci.yml"]} end),
        runs_for_sha_fun:
          Keyword.get(extra, :runs_for_sha_fun, fn _r, _s, _f, _o -> {:ok, []} end),
        recent_runs_fun: fn _r, _f, _o -> {:ok, %{runs: [], total: 0}} end,
        run_jobs_fun: fn _r, _id, _o -> {:ok, []} end,
        rerun_fun: fn _r, id, :failed, _o ->
          send(test, {:rerun, id})
          {:ok, %{}}
        end,
        incident_fun: fn kind, role, why, _opts ->
          send(test, {:incident, kind, role, why})
          :ok
        end
      ]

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
      opts: opts
    }
  end

  # No jury observed: what the poller hands over for a jury-less card's PR.
  defp promote(ctx), do: ReviewLifecycle.dispatch_by_verdicts([], %{}, %{}, @pr, @head, ctx)

  defp iso_ago(sec),
    do: DateTime.utc_now() |> DateTime.add(-sec, :second) |> DateTime.to_iso8601()

  defp refute_merged, do: refute_received({:merge, _, _})

  describe "the forced merge, under the bound (criterion 6)" do
    test "0 approvals, CI green, diff within the bound: the system account merges the verified head, forced",
         %{code_root: code_root} do
      declare!(code_root, @bound)

      assert {:ok, {:merged, @pr}} = promote(ctx(code_root))

      assert_received {:ci_read, @sha}
      assert_received {:diff_measured, @sha}
      assert_received {:merge, @pr, opts}

      # The identity: the pilot's own account (owner of the org), never the merge rail's role.
      assert opts[:token] == "SYSTEM-TOKEN"
      # The body: forced, pinned to the head whose CI and diff were checked.
      assert opts[:force_merge] == true
      assert opts[:head_commit_id] == @sha
      assert opts[:method] == "merge"

      # The seal says what happened, under the decision rail.
      assert_received {:comment, 42, seal, seal_opts}
      assert seal =~ "carte doc, sans juge"
      assert seal =~ "compte système"
      assert seal =~ String.slice(@sha, 0, 12)
      assert seal_opts[:token] == "GK-TOKEN"
      assert_received {:closed, 42}
    end

    test "a human's approval on a doc PR changes nothing: still the bounded, forced path", %{
      code_root: code_root
    } do
      declare!(code_root, @bound)
      Process.put(:verdicts, %{"reviewer" => :approved})

      assert {:ok, {:merged, @pr}} =
               ReviewLifecycle.dispatch_by_verdicts(
                 ["reviewer"],
                 %{"reviewer" => :approved},
                 %{},
                 @pr,
                 @head,
                 ctx(code_root)
               )

      assert_received {:merge, @pr, opts}
      assert opts[:token] == "SYSTEM-TOKEN"
      assert opts[:force_merge] == true
    end
  end

  describe "the catalogue's default bound, for a project that declares none (#151)" do
    test "no `doc_bound` in its `.lcars.json`: merged under its catalogue's bound", %{
      code_root: code_root
    } do
      declare!(code_root, nil)
      catalogue = catalogue!(code_root, %{"paths" => ["README*"], "max_lines" => 5})

      assert {:ok, {:merged, @pr}} = promote(ctx(code_root, catalogue_root: catalogue))
      assert_received {:diff_measured, @sha}
      assert_received {:merge, @pr, opts}
      assert opts[:force_merge] == true
      assert opts[:head_commit_id] == @sha
    end

    test "a diff outside the catalogue's bound is not merged", %{code_root: code_root} do
      declare!(code_root, nil)
      catalogue = catalogue!(code_root, %{"paths" => ["docs/**"], "max_lines" => 5})

      assert {:skipped, {:merge_blocked_escalated, @pr}} =
               promote(ctx(code_root, catalogue_root: catalogue))

      assert_received {:comment, 42, body, opts}
      assert body =~ "`README.md` est hors de la borne doc"
      assert opts[:dedup_signature] =~ "doc_bound_outside"
      refute_merged()
    end

    test "the project's own bound replaces the catalogue's: narrower, it refuses what the catalogue allows",
         %{code_root: code_root} do
      declare!(code_root, %{"paths" => ["docs/**"], "max_lines" => 10})
      catalogue = catalogue!(code_root, %{"paths" => ["README*", "docs/**"], "max_lines" => 400})

      assert {:skipped, {:merge_blocked_escalated, @pr}} =
               promote(ctx(code_root, catalogue_root: catalogue))

      assert_received {:comment, 42, body, _opts}
      assert body =~ "`README.md` est hors de la borne doc"
      refute_merged()
    end
  end

  describe "the CI of the head on the doc path (criterion 5) — never a merge request unless green" do
    test "red, a failed run of the head: re-run once, no merge", %{code_root: code_root} do
      declare!(code_root, @bound)
      Process.put(:ci, :failure)

      runs = fn _r, _s, _f, _o ->
        {:ok, [%{"id" => 900, "event" => "pull_request", "conclusion" => "failure"}]}
      end

      assert {:ok, {:ci_rerun, @pr, [900]}} = promote(ctx(code_root, runs_for_sha_fun: runs))
      assert_received {:rerun, 900}
      refute_merged()
    end

    test "red again after the re-run: the scribe is sent back to rework, no merge", %{
      code_root: code_root
    } do
      declare!(code_root, @bound)
      Process.put(:ci, :failure)
      sha8 = String.slice(@sha, 0, 8)
      Process.put(:comments, ["[ci-rerun:pr-#{@pr}:#{sha8}]"])

      # The rework is dispatched to the PR's producer, the scribe: here it stops at its profile.
      assert {:skipped, :no_role} = promote(ctx(code_root))
      assert_received {:incident, "review_role", "scribe", :cap_profile_unresolvable}
      refute_merged()
    end

    test "red past the rework budget: escalation, no merge", %{code_root: code_root} do
      declare!(code_root, @bound)
      Process.put(:ci, :failure)

      Process.put(:comments, [
        "[ci-red:pr-#{@pr}:aaaaaaaa]",
        "[ci-red:pr-#{@pr}:bbbbbbbb]"
      ])

      assert {:skipped, {:merge_blocked_escalated, @pr}} = promote(ctx(code_root))
      assert_received {:label, 42, "lcars-awaits-arch"}
      assert_received {:comment, 42, body, _}
      assert body =~ "ROUGE sur deux têtes"
      refute_merged()
    end

    test "pending, recent: a bounded wait, no merge", %{code_root: code_root} do
      declare!(code_root, @bound)
      Process.put(:ci, :pending)

      assert {:skipped, :ci_pending} = promote(ctx(code_root))
      refute_merged()
      refute_received {:diff_measured, _}
    end

    test "pending past the deadline with no live run behind it: escalation `ci_stalled`, no merge",
         %{code_root: code_root} do
      declare!(code_root, @bound)
      Process.put(:ci, :pending)
      Process.put(:updated_at, iso_ago(2 * 3600))

      assert {:skipped, {:merge_blocked_escalated, @pr}} = promote(ctx(code_root))
      assert_received {:label, 42, "lcars-awaits-arch"}
      assert_received {:comment, 42, body, opts}
      assert body =~ "PENDANTE"
      assert opts[:dedup_signature] =~ "ci_stalled"
      refute_merged()
    end

    test "absent, recent: a bounded wait, no merge", %{code_root: code_root} do
      declare!(code_root, @bound)
      Process.put(:ci, :none)

      assert {:skipped, :ci_pending} = promote(ctx(code_root))
      refute_merged()
    end

    test "absent, and no workflow in the repository: escalation `ci_impossible`, no merge", %{
      code_root: code_root
    } do
      declare!(code_root, @bound)
      Process.put(:ci, :none)
      none = fn _r, _d, _o -> {:error, :not_found} end

      assert {:skipped, {:merge_blocked_escalated, @pr}} =
               promote(ctx(code_root, list_dir_fun: none))

      assert_received {:comment, 42, body, opts}
      assert body =~ "IMPOSSIBLE"
      assert opts[:dedup_signature] =~ "ci_impossible"
      refute_merged()
    end

    test "absent past the deadline, a workflow but no run: escalation, no merge", %{
      code_root: code_root
    } do
      declare!(code_root, @bound)
      Process.put(:ci, :none)
      Process.put(:updated_at, iso_ago(2 * 3600))

      assert {:skipped, {:merge_blocked_escalated, @pr}} = promote(ctx(code_root))
      assert_received {:label, 42, "lcars-awaits-arch"}
      refute_merged()
    end
  end

  describe "CI green, another check fails at merge time: no merge, escalation (criterion 7)" do
    test "(a) the head's diff is outside the bound", %{code_root: code_root} do
      declare!(code_root, @bound)
      diffs = %{@sha => [{"README.md", 1, 0}, {"src/main.c", 3, 0}]}

      assert {:skipped, {:merge_blocked_escalated, @pr}} = promote(ctx(code_root, diffs: diffs))

      assert_received {:label, 42, "lcars-awaits-arch"}
      assert_received {:comment, 42, body, opts}
      assert body =~ "carte doc"
      assert body =~ "`src/main.c`"
      assert opts[:dedup_signature] =~ "doc_bound_outside"
      refute_merged()
    end

    test "(a') the head's diff touches the hard floor, though the bound covers it", %{
      code_root: code_root
    } do
      declare!(code_root, %{"paths" => ["**"], "max_lines" => 100})
      diffs = %{@sha => [{".gitea/workflows/ci.yml", 1, 1}]}

      assert {:skipped, {:merge_blocked_escalated, @pr}} = promote(ctx(code_root, diffs: diffs))
      assert_received {:comment, 42, body, _}
      assert body =~ "plancher dur"
      refute_merged()
    end

    test "(a'') the head's diff is over the size", %{code_root: code_root} do
      declare!(code_root, @bound)
      diffs = %{@sha => [{"docs/a.md", 30, 0}]}

      assert {:skipped, {:merge_blocked_escalated, @pr}} = promote(ctx(code_root, diffs: diffs))
      assert_received {:comment, 42, body, _}
      assert body =~ "30 lignes pour 10"
      refute_merged()
    end

    test "(b) the head moved between the check and the merge", %{code_root: code_root} do
      declare!(code_root, @bound)
      # CI reads the PR (@sha), the merge-time read sees another head.
      Process.put(:heads, [@sha, @moved])

      assert {:skipped, {:merge_blocked_escalated, @pr}} = promote(ctx(code_root))

      assert_received {:comment, 42, body, opts}
      assert body =~ "la tête a bougé"
      assert body =~ String.slice(@moved, 0, 12)
      assert opts[:dedup_signature] =~ "doc_head_moved"
      refute_merged()
    end

    test "(b') the head moved after the last read: the forge refuses the pinned merge, escalated as such",
         %{code_root: code_root} do
      declare!(code_root, @bound)
      Process.put(:merge_refusal, {:http, 409, %{"message" => "head out of date"}})

      assert {:skipped, {:merge_blocked_escalated, @pr}} = promote(ctx(code_root))

      # One request, pinned to the verified head — and no second one, no conflict pass.
      assert_received {:merge, @pr, opts}
      assert opts[:head_commit_id] == @sha
      refute_merged()

      assert_received {:comment, 42, body, comment_opts}
      assert comment_opts[:dedup_signature] =~ "doc_head_refused_by_forge"
      assert body =~ "REFUSÉ par la forge"
      assert body =~ "head out of date"
      assert body =~ String.slice(@sha, 0, 12)
      assert body =~ "pas un conflit git"
      assert_received {:label, 42, "lcars-awaits-arch"}
      refute_received {:closed, 42}
    end

    test "(c) the bound is gone at merge time — no key, and a catalogue that declares none",
         %{code_root: code_root} do
      declare!(code_root, nil)

      assert {:skipped, {:merge_blocked_escalated, @pr}} = promote(ctx(code_root))

      assert_received {:comment, 42, body, opts}
      assert body =~ "ne déclare plus de borne doc"
      assert opts[:dedup_signature] =~ "doc_bound_absent"
      refute_merged()
      refute_received {:diff_measured, _}
    end

    test "(c') a declared bound that is invalid never falls back on the catalogue's: no merge",
         %{code_root: code_root} do
      declare!(code_root, %{"paths" => [], "max_lines" => 10})
      catalogue = catalogue!(code_root, @bound)

      assert {:skipped, {:merge_blocked_escalated, @pr}} =
               promote(ctx(code_root, catalogue_root: catalogue))

      assert_received {:comment, 42, body, opts}
      assert body =~ "`doc_bound` invalide"
      assert opts[:dedup_signature] =~ "doc_bound_absent"
      refute_merged()
    end

    test "a head whose diff cannot be measured is not merged either", %{code_root: code_root} do
      declare!(code_root, @bound)

      assert {:skipped, {:merge_blocked_escalated, @pr}} =
               promote(ctx(code_root, diffs: %{}))

      assert_received {:comment, 42, body, _}
      assert body =~ "n'a pas pu être mesuré"
      refute_merged()
    end
  end

  describe "the other cards do not change (criterion 8)" do
    test ~s(brief-gate, approved by its jury: the merge rail's identity, {"do": "merge"}, no force),
         %{code_root: code_root} do
      Process.put(:card, "brief-gate")
      Process.put(:ci, :forbidden)

      assert {:ok, {:merged, @pr}} =
               ReviewLifecycle.dispatch_by_verdicts(
                 ["qualifier"],
                 %{"qualifier" => :approved},
                 %{},
                 @pr,
                 "lcars/issue-42-engineer",
                 ctx(code_root)
               )

      assert_received {:merge, @pr, opts}
      assert opts[:token] == "CHIEF-TOKEN"
      assert opts[:method] == "merge"
      refute Keyword.has_key?(opts, :force_merge)
      refute Keyword.has_key?(opts, :head_commit_id)
    end

    for card <- ["workshop-direct", "ressources"] do
      test "#{card}, no jury: merged as before, and never through the doc path's CI check", %{
        code_root: code_root
      } do
        Process.put(:card, unquote(card))
        # Reading the CI on this path raises in the double.
        Process.put(:ci, :forbidden)

        assert {:ok, {:merged, @pr}} = promote(ctx(code_root))

        assert_received {:merge, @pr, opts}
        assert opts[:token] == "CHIEF-TOKEN"
        refute Keyword.has_key?(opts, :force_merge)
        refute Keyword.has_key?(opts, :head_commit_id)
        refute_received {:ci_read, _}
        refute_received {:diff_measured, _}
      end
    end
  end

  describe "the head's diff, measured in the project's code clone" do
    @describetag :requires_git

    alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.DocMerge

    @git_env [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
    @who ["-c", "user.email=a@b", "-c", "user.name=a"]
    defp g(args), do: System.cmd("git", args, stderr_to_stdout: true, env: @git_env)

    # A forge (bare), the project's code clone under the code root, and a producer's branch pushed
    # after the clone was made: the measure has to fetch it.
    setup %{tmp_dir: tmp, code_root: code_root} do
      forge = Path.join(tmp, "demo.git")
      {_, 0} = g(["init", "-q", "--bare", "-b", "main", forge])

      seed = Path.join(tmp, "seed")
      {_, 0} = g(["init", "-q", "-b", "main", seed])
      File.write!(Path.join(seed, "README.md"), "# demo\n")
      {_, 0} = g(["-C", seed, "add", "."])
      {_, 0} = g(["-C", seed | @who] ++ ["commit", "-qm", "seed"])
      {_, 0} = g(["-C", seed, "push", "-q", forge, "main"])

      clone = Path.join(code_root, "demo")
      File.rm_rf!(clone)
      {_, 0} = g(["clone", "-q", forge, clone])

      {_, 0} = g(["-C", seed, "checkout", "-q", "-b", @head])
      File.write!(Path.join(seed, "README.md"), "# demo\n\nUsage.\n")
      File.mkdir_p!(Path.join(seed, "src"))
      File.write!(Path.join(seed, "src/a.c"), "int a;\n")
      {_, 0} = g(["-C", seed, "add", "."])
      {_, 0} = g(["-C", seed | @who] ++ ["commit", "-qm", "work"])
      {_, 0} = g(["-C", seed, "push", "-q", forge, @head])
      {sha, 0} = g(["-C", seed, "rev-parse", "HEAD"])

      {:ok, sha: String.trim(sha)}
    end

    test "the head is fetched and diffed against its merge base with the base branch", %{
      code_root: code_root,
      sha: sha
    } do
      assert {:ok, entries} =
               DocMerge.default_diff(@repo, @head, "main", sha, code_root: code_root)

      assert Enum.sort(entries) == [{"README.md", 2, 0}, {"src/a.c", 1, 0}]
    end

    test "a SHA the forge does not have is an error, never an empty diff", %{code_root: code_root} do
      assert {:error, _} =
               DocMerge.default_diff(@repo, @head, "main", String.duplicate("f", 40),
                 code_root: code_root
               )
    end

    test "no code clone, no measure", %{tmp_dir: tmp, sha: sha} do
      assert {:error, :no_local_clone} =
               DocMerge.default_diff(@repo, @head, "main", sha, code_root: Path.join(tmp, "none"))
    end
  end
end
