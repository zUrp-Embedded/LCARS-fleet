defmodule Fleet.Observation do
  @moduledoc """
  Boundary for the read-only observation deck and its Bus-projected read model.
  Core runtime domains do not depend on this optional surface.
  """

  use Boundary,
    deps: [
      Fleet.Slug,
      Fleet.EnvParse,
      Fleet.GitRef,
      Fleet.Layout,
      Fleet.Event,
      Fleet.SchemaCache,
      Fleet.Spawner,
      Fleet.CapProfile,
      Fleet.EventRouter,
      # GET /api/probes reads the probe list; the list's writes stay behind its own door.
      Fleet.Probe,
      # Readiness and BuildInfo aggregate diagnostics through API's exported read helpers.
      Fleet.API,
      # The projects' costs (Costs) read the records of each `ops` branch from the forge, read-only,
      # for the projects the installed catalogues' orgs hold, at the cadence of a periodic check.
      Fleet.Forge,
      Fleet.Catalogue,
      Fleet.PeriodicCheck,
      Plug,
      Plug.Builder,
      Plug.Conn,
      Plug.Conn.Unfetched,
      Plug.Conn.WrapperError,
      Plug.HTML,
      Plug.Router,
      Plug.Router.Utils,
      Plug.Static
    ],
    exports: []
end
