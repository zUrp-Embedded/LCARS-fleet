defmodule Fleet.Workflow do
  @moduledoc """
  Boundary for workflow loading/navigation, gate evaluation, briefs and git publication.
  Contracts live in the exported modules. Pilot's GatekeeperEscalation spawns the gatekeeper
  as a per-project judge; this boundary does not host a resident gatekeeper singleton.
  """

  use Boundary,
    deps: [
      Fleet.Slug,
      Fleet.EnvParse,
      Fleet.GitRef,
      Fleet.Layout,
      Fleet.Catalogue,
      Fleet.Event,
      Fleet.SchemaCache,
      Fleet.CapProfile,
      Fleet.Spawner,
      Fleet.Credentials,
      Fleet.PodRepo,
      Fleet.EventRouter,
      Fleet.TaskQueue,
      # The severity order the verdict floor of a card with a jury is read on (CatalogueGuards).
      Fleet.FindingsWire
    ],
    exports: [
      GateBrief,
      Loader,
      Gates,
      # Shared card-to-role check for boot and catalogue installation.
      CardRoles,
      CatalogueGuards,
      # BL-6-59: filesystem facts are derived before invoking pure Gates evaluation.
      StepOutputs,
      # BL-6-43: Pilot reads provenance refs through the same authority that builds them.
      Git,
      GateDecision,
      BriefArtifact,
      Provenance,
      Provenance.Verifier,
      BriefTemplate,
      # The runtime's own description of what it enforces, appended to every order.
      ContractFloor,
      # Pilot emitters use the domain's summary/pointer representation for committed objects.
      Pinning,
      # The architect's arbitrations in ops: MCP archives one and checks the last, Pilot hands them.
      Arbitration,
      # The architect's instruction when it sends a PR back: MCP archives it, Pilot serves it.
      ArchReworkInstruction,
      # A producer's delivery note and reason for blocking: Pilot archives them, then shows them.
      ProducerWord,
      # MCP user lots share the publication gate (ancestry, commit identity and secret scan).
      Deliverable,
      # The workshop scratchpad's notes: one system commit on the forge's tip, pushed alone.
      ForgeNote,
      # CI-11: Pilot supervises this serializer; OpsObject remains the domain's internal engine.
      OpsObjectSync,
      # An architect's per-ticket card choice: MCP validates and records it, Pilot honours it.
      CardChoice,
      # The doc card's bound: Project reads it, MCP requires it, Pilot judges deliveries and merges.
      DocBound
    ]
end
