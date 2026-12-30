defmodule Fleet.Pilot.StepDispatcher.ReviewLifecycle.Remediation.ConflictLadder do
  @moduledoc """
  Routes merge conflicts through diagnosis, producer rework, an outsider pass and the architect.

  Optional tier 0 (`:pilot_conflict_diagnosis?`, code default off) routes all-writable conflicts
  to `ConflictApply`; every other conflict, a mixed one as well as one where the engine recognises
  no hunk at all, goes to the producer, who keeps the ticket's brief and code. The producer's rounds
  use the card's `max_rework_rounds`; once they are spent the outsider (the chief) gets one pass of
  its own, behind its own flag (`:pilot_conflict_exception_pass?`), then the architect. Exhausted
  or unavailable stages escalate.

  Both budgets belong to the conflict in progress, not to the PR. Each pass is recorded on the
  PR once its pod is dispatched, with the base it must integrate (`Protocol.conflict_pass_marker/4`),
  the base being the tip of the PR's base branch when the PR was read. A pass closes once the
  PR's head holds that base: it integrated what it was sent for. Only open passes spend a budget,
  so a conflict that comes back because the base moved on after a pass that converged starts
  whole, and a pass that integrated nothing stays open until a later pass integrates a newer base.
  A pass whose integration cannot be read stays open; one whose base left the base branch's
  history (a rewritten or retargeted base) closes without counting as resolved.

  Markers written before passes recorded their base are closed, their outcome unknown: the PRs
  that carry them get their budgets back once, and each counts as one resolved conflict toward the
  ceiling. The ceiling (`:pilot_conflict_episode_ceiling`) bounds the conflicts a PR resolves; it is
  checked when a conflict opens. Without it the loop is still bounded by the base's progress: a
  conflict with a fresh budget needs a base tip the head does not hold.

  A head that already holds its base's tip has no conflict to resolve, whatever the forge's flag
  says, and neither has a PR whose diagnosis probe merges clean: no pass is dispatched, and the
  next poll retries the merge.

  Markers survive restarts. Counting, dispatch and recording are not atomic: a pass whose record
  fails ran without counting, and is logged as an error. Tier 0 posts its report after a
  successful apply, or, when it recognises no hunk, before handing the conflict to the producer
  rounds; its `[conflict-engine:pr-N:<outcome>]` marker names the engine's call and is never
  counted as a pass.
  """

  require Logger

  alias Fleet.Forge.Payload
  alias Fleet.Forge.Protocol
  alias Fleet.Layout
  alias Fleet.Pilot.StepDispatcher.ArchEscalation

  alias Fleet.Forge.Client, as: ForgeClient
  alias Fleet.Pilot.ConflictReport
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Ctx
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.RoleDispatch
  alias Fleet.Workflow.Pinning

  @doc false
  @spec run(integer(), String.t(), term(), Ctx.t()) ::
          {:ok, tuple()} | {:skipped, term()} | {:error, term()}
  def run(pr_number, head, reason, %Ctx{} = ctx) do
    if diagnosis_enabled?() do
      case tier0_conflict_route(pr_number, head, reason, ctx) do
        {:handled, result} -> result
        :fall_through -> producer_stage(pr_number, head, ctx)
      end
    else
      producer_stage(pr_number, head, ctx)
    end
  end

  defp tier0_conflict_route(pr_number, head, reason, %Ctx{} = ctx) do
    case diagnoser().probe(ctx.repo, head, conflict_opts(ctx)) do
      # A clean probe contradicts the forge's conflict report: no pass is sent to integrate a base
      # that merges clean. A lagging forge flag (Gitea re-checks every open PR after a push to the
      # base) is the usual explanation; the next poll retries the merge.
      {:ok, %{totals: %{total: 0}}} ->
        Logger.warning(
          "ConflictProbe: PR ##{pr_number} — the forge reports a conflict, the probe merges " <>
            "clean (0 hunks): no pass dispatched, the merge is retried on the next poll."
        )

        {:handled, {:skipped, {:conflict_unconfirmed, pr_number}}}

      {:ok, diagnosis} ->
        tier0_act(tier0_decision(diagnosis), pr_number, head, reason, ctx, diagnosis)

      {:error, reason_probe} ->
        Logger.warning(
          "ConflictProbe: probe failed on PR ##{pr_number} (#{inspect(reason_probe)}) — " <>
            "tier 0 unavailable, falling through to producer rework."
        )

        :fall_through
    end
  end

  # Publish per-hunk DecisionTrace, including refusals, under the conflict resolver's identity;
  # the runtime authors resolution commits. Returned identity/post errors only warn; rendering
  # exceptions propagate. Pinning uses the default ops root, not ctx.opts[:ops_root].
  defp post_conflict_report(pr_number, diagnosis, outcome, %Ctx{} = ctx) do
    body =
      diagnosis
      |> ConflictReport.render(outcome)
      |> Pinning.render(
        work_dir: conflict_report_work_dir(ctx),
        ref: Layout.conflict_ref(pr_number),
        kind: "Rapport",
        label: "conflict",
        repo: ctx.repo
      )

    # The marker stays outside both report rendering and pinning: it names the engine's
    # resolution on the PR, whatever the report says.
    body = body <> "\n\n[conflict-engine:pr-#{pr_number}:#{outcome}]"

    case ForgeClient.as_role(
           ctx.forge_opts,
           ctx.repo,
           Fleet.Project.Roles.conflict_resolver_role()
         ) do
      {:ok, role_opts} ->
        case ctx.forge.post_comment(ctx.repo, pr_number, body, role_opts) do
          {:ok, _} ->
            :ok

          {:error, why} ->
            Logger.warning(
              "Remediation: conflict report NOT posted on #{ctx.repo}##{pr_number} " <>
                "(#{inspect(why)}) — the routing stands, only its explanation is missing"
            )
        end

      {:error, why} ->
        Logger.warning(
          "Remediation: conflict report NOT posted on #{ctx.repo}##{pr_number} — no chief " <>
            "identity (#{inspect(why)}); posting it under the system account would name the " <>
            "wrong owner for the call"
        )
    end
  end

  defp conflict_report_work_dir(%Ctx{} = ctx) do
    dir = Path.join(Layout.ops_root(), Layout.project_name(ctx.repo))
    if File.dir?(dir), do: dir
  end

  @doc false
  # No trivial hunk means none of the engine's patterns matched, not that the conflict is hard:
  # the engine writes nothing and reports why, and the conflict takes the mixed conflicts' route,
  # the producer's rounds first. The producer has the ticket's brief and code; the chief has neither.
  @spec tier0_decision(map()) :: :report_to_producer | :apply | :fall_through
  def tier0_decision(%{totals: %{none_trivial?: true}}), do: :report_to_producer

  # Trivial is insufficient: whitespace, reordering and competing insertions may need
  # context the engine cannot safely infer before writing.
  def tier0_decision(%{totals: %{all_writable?: true}}), do: :apply
  def tier0_decision(_), do: :fall_through

  # Reported on every diagnosis that recognises nothing, each round included: a producer round
  # may leave a different conflict, and the ops archive (`conflicts/pr-<N>.md`) holds the latest.
  defp tier0_act(:report_to_producer, pr_number, _head, _reason, ctx, diagnosis) do
    _ = post_conflict_report(pr_number, diagnosis, :all_semantic, ctx)

    Logger.info(
      "Remediation: PR #{ctx.repo}##{pr_number} conflict has no hunk the engine recognises → " <>
        "producer rework (tier-0 reported, nothing written)"
    )

    :fall_through
  end

  defp tier0_act(:apply, pr_number, head, reason, ctx, diagnosis) do
    case do_tier0_apply(pr_number, head, reason, ctx) do
      {:handled, _} = handled ->
        # Announce auto-resolution only after the applier reports success.
        _ = post_conflict_report(pr_number, diagnosis, :auto_resolved, ctx)
        handled

      other ->
        other
    end
  end

  defp tier0_act(:fall_through, _pr, _head, _reason, _ctx, _diagnosis), do: :fall_through

  defp do_tier0_apply(pr_number, head, _reason, ctx) do
    case applier().apply(ctx.repo, head, conflict_opts(ctx)) do
      {:ok, :auto_resolved} ->
        Logger.info(
          "Remediation: PR #{ctx.repo}##{pr_number} conflict auto-resolved (tier-0, all trivial)"
        )

        {:handled, {:ok, {:auto_resolved, pr_number}}}

      {:error, reason_apply} ->
        Logger.warning(
          "Remediation: PR #{ctx.repo}##{pr_number} tier-0 apply failed " <>
            "(#{inspect(reason_apply)}) — nothing pushed, falling through to producer rework"
        )

        :fall_through
    end
  end

  defp diagnosis_enabled?,
    do: Application.get_env(:lcars_fleet, :pilot_conflict_diagnosis?, false)

  # The probe and the apply read the PR's two branches from the forge into an engine quarantine:
  # no face is touched, whichever face the PR targets (the workshop face is a pod's repository).
  # The base is the PR's own target, never a default main.
  defp conflict_opts(%Ctx{} = ctx), do: [base_branch: Keyword.fetch!(ctx.opts, :pr_base_branch)]

  defp diagnoser,
    do: Application.get_env(:lcars_fleet, :pilot_conflict_diagnoser, Fleet.Pilot.ConflictProbe)

  defp applier,
    do: Application.get_env(:lcars_fleet, :pilot_conflict_applier, Fleet.Pilot.ConflictApply)

  @typedoc """
  The conflict passes of one PR, read from its markers (`Fleet.Forge.Protocol.conflict_passes/2`)
  and its head:

  - `rework`, `chief`: the OPEN passes, those of the conflict in progress. A pass is open while the
    head lacks its base, and that base is still in the history of the base branch.
  - `resolved`: the passes whose base the head holds, proven. `episodes`: the conflicts the PR has
    resolved, its distinct resolved bases plus one per legacy marker (written before passes
    recorded their base, closed, their outcome unknown).
  - `legacy`, `stale`: legacy markers, and passes whose base left the base branch's history (a
    rewritten or retargeted base): both closed, neither resolved.
  - `base`, `branch`: the base branch's tip and name as the PR read gave them; `base_held?`: the
    head already holds that tip, so the forge's « not mergeable » is not a conflict against it.
  - `episode`: the conflict in progress, by the base of its first open pass, else by `base`.
  """
  @type ledger :: %{
          head: String.t(),
          base: String.t() | :unknown,
          branch: String.t(),
          base_held?: boolean(),
          rework: non_neg_integer(),
          chief: non_neg_integer(),
          resolved: non_neg_integer(),
          episodes: non_neg_integer(),
          legacy: non_neg_integer(),
          stale: non_neg_integer(),
          episode: String.t()
        }

  @doc false
  # Reads the PR (its head, its base's tip) and its thread: at most two forge reads per distinct
  # base, one for the head, one for the base branch's history.
  @spec ledger(integer(), Ctx.t()) :: {:ok, ledger()} | {:error, term()}
  def ledger(pr_number, %Ctx{} = ctx) do
    with {:ok, pull} <- ctx.forge.get_pull(ctx.repo, pr_number, ctx.forge_opts),
         head when is_binary(head) <- Payload.head_sha(pull) || {:error, :no_head_sha},
         {:ok, comments} <- ctx.forge.list_comments(ctx.repo, pr_number, ctx.forge_opts) do
      passes =
        comments
        |> Enum.flat_map(&Protocol.conflict_passes(&1["body"], pr_number))
        |> Enum.uniq()

      base = known_base(Payload.base_sha(pull))
      held = held_bases(passes, base, head, ctx)
      stale = stale_bases(passes, held, base, ctx)
      {:ok, tally(passes, {held, stale}, {head, base, Payload.base_ref(pull)})}
    end
  end

  defp known_base(<<_::binary-size(40)>> = sha), do: sha
  defp known_base(_), do: :unknown

  defp tally(passes, {held, stale}, {head, base, branch}) do
    {legacy, recorded} = Enum.split_with(passes, &(&1.base == :legacy))
    closed? = fn %{base: b} -> MapSet.member?(held, b) or MapSet.member?(stale, b) end
    open = Enum.reject(recorded, closed?)
    resolved = Enum.filter(recorded, &MapSet.member?(held, &1.base))

    %{
      head: head,
      base: base,
      branch: branch || "la base",
      base_held?: is_binary(base) and MapSet.member?(held, base),
      rework: Enum.count(open, &(&1.stage == :rework)),
      chief: Enum.count(open, &(&1.stage == :chief)),
      resolved: length(resolved),
      episodes: (resolved |> Enum.map(& &1.base) |> Enum.uniq() |> length()) + length(legacy),
      legacy: length(legacy),
      stale: Enum.count(recorded, &MapSet.member?(stale, &1.base)),
      episode: episode(open, base)
    }
  end

  defp episode([%{base: b} | _], _base) when is_binary(b), do: String.slice(b, 0, 8)
  defp episode([_ | _], _base), do: "unknown"
  defp episode([], b) when is_binary(b), do: String.slice(b, 0, 8)
  defp episode([], _base), do: "unknown"

  # The bases the head holds, the base branch's tip among them. An integration that cannot be read
  # is not one: its passes stay open.
  defp held_bases(passes, base, head, %Ctx{} = ctx) do
    passes
    |> Enum.map(& &1.base)
    |> Kernel.++([base])
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.filter(&holds?(head, &1, ctx, :integration))
    |> MapSet.new()
  end

  # The open passes' bases that left the base branch's history. A forge that no longer knows the
  # SHA (404) says it left; any other failure keeps the pass open.
  defp stale_bases(_passes, _held, :unknown, _ctx), do: MapSet.new()

  defp stale_bases(passes, held, base, %Ctx{} = ctx) do
    passes
    |> Enum.map(& &1.base)
    |> Enum.filter(&(is_binary(&1) and not MapSet.member?(held, &1)))
    |> Enum.uniq()
    |> Enum.reject(&holds?(base, &1, ctx, :history))
    |> MapSet.new()
  end

  defp holds?(ref, sha, %Ctx{} = ctx, read) do
    case ctx.forge.contains_commit(ctx.repo, ref, sha, ctx.forge_opts) do
      {:ok, held?} ->
        held?

      {:error, {:http, 404, _}} when read == :history ->
        false

      {:error, why} ->
        Logger.warning(
          "Remediation: #{ctx.repo} — whether #{String.slice(ref, 0, 8)} holds conflict base " <>
            "#{String.slice(sha, 0, 8)} is unreadable (#{inspect(why)}) — its passes stay open"
        )

        read == :history
    end
  end

  # Every stage that dispatches a pod reads the ledger first.
  # - A head that already holds the base's tip has no conflict with it: the forge's flag is still
  #   being computed, or names another refusal. No pass would integrate anything; the next poll
  #   retries the merge.
  # - The ceiling is checked when a conflict opens, never in the middle of one.
  defp with_ledger(pr_number, head, %Ctx{} = ctx, stage) do
    case ledger(pr_number, ctx) do
      {:ok, %{base_held?: true}} ->
        Logger.warning(
          "Remediation: PR #{ctx.repo}##{pr_number} reported not mergeable, but its head already " <>
            "holds its base's tip — no conflict to resolve; the merge is retried on the next poll"
        )

        {:skipped, {:conflict_unconfirmed, pr_number}}

      {:ok, %{rework: 0, chief: 0, episodes: done} = ledger} ->
        if done >= episode_ceiling(),
          do:
            escalate_conflict(
              pr_number,
              head,
              {:conflict_ceiling, ledger, episode_ceiling()},
              ledger,
              ctx
            ),
          else: stage.(ledger)

      {:ok, ledger} ->
        stage.(ledger)

      {:error, why} ->
        escalate_conflict(pr_number, head, {:conflict_budget_unreadable, why}, nil, ctx)
    end
  end

  defp episode_ceiling, do: Application.fetch_env!(:lcars_fleet, :pilot_conflict_episode_ceiling)

  # The fleet's outsider pass has its own switch. Disabling the external diagnosis
  # engine must not disable a pass that uses only forge markers and role dispatch.
  defp exception_stage(pr_number, head, ledger, %Ctx{} = ctx) do
    # Exhausted producer rounds reach the outsider only through here; name a disabled stage.
    if exception_pass_enabled?() do
      do_exception_stage(pr_number, head, ledger, ctx)
    else
      escalate_exhausted(pr_number, head, :exception_pass_disabled, ledger, ctx)
    end
  end

  defp exception_pass_enabled?,
    do: Application.get_env(:lcars_fleet, :pilot_conflict_exception_pass?, false)

  defp do_exception_stage(pr_number, head, ledger, %Ctx{} = ctx) do
    case exception_stage_decision({:ok, ledger.chief}) do
      :dispatch ->
        # Skips escalate, including busy roles; nothing ran, so nothing is recorded.
        case dispatch_exception_rework(pr_number, head, ledger, ctx) do
          {:skipped, why} ->
            Logger.warning(
              "Remediation: PR #{ctx.repo}##{pr_number} chief exception pass NOT dispatched " <>
                "(#{inspect(why)}) — escalating to the arch rather than dropping the conflict"
            )

            escalate_exhausted(
              pr_number,
              head,
              {:exception_pass_undispatchable, why},
              ledger,
              ctx
            )

          other ->
            other
        end

      :escalate ->
        escalate_exhausted(pr_number, head, :exception_pass_spent, ledger, ctx)
    end
  end

  @doc false
  # The count is the open chief passes of the conflict in progress, not of the PR.
  @spec exception_stage_decision({:ok, integer()} | {:error, term()}) :: :dispatch | :escalate
  def exception_stage_decision({:ok, spent}) when is_integer(spent) and spent < 1, do: :dispatch
  def exception_stage_decision(_), do: :escalate

  # The exception brief speaks to an outsider, not an owner resuming their own work.
  defp dispatch_exception_rework(pr_number, head, ledger, %Ctx{} = ctx) do
    signature = Protocol.conflict_pass_marker(:chief, pr_number, ledger.chief + 1, ledger.base)

    # Use the PR target base in the human-facing report as well as in the tier-0 quarantine.
    base = Keyword.fetch!(ctx.opts, :pr_base_branch)

    body =
      "⚠ Conflit de merge avec `#{base}`. Passe d'exception : le **chief** tente une dernière " <>
        "résolution avant escalade humaine — il intègre `origin/#{base}`, résout, et re-livre sur " <>
        "CETTE PR ; les juges re-jugeront le nouveau head.\n\n" <> signature

    # Resolver and promotion signatory are separate capabilities; changing one must not move the other.
    :conflict_rework_exception
    |> RoleDispatch.dispatch(pr_number, head, Fleet.Project.Roles.conflict_resolver_role(), ctx)
    |> record_pass(pr_number, signature, body, ctx)
  end

  # A pass is recorded once its pod is dispatched, never before: a pass that did not run spends no
  # budget (the `ci-red` marker's rule). The in-flight lock the dispatch takes keeps a second
  # dispatch from overtaking the record. A record that fails leaves a pass that ran unrecorded: it
  # is logged as an error, and that pass will not count.
  defp record_pass({:ok, _} = started, pr_number, signature, body, %Ctx{} = ctx) do
    comment_opts =
      ctx.forge_opts
      |> Keyword.put(:dedup_signature, signature)
      |> Keyword.put(:dedup_any_author, true)

    case ctx.forge.post_comment(ctx.repo, pr_number, body, comment_opts) do
      {:ok, _} ->
        started

      {:error, why} ->
        Logger.error(
          "Remediation: PR #{ctx.repo}##{pr_number} conflict pass dispatched but NOT recorded " <>
            "(#{inspect(why)}) — it ran, and will not count against the conflict's budget"
        )

        started
    end
  end

  defp record_pass(not_started, _pr_number, _signature, _body, _ctx), do: not_started

  defp escalate_exhausted(pr_number, head, detail, ledger, %Ctx{} = ctx),
    do:
      escalate_conflict(
        pr_number,
        head,
        {:conflict_rework_exhausted, ledger, detail},
        ledger,
        ctx
      )

  # One escalation comment per conflict: a later one, on another base, is explained again.
  defp escalate_conflict(pr_number, head, reason, ledger, %Ctx{} = ctx) do
    ArchEscalation.escalate_merge_blocked(
      Ctx.arch_seams(ctx),
      pr_number,
      head,
      :conflict,
      reason,
      episode: escalation_episode(reason, ledger)
    )
  end

  defp escalation_episode({:conflict_ceiling, _ledger, ceiling}, _), do: "ceiling-#{ceiling}"
  defp escalation_episode(_reason, %{episode: episode}), do: episode
  defp escalation_episode(_reason, nil), do: nil

  # Producer budget shares the review policy; returned budget/read errors escalate directly,
  # exhaustion tries the outsider stage.
  defp producer_stage(pr_number, head, %Ctx{} = ctx) do
    with {:ok, {issue_n, _producer}} <- RoleDispatch.parse_feature_branch_or_skip(head),
         {:ok, budget} <- Ctx.rework_budget(ctx, issue_n) do
      with_ledger(pr_number, head, ctx, &producer_or_chief(pr_number, head, budget, &1, ctx))
    else
      {:skipped, _} = skip ->
        skip

      {:error, err_reason} ->
        escalate_conflict(pr_number, head, {:conflict_budget_unreadable, err_reason}, nil, ctx)
    end
  end

  defp producer_or_chief(pr_number, head, budget, ledger, %Ctx{} = ctx) do
    log_opening(pr_number, ledger, ctx)

    if ledger.rework < budget,
      do: dispatch_conflict_rework(pr_number, head, ledger.rework + 1, budget, ledger, ctx),
      else: exception_stage(pr_number, head, ledger, ctx)
  end

  # A conflict opening is a lifecycle milestone: the operator sees the regime (how many conflicts
  # this PR has resolved) without reading its thread.
  defp log_opening(pr_number, %{rework: 0, chief: 0} = ledger, %Ctx{} = ctx) do
    Logger.info(
      "Remediation: PR #{ctx.repo}##{pr_number} conflict opened against #{ledger.branch} " <>
        "@ #{ledger.episode} — #{ledger.episodes} conflict(s) resolved before it"
    )
  end

  defp log_opening(_pr_number, _ledger, _ctx), do: :ok

  defp dispatch_conflict_rework(pr_number, head, round, budget, ledger, %Ctx{} = ctx) do
    signature = Protocol.conflict_pass_marker(:rework, pr_number, round, ledger.base)

    base = Keyword.fetch!(ctx.opts, :pr_base_branch)

    body =
      "⚠ Conflit de merge avec `#{base}` (des briques sœurs ont atterri depuis la coupe de cette " <>
        "branche). Rework automatique round #{round}/#{budget} : le producteur intègre " <>
        "`origin/#{base}`, résout, et re-livre sur CETTE PR — les juges re-jugeront le nouveau " <>
        "head.\n\n" <> signature

    :conflict_rework
    |> RoleDispatch.dispatch(pr_number, head, producer_of!(head), ctx)
    |> record_pass(pr_number, signature, body, ctx)
  end

  # The caller already validated this feature-branch shape.
  defp producer_of!(head) do
    {:ok, {_issue_n, producer}} = Protocol.parse_feature_branch(head)
    producer
  end
end
