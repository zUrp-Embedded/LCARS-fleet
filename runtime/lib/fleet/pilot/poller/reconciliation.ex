defmodule Fleet.Pilot.Poller.Reconciliation do
  @moduledoc """
  Reconciles two kinds of orphan from one pod snapshot and repo-qualified suspects:
  locked issues/PRs without pulled work, and instance pods with no observed lock
  or active task. Poller owns prior observations and calls this only for regular
  ticks; force_poll can advance observations without a minimum elapsed time.

  Lock ownership requires assigned work, or pending work still AWAITED: an admission whose pod is
  given time to pull it. Pending work protects a pod from reaping; it protects its lock only for
  that wait, so an unpulled admission is still retried.
  Completed work owns neither — but a completion still running (`Fleet.Pilot.CompletionsInFlight`)
  owns its ticket's lock and keeps its pod: its publication reads the pod's workspace. Issue and PR ownership stay separate:
  a producer must not indefinitely protect a dead judge's PR lock.

  The wait for a first pull (awaited_pull?/3). A pending item is awaited while its pod boots
  (`Fleet.Spawner.boot_state?/1`: allocation, projection with its clone, launch) for as long as
  that boot lasts, within a ceiling of 30 min after the enqueue; once the pod is launched, for
  10 min after the later of the enqueue and the launch of its agent (the pod's `launched_at`). A
  pod alive whose agent never pulls (agent dead, kick abandoned) thus has its lock reclaimed —
  and its ticket re-dispatched — at most 10 min after its launch, plus the two-tick confirmation.
  The wait runs from the launch, not the spawn, because a clone can take minutes, and a pod slow
  to answer is not proven unable to pull (the rule `Fleet.Pilot.WakeRecovery` applies to pods).

  Instance references come from PodId; project pods derive their issue from the
  active task, assigned gate evaluations add their resume issue, and an assigned task
  that holds a PR lock (review, rework: `lock_pr` in its metadata) owns that PR — the
  only way a producer owns a PR lock, and only while its rework task is assigned. Repo-qualified
  refs avoid number-only collisions but inherit PodId's lossy slug matching.

  A snapshot error or unknown ownership read preserves prior suspects and prevents
  this pass's destructive work. Exceptions/exits become unknown, but returned shapes
  are not uniformly conservative: pod_pull_state treats unexpected replies as not
  pulled; project-task lookup treats returned errors as no ref. Missing list_active
  or pod_active_issue_id capabilities also supply no refs. No atomic snapshot spans
  these separate broker and forge observations.

  A lock with no live pod is reclaimed at most twice an hour per ticket; past that budget it is
  kept until the hour has passed, so a ticket whose pod dies at each launch is launched twice an
  hour instead of at every tick (act_on_orphan_lock/4). Only the locks this module reclaims are
  paced: a pod alive but never woken has its lock reclaimed at every confirmation once its
  admission is no longer awaited, and a spawn that fails removes its own lock and is dispatched again at the next tick (StepDispatcher.Spawn).

  Confirmed lock-removal errors remain suspect for next-pass retry. Reap outcomes
  are logged but not retained as confirmed suspects; survivors need fresh observation
  grace. The kill primitive belongs to StepDispatcher.Spawn.safe_kill/2.
  """

  alias Fleet.Forge.Payload
  alias Fleet.Grace

  require Logger

  @in_flight Fleet.Labels.in_flight()

  # Assigned work is the shared ownership criterion. Pending admission is active
  # for lifetime purposes but does not prove the executor pulled the mandate.
  @pulled_states [:assigned]

  # How long a pending admission is awaited (moduledoc, awaited_pull?/3). The moduledoc spells
  # these values out: change both together.
  @pull_wait_ms 600_000
  @boot_wait_ms 1_800_000

  # These files cite the ownership rule without calling it. The bidirectional
  # reconciliation.pulled_states_declared contract keeps the dependency list aligned.
  @pulled_states_dependents [
    "lib/fleet/pilot/step_run_consumer/gatekeeper_escalation.ex",
    "lib/fleet/pilot/step_dispatcher/spawn.ex",
    "lib/fleet/task_queue/server.ex"
  ]

  @doc """
  Lists source files that rely on @pulled_states without calling this module.
  The contract checker uses this declaration to keep those reasoning dependencies
  visible at their supplier; runtime reconciliation does not read the list.
  """
  @spec pulled_states_dependents() :: [String.t()]
  def pulled_states_dependents, do: @pulled_states_dependents

  defmodule Seams do
    @moduledoc """
    Dependency bundle rather than the poller's mutable state. The caller resolves
    production defaults. Enforced keys check construction presence, not runtime values.
    """
    @enforce_keys [:forge, :spawner, :task_queue, :repo, :forge_opts]
    defstruct [:forge, :spawner, :task_queue, :repo, :forge_opts]

    @type t :: %__MODULE__{
            # Injected forge client (seam `:forge_client`, prod default `Fleet.Forge.Client`).
            forge: module(),
            # Injected spawner, ALREADY resolved by the caller (seam `:spawner`, prod default `Fleet.Spawner`).
            spawner: module(),
            # Injected broker, ALREADY resolved by the caller (seam `:task_queue`, prod default `Fleet.TaskQueue`).
            task_queue: module(),
            # `owner/name` of the current repo (the lock refs are repo-qualified there).
            repo: String.t(),
            # Forge opts (base_url/token…) passed to the ForgeClient (`remove_label`).
            forge_opts: keyword()
          }
  end

  @doc """
  Acts on current orphans also present in this repo's prior_suspects. Reclaims
  issue/PR locks and reaps quiesced pods, returning new suspects plus failed lock
  reclaims. Ref shapes are {repo, :issue | :pr, number} and {repo, :pod, pod_id}.

  Pass the current repo's subset, not the cross-repo union. Snapshot errors or
  failed ownership reads retain that subset. Other exceptions during effects may
  propagate after partial work; no rollback is performed.
  """
  @spec reconcile(list(map()), list(map()), MapSet.t(), MapSet.t(), Seams.t(), [map()] | :error) ::
          MapSet.t()
  def reconcile(issues, pulls, pr_issue_ids, prior_suspects, %Seams{} = seams, pods) do
    # The caller takes one snapshot per tick, outside its repo loop. Passing the data
    # separately avoids repeated enumeration for ownership, reaping and diagnostics.
    case pods do
      {:error, _reason} ->
        prior_suspects

      pods when is_list(pods) ->
        reconcile_with_pods(issues, pulls, pr_issue_ids, prior_suspects, seams, pods)
    end
  end

  @doc """
  Calls list_pods once for the caller to reuse across repositories. Catches exceptions,
  throws and exits into {:error, reason}; returned values are not validated here.
  With Fleet.Spawner, a pod that does not answer in time (launching) is still listed, from its
  card (`unreachable: true`); what it owns is read from the task queue, as for any pod.
  """
  @spec snapshot_pods(module()) :: [map()] | {:error, term()}
  def snapshot_pods(spawner) do
    spawner.list_pods()
  rescue
    e -> {:error, e}
  catch
    kind, why -> {:error, {kind, why}}
  end

  defp reconcile_with_pods(issues, pulls, pr_issue_ids, prior_suspects, %Seams{} = seams, pods) do
    case live_owned_refs(seams, pods) do
      # Unknown ownership preserves prior suspects without destructive action.
      :error ->
        prior_suspects

      owned ->
        repo = seams.repo

        # Never infer PR ownership from its producer's issue ownership: a delivered
        # producer would hide a dead judge. Completed tasks do not own locks — a completion
        # still RUNNING does (`owned` carries `CompletionsInFlight`), within its ceiling: a lost
        # completion is still not hidden for longer than that.

        issue_orphans =
          for i <- issues,
              n = i["number"],
              locked?(i),
              # an issue with an open PR is in JUDGE phase (lock on the PR side) → not an issue orphan
              not MapSet.member?(pr_issue_ids, n),
              not MapSet.member?(owned, {repo, :issue, n}),
              into: MapSet.new(),
              do: {repo, :issue, n}

        pr_orphans =
          for p <- pulls,
              n = p["number"],
              locked?(p),
              not MapSet.member?(owned, {repo, :pr, n}),
              into: MapSet.new(),
              do: {repo, :pr, n}

        # Tag inverse orphans as {repo, :pod, pod_id} in the same suspect set.
        zombie_pods = quiesced_brick_pods(issues, pulls, seams, pods)

        orphaned_now = issue_orphans |> MapSet.union(pr_orphans) |> MapSet.union(zombie_pods)
        {to_act, new_suspects} = Grace.two_tick(orphaned_now, prior_suspects)
        tidy_budget(repo, orphaned_now)

        # Keep failed lock reclaims confirmed for next-pass retry, and kept locks too: the budget
        # is then re-read at every pass, not every other one. Reap failures instead require
        # re-suspicion and another confirming observation.
        failed_reclaims =
          to_act
          |> Enum.filter(fn
            {_repo, :pod, pod_id} ->
              # Deliberately discard the classified reap result after its log.
              _ = reap_pod(seams, pod_id)
              false

            {_repo, _type, n} = ref ->
              act_on_orphan_lock(seams, ref, n, pods) in [:failed, :held]
          end)
          |> MapSet.new()

        MapSet.union(new_suspects, failed_reclaims)
    end
  end

  # Reap instance IDs only when their reference has no lock in these listings and
  # the broker reports idle. A missing item is also unlocked in this snapshot;
  # project IDs without an instance reference are outside this duty.
  defp quiesced_brick_pods(issues, pulls, %Seams{} = seams, pods) do
    locked_issues = for i <- issues, locked?(i), into: MapSet.new(), do: i["number"]
    locked_prs = for p <- pulls, locked?(p), into: MapSet.new(), do: p["number"]

    pods
    |> Enum.flat_map(&quiesced_pod(&1, seams, locked_issues, locked_prs))
    |> MapSet.new()
  rescue
    _ -> MapSet.new()
  catch
    _, _ -> MapSet.new()
  end

  # Reap on measured idle; active and unknown broker states defer.
  defp quiesced_pod(pod, %Seams{} = seams, locked_issues, locked_prs) do
    pod_id = pod[:pod_id]

    case parse_pod_ref(pod_id, seams.repo) do
      [{repo, phase, n}] ->
        locked? =
          (phase == :issue and MapSet.member?(locked_issues, n)) or
            (phase == :pr and MapSet.member?(locked_prs, n))

        # A pod whose completion is still publishing is not idle: its workspace is being read.
        if locked? or Fleet.Pilot.CompletionsInFlight.pod?(pod_id) or
             pod_task_state(seams.task_queue, pod_id) != :idle,
           do: [],
           else: [{repo, :pod, pod_id}]

      _ ->
        []
    end
  end

  # Log after safe_kill, distinguishing success, already absent and failure.
  # Caller policy re-observes failed reaps rather than retaining confirmation.
  defp reap_pod(%Seams{spawner: spawner, repo: repo}, pod_id) do
    outcome = Fleet.Pilot.StepDispatcher.Spawn.safe_kill(spawner, pod_id)

    case outcome do
      :ok ->
        Logger.info(
          "Poller: reconciliation : pod #{pod_id} QUIESCED on #{repo} " <>
            "(brick unlocked, no active task) → REAPED (a re-dispatch re-spawns fresh)"
        )

      {:error, :not_found} ->
        Logger.info(
          "Poller: reconciliation : pod #{pod_id} QUIESCED on #{repo} — already gone when the " <>
            "kill landed (nothing to do, the duty is satisfied)"
        )

      other ->
        Logger.warning(
          "Poller: reconciliation : pod #{pod_id} QUIESCED on #{repo} but the kill did NOT " <>
            "land (#{inspect(other)}) — NOT reaped; the next tick re-suspects and retries " <>
            "(self-healing, nothing is blocked)"
        )
    end

    outcome
  end

  # Combine pulled pod refs with assigned gate-evaluation resume refs. A gatekeeper
  # can own an issue whose producer is already idle; its task metadata supplies
  # the reference independently of the gatekeeper's pod ID.
  defp live_owned_refs(%Seams{task_queue: tq, repo: repo}, pods) do
    active = active_items(tq)
    holds? = holds_fun(active, pods, DateTime.utc_now())

    # One unknown broker read invalidates the ownership set. Propagate it explicitly;
    # treating :unknown as truthy or as empty would silently change destructive policy.
    pod_refs = Enum.reduce_while(pods, MapSet.new(), &pod_owned_step(&1, &2, tq, repo, holds?))

    case pod_refs do
      :error ->
        :error

      %MapSet{} ->
        pod_refs
        |> MapSet.union(gate_eval_owned_refs(active, repo, holds?))
        |> MapSet.union(pr_lock_owned_refs(active, repo, holds?))
        # A completion still publishing owns its ticket: its task is `:completed`, its work is not.
        |> MapSet.union(Fleet.Pilot.CompletionsInFlight.ticket_refs(repo))
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  # Abort partial ownership accumulation when any read is unknown.
  defp pod_owned_step(pod, acc, tq, repo, holds?) do
    pod_id = pod[:pod_id]

    case pod_pull_state(tq, pod_id) do
      :unknown ->
        {:halt, :error}

      :not_pulled ->
        {:cont, acc}

      :pending ->
        if holds?.(%{pod_id: pod_id, state: :pending}),
          do: owned_step(pod_id, repo, tq, acc),
          else: {:cont, acc}

      :pulled ->
        owned_step(pod_id, repo, tq, acc)
    end
  end

  defp owned_step(pod_id, repo, tq, acc) do
    case owned_refs_for_pod(pod_id, repo, tq) do
      :unknown -> {:halt, :error}
      {:ok, refs} -> {:cont, MapSet.union(acc, MapSet.new(refs))}
    end
  end

  # The broker's active items, read once per pass for every ownership reader. A missing
  # list_active capability supplies none; an exception/exit makes the whole read unknown.
  defp active_items(tq) do
    if Fleet.Opts.exported?(tq, :list_active, 0), do: tq.list_active(), else: []
  end

  # Whether an active item holds its lock: pulled, or pending and still awaited. A pending item is
  # judged on the broker's item for its pod (its enqueue instant) and on its pod in this snapshot
  # (its phase, the launch of its agent); a pod absent from the snapshot awaits nothing.
  defp holds_fun(active, pods, now) do
    pods_by_id = Map.new(pods, &{&1[:pod_id], &1})

    pending_since =
      for item <- active,
          Map.get(item, :state) == :pending,
          is_binary(Map.get(item, :pod_id)),
          into: %{},
          do: {item.pod_id, Map.get(item, :enqueued_at)}

    fn item ->
      case Map.get(item, :state) do
        state when state in @pulled_states ->
          true

        :pending ->
          pod_id = Map.get(item, :pod_id)
          awaited_pull?(Map.get(pods_by_id, pod_id), Map.get(pending_since, pod_id), now)

        _ ->
          false
      end
    end
  end

  # The wait for a first pull, written in the moduledoc. Booting, the wait does not depend on the
  # clone's length, only on the boot ceiling; launched, it runs from the later of the enqueue and
  # the launch. A pod that says neither its phase nor its launch is waited for from the enqueue.
  # No enqueue instant, no wait: the admission is not proven young.
  defp awaited_pull?(%{} = pod, %DateTime{} = enqueued_at, now) do
    cond do
      Fleet.Spawner.boot_state?(pod[:phase]) ->
        age_ms(enqueued_at, now) < @boot_wait_ms

      match?(%DateTime{}, pod[:launched_at]) ->
        age_ms(latest(enqueued_at, pod[:launched_at]), now) < @pull_wait_ms

      true ->
        age_ms(enqueued_at, now) < @pull_wait_ms
    end
  end

  defp awaited_pull?(_pod, _enqueued_at, _now), do: false

  defp age_ms(since, now), do: DateTime.diff(now, since, :millisecond)

  defp latest(a, b), do: if(DateTime.compare(a, b) == :lt, do: b, else: a)

  # Assigned evaluations own their metadata's repo/issue; pending evaluations only while awaited.
  # A delayed evaluation is then reclaimed, rather than masking an unpulled mandate
  # indefinitely. Missing list_active capability supplies no refs.
  defp gate_eval_owned_refs(active, repo, holds?) do
    for %{metadata: meta} = item <- active,
        holds?.(item),
        meta["gate_eval"] == true,
        Payload.repository_full_name(meta["resume_payload"]) == repo,
        n = meta["resume_n"],
        is_integer(n),
        into: MapSet.new(),
        do: {repo, :issue, n}
  end

  # An ASSIGNED task that holds a PR lock owns it, whatever its pod is named: a producer reworking
  # its PR runs as `…-issue-<n>-<role>` while the lock sits on the PR. Only the assigned task counts,
  # or the pending one still awaited — a producer that already delivered holds nothing, so it cannot
  # hide a dead judge.
  defp pr_lock_owned_refs(active, repo, holds?) do
    for %{metadata: meta} = item <- active,
        holds?.(item),
        meta["repo"] == repo,
        n = meta["lock_pr"],
        is_integer(n),
        into: MapSet.new(),
        do: {repo, :pr, n}
  end

  # Instance IDs carry their reference; project IDs need the active task's issue ID.
  defp owned_refs_for_pod(pod_id, repo, tq) do
    case parse_pod_ref(pod_id, repo) do
      [] -> project_pod_owned_refs(pod_id, repo, tq)
      refs -> {:ok, refs}
    end
  end

  # Prefix-scoped project ownership comes from the active issue ID. Missing capability,
  # returned errors and unparseable IDs yield no refs; exceptions/exits yield unknown.
  defp project_pod_owned_refs(pod_id, repo, tq) do
    with true <- String.starts_with?(pod_id, Fleet.PodId.scope_prefix(repo)),
         true <- Fleet.Opts.exported?(tq, :pod_active_issue_id, 1),
         {:ok, issue_id} when is_binary(issue_id) <- tq.pod_active_issue_id(pod_id),
         {:ok, n} <- Fleet.Pilot.IssueId.parse(issue_id) do
      {:ok, [{repo, :issue, n}]}
    else
      _ -> {:ok, []}
    end
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end

  # For reaping, pending and assigned are active; terminal/nil states are idle.
  # Unexpected replies and exceptions/exits are unknown, so a broker outage does
  # not authorize killing a possibly working pod.
  @spec pod_task_state(module(), term()) :: :active | :idle | :unknown
  defp pod_task_state(tq, pod_id) when is_binary(pod_id) do
    case tq.pod_status(pod_id) do
      {:ok, state} -> if Fleet.TaskQueue.WorkItem.active?(state), do: :active, else: :idle
      # A seam that does not honour the `{:ok, _}` contract tells us nothing — not "idle".
      _ -> :unknown
    end
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end

  # For lock ownership only assigned counts as pulled. Pending remains active for
  # reaping, and holds its lock only while awaited (holds_fun/3). Exceptions/exits yield unknown;
  # unexpected returned replies and non-binary IDs count as not pulled.
  defp pod_pull_state(tq, pod_id) when is_binary(pod_id) do
    case tq.pod_status(pod_id) do
      {:ok, state} when state in @pulled_states -> :pulled
      {:ok, :pending} -> :pending
      _ -> :not_pulled
    end
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end

  defp pod_pull_state(_tq, _), do: :not_pulled

  # Dress PodId's parsed reference with repo scope; slug matching is not independent
  # proof of repository identity.
  defp parse_pod_ref(pod_id, repo) when is_binary(pod_id) and is_binary(repo) do
    case Fleet.PodId.parse_ref(pod_id, repo) do
      {:ok, {phase, n}} -> [{repo, phase, n}]
      :error -> []
    end
  end

  defp parse_pod_ref(_, _), do: []

  defp locked?(item) do
    @in_flight in Payload.label_names(item)
  end

  # Matches instance IDs by number, without distinguishing issue/PR phase or project-task
  # ownership: weaker evidence than its wording. `:dead` means only « no instance pod of that
  # number in the listing » — a pod too slow to answer it, or a judge already released while
  # its verdict is ingested, read the same. The budget below therefore DELAYS, it never parks.
  defp lock_liveness(%Seams{repo: repo}, number, pods) do
    live_for_ref =
      pods
      |> Enum.filter(fn pod ->
        parse_pod_ref(pod[:pod_id], repo)
        |> Enum.any?(fn {_repo, _type, n} -> n == number end)
      end)

    if live_for_ref == [], do: :dead, else: :alive
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end

  defp diagnosis(:dead), do: "no live pod (dead/reaped)"

  defp diagnosis(:alive),
    do:
      "pod ALIVE but idle — no pulled task, none awaited (parked wake past its wait, or " <>
        "completed without publish)"

  defp diagnosis(:unknown), do: "pod state UNKNOWN (enumeration failed)"

  # ── LE BUDGET DE REPRISE, PAR TICKET. Beta, 2026-10-04 : le juge de basilisk PR #402 mourait au
  # lancement (un nom de fichier trop long, toujours le même) ; chaque reprise de son verrou orphelin
  # le relançait — 165 fois en quatre heures. La récurrence du registre d'incidents ne peut pas
  # tenir ce compte : elle est par rôle (les numéros y sont normalisés) et sans fenêtre.
  #
  # Un verrou sans pod vivant est repris au plus @reclaim_budget fois par @reclaim_window_ms ;
  # au-delà il est GARDÉ jusqu'à ce que la plus ancienne reprise ait une heure : un ticket dont le
  # pod meurt à chaque lancement est relancé deux fois l'heure au lieu d'une fois par minute, et le
  # journal dit quand, et comment le relancer tout de suite. Pas un parc définitif : `:dead` se lit
  # aussi sur des tickets sains (cf. lock_liveness/3), qu'une garde sans fin bloquerait jusqu'à une
  # main humaine. Le verrou gardé est sur la forge ; le compte vit dans le processus du poller (le
  # même idiome que ses drapeaux de journal), un redémarrage rend au ticket son budget, pas
  # davantage. Un pod VIVANT n'entame pas le budget.
  @reclaim_budget 2
  @reclaim_window_ms 3_600_000

  defp act_on_orphan_lock(%Seams{} = seams, ref, number, pods) do
    liveness = lock_liveness(seams, number, pods)
    now = System.monotonic_time(:millisecond)
    recent = recent_reclaims(ref, now)

    if liveness == :dead and length(recent) >= @reclaim_budget do
      hold_lock(seams, ref, number, Enum.min(recent) + @reclaim_window_ms - now)
    else
      result = reclaim_lock(seams, number, diagnosis(liveness))
      Process.delete({__MODULE__, :held, ref})

      if result == :ok and liveness == :dead,
        do: Process.put({__MODULE__, :reclaims, ref}, [now | recent])

      result
    end
  end

  defp recent_reclaims(ref, now) do
    {__MODULE__, :reclaims, ref}
    |> Process.get([])
    |> Enum.filter(&(now - &1 < @reclaim_window_ms))
  end

  # Said once per hold: the kept lock is orphaned again at every pass until it is released.
  defp hold_lock(%Seams{repo: repo}, ref, number, wait_ms) do
    unless Process.get({__MODULE__, :held, ref}) do
      Process.put({__MODULE__, :held, ref}, true)

      Logger.warning(
        "Poller: reconciliation : lock #{@in_flight} on #{repo}##{number} KEPT — " <>
          "#{@reclaim_budget} reclaims with no live pod within the hour: #{repo}##{number} is " <>
          "re-dispatched in about #{div(wait_ms, 60_000) + 1} min, not at every tick. " <>
          "A pod that fails at each launch has its failure in this log. Remove " <>
          "`#{@in_flight}` from #{repo}##{number} to re-dispatch it now."
      )
    end

    :held
  end

  # For this repo: a hold whose lock is gone (released by hand, the ticket closed) is forgotten,
  # so the next one is said again; reclaims older than the window are dropped.
  defp tidy_budget(repo, orphaned_now) do
    now = System.monotonic_time(:millisecond)

    for {__MODULE__, _kind, {^repo, _type, _n}} = key <- Process.get_keys(),
        do: tidy_key(key, orphaned_now, now)

    :ok
  end

  defp tidy_key({__MODULE__, :held, ref} = key, orphaned_now, _now) do
    unless MapSet.member?(orphaned_now, ref), do: Process.delete(key)
  end

  defp tidy_key({__MODULE__, :reclaims, ref} = key, _orphaned_now, now) do
    case recent_reclaims(ref, now) do
      [] -> Process.delete(key)
      recent -> Process.put(key, recent)
    end
  end

  defp tidy_key(_key, _orphaned_now, _now), do: :ok

  defp reclaim_lock(%Seams{forge: forge, repo: repo, forge_opts: forge_opts}, number, diagnosis) do
    # Announce intent before the write, not a completed reclaim.
    Logger.warning(
      "Poller: reconciliation : lock #{@in_flight} ORPHAN on " <>
        "#{repo}##{number} (#{diagnosis}) → reclaiming (re-dispatch on next tick)"
    )

    # Attempt stopwatch stop with raw forge identity. It may not stop the role's
    # per-user timer. Returned failures are ignored; exceptions can prevent the
    # following label removal.
    _ = forge.stop_stopwatch(repo, number, forge_opts)

    # Returned removal errors retain confirmation for next-pass retry. Other return
    # shapes are accepted as success; exceptions propagate.
    case forge.remove_label(repo, number, @in_flight, forge_opts) do
      {:error, reason} ->
        Logger.error(
          "Poller: reconciliation : reclaim of #{repo}##{number} FAILED — #{@in_flight} NOT removed " <>
            "(#{inspect(reason)}) — lock persists, kept suspect, retry next tick"
        )

        :failed

      _ ->
        :ok
    end
  end
end
