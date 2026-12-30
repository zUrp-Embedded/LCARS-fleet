defmodule Fleet.Spawner.PodTest do
  use ExUnit.Case, async: false

  alias Fleet.EventRouter.Bus
  alias Fleet.MCP.PodSocketSupervisor
  alias Fleet.Publish.InFlight
  alias Fleet.Spawner.LaunchBackend.StubBackend
  alias Fleet.Spawner.Pod
  alias Fleet.Spawner.Pod.Backend
  alias Fleet.Spawner.Pod.Kick
  alias Fleet.Spawner.Pod.LaunchSpec
  alias Fleet.Spawner.Pod.StateFs
  alias Fleet.Spawner.SeedStore
  alias Fleet.Spawner.SessionId
  alias Fleet.Test.{Await, StatemProbe}

  # Minimum disallowedTools required for these fixtures to pass CapProfile.validate/1.
  @min_disallowed ~w(web_search web_fetch code_execution bash_code_execution text_editor_code_execution tool_search_web)

  # Direct spawns need a repo_id to mint project-bound session IDs; production dispatch supplies it.
  # Use a neutral value distinct from the explicit session-identity cases below.
  @test_repo_id 7

  # The ceiling of every awaited message: it only declares that the message never came, the
  # success path never waits it out. A loaded machine stretches a pod's boot by seconds.
  @ceil 30_000

  # The `sleep 60` stand-ins outlive this ceiling: a process that was not signalled is still alive
  # when the wait for its death gives up.
  @os_death_ms 20_000

  @result_deadline {:state_timeout, :result_deadline}

  @moduletag :tmp_dir

  # Simulates unavailable PubSub during pod.completed emission.
  defmodule RaiseBus do
    def broadcast(_topic, _ev),
      do: raise(Fleet.Event.UnregisteredError, "forced pod.completed fail")
  end

  # A socket provider that also serves its tool definitions, as the real one does.
  defmodule ServingProvisioner do
    alias Fleet.Spawner.MCPSocketStub

    def ensure_pod_socket(pod_id, tools), do: MCPSocketStub.ensure_pod_socket(pod_id, tools)
    def release_pod_socket(pod_id), do: MCPSocketStub.release_pod_socket(pod_id)
    def served_tools(tools), do: PodSocketSupervisor.served_tools(tools)
  end

  # Fails the FIRST broadcast then delegates to the real Bus (state shared via an Agent in app-env).
  defmodule FlakyBus do
    def broadcast(topic, ev) do
      agent = Application.fetch_env!(:lcars_fleet, :spawner_flaky_agent)
      n = Agent.get_and_update(agent, fn n -> {n, n + 1} end)
      if n == 0, do: {:error, :transient}, else: Bus.broadcast(topic, ev)
    end
  end

  setup %{tmp_dir: tmp_dir} do
    Application.put_env(:lcars_fleet, :spawner_state_fs_root, Path.join(tmp_dir, "state"))
    Application.put_env(:lcars_fleet, :spawner_pod_dir_root, Path.join(tmp_dir, "pods"))
    Application.put_env(:lcars_fleet, :spawner_launch_backend, StubBackend)

    # Default native-login fixture; credential-failure tests override this directory.
    setup_claude = Path.join(tmp_dir, ".claude")
    File.mkdir_p!(setup_claude)

    File.write!(
      Path.join(setup_claude, ".credentials.json"),
      Jason.encode!(%{
        "claudeAiOauth" => %{
          # Split: the secret scan reads this file's text, and must not find the fake key whole.
          "accessToken" => "sk-ant-" <> "setup-tok",
          "expiresAt" => 99_999_999_999_999,
          "refreshToken" => "rt",
          "scopes" => ["user:inference", "user:sessions:claude_code"],
          "subscriptionType" => "max"
        }
      })
    )

    # A sandboxed pod logs in with the login dedicated to the pods, next to `.claude`.
    pods_login = Path.join(tmp_dir, ".claude-pods")
    File.mkdir_p!(pods_login)

    File.cp!(
      Path.join(setup_claude, ".credentials.json"),
      Path.join(pods_login, ".credentials.json")
    )

    Application.put_env(:lcars_fleet, :spawner_claude_dir, setup_claude)

    on_exit(fn ->
      StubBackend.clear()
      Application.delete_env(:lcars_fleet, :spawner_state_fs_root)
      Application.delete_env(:lcars_fleet, :spawner_pod_dir_root)
      Application.delete_env(:lcars_fleet, :spawner_claude_dir)
    end)

    {:ok, tmp_dir: tmp_dir}
  end

  describe "kick_keyword/3 (#5.2 — kick keyword based on the ACK + the two gates)" do
    test "not yet polled → 'engage' (bootstrap-arm, never gated by the GLOBAL knob)" do
      assert Kick.kick_keyword(false, true, true) == "engage"
      assert Kick.kick_keyword(false, false, true) == "engage"
    end

    test "already polled + knob on → 'wake' (fallback)" do
      assert Kick.kick_keyword(true, true, true) == "wake"
    end

    test "already polled + knob off → nil (flag-only, no send-keys)" do
      assert Kick.kick_keyword(true, false, true) == nil
    end

    test "profile gate off → nil for EVERYTHING, engage included (human-terminal class)" do
      assert Kick.kick_keyword(false, true, false) == nil
      assert Kick.kick_keyword(false, false, false) == nil
      assert Kick.kick_keyword(true, true, false) == nil
    end

    test "REGRESSION — resume is NOT an input: an unarmed pod gets engage however it was started" do
      # TurnFlag.reset clears the ACK even on resume. Bootstrap follows the observable poll state:
      # a resumed pod with a pending mandate is engaged like a fresh one.
      assert Kick.kick_keyword(false, true, true) == "engage"
      assert Kick.kick_keyword(true, true, true) == "wake"

      assert Kick.kick_keyword(false, true, false) == nil
    end
  end

  describe "acked?/3 (#5.2 F3 — the loop control = the ACK, not a proxy)" do
    test "wake: brief pull = ACK (regardless of polled)" do
      assert Kick.acked?(true, false, false)
      assert Kick.acked?(true, false, true)
    end

    test "bootstrap: poll = ACK (no brief to pull, last_poll is enough)" do
      assert Kick.acked?(false, true, true)
    end

    test "bootstrap not yet polled → NO ACK (we keep kicking 'engage')" do
      refute Kick.acked?(false, true, false)
    end

    test "worker not yet pulled → NO ACK even if polled (polled counts ONLY for bootstrap)" do
      refute Kick.acked?(false, false, true)
    end
  end

  defp valid_profile do
    %Fleet.CapProfile{
      kind: "CapabilityProfile",
      # Engineer is project-bound, role slot 3; metadata feeds deterministic session minting.
      metadata: %{
        "name" => "engineer",
        "containment" => "bwrap",
        "role_index" => 3,
        "protected" => false,
        "fleet_level" => false
      },
      spec: %{
        "lifetime_scope" => "one-shot",
        "scope" => %{"disallowedTools" => @min_disallowed, "git_ops_denied" => []},
        "knowledge" => %{"skills" => []},
        "invocation" => %{"lifetime_scope" => "one-shot"},
        "modop_set" => []
      }
    }
  end

  # Path-only fixture; deliberately too small to spawn.
  defp profile_with_scope(scope) do
    %Fleet.CapProfile{
      kind: "CapabilityProfile",
      metadata: %{"name" => "x", "containment" => "bwrap"},
      spec: %{"invocation" => %{"lifetime_scope" => scope}}
    }
  end

  defp spawn_via_supervisor(args) do
    StubBackend.set_parent(self())
    Pod.start_link(args)
  end

  defp build_args(pod_id, issue_id) do
    %{
      cap_profile: valid_profile(),
      issue_id: issue_id,
      pod_id: pod_id,
      opts: [repo_id: @test_repo_id]
    }
  end

  # Source repo for the project tests: `main` (src.txt) + orphan branch `ops` (BACKLOG.md).
  defp source_repo_with_doc(dir) do
    File.mkdir_p!(dir)
    g = fn args -> System.cmd("git", ["-C", dir] ++ args, stderr_to_stdout: true) end
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", dir], stderr_to_stdout: true)
    {_, 0} = g.(["config", "user.email", "t@lcars.local"])
    {_, 0} = g.(["config", "user.name", "test"])
    File.write!(Path.join(dir, "src.txt"), "code")
    {_, 0} = g.(["add", "."])
    {_, 0} = g.(["commit", "-q", "-m", "code"])
    {_, 0} = g.(["checkout", "-q", "--orphan", "ops"])
    {_, _} = g.(["rm", "-rfq", "."])
    File.write!(Path.join(dir, "BACKLOG.md"), "doc")
    {_, 0} = g.(["add", "."])
    {_, 0} = g.(["commit", "-q", "-m", "doc"])
    {_, 0} = g.(["checkout", "-q", "main"])
    dir
  end

  # The backend returns a Port and tmux session, not the preallocated session ID.
  # A nil tmux session keeps these stub pods non-kickable.
  defp interactive_reply(opts \\ []) do
    {:ok,
     %{
       port: Keyword.get(opts, :port),
       tmux_session: nil
     }}
  end

  # Simulate submit_result after the pod reaches :monitoring and has subscribed.
  defp submit_result_event(pod_id, payload) do
    # Use Bus routing: pods subscribe to their own topic, not directly to fleet.events.
    Bus.broadcast_main(
      Fleet.Event.new(:task_queue, :"work_item.completed",
        pod_id: pod_id,
        correlation_id: "test-corr-#{pod_id}",
        payload: %{result: payload}
      )
    )
  end

  defp state_fs_path(pod_id, scope_dir \\ "pods") do
    root = Application.get_env(:lcars_fleet, :spawner_state_fs_root)
    Path.join([root, scope_dir, pod_id, "state.json"])
  end

  # kill -0 also succeeds for zombies; use the probe that distinguishes them.
  defp os_alive?(os_pid), do: Fleet.Test.OsProbe.alive?(os_pid)

  # The SIGTERM is asynchronous: the wait is for the death itself, the assertion after it says
  # whether it came.
  defp await_os_death(os_pid), do: Await.until(fn -> not os_alive?(os_pid) end, @os_death_ms)

  # Whether the result deadline has fired: no longer armed, or the pod is gone (which the
  # assertions after the wait then report).
  defp deadline_over?(pid) do
    not StatemProbe.pending?(pid, @result_deadline)
  catch
    :exit, _ -> true
  end

  defp liveness_tick?(event), do: match?({:in, {{:timeout, :liveness}, :tick}, _state}, event)

  setup do
    case Registry.start_link(keys: :unique, name: Fleet.Spawner.Registry) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    :ok
  end

  describe "interactive happy path (result event → stop)" do
    test "pod.result_submitted received → extract → release → :normal stop" do
      Process.flag(:trap_exit, true)
      StubBackend.set_reply(interactive_reply())

      pod_id = "pod-happy-#{System.unique_integer([:positive])}"

      assert {:ok, pid} = spawn_via_supervisor(build_args(pod_id, "issue-1"))

      assert_receive {:launch_called, _args, env}, @ceil
      # CLAUDE_DIR supplies the credentials bind; OAuth is not injected into the environment.
      assert env["CLAUDE_DIR"] =~ ".claude"

      # Barrier: pod in :monitoring ⇒ do_monitor ran ⇒ subscribed to the Bus.
      assert %{phase: :monitoring} = GenServer.call(pid, :info, @ceil)

      submit_result_event(pod_id, %{"answer" => "OK"})

      assert_receive {:EXIT, ^pid, :normal}, @ceil

      content = File.read!(state_fs_path(pod_id)) |> Jason.decode!()
      assert content["phase"] == "succeeded"
    end

    test "R1-20: state.json PRESENT but CORRUPT → LOUD recover (error), no silent fresh init" do
      Process.flag(:trap_exit, true)
      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-corrupt-#{System.unique_integer([:positive])}"

      path = state_fs_path(pod_id)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "{ this is not json")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, _pid} = spawn_via_supervisor(build_args(pod_id, "issue-1"))
          assert_receive {:launch_called, _args, _env}, @ceil
        end)

      assert log =~ "CORRUPT", "a corrupt pod state.json must be LOUD (error), not silent"
    end

    test "R1-20: state.json ABSENT → SILENT fresh init (no false corrupt warning)" do
      Process.flag(:trap_exit, true)
      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-fresh-#{System.unique_integer([:positive])}"

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, _pid} = spawn_via_supervisor(build_args(pod_id, "issue-1"))
          assert_receive {:launch_called, _args, _env}, @ceil
        end)

      refute log =~ "CORRUPT"
      refute log =~ "recover: state.json"
    end

    # StepRunConsumer needs pod.completed to finish the step run. A failed broadcast must
    # retain the result for retry instead of releasing the pod and leaving the step unfinished.
    test "MA-04: failing pod.completed broadcast → pod NOT released/killed (stays alive), fail-loud" do
      Process.flag(:trap_exit, true)
      Application.put_env(:lcars_fleet, :spawner_event_bus, RaiseBus)
      on_exit(fn -> Application.delete_env(:lcars_fleet, :spawner_event_bus) end)

      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-ma04-#{System.unique_integer([:positive])}"

      assert {:ok, pid} = spawn_via_supervisor(build_args(pod_id, "issue-1"))
      assert_receive {:launch_called, _args, _env}, @ceil
      assert %{phase: :monitoring} = GenServer.call(pid, :info, @ceil)

      submit_result_event(pod_id, %{"answer" => "OK"})

      # Barrier: the event comes from this process, and the pod runs its failed completion to its
      # end before it reads its mailbox again — it answers this call after both.
      assert %{phase: :monitoring} = GenServer.call(pid, :info, @ceil)
      refute_received {:EXIT, ^pid, :normal}
      assert Process.alive?(pid)

      GenServer.stop(pid)
    end

    test "MA-04b: pod.completed fails on the 1st shot then SUCCEEDS on the bounded retry → pod.completed finally emitted" do
      Process.flag(:trap_exit, true)
      Phoenix.PubSub.subscribe(Fleet.PubSub, "fleet.events")
      {:ok, agent} = Agent.start_link(fn -> 0 end)
      Application.put_env(:lcars_fleet, :spawner_flaky_agent, agent)
      Application.put_env(:lcars_fleet, :spawner_event_bus, FlakyBus)

      on_exit(fn ->
        Application.delete_env(:lcars_fleet, :spawner_event_bus)
        Application.delete_env(:lcars_fleet, :spawner_flaky_agent)
      end)

      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-ma04b-#{System.unique_integer([:positive])}"

      assert {:ok, pid} = spawn_via_supervisor(build_args(pod_id, "issue-1"))
      assert_receive {:launch_called, _, _}, @ceil
      assert %{phase: :monitoring} = GenServer.call(pid, :info, @ceil)

      # The incoming event uses Bus directly; the injected FlakyBus intercepts the pod’s outgoing
      # completion. The one-second extract retry must emit it again.
      submit_result_event(pod_id, %{"answer" => "OK"})

      assert_receive %Fleet.Event{source: :spawner, type: :"pod.completed"}, @ceil
      assert_receive {:EXIT, ^pid, :normal}, @ceil
    end

    test "SLOT-FREEZE: the pod ADOPTS the TASK's issue_id -> the deliverable follows the RIGHT brick (not the spawn's)" do
      # Use different spawn/task issue IDs: publication must follow the task actually completed.
      Process.flag(:trap_exit, true)
      Phoenix.PubSub.subscribe(Fleet.PubSub, "fleet.events")
      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-adopt-#{System.unique_integer([:positive])}"

      assert {:ok, pid} = spawn_via_supervisor(build_args(pod_id, "issue-4"))
      assert_receive {:launch_called, _, _}, @ceil
      assert %{phase: :monitoring} = GenServer.call(pid, :info, @ceil)

      Bus.broadcast_main(
        Fleet.Event.new(:task_queue, :"work_item.completed",
          pod_id: pod_id,
          correlation_id: "c-adopt",
          payload: %{result: %{"answer" => "OK"}, issue_id: "issue-3"}
        )
      )

      assert_receive %Fleet.Event{
                       type: :"pod.completed",
                       payload: %{"issue_id" => "issue-3"}
                     },
                     @ceil
    end

    test "POD_DIR + artifacts created (pod in MONITORING as long as no deliverable)" do
      StubBackend.set_reply(interactive_reply())

      pod_id = "pod-dir-#{System.unique_integer([:positive])}"
      {:ok, pid} = spawn_via_supervisor(build_args(pod_id, "issue-1"))
      assert_receive {:launch_called, _args, _env}, @ceil

      info = GenServer.call(pid, :info, @ceil)
      assert info.phase == :monitoring
      assert File.dir?(info.pod_dir)
      assert File.exists?(Path.join(info.pod_dir, ".cap-profile.json"))

      # The pod owns .claude; bwrap binds only the human’s .credentials.json inside it.
      assert File.dir?(Path.join(info.pod_dir, ".claude")),
             "pod_dir/.claude must exist (pod-owned target of the .credentials.json bind)"

      # Human settings could load hooks despite --setting-sources; exclude that file.
      refute File.exists?(Path.join(info.pod_dir, ".claude/settings.json")),
             ".claude/settings.json must NOT exist (otherwise hooks would load)"

      assert File.exists?(Path.join(info.pod_dir, ".lcars/system-prompt.md"))
      assert File.exists?(Path.join(info.pod_dir, "CLAUDE.md"))
      assert File.exists?(Path.join(info.pod_dir, ".lcars/protocole-user.md"))
      assert File.exists?(Path.join(info.pod_dir, "issues/issue-1.md"))

      # the Monitor rail is gone: no watch.sh is provisioned any more
      refute File.exists?(Path.join(info.pod_dir, "watch.sh"))

      # The composed prompt must carry the role identity and the runtime-contract protocol.
      sp = File.read!(Path.join(info.pod_dir, ".lcars/system-prompt.md"))
      assert sp =~ "System Prompt — engineer"
      assert sp =~ "submit_result"
      assert sp =~ "engage"
      # the long-lived engineer is woken by the harness: nothing to arm, the reminder is named
      assert sp =~ "RÉVEIL LCARS"
      refute sp =~ "watch.sh"

      hook = Path.join(info.pod_dir, "wake_hook.sh")

      assert File.read!(hook) ==
               File.read!(Application.app_dir(:lcars_fleet, "priv/spawner/wake_hook.sh"))

      %File.Stat{mode: hook_mode} = File.stat!(hook)
      assert Bitwise.band(hook_mode, 0o100) != 0, "wake_hook.sh must be executable (owner)"

      Process.exit(pid, :kill)
    end

    test "PUSH — the work (opts[:brief]) is delivered in issues/<issue_id>.md" do
      StubBackend.set_reply(interactive_reply())

      pod_id = "pod-brief-#{System.unique_integer([:positive])}"
      brief = "Compile le module X et retourne le nombre de warnings."

      args = %{
        cap_profile: valid_profile(),
        issue_id: "issue-1",
        pod_id: pod_id,
        opts: [brief: brief, repo_id: @test_repo_id]
      }

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _args, _env}, @ceil

      info = GenServer.call(pid, :info, @ceil)
      # The brief is project content, avoiding direct REPL prompt injection.
      issue = File.read!(Path.join(info.pod_dir, "issues/issue-1.md"))
      assert issue =~ "LCARS pod (role engineer"
      assert issue =~ brief
      assert issue =~ "submit_result"

      Process.exit(pid, :kill)
    end

    test "PUSH — the mandate is MOUNTED content-addressed in issues/mandate.md (pod reads, not trusts)" do
      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-mandate-#{System.unique_integer([:positive])}"

      # Create a later commit so reading HEAD instead of the pinned SHA produces different content.
      ops = Fleet.TestEnv.tmp_path("ops")
      File.mkdir_p!(Path.join(ops, "briefs"))
      {_, 0} = System.cmd("git", ["init", "-q"], cd: ops)
      {_, 0} = System.cmd("git", ["-C", ops, "config", "user.email", "h@l"])
      {_, 0} = System.cmd("git", ["-C", ops, "config", "user.name", "H"])
      File.write!(Path.join([ops, "briefs", "issue-1-engineer.md"]), "MANDAT PINNÉ v1")
      {_, 0} = System.cmd("git", ["-C", ops, "add", "."])
      {_, 0} = System.cmd("git", ["-C", ops, "commit", "-q", "-m", "v1"])
      {sha, 0} = System.cmd("git", ["-C", ops, "rev-parse", "HEAD"])
      sha = String.trim(sha)
      File.write!(Path.join([ops, "briefs", "issue-1-engineer.md"]), "MANDAT v2")
      {_, 0} = System.cmd("git", ["-C", ops, "add", "."])
      {_, 0} = System.cmd("git", ["-C", ops, "commit", "-q", "-m", "v2"])
      on_exit(fn -> File.rm_rf(ops) end)

      args = %{
        cap_profile: valid_profile(),
        issue_id: "issue-1",
        pod_id: pod_id,
        opts: [
          mandate: %{ref: "briefs/issue-1-engineer.md", sha: sha, ops_path: ops},
          repo_id: @test_repo_id
        ]
      }

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _args, _env}, @ceil

      info = GenServer.call(pid, :info, @ceil)
      mandate = File.read!(Path.join(info.pod_dir, "issues/mandate.md"))
      assert mandate == "MANDAT PINNÉ v1"

      Process.exit(pid, :kill)
    end

    test "PUSH — the mount's `filename` is honoured: a custom name lands under it, not mandate.md" do
      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-filename-#{System.unique_integer([:positive])}"

      ops = Fleet.TestEnv.tmp_path("ops")
      File.mkdir_p!(Path.join(ops, "briefs"))
      {_, 0} = System.cmd("git", ["init", "-q"], cd: ops)
      {_, 0} = System.cmd("git", ["-C", ops, "config", "user.email", "h@l"])
      {_, 0} = System.cmd("git", ["-C", ops, "config", "user.name", "H"])
      File.write!(Path.join([ops, "briefs", "issue-1-engineer.md"]), "LE BRIEF")
      {_, 0} = System.cmd("git", ["-C", ops, "add", "."])
      {_, 0} = System.cmd("git", ["-C", ops, "commit", "-q", "-m", "v1"])
      {sha, 0} = System.cmd("git", ["-C", ops, "rev-parse", "HEAD"])
      sha = String.trim(sha)
      on_exit(fn -> File.rm_rf(ops) end)

      args = %{
        cap_profile: valid_profile(),
        issue_id: "issue-1",
        pod_id: pod_id,
        opts: [
          mandate: %{
            ref: "briefs/issue-1-engineer.md",
            sha: sha,
            ops_path: ops,
            filename: "brief.md"
          },
          repo_id: @test_repo_id
        ]
      }

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _args, _env}, @ceil

      info = GenServer.call(pid, :info, @ceil)
      # Per-role mounts can select brief.md or criteria.md through mount.filename.
      assert File.read!(Path.join(info.pod_dir, "issues/brief.md")) == "LE BRIEF"
      refute File.exists?(Path.join(info.pod_dir, "issues/mandate.md"))

      Process.exit(pid, :kill)
    end

    test "PUSH — admin.spawn (opts[:brief] + self_enqueue_brief, no dispatcher) enqueues the brief in the TaskQueue (get_work_item channel) [F-arch-MCP]" do
      StubBackend.set_reply(interactive_reply())

      pod_id = "pod-mq-#{System.unique_integer([:positive])}"
      brief = "Crée le projet poc-run-5 puis délègue digit_sum."
      on_exit(fn -> Fleet.TaskQueue.clear_for_pod(pod_id) end)

      args = %{
        cap_profile: valid_profile(),
        issue_id: "issue-mq",
        pod_id: pod_id,
        opts: [brief: brief, self_enqueue_brief: true, repo_id: @test_repo_id]
      }

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _args, _env}, @ceil

      assert [%{brief: ^brief}] =
               Enum.filter(Fleet.TaskQueue.list_pending(), &(&1.pod_id == pod_id))

      Process.exit(pid, :kill)
    end

    test "PUSH — dispatch spawn (opts[:brief], NO self_enqueue flag) never self-enqueues, even on a FREE slot (self-enqueue race fix) [F-arch-MCP]" do
      StubBackend.set_reply(interactive_reply())

      pod_id = "pod-mq2-#{System.unique_integer([:positive])}"
      on_exit(fn -> Fleet.TaskQueue.clear_for_pod(pod_id) end)

      # The dispatcher owns lock → pod → enqueue → wake. opts[:brief] also carries provenance,
      # so its presence alone must not enqueue. :launch_called occurs after projecting, where
      # self-enqueue would already have happened.
      args = %{
        cap_profile: valid_profile(),
        issue_id: "issue-mq2",
        pod_id: pod_id,
        opts: [brief: "dispatch-brief", repo_id: @test_repo_id]
      }

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _args, _env}, @ceil

      assert [] = Enum.filter(Fleet.TaskQueue.list_pending(), &(&1.pod_id == pod_id))

      Process.exit(pid, :kill)
    end

    test "git_ops_denied (cap-profile) merged into disallowedTools of the .cap-profile.json written to the pod" do
      StubBackend.set_reply(interactive_reply())

      profile = valid_profile()

      profile =
        put_in(profile.spec["scope"], %{
          "disallowedTools" => @min_disallowed,
          "git_ops_denied" => ["push --force", "reset --hard"]
        })

      pod_id = "pod-gitops-#{System.unique_integer([:positive])}"

      args = %{
        cap_profile: profile,
        issue_id: "issue-1",
        pod_id: pod_id,
        opts: [repo_id: @test_repo_id]
      }

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _, _}, @ceil

      info = GenServer.call(pid, :info, @ceil)
      written = File.read!(Path.join(info.pod_dir, ".cap-profile.json")) |> Jason.decode!()
      disallowed = get_in(written, ["spec", "scope", "disallowedTools"])

      assert "web_search" in disallowed
      assert "Bash(git push --force:*)" in disallowed
      assert "Bash(git reset --hard:*)" in disallowed

      Process.exit(pid, :kill)
    end

    test "state.json written after launch (recovery point, PRE-ALLOCATED session_id)" do
      # An explicit UUID seed must be passed to the launcher and persisted unchanged.
      StubBackend.set_reply(interactive_reply())

      seed = "abcdef01-2345-4678-9abc-def012345678"
      pod_id = "pod-state-#{System.unique_integer([:positive])}"
      args = build_args(pod_id, "issue-1") |> Map.put(:opts, session_id: seed)
      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _args, _env}, @ceil
      # :launch_called is sent inside the backend before state.json is written. The synchronous
      # :info call waits for the pod’s launch transitions to finish.
      assert %{phase: :monitoring} = GenServer.call(pid, :info, @ceil)

      # The recovery key is the state.json path; pod_id need not be duplicated in its contents.
      content = File.read!(state_fs_path(pod_id)) |> Jason.decode!()
      assert content["v"] == 1
      assert content["issue_id"] == "issue-1"
      assert content["session_id"] == seed
      assert is_binary(content["cap_profile_name"])
      assert is_binary(content["started_at"])
      assert is_list(content["conditions"])
      assert content["phase"] in ["launching", "monitoring"]

      Process.exit(pid, :kill)
    end

    test "BND-024: non-UUID opts[:session_id] → spawn REFUSED (never an arbitrary identity)" do
      Process.flag(:trap_exit, true)
      pod_id = "pod-badseed-#{System.unique_integer([:positive])}"

      assert {:error, {%ArgumentError{message: msg}, _stack}} =
               spawn_via_supervisor(%{
                 cap_profile: valid_profile(),
                 issue_id: "issue-1",
                 pod_id: pod_id,
                 opts: [session_id: "sess-xyz", repo_id: @test_repo_id]
               })

      assert msg =~ "not a valid UUID"
      refute_received {:launch_called, _args, _env}
    end
  end

  describe "BL-055 — deterministic session_id at spawn (Fleet.Spawner.SessionId)" do
    setup do
      StubBackend.set_reply(interactive_reply())
      :ok
    end

    defp gatekeeper_args(pod_id, opts) do
      # This project-bound gatekeeper fixture explicitly enables remote_control to exercise
      # Desktop slot capture/resume. The shipped gatekeeper declares false.
      gk = %{
        valid_profile()
        | metadata: %{
            "name" => "gatekeeper",
            "containment" => "bwrap",
            "role_index" => 2
          },
          spec: put_in(valid_profile().spec, ["invocation", "remote_control"], true)
      }

      %{
        cap_profile: gk,
        issue_id: "issue-1",
        pod_id: pod_id,
        opts: Keyword.put_new(opts, :repo_id, 7)
      }
    end

    test "fleet-scope role (role_index 0) → deterministic hexspeak session_id, repo 0000 (v2)" do
      pod_id = "pod-sf-det-#{System.unique_integer([:positive])}"

      sf = %{
        valid_profile()
        | metadata: %{"name" => "starfleet", "containment" => "bwrap", "role_index" => 0}
      }

      args = %{cap_profile: sf, issue_id: "issue-1", pod_id: pod_id, opts: [uid: 4242]}
      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _args, _env}, @ceil

      # sync barrier (state.json written at LAUNCH, after :launch_called) — cf. the state.json test
      GenServer.call(pid, :info, @ceil)

      content = File.read!(state_fs_path(pod_id)) |> Jason.decode!()
      expected = SessionId.encode(0, Fleet.CapProfile.kill_class(sf), 4242, 0)
      assert content["session_id"] == expected
    end

    test "project-bound role (gatekeeper, reorg) → deterministic session_id with ITS repo (v2)" do
      pod_id = "pod-gk-det-#{System.unique_integer([:positive])}"
      # uid injected (hermetic — else the assert would depend on the runner's uid).
      args = gatekeeper_args(pod_id, uid: 4242, repo_id: 7)
      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _args, _env}, @ceil

      GenServer.call(pid, :info, @ceil)

      content = File.read!(state_fs_path(pod_id)) |> Jason.decode!()

      expected =
        SessionId.encode(2, Fleet.CapProfile.kill_class(args.cap_profile), 4242, 7)

      assert content["session_id"] == expected
    end

    test "explicit opts[:session_id] WINS (e.g. arch boot-from-base on 0badcafe)" do
      pod_id = "pod-explicit-#{System.unique_integer([:positive])}"

      {:ok, pid} =
        spawn_via_supervisor(
          gatekeeper_args(pod_id, session_id: "0badcafe-feed-4dad-babe-0000dec0de01")
        )

      assert_receive {:launch_called, _args, _env}, @ceil
      GenServer.call(pid, :info, @ceil)

      content = File.read!(state_fs_path(pod_id)) |> Jason.decode!()
      assert content["session_id"] == "0badcafe-feed-4dad-babe-0000dec0de01"
    end

    test "project-bound (engineer) WITHOUT repo_id → spawn REFUSED (unconstructible identity, forge unresolved)" do
      Process.flag(:trap_exit, true)
      pod_id = "pod-eng-norepo-#{System.unique_integer([:positive])}"

      assert {:error, {%ArgumentError{message: msg}, _stack}} =
               spawn_via_supervisor(%{
                 cap_profile: valid_profile(),
                 issue_id: "issue-1",
                 pod_id: pod_id,
                 opts: []
               })

      assert msg =~ "project-bound"
      assert msg =~ "without repo_id"
      refute_received {:launch_called, _args, _env}
    end

    test "DR-020: repo_id > 9999 (outside <REPO4>) → spawn REFUSED loud, NO silent modulo truncation" do
      # Modulo truncation would collide repo 10000 with repo 0 in the deterministic session ID.
      Process.flag(:trap_exit, true)
      pod_id = "pod-eng-bigrepo-#{System.unique_integer([:positive])}"

      assert {:error, {%ArgumentError{message: msg}, _stack}} =
               spawn_via_supervisor(%{
                 cap_profile: valid_profile(),
                 issue_id: "issue-1",
                 pod_id: pod_id,
                 opts: [repo_id: 10_000]
               })

      assert msg =~ "<REPO4>"
      assert msg =~ "no silent modulo"
      refute_received {:launch_called, _args, _env}
    end

    test "project-bound (engineer) WITH repo_id → deterministic hexspeak (v2: class + uid + DECIMAL repo)" do
      pod_id = "pod-eng-repo-#{System.unique_integer([:positive])}"
      # Inject uid for reproducibility; repo 161 tests decimal encoding.
      args = build_args(pod_id, "issue-1") |> Map.put(:opts, repo_id: 161, uid: 4242)
      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _args, _env}, @ceil
      GenServer.call(pid, :info, @ceil)

      content = File.read!(state_fs_path(pod_id)) |> Jason.decode!()

      expected =
        SessionId.encode(3, Fleet.CapProfile.kill_class(valid_profile()), 4242, 161)

      assert content["session_id"] == expected
    end

    test "seed decision: a captured sidecar for the identity → resume-FROM-SEED (slot back)",
         %{tmp_dir: tmp_dir} do
      pod_id = "pod-seed-#{System.unique_integer([:positive])}"
      args = gatekeeper_args(pod_id, uid: 4242, repo_id: 7)

      uuid =
        SessionId.encode(2, Fleet.CapProfile.kill_class(args.cap_profile), 4242, 7)

      Application.put_env(:lcars_fleet, :spawner_seed_store_root, Path.join(tmp_dir, "seeds"))
      on_exit(fn -> Application.delete_env(:lcars_fleet, :spawner_seed_store_root) end)
      File.mkdir_p!(Path.join([tmp_dir, "seeds", "_slots"]))

      File.write!(
        Path.join([tmp_dir, "seeds", "_slots", "#{uuid}.jsonl"]),
        ~s({"type":"bridge-session","bridgeSessionId":"cse_01GRAINE","sessionId":"#{uuid}"}\n)
      )

      {:ok, _pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _largs, env}, @ceil

      assert env["LCARS_POD_RESUME"] == "1"

      restored =
        Path.join([tmp_dir, "pods", "pod_#{pod_id}", ".claude", "projects"])
        |> then(fn base ->
          base |> File.ls!() |> Enum.map(&Path.join([base, &1, "#{uuid}.jsonl"]))
        end)
        |> Enum.find(&File.exists?/1)

      assert restored, "the seed should be restored under the identity's jsonl path"
      assert File.read!(restored) =~ "cse_01GRAINE"
    end

    # ⚖ capitaine, 2026-10-10 : starfleet relancé reprenait la conversation de son slot (du 05/10),
    # pas celle que l'humain avait ouverte par `/clear` à 16:27 ; l'ancienne doit rester à `/resume`.
    test "a human's conversation: the NEWEST real transcript is resumed, the others are kept",
         %{tmp_dir: tmp_dir} do
      pod_id = "pod-latest-#{System.unique_integer([:positive])}"
      args = gatekeeper_args(pod_id, uid: 4242, repo_id: 7)
      slot = SessionId.encode(2, Fleet.CapProfile.kill_class(args.cap_profile), 4242, 7)
      newer = "6a72cc6d-3d71-4732-aa23-c81188796eb2"
      preamble_only = "11111111-2222-4333-8444-555555555555"

      pod_dir = Path.join([tmp_dir, "pods", "pod_#{pod_id}"])
      cwd = LaunchSpec.pod_cwd(args.opts, args.cap_profile, pod_dir)
      dir = Path.join([pod_dir, ".claude", "projects", SeedStore.slugify(cwd)])
      File.mkdir_p!(dir)

      write = fn id, body, mtime ->
        path = Path.join(dir, id <> ".jsonl")
        File.write!(path, body)
        File.touch!(path, mtime)
      end

      write.(slot, ~s({"type":"user","sessionId":"#{slot}"}\n), 1_000)
      write.(newer, ~s({"type":"assistant","sessionId":"#{newer}"}\n), 2_000)
      # newest of all, but no exchange in it: not a conversation
      write.(preamble_only, ~s({"type":"mode","mode":"normal"}\n), 3_000)

      {:ok, _pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _largs, env}, @ceil

      assert env["LCARS_POD_RESUME"] == "1"
      assert env["LCARS_POD_SESSION_ID"] == newer
      # nothing renamed or removed: the harness's `/resume` still lists the slot's conversation
      assert File.exists?(Path.join(dir, slot <> ".jsonl"))
      refute File.exists?(Path.join(dir, slot <> ".jsonl.dead"))
    end

    # ⚖ #419 : le 28/11, Claude Code a continué la conversation de l'architecte d'als-app dans une
    # autre session ; l'ancien processus écrivait encore dans le transcript d'origine, devenu le plus
    # récent du disque. La session vivante est le bout de la chaîne `continued-in`.
    defp transcripts!(tmp_dir, prefix) do
      pod_id = "#{prefix}-#{System.unique_integer([:positive])}"
      args = gatekeeper_args(pod_id, uid: 4242, repo_id: 7)
      pod_dir = Path.join([tmp_dir, "pods", "pod_#{pod_id}"])
      cwd = LaunchSpec.pod_cwd(args.opts, args.cap_profile, pod_dir)
      dir = Path.join([pod_dir, ".claude", "projects", SeedStore.slugify(cwd)])
      File.mkdir_p!(dir)

      write = fn id, lines, mtime ->
        path = Path.join(dir, id <> ".jsonl")
        File.write!(path, Enum.map(lines, &[&1, "\n"]))
        File.touch!(path, mtime)
      end

      {args, dir, write}
    end

    defp exchange(id), do: ~s({"type":"user","sessionId":"#{id}","message":"bonjour"})
    defp queue_op(id), do: ~s({"type":"queue-operation","sessionId":"#{id}"})

    defp continued_in(id, target) do
      ~s({"type":"continued-in","timestamp":"2026-11-28T20:55:49.000Z","sessionId":"#{id}",) <>
        ~s("continuedInSessionId":"#{target}"})
    end

    defp resumed_session(args) do
      {:ok, _pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _largs, env}, @ceil
      assert env["LCARS_POD_RESUME"] == "1"
      env["LCARS_POD_SESSION_ID"]
    end

    @a "12aa3486-ff3a-49fd-ac00-6fd4d6c071ef"
    @b "d4f924e4-073e-4b5d-bf4c-bd0f511dc757"
    @c "3c3c3c3c-0000-4000-8000-00000000000c"
    @x "5e5e5e5e-0000-4000-8000-00000000000e"

    test "a conversation continued in another session is not resumed: its continuation is",
         %{tmp_dir: tmp_dir} do
      {args, dir, write} = transcripts!(tmp_dir, "pod-cont")

      write.(@b, [exchange(@b)], 2_000)
      # continued in B, and written after B by the old process's hook
      write.(@a, [exchange(@a), continued_in(@a, @b), queue_op(@a)], 3_000)

      assert resumed_session(args) == @b
      # nothing renamed or removed
      assert File.exists?(Path.join(dir, @a <> ".jsonl"))
    end

    test "the continued-in chain is followed to its end, past a newer uncontinued conversation",
         %{tmp_dir: tmp_dir} do
      {args, _dir, write} = transcripts!(tmp_dir, "pod-chain")

      write.(@b, [exchange(@b), continued_in(@b, @c)], 1_000)
      write.(@c, [exchange(@c)], 2_000)
      # newer than the end of the chain, never continued: not the live session
      write.(@x, [exchange(@x)], 3_000)
      write.(@a, [exchange(@a), continued_in(@a, @b), queue_op(@a)], 4_000)

      assert resumed_session(args) == @c
    end

    test "a continued-in target that is absent: the newest uncontinued conversation",
         %{tmp_dir: tmp_dir} do
      {args, _dir, write} = transcripts!(tmp_dir, "pod-gone")

      write.(@x, [exchange(@x)], 1_000)
      write.(@c, [exchange(@c)], 2_000)
      write.(@a, [exchange(@a), continued_in(@a, @b)], 3_000)

      assert resumed_session(args) == @c
    end

    test "a continued-in target without exchange, or a loop: the newest uncontinued one",
         %{tmp_dir: tmp_dir} do
      {args, _dir, write} = transcripts!(tmp_dir, "pod-empty")

      write.(@x, [exchange(@x)], 1_000)
      # A's last continued-in wins: B, which holds no exchange
      write.(@b, [queue_op(@b)], 2_000)
      # newer than X, but continued itself: not a fallback
      write.(@c, [exchange(@c), continued_in(@c, @a)], 3_000)
      write.(@a, [exchange(@a), continued_in(@a, @c), continued_in(@a, @b)], 4_000)

      assert resumed_session(args) == @x

      {args2, _dir, write2} = transcripts!(tmp_dir, "pod-loop")

      # A → C → A: a loop
      write2.(@x, [exchange(@x)], 1_000)
      write2.(@c, [exchange(@c), continued_in(@c, @a)], 3_000)
      write2.(@a, [exchange(@a), continued_in(@a, @c)], 4_000)

      assert resumed_session(args2) == @x
    end

    test "a continued-in without target, a malformed one, an unreadable transcript: no crash",
         %{tmp_dir: tmp_dir} do
      {args, dir, write} = transcripts!(tmp_dir, "pod-odd")

      write.(@c, [exchange(@c)], 1_000)
      # no `continuedInSessionId`, a target that is no session id, a line that is no JSON:
      # none of them is a continuation, A is an ordinary conversation
      write.(
        @a,
        [
          exchange(@a),
          ~s({"type":"continued-in","sessionId":"#{@a}"}),
          ~s({"type":"continued-in","continuedInSessionId":"pas-un-uuid"}),
          ~s({"type":"continued-in","continuedInSessionId":)
        ],
        2_000
      )

      # newest of all, and unreadable
      write.(@x, [exchange(@x)], 3_000)
      File.chmod!(Path.join(dir, @x <> ".jsonl"), 0o000)
      on_exit(fn -> File.chmod(Path.join(dir, @x <> ".jsonl"), 0o600) end)

      assert resumed_session(args) == @a
    end

    test "seed decision: NO sidecar, NO live jsonl → fresh create (resume 0)", %{tmp_dir: tmp_dir} do
      pod_id = "pod-noseed-#{System.unique_integer([:positive])}"
      Application.put_env(:lcars_fleet, :spawner_seed_store_root, Path.join(tmp_dir, "seeds"))
      on_exit(fn -> Application.delete_env(:lcars_fleet, :spawner_seed_store_root) end)

      {:ok, _pid} = spawn_via_supervisor(gatekeeper_args(pod_id, uid: 4242, repo_id: 7))
      assert_receive {:launch_called, _largs, env}, @ceil
      assert env["LCARS_POD_RESUME"] == "0"
    end

    test "boot-epoch: a snapshot from a PREVIOUS fleet life + seed → RESUME (not a crash recovery)",
         %{tmp_dir: tmp_dir} do
      # A clean fleet stop can leave nonterminal state.json; an older boot epoch permits seed resume.
      pod_id = "pod-epoch-#{System.unique_integer([:positive])}"
      args = gatekeeper_args(pod_id, uid: 4242, repo_id: 7)

      uuid =
        SessionId.encode(2, Fleet.CapProfile.kill_class(args.cap_profile), 4242, 7)

      # Snapshot of a PREVIOUS fleet life (stale/absent boot_id) — non-terminal phase.
      state_path = state_fs_path(pod_id)
      File.mkdir_p!(Path.dirname(state_path))

      File.write!(
        state_path,
        Jason.encode!(%{
          "v" => 1,
          "pod_id" => pod_id,
          "issue_id" => "issue-1",
          "session_id" => uuid,
          "phase" => "monitoring",
          "boot_id" => "boot-PREVIOUS-LIFE"
        })
      )

      Application.put_env(:lcars_fleet, :spawner_seed_store_root, Path.join(tmp_dir, "seeds"))
      on_exit(fn -> Application.delete_env(:lcars_fleet, :spawner_seed_store_root) end)
      File.mkdir_p!(Path.join([tmp_dir, "seeds", "_slots"]))

      File.write!(
        Path.join([tmp_dir, "seeds", "_slots", "#{uuid}.jsonl"]),
        ~s({"type":"bridge-session","bridgeSessionId":"cse_01EPOCH","sessionId":"#{uuid}"}\n)
      )

      {:ok, _pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _largs, env}, @ceil
      assert env["LCARS_POD_RESUME"] == "1"
    end

    # A same-epoch crash restarts fresh to avoid replaying the session that may have caused it.
    # The seed must exist here: otherwise resume=0 would only prove there was nothing to resume.
    test "boot-epoch: a snapshot from THIS fleet life keeps the fresh-reroll recovery (resume 0)",
         %{tmp_dir: tmp_dir} do
      pod_id = "pod-epoch-same-#{System.unique_integer([:positive])}"
      args = gatekeeper_args(pod_id, uid: 4242, repo_id: 7)

      uuid =
        SessionId.encode(2, Fleet.CapProfile.kill_class(args.cap_profile), 4242, 7)

      state_path = state_fs_path(pod_id)
      File.mkdir_p!(Path.dirname(state_path))

      File.write!(
        state_path,
        Jason.encode!(%{
          "v" => 1,
          "pod_id" => pod_id,
          "issue_id" => "issue-1",
          "session_id" => uuid,
          "phase" => "monitoring",
          "boot_id" => Fleet.Spawner.BootEpoch.id()
        })
      )

      Application.put_env(:lcars_fleet, :spawner_seed_store_root, Path.join(tmp_dir, "seeds"))
      on_exit(fn -> Application.delete_env(:lcars_fleet, :spawner_seed_store_root) end)
      File.mkdir_p!(Path.join([tmp_dir, "seeds", "_slots"]))

      File.write!(
        Path.join([tmp_dir, "seeds", "_slots", "#{uuid}.jsonl"]),
        ~s({"type":"bridge-session","bridgeSessionId":"cse_01SAME","sessionId":"#{uuid}"}\n)
      )

      {:ok, _pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _largs, env}, @ceil
      assert env["LCARS_POD_RESUME"] == "0"
    end

    # #220 — the 25/10 and 16/11 incidents: a login emptied for a while refused every relaunch of the
    # long-lived pods, and the next attempt, in the same fleet life, recreated them fresh and moved
    # their conversation to `.dead`. The refusal comes before the CLI: the session is not in cause.
    defp long_lived_args(pod_id) do
      args = gatekeeper_args(pod_id, uid: 4242, repo_id: 7)

      forever =
        args.cap_profile.spec
        |> Map.put("lifetime_scope", "forever")
        |> put_in(["invocation", "lifetime_scope"], "forever")
        # a long-lived role declares its slot (g24_15), as architect and starfleet do
        |> put_in(["invocation", "slot_scope"], "project")

      %{args | cap_profile: %{args.cap_profile | spec: forever}}
    end

    # The pod's conversation, where the CLI writes it and where the launch decision reads it.
    defp seed_conversation!(tmp_dir, args) do
      # a failing remote-control pod checkpoints its seed: kept in this test's tree
      Fleet.TestEnv.put_env_restoring(
        :lcars_fleet,
        :spawner_seed_store_root,
        Path.join(tmp_dir, "seeds")
      )

      sid = SessionId.encode(2, Fleet.CapProfile.kill_class(args.cap_profile), 4242, 7)
      pod_dir = Path.join([tmp_dir, "pods", "pod_#{args.pod_id}"])
      cwd = LaunchSpec.pod_cwd(args.opts, args.cap_profile, pod_dir)
      dir = Path.join([pod_dir, ".claude", "projects", SeedStore.slugify(cwd)])
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, sid <> ".jsonl"), ~s({"type":"user","sessionId":"#{sid}"}\n))
      {sid, dir}
    end

    defp pods_login(tmp_dir), do: Path.join([tmp_dir, ".claude-pods", ".credentials.json"])

    defp empty_login!(tmp_dir) do
      good = File.read!(pods_login(tmp_dir))

      File.write!(
        pods_login(tmp_dir),
        Jason.encode!(%{"claudeAiOauth" => %{"accessToken" => ""}})
      )

      good
    end

    test "#220: a refusal BEFORE the CLI (empty login) keeps the conversation — the next attempt " <>
           "of the same fleet life resumes it, nothing goes to .dead",
         %{tmp_dir: tmp_dir} do
      Process.flag(:trap_exit, true)
      pod_id = "pod-precli-#{System.unique_integer([:positive])}"
      args = long_lived_args(pod_id)
      {sid, dir} = seed_conversation!(tmp_dir, args)
      good = empty_login!(tmp_dir)

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:EXIT, ^pid, {:shutdown, {:credentials_invalid, _}}}, @ceil
      refute_received {:launch_called, _, _}

      snap = pod_id |> state_fs_path() |> File.read!() |> Jason.decode!()
      assert %{"phase" => "failed", "failed_before_cli" => true, "resume" => true} = snap
      assert snap["boot_id"] == Fleet.Spawner.BootEpoch.id(), "the same fleet life"

      # a second refusal, the gap still open: still nothing renamed
      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:EXIT, ^pid, {:shutdown, {:credentials_invalid, _}}}, @ceil

      File.write!(pods_login(tmp_dir), good)
      {:ok, _pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _largs, env}, @ceil

      assert env["LCARS_POD_RESUME"] == "1"
      assert env["LCARS_POD_SESSION_ID"] == sid
      assert File.exists?(Path.join(dir, sid <> ".jsonl"))
      assert Path.wildcard(Path.join(dir, "*.dead")) == []
    end

    test "#220: a CLI that RAN then died keeps the current rule — fresh session, no replay",
         %{tmp_dir: tmp_dir} do
      Process.flag(:trap_exit, true)
      pod_id = "pod-postcli-#{System.unique_integer([:positive])}"
      args = long_lived_args(pod_id)
      {_sid, _dir} = seed_conversation!(tmp_dir, args)

      fake_port = Port.open({:spawn, "/bin/sleep 60"}, [:binary, :exit_status])
      StubBackend.set_reply(interactive_reply(port: fake_port))
      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _, %{"LCARS_POD_RESUME" => "1"}}, @ceil

      send(pid, {fake_port, {:exit_status, 1}})
      assert_receive {:EXIT, ^pid, {:shutdown, {:exited_before_result, 1}}}, @ceil

      refute Map.has_key?(
               File.read!(state_fs_path(pod_id)) |> Jason.decode!(),
               "failed_before_cli"
             )

      StubBackend.set_reply(interactive_reply())
      {:ok, _pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _largs, env}, @ceil
      assert env["LCARS_POD_RESUME"] == "0"
    end

    test "#220: a failure of the launch BACKEND is not before the CLI — current rule (resume 0)",
         %{tmp_dir: tmp_dir} do
      Process.flag(:trap_exit, true)
      pod_id = "pod-backendfail-#{System.unique_integer([:positive])}"
      args = long_lived_args(pod_id)
      {_sid, _dir} = seed_conversation!(tmp_dir, args)

      StubBackend.set_reply({:error, :bwrap_failed})
      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:EXIT, ^pid, {:shutdown, {:launch_failed, :bwrap_failed}}}, @ceil
      assert_receive {:launch_called, _, _}, @ceil

      refute Map.has_key?(
               File.read!(state_fs_path(pod_id)) |> Jason.decode!(),
               "failed_before_cli"
             )

      StubBackend.set_reply(interactive_reply())
      {:ok, _pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _largs, env}, @ceil
      assert env["LCARS_POD_RESUME"] == "0"
    end

    test "UUID GC: a stale <uuid>.jsonl (pod_dir surviving a crash) is removed before --session-id",
         %{tmp_dir: tmp_dir} do
      pod_id = "pod-gc-#{System.unique_integer([:positive])}"
      args = gatekeeper_args(pod_id, uid: 4242, repo_id: 7)

      uuid =
        SessionId.encode(2, Fleet.CapProfile.kill_class(args.cap_profile), 4242, 7)

      # Simulate a surviving pod directory containing the deterministic UUID’s stale transcript.
      stale =
        Path.join([
          tmp_dir,
          "pods",
          "pod_#{pod_id}",
          ".claude",
          "projects",
          "-home-x",
          "#{uuid}.jsonl"
        ])

      File.mkdir_p!(Path.dirname(stale))
      File.write!(stale, "{}\n")
      assert File.exists?(stale)

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _args, _env}, @ceil
      GenServer.call(pid, :info, @ceil)

      refute File.exists?(stale), "the stale jsonl should have been GC'd before the --session-id"
    end
  end

  describe "#kill-yolo — LCARS_PERMISSION_MODE (--permission-mode vs --dangerously-skip)" do
    setup do
      StubBackend.set_reply(interactive_reply())
      :ok
    end

    test "default = 'default' (claude_launch → --permission-mode default, lists enforced)" do
      pod_id = "pod-perm-#{System.unique_integer([:positive])}"
      {:ok, _pid} = spawn_via_supervisor(build_args(pod_id, "issue-1"))
      assert_receive {:launch_called, _args, env}, @ceil
      assert env["LCARS_PERMISSION_MODE"] == "default"
    end

    test "BL-6-22: a whitelisted skill RIDES the launch env; a ghost whitelist REFUSES the spawn",
         %{tmp_dir: tmp} do
      skills_root = Path.join(tmp, "skills")
      File.mkdir_p!(Path.join(skills_root, "card-revision"))

      File.write!(
        Path.join([skills_root, "card-revision", "SKILL.md"]),
        "---\nname: card-revision\n---\n"
      )

      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :spawner_skills_root, skills_root)

      # Keep the system skills root visible: the business fixture must win by catalogue precedence.

      profile = valid_profile()

      whitelisting = %{
        profile
        | spec: Map.put(profile.spec, "knowledge", %{"skills" => ["card-revision"]})
      }

      pod_id = "pod-skills-#{System.unique_integer([:positive])}"

      {:ok, _pid} =
        spawn_via_supervisor(%{build_args(pod_id, "issue-1") | cap_profile: whitelisting})

      assert_receive {:launch_called, _args, env}, @ceil

      assert env["LCARS_SKILLS_PATHS"] ==
               "card-revision:#{Path.join(skills_root, "card-revision")}"

      # Trap the linked pod’s projection failure so the named missing skill can be asserted.
      Process.flag(:trap_exit, true)
      ghost = %{profile | spec: Map.put(profile.spec, "knowledge", %{"skills" => ["ghost"]})}
      ghost_id = "pod-ghost-#{System.unique_integer([:positive])}"
      {:ok, pid2} = spawn_via_supervisor(%{build_args(ghost_id, "issue-2") | cap_profile: ghost})

      assert_receive {:EXIT, ^pid2, {:shutdown, {:project_failed, {:skills_missing, ["ghost"]}}}},
                     @ceil

      refute_received {:launch_called, _, _}
    end

    test "cap-profile spec.invocation.permission_mode overrides the default" do
      pod_id = "pod-perm-ovr-#{System.unique_integer([:positive])}"
      cp = valid_profile()
      inv = Map.put(cp.spec["invocation"] || %{}, "permission_mode", "bypassPermissions")
      cp = %{cp | spec: Map.put(cp.spec, "invocation", inv)}

      args = %{
        cap_profile: cp,
        issue_id: "issue-1",
        pod_id: pod_id,
        opts: [repo_id: @test_repo_id]
      }

      {:ok, _pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _args, env}, @ceil
      assert env["LCARS_PERMISSION_MODE"] == "bypassPermissions"
    end
  end

  describe "LAUNCH-Q — containment branch (host_launch vs bwrap) on the launch path" do
    defp host_profile, do: put_in(valid_profile().metadata["containment"], "none")

    test "containment: none → host_launch.sh launcher + HOME = the human's real home (native auth)",
         %{
           tmp_dir: tmp_dir
         } do
      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-host-#{System.unique_integer([:positive])}"

      {:ok, pid} =
        spawn_via_supervisor(%{
          cap_profile: host_profile(),
          issue_id: "t1",
          pod_id: pod_id,
          opts: [repo_id: @test_repo_id]
        })

      assert_receive {:launch_called, args, env}, @ceil
      assert String.ends_with?(args.launcher_path, "host_launch.sh")

      # The configured claudeDir is <tmp>/.claude; host HOME is its parent.
      assert env["HOME"] == tmp_dir
      Process.exit(pid, :kill)
    end

    test "containment: bwrap (default) → bwrap_launch.sh launcher + HOME = pod_dir (unchanged)" do
      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-bwrap-#{System.unique_integer([:positive])}"

      {:ok, pid} = spawn_via_supervisor(build_args(pod_id, "t1"))

      assert_receive {:launch_called, args, env}, @ceil
      assert String.ends_with?(args.launcher_path, "bwrap_launch.sh")
      assert env["HOME"] == args.pod_dir
      Process.exit(pid, :kill)
    end

    test "ABSENT containment key → rejected at the G24-1 gate (allocate), NEVER launched on host" do
      Process.flag(:trap_exit, true)
      StubBackend.set_reply(interactive_reply())
      profile = update_in(valid_profile().metadata, &Map.delete(&1, "containment"))
      pod_id = "pod-nocont-#{System.unique_integer([:positive])}"

      {:ok, pid} =
        spawn_via_supervisor(%{
          cap_profile: profile,
          issue_id: "t1",
          pod_id: pod_id,
          opts: [repo_id: @test_repo_id]
        })

      assert_receive {:EXIT, ^pid,
                      {:shutdown, {:allocate_failed, {:cap_profile_invalid, violations}}}},
                     @ceil

      assert :g24_1 in violations
      refute_received {:launch_called, _, _}
    end
  end

  describe "result deadline — Z1 (RESPONSE timeout, not a life budget)" do
    # Use a one-second response timeout to exercise deadline behavior within the test budget.
    defp short_timeout(profile), do: put_in(profile.spec["timeouts"], %{"response_sec" => 1})

    test "timeout WITH active task → :failed (result_timeout)" do
      Process.flag(:trap_exit, true)
      StubBackend.set_reply(interactive_reply())

      pod_id = "pod-timeout-active-#{System.unique_integer([:positive])}"
      {:ok, _t} = Fleet.TaskQueue.enqueue(pod_id, %{brief: "fais X", role: "engineer"})
      on_exit(fn -> Fleet.TaskQueue.clear_for_pod(pod_id) end)

      args = %{
        cap_profile: short_timeout(valid_profile()),
        issue_id: "t1",
        pod_id: pod_id,
        opts: [repo_id: @test_repo_id]
      }

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _, _}, @ceil

      assert_receive {:EXIT, ^pid, {:shutdown, {:result_timeout, _}}}, @ceil
    end

    test "result_timeout CHECKPOINTS the seed too — the agent that went silent keeps its memory" do
      Process.flag(:trap_exit, true)
      StubBackend.set_reply(interactive_reply())
      root = Fleet.TestEnv.tmp_path("seedroot-to")
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :spawner_seed_store_root, root)
      on_exit(fn -> File.rm_rf(root) end)

      pod_id = "pod-timeout-seed-#{System.unique_integer([:positive])}"
      {:ok, _t} = Fleet.TaskQueue.enqueue(pod_id, %{brief: "fais X", role: "engineer"})
      on_exit(fn -> Fleet.TaskQueue.clear_for_pod(pod_id) end)

      args = %{
        cap_profile: short_timeout(valid_profile()),
        issue_id: "issue-1",
        pod_id: pod_id,
        opts: [repo_id: @test_repo_id, project_slug: "poc-8"]
      }

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _, _}, @ceil

      info = GenServer.call(pid, :info, @ceil)
      jsonl_dir = Path.join([info.pod_dir, ".claude", "projects", "-x-poc8-engineer"])
      File.mkdir_p!(jsonl_dir)

      File.write!(
        Path.join(jsonl_dir, "live.jsonl"),
        ~s({"type":"user","message":"r1"}\n{"type":"assistant","message":"ok"}\n)
      )

      assert_receive {:EXIT, ^pid, {:shutdown, {:result_timeout, _}}}, @ceil

      seed = Path.join([root, "poc-8", "pods", "engineer-1.jsonl"])
      assert File.exists?(seed), "a pod that went SILENT must keep its seed"
      assert File.read!(seed) =~ "r1"
    end

    test "timeout WITHOUT active task (idle) → pod survives (Z1: no idle-kill)" do
      StubBackend.set_reply(interactive_reply())

      pod_id = "pod-timeout-idle-#{System.unique_integer([:positive])}"

      args = %{
        cap_profile: short_timeout(valid_profile()),
        issue_id: "t1",
        pod_id: pod_id,
        opts: [repo_id: @test_repo_id]
      }

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _, _}, @ceil
      # In :monitoring, its deadline (response_sec, 1 s) is armed.
      assert GenServer.call(pid, :info, @ceil).phase == :monitoring

      # The deadline fired, but idle → no kill.
      assert Await.until(fn -> deadline_over?(pid) end, @ceil), "the deadline never fired"
      assert Process.alive?(pid), "idle pod killed by :result_deadline (Z1 regression)"
      assert GenServer.call(pid, :info, @ceil).phase == :monitoring

      Process.exit(pid, :kill)
    end

    test "F-C037 :idle → lapse (:keep_state_and_data, NO re-arm) — pod between two tasks" do
      data = %{pod_id: "p-idle", cap_profile: valid_profile()}
      assert :keep_state_and_data = Pod.result_deadline_fire(:idle, data)
    end

    test "F-C037 :unknown (broker unreachable) → RE-ARMS the deadline, never a lapse (else orphaned hung pod)" do
      # An unavailable broker must re-arm: treating it as idle would stop watching a hung pod.
      data = %{pod_id: "p-unknown", cap_profile: valid_profile()}

      assert {:keep_state_and_data, actions} =
               Pod.result_deadline_fire(:unknown, data)

      assert Enum.any?(actions, fn
               {:state_timeout, ms, :result_deadline} when is_integer(ms) -> true
               _ -> false
             end),
             "the deadline must be RE-ARMED (state_timeout), not consumed"
    end

    test "forever pod — deadline NEVER armed (survives even with an active task + short timeout)" do
      StubBackend.set_reply(interactive_reply())

      pod_id = "pod-forever-noarm-#{System.unique_integer([:positive])}"
      {:ok, _t} = Fleet.TaskQueue.enqueue(pod_id, %{brief: "veille", role: "gatekeeper"})
      on_exit(fn -> Fleet.TaskQueue.clear_for_pod(pod_id) end)

      profile = valid_profile()

      profile =
        put_in(profile.spec["invocation"], %{
          "lifetime_scope" => "forever",
          "slot_scope" => "project",
          "remote_control" => true
        })

      args = %{
        cap_profile: short_timeout(profile),
        issue_id: "t1",
        pod_id: pod_id,
        opts: [repo_id: @test_repo_id]
      }

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _, _}, @ceil
      # In :monitoring: past its entry, where a deadline is armed.
      assert GenServer.call(pid, :info, @ceil).phase == :monitoring

      refute StatemProbe.pending?(pid, @result_deadline),
             "forever pod armed a :result_deadline (must NEVER arm)"

      assert Process.alive?(pid), "forever pod killed by :result_deadline (must NEVER arm)"

      Process.exit(pid, :kill)
    end

    test "liveness MOVES → deadline re-armed → pod survives despite active task + short timeout (F-RESULT-DEADLINE-LOOP)" do
      StubBackend.set_reply(interactive_reply())

      pod_id = "pod-liveness-alive-#{System.unique_integer([:positive])}"

      # An active task would time out; a monotonically advancing probe every 100 ms keeps it alive.
      {:ok, _t} =
        Fleet.TaskQueue.enqueue(pod_id, %{brief: "vrai livrable long", role: "engineer"})

      on_exit(fn -> Fleet.TaskQueue.clear_for_pod(pod_id) end)

      probe = fn _state -> {System.monotonic_time(:microsecond), nil} end

      args = %{
        cap_profile: short_timeout(valid_profile()),
        issue_id: "t1",
        pod_id: pod_id,
        opts: [liveness_tick_ms: 100, liveness_probe_fun: probe, repo_id: @test_repo_id]
      }

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _, _}, @ceil
      ticks = StatemProbe.forward_events(pid, &liveness_tick?/1)

      # 15 ticks of 100 ms: 1.4 s at least of the pod's own time past its 1 s deadline, which
      # fires before the last of them unless the movement re-arms it.
      for _ <- 1..15 do
        assert_receive {^ticks, _}, @ceil
      end

      assert Process.alive?(pid),
             "MOVING engineer killed by the deadline (F-RESULT-DEADLINE-LOOP not fixed)"

      assert GenServer.call(pid, :info, @ceil).phase == :monitoring

      Process.exit(pid, :kill)
    end

    test "FLAT liveness (silence) WITH active task → deadline fire → result_timeout (real stuck)" do
      Process.flag(:trap_exit, true)
      StubBackend.set_reply(interactive_reply())

      pod_id = "pod-liveness-stuck-#{System.unique_integer([:positive])}"

      # A flat probe stops re-arming after the first baseline observation; allow that extra tick.
      {:ok, _t} = Fleet.TaskQueue.enqueue(pod_id, %{brief: "fais X", role: "engineer"})
      on_exit(fn -> Fleet.TaskQueue.clear_for_pod(pod_id) end)

      probe = fn _state -> {42, 42} end

      args = %{
        cap_profile: short_timeout(valid_profile()),
        issue_id: "t1",
        pod_id: pod_id,
        opts: [liveness_tick_ms: 100, liveness_probe_fun: probe, repo_id: @test_repo_id]
      }

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _, _}, @ceil

      assert_receive {:EXIT, ^pid, {:shutdown, {:result_timeout, _}}}, @ceil
    end

    # Une sonde injectée compterait déjà comme un mouvement : ces deux-là passent par la vraie lecture
    # de la session, et se répondent — seule la notification de fin les sépare.
    defp write_real_session(pid, records) do
      info = GenServer.call(pid, :info, @ceil)

      file =
        Path.join([info.pod_dir, ".claude", "projects", "-home-p", info.session_id <> ".jsonl"])

      File.mkdir_p!(Path.dirname(file))
      File.write!(file, Enum.map_join(records, "", &(JSON.encode!(&1) <> "\n")))
    end

    defp spawn_active_on_real_session(pod_id) do
      Process.flag(:trap_exit, true)
      StubBackend.set_reply(interactive_reply())

      {:ok, _t} = Fleet.TaskQueue.enqueue(pod_id, %{brief: "juge cette PR", role: "engineer"})
      on_exit(fn -> Fleet.TaskQueue.clear_for_pod(pod_id) end)

      args = %{
        cap_profile: short_timeout(valid_profile()),
        issue_id: "t1",
        pod_id: pod_id,
        opts: [liveness_tick_ms: 100, repo_id: @test_repo_id]
      }

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _, _}, @ceil
      pid
    end

    defp background_bash_records do
      started = DateTime.utc_now() |> DateTime.add(-600, :second) |> DateTime.to_iso8601()

      [
        %{
          "type" => "assistant",
          "timestamp" => started,
          "message" => %{
            "content" => [
              %{
                "type" => "tool_use",
                "id" => "toolu_mutations",
                "name" => "Bash",
                "input" => %{"command" => "./mutate.sh", "run_in_background" => true}
              }
            ]
          }
        },
        %{
          "type" => "user",
          "timestamp" => started,
          "toolUseResult" => %{"stdout" => "", "backgroundTaskId" => "booidh9pw"},
          "message" => %{
            "content" => [
              %{
                "type" => "tool_result",
                "tool_use_id" => "toolu_mutations",
                "content" =>
                  "Command running in background with ID: booidh9pw. Output is being written to: /t/o."
              }
            ]
          }
        }
      ]
    end

    test "a session ending on a background task within its bound: the deadline kills nobody" do
      pod_id = "pod-liveness-bg-wait-#{System.unique_integer([:positive])}"
      pid = spawn_active_on_real_session(pod_id)
      write_real_session(pid, background_bash_records())
      ticks = StatemProbe.forward_events(pid, &liveness_tick?/1)

      # 25 ticks of 100 ms once the session is written: 2.4 s at least of the pod's own time, past
      # its 1 s deadline, which fires before the last of them unless each tick re-arms it.
      for _ <- 1..25 do
        assert_receive {^ticks, _}, @ceil
      end

      refute_received {:EXIT, ^pid, _}
      assert GenServer.call(pid, :info, @ceil).phase == :monitoring

      Process.exit(pid, :kill)
    end

    test "the same session once the task has ended: silence again → result_timeout" do
      pod_id = "pod-liveness-bg-done-#{System.unique_integer([:positive])}"
      pid = spawn_active_on_real_session(pod_id)

      notification = %{
        "type" => "queue-operation",
        "operation" => "enqueue",
        "content" =>
          "<task-notification>\n<task-id>booidh9pw</task-id>\n<status>completed</status>\n</task-notification>"
      }

      write_real_session(pid, background_bash_records() ++ [notification])

      assert_receive {:EXIT, ^pid, {:shutdown, {:result_timeout, _}}}, @ceil
    end
  end

  describe "Z2 — G24 cap-profile gate at spawn (CAP-D1 / F-CONT-RISK)" do
    test "G24-invalid profile (server-tools not denied) → :failed, NEVER launched" do
      Process.flag(:trap_exit, true)
      StubBackend.set_reply(interactive_reply())

      profile =
        put_in(valid_profile().spec["scope"], %{"disallowedTools" => [], "git_ops_denied" => []})

      pod_id = "pod-g24-invalid-#{System.unique_integer([:positive])}"

      {:ok, pid} =
        spawn_via_supervisor(%{
          cap_profile: profile,
          issue_id: "t1",
          pod_id: pod_id,
          opts: [repo_id: @test_repo_id]
        })

      assert_receive {:EXIT, ^pid,
                      {:shutdown, {:allocate_failed, {:cap_profile_invalid, violations}}}},
                     @ceil

      assert :g24_9_strict in violations, "the gate must raise g24_9 (F-CONT-RISK)"
      refute_received {:launch_called, _, _}
    end

    test "DR-021: injecting mount (newline) → pod fails CLEANLY (raise caught), NEVER launched" do
      Process.flag(:trap_exit, true)
      StubBackend.set_reply(interactive_reply())

      # The newline would inject another LCARS_POD_MOUNTS entry. Assert a typed launch-env failure.
      profile =
        put_in(valid_profile().metadata["mounts"], [%{"mode" => "ro", "path" => "/x\nrw:/etc"}])

      pod_id = "pod-mount-inject-#{System.unique_integer([:positive])}"

      {:ok, pid} =
        spawn_via_supervisor(%{
          cap_profile: profile,
          issue_id: "t1",
          pod_id: pod_id,
          opts: [repo_id: @test_repo_id]
        })

      assert_receive {:EXIT, ^pid, {:shutdown, {:launch_env_unresolved, _msg}}}, @ceil
      refute_received {:launch_called, _, _}
    end
  end

  describe "Z2 — credentials gate at spawn (login-validity only, scope/plan nuked 2026-07-20)" do
    # The login a sandboxed pod is gated on: the one dedicated to the pods, next to `.claude`.
    defp write_creds(dir, oauth) do
      pods_login = Path.join(dir, ".claude-pods")
      File.mkdir_p!(pods_login)

      File.write!(
        Path.join(pods_login, ".credentials.json"),
        Jason.encode!(%{"claudeAiOauth" => oauth})
      )

      Application.put_env(:lcars_fleet, :spawner_claude_dir, Path.join(dir, ".claude"))
    end

    test "free plan + minimal scopes still LAUNCHES (login is enough — vendor enforces scope/plan)",
         %{tmp_dir: tmp_dir} do
      # Login validation belongs here; subscription and scope enforcement belongs to the vendor.
      Process.flag(:trap_exit, true)
      StubBackend.set_reply(interactive_reply())

      write_creds(Path.join(tmp_dir, "creds-free"), %{
        "accessToken" => "sk-ant-x",
        "scopes" => ["user:inference"],
        "subscriptionType" => "free"
      })

      pod_id = "pod-free-#{System.unique_integer([:positive])}"
      {:ok, _pid} = spawn_via_supervisor(build_args(pod_id, "t1"))

      assert_receive {:launch_called, _, _}, @ceil
    end

    test "no valid login (empty accessToken) → :failed, never launched", %{tmp_dir: tmp_dir} do
      Process.flag(:trap_exit, true)
      StubBackend.set_reply(interactive_reply())

      write_creds(Path.join(tmp_dir, "creds-nologin"), %{"accessToken" => ""})

      pod_id = "pod-nologin-#{System.unique_integer([:positive])}"
      {:ok, pid} = spawn_via_supervisor(build_args(pod_id, "t1"))

      assert_receive {:EXIT, ^pid, {:shutdown, {:credentials_invalid, {:not_logged_in, _}}}},
                     @ceil

      refute_received {:launch_called, _, _}
    end
  end

  describe "launch backend errors" do
    test "backend :error → phase :failed with a reason" do
      Process.flag(:trap_exit, true)
      StubBackend.set_reply({:error, :bwrap_failed})

      pod_id = "pod-launch-fail-#{System.unique_integer([:positive])}"
      {:ok, pid} = spawn_via_supervisor(build_args(pod_id, "issue-1"))

      assert_receive {:EXIT, ^pid, {:shutdown, {:launch_failed, :bwrap_failed}}}, @ceil
    end
  end

  describe "process exit before result" do
    test "exit_status without result → pod.failed + {:shutdown, exited_before_result} stop" do
      Process.flag(:trap_exit, true)
      # Live fake port (sleep); we simulate the process exit before any submit_result.
      fake_port = Port.open({:spawn, "/bin/sleep 60"}, [:binary, :exit_status])
      StubBackend.set_reply(interactive_reply(port: fake_port))

      pod_id = "pod-exit-noliv-#{System.unique_integer([:positive])}"
      {:ok, pid} = spawn_via_supervisor(build_args(pod_id, "t-exit"))
      assert_receive {:launch_called, _, _}, @ceil

      send(pid, {fake_port, {:exit_status, 137}})

      assert_receive {:EXIT, ^pid, {:shutdown, {:exited_before_result, 137}}}, @ceil
    end

    test "exit_status without result CHECKPOINTS the seed — a suffered death keeps its memory" do
      Process.flag(:trap_exit, true)
      root = Fleet.TestEnv.tmp_path("seedroot")
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :spawner_seed_store_root, root)
      on_exit(fn -> File.rm_rf(root) end)

      fake_port = Port.open({:spawn, "/bin/sleep 60"}, [:binary, :exit_status])
      StubBackend.set_reply(interactive_reply(port: fake_port))

      pod_id = "pod-exit-seed-#{System.unique_integer([:positive])}"
      args = build_args(pod_id, "issue-1")
      args = %{args | opts: Keyword.put(args.opts, :project_slug, "poc-8")}
      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _, _}, @ceil

      # Provide a transcript so checkpointing has actual content to preserve.
      info = GenServer.call(pid, :info, @ceil)
      jsonl_dir = Path.join([info.pod_dir, ".claude", "projects", "-x-poc8-engineer"])
      File.mkdir_p!(jsonl_dir)

      File.write!(
        Path.join(jsonl_dir, "live.jsonl"),
        ~s({"type":"user","message":"r1"}\n{"type":"assistant","message":"ok"}\n)
      )

      send(pid, {fake_port, {:exit_status, 137}})
      assert_receive {:EXIT, ^pid, {:shutdown, {:exited_before_result, 137}}}, @ceil

      # Instance slot scope keys this seed per ticket (<role>-<n>), not just per role.
      seed = Path.join([root, "poc-8", "pods", "engineer-1.jsonl"])

      assert File.exists?(seed),
             "a pod that DIED unexpectedly must keep its seed — that is the death you resume from"

      assert File.read!(seed) =~ "r1"
    end

    test "exit_status without result ENGRAVES the state.json tombstone phase=failed (PodWarden GC-able)" do
      Process.flag(:trap_exit, true)
      fake_port = Port.open({:spawn, "/bin/sleep 60"}, [:binary, :exit_status])
      StubBackend.set_reply(interactive_reply(port: fake_port))

      pod_id = "pod-exit-tomb-#{System.unique_integer([:positive])}"
      {:ok, pid} = spawn_via_supervisor(build_args(pod_id, "t-exit"))
      assert_receive {:launch_called, _, _}, @ceil
      send(pid, {fake_port, {:exit_status, 137}})
      assert_receive {:EXIT, ^pid, {:shutdown, {:exited_before_result, 137}}}, @ceil

      # The write is SYNCHRONOUS before the stop → the post-EXIT disk assertion is deterministic.
      content = File.read!(state_fs_path(pod_id)) |> Jason.decode!()

      assert content["phase"] == "failed",
             "exit-before-result must engrave the :failed tombstone — otherwise state.json stays " <>
               ":monitoring → pod_dir (git clone) invisible to the PodWarden GC (monotonic leak)"
    end
  end

  describe "pipe lifecycle (long-lived engineer)" do
    defp pipe_profile do
      profile = valid_profile()

      put_in(profile.spec["invocation"], %{
        "lifetime_scope" => "pipe",
        "slot_scope" => "instance"
      })
    end

    # git_native requires an asynchronous workspace push and therefore a publishing guard.
    # The base pipe fixture defaults to payload and has no push to protect.
    defp git_native_pipe_profile do
      profile = pipe_profile()
      put_in(profile.spec["deliverable_mode"], "git_native")
    end

    test "F-28: reprovision repins the pod's PROJECT MAP — the payload reports the re-brief base, never the spawn base",
         %{tmp_dir: tmp_dir} do
      # Source repo with TWO commits on main: the spawn pins the OLD base, the re-brief
      # pins the NEW one (both in clone history → reset_in_place stays local).
      src = Path.join(tmp_dir, "f28-src")
      File.mkdir_p!(src)
      g = fn args -> {_, 0} = System.cmd("git", ["-C", src] ++ args, stderr_to_stdout: true) end
      {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", src], stderr_to_stdout: true)
      g.(["config", "user.email", "t@lcars.local"])
      g.(["config", "user.name", "test"])
      File.write!(Path.join(src, "f.txt"), "v1")
      g.(["add", "."])
      g.(["commit", "-q", "-m", "old base"])
      {old_out, 0} = System.cmd("git", ["-C", src, "rev-parse", "HEAD"])
      old_sha = String.trim(old_out)
      File.write!(Path.join(src, "f.txt"), "v2")
      g.(["add", "."])
      g.(["commit", "-q", "-m", "fresh base"])
      {new_out, 0} = System.cmd("git", ["-C", src, "rev-parse", "HEAD"])
      new_sha = String.trim(new_out)

      project = fn sha ->
        %{
          "repo" => "fleet/f28-demo",
          "repo_path" => src,
          "base_branch" => "main",
          "base_sha" => sha,
          "gate_base_sha" => sha
        }
      end

      StubBackend.set_reply(interactive_reply(session_id: "s-pipe-f28"))
      pod_id = "pod-pipe-#{System.unique_integer([:positive])}"

      Bus.subscribe()

      {:ok, pid} =
        spawn_via_supervisor(%{
          cap_profile: pipe_profile(),
          issue_id: "issue-1",
          pod_id: pod_id,
          opts: [repo_id: @test_repo_id, project: project.(old_sha)]
        })

      assert_receive {:launch_called, _, _}, @ceil
      assert %{phase: :monitoring} = GenServer.call(pid, :info, @ceil)

      assert :ok = Fleet.Spawner.reprovision_pipe_workspace(pod_id, project.(new_sha))

      submit_result_event(pod_id, %{"answer" => "ok"})

      assert_receive %Fleet.Event{type: :"pod.completed", payload: payload}, @ceil

      assert payload["base_sha"] == new_sha
      assert payload["gate_base_sha"] == new_sha
    end

    # A workspace the reset could not make anew (it may be emptied already) is not retried in
    # place: the pod stops, and the next dispatch makes a fresh one.
    test "a workspace LOST at reprovision stops the pod instead of jamming the role", %{
      tmp_dir: tmp_dir
    } do
      src = Path.join(tmp_dir, "refused-src")
      {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", src], stderr_to_stdout: true)

      {_, 0} =
        System.cmd(
          "git",
          ["-C", src, "-c", "user.email=t@lcars.local", "-c", "user.name=t", "commit", "-q"] ++
            ["--allow-empty", "-m", "base"]
        )

      {sha_out, 0} = System.cmd("git", ["-C", src, "rev-parse", "HEAD"])
      sha = String.trim(sha_out)

      project = %{
        "repo" => "fleet/refused-demo",
        "repo_path" => src,
        "base_branch" => "main",
        "base_sha" => sha,
        "gate_base_sha" => sha
      }

      StubBackend.set_reply(interactive_reply(session_id: "s-pipe-refused"))
      pod_id = "pod-pipe-#{System.unique_integer([:positive])}"

      {:ok, pid} =
        spawn_via_supervisor(%{
          cap_profile: pipe_profile(),
          issue_id: "issue-1",
          pod_id: pod_id,
          opts: [repo_id: @test_repo_id, project: project]
        })

      assert_receive {:launch_called, _, _}, @ceil
      # The real gesture, except its swap, which fails half way (this module is synchronous: the
      # configuration change is restored on exit).
      real = Application.fetch_env!(:lcars_fleet, :pod_repo_provision_path)
      stand_in = Path.join(tmp_dir, "swap-fails.sh")

      File.write!(stand_in, """
      #!/bin/sh
      if [ "$3" = swap ]; then echo 'swap failed half way' >&2; exit 1; fi
      exec "#{real}" "$@"
      """)

      File.chmod!(stand_in, 0o755)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pod_repo_provision_path, stand_in)
      ref = Process.monitor(pid)

      assert {:error, {:workspace_lost, _}} =
               Fleet.Spawner.reprovision_pipe_workspace(pod_id, project)

      assert_receive {:DOWN, ^ref, :process, ^pid, _}, @ceil
    end

    # Conflict rework keeps the live producer and refreshes its base: a pod that broke its own
    # .git would fail every refresh; it stops the same way instead of failing at every tick.
    test "an UNUSABLE workspace at base refresh stops the pod too", %{tmp_dir: tmp_dir} do
      src = Path.join(tmp_dir, "refresh-src")
      {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", src], stderr_to_stdout: true)

      {_, 0} =
        System.cmd(
          "git",
          ["-C", src, "-c", "user.email=t@lcars.local", "-c", "user.name=t", "commit", "-q"] ++
            ["--allow-empty", "-m", "base"]
        )

      {sha_out, 0} = System.cmd("git", ["-C", src, "rev-parse", "HEAD"])
      sha = String.trim(sha_out)

      project = %{
        "repo" => "fleet/refresh-demo",
        "repo_path" => src,
        "base_branch" => "main",
        "base_sha" => sha,
        "gate_base_sha" => sha,
        "pr_base_branch" => "main"
      }

      StubBackend.set_reply(interactive_reply(session_id: "s-pipe-refresh"))
      pod_id = "pod-pipe-#{System.unique_integer([:positive])}"

      {:ok, pid} =
        spawn_via_supervisor(%{
          cap_profile: pipe_profile(),
          issue_id: "issue-1",
          pod_id: pod_id,
          opts: [repo_id: @test_repo_id, project: project]
        })

      assert_receive {:launch_called, _, _}, @ceil
      %{pod_dir: pod_dir} = GenServer.call(pid, :info, @ceil)
      ws = Fleet.Layout.pod_workspace_path(pod_dir)
      File.rm_rf!(Path.join(ws, ".git"))
      File.write!(Path.join(ws, ".git"), "gitdir: /nowhere\n")
      ref = Process.monitor(pid)

      assert {:error, {:workspace_unusable, _}} =
               Fleet.Spawner.refresh_work_base(pod_id, project)

      assert_receive {:DOWN, ^ref, :process, ^pid, _}, @ceil
    end

    # The base refresh downloads the whole forge: a large repository takes 25 to 44 s on the
    # fleet's machine. The call that wraps the gesture must not give up before the gesture's own
    # budget, or the producer's base is never refreshed and its project is skipped at every tick.
    test "the base-refresh call outlives the gesture's budget" do
      assert Pod.refresh_call_timeout_ms() > Pod.refresh_phase_ms()
      assert Pod.refresh_phase_ms() == 90_000
    end

    # The real path: Fleet.Spawner's call to the registered pod, the pod's gesture, its sandboxed
    # pass slowed past 30 s by a stand-in of the provision script.
    @tag timeout: 180_000
    test "a base refresh of 30 to 90 s is :ok through the pod's call", %{tmp_dir: tmp_dir} do
      {pod_id, pid, project} = spawn_refresh_pod(tmp_dir, "s-pipe-refresh-long")
      slow_refresh_pass(tmp_dir, 35)

      started = System.monotonic_time(:millisecond)
      assert :ok = Fleet.Spawner.refresh_work_base(pod_id, project)
      elapsed = System.monotonic_time(:millisecond) - started

      assert elapsed > 30_000, "the gesture did not run past 30 s (#{elapsed} ms)"
      assert Process.alive?(pid)
    end

    # The guard: the budget still bounds the gesture, with the gesture's own typed refusal.
    @tag timeout: 180_000
    test "a base refresh past its budget is refused, not hung", %{tmp_dir: tmp_dir} do
      {pod_id, pid, project} = spawn_refresh_pod(tmp_dir, "s-pipe-refresh-hung")
      slow_refresh_pass(tmp_dir, 600)

      started = System.monotonic_time(:millisecond)

      assert {:error, {:refresh_fetch_failed, {:timeout, _}}} =
               Fleet.Spawner.refresh_work_base(pod_id, project)

      elapsed = System.monotonic_time(:millisecond) - started
      assert elapsed < Pod.refresh_call_timeout_ms()
      assert Process.alive?(pid)
    end

    # A resumption on a REUSED pod (#315): the forge's PR branch moved past what the pod pushed (a
    # system merge of the base). Through the pod's call, the live workspace is made anew at the
    # forge's head, and the pod lives on with its context.
    test "a base refresh whose PR head the forge moved past reseeds the live workspace there", %{
      tmp_dir: tmp_dir
    } do
      git = fn args, dir ->
        {out, 0} =
          System.cmd(
            "git",
            ["-C", dir, "-c", "user.email=t@lcars.local", "-c", "user.name=t" | args],
            stderr_to_stdout: true
          )

        String.trim(out)
      end

      pr = "lcars/issue-1-engineer"
      src = Path.join(tmp_dir, "resume-src")
      {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", src], stderr_to_stdout: true)
      git.(["commit", "-q", "--allow-empty", "-m", "base"], src)
      git.(["checkout", "-q", "-b", pr], src)
      git.(["commit", "-q", "--allow-empty", "-m", "the producer's H1"], src)
      h1 = git.(["rev-parse", "HEAD"], src)
      git.(["checkout", "-q", "main"], src)

      project = %{
        "repo" => "fleet/resume-demo",
        "repo_path" => src,
        "base_branch" => pr,
        "base_sha" => h1,
        "gate_base_sha" => h1,
        "pr_base_branch" => "main"
      }

      StubBackend.set_reply(interactive_reply(session_id: "s-pipe-resume"))
      pod_id = "pod-pipe-#{System.unique_integer([:positive])}"

      {:ok, pid} =
        spawn_via_supervisor(%{
          cap_profile: pipe_profile(),
          issue_id: "issue-1",
          pod_id: pod_id,
          opts: [repo_id: @test_repo_id, project: project]
        })

      assert_receive {:launch_called, _, _}, @ceil
      %{pod_dir: pod_dir} = GenServer.call(pid, :info, @ceil)
      ws = Fleet.Layout.pod_workspace_path(pod_dir)
      assert git.(["rev-parse", "HEAD"], ws) == h1

      git.(["commit", "-q", "--allow-empty", "-m", "the base moved"], src)
      git.(["checkout", "-q", pr], src)
      git.(["merge", "-q", "--no-ff", "-m", "system merge", "main"], src)
      h2 = git.(["rev-parse", "HEAD"], src)
      git.(["checkout", "-q", "main"], src)

      assert :ok = Fleet.Spawner.refresh_work_base(pod_id, %{project | "base_sha" => h2})
      assert git.(["rev-parse", "HEAD"], ws) == h2
      assert Process.alive?(pid)
    end

    # A live pipe pod whose project's forge is a local repository with one commit on main.
    defp spawn_refresh_pod(tmp_dir, session_id) do
      src = Path.join(tmp_dir, "refresh-src")
      {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", src], stderr_to_stdout: true)

      {_, 0} =
        System.cmd(
          "git",
          ["-C", src, "-c", "user.email=t@lcars.local", "-c", "user.name=t", "commit", "-q"] ++
            ["--allow-empty", "-m", "base"]
        )

      {sha_out, 0} = System.cmd("git", ["-C", src, "rev-parse", "HEAD"])
      sha = String.trim(sha_out)

      project = %{
        "repo" => "fleet/refresh-demo",
        "repo_path" => src,
        "base_branch" => "main",
        "base_sha" => sha,
        "gate_base_sha" => sha,
        "pr_base_branch" => "main"
      }

      StubBackend.set_reply(interactive_reply(session_id: session_id))
      pod_id = "pod-pipe-#{System.unique_integer([:positive])}"

      {:ok, pid} =
        spawn_via_supervisor(%{
          cap_profile: pipe_profile(),
          issue_id: "issue-1",
          pod_id: pod_id,
          opts: [repo_id: @test_repo_id, project: project]
        })

      assert_receive {:launch_called, _, _}, @ceil
      {pod_id, pid, project}
    end

    # The real provision script, its refresh-base pass delayed by `seconds` (this module is
    # synchronous: the configuration change is restored on exit).
    defp slow_refresh_pass(tmp_dir, seconds) do
      real = Application.fetch_env!(:lcars_fleet, :pod_repo_provision_path)
      stand_in = Path.join(tmp_dir, "refresh-slow.sh")

      File.write!(stand_in, """
      #!/bin/sh
      if [ "$3" = refresh-base ]; then sleep #{seconds}; fi
      exec "#{real}" "$@"
      """)

      File.chmod!(stand_in, 0o755)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pod_repo_provision_path, stand_in)
    end

    test "cycle 1 submit_result → pod.completed broadcast, pod stays in :monitoring" do
      StubBackend.set_reply(interactive_reply(session_id: "s-pipe"))

      pod_id = "pod-pipe-#{System.unique_integer([:positive])}"

      args = %{
        cap_profile: pipe_profile(),
        issue_id: "issue-1",
        pod_id: pod_id,
        opts: [repo_id: @test_repo_id]
      }

      Bus.subscribe()

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _, _}, @ceil
      assert %{phase: :monitoring} = GenServer.call(pid, :info, @ceil)

      submit_result_event(pod_id, %{"cycle" => 1, "answer" => "ok"})

      assert_receive %Fleet.Event{
                       source: :spawner,
                       type: :"pod.completed",
                       payload: payload
                     },
                     @ceil

      assert payload["pod_id"] == pod_id
      assert payload["result"]["cycle"] == 1

      info = GenServer.call(pid, :info, @ceil)
      assert info.phase == :monitoring
      assert Process.alive?(pid)

      Process.exit(pid, :kill)
    end

    test "cycle 2 submit_result after cycle 1 → second pod.completed, pod still alive" do
      StubBackend.set_reply(interactive_reply(session_id: "s-pipe2"))

      pod_id = "pod-pipe-2cy-#{System.unique_integer([:positive])}"

      args = %{
        cap_profile: pipe_profile(),
        issue_id: "issue-1",
        pod_id: pod_id,
        opts: [repo_id: @test_repo_id]
      }

      Bus.subscribe()

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _, _}, @ceil
      assert %{phase: :monitoring} = GenServer.call(pid, :info, @ceil)

      submit_result_event(pod_id, %{"cycle" => 1})

      assert_receive %Fleet.Event{
                       source: :spawner,
                       type: :"pod.completed",
                       payload: %{"result" => %{"cycle" => 1}}
                     },
                     @ceil

      assert GenServer.call(pid, :info, @ceil).phase == :monitoring

      submit_result_event(pod_id, %{"cycle" => 2})

      assert_receive %Fleet.Event{
                       source: :spawner,
                       type: :"pod.completed",
                       payload: %{"result" => %{"cycle" => 2}}
                     },
                     @ceil

      assert Process.alive?(pid)
      info = GenServer.call(pid, :info, @ceil)
      assert info.phase == :monitoring
      assert info.last_result == %{"cycle" => 2}

      Process.exit(pid, :kill)
    end

    test "a pipe pod stays :monitoring after a submit, then a brutal Process.exit(:kill) terminates it" do
      # This direct Pod test exercises brutal termination. Clean kill_pod release is covered
      # in spawner_test.exs.
      Process.flag(:trap_exit, true)
      StubBackend.set_reply(interactive_reply(session_id: "s-pipe-kill"))

      pod_id = "pod-pipe-kill-#{System.unique_integer([:positive])}"

      args = %{
        cap_profile: pipe_profile(),
        issue_id: "issue-1",
        pod_id: pod_id,
        opts: [repo_id: @test_repo_id]
      }

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _, _}, @ceil
      assert %{phase: :monitoring} = GenServer.call(pid, :info, @ceil)

      submit_result_event(pod_id, %{"cycle" => 1})
      assert GenServer.call(pid, :info, @ceil).phase == :monitoring

      Process.exit(pid, :kill)
      assert_receive {:EXIT, ^pid, :killed}, @ceil
    end

    test "BL-6-06: launch-proven emits pod.spawned ONCE (the ArchFeed's milestone)" do
      StubBackend.set_reply(interactive_reply(session_id: "s-spawned"))
      pod_id = "pod-spawned-#{System.unique_integer([:positive])}"

      Bus.subscribe()

      {:ok, pid} =
        spawn_via_supervisor(%{
          cap_profile: pipe_profile(),
          issue_id: "issue-9",
          pod_id: pod_id,
          opts: [repo_id: @test_repo_id]
        })

      assert_receive {:launch_called, _, _}, @ceil

      assert_receive %Fleet.Event{
                       type: :"pod.spawned",
                       payload: %{"pod_id" => ^pod_id, "issue_id" => "issue-9", "issue" => 9}
                     },
                     @ceil

      submit_result_event(pod_id, %{"cycle" => 1})
      assert_receive %Fleet.Event{type: :"pod.completed"}, @ceil

      # Barrier: the pod answers once back in :monitoring, and a second pod.spawned would come
      # from that re-entry, before the answer.
      _ = GenServer.call(pid, :info, @ceil)
      # Pin the shared-bus assertion to this pod; unrelated pods may spawn meanwhile.
      refute_received %Fleet.Event{type: :"pod.spawned", payload: %{"pod_id" => ^pod_id}}

      Process.exit(pid, :kill)
    end

    test "submit of a git_native pipe → :publishing condition armed (push to protect)" do
      StubBackend.set_reply(interactive_reply(session_id: "s-pub-git"))

      pod_id = "pod-pub-git-#{System.unique_integer([:positive])}"

      args = %{
        cap_profile: git_native_pipe_profile(),
        issue_id: "issue-1",
        pod_id: pod_id,
        opts: [repo_id: @test_repo_id]
      }

      Bus.subscribe()

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _, _}, @ceil
      assert %{phase: :monitoring} = GenServer.call(pid, :info, @ceil)

      submit_result_event(pod_id, %{"cycle" => 1})

      assert_receive %Fleet.Event{source: :spawner, type: :"pod.completed"}, @ceil

      # publish_deadline is at 120s (never fires here) and deliverable.published is not emitted
      # (StepRunCompleter off in test) → :publishing stays present after the return to :monitoring.
      info = GenServer.call(pid, :info, @ceil)
      assert info.phase == :monitoring
      assert :publishing in info.conditions

      Process.exit(pid, :kill)
    end

    # Drive the handler directly: it needs only pod_id and conditions to protect a live push.
    test "publish_deadline fires while a publish is IN FLIGHT → RE-ARM, :publishing kept (no reset)" do
      pod_id = "pod-inflight-#{System.unique_integer([:positive])}"
      data = %{conditions: MapSet.new([:publishing]), pod_id: pod_id}

      InFlight.mark(pod_id)
      on_exit(fn -> InFlight.clear(pod_id) end)

      result =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:keep_state_and_data, [{{:timeout, :publish_deadline}, ms, :fire}]} =
                   Pod.handle_event(
                     {:timeout, :publish_deadline},
                     :fire,
                     :monitoring,
                     data
                   )

          assert is_integer(ms) and ms > 0
        end)

      assert result =~ "IN FLIGHT"
    end

    test "publish_deadline fires with NO publish in flight → lift as before (:publishing removed)" do
      pod_id = "pod-nolongerpub-#{System.unique_integer([:positive])}"
      data = %{conditions: MapSet.new([:publishing]), pod_id: pod_id}

      refute InFlight.in_flight?(pod_id)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:keep_state, new_data, [{{:timeout, :publish_deadline}, :infinity, :fire}]} =
                 Pod.handle_event(
                   {:timeout, :publish_deadline},
                   :fire,
                   :monitoring,
                   data
                 )

        refute :publishing in new_data.conditions
      end)
    end

    # A named publication loss lifts the guard immediately; the timeout covers lost events.
    test "deliverable.publish_lost for THIS pod → :publishing lifted for the NAMED cause, deadline canceled" do
      pod_id = "pod-lost-#{System.unique_integer([:positive])}"
      data = %{conditions: MapSet.new([:publishing]), pod_id: pod_id}

      ev = %Fleet.Event{
        source: :workflow,
        type: :"deliverable.publish_lost",
        timestamp: DateTime.utc_now(),
        pod_id: pod_id,
        payload: %{"reason" => ":boom"}
      }

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:keep_state, new_data, [{{:timeout, :publish_deadline}, :infinity, :fire}]} =
                   Pod.handle_event(:info, ev, :monitoring, data)

          refute :publishing in new_data.conditions
        end)

      assert log =~ "named-cause lift"
      assert log =~ ":boom"
    end

    # The Bus routes other pods’ events elsewhere. This direct call deliberately injects a
    # misaddressed event and verifies that the unexpected message is logged without mutation.
    test "deliverable.publish_lost of ANOTHER pod (appel direct, hors bus) → aucun effet, mais NOMME" do
      data = %{conditions: MapSet.new([:publishing]), pod_id: "pod-a"}

      ev = %Fleet.Event{
        source: :workflow,
        type: :"deliverable.publish_lost",
        timestamp: DateTime.utc_now(),
        pod_id: "pod-b",
        payload: %{}
      }

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :keep_state_and_data =
                   Pod.handle_event(:info, ev, :monitoring, data)
        end)

      assert log =~ "deliverable.publish_lost"
      assert log =~ "no clause for it"
      assert log =~ "pod-a"
    end

    test "work_item.enqueued / .assigned on its own topic are EXPECTED — no state change, no warning" do
      # 61 such warnings on one bench day (2026-09-23): every dispatch emits them to the pod.
      data = %{conditions: MapSet.new(), pod_id: "pod-a"}

      for type <- [:"work_item.enqueued", :"work_item.assigned"] do
        ev = %Fleet.Event{
          source: :task_queue,
          type: type,
          timestamp: DateTime.utc_now(),
          pod_id: "pod-a",
          payload: %{}
        }

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert :keep_state_and_data = Pod.handle_event(:info, ev, :monitoring, data)
          end)

        refute log =~ "no clause for it"
      end
    end

    # Payload completion has no deliverable.published event to lift a publishing guard.
    test "submit of a payload pipe → NO :publishing condition (nothing to protect)" do
      StubBackend.set_reply(interactive_reply(session_id: "s-pub-payload"))

      pod_id = "pod-pub-payload-#{System.unique_integer([:positive])}"

      args = %{
        cap_profile: pipe_profile(),
        issue_id: "issue-1",
        pod_id: pod_id,
        opts: [repo_id: @test_repo_id]
      }

      Bus.subscribe()

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _, _}, @ceil
      assert %{phase: :monitoring} = GenServer.call(pid, :info, @ceil)

      submit_result_event(pod_id, %{"cycle" => 1})

      assert_receive %Fleet.Event{source: :spawner, type: :"pod.completed"}, @ceil

      info = GenServer.call(pid, :info, @ceil)
      assert info.phase == :monitoring
      refute :publishing in info.conditions

      Process.exit(pid, :kill)
    end
  end

  describe "recovery from state FS" do
    test "in-flight → :recreate (FRESH session, not --resume)" do
      pod_id = "pod-recover-os-#{System.unique_integer([:positive])}"
      Process.flag(:trap_exit, true)

      state_path = state_fs_path(pod_id)
      File.mkdir_p!(Path.dirname(state_path))

      File.write!(
        state_path,
        Jason.encode!(%{
          "v" => 1,
          "pod_id" => pod_id,
          "issue_id" => "issue-old",
          "session_id" => "session-old",
          "phase" => "launching"
        })
      )

      StubBackend.set_reply(interactive_reply(session_id: "ignored"))

      # This fixture has neither a resumable slot seed nor a valid previous session ID;
      # assert fresh launch without generalizing to every recovery epoch.
      {:ok, _pid} = spawn_via_supervisor(build_args(pod_id, "issue-1"))
      assert_receive {:launch_called, args, env}, @ceil
      refute args.session_id == "session-old"
      assert env["LCARS_POD_RESUME"] == "0"
    end
  end

  describe "terminate_pod_port/1 (bwrap chain teardown)" do
    test "SIGTERMs the port's process — the holder is NOT killed by Port.close alone" do
      # sleep ignores stdin EOF, reproducing a holder that survives Port.close alone.
      port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["60"]])
      {:os_pid, os_pid} = Port.info(port, :os_pid)
      assert os_alive?(os_pid)

      assert :ok = Backend.terminate_pod_port(port)
      await_os_death(os_pid)
      refute os_alive?(os_pid)
    end

    # The Port may close between checking it and teardown; that race must remain harmless.
    test "safe_port_close on an ALREADY closed port → :ok (no crash, do_release race)" do
      port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["60"]])
      true = Port.close(port)
      assert :ok = Backend.safe_port_close(port)
    end

    test "terminate_pod_port on an already closed port → :ok (idempotent teardown)" do
      port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["60"]])
      true = Port.close(port)
      assert :ok = Backend.terminate_pod_port(port)
    end
  end

  describe "terminate/2 — GUARANTEED backend teardown on every {:stop} (OTP net)" do
    # Use a real sleep Port to observe OS cleanup after the pod’s failure transition.
    test "transition_failed (result_timeout) → terminate/2 tears down the backend (os_pid SIGTERM)" do
      Process.flag(:trap_exit, true)

      fake_port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["60"]])
      {:os_pid, os_pid} = Port.info(fake_port, :os_pid)
      assert os_alive?(os_pid)

      StubBackend.set_reply(interactive_reply(port: fake_port))

      pod_id = "pod-term-tf-#{System.unique_integer([:positive])}"

      {:ok, _t} = Fleet.TaskQueue.enqueue(pod_id, %{brief: "fais X", role: "engineer"})
      on_exit(fn -> Fleet.TaskQueue.clear_for_pod(pod_id) end)

      args = %{
        cap_profile: short_timeout(valid_profile()),
        issue_id: "t1",
        pod_id: pod_id,
        opts: [repo_id: @test_repo_id]
      }

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _, _}, @ceil

      assert_receive {:EXIT, ^pid, {:shutdown, {:result_timeout, _}}}, @ceil

      await_os_death(os_pid)

      refute os_alive?(os_pid),
             "orphaned backend: terminate/2 did not tear down the port on transition_failed"
    end

    # Release tears down explicitly, then terminate/2 repeats it. The full success path
    # must tolerate both calls and leave the holder dead.
    test "double teardown (explicit do_release + terminate/2 net) idempotent — :normal EXIT, backend dead" do
      Process.flag(:trap_exit, true)

      fake_port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["60"]])
      {:os_pid, os_pid} = Port.info(fake_port, :os_pid)
      assert os_alive?(os_pid)

      StubBackend.set_reply(interactive_reply(port: fake_port, session_id: "s-idem"))

      pod_id = "pod-term-idem-#{System.unique_integer([:positive])}"
      {:ok, pid} = spawn_via_supervisor(build_args(pod_id, "t-idem"))
      assert_receive {:launch_called, _, _}, @ceil
      assert %{phase: :monitoring} = GenServer.call(pid, :info, @ceil)

      submit_result_event(pod_id, %{"answer" => "OK"})

      assert_receive {:EXIT, ^pid, :normal}, @ceil

      await_os_death(os_pid)

      refute os_alive?(os_pid),
             "backend not torn down on the success path (do_release + terminate/2)"
    end
  end

  describe "auth — single bind mode (token_arg removed)" do
    test "every spawn sets LCARS_AUTH_MODE=bind, never a cleartext token (LCARS_ANTHROPIC_AUTH_TOKEN)" do
      # A writable credentials bind permits native OAuth refresh without putting tokens in argv.
      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-auth-bind-#{System.unique_integer([:positive])}"

      {:ok, _pid} = spawn_via_supervisor(build_args(pod_id, "issue-1"))

      assert_receive {:launch_called, _args, env}, @ceil
      assert env["LCARS_AUTH_MODE"] == "bind"
      refute Map.has_key?(env, "LCARS_ANTHROPIC_AUTH_TOKEN")

      # Launchers own LCARS_POD_DIR; the spawner exports the in-pod root as LCARS_POD_HOME.
      refute Map.has_key?(env, "LCARS_POD_DIR")
      assert env["LCARS_POD_HOME"] == "/home/.pod"
    end
  end

  describe "per-human credential — anti cross-human (accepted sharing residue)" do
    test "the spawn's CLAUDE_DIR = the resolved per-human claudeDir, never a shared hardcoded global dir",
         %{tmp_dir: tmp_dir} do
      # Pods intentionally share their owning human’s writable credentials file for OAuth refresh.
      # That permits token reads and self-DoS within that identity; a global cross-human
      # credentials path would break isolation. This assertion pins the configured human’s directory.
      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-cred-perhuman-#{System.unique_integer([:positive])}"
      {:ok, _pid} = spawn_via_supervisor(build_args(pod_id, "issue-1"))

      assert_receive {:launch_called, _args, env}, @ceil
      assert env["CLAUDE_DIR"] == Path.join(tmp_dir, ".claude")
      assert env["LCARS_PODS_LOGIN_DIR"] == Path.join(tmp_dir, ".claude-pods")
    end
  end

  describe "R14 — mcp_server_spec mandatory for a real backend" do
    test "real backend + nil mcp_server_spec → spawn refused (fail-loud, no broken pod)" do
      # Selecting the real backend exercises mandatory MCP provisioning; missing config must
      # fail before any real launcher runs.
      Application.put_env(
        :lcars_fleet,
        :spawner_launch_backend,
        Fleet.Spawner.LaunchBackend.LauncherPortBackend
      )

      Application.delete_env(:lcars_fleet, :spawner_mcp_server_spec)

      on_exit(fn ->
        Application.put_env(:lcars_fleet, :spawner_launch_backend, StubBackend)
        Application.delete_env(:lcars_fleet, :spawner_mcp_server_spec)
      end)

      Process.flag(:trap_exit, true)
      pod_id = "pod-mcp-missing-#{System.unique_integer([:positive])}"
      {:ok, pid} = spawn_via_supervisor(build_args(pod_id, "issue-1"))

      assert_receive {:EXIT, ^pid,
                      {:shutdown, {:project_failed, {:mcp_server_spec_required, _backend}}}},
                     @ceil

      refute_received {:launch_called, _args, _env}
    end

    test "monde-propre: .mcp-fleet.json carries the IN-NAMESPACE path (/home/.pod), not the host pod_dir" do
      # MCP commands use the in-namespace path, while provisioning copies into the host pod_dir.
      # The provisioner supplies the per-pod socket separately.
      Application.put_env(:lcars_fleet, :spawner_mcp_server_spec, %{
        "command" => "bash",
        "args" => ["-c", "exec python3 {{BRIDGE}} 2>>{{BRIDGE_LOG}}"]
      })

      on_exit(fn -> Application.delete_env(:lcars_fleet, :spawner_mcp_server_spec) end)

      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-mcp-ns-#{System.unique_integer([:positive])}"
      {:ok, pid} = spawn_via_supervisor(build_args(pod_id, "issue-1"))
      assert_receive {:launch_called, _args, _env}, @ceil

      %{pod_dir: pod_dir} = GenServer.call(pid, :info, @ceil)
      config = Path.join(pod_dir, ".mcp-fleet.json") |> File.read!() |> Jason.decode!()
      [_, cmd] = get_in(config, ["mcpServers", "fleet", "args"])

      assert cmd =~ "/home/.pod/.lcars/fleet_mcp_bridge.py"
      assert cmd =~ "/home/.pod/.lcars/fleet_mcp_bridge.log"
      refute cmd =~ pod_dir

      # Substitutions occur inside bash -c. Quote paths even though this bwrap path has no spaces;
      # host paths can contain spaces or shell syntax.
      assert cmd =~ "'/home/.pod/.lcars/fleet_mcp_bridge.py'"
      assert cmd =~ "'/home/.pod/.lcars/fleet_mcp_bridge.log'"

      # The per-pod socket supplies MCP identity; no pod-ID token or HTTP credentials are needed.
      env = get_in(config, ["mcpServers", "fleet", "env"])
      assert env["LCARS_FLEET_MCP_SOCKET"] =~ pod_id
      refute Map.has_key?(env, "LCARS_POD_ID")
      refute Map.has_key?(env, "LCARS_POD_CAPABILITY")
      refute Map.has_key?(env, "LCARS_FLEET_MCP_URL")
    end
  end

  describe "mundo invocado — e2e integration (#1 creds-inject + cwd + doc-mount in one spawn)" do
    test "project pod: bind auth + cwd=workspace + code & doc cloned",
         %{tmp_dir: tmp_dir} do
      fake_claude = Path.join(tmp_dir, "fake-claude")
      File.mkdir_p!(fake_claude)

      File.write!(
        Path.join(fake_claude, ".credentials.json"),
        Jason.encode!(%{
          "claudeAiOauth" => %{
            # Split: the secret scan reads this file's text, and must not find the fake key whole.
            "accessToken" => "sk-ant-" <> "mundo-XYZ",
            "expiresAt" => 99_999_999_999_999,
            "refreshToken" => "rt",
            "scopes" => ["user:inference", "user:sessions:claude_code"],
            "subscriptionType" => "max"
          }
        })
      )

      Application.put_env(:lcars_fleet, :spawner_claude_dir, fake_claude)
      on_exit(fn -> Application.delete_env(:lcars_fleet, :spawner_claude_dir) end)

      src = source_repo_with_doc(Path.join(tmp_dir, "proj-src"))

      base = valid_profile()

      profile = %{
        base
        | spec:
            base.spec
            |> Map.put("project", %{"repo_path" => src, "base_branch" => "main"})
      }

      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-mundo-#{System.unique_integer([:positive])}"

      {:ok, _pid} =
        spawn_via_supervisor(%{
          cap_profile: profile,
          issue_id: "t-1",
          pod_id: pod_id,
          opts: [repo_id: @test_repo_id]
        })

      assert_receive {:launch_called, _args, env}, @ceil

      assert env["LCARS_AUTH_MODE"] == "bind"
      refute Map.has_key?(env, "LCARS_ANTHROPIC_AUTH_TOKEN")

      pod_dir = env["HOME"]

      # Without rc_name the workspace is seen at /home/.workspace (on the tmpfs /home, no mount
      # point inside the pod directory), bound from beside the pod directory.
      ws = Fleet.Layout.pod_workspace_path(pod_dir)
      assert env["LCARS_POD_CWD"] == "/home/.workspace"
      assert env["LCARS_POD_CWD_SRC"] == ws

      assert File.exists?(Path.join(ws, "src.txt"))
      refute File.exists?(Path.join(pod_dir, "workspace"))

      # No `<pod_dir>/work`: the project doc is an RO bind of the runtime's worktree, never a clone.
      refute File.exists?(Path.join([pod_dir, "work"]))

      assert File.exists?(Path.join(ws, "CLAUDE.md"))

      # Launchers inject Git identity via environment, not workspace git config; this stub
      # does not exercise that enforcement.
    end

    test "project injected by the BRIEF (opts[:project]) — no need for the static cap_profile",
         %{tmp_dir: tmp_dir} do
      src = source_repo_with_doc(Path.join(tmp_dir, "brief-src"))

      profile = valid_profile()

      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-brief-#{System.unique_integer([:positive])}"

      args = %{
        cap_profile: profile,
        issue_id: "t-1",
        pod_id: pod_id,
        opts: [
          project: %{"repo_path" => src, "base_branch" => "main"},
          repo_id: @test_repo_id
        ]
      }

      {:ok, _pid} = spawn_via_supervisor(args)

      assert_receive {:launch_called, _args, env}, @ceil
      pod_dir = env["HOME"]

      # The project comes from opts; without rc_name its workspace is seen at /home/.workspace.
      assert env["LCARS_POD_CWD"] == "/home/.workspace"
      assert env["LCARS_POD_CWD_SRC"] == Fleet.Layout.pod_workspace_path(pod_dir)
      assert File.exists?(Path.join(Fleet.Layout.pod_workspace_path(pod_dir), "src.txt"))

      # No `<pod_dir>/work`: the project doc is an RO bind of the runtime's worktree, never a clone.
      refute File.exists?(Path.join([pod_dir, "work"]))
    end
  end

  # A terminal tombstone under a reused pod ID would cause immediate release without launch.
  # Exercise the spawn call site as well as the cleanup helper.
  describe "spawn_pod WIRES the anti-tombstone clear (not just exposes it)" do
    test "une pierre tombale terminale est effacee par le SPAWN lui-meme", %{tmp_dir: tmp} do
      pod_id = "issue-1-engineer"
      snap = write_snapshot!(tmp, pod_id, "succeeded")
      pod_dir = seed_pod_dir!(tmp, pod_id)

      assert File.exists?(snap),
             "la pierre tombale doit exister AVANT, sinon le test ne prouve rien"

      assert File.exists?(pod_dir)

      StubBackend.set_reply(interactive_reply())
      StubBackend.set_parent(self())

      # spawn_pod requires interlocutor; most tests call Pod.start_link directly, so add it here.
      profile =
        put_in(valid_profile().spec, Map.put(valid_profile().spec, "interlocutor", "machine"))

      assert {:ok, _} =
               Fleet.Spawner.spawn_pod(profile, "issue-1",
                 repo_id: @test_repo_id,
                 pod_id: pod_id,
                 brief: "fais X"
               )

      assert_receive {:launch_called, _args, _env}, @ceil

      refute File.exists?(Path.join(pod_dir, "workspace_marker")),
             "le pod_dir rance survit au spawn : le pod repart sur l'etat d'un cycle mort"
    end

    test "un effacement INCOMPLET refuse le spawn — aucun child, aucun faux succes", %{
      tmp_dir: tmp
    } do
      pod_id = "issue-2-engineer"
      snap = write_snapshot!(tmp, pod_id, "succeeded")
      _pod_dir = seed_pod_dir!(tmp, pod_id)

      # Make the pod parent unwritable to force partial cleanup: pod_dir survives, so the tombstone
      # (state_dir, removed last) survives too and the warden retries.
      pods_root = Path.join(tmp, "pods")
      File.chmod!(pods_root, 0o500)
      on_exit(fn -> File.chmod(pods_root, 0o700) end)

      StubBackend.set_reply(interactive_reply())
      StubBackend.set_parent(self())

      profile =
        put_in(valid_profile().spec, Map.put(valid_profile().spec, "interlocutor", "machine"))

      assert {:error, :terminal_tombstone_not_cleared} =
               Fleet.Spawner.spawn_pod(profile, "issue-2",
                 repo_id: @test_repo_id,
                 pod_id: pod_id,
                 brief: "fais X"
               )

      # spawn_pod refuses before it starts any child: nothing is registered under the pod's id,
      # so nothing launches later, and a launch already made would be in the mailbox.
      assert Registry.lookup(Fleet.Spawner.Registry, pod_id) == [],
             "un child a ete lance alors que la pierre tombale survit"

      # Pinned to this pod: a pod another test left booting launches into the same stub parent.
      refute_received {:launch_called, %{pod_id: ^pod_id}, _env},
                      "un child a ete lance alors que la pierre tombale survit"

      assert File.exists?(snap),
             "la pierre tombale part EN DERNIER : tant que le pod_dir survit, elle reste"
    end
  end

  describe "clear_terminal_snapshot/3 (anti-tombstone)" do
    test "erases the TERMINAL tombstone (:succeeded) + the pod_dir → fresh re-spawn", %{
      tmp_dir: tmp
    } do
      pod_id = "issue-99-engineer"
      snap = write_snapshot!(tmp, pod_id, "succeeded")
      pod_dir = seed_pod_dir!(tmp, pod_id)

      assert :ok = StateFs.clear_terminal_snapshot(pod_id, valid_profile())

      refute File.exists?(snap)
      refute File.exists?(pod_dir)
    end

    test "also erases :released and :killed (all terminal phases)", %{tmp_dir: tmp} do
      for phase <- ["released", "killed"] do
        pod_id = "issue-#{phase}-engineer"
        snap = write_snapshot!(tmp, pod_id, phase)
        pod_dir = seed_pod_dir!(tmp, pod_id)

        assert :ok = StateFs.clear_terminal_snapshot(pod_id, valid_profile())
        refute File.exists?(snap)
        refute File.exists?(pod_dir)
      end
    end

    test "PRESERVES an IN-FLIGHT snapshot (:monitoring) — recovery stays intact", %{tmp_dir: tmp} do
      pod_id = "issue-77-engineer"
      snap = write_snapshot!(tmp, pod_id, "monitoring")
      pod_dir = seed_pod_dir!(tmp, pod_id)

      assert :ok = StateFs.clear_terminal_snapshot(pod_id, valid_profile())

      assert File.exists?(snap)
      assert File.exists?(pod_dir)
    end

    test "idempotent no-op if no snapshot", %{tmp_dir: _tmp} do
      assert :ok =
               StateFs.clear_terminal_snapshot(
                 "issue-404-engineer",
                 valid_profile()
               )
    end
  end

  describe "rm_terminal_artifacts/2,3 — path-escape guard (never rm_rf outside a root)" do
    test "REFUSES a state_dir/pod_dir OUTSIDE the roots (state_fs_root/pod_dir_root) — nothing erased",
         %{
           tmp_dir: tmp
         } do
      # A victim dir UNDER tmp but OUTSIDE the `<tmp>/state` and `<tmp>/pods` roots (simulates a
      # state_dir/pod_dir forged via an escaping pod_id that got past valid_pod_id? — defense in depth).
      victim = Path.join(tmp, "victim-outside-roots")
      File.mkdir_p!(victim)
      File.write!(Path.join(victim, "precious"), "keep")

      # The tombstone (state_dir) is not even attempted while the rest failed.
      assert {:error,
              [
                error: {:workspace, :path_escape},
                error: {:workspace_kept, :path_escape},
                error: {:workspace_morgue, :path_escape},
                error: {:pod_dir, :path_escape}
              ]} = StateFs.rm_terminal_artifacts(victim, victim)

      assert File.exists?(Path.join(victim, "precious")),
             "rm_terminal_artifacts erased a dir OUTSIDE the root — the path-escape guard does not hold"
    end

    test "does erase a state_dir/pod_dir UNDER the root (the nominal path still works)", %{
      tmp_dir: tmp
    } do
      pod_id = "issue-guardok-engineer"
      snap = write_snapshot!(tmp, pod_id, "succeeded")
      pod_dir = seed_pod_dir!(tmp, pod_id)
      state_dir = Path.dirname(snap)
      # The workspace and its salvage copy live beside the pod directory: they go with it.
      ws = Fleet.Layout.pod_workspace_path(pod_dir)
      morgue = Fleet.Layout.pod_workspace_morgue_path(pod_dir)
      File.mkdir_p!(Path.join(ws, ".git"))
      File.mkdir_p!(morgue)

      assert :ok = StateFs.rm_terminal_artifacts(state_dir, pod_dir)
      refute File.exists?(state_dir)
      refute File.exists?(pod_dir)
      refute File.exists?(ws)
      refute File.exists?(morgue)
    end

    test "a workspace the pod locked is removed all the same — emptied in the sandbox first", %{
      tmp_dir: tmp
    } do
      pod_id = "issue-lockedws-engineer"
      snap = write_snapshot!(tmp, pod_id, "succeeded")
      pod_dir = seed_pod_dir!(tmp, pod_id)
      state_dir = Path.dirname(snap)
      ws = Fleet.Layout.pod_workspace_path(pod_dir)
      File.mkdir_p!(Path.join(ws, "locked"))
      File.write!(Path.join([ws, "locked", "f"]), "x")
      File.chmod!(Path.join(ws, "locked"), 0o500)
      on_exit(fn -> File.chmod(Path.join(ws, "locked"), 0o700) end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = StateFs.rm_terminal_artifacts(state_dir, pod_dir)
      end)

      refute File.exists?(Fleet.Layout.pod_workspace_home(pod_dir))
      refute File.exists?(state_dir)
    end

    test "a workspace that cannot be removed keeps the tombstone, so the warden retries", %{
      tmp_dir: tmp
    } do
      pod_id = "issue-stuckws-engineer"
      snap = write_snapshot!(tmp, pod_id, "succeeded")
      pod_dir = seed_pod_dir!(tmp, pod_id)
      state_dir = Path.dirname(snap)
      home = Fleet.Layout.pod_workspace_home(pod_dir)
      File.mkdir_p!(Path.join(home, "tree"))
      # Its parent unwritable: the home itself cannot be unlinked, whatever the purge does.
      workspaces = Path.dirname(home)
      File.chmod!(workspaces, 0o500)
      on_exit(fn -> File.chmod(workspaces, 0o700) end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, [error: {:workspace, _}]} =
                 StateFs.rm_terminal_artifacts(state_dir, pod_dir)
      end)

      assert File.exists?(state_dir)
      File.chmod!(workspaces, 0o700)
    end

    test "B-#6 — rm_rf FAILS (I/O) → {:error} surfaced (non-fatal to the caller) AND LOUD log (surviving tombstone = loop)",
         %{tmp_dir: tmp} do
      # A read-only parent forces the final rmdir to fail for a non-root runner.
      state_root = Path.join(tmp, "state")
      ro_parent = Path.join(state_root, "ro-parent")
      state_dir = Path.join(ro_parent, "doomed")
      File.mkdir_p!(state_dir)
      # benign pod_dir (nonexistent under its root → rm_rf {:ok, []}, no parasitic log).
      pod_root = Path.join(tmp, "pods")
      File.mkdir_p!(pod_root)
      pod_dir = Path.join(pod_root, "pod_absent")

      opts = [state_fs_root: state_root, pod_dir_root: pod_root]

      # Restore permissions in try/after before returning, with on_exit as a fallback. Mode 0770
      # lets another fleet-group runner clean the stable test directory.
      File.chmod!(ro_parent, 0o500)
      on_exit(fn -> File.chmod(ro_parent, 0o770) end)

      try do
        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert {:error, [error: {:state_dir, :eacces}]} =
                     StateFs.rm_terminal_artifacts(state_dir, pod_dir, opts)
          end)

        assert log =~ "tombstone erase FAILED"
        assert log =~ "state_dir"
        assert log =~ "loop the pod"
      after
        File.chmod(ro_parent, 0o770)
      end
    end
  end

  describe "maybe_recall_restore/1 — total (rescues the SeedStore.restore bang → {:error}, no crash)" do
    test "seed failing restore (raise) → {:error, {:recall_restore_failed, _}}", %{
      tmp_dir: tmp
    } do
      # An existing directory passes File.exists? but makes seed copying raise :eisdir.
      seed = Path.join(tmp, "seed-as-dir")
      File.mkdir_p!(seed)
      pod_dir = Path.join(tmp, "pod_recall")
      File.mkdir_p!(pod_dir)

      state = %{
        opts: [recall_seed_jsonl: seed],
        pod_dir: pod_dir,
        cap_profile: valid_profile(),
        session_id: "11111111-1111-1111-1111-111111111111"
      }

      assert {:error, {:recall_restore_failed, _}} =
               Fleet.Spawner.Pod.Scaffold.maybe_recall_restore(state)
    end

    test "absent seed → {:error, {:recall_seed_missing, _}} (already-typed path, unchanged)", %{
      tmp_dir: tmp
    } do
      missing = Path.join(tmp, "nope.jsonl")

      state = %{
        opts: [recall_seed_jsonl: missing],
        pod_dir: Path.join(tmp, "pod_x"),
        cap_profile: valid_profile(),
        session_id: "22222222-2222-2222-2222-222222222222"
      }

      assert {:error, {:recall_seed_missing, ^missing}} =
               Fleet.Spawner.Pod.Scaffold.maybe_recall_restore(state)
    end
  end

  describe "state_fs_path_for/3 — scope → FS bucket mapping (BND-106)" do
    test "ENUM scopes → expected bucket, no anomaly warning" do
      root = "/tmp/lcars-scope-test"

      for {scope, bucket} <- [
            {"one-shot", "pods"},
            {"forever", "pods"},
            {"pipe", "pipes"},
            {"run", "runs"}
          ] do
        log =
          ExUnit.CaptureLog.capture_log(fn ->
            path =
              Fleet.Spawner.Pod.Paths.state_fs_path_for(
                "pod-1",
                profile_with_scope(scope),
                state_fs_root: root
              )

            assert path == Path.join([root, bucket, "pod-1", "state.json"])
          end)

        refute log =~ "non-enum", "an enum scope (#{scope}) must NOT log an anomaly"
      end
    end

    test "BND-106: OUT-OF-enum scope → pods/ bucket BUT LOUD warning (never a silent default)" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          path =
            Fleet.Spawner.Pod.Paths.state_fs_path_for(
              "pod-2",
              profile_with_scope("banana"),
              state_fs_root: "/tmp/lcars-scope-test"
            )

          assert path == Path.join(["/tmp/lcars-scope-test", "pods", "pod-2", "state.json"])
        end)

      assert log =~ "non-enum lifetime_scope"
    end
  end

  defp write_snapshot!(tmp, pod_id, phase) do
    path = Path.join([tmp, "state", "pods", pod_id, "state.json"])
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      Jason.encode!(%{"phase" => phase, "session_id" => "sid-#{pod_id}", "v" => 1})
    )

    path
  end

  defp seed_pod_dir!(tmp, pod_id) do
    dir = Path.join([tmp, "pods", "pod_#{pod_id}"])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "workspace_marker"), "stale")
    dir
  end

  describe ":kill checkpoints the seed (the operator/watchdog path)" do
    @tag :tmp_dir
    test "un pod TUE grave sa graine avant le teardown", %{tmp_dir: tmp} do
      root = Path.join(tmp, "seedroot")
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :spawner_seed_store_root, root)

      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-kill-seed-#{System.unique_integer([:positive])}"

      # Checkpointing requires project_slug; without it the call can succeed without writing.
      args =
        pod_id
        |> build_args("issue-kill-seed")
        |> Map.update!(:opts, &Keyword.put(&1, :project_slug, "kill-seed"))

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _args, _env}, @ceil

      info = GenServer.call(pid, :info, @ceil)

      # Provide a live transcript so the post-kill seed assertion observes checkpointing.
      jsonl_dir = Path.join([info.pod_dir, ".claude", "projects", "-home-x-kill-seed"])
      File.mkdir_p!(jsonl_dir)

      File.write!(
        Path.join(jsonl_dir, "live-uuid.jsonl"),
        ~s({"type":"user","message":"r1"}\n{"type":"assistant","message":"ok"}\n)
      )

      assert Path.wildcard(Path.join([root, "**", "*.jsonl"])) == [],
             "aucune graine avant le kill — sinon l'assertion d'apres ne prouve rien"

      assert :ok = GenServer.call(pid, :kill, @ceil)

      assert Path.wildcard(Path.join([root, "**", "*.jsonl"])) != [],
             "le kill doit graver la graine : sans elle, un pod tue pour silence perd son travail"
    end

    @tag :tmp_dir
    test "un pod qui TERMINE grave sa graine avant le teardown", %{tmp_dir: tmp} do
      Process.flag(:trap_exit, true)
      root = Path.join(tmp, "seedroot-release")
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :spawner_seed_store_root, root)

      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-release-seed-#{System.unique_integer([:positive])}"

      args =
        pod_id
        |> build_args("issue-release-seed")
        |> Map.update!(:opts, &Keyword.put(&1, :project_slug, "release-seed"))

      {:ok, pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _args, _env}, @ceil

      info = GenServer.call(pid, :info, @ceil)
      jsonl_dir = Path.join([info.pod_dir, ".claude", "projects", "-home-x-release-seed"])
      File.mkdir_p!(jsonl_dir)

      File.write!(
        Path.join(jsonl_dir, "live-uuid.jsonl"),
        ~s({"type":"user","message":"r1"}\n{"type":"assistant","message":"ok"}\n)
      )

      assert Path.wildcard(Path.join([root, "**", "*.jsonl"])) == []

      submit_result_event(pod_id, %{"answer" => "fini"})
      assert_receive {:EXIT, ^pid, :normal}, @ceil

      assert Path.wildcard(Path.join([root, "**", "*.jsonl"])) != [],
             "une fin nominale doit graver la graine : c'est elle qui porte le setup du pod"
    end
  end

  # A project's pod: `repo` names its project; the ledger's roots and identity are the test's.
  defp cost_args(tmp, pod_id, profile) do
    %{
      cap_profile: profile,
      issue_id: "issue-31",
      pod_id: pod_id,
      opts: [
        repo_id: @test_repo_id,
        repo: "org/proj",
        session_cost_root: Path.join(tmp, "ledger"),
        session_cost_ops_root: Path.join(tmp, "ops"),
        session_cost_human: "alice",
        session_cost_host: "machine-a"
      ]
    }
  end

  # The pod's status line snapshot, written after its session started (a later mtime).
  defp cost_snapshot(pod_dir, sid, usd) do
    path = Path.join([pod_dir, ".lcars", "statusline.json"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!(%{"session_id" => sid, "cost" => %{"total_cost_usd" => usd}}))
    File.touch!(path, System.os_time(:second) + 5)
  end

  defp cost_records(tmp) do
    tmp
    |> Path.join("ledger")
    |> Fleet.Spawner.CostLedger.outbox_entries()
    |> Enum.map(&(&1.path |> File.read!() |> Jason.decode!()))
  end

  # The project's ops face under the test's ops_root, and the bare forge it pushes to.
  defp cost_ops_face(tmp) do
    face = Path.join([tmp, "ops", "proj"])
    forge = Path.join(tmp, "forge.git")
    File.mkdir_p!(face)
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "ops", face])
    {_, 0} = System.cmd("git", ["init", "-q", "--bare", "-b", "ops", forge])
    {_, 0} = System.cmd("git", ["-C", face, "remote", "add", "origin", forge])
    {face, forge}
  end

  defp on_forge?(forge, ref),
    do: match?({_, 0}, System.cmd("git", ["--git-dir", forge, "cat-file", "-e", "ops:" <> ref]))

  defp until_true(fun), do: Await.until(fun, @ceil)

  describe "le relevé de coût d'une session de pod (CostLedger)" do
    @tag :tmp_dir
    test "critère 2 — un pod tué laisse son relevé fermé ; l'effaceur passé, il est écrit dans ops",
         %{tmp_dir: tmp} do
      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-cost-kill-#{System.unique_integer([:positive])}"
      {:ok, pid} = spawn_via_supervisor(cost_args(tmp, pod_id, valid_profile()))
      assert_receive {:launch_called, _args, _env}, @ceil

      info = GenServer.call(pid, :info, @ceil)
      cost_snapshot(info.pod_dir, info.session_id, 1.25)

      assert cost_records(tmp) == [],
             "rien avant la fin du pod — sinon l'assertion d'après ne prouve rien"

      assert :ok = GenServer.call(pid, :kill, @ceil)

      assert [rec] = cost_records(tmp)
      assert {rec["closed"], rec["cost_usd"], rec["session_id"]} == {true, 1.25, info.session_id}

      assert {rec["project"], rec["role"], rec["issue"], rec["pod_id"]} ==
               {"org/proj", "engineer", 31, pod_id}

      assert :ok = StateFs.clear_terminal_snapshot(pod_id, valid_profile(), [])
      refute File.exists?(info.pod_dir)

      {face, forge} = cost_ops_face(tmp)

      assert %{written: 1, kept: 0} =
               Fleet.Workflow.SessionCostWriter.flush(
                 root: Path.join(tmp, "ledger"),
                 ops_root: Path.join(tmp, "ops")
               )

      ref = "metrics/sessions/alice@machine-a/#{pod_id}/#{info.session_id}-1.json"
      assert on_forge?(forge, ref)

      assert %{"closed" => true, "cost_usd" => 1.25} =
               face |> Path.join(ref) |> File.read!() |> Jason.decode!()
    end

    @tag :tmp_dir
    test "critère 5 — un pod forever laisse un relevé à chaque période, sans finir", %{
      tmp_dir: tmp
    } do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :spawner_session_cost_interval_ms, 300)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :spawner_session_cost_observe_ms, 100)
      StubBackend.set_reply(interactive_reply())

      profile =
        put_in(valid_profile().spec["invocation"], %{
          "lifetime_scope" => "forever",
          "slot_scope" => "project",
          "remote_control" => false
        })

      pod_id = "pod-cost-forever-#{System.unique_integer([:positive])}"
      {:ok, pid} = spawn_via_supervisor(cost_args(tmp, pod_id, profile))
      assert_receive {:launch_called, _args, _env}, @ceil

      info = GenServer.call(pid, :info, @ceil)
      cost_snapshot(info.pod_dir, info.session_id, 0.4)

      assert until_true(fn -> match?([%{"cost_usd" => 0.4}], cost_records(tmp)) end),
             "aucun relevé périodique : #{inspect(cost_records(tmp))}"

      assert [%{"closed" => false}] = cost_records(tmp)
      assert Process.alive?(pid)

      cost_snapshot(info.pod_dir, info.session_id, 0.9)
      assert until_true(fn -> match?([%{"cost_usd" => 0.9}], cost_records(tmp)) end)
      assert :ok = GenServer.call(pid, :kill, @ceil)
      assert [%{"closed" => true, "cost_usd" => 0.9}] = cost_records(tmp)
    end

    @tag :tmp_dir
    test "critère 5 — à l'arrêt de la fleet, un pod borné vivant laisse le relevé de son segment ; écrit après le redémarrage",
         %{tmp_dir: tmp} do
      Process.flag(:trap_exit, true)
      StubBackend.set_reply(interactive_reply())
      pod_id = "pod-cost-stop-#{System.unique_integer([:positive])}"
      {:ok, pid} = spawn_via_supervisor(cost_args(tmp, pod_id, valid_profile()))
      assert_receive {:launch_called, _args, _env}, @ceil

      info = GenServer.call(pid, :info, @ceil)
      cost_snapshot(info.pod_dir, info.session_id, 0.75)

      # The supervisor's stop, as at the fleet's stop.
      :ok = :gen_statem.stop(pid, :shutdown, 10_000)

      # Composed at the stop, not written: no writer runs.
      assert [%{"closed" => false, "cost_usd" => 0.75}] = cost_records(tmp)

      # The fleet comes back: its writer's first pass writes it.
      {_face, forge} = cost_ops_face(tmp)

      start_supervised!(
        {Fleet.Workflow.SessionCostWriter,
         name: :"cost_writer_#{System.unique_integer([:positive])}",
         first_ms: 0,
         root: Path.join(tmp, "ledger"),
         ops_root: Path.join(tmp, "ops")}
      )

      ref = "metrics/sessions/alice@machine-a/#{pod_id}/#{info.session_id}-1.json"

      assert until_true(fn -> on_forge?(forge, ref) end),
             "le relevé composé à l'arrêt n'a pas été écrit après le redémarrage"

      assert until_true(fn -> cost_records(tmp) == [] end)
    end
  end

  # #310 — a resumed session receives the tool definitions the server serves NOW, not the copy its
  # transcript recorded (Pod.ToolPins, in :launching, before the client starts). #327 — and the
  # system prompt composed for this launch, not the one it recorded (Pod.PromptPins, right after).
  describe "la reprise reçoit la définition courante des outils (ToolPins) et son prompt (PromptPins)" do
    @resumed "6a72cc6d-3d71-4732-aa23-c81188796eb2"

    setup do
      Application.put_env(:lcars_fleet, :spawner_mcp_socket_provisioner, ServingProvisioner)

      on_exit(fn ->
        Application.put_env(
          :lcars_fleet,
          :spawner_mcp_socket_provisioner,
          Fleet.Spawner.MCPSocketStub
        )
      end)
    end

    # The fleet's tools as the client records them: `prompt_snapshot.tools`, `…` written `...`.
    # `system_prompt` is the record's `systemPrompt`, `nil` for none. The prompt the pod composes
    # is stamped at its launch (`**Spawned at**`): a recorded one is never it, here.
    defp pinned_transcript(served, system_prompt \\ ["sp"]) do
      client = &String.replace(&1, "…", "...")

      entries =
        for t <- served do
          name = "mcp__fleet__" <> t["name"]
          schema = t["inputSchema"] |> Jason.encode!() |> client.() |> Jason.decode!()

          %{
            "name" => name,
            "description" => client.(t["description"]),
            "schema" => %{
              "name" => name,
              "description" => client.(t["description"]),
              "input_schema" => schema,
              "eager_input_streaming" => true
            },
            "server" => "fleet"
          }
        end

      [
        %{
          "type" => "user",
          "uuid" => "u1",
          "parentUuid" => nil,
          "message" => %{"content" => "engage"}
        },
        %{
          "type" => "attachment",
          "uuid" => "a1",
          "parentUuid" => "u1",
          "attachment" =>
            %{"type" => "prompt_snapshot", "tools" => entries}
            |> then(&if(system_prompt, do: Map.put(&1, "systemPrompt", system_prompt), else: &1))
        }
      ]
      |> Enum.map_join(&(Jason.encode!(&1) <> "\n"))
    end

    defp write_transcript(tmp_dir, args, session, body) do
      pod_dir = Path.join([tmp_dir, "pods", "pod_#{args.pod_id}"])
      cwd = LaunchSpec.pod_cwd(args.opts, args.cap_profile, pod_dir)
      dir = Path.join([pod_dir, ".claude", "projects", SeedStore.slugify(cwd)])
      File.mkdir_p!(dir)
      path = Path.join(dir, session <> ".jsonl")
      File.write!(path, body)
      path
    end

    defp resumed_args(pod_id) do
      build_args(pod_id, "issue-1")
      |> Map.put(:opts, repo_id: @test_repo_id, resume: true, session_id: @resumed)
    end

    test "définitions inchangées : le transcript repris est le même, octet pour octet",
         %{tmp_dir: tmp_dir} do
      pod_id = "pod-pins-same-#{System.unique_integer([:positive])}"
      args = resumed_args(pod_id)
      {:ok, served} = PodSocketSupervisor.served_tools([])
      # No prompt recorded: PromptPins has nothing to drop, the tools are ToolPins' alone.
      body = pinned_transcript(served, nil)
      path = write_transcript(tmp_dir, args, @resumed, body)

      {:ok, _pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _largs, env}, @ceil

      assert env["LCARS_POD_RESUME"] == "1"
      assert File.read!(path) == body
    end

    test "définitions inchangées, prompt ancien : seul le prompt enregistré part, octet pour octet",
         %{tmp_dir: tmp_dir} do
      pod_id = "pod-prompt-stale-#{System.unique_integer([:positive])}"
      args = resumed_args(pod_id)
      {:ok, served} = PodSocketSupervisor.served_tools([])
      path = write_transcript(tmp_dir, args, @resumed, pinned_transcript(served, ["sp"]))

      log =
        ExUnit.CaptureLog.capture_log([level: :info], fn ->
          {:ok, _pid} = spawn_via_supervisor(args)
          assert_receive {:launch_called, _largs, env}, @ceil
          assert env["LCARS_POD_RESUME"] == "1"
        end)

      # The tools stay as recorded, byte for byte; the record has lost its prompt and nothing else.
      assert File.read!(path) == pinned_transcript(served, nil)
      # Compared with the prompt composed for this launch, which was read.
      assert log =~ "pod #{pod_id} resume: 1 system prompt record(s) refreshed"
      assert log =~ "the recorded prompt is not this launch's"
    end

    test "une définition changée : retirée du transcript avant le lancement du client",
         %{tmp_dir: tmp_dir} do
      pod_id = "pod-pins-changed-#{System.unique_integer([:positive])}"
      args = resumed_args(pod_id)
      {:ok, served} = PodSocketSupervisor.served_tools([])

      stale =
        Enum.map(served, fn
          %{"name" => "submit_result"} = t -> %{t | "description" => "an older description"}
          t -> t
        end)

      path = write_transcript(tmp_dir, args, @resumed, pinned_transcript(stale))

      {:ok, _pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _largs, env}, @ceil

      assert env["LCARS_POD_RESUME"] == "1"
      [user, snapshot, ""] = path |> File.read!() |> String.split("\n")
      assert Jason.decode!(user)["message"] == %{"content" => "engage"}
      # Both passes on the same record: the definitions emptied, the stale prompt dropped.
      assert %{"type" => "prompt_snapshot", "tools" => []} =
               att = Jason.decode!(snapshot)["attachment"]

      refute Map.has_key?(att, "systemPrompt")
    end

    test "une création (--session-id) n'est pas touchée : son transcript laissé part tel quel",
         %{tmp_dir: tmp_dir} do
      pod_id = "pod-pins-fresh-#{System.unique_integer([:positive])}"
      args = build_args(pod_id, "issue-1") |> Map.put(:opts, repo_id: @test_repo_id, uid: 4242)
      sid = SessionId.encode(3, Fleet.CapProfile.kill_class(valid_profile()), 4242, @test_repo_id)
      {:ok, served} = PodSocketSupervisor.served_tools([])

      stale = Enum.map(served, &%{&1 | "description" => "an older description"})
      body = pinned_transcript(stale)
      path = write_transcript(tmp_dir, args, sid, body)

      {:ok, _pid} = spawn_via_supervisor(args)
      assert_receive {:launch_called, _largs, env}, @ceil

      assert env["LCARS_POD_RESUME"] == "0"
      assert env["LCARS_POD_SESSION_ID"] == sid
      refute File.exists?(path)
      assert File.read!(path <> ".dead") == body
    end
  end
end
