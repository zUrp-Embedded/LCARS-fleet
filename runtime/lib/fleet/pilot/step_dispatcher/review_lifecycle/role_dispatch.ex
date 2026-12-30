defmodule Fleet.Pilot.StepDispatcher.ReviewLifecycle.RoleDispatch do
  @moduledoc """
  Shared execution for PR judges, producer rework and outsider conflict resolution.
  Keeping spawn mechanics here avoids a routing/remediation dependency cycle.

  Pods start from the producer's feature branch. Rework identity follows the profile's
  slot scope; judges use PR identity. Scope guards also apply to long-lived instance
  pods. The forge lock targets the PR, while labels and queued work identify the parent issue.

  Resolution precedes the spawn lock, but role failures may record incidents and
  reprovisioning/base refresh precede brief construction. These steps are not a transaction.
  """

  require Logger

  alias Fleet.Pilot.BriefBuilder

  alias Fleet.Opts

  alias Fleet.Pilot.StepDispatcher.Spawn

  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Ctx

  @typedoc """
  PR dispatch intent. Conflict kinds share mechanics but select owner vs outsider brief
  voices. Keep that distinction independent of the role holding the conflict-resolver
  capability: the outsider has no original producer brief to resume.
  """
  @type kind :: :judge | :rework | :conflict_rework | :conflict_rework_exception

  @doc """
  Resolves the fleet branch and capability profile, prepares the project and dispatches the role.

  Returns skips or phase-tagged errors from supported paths. Any skip from an execution step comes
  back unchanged. A refused base refresh comes back as `{:skipped, :stale_base_unrefreshed}`, with
  no brief, spawn or lock, and is recorded on the incident rail. This function does not normalize
  all dependency failures: a dependency that raises, or returns an unexpected shape, still raises.
  """
  @spec dispatch(kind(), integer(), String.t(), String.t(), Ctx.t()) ::
          {:ok, tuple()} | {:skipped, term()} | {:error, term()}
  def dispatch(kind, pr_number, head, role, %Ctx{} = ctx) do
    with {:ok, {issue_n, producer}} <- parse_feature_branch_or_skip(head),
         {:ok, profile} <- load_role_or_skip(ctx, role) do
      do_dispatch_review(pr_number, {issue_n, producer}, head, role, profile, kind, ctx)
    end
  end

  # Every resumption integrates the base first (a rework as much as a conflict pass): a pod rebriefed
  # in place gets a fresh `lcars/base`.
  defp maybe_refresh_conflict_base(kind, decision, spawner, pod_id, project, on_refused)
       when kind in [:rework, :conflict_rework, :conflict_rework_exception],
       do: Spawn.refresh_conflict_base(decision, spawner, pod_id, project, on_refused)

  defp maybe_refresh_conflict_base(_kind, _decision, _spawner, _pod_id, _project, _on_refused),
    do: :ok

  @doc """
  Maps feature-branch parsing to the poller's skip contract.
  """
  @spec parse_feature_branch_or_skip(String.t()) ::
          {:ok, {integer(), String.t()}} | {:skipped, :not_fleet_branch}
  def parse_feature_branch_or_skip(head) do
    case Fleet.Forge.Protocol.parse_feature_branch(head) do
      {:ok, _} = ok -> ok
      :error -> {:skipped, :not_fleet_branch}
    end
  end

  # Empty means no judge configured; resolution failures below additionally record an incident.
  defp load_role_or_skip(%Ctx{}, ""), do: {:skipped, :no_role}

  defp load_role_or_skip(%Ctx{} = ctx, role) do
    # The judge's profile in the project's catalogue (its org's root; the default one outside the
    # catalogue orgs), with resolve's default modops.
    case Fleet.CapProfile.resolve(ctx.loader, role, [], Fleet.Catalogue.root_for_repo(ctx.repo)) do
      {:ok, _} = ok ->
        ok

      {:error, reason} ->
        note_unresolvable_role(ctx, role, reason)
        {:skipped, :no_role}
    end
  end

  # Key incidents on the role, not the PR, so one resolution defect across PRs aggregates.
  # Keep the repository in the detail. A returned load error alone does not prove permanence.
  defp note_unresolvable_role(%Ctx{} = ctx, role, reason) do
    record_incident(
      ctx,
      "review_role",
      role,
      :cap_profile_unresolvable,
      "#{ctx.repo}: #{inspect(reason)}"
    )
  end

  # The ticket waits under wait/role and the human signal is the rail's own recurrence memory: no
  # ticket escalation, which would lift in-flight and let the reaper destroy the pod's workspace.
  # The subject names the ticket for the human, but the rail folds its digits: the signature, hence
  # recurrence and cooldown, is per repository. Only the log line names every refused ticket.
  defp note_refused_refresh(%Ctx{repo: repo} = ctx, {issue_n, pr_number}, role, pod_id, why) do
    ticket = "#{repo}##{issue_n}"

    Logger.warning(
      "StepDispatcher: base refresh REFUSED role=#{role} pod=#{pod_id} pr=#{repo}##{pr_number} " <>
        "issue=##{issue_n} → #{inspect(why)} (skip, no brief, no lock)"
    )

    record_incident(
      ctx,
      "rework_base_refresh",
      ticket,
      {:stale_base_unrefreshed, why},
      "#{ticket} pr=##{pr_number} role=#{role} pod=#{pod_id}: #{inspect(why)}"
    )
  end

  defp record_incident(%Ctx{} = ctx, op, subject, reason, detail) do
    incident =
      Keyword.get(ctx.opts, :incident_fun, &Fleet.Pilot.IncidentRegistry.record_or_escalate/4)

    _ =
      try do
        incident.(op, subject, reason, reason_detail: detail)
      catch
        # Exceptions, throws and exits only warn; returned incident errors are ignored.
        kind, why ->
          Logger.warning(
            "StepDispatcher: incident rail unavailable for #{op} #{inspect(subject)} " <>
              "(#{inspect(kind)} #{inspect(why)}) — the skip stands, its trace does not"
          )
      end

    :ok
  end

  defp do_dispatch_review(
         pr_number,
         {issue_n, producer},
         head,
         role,
         profile,
         kind,
         %Ctx{} = ctx
       ) do
    %Ctx{repo: repo, forge: forge, forge_opts: forge_opts, opts: opts} = ctx

    # Use the feature branch for both judging the diff and resuming work; this is a branch
    # reference, not a snapshot shared atomically with later forge reads. The producer the branch
    # names is whose note a juror's brief joins.
    review_opts = opts |> Keyword.put(:base_branch, head) |> Keyword.put(:pr_producer, producer)

    with {:ok, %{route: route, pod_id: pod_id, decision: decision, project: project}} <-
           prepare_dispatch(kind, pr_number, issue_n, role, profile, ctx, review_opts),
         :ok <- Spawn.maybe_reprovision(decision, ctx.spawner, pod_id, project, "work"),
         # A pod rebriefed in place may retain a stale lcars/base ref; conflict kinds refresh it.
         :ok <-
           maybe_refresh_conflict_base(
             kind,
             decision,
             ctx.spawner,
             pod_id,
             project,
             &note_refused_refresh(ctx, {issue_n, pr_number}, role, pod_id, &1)
           ) do
      case review_brief(kind, ctx, profile, role, issue_n, route, pr_number, review_opts) do
        {:ok, brief, brief_kind, mandate} ->
          project_slug = Fleet.Layout.project_slug(repo)

          spawn_opts =
            [
              brief: brief,
              brief_kind: brief_kind,
              pod_id: pod_id,
              # The pod's project is an option of the pod, as on the ticket path
              # (`StepDispatcher.build_spawn_opts/4`): its `:info` answers `repo` from its options
              # alone, and the delegation resolves the project from it (`Gate.resolve_identity/1`).
              # Without it, a rework or a judge reads neither its PR's CI nor asks for a tool.
              repo: repo,
              # Human labels follow the parent issue even when the dispatch is driven by a PR.
              rc_name: Fleet.Layout.pod_label(project_slug, role, issue_n),
              project_slug: project_slug
            ]
            |> Opts.maybe_put(:project, project)
            |> Spawn.maybe_put_route(route)
            |> Opts.maybe_put(:repo_id, Spawn.resolve_repo_id(forge, repo, forge_opts))
            # Carry the mandate from the same build that generated its mounted path in the brief.
            |> Opts.maybe_put(:mandate, mandate)

          # Lock on the PR; queue against the parent issue where pipeline state lives.
          log_ctx = "review pr=#{repo}##{pr_number} issue=##{issue_n}"

          Spawn.spawn_step(
            %Spawn.Seams{
              forge: ctx.forge,
              spawner: ctx.spawner,
              task_queue: ctx.task_queue,
              repo: ctx.repo,
              forge_opts: ctx.forge_opts,
              wake_recovery: ctx.wake_recovery
            },
            %Spawn.Order{
              pod_id: pod_id,
              role: role,
              profile: profile,
              brief: brief,
              spawn_opts: spawn_opts,
              lock_target: pr_number,
              issue_number: issue_n,
              log_ctx: log_ctx
            }
          )

        # An unreadable deliverable criterion skips before the spawn lock; reprovisioning may
        # already have happened. This does not prove that all earlier work was read-only.
        {:error, {:criterion_unavailable, reason}} ->
          Logger.warning(
            "StepDispatcher: judge criterion unavailable role=#{role} pr=#{repo}##{pr_number} → " <>
              "#{inspect(reason)} (skip, retry — refuse criterion-less judge)"
          )

          {:skipped, :criterion_unavailable}
      end
    else
      # Nothing ran: a skip from any step above defers the ticket and spends no budget.
      {:skipped, _reason} = skip ->
        skip

      {:error, {phase, reason}} ->
        Logger.warning(
          "StepDispatcher: #{phase} review role=#{role} pr=#{repo}##{pr_number} → #{inspect(reason)} (skip, no lock)"
        )

        {:error, {phase, reason}}
    end
  end

  # Read route, derive identity, check scope, then resolve the project on the passing path.
  # The spawn lock is acquired later.
  defp prepare_dispatch(kind, pr_number, issue_n, role, profile, %Ctx{} = ctx, review_opts) do
    %Ctx{repo: repo, resolver: resolver} = ctx

    with {:ok, route} <- guarded_route(ctx, issue_n),
         # Rework preserves the producer's scope-based identity; judges fan out by PR.
         pod_id =
           (case kind do
              k when k in [:rework, :conflict_rework, :conflict_rework_exception] ->
                Spawn.pod_id_for_scope(Fleet.CapProfile.slot_scope(profile), repo, issue_n, role)

              _ ->
                Fleet.PodId.for_pr(repo, pr_number, role)
            end),
         # Long-lived scopes consult readiness before reuse; instance scope is not a blanket bypass.
         decision =
           Spawn.project_scope_decision(
             Fleet.CapProfile.lifetime_scope(profile),
             ctx.spawner,
             pod_id,
             Fleet.CapProfile.slot_scope(profile)
           ),
         :ok <- Spawn.gate_scope_decision(decision),
         {:ok, project} <- Opts.tag_err(resolver.(repo, review_opts), :project_resolution) do
      # Completion needs the target face separately from the cloned feature branch.
      {:ok,
       %{
         route: route,
         pod_id: pod_id,
         decision: decision,
         project: stamp_pr_base(project, review_opts)
       }}
    end
  end

  # The route the pod carries is the one the route guard follows: its completion posts the next
  # step of that card (`StepRunCompleter`) and reads its jury, so a route the guard did not follow
  # must never reach it. A route whose authorship cannot be read waits for the next tick; a
  # rewrite the guard braked waits for the architect (`Fleet.Project.RouteGuard.repair/7`).
  defp guarded_route(%Ctx{} = ctx, issue_n) do
    case Fleet.Project.RouteGuard.review_route(
           ctx.forge,
           ctx.repo,
           issue_n,
           Ctx.guard_opts(ctx)
         ) do
      {:ok, route} -> {:ok, route}
      {:unverified, why, _default} -> {:skipped, {:route_unverified, why}}
      {:braked, _route} -> {:skipped, :route_braked}
      {:error, reason} -> {:error, {:route_resolution, reason}}
    end
  end

  # Carry a nonempty PR target base into CompletedPayload; a nil project stays nil.
  defp stamp_pr_base(nil, _opts), do: nil

  defp stamp_pr_base(project, opts) when is_map(project) do
    case Keyword.get(opts, :pr_base_branch) do
      base when is_binary(base) and base != "" -> Map.put(project, "pr_base_branch", base)
      _ -> project
    end
  end

  # With no step override, the profile selects brief_kind and judge_target defaults.
  # Forward options including measured CI facts, gray-zone data and the builder's ops root.
  # A PR judge's verdict is a review, whatever its role (the gray-zone arbiter included). The PR and
  # its card's jury (read only if the builder needs it) let a juror get a reduced mandate.
  defp review_brief(:judge, %Ctx{} = ctx, profile, role, issue_n, route, pr, opts) do
    head = Keyword.fetch!(opts, :base_branch)

    BriefBuilder.build_brief(
      profile,
      role,
      %BriefBuilder.Access{forge: ctx.forge, repo: ctx.repo, forge_opts: ctx.forge_opts},
      issue_n,
      %{},
      route,
      %{},
      opts
      |> Keyword.put(:judge_kind, :juror)
      |> Keyword.put(:pr_number, pr)
      |> Keyword.put(:pr_jury, fn ->
        Fleet.Pilot.StepDispatcher.ReviewLifecycle.issue_card_jury_of(head, ctx)
      end)
    )
  end

  # The PR's base rides along: the rework integrates it before anything else. A rework the architect
  # ordered (`ReviewLifecycle.ArchRework`) also carries its instruction.
  defp review_brief(:rework, %Ctx{} = ctx, _profile, role, issue_n, route, pr, opts),
    do:
      rework_order(
        ctx,
        role,
        route,
        pr,
        issue_n,
        [issue: issue_n] ++ Keyword.take(opts, [:pr_base_branch, :arch_instruction])
      )

  # Producer voice resumes its own work; the PR's actual target base is required.
  defp review_brief(:conflict_rework, %Ctx{} = ctx, _profile, role, issue_n, route, pr, opts),
    do:
      rework_order(ctx, role, route, pr, issue_n,
        conflict: :producer,
        base_branch: Keyword.fetch!(opts, :pr_base_branch),
        issue: issue_n
      )

  # Outsider voice must not imply ownership of the producer's original brief. It names no `:issue`
  # (the producer's thread is not its own), only the ticket whose arbitrations it carries.
  defp review_brief(
         :conflict_rework_exception,
         %Ctx{} = ctx,
         _profile,
         role,
         issue_n,
         route,
         pr,
         opts
       ),
       do:
         rework_order(ctx, role, route, pr, issue_n,
           conflict: :exception,
           base_branch: Keyword.fetch!(opts, :pr_base_branch)
         )

  # Every resumption carries the architect's arbitrations on its ticket (`BriefBuilder.rework_order/7`):
  # one that cannot be read is a `:criterion_unavailable`, and the pod does not start.
  defp rework_order(%Ctx{} = ctx, role, route, pr, issue_n, opts) do
    with {:ok, brief} <-
           BriefBuilder.rework_order(
             role,
             ctx.forge,
             ctx.repo,
             pr,
             ctx.forge_opts,
             route,
             opts ++ [ticket: issue_n] ++ ops_root(ctx)
           ) do
      {:ok, brief, "worker", nil}
    end
  end

  # The archived verdicts the rework brief reads back live in this ops root (`Fleet.Workflow.Pinning`).
  defp ops_root(%Ctx{opts: opts}), do: Keyword.take(opts, [:ops_root])
end
