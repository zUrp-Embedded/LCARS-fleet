defmodule Fleet.Credentials.RoleIdentityTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Fleet.Credentials.RoleIdentity

  setup do
    tmp = Fleet.TestEnv.tmp_path("roleidentity-test")
    File.mkdir_p!(tmp)
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :credentials_role_tokens_dir, tmp)
    on_exit(fn -> File.rm_rf(tmp) end)
    {:ok, dir: tmp}
  end

  test "token present → {:ok, %RoleIdentity{}} with the verified token" do
    Fleet.TestEnv.put_role_token!("gatekeeper", "  tok-gk  \n")

    assert {:ok, %RoleIdentity{role: "gatekeeper", token: "tok-gk"}} =
             RoleIdentity.for_role("gatekeeper")
  end

  test "token ABSENT → {:error, :role_token_unavailable} (NEVER a system fallback)" do
    assert {:error, :role_token_unavailable} = RoleIdentity.for_role("gatekeeper")
  end

  # The authority double reads the file and classifies blank contents as no_role_token.
  # The constructor must propagate refusal without an empty identity or system fallback.
  test "EMPTY token → {:error} (fail-closed)", %{dir: _dir} do
    Fleet.TestEnv.put_role_token!("reviewer", "   \n")

    assert capture_log(fn ->
             assert {:error, :role_token_unavailable} = RoleIdentity.for_role("reviewer")
           end) =~ "no_role_token"
  end

  test "non-path-safe / empty / nil role → {:error}" do
    assert {:error, :role_token_unavailable} = RoleIdentity.for_role("../etc")
    assert {:error, :role_token_unavailable} = RoleIdentity.for_role("")
    assert {:error, :role_token_unavailable} = RoleIdentity.for_role(nil)
  end

  describe "login/1 + role_of_login/1 — the account a role writes under" do
    test "the prefix follows the TIER, not the file that wins the overlay" do
      # System membership fixes the prefix even if business data overlays the role.
      assert {:ok, "system_architect"} = RoleIdentity.login("architect")
      assert {:ok, "fleet_qualifier"} = RoleIdentity.login("qualifier")
    end

    test "the inverse round-trips to (catalogue, role), and is case-insensitive like Gitea" do
      assert {:ok, {"fleet", "qualifier"}} = RoleIdentity.role_of_login("fleet_qualifier")
      assert {:ok, {"fleet", "qualifier"}} = RoleIdentity.role_of_login("Fleet_Qualifier")
      assert {:ok, {"system", "architect"}} = RoleIdentity.role_of_login("system_architect")
      assert {:ok, "fleet_qualifier"} = RoleIdentity.login({"fleet", "qualifier"})
    end

    test "a role outside the roster fails LOUD in both directions" do
      assert {:error, {:role_not_in_roster, "ghost-role"}} = RoleIdentity.login("ghost-role")
      assert {:error, {:login_not_a_role, "lordzurp"}} = RoleIdentity.role_of_login("lordzurp")
    end

    test "role_in/2 leaves a HUMAN verbatim — F-C061 must keep seeing them as foreign" do
      assert "qualifier" = RoleIdentity.role_in("fleet_qualifier", "fleet/proj")
      assert "lordzurp" = RoleIdentity.role_in("lordzurp", "fleet/proj")
      assert "dependabot[bot]" = RoleIdentity.role_in("dependabot[bot]", "fleet/proj")
      # the org is read as the forge does, without case
      assert "qualifier" = RoleIdentity.role_in("fleet_qualifier", "Fleet/proj")
    end

    test "a malformed role reference is refused, never a crash" do
      assert {:error, {:not_a_role_ref, {:x}}} = RoleIdentity.login({:x})
      assert {:error, :role_token_unavailable} = RoleIdentity.for_role({1, 2})
    end
  end
end
