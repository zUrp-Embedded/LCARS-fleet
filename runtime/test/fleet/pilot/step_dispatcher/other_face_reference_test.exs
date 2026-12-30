defmodule Fleet.Pilot.StepDispatcher.OtherFaceReferenceTest do
  @moduledoc """
  Which production face a pod gets as its read-only reference, read off the spawn options its
  dispatch really builds: a PR dispatch and a ticket dispatch, producers and judges. A judge's
  project carries `pr_base_branch` as a producer's does, so these options are the proof.
  """
  # Serial: a dispatch that goes through reads DispatcherBench's shared role-token files.
  use ExUnit.Case, async: false

  import Fleet.Pilot.DispatcherBench

  alias Fleet.CapProfile
  alias Fleet.Pilot.DispatcherBench.StubForge
  alias Fleet.Pilot.StepDispatcher
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Ctx
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.RoleDispatch
  alias Fleet.Pilot.StubTaskQueue
  alias Fleet.Spawner.Pod.LaunchSpec

  @moduletag :tmp_dir

  defmodule Spawner do
    def refresh_work_base(_pod_id, _project), do: :ok

    def spawn_pod(_profile, issue_id, opts) do
      send(self(), {:spawned, issue_id, opts})
      {:ok, self()}
    end

    def wake_pod(_pod_id), do: :ok
    def kill_pod(_pod_id), do: :ok
  end

  # Mirrors the catalogue's kinds: "the stubs say what the catalogue says" pins them.
  defmodule Loader do
    @workers ~w(engineer scribe chief)
    @judges ~w(qualifier reviewer scoper)

    def load(role) when role in @workers do
      {:ok,
       %CapProfile{
         kind: "CapabilityProfile",
         metadata: %{"name" => role},
         spec: %{
           "brief_kind" => "worker",
           "invocation" => %{"lifetime_scope" => "pipe", "slot_scope" => "instance"}
         }
       }}
    end

    def load(role) when role in @judges do
      {:ok,
       %CapProfile{
         kind: "CapabilityProfile",
         metadata: %{"name" => role},
         spec: %{"brief_kind" => "judge"}
       }}
    end

    def load(_role), do: {:error, :not_found}
  end

  @repo "acme/widget"
  @head "lcars/issue-42-engineer"
  @lot "lcars/lot-morse-ui-v2"
  @sha String.duplicate("ab", 20)
  @rework_roles [
    rework: "engineer",
    conflict_rework: "engineer",
    conflict_rework_exception: "chief"
  ]
  @faces [{"main", "doc"}, {"workshop", "code"}]

  # What ProjectResolver returns for the branch it is asked.
  defp resolved(repo, branch) do
    %{
      "repo" => repo,
      "repo_path" => "https://f/#{repo}.git",
      "base_branch" => branch,
      "base_sha" => @sha,
      "gate_base_sha" => @sha
    }
  end

  defp ctx(pr_base) do
    %Ctx{
      forge: StubForge,
      loader: Loader,
      workflow_map_loader: fn _ -> %{} end,
      spawner: Spawner,
      task_queue: StubTaskQueue,
      resolver: fn repo, opts -> {:ok, resolved(repo, Keyword.fetch!(opts, :base_branch))} end,
      repo: @repo,
      forge_opts: [_test_route: {:ok, {"g", "build"}}],
      wake_recovery: fn _, _, _ -> :ok end,
      opts: [pr_base_branch: pr_base, incident_fun: fn _, _, _, _ -> :ok end]
    }
  end

  defp pr_spawn(kind, role, pr_base) do
    assert {:ok, {:spawned, _, ^role}} = RoleDispatch.dispatch(kind, 7, @head, role, ctx(pr_base))
    assert_received {:spawned, _, spawn_opts}
    spawn_opts
  end

  defp card(role, face, step_extra \\ %{}) do
    step = Map.merge(%{"role" => role, "face" => face, "needs" => []}, step_extra)

    fn _name -> %{"steps" => %{"build" => step}, "max_rework_rounds" => 2, "ci" => "ignore"} end
  end

  # An ordinary ticket: its delivery branch does not exist, the clone starts from the face.
  defp from_face(role, face, step_extra \\ %{}) do
    ticket_spawn(
      eng_issue(),
      role,
      card(role, face, step_extra),
      project_resolver: fn repo, o -> {:ok, resolved(repo, Keyword.fetch!(o, :base_branch))} end,
      delivery_resolver: fn _repo, _o -> {:error, :no_ref} end
    )
  end

  defp resumed(role, face) do
    delivery = "lcars/issue-42-#{role}"

    ticket_spawn(
      eng_issue(),
      role,
      card(role, face),
      project_resolver: fn _repo, _o -> flunk("a resumed ticket does not read the face") end,
      delivery_resolver: fn repo, _o -> {:ok, resolved(repo, delivery)} end
    )
  end

  defp on_lot(role, face, step_extra \\ %{}) do
    ticket_spawn(
      eng_issue(%{"body" => "traite le paquet\n\nLot: #{@lot} @ #{@sha}"}),
      role,
      card(role, face, step_extra),
      project_resolver: fn repo, o -> {:ok, resolved(repo, Keyword.fetch!(o, :base_branch))} end
    )
  end

  defp ticket_spawn(issue, role, map_loader, resolvers) do
    opts = dispatch_opts([loader: Loader, workflow_map_loader: map_loader] ++ resolvers)

    assert {:ok, {:spawned, _, ^role}} = StepDispatcher.dispatch_issue(issue, opts)
    assert_received {:spawned, _, spawn_opts}
    spawn_opts
  end

  # The root the reference sits under ("code", "doc"), or nil.
  defp reference_root(spawn_opts, role, tmp) do
    slug = Keyword.fetch!(spawn_opts, :project_slug)
    File.mkdir_p!(Path.join([tmp, "code", slug]))
    File.mkdir_p!(Path.join([tmp, "doc", slug]))
    {:ok, profile} = Loader.load(role)
    roots = %{"code" => Path.join(tmp, "code"), "workshop" => Path.join(tmp, "doc")}

    case LaunchSpec.other_face_reference_path(spawn_opts, profile, roots) do
      nil -> nil
      path -> path |> Path.relative_to(tmp) |> Path.split() |> hd()
    end
  end

  @brief_judge %{"brief_kind" => "judge", "judge_target" => "brief"}

  describe "a producer away from its face gets the other face" do
    for {kind, role} <- @rework_roles, {pr_base, root} <- @faces do
      test "#{kind} on a PR targeting #{pr_base} → #{root}", %{tmp_dir: tmp} do
        spawn_opts = pr_spawn(unquote(kind), unquote(role), unquote(pr_base))

        assert reference_root(spawn_opts, unquote(role), tmp) == unquote(root)
      end
    end

    for {face, branch, root} <- [{"code", "main", "doc"}, {"workshop", "workshop", "code"}] do
      test "a ticket resuming its delivery branch toward #{branch} → #{root}", %{tmp_dir: tmp} do
        spawn_opts = resumed("engineer", unquote(face))

        assert spawn_opts[:project]["pr_base_branch"] == unquote(branch)
        assert spawn_opts[:project]["resumed_branch"] == "lcars/issue-42-engineer"
        assert reference_root(spawn_opts, "engineer", tmp) == unquote(root)
      end

      test "a producer on a lot toward #{branch} → #{root}", %{tmp_dir: tmp} do
        spawn_opts = on_lot("scribe", unquote(face))

        assert spawn_opts[:project]["pr_base_branch"] == unquote(branch)
        assert reference_root(spawn_opts, "scribe", tmp) == unquote(root)
      end
    end
  end

  describe "what does not change" do
    for {face, root} <- [{"code", "doc"}, {"workshop", "code"}] do
      test "a producer started from the #{face} face keeps its reference", %{tmp_dir: tmp} do
        spawn_opts = from_face("engineer", unquote(face))

        refute Map.has_key?(spawn_opts[:project], "pr_base_branch")
        assert reference_root(spawn_opts, "engineer", tmp) == unquote(root)
      end

      test "a step judge started from the #{face} face keeps its reference", %{tmp_dir: tmp} do
        spawn_opts = from_face("scoper", unquote(face), @brief_judge)

        assert spawn_opts[:brief_kind] == "judge"
        refute Map.has_key?(spawn_opts[:project], "pr_base_branch")
        assert reference_root(spawn_opts, "scoper", tmp) == unquote(root)
      end
    end

    test "a scoper on a lot of the workshop face has no reference", %{tmp_dir: tmp} do
      spawn_opts = on_lot("scoper", "workshop", @brief_judge)

      assert spawn_opts[:brief_kind] == "judge"
      assert spawn_opts[:project]["base_branch"] == @lot
      assert is_binary(spawn_opts[:project]["pr_base_branch"])
      assert reference_root(spawn_opts, "scoper", tmp) == nil
    end

    # A lot is matter beside the code: a code ticket clones its face, lot or not (asterion#78).
    test "a scoper on a lot of the code face works on the code face", %{tmp_dir: tmp} do
      spawn_opts = on_lot("scoper", "code", @brief_judge)

      assert spawn_opts[:brief_kind] == "judge"
      assert spawn_opts[:project]["base_branch"] == "main"
      assert spawn_opts[:project]["lot_sha"] == @sha
      assert reference_root(spawn_opts, "scoper", tmp) == "doc"
    end

    for judge <- ~w(qualifier reviewer), {pr_base, _root} <- @faces do
      test "a PR #{judge} targeting #{pr_base} has no reference", %{tmp_dir: tmp} do
        spawn_opts = pr_spawn(:judge, unquote(judge), unquote(pr_base))

        assert spawn_opts[:brief_kind] == "judge"
        assert spawn_opts[:project]["base_branch"] == @head
        assert spawn_opts[:project]["pr_base_branch"] == unquote(pr_base)
        assert reference_root(spawn_opts, unquote(judge), tmp) == nil
      end
    end

    for {kind, role} <- @rework_roles do
      test "#{kind} on a PR targeting ops has no reference", %{tmp_dir: tmp} do
        spawn_opts = pr_spawn(unquote(kind), unquote(role), "ops")

        assert reference_root(spawn_opts, unquote(role), tmp) == nil
      end

      test "#{kind} still clones the PR head", %{tmp_dir: _tmp} do
        assert pr_spawn(unquote(kind), unquote(role), "main")[:project]["base_branch"] == @head
      end
    end

    test "a resumed ticket still clones its delivery branch", %{tmp_dir: _tmp} do
      assert resumed("engineer", "code")[:project]["base_branch"] == "lcars/issue-42-engineer"
    end

    test "a producer on a workshop lot still clones the lot", %{tmp_dir: _tmp} do
      assert on_lot("engineer", "workshop")[:project]["base_branch"] == @lot
    end

    test "a producer on a code lot clones the code face", %{tmp_dir: _tmp} do
      assert on_lot("engineer", "code")[:project]["base_branch"] == "main"
    end
  end

  test "the stubs say what the catalogue says", %{tmp_dir: _tmp} do
    for {role, kind} <- [
          {"engineer", "worker"},
          {"scribe", "worker"},
          {"qualifier", "judge"},
          {"reviewer", "judge"},
          {"scoper", "judge"}
        ] do
      assert {:ok, profile} = CapProfile.load(role)
      assert CapProfile.brief_kind(profile) == kind, "#{role} is no longer a #{kind}"
    end
  end
end
