defmodule Fleet.Pilot.MergeAndPromoteOrgTest do
  @moduledoc """
  Lot 5 at the merge seal: a PR of a member that changes a path its org holds is refused, before
  any merge, unless its ticket is a mandate of the org — whatever pushed the change (a CI trial, a
  lot, a forge branch). Off, outside every org, or a forge that cannot tell: the seal goes on.
  The stub's merge fails and reads back not merged: a seal that passed the wall says `{:merge, _}`.
  """
  # Serial: switches and the org's code root are node-global configuration.
  use ExUnit.Case, async: false

  alias Fleet.Pilot.MergeAndPromote
  alias Fleet.TestEnv

  @moduletag :tmp_dir

  defmodule OrgForge do
    def get_issue("fleet/basilisk", 5, _o),
      do: {:ok, %{"body" => "brief\n" <> Fleet.OrgMandate.marker("fleet/site", nil)}}

    def get_issue(_repo, _n, _o), do: {:ok, %{"body" => "an ordinary ticket"}}

    def pr_files(_repo, 70, _o), do: {:error, :timeout}
    def pr_files(_repo, _pr, _o), do: {:ok, Process.get(:pr_files, ["src/a.ex", "COPYING"])}

    def pr_review_state(_repo, _n, _opts),
      do: {:ok, %{verdicts: %{}, reviewers: [], outcome: :no_jury}}

    def merge_pr(_r, _pr, _o), do: {:error, {:http, :timeout, "cut"}}
    def get_pull(_r, _pr, _o), do: {:ok, %{"merged" => false, "state" => "open"}}

    def post_comment(r, n, b, o) do
      send(self(), {:comment, r, n, b, o})
      {:ok, :posted}
    end

    def set_stage(_r, _n, _s, _o), do: {:ok, :posted}
    def close_issue(_r, _n, _o), do: {:ok, :closed}
  end

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "projects")
    for p <- ~w(site basilisk), do: File.mkdir_p!(Path.join(root, p))

    Fleet.Support.OrgFixture.declare!(root,
      meta: "site",
      members: ~w(basilisk),
      owns: ["LICENSE"]
    )

    for {k, v} <- [
          project_org_code_root: root,
          project_org_enabled: true,
          project_org_owned_paths: true,
          credentials_role_tokens_dir: tmp
        ],
        do: TestEnv.put_env_restoring(:lcars_fleet, k, v)

    TestEnv.put_role_token!("gatekeeper", "GK-TOKEN")
    TestEnv.put_role_token!("chief", "CHIEF-TOKEN")
    :ok
  end

  defp seal(repo, pr, issue),
    do:
      MergeAndPromote.merge_and_promote(OrgForge, repo, pr, issue, "engineer", [token: "t"],
        base_branch: "main"
      )

  test "a PR changing a held path, outside a mandate: refused before any merge, said on the PR" do
    Process.put(:pr_files, ["src/a.ex", "LICENSE"])
    assert {:error, {:off_limits, "LICENSE"}} = seal("fleet/basilisk", 7, 9)
    assert_received {:comment, "fleet/basilisk", 7, body, _}
    assert body =~ "Chemin de l'org"
  end

  test "a move away from a held path is a change of it" do
    Process.put(:pr_files, ["COPYING", "LICENSE"])
    assert {:error, {:off_limits, "LICENSE"}} = seal("fleet/basilisk", 7, 9)
  end

  test "a mandate of the org may change it: the seal goes on" do
    Process.put(:pr_files, ["LICENSE"])
    assert {:error, {:merge, _}} = seal("fleet/basilisk", 7, 5)
  end

  test "nothing held touched, a repository in no org, the guard off: the seal goes on" do
    assert {:error, {:merge, _}} = seal("fleet/basilisk", 7, 9)

    Process.put(:pr_files, ["LICENSE"])
    assert {:error, {:merge, _}} = seal("fleet/kraken", 7, 9)

    Application.put_env(:lcars_fleet, :project_org_owned_paths, false)
    assert {:error, {:merge, _}} = seal("fleet/basilisk", 7, 9)
  end

  test "changed paths the forge cannot list: the seal goes on, logged" do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:merge, _}} = seal("fleet/basilisk", 70, 9)
      end)

    assert log =~ "sealing without the off-limits wall"
  end
end
