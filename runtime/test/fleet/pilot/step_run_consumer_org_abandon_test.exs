defmodule Fleet.Pilot.StepRunConsumerOrgAbandonTest do
  @moduledoc """
  A judge's abandon on an org MANDATE (lot 3): the news goes to the org's LEAD (the fleet operator's
  permanent pod), which re-issues it, never to the member's architect, told to rewrite a brief that
  is the org's. The member's own
  tickets, and everything while routing is off, go to the project's architect as before.
  """
  # Serial: switches and the issue reader are node-global configuration.
  use ExUnit.Case, async: false

  alias Fleet.Pilot.StepRunConsumer
  alias Fleet.TestEnv

  @moduletag :tmp_dir

  @arch_trace "**Architecte** (auteur du brief) — brief ABANDONNÉ par le juge. constat"

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "projects")
    for p <- ~w(site basilisk), do: File.mkdir_p!(Path.join(root, p))

    Fleet.Support.OrgFixture.declare!(root, meta: "site", members: ~w(basilisk))

    TestEnv.put_env_restoring(:lcars_fleet, :project_org_code_root, root)
    TestEnv.put_env_restoring(:lcars_fleet, :project_org_enabled, true)
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_org_mandates, true)
    TestEnv.put_env_restoring(:lcars_fleet, :pilot_org_mandate_routing, true)

    TestEnv.put_env_restoring(:lcars_fleet, :pilot_arch_wake_issue_reader, fn
      "fleet/basilisk", 5 ->
        {:ok, %{"body" => "brief\n" <> Fleet.OrgMandate.marker("fleet/site", nil)}}

      "fleet/basilisk", 9 ->
        {:error, :timeout}

      _repo, _n ->
        {:ok, %{"body" => "an ordinary ticket"}}
    end)

    :ok
  end

  test "an abandoned mandate is told to the org's lead, to re-issue there" do
    lead = Fleet.Spawner.PermanentBoot.pod_id_for("starfleet")

    assert {{:pod, ^lead}, notice} =
             StepRunConsumer.abandon_notice("fleet/basilisk", 5, "constat", @arch_trace)

    assert notice =~ "le MANDAT `fleet/basilisk#5` a été ABANDONNÉ"
    assert notice =~ "`org_issue_create` vers `fleet/basilisk`"
    refute notice =~ "re-crée un brief"
  end

  # Revue 2026-10-08 : provenance illisible, le membre était invité à réécrire le brief.
  test "a provenance that cannot be read: the project's architect, told not to re-issue it" do
    assert {{:architect, "fleet/basilisk"}, notice} =
             StepRunConsumer.abandon_notice("fleet/basilisk", 9, "constat", @arch_trace)

    assert notice =~ "ABANDONNÉ"
    assert notice =~ "peut-être un MANDAT de ton org"
    refute notice =~ "re-crée un brief"
  end

  test "the member's own ticket, and routing off: the project's architect, the same words" do
    assert {{:architect, "fleet/basilisk"}, @arch_trace} =
             StepRunConsumer.abandon_notice("fleet/basilisk", 7, "constat", @arch_trace)

    Application.put_env(:lcars_fleet, :pilot_org_mandate_routing, false)

    assert {{:architect, "fleet/basilisk"}, @arch_trace} =
             StepRunConsumer.abandon_notice("fleet/basilisk", 5, "constat", @arch_trace)
  end
end
