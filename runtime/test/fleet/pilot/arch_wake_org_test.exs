defmodule Fleet.Pilot.ArchWakeOrgTest do
  @moduledoc """
  Who arbitrates a waiting ticket, once org mandates route (lot 3): a MANDATE of an org wakes the
  org's LEAD (the fleet operator, `permanent-<onboarder role>`), with the member's ticket named —
  the site's own architect included, when the mandate is the site's; the member's own tickets wake
  the member's architect as before. Off, nothing is read and nothing changes. A ticket that cannot be
  read is not offered (never the member's architect on a mandate). Real org declarations, injected
  issue reader and queue.
  """
  # Serial: switches, reader and fetch overrides are node-global configuration.
  use ExUnit.Case, async: false

  alias Fleet.Pilot.ArchWake
  alias Fleet.Project.Architect
  alias Fleet.TestEnv

  @moduletag :tmp_dir

  defmodule CapturingQueue do
    def pod_status(_pod_id), do: {:ok, :free}

    def enqueue(pod_id, attrs) do
      send(self(), {:mandate, pod_id, attrs})
      {:ok, :enqueued}
    end
  end

  defmodule OkSpawner do
    def wake_pod(_pod_id), do: :ok
  end

  @mandate_body "Fiche unifiée.\n\n---\nMandat de l'org.\n" <>
                  "<!-- lcars:org-mandate meta=fleet/site parent=12 -->"

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "projects")
    for p <- ~w(site basilisk unicorn), do: File.mkdir_p!(Path.join(root, p))

    Fleet.Support.OrgFixture.declare!(root, meta: "site", members: ~w(basilisk unicorn))

    TestEnv.put_env_restoring(:lcars_fleet, :project_org_code_root, root)
    TestEnv.put_env_restoring(:lcars_fleet, :project_org_enabled, true)
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_org_mandates, true)
    TestEnv.put_env_restoring(:lcars_fleet, :pilot_org_mandate_routing, true)

    TestEnv.put_env_restoring(:lcars_fleet, :pilot_arch_deliverable_fetch, fn _r, _n ->
      {:ok, []}
    end)

    test_pid = self()

    TestEnv.put_env_restoring(:lcars_fleet, :pilot_arch_wake_issue_reader, fn repo, n ->
      send(test_pid, {:read, repo, n})

      case {repo, n} do
        {"fleet/basilisk", 5} ->
          {:ok, %{"body" => @mandate_body}}

        {"fleet/basilisk", 9} ->
          {:error, :forge_unreachable}

        # a provenance naming a meta-project that is not the org's
        {"fleet/basilisk", 6} ->
          {:ok, %{"body" => String.replace(@mandate_body, "fleet/site", "fleet/other")}}

        {"fleet/kraken", 3} ->
          {:ok, %{"body" => @mandate_body}}

        _ ->
          {:ok, %{"body" => "an ordinary ticket"}}
      end
    end)

    :ok
  end

  @lead Fleet.Spawner.PermanentBoot.pod_id_for("starfleet")

  defp offer(awaits),
    do:
      ArchWake.offer_then_wake(CapturingQueue, OkSpawner, awaits, "test",
        ensure: fn repo, _opts ->
          send(self(), {:ensured, repo})
          {:ok, "pod"}
        end
      )

  test "a waiting mandate wakes the org's lead, the member's ticket named" do
    assert :offered = offer({"fleet/basilisk", 5})

    assert_received {:mandate, @lead, attrs}
    # the resolution drains the MEMBER's ticket
    assert attrs.metadata == %{"awaits_arch" => true, "repo" => "fleet/basilisk", "number" => 5}
    assert attrs.role == "starfleet"
    assert attrs.brief =~ "escalade sur un MANDAT de l'org, `fleet/basilisk#5`"
    assert attrs.brief =~ "org_issue_get"
    assert attrs.brief =~ "`org_issue_retire`, target `fleet/basilisk`, number 5"
    assert attrs.brief =~ "fleet_ci_runs"
    refute attrs.brief =~ "de ton projet"
    # not one of a project's tickets: no `issue-<n>` to bind it to some project's #5
    assert attrs.issue_id == "mandate-basilisk-5"
    # a permanent pod is the warden's to keep: no architect ensured for it
    refute_received {:ensured, _}
  end

  # ⚖ capitaine, 2026-10-10 : le site est un membre comme un autre ; son architecte ne réécrit pas
  # davantage la norme de l'org qu'un autre.
  test "a mandate in the org's site goes to the lead too, never to the site's architect" do
    TestEnv.put_env_restoring(:lcars_fleet, :pilot_arch_wake_issue_reader, fn
      "fleet/site", 4 -> {:ok, %{"body" => @mandate_body}}
      _repo, _n -> {:ok, %{"body" => "an ordinary ticket"}}
    end)

    assert :offered = offer({"fleet/site", 4})
    assert_received {:mandate, @lead, %{issue_id: "mandate-site-4"}}

    assert :offered = offer({"fleet/site", 2})
    assert_received {:mandate, pod_id, %{issue_id: "issue-2"}}
    assert pod_id == Architect.pod_id_for("fleet/site")
  end

  test "a brief sent back on a mandate goes to the org's lead too, to be rewritten there" do
    assert :offered = offer({"fleet/basilisk", 5, :brief_redirect})
    assert_received {:mandate, @lead, attrs}
    assert attrs.brief =~ "Le juge du brief renvoie un MANDAT de l'org, `fleet/basilisk#5`"
    assert attrs.brief =~ "`org_issue_create` vers `fleet/basilisk` avec `supersedes: 5`"
  end

  test "the member's own ticket still wakes the member's architect" do
    assert :offered = offer({"fleet/basilisk", 7})
    assert_received {:mandate, pod_id, attrs}
    assert pod_id == Architect.pod_id_for("fleet/basilisk")
    assert attrs.brief =~ "escalade sur l'issue `#7` de ton projet"
    assert attrs.issue_id == "issue-7"
  end

  test "a mandate and an own ticket waiting together: each architect gets its own" do
    assert :offered = offer(MapSet.new([{"fleet/basilisk", 5}, {"fleet/basilisk", 7}]))

    assert_received {:mandate, @lead, %{metadata: %{"number" => 5}}}
    assert_received {:mandate, basilisk_pod, %{metadata: %{"number" => 7}}}
    assert basilisk_pod == Architect.pod_id_for("fleet/basilisk")
  end

  test "mandates of several members wait for ONE lead: the smallest first, the others behind" do
    TestEnv.put_env_restoring(:lcars_fleet, :pilot_arch_wake_issue_reader, fn
      _repo, n when n in [5, 6] -> {:ok, %{"body" => @mandate_body}}
      _repo, _n -> {:ok, %{"body" => "an ordinary ticket"}}
    end)

    assert :offered = offer(MapSet.new([{"fleet/unicorn", 6}, {"Fleet/basilisk", 5}]))

    assert_received {:mandate, @lead, attrs}
    assert attrs.metadata["repo"] == "Fleet/basilisk"
    assert attrs.brief =~ "En attente derrière celle-ci : fleet/unicorn#6"
    assert attrs.brief =~ "`org_issue_get` pour les lire"
    refute attrs.brief =~ "escalation_list"
    refute_received {:mandate, _, _}
  end

  # Revue 2026-10-08 : chaque ticket en attente de la fleet coûtait une lecture forge par tick,
  # dépôt membre ou non ; un hoquet de forge privait de réveil un dépôt sans org.
  test "a repository no org claims: its own architect, nothing read" do
    assert :offered = offer({"fleet/kraken", 3})
    refute_received {:read, _, _}
    assert_received {:mandate, pod_id, _}
    assert pod_id == Architect.pod_id_for("fleet/kraken")
  end

  test "a provenance naming another meta-project than the org's: an ordinary ticket" do
    assert :offered = offer({"fleet/basilisk", 6})
    assert_received {:mandate, pod_id, _}
    assert pod_id == Architect.pod_id_for("fleet/basilisk")
  end

  # Revue 2026-10-08 : une org illisible se lisait « aucune org » — le mandat allait au membre.
  test "the org unreadable: a mandate waits, the member's own tickets do not", %{tmp_dir: tmp} do
    File.write!(
      Path.join([tmp, "projects", "site", ".lcars.json"]),
      ~s({"upstream": "https://github.com/zUrp/zUrp.github.io", "org": {"own)
    )

    assert offer({"fleet/basilisk", 5}) == nil
    refute_received {:mandate, _, _}

    assert :offered = offer({"fleet/basilisk", 7})
    assert_received {:mandate, pod_id, _}
    assert pod_id == Architect.pod_id_for("fleet/basilisk")
  end

  test "a ticket that cannot be read is not offered this time — never to the member's architect" do
    assert offer({"fleet/basilisk", 9}) == nil
    refute_received {:mandate, _, _}
  end

  test "routing off: nothing is read, the repository's architect, as before" do
    Application.put_env(:lcars_fleet, :pilot_org_mandate_routing, false)

    assert :offered = offer({"fleet/basilisk", 5})
    refute_received {:read, _, _}
    assert_received {:mandate, pod_id, _}
    assert pod_id == Architect.pod_id_for("fleet/basilisk")
  end

  test "the mandates lot off: routing stands on it, the same" do
    Application.put_env(:lcars_fleet, :mcp_org_mandates, false)

    assert :offered = offer({"fleet/basilisk", 5})
    refute_received {:read, _, _}
    assert_received {:mandate, pod_id, _}
    assert pod_id == Architect.pod_id_for("fleet/basilisk")
  end

  test "the org lot off: the same" do
    Application.put_env(:lcars_fleet, :project_org_enabled, false)

    assert :offered = offer({"fleet/basilisk", 5})
    refute_received {:read, _, _}
    assert_received {:mandate, pod_id, _}
    assert pod_id == Architect.pod_id_for("fleet/basilisk")
  end
end
