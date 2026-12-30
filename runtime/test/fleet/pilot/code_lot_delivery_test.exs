defmodule Fleet.Pilot.CodeLotDeliveryTest do
  @moduledoc """
  A code ticket that carries a lot, from end to end: the lot published by `issue_create` from the
  workshop face (orphan of `main`, as every lot is), the ticket dispatched, the producer's
  workspace made from what the dispatch decided, the producer taking a file of the lot, then the
  gates a `ci_trial` and a delivery go through (`Deliverable.gate_base/1` then
  `Deliverable.publish/1`), and the provenance the merge seal verifies
  (`Provenance.Verifier.verify_content/2`).

  The forge is a local bare repository; only the dispatcher's forge read (`:project_resolver`) is
  a stand-in, answering what `git ls-remote` would.
  """
  # Serial: the forge configuration and the role tokens are global.
  use ExUnit.Case, async: false

  import Fleet.Pilot.DispatcherBench

  alias Fleet.MCP.PodTools
  alias Fleet.Pilot.StepDispatcher
  alias Fleet.ProjectBootstrap.Phase.Clone
  alias Fleet.TestEnv
  alias Fleet.Workflow.Deliverable
  alias Fleet.Workflow.Provenance.Verifier

  @moduletag :tmp_dir
  @moduletag :requires_git
  @moduletag :requires_bwrap
  @moduletag :requires_prlimit
  @repo "fleet/demo"
  @producer "engineer@lcars.local"

  defmodule Forge do
    @behaviour Fleet.MCP.PodTools.Delegation.ForgeClient

    @impl true
    def create_issue(repo, title, body, _opts) do
      send(self(), {:created, repo, title, body})
      {:ok, 7}
    end

    @impl true
    def add_label(_r, _n, _l, _o), do: {:ok, %{}}
    @impl true
    def repo_label_id(_r, _n, _o), do: {:ok, 1}
    @impl true
    def get_issue(_r, _n, _o), do: {:ok, %{"state" => "open"}}
    @impl true
    def list_pulls(_r, _o), do: {:ok, []}
    @impl true
    def list_open_issues(_r, _o), do: {:ok, []}
    @impl true
    def parse_feature_branch(ref), do: Fleet.Forge.Protocol.parse_feature_branch(ref)
    @impl true
    def get_route(_r, _n, _o), do: :none
    @impl true
    def pr_review_state(_r, _n, _o), do: {:ok, %{}}
    @impl true
    def post_comment(_r, _n, _b, _o), do: {:ok, %{}}
    @impl true
    def close_issue(_r, _n, _o), do: {:ok, %{}}
    @impl true
    def close_pr(_r, _n, _o), do: {:ok, %{}}
    @impl true
    def merged_pr_of_issue(_r, _n, _o), do: :none
  end

  defp g(dir, args), do: System.cmd("git", ["-C", dir] ++ args, stderr_to_stdout: true)

  defp rev(dir, rev) do
    {out, 0} = g(dir, ["rev-parse", rev])
    String.trim(out)
  end

  # The forge: the workshop face (the lot's lineage) and the code face, `main`, with no commit in
  # common — the layout every project has.
  defp forge_fixture(tmp, human) do
    forge_root = Path.join(tmp, "forge")
    origin = Path.join([forge_root | String.split(@repo, "/")]) <> ".git"
    File.mkdir_p!(Path.dirname(origin))
    forge = Application.get_env(:lcars_fleet, :pilot_forge, [])

    TestEnv.put_env_restoring(
      :lcars_fleet,
      :pilot_forge,
      Keyword.put(forge, :base_url, forge_root)
    )

    face = Fleet.Layout.workshop_branch()

    {_, 0} =
      System.cmd("git", ["init", "-q", "--bare", "-b", face, origin], stderr_to_stdout: true)

    workshop = Path.join([tmp, "workshop", "demo"])
    {_, 0} = System.cmd("git", ["clone", "-q", origin, workshop], stderr_to_stdout: true)
    {_, 0} = g(workshop, ["config", "user.email", human.email])
    {_, 0} = g(workshop, ["config", "user.name", human.name])
    File.write!(Path.join(workshop, "README.md"), "the workshop face")
    {_, 0} = g(workshop, ["add", "."])
    {_, 0} = g(workshop, ["commit", "-q", "-m", "face base"])
    {_, 0} = g(workshop, ["push", "-q", "origin", face])

    code = Path.join(tmp, "code")
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", code], stderr_to_stdout: true)
    File.write!(Path.join(code, "src.txt"), "the code face")

    {_, 0} =
      g(code, ["-c", "user.email=#{human.email}", "-c", "user.name=h", "add", "."])

    {_, 0} =
      g(code, ["-c", "user.email=#{human.email}", "-c", "user.name=h", "commit", "-q", "-m", "c"])

    {_, 0} = g(code, ["push", "-q", origin, "main"])

    {origin, workshop}
  end

  # The matter: a document and a directory, committed on the workshop face, never pushed.
  defp commit_matter(workshop) do
    File.mkdir_p!(Path.join(workshop, "assets"))
    File.write!(Path.join([workshop, "assets", "wireframe.svg"]), "<svg/>")
    File.write!(Path.join(workshop, "protocole.md"), "# Morse\n")
    {_, 0} = g(workshop, ["add", "."])
    {_, 0} = g(workshop, ["commit", "-q", "-m", "matiere du lot"])
    rev(workshop, "HEAD")
  end

  # What `ProjectResolver` answers for the branch the dispatcher asks: its head on the forge.
  defp resolver(origin) do
    fn repo, opts ->
      branch = Keyword.fetch!(opts, :base_branch)

      case g(origin, ["rev-parse", "--verify", "-q", "refs/heads/" <> branch]) do
        {out, 0} ->
          sha = String.trim(out)

          {:ok,
           %{
             "repo" => repo,
             "repo_path" => origin,
             "base_branch" => branch,
             "base_sha" => sha,
             "gate_base_sha" => sha
           }}

        _ ->
          {:error, :no_ref}
      end
    end
  end

  defp cap(project) do
    %Fleet.CapProfile{
      kind: "CapabilityProfile",
      spec: %{"project" => project},
      metadata: %{"name" => "engineer"}
    }
  end

  setup %{tmp_dir: tmp} do
    {:ok, human} = Fleet.Credentials.ForgeIdentity.human_identity()
    {origin, workshop} = forge_fixture(tmp, human)

    tokens = Path.join(tmp, "tokens")
    File.mkdir_p!(tokens)

    TestEnv.put_env_restoring(:lcars_fleet, :mcp_forge_client, Forge)
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_workshop_root, Path.join(tmp, "workshop"))
    TestEnv.put_env_restoring(:lcars_fleet, :credentials_role_tokens_dir, tokens)
    TestEnv.put_role_token!("architect", "tok-arch")

    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _pod_id ->
      {:ok, %{role: "architect", repo: @repo}}
    end)

    %{origin: origin, workshop: workshop}
  end

  # The tmp dir is named after the test, and the engine refuses a path it cannot vouch for
  # (`unsafe_path`): the name stays plain words.
  test "a code ticket with a lot delivers from the code face with its lot beside it",
       %{origin: origin, workshop: workshop, tmp_dir: tmp} do
    lot_sha = commit_matter(workshop)
    main = rev(origin, "refs/heads/main")

    # The ticket, created as an architect creates it: a code ticket (no destination) with a lot.
    assert {:ok, _, _} =
             PodTools.handle_tool_call(
               "issue_create",
               %{
                 "title" => "reprendre le protocole",
                 "brief" => "pose le protocole du lot dans le code",
                 "criteria" => "le protocole est dans le code",
                 "lot" => "morse-ui-v2"
               },
               %{pod_id: "pod-arch-#{System.unique_integer([:positive])}"}
             )

    assert_received {:created, @repo, _title, body}

    assert {:ok, {"lcars/lot-morse-ui-v2", ^lot_sha}} =
             Fleet.Forge.Protocol.parse_lot_pointer(body)

    # The dispatch: the code face is the base, the lot rides beside it at its pin.
    opts =
      dispatch_opts(
        project_resolver: resolver(origin),
        delivery_resolver: fn _repo, _o -> {:error, :no_ref} end
      )

    assert {:ok, {:spawned, _, "engineer"}} =
             StepDispatcher.dispatch_issue(eng_issue(%{"body" => body}), opts)

    assert_received {:spawned, _, spawn_opts}
    project = spawn_opts[:project]
    assert project["base_branch"] == "main"
    assert project["gate_base_sha"] == main
    assert project["pr_base_branch"] == "main"
    assert project["lot_sha"] == lot_sha

    # The order names where the lot is and at which commit.
    assert spawn_opts[:brief] =~ "refs/lcars/lot"
    assert spawn_opts[:brief] =~ lot_sha

    # The workspace: the code checked out, descending from its base; the lot's files at its pin,
    # outside the branch.
    pod_dir = Path.join(tmp, "pod")

    assert {:ok, ws, "feature/issue-42"} =
             Clone.clone_or_skip(pod_dir, cap(project), slug: "issue-42")

    assert File.read!(Path.join(ws, "src.txt")) == "the code face"
    refute File.exists?(Path.join(ws, "protocole.md"))
    assert {_, 0} = g(ws, ["merge-base", "--is-ancestor", "refs/lcars/base", "HEAD"])
    assert rev(ws, "refs/lcars/lot") == lot_sha
    assert {"# Morse\n", 0} = g(ws, ["show", "refs/lcars/lot:protocole.md"])

    # The producer takes one file of the lot, as its order says, and commits.
    {_, 0} = g(ws, ["checkout", "refs/lcars/lot", "--", "protocole.md"])

    {_, 0} =
      g(ws, ["-c", "user.email=#{@producer}", "-c", "user.name=p", "commit", "-q", "-m", "proto"])

    head = rev(ws, "HEAD")

    # The completion payload's base, read as `ci_trial` and the completion read it.
    payload = %{
      "workspace" => ws,
      "base_sha" => project["base_sha"],
      "gate_base_sha" => project["gate_base_sha"],
      "pr_base_branch" => project["pr_base_branch"],
      "resumed_branch" => project["resumed_branch"]
    }

    assert {^main, nil} = Deliverable.gate_base(payload)
    {gate_base, nil} = Deliverable.gate_base(payload)

    publication = %{
      mode: :git_native,
      workspace: ws,
      base_sha: gate_base,
      allowed_emails: [@producer],
      remote: origin,
      target_branch: "lcars/issue-42-engineer",
      push?: true,
      local_ref: "HEAD",
      delivery_opts: [scratch_root: Path.join(tmp, "scratch")]
    }

    # The trial's publication, then the delivery with its provenance.
    assert {:ok, %{pushed?: true, commit_sha: ^head}} = Deliverable.publish(publication)

    assert {:ok, %{pushed?: true, commit_sha: ^head}} =
             Deliverable.publish(
               Map.put(publication, :provenance, %{
                 input_sha: gate_base,
                 role: "engineer",
                 issue: 42
               })
             )

    assert {:ok, statement} = Fleet.Workflow.Git.read_provenance(origin, head)
    assert :ok = Verifier.verify_content(statement, project_dir: origin)
  end
end
