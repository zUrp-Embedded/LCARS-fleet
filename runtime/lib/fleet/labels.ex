defmodule Fleet.Labels do
  use Boundary, deps: [], exports: []

  @moduledoc """
  Forge label protocol shared by Pilot and MCP through foundation. Names are protocol constants,
  not configuration. Derive consumer attributes here when compile-time values are needed:

      @in_flight_label Fleet.Labels.in_flight()

  Or call the functions directly. Families include flat locks (in-flight, arch/admin escalation),
  workflow position (wfmap/stage), destination, wait reason and visual type labels.
  type:* is presentation only, derived from destination so the UI agrees with routing.

  Forge.Client creates names containing / with exclusive: true; Gitea enforces the field,
  not the spelling alone. Labels created through other routes may lack exclusivity, and existing
  labels are not reconciled here. A colon in type:* keeps visual labels outside that convention.
  """

  @in_flight "lcars-in-flight"
  @awaits_arch "lcars-awaits-arch"
  @awaits_arch_redirect "lcars-awaits-arch-redirect"
  @awaits_toolchain "lcars-awaits-toolchain"
  @org_mandate "lcars-org-mandate"
  @org_campaign "lcars-org-campaign"
  # Wire enum, routing clause and forge label derive from one destination token.
  @destination_workshop_token "workshop"
  @destination_workshop "destination/" <> @destination_workshop_token

  @doc "\"Pod in flight\" lock: set BEFORE the spawn (anti double-spawn), lifted at end-of-step-run."
  @spec in_flight() :: String.t()
  def in_flight, do: @in_flight

  @doc "HUMAN lock: the issue awaits an action via the arch (escalate/halt/redirect verdict)."
  @spec awaits_arch() :: String.t()
  def awaits_arch, do: @awaits_arch

  @doc """
  Kind of an awaits-arch wait: the brief judge sent the brief back for rewriting. Set beside
  awaits_arch, drained with it; the architect's mandate is a rewrite, not an arbitration.
  """
  @spec awaits_arch_redirect() :: String.t()
  def awaits_arch_redirect, do: @awaits_arch_redirect

  @doc """
  Admin-approval lock for toolchain requests. Keep separate from awaits_arch: the architect
  cannot approve installs, and its escalation inbox must contain actions it can handle.
  The reconciler drains merged requests for redispatch and refusals back to the project's human.
  Closure without merge must be checked separately because it does not move the branch SHA.
  """
  @spec awaits_toolchain() :: String.t()
  def awaits_toolchain, do: @awaits_toolchain

  @doc """
  A mandate of the org (`Fleet.OrgMandate`): a ticket the org's lead (the fleet operator) opened in
  a member project. For the eye only — the provenance that routing reads is the body's marker.
  """
  @spec org_mandate() :: String.t()
  def org_mandate, do: @org_mandate

  @doc """
  A CAMPAIGN of the org: the ticket of a meta-project that groups the mandates of one pass
  (`Fleet.OrgMandate`). Not the eye's only: it rides the ticket's creation, and the dispatcher never
  engages a ticket that carries it — a campaign is followed, never worked.
  """
  @spec org_campaign() :: String.t()
  def org_campaign, do: @org_campaign

  @doc """
  Workshop destination input for a routeless issue: the poller selects the workshop card when
  burning its route. Afterwards wfmap/* owns routing; changing this marker does not reroute it.
  """
  @spec destination_workshop() :: String.t()
  def destination_workshop, do: @destination_workshop

  @doc """
  Workshop token shared by issue_create's wire enum, routing and destination label.
  """
  @spec destination_workshop_token() :: String.t()
  def destination_workshop_token, do: @destination_workshop_token

  @doc """
  Visual type derived from destination: type:workshop for workshop, type:feature otherwise.
  It informs the human and does not route work; derive it rather than posting an unrelated constant.
  """
  @spec type_for_destination(String.t() | nil) :: String.t()
  def type_for_destination(@destination_workshop_token), do: "type:workshop"
  def type_for_destination(_), do: "type:feature"

  # nil represents the fallback clause, whose visual type must also be seeded.
  @destinations [@destination_workshop_token, nil]

  @doc """
  Visual types to seed with their colour/description before use. Derived from the routing-to-type
  function so a rename cannot leave the real label lazily created with grey defaults.
  The labels.visual_types_derived contract checks destination coverage.
  """
  @spec visual_types() :: [String.t()]
  def visual_types, do: @destinations |> Enum.map(&type_for_destination/1) |> Enum.uniq()

  # wfmap names the map; stage tracks its step plus PR lifecycle states outside the map.
  @stage_prefix "stage/"
  @wfmap_prefix "wfmap/"
  @stage_review "review"
  @stage_merged "merged"
  @stage_retired "retired"
  @stage_explored "explored"

  @doc "Current-step scope prefix (stage/), created exclusive by Forge.Client."
  @spec stage_prefix() :: String.t()
  def stage_prefix, do: @stage_prefix

  @doc "Scoped prefix of the tracked map (`wfmap/`)."
  @spec wfmap_prefix() :: String.t()
  def wfmap_prefix, do: @wfmap_prefix

  @doc "PR LIFECYCLE step: the issue enters review (deliverable PR opened). Mechanism, not a map step."
  @spec stage_review() :: String.t()
  def stage_review, do: @stage_review

  @doc "PR LIFECYCLE step: the brick is merged (terminal). Mechanism, not a map step."
  @spec stage_merged() :: String.t()
  def stage_merged, do: @stage_merged

  @doc """
  Closure without delivery (superseded or abandoned), explicitly distinguished from merged.
  Forge.Client.close_issue/3 names the closure kind; correctly provisioned stage labels are exclusive.
  """
  @spec stage_retired() :: String.t()
  def stage_retired, do: @stage_retired

  @doc """
  Closure of an EXPLORATION (a card with `delivery: branch`): its delivery is kept on the ticket's
  branch, without a PR and without a merge. Neither a delivery (`merged`) nor an abandon
  (`retired`): no work may be chained on it as on a merge.
  """
  @spec stage_explored() :: String.t()
  def stage_explored, do: @stage_explored

  # Exclusivity replaces another wait when a new one is set. Callers must remove it on leaving
  # the wait entirely; setting nothing does not clear a stale label.
  @wait_prefix "wait/"

  @doc "Wait-reason scope prefix (wait/), created exclusive by Forge.Client."
  @spec wait_prefix() :: String.t()
  def wait_prefix, do: @wait_prefix

  @doc """
  Maps a dispatch skip reason to wait/*, or nil for the deliberate exclusions explained below.
  Unknown reasons raise so new states cannot silently disappear from the UI. Keep the producer/table
  coverage tests, including tuple-shaped reasons; each new nil needs a rationale.
  """
  @spec wait_for(term()) :: String.t() | nil
  def wait_for(:at_capacity), do: @wait_prefix <> "capacity"
  # Both capacity ceilings mean waiting for a seat; the skip reason retains the diagnostic detail.
  def wait_for(:role_at_capacity), do: @wait_prefix <> "capacity"
  def wait_for(:role_busy), do: @wait_prefix <> "role"

  # A failed refs/lcars/base refresh leaves the producer unready; retry before briefing on a stale base.
  def wait_for(:stale_base_unrefreshed), do: @wait_prefix <> "role"
  def wait_for(:draining), do: @wait_prefix <> "draining"
  def wait_for(:criterion_unavailable), do: @wait_prefix <> "criterion"
  def wait_for(:ci_pending), do: @wait_prefix <> "ci"
  # A declared blocker is still open: waiting for another ticket.
  def wait_for({:depends, _blocker}), do: @wait_prefix <> "depends"

  # Unreadable dependencies stop at the same gate; retain the failure detail in the skip reason.
  def wait_for({:depends_unreadable, _why}), do: @wait_prefix <> "depends"
  # CI read failures share the gate's wait label; logs/tallies distinguish the failed reads.
  def wait_for({:ci_head_unreadable, _why}), do: @wait_prefix <> "ci"
  def wait_for({:ci_unreadable, _why}), do: @wait_prefix <> "ci"
  def wait_for({:ci_red_marker_unreadable, _why}), do: @wait_prefix <> "ci"

  # An infrastructure red waits for its paced re-run (`Remediation.CiInfra`): for time, not for
  # a producer.
  def wait_for({:ci_red_infra_wait, _sha8}), do: @wait_prefix <> "ci"
  # Its re-run marker could not be posted, so the re-run was not made: retried next tick.
  def wait_for({:ci_red_infra_unmarked, _why}), do: @wait_prefix <> "ci"
  # A red whose `pull_request` run has not ended yet is not decided: waiting for the run, which
  # the forge bounds (`Remediation.ci_red_rework/4`).
  def wait_for({:ci_red_run_in_flight, _sha8}), do: @wait_prefix <> "ci"

  # An unreadable PR date also prevents the CI deadline from being evaluated.
  def wait_for({:ci_deadline_unreachable, _why}), do: @wait_prefix <> "ci"

  # The runner's activity could not be read: the queue rule cannot tell a stuck queue from a busy one.
  def wait_for({:ci_runner_unreadable, _why}), do: @wait_prefix <> "ci"

  # The forge reads the PR as not mergeable while its head holds its base (Gitea still re-checking,
  # or another refusal): no conflict pass, the merge is retried next tick. Visible, because a state
  # that never settles would otherwise wait in silence.
  def wait_for({:conflict_unconfirmed, _pr}), do: @wait_prefix <> "merge"

  # Arbitration cannot start without its budget marker; wait for the role and retry next tick.
  def wait_for({:verdict_marker_unposted, _why}), do: @wait_prefix <> "role"

  # Existing lock labels already explain these states.
  def wait_for(:in_flight), do: nil
  def wait_for(:awaits_arch), do: nil
  def wait_for(:awaits_toolchain), do: nil
  # A campaign of the org is followed, never worked: it waits for nothing.
  def wait_for(:org_campaign), do: nil
  # The open PR carries ongoing work, not a ticket waiting for dispatch.
  def wait_for(:pr_open), do: nil

  # Configuration failure has its own incident, not a wait label.
  def wait_for(:no_role), do: nil

  # Foreign PRs are outside fleet dispatch.
  def wait_for(:not_fleet_branch), do: nil

  # Who added the route's labels could not be read: the ticket waits for the forge, never
  # dispatched on a route the guard has not verified (`Fleet.Project.RouteGuard`).
  def wait_for({:route_unverified, _why}), do: @wait_prefix <> "route"

  # A route the guard did not follow was rewritten and said on the ticket, like onboarding a
  # transition consumed on the next tick.
  def wait_for(:route_rerouted), do: nil
  def wait_for(:route_restaged), do: nil

  # The same rewrite came back without the ticket advancing: the guard braked and posted the
  # awaits-arch label, which already says the wait (`Fleet.Project.RouteGuard.repair/7`).
  def wait_for(:route_braked), do: nil

  # Onboarding is a transition; merged/cancelled are terminal.
  def wait_for(:onboarded), do: nil
  def wait_for(:merged), do: nil
  def wait_for(:retired), do: nil
  def wait_for({:cancelled, _pr}), do: nil

  # These paths already post the awaits-arch escalation label; the issue itself is not resolved.
  def wait_for({:rework_exhausted_escalated, _pr}), do: nil
  def wait_for({:merge_blocked_escalated, _pr}), do: nil
  def wait_for({:publish_brake_escalated, _pr}), do: nil

  # A CI-red escalation parked behind an open blocker (`Remediation.ci_red_rework/4`): the forge
  # already carries its trace, the dependency the architect declared on the ticket.
  def wait_for({:ci_red_parked, _blocker}), do: nil

  # Provenance failure already has a forge trace.
  def wait_for({:head_read_failed, _why}), do: nil

  # Draft is a human decision, not fleet readiness. Both shapes stay silent pending user arbitration.
  def wait_for(:draft), do: nil
  def wait_for({:draft, _pr}), do: nil

  def wait_for(reason) do
    raise ArgumentError,
          "Fleet.Labels.wait_for/1: reason #{inspect(reason)} is absent from the BL-6-48 table. " <>
            "Add it with a label OR with an explicit nil AND its argument — a silent fallthrough " <>
            "is how a reason is born mute."
  end
end
