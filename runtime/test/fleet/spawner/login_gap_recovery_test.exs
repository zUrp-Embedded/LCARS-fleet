defmodule Fleet.Spawner.LoginGapRecoveryTest do
  @moduledoc """
  A gap in the pods' login, end to end over the fleet's own seams (#220).

  The 25/10 and 16/11 incidents: the fleet restarted while the pods' login was empty. Every relaunch of
  the long-lived pods was refused before its CLI; the next attempt, in the same fleet life, recreated
  the pod fresh and moved its conversation to `.dead`; `PodWarden` reclaimed the failed architects
  with their `state.json`, so the keeper read their projects as never opened; `PermanentWarden`
  spent its five attempts on starfleet and HALTED it until a `fleet restart`.

  Here the real `Pod` (stub launch backend), the real keeper (`Project.Architect.ensure_alive/2`),
  the real `PodWarden` sweep and the real `PermanentWarden` (its default reading of the pods' login)
  live an open project's architect and `permanent-starfleet` through such a gap: the gap outlasts the
  wardens' budgets — more rounds than `PodWarden`'s two-tick grace and than the five attempts of a
  `PermanentWarden` cycle, and longer in time than that cycle's whole backoff — then the login comes
  back. The only stand-ins are those of the other spawner tests: the launch backend, the forge's repo
  id, the profiles (fixtures of the two roles), tmux liveness read from the Registry, and the Bus
  subscription of the warden (the test hands it each `pod.failed` the pods broadcast).
  """
  use ExUnit.Case, async: false

  alias Fleet.EventRouter.Bus
  alias Fleet.Project.Architect
  alias Fleet.Spawner.LaunchBackend.StubBackend
  alias Fleet.Spawner.{PermanentWarden, Pod, PodWarden, SeedStore}
  alias Fleet.Test.{Await, Barrier}

  @moduletag :tmp_dir
  # The scenario chains a dozen boots and refusals: each wait below is bounded by its own ceiling,
  # and the test's timeout must not fall before them on a loaded machine.
  @moduletag timeout: 600_000

  # A ceiling only declares that an awaited event never came; the success path never waits it out.
  @ceiling_ms 30_000

  @repo "fleet/demo"
  @arch_id "architect-demo"
  @sf_id "permanent-starfleet"
  @uid 4242

  # More rounds than PodWarden's grace (two ticks) and than a PermanentWarden cycle (five attempts).
  @gap_rounds 7
  @warden_attempts 5

  @min_disallowed ~w(web_search web_fetch code_execution bash_code_execution text_editor_code_execution tool_search_web)

  # `Fleet.Spawner.spawn_pod/3`'s shape: a pod under a supervisor, never linked to its caller.
  defmodule PodSpawner do
    @moduledoc false
    def spawn_pod(cap, issue_id, opts) do
      args = %{
        cap_profile: cap,
        issue_id: issue_id,
        pod_id: Keyword.fetch!(opts, :pod_id),
        opts: Keyword.put(opts, :uid, 4242)
      }

      DynamicSupervisor.start_child(
        Fleet.Spawner.LoginGapRecoveryTest.Pods,
        %{id: Pod, start: {Pod, :start_link, [args]}, restart: :temporary}
      )
    end
  end

  defmodule ArchitectLoader do
    @moduledoc false
    def load(_role), do: {:ok, Fleet.Spawner.LoginGapRecoveryTest.profile("architect", 13)}
    def load(role, _root), do: load(role)
  end

  defmodule AnyIdForge do
    @moduledoc false
    def repo_id(_repo, _opts), do: {:ok, 7}
  end

  # The stub backend opens no tmux: a pod is alive while its process is registered.
  defmodule RegistryTmux do
    @moduledoc false
    def alive?(pod_id), do: Registry.lookup(Fleet.Spawner.Registry, pod_id) != []
  end

  @doc false
  def profile(name, role_index) do
    %Fleet.CapProfile{
      kind: "CapabilityProfile",
      metadata: %{
        "name" => name,
        "containment" => "bwrap",
        "role_index" => role_index,
        "protected" => false,
        "fleet_level" => false
      },
      spec: %{
        "lifetime_scope" => "forever",
        "scope" => %{"disallowedTools" => @min_disallowed, "git_ops_denied" => []},
        "knowledge" => %{"skills" => []},
        "invocation" => %{
          "lifetime_scope" => "forever",
          "slot_scope" => "project",
          "remote_control" => true
        },
        "modop_set" => []
      }
    }
  end

  setup %{tmp_dir: tmp} do
    for {key, sub} <- [
          spawner_state_fs_root: "state",
          spawner_pod_dir_root: "pods",
          spawner_seed_store_root: "seeds",
          spawner_transcript_archive_root: "transcripts"
        ],
        do: Fleet.TestEnv.put_env_restoring(:lcars_fleet, key, Path.join(tmp, sub))

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :spawner_launch_backend, StubBackend)
    claude_dir = Path.join(tmp, ".claude")
    File.mkdir_p!(claude_dir)
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :spawner_claude_dir, claude_dir)
    set_login!(tmp, "sk-ant-login")

    case Registry.start_link(keys: :unique, name: Fleet.Spawner.Registry) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    start_supervised!({DynamicSupervisor, name: __MODULE__.Pods, strategy: :one_for_one})

    StubBackend.set_parent(self())
    StubBackend.set_reply({:ok, %{port: nil, tmux_session: nil}})
    on_exit(fn -> StubBackend.clear() end)

    roots =
      for {key, dir} <- [
            code_root: "projects",
            ops_root: "projects.work",
            workshop_root: "projects.doc"
          ] do
        File.mkdir_p!(Path.join([tmp, dir, "demo"]))
        {key, Path.join(tmp, dir)}
      end

    keeper_opts =
      [
        pod_tmux: RegistryTmux,
        spawner: PodSpawner,
        forge_client: AnyIdForge,
        loader: ArchitectLoader
      ] ++
        roots

    :ok = Bus.subscribe()
    %{keeper_opts: keeper_opts}
  end

  test "the pods' login empty through relaunches, then back: the open project's architect and " <>
         "starfleet each come back alone, --resume on their conversation",
       %{tmp_dir: tmp, keeper_opts: keeper_opts} do
    starfleet = profile("starfleet", 0)
    spawn_starfleet = fn -> PodSpawner.spawn_pod(starfleet, @sf_id, pod_id: @sf_id) end

    # ── Before: the project is opened, starfleet boots; each holds a conversation.
    assert {:ok, @arch_id} = Architect.ensure(@repo, keeper_opts)
    arch = live_conversation!(@arch_id)
    assert {:ok, _} = spawn_starfleet.()
    sf = live_conversation!(@sf_id)

    # ── The fleet restarts while the login is empty: the pods' processes are gone, their
    # snapshots are a previous life's.
    set_login!(tmp, "")
    for pod_id <- [@arch_id, @sf_id], do: kill_as_by_a_restart!(pod_id)

    test_pid = self()

    warden =
      start_supervised!(
        {PermanentWarden,
         name: nil,
         subscribe: false,
         backoff_base_ms: 1,
         reconcile_ms: nil,
         reconcile_enabled_fun: fn -> true end,
         expected_roles_fun: fn -> ["starfleet"] end,
         live_roles_fun: fn -> if RegistryTmux.alive?(@sf_id), do: ["starfleet"], else: [] end,
         respawn_fun: fn "starfleet" ->
           send(test_pid, :warden_respawned)
           {:ok, _} = spawn_starfleet.()
           {:ok, @sf_id}
         end}
      )

    gap_started = System.monotonic_time(:millisecond)

    # The permanent boot of the new fleet life: refused, its death handed to the warden.
    assert {:ok, _} = spawn_starfleet.()
    await_refused!(@sf_id, warden)

    # ── The gap: each round is a tick of the poller (the keeper), of the warden and of PodWarden.
    _suspects =
      Enum.reduce(1..@gap_rounds, MapSet.new(), fn round, suspects ->
        assert {:ok, @arch_id} = Architect.ensure_alive(@repo, keeper_opts),
               "round #{round}: the open project's architect must be relaunched, not forgotten"

        await_refused!(@arch_id, warden)

        send(warden, :reconcile)
        _ = Barrier.settle(warden)

        suspects = sweep(suspects)

        # This test's two pods: a pod another module left booting launches into the same stub
        # parent, under its own id.
        for pod_id <- [@arch_id, @sf_id] do
          refute_received {:launch_called, %{pod_id: ^pod_id}, _}
        end

        refute_received :warden_respawned

        for c <- [arch, sf] do
          assert File.exists?(c.state_path), "round #{round}: #{c.pod_id} lost its record"
          assert File.exists?(c.transcript), "round #{round}: #{c.pod_id} lost its conversation"

          assert Path.wildcard(Path.join(c.dir, "*.dead")) == [],
                 "round #{round}: #{c.pod_id} .dead"
        end

        suspects
      end)

    # The gap outlasted the wardens: its rounds, and its time against a whole cycle's backoff.
    assert @gap_rounds > @warden_attempts and @gap_rounds > 2

    cycle_ms =
      Enum.reduce(0..(@warden_attempts - 1), 0, &(&2 + PermanentWarden.backoff_delay(&1, 1)))

    assert System.monotonic_time(:millisecond) - gap_started > cycle_ms

    # ── The login is back. Nobody does anything but the fleet's own ticks.
    set_login!(tmp, "sk-ant-login")

    assert {:ok, @arch_id} = Architect.ensure_alive(@repo, keeper_opts)
    assert_resumed!(arch)

    send(warden, :reconcile)
    assert_receive :warden_respawned, @ceiling_ms
    assert_resumed!(sf)

    for c <- [arch, sf] do
      assert File.exists?(c.transcript)
      assert Path.wildcard(Path.join(c.dir, "*.dead")) == []
    end
  end

  # ── helpers

  defp set_login!(tmp, token) do
    dir = Path.join(tmp, ".claude-pods")
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, ".credentials.json"),
      Jason.encode!(%{
        "claudeAiOauth" => %{
          "accessToken" => token,
          "expiresAt" => 99_999_999_999_999,
          "refreshToken" => "rt"
        }
      })
    )
  end

  # The pod's launch, then its CLI's conversation, written where the CLI writes it.
  defp live_conversation!(pod_id) do
    assert_receive {:launch_called, %{pod_id: ^pod_id} = args, env}, @ceiling_ms
    sid = env["LCARS_POD_SESSION_ID"]

    dir =
      Path.join([args.pod_dir, ".claude", "projects", SeedStore.slugify(env["LCARS_POD_CWD"])])

    File.mkdir_p!(dir)
    transcript = Path.join(dir, sid <> ".jsonl")
    File.write!(transcript, ~s({"type":"user","sessionId":"#{sid}"}\n))

    # The snapshot of :monitoring is on disk once the pod answers.
    [{pid, _}] = Registry.lookup(Fleet.Spawner.Registry, pod_id)
    state_path = :gen_statem.call(pid, :info, @ceiling_ms).state_fs_path
    assert File.exists?(state_path)

    %{pod_id: pod_id, sid: sid, dir: dir, transcript: transcript, state_path: state_path}
  end

  # A restart kills the BEAM: no terminate, the snapshot stays at its phase, with the boot id of
  # the life that wrote it — a previous one, for the fleet that comes back.
  defp kill_as_by_a_restart!(pod_id) do
    [{pid, _}] = Registry.lookup(Fleet.Spawner.Registry, pod_id)
    state_path = :gen_statem.call(pid, :info, @ceiling_ms).state_fs_path
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, @ceiling_ms
    await_unregistered!(pod_id)

    snap = state_path |> File.read!() |> Jason.decode!()
    assert snap["phase"] == "monitoring"
    File.write!(state_path, Jason.encode!(%{snap | "boot_id" => "boot-before-the-restart"}))
  end

  # The pod refused for the login before its CLI; its pod.failed goes to the warden, as the warden's
  # own subscription would carry it.
  defp await_refused!(pod_id, warden) do
    assert_receive %Fleet.Event{
                     type: :"pod.failed",
                     payload: %{"pod_id" => ^pod_id, "reason" => "credentials_invalid"}
                   } = event,
                   @ceiling_ms

    send(warden, event)
    _ = Barrier.settle(warden)
    await_unregistered!(pod_id)
  end

  defp await_unregistered!(pod_id) do
    gone? = Await.until(fn -> Registry.lookup(Fleet.Spawner.Registry, pod_id) == [] end)
    if gone?, do: :ok, else: flunk("#{pod_id} still registered")
  end

  defp sweep(suspects) do
    live =
      Fleet.Spawner.Registry
      |> Registry.select([{{:"$1", :_, :_}, [], [:"$1"]}])
      |> MapSet.new()

    {next, _log} =
      ExUnit.CaptureLog.with_log(fn -> PodWarden.sweep_pod_dir_gc(live, suspects) end)

    next
  end

  defp assert_resumed!(c) do
    pod_id = c.pod_id
    assert_receive {:launch_called, %{pod_id: ^pod_id}, env}, @ceiling_ms
    assert env["LCARS_POD_RESUME"] == "1", "#{pod_id} must come back --resume"
    assert env["LCARS_POD_SESSION_ID"] == c.sid, "#{pod_id} must come back on its conversation"
  end
end
