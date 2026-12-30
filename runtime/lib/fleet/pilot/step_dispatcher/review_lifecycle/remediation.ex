defmodule Fleet.Pilot.StepDispatcher.ReviewLifecycle.Remediation do
  @moduledoc """
  Routes review rework and merge refusals to RoleDispatch, ConflictLadder or ArchEscalation.
  Judge rework compares forge review/publish counts with the engraved card's budget;
  returned unreadable budget/count errors escalate. Policy-refused merges inspect CI
  even when the card ignores CI for jury admission.

  Two CI markers serve different paths: pre-jury ci-red is written on the PR before
  dispatch; post-merge-refusal ci-rework is written on the issue after a success return.
  Neither is an atomic reservation. Failed writes and admission failures can make the
  recorded count differ from work actually started; see the corresponding helpers.
  """

  require Logger

  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Remediation.CiInfra
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Remediation.ConflictLadder

  alias Fleet.Forge.Payload
  alias Fleet.Forge.Protocol
  alias Fleet.Pilot.StepDispatcher.ArchEscalation

  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.CiGate
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Ctx
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.RoleDispatch

  @doc """
  Reworks with the producer parsed from the feature branch. The caller has already
  classified the verdict. Publish failures above the card budget escalate first;
  otherwise review rounds at or below budget permit dispatch. Returned read errors
  escalate, while malformed data or missing required fields can raise.
  """
  @spec dispatch_rework(integer(), String.t(), Ctx.t()) ::
          {:ok, tuple()} | {:skipped, term()} | {:error, term()}
  def dispatch_rework(pr_number, head, %Ctx{} = ctx) do
    case Protocol.parse_feature_branch(head) do
      {:ok, {issue_n, producer_role}} ->
        with {:ok, budget} <- Ctx.rework_budget(ctx, issue_n),
             {:ok, rounds} <-
               ctx.forge.count_change_request_rounds(ctx.repo, pr_number, ctx.forge_opts),
             # Same budget bounds consecutive same-base publish failures.
             {:ok, publish_fails} <-
               count_publish_failures(ctx, issue_n) do
          rework_verdict(pr_number, head, producer_role, ctx, {budget, rounds, publish_fails})
        else
          # Unverifiable brake escalates instead of looping blind.
          {:error, reason} ->
            ArchEscalation.escalate_rework(
              Ctx.arch_seams(ctx),
              pr_number,
              head,
              {:budget_unreadable, reason}
            )
        end

      :error ->
        {:skipped, :not_fleet_branch}
    end
  end

  defp ci_pending_or_stalled(pr_number, head, %Ctx{} = ctx) do
    case CiGate.pending_stalled?(pr_number, head, ctx) do
      :stalled ->
        Logger.info(
          "StepDispatcher: PR #{ctx.repo}##{pr_number} — CI PENDANTE au-delà de la borne → arch"
        )

        ArchEscalation.escalate_merge_blocked(
          Ctx.arch_seams(ctx),
          pr_number,
          head,
          :ci_stalled,
          "plus de #{div(CiGate.pending_deadline_sec(), 60)} min sans verdict sur la tête de la PR, " <>
            "et rien ne la fait avancer : aucun run vivant, ou une file sur un runner inactif"
        )

      _waiting_or_unknown ->
        {:skipped, :ci_pending}
    end
  end

  # Publication failures take precedence over review rounds: another rework cannot help
  # if its output repeatedly fails to reach the forge. Both use the same card budget.
  defp rework_verdict(pr_number, head, producer_role, ctx, {budget, rounds, publish_fails}) do
    cond do
      publish_fails > budget ->
        ArchEscalation.escalate_publish_failures(
          Ctx.arch_seams(ctx),
          pr_number,
          head,
          %{publish_failures: publish_fails, budget: budget}
        )

      rounds <= budget ->
        RoleDispatch.dispatch(:rework, pr_number, head, producer_role, ctx)

      true ->
        ArchEscalation.escalate_rework(
          Ctx.arch_seams(ctx),
          pr_number,
          head,
          %{rounds: rounds, budget: budget}
        )
    end
  end

  # Post-merge CI rework needs a separate counter because failed CI creates no review verdict.
  # Write its marker only after a success return; busy/capacity skips consume no counted round.
  defp dispatch_ci_rework(pr_number, head, %Ctx{} = ctx) do
    case Protocol.parse_feature_branch(head) do
      {:ok, {issue_n, _producer_role}} ->
        with {:ok, budget} <- Ctx.rework_budget(ctx, issue_n),
             {:ok, spent} <-
               ctx.forge.count_comments_marked(
                 ctx.repo,
                 issue_n,
                 Protocol.ci_rework_prefix(issue_n),
                 ctx.forge_opts
               ) do
          ci_rework_verdict(pr_number, head, issue_n, ctx, {budget, spent})
        else
          {:error, reason} ->
            ArchEscalation.escalate_rework(
              Ctx.arch_seams(ctx),
              pr_number,
              head,
              {:budget_unreadable, reason}
            )
        end

      :error ->
        {:skipped, :not_fleet_branch}
    end
  end

  defp ci_rework_verdict(pr_number, head, issue_n, ctx, {budget, spent}) do
    if spent >= budget do
      ArchEscalation.escalate_rework(
        Ctx.arch_seams(ctx),
        pr_number,
        head,
        %{ci_reworks: spent, budget: budget}
      )
    else
      record_ci_rework(pr_number, head, issue_n, ctx, dispatch_rework(pr_number, head, ctx))
    end
  end

  defp record_ci_rework(pr_number, head, issue_n, %Ctx{} = ctx, {:ok, _} = dispatched) do
    sha = head_sha(head, pr_number, ctx)
    marker = Protocol.ci_rework_marker(issue_n, sha)

    body =
      "⚠ Rework demandé par une CI ROUGE (aucune review ne l'a demandé) — le round est compté : " <>
        "les reworks CI s'accumulent sur ce ticket, l'architecte est saisi au-delà du budget de la " <>
        "carte.\n\n" <> marker

    case ctx.forge.post_comment(ctx.repo, issue_n, body, ctx.forge_opts) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        # Marker failure undercounts a successful dispatch; there is no rollback or repair here.
        # Conversely, wake_unreached admission is not counted because it returns an error.
        Logger.warning(
          "StepDispatcher: ci-rework marker NOT recorded on #{ctx.repo}##{issue_n} " <>
            "(#{inspect(reason)}) — ce round ne comptera pas dans le frein"
        )
    end

    dispatched
  end

  defp record_ci_rework(_pr_number, _head, _issue_n, %Ctx{}, not_dispatched), do: not_dispatched

  # Minimal forge seams without the optional publish counter read zero failures.
  defp count_publish_failures(%Ctx{} = ctx, issue_n) do
    if Fleet.Opts.exported?(ctx.forge, :count_publish_failures, 3) do
      ctx.forge.count_publish_failures(ctx.repo, issue_n, ctx.forge_opts)
    else
      {:ok, 0}
    end
  end

  @doc """
  Re-reads the PR to distinguish merged, closed, draft, policy, conflict and unknown.
  Merged state converges terminal guards without claiming authorship of the merge;
  closed/draft skip, policy inspects CI and re-requests, conflict enters ConflictLadder,
  and unknown escalates. A returned PR read error classifies as unknown.

  A merge call that got no answer (`{:transport, _}`: its delay, a cut connection) is an unknown
  outcome, never a refusal: merged converges, closed and draft skip, anything else escalates
  `:merge_unanswered` — never the policy or conflict routing, whose fields would only describe a
  PR the forge may be merging. A base that holds the head while the forge refused to mark the PR
  merged (`{:head_in_base_unmarked, facts}`, from `MergeAndPromote`) escalates `:merged_unmarked`.

  ConflictLadder can diagnose/resolve mechanically, request bounded local producer
  work, try an exception role or escalate. Diagnosis and exception passes have separate
  feature flags; local resolution does not require pod forge credentials.
  """
  @spec route_merge_failure(integer(), String.t(), term(), Ctx.t()) ::
          {:ok, tuple()} | {:skipped, term()} | {:error, term()}
  def route_merge_failure(pr_number, head, reason, ctx)

  # The base holds the head, the forge refused to mark the PR merged (`MergeAndPromote`): nothing
  # mechanical is left, the architect carries the forge's answer to the human — once per head.
  def route_merge_failure(pr_number, head, {:head_in_base_unmarked, facts}, %Ctx{} = ctx) do
    ArchEscalation.escalate_merge_blocked(
      Ctx.arch_seams(ctx),
      pr_number,
      head,
      :merged_unmarked,
      facts,
      episode: String.slice(facts.head_sha, 0, 8)
    )
  end

  # The merge call got NO answer (its delay, a cut connection): its outcome is unknown, never a
  # refusal — the PR's fields say nothing of why it is not merged, so they are not classified into
  # a protection block (asterion PR #80, cyclops PR #649, escalated as branch-protection). The base
  # was already read by `MergeAndPromote`; merged since, it converges, else the architect is told.
  def route_merge_failure(pr_number, head, {:transport, _exception} = reason, %Ctx{} = ctx) do
    case classify_merge_failure(pr_number, ctx) do
      :merged -> converge_out_of_band(pr_number, head, ctx)
      :closed -> route_classified(:closed, pr_number, head, reason, ctx)
      :draft -> route_classified(:draft, pr_number, head, reason, ctx)
      _unanswered -> escalate_unanswered_merge(pr_number, head, reason, ctx)
    end
  end

  def route_merge_failure(pr_number, head, reason, %Ctx{} = ctx),
    do: route_classified(classify_merge_failure(pr_number, ctx), pr_number, head, reason, ctx)

  # Exactly one new attempt per lifted escalation: lifting `lcars-awaits-arch` lets the next pass
  # promote again, and `MergeAndPromote` reads the base before its POST. The marker is the head's:
  # the same head failing again puts the label back under the same comment, a new head gets its
  # own.
  defp escalate_unanswered_merge(pr_number, head, {:transport, exception}, %Ctx{} = ctx) do
    ArchEscalation.escalate_merge_blocked(
      Ctx.arch_seams(ctx),
      pr_number,
      head,
      :merge_unanswered,
      %{
        exception: exception,
        timeout_ms: Fleet.Forge.Client.merge_receive_timeout(ctx.forge_opts),
        base: Keyword.get(ctx.opts, :pr_base_branch)
      },
      episode: head_episode(head, pr_number, ctx)
    )
  end

  defp head_episode(head, pr_number, %Ctx{} = ctx) do
    case head_sha(head, pr_number, ctx) do
      ^head -> nil
      sha -> String.slice(sha, 0, 8)
    end
  end

  defp route_classified(class, pr_number, head, reason, %Ctx{} = ctx) do
    case class do
      :merged ->
        # Converge stage/close guards after an observed external merge, without adding our seal claim.
        # An unparseable head returns merged without guessing its parent issue.
        converge_out_of_band(pr_number, head, ctx)

      :closed ->
        Logger.info(
          "StepDispatcher: PR #{ctx.repo}##{pr_number} closed (human cancellation) → merge abandoned"
        )

        {:skipped, {:cancelled, pr_number}}

      :draft ->
        {:skipped, {:draft, pr_number}}

      :policy ->
        reconverge_policy(pr_number, head, ctx)

      # A classified conflict can reuse the existing PR via the ladder; unknown causes must not guess.
      :conflict ->
        ConflictLadder.run(pr_number, head, reason, ctx)

      :unknown ->
        ArchEscalation.escalate_merge_blocked(
          Ctx.arch_seams(ctx),
          pr_number,
          head,
          :unknown,
          reason
        )
    end
  end

  defp converge_out_of_band(pr_number, head, %Ctx{} = ctx) do
    case RoleDispatch.parse_feature_branch_or_skip(head) do
      {:ok, {issue_n, producer}} ->
        case Fleet.Pilot.MergeAndPromote.converge_out_of_band_merge(
               ctx.forge,
               ctx.repo,
               pr_number,
               issue_n,
               ctx.forge_opts,
               base_branch: Keyword.fetch!(ctx.opts, :pr_base_branch),
               producer: producer
             ) do
          :ok -> {:ok, {:merged, pr_number}}
          {:error, _} = err -> err
        end

      {:skipped, _} ->
        {:ok, {:merged, pr_number}}
    end
  end

  @doc """
  Pre-jury CI red on the PR's head, in three steps — each recorded by a marker comment on the PR,
  keyed on the head's first eight hex digits (or `unknown`):

    1. `[ci-rerun:pr-N:sha8]` — the failed jobs of the head's `pull_request` runs are re-run, once
       per head. A flaky test clears without sending the producer anywhere; the gate then waits on
       the live run.
    2. `[ci-red:pr-N:sha8]` — red again (or nothing re-runnable): the producer reworks. The marker
       is posted AFTER the rework is dispatched, so it means « a rework of this head was
       queued » — a dispatch whose wake was not confirmed (`{:error, {:wake_unreached, …}}`)
       included: its order is queued, and the pod pulls it.
    3. Red on a head that already carries its `ci-red` marker: the producer handed the same head
       back, and it is still red. Escalated to the architect (`:ci_red_unchanged`).

  At least two `ci-red` markers for other heads escalate a new one (`:ci_red_loop`). Markers count
  comments, not distinct SHAs, and do not check their author. An unreadable comment list skips.

  A RUN STILL IN FLIGHT comes before all of this: while a `pull_request` run of the head has not
  ended (`CiGate.live_status?/1` on its `status`), the red is not decided — a job failed, another
  still runs, the run has no conclusion. Nothing is re-run, nobody reworks, no marker is posted:
  `{:skipped, {:ci_red_run_in_flight, sha8}}`, until the forge ends the run (it bounds it, as for
  the gate). A run list that cannot be read waits for nothing: the steps decide, as before.

  INFRASTRUCTURE RED (`Remediation.CiInfra`), checked after the two escalations above and before
  step 1: when the end of the log of a failed job of the head's failed `pull_request` run carries
  an infrastructure signature (`CiInfra.signatures/0`), the producer is not dispatched and no
  `ci-red` marker is posted. The immediate re-run of step 1 is replaced by paced ones:

    * `[ci-infra:pr-N:sha8]` — first sighting: nothing is re-run, the red waits
      (`{:skipped, {:ci_red_infra_wait, sha8}}`);
    * `[ci-infra-rerun-1:pr-N:sha8]` — at least `CiInfra.first_rerun_after_sec/0` (15 min) after
      the first sighting, the failed jobs are re-run;
    * `[ci-infra-rerun-2:pr-N:sha8]` — red again with a signature, at least
      `CiInfra.second_rerun_after_sec/0` (1 h) after the first re-run, a second time;
    * red again with a signature after both: escalated to the architect (`:ci_red_infra`).

  Delays are measured on the markers' forge timestamps. A re-run marker is posted BEFORE its
  re-run, so a step is never replayed on the same head; a re-run the forge refuses escalates
  (`:ci_red_infra`). A red whose jobs or logs cannot be read, or whose marker timestamp cannot,
  takes the three steps above: the classification is a shortcut, never a condition.

  A BLOCKER OPEN ON THE TICKET parks all three escalations (`:ci_red_unchanged`, `:ci_red_loop`,
  `:ci_red_infra`): while the PR's ticket depends on an open issue on the forge, nothing is
  escalated — `{:skipped, {:ci_red_parked, blocker}}`, logged once per head and blocker, nothing
  written on the forge. The blocker closed, the next pass escalates as before. Dependencies that
  cannot be read escalate. The steps that are not escalations do not read them.

  ⚠ BEFORE STEP 3, THIS WAS A SILENT, ENDLESS SKIP (beta, cyclops#177, 2026-10-18): a flaky job
  failed the PR's run, the producer reworked, could only hand back the same head, and every later
  poll answered `ci_red_already_signalled` — no label, no escalation, a ticket stuck for a day. The
  producer's own `ci_trial` had run green meanwhile, but a dispatched run posts no commit status.
  """
  @spec ci_red_rework(integer(), String.t(), String.t(), Ctx.t()) ::
          {:ok, tuple()} | {:skipped, term()} | {:error, term()}
  def ci_red_rework(pr_number, head, message, %Ctx{} = ctx) do
    sha8 = message |> extract_sha8() || "unknown"

    case pull_request_runs_in_flight(pr_number, sha8, ctx) do
      [] ->
        ci_red_marked_step(pr_number, head, sha8, message, ctx)

      run_ids ->
        Logger.info(
          "StepDispatcher: PR #{ctx.repo}##{pr_number} CI red on #{sha8}, pull_request run(s) " <>
            "#{Enum.map_join(run_ids, ", ", &"##{&1}")} still in flight — waiting for their end"
        )

        {:skipped, {:ci_red_run_in_flight, sha8}}
    end
  end

  defp ci_red_marked_step(pr_number, head, sha8, message, %Ctx{} = ctx) do
    case ctx.forge.list_comments(ctx.repo, pr_number, ctx.forge_opts) do
      {:ok, comments} ->
        ci_red_step(comments, pr_number, head, sha8, message, ctx)

      # A returned comment-read error skips instead of dispatching without dedup evidence.
      {:error, reason} ->
        {:skipped, {:ci_red_marker_unreadable, reason}}
    end
  end

  # The head's `pull_request` runs that have not ended (`CiGate.live_status?/1`): a job already
  # failed, another still runs, and the run has no conclusion yet (als-app#167, 2026-11-10) — the
  # red is not decided. Waiting adds no delay of its own: the forge bounds the run, as for the
  # gate. A read that fails, or a head that cannot be read, waits for nothing: the steps below
  # decide, as before.
  defp pull_request_runs_in_flight(pr_number, sha8, %Ctx{} = ctx) do
    case head_runs(pr_number, sha8, ctx) do
      {:ok, runs} when is_list(runs) ->
        for %{"id" => id, "event" => "pull_request"} = run <- runs,
            CiGate.live_status?(Map.get(run, "status")),
            do: id

      _unreadable ->
        []
    end
  end

  # The two escalations come first and read no log: they exist so that a head handed back
  # unchanged does not loop (cyclops#177), whatever made it red.
  defp ci_red_step(comments, pr_number, head, sha8, message, %Ctx{} = ctx) do
    bodies = Enum.map(comments, &(Map.get(&1, "body") || ""))

    cond do
      marked?(bodies, ci_red_marker(pr_number, sha8)) ->
        unless_blocked(pr_number, head, sha8, :ci_red_unchanged, ctx, fn ->
          escalate_ci(pr_number, head, ctx, :ci_red_unchanged, message)
        end)

      count_ci_red(bodies, pr_number) >= 2 ->
        unless_blocked(pr_number, head, sha8, :ci_red_loop, ctx, fn ->
          escalate_ci(pr_number, head, ctx, :ci_red_loop, message)
        end)

      true ->
        case infra_red(comments, pr_number, sha8, ctx) do
          {:infra, red} ->
            red = Map.merge(red, %{bodies: bodies, sha8: sha8, message: message})
            infra_step(red, pr_number, head, ctx)

          :ordinary ->
            ordinary_red_step(bodies, pr_number, head, sha8, message, ctx)
        end
    end
  end

  defp ordinary_red_step(bodies, pr_number, head, sha8, message, %Ctx{} = ctx) do
    if sha8 != "unknown" and not marked?(bodies, ci_rerun_marker(pr_number, sha8)),
      do: rerun_or_rework(pr_number, head, sha8, message, ctx),
      else: rework_then_mark(pr_number, head, sha8, message, ctx)
  end

  defp marked?(bodies, marker), do: Enum.any?(bodies, &String.contains?(&1, marker))

  # `{:infra, red}` when a failed job's log carries a signature and the thread's markers can be
  # timed; `:ordinary` otherwise, its reason logged — never a wait, never an escalation.
  defp infra_red(comments, pr_number, sha8, %Ctx{} = ctx) do
    with {:ok, run_ids} <- failed_runs_of_head(pr_number, sha8, ctx),
         {:infra, signature, job} <- CiInfra.classify(run_ids, ctx),
         stage when not is_tuple(stage) or elem(stage, 0) != :ordinary <-
           CiInfra.stage(comments, pr_number, sha8, DateTime.utc_now()) do
      {:infra, %{signature: signature, job: job, run_ids: run_ids, stage: stage}}
    else
      {:ordinary, :no_signature} ->
        :ordinary

      why ->
        Logger.info(
          "StepDispatcher: PR #{ctx.repo}##{pr_number} CI red on #{sha8} not classified " <>
            "(#{inspect(why)}) — ordinary path"
        )

        :ordinary
    end
  end

  defp infra_step(%{stage: :first_sighting} = red, pr_number, head, %Ctx{} = ctx) do
    marker = CiInfra.seen_marker(pr_number, red.sha8)

    body =
      "**CI** — rouge d'INFRASTRUCTURE sur #{red.sha8} : `#{red.signature}` dans le " <>
        "journal du job `#{red.job}`. Le producteur n'est pas repris : les jobs en échec " <>
        "seront relancés dans #{div(CiInfra.first_rerun_after_sec(), 60)} min au plus tôt, " <>
        "puis encore " <>
        "#{div(CiInfra.second_rerun_after_sec(), 60)} min plus tard si le rouge persiste ; " <>
        "ensuite, l'architecte.\n\n#{marker}"

    case ctx.forge.post_comment(ctx.repo, pr_number, body, dedup(ctx, marker)) do
      {:ok, _} ->
        {:skipped, {:ci_red_infra_wait, red.sha8}}

      # Without its marker the red has no forge clock: it is not paced, it takes the ordinary
      # path.
      {:error, why} ->
        Logger.warning(
          "StepDispatcher: PR #{ctx.repo}##{pr_number} infra red on #{red.sha8}, marker NOT " <>
            "posted (#{inspect(why)}) — ordinary path"
        )

        ordinary_red_step(red.bodies, pr_number, head, red.sha8, red.message, ctx)
    end
  end

  defp infra_step(%{stage: {:wait, _step}} = red, _pr_number, _head, %Ctx{}),
    do: {:skipped, {:ci_red_infra_wait, red.sha8}}

  defp infra_step(%{stage: {:rerun, step}} = red, pr_number, head, %Ctx{} = ctx) do
    marker = CiInfra.rerun_marker(pr_number, red.sha8, step)

    body =
      "**CI** — rouge d'INFRASTRUCTURE sur #{red.sha8} (`#{red.signature}`) : relance " <>
        "#{step}/2 des jobs en échec du run " <>
        Enum.map_join(red.run_ids, ", ", &"##{&1}") <> ".\n\n#{marker}"

    # The marker goes first: a paced re-run is never replayed on the same head, even when the
    # re-run call then fails (which escalates).
    case ctx.forge.post_comment(ctx.repo, pr_number, body, dedup(ctx, marker)) do
      {:ok, :already} ->
        {:skipped, {:ci_red_infra_wait, red.sha8}}

      {:ok, _} ->
        rerun_step(red, step, pr_number, head, ctx)

      {:error, why} ->
        {:skipped, {:ci_red_infra_unmarked, why}}
    end
  end

  defp infra_step(%{stage: :exhausted} = red, pr_number, head, %Ctx{} = ctx),
    do: escalate_infra(Map.merge(red, %{reruns: 2, refused: nil}), pr_number, head, ctx)

  defp rerun_step(red, step, pr_number, head, %Ctx{} = ctx) do
    rerun_fun = Keyword.get(ctx.opts, :rerun_fun, &default_rerun/4)

    case rerun_each(red.run_ids, rerun_fun, ctx) do
      {:ok, run_ids} ->
        {:ok, {:ci_infra_rerun, pr_number, step, run_ids}}

      {:error, why} ->
        escalate_infra(Map.merge(red, %{reruns: step - 1, refused: why}), pr_number, head, ctx)
    end
  end

  defp escalate_infra(red, pr_number, head, %Ctx{} = ctx) do
    unless_blocked(pr_number, head, red.sha8, :ci_red_infra, ctx, fn ->
      escalate_infra_now(red, pr_number, head, ctx)
    end)
  end

  defp escalate_infra_now(red, pr_number, head, %Ctx{} = ctx) do
    Logger.warning(
      "StepDispatcher: PR #{ctx.repo}##{pr_number} CI :ci_red_infra on #{red.sha8} — " <>
        "#{red.signature}, #{red.reruns} paced re-run(s)"
    )

    ArchEscalation.escalate_merge_blocked(
      Ctx.arch_seams(ctx),
      pr_number,
      head,
      :ci_red_infra,
      Map.take(red, [:sha8, :signature, :job, :run_ids, :reruns, :refused, :message])
    )
  end

  # A CI-red escalation (`:ci_red_unchanged`, `:ci_red_loop`, `:ci_red_infra`) waits while the
  # PR's ticket declares an OPEN blocker on the forge: the architect said « this red waits for that
  # ticket » with the edge (`dependency_add`, `depends_on`, carried by `supersedes`), and every
  # pass re-emitted the label and the mandate meanwhile (cyclops#534, blocked by #536,
  # 2026-11-11). The edge is the only signal. A closed blocker holds nothing, and its closure
  # brings the escalation back unchanged — usually on a head still red, which is the architect's
  # cue to re-run or rebase. Unreadable dependencies escalate: a lost escalation is worse than a
  # duplicate. Nothing is written on the forge while it waits; the log says it once per
  # (PR, head, blocker).
  defp unless_blocked(pr_number, head, sha8, class, %Ctx{} = ctx, escalate) do
    case open_blockers(head, ctx) do
      {:ok, [blocker | _]} ->
        trace_parked(pr_number, sha8, class, blocker, ctx)
        {:skipped, {:ci_red_parked, blocker}}

      {:ok, []} ->
        Process.delete(parked_key(ctx, pr_number))
        escalate.()

      {:error, why} ->
        Logger.warning(
          "StepDispatcher: PR #{ctx.repo}##{pr_number} CI #{inspect(class)} on #{sha8}, " <>
            "dependencies UNREADABLE (#{inspect(why)}) — escalated as if unblocked"
        )

        Process.delete(parked_key(ctx, pr_number))
        escalate.()
    end
  end

  # The ticket's open blockers, as admission reads them (`Poller.Lease`). A head that names no
  # ticket has none to read: the escalation itself skips it (`:not_fleet_branch`).
  defp open_blockers(head, %Ctx{} = ctx) do
    case Protocol.parse_feature_branch(head) do
      {:ok, {issue_n, _role}} -> read_open_blockers(issue_n, ctx)
      :error -> {:ok, []}
    end
  end

  defp read_open_blockers(issue_n, %Ctx{} = ctx) do
    if Fleet.Opts.exported?(ctx.forge, :issue_dependencies, 3) do
      ctx.forge.issue_dependencies(ctx.repo, issue_n, ctx.forge_opts) |> open_numbers()
    else
      {:error, :no_dependency_read}
    end
  end

  defp open_numbers({:ok, deps}) when is_list(deps) do
    if Enum.all?(deps, &is_map/1) do
      {:ok, for(%{"state" => "open", "number" => n} <- deps, is_integer(n), do: n)}
    else
      {:error, {:unexpected_dependencies, deps}}
    end
  end

  defp open_numbers(other), do: {:error, other}

  # The poller runs every pass in its own process: its dictionary remembers what was said.
  defp trace_parked(pr_number, sha8, class, blocker, %Ctx{} = ctx) do
    key = parked_key(ctx, pr_number)
    said = Process.get(key, MapSet.new())

    unless MapSet.member?(said, {sha8, blocker}) do
      Process.put(key, MapSet.put(said, {sha8, blocker}))

      # Warning: the level `fleet.log` keeps, where the escalation itself is logged.
      Logger.warning(
        "StepDispatcher: PR #{ctx.repo}##{pr_number} CI #{inspect(class)} on #{sha8} PARKED — " <>
          "its ticket depends on ##{blocker}, still open: no escalation until it is closed"
      )
    end
  end

  defp parked_key(%Ctx{} = ctx, pr_number), do: {__MODULE__, :ci_red_parked, ctx.repo, pr_number}

  defp ci_red_marker(pr_number, sha8), do: "[ci-red:pr-#{pr_number}:#{sha8}]"
  defp ci_rerun_marker(pr_number, sha8), do: "[ci-rerun:pr-#{pr_number}:#{sha8}]"

  # A forge that cannot re-run (no failed `pull_request` run, a moved head, a refused call) leaves
  # the producer's rework as before: the re-run is a shortcut, never a condition.
  defp rerun_or_rework(pr_number, head, sha8, message, %Ctx{} = ctx) do
    case rerun_failed_jobs(pr_number, sha8, ctx) do
      {:ok, run_ids} ->
        _ =
          ctx.forge.post_comment(
            ctx.repo,
            pr_number,
            "**CI** — rouge sur #{sha8} : les jobs en échec du run " <>
              Enum.map_join(run_ids, ", ", &"##{&1}") <>
              " sont relancés, une fois pour cette tête — un échec intermittent se lève sans " <>
              "reprise. Rouge encore, le producteur reprend.\n\n#{ci_rerun_marker(pr_number, sha8)}",
            dedup(ctx, ci_rerun_marker(pr_number, sha8))
          )

        {:ok, {:ci_rerun, pr_number, run_ids}}

      {:error, why} ->
        Logger.warning(
          "StepDispatcher: PR #{ctx.repo}##{pr_number} CI red on #{sha8}, no re-run " <>
            "(#{inspect(why)}) — producer rework"
        )

        rework_then_mark(pr_number, head, sha8, message, ctx)
    end
  end

  # A rework counts for the guards as soon as its order is queued. `{:error, {:wake_unreached,
  # …}}` comes after the enqueue (`Spawn.wake_outcome/3`), and the pod pulls its order anyway
  # (als-app #167, 2026-11-10: every rework of the chain returned it, none was marked, and the
  # guards saw nothing). Counting one rework too many escalates earlier — the safe direction
  # (architect, ticket #98). A busy or refused dispatch queued nothing and stays unmarked.
  defp rework_then_mark(pr_number, head, sha8, message, %Ctx{} = ctx) do
    case dispatch_rework(pr_number, head, ctx) do
      {:ok, _} = started ->
        mark_ci_red(pr_number, sha8, message, ctx)
        started

      {:error, {:wake_unreached, _pod_id, _role, _reason}} = queued ->
        mark_ci_red(pr_number, sha8, message, ctx)
        queued

      not_started ->
        not_started
    end
  end

  defp mark_ci_red(pr_number, sha8, message, %Ctx{} = ctx) do
    _ =
      ctx.forge.post_comment(
        ctx.repo,
        pr_number,
        "**CI** — #{message}\n\n#{ci_red_marker(pr_number, sha8)}",
        dedup(ctx, ci_red_marker(pr_number, sha8))
      )

    :ok
  end

  defp dedup(%Ctx{} = ctx, marker) do
    ctx.forge_opts
    |> Keyword.put(:dedup_signature, marker)
    |> Keyword.put(:dedup_any_author, true)
  end

  # The PR's statuses come from its `pull_request` runs only: a dispatched run (`ci_trial`) posts
  # none, so re-running it would clear nothing. The head is re-read, and must still be the red one.
  defp rerun_failed_jobs(pr_number, sha8, %Ctx{} = ctx) do
    rerun_fun = Keyword.get(ctx.opts, :rerun_fun, &default_rerun/4)

    with {:ok, ids} <- failed_runs_of_head(pr_number, sha8, ctx) do
      rerun_each(ids, rerun_fun, ctx)
    end
  end

  # The failed `pull_request` runs of the PR's head, re-read — only while it is still the red one.
  defp failed_runs_of_head(pr_number, sha8, %Ctx{} = ctx) do
    with {:ok, runs} <- head_runs(pr_number, sha8, ctx),
         [_ | _] = ids <- failed_pull_request_runs(runs) || {:error, :no_failed_pull_request_run} do
      {:ok, ids}
    end
  end

  # Every run of the PR's head, re-read — only while it is still the red one.
  defp head_runs(_pr_number, "unknown", %Ctx{}), do: {:error, :head_unknown}

  defp head_runs(pr_number, sha8, %Ctx{} = ctx) do
    runs_fun = Keyword.get(ctx.opts, :runs_for_sha_fun, &default_runs_for_sha/4)

    with {:ok, pull} <- ctx.forge.get_pull(ctx.repo, pr_number, ctx.forge_opts),
         sha when is_binary(sha) <- Payload.head_sha(pull) || {:error, :no_head_sha},
         true <- String.starts_with?(sha, sha8) || {:error, :head_moved} do
      runs_fun.(ctx.repo, sha, [], ctx.forge_opts)
    end
  end

  # Every failed run is re-run, or the first refusal is returned with its run.
  defp rerun_each(ids, rerun_fun, %Ctx{} = ctx) do
    Enum.reduce_while(ids, {:ok, ids}, fn id, acc ->
      case rerun_fun.(ctx.repo, id, :failed, ctx.forge_opts) do
        {:ok, _} -> {:cont, acc}
        {:error, why} -> {:halt, {:error, {:rerun_refused, id, why}}}
      end
    end)
  end

  defp failed_pull_request_runs(runs) when is_list(runs) do
    case for(
           %{"id" => id, "event" => "pull_request", "conclusion" => "failure"} <- runs,
           is_integer(id),
           do: id
         ) do
      [] -> nil
      ids -> ids
    end
  end

  defp failed_pull_request_runs(_), do: nil

  # Same runtime seam as CiGate: Actions is not a compile-time boundary export of the pilot.
  defp forge_actions,
    do: Application.get_env(:lcars_fleet, :forge_actions, Fleet.Forge.Client.Actions)

  defp default_runs_for_sha(repo, sha, filters, opts),
    do: forge_actions().runs_for_sha(repo, sha, filters, opts)

  defp default_rerun(repo, run_id, scope, opts),
    do: forge_actions().rerun(repo, run_id, scope, opts)

  @doc """
  Forwards the gate's classified CI cause and message to architect escalation.
  The observations can justify intervention without proving a particular runner failure.
  """
  @spec ci_stalled(integer(), String.t(), term(), String.t(), Ctx.t()) ::
          {:skipped, term()} | {:error, term()}
  def ci_stalled(pr_number, head, class, message, %Ctx{} = ctx),
    do: escalate_ci(pr_number, head, ctx, class, message)

  defp escalate_ci(pr_number, head, %Ctx{} = ctx, class, message) do
    Logger.warning(
      "StepDispatcher: PR #{ctx.repo}##{pr_number} CI #{inspect(class)} — #{message}"
    )

    # Preserve the CI class so escalation names its diagnosis instead of a generic merge failure.
    ArchEscalation.escalate_merge_blocked(Ctx.arch_seams(ctx), pr_number, head, class, message)
  end

  defp count_ci_red(bodies, pr_number) do
    prefix = "[ci-red:pr-#{pr_number}:"

    bodies
    |> Enum.filter(&String.contains?(&1, prefix))
    |> length()
  end

  # Extract the gate message's first eight-hex token without rereading a potentially moved head.
  # This is textual parsing, not a full-SHA identity guarantee.
  defp extract_sha8(message) do
    case Regex.run(~r/\b([0-9a-f]{8})\b/, message) do
      [_, sha8] -> sha8
      _ -> nil
    end
  end

  # Classify PR fields rather than infer Git conflict from the merge error text.
  defp classify_merge_failure(pr_number, %Ctx{} = ctx) do
    case ctx.forge.get_pull(ctx.repo, pr_number, ctx.forge_opts) do
      {:ok, pull} -> Fleet.Pilot.MergeOutcome.classify(pull)
      {:error, _} -> :unknown
    end
  end

  # Forge protection can require CI even when the card ignores it for jury admission.
  # Failure requests counted CI rework; pending uses the shared deadline.
  # Success, no status and returned read errors fall through to reviewer re-request handling.
  defp reconverge_policy(pr_number, head, %Ctx{} = ctx) do
    reconverge_on_ci(pr_number, head, ctx)
  end

  defp reconverge_on_ci(pr_number, head, %Ctx{} = ctx) do
    case ctx.forge.commit_ci_state(ctx.repo, head_sha(head, pr_number, ctx), ctx.forge_opts) do
      {:ok, :failure} ->
        Logger.info(
          "StepDispatcher: PR #{ctx.repo}##{pr_number} blocked by a RED CI → producer rework"
        )

        dispatch_ci_rework(pr_number, head, ctx)

      {:ok, :pending} ->
        # Share the gate deadline; unreadable date still collapses to ordinary ci_pending here.
        ci_pending_or_stalled(pr_number, head, ctx)

      # Unknown CI is not established success; this fallback investigates re-requests anyway.
      _ ->
        reconverge_rerequest(pr_number, head, ctx)
    end
  end

  # Missing/read-failed SHA falls back to the moving branch ref; it is not a pinned observation.
  defp head_sha(head, pr_number, %Ctx{} = ctx) do
    case ctx.forge.get_pull(ctx.repo, pr_number, ctx.forge_opts) do
      {:ok, pull} -> Payload.head_sha(pull) || head
      _ -> head
    end
  end

  # The forge names ACCOUNTS: each becomes the project's role it is (its catalogue's or the
  # system's), and only a juror of this project is redispatched — a login is never a role.
  defp reconverge_rerequest(pr_number, head, %Ctx{} = ctx) do
    case rerequested_juror(pr_number, head, ctx) do
      {:ok, judge} when is_binary(judge) ->
        Logger.info(
          "StepDispatcher: PR #{ctx.repo}##{pr_number} blocked by human re-request → re-dispatch #{judge}"
        )

        RoleDispatch.dispatch(:judge, pr_number, head, judge, ctx)

      {:ok, nil} ->
        ArchEscalation.escalate_merge_blocked(
          Ctx.arch_seams(ctx),
          pr_number,
          head,
          :policy,
          {:policy, :no_rerequest}
        )

      {:error, reason} ->
        ArchEscalation.escalate_merge_blocked(
          Ctx.arch_seams(ctx),
          pr_number,
          head,
          :rerequest_read_failed,
          reason
        )
    end
  end

  # The first re-requested account that is a juror of this PR, as its role; nil when none is. The
  # jury is the one the PR is judged by: the engraved card's, else the project card's.
  defp rerequested_juror(pr_number, head, %Ctx{} = ctx) do
    with {:ok, logins} <- ctx.forge.pr_rerequested_reviewers(ctx.repo, pr_number, ctx.forge_opts) do
      jury =
        MapSet.new(Fleet.Pilot.StepDispatcher.ReviewLifecycle.issue_card_jury_of(head, ctx))

      {:ok,
       logins
       |> Enum.map(&Fleet.Credentials.RoleIdentity.role_in(&1, ctx.repo))
       |> Enum.find(&MapSet.member?(jury, &1))}
    end
  end
end
