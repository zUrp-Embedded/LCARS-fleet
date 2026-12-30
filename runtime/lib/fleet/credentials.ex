defmodule Fleet.Credentials do
  @moduledoc """
  Boundary facade for human and forge-role identities, tokens, spawn-time login
  validity, system-side git authentication, and bounded external commands.
  """

  use Boundary,
    deps: [
      Fleet.Slug,
      Fleet.EnvParse,
      Fleet.GitRef,
      Fleet.Layout,
      Fleet.Event,
      Fleet.SchemaCache,
      Fleet.CapProfile,
      # A role's catalogue is its project's forge org (`Fleet.Catalogue.of_repo/1`).
      Fleet.Catalogue,
      Fleet.EventRouter
    ],
    exports: [Shell, ForgeIdentity, Human, ForgeAuth, RoleIdentity, Gate, UntrustedRepo]
end
