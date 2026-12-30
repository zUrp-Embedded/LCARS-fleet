defmodule Fleet.SpawnerCapabilityCatalogueTest do
  @moduledoc """
  C2 — a role's capability is read in its project's catalogue.

  `role_has_capability?/3` authorizes the MCP delegation gates (`project_delegate`, `onboarder`):
  read in the default catalogue only, a role another catalogue declares had no capability at all,
  and a role both declare would be judged on the wrong profile. Measured with the `biz` catalogue,
  whose producer `biz-dev` exists only there.
  """
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    %{install_dir: dir} = Fleet.Test.BizCatalogueFixture.write!(tmp)
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :catalogue_install_dirs, [dir])
    :ok = Fleet.CapProfile.Image.publish!()
    on_exit(fn -> Fleet.CapProfile.Image.unpublish() end)
    :ok
  end

  test "a role of the project's catalogue has its capabilities there" do
    assert Fleet.Spawner.role_has_capability?("biz-dev", :producer, "biz/boutique")
  end

  test "without the project, the default catalogue is read — where this role does not exist" do
    refute Fleet.Spawner.role_has_capability?("biz-dev", :producer)
    refute Fleet.Spawner.role_has_capability?("biz-dev", :producer, "someone/sandbox")
  end

  test "a role of the default catalogue keeps its capability outside the catalogue orgs" do
    assert Fleet.Spawner.role_has_capability?("engineer", :producer, "someone/sandbox")
  end
end
