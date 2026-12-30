defmodule Fleet.Pilot.StepRunConsumerViewTest do
  @moduledoc """
  The view of a producer's delivered commit, through the consumer GenServer: taken off the
  singleton only when the step's gate judges declared outputs, bound to the publication
  (`expected_head`), and never billed to the pod when the engine cannot take it — tried again
  when the cause may pass, frozen to the architect when it will not.
  """
  # Serial: uses the registered completion Task supervisor.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Fleet.Pilot.StepRunConsumer

  @moduletag :tmp_dir

  @head String.duplicate("e", 40)
  # A message from the GenServer or its task, under the load of a full suite.
  @wait 2_000
  @rule "outputs_exist AND outputs_non_empty"
  @passing {:delivery_unavailable, {:forge, {:timeout, 1}}}
  @lasting {:delivery_unavailable, {:forge, {:forge_fetch_failed, 128, "HTTP 403"}}}

  setup context do
    unless context[:no_task_supervisor],
      do: start_supervised!({Task.Supervisor, name: StepRunConsumer.task_supervisor()})

    :ok
  end

  # Relay completer and forge effects to the test: the GenServer's self is not the test.
  defmodule RelayCompleter do
    defp relay(opts, msg),
      do: send(Keyword.fetch!(Keyword.fetch!(opts, :forge_opts), :test_pid), msg)

    def complete_pr(step_run, opts), do: relay(opts, {:completed, step_run}) && {:ok, :captured}

    def await_arch(step_run, opts),
      do: relay(opts, {:awaited, step_run}) && {:ok, :awaiting_arch}
  end

  # The architect cannot be reached: the freeze does not hold.
  defmodule FailingFreeze do
    def await_arch(step_run, opts) do
      send(opts[:forge_opts][:test_pid], {:freeze_refused, step_run.issue_number})
      {:error, {:await_arch, :forge_down}}
    end
  end

  defmodule RelayForge do
    defp relay(opts, msg), do: send(Keyword.fetch!(opts, :test_pid), msg)
    def post_comment(_r, n, body, o), do: relay(o, {:comment, n, body, o}) && {:ok, :posted}
    def count_signed_step_runs(_r, _n, _o), do: {:ok, 0}
    def list_open_pulls(_r, _o), do: {:ok, []}
  end

  defp card(outputs, rules \\ [@rule]) do
    step = %{
      "role" => "scribe",
      "needs" => [],
      "gate" => %{"type" => "terminal", "rules" => rules}
    }

    %{
      "name" => "audit-view",
      "max_rework_rounds" => 2,
      "steps" => %{"audit" => if(outputs, do: Map.put(step, "outputs", outputs), else: step)}
    }
  end

  # `views`: what successive views answer, the last one repeated; a function raises in the view.
  defp start(views, card) do
    test = self()
    {:ok, script} = Agent.start_link(fn -> List.wrap(views) end)

    recording_view = fn ws, remote, patterns ->
      send(test, {:viewed, ws, remote, patterns, self()})
      answer(Agent.get_and_update(script, &next_view/1))
    end

    {:ok, pid} =
      StepRunConsumer.start_link(
        name: :"view_#{System.unique_integer([:positive])}",
        repo: "o/r",
        remote: "http://forge.test/o/r.git",
        subscribe: false,
        replay_outbox: false,
        forge_client: RelayForge,
        forge_opts: [test_pid: test],
        step_run_completer: RelayCompleter,
        loader: fn _name -> card end,
        deliverable_mode_fun: fn
          "scribe", _root -> {:ok, "git_native"}
          _, _root -> {:ok, "payload"}
        end,
        view_fun: recording_view
      )

    pid
  end

  # A journal of the test's own, for the completions that carry a work item.
  defp own_outbox(ctx) do
    root = Path.join(ctx.tmp_dir, "outbox")
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_completion_outbox_root, root)
    %{"work_item_id" => "wi-#{System.unique_integer([:positive])}"}
  end

  defp journaled, do: Fleet.Pilot.CompletionOutbox.pending()

  defp eventually(check, tries \\ 100) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(check, tries - 1)
    end
  end

  defp next_view([view]), do: {view, [view]}
  defp next_view([view | rest]), do: {view, rest}

  defp answer(raising) when is_function(raising, 0), do: raising.()
  defp answer(view), do: view

  # Without a work_item_id nothing is journaled; own_outbox/1 gives one, and a journal of the test.
  defp completed(pid, ctx, extra \\ %{}) do
    payload =
      Map.merge(
        %{
          "pod_id" => "pod-v",
          "issue_id" => "issue-42",
          "workflow_map" => "audit-view",
          "step" => "audit",
          "role" => "scribe",
          "workspace" => ctx.tmp_dir,
          "base_sha" => String.duplicate("b", 40),
          "result" => %{"outputs_exist" => true, "outputs_non_empty" => true}
        },
        extra
      )

    send(pid, Fleet.Event.new(:spawner, :"pod.completed", pod_id: "pod-v", payload: payload))
  end

  defp seen(files), do: {:ok, %{"head" => @head, "files" => files}}

  test "a producer judged on outputs is viewed off the singleton, and published bound to it",
       ctx do
    pid = start(seen([["audits/a.json", 5]]), card(["audits/*.json"]))
    completed(pid, ctx)

    ws = ctx.tmp_dir

    assert_receive {:viewed, ^ws, "http://forge.test/o/r.git", ["audits/*.json"], viewer}, @wait
    refute viewer == pid
    assert_receive {:completed, step_run}, @wait
    assert step_run.intent == :review
    assert step_run.deliverable_opts.expected_head == @head
  end

  @tag :no_task_supervisor
  test "without the completion supervisor the view runs in the singleton, said", ctx do
    pid = start(seen([["audits/a.json", 5]]), card(["audits/*.json"]))

    log =
      capture_log(fn ->
        completed(pid, ctx)
        assert_receive {:viewed, _, _, _, ^pid}, @wait
        assert_receive {:completed, step_run}, @wait
        assert step_run.deliverable_opts.expected_head == @head
      end)

    assert log =~ "view task NOT started"
  end

  test "outputs judged absent on the view: the claim of the pod does not pass", ctx do
    pid = start(seen([["notes.md", 5]]), card(["audits/*.json"]))
    completed(pid, ctx)

    assert_receive {:viewed, _, _, _, _}, @wait
    assert_receive {:completed, step_run}, @wait
    assert step_run.intent == :rework
  end

  test "a view the payload brings is dropped: the engine judges its own", ctx do
    pid = start(seen([]), card(["audits/*.json"]))
    planted = %{"head" => String.duplicate("f", 40), "files" => [["audits/a.json", 5]]}
    completed(pid, ctx, %{"delivered" => planted})

    assert_receive {:viewed, _, _, _, _}, @wait
    assert_receive {:completed, step_run}, @wait
    assert step_run.intent == :rework
  end

  test "no view without a rule that reads the facts, for a judge, or with no outputs", ctx do
    no_outputs = start(seen([]), card(nil))
    completed(no_outputs, ctx, %{"result" => %{}})
    assert_receive {:completed, step_run}, @wait
    assert step_run.deliverable_opts.expected_head == nil

    unread = start(seen([]), card(["audits/*.json"], ["true"]))
    completed(unread, ctx, %{"result" => %{}})
    assert_receive {:completed, _}, @wait

    # A soft gate evaluates no rule: it hands the step to a gatekeeper.
    soft = card(["audits/*.json"])
    soft = put_in(soft, ["steps", "audit", "gate", "type"], "soft")
    assert Fleet.Workflow.StepOutputs.judged_patterns(soft["steps"]["audit"]) == :none

    judge = start(seen([]), card(["audits/*.json"]))
    completed(judge, ctx, %{"role" => "reviewer", "brief_kind" => "judge", "result" => %{}})

    refute_receive {:viewed, _, _, _, _}, 200
  end

  test "a pod repository the view refuses judges the outputs absent, on the pod", ctx do
    pid = start({:error, {:pod_fetch, {:ref_not_found, "HEAD"}}}, card(["audits/*.json"]))

    log =
      capture_log(fn ->
        completed(pid, ctx)
        assert_receive {:completed, step_run}, @wait
        assert step_run.intent == :rework
      end)

    assert log =~ "was refused"
  end

  # Taken again after reclamation, a view could read the HEAD of the next run: one attempt only.
  test "a passing cause: one attempt, nothing judged or frozen, the journal goes", ctx do
    work_item = own_outbox(ctx)
    pid = start([{:error, @passing}, seen([["audits/a.json", 5]])], card(["audits/*.json"]))

    log =
      capture_log(fn ->
        completed(pid, ctx, work_item)
        assert_receive {:viewed, _, _, _, _}, @wait
        assert eventually(fn -> journaled() == [] end)
        refute_receive {:viewed, _, _, _, _}, 200
      end)

    assert log =~ "UNAVAILABLE on the engine side"
    refute_received {:completed, _}
    refute_received {:awaited, _}
  end

  test "a lasting cause freezes the issue to the architect, then the journal goes", ctx do
    work_item = own_outbox(ctx)
    pid = start({:error, @lasting}, card(["audits/*.json"]))

    log =
      capture_log(fn ->
        completed(pid, ctx, work_item)
        assert_receive {:awaited, step_run}, @wait
        assert step_run.decision == :delivery_unavailable
        assert step_run.issue_number == 42
        assert step_run.comment_body =~ "forge/forge_fetch_failed"
        refute step_run.comment_body =~ "HTTP 403"
        assert eventually(fn -> journaled() == [] end)
      end)

    assert log =~ "will not clear on its own"
    assert_receive {:viewed, _, _, _, _}
    refute_received {:viewed, _, _, _, _}
    refute_received {:completed, _}
  end

  # Kept, the entry would be replayed as a fresh view of whatever ran since: it goes, said.
  test "a freeze that does not hold still drops the journaled completion, said", ctx do
    work_item = own_outbox(ctx)
    pid = start({:error, @lasting}, card(["audits/*.json"]))
    :sys.replace_state(pid, &%{&1 | step_run_completer: FailingFreeze})

    log =
      capture_log(fn ->
        completed(pid, ctx, work_item)
        assert_receive {:freeze_refused, 42}, @wait
        :sys.get_state(pid)
      end)

    assert journaled() == []
    assert log =~ "end-of-step-run FAIL"
  end

  test "a view that raises or answers another shape is the engine failing, frozen", ctx do
    for {view, kind} <- [
          {fn -> raise "boom" end, "view_raised"},
          {:not_a_view, "view_malformed"}
        ] do
      pid = start(view, card(["audits/*.json"]))

      capture_log(fn ->
        completed(pid, ctx)
        assert_receive {:awaited, step_run}, @wait
        assert step_run.comment_body =~ kind
      end)

      refute_received {:completed, _}
    end
  end

  test "a completion whose workspace is gone is dropped, never viewed nor judged", ctx do
    work_item = own_outbox(ctx)
    pid = start(seen([["audits/a.json", 5]]), card(["audits/*.json"]))

    log =
      capture_log(fn ->
        completed(pid, ctx, Map.put(work_item, "workspace", Path.join(ctx.tmp_dir, "gone")))
        refute_receive {:viewed, _, _, _, _}, 300
        assert eventually(fn -> journaled() == [] end)
      end)

    assert log =~ "is gone, nothing to view"
    refute_received {:completed, _}
    refute_received {:awaited, _}
  end

  # ── The engine unavailable again and again: a passing cause that does not pass ──

  # The publication cannot be taken on the engine side, a lasting cause.
  defmodule LastingPublication do
    def complete_pr(_step_run, opts) do
      send(opts[:forge_opts][:test_pid], :publication_tried)
      {:error, {:publish, {:delivery_unavailable, {:forge, {:forge_fetch_failed, 128, "403"}}}}}
    end

    def await_arch(step_run, opts) do
      send(opts[:forge_opts][:test_pid], {:awaited, step_run})
      {:ok, :awaiting_arch}
    end
  end

  # The publication cannot be taken on the engine side, a passing cause.
  defmodule PassingPublication do
    def complete_pr(_step_run, opts) do
      send(opts[:forge_opts][:test_pid], :publication_tried)
      {:error, {:publish, {:delivery_unavailable, {:forge, {:timeout, 1}}}}}
    end

    def await_arch(step_run, opts) do
      send(opts[:forge_opts][:test_pid], {:awaited, step_run})
      {:ok, :awaiting_arch}
    end
  end

  defp streak(pid) do
    case :sys.get_state(pid).unavailable[{"o/r", 42}] do
      %{streak: streak} -> streak
      nil -> nil
    end
  end

  # Each run is waited for on the streak itself: the view's answer and the publication's word
  # reach the consumer after the test hears of them.
  defp run_until(pid, ctx, streak) do
    completed(pid, ctx)
    assert eventually(fn -> streak(pid) == streak end), "the streak did not reach #{streak}"
  end

  test "a passing cause that fails three times in a row freezes the issue at the third", ctx do
    pid = start({:error, @passing}, card(["audits/*.json"]))

    capture_log(fn ->
      run_until(pid, ctx, 1)
      run_until(pid, ctx, 2)
      refute_received {:awaited, _}

      completed(pid, ctx)
      assert_receive {:awaited, step_run}, @wait
      assert step_run.decision == :delivery_unavailable
      assert step_run.issue_number == 42
      assert eventually(fn -> streak(pid) == nil end)
    end)

    refute_receive {:awaited, _}, 200
  end

  test "a delivery taken between two passing failures begins the streak again", ctx do
    views = [{:error, @passing}, {:error, @passing}, seen([["audits/a.json", 5]])]
    pid = start(views ++ [{:error, @passing}, {:error, @passing}], card(["audits/*.json"]))

    capture_log(fn ->
      run_until(pid, ctx, 1)
      run_until(pid, ctx, 2)
      run_until(pid, ctx, 0)
      assert_received {:completed, _}
      run_until(pid, ctx, 1)
      run_until(pid, ctx, 2)
    end)

    refute_receive {:awaited, _}, 200
  end

  test "a publication that fails on a passing cause is counted too, with the view", ctx do
    views = [{:error, @passing}, seen([["audits/a.json", 5]])]
    pid = start(views, card(["audits/*.json"]))
    :sys.replace_state(pid, &%{&1 | step_run_completer: PassingPublication})

    capture_log(fn ->
      run_until(pid, ctx, 1)
      run_until(pid, ctx, 2)
      assert_received :publication_tried
      refute_received {:awaited, _}

      completed(pid, ctx)
      assert_receive {:awaited, step_run}, @wait
      assert step_run.decision == :delivery_unavailable
    end)
  end

  # A slow run failing after a newer one delivered: the issue is in review, not frozen.
  test "a run that began before the last delivery taken is not counted", ctx do
    pid = start(seen([]), card(["audits/*.json"]))
    lasting = {:forge, {:forge_fetch_failed, 128, "403"}}

    capture_log(fn ->
      send(pid, {:delivery_taken, "o/r", 42, 100})
      send(pid, {:delivery_unavailable, "o/r", 42, "scribe", lasting, 50})
      :sys.get_state(pid)
      refute_received {:awaited, _}

      send(pid, {:delivery_unavailable, "o/r", 42, "scribe", lasting, 150})
      assert_receive {:awaited, _}, @wait
    end)

    _ = ctx
  end

  # The publication path takes the view's way: the completer has logged it, the consumer freezes.
  # The journaled completion goes too: replayed, it would be counted again.
  test "a publication the engine cannot take for good freezes the issue to the architect", ctx do
    work_item = own_outbox(ctx)
    pid = start(seen([["audits/a.json", 5]]), card(["audits/*.json"]))
    :sys.replace_state(pid, &%{&1 | step_run_completer: LastingPublication})

    capture_log(fn ->
      completed(pid, ctx, work_item)
      assert_receive :publication_tried, @wait
      assert_receive {:awaited, step_run}, @wait
      assert step_run.decision == :delivery_unavailable
      assert step_run.comment_body =~ "forge/forge_fetch_failed"
      refute step_run.comment_body =~ "403"
      assert eventually(fn -> journaled() == [] end)
    end)
  end
end
