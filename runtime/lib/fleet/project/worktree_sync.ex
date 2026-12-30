defmodule Fleet.Project.WorktreeSync do
  @moduledoc """
  Serializes the work on each face, face by face: one GenServer instance keeps a queue per face
  directory and runs its head in a supervised task, so two operations on the same face never run
  together (the code face's alignment and its issue-ref fetches, a writer face's alignments), and
  a face whose following takes minutes delays no other face, nor a call about another project. A
  writer face is also held by its own lock (`with_writer_face/3`), whichever process aligns or
  publishes it. A refresh asked for a face that already has one waiting is dropped: the waiting
  one will read the forge after the running one ends. The server itself runs no Git; it keeps
  the per-episode state below and applies each task's result to it, in the order they end.
  Code alignment fetches then refuses visible dirty state before resetting to
  origin/main. Ops and workshop merge the forge's head (autostash) to keep local commits: they
  are never replayed, the fleet does not rewrite history in its daily work.

  This is not a lock against humans, OpsObjectSync or other server instances.
  Status checks and Git mutations can race with external writers. A clean code
  tree can still contain local commits that reset removes from the current branch.
  Ignored files and changes hidden by Git settings are not protected by porcelain status.

  A request schedules no retry of its own: convergence comes from the poller's regular tick,
  which casts `refresh/3` for the writer faces and `refresh_code/2` for the code face. Cast
  results are discarded after logging; calls return operation results subject to their timeout.

  ⚠ A REFUSED CODE FACE IS NOT HARMLESS. A code face with visible dirt is never aligned (nor
  cleaned: no reset, no stash, no clean — what lies there may exist nowhere else), and what reads
  it then reads a stale tree: the reference face copied into the workshop's pods
  (`Fleet.Spawner.Pod.LaunchSpec`), the project's declaration `.lcars.json`
  (`Fleet.Project.Declaration`), the provenance wall at merge. So the refusal is a state, « face
  figée », kept here in memory (`code_frozen`): its entry and its exit each emit one event
  (`code_face.frozen`, `code_face.thawed`) that `Fleet.Pilot.ArchFeed` writes into the project
  architect's feed. Every tick in between retries, silently. A restart forgets the state: the
  first refusal after it is announced again.

  ⚠ A WRITER FACE ALSO MOVES WITHOUT A MERGE. The deck's deposit door commits into the
  workshop face through the forge's content API: no PR, so no merge-triggered sync ever
  brings the file down, and the architect's next publication is rejected (seen on a bench,
  2026-09-23: the push was refused as `stale info` until the face caught up).
  `refresh/3` (cast by the poller each regular tick) and `align_before_push/4` (called by
  the architect's own writers) cover that: both read the forge's head first and touch the
  face only when it is behind.

  THE WORKSHOP FACE IS WRITTEN BY A POD (mounted read-write in the architect's): its `.git` is the
  pod's. This module's alignment of a writer face runs every Git command in the sandbox of
  `Fleet.PodRepo.FaceGit`, which sees only that face, without network or token; the ops face,
  which no pod mounts, takes the same path (one aligner for both). The forge is read by the engine
  alone, at the project's configured address (`Fleet.Project.Onboard.repo_url/2`, never the face's
  `origin`): its head without any repository, its objects into the engine's lasting copy for that
  face, which the sandbox fetches from, only when the face lacks them. The code face is the human's own working tree, which no pod
  writes: its aligner runs Git there directly.
  """

  use GenServer

  require Logger

  alias Fleet.Layout
  alias Fleet.PodRepo.{FaceGit, Fetch}
  alias Fleet.Project.GitOps
  alias Fleet.Project.WorkshopDeposits

  @code_root Layout.code_root()

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Casts an alignment request; :ok acknowledges sending, not successful alignment.
  Unknown face branches return an internal error; clones without a .git directory
  are skipped (including linked worktrees whose .git is a file).
  """
  @spec sync(GenServer.server(), String.t(), String.t()) :: :ok
  def sync(server \\ __MODULE__, repo, branch), do: GenServer.cast(server, {:sync, repo, branch})

  @doc """
  SYNCHRONOUS variant (blocking usage / tests): aligns `repo`'s face worktree, returns the git
  result. Its 60 s budget fits the code face; a writer face that must fetch from the forge can take
  longer (the forge's read and the merge have 120 s each), and a call queued behind such an
  alignment OF THE SAME FACE can then exit on its timeout while the work goes on. Another face, or
  another project, does not wait for it.
  """
  @spec sync_now(GenServer.server(), String.t(), String.t()) :: :ok | {:error, term()}
  def sync_now(server \\ __MODULE__, repo, branch),
    do: GenServer.call(server, {:sync, repo, branch}, 60_000)

  @doc """
  Casts a CHEAP realignment of a writer face (workshop, ops): the forge's head is read with
  `ls-remote`, and the face is touched only when that head is not already in its HEAD (merged,
  and fetched first when the face lacks it). A face that has everything is left untouched — the
  architect edits it live, and an autostash every tick would race its editor. A face held by a
  publication (`with_writer_face/3`) is skipped until the next tick. A code branch is refused: its
  aligner resets. A failure is logged once per episode, not once per tick.
  """
  @spec refresh(GenServer.server(), String.t(), String.t()) :: :ok
  def refresh(server \\ __MODULE__, repo, branch),
    do: GenServer.cast(server, {:refresh, repo, branch})

  @doc """
  Casts a CHEAP retry of the CODE face's alignment, for the poller's regular tick: the forge's
  head is read with `ls-remote`, and the face is aligned (`fetch`, refusal of visible dirt, then
  `reset --hard`, the merge's aligner) only when that head is not already in its HEAD. A face
  level with the forge is neither fetched nor reset. A refusal enters the « face figée » state,
  announced once; the alignment that ends it is announced once too. Like `refresh/3`, a retry
  asked while one already waits for this face is dropped.
  """
  @spec refresh_code(GenServer.server(), String.t()) :: :ok
  def refresh_code(server \\ __MODULE__, repo),
    do: GenServer.cast(server, {:refresh_code, repo})

  @doc """
  Runs `fun` holding the writer face `dir`: this module's alignments of that face (a tick, a
  merge) and a publication in it never run at the same time, whatever process runs each. The
  holder is waited for; with `wait: false`, `:busy` comes back at once. A process that already
  holds the face runs `fun` at once, inside its hold (a nested `:global.trans` would release the
  lock when it ends, under the outer holder). The lock dies with its holder.
  """
  @spec with_writer_face(Path.t(), (-> result), keyword()) :: result | :busy when result: term()
  def with_writer_face(dir, fun, opts \\ []) when is_function(fun, 0) do
    if Process.get({__MODULE__, :holding, dir}),
      do: fun.(),
      else: take_writer_face(dir, fun, opts)
  end

  defp take_writer_face(dir, fun, opts) do
    retries = if Keyword.get(opts, :wait, true), do: :infinity, else: 0

    held = fn ->
      Process.put({__MODULE__, :holding, dir}, true)

      try do
        fun.()
      after
        Process.delete({__MODULE__, :holding, dir})
      end
    end

    case :global.trans({{__MODULE__, dir}, self()}, held, [node()], retries) do
      :aborted -> :busy
      result -> result
    end
  end

  @doc """
  Brings a writer-face directory level with the forge BEFORE a local writer commits and pushes
  there, so the push is not refused for a commit it never saw. Holds the face
  (`with_writer_face/3`) and runs in the caller. Returns `:ok`, `:up_to_date` or the git error —
  callers log it and go on: their local write stays authoritative. Options: `:base_url` (the
  forge's address, as for `Fleet.Project.Onboard.repo_url/2`).
  """
  @spec align_before_push(String.t(), String.t(), String.t(), keyword()) ::
          :ok | :up_to_date | {:error, term()}
  def align_before_push(repo, dir, branch, opts \\ []),
    do: with_writer_face(dir, fn -> align_held(repo, dir, branch, opts) end)

  @doc "`align_before_push/4` for a caller that already holds the face (`with_writer_face/3`)."
  @spec align_held(String.t(), String.t(), String.t(), keyword()) ::
          :ok | :up_to_date | {:error, term()}
  def align_held(repo, dir, branch, opts \\ []),
    do: align_writer_if_behind(repo, dir, branch, opts)

  @doc """
  Fetches matching lcars/issue-<n>-* branches into refs/lcars/pr/<n>/* in the code clone.
  Host-side fetching lets a read-only architect mount inspect deliverables without
  writing FETCH_HEAD. Named refs survive unrelated fetches; --force permits rewrites.

  Returns locally enumerated refs after fetch, without pruning deleted remote branches:
  stale refs can remain in the list. No .git directory returns :no_local_clone.
  The call timeout is 60 seconds and does not cancel server work; issue_n is interpolated
  without a runtime positivity/type guard. The fetch runs in the code face, after what that face
  already has queued (its alignment), never behind another project's face.
  """
  @spec fetch_issue_refs(GenServer.server(), String.t(), pos_integer()) ::
          {:ok, [String.t()]} | {:error, term()}
  def fetch_issue_refs(server \\ __MODULE__, repo, issue_n),
    do: GenServer.call(server, {:fetch_issue_refs, repo, issue_n}, 60_000)

  @doc """
  Returns `:ok` once no face has an operation running or waiting. A cast's work runs in a task,
  beside the server: who must see it done (a test, behind `refresh/3`) waits here, not on the
  server's own answer. While a poller casts every tick this may not come: the timeout bounds it.
  """
  @spec drain(GenServer.server(), timeout()) :: :ok
  def drain(server \\ __MODULE__, timeout), do: GenServer.call(server, :drain, timeout)

  @impl GenServer
  def init(opts) do
    # The faces' tasks run under this server's own supervisor, linked to it: its child spec alone
    # brings what it needs (an onboarding in a release eval starts it without the fleet), and its
    # tasks end with it.
    {:ok, tasks} = Task.Supervisor.start_link()

    {:ok,
     %{
       root: Keyword.get(opts, :code_root, @code_root),
       ops_root: Keyword.get(opts, :ops_root, Layout.ops_root()),
       workshop_root: Keyword.get(opts, :workshop_root, Layout.workshop_root()),
       # The forge's address for the writer faces (`:base_url`); empty reads the configuration.
       forge_opts: Keyword.get(opts, :forge_opts, []),
       # Repos whose last refresh failed: the failure is logged on entry, the recovery on exit.
       refresh_failed: MapSet.new(),
       # Repos whose face is refused: tracked apart, so an ordinary failure already logged never
       # swallows the refusal's own error.
       refused: MapSet.new(),
       # Code faces whose alignment is refused (dirty, status unreadable): the « face figée »
       # state, repo => the cause first seen. Entry and exit are announced, never the ticks between.
       code_frozen: %{},
       # Code faces whose tick failed otherwise (forge unreadable, fetch failed): logged once.
       code_failed: MapSet.new(),
       tasks: tasks,
       # Face directory => %{running: its task's ref or nil, queue: what waits, in order}. A face
       # with nothing running and nothing waiting is absent.
       faces: %{},
       # Task ref => {face directory, operation}.
       running: %{},
       # Callers of `drain/2`, answered once no face has work.
       drain_waiters: []
     }}
  end

  @impl GenServer
  def handle_cast({:sync, repo, branch}, state),
    do: {:noreply, submit_sync({:sync, repo, branch, nil}, state)}

  @impl GenServer
  def handle_cast({:refresh, repo, branch}, state) do
    case writer_dir(repo, branch, state) do
      nil ->
        Logger.warning(
          "WorktreeSync: refresh #{repo} — #{inspect(branch)} is not a writer face, nothing done"
        )

        {:noreply, state}

      dir ->
        {:noreply, enqueue(dir, {:refresh, repo, branch}, state)}
    end
  end

  @impl GenServer
  def handle_cast({:refresh_code, repo}, state),
    do: {:noreply, enqueue(code_dir(repo, state), {:refresh_code, repo}, state)}

  @impl GenServer
  def handle_call({:sync, repo, branch}, from, state),
    do: {:noreply, submit_sync({:sync, repo, branch, from}, state)}

  @impl GenServer
  def handle_call({:fetch_issue_refs, repo, issue_n}, from, state) do
    op = {:fetch_issue_refs, repo, issue_n, from}
    {:noreply, enqueue(code_dir(repo, state), op, state)}
  end

  @impl GenServer
  def handle_call(:drain, from, state) do
    if map_size(state.faces) == 0,
      do: {:reply, :ok, state},
      else: {:noreply, %{state | drain_waiters: [from | state.drain_waiters]}}
  end

  @impl GenServer
  def handle_info({ref, outcome}, %{running: running} = state)
      when is_reference(ref) and is_map_key(running, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(ref, outcome, state)}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{running: running} = state)
      when is_map_key(running, ref) do
    {:noreply, finish(ref, {:crashed, reason}, state)}
  end

  @impl GenServer
  def handle_info(_msg, state), do: {:noreply, state}

  # ── The queue of each face ──────────────────────────────────────────────────────────────────

  # A branch that is no face aligns nothing: said at once, without queuing (no face, no Git).
  defp submit_sync({:sync, repo, branch, from} = op, state) do
    case face_dir(repo, branch, state) do
      nil ->
        reply_to(from, not_a_face(repo, branch))
        state

      dir ->
        enqueue(dir, op, state)
    end
  end

  # A refresh already WAITING for this face covers a new one: it reads the forge when it starts,
  # after the running one ends. So K requests while one runs make at most one more following,
  # never K (the poller casts every tick, whatever the last one became). The rest waits its turn.
  defp enqueue(dir, op, state) do
    face = Map.get(state.faces, dir, %{running: nil, queue: []})

    if refresh?(op) and op in face.queue,
      do: state,
      else: start_next(dir, %{face | queue: face.queue ++ [op]}, state)
  end

  defp refresh?({:refresh, _repo, _branch}), do: true
  defp refresh?({:refresh_code, _repo}), do: true
  defp refresh?(_op), do: false

  # One operation at a time per face; the others wait in order. The task gets the roots, never the
  # episode state: what it found is applied here, when it ends.
  defp start_next(dir, %{running: nil, queue: [op | rest]}, state) do
    roots = Map.take(state, [:root, :ops_root, :workshop_root, :forge_opts])
    task = Task.Supervisor.async_nolink(state.tasks, fn -> run_op(op, dir, roots) end)

    %{
      state
      | faces: Map.put(state.faces, dir, %{running: task.ref, queue: rest}),
        running: Map.put(state.running, task.ref, {dir, op})
    }
  end

  defp start_next(dir, %{running: nil, queue: []}, state),
    do: answer_drain(%{state | faces: Map.delete(state.faces, dir)})

  defp start_next(dir, face, state), do: %{state | faces: Map.put(state.faces, dir, face)}

  defp finish(ref, outcome, state) do
    {{dir, op}, running} = Map.pop(state.running, ref)
    state = apply_outcome(op, dir, outcome, %{state | running: running})
    start_next(dir, %{Map.fetch!(state.faces, dir) | running: nil}, state)
  end

  defp answer_drain(%{faces: faces, drain_waiters: waiters} = state) when map_size(faces) == 0 do
    Enum.each(waiters, &GenServer.reply(&1, :ok))
    %{state | drain_waiters: []}
  end

  defp answer_drain(state), do: state

  defp caller({:sync, _repo, _branch, from}), do: from
  defp caller({:fetch_issue_refs, _repo, _n, from}), do: from
  defp caller(_op), do: nil

  defp reply_to(nil, _result), do: :ok
  defp reply_to(from, result), do: GenServer.reply(from, result)

  # In the face's task: the Git of the operation, nothing of the episode state.
  defp run_op({:sync, repo, branch, _from}, dir, roots), do: run_sync(repo, branch, dir, roots)
  defp run_op({:refresh, repo, branch}, dir, roots), do: run_refresh(repo, branch, dir, roots)
  defp run_op({:refresh_code, _repo}, dir, _roots), do: run_refresh_code(dir)

  defp run_op({:fetch_issue_refs, repo, n, _from}, dir, _roots),
    do: fetch_issue_refs_in(repo, n, dir)

  # In the server, in the order the tasks end: the episode state, the logs once per episode, the
  # announcements, the caller's answer.
  # A crash keeps the episode state (a crashed server lost it); a caller gets it as an error.
  defp apply_outcome(op, dir, {:crashed, reason}, state) do
    Logger.error(
      "WorktreeSync: #{elem(op, 0)} of #{elem(op, 1)} in #{dir} CRASHED (#{inspect(reason)}); " <>
        "the face's next operation runs"
    )

    reply_to(caller(op), {:error, {:crashed, reason}})
    state
  end

  defp apply_outcome({:sync, repo, branch, from}, _dir, outcome, state) do
    {result, state} = note_sync(repo, branch, outcome, state)
    reply_to(from, result)
    state
  end

  defp apply_outcome({:refresh, _repo, _branch}, _dir, :skip, state), do: state

  defp apply_outcome({:refresh, repo, branch}, dir, result, state),
    do: note_refresh(repo, dir, branch, result, state)

  defp apply_outcome({:refresh_code, _repo}, _dir, :skip, state), do: state

  defp apply_outcome({:refresh_code, repo}, dir, result, state) do
    log_code_tick(repo, dir, result, state)
    note_code(repo, dir, result, state)
  end

  defp apply_outcome({:fetch_issue_refs, _repo, _n, from}, _dir, result, state) do
    reply_to(from, result)
    state
  end

  # A merge's alignment of the code face also enters or leaves the « face figée » state; its caller
  # gets the refusal in its public shape, without the details the announcement carries.
  defp note_sync(repo, branch, {:code, dir, raw}, state) do
    state = note_code(repo, dir, raw, state)
    {log_result(repo, dir, branch, public_code_result(raw)), state}
  end

  defp note_sync(_repo, _branch, result, state), do: {result, state}

  defp public_code_result({:error, {:worktree_dirty, dir, _info}}),
    do: {:error, {:worktree_dirty, dir}}

  defp public_code_result({:error, {:status_unreadable, dir, %{reason: reason}}}),
    do: {:error, {:status_unreadable, dir, reason}}

  defp public_code_result(result), do: result

  defp code_dir(repo, state), do: Path.join(state.root, Layout.project_name(repo))

  # Explicit face routing prevents a new face from silently using the code aligner.
  defp face_dir(repo, branch, state) do
    name = Layout.project_name(repo)

    case Layout.face_of(branch) do
      "code" -> Path.join(state.root, name)
      "workshop" -> Path.join(state.workshop_root, name)
      "ops" -> Path.join(state.ops_root, name)
      nil -> nil
    end
  end

  defp writer_dir(repo, branch, state) do
    if Layout.face_of(branch) in ["workshop", "ops"], do: face_dir(repo, branch, state)
  end

  # A fleet PR only merges into a face; anything else here is a caller bug — loud, no guess.
  defp not_a_face(repo, branch) do
    Logger.warning(
      "WorktreeSync: #{repo} — branch #{inspect(branch)} is neither face, NO worktree aligned " <>
        "(a fleet PR only merges into a face; fix the caller)"
    )

    {:error, {:not_a_face, branch}}
  end

  defp run_sync(repo, branch, dir, roots) do
    if File.dir?(Path.join(dir, ".git")) do
      case Layout.face_of(branch) do
        # The code face's result is noted, then logged, by `note_sync/4`.
        "code" ->
          {:code, dir, align_code_logged(dir)}

        "workshop" ->
          align_writer_logged(repo, dir, branch, Layout.workshop_branch(), roots)

        "ops" ->
          align_writer_logged(repo, dir, branch, Layout.ops_branch(), roots)
      end
    else
      # No local worktree (project onboarded on another machine, or folder deleted by hand):
      # nothing to align, this is not an error (the deliverable remains viewable on the forge).
      Logger.debug("WorktreeSync: #{repo} — no local worktree at #{dir}, skip")
      :ok
    end
  end

  defp align_writer_logged(repo, dir, branch, writer, %{forge_opts: opts}),
    do: log_result(repo, dir, branch, align_writer_unless_held(repo, dir, writer, opts))

  defp run_refresh(repo, branch, dir, roots) do
    if File.dir?(Path.join(dir, ".git")) do
      with_writer_face(
        dir,
        fn -> align_writer_if_behind(repo, dir, branch, roots.forge_opts) end,
        wait: false
      )
    else
      :skip
    end
  end

  defp run_refresh_code(dir) do
    if File.dir?(Path.join(dir, ".git")) do
      case code_behind?(dir) do
        {:ok, false} ->
          :up_to_date

        {:ok, true} ->
          # Its refusal is logged once per episode (`log_code_tick/4`), not at every tick.
          align_code(dir)

        {:error, _} = err ->
          err
      end
    else
      :skip
    end
  end

  # The forge's head costs one request and touches nothing in the face. Behind = that head is not
  # in the face's HEAD (missing from the face, or present but not an ancestor: the reset aligns
  # both, as after a merge). A head the face already holds in its history is left alone.
  defp code_behind?(dir) do
    ref = "refs/heads/" <> Layout.code_branch()

    with {:ok, out} <- GitOps.read(["-C", dir, "ls-remote", "origin", ref], auth: true) do
      case String.split(out) do
        [sha, ^ref | _] -> {:ok, not in_head?(dir, sha)}
        _ -> {:ok, false}
      end
    end
  end

  defp in_head?(dir, sha),
    do: GitOps.run(["-C", dir, "merge-base", "--is-ancestor", sha, "HEAD"], auth: false) == :ok

  defp log_code_tick(repo, dir, :ok, _state),
    do: Logger.info("WorktreeSync: #{repo} → #{dir} aligned on the forge at tick")

  defp log_code_tick(repo, dir, {:error, {refusal, _, _} = refused}, state)
       when refusal in [:worktree_dirty, :status_unreadable] do
    unless Map.has_key?(state.code_frozen, repo), do: log_code_refusal(dir, refused)
  end

  defp log_code_tick(repo, dir, {:error, reason}, state) do
    unless MapSet.member?(state.code_failed, repo) do
      Logger.warning(
        "WorktreeSync: #{repo} — the code face #{dir} could not be checked against the forge " <>
          "(#{inspect(reason)}); retried every tick, logged again only once it recovers"
      )
    end
  end

  defp log_code_tick(_repo, _dir, _result, _state), do: :ok

  # The « face figée » state: entered on a refusal, left on an alignment or a face found level.
  # Any other failure (the forge or the fetch) says nothing of the face: the state stays as it is.
  defp note_code(repo, dir, {:error, {refusal, _, _} = refused}, state)
       when refusal in [:worktree_dirty, :status_unreadable] do
    unless Map.has_key?(state.code_frozen, repo), do: announce_frozen(repo, dir, refused)

    %{
      state
      | code_frozen: Map.put_new(state.code_frozen, repo, refusal),
        code_failed: MapSet.delete(state.code_failed, repo)
    }
  end

  defp note_code(repo, _dir, {:error, _}, state),
    do: %{state | code_failed: MapSet.put(state.code_failed, repo)}

  defp note_code(repo, dir, result, state) when result in [:ok, :up_to_date] do
    if Map.has_key?(state.code_frozen, repo) do
      Logger.info("WorktreeSync: #{repo} — code face #{dir} follows the forge again")
      emit_code_face(:"code_face.thawed", %{"repo" => repo, "face" => dir})
    end

    if MapSet.member?(state.code_failed, repo),
      do: Logger.info("WorktreeSync: #{repo} — code face #{dir} checked against the forge again")

    %{
      state
      | code_frozen: Map.delete(state.code_frozen, repo),
        code_failed: MapSet.delete(state.code_failed, repo)
    }
  end

  @max_dirty_entries 10

  defp announce_frozen(repo, dir, {:worktree_dirty, _, %{porcelain: dirty, behind: behind}}) do
    entries = String.split(dirty, "\n", trim: true)

    emit_code_face(:"code_face.frozen", %{
      "repo" => repo,
      "face" => dir,
      "cause" => "dirty",
      "dirty" => Enum.take(entries, @max_dirty_entries),
      "dirty_count" => length(entries),
      "behind" => behind
    })
  end

  defp announce_frozen(repo, dir, {:status_unreadable, _dir, %{behind: behind}}) do
    emit_code_face(:"code_face.frozen", %{
      "repo" => repo,
      "face" => dir,
      "cause" => "status_unreadable",
      "behind" => behind
    })
  end

  defp emit_code_face(type, payload) do
    _ =
      Fleet.EventRouter.Bus.safe_emit(:project, type, [payload: payload],
        context: "WorktreeSync: #{type} (architect's feed, non-fatal)"
      )

    :ok
  end

  # A publication holds the face: the next tick aligns it, nothing to say.
  defp note_refresh(_repo, _dir, _branch, :busy, state), do: state

  # A refused face is a security event, not a lagging forge: said as such, once while it lasts.
  defp note_refresh(repo, dir, _branch, {:error, {:untrusted_repo, _, _} = refused}, state) do
    unless MapSet.member?(state.refused, repo) do
      Logger.error(
        "WorktreeSync: #{repo} — face #{dir} REFUSED (#{inspect(refused)}); no Git runs in it. " <>
          "Something wrote its .git; logged again only once it is admitted"
      )
    end

    %{state | refused: MapSet.put(state.refused, repo)}
  end

  defp note_refresh(repo, dir, branch, {:error, reason}, state) do
    unless MapSet.member?(state.refresh_failed, repo) do
      Logger.warning(
        "WorktreeSync: #{repo} — the forge's #{branch} is AHEAD of #{dir} and the face could not " <>
          "follow (#{inspect(reason)}); what was deposited stays on the forge. Retried every tick, " <>
          "logged again only once it recovers"
      )
    end

    %{state | refresh_failed: MapSet.put(state.refresh_failed, repo)}
  end

  defp note_refresh(repo, dir, branch, result, state) do
    if result == :ok,
      do: Logger.info("WorktreeSync: #{repo} → #{dir} brought level with the forge's #{branch}")

    if MapSet.member?(state.refresh_failed, repo),
      do: Logger.info("WorktreeSync: #{repo} — #{branch} follows the forge again")

    if MapSet.member?(state.refused, repo),
      do: Logger.info("WorktreeSync: #{repo} — face #{dir} admitted again")

    %{
      state
      | refresh_failed: MapSet.delete(state.refresh_failed, repo),
        refused: MapSet.delete(state.refused, repo)
    }
  end

  # `ls-remote` costs one request and touches nothing, run from no repository at all.
  defp align_writer_if_behind(repo, dir, branch, opts) do
    with :ok <- Fleet.Credentials.UntrustedRepo.check(dir),
         {:ok, url} <- forge_url(repo, opts),
         {:ok, head} <- Fetch.forge_branch_head(nil, url, branch) do
      case head do
        nil -> :up_to_date
        sha -> follow_and_announce(repo, dir, branch, sha, url, opts)
      end
    end
  end

  # The deposits a merge brings (the human's through the deck, another project's through its send)
  # reach the architect from here: read from what the face held before, once, when it takes them.
  defp follow_and_announce(repo, dir, branch, sha, url, opts) do
    before = WorkshopDeposits.head(dir)

    case follow_head(dir, branch, sha, url, opts) do
      :ok = merged ->
        WorkshopDeposits.announce(repo, dir, before)
        merged

      other ->
        other
    end
  end

  # `merge-base --is-ancestor`: 0 the face has the head, 1 it holds it without it being an
  # ancestor (a face stuck on its own work: merged again, never fetched again every tick), 128 with
  # « Not a valid commit name » the head is missing (fetched). Anything else is the sandbox or the
  # face failing: said as such, never read as « behind ».
  defp follow_head(dir, branch, sha, url, opts) do
    case FaceGit.run(dir, ["merge-base", "--is-ancestor", sha, "HEAD"]) do
      :ok ->
        :up_to_date

      {:error, {:git_failed, _, 1, _}} ->
        merge_forge(dir, branch, sha, url)

      {:error, {:git_failed, _, 128, out}} = err ->
        if out =~ "Not a valid commit name " <> sha,
          do: fetch_and_merge(dir, branch, url, opts),
          else: err

      {:error, _} = err ->
        err
    end
  end

  defp forge_url(repo, opts),
    do: Fleet.Project.Onboard.repo_url(repo, Keyword.take(opts, [:base_url]))

  # The human's code directory can contain uncommitted work. Refuse visible dirt
  # rather than accumulating implicit stashes; callers must serialize external writers.
  # A refusal carries what blocks and, the forge being fetched, how far the face lags.
  defp align_code(dir) do
    with :ok <-
           GitOps.run(["-C", dir, "fetch", "origin", Layout.code_branch()], auth: true),
         :ok <- refuse_if_dirty(dir) do
      GitOps.run(["-C", dir, "reset", "--hard", "origin/" <> Layout.code_branch()],
        auth: false
      )
    end
  end

  # A merge's alignment says every refusal; the tick says it once per episode (`log_code_tick/4`).
  defp align_code_logged(dir) do
    case align_code(dir) do
      {:error, {refusal, _, _} = refused} = err
      when refusal in [:worktree_dirty, :status_unreadable] ->
        log_code_refusal(dir, refused)
        err

      other ->
        other
    end
  end

  # A failed status read is not evidence of cleanliness. Empty output is only
  # the current porcelain observation, not a guarantee that reset cannot lose data.
  defp refuse_if_dirty(dir) do
    case GitOps.read(["-C", dir, "status", "--porcelain"], auth: false) do
      {:ok, ""} ->
        :ok

      {:ok, dirty} ->
        {:error, {:worktree_dirty, dir, %{porcelain: dirty, behind: behind(dir)}}}

      {:error, reason} ->
        {:error, {:status_unreadable, dir, %{reason: reason, behind: behind(dir)}}}
    end
  end

  # How many of the forge's commits the face lacks, read after the fetch; nil when unreadable.
  defp behind(dir) do
    range = "HEAD..origin/" <> Layout.code_branch()

    with {:ok, out} <- GitOps.read(["-C", dir, "rev-list", "--count", range], auth: false),
         {n, ""} <- Integer.parse(out) do
      n
    else
      _ -> nil
    end
  end

  @readers "what reads the face reads it stale meanwhile: the reference face copied into the " <>
             "workshop's pods (Spawner.Pod.LaunchSpec), the project's declaration .lcars.json " <>
             "(Project.Declaration), the provenance wall at merge. The project's architect is " <>
             "told on its feed"

  defp log_code_refusal(dir, {:worktree_dirty, _dir, %{porcelain: dirty, behind: behind}}) do
    Logger.error(
      "WorktreeSync: #{dir} has UNCOMMITTED changes — alignment REFUSED (a `reset --hard` " <>
        "would destroy them with no copy and no recovery)#{lag(behind)}. This face is rooted at " <>
        "the human's working directory, so what is here may exist NOWHERE else: the fleet never " <>
        "cleans it. Commit, stash or discard; every regular tick of the poller retries and " <>
        "aligns the face once it is clean. Until then #{@readers}.\n#{dirty}"
    )
  end

  defp log_code_refusal(dir, {:status_unreadable, _dir, %{reason: reason, behind: behind}}) do
    Logger.error(
      "WorktreeSync: #{dir} — could not read `git status` (#{inspect(reason)}); alignment " <>
        "REFUSED rather than resetting on an unknown state#{lag(behind)}. Every regular tick " <>
        "of the poller retries. Until then #{@readers}"
    )
  end

  defp lag(nil), do: ""
  defp lag(n), do: ", #{n} commit(s) behind the forge"

  # Writer faces keep their local commits by MERGING the forge's head, never by replaying them:
  # the fleet does not rewrite history in its daily work. No local commit → a fast-forward, no
  # merge commit. The forge's branch arrives from the engine's copy as FETCH_HEAD and
  # origin/<branch>, its commit as the engine read it in that copy, or is merged by its SHA
  # when the face already holds it: never what the face's FETCH_HEAD says. Any merge error is
  # tagged merge_conflict. Every command runs in the face's sandbox (`FaceGit`); the merge commit
  # carries the system identity `FaceGit` gives every command, which the publication guard of a
  # writer face admits beside its human's.
  #
  # ⚠ A FAILED AUTOSTASH EXITS 0. When the incoming commits touch a file the writer has
  # modified, `merge --autostash` succeeds, keeps the edit in the stash and leaves conflict
  # markers in the file; an ignored file on an incoming path, or under it, or holding it, is
  # removed without a word. The merge is therefore refused BEFORE it starts when an incoming path
  # meets local work (equal, parent or child; renames seen as a deletion and an addition), and an
  # unmerged path left after it is reported, never read as success. The writer can still edit
  # between that check and the merge: a publication checks the face again after aligning.
  defp align_writer(repo, dir, branch, opts) do
    with :ok <- Fleet.Credentials.UntrustedRepo.check(dir),
         {:ok, url} <- forge_url(repo, opts) do
      fetch_and_merge(dir, branch, url, opts)
    end
  end

  # A merge's alignment skips a face a publication holds: the next tick's refresh brings it level.
  defp align_writer_unless_held(repo, dir, branch, opts) do
    case with_writer_face(dir, fn -> align_writer(repo, dir, branch, opts) end, wait: false) do
      :busy -> {:error, {:face_held, branch}}
      result -> result
    end
  end

  defp fetch_and_merge(dir, branch, url, opts) do
    with {:ok, sha} <- FaceGit.fetch_forge(dir, url, branch, opts) do
      merge_forge(dir, branch, sha, url)
    end
  end

  @merge_timeout_ms 120_000

  defp merge_forge(dir, branch, sha, url) do
    with :ok <- idle(dir, branch),
         :ok <- refuse_if_local_work_in_the_way(dir, branch, sha) do
      # --ff and --no-verify-signatures say what the host's own merge.ff / verifySignatures would
      # otherwise decide: a fast-forward when nothing local diverged, never a refusal on keys. The
      # message names the forge's branch at its configured address: Git's own would name the
      # engine's copy, a path of the host, in a commit that is then published.
      merge = [
        "merge",
        "--ff",
        "--no-verify-signatures",
        "--no-edit",
        "--autostash",
        "-m",
        "Merge branch '#{branch}' of #{url}",
        sha
      ]

      # A merge killed half way leaves the writer's edits in MERGE_AUTOSTASH only: it gets room.
      case FaceGit.run(dir, merge, timeout_ms: @merge_timeout_ms) do
        :ok ->
          refuse_if_unmerged(dir, branch)

        {:error, reason} ->
          abort_own_merge(dir, sha)
          {:error, {:merge_conflict, branch, reason}}
      end
    end
  end

  # Only the merge this module started is aborted: MERGE_HEAD on the forge's commit, which `idle/2`
  # found absent before. A merge that failed before starting leaves nothing to abort.
  defp abort_own_merge(dir, sha) do
    _ =
      with {:ok, ^sha} <- FaceGit.read(dir, ["rev-parse", "-q", "--verify", "MERGE_HEAD"]),
           {:error, reason} <- FaceGit.run(dir, ["merge", "--abort"]) do
        Logger.warning(
          "WorktreeSync: #{dir} — the merge of #{sha} failed and could NOT be aborted " <>
            "(#{inspect(reason)}); the face stays mid-merge, refused as busy until settled"
        )
      end

    :ok
  end

  # MERGE_AUTOSTASH: a merge killed after it put the writer's edits aside, before it gave them back.
  @in_progress ~w(MERGE_HEAD MERGE_AUTOSTASH CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply)

  @doc """
  `:ok` when the writer face `dir` is on `branch` with no operation of its writer in progress,
  else `{:error, {:face_busy, branch, what}}`: a merge, a rebase, a cherry-pick or a revert under
  way, unmerged paths, HEAD detached or on another branch. The engine's merge or commit there
  would conclude, or abort, the writer's own work. The markers are looked up without being
  opened; the branch is read in the face's sandbox.
  """
  @spec idle(Path.t(), String.t()) :: :ok | {:error, term()}
  def idle(dir, branch) do
    git_dir = Path.join(dir, ".git")
    pending = Enum.filter(@in_progress, &match?({:ok, _}, File.lstat(Path.join(git_dir, &1))))

    with :ok <- none_pending(pending, branch),
         :ok <- on_branch(dir, branch) do
      no_unmerged(dir, branch)
    end
  end

  defp none_pending([], _branch), do: :ok
  defp none_pending(pending, branch), do: {:error, {:face_busy, branch, pending}}

  defp on_branch(dir, branch) do
    case FaceGit.read(dir, ["symbolic-ref", "-q", "HEAD"]) do
      {:ok, "refs/heads/" <> ^branch} -> :ok
      {:ok, _other} -> {:error, {:face_busy, branch, [:head_elsewhere]}}
      {:error, {:git_failed, _, 1, _}} -> {:error, {:face_busy, branch, [:head_detached]}}
      {:error, _} = err -> err
    end
  end

  defp no_unmerged(dir, branch) do
    case paths(dir, ["diff", "--name-only", "-z", "--diff-filter=U"]) do
      {:ok, []} -> :ok
      {:ok, _unmerged} -> {:error, {:face_busy, branch, [:unmerged]}}
      {:error, _} = err -> err
    end
  end

  @ignored_files ~w(ls-files --others --ignored --exclude-standard --directory -z)

  # The untracked files one by one (a nested repository comes as one `dir/` entry); the ignored
  # ones with `--directory`, an ignored directory named once (`node_modules/`), so the list stays
  # short: everything incoming beneath it meets it. The trailing slash is dropped before comparing.
  defp refuse_if_local_work_in_the_way(dir, branch, incoming) do
    with {:ok, incoming} <-
           paths(dir, ["diff", "--no-renames", "--name-only", "-z", "HEAD..." <> incoming]),
         {:ok, changed} <- paths(dir, ["diff", "--no-renames", "--name-only", "-z", "HEAD"]),
         {:ok, untracked} <- paths(dir, ["ls-files", "--others", "--exclude-standard", "-z"]),
         {:ok, ignored} <- paths(dir, @ignored_files) do
      local = Enum.map(changed ++ untracked ++ ignored, &String.trim_trailing(&1, "/"))

      case in_the_way(incoming, local) do
        [] -> :ok
        met -> {:error, {:local_work_in_the_way, branch, met |> Enum.sort() |> Enum.take(10)}}
      end
    end
  end

  # An incoming path meets local work when it is that path, a directory holding it (a local file
  # where the forge puts a directory's content) or a file under it (a local directory where the
  # forge puts a file).
  defp in_the_way(incoming, local) do
    local_paths = MapSet.new(local)
    local_dirs = local |> Enum.flat_map(&ancestors/1) |> MapSet.new()

    Enum.filter(incoming, fn path ->
      MapSet.member?(local_paths, path) or MapSet.member?(local_dirs, path) or
        Enum.any?(ancestors(path), &MapSet.member?(local_paths, &1))
    end)
  end

  # "a/b/c" → ["a", "a/b"]
  defp ancestors(path),
    do: path |> Path.split() |> Enum.drop(-1) |> Enum.scan(&Path.join(&2, &1))

  defp refuse_if_unmerged(dir, branch) do
    case paths(dir, ["diff", "--name-only", "-z", "--diff-filter=U"]) do
      {:ok, []} -> :ok
      {:ok, unmerged} -> {:error, {:unmerged_after_merge, branch, Enum.take(unmerged, 10)}}
      {:error, _} = err -> err
    end
  end

  defp paths(dir, args), do: FaceGit.paths(dir, args)

  defp fetch_issue_refs_in(repo, issue_n, dir) do
    if File.dir?(Path.join(dir, ".git")) do
      spec = "refs/heads/lcars/issue-#{issue_n}-*:refs/lcars/pr/#{issue_n}/*"

      with :ok <- GitOps.run(["-C", dir, "fetch", "--force", "origin", spec], auth: true),
           {:ok, out} <-
             GitOps.read(
               ["-C", dir, "for-each-ref", "--format=%(refname)", "refs/lcars/pr/#{issue_n}/"],
               auth: false
             ) do
        refs = out |> String.split("\n", trim: true)

        Logger.info(
          "WorktreeSync: #{repo}##{issue_n} → #{length(refs)} ref(s) readable in #{dir}"
        )

        {:ok, refs}
      end
    else
      {:error, {:no_local_clone, dir}}
    end
  end

  defp log_result(repo, dir, branch, :ok) do
    Logger.info("WorktreeSync: #{repo} → #{dir} aligned on origin/#{branch}")
    :ok
  end

  defp log_result(repo, _dir, _branch, {:error, reason} = err) do
    Logger.warning(
      "WorktreeSync: #{repo} alignment failed (#{inspect(reason)}) — the deliverable stays on the forge"
    )

    err
  end
end
