defmodule Fleet.Pilot.OrgCampaignsTest do
  @moduledoc """
  Lot 4 on the pilot side: a mandate delivered is said on its campaign and told to the org's
  lead (the fleet operator's permanent pod); once every mandate the campaign lists is closed, that
  is said too, once per set — the campaign is closed by the org's lead, never here. A ticket that is no mandate of an open
  campaign changes nothing. Real org declarations, injected forge and notify.
  """
  # Serial: switches and the org's code root are node-global configuration.
  use ExUnit.Case, async: false

  alias Fleet.OrgMandate
  alias Fleet.Pilot.OrgCampaigns
  alias Fleet.TestEnv

  @moduletag :tmp_dir

  defmodule Forge do
    def get_issue("fleet/site", 12, _opts), do: {:ok, Process.get(:campaign)}

    def get_issue(repo, n, _opts) do
      case Map.get(Process.get(:issues, %{}), {repo, n}) do
        nil -> {:error, :not_found}
        i -> {:ok, i}
      end
    end

    def list_comments(repo, n, _opts),
      do: {:ok, Map.get(Process.get(:comments, %{}), {repo, n}, [])}

    def post_comment(repo, n, body, opts) do
      send(self(), {:post_comment, repo, n, body, opts})
      {:ok, %{}}
    end

    def close_issue(repo, n, opts) do
      send(self(), {:close_issue, repo, n, opts})
      {:ok, :closed}
    end
  end

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "projects")
    for p <- ~w(site basilisk unicorn), do: File.mkdir_p!(Path.join(root, p))

    Fleet.Support.OrgFixture.declare!(root, meta: "site", members: ~w(basilisk unicorn))

    for {k, v} <- [
          project_org_code_root: root,
          project_org_enabled: true,
          mcp_org_mandates: true,
          pilot_org_mandate_routing: true,
          pilot_org_campaigns: true
        ],
        do: TestEnv.put_env_restoring(:lcars_fleet, k, v)

    test_pid = self()

    state = %{
      forge: Forge,
      notify: fn pod_id, msg -> send(test_pid, {:notify, pod_id, msg}) end
    }

    Process.put(:campaign, %{"state" => "open", "labels" => [%{"name" => "lcars-org-campaign"}]})

    Process.put(:comments, %{
      {"fleet/site", 12} => [
        %{"body" => OrgMandate.entry_marker("fleet/basilisk", 5)},
        %{"body" => OrgMandate.entry_marker("fleet/unicorn", 8)}
      ]
    })

    {:ok, state: state}
  end

  defp mandate(state, labels) do
    %{
      "state" => state,
      "body" => "brief\n" <> OrgMandate.marker("fleet/site", 12),
      "labels" => Enum.map(labels, &%{"name" => &1})
    }
  end

  test "a mandate delivered is said on its campaign and told to the org's lead", c do
    Process.put(:issues, %{
      {"fleet/basilisk", 5} => mandate("closed", ["stage/merged"]),
      {"fleet/unicorn", 8} => mandate("open", [])
    })

    assert :ok = OrgCampaigns.arrived("fleet/basilisk", 5, c.state)
    assert_received {:post_comment, "fleet/site", 12, said, []}
    assert said =~ "Mandat `fleet/basilisk#5` LIVRÉ"
    assert_received {:notify, pod_id, msg}
    assert pod_id == Fleet.Spawner.PermanentBoot.pod_id_for("starfleet")
    assert msg =~ "campagne #12"
    # one still open: the campaign stays
    refute_received {:close_issue, _, _, _}
  end

  # Revue 2026-10-08 : la campagne se fermait dès que les mandats listés À CE JOUR étaient arrivés
  # — une campagne émise un mandat à la fois se fermait au premier.
  test "every mandate issued so far landed: said once per set, the campaign left open", c do
    Process.put(:issues, %{
      {"fleet/basilisk", 5} => mandate("closed", ["stage/merged"]),
      {"fleet/unicorn", 8} => mandate("closed", ["stage/retired"])
    })

    assert :ok = OrgCampaigns.arrived("fleet/basilisk", 5, c.state)
    assert_received {:post_comment, "fleet/site", 12, _said, []}
    assert_received {:post_comment, "fleet/site", 12, summary, opts}
    assert summary =~ "Tous les mandats émis à ce jour sont arrivés"
    assert summary =~ "`fleet/basilisk#5` — merged"
    assert summary =~ "`fleet/unicorn#8` — retired"
    assert summary =~ "org_campaign_close"
    assert opts[:dedup_signature] == "[campaign-landed:12:2]"
    refute_received {:close_issue, _, _, _}
  end

  # Revue 2026-10-08 : un mandat créé campagnes éteintes nomme un `campaign` non vérifié.
  test "a mandate naming a ticket that is no open campaign: nothing written there", c do
    Process.put(:issues, %{{"fleet/basilisk", 5} => mandate("closed", ["stage/merged"])})

    for campaign <- [
          %{"state" => "open", "labels" => []},
          %{"state" => "closed", "labels" => [%{"name" => "lcars-org-campaign"}]}
        ] do
      Process.put(:campaign, campaign)
      assert :none = OrgCampaigns.arrived("fleet/basilisk", 5, c.state)
    end

    refute_received {:post_comment, _, _, _, _}
    refute_received {:notify, _, _}
  end

  test "what it meets never takes the rail down: logged, the event dropped", c do
    Process.put(:issues, %{{"fleet/basilisk", 5} => mandate("closed", ["stage/merged"])})
    Process.put(:campaign, :not_a_map)

    ev = %Fleet.Event{
      source: :pilot,
      timestamp: DateTime.utc_now(),
      type: :"step.unlocked",
      payload: %{"repo" => "fleet/basilisk", "number" => 5, "milestone" => "delivered"}
    }

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:noreply, _} = OrgCampaigns.handle_info(ev, c.state)
      end)

    assert log =~ "NOT followed"
  end

  test "no mandate of a campaign: nothing said, nothing told", c do
    Process.put(:issues, %{
      {"fleet/basilisk", 7} => %{"state" => "closed", "body" => "an ordinary ticket"},
      {"fleet/basilisk", 4} => %{
        "state" => "closed",
        "body" => "brief\n" <> OrgMandate.marker("fleet/site", nil)
      }
    })

    assert :none = OrgCampaigns.arrived("fleet/basilisk", 7, c.state)
    assert :none = OrgCampaigns.arrived("fleet/basilisk", 4, c.state)
    # a repository in no org is not even read
    assert :none = OrgCampaigns.arrived("fleet/kraken", 1, c.state)
    refute_received {:post_comment, _, _, _, _}
    refute_received {:notify, _, _}
  end

  test "off: the bus event changes nothing", c do
    Application.put_env(:lcars_fleet, :pilot_org_campaigns, false)
    Process.put(:issues, %{{"fleet/basilisk", 5} => mandate("closed", ["stage/merged"])})

    ev = %Fleet.Event{
      source: :pilot,
      timestamp: DateTime.utc_now(),
      type: :"step.unlocked",
      payload: %{"repo" => "fleet/basilisk", "number" => 5, "milestone" => "delivered"}
    }

    assert {:noreply, _} = OrgCampaigns.handle_info(ev, c.state)
    refute_received {:post_comment, _, _, _, _}
  end
end
