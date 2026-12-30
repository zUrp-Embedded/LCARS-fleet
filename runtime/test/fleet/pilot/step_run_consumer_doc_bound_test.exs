defmodule Fleet.Pilot.StepRunConsumerDocBoundTest do
  @moduledoc """
  The doc card's delivery, through the consumer GenServer: a producer whose gate cites
  `diff_within_bound` is viewed off the singleton against the doc bound its project declares (read
  under the consumer's code root), published bound to that view, and sent back to rework — its
  remedy on the thread — when the view says the diff is outside. The view itself is injected
  (`bound_view_fun`); `Fleet.Workflow.DocCardTest` takes real ones.
  """
  # Serial: uses the registered completion Task supervisor.
  use ExUnit.Case, async: false

  alias Fleet.Pilot.StepRunConsumer
  alias Fleet.TestEnv
  alias Fleet.Workflow.DocBound

  @moduletag :tmp_dir

  @head String.duplicate("e", 40)
  @wait 2_000

  setup %{tmp_dir: tmp} do
    start_supervised!({Task.Supervisor, name: StepRunConsumer.task_supervisor()})

    code_root = Path.join(tmp, "code")
    File.mkdir_p!(Path.join(code_root, "r"))

    File.write!(
      Path.join([code_root, "r", ".lcars.json"]),
      Jason.encode!(%{
        "declared_at" => "2026-11-01",
        "declared_by" => "human",
        "justification" => "x",
        "pipeline_default" => "brief-gate",
        "doc_bound" => %{"paths" => ["docs/**"], "max_lines" => 50}
      })
    )

    {:ok, code_root: code_root}
  end

  defmodule RelayCompleter do
    defp relay(opts, msg),
      do: send(Keyword.fetch!(Keyword.fetch!(opts, :forge_opts), :test_pid), msg)

    def complete_pr(step_run, opts), do: relay(opts, {:completed, step_run}) && {:ok, :captured}

    def await_arch(step_run, opts),
      do: relay(opts, {:awaited, step_run}) && {:ok, :awaiting_arch}
  end

  defmodule RelayForge do
    defp relay(opts, msg), do: send(Keyword.fetch!(opts, :test_pid), msg)
    def post_comment(_r, n, body, o), do: relay(o, {:comment, n, body}) && {:ok, :posted}
    def count_signed_step_runs(_r, _n, _o), do: {:ok, 0}
    def list_open_pulls(_r, _o), do: {:ok, []}
  end

  @card %{
    "name" => "doc",
    "max_rework_rounds" => 2,
    "steps" => %{
      "redaction" => %{
        "role" => "scribe",
        "face" => "code",
        "needs" => [],
        "gate" => %{"type" => "terminal", "rules" => ["diff_within_bound"]}
      }
    }
  }

  defp start(code_root, view) do
    test = self()

    bound_view = fn ws, remote, bound ->
      send(test, {:bound_viewed, ws, remote, bound, self()})
      view
    end

    outputs_view = fn _ws, _remote, _patterns ->
      send(test, :outputs_viewed)
      {:error, :no}
    end

    {:ok, pid} =
      StepRunConsumer.start_link(
        name: :"doc_bound_#{System.unique_integer([:positive])}",
        repo: "o/r",
        remote: "http://forge.test/o/r.git",
        subscribe: false,
        replay_outbox: false,
        forge_client: RelayForge,
        forge_opts: [test_pid: test],
        step_run_completer: RelayCompleter,
        loader: fn _name -> @card end,
        deliverable_mode_fun: fn
          "scribe", _root -> {:ok, "git_native"}
          _, _root -> {:ok, "payload"}
        end,
        view_fun: outputs_view,
        bound_view_fun: bound_view,
        code_root: code_root
      )

    pid
  end

  defp completed(pid, ctx, result \\ %{}) do
    payload = %{
      "pod_id" => "pod-d",
      "issue_id" => "issue-42",
      "workflow_map" => "doc",
      "step" => "redaction",
      "role" => "scribe",
      "workspace" => ctx.tmp_dir,
      "base_sha" => String.duplicate("b", 40),
      "result" => result
    }

    send(pid, Fleet.Event.new(:spawner, :"pod.completed", pod_id: "pod-d", payload: payload))
  end

  test "within the bound: viewed off the singleton against the project's bound, published bound to it",
       ctx do
    pid = start(ctx.code_root, {:ok, %{"head" => @head, "bound" => %{"verdict" => "within"}}})
    completed(pid, ctx)

    ws = ctx.tmp_dir

    assert_receive {:bound_viewed, ^ws, "http://forge.test/o/r.git", {:ok, %DocBound{} = bound},
                    viewer},
                   @wait

    assert bound.paths == ["docs/**"]
    assert bound.max_lines == 50
    refute viewer == pid

    assert_receive {:completed, step_run}, @wait
    assert step_run.intent == :review
    assert step_run.deliverable_opts.expected_head == @head
    refute_received :outputs_viewed
  end

  test "outside the bound: rework, whatever the pod claims, the remedy on the thread", ctx do
    view =
      {:ok,
       %{
         "head" => @head,
         "bound" => %{"verdict" => "outside", "remedy" => "`src/x.c` est hors de la borne"}
       }}

    pid = start(ctx.code_root, view)
    completed(pid, ctx, %{"diff_within_bound" => true})

    assert_receive {:bound_viewed, _, _, _, _}, @wait
    assert_receive {:comment, 42, body}, @wait

    assert {:ok, "`src/x.c` est hors de la borne"} =
             Fleet.Forge.Protocol.doc_bound_remedy(body, 42)

    assert_receive {:completed, step_run}, @wait
    assert step_run.intent == :rework
  end

  # The project's org as an installed catalogue (`o`, the repo's owner), declaring `bound` as its
  # default doc bound (`nil`: none) — the consumer reads it through `Catalogue.root_for_repo/1`.
  defp catalogue!(tmp, bound) do
    root = Path.join(tmp, "catalogue")
    File.mkdir_p!(root)

    File.write!(
      Path.join(root, "catalogue.yaml"),
      "api_version: 1\nname: o\ndefault_card: brief-gate\n" <>
        if(bound, do: "doc_bound: #{Jason.encode!(bound)}\n", else: "")
    )

    TestEnv.put_env_restoring(:lcars_fleet, :catalogue_root, root)
  end

  test "a project that declares no bound: its delivery is viewed against its catalogue's (#151)",
       ctx do
    catalogue!(ctx.tmp_dir, %{"paths" => ["README*"], "max_lines" => 7, "max_files" => 2})
    File.rm!(Path.join([ctx.code_root, "r", ".lcars.json"]))

    pid = start(ctx.code_root, {:ok, %{"head" => @head, "bound" => %{"verdict" => "within"}}})
    completed(pid, ctx)

    assert_receive {:bound_viewed, _, _, {:ok, %DocBound{} = bound}, _}, @wait
    assert bound == %DocBound{paths: ["README*"], max_lines: 7, max_files: 2}

    assert_receive {:completed, step_run}, @wait
    assert step_run.intent == :review
  end

  test "a project without a bound, in a catalogue without one: the view is told so, and the delivery is not within",
       ctx do
    catalogue!(ctx.tmp_dir, nil)
    File.rm!(Path.join([ctx.code_root, "r", ".lcars.json"]))
    pid = start(ctx.code_root, {:ok, %{"bound" => %{"verdict" => "absent", "remedy" => "x"}}})
    completed(pid, ctx)

    assert_receive {:bound_viewed, _, _, {:error, :no_declaration}, _}, @wait
    assert_receive {:completed, step_run}, @wait
    assert step_run.intent == :rework
  end
end
