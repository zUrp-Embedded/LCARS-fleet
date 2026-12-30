defmodule Fleet.MCP.PodTools.Delegation.ReadyRoomForge do
  @moduledoc """
  The one forge read behind `ready_room_send`: a file of the sending project's workshop branch, as
  the forge holds it. Separate from ForgeWriter so a stub declares only this surface; both resolve
  the same runtime module.
  """

  @doc "Reads `path` at `opts[:ref]`: its content and blob sha, or `:not_found`."
  @callback get_file(repo :: String.t(), path :: String.t(), opts :: keyword()) ::
              {:ok, %{content: binary(), sha: String.t()}} | {:error, term()}

  @doc "Returns the same resolved forge module as `ForgeClient`."
  @spec resolved() :: module()
  def resolved, do: Fleet.MCP.PodTools.Delegation.ForgeClient.resolved()
end
