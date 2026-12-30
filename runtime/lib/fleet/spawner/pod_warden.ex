defmodule Fleet.Spawner.PodWarden do
  @moduledoc """
  Reaps orphan tmux holders and reclaims the disk of dead pods after two observations
  (`Fleet.Grace.two_tick/2`). An unavailable Registry or socket listing freezes both
  suspect sets. `Fleet.PeriodicCheck` handles scheduling and check failures.

  Two kinds of dead pod have their disk reclaimed, always without a live pod of that id:

    * a **terminal** pod — its state is `succeeded`, `released` or `killed`, or `failed` when its
      lifetime is bounded (`one-shot`, `pipe`, `run`). A `failed` pod of an unbounded lifetime — a
      project's architect, a `permanent-*`, a profile the catalogues cannot resolve — is kept: its
      `state.json` is the record that its project is open (`Project.Architect.ensure_alive/2`), and
      its directory holds the conversation its next launch resumes. It leaves through the path that
      ends it (`kill`), never through a failure, which a login refused for a while is;
    * a **stale-epoch** pod — killed by an engine stop, it kept its last phase (usually
      `monitoring`) and the `boot_id` of a previous fleet life. It is reclaimed only when its
      lifetime is bounded (`one-shot`, `pipe`, `run` — never `forever`, never a `permanent-*`
      id, never a profile the catalogues cannot resolve) and it has been idle for 7 days. Idle
      is measured from the newest write among its `state.json` and its session transcripts: a
      pod that comes back for a rework after a restart reuses both (`Pod.maybe_slot_resume`),
      so only a long silence says it will not. The forge is not read.

  Either kind is reclaimed by `StateFs.rm_terminal_artifacts/3`: transcripts archived first,
  then workspace, morgue and pod directory, the state directory last. An unreadable
  `state.json`, or one without `boot_id`, is never reclaimed as stale-epoch.

  A third reclaim starts from the workspaces rather than the states: an **orphan workspace** — a
  `pod_<id>` directory under `<pod root>/.workspaces` or `.workspaces/.morgue`, of a valid id,
  with no state directory of that id in any scope (`pods`, `pipes`, `runs`) and no live pod of
  that id (`sweep_orphan_workspaces/3`). Its workspace, its `.engine/pod_<id>` and its salvage copy
  go (`StateFs.rm_orphan_workspace/2`); its pod directory stays. "No state" is only ever an
  `:enoent` under a readable state root: any other answer, an unreadable `state.json` included,
  keeps the workspace.

  Options for `start_link/1`:
    * `:name` — GenServer name (default this module; `nil` permits unnamed instances).
    * `:interval_ms` — tick period (default 60_000).
    * `:live_fun` — `() -> {:ok, MapSet.t()} | :unavailable`, default Registry pod IDs.
    * `:socks_fun` — same shape, default directories under `PodTmux.sock_base/0`.
    * `:reap_fun` — `(pod_id -> term)`, default `reap/1`.
    * `:gc_fun` — `(live, prev_suspects -> new_suspects)`, default `sweep_disk/2`.
  """

  use GenServer
  require Logger

  alias Fleet.Grace
  alias Fleet.PeriodicCheck
  alias Fleet.Spawner.{BootEpoch, PermanentBoot, PodTmux}
  alias Fleet.Spawner.Pod.{Paths, SessionFiles, StateFs}

  @default_interval_ms 60_000

  # Unlike pre-respawn cleanup, orphan GC may reclaim failed tombstones after grace — a bounded
  # pod's only (see the module doc).
  @terminal_phases ~w(succeeded released killed failed)

  # A stale-epoch pod idle this long is abandoned: a rework after this silence starts afresh.
  @stale_epoch_idle_s 7 * 24 * 3600

  # Only these lifetimes end; `forever` (architect, starfleet...) and anything unknown never do.
  @bounded_lifetimes ~w(one-shot pipe run)

  # Every bucket a pod's state can live in (`Paths.state_fs_path_for/3`).
  @state_scopes ~w(pods pipes runs)

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: PeriodicCheck.start_link(__MODULE__, opts)

  @doc """
  Replays one tick NOW, synchronously — the `:check_now` hook of `PeriodicCheck`. Replies the two
  suspect sets after the pass.
  """
  @spec check_now(GenServer.server()) :: {:ok, %{suspects: MapSet.t(), gc_suspects: MapSet.t()}}
  def check_now(server \\ __MODULE__), do: GenServer.call(server, :check_now)

  @impl true
  def init(opts) do
    state = %{
      interval_ms: Keyword.get(opts, :interval_ms, @default_interval_ms),
      live_fun: Keyword.get(opts, :live_fun, &live_pod_ids/0),
      socks_fun: Keyword.get(opts, :socks_fun, &sock_pod_ids/0),
      reap_fun: Keyword.get(opts, :reap_fun, &reap/1),
      gc_fun: Keyword.get(opts, :gc_fun, &sweep_disk/2),
      suspects: MapSet.new(),
      gc_suspects: MapSet.new()
    }

    _ = PeriodicCheck.schedule(:reap_tick, state.interval_ms)
    {:ok, state}
  end

  @impl true
  def handle_info(:reap_tick, state), do: PeriodicCheck.tick(state, :reap_tick, &do_check/1)
  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def handle_call(:check_now, _from, state),
    do:
      PeriodicCheck.check_now(
        state,
        &do_check/1,
        &{:ok, %{suspects: &1.suspects, gc_suspects: &1.gc_suspects}}
      )

  defp do_check(state) do
    case {state.live_fun.(), state.socks_fun.()} do
      {{:ok, live}, {:ok, socks}} ->
        {to_reap, new_suspects} = reconcile_decision(live, socks, state.suspects)
        Enum.each(to_reap, state.reap_fun)

        new_gc_suspects = state.gc_fun.(live, state.gc_suspects)

        %{state | suspects: new_suspects, gc_suspects: new_gc_suspects}

      {_, :unavailable} ->
        # Same posture as an unavailable Registry: a reconciliation needs BOTH sides. Freeze the
        # grace clocks rather than read an unreadable directory as an empty one.
        Logger.warning(
          "PodWarden: socket base unavailable (#{PodTmux.sock_base()}) — reap tick SKIPPED " <>
            "(no decision without the list of live sockets)"
        )

        state

      {:unavailable, _} ->
        # Unknown is not an empty live set: freeze both grace clocks.
        Logger.warning(
          "PodWarden: Registry unavailable — reap tick SKIPPED (no decision without the list of live pods)"
        )

        state
    end
  end

  @doc """
  Applies two-tick grace to socket ids absent from the live registry.
  """
  @spec reconcile_decision(MapSet.t(), MapSet.t(), MapSet.t()) :: {MapSet.t(), MapSet.t()}
  def reconcile_decision(live, socks, prev_suspects) do
    orphans_now = MapSet.difference(socks, live)
    Grace.two_tick(orphans_now, prev_suspects)
  end

  @doc """
  Selects orphan tombstones — terminal, or stale-epoch (see the module doc) — after two
  consecutive observations.

  Options: `:now` (posix seconds, default the system clock) and `:epoch` (default
  `BootEpoch.id/0`). A tombstone carries `:pod_id`, `:phase`, `:state_dir`, `:pod_dir`; a
  stale-epoch candidate also needs `:boot_id`, `:lifetime` and `:last_active` (posix seconds); a
  `failed` one needs `:lifetime`, and without a bounded one it is no candidate.
  """
  @spec reconcile_pod_dir_gc([map()], MapSet.t(), MapSet.t(), keyword()) ::
          {[map()], MapSet.t()}
  def reconcile_pod_dir_gc(tombstones, live, prev_suspects, opts \\ []) do
    ctx = gc_context(opts)
    candidates = Enum.filter(tombstones, &gc_candidate?(&1, live, ctx))
    candidate_ids = candidates |> Enum.map(& &1.pod_id) |> MapSet.new()
    {confirmed_ids, new_suspects} = Grace.two_tick(candidate_ids, prev_suspects)
    to_gc = Enum.filter(candidates, &MapSet.member?(confirmed_ids, &1.pod_id))
    {to_gc, new_suspects}
  end

  defp gc_context(opts) do
    %{
      now: Keyword.get_lazy(opts, :now, fn -> System.os_time(:second) end),
      epoch: Keyword.get_lazy(opts, :epoch, &BootEpoch.id/0)
    }
  end

  defp gc_candidate?(%{phase: phase, pod_id: pod_id} = tomb, live, ctx) do
    not MapSet.member?(live, pod_id) and
      (reclaimable_terminal?(phase, tomb) or stale_epoch?(tomb, ctx))
  end

  # A failed pod goes only when its lifetime ends: a long-lived one failed is still open.
  defp reclaimable_terminal?("failed", tomb), do: bounded?(Map.get(tomb, :lifetime))
  defp reclaimable_terminal?(phase, _tomb), do: terminal?(phase)

  defp bounded?(lifetime) when lifetime in @bounded_lifetimes, do: true
  defp bounded?(_lifetime), do: false

  # Membership in clause guards only: an `in` in a function body breaks `cover` under OTP 27
  # (erlang/otp#11524, `Fleet.Test.CoverOtp27`).
  defp terminal?(phase) when phase in @terminal_phases, do: true
  defp terminal?(_phase), do: false

  defp stale_epoch?(
         %{boot_id: boot_id, lifetime: lifetime, last_active: last_active},
         %{now: now, epoch: epoch}
       )
       when is_binary(boot_id) and boot_id != "" and lifetime in @bounded_lifetimes and
              is_integer(last_active) do
    boot_id != epoch and now - last_active > @stale_epoch_idle_s
  end

  defp stale_epoch?(_tomb, _ctx), do: false

  @doc """
  Runs one pod-directory GC sweep and returns candidates awaiting confirmation.

  Options: those of `reconcile_pod_dir_gc/4`, plus `:lifetime_fun` — `(cap_profile_name ->
  lifetime_scope | :unknown)`, default a lookup in every installed catalogue — for a pod whose
  state directory (`pods/`) does not say whether it is `one-shot` or `forever`.
  """
  @spec sweep_pod_dir_gc(MapSet.t(), MapSet.t(), keyword()) :: MapSet.t()
  def sweep_pod_dir_gc(live, prev_suspects, opts \\ []) do
    opts = Keyword.put_new_lazy(opts, :epoch, &BootEpoch.id/0)
    lifetime_fun = Keyword.get(opts, :lifetime_fun, &catalogue_lifetime/1)

    {to_gc, new_suspects} =
      reconcile_pod_dir_gc(
        scan_tombstones(opts[:epoch], lifetime_fun),
        live,
        prev_suspects,
        opts
      )

    Enum.each(to_gc, &gc_one/1)
    new_suspects
  end

  @doc """
  The disk sweep of one tick, the default `:gc_fun`: tombstones (`sweep_pod_dir_gc/3`), then
  orphan workspaces (`sweep_orphan_workspaces/3`). Their suspects share one set: a tombstone's by
  its id, an orphan workspace's as `{:orphan, id}`. Options: those of both.
  """
  @spec sweep_disk(MapSet.t(), MapSet.t(), keyword()) :: MapSet.t()
  def sweep_disk(live, prev_suspects, opts \\ []) do
    {orphans, tombs} = Enum.split_with(prev_suspects, &match?({:orphan, _}, &1))
    tomb_suspects = sweep_pod_dir_gc(live, MapSet.new(tombs), opts)

    orphan_suspects =
      sweep_orphan_workspaces(live, MapSet.new(orphans, fn {:orphan, id} -> id end), opts)

    MapSet.union(tomb_suspects, MapSet.new(orphan_suspects, &{:orphan, &1}))
  end

  @doc """
  Runs one orphan-workspace sweep (see the module doc) and returns the ids awaiting confirmation.

  A candidate confirmed by two consecutive observations is checked once more just before its
  removal, which may have waited behind another workspace's long purge: still no state, still no
  live pod. Options: `:live_fun` — the shape of `start_link/1`'s, read for that last check
  (default the Registry); an unavailable answer keeps the workspace.
  """
  @spec sweep_orphan_workspaces(MapSet.t(), MapSet.t(), keyword()) :: MapSet.t()
  def sweep_orphan_workspaces(live, prev_suspects, opts \\ []) do
    live_fun = Keyword.get(opts, :live_fun, &live_pod_ids/0)
    {confirmed, new_suspects} = Grace.two_tick(orphan_workspace_ids(live), prev_suspects)
    Enum.each(confirmed, &gc_orphan(&1, live_fun))
    new_suspects
  end

  defp orphan_workspace_ids(live) do
    case Enum.reject(workspace_pod_ids(), &MapSet.member?(live, &1)) do
      [] -> MapSet.new()
      ids -> stateless_ids(ids)
    end
  rescue
    e ->
      Logger.warning("PodWarden: orphan workspace scan failed (non-blocking): #{inspect(e)}")
      MapSet.new()
  end

  defp stateless_ids(ids) do
    case readable_state_root() do
      {:ok, root} -> ids |> Enum.filter(&stateless?(root, &1)) |> MapSet.new()
      :error -> MapSet.new()
    end
  end

  # The `pod_<id>` directories — never a link — under the workspaces and under their morgue.
  # `.engine`, `.morgue` and any other name are no pod's workspace.
  defp workspace_pod_ids do
    probe = Paths.pod_dir("probe")

    [Fleet.Layout.pod_workspace_home(probe), Fleet.Layout.pod_workspace_morgue_path(probe)]
    |> Enum.map(&Path.dirname/1)
    |> Enum.flat_map(&pod_workspace_ids_in/1)
    |> Enum.uniq()
  end

  defp pod_workspace_ids_in(parent) do
    case File.ls(parent) do
      {:ok, entries} ->
        for "pod_" <> pod_id = name <- entries,
            Fleet.Spawner.valid_pod_id?(pod_id),
            match?({:ok, %File.Stat{type: :directory}}, File.lstat(Path.join(parent, name))),
            do: pod_id

      _ ->
        []
    end
  end

  # A state root that cannot be listed proves nothing about what it holds.
  defp readable_state_root do
    root = Paths.state_fs_root()

    case File.ls(root) do
      {:ok, _} ->
        {:ok, root}

      {:error, reason} ->
        Logger.warning(
          "PodWarden: state root #{root} unreadable (#{inspect(reason)}) — no workspace " <>
            "reclaimed as orphan (no absence proven without it)"
        )

        :error
    end
  end

  # Only `:enoent` proves an absence. A present directory is a state, readable or not; any other
  # answer (a scope that cannot be searched, a scope that is no directory) is a doubt.
  defp stateless?(root, pod_id) do
    Enum.all?(@state_scopes, fn scope ->
      File.lstat(Path.join([root, scope, pod_id])) == {:error, :enoent}
    end)
  end

  defp gc_orphan(pod_id, live_fun) do
    pod_dir = Paths.pod_dir(pod_id)

    if still_orphan?(pod_id, live_fun) do
      Logger.info(
        "PodWarden: orphan workspace GC: pod_#{pod_id} — no state directory in " <>
          "#{Enum.join(@state_scopes, ", ")}, no live pod; freeing " <>
          "#{Fleet.Layout.pod_workspace_home(pod_dir)}, its .engine and its .morgue copy " <>
          "(pod directory kept)"
      )

      # An incomplete removal leaves the workspace to be seen again, after a new grace.
      _ = StateFs.rm_orphan_workspace(pod_dir)
      :ok
    else
      Logger.info(
        "PodWarden: orphan workspace pod_#{pod_id} kept — a live pod or a state of that id " <>
          "appeared before its removal, or neither could be read"
      )
    end
  rescue
    e ->
      Logger.warning(
        "PodWarden: orphan workspace GC pod_#{pod_id} failed (non-blocking): #{inspect(e)}"
      )
  end

  # Read again just before the removal: a pod may have been dispatched under this id since.
  defp still_orphan?(pod_id, live_fun) do
    with {:ok, live} <- live_fun.(),
         false <- MapSet.member?(live, pod_id),
         {:ok, root} <- readable_state_root() do
      stateless?(root, pod_id)
    else
      _ -> false
    end
  end

  defp reap(pod_id) do
    Logger.warning(
      "PodWarden: pod #{pod_id} = persistent orphan (live sock, no GenServer) — reap"
    )

    PodTmux.kill_holder(pod_id)

    # Erase the socket proof only after an explicit absent-session result.
    if PodTmux.confirm_dead?(pod_id) do
      PodTmux.remove_sock_dir(pod_id)
    else
      Logger.error(
        "PodWarden: pod #{pod_id} STILL ALIVE after reap kill — keeping the sock-dir, retry in 2 ticks"
      )
    end

    :ok
  rescue
    e -> Logger.warning("PodWarden: reap #{pod_id} failed (non-blocking): #{inspect(e)}")
  end

  defp gc_one(%{pod_id: pod_id, phase: phase, state_dir: state_dir, pod_dir: pod_dir} = tomb) do
    if terminal?(phase) do
      Logger.info("PodWarden: orphan pod_dir GC: pod_#{pod_id}, freeing #{pod_dir}")
    else
      Logger.info(
        "PodWarden: stale-epoch pod_dir GC: pod_#{pod_id} (phase #{phase}, boot " <>
          "#{tomb.boot_id}, idle since #{DateTime.from_unix!(tomb.last_active)}), freeing #{pod_dir}"
      )
    end

    # Incomplete cleanup remains discoverable and retries next tick.
    _ = StateFs.rm_terminal_artifacts(state_dir, pod_dir)
    :ok
  rescue
    e -> Logger.warning("PodWarden: GC pod_#{pod_id} failed (non-blocking): #{inspect(e)}")
  end

  # Unreadable state has no terminality proof and is not reclaimed.
  defp scan_tombstones(epoch, lifetime_fun) do
    root = Paths.state_fs_root()

    tombs =
      for scope <- subdirs(root),
          pod_id <- subdirs(Path.join(root, scope)),
          # Derive deletion targets only from valid owned pod ids.
          Fleet.Spawner.valid_pod_id?(pod_id),
          tomb = tombstone_for(root, scope, pod_id, epoch),
          not is_nil(tomb),
          do: tomb

    resolve_profile_lifetimes(tombs, lifetime_fun)
  rescue
    e ->
      Logger.warning("PodWarden: tombstone scan failed (non-blocking): #{inspect(e)}")
      []
  end

  defp tombstone_for(root, scope, pod_id, epoch) do
    state_dir = Path.join([root, scope, pod_id])
    state_path = Path.join(state_dir, "state.json")

    with {:ok, json} <- File.read(state_path),
         {:ok, %{"phase" => phase} = snap} when is_binary(phase) <- Jason.decode(json) do
      tomb = %{pod_id: pod_id, phase: phase, state_dir: state_dir, pod_dir: Paths.pod_dir(pod_id)}

      cond do
        phase == "failed" -> Map.put(tomb, :lifetime, lifetime(scope, pod_id, snap))
        terminal?(phase) -> tomb
        true -> Map.merge(tomb, epoch_facts(snap, scope, pod_id, state_path, tomb.pod_dir, epoch))
      end
    else
      _ -> nil
    end
  end

  # Lifetime and age are read only for a previous life's pod: the current one is never a candidate.
  # (A failed pod's lifetime is read whatever its life: `tombstone_for/4`.)
  defp epoch_facts(%{"boot_id" => boot_id} = snap, scope, pod_id, state_path, pod_dir, epoch)
       when is_binary(boot_id) and boot_id != "" and boot_id != epoch do
    %{
      boot_id: boot_id,
      lifetime: lifetime(scope, pod_id, snap),
      last_active: last_active(state_path, pod_dir)
    }
  end

  defp epoch_facts(snap, _scope, _pod_id, _state_path, _pod_dir, _epoch),
    do: %{boot_id: Map.get(snap, "boot_id"), lifetime: :unknown, last_active: nil}

  # `Paths` buckets `pipe` in pipes/ and `run` in runs/; pods/ holds both `one-shot` and
  # `forever`, so there only the profile tells. A permanent is kept whatever its profile says.
  defp lifetime(scope, pod_id, snap) do
    case {PermanentBoot.parse_permanent(pod_id), scope, Map.get(snap, "cap_profile_name")} do
      {{:ok, _role}, _, _} -> "forever"
      {_, "pipes", _} -> "pipe"
      {_, "runs", _} -> "run"
      {_, "pods", name} when is_binary(name) and name != "" -> {:profile, name}
      _ -> :unknown
    end
  end

  # One lookup per profile name and sweep, however many pods share it.
  defp resolve_profile_lifetimes(tombs, lifetime_fun) do
    resolved =
      tombs
      |> Enum.flat_map(fn
        %{lifetime: {:profile, name}} -> [name]
        _ -> []
      end)
      |> Enum.uniq()
      |> Map.new(&{&1, lifetime_fun.(&1)})

    Enum.map(tombs, fn
      %{lifetime: {:profile, name}} = tomb -> %{tomb | lifetime: Map.fetch!(resolved, name)}
      tomb -> tomb
    end)
  end

  # Bounded only when every installed catalogue that defines the name agrees on a bounded
  # lifetime: a project catalogue may declare `forever` under a name the bundled one bounds.
  defp catalogue_lifetime(name) do
    scopes =
      Fleet.Catalogue.installed_roots()
      |> Enum.map(&Fleet.CapProfile.load(name, &1))
      |> Enum.reject(&undefined_there?/1)
      |> Enum.map(fn
        {:ok, profile} -> Fleet.CapProfile.lifetime_scope(profile, nil)
        _error -> :unknown
      end)

    scopes |> Enum.uniq() |> agreed_bounded()
  rescue
    _ -> :unknown
  end

  defp agreed_bounded([scope]) when scope in @bounded_lifetimes, do: scope
  defp agreed_bounded(_none_or_disagreeing), do: :unknown

  defp undefined_there?({:error, :not_found}), do: true
  defp undefined_there?({:error, :catalogue_missing}), do: true
  defp undefined_there?(_result), do: false

  # The newest write of the pod: its state, or a session transcript (written at every turn,
  # where the state is written only at a phase change). nil when the state itself cannot be read.
  defp last_active(state_path, pod_dir) do
    case mtime(state_path) do
      nil ->
        nil

      state_mtime ->
        (SessionFiles.jsonl_paths(pod_dir) ++
           Path.wildcard(Path.join([pod_dir, ".claude", "projects", "*", "*.jsonl.dead"])))
        |> Enum.reduce(state_mtime, fn path, newest -> max(newest, mtime(path) || newest) end)
    end
  end

  defp mtime(path) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} -> mtime
      _ -> nil
    end
  end

  defp subdirs(dir) do
    case File.ls(dir) do
      {:ok, entries} -> Enum.filter(entries, &File.dir?(Path.join(dir, &1)))
      _ -> []
    end
  end

  # Unknown liveness remains distinct from a proven empty live set.
  defp live_pod_ids do
    {:ok,
     Fleet.Spawner.Registry
     |> Registry.select([{{:"$1", :_, :_}, [], [:"$1"]}])
     |> MapSet.new()}
  rescue
    _ -> :unavailable
  end

  # A failed listing is unavailable evidence, not an empty directory.
  defp sock_pod_ids do
    base = PodTmux.sock_base()

    case File.ls(base) do
      {:ok, entries} ->
        {:ok, entries |> Enum.filter(&File.dir?(Path.join(base, &1))) |> MapSet.new()}

      _ ->
        :unavailable
    end
  end
end
