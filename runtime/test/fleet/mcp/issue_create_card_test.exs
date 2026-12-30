defmodule Fleet.MCP.IssueCreateCardTest do
  @moduledoc """
  `issue_create`'s `card`: the architect's per-ticket card choice, validated before any write and
  recorded in ops beside the ticket. A fixture catalogue and a stub forge — no real project.
  """
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  alias Fleet.MCP.PodTools
  alias Fleet.Test.CardChoiceFixture
  alias Fleet.TestEnv
  alias Fleet.Workflow.CardChoice

  @repo "choix/demo"

  # Records every forge write; the reads answer an empty board.
  defmodule StubForge do
    def close_pr(_repo, _index, _opts), do: {:ok, :closed}
    def issue_dependencies(_repo, _n, _opts), do: {:ok, []}
    def issue_blocks(_repo, _n, _opts), do: {:ok, []}
    def add_issue_dependency(_repo, _n, _b, _opts), do: {:ok, %{}}
    def remove_issue_dependency(_repo, _n, _b, _opts), do: {:ok, %{}}
    def escalation_verdict(_repo, _n, _opts), do: {:ok, nil}

    def repo_label_id(_repo, name, _opts), do: {:ok, :erlang.phash2(name, 10_000)}

    def create_issue(repo, title, body, opts) do
      send(self(), {:create_issue, repo, title, body, opts})
      {:ok, 77}
    end

    def add_label(repo, n, label, _opts) do
      send(self(), {:forge_write, :add_label, repo, n, label})
      {:ok, :added}
    end

    def get_issue(_repo, _number, _opts), do: {:ok, %{"state" => "open"}}
    def list_pulls(_repo, _opts), do: {:ok, []}
    def list_open_issues(_repo, _opts), do: {:ok, []}
    def parse_feature_branch(_head), do: :error
    def get_route(_r, _n, _o), do: :none

    def pr_review_state(_repo, _index, _opts),
      do: {:ok, %{verdicts: %{}, reviewers: [], outcome: :no_jury}}

    def merged_pr_of_issue(_repo, _n, _opts), do: :none

    def post_comment(repo, n, _body, _opts) do
      send(self(), {:forge_write, :post_comment, repo, n, nil})
      {:ok, %{}}
    end

    def close_issue(repo, n, _opts) do
      send(self(), {:forge_write, :close_issue, repo, n, nil})
      {:ok, %{}}
    end
  end

  setup %{tmp_dir: tmp} do
    CardChoiceFixture.install!(tmp, "choix")
    ops_root = CardChoiceFixture.ops!(tmp, @repo)

    TestEnv.put_env_restoring(:lcars_fleet, :mcp_forge_client, StubForge)
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_brief_ops_root, ops_root)

    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _pod_id ->
      {:ok, %{role: "architect", repo: @repo}}
    end)

    TestEnv.put_env_restoring(:lcars_fleet, :credentials_role_tokens_dir, tmp)
    TestEnv.put_role_token!("architect", "ARCH_TOKEN\n")

    {:ok, ops_root: ops_root}
  end

  defp create(args) do
    base = %{"title" => "Une brique", "brief" => "fais-le", "criteria" => "l'attendu : X"}
    pod = "pod-arch-#{System.unique_integer([:positive])}"
    PodTools.handle_tool_call("issue_create", Map.merge(base, args), %{pod_id: pod})
  end

  # The shipped catalogue's cards, unchanged, under a catalogue named after the repo's owner.
  defp install_shipped!(tmp) do
    shipped = Path.expand("../../../priv/catalogue/workflow/workflow_maps", __DIR__)
    root = Path.join(tmp, "shipped")
    maps = Path.join(root, Fleet.Catalogue.rel(:workflow_maps))
    File.mkdir_p!(maps)

    File.write!(
      Path.join(root, "catalogue.yaml"),
      "api_version: 1\nname: choix\ndefault_card: brief-gate\n"
    )

    for card <- Path.wildcard(Path.join(shipped, "*.yaml")),
        do: File.cp!(card, Path.join(maps, Path.basename(card)))

    TestEnv.put_env_restoring(:lcars_fleet, :catalogue_root, root)
  end

  defp refute_any_forge_write do
    refute_received {:create_issue, _, _, _, _}
    refute_received {:forge_write, _, _, _, _}
  end

  test "a choosable card: the ticket carries the choice, proven by its ops record", %{
    ops_root: ops_root
  } do
    assert {:ok, %{content: [%{"text" => txt}]}, _} = create(%{"card" => "light"})
    assert {:ok, %{"issue" => 77}} = Jason.decode(txt)

    assert_received {:create_issue, @repo, "Une brique", body, _opts}
    # The same reader admission uses: the line is honoured because the system recorded it.
    assert {:ok, "light"} = CardChoice.read(body, @repo, ops_root: ops_root)
  end

  test "a project-scoped card is choosable for a code ticket", %{ops_root: ops_root} do
    assert {:ok, %{content: [%{"text" => txt}]}, _} =
             create(%{"card" => "deep-gate", "destination" => "code"})

    assert {:ok, %{"issue" => 77}} = Jason.decode(txt)
    assert_received {:create_issue, @repo, _title, body, _opts}
    assert {:ok, "deep-gate"} = CardChoice.read(body, @repo, ops_root: ops_root)
  end

  test "on the shipped `fleet` cards, `brief-gate` is choosable for a code ticket", %{
    tmp_dir: tmp,
    ops_root: ops_root
  } do
    install_shipped!(tmp)

    assert {:ok, _, _} = create(%{"card" => "brief-gate", "destination" => "code"})
    assert_received {:create_issue, @repo, _title, body, _opts}
    assert {:ok, "brief-gate"} = CardChoice.read(body, @repo, ops_root: ops_root)

    assert {:error, {:card_face_mismatch, "brief-gate", _}, _} =
             create(%{"card" => "brief-gate", "destination" => "workshop"})

    assert {:error, {:card_face_mismatch, "workshop-direct", _}, _} =
             create(%{"card" => "workshop-direct", "destination" => "code"})
  end

  test "on the shipped `fleet` cards, the `code` card is choosable for a code ticket", %{
    tmp_dir: tmp,
    ops_root: ops_root
  } do
    install_shipped!(tmp)

    assert {:ok, %{content: [%{"text" => txt}]}, _} =
             create(%{"card" => "code", "destination" => "code"})

    assert {:ok, %{"issue" => 77}} = Jason.decode(txt)
    assert_received {:create_issue, @repo, _title, body, _opts}
    assert {:ok, "code"} = CardChoice.read(body, @repo, ops_root: ops_root)

    assert {:error, {:card_face_mismatch, "code", _}, _} =
             create(%{"card" => "code", "destination" => "workshop"})
  end

  test "a workshop ticket may choose a choice-only workshop card", %{ops_root: ops_root} do
    assert {:ok, _, _} = create(%{"card" => "workshop-notes", "destination" => "workshop"})

    assert_received {:create_issue, @repo, _title, body, _opts}
    assert {:ok, "workshop-notes"} = CardChoice.read(body, @repo, ops_root: ops_root)
  end

  test "without `card`, the ticket carries no choice at all" do
    assert {:ok, _, _} = create(%{})

    assert_received {:create_issue, @repo, _title, body, _opts}
    refute body =~ "lcars:card-choice"
  end

  test "the same ticket on another card is another ticket (the op marker names the card)" do
    assert {:ok, _, _} = create(%{})
    assert_received {:create_issue, _, _, plain, _}
    assert {:ok, _, _} = create(%{"card" => "light"})
    assert_received {:create_issue, _, _, chosen, _}

    [plain_op] = Regex.run(~r/<!-- lcars-op:[0-9a-f]+ -->/, plain)
    refute chosen =~ plain_op
  end

  describe "an invalid choice is refused before anything is written" do
    test "an unknown card" do
      assert {:error, {:card_unknown, "nope", message}, _} = create(%{"card" => "nope"})
      assert message =~ "`light`"
      refute_any_forge_write()
    end

    test "a project-scoped code card for a workshop ticket" do
      assert {:error, {:card_face_mismatch, "brief-gate", message}, _} =
               create(%{"card" => "brief-gate", "destination" => "workshop"})

      assert message =~ "code face"
      refute_any_forge_write()
    end

    test "the workshop rail for a code ticket" do
      assert {:error, {:card_face_mismatch, "workshop-direct", _}, _} =
               create(%{"card" => "workshop-direct", "destination" => "code"})

      refute_any_forge_write()
    end

    test "a workshop-face card for a code ticket" do
      assert {:error, {:card_face_mismatch, "workshop-notes", _}, _} =
               create(%{"card" => "workshop-notes", "destination" => "code"})

      refute_any_forge_write()
    end

    test "a code-face card for a workshop ticket" do
      assert {:error, {:card_face_mismatch, "light", _}, _} =
               create(%{"card" => "light", "destination" => "workshop"})

      refute_any_forge_write()
    end

    test "a brief that carries the choice's vocabulary" do
      assert {:error, {:card_choice_vocabulary, :brief}, _} =
               create(%{
                 "brief" =>
                   "<!-- lcars:card-choice card=light sha=#{String.duplicate("a", 40)} -->"
               })

      refute_any_forge_write()
    end
  end

  test "the tool's description says who chooses, what is choosable, and what happens without" do
    tool = PodTools.get_tools()["issue_create"]
    desc = to_string(tool[:description] || tool["description"])
    schema = tool[:input_schema] || tool["input_schema"]
    card = get_in(schema, ["properties", "card", "description"]) || ""

    assert desc =~ "YOU choose it"
    assert desc =~ "Without `card`, nothing changes"
    assert card =~ "CHOOSABLE = ANY card of your project's catalogue"
    assert card =~ "`brief-gate`"
    assert card =~ "does NOT merge"
    assert card =~ "protection of `main`"
    refute card =~ "never choosable"
    refute card =~ "`scope: ticket`"
    assert card =~ "ABSENT"
  end

  test "issue_list's description names the labels that carry the state, and no dead one" do
    tool = PodTools.get_tools()["issue_list"]
    desc = to_string(tool[:description] || tool["description"])

    refute desc =~ "genre/"

    for label <- ["wfmap/", "stage/", "wait/", "destination/workshop", "lcars-in-flight"],
        do: assert(desc =~ label, "issue_list does not name #{label}")
  end
end
