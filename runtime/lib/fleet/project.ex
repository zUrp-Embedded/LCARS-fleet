defmodule Fleet.Project do
  @moduledoc """
  Project lifecycle boundary: onboarding, declarations, project roles, architect
  identity and host worktree maintenance. These imperative operations are shared
  by MCP callers and the reactive Pilot rail.

  Roles and Declaration refer to each other and remain within this boundary.
  MCP's :mcp_project_onboard override is a test seam governed by its delegation
  behaviour; ordinary calls use the declared Fleet.Project dependency.
  """

  # Keep lifecycle dependencies explicit for compile-time boundary checks.
  use Boundary,
    deps: [
      Fleet.Slug,
      Fleet.EnvParse,
      Fleet.GitRef,
      Fleet.Opts,
      Fleet.Labels,
      # The system repository address names the system org — a name no project may carry.
      Fleet.Toolchain,
      Fleet.Layout,
      Fleet.Catalogue,
      Fleet.Event,
      Fleet.SchemaCache,
      Fleet.EventRouter,
      Fleet.CapProfile,
      Fleet.Credentials,
      Fleet.Spawner,
      Fleet.Workflow,
      # Git in the workshop face runs in its sandbox, the forge brought in from a quarantine.
      Fleet.PodRepo,
      Fleet.Forge,
      Fleet.ReceptionFilter,
      # The adoption gate finds instruction material without following a link.
      Fleet.HarnessMaterial,
      Fleet.Conflict,
      # Release entry points share stdout/error handling with other release doors.
      Fleet.ReleaseDoor
    ],
    exports: [
      Onboard,
      Onboard.Scaffold,
      Roles,
      # The one check every reader of an issue's route passes (Pilot and MCP readers).
      RouteGuard,
      Declaration,
      Org,
      Architect,
      # A read copy of an upstream ref in the workshop face, for the fleet operator (FleetOps).
      UpstreamSnapshot,
      # A read copy of a closed exploration's kept branch, for the project's architect.
      ExplorationSnapshot,
      WorktreeSync,
      GitOps
    ]
end
