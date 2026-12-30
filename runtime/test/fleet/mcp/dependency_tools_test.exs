defmodule Fleet.MCP.DependencyToolsTest do
  @moduledoc """
  Direct tool calls check edge writes, bound-repo authorization and returned scope.
  An added dependency does not stop an already-admitted step. These stubs verify
  that the closure caveat is communicated; they do not exercise forge enforcement.
  """
  use ExUnit.Case, async: false

  alias Fleet.MCP.PodTools
  alias Fleet.TestEnv

  defmodule Forge do
    @behaviour Fleet.MCP.PodTools.Delegation.ForgeClient

    def escalation_verdict(_repo, _n, _opts), do: {:ok, nil}

    def add_issue_dependency(repo, n, b, _opts) do
      send(self(), {:added, repo, n, b})
      Process.get(:write_result, {:ok, %{}})
    end

    def remove_issue_dependency(repo, n, b, _opts) do
      send(self(), {:removed, repo, n, b})
      Process.get(:write_result, {:ok, %{}})
    end

    # The graph a case lays down: number => the tickets it depends on, with their state — or
    # `{:error, _}` for a ticket whose dependencies the forge cannot list.
    def issue_dependencies(_r, n, _o) do
      send(self(), {:read, n})

      case Map.get(Process.get(:graph, %{}), n, []) do
        {:error, _} = err -> err
        deps -> {:ok, deps}
      end
    end

    def issue_blocks(_r, _n, _o), do: {:ok, []}

    @impl true
    def get_issue(_r, _n, _o), do: {:ok, %{"state" => "open"}}
    @impl true
    def list_pulls(_r, _o), do: {:ok, []}
    @impl true
    def parse_feature_branch(ref), do: Fleet.Forge.Protocol.parse_feature_branch(ref)
    @impl true
    def create_issue(_r, _t, _b, _o), do: {:ok, 1}
    @impl true
    def add_label(_r, _n, _l, _o), do: {:ok, :added}
    @impl true
    def repo_label_id(_r, _n, _o), do: {:ok, 1}
    @impl true
    def post_comment(_r, _n, _b, _o), do: {:ok, :posted}
    @impl true
    def close_issue(_r, _n, _o), do: {:ok, :closed}
    @impl true
    def close_pr(_r, _n, _o), do: {:ok, :closed}
    @impl true
    def list_open_issues(_r, _o), do: {:ok, []}
    @impl true
    def merged_pr_of_issue(_r, _n, _o), do: :none
    @impl true
    def get_route(_r, _n, _o), do: :none
    @impl true
    def pr_review_state(_r, _n, _o), do: {:ok, %{}}
  end

  setup do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_forge_client, Forge)

    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
      {:ok, %{role: "architect", repo: "fleet/demo"}}
    end)

    :ok
  end

  defp call(tool, args, state \\ %{pod_id: "pod-arch"}),
    do: PodTools.handle_tool_call(tool, args, state)

  defp decoded({:ok, %{content: [%{"text" => txt}]}, _}), do: Jason.decode!(txt)

  describe "declaring the order" do
    test "the edge is written on the forge, in the pod's OWN repo" do
      result = call("dependency_add", %{"number" => 9, "blocker" => 4}) |> decoded()

      assert_received {:added, "fleet/demo", 9, 4}
      assert result["edge"] == "added"
      assert result["issue"] == 9
      assert result["blocker"] == 4
    end

    test "the answer SAYS the edge does not stop a running ticket — only its closure" do
      result = call("dependency_add", %{"number" => 9, "blocker" => 4}) |> decoded()

      assert result["portee"] =~ "DÉJÀ en vol"
      assert result["portee"] =~ "ne l'arrête pas"
      assert result["portee"] =~ "FERMETURE"
    end

    test "lifting says the other risk: the last blocker gone makes the ticket closable now" do
      Process.put(:graph, %{9 => [%{"number" => 4, "state" => "open"}]})
      result = call("dependency_remove", %{"number" => 9, "blocker" => 4}) |> decoded()

      assert_received {:removed, "fleet/demo", 9, 4}
      assert result["edge"] == "removed"
      assert result["portee"] =~ "dernier bloqueur"
    end
  end

  describe "refusals" do
    test "a ticket cannot depend on itself — refused here, not discovered as an unclosable ticket" do
      assert {:error, {:self_dependency, 9}, _} =
               call("dependency_add", %{"number" => 9, "blocker" => 9})

      refute_received {:added, _, _, _}
    end

    test "non-integer or absent arguments are refused before any forge write" do
      assert {:error, :invalid_arguments, _} = call("dependency_add", %{"number" => 9})

      assert {:error, :invalid_arguments, _} =
               call("dependency_add", %{"number" => "9", "blocker" => 4})

      refute_received {:added, _, _, _}
    end

    test "a non-architect pod is refused, and nothing is written" do
      TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
        {:ok, %{role: "engineer", repo: "fleet/demo"}}
      end)

      assert {:error, :forbidden_not_architect, _} =
               call("dependency_add", %{"number" => 9, "blocker" => 4})

      assert {:error, :forbidden_not_architect, _} =
               call("dependency_remove", %{"number" => 9, "blocker" => 4})

      refute_received {:added, _, _, _}
      refute_received {:removed, _, _, _}
    end

    # A cycle is accepted by the forge, and every ticket on it then waits on the others for good.
    test "an edge that would close a cycle is refused with the cycle, and nothing is written" do
      Process.put(:graph, %{
        4 => [%{"number" => 6, "state" => "open"}],
        6 => [%{"number" => 9, "state" => "open"}]
      })

      assert {:error, {:dependency_cycle, "#9 → #4 → #6 → #9"}, _} =
               call("dependency_add", %{"number" => 9, "blocker" => 4})

      refute_received {:added, _, _, _}
    end

    test "a closed ticket blocks nothing: a chain through it is no cycle" do
      Process.put(:graph, %{
        4 => [%{"number" => 6, "state" => "closed"}],
        6 => [%{"number" => 9, "state" => "open"}]
      })

      assert {:ok, _, _} = call("dependency_add", %{"number" => 9, "blocker" => 4})
      assert_received {:added, "fleet/demo", 9, 4}
    end

    test "a forge that refuses the write propagates — never a success with no edge" do
      Process.put(:write_result, {:error, {:http, 500, "boom"}})

      assert {:error, {:dependency_write_refused, _, 500}, _} =
               call("dependency_add", %{"number" => 9, "blocker" => 4})
    end
  end

  # Gitea 1.26.1 answers an empty HTTP 500 to a duplicate edge, a missing one and the direct
  # inverse edge (`ErrDependencyExists`, `ErrDependencyNotExists`, `ErrCircularDependency`).
  # Seen on als-app #249: the edges were already where `supersedes` had put them.
  describe "the edge is already as asked" do
    test "adding an edge already there is a success that says so, and writes nothing" do
      Process.put(:graph, %{249 => [%{"number" => 250, "state" => "open"}]})

      result = call("dependency_add", %{"number" => 249, "blocker" => 250}) |> decoded()

      assert result["edge"] == "already_present"
      assert result["issue"] == 249
      assert result["blocker"] == 250
      assert result["portee"] =~ "Rien n'a été écrit"
      refute_received {:added, _, _, _}
    end

    test "a CLOSED blocker already on the ticket is an edge already there too" do
      Process.put(:graph, %{249 => [%{"number" => 250, "state" => "closed"}]})

      result = call("dependency_add", %{"number" => 249, "blocker" => 250}) |> decoded()

      assert result["edge"] == "already_present"
      refute_received {:added, _, _, _}
    end

    test "removing an edge already gone is a success that says so, and writes nothing" do
      Process.put(:graph, %{249 => [%{"number" => 250, "state" => "open"}]})

      result = call("dependency_remove", %{"number" => 249, "blocker" => 248}) |> decoded()

      assert result["edge"] == "already_absent"
      assert result["issue"] == 249
      assert result["blocker"] == 248
      assert result["portee"] =~ "Rien n'a été écrit"
      refute_received {:removed, _, _, _}
    end

    test "the decision costs one read of the ticket's blockers" do
      Process.put(:graph, %{249 => [%{"number" => 250, "state" => "open"}]})

      call("dependency_remove", %{"number" => 249, "blocker" => 248})

      assert_received {:read, 249}
      refute_received {:read, _}
    end
  end

  describe "the forge's other refusals, named" do
    test "the direct inverse edge is a cycle even when that ticket is closed — nothing written" do
      Process.put(:graph, %{4 => [%{"number" => 9, "state" => "closed"}]})

      assert {:error, {:dependency_cycle, "#9 → #4 → #9"}, _} =
               call("dependency_add", %{"number" => 9, "blocker" => 4})

      refute_received {:added, _, _, _}
    end

    test "a longer cycle through open tickets is still found, the blocker read only once" do
      Process.put(:graph, %{
        4 => [%{"number" => 6, "state" => "open"}],
        6 => [%{"number" => 9, "state" => "open"}]
      })

      assert {:error, {:dependency_cycle, "#9 → #4 → #6 → #9"}, _} =
               call("dependency_add", %{"number" => 9, "blocker" => 4})

      assert_received {:read, 9}
      assert_received {:read, 4}
      assert_received {:read, 6}
      refute_received {:read, _}
    end

    test "a refused add names the edit, both tickets and the HTTP status — not the bare body" do
      Process.put(:write_result, {:error, {:http, 500, %{"message" => "", "url" => "swagger"}}})

      assert {:error, {:dependency_write_refused, label, 500} = why, _} =
               call("dependency_add", %{"number" => 9, "blocker" => 4})

      assert label =~ "dependency_add"
      assert label =~ "#9"
      assert label =~ "#4"
      refute inspect(why) =~ "swagger"
    end

    test "a refused remove names the edit, both tickets and the HTTP status" do
      Process.put(:graph, %{9 => [%{"number" => 4, "state" => "open"}]})
      Process.put(:write_result, {:error, {:http, 422, ""}})

      assert {:error, {:dependency_write_refused, label, 422}, _} =
               call("dependency_remove", %{"number" => 9, "blocker" => 4})

      assert label =~ "dependency_remove"
      assert label =~ "#9"
      assert label =~ "#4"
    end

    test "a write that fails short of HTTP still names the edit" do
      Process.put(:write_result, {:error, {:transport, :timeout}})

      assert {:error, {:dependency_write_failed, label, {:transport, :timeout}}, _} =
               call("dependency_add", %{"number" => 9, "blocker" => 4})

      assert label =~ "#9"
      assert label =~ "#4"
    end
  end

  describe "the blockers cannot be read" do
    test "add: a named error, and no write attempted blind" do
      Process.put(:graph, %{9 => {:error, {:http, 500, ""}}})

      assert {:error, {:dependencies_unreadable, 9, {:http, 500, _}}, _} =
               call("dependency_add", %{"number" => 9, "blocker" => 4})

      refute_received {:added, _, _, _}
    end

    test "remove: a named error, and no write attempted blind" do
      Process.put(:graph, %{9 => {:error, {:transport, :econnrefused}}})

      assert {:error, {:dependencies_unreadable, 9, {:transport, :econnrefused}}, _} =
               call("dependency_remove", %{"number" => 9, "blocker" => 4})

      refute_received {:removed, _, _, _}
    end

    test "add: the blocker's own blockers unreadable — refused, nothing written" do
      Process.put(:graph, %{4 => {:error, {:http, 500, ""}}})

      assert {:error, {:dependency_graph_unreadable, {:dependencies_unreadable, 4, _}}, _} =
               call("dependency_add", %{"number" => 9, "blocker" => 4})

      refute_received {:added, _, _, _}
    end
  end
end
