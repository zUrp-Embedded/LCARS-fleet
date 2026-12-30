defmodule Fleet.PodRepo do
  @moduledoc """
  Boundary facade for Git on repositories a pod can write, without ever running Git in them on
  the host: the engine fetches from them into its own quarantine, and anything it must do inside
  them runs in a sandbox that sees nothing else. Below both the work domain (delivery) and pod
  composition (workspace provisioning), which share it.
  """

  use Boundary,
    deps: [
      Fleet.GitRef,
      Fleet.Layout,
      Fleet.Credentials
    ],
    exports: [Fetch, Workspace, Delivery, FaceGit]
end
