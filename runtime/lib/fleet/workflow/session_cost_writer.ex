defmodule Fleet.Workflow.SessionCostWriter do
  @moduledoc """
  Writes the session cost records `Fleet.Spawner.CostLedger` composed into each project's `ops`
  registry, at the path the record carries (`metrics/sessions/<human>@<machine>/<pod_id>/...`).

  The records are written by the system, through the existing way into `ops`
  (`Fleet.Workflow.OpsObjectSync`): the committer is the system, and so is the author — an agent
  cannot amend its own record. A record counts as written once PUSHED: a record committed but not
  pushed (forge unreachable, a push refused because `ops` moved on the forge) stays pending, and the
  next pass pushes it — the object is found committed already and only its push is redone
  (`push_on_hit`). Meanwhile `Fleet.Project.WorktreeSync` merges the forge's head into the face, so
  that push goes through without a rebase: history is never rewritten.

  The writer runs on its own: a pass a few seconds after a record was composed (`:flush_soon`, sent
  by the outbox), and one every `:workflow_session_cost_writer_interval_ms` (five minutes) — after a
  restart, the records composed at the stop are written by the first one. Nobody waits on it: no
  pod's end, no reaping, no session start and no stop of the fleet goes through it. A pass writes
  at most `@default_batch` records, oldest first, so that the serializer shared with briefs and
  verdicts is never held for long.
  """

  use GenServer

  require Logger

  alias Fleet.Spawner.CostLedger
  alias Fleet.Workflow.OpsObjectSync

  @default_interval_ms 300_000
  @default_batch 20
  @soon_ms 5_000
  @label "session-cost"

  @type outcome :: %{written: non_neg_integer(), kept: non_neg_integer()}

  @doc """
  Starts the writer under `CostLedger.writer_name/0`. Options: `:name`, `:interval_ms`, `:first_ms`
  (the first pass), and those of `flush/1`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts,
      name: Keyword.get(opts, :name, CostLedger.writer_name())
    )
  end

  @doc """
  One pass: every pending record (the oldest `:batch` of them) is claimed and committed into its
  project's `ops` face, with a push; pushed, it leaves the outbox, otherwise it goes back to it.
  Options: `:root` (the ledger's, `CostLedger.root/0`), `:ops_root` (`Fleet.Layout.ops_root/0`),
  `:commit_fun` (`OpsObjectSync.commit_object/4`), `:batch`.
  """
  @spec flush(keyword()) :: outcome()
  def flush(opts \\ []) do
    root = Keyword.get_lazy(opts, :root, &CostLedger.root/0)
    ops_root = Keyword.get_lazy(opts, :ops_root, &Fleet.Layout.ops_root/0)
    commit = Keyword.get(opts, :commit_fun, &OpsObjectSync.commit_object/4)

    :ok = CostLedger.outbox_recover(root)

    root
    |> CostLedger.outbox_entries()
    |> Enum.take(Keyword.get(opts, :batch, @default_batch))
    |> Enum.reduce(%{written: 0, kept: 0}, fn entry, acc ->
      case write(entry, ops_root, commit) do
        :written -> %{acc | written: acc.written + 1}
        :kept -> %{acc | kept: acc.kept + 1}
        :gone -> acc
      end
    end)
  end

  defp write(entry, ops_root, commit) do
    case CostLedger.outbox_claim(entry.path) do
      {:ok, claim, content} ->
        case commit_safely(entry, ops_root, content, commit) do
          {:ok, _sha, :pushed} ->
            :ok = CostLedger.outbox_done(claim)
            :written

          other ->
            Logger.warning(
              "SessionCostWriter: #{entry.ref} of #{entry.project} not written yet " <>
                "(#{inspect(other)}) — kept, retried at the next pass"
            )

            :ok = CostLedger.outbox_release(claim)
            :kept
        end

      :gone ->
        :gone
    end
  end

  defp commit_safely(entry, ops_root, content, commit) do
    work_dir = Path.join(ops_root, Fleet.Layout.project_name(entry.project))

    if File.dir?(work_dir) do
      commit.(work_dir, entry.ref, content, label: @label, push: :ops, push_on_hit: true)
    else
      {:error, {:no_ops_face, entry.project}}
    end
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    kind, value -> {:error, {kind, value}}
  end

  @doc "Period between two passes (`:workflow_session_cost_writer_interval_ms`)."
  @spec interval_ms() :: pos_integer()
  def interval_ms,
    do:
      Application.get_env(
        :lcars_fleet,
        :workflow_session_cost_writer_interval_ms,
        @default_interval_ms
      )

  @impl GenServer
  def init(opts) do
    state = %{
      flush_opts: Keyword.drop(opts, [:name, :interval_ms, :first_ms]),
      interval_ms: Keyword.get_lazy(opts, :interval_ms, &interval_ms/0),
      timer: nil
    }

    {:ok, schedule(state, Keyword.get(opts, :first_ms, @soon_ms))}
  end

  @impl GenServer
  def handle_info(:flush, state) do
    pass(state.flush_opts)
    {:noreply, schedule(state, state.interval_ms)}
  end

  # A record was just composed: a pass soon, unless one is already due sooner.
  def handle_info(:flush_soon, state) do
    case state.timer && Process.read_timer(state.timer) do
      left when is_integer(left) and left <= @soon_ms -> {:noreply, state}
      _ -> {:noreply, schedule(state, @soon_ms)}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp pass(opts) do
    case flush(opts) do
      %{written: 0, kept: 0} ->
        :ok

      %{written: w, kept: k} ->
        Logger.info("SessionCostWriter: #{w} record(s) written in ops, #{k} kept for later")
    end
  rescue
    e ->
      Logger.error("SessionCostWriter: pass FAILED (#{Exception.message(e)}) — next one retries")
  end

  defp schedule(state, ms) do
    _ = if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: Process.send_after(self(), :flush, ms)}
  end
end
