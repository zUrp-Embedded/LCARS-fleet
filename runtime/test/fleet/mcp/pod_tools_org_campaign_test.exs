defmodule Fleet.MCP.PodToolsOrgCampaignTest do
  @moduledoc """
  Lot 4 on the MCP side: the meta-project's architect opens a CAMPAIGN (a ticket labelled at its
  creation, never worked), its mandates are listed on it as they are issued, and its state reads
  from the forge — each listed mandate checked against the mandate itself. Off, nothing of it.
  Injected forge, real org declarations.
  """
  # Serial: switches, resolver and forge client are node-global configuration.
  use ExUnit.Case, async: false

  alias Fleet.MCP.PodTools
  alias Fleet.OrgMandate
  alias Fleet.TestEnv

  @moduletag :tmp_dir

  @label_id 4242

  # Issues per {repo, n} and comments per {repo, n} come from the test process.
  defmodule CampaignForge do
    defp issue(repo, n), do: Map.get(Process.get(:issues, %{}), {repo, n})

    def get_issue(repo, n, _opts) do
      case issue(repo, n) do
        nil -> {:error, :not_found}
        i -> {:ok, i}
      end
    end

    def list_comments(repo, n, _opts),
      do: {:ok, Map.get(Process.get(:comments, %{}), {repo, n}, [])}

    def escalation_verdict(_repo, _n, _opts), do: {:ok, nil}

    def post_comment(repo, n, body, opts) do
      send(self(), {:post_comment, repo, n, body, opts})
      {:ok, %{}}
    end

    def ensure_label(repo, name, _opts) do
      send(self(), {:ensure_label, repo, name})
      :ok
    end

    def repo_label_id(_repo, "lcars-org-campaign", _opts), do: {:ok, 4242}
    def repo_label_id(_repo, name, _opts), do: {:ok, :erlang.phash2(name, 10_000)}

    def create_issue(repo, title, body, opts) do
      send(self(), {:create_issue, repo, title, body, opts})
      {:ok, 40}
    end

    def add_label(_repo, _n, _label, _opts), do: {:ok, :added}

    def close_issue(repo, n, opts) do
      send(self(), {:close_issue, repo, n, opts})
      {:ok, :closed}
    end

    def list_open_issues(_repo, _opts), do: {:ok, []}
    def list_pulls(_repo, _opts), do: {:ok, []}
    def parse_feature_branch(_head), do: :error
    def get_route(_r, _n, _o), do: :none

    def pr_review_state(_repo, _index, _opts),
      do: {:ok, %{verdicts: %{}, reviewers: [], outcome: :no_jury}}

    def merged_pr_of_issue(_repo, _n, _opts), do: :none
    def close_pr(_repo, _index, _opts), do: {:ok, :closed}
    def list_branches(_repo, _opts), do: {:ok, []}
    def delete_branch(_repo, _branch, _opts), do: :ok
    def issue_dependencies(_repo, _n, _opts), do: {:ok, []}
    def issue_blocks(_repo, _n, _opts), do: {:ok, []}
    def add_issue_dependency(_repo, _n, _b, _opts), do: {:ok, %{}}
    def remove_issue_dependency(_repo, _n, _b, _opts), do: {:ok, %{}}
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
          pilot_org_campaigns: true,
          mcp_forge_client: CampaignForge,
          credentials_role_tokens_dir: tmp,
          mcp_brief_ops_root: Path.join(tmp, "ops")
        ],
        do: TestEnv.put_env_restoring(:lcars_fleet, k, v)

    TestEnv.put_role_token!("architect", "ARCH_TOKEN\n")

    # the org's lead: the fleet operator, bound to no project
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _pod_id ->
      {:ok, %{role: "starfleet"}}
    end)

    campaign = %{
      "state" => "open",
      "title" => "Fiches",
      "labels" => [%{"name" => "lcars-org-campaign"}]
    }

    Process.put(:issues, %{
      {"fleet/site", 12} => campaign,
      {"fleet/site", 13} => %{"state" => "open", "labels" => []}
    })

    :ok
  end

  defp call(tool, args),
    do:
      PodTools.handle_tool_call(tool, args, %{pod_id: "pod-#{System.unique_integer([:positive])}"})

  defp mandate(campaign) do
    call("org_issue_create", %{
      "target" => "fleet/basilisk",
      "title" => "Fiche",
      "brief" => "La fiche, telle quelle.",
      "criteria" => "La fiche est celle donnée.",
      "campaign" => campaign
    })
  end

  defp mandate_issue(meta, parent, state, labels) do
    %{
      "state" => state,
      "title" => "Fiche",
      "body" => "brief\n" <> OrgMandate.marker(meta, parent),
      "labels" => Enum.map(labels, &%{"name" => &1})
    }
  end

  test "a campaign is opened labelled AT its creation: the poller never sees it unlabelled" do
    assert {:ok, %{content: [%{"text" => txt}]}, _} =
             call("org_campaign_open", %{
               "org" => "zurp",
               "title" => "Fiches",
               "summary" => "Unifier les fiches."
             })

    assert_received {:ensure_label, "fleet/site", "lcars-org-campaign"}
    assert_received {:create_issue, "fleet/site", "Fiches", body, opts}
    assert @label_id in opts[:labels]
    # the system's identity: the lead holds no forge account
    refute Keyword.has_key?(opts, :token)
    assert body =~ "Unifier les fiches."
    assert {:ok, %{"status" => "campaign_opened", "campaign" => 40}} = Jason.decode(txt)
  end

  test "a mandate of a campaign is listed on it, in the system's line" do
    assert {:ok, _, _} = mandate(12)
    assert_received {:create_issue, "fleet/basilisk", "Fiche", _body, _}
    assert_received {:post_comment, "fleet/site", 12, line, opts}
    assert OrgMandate.entries(line) == [{"fleet/basilisk", 40}]
    # the system's word, not the architect's
    assert opts == []
  end

  test "a campaign that is no campaign, or a closed one, takes no mandate" do
    assert {:error, {:not_a_campaign, 13}, _} = mandate(13)

    Process.put(:issues, %{
      {"fleet/site", 12} => %{
        "state" => "closed",
        "labels" => [%{"name" => "lcars-org-campaign"}]
      }
    })

    assert {:error, {:campaign_closed, 12}, _} = mandate(12)
    refute_received {:create_issue, _, _, _, _}
  end

  test "the status reads each listed mandate; a line naming no mandate of it is dropped" do
    entry = fn repo, n -> %{"body" => "Mandat émis\n" <> OrgMandate.entry_marker(repo, n)} end

    Process.put(:comments, %{
      {"fleet/site", 12} => [
        entry.("fleet/basilisk", 5),
        entry.("fleet/unicorn", 8),
        # copied by hand: an ordinary ticket, and another campaign's mandate
        entry.("fleet/basilisk", 6),
        entry.("fleet/unicorn", 9)
      ]
    })

    Process.put(
      :issues,
      Map.merge(Process.get(:issues), %{
        {"fleet/basilisk", 5} => mandate_issue("fleet/site", 12, "closed", ["stage/merged"]),
        {"fleet/unicorn", 8} => mandate_issue("fleet/site", 12, "open", ["lcars-awaits-arch"]),
        {"fleet/basilisk", 6} => %{
          "state" => "open",
          "body" => "an ordinary ticket",
          "labels" => []
        },
        {"fleet/unicorn", 9} => mandate_issue("fleet/site", 99, "open", [])
      })
    )

    assert {:ok, %{content: [%{"text" => txt}]}, _} =
             call("org_campaign_status", %{"org" => "zUrp", "campaign" => 12})

    assert %{"done" => false, "mandates" => mandates} = Jason.decode!(txt)

    assert Enum.map(mandates, &{&1["repo"], &1["issue"], &1["outcome"]}) == [
             {"fleet/basilisk", 5, "merged"},
             {"fleet/unicorn", 8, "awaits_org"}
           ]
  end

  test "the org's lead closes a campaign; closing a closed one changes nothing" do
    assert {:ok, %{content: [%{"text" => txt}]}, _} =
             call("org_campaign_close", %{"org" => "zUrp", "campaign" => 12})

    assert %{"closed" => true} = Jason.decode!(txt)
    assert_received {:close_issue, "fleet/site", 12, closure: :marker}

    assert {:error, {:not_a_campaign, 13}, _} =
             call("org_campaign_close", %{"org" => "zUrp", "campaign" => 13})

    Process.put(:issues, %{
      {"fleet/site", 12} => %{
        "state" => "closed",
        "labels" => [%{"name" => "lcars-org-campaign"}]
      }
    })

    assert {:ok, %{content: [%{"text" => again}]}, _} =
             call("org_campaign_close", %{"org" => "zUrp", "campaign" => 12})

    assert %{"idempotent" => true} = Jason.decode!(again)
    refute_received {:close_issue, _, _, _}
  end

  test "off: no campaign is opened, a mandate's campaign is recorded and nothing more" do
    Application.put_env(:lcars_fleet, :pilot_org_campaigns, false)

    assert {:error, :org_campaigns_disabled, _} =
             call("org_campaign_open", %{"org" => "zUrp", "title" => "t", "summary" => "s"})

    assert {:ok, _, _} = mandate(13)
    assert_received {:create_issue, "fleet/basilisk", _, body, _}
    assert {:ok, %{parent: 13}} = OrgMandate.parse(body)
    refute_received {:post_comment, _, _, _, _}
  end

  test "a campaign names its org; one this machine does not charter is refused" do
    assert {:error, {:no_such_org, "other"}, _} =
             call("org_campaign_open", %{"org" => "other", "title" => "t", "summary" => "s"})

    assert {:error, :invalid_arguments, _} =
             call("org_campaign_status", %{"campaign" => 12})

    refute_received {:create_issue, _, _, _, _}
  end

  test "an architect, the site's included, opens no campaign" do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _pod_id ->
      {:ok, %{role: "architect", repo: "fleet/site"}}
    end)

    assert {:error, :forbidden_not_onboarder, _} =
             call("org_campaign_open", %{"org" => "zUrp", "title" => "t", "summary" => "s"})
  end

  # Revue hostile 2026-10-10 : les campagnes vivent dans le site ; son architecte, un architecte
  # parmi d'autres depuis que starfleet mène l'org, pouvait les retirer ou les remplacer.
  test "the site's architect neither retires nor replaces a campaign of the org" do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _pod_id ->
      {:ok, %{role: "architect", repo: "fleet/site"}}
    end)

    assert {:error, {:org_campaign, 12}, _} =
             call("issue_retire", %{"number" => 12, "reason" => "je range"})

    assert {:error, {:org_campaign, 12}, _} =
             call("issue_create", %{
               "title" => "t",
               "brief" => "b",
               "criteria" => "c",
               "supersedes" => 12
             })

    refute_received {:close_issue, _, _, _}
  end
end
