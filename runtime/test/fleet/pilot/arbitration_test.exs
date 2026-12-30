defmodule Fleet.Pilot.ArbitrationTest do
  @moduledoc """
  `issue_arbitrate`, the architect's word on a ticket that waits for it, and the orders that carry
  it afterwards (`Fleet.Workflow.Arbitration`, `Fleet.Pilot.BriefBuilder`).

  One forge that remembers (`DispatcherBench.LiveForge`) serves both sides: the gesture reads the
  ticket and posts through the MCP seam, the orders and the dispatcher read the same thread. The
  project's ops face is a real git workspace under the test's tmp dir: what the gesture commits
  there is what the orders read back.
  """
  # The MCP seams are global application env: serialized.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Fleet.Pilot.DispatcherBench, only: [dispatch_opts: 1]

  alias Fleet.Credentials.ForgeIdentity
  alias Fleet.Forge.Protocol
  alias Fleet.Labels
  alias Fleet.MCP.PodTools
  alias Fleet.MCP.PodTools.Delegation.Arbitrate
  alias Fleet.Pilot.BriefBuilder
  alias Fleet.Pilot.DispatcherBench.LiveForge
  alias Fleet.Pilot.StepDispatcher
  alias Fleet.TestEnv

  @moduletag :tmp_dir

  @repo "lordzurp/lcars-test"
  @ref "arbitrations/issue-42.md"
  @awaits_arch Labels.awaits_arch()
  @sha "abcdef0123456789abcdef0123456789abcdef01"

  @text "Critère 3 amendé : la constante vaut 1024, pas 512 — `lib/x.ex:12` fait foi.\n"
  @second "Sur le critère 5 : le report suffit, aucun nouveau compteur n'est attendu."

  # The wait a PR juror's escalation leaves on its ticket (`StepRunCompleter.escalate_juror/3`).
  @juror_wait "**Architecte** (auteur du brief) — le juge **qualifier** a ESCALADÉ sa revue.\n\n" <>
                Protocol.await_origin_marker("pr-juror") <>
                "\n" <> Protocol.await_marker("qualifier", "escalate_user")

  setup %{tmp_dir: tmp} do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_forge_client, LiveForge)

    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _pod_id ->
      {:ok, %{role: "architect", repo: @repo}}
    end)

    TestEnv.put_env_restoring(
      :lcars_fleet,
      :credentials_role_tokens_dir,
      Path.join(tmp, "tokens")
    )

    TestEnv.put_role_token!("architect", "ARCH_TOKEN\n")
    # The escalation of a red PR is posted in the gatekeeper's name: without it, label only.
    TestEnv.put_role_token!("gatekeeper", "GK_TOKEN\n")

    ops_root = Path.join(tmp, "ops")
    face = Path.join(ops_root, "lcars-test")
    init_face!(face)
    # `pr_rework` archives its instruction in the same face (`ordered_rework!/0`).
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_ops_root, ops_root)

    LiveForge.seed(42, [@awaits_arch], [@juror_wait])
    {:ok, ops_root: ops_root, face: face}
  end

  # ---- helpers --------------------------------------------------------------------------------

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    out
  end

  defp init_face!(face) do
    File.mkdir_p!(face)
    git!(face, ["init", "-q"])
    File.write!(Path.join(face, "README.md"), "ops\n")
    git!(face, ["add", "README.md"])
    git!(face, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "init"])
  end

  defp commits(face), do: git!(face, ["rev-list", "--count", "HEAD"])

  # The gesture, as the architect's call reaches it, on the test's ops face.
  defp arbitrate(text, %{ops_root: ops_root}, args \\ %{}) do
    {result, _log} =
      with_log(fn ->
        Arbitrate.arbitrate(
          Map.merge(%{"number" => 42, "text" => text}, args),
          %{pod_id: "pod-arch"},
          ops_root: ops_root
        )
      end)

    result
  end

  defp arbitrated!(text, ctx) do
    assert {:ok, %{"archived" => archived} = result} = arbitrate(text, ctx)
    [_ref, sha] = String.split(archived, " @ ")
    Map.put(result, "sha", sha)
  end

  defp profile(role, kind),
    do: %Fleet.CapProfile{
      kind: "CapabilityProfile",
      metadata: %{"name" => role},
      spec: %{"brief_kind" => kind}
    }

  defp access, do: %BriefBuilder.Access{forge: LiveForge, repo: @repo, forge_opts: []}

  defp juror_build(ops_root, opts \\ []) do
    BriefBuilder.build_brief(
      profile("qualifier", "judge"),
      "qualifier",
      access(),
      42,
      %{},
      {"g", "review"},
      %{},
      Keyword.merge([judge_kind: :juror, pr_producer: "engineer", ops_root: ops_root], opts)
    )
  end

  defp juror_order(ops_root, opts \\ []) do
    assert {:ok, brief, "judge", _mount} = juror_build(ops_root, opts)
    brief
  end

  defp step_judge_order(ops_root) do
    assert {:ok, brief, "judge", _mount} =
             BriefBuilder.build_brief(
               profile("qualifier", "judge"),
               "qualifier",
               access(),
               42,
               %{},
               {"g", "check"},
               %{},
               ops_root: ops_root
             )

    brief
  end

  defp producer_build(ops_root) do
    BriefBuilder.build_brief(
      profile("engineer", "worker"),
      "engineer",
      access(),
      42,
      %{"number" => 42, "body" => "Fais X."},
      {"g", "build"},
      %{},
      ops_root: ops_root
    )
  end

  defp producer_order(ops_root) do
    assert {:ok, brief, "worker", _mount} = producer_build(ops_root)
    brief
  end

  defp rework(ops_root, opts \\ [issue: 42]) do
    BriefBuilder.rework_order(
      "engineer",
      LiveForge,
      @repo,
      6,
      [],
      {"g", "build"},
      opts ++ [ticket: 42, ops_root: ops_root]
    )
  end

  defp rework_order(ops_root, opts \\ [issue: 42]) do
    assert {:ok, brief} = rework(ops_root, opts)
    brief
  end

  defp brief_judge_order(ops_root) do
    assert {:ok, brief, "judge", _mount} =
             BriefBuilder.build_brief(
               profile("scoper", "judge"),
               "scoper",
               access(),
               42,
               %{"body" => "le brief à juger"},
               {"brief-gate", "brief-review"},
               %{"judge_target" => "brief"},
               ops_root: ops_root
             )

    brief
  end

  @section "## Arbitrage de l'architecte — il fait foi sur ce qu'il tranche"

  # ---- critère 1 — archivage --------------------------------------------------------------------

  describe "critère 1 — the gesture archives the text in ops and shows it on the ticket" do
    test "word for word at the ticket's path; author the architect, committer the system", ctx do
      %{"sha" => sha} = result = arbitrated!(@text, ctx)

      assert result["archived"] == "#{@ref} @ #{sha}"
      assert git!(ctx.face, ["show", "#{sha}:#{@ref}"]) == @text

      {:ok, login} = Fleet.CapProfile.forge_login(Fleet.Catalogue.role_key(@repo, "architect"))
      %{name: system, email: system_email} = ForgeIdentity.system_identity()
      refute login == system

      assert git!(ctx.face, ["log", "-1", "--format=%an|%ae|%cn|%ce", sha]) ==
               "#{login}|#{ForgeIdentity.forge_email(login)}|#{system}|#{system_email}\n"
    end

    test "a comment on the ticket, in the architect's name, carries the text and `<ref> @ <commit>`",
         ctx do
      %{"sha" => sha} = result = arbitrated!(@text, ctx)

      assert result["commented"] == true
      assert_received {:live_posted, 42, body, opts}
      assert opts[:token] == "ARCH_TOKEN"
      assert body =~ String.trim(@text)
      assert body =~ "`#{@ref} @ #{sha}`"
      assert Protocol.arbitration_shas([body], 42) == [sha]
    end

    test "the same text twice is archived once and shown once", ctx do
      %{"sha" => sha} = arbitrated!(@text, ctx)
      flush()
      before = commits(ctx.face)

      assert {:ok, again} = arbitrate(@text, ctx)
      assert again["archived"] == "#{@ref} @ #{sha}"
      assert again["already_archived"] == true
      assert again["commented"] == false
      assert commits(ctx.face) == before
      refute_received {:live_posted, _, _, _}
    end
  end

  # ---- critère 2 — livraison depuis ops ---------------------------------------------------------

  describe "critère 2 — every worker dispatched afterwards receives it, read from ops" do
    test "each PR judge at this head or a later one, a step judge, the producer at build and at rework, the outsider of an exception pass",
         ctx do
      arbitrated!(@text, ctx)

      orders = [
        juror_order(ctx.ops_root, ci_fact: %{state: :success, sha: @sha, contexts: ["test"]}),
        juror_order(ctx.ops_root, ci_fact: %{state: :success, sha: String.reverse(@sha)}),
        step_judge_order(ctx.ops_root),
        producer_order(ctx.ops_root),
        rework_order(ctx.ops_root),
        rework_order(ctx.ops_root, conflict: :producer, base_branch: "main", issue: 42),
        rework_order(ctx.ops_root, conflict: :exception, base_branch: "main")
      ]

      for order <- orders do
        flat = String.replace(order, ~r/\s+/, " ")

        assert order =~ @section
        assert flat =~ "escaladé à l'architecte de ton projet, et il a tranché"
        assert flat =~ "Sur ce qu'il tranche, il fait foi"
        assert order =~ String.trim(@text)
      end
    end

    test "a comment edited on the forge after archiving changes nothing: the order reads ops",
         ctx do
      arbitrated!(@text, ctx)

      edited =
        Enum.map(LiveForge.comments(42), fn c ->
          Map.update!(c, "body", &String.replace(&1, "1024, pas 512", "512, pas 1024"))
        end)

      LiveForge.seed(42, LiveForge.labels(42), edited)
      assert Enum.any?(LiveForge.comments(42), &(&1["body"] =~ "512, pas 1024"))

      for order <- [juror_order(ctx.ops_root), producer_order(ctx.ops_root)] do
        assert order =~ "la constante vaut 1024, pas 512"
        refute order =~ "512, pas 1024"
      end
    end

    test "the brief judge's order carries none", ctx do
      arbitrated!(@text, ctx)

      order = brief_judge_order(ctx.ops_root)
      refute order =~ "Arbitrage de l'architecte"
      refute order =~ "1024, pas 512"
    end

    test "no arbitration on the ticket: no section", ctx do
      refute juror_order(ctx.ops_root) =~ "Arbitrage de l'architecte"
      refute producer_order(ctx.ops_root) =~ "Arbitrage de l'architecte"
      refute rework_order(ctx.ops_root) =~ "Arbitrage de l'architecte"
    end
  end

  # ---- critère 3 — ordre ------------------------------------------------------------------------

  describe "critère 3 — several arbitrations all reach the order, oldest first" do
    test "two arbitrations, in the order they were given", ctx do
      %{"sha" => first} = arbitrated!(@text, ctx)
      %{"sha" => second} = arbitrated!(@second, ctx)
      refute first == second

      for order <- [juror_order(ctx.ops_root), producer_order(ctx.ops_root)] do
        [_, after_first] = String.split(order, "### Arbitrage 1 sur 2", parts: 2)
        [one, two] = String.split(after_first, "### Arbitrage 2 sur 2", parts: 2)

        assert one =~ String.slice(first, 0, 12)
        assert one =~ "la constante vaut 1024"
        assert two =~ String.slice(second, 0, 12)
        assert two =~ "le report suffit"
        assert order =~ "le plus récent l'emporte"
      end
    end
  end

  # ---- critère 4 — refus ------------------------------------------------------------------------

  describe "critère 4 — refused, nothing written" do
    defp assert_nothing_written(ctx, before) do
      assert commits(ctx.face) == before
      refute File.exists?(Path.join(ctx.face, @ref))
      refute_received {:live_posted, _, _, _}
    end

    defp supersedes_hint?(hint), do: hint =~ "`issue_create`" and hint =~ "supersedes"

    test "another role than the architect", ctx do
      TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
        {:ok, %{role: "engineer", repo: @repo}}
      end)

      before = commits(ctx.face)
      assert {:error, :forbidden_not_architect} = arbitrate(@text, ctx)

      assert {:error, :forbidden_not_architect, _} =
               PodTools.handle_tool_call(
                 "issue_arbitrate",
                 %{"number" => 42, "text" => @text},
                 %{pod_id: "pod-eng"}
               )

      assert_nothing_written(ctx, before)
    end

    test "a ticket of another project", ctx do
      before = commits(ctx.face)

      assert {:error, {:not_your_project, "someone/else"}} =
               arbitrate(@text, ctx, %{"repo" => "someone/else"})

      assert_nothing_written(ctx, before)
    end

    test "a ticket that does not wait for the architect — the refusal points at `supersedes`",
         ctx do
      LiveForge.seed(42, [], [@juror_wait])
      before = commits(ctx.face)

      assert {:error, {:ticket_not_awaiting_arch, 42, hint}} = arbitrate(@text, ctx)
      assert supersedes_hint?(hint)
      assert_nothing_written(ctx, before)
    end

    for {name, wait} <- [
          {"an escalation of the brief judge",
           Protocol.await_origin_marker("brief-judge") <>
             "\n" <> Protocol.await_marker("scoper", "escalate_user")},
          {"a brief sent back by its judge", Protocol.await_marker("scoper", "brief_redirect")},
          {"a brief sent back beyond its cap", Protocol.await_marker("scoper", "redirect")}
        ] do
      test "a wait raised by the brief's judge: #{name} — the refusal points at `supersedes`",
           ctx do
        LiveForge.seed(42, [@awaits_arch], [unquote(wait)])
        before = commits(ctx.face)

        assert {:error, {:brief_judge_escalation, 42, hint}} = arbitrate(@text, ctx)
        assert supersedes_hint?(hint)
        assert_nothing_written(ctx, before)
      end
    end

    test "a wait whose origin is not established is refused in doubt", ctx do
      # A brief judge's escalation posted before waits carried their origin reads exactly so.
      LiveForge.seed(42, [@awaits_arch], [Protocol.await_marker("scoper", "escalate_user")])
      before = commits(ctx.face)

      assert {:error, {:wait_origin_unknown, 42, hint}} = arbitrate(@text, ctx)
      assert supersedes_hint?(hint)
      assert_nothing_written(ctx, before)
    end

    test "an empty text, or one carrying a protocol marker", ctx do
      before = commits(ctx.face)

      assert {:error, :text_required} = arbitrate(" \n ", ctx)

      assert {:error, {:protocol_marker_in_text, "[arbitration:issue-42:" <> _}} =
               arbitrate("vu " <> Protocol.arbitration_marker(42, @sha), ctx)

      assert_nothing_written(ctx, before)
    end
  end

  # ---- critère 5 — pas d'ordre sans l'arbitrage -------------------------------------------------

  describe "critère 5 — an arbitration that cannot be read holds the order back" do
    test "ops does not answer, the thread shows an arbitration: no order, the reason logged",
         ctx do
      arbitrated!(@text, ctx)
      absent = Path.join(ctx.tmp_dir, "no-ops")

      log =
        capture_log(fn ->
          for built <- [
                juror_build(absent),
                producer_build(absent),
                rework(absent),
                rework(absent, conflict: :exception, base_branch: "main")
              ] do
            assert {:error, {:criterion_unavailable, {:arbitration, _reason}}} = built
          end
        end)

      assert log =~ "arbitration UNREADABLE"
      assert log =~ "the next pass retries"
    end

    test "ops does not answer and the thread does not either: no order", ctx do
      absent = Path.join(ctx.tmp_dir, "no-ops")
      down = %BriefBuilder.Access{access() | forge: __MODULE__.DownForge}

      capture_log(fn ->
        assert {:error, {:criterion_unavailable, {:arbitration, {:arbitration_unknowable, _}}}} =
                 BriefBuilder.build_brief(
                   profile("engineer", "worker"),
                   "engineer",
                   down,
                   42,
                   %{"number" => 42, "body" => "Fais X."},
                   {"g", "build"},
                   %{},
                   ops_root: absent
                 )
      end)
    end

    test "INVERSE TWIN — ops absent and a thread with no arbitration: the order is built", ctx do
      absent = Path.join(ctx.tmp_dir, "no-ops")
      refute producer_order(absent) =~ "Arbitrage de l'architecte"
      refute juror_order(absent) =~ "Arbitrage de l'architecte"
    end

    test "the dispatcher does not start the producer at that pass, and the next pass does", ctx do
      seed_red_pr!()
      assert {:skipped, {:merge_blocked_escalated, 6}} = pass(red_card(ctx.ops_root))
      flush()

      arbitrated!(@text, ctx)
      ordered_rework!()
      submit_result()
      flush()

      # The ops face is gone for this pass: the ticket shows an arbitration nobody can read.
      hidden = ctx.face <> ".away"
      File.rename!(ctx.face, hidden)

      log =
        capture_log(fn ->
          assert {:skipped, :criterion_unavailable} = pass(red_card(ctx.ops_root))
        end)

      assert spawned() == []
      # The order's own instruction lives in the same face and is read first (`ArchRework`): it
      # holds the order back before the arbitration is reached, with the same conduct.
      assert log =~ "UNREADABLE"
      assert log =~ "the next pass retries"

      # It is back: the next pass starts the rework, its order carrying the arbitration.
      File.rename!(hidden, ctx.face)

      assert {:ok, {:spawned, _, "engineer"}} = pass(red_card(ctx.ops_root))
      assert [{_issue, opts}] = spawned()
      assert opts[:brief] =~ @section
      assert opts[:brief] =~ String.trim(@text)
      assert opts[:brief] =~ "Reprise commandée par l'architecte"
    end
  end

  # ---- critère 7 — l'architecte a l'outil -------------------------------------------------------

  describe "critère 7 — the declaration" do
    test "a mutation of the MCP surface, granted to the architect's profile and to no other" do
      assert PodTools.tool_effect("issue_arbitrate") == :mutation

      granted =
        for path <- Path.wildcard(Path.join(File.cwd!(), "priv/**/cap-profiles/*.yaml")),
            File.read!(path) =~ ~r/^\s*-\s*mcp__fleet__issue_arbitrate\b/m,
            do: Path.basename(path)

      assert granted == ["architect.yaml"]
    end

    test "the architect's instructions say which gesture holds in which case" do
      for path <- [
            "priv/catalogue-system/sp_builder/sp_blocks/role/architect.md",
            "priv/catalogue-system/sp_builder/sp_drafts/agent-architect-base.md"
          ] do
        text = File.read!(Path.join(File.cwd!(), path)) |> String.replace(~r/\s+/, " ")

        assert text =~ "Soit tu **arbitres** : `issue_arbitrate`", path

        assert text =~ "**Sauf sur une escalade du juge de brief** : là, le geste est refusé",
               path

        assert text =~ "`issue_comment` reste un **mot aux humains**", path
        assert text =~ "il n'atteint aucun worker", path
        assert text =~ "Corriger un brief passe toujours par là, jamais par un arbitrage", path
      end
    end
  end

  # ---- the wait's origin ------------------------------------------------------------------------

  describe "the origin of a wait, read on its last escalation comment" do
    test "the escalations an arbitration answers" do
      for body <- [
            @juror_wait,
            Protocol.await_origin_marker("step-judge") <>
              "\n" <> Protocol.await_marker("qualifier", "escalate_user"),
            Protocol.await_marker("engineer", "blocked_dep"),
            Protocol.await_marker("engineer", "terminal_error"),
            Protocol.rework_exhausted_marker(6),
            Protocol.merge_blocked_marker(6, "conflict", nil)
          ] do
        assert Protocol.wait_origin(["un mot", body, "une réponse"]) == :arbitrable, body
      end
    end

    test "the last escalation decides: a brief judge's wait after an older juror's" do
      brief_wait =
        Protocol.await_origin_marker("brief-judge") <>
          "\n" <> Protocol.await_marker("scoper", "halt_wait_input")

      assert Protocol.wait_origin([@juror_wait, brief_wait]) == :brief_judge
      assert Protocol.wait_origin([brief_wait, @juror_wait]) == :arbitrable
    end

    test "no escalation comment, or a brake keyed on a role: unknown" do
      assert Protocol.wait_origin([]) == :unknown
      assert Protocol.wait_origin(["rien"]) == :unknown

      assert Protocol.wait_origin([Protocol.result_timeout_brake_marker(42, "scoper")]) ==
               :unknown
    end
  end

  # ---- the red PR the dispatcher serves (`ArchReworkTest`'s bench) -------------------------------

  defmodule DownForge do
    @moduledoc false
    def list_comments(_repo, _n, _opts), do: {:error, :forge_down}
  end

  defp seed_red_pr! do
    LiveForge.seed_pull(6, %{
      "number" => 6,
      "state" => "open",
      "merged" => false,
      "draft" => false,
      "mergeable" => true,
      "head" => %{"ref" => "lcars/issue-42-engineer", "sha" => @sha},
      "base" => %{"ref" => "main"},
      "requested_reviewers" => [%{"login" => "Qualifier"}],
      "updated_at" => DateTime.utc_now() |> DateTime.to_iso8601()
    })

    LiveForge.seed(6, [], [
      "**CI** — relance.\n\n[ci-rerun:pr-6:abcdef01]",
      "**CI** — rouge.\n\n[ci-red:pr-6:abcdef01]"
    ])

    LiveForge.seed(42, [])
  end

  defp red_card(ops_root),
    do:
      dispatch_opts(
        forge_client: LiveForge,
        ops_root: ops_root,
        workflow_map_loader: fn _name ->
          %{
            "steps" => %{"build" => %{"role" => "engineer", "needs" => []}},
            "max_rework_rounds" => 2,
            "ci" => "required"
          }
        end,
        runs_for_sha_fun: fn _repo, _sha, _f, _o ->
          {:ok, [%{"id" => 2093, "event" => "pull_request", "conclusion" => "failure"}]}
        end,
        run_jobs_fun: fn _repo, _run, _o ->
          {:ok, [%{"id" => 7001, "name" => "test", "conclusion" => "failure"}]}
        end,
        job_logs_fun: fn _repo, 7001, _o -> {:ok, "1 test, 1 failure\n"} end,
        rerun_fun: fn _repo, _id, _scope, _o -> {:ok, :rerun} end,
        forge_opts: [_test_route: {:ok, {"g", "build"}}, _test_ci: :failure]
      )

  defp pass(opts) do
    awaits = if @awaits_arch in LiveForge.labels(42), do: MapSet.new([42]), else: MapSet.new()

    StepDispatcher.dispatch_review(
      LiveForge.listed(6),
      Keyword.put(opts, :awaits_arch_ids, awaits)
    )
  end

  defp ordered_rework! do
    assert {:ok, _, _} =
             PodTools.handle_tool_call(
               "pr_rework",
               %{"pr" => 6, "instruction" => "Intègre `main`, puis tiens l'arbitrage."},
               %{pod_id: "pod-arch"}
             )
  end

  # What the architect's `submit_result` does on the forge: its drain lifts the ticket's wait.
  defp submit_result do
    LiveForge.seed(
      42,
      LiveForge.labels(42) -- [@awaits_arch, Labels.awaits_arch_redirect()],
      LiveForge.comments(42)
    )
  end

  defp spawned do
    Stream.repeatedly(fn ->
      receive do
        {:spawned, issue, opts} -> {issue, opts}
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(& &1)
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end
end
