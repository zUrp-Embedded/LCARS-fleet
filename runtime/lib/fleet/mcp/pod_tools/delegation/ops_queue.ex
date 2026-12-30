defmodule Fleet.MCP.PodTools.Delegation.OpsQueue do
  @moduledoc """
  The work-item queue as the fleet operator reads it (`Delegation.FleetOps`, before lifting an
  architect's wait), behind the `:mcp_ops_task_queue` seam. `Fleet.TaskQueue` is the default;
  `Gate.conforming/2` checks its exports at runtime.
  """

  @doc "The state of the pod's latest work item (`:pending`, `:assigned`…), or nil."
  @callback pod_status(pod_id :: String.t()) :: {:ok, atom() | nil}

  @doc "The issue id of the pod's latest work item, or nil."
  @callback pod_active_issue_id(pod_id :: String.t()) :: {:ok, String.t() | nil}

  @doc false
  @spec resolved() :: module()
  def resolved, do: Application.get_env(:lcars_fleet, :mcp_ops_task_queue, Fleet.TaskQueue)
end
