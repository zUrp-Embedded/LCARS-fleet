defmodule Fleet.Project.SasOrgDiscoveryTest do
  @moduledoc """
  The contribution sas org is invisible to the fleet: neither the poller's discovery nor
  `Migration.reconcile` walks it.

  The sas org (`LCARS_SAS_ORG`, laid by the forge recipe's `instance/sas.tf`) holds temporary
  repositories carrying contributions the captain has not approved yet. Both discoveries walk the
  installed catalogues' orgs (`Fleet.Catalogue.installed_names/0`), and `Migration.reconcile`
  imports every repository whose `main` carries a `.lcars.json`: a sas repository walked by either
  would be treated as a project. `forge-gestures.sh cmd_install` refuses a catalogue of that name
  upstream; these witnesses hold the runtime half.

  The forge doubles answer for EVERY org, the sas org included, with a declared repository there:
  the only thing keeping it out is the list the two discoveries walk. Adding the sas org to that
  list turns every test here red. A neighbouring installed catalogue (`voisin`) is laid beside the
  bundled one, so a discovery that walked nothing would not pass for one that skipped the sas org.
  """
  use ExUnit.Case, async: false

  alias Fleet.Pilot.Poller
  alias Fleet.Project.Onboard.Migration

  @moduletag :tmp_dir

  @observer :sas_org_discovery_observer
  @sas_repo "contribution"

  # The poller lists from its own process: the double reports to the registered test process.
  # Only the sas org carries the repository here — a catalogue repository would go on to the
  # admission gate, which is not what these witnesses measure.
  defmodule Forge do
    @moduledoc false
    @observer :sas_org_discovery_observer

    def list_org_repos(org, _opts) do
      send(@observer, {:listed, org})

      if org == Fleet.Facts.get!("LCARS_SAS_ORG"),
        do: {:ok, [%{"full_name" => "#{org}/contribution"}]},
        else: {:ok, []}
    end

    def list_open_issues(_r, _o), do: {:ok, []}
    def list_open_pulls(_r, _o), do: {:ok, []}
  end

  # Every org carries a declared repository: reconcile would report it if it walked that org.
  defmodule Repo do
    @moduledoc false
    def list_org_repos(org, _fc) do
      send(self(), {:listed, org})
      {:ok, ["#{org}/contribution"]}
    end
  end

  defmodule Files do
    @moduledoc false
    def get_file(_repo, ".lcars.json", _fc),
      do: {:ok, %{content: ~s({"schema":"declaration"}), sha: "deadbeef"}}

    def get_file(_repo, "catalogue.yaml", _fc), do: {:error, :not_found}
  end

  setup %{tmp_dir: dir} do
    sas = Fleet.Facts.get!("LCARS_SAS_ORG")

    # The installed material: one neighbouring catalogue beside the bundled one.
    install = Path.join(dir, "installed")
    File.mkdir_p!(Path.join(install, "voisin"))
    manifest = Path.join([install, "voisin", "catalogue.yaml"])
    File.write!(manifest, "api_version: 1\nname: voisin\n")
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :catalogue_install_dirs, [install])

    # No explicit scope: the poller follows the installed catalogues, as in production.
    Fleet.TestEnv.restore_env_on_exit(:lcars_fleet, :pilot_fleet_org)
    Application.delete_env(:lcars_fleet, :pilot_fleet_org)

    installed = Fleet.Catalogue.installed_names()
    assert "voisin" in installed, "instrument: the neighbouring catalogue must be installed"
    assert length(installed) >= 2, "instrument: the bundled catalogue and the neighbour"

    %{sas: sas, installed: installed, dir: dir}
  end

  test "the fact names an org that is not the system org", %{sas: sas} do
    assert sas != "", "LCARS_SAS_ORG is empty: nothing below would mean anything"
    assert sas != Fleet.Catalogue.system_org()
  end

  test "the installed-orgs list both discoveries walk does not carry the sas org", %{
    sas: sas,
    installed: installed
  } do
    refute sas in installed
    refute sas in Fleet.Project.Onboard.installed_orgs()
  end

  test "the poller's discovery never lists the sas org, and its repository is never seen", %{
    sas: sas,
    installed: installed
  } do
    Process.register(self(), @observer)

    {:ok, pid} =
      Poller.start_link(
        name: :"P_sas_#{System.unique_integer([:positive])}",
        human: "h",
        interval_ms: 60_000,
        forge_client: Forge,
        loader: fn -> %{} end
      )

    _ = ExUnit.CaptureLog.capture_log(fn -> Poller.force_poll(pid) end)
    orgs = Poller.stats(pid).orgs
    GenServer.stop(pid)

    # instrument: the pass ran over the installed catalogues' orgs
    assert orgs == installed
    assert_received {:listed, "voisin"}

    refute sas in orgs
    refute_received {:listed, ^sas}, "the poller asked the forge for the sas org's repositories"
  end

  test "Migration.reconcile(:check) never walks the sas org, and never reports its repository", %{
    sas: sas,
    dir: dir
  } do
    opts = [
      code_root: Path.join(dir, "code"),
      ops_root: Path.join(dir, "ops"),
      workshop_root: Path.join(dir, "workshop"),
      forge_repo: Repo,
      forge_files: Files
    ]

    entries = Migration.reconcile(:check, opts)
    repos = Enum.map(entries, & &1.repo)

    # instrument: the neighbour was walked, and its declared repository reported
    assert_received {:listed, "voisin"}
    assert "voisin/#{@sas_repo}" in repos

    refute_received {:listed, ^sas}, "reconcile asked the forge for the sas org's repositories"
    refute "#{sas}/#{@sas_repo}" in repos
    refute Enum.any?(repos, &String.starts_with?(&1, sas <> "/"))
  end
end
