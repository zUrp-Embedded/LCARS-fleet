defmodule Fleet.MCP.PodTools.WorkItems do
  @moduledoc """
  TaskQueue adapter for pod work-item pulls and correlated submissions.
  PodTools supplies the channel's pod_id; this module does not authenticate it.
  Pull exposes work_item_id; submission requires that explicit correlator and lets
  the broker validate it against the pod's work.
  """

  alias Fleet.TaskQueue
  alias Fleet.Workflow.GateDecision

  @doc """
  Returns done: true when no task is available, otherwise the work-item envelope.
  The pod must return its work_item_id with the deliverable.
  """
  @spec get_work_item(String.t()) :: map()
  def get_work_item(pod_id) when is_binary(pod_id) and pod_id != "" do
    case TaskQueue.get_for_pod(pod_id) do
      {:ok, task} -> %{"done" => false, "work_item" => envelope(task)}
      {:error, :no_work_item} -> %{"done" => true}
    end
  end

  # A live judge corrects an unreadable envelope this many times; the next one is accepted as is,
  # and the consumer freezes the ticket to the architect.
  @refusal_cap 2

  @doc """
  Submits a deliverable with an explicit correlator. CI-03 keeps the item active
  when completion broadcast fails, so resubmission replays delivery.

  A judge's envelope (the pod's effective `brief_kind`) is read here with the consumer's own
  reading (`GateDecision.unwrap/1`, `validate/1`): unreadable, it is refused while the judge is alive
  to correct it — the item stays active and the refusal says what is wrong — up to
  #{@refusal_cap} refusals per item.
  """
  @spec submit_result(String.t(), map(), map()) :: {:ok, String.t()} | {:error, term()}
  def submit_result(pod_id, args, payload)
      when is_binary(pod_id) and pod_id != "" and is_map(args) and is_map(payload) do
    case effective_work_item_id(args, payload) do
      nil ->
        {:error, :work_item_id_required}

      work_item_id ->
        result = Map.put(payload, "work_item_id", work_item_id)

        with :ok <- check_verdict(pod_id, result) do
          pod_id |> TaskQueue.submit_result(result) |> submit_outcome()
        end
    end
  end

  defp check_verdict(pod_id, result) do
    with true <- judge?(pod_id),
         envelope = GateDecision.unwrap(Map.delete(result, "work_item_id")),
         {"halt_invalid", why} <- GateDecision.validate(envelope) do
      refuse(pod_id, result, why)
    else
      _readable_or_not_a_judge -> :ok
    end
  end

  # A refusal the queue cannot count (no pulled item, wrong correlator) is left to submit_result,
  # whose typed error says it.
  defp refuse(pod_id, result, why) do
    case TaskQueue.refuse_submission(pod_id, result) do
      {:ok, n} when n <= @refusal_cap -> {:error, {:verdict_refused, refusal(why, n)}}
      _beyond_cap_or_uncounted -> :ok
    end
  end

  defp refusal(why, n) do
    "Verdict NON reçu, rien n'est clos — ton enveloppe est illisible : #{why}. Corrige-la et " <>
      "rappelle `submit_result` (refus #{n}/#{@refusal_cap} ; au-delà, elle est acceptée telle " <>
      "quelle et le ticket part à l'architecte sans verdict)."
  end

  defp judge?(pod_id), do: match?({:ok, %{brief_kind: "judge"}}, Fleet.Spawner.pod_info(pod_id))

  defp submit_outcome({:ok, _task}), do: {:ok, "Result received by the fleet. Task closed."}

  defp submit_outcome({:error, :double_submit_ignored}),
    do: {:ok, "Result already received (ignored)."}

  # Unlike an accepted duplicate, an unpulled item has no acknowledged delivery.
  defp submit_outcome({:error, :work_item_not_pulled}), do: {:error, :work_item_not_pulled}
  defp submit_outcome({:error, :no_active_work_item}), do: {:error, :no_active_work_item}
  defp submit_outcome({:error, :work_item_id_mismatch}), do: {:error, :work_item_id_mismatch}
  defp submit_outcome({:error, {:broadcast_failed, _reason}}), do: {:error, :broadcast_failed}

  # Accept the canonical top-level correlator or a judge payload's explicit copy.
  defp effective_work_item_id(args, payload) do
    present_work_item_id(Map.get(args, "work_item_id") || Map.get(args, :work_item_id)) ||
      present_work_item_id(Map.get(payload, "work_item_id") || Map.get(payload, :work_item_id))
  end

  defp present_work_item_id(tid) when is_binary(tid) and tid != "", do: tid
  defp present_work_item_id(_), do: nil

  # brief carries the full order text; the pod does not fetch a mounted ops tree.
  # Optional brief_ref/brief_sha identify the committed version for audit (briefs/ or
  # gate-briefs/). Nil pointers can mean failed materialization or a mandate without an artifact.
  defp envelope(%Fleet.TaskQueue.WorkItem{} = t) do
    %{
      "work_item_id" => t.id,
      "issue_id" => t.issue_id,
      "role" => t.role,
      "brief" => t.brief,
      "brief_ref" => t.brief_ref,
      "brief_sha" => t.brief_sha,
      "deadline" => iso(t.deadline)
    }
  end

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
end
