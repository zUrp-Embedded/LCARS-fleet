defmodule Fleet.MCP.PodTools.WorkItemsVerdictTest do
  @moduledoc """
  A live judge's unreadable envelope is refused at `submit_result` while the judge can still
  correct it: the item stays active, the refusal names what is wrong, and past the cap the
  envelope is accepted as is (the consumer then freezes the ticket to the architect).
  """
  # Serial: the global TaskQueue and the spawner registry carry these pods.
  use ExUnit.Case, async: false

  alias Fleet.MCP.PodTools.WorkItems
  alias Fleet.TaskQueue

  # A pod as `Fleet.Spawner.pod_info/1` sees it: registered, answering `:info` with its kind.
  defp fake_pod(pod_id, brief_kind) do
    parent = self()

    pid =
      spawn_link(fn ->
        {:ok, _} = Registry.register(Fleet.Spawner.Registry, pod_id, nil)
        send(parent, :registered)
        answer(brief_kind)
      end)

    assert_receive :registered
    pid
  end

  defp answer(brief_kind) do
    receive do
      {:"$gen_call", from, :info} ->
        GenServer.reply(from, %{brief_kind: brief_kind})
        answer(brief_kind)
    end
  end

  defp pulled_item(pod) do
    {:ok, task} = TaskQueue.enqueue(pod, %{brief: "juge"})
    {:ok, _} = TaskQueue.get_for_pod(pod)
    task.id
  end

  defp submit(pod, tid, payload),
    do: WorkItems.submit_result(pod, %{"work_item_id" => tid}, payload)

  defp pod_name, do: "pod-verdict-#{System.unique_integer([:positive])}"

  @unreadable %{"decision" => "peut-etre", "reason" => "x"}
  @readable %{"decision" => "continue", "reason" => "le brief tient"}

  test "a judge's unreadable envelope is refused, named, and the item stays open" do
    pod = pod_name()
    fake_pod(pod, "judge")
    tid = pulled_item(pod)

    assert {:error, {:verdict_refused, message}} = submit(pod, tid, @unreadable)
    assert message =~ "hors vocabulaire"
    assert message =~ "refus 1/2"
    assert {:ok, :assigned} = TaskQueue.pod_status(pod)
  end

  test "the corrected envelope then closes the item" do
    pod = pod_name()
    fake_pod(pod, "judge")
    tid = pulled_item(pod)

    assert {:error, {:verdict_refused, _}} = submit(pod, tid, @unreadable)
    assert {:ok, _} = submit(pod, tid, @readable)
    refute TaskQueue.pod_status(pod) == {:ok, :assigned}
  end

  test "past the cap, the unreadable envelope is accepted as is" do
    pod = pod_name()
    fake_pod(pod, "judge")
    tid = pulled_item(pod)

    assert {:error, {:verdict_refused, _}} = submit(pod, tid, @unreadable)
    assert {:error, {:verdict_refused, second}} = submit(pod, tid, @unreadable)
    assert second =~ "refus 2/2"
    assert {:ok, _} = submit(pod, tid, @unreadable)
  end

  test "a refusal the queue cannot count leaves submit_result its typed error" do
    pod = pod_name()
    fake_pod(pod, "judge")
    {:ok, task} = TaskQueue.enqueue(pod, %{brief: "juge"})

    assert {:error, :work_item_not_pulled} = submit(pod, task.id, @unreadable)
  end

  test "INVERSE TWIN — a producer's result is not read as a verdict" do
    pod = pod_name()
    fake_pod(pod, "worker")
    tid = pulled_item(pod)

    assert {:ok, _} = submit(pod, tid, %{"summary" => "fait"})
  end

  test "the consumer reads the envelope the way submit_result does" do
    wrapped = %{"status" => "done", "result" => @unreadable}

    assert Fleet.Pilot.StepRunConsumer.Verdict.gate_decision_with_reason(
             Fleet.Pilot.StepRunConsumer.Verdict.unwrap_worker_envelope(wrapped)
           ) ==
             Fleet.Workflow.GateDecision.validate(Fleet.Workflow.GateDecision.unwrap(wrapped))
  end
end
