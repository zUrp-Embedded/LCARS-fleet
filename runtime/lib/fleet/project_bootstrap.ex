defmodule Fleet.ProjectBootstrap do
  @moduledoc """
  Boundary for workspace provisioning. `Fleet.ProjectBootstrap.Phase.Clone`
  provides cloning, base pinning and resident-workspace reset.
  """

  use Boundary,
    deps: [
      Fleet.Slug,
      Fleet.EnvParse,
      Fleet.GitRef,
      Fleet.Layout,
      # Every Git gesture on a workspace runs in its sandbox.
      Fleet.PodRepo,
      Fleet.Event,
      Fleet.SchemaCache,
      Fleet.CapProfile,
      Fleet.Credentials
    ],
    exports: [Phase.Clone]
end
