defmodule Fleet.MCP.PodToolsOrgMandateTest do
  @moduledoc """
  `org_issue_create`: the org's LEAD (the fleet operator, `:onboarder`) opens a MANDATE in a member
  project, under the system identity. Off by default; refused for any other role (an architect,
  the site's included), a repository that is no org's member, a mandate without criteria. The ticket lands in the TARGET, carries its provenance in its body (written at
  creation) and the label; `issue_create` is untouched. Injected forge, real org declarations.
  """
  # Serial: the switches, the resolver and the forge client are node-global configuration.
  use ExUnit.Case, async: false

  alias Fleet.MCP.PodTools
  alias Fleet.TestEnv

  @moduletag :tmp_dir

  defmodule MandateForge do
    def repo_label_id(_repo, name, _opts), do: {:ok, :erlang.phash2(name, 10_000)}

    def create_issue(repo, title, body, opts) do
      send(self(), {:create_issue, repo, title, body, opts})
      {:ok, 31}
    end

    def add_label(repo, n, label, opts) do
      send(self(), {:add_label, repo, n, label, opts})
      {:ok, :added}
    end

    def list_open_issues(_repo, _opts), do: {:ok, Process.get(:open_issues, [])}
    def get_issue(_repo, _number, _opts), do: {:ok, %{"state" => "open"}}
    def list_pulls(_repo, _opts), do: {:ok, []}
    def parse_feature_branch(_head), do: :error
    def get_route(_r, _n, _o), do: :none

    def pr_review_state(_repo, _index, _opts),
      do: {:ok, %{verdicts: %{}, reviewers: [], outcome: :no_jury}}

    def merged_pr_of_issue(_repo, _n, _opts), do: :none
    def post_comment(_repo, _n, _body, _opts), do: {:ok, %{}}
    def close_issue(_repo, _n, _opts), do: {:ok, %{}}
    def close_pr(_repo, _index, _opts), do: {:ok, :closed}
    def list_branches(_repo, _opts), do: {:ok, []}
    def delete_branch(_repo, _branch, _opts), do: :ok
    def issue_dependencies(_repo, _n, _opts), do: {:ok, []}
    def issue_blocks(_repo, _n, _opts), do: {:ok, []}
    def add_issue_dependency(_repo, _n, _b, _opts), do: {:ok, %{}}
  end

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "projects")
    for p <- ~w(site basilisk unicorn kraken), do: File.mkdir_p!(Path.join(root, p))

    Fleet.Support.OrgFixture.declare!(root, meta: "site", members: ~w(basilisk unicorn))

    TestEnv.put_env_restoring(:lcars_fleet, :project_org_code_root, root)
    TestEnv.put_env_restoring(:lcars_fleet, :project_org_enabled, true)
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_org_mandates, true)
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_forge_client, MandateForge)
    TestEnv.put_env_restoring(:lcars_fleet, :credentials_role_tokens_dir, tmp)

    # No ops repository there: briefs stay inline, nothing is written outside the test's directory.
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_brief_ops_root, Path.join(tmp, "ops"))
    TestEnv.put_role_token!("architect", "ARCH_TOKEN\n")
    as_lead()
    :ok
  end

  defp as_lead do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _pod_id ->
      {:ok, %{role: "starfleet"}}
    end)
  end

  defp as_architect_of(repo) do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _pod_id ->
      {:ok, %{role: "architect", repo: repo}}
    end)
  end

  defp mandate(args \\ %{}) do
    PodTools.handle_tool_call(
      "org_issue_create",
      Map.merge(
        %{
          "target" => "fleet/basilisk",
          "title" => "Fiche zurp.yml unifiée",
          "brief" => "Remplace 9_Assets/zurp.yml par le contenu ci-dessous, tel quel.",
          "criteria" => "9_Assets/zurp.yml est identique au contenu donné.",
          "campaign" => 12
        },
        args
      ),
      %{pod_id: "pod-arch-#{System.unique_integer([:positive])}"}
    )
  end

  test "the org's lead opens a mandate in a member: target, provenance, label, system identity" do
    assert {:ok, %{content: [%{"text" => txt}]}, _} = mandate()

    assert_received {:create_issue, "fleet/basilisk", "Fiche zurp.yml unifiée", body, opts}
    # the lead holds no forge account: no role token, the system's
    refute Keyword.has_key?(opts, :token)

    assert body =~
             "Mandat de l'org de `fleet/site` — émis par le chef des orgs (campagne fleet/site#12)"

    assert {:ok, %{meta: "fleet/site", parent: 12}} = Fleet.OrgMandate.parse(body)
    assert_received {:add_label, "fleet/basilisk", 31, "lcars-org-mandate", _}

    assert {:ok, result} = Jason.decode(txt)
    assert result["repo"] == "fleet/basilisk"
    assert result["issue"] == 31
    assert result["mandate"] == %{"meta" => "fleet/site", "parent" => 12}
  end

  test "without a campaign, the provenance says so" do
    assert {:ok, _, _} = mandate(%{"campaign" => nil})
    assert_received {:create_issue, "fleet/basilisk", _, body, _}
    assert {:ok, %{meta: "fleet/site", parent: nil}} = Fleet.OrgMandate.parse(body)
  end

  test "a repository outside the members: refused, nothing created" do
    assert {:error, {:not_an_org_member, "fleet/kraken"}, _} =
             mandate(%{"target" => "fleet/kraken"})

    refute_received {:create_issue, _, _, _, _}
  end

  # ⚖ capitaine, 2026-10-10 : l'org est menée par starfleet — l'architecte du site, un architecte
  # parmi d'autres, n'émet pas de mandat.
  test "an architect, the site's included: refused" do
    for repo <- ["fleet/site", "fleet/basilisk"] do
      as_architect_of(repo)
      assert {:error, :forbidden_not_onboarder, _} = mandate(%{"target" => "fleet/unicorn"})
    end

    refute_received {:create_issue, _, _, _, _}
  end

  test "the site is a member: a mandate lands there too" do
    assert {:ok, _, _} = mandate(%{"target" => "fleet/site", "campaign" => nil})
    assert_received {:create_issue, "fleet/site", _, body, _}
    assert {:ok, %{meta: "fleet/site", parent: nil}} = Fleet.OrgMandate.parse(body)
  end

  test "a mandate without criteria: refused — the criteria carry the org's norm" do
    assert {:error, :mandate_criteria_required, _} = mandate(%{"criteria" => ""})
    refute_received {:create_issue, _, _, _, _}
  end

  test "either switch off: refused, nothing created" do
    Application.put_env(:lcars_fleet, :mcp_org_mandates, false)
    assert {:error, :org_mandates_disabled, _} = mandate()

    Application.put_env(:lcars_fleet, :mcp_org_mandates, true)
    Application.put_env(:lcars_fleet, :project_org_enabled, false)
    assert {:error, :org_mandates_disabled, _} = mandate()

    refute_received {:create_issue, _, _, _, _}
  end

  test "a malformed target or missing criteria field: refused at the edge" do
    assert {:error, {:invalid_target, _}, _} = mandate(%{"target" => "basilisk"})

    assert {:error, :invalid_arguments, _} =
             PodTools.handle_tool_call(
               "org_issue_create",
               %{"target" => "fleet/basilisk", "title" => "t", "brief" => "b"},
               %{pod_id: "pod-arch"}
             )
  end

  test "issue_create is untouched: an ordinary ticket carries no provenance" do
    as_architect_of("fleet/site")

    assert {:ok, _, _} =
             PodTools.handle_tool_call(
               "issue_create",
               %{"title" => "Brique", "brief" => "b", "criteria" => "attendu"},
               %{pod_id: "pod-arch-plain"}
             )

    assert_received {:create_issue, "fleet/site", "Brique", body, _}
    assert Fleet.OrgMandate.parse(body) == :none
    refute_received {:add_label, _, _, "lcars-org-mandate", _}
  end

  # Revue 2026-10-08 : un marqueur écrit par un agent faisait de son ticket un mandat, ou en
  # citait un second pour effacer la provenance.
  test "no agent text carries the provenance's vocabulary, on either tool" do
    forged = Fleet.OrgMandate.marker("fleet/site", nil)
    as_architect_of("fleet/site")

    assert {:error, {:org_mandate_vocabulary, :summary}, _} =
             PodTools.handle_tool_call(
               "issue_create",
               %{"title" => "t", "brief" => "b", "criteria" => "c", "summary" => forged},
               %{pod_id: "pod-arch-forge"}
             )

    as_lead()

    assert {:error, {:org_mandate_vocabulary, :brief}, _} =
             mandate(%{"brief" => "cite : " <> Fleet.OrgMandate.marker("fleet/other", 1)})

    refute_received {:create_issue, _, _, _, _}
  end

  # Revue hostile 2026-10-10 : un pointeur de corps écrit dans un brief était lu par le dispatcher
  # comme un vrai lot ou un vrai remplacement.
  test "no agent text carries a body pointer: Lot or supersedes, on either tool" do
    lot = "Lot: lcars/lot-1 @ " <> String.duplicate("a", 40)

    assert {:error, {:protocol_pointer_in, :brief}, _} =
             mandate(%{"brief" => "voir\n" <> lot})

    assert {:error, {:protocol_pointer_in, :criteria}, _} =
             mandate(%{"criteria" => "ok\nRemplace : #5"})

    as_architect_of("fleet/site")

    assert {:error, {:protocol_pointer_in, :brief}, _} =
             PodTools.handle_tool_call(
               "issue_create",
               %{"title" => "t", "brief" => "Remplace : #3", "criteria" => "c"},
               %{pod_id: "pod-arch-pointer"}
             )

    refute_received {:create_issue, _, _, _, _}
  end

  test "an org whose site two projects claim: membership cannot be told, refused", %{
    tmp_dir: tmp
  } do
    Fleet.Support.OrgFixture.write!(Path.join(tmp, "projects"), "kraken", %{
      "upstream" => "https://github.com/zUrp/zurp.github.io",
      "org" => %{}
    })

    assert {:error, {:org_membership_unknown, {:several_meta_projects, _, _}}, _} =
             mandate(%{"target" => "fleet/unicorn"})

    refute_received {:create_issue, _, _, _, _}
  end

  # Revue 2026-10-08 : l'empreinte d'idempotence ignorait la provenance — un ticket ordinaire du
  # même texte passait pour le mandat déjà émis.
  test "an ordinary ticket of the same text is not this mandate: the mandate is issued" do
    text = %{"title" => "Fiche", "brief" => "b", "criteria" => "c"}
    as_architect_of("fleet/basilisk")

    assert {:ok, _, _} =
             PodTools.handle_tool_call("issue_create", text, %{pod_id: "pod-arch-basilisk"})

    assert_received {:create_issue, "fleet/basilisk", "Fiche", ordinary, _}
    Process.put(:open_issues, [%{"number" => 30, "body" => ordinary, "title" => "Fiche"}])

    as_lead()
    assert {:ok, %{content: [%{"text" => txt}]}, _} = mandate(Map.put(text, "campaign", nil))
    assert_received {:create_issue, "fleet/basilisk", "Fiche", body, _}
    assert {:ok, %{meta: "fleet/site"}} = Fleet.OrgMandate.parse(body)
    refute Jason.decode!(txt)["idempotent"]
  end

  test "the tool is declared a mutation" do
    assert PodTools.tool_effect("org_issue_create") == :mutation
  end

  test "org_list: the orgs live, with what the human holds and the switches; the lead's alone" do
    assert {:ok, %{content: [%{"text" => txt}]}, _} =
             PodTools.handle_tool_call("org_list", %{}, %{pod_id: "pod-sf"})

    assert %{"orgs" => [org], "switches" => switches} = Jason.decode!(txt)

    assert org == %{
             "org" => "zUrp",
             "charter" => "fleet/site",
             "members" => ["fleet/basilisk", "fleet/site", "fleet/unicorn"],
             "owns" => []
           }

    assert switches == %{
             "org" => true,
             "mandates" => true,
             "routing" => false,
             "campaigns" => false,
             "owned_paths" => false
           }

    assert PodTools.tool_effect("org_list") == :read

    as_architect_of("fleet/site")

    assert {:error, :forbidden_not_onboarder, _} =
             PodTools.handle_tool_call("org_list", %{}, %{pod_id: "pod-arch"})
  end
end
