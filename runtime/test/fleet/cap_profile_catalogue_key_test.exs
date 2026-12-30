defmodule Fleet.CapProfileCatalogueKeyTest do
  @moduledoc """
  C2 — a role is keyed (catalogue, role): two catalogues each declaring an `engineer` run without
  crossing.

  WHAT THESE WITNESSES CLOSE. The login table was indexed by the bare role name and kept the first
  declaring catalogue (`Map.put_new`): a second catalogue's `engineer` wrote, and was judged, under
  the first one's account; the jury read any catalogue's `engineer` as the project's own. Measured
  here with the bundled catalogue plus `alpha` and `beta`, each declaring `engineer`: distinct
  accounts, a bare name refused as ambiguous, the inverse carrying the catalogue, a reviewer of
  another catalogue foreign to the jury, distinct tokens, and a catalogue's enrolment roster that
  names its own accounts.
  """
  use ExUnit.Case, async: false

  alias Fleet.CapProfile
  alias Fleet.Credentials.RoleIdentity
  alias Fleet.Forge.Client, as: ForgeClient

  @moduletag :tmp_dir

  # An in-memory forge: routes by method and path, hands the request body back to the test.
  defmodule Forge do
    @behaviour Plug

    @impl Plug
    def init(handlers), do: handlers

    @impl Plug
    def call(conn, handlers) do
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      if raw != "", do: send(self(), {:forge_body, conn.request_path, raw})

      {status, body} =
        Map.get(handlers, {conn.method, conn.request_path}, {500, %{"error" => "no handler"}})

      conn
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.send_resp(status, JSON.encode!(body))
    end
  end

  defp forge(handlers),
    do: [base_url: "http://fake.test", token: "t", req_options: [plug: {Forge, handlers}]]

  setup %{tmp_dir: tmp} do
    install = Path.join(tmp, "catalogues")
    canon = Path.join([:code.priv_dir(:lcars_fleet), "catalogue", "cap_profile", "cap-profiles"])

    roots =
      for cat <- ["alpha", "beta"], into: %{} do
        root = Path.join(install, cat)
        profiles = Path.join(root, Fleet.Catalogue.rel(:cap_profiles))
        cards = Path.join(root, Fleet.Catalogue.rel(:workflow_maps))
        File.mkdir_p!(profiles)
        File.mkdir_p!(cards)
        File.cp!(Path.join(canon, "engineer.yaml"), Path.join(profiles, "engineer.yaml"))

        # alpha overlays a SYSTEM role with its own profile (C2: the overlay applies to its
        # projects' profile, never to the account).
        if cat == "alpha" do
          system = Path.join([Fleet.Catalogue.system_root(), Fleet.Catalogue.rel(:cap_profiles)])
          File.cp!(Path.join(system, "gatekeeper.yaml"), Path.join(profiles, "gatekeeper.yaml"))
        end

        File.write!(Path.join(cards, "standard.yaml"), """
        kind: WorkflowMap
        metadata:
          name: standard
          description: "carte #{cat}"
        spec:
          jury: []
          ci: ignore
          max_rework_rounds: 1
          steps:
            build:
              role: engineer
              needs: []
              inputs:
                - ticket.body
        """)

        File.write!(
          Path.join(root, "catalogue.yaml"),
          "api_version: 1\nname: #{cat}\ndefault_card: standard\n"
        )

        {cat, root}
      end

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :catalogue_install_dirs, [install])
    :ok = CapProfile.Image.publish!()
    :ok = Fleet.Workflow.Loader.publish_image!()

    on_exit(fn ->
      CapProfile.Image.unpublish()
      Fleet.Workflow.Loader.unpublish_all_images()
    end)

    %{roots: roots}
  end

  test "each catalogue's engineer has its own account; the bare name is ambiguous" do
    assert {:ok, "alpha_engineer"} = CapProfile.forge_login({"alpha", "engineer"})
    assert {:ok, "beta_engineer"} = CapProfile.forge_login({"beta", "engineer"})
    assert {:ok, "fleet_engineer"} = CapProfile.forge_login({"fleet", "engineer"})

    assert {:error, {:ambiguous_role, "engineer", catalogues}} =
             CapProfile.forge_login("engineer")

    assert Enum.sort(catalogues) == ["alpha", "beta", "fleet"]

    # A system role is the system's whatever catalogue asks; a role one catalogue declares alone
    # still resolves by its bare name.
    assert {:ok, "system_gatekeeper"} = CapProfile.forge_login({"alpha", "gatekeeper"})
    assert {:ok, "fleet_qualifier"} = CapProfile.forge_login("qualifier")
    # An installed catalogue that does not declare the role does not borrow another's.
    assert {:error, {:role_not_in_roster, {"alpha", "qualifier"}}} =
             CapProfile.forge_login({"alpha", "qualifier"})
  end

  test "the inverse carries the catalogue" do
    assert {:ok, {"beta", "engineer"}} = CapProfile.role_of_forge_login("beta_engineer")
    assert {:ok, {"system", "gatekeeper"}} = CapProfile.role_of_forge_login("system_gatekeeper")
  end

  test "the jury reads a role only in the project's catalogue (or the system's)" do
    assert RoleIdentity.role_in("alpha_engineer", "alpha/boutique") == "engineer"
    assert RoleIdentity.role_in("system_gatekeeper", "alpha/boutique") == "gatekeeper"
    # another catalogue's engineer is a stranger to alpha's jury, as a human is
    assert RoleIdentity.role_in("beta_engineer", "alpha/boutique") == "beta_engineer"
    assert RoleIdentity.role_in("lordzurp", "alpha/boutique") == "lordzurp"
    # outside the catalogue orgs there is no catalogue to hold the reviewer to
    assert RoleIdentity.role_in("beta_engineer", "someone/sandbox") == "engineer"
  end

  test "a project's role acts under its catalogue's token", %{tmp_dir: tmp} do
    tokens = Path.join(tmp, "tokens")
    File.mkdir_p!(tokens)
    File.write!(Path.join(tokens, "alpha_engineer.gitea_token"), "token-alpha\n")
    File.write!(Path.join(tokens, "beta_engineer.gitea_token"), "token-beta\n")
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :credentials_role_tokens_dir, tokens)

    assert {:ok, alpha} = ForgeClient.as_role([], "alpha/boutique", "engineer")
    assert {:ok, beta} = ForgeClient.as_role([], "beta/atelier", "engineer")
    assert alpha[:token] == "token-alpha"
    assert beta[:token] == "token-beta"

    assert {:ok, path} = RoleIdentity.token_path({"beta", "engineer"})
    assert Path.basename(path) == "beta_engineer.gitea_token"
  end

  test "a system role overlaid by a catalogue keeps the system's account" do
    assert {:ok, "system_gatekeeper"} = CapProfile.forge_login({"alpha", "gatekeeper"})
    assert {:ok, "system_gatekeeper"} = CapProfile.forge_login("gatekeeper")
    assert {:error, {:login_not_a_role, _}} = CapProfile.role_of_forge_login("alpha_gatekeeper")
  end

  test "outside the catalogue orgs, an ambiguous role acts under no account" do
    assert {:error, :role_token_unavailable} =
             ForgeClient.as_role([], "someone/sandbox", "engineer")
  end

  test "the jury is asked in the project's catalogue", %{tmp_dir: _} do
    for {repo, login} <- [{"alpha/boutique", "alpha_engineer"}, {"beta/atelier", "beta_engineer"}] do
      path = "/api/v1/repos/#{repo}/pulls/9/requested_reviewers"

      assert :ok =
               ForgeClient.request_review(
                 repo,
                 9,
                 ["engineer"],
                 forge(%{{"POST", path} => {201, []}})
               )

      assert_received {:forge_body, ^path, raw}
      assert %{"reviewers" => [^login]} = JSON.decode!(raw)
    end
  end

  test "a review from another catalogue's engineer is foreign to the project's verdicts" do
    reviews = [
      %{"state" => "APPROVED", "user" => %{"login" => "alpha_engineer"}, "dismissed" => false},
      %{
        "state" => "REQUEST_CHANGES",
        "user" => %{"login" => "beta_engineer"},
        "dismissed" => false
      }
    ]

    handlers = %{{"GET", "/api/v1/repos/alpha/boutique/pulls/6/reviews"} => {200, reviews}}

    assert {:ok, %{verdicts: verdicts}} =
             ForgeClient.pr_review_state(
               "alpha/boutique",
               6,
               forge(handlers) ++ [head_sha: :unscoped]
             )

    assert verdicts == %{"engineer" => :approved, "beta_engineer" => :changes_requested}
  end

  # A catalogue named like the system tier would make `system_<role>` accounts, read as system
  # roles in every jury: it is no catalogue for the logins, and it is said.
  test "an installed catalogue named `system` gets no account", %{tmp_dir: tmp} do
    root = Path.join([tmp, "catalogues", "sys"])
    profiles = Path.join(root, Fleet.Catalogue.rel(:cap_profiles))
    File.mkdir_p!(profiles)
    canon = Path.join([:code.priv_dir(:lcars_fleet), "catalogue", "cap_profile", "cap-profiles"])
    File.cp!(Path.join(canon, "scribe.yaml"), Path.join(profiles, "scribe.yaml"))
    File.write!(Path.join(root, "catalogue.yaml"), "api_version: 1\nname: system\n")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:login_not_a_role, _}} = CapProfile.role_of_forge_login("system_scribe")
      end)

    assert log =~ "IGNORED"
    assert {:ok, "fleet_scribe"} = CapProfile.forge_login({"system", "scribe"})
    assert RoleIdentity.role_in("system_scribe", "alpha/boutique") == "system_scribe"
  end

  # Bug A: the enrolment roster of a root read the installed table, which gave the first
  # declaring catalogue's prefix (or raised for a catalogue not yet installed).
  test "a catalogue's enrolment roster names ITS accounts", %{roots: roots} do
    assert {:ok, %{"roles" => roles, "org" => "beta"}} = Fleet.Roster.tfvars(roots["beta"])
    assert "beta_engineer" in roles
    refute "alpha_engineer" in roles
    refute "fleet_engineer" in roles
  end
end
