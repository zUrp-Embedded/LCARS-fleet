defmodule Fleet.TaskQueuePulledTwinTest do
  @moduledoc """
  A re-dispatch of the very order a pod already pulled keeps that pulled mandate: it is not cleared
  under the working agent, its submit is accepted, and the next pull finds nothing — no second
  identical mandate. Replays als-app#167 (beta, 2026-11-10): the qualifier pulled `c1df3c31…`, a
  re-dispatch of the same order cleared it, and after its verdict the agent was served the same
  order again. A different order — a rework — still supersedes.
  """
  use ExUnit.Case, async: true

  alias Fleet.TaskQueue
  alias Fleet.TaskQueue.Server

  @pod "o-r-pr-167-qualifier"
  @order %{
    issue_id: "issue-167",
    role: "qualifier",
    brief: "juge la PR",
    metadata: %{"issue" => 167}
  }

  setup do
    topic = "fleet.events.test.#{System.unique_integer([:positive])}"
    {:ok, q} = start_supervised({Server, name: nil, topic: topic})
    %{q: q}
  end

  test "an identical order enqueued AFTER the pull keeps the pulled mandate; the next pull is empty",
       %{q: q} do
    {:ok, first} = TaskQueue.enqueue(q, @pod, @order)
    {:ok, %{id: pulled_id, state: :assigned}} = TaskQueue.get_for_pod(q, @pod)
    assert pulled_id == first.id

    # The re-dispatch decided while the mandate was pending lands after its pull.
    assert {:ok, %{id: ^pulled_id, state: :assigned}} = TaskQueue.enqueue(q, @pod, @order)
    assert [%{id: ^pulled_id}] = TaskQueue.list_active(q)

    assert {:ok, _} =
             TaskQueue.submit_result(q, @pod, %{"work_item_id" => pulled_id, "verdict" => "ok"})

    assert {:error, :no_work_item} = TaskQueue.get_for_pod(q, @pod)
  end

  test "INVERSE TWIN — a different order (a rework) still supersedes the pulled mandate", %{q: q} do
    {:ok, _} = TaskQueue.enqueue(q, @pod, @order)
    {:ok, pulled} = TaskQueue.get_for_pod(q, @pod)

    {:ok, rework} = TaskQueue.enqueue(q, @pod, %{@order | brief: "reprends : finding 1"})
    assert rework.id != pulled.id
    assert rework.state == :pending
    assert [%{id: id}] = TaskQueue.list_active(q)
    assert id == rework.id
  end

  test "an identical order while the first is still PENDING replaces it (nobody works on it)",
       %{q: q} do
    {:ok, first} = TaskQueue.enqueue(q, @pod, @order)
    {:ok, second} = TaskQueue.enqueue(q, @pod, @order)
    assert second.id != first.id
    assert {:ok, %{id: id}} = TaskQueue.get_for_pod(q, @pod)
    assert id == second.id
  end
end
