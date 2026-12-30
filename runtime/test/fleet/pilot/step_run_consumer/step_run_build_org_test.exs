defmodule Fleet.Pilot.StepRunConsumer.StepRunBuildOrgTest do
  @moduledoc """
  Lot 5 on the pilot side: a producer's delivery in a member project carries, as `off_limits`, what
  the org holds there — unless its ticket is a mandate of that org. Off, or outside every org,
  nothing is held and the ticket is not read. Real org declarations, injected forge.
  """
  # Serial: the switches and the org's code root are node-global configuration.
  use ExUnit.Case, async: false

  alias Fleet.Pilot.StepRunConsumer.StepRunBuild
  alias Fleet.TestEnv

  @moduletag :tmp_dir

  defmodule TicketForge do
    def get_issue("fleet/basilisk", 5, _opts),
      do: {:ok, %{"body" => "brief\n" <> Fleet.OrgMandate.marker("fleet/site", nil)}}

    def get_issue("fleet/basilisk", 9, _opts), do: {:error, :timeout}

    def get_issue(repo, n, _opts) do
      send(self(), {:read, repo, n})
      {:ok, %{"body" => "an ordinary ticket"}}
    end
  end

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "projects")
    for p <- ~w(site basilisk kraken), do: File.mkdir_p!(Path.join(root, p))

    Fleet.Support.OrgFixture.declare!(root,
      meta: "site",
      members: ~w(basilisk),
      owns: ["LICENSE"]
    )

    TestEnv.put_env_restoring(:lcars_fleet, :project_org_code_root, root)
    TestEnv.put_env_restoring(:lcars_fleet, :project_org_enabled, true)
    TestEnv.put_env_restoring(:lcars_fleet, :project_org_owned_paths, true)
    :ok
  end

  defp off_limits(repo, n) do
    seams = %StepRunBuild.Seams{
      repo: repo,
      remote: "origin",
      role_emails: fn _role -> [] end,
      deliverable_mode_fun: fn _role, _root -> {:ok, "git_native"} end,
      forge_client: TicketForge,
      forge_opts: []
    }

    route = %{intent: :review, next_assignee: nil, next_step: nil}

    StepRunBuild.build(%{"pod_id" => "p1"}, n, "engineer", route, seams, true).deliverable_opts.off_limits
  end

  test "a member's own ticket: its delivery keeps off what the org holds" do
    assert off_limits("fleet/basilisk", 7) == ["LICENSE"]
    assert_received {:read, "fleet/basilisk", 7}
  end

  test "a mandate of the org: nothing held" do
    assert off_limits("fleet/basilisk", 5) == []
  end

  test "a ticket that cannot be read: unknown, never « nothing held »" do
    assert {:unknown, {:provenance_unreadable, {:ticket_unreadable, 9, {:error, :timeout}}}} =
             off_limits("fleet/basilisk", 9)
  end

  test "outside every org, or the guard off: nothing held, the ticket unread" do
    assert off_limits("fleet/kraken", 7) == []
    Application.put_env(:lcars_fleet, :project_org_owned_paths, false)
    assert off_limits("fleet/basilisk", 7) == []
    refute_received {:read, _, _}
  end
end
