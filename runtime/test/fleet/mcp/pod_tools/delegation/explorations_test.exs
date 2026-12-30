defmodule Fleet.MCP.PodTools.Delegation.ExplorationsTest do
  @moduledoc """
  `exploration_snapshot` through the tool dispatch: who may call it, which branch it copies, and
  every refusal named — another project, a branch that is no ticket's, a ticket that is not a
  closed exploration, a number that names several branches. The forge is a stub (the issue's state
  and labels, the branches, from the process); the copy itself is the snapshotter seam, proven over
  a real forge in `Fleet.Project.ExplorationSnapshotTest`.
  """
  # Serialized: the forge seam, the snapshotter seam and the pod resolver are global.
  use ExUnit.Case, async: false

  alias Fleet.MCP.PodTools
  alias Fleet.TestEnv

  @repo "fleet/bound"

  defmodule Forge do
    @behaviour Fleet.MCP.PodTools.Delegation.ForgeClient

    @impl true
    def get_issue(_repo, n, _opts) do
      labels = Enum.map(Process.get(:labels, ["stage/explored"]), &%{"name" => &1})
      {:ok, %{"number" => n, "state" => Process.get(:state, "closed"), "labels" => labels}}
    end

    @impl true
    def list_branches(_repo, _opts) do
      case Process.get(:branches, []) do
        {:error, _} = err -> err
        names -> {:ok, Enum.map(names, &%{name: &1, sha: "abc", message: "m"})}
      end
    end

    @impl true
    def parse_feature_branch(head), do: Fleet.Forge.Protocol.parse_feature_branch(head)

    @impl true
    def list_pulls(_repo, _opts), do: {:ok, []}
    @impl true
    def merged_pr_of_issue(_repo, _n, _opts), do: :none
    @impl true
    def create_issue(_repo, _title, _body, _opts), do: {:ok, 1}
    @impl true
    def add_label(_repo, _n, _label, _opts), do: {:ok, :added}
    @impl true
    def repo_label_id(_repo, _name, _opts), do: {:ok, 1}
    @impl true
    def list_open_issues(_repo, _opts), do: {:ok, []}
    @impl true
    def get_route(_repo, _n, _opts), do: :none

    @impl true
    def pr_review_state(_repo, _index, _opts),
      do: {:ok, %{verdicts: %{}, reviewers: [], records: [], outcome: :no_jury}}

    @impl true
    def post_comment(_repo, _n, _body, _opts), do: {:ok, %{}}
    @impl true
    def close_issue(_repo, _n, _opts), do: {:ok, %{}}
    @impl true
    def close_pr(_repo, _index, _opts), do: {:ok, %{}}

    # Taking a copy never deletes the kept branch.
    @impl true
    def delete_branch(_repo, branch, _opts) do
      send(self(), {:deleted, branch})
      {:ok, :deleted}
    end
  end

  setup do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_forge_client, Forge)

    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _pod_id ->
      {:ok, %{role: Process.get(:role, "architect"), repo: @repo}}
    end)

    TestEnv.put_env_restoring(:lcars_fleet, :mcp_exploration_snapshotter, fn repo, branch, opts ->
      send(self(), {:snapshot, repo, branch, opts})

      {:ok,
       %{
         repo: repo,
         branch: branch,
         commit: "c0ffee",
         base: "ba5e",
         path: "/w/demo/explored/#{branch}",
         subpath: opts[:path],
         files: 3,
         bytes: 120,
         quarantined: ["CLAUDE.md"],
         links_removed: [],
         replaced: false,
         log: [%{sha: "c0ffee", title: "poc", author: "Eve <eve@lab>", date: "2026-11-29"}],
         log_truncated: false
       }}
    end)

    :ok
  end

  defp call(args) do
    pod = "pod-arch-#{System.unique_integer([:positive])}"
    PodTools.handle_tool_call("exploration_snapshot", args, %{pod_id: pod})
  end

  defp ok(args) do
    assert {:ok, %{content: [%{"text" => txt}]}, _} = call(args)
    Jason.decode!(txt)
  end

  defp refused(args) do
    assert {:error, reason, _} = call(args)
    refute_received {:snapshot, _, _, _}
    reason
  end

  test "by its number: the ticket's one branch is copied, and the answer says where, what, how big" do
    Process.put(:branches, ["main", "lcars/issue-9-engineer", "lcars/issue-19-engineer"])

    r = ok(%{"number" => 9})

    assert_received {:snapshot, @repo, "lcars/issue-9-engineer", [path: nil]}
    assert r["issue"] == 9 and r["branch"] == "lcars/issue-9-engineer"
    assert r["path"] == "/w/demo/explored/lcars/issue-9-engineer"
    assert r["commit"] == "c0ffee" and r["base"] == "ba5e" and r["bytes"] == 120
    assert [%{"sha" => "c0ffee", "title" => "poc", "author" => _, "date" => _}] = r["log"]
    assert r["readers"] =~ "n'est vue que de toi"
    refute_received {:deleted, _}
  end

  test "by its branch, with a sub-path; the bound project may be named, an empty path is the tree" do
    r = ok(%{"branch" => "lcars/issue-9-engineer", "path" => "poc/src", "repo" => @repo})
    assert_received {:snapshot, @repo, "lcars/issue-9-engineer", [path: "poc/src"]}
    assert r["subpath"] == "poc/src"

    ok(%{"branch" => "lcars/issue-9-engineer", "path" => ""})
    assert_received {:snapshot, @repo, "lcars/issue-9-engineer", [path: nil]}
  end

  test "a number naming several branches: the refusal lists them, the branch then goes through" do
    Process.put(:branches, ["lcars/issue-9-engineer", "lcars/issue-9-architect"])

    assert {:several_branches, 9, ["lcars/issue-9-architect", "lcars/issue-9-engineer"]} =
             refused(%{"number" => 9})

    ok(%{"branch" => "lcars/issue-9-engineer"})
    assert_received {:snapshot, @repo, "lcars/issue-9-engineer", _}
  end

  test "refused: a branch of another project" do
    assert {:not_your_project, "fleet/other"} =
             refused(%{"branch" => "lcars/issue-9-engineer", "repo" => "fleet/other"})
  end

  test "refused: a branch that is not a ticket's delivery branch" do
    for branch <- ["main", "workshop", "ops", "v1.0", "refs/heads/lcars/issue-9-engineer"] do
      assert {:not_an_exploration_branch, ^branch} = refused(%{"branch" => branch})
    end
  end

  test "refused: a ticket that is not a closed exploration" do
    Process.put(:branches, ["lcars/issue-9-engineer"])

    Process.put(:state, "open")
    assert {:not_a_closed_exploration, 9, _} = refused(%{"number" => 9})
    assert {:not_a_closed_exploration, 9, _} = refused(%{"branch" => "lcars/issue-9-engineer"})

    Process.put(:state, "closed")
    Process.put(:labels, ["stage/merged"])
    assert {:not_a_closed_exploration, 9, _} = refused(%{"number" => 9})

    Process.put(:labels, ["stage/retired"])
    assert {:not_a_closed_exploration, 9, _} = refused(%{"number" => 9})

    Process.put(:labels, [])
    assert {:not_a_closed_exploration, 9, _} = refused(%{"number" => 9})
  end

  test "refused: no branch for the ticket, or a forge that cannot list them" do
    Process.put(:branches, ["main"])
    assert {:no_branch, 9} = refused(%{"number" => 9})

    Process.put(:branches, {:error, :timeout})
    assert {:forge_unreachable, {:list_branches, :timeout}} = refused(%{"number" => 9})
  end

  test "refused: neither a number nor a branch, or both" do
    assert {:number_or_branch, _} = refused(%{})

    assert {:number_or_branch, _} =
             refused(%{"number" => 9, "branch" => "lcars/issue-9-engineer"})
  end

  test "refused: a pod that is not the project's architect" do
    Process.put(:role, "engineer")
    assert :forbidden_not_architect = refused(%{"number" => 9})
  end

  test "the tool is a gesture, and its description says who reads the copy" do
    assert PodTools.tool_effect("exploration_snapshot") == :mutation

    tool = PodTools.get_tools()["exploration_snapshot"]
    description = to_string(tool[:description] || tool["description"])

    assert description =~ "explored/<branch>/"
    assert description =~ "THE COPY IS YOURS ALONE"
    assert description =~ "`lot`"
  end
end
