defmodule Fleet.Pilot.StepDispatcher.ReviewLifecycle.RoleDispatchCatalogueTest do
  @moduledoc """
  C2 — a judge is resolved in its project's catalogue.

  The judge dispatch resolved every role in the default catalogue: a judge that only the
  project's catalogue declares (the `biz` card's `code-reviewer`) was unresolvable, the PR stuck
  on an incident; a judge both declare was spawned on the wrong profile. The loader here reports
  the catalogue root it is asked in.
  """
  use ExUnit.Case, async: false

  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Ctx
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.RoleDispatch

  @moduletag :tmp_dir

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

  defp ctx(repo) do
    %Ctx{
      forge: __MODULE__.UnusedForge,
      loader: RootSpyLoader,
      workflow_map_loader: fn _ -> %{} end,
      spawner: __MODULE__.UnusedSpawner,
      task_queue: __MODULE__.UnusedQueue,
      resolver: fn _repo, _opts -> {:ok, nil} end,
      repo: repo,
      forge_opts: [],
      wake_recovery: fn _, _, _ -> :ok end,
      opts: [incident_fun: fn _, _, _, _ -> :ok end]
    }
  end

  test "a biz PR's judge is resolved in the biz catalogue", %{biz_root: root} do
    judge = Fleet.Test.BizCatalogueFixture.judge()

    head = "lcars/issue-42-biz-dev"

    assert {:skipped, :no_role} =
             RoleDispatch.dispatch(:judge, 7, head, judge, ctx("biz/boutique"))

    assert_received {:loaded_in, ^judge, ^root}
  end

  test "outside the catalogue orgs the default catalogue is read, as before" do
    head = "lcars/issue-42-engineer"

    assert {:skipped, :no_role} =
             RoleDispatch.dispatch(:judge, 7, head, "reviewer", ctx("acme/w"))

    refute_received {:loaded_in, _, _}
  end
end
