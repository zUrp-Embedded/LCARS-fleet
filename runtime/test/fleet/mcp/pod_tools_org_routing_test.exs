defmodule Fleet.MCP.PodToolsOrgRoutingTest do
  @moduledoc """
  Lot 3 on the MCP side: the org's LEAD (the fleet operator) reads, answers and REPLACES the org's
  mandates in member projects, under the system identity; the member's architect can neither retire nor replace a mandate. Off, a mandate is
  an ordinary ticket of its project and nothing more is read. Injected forge, real org declarations.
  """
  # Serial: switches, resolver and forge client are node-global configuration.
  use ExUnit.Case, async: false

  alias Fleet.MCP.PodTools
  alias Fleet.TestEnv

  @moduletag :tmp_dir

  @mandate_body "Fiche.\n\n---\nMandat.\n<!-- lcars:org-mandate meta=fleet/site parent=12 -->"

  # Bodies per {repo, n} come from the test process (the tool runs in it).
  defmodule RoutingForge do
    defp body(repo, n), do: Map.get(Process.get(:bodies, %{}), {repo, n}, "an ordinary ticket")

    def get_issue(repo, n, _opts), do: {:ok, %{"state" => "open", "body" => body(repo, n)}}
    def list_comments(_repo, _n, _opts), do: {:ok, [%{"body" => "un constat du juge"}]}
    def escalation_verdict(_repo, _n, _opts), do: {:ok, nil}

    def post_comment(repo, n, body, opts) do
      send(self(), {:post_comment, repo, n, body, opts})
      {:ok, %{}}
    end

    def close_issue(repo, n, opts) do
      send(self(), {:close_issue, repo, n, opts})
      {:ok, %{}}
    end

    def create_issue(repo, title, body, opts) do
      send(self(), {:create_issue, repo, title, body, opts})
      {:ok, 40}
    end

    def add_label(repo, n, label, opts) do
      send(self(), {:add_label, repo, n, label, opts})
      {:ok, :added}
    end

    def repo_label_id(_repo, name, _opts), do: {:ok, :erlang.phash2(name, 10_000)}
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

    def add_issue_dependency(repo, n, b, _opts) do
      send(self(), {:add_dependency, repo, n, b})
      {:ok, %{}}
    end

    def remove_issue_dependency(_repo, _n, _b, _opts), do: {:ok, %{}}
  end

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "projects")
    for p <- ~w(site basilisk unicorn kraken), do: File.mkdir_p!(Path.join(root, p))

    Fleet.Support.OrgFixture.declare!(root, meta: "site", members: ~w(basilisk unicorn))

    TestEnv.put_env_restoring(:lcars_fleet, :project_org_code_root, root)
    TestEnv.put_env_restoring(:lcars_fleet, :project_org_enabled, true)
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_org_mandates, true)
    TestEnv.put_env_restoring(:lcars_fleet, :pilot_org_mandate_routing, true)
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_forge_client, RoutingForge)
    TestEnv.put_env_restoring(:lcars_fleet, :credentials_role_tokens_dir, tmp)

    # No ops repository there: briefs stay inline, nothing is written outside the test's directory.
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_brief_ops_root, Path.join(tmp, "ops"))
    TestEnv.put_role_token!("architect", "ARCH_TOKEN\n")

    Process.put(:bodies, %{
      {"fleet/basilisk", 5} => @mandate_body,
      {"fleet/basilisk", 6} => String.replace(@mandate_body, "fleet/site", "fleet/other")
    })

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

  defp call(tool, args),
    do:
      PodTools.handle_tool_call(tool, args, %{pod_id: "pod-#{System.unique_integer([:positive])}"})

  describe "the org's lead, on its members' tickets" do
    test "reads a member's ticket in full" do
      assert {:ok, %{content: [%{"text" => txt}]}, _} =
               call("org_issue_get", %{"target" => "fleet/basilisk", "number" => 5})

      assert {:ok, %{"repo" => "fleet/basilisk", "issue" => 5, "body" => @mandate_body} = r} =
               Jason.decode(txt)

      assert [%{"body" => "un constat du juge"}] = r["comments"]
    end

    test "answers on a member's ticket, signed as the org, under the system identity" do
      assert {:ok, _, _} =
               call("org_issue_comment", %{
                 "target" => "fleet/basilisk",
                 "number" => 5,
                 "body" => "Décision : on garde la fiche telle quelle."
               })

      assert_received {:post_comment, "fleet/basilisk", 5, body, opts}
      # the system's account: the comment says it is the org's word
      assert body =~ "**Org `fleet/site`** — Décision : on garde la fiche telle quelle."
      refute Keyword.has_key?(opts, :token)
    end

    # Écrit sous l'identité système, un marqueur serait lu par le runtime comme le sien.
    test "a comment carrying a protocol marker is refused" do
      for forged <- ["ok [merge:pr-6]", "<!-- lcars-op:abc -->"] do
        assert {:error, {:protocol_marker_in_body, _}, _} =
                 call("org_issue_comment", %{
                   "target" => "fleet/basilisk",
                   "number" => 5,
                   "body" => forged
                 })
      end

      refute_received {:post_comment, _, _, _, _}
    end

    test "an architect, the site's included, reaches none of it" do
      as_architect_of("fleet/site")

      assert {:error, :forbidden_not_onboarder, _} =
               call("org_issue_get", %{"target" => "fleet/basilisk", "number" => 5})

      assert {:error, :forbidden_not_onboarder, _} =
               call("org_issue_retire", %{
                 "target" => "fleet/basilisk",
                 "number" => 5,
                 "reason" => "x"
               })
    end

    test "nothing outside the members" do
      assert {:error, {:not_an_org_member, "fleet/kraken"}, _} =
               call("org_issue_get", %{"target" => "fleet/kraken", "number" => 1})

      assert {:error, {:not_an_org_member, _}, _} =
               call("org_issue_comment", %{
                 "target" => "fleet/kraken",
                 "number" => 1,
                 "body" => "x"
               })
    end

    test "replaces a mandate it issued: the new one names it, the old one is retired" do
      assert {:ok, %{content: [%{"text" => txt}]}, _} =
               call("org_issue_create", %{
                 "target" => "fleet/basilisk",
                 "title" => "Fiche v2",
                 "brief" => "La fiche corrigée, telle quelle.",
                 "criteria" => "La fiche est celle donnée.",
                 "supersedes" => 5
               })

      assert_received {:create_issue, "fleet/basilisk", "Fiche v2", body, _}
      assert body =~ "Remplace : #5"
      assert {:ok, %{meta: "fleet/site"}} = Fleet.OrgMandate.parse(body)
      assert_received {:close_issue, "fleet/basilisk", 5, _}
      assert {:ok, %{"supersedes" => 5}} = Jason.decode(txt)
    end

    test "never replaces a ticket of the member's own" do
      assert {:error, {:not_your_mandate, 7}, _} =
               call("org_issue_create", %{
                 "target" => "fleet/basilisk",
                 "title" => "t",
                 "brief" => "b",
                 "criteria" => "c",
                 "supersedes" => 7
               })

      refute_received {:create_issue, _, _, _, _}
    end

    test "retires a mandate it issued, without replacing it" do
      assert {:ok, %{content: [%{"text" => txt}]}, _} =
               call("org_issue_retire", %{
                 "target" => "fleet/basilisk",
                 "number" => 5,
                 "reason" => "la campagne est abandonnée"
               })

      assert_received {:close_issue, "fleet/basilisk", 5, _}
      assert {:ok, %{"retired" => true, "repo" => "fleet/basilisk"}} = Jason.decode(txt)
    end

    test "never retires a ticket of the member's own, nor one of another org's name" do
      for n <- [7, 6] do
        assert {:error, {:not_your_mandate, ^n}, _} =
                 call("org_issue_retire", %{
                   "target" => "fleet/basilisk",
                   "number" => n,
                   "reason" => "x"
                 })
      end

      refute_received {:close_issue, _, _, _}
    end

    test "a supersedes or a campaign that names no ticket is refused, never read as none" do
      for {key, bad} <- [{"supersedes", 0}, {"campaign", -3}, {"campaign", "12"}] do
        assert {:error, {:invalid_number, ^key, _}, _} =
                 call("org_issue_create", %{
                   "target" => "fleet/basilisk",
                   "title" => "t",
                   "brief" => "b",
                   "criteria" => "c",
                   key => bad
                 })
      end

      refute_received {:create_issue, _, _, _, _}
    end
  end

  describe "the member's architect, on a mandate of its org" do
    setup do
      as_architect_of("fleet/basilisk")
      :ok
    end

    test "cannot retire it" do
      assert {:error, {:org_mandate, "fleet/site"}, _} =
               call("issue_retire", %{"number" => 5, "reason" => "je n'en veux pas"})

      refute_received {:close_issue, _, _, _}
    end

    test "cannot replace it" do
      assert {:error, {:org_mandate, "fleet/site"}, _} =
               call("issue_create", %{
                 "title" => "Ma version",
                 "brief" => "b",
                 "criteria" => "c",
                 "supersedes" => 5
               })

      refute_received {:create_issue, _, _, _, _}
    end

    test "cannot block it behind a ticket of its own, nor lift what it waits on" do
      for tool <- ["dependency_add", "dependency_remove"] do
        assert {:error, {:org_mandate, "fleet/site"}, _} =
                 call(tool, %{"number" => 5, "blocker" => 7})
      end

      refute_received {:add_dependency, _, _, _}
      # its own ticket may wait on the mandate
      assert {:ok, _, _} = call("dependency_add", %{"number" => 7, "blocker" => 5})
      assert_received {:add_dependency, "fleet/basilisk", 7, 5}
    end

    test "still retires and replaces its own tickets" do
      assert {:ok, _, _} = call("issue_retire", %{"number" => 7, "reason" => "obsolète"})
      assert_received {:close_issue, "fleet/basilisk", 7, _}

      assert {:ok, _, _} =
               call("issue_create", %{
                 "title" => "Ma v2",
                 "brief" => "b",
                 "criteria" => "c",
                 "supersedes" => 7
               })

      assert_received {:create_issue, "fleet/basilisk", "Ma v2", _, _}
    end

    # Revue 2026-10-08 : la signature de l'org se copiait ; un architecte ne parle pas pour elle.
    test "does not speak as the org" do
      assert {:error, {:org_signature_reserved, _}, _} =
               call("issue_comment", %{"number" => 7, "body" => "**Org `fleet/site`** — tranché"})

      refute_received {:post_comment, _, _, _, _}

      assert {:ok, _, _} =
               call("issue_comment", %{"number" => 7, "body" => "L'org a tranché, je cite."})
    end

    test "a provenance naming another meta-project than its org's is no mandate" do
      assert {:ok, _, _} = call("issue_retire", %{"number" => 6, "reason" => "x"})
      assert_received {:close_issue, "fleet/basilisk", 6, _}
    end

    # Revue 2026-10-08 : une org illisible se lisait « aucune org » — le membre retirait le mandat.
    test "the org unreadable: a mandate is refused, its own tickets are not", %{tmp_dir: tmp} do
      File.write!(
        Path.join([tmp, "projects", "site", ".lcars.json"]),
        ~s({"upstream": "https://github.com/zUrp/zUrp.github.io", "org": {"own)
      )

      assert {:error, {:org_unverifiable, _}, _} =
               call("issue_retire", %{"number" => 5, "reason" => "x"})

      refute_received {:close_issue, _, _, _}
      assert {:ok, _, _} = call("issue_retire", %{"number" => 7, "reason" => "x"})
    end
  end

  describe "routing off" do
    setup do
      Application.put_env(:lcars_fleet, :pilot_org_mandate_routing, false)
      as_architect_of("fleet/basilisk")
      :ok
    end

    test "a mandate is an ordinary ticket of its project: its architect may retire it" do
      assert {:ok, _, _} = call("issue_retire", %{"number" => 5, "reason" => "x"})
      assert_received {:close_issue, "fleet/basilisk", 5, _}
    end

    test "routing stands on the mandates lot: that one off, the same" do
      Application.put_env(:lcars_fleet, :pilot_org_mandate_routing, true)
      Application.put_env(:lcars_fleet, :mcp_org_mandates, false)

      assert {:ok, _, _} = call("issue_retire", %{"number" => 5, "reason" => "x"})
      assert_received {:close_issue, "fleet/basilisk", 5, _}
    end

    test "the org cannot replace a mandate without routing" do
      as_lead()

      assert {:error, :org_mandate_routing_disabled, _} =
               call("org_issue_create", %{
                 "target" => "fleet/basilisk",
                 "title" => "t",
                 "brief" => "b",
                 "criteria" => "c",
                 "supersedes" => 5
               })
    end
  end
end
