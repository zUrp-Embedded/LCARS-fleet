defmodule Fleet.RosterTest do
  @moduledoc """
  Roster partition and recipe projection against the bundled catalogue.
  Expected groups share CapProfile's roster/login sources with the implementation; these tests
  do not independently verify those sources or provision accounts on a forge.
  """
  # `tfvars/1` swaps the global `:catalogue_root` for its duration — not async.
  use ExUnit.Case, async: false

  alias Fleet.Roster

  setup do
    root = Fleet.Catalogue.root()
    prev = Application.fetch_env(:lcars_fleet, :catalogue_root)
    Application.put_env(:lcars_fleet, :catalogue_root, root)
    {:ok, roster} = Fleet.CapProfile.forge_roster()

    login = fn name ->
      {:ok, l} = Fleet.CapProfile.forge_login(name)
      l
    end

    case prev do
      {:ok, v} -> Application.put_env(:lcars_fleet, :catalogue_root, v)
      :error -> Application.delete_env(:lcars_fleet, :catalogue_root)
    end

    {:ok, tf} = Roster.tfvars(root)
    %{tf: tf, roster: roster, login: login}
  end

  test "writers, judges and externals PARTITION the account roster", %{tf: tf} do
    accounts = Enum.sort(tf["roles"] ++ tf["system_roles"])
    grouped = Enum.sort(tf["writers"] ++ tf["judges"] ++ tf["externals"])

    assert accounts == grouped, "a login is in no team, or in two"
    assert accounts == Enum.uniq(accounts), "a login appears twice in the roster"
  end

  test "externals are exactly the seats; judges the judges that are not seats; writers the rest",
       %{tf: tf, roster: roster, login: login} do
    seats = roster |> Enum.filter(& &1.seat?) |> Enum.map(&login.(&1.name)) |> Enum.sort()

    judges =
      roster
      |> Enum.filter(&(&1.judge? and not &1.seat?))
      |> Enum.map(&login.(&1.name))
      |> Enum.sort()

    writers =
      roster |> Enum.reject(&(&1.seat? or &1.judge?)) |> Enum.map(&login.(&1.name)) |> Enum.sort()

    assert Enum.sort(tf["externals"]) == seats
    assert Enum.sort(tf["judges"]) == judges
    assert Enum.sort(tf["writers"]) == writers
    # The canon carries at least one of each, otherwise this test proves nothing about the rule.
    assert seats != [] and judges != [] and writers != []
  end

  test "roles / system_roles split by LIFETIME: the `system_` prefix decides", %{tf: tf} do
    assert Enum.all?(tf["system_roles"], &String.starts_with?(&1, "system_"))
    refute Enum.any?(tf["roles"], &String.starts_with?(&1, "system_"))
    assert tf["system_roles"] != []
  end

  # C3: the converger compares forge LOGINS; a bare role name let `fleet_engineer` in as a human.
  test "report/1 renders the ACCOUNTS — the logins the converger reserves, never a bare role" do
    assert {:ok, logins} = Roster.report(Fleet.Catalogue.root())

    assert "fleet_engineer" in logins
    assert "system_architect" in logins
    refute "engineer" in logins
    refute "architect" in logins
    assert logins == Enum.sort(logins)
  end

  @tag :tmp_dir
  test "report/1 of a root that is no catalogue is an error, not the system roles alone",
       %{tmp_dir: tmp} do
    absent = Path.join(tmp, "absent")

    assert {:error, line} = Roster.report(absent)
    assert line =~ "roster unreadable"
    assert line =~ "catalogue_declares_no_name"
    assert line =~ absent
  end

  # An installed catalogue with no business role is legitimate; were it an error, lcars_roles would
  # fail the whole roster and the human converger would decide nothing at all.
  @tag :tmp_dir
  test "report/1 of a catalogue with no business role still renders the system logins",
       %{tmp_dir: tmp} do
    root = Path.join(tmp, "empty")
    File.mkdir_p!(Path.join(root, Fleet.Catalogue.rel(:cap_profiles)))
    File.write!(Path.join(root, "catalogue.yaml"), "api_version: 1\nname: empty\n")

    assert {:ok, logins} = Roster.report(root)
    assert "system_architect" in logins
    assert Enum.all?(logins, &String.starts_with?(&1, "system_"))
  end

  # A raise in `lcars tool roles` must stay a refusal: a half roster would admit the missing logins.
  @tag :tmp_dir
  test "report/1 turns a login the forge cannot hold into an error, never a partial roster",
       %{tmp_dir: tmp} do
    root = Path.join(tmp, "long")
    profiles = Path.join(root, Fleet.Catalogue.rel(:cap_profiles))
    File.mkdir_p!(profiles)
    File.write!(Path.join(root, "catalogue.yaml"), "api_version: 1\nname: long\n")
    role = String.duplicate("r", 40)

    File.write!(
      Path.join(profiles, "#{role}.yaml"),
      "kind: CapabilityProfile\nmetadata:\n  name: #{role}\nspec: {}\n"
    )

    assert {:error, line} = Roster.report(root)
    assert line =~ "roster unreadable"
    assert line =~ "long_#{role}"
    assert Fleet.Catalogue.root() != root, "the global root is restored after a raise"
  end

  test "role_names maps every login back to ITS role; org is the catalogue's declared name; system_account is received, not restated",
       %{tf: tf, roster: roster, login: login} do
    expected = Map.new(roster, fn r -> {login.(r.name), r.name} end)
    assert tf["role_names"] == expected

    {:ok, manifest} =
      YamlElixir.read_from_file(Path.join(Fleet.Catalogue.root(), "catalogue.yaml"))

    assert tf["org"] == manifest["name"]
    assert tf["system_account"] == Fleet.Credentials.ForgeIdentity.system_identity().name
  end
end
