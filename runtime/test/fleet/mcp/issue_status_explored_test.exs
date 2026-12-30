defmodule Fleet.MCP.IssueStatusExploredTest do
  @moduledoc """
  `issue_status` on a closed exploration: its own outcome, `explored`, distinct from `merged` (a
  delivery) and from `closed_without_merge` (an abandon), with the branch that keeps its work —
  read on the forge. The forge is a stub; the issue's labels and branches come from the process.
  """
  # Serialized: the forge seam and the pod resolver are global.
  use ExUnit.Case, async: false

  alias Fleet.MCP.PodTools
  alias Fleet.TestEnv

  @repo "fleet/bound"

  defmodule Forge do
    @behaviour Fleet.MCP.PodTools.Delegation.ForgeClient

    @impl true
    def get_issue(_repo, n, _opts) do
      labels = Enum.map(Process.get(:labels, []), &%{"name" => &1})
      {:ok, %{"number" => n, "state" => "closed", "title" => "PoC UART", "labels" => labels}}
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

    # A status never deletes anything.
    @impl true
    def delete_branch(_repo, branch, _opts) do
      send(self(), {:deleted, branch})
      {:ok, :deleted}
    end
  end

  setup do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_forge_client, Forge)

    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _pod_id ->
      {:ok, %{role: "architect", repo: @repo}}
    end)

    :ok
  end

  defp status(n) do
    pod = "pod-arch-#{System.unique_integer([:positive])}"

    assert {:ok, %{content: [%{"text" => txt}]}, _} =
             PodTools.handle_tool_call("issue_status", %{"number" => n}, %{pod_id: pod})

    Jason.decode!(txt)
  end

  test "a closed exploration reads `explored`, with its kept branch, and no PR" do
    Process.put(:labels, ["stage/explored"])
    Process.put(:branches, ["main", "lcars/issue-9-engineer", "lcars/issue-19-engineer"])

    result = status(9)

    assert result["outcome"] == "explored"
    assert result["branch"] == "lcars/issue-9-engineer"
    refute Map.has_key?(result, "pr")
    refute_received {:deleted, _}
  end

  test "its branch gone or unreadable is said, never left out" do
    Process.put(:labels, ["stage/explored"])

    Process.put(:branches, ["main"])
    assert status(9)["branch"] == %{"error" => "not_found"}

    Process.put(:branches, {:error, :timeout})
    assert status(9)["branch"] == %{"error" => "forge_unreachable"}
  end

  test "INVERSE TWINS — the existing outcomes keep their meaning, and carry no branch" do
    Process.put(:branches, ["lcars/issue-9-engineer"])

    Process.put(:labels, ["stage/merged"])
    assert %{"outcome" => "merged"} = merged = status(9)
    refute Map.has_key?(merged, "branch")

    Process.put(:labels, ["stage/retired"])
    assert %{"outcome" => "closed_without_merge"} = retired = status(9)
    refute Map.has_key?(retired, "branch")

    Process.put(:labels, [])
    assert status(9)["outcome"] == "closed_without_merge"
  end

  test "the tool's description names the outcome, and says not to chain a code ticket on it" do
    tool = PodTools.get_tools()["issue_status"]
    description = to_string(tool[:description] || tool["description"])

    assert description =~ ~s("explored")
    assert description =~ ~s("branch")
    assert description =~ "do NOT chain a `code` ticket on it as on a merge"
  end
end
