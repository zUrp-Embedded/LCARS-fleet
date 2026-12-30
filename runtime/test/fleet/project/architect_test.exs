defmodule Fleet.Project.ArchitectTest do
  # async: false — captures the spawn call via an app-env pid (global).
  use ExUnit.Case, async: false

  alias Fleet.Project.Architect, as: ProjectArchitect
  alias Fleet.Support.OrgFixture

  @cap_key :test_project_architect_capture_pid

  defmodule StubForge do
    # Numeric forge id resolution (resolve_repo_id → forge.repo_id/2).
    def repo_id("fleet/demo", _opts), do: {:ok, 4242}
    def repo_id(_repo, _opts), do: {:error, :not_found}
  end

  defmodule CaptureSpawner do
    def spawn_pod(cap, issue_id, opts) do
      send(
        Application.fetch_env!(:lcars_fleet, :test_project_architect_capture_pid),
        {:spawn_pod, cap, issue_id, opts}
      )

      {:ok, spawn(fn -> :ok end)}
    end
  end

  defmodule AnyIdForge do
    def repo_id(_repo, _opts), do: {:ok, 7}
  end

  # Reports the catalogue root the delegate is asked in, then refuses: nothing is spawned.
  defmodule RootSpyLoader do
    def load(_role), do: {:error, :asked_without_root}

    def load(role, root) do
      send(self(), {:loaded_in, role, root})
      {:error, :stop_here}
    end
  end

  defmodule FailSpawner do
    def spawn_pod(_cap, _issue_id, _opts), do: {:error, :launch_failed}
  end

  setup do
    Application.put_env(:lcars_fleet, @cap_key, self())
    on_exit(fn -> Application.delete_env(:lcars_fleet, @cap_key) end)
    :ok
  end

  test "pod_id_for/1 — THE per-project authority (full_name or bare name)" do
    # Bundled delegate name; a separate test changes the configured prefix.
    assert ProjectArchitect.pod_id_for("fleet/demo") == "architect-demo"
    assert ProjectArchitect.pod_id_for("demo") == "architect-demo"
  end

  describe "ensure/2" do
    @describetag :tmp_dir

    # All three mount sources must exist before spawn options are accepted.
    defp mk_dirs(tmp) do
      proj = Path.join([tmp, "projects", "demo"])
      work = Path.join([tmp, "projects.work", "demo"])
      doc = Path.join([tmp, "projects.doc", "demo"])
      Enum.each([proj, work, doc], &File.mkdir_p!/1)

      {proj, work, doc,
       [
         code_root: Path.join(tmp, "projects"),
         ops_root: Path.join(tmp, "projects.work"),
         workshop_root: Path.join(tmp, "projects.doc")
       ]}
    end

    # C2: a catalogue may overlay the delegate's profile for its projects (the account stays the
    # system's): the delegate is resolved in the project's catalogue.
    test "a biz project's delegate is resolved in the biz catalogue", %{tmp_dir: tmp} do
      {_proj, _work, _doc, roots} = mk_dirs(tmp)
      %{install_dir: dir, root: biz} = Fleet.Test.BizCatalogueFixture.write!(tmp)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :catalogue_install_dirs, [dir])

      assert {:error, :stop_here} =
               ProjectArchitect.ensure(
                 "biz/demo",
                 [spawner: CaptureSpawner, forge_client: AnyIdForge, loader: RootSpyLoader] ++
                   roots
               )

      delegate = Fleet.Project.Roles.project_delegate_role()
      assert_received {:loaded_in, ^delegate, ^biz}
      refute_received {:spawn_pod, _, _, _}
    end

    test "spawns the architect PROJECT-BOUND: composed cap + repo_id + repo + rc_name + MOUNTS (no clone)",
         %{tmp_dir: tmp} do
      {proj, work, doc, roots} = mk_dirs(tmp)

      assert {:ok, "architect-demo"} =
               ProjectArchitect.ensure(
                 "fleet/demo",
                 [spawner: CaptureSpawner, forge_client: StubForge] ++ roots
               )

      assert_received {:spawn_pod, cap, _issue_id, opts}

      # The composed architect cap (default modops applied).
      assert Fleet.CapProfile.name(cap) == "architect"
      # Deterministic per-project pod_id (relaunch-idempotent), via the single authority.
      assert opts[:pod_id] == "architect-demo"

      # Bind the numeric forge ID and repository for downstream spawn/channel identity.
      assert opts[:repo_id] == 4242
      assert opts[:repo] == "fleet/demo"
      # One Desktop slot per project.
      assert opts[:rc_name] == "demo_architect"

      # Project-bound spawn carries a slug without ticket identity.
      assert opts[:project_slug] == "demo"
      # Captured options select live mounts instead of the project clone path.
      refute Keyword.has_key?(opts, :project)

      # Preserve workshop write access and read-only code/ops in the requested mounts.
      assert opts[:mounts] == [
               %{"mode" => "ro", "path" => proj},
               %{"mode" => "ro", "path" => work},
               %{"mode" => "rw", "path" => doc}
             ]

      # Check supplied mount order; this stub does not exercise LaunchSpec's cwd or deduplication.
      assert [%{"mode" => "ro"}, %{"mode" => "ro"}, %{"mode" => "rw"}] =
               Enum.map(opts[:mounts], &Map.take(&1, ["mode"]))
    end

    # ⚖ capitaine, 2026-10-10 : l'org est menée par starfleet, pas par l'architecte de son site —
    # qui reste l'architecte d'un projet comme un autre, sans rien appris de plus à son lancement.
    test "the architect of an org's site is spawned as any architect: the org is starfleet's", %{
      tmp_dir: tmp
    } do
      {_proj, _work, _doc, roots} = mk_dirs(tmp)
      code_root = Keyword.fetch!(roots, :code_root)

      OrgFixture.declare!(code_root,
        meta: "demo",
        members: ~w(basilisk unicorn),
        owns: ["LICENSE"]
      )

      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :project_org_enabled, true)

      assert {:ok, _} =
               ProjectArchitect.ensure(
                 "fleet/demo",
                 [spawner: CaptureSpawner, forge_client: StubForge] ++ roots
               )

      assert_received {:spawn_pod, _cap, _issue_id, opts}
      refute Keyword.has_key?(opts, :sp_addendum)
    end

    test "a project whose DOC face is absent is NOT onboarded — bwrap would die on the bind", %{
      tmp_dir: tmp
    } do
      # Missing workshop must be diagnosed before requesting a spawn.
      {_proj, _work, doc, roots} = mk_dirs(tmp)
      File.rm_rf!(doc)

      assert {:error, {:not_onboarded, ^doc}} =
               ProjectArchitect.ensure(
                 "fleet/demo",
                 [spawner: CaptureSpawner, forge_client: StubForge] ++ roots
               )

      refute_received {:spawn_pod, _, _, _}
    end

    test "project NOT on the machine → {:error, {:not_onboarded, _}} — no spawn", %{tmp_dir: tmp} do
      assert {:error, {:not_onboarded, _}} =
               ProjectArchitect.ensure(
                 "fleet/demo",
                 spawner: CaptureSpawner,
                 forge_client: StubForge,
                 code_root: Path.join(tmp, "projects"),
                 ops_root: Path.join(tmp, "projects.work")
               )

      refute_received {:spawn_pod, _, _, _}
    end

    test "numeric repo id unresolved → refusal CARRYING the forge's reason, no spawn", %{
      tmp_dir: tmp
    } do
      {_proj, _work, _doc, roots} = mk_dirs(tmp)

      defmodule NoIdForge do
        def repo_id(_repo, _opts), do: {:error, :forge_down}
      end

      # Preserve the provider's error instead of replacing it with a guessed diagnosis.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, {:repo_id_unresolved, "fleet/demo", :forge_down}} =
                   ProjectArchitect.ensure(
                     "fleet/demo",
                     [spawner: CaptureSpawner, forge_client: NoIdForge] ++ roots
                   )
        end)

      assert log =~ ":forge_down"
      refute log =~ "?", "the log must report what the forge said, never suppose"

      refute_received {:spawn_pod, _, _, _}
    end

    test "a seam with no repo_id/2 is a WIRING fact, never reported as a forge failure", %{
      tmp_dir: tmp
    } do
      {_proj, _work, _doc, roots} = mk_dirs(tmp)

      defmodule NoRepoIdFunctionForge do
        # deliberately exports nothing: the historical stub shape
        def unrelated, do: :ok
      end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, {:repo_id_unresolved, "fleet/demo", :repo_id_unsupported}} =
                   ProjectArchitect.ensure(
                     "fleet/demo",
                     [spawner: CaptureSpawner, forge_client: NoRepoIdFunctionForge] ++ roots
                   )
        end)

      assert log =~ ":repo_id_unsupported"

      refute_received {:spawn_pod, _, _, _}
    end

    test "a spawn failure is returned (best-effort at call sites)", %{tmp_dir: tmp} do
      {_proj, _work, _doc, roots} = mk_dirs(tmp)

      assert {:error, :launch_failed} =
               ProjectArchitect.ensure(
                 "fleet/demo",
                 [spawner: FailSpawner, forge_client: StubForge] ++ roots
               )
    end
  end

  # ⚖ capitaine, 2026-11-29 (#430) : les bancs et le siège échangent par un dossier Syncthing ;
  # chaque architecte le monte en lecture-écriture, à son chemin, quand la fleet le déclare.
  describe "the exchange folder (LCARS_ARCHITECT_EXCHANGE_DIR)" do
    @describetag :tmp_dir

    defp declare_exchange(dir),
      do: Fleet.TestEnv.put_env_restoring(:lcars_fleet, :project_architect_exchange_dir, dir)

    defp usual_mounts(proj, work, doc) do
      [
        %{"mode" => "ro", "path" => proj},
        %{"mode" => "ro", "path" => work},
        %{"mode" => "rw", "path" => doc}
      ]
    end

    # The architect is spawned whatever the declaration says: these are the mounts it is given.
    defp spawned_mounts(roots) do
      assert {:ok, "architect-demo"} =
               ProjectArchitect.ensure(
                 "fleet/demo",
                 [spawner: CaptureSpawner, forge_client: StubForge] ++ roots
               )

      assert_received {:spawn_pod, _cap, _issue_id, opts}
      opts[:mounts]
    end

    defp refused_with(roots, expected_mounts) do
      ExUnit.CaptureLog.capture_log(fn ->
        assert spawned_mounts(roots) == expected_mounts
      end)
    end

    test "a declared folder that exists is mounted rw, at its own path, after the workshop", %{
      tmp_dir: tmp
    } do
      {proj, work, doc, roots} = mk_dirs(tmp)
      exchange = Path.join(tmp, "echanges")
      File.mkdir_p!(exchange)
      declare_exchange(exchange)

      mounts = spawned_mounts(roots)

      assert mounts == usual_mounts(proj, work, doc) ++ [%{"mode" => "rw", "path" => exchange}]
      # LaunchSpec takes the first writable mount as a cwd fallback: it stays the workshop.
      assert Enum.find(mounts, &(&1["mode"] == "rw"))["path"] == doc
    end

    test "declared but absent, the usual mounts, the absence logged, the architect spawned", %{
      tmp_dir: tmp
    } do
      {proj, work, doc, roots} = mk_dirs(tmp)
      absent = Path.join(tmp, "nowhere")
      declare_exchange(absent)

      log = refused_with(roots, usual_mounts(proj, work, doc))

      assert log =~ absent
      assert log =~ "no such directory"
    end

    test "a folder that is, contains or sits inside a face is refused and logged", %{
      tmp_dir: tmp
    } do
      {proj, work, doc, roots} = mk_dirs(tmp)

      # Same path, ancestor of the read-only ops face, descendant of the read-only code face.
      for {declared, covered} <- [
            {doc, doc},
            {Path.dirname(work), work},
            {Path.join(proj, "sub"), proj}
          ] do
        File.mkdir_p!(declared)
        declare_exchange(declared)

        log = refused_with(roots, usual_mounts(proj, work, doc))

        assert log =~ "overlaps the pod's mount #{covered}", "#{declared} must be refused"
      end
    end

    test "a link to a face is refused, bwrap binds what the link names", %{tmp_dir: tmp} do
      {proj, work, doc, roots} = mk_dirs(tmp)
      link = Path.join(tmp, "exchange-link")
      File.ln_s!(proj, link)
      declare_exchange(link)

      log = refused_with(roots, usual_mounts(proj, work, doc))

      assert log =~ "overlaps the pod's mount #{proj}"
    end

    test "the store and the sandbox home are not covered either", %{tmp_dir: tmp} do
      {proj, work, doc, roots} = mk_dirs(tmp)
      store = Path.join(tmp, "store")
      File.mkdir_p!(Path.join(store, "cache"))
      prev = System.get_env("LCARS_STORE_ROOT")
      System.put_env("LCARS_STORE_ROOT", store)

      on_exit(fn ->
        if prev,
          do: System.put_env("LCARS_STORE_ROOT", prev),
          else: System.delete_env("LCARS_STORE_ROOT")
      end)

      declare_exchange(Path.join(store, "cache"))
      log = refused_with(roots, usual_mounts(proj, work, doc))
      assert log =~ "overlaps the pod's mount #{store}"

      # The architect runs under bwrap: its home is the sandbox's.
      declare_exchange("/home/.pod/exchange")
      log = refused_with(roots, usual_mounts(proj, work, doc))
      assert log =~ "overlaps the pod's mount /home/.pod"
    end

    test "a system directory or a relative path is refused", %{tmp_dir: tmp} do
      {proj, work, doc, roots} = mk_dirs(tmp)

      declare_exchange("/etc")
      assert refused_with(roots, usual_mounts(proj, work, doc)) =~ "a system directory"

      declare_exchange("relative/exchange")
      assert refused_with(roots, usual_mounts(proj, work, doc)) =~ "not an absolute path"
    end

    test "a producer role never mounts it", %{tmp_dir: tmp} do
      exchange = Path.join(tmp, "echanges")
      File.mkdir_p!(exchange)
      declare_exchange(exchange)

      {:ok, engineer} = Fleet.CapProfile.load("engineer")
      env = Fleet.Spawner.Pod.LaunchSpec.pod_mounts_env(engineer, [], "/opt/claude_launch.sh")

      refute env =~ exchange
    end
  end

  # ⚖ capitaine, 2026-10-23 : un seul arch LCARS, nu et enrole — le delegue du projet de la fleet
  # elle-meme, sur l'hote, toujours la, classe de kill 0.
  describe "the fleet's own seat — the delegate of the fleet's own project" do
    @describetag :tmp_dir

    defp mk_system_dirs(tmp) do
      name = Fleet.Layout.system_project()

      for root <- ["projects", "projects.work", "projects.doc"],
          do: File.mkdir_p!(Path.join([tmp, root, name]))

      [
        code_root: Path.join(tmp, "projects"),
        ops_root: Path.join(tmp, "projects.work"),
        workshop_root: Path.join(tmp, "projects.doc")
      ]
    end

    defmodule DeadSeatTmux do
      def alive?(_pod_id), do: false
    end

    test "is the delegate, launched as the fleet's seat: on the host, kill class 0, same pod id",
         %{tmp_dir: tmp} do
      roots = mk_system_dirs(tmp)
      repo = "fleet/" <> Fleet.Layout.system_project()

      assert {:ok, "architect-lcars-fleet"} =
               ProjectArchitect.ensure(
                 repo,
                 [spawner: CaptureSpawner, forge_client: AnyIdForge] ++ roots
               )

      assert_received {:spawn_pod, cap, "architect-lcars-fleet", opts}
      assert Fleet.CapProfile.name(cap) == Fleet.Project.Roles.project_delegate_role()
      assert Fleet.CapProfile.system_seat?(cap)
      assert Fleet.CapProfile.containment(cap) == "none"
      assert Fleet.CapProfile.kill_class(cap) == 0
      # The same binding as any delegate: its tools find its project the same way.
      assert opts[:repo] == repo
      assert opts[:project_slug] == Fleet.Layout.system_project()
    end

    # drdree, 2026-10-23 : un nom de projet n'est garanti unique nulle part entre deux orgs.
    test "a homonym in another org is a project like any other: sandboxed, kept only on record",
         %{tmp_dir: tmp} do
      roots = mk_system_dirs(tmp)
      homonym = "other/" <> Fleet.Layout.system_project()

      assert {:ok, _} =
               ProjectArchitect.ensure(
                 homonym,
                 [spawner: CaptureSpawner, forge_client: AnyIdForge] ++ roots
               )

      assert_received {:spawn_pod, cap, _, _}
      refute Fleet.CapProfile.system_seat?(cap)
      assert Fleet.CapProfile.bwrap?(cap)

      assert {:ok, :not_ours} =
               ProjectArchitect.ensure_alive(homonym,
                 on_record: fn _repo, _opts -> false end,
                 pod_tmux: DeadSeatTmux,
                 spawner: CaptureSpawner,
                 forge_client: AnyIdForge
               )
    end

    test "any other project's delegate stays sandboxed", %{tmp_dir: tmp} do
      {_proj, _work, _doc, roots} = mk_dirs(tmp)

      assert {:ok, _} =
               ProjectArchitect.ensure(
                 "fleet/demo",
                 [spawner: CaptureSpawner, forge_client: StubForge] ++ roots
               )

      assert_received {:spawn_pod, cap, _, _}
      refute Fleet.CapProfile.system_seat?(cap)
      assert Fleet.CapProfile.bwrap?(cap)
    end

    test "the keeper keeps it without a record: it is always on", %{tmp_dir: tmp} do
      roots = mk_system_dirs(tmp)

      assert {:ok, "architect-lcars-fleet"} =
               ProjectArchitect.ensure_alive(
                 "fleet/" <> Fleet.Layout.system_project(),
                 [
                   on_record: fn _repo, _opts -> false end,
                   pod_tmux: DeadSeatTmux,
                   spawner: CaptureSpawner,
                   forge_client: AnyIdForge
                 ] ++ roots
               )

      assert_received {:spawn_pod, _cap, "architect-lcars-fleet", _opts}
    end
  end

  describe "ensure_alive/2 — the KEEPER keeps, it never creates" do
    @describetag :tmp_dir

    # Shared ops directories cannot identify which user's fleet recorded a delegate.
    defmodule AliveTmux do
      def alive?(_pod_id), do: true
    end

    defmodule DeadTmux do
      def alive?(_pod_id), do: false
    end

    test "NOT on record: no spawn, no liveness call, nothing — this fleet was never asked" do
      assert {:ok, :not_ours} =
               ProjectArchitect.ensure_alive("fleet/demo",
                 on_record: fn _repo, _opts -> false end,
                 pod_tmux: DeadTmux,
                 spawner: CaptureSpawner,
                 forge_client: StubForge
               )

      refute_received {:spawn_pod, _, _, _}
    end

    test "on record and alive: the cheap answer, still no spawn" do
      assert {:ok, :alive} =
               ProjectArchitect.ensure_alive("fleet/demo",
                 on_record: fn _repo, _opts -> true end,
                 pod_tmux: AliveTmux,
                 spawner: CaptureSpawner,
                 forge_client: StubForge
               )

      refute_received {:spawn_pod, _, _, _}
    end

    test "on record and dead: THAT is what a keeper is for — it respawns", %{tmp_dir: tmp} do
      {_proj, _work, _doc, roots} = mk_dirs(tmp)

      assert {:ok, "architect-demo"} =
               ProjectArchitect.ensure_alive(
                 "fleet/demo",
                 [
                   on_record: fn _repo, _opts -> true end,
                   pod_tmux: DeadTmux,
                   spawner: CaptureSpawner,
                   forge_client: StubForge
                 ] ++ roots
               )

      assert_received {:spawn_pod, _cap, "architect-demo", _opts}
    end

    test "on_record?/2 reads the DURABLE snapshot, not liveness", %{tmp_dir: tmp} do
      # File existence is enough for on_record?; these bytes are not parsed.
      refute ProjectArchitect.on_record?("fleet/demo", state_fs_root: tmp)

      File.mkdir_p!(Path.join([tmp, "pods", "architect-demo"]))
      refute ProjectArchitect.on_record?("fleet/demo", state_fs_root: tmp)

      File.write!(Path.join([tmp, "pods", "architect-demo", "state.json"]), "{}")
      assert ProjectArchitect.on_record?("fleet/demo", state_fs_root: tmp)
    end

    test "an unreadable state root answers NO — a failed read must never authorise a spawn" do
      refute ProjectArchitect.on_record?("fleet/demo",
               state_fs_root: "/nonexistent/#{System.unique_integer([:positive])}"
             )
    end
  end

  test "the prefix is the DELEGATE'S ROLE, not the word architect" do
    # Delegate configuration must affect the pod ID prefix too.
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_project_delegate_role, "tech-lead")

    assert ProjectArchitect.pod_id_for("fleet/vitrine") == "tech-lead-vitrine"
  end
end
