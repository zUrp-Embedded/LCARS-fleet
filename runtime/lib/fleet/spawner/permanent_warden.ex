defmodule Fleet.Spawner.PermanentWarden do
  @moduledoc """
  Schedules permanent-pod respawns through `PermanentBoot.respawn/2`.

  Handles `pod.failed` events and periodically compares expected roles with
  live pods from `Fleet.Spawner.list_pods/0` (a launching one included, from its card), covering
  missed failure events.
  Both paths share one pending timer and a retry counter per role.

  Immediate spawn failures retry up to five attempts with capped exponential
  backoff. The life of a pod is measured from what the warden saw of it: from its
  accepted launch, or from the first reconciliation that saw it alive (a pod somebody
  else launched), to its `pod.failed`, or to the last reconciliation that saw it alive —
  never the time elapsed since a launch (beta, 2026-10-05: a pod refused at every launch
  for its credentials reopened a full cycle at every reconciliation, its HALT never
  held). A death after such a life of at least `:min_uptime_ms` resets the counter, and
  so does a reconciliation that sees the pod alive past it.

  A reconciliation that finds the role missing proves no life it did not see: after
  launches that all failed, or after a death already counted, an exhausted cycle stays
  HALTED. A `pod.failed` while no pod of the role is known comes from a pod somebody
  else launched, and opens a new cycle — unless a pod's death was already counted since
  the last launch attempt (it is that death's own). A reconciliation skips a role whose respawn is
  pending: the pod it may still list is the one being torn down. Lives are tracked per
  role, not per pod: a `pod.failed` lost on the lossy bus, then a relaunch by another
  launcher before the next tick, is read as one life. A pod that ends without a
  `pod.failed` is judged by its sightings alone, so a life up to about two ticks may
  count as short. Out of a HALT: the role seen alive past `:min_uptime_ms` (repaired and
  relaunched by somebody), a `pod.failed` of such a pod, or `fleet restart`.
  A drain refusal is not an attempt: it schedules no retry and changes no count.

  A death for the pods' login (`pod.failed` with reason `credentials_invalid`) while that login is
  still refused is not an attempt either: the role WAITS for the login, relaunched by nobody (a
  launch could only be refused again), and the first reconciliation that finds the login valid
  again opens it a fresh cycle. The HALT is untouched for every other cause, and for a refusal
  whose login reads valid when the death is handled: that one is counted, so a pod refused while
  the warden reads the login as valid still ends HALTED instead of relaunching at every tick.

  Options:
    * `:subscribe` — subscribe to the Bus (default true).
    * `:respawn_fun` — `(role) -> {:ok, pod_id} | {:error, reason}`;
      defaults to `PermanentBoot.respawn/1`.
    * `:backoff_base_ms` — default 5_000; delay is capped at 600_000 ms.
    * `:min_uptime_ms` — default 60_000.
    * `:reconcile_ms` — default 60_000; `nil` disables the tick.
    * `:expected_roles_fun` / `:live_roles_fun` — zero-arity role-list providers.
    * `:reconcile_enabled_fun` — zero-arity predicate, defaulting to permanent boot
      enabled and fleet not quiescing. This gates reconciliation, not failure events.
    * `:login_ok_fun` — zero-arity predicate: is the sandboxed pods' login valid? Defaults to
      the spawn gate's reading of it (`Pod.LaunchEnv.claude_login_status/0`).

  The domain supervisor starts this process when `:spawner_start_permanent_warden`
  is enabled (default true; disabled in test configuration).
  """

  use GenServer

  require Logger

  alias Fleet.EventRouter.Bus
  alias Fleet.Spawner.PermanentBoot

  @max_attempts 5
  @max_delay_ms 600_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(opts) do
    if Keyword.get(opts, :subscribe, true), do: :ok = Bus.subscribe()
    respawn_fun = Keyword.get(opts, :respawn_fun, &PermanentBoot.respawn/1)
    base = Keyword.get(opts, :backoff_base_ms, 5_000)
    min_uptime = Keyword.get(opts, :min_uptime_ms, 60_000)
    reconcile_ms = Keyword.get(opts, :reconcile_ms, 60_000)

    state = %{
      respawn_fun: respawn_fun,
      base: base,
      min_uptime: min_uptime,
      reconcile_ms: reconcile_ms,
      expected_roles_fun: Keyword.get(opts, :expected_roles_fun, &default_expected_roles/0),
      live_roles_fun: Keyword.get(opts, :live_roles_fun, &default_live_roles/0),
      reconcile_enabled_fun:
        Keyword.get(opts, :reconcile_enabled_fun, &default_reconcile_enabled?/0),
      login_ok_fun: Keyword.get(opts, :login_ok_fun, &default_login_ok?/0),
      # role => consecutive attempts
      attempts: %{},
      # role => monotonic ms the CURRENT pod is known alive since: its accepted launch, or the
      # first reconciliation that saw it
      alive_since: %{},
      # role => monotonic ms of the last reconciliation that saw the current pod alive
      last_seen: %{},
      # roles whose pod's death was counted, with no respawn attempted and no pod seen since
      dead: MapSet.new(),
      # roles whose HALT was logged — said once, not at every reconciliation
      halted: MapSet.new(),
      # One pending timer per role deduplicates bursts of failure events.
      pending: MapSet.new(),
      # roles dead for the pods' login, waiting for it: no launch, no count, until it is valid
      awaiting_login: MapSet.new()
    }

    :ok = schedule_reconcile(reconcile_ms)

    {:ok, state}
  end

  @impl true
  def handle_info(
        %Fleet.Event{
          source: :spawner,
          type: :"pod.failed",
          payload: %{"pod_id" => pod_id} = payload
        },
        state
      )
      when is_binary(pod_id) do
    case PermanentBoot.parse_permanent(pod_id) do
      :not_permanent ->
        {:noreply, state}

      {:ok, role} ->
        if Map.get(payload, "reason") == "credentials_invalid" and not login_ok?(state),
          do: await_login(role, state),
          else: handle_permanent_death(role, state, :event)
    end
  end

  def handle_info({:respawn, role}, state) do
    state = %{state | pending: MapSet.delete(state.pending, role)}

    result =
      try do
        state.respawn_fun.(role)
      rescue
        e -> {:error, {:respawn_raised, Exception.message(e)}}
      catch
        # An exit (a supervisor restarting under us) or a throw is a failed attempt too, never a
        # crash of the warden: that would forget every budget and every HALT.
        kind, reason -> {:error, {:respawn_raised, {kind, reason}}}
      end

    # Past an attempt, a pod.failed can no longer be the counted death's own.
    state =
      case result do
        {:error, {_role, :fleet_quiescing}} -> state
        _attempted -> %{state | dead: MapSet.delete(state.dead, role)}
      end

    case result do
      {:ok, pod_id} ->
        Logger.info("PermanentWarden: permanent #{role} respawned (#{pod_id})")

        now = System.monotonic_time(:millisecond)

        {:noreply,
         %{
           state
           | alive_since: Map.put(state.alive_since, role, now),
             last_seen: Map.delete(state.last_seen, role)
         }}

      {:error, {_role, :fleet_quiescing}} ->
        Logger.info(
          "PermanentWarden: respawn #{role} refused by the drain (fleet quiescing) — not an " <>
            "attempt, nothing to retry: the node is stopping"
        )

        {:noreply, state}

      {:error, reason} ->
        # Spawn failure emits no pod.failed, so re-arm the shared cycle here.
        attempt = Map.get(state.attempts, role, 1)

        if attempt < @max_attempts do
          delay = backoff_delay(attempt, state.base)

          Logger.warning(
            "PermanentWarden: respawn #{role} FAILED (#{inspect(reason)}) → retry in " <>
              "#{div(delay, 1000)}s (attempt #{attempt + 1}/#{@max_attempts})"
          )

          Process.send_after(self(), {:respawn, role}, delay)

          {:noreply,
           %{
             state
             | attempts: Map.put(state.attempts, role, attempt + 1),
               pending: MapSet.put(state.pending, role)
           }}
        else
          Logger.error(
            "PermanentWarden: respawn #{role} — #{@max_attempts} consecutive failures, HALT " <>
              "(sysadmin issue already opened by the incident rail; once repaired, " <>
              "`fleet restart` brings it back)"
          )

          {:noreply, %{state | halted: MapSet.put(state.halted, role)}}
        end
    end
  end

  def handle_info(:reconcile, state) do
    :ok = schedule_reconcile(state.reconcile_ms)

    if state.reconcile_enabled_fun.() do
      state = maybe_end_login_wait(state)
      {missing, alive} = reconcile_view(state)
      state = Enum.reduce(alive, state, &note_alive/2)

      {:noreply, Enum.reduce(missing, state, &reconcile_missing/2)}
    else
      {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # {expected roles missing, expected roles alive}, a role whose respawn is pending, or that waits
  # for the login, left out of both. Unknown desired/live state schedules nothing.
  defp reconcile_view(state) do
    expected =
      state.expected_roles_fun.()
      |> MapSet.new()
      |> MapSet.difference(state.pending)
      |> MapSet.difference(state.awaiting_login)

    live = MapSet.new(state.live_roles_fun.())

    {expected |> MapSet.difference(live) |> MapSet.to_list(),
     expected |> MapSet.intersection(live) |> MapSet.to_list()}
  rescue
    e ->
      Logger.warning(
        "PermanentWarden: reconciliation enumeration failed (#{inspect(e)}) — nothing respawned this tick"
      )

      {[], []}
  catch
    _, _ -> {[], []}
  end

  # The current pod seen alive: the first sighting dates it (a pod somebody else launched, or
  # the one being torn down after a counted death — either way, only a life SEEN to last counts);
  # alive past min-uptime, the role is sound and its budget starts over, a HALT included.
  defp note_alive(role, state) do
    now = System.monotonic_time(:millisecond)
    state = %{state | last_seen: Map.put(state.last_seen, role, now)}

    case Map.fetch(state.alive_since, role) do
      :error ->
        %{state | alive_since: Map.put(state.alive_since, role, now)}

      {:ok, since} when now - since >= state.min_uptime ->
        %{
          state
          | attempts: Map.delete(state.attempts, role),
            dead: MapSet.delete(state.dead, role),
            halted: MapSet.delete(state.halted, role)
        }

      {:ok, _young} ->
        state
    end
  end

  defp reconcile_missing(role, state) do
    {:noreply, new_state} = handle_permanent_death(role, state, :reconcile)
    new_state
  end

  defp default_expected_roles, do: PermanentBoot.expected_permanent_roles()

  defp schedule_reconcile(ms) when is_integer(ms) do
    _ = Process.send_after(self(), :reconcile, ms)
    :ok
  end

  defp schedule_reconcile(_), do: :ok

  defp default_live_roles do
    Fleet.Spawner.list_pods()
    |> Enum.flat_map(fn pod ->
      case PermanentBoot.parse_permanent(pod[:pod_id] || "") do
        {:ok, role} -> [role]
        :not_permanent -> []
      end
    end)
  end

  # A role dead for the pods' login: its death is known (no pod of it any more), nothing is launched
  # and nothing counted — the cycle that follows the login's return starts from zero. A death while
  # a respawn is pending stays deduped, as any other.
  defp await_login(role, state) do
    if MapSet.member?(state.pending, role) do
      {:noreply, state}
    else
      unless MapSet.member?(state.awaiting_login, role) do
        Logger.warning(
          "PermanentWarden: permanent #{role} refused for the pods' login, still refused → " <>
            "WAITING for it (no relaunch, no attempt counted); relaunched at the first " <>
            "reconciliation that finds it valid"
        )
      end

      {:noreply,
       %{
         state
         | alive_since: Map.delete(state.alive_since, role),
           last_seen: Map.delete(state.last_seen, role),
           dead: MapSet.put(state.dead, role),
           attempts: Map.delete(state.attempts, role),
           halted: MapSet.delete(state.halted, role),
           awaiting_login: MapSet.put(state.awaiting_login, role)
       }}
    end
  end

  # The login is back: the waiting roles leave the wait with a fresh budget, and this very
  # reconciliation finds them missing and relaunches them.
  defp maybe_end_login_wait(state) do
    if MapSet.size(state.awaiting_login) > 0 and login_ok?(state) do
      Logger.info(
        "PermanentWarden: the pods' login is valid again → relaunching " <>
          Enum.join(state.awaiting_login, ", ")
      )

      %{
        state
        | attempts: Map.drop(state.attempts, MapSet.to_list(state.awaiting_login)),
          awaiting_login: MapSet.new()
      }
    else
      state
    end
  end

  # An unreadable answer is a refused login: the wait goes on, it never relaunches on a guess.
  defp login_ok?(state) do
    state.login_ok_fun.() == true
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp default_login_ok? do
    match?(%{status: :logged_in}, Fleet.Spawner.Pod.LaunchEnv.claude_login_status())
  end

  defp default_reconcile_enabled? do
    PermanentBoot.auto_boot_enabled?() and not Fleet.Shutdown.Quiesce.quiescing?()
  end

  defp handle_permanent_death(role, state, source) do
    if MapSet.member?(state.pending, role) do
      Logger.debug("PermanentWarden: #{role} death while a respawn is already pending → deduped")
      {:noreply, state}
    else
      do_handle_permanent_death(role, state, source)
    end
  end

  defp do_handle_permanent_death(role, state, source) do
    raw_count = Map.get(state.attempts, role, 0)
    count = if lived?(role, state, source), do: 0, else: raw_count
    # A death is counted when a pod died: its event, or a known pod gone missing. A role missing
    # with no pod known (its launches failed) is no death of anybody.
    a_pod_died = source == :event or Map.has_key?(state.alive_since, role)

    # No pod of the role is known any more; a death judged here is no longer a wait for the login.
    state = %{
      state
      | alive_since: Map.delete(state.alive_since, role),
        last_seen: Map.delete(state.last_seen, role),
        dead: if(a_pod_died, do: MapSet.put(state.dead, role), else: state.dead),
        awaiting_login: MapSet.delete(state.awaiting_login, role)
    }

    if count < @max_attempts do
      if source == :reconcile do
        Logger.warning(
          "PermanentWarden: permanent #{role} MISSING at reconciliation (no pod.failed seen — " <>
            "sub-tree restart? lost event?) → respawn"
        )
      end

      if raw_count >= @max_attempts do
        Logger.warning(
          "PermanentWarden: permanent #{role} died AFTER HALT (external repair detected) → " <>
            "new respawn cycle"
        )
      end

      delay = backoff_delay(count, state.base)

      Logger.warning(
        "PermanentWarden: permanent #{role} dead → respawn in #{div(delay, 1000)}s " <>
          "(attempt #{count + 1}/#{@max_attempts})"
      )

      Process.send_after(self(), {:respawn, role}, delay)

      {:noreply,
       %{
         state
         | attempts: Map.put(state.attempts, role, count + 1),
           halted: MapSet.delete(state.halted, role),
           pending: MapSet.put(state.pending, role)
       }}
    else
      if MapSet.member?(state.halted, role) do
        Logger.debug("PermanentWarden: permanent #{role} still HALTED")
        {:noreply, state}
      else
        Logger.error(
          "PermanentWarden: permanent #{role} lived under #{div(state.min_uptime, 1000)}s " <>
            "at each of #{@max_attempts} attempts — HALT (sysadmin issue already opened by " <>
            "the incident rail; once repaired, `fleet restart` brings it back)"
        )

        {:noreply, %{state | halted: MapSet.put(state.halted, role)}}
      end
    end
  end

  # Did the pod that just died live min-uptime? Only what the warden saw of it counts.
  defp lived?(role, state, source) do
    now = System.monotonic_time(:millisecond)

    case {source, Map.fetch(state.alive_since, role)} do
      # its pod.failed: from its launch (or first sighting) to now
      {:event, {:ok, since}} ->
        now - since >= state.min_uptime

      # missing at a tick: from its launch (or first sighting) to the last tick that saw it
      {:reconcile, {:ok, since}} ->
        case Map.fetch(state.last_seen, role) do
          {:ok, seen} -> seen - since >= state.min_uptime
          :error -> false
        end

      # a pod.failed while no pod is known: a pod somebody else launched, unless this death
      # was already counted
      {:event, :error} ->
        not MapSet.member?(state.dead, role)

      # missing, no pod known: no life to prove
      {:reconcile, :error} ->
        false
    end
  end

  @doc "Capped exponential backoff: base * 2^attempt, cap #{@max_delay_ms} ms. Pure (testable)."
  @spec backoff_delay(non_neg_integer(), pos_integer()) :: pos_integer()
  def backoff_delay(attempt, base_ms)
      when is_integer(attempt) and attempt >= 0 and is_integer(base_ms) and base_ms > 0 do
    import Bitwise, only: [<<<: 2]
    min(base_ms * (1 <<< min(attempt, 20)), @max_delay_ms)
  end
end
