defmodule Fleet.Pilot.StepRunConsumer.GatekeeperEscalationCatalogueTest do
  @moduledoc """
  C2 — the gatekeeper's profile is read in its project's catalogue.

  The gatekeeper is a system role (its account is the system's, whatever catalogue asks), but a
  catalogue may overlay its PROFILE for its projects. The escalation resolved it in the default
  catalogue only: a project's overlay never applied. The loader here reports the root it is asked
  in, then refuses, so nothing is spawned.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Fleet.Pilot.StepRunConsumer.GatekeeperEscalation

  @moduletag :tmp_dir

  defmodule Queue do
    def enqueue(_pod_id, _attrs), do: {:ok, %{id: "corr-1"}}
  end

  defmodule RootSpyLoader do
    def load(_role), do: {:error, :asked_without_root}

    def load(role, root) do
      send(self(), {:loaded_in, role, root})
      {:error, :stop_here}
    end
  end

  setup %{tmp_dir: tmp} do
    %{install_dir: dir, root: root} = Fleet.Test.BizCatalogueFixture.write!(tmp)
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :catalogue_install_dirs, [dir])
    %{biz_root: root}
  end

  test "a biz project's gatekeeper is resolved in the biz catalogue", %{biz_root: root} do
    seams = %GatekeeperEscalation.Seams{
      task_queue: Queue,
      spawner: __MODULE__.UnusedSpawner,
      repo: "biz/boutique",
      forge: __MODULE__.UnusedForge,
      forge_opts: [],
      loader: RootSpyLoader
    }

    card = %{"name" => "standard"}

    capture_log(fn ->
      assert {:error, {:gatekeeper_spawn, :stop_here}} =
               GatekeeperEscalation.dispatch(card, "build", %{}, %{}, 42, "biz-dev", seams)
    end)

    gatekeeper = Fleet.Project.Roles.gatekeeper_role()
    assert_received {:loaded_in, ^gatekeeper, ^root}
  end
end
