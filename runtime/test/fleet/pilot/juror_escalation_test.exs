defmodule Fleet.Pilot.JurorEscalationTest do
  @moduledoc """
  A PR juror's escalation (`escalate_user`, `halt_wait_input`, `abandon`), played from the juror's
  completion to what follows it: the real consumer and completer write to a recording forge, the
  PR is then dispatched again on the forge state those writes left (its verdicts, its issue's
  labels), and the architect reads its inbox (`escalation_list`) over the comments posted.

  The jury is `qualifier` + `reviewer`; `qualifier` escalates. The reviewer's verdict, already on
  the PR, is the other juror's.
  """
  # Serial: the architect's inbox reads the MCP forge and pod resolver from the global env.
  use ExUnit.Case, async: false

  import Fleet.Pilot.DispatcherBench, only: [dispatch_opts: 1, pr: 1]

  alias Fleet.Forge.PayloadFixture
  alias Fleet.MCP.PodTools
  alias Fleet.Pilot.DispatcherBench.StubSpawner
  alias Fleet.Pilot.StepDispatcher
  alias Fleet.Pilot.StepRunCompleter
  alias Fleet.Pilot.StepRunConsumer
  alias Fleet.Pilot.StepRunConsumer.Verdict
  alias Fleet.Pilot.StubTaskQueue
  alias Fleet.TestEnv

  @repo "lordzurp/lcars-test"
  @escalations ~w(escalate_user halt_wait_input abandon)
  @reason "les annexes ne sont pas montées dans le pod du juge : critères 1 et 2 invérifiables"

  # The juror's forge: one open fleet PR (#6) for issue 42, every write recorded in the mailbox.
  defmodule JurorForge do
    def list_open_pulls(_repo, _opts),
      do: {:ok, [PayloadFixture.pull(number: 6, head_ref: "lcars/issue-42-engineer")]}

    def get_pr_for_branch(_repo, "lcars/issue-42-engineer", "main", _opts), do: {:ok, 6}

    def post_review(_repo, pr, event, body, _opts) do
      send(self(), {:review, pr, event, body})
      :ok
    end

    def post_comment(_repo, n, body, _opts) do
      send(self(), {:comment, n, body})
      {:ok, :posted}
    end

    def add_label(_repo, n, label, _opts) do
      send(self(), {:label, n, label})
      {:ok, :added}
    end

    def remove_label(_repo, n, label, _opts) do
      send(self(), {:unlabel, n, label})
      {:ok, :removed}
    end

    def post_route(_repo, n, map, step, _opts) do
      send(self(), {:routed, n, map, step})
      {:ok, :posted}
    end

    def stop_stopwatch(_repo, _n, _opts), do: :ok
    def count_comments_marked(_repo, _n, _prefix, _opts), do: {:ok, 0}
  end

  # The architect's inbox over the thread the juror's completion left on issue 42.
  defmodule ArchInbox do
    @behaviour Fleet.MCP.PodTools.Delegation.EscalationForge

    @impl true
    def list_open_issues(_repo, _opts) do
      {:ok,
       [
         PayloadFixture.issue(
           number: 42,
           title: "décodeur morse",
           label_names: Process.get(:issue_labels, [])
         )
       ]}
    end

    @impl true
    def list_comments(_repo, 42, _opts),
      do: {:ok, Enum.map(Process.get(:thread, []), &%{"body" => &1})}

    def list_comments(_repo, _n, _opts), do: {:ok, []}

    # Reads the marker, as the real client does.
    @impl true
    def escalation_verdict(repo, n, opts) do
      {:ok, comments} = list_comments(repo, n, opts)

      {:ok,
       comments
       |> Enum.reverse()
       |> Enum.find_value(fn %{"body" => b} ->
         if Fleet.Forge.Protocol.escalation_marker?(b), do: b
       end)}
    end

    @impl true
    def post_comment(_repo, _n, _body, _opts), do: {:ok, :posted}
  end

  defp consumer do
    %StepRunConsumer{
      repo: @repo,
      remote: "origin",
      forge_opts: [],
      role_emails: fn role -> ["#{role}@lcars.local"] end,
      step_run_completer: StepRunCompleter,
      forge_client: JurorForge,
      deliverable_mode_fun: fn
        "engineer", _root -> {:ok, "git_native"}
        _, _root -> {:ok, "payload"}
      end,
      task_queue: StubTaskQueue,
      spawner: StubSpawner
    }
  end

  defp juror_done(decision) do
    %{
      "pod_id" => "pod-qualifier",
      "issue_id" => "issue-42",
      "role" => "qualifier",
      "workspace" => "/pods/pod-qualifier/workspace",
      "base_sha" => "cafe1234",
      "base_branch" => "main",
      "result" => %{"decision" => decision, "reason" => @reason}
    }
  end

  # Everything the completion wrote, out of the mailbox, as the forge would hold it.
  defp forge_after do
    msgs = drain([])

    %{
      reviews: for({:review, 6, event, body} <- msgs, do: {event, body}),
      comments: for({:comment, 42, body} <- msgs, do: body),
      labels: for({:label, 42, label} <- msgs, do: label),
      unlabels: for({:unlabel, n, label} <- msgs, do: {n, label}),
      routes: for({:routed, _, _, _} = r <- msgs, do: r),
      mandates: for({:enqueued, _pod, %{metadata: %{"number" => 42}} = a} <- msgs, do: a)
    }
  end

  defp drain(acc) do
    receive do
      msg -> drain([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The qualifier's verdict on the PR's head is its review, when it posted one.
  defp verdicts(%{reviews: reviews}, other) do
    case reviews do
      [] -> other
      [{:approve, _} | _] -> Map.put(other, "qualifier", :approved)
      [{:request_changes, _} | _] -> Map.put(other, "qualifier", :changes_requested)
    end
  end

  defp awaits_ids(%{labels: labels}),
    do: if("lcars-awaits-arch" in labels, do: MapSet.new([42]), else: MapSet.new())

  # The PR's next dispatch: the poller hands it its issue's awaits-arch (or none, once lifted).
  defp dispatch_pr(verdicts, awaits_ids) do
    opts =
      dispatch_opts(
        awaits_arch_ids: awaits_ids,
        reviewer_roles: ["qualifier", "reviewer"],
        forge_opts: [
          _test_verdicts: verdicts,
          _test_reviewers: ["qualifier", "reviewer"],
          _test_route: {:ok, {"poc", "review"}},
          _test_issue_body: "implémente le décodeur morse"
        ]
      )

    StepDispatcher.dispatch_review(
      pr(%{"requested_reviewers" => [%{"login" => "Qualifier"}]}),
      opts
    )
  end

  describe "critère 1 — the escalation goes to the architect, no rework order" do
    for decision <- ~w(escalate_user halt_wait_input abandon) do
      test "#{decision}: awaits-arch, the juror's reason on the issue, no review, no rework" do
        decision = unquote(decision)

        assert {:ok, :awaiting_arch} =
                 StepRunConsumer.maybe_complete(juror_done(decision), consumer())

        forge = forge_after()

        assert "lcars-awaits-arch" in forge.labels
        assert [body] = Enum.filter(forge.comments, &(&1 =~ ":await:"))
        assert body =~ "[step_run:qualifier:await:#{decision}]"
        assert body =~ @reason

        # Nothing sends the producer back: no changes requested on the PR, no route written.
        assert forge.reviews == []
        assert forge.routes == []
        # The juror's lock on the PR goes; the issue is no longer in flight either.
        assert {6, "lcars-in-flight"} in forge.unlabels
        assert {42, "lcars-in-flight"} in forge.unlabels

        # And the PR's next pass sends no rework order: it waits for the architect.
        assert {:skipped, :awaits_arch} =
                 dispatch_pr(
                   verdicts(forge, %{"reviewer" => :changes_requested}),
                   awaits_ids(forge)
                 )

        refute_received {:spawned, _, _}
        refute_received {:enqueued, _, _}
      end
    end
  end

  # #199 — the architect answers a juror through `issue_arbitrate`: the comment says so, and says
  # who raised the wait, which the gesture reads before it archives anything.
  describe "the escalation names the arbitration, and says a PR juror raised it" do
    for decision <- ~w(escalate_user halt_wait_input abandon) do
      test "#{decision}: `issue_arbitrate`, and `issue_comment` reaches no worker" do
        assert {:ok, :awaiting_arch} =
                 StepRunConsumer.maybe_complete(juror_done(unquote(decision)), consumer())

        assert [body] = Enum.filter(forge_after().comments, &(&1 =~ ":await:"))
        flat = String.replace(body, ~r/\s+/, " ")

        assert flat =~ "dis ta décision par `issue_arbitrate`"
        assert flat =~ "chaque juge de la PR comme le producteur la reçoivent dans leur ordre"
        assert flat =~ "un `issue_comment` est un mot aux humains et n'atteint aucun worker"
        refute flat =~ "réponds sur le fil (`issue_comment`)"
        assert body =~ "[await-origin:pr-juror]"
        assert Fleet.Forge.Protocol.wait_origin([body]) == :arbitrable
      end
    end
  end

  describe "critère 2 — no merge while the escalation waits, even if the other juror approves" do
    for decision <- ~w(escalate_user halt_wait_input abandon) do
      test "#{decision} + the reviewer's approval: the PR is not merged" do
        decision = unquote(decision)

        assert {:ok, :awaiting_arch} =
                 StepRunConsumer.maybe_complete(juror_done(decision), consumer())

        forge = forge_after()
        refute Enum.any?(forge.reviews, &match?({:approve, _}, &1))

        result = dispatch_pr(verdicts(forge, %{"reviewer" => :approved}), awaits_ids(forge))

        assert result == {:skipped, :awaits_arch}
        refute_received {:merged, _}
      end
    end
  end

  describe "critère 3 — a shared jury: the escalation wins over the other juror's redirect" do
    for decision <- ~w(escalate_user halt_wait_input abandon) do
      test "#{decision} + the reviewer's redirect: escalated, no rework" do
        decision = unquote(decision)

        assert {:ok, :awaiting_arch} =
                 StepRunConsumer.maybe_complete(juror_done(decision), consumer())

        forge = forge_after()
        assert "lcars-awaits-arch" in forge.labels

        assert {:skipped, :awaits_arch} =
                 dispatch_pr(
                   verdicts(forge, %{"reviewer" => :changes_requested}),
                   awaits_ids(forge)
                 )

        refute_received {:spawned, _, _}
      end
    end
  end

  describe "resumption — the wait lifted, the escalating juror judges again (README of the pilot)" do
    test "the reviewer's redirect on the PR: the qualifier is re-convoked, no rework, no merge" do
      assert {:ok, :awaiting_arch} =
               StepRunConsumer.maybe_complete(juror_done("halt_wait_input"), consumer())

      forge = forge_after()

      # The architect's submit_result drained awaits-arch: the poller hands no wait any more. The
      # one pod this pass dispatches is the escalating juror, not the producer's rework.
      assert {:ok, {:spawned, _pod, "qualifier"}} =
               dispatch_pr(verdicts(forge, %{"reviewer" => :changes_requested}), MapSet.new())

      refute_received {:merged, _}
    end

    test "the reviewer's approval on the PR: the qualifier is re-convoked, no merge" do
      assert {:ok, :awaiting_arch} =
               StepRunConsumer.maybe_complete(juror_done("escalate_user"), consumer())

      forge = forge_after()

      assert {:ok, {:spawned, _pod, "qualifier"}} =
               dispatch_pr(verdicts(forge, %{"reviewer" => :approved}), MapSet.new())

      refute_received {:merged, _}
    end
  end

  describe "critère 4 — the other decisions are unchanged" do
    test "redirect: changes requested on the PR, no wait for the architect" do
      assert {:ok, :reviewed} = StepRunConsumer.maybe_complete(juror_done("redirect"), consumer())

      forge = forge_after()
      assert [{:request_changes, body}] = forge.reviews
      assert body =~ @reason
      refute "lcars-awaits-arch" in forge.labels
      refute Enum.any?(forge.comments, &(&1 =~ ":await:"))
    end

    test "continue: approved on the PR, no wait for the architect" do
      assert {:ok, :reviewed} = StepRunConsumer.maybe_complete(juror_done("continue"), consumer())

      forge = forge_after()
      assert [{:approve, _}] = forge.reviews
      refute "lcars-awaits-arch" in forge.labels
    end

    test "halt_invalid: still frozen as an unreadable verdict, not as an escalation" do
      payload = put_in(juror_done("continue"), ["result", "decision"], "garbage_unparseable")

      assert {:ok, :awaiting_arch} = StepRunConsumer.maybe_complete(payload, consumer())

      forge = forge_after()
      assert forge.reviews == []
      assert [body] = Enum.filter(forge.comments, &(&1 =~ ":await:"))
      assert body =~ "[step_run:qualifier:await:halt_invalid]"
      assert body =~ "illisible"
    end
  end

  describe "critère 5 — what the fleet hands the architect for this ticket" do
    setup do
      TestEnv.put_env_restoring(:lcars_fleet, :mcp_forge_client, ArchInbox)

      TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
        {:ok, %{role: "architect", repo: @repo}}
      end)

      :ok
    end

    for decision <- ~w(escalate_user halt_wait_input abandon) do
      test "#{decision}: escalation_list names the juror, its decision and its verdict" do
        decision = unquote(decision)

        assert {:ok, :awaiting_arch} =
                 StepRunConsumer.maybe_complete(juror_done(decision), consumer())

        forge = forge_after()

        # The mandate the architect pulls sends it to its inbox for this ticket.
        assert [mandate | _] = forge.mandates
        assert mandate.brief =~ "escalation_list"

        Process.put(:thread, forge.comments)
        Process.put(:issue_labels, forge.labels)

        assert {:ok, %{content: [%{"text" => txt}]}, _} =
                 PodTools.handle_tool_call("escalation_list", %{}, %{
                   pod_id: "pod-arch-#{decision}"
                 })

        assert {:ok, %{"escalations" => [%{"number" => 42, "verdict" => verdict}]}} =
                 Jason.decode(txt)

        assert verdict =~ "**qualifier**"
        assert verdict =~ "`#{decision}`"
        assert verdict =~ "PR #6"
        assert verdict =~ @reason
        assert verdict =~ "[step_run:qualifier:await:#{decision}]"
      end
    end

    @tag :tmp_dir
    test "with the ops face present, the verdict is archived and the escalation cites it", %{
      tmp_dir: tmp
    } do
      work_dir = Path.join(tmp, "lcars-test")
      File.mkdir_p!(work_dir)
      {_, 0} = System.cmd("git", ["init", "-q"], cd: work_dir)

      step_run = %{
        repo: @repo,
        issue_number: 42,
        role: "qualifier",
        pr_role: :judge,
        intent: :reviewed,
        producer_branch: "lcars/issue-42-engineer",
        base_branch: "main",
        next_assignee: nil,
        escalated_verdict: %{
          decision: "halt_wait_input",
          body: Verdict.escalation_body("qualifier", "halt_wait_input", %{"reason" => @reason})
        }
      }

      assert {:ok, :awaiting_arch} =
               StepRunCompleter.complete_pr(step_run,
                 forge_client: JurorForge,
                 forge_opts: [],
                 ops_root: tmp
               )

      ref = Fleet.Layout.verdict_ref(42, "qualifier")
      assert File.read!(Path.join(work_dir, ref)) =~ @reason

      {sha, 0} = System.cmd("git", ["-C", work_dir, "log", "--format=%H", "-1", "--", ref])
      sha = String.trim(sha)
      refute sha == "", "the verdict must be COMMITTED at #{ref}"

      # The juror wrote it: its account authors the archive, the system commits it.
      {ids, 0} =
        System.cmd("git", ["-C", work_dir, "show", "-s", "--format=%an <%ae>|%cn <%ce>", sha])

      {:ok, login} = Fleet.CapProfile.forge_login(Fleet.Catalogue.role_key(@repo, "qualifier"))
      sys = Fleet.Credentials.ForgeIdentity.system_identity()
      assert String.trim(ids) == "#{login} <#{login}@lcars.local>|#{sys.name} <#{sys.email}>"

      forge = forge_after()
      assert [body] = Enum.filter(forge.comments, &(&1 =~ ":await:"))
      assert body =~ Fleet.Layout.pointer_line("Verdict", ref, sha, @repo)
      assert forge.reviews == []
    end
  end

  # StepRunBuild as it was before #35, for `escalate_user` only: the verdict handed to the
  # completer as a review (`put_review`) instead of an escalation. The witness must see it.
  defmodule ReviewingEscalateUser do
    alias Fleet.Pilot.StepRunCompleter
    alias Fleet.Pilot.StepRunConsumer.Verdict

    def complete_pr(%{escalated_verdict: %{decision: "escalate_user"}} = step_run, opts) do
      step_run
      |> Map.delete(:escalated_verdict)
      |> Map.put(:review_event, Verdict.review_event("escalate_user"))
      |> StepRunCompleter.complete_pr(opts)
    end

    def complete_pr(step_run, opts), do: StepRunCompleter.complete_pr(step_run, opts)

    defdelegate await_arch(step_run, opts), to: StepRunCompleter
  end

  describe "the contract floor's juror table is what the pilot does" do
    alias Fleet.Workflow.ContractFloor

    # Every row of the table played through the real consumer and completer: the divergences, as
    # {decision, announced, observed}.
    defp divergences(table, consumer) do
      table
      |> Enum.map(fn {decision, announced} -> {decision, announced, play(decision, consumer)} end)
      |> Enum.reject(fn {_decision, announced, observed} -> observed == announced end)
    end

    defp play(decision, consumer) do
      result =
        case decision do
          :invalid -> %{"decision" => "garbage_unparseable", "reason" => @reason}
          d -> %{"decision" => d, "reason" => @reason}
        end

      StepRunConsumer.maybe_complete(%{juror_done("continue") | "result" => result}, consumer)
      observed_effect(decision, forge_after())
    end

    # What the forge holds after the completion: a review on the PR, or a wait for the architect
    # with no review and no route — the producer is not sent back to work.
    defp observed_effect(decision, forge) do
      marker = "[step_run:qualifier:await:#{marked(decision)}]"
      awaits = Enum.filter(forge.comments, &(&1 =~ ":await:"))
      waiting? = "lcars-awaits-arch" in forge.labels and forge.routes == []

      case {forge.reviews, awaits} do
        {[{:approve, _}], []} ->
          :approve

        {[{:request_changes, _}], []} ->
          :request_changes

        {[], [body]} when waiting? ->
          cond do
            not String.contains?(body, marker) -> {:unobserved, body}
            decision == :invalid -> :unjudged
            true -> :escalated
          end

        other ->
          {:unobserved, other}
      end
    end

    defp marked(:invalid), do: "halt_invalid"
    defp marked(decision), do: decision

    test "every decision of the juror's table has the effect the pilot gives it" do
      table = ContractFloor.effects(:juror)

      # The whole vocabulary is played, the unreadable envelope included.
      assert length(table) == length(Fleet.Workflow.GateDecision.decisions()) + 1
      assert divergences(table, consumer()) == []
    end

    test "it bites — the table of before this contract (escalate_user requests changes)" do
      stale =
        List.keyreplace(
          ContractFloor.effects(:juror),
          "escalate_user",
          0,
          {"escalate_user", :request_changes}
        )

      assert divergences(stale, consumer()) == [{"escalate_user", :request_changes, :escalated}]
    end

    test "it bites — a StepRunBuild that sends escalate_user into a review" do
      reviewing = %{consumer() | step_run_completer: ReviewingEscalateUser}

      assert divergences(ContractFloor.effects(:juror), reviewing) ==
               [{"escalate_user", :escalated, :request_changes}]
    end
  end

  test "the three escalation decisions are exactly the gate vocabulary's non-verdicts on a PR" do
    for d <- @escalations, do: assert(Verdict.escalation_decision?(d))
    for d <- ~w(continue redirect halt_invalid), do: refute(Verdict.escalation_decision?(d))
  end
end
