defmodule Fleet.MCP do
  @moduledoc """
  Boundary for the pull-only pod-to-system MCP substrate. Each pod communicates
  through its own AF_UNIX socket, which supplies channel identity.
  """

  use Boundary,
    deps: [
      Fleet.Slug,
      Fleet.EnvParse,
      Fleet.GitRef,
      Fleet.Labels,
      # The provenance an org mandate carries in its body (written by org_issue_create).
      Fleet.OrgMandate,
      # Shared toolchain vocabulary belongs below MCP and its reconciliation consumer.
      Fleet.Toolchain,
      Fleet.Layout,
      # The sas org of a contribution (`LCARS_SAS_ORG`), a machine fact.
      Fleet.Facts,
      # PodId owns parsing as well as construction; probes must not duplicate the ID grammar.
      Fleet.PodId,
      Fleet.Event,
      Fleet.SchemaCache,
      Fleet.PeriodicCheck,
      Fleet.Grace,
      # Catalogue lists installed catalogues, including ones with no workflow-card directory.
      Fleet.Catalogue,
      Fleet.Credentials,
      Fleet.EventRouter,
      Fleet.TaskQueue,
      Fleet.Spawner,
      Fleet.Workflow,
      # The operator reads a PR's reviews as the jury writes them: prose, then the findings block.
      Fleet.FindingsWire,
      # The architect's workshop publication runs Git in its face through the sandbox.
      Fleet.PodRepo,
      # Declare real dependencies even when variable-module seam calls hide them from Boundary.
      # These edges do not validate dynamic defaults; behaviour conformance tests do.
      Fleet.Forge,
      Fleet.Project,
      # The architects read the fleet's probes and order them (`probe_list`, `probe_order`).
      Fleet.Probe,
      ExMCP.ContentHelpers,
      ExMCP.DSL.Meta,
      ExMCP.DSL.Tool,
      ExMCP.Internal.StdioLoggerConfig,
      ExMCP.Protocol.RequestProcessor,
      ExMCP.Protocol.RequestTracker,
      ExMCP.Protocol.ResponseBuilder,
      ExMCP.Registry,
      ExMCP.Server,
      ExMCP.Server.Transport
    ],
    # The contribution sas's door of time 1, evaluated by `lcars contribute run` (Application).
    exports: [Supervisor, PodTools.ProjectContribute.Sas]
end
