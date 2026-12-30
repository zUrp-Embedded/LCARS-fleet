defmodule Fleet.Pilot.StepDispatcher do
  @moduledoc """
  Dispatches issue work from its workflow route and delegates PR review decisions
  to ReviewLifecycle. Human ownership and open-item filtering belong to callers.

  `decide/1` checks blocking labels only. For an eligible issue, a missing route is
  written from the declared card (or workshop destination) and dispatch is deferred.
  A present route is followed only once `Fleet.Project.RouteGuard` passes it; one it does not
  is rewritten (default card, or the system's last stage) and dispatch is deferred likewise —
  unless that rewrite would repeat the last one: braked, the ticket then waits for its architect.
  Otherwise the card step determines role, scope and face before project resolution
  and brief construction. Spawn handles lock, pod, enqueue, wake and compensation.
  The label write precedes spawn but is not an atomic reservation against concurrent callers.

  Forge, profile/card loaders, spawner, task queue and project resolver are injectable.
  """

  require Logger

  alias Fleet.CapProfile
  alias Fleet.Forge.Payload
  alias Fleet.Labels
  alias Fleet.Pilot.BriefBuilder
  alias Fleet.Pilot.WorkflowMapNav
  alias Fleet.Project.RouteGuard
  alias Fleet.Workflow.CardChoice
  alias Fleet.Workflow.Loader

  alias Fleet.Opts

  # ReviewLifecycle owns PR routing; shared helpers live in Spawn and Opts to avoid a reverse dependency.
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle

  # Issue and review flows share Spawn's lifecycle and scope gates.
  alias Fleet.Pilot.StepDispatcher.Spawn

  @in_flight_label Labels.in_flight()
  @awaits_arch_label Labels.awaits_arch()
  @awaits_toolchain_label Labels.awaits_toolchain()
  @org_campaign_label Labels.org_campaign()

  @merged_label Labels.stage_prefix() <> Labels.stage_merged()
  @retired_label Labels.stage_prefix() <> Labels.stage_retired()

  @type decision :: :engage | {:skip, atom()}

  @doc """
  Checks in-flight, merged, retired, architect-wait and toolchain-wait labels, in that order.
  Accepts an issue or its payload wrapper. Does not check ownership, state, route or role.
  """
  @spec decide(map()) :: decision()
  def decide(payload) when is_map(payload) do
    labels =
      payload
      |> Map.get("issue", payload)
      |> Map.get("labels", [])
      |> Enum.map(& &1["name"])

    cond do
      @in_flight_label in labels ->
        {:skip, :in_flight}

      # F-C066: durable merged marker prevents redispatch after close failure.
      @merged_label in labels ->
        {:skip, :merged}

      # Retirement stamps this BEFORE lifting the ticket's edges and closing it: an open ticket
      # that carries it is being (or failed to be) retired, and must never be dispatched again.
      @retired_label in labels ->
        {:skip, :retired}

      # Architect lock suppresses judgement-loop redispatch.
      @awaits_arch_label in labels ->
        {:skip, :awaits_arch}

      # Toolchain reconciliation removes this wait after its request PR merges or closes.
      @awaits_toolchain_label in labels ->
        {:skip, :awaits_toolchain}

      # An org campaign groups mandates; nothing in it is work. Whatever the switches say: a
      # campaign opened while they were on is no work once they are off.
      @org_campaign_label in labels ->
        {:skip, :org_campaign}

      true ->
        :engage
    end
  end

  @doc """
  Dispatches or onboards an issue from its engraved workflow route.
  """
  @spec dispatch_issue(map(), keyword()) ::
          {:ok, {:spawned, pod_id :: String.t(), role :: String.t()}}
          | {:skipped, atom() | {:route_unverified, term()}}
          | {:error, term()}
  def dispatch_issue(payload, opts) do
    # CI-01: drain refuses new producer work before lock or spawn.
    quiescing? = Keyword.get(opts, :quiescing?, &Fleet.Shutdown.Quiesce.quiescing?/0)

    if quiescing?.() do
      {:skipped, :draining}
    else
      do_dispatch_issue(payload, opts)
    end
  end

  defp do_dispatch_issue(payload, opts) do
    forge = Keyword.get(opts, :forge_client, Fleet.Forge.Client)
    loader = Keyword.get(opts, :loader, CapProfile)
    spawner = Keyword.get(opts, :spawner, Fleet.Spawner)
    task_queue = Keyword.get(opts, :task_queue, Fleet.TaskQueue)
    resolver = Keyword.get(opts, :project_resolver, &default_project_resolver/2)

    # Binary card loaders receive catalogue options; unary test loaders do not.
    workflow_map_loader = Keyword.get(opts, :workflow_map_loader, &Loader.load!/2)

    case decide(payload) do
      {:skip, reason} ->
        {:skipped, reason}

      :engage ->
        issue = Map.get(payload, "issue", payload)
        number = issue["number"]
        repo = Keyword.fetch!(opts, :repo)
        forge_opts = Keyword.get(opts, :forge_opts, [])

        # Scope admission precedes project resolution and the spawn lock; onboarding may write a route.
        # The route is followed only once the route guard passes it, whoever read it first.
        with {:ok, read} <-
               Opts.tag_err(
                 resolve_route(opts, forge, repo, number, forge_opts),
                 :route_resolution
               ),
             {:ok, route} <-
               guard_route(
                 read,
                 %{
                   forge: forge,
                   repo: repo,
                   number: number,
                   issue: issue,
                   loader: workflow_map_loader,
                   forge_opts: forge_opts
                 },
                 opts
               ),
             {:ok, route} <-
               ensure_workflow_map_or_onboard(
                 forge,
                 repo,
                 number,
                 route,
                 workflow_map_loader,
                 forge_opts,
                 issue,
                 opts
               ),
             {:ok, {role, profile, step_spec}} <-
               Opts.tag_err(
                 workflow_map_role(
                   route,
                   loader,
                   workflow_map_loader,
                   Keyword.get(opts, :prefetched_workflow_map),
                   repo
                 ),
                 :role_resolution
               ),
             # Catalogue lifetime owns pod identity and serialization.
             scope = CapProfile.slot_scope(profile),
             pod_id = Spawn.pod_id_for_scope(scope, repo, number, role),
             slug = Spawn.feature_slug(issue),
             decision =
               Spawn.project_scope_decision(
                 CapProfile.lifetime_scope(profile),
                 spawner,
                 pod_id,
                 scope
               ),
             :ok <- Spawn.gate_scope_decision(decision),
             # Default the step face here and pass its branch onward; downstream resolution requires it.
             # Invalid face values raise instead of choosing a different project face.
             face = Map.get(step_spec || %{}, "face", "code"),
             face_branch = Fleet.Layout.face_branch(face),
             # Lot metadata can separate the clone starting point from the PR destination.
             {:ok, project} <-
               resolve_clone_and_pr_base(
                 issue,
                 opts,
                 face_branch,
                 resolver,
                 {repo, number, role}
               ),
             :ok <- Spawn.maybe_reprovision(decision, spawner, pod_id, project, slug) do
          # Build the effective brief once for both spawn options and TaskQueue delivery.
          # This call uses BriefBuilder's default options, including its ops root.
          BriefBuilder.build_brief(
            profile,
            role,
            %BriefBuilder.Access{forge: forge, repo: repo, forge_opts: forge_opts},
            number,
            issue,
            route,
            step_spec
          )
          |> spawn_producer(
            %{
              pod_id: pod_id,
              role: role,
              profile: profile,
              number: number,
              slug: slug,
              title: issue["title"]
            },
            %{project: project, route: route, repo: repo},
            {forge, spawner, task_queue, forge_opts, opts}
          )
        else
          {:skipped, :role_busy} ->
            # Occupied project role defers without lock.
            {:skipped, :role_busy}

          {:onboarded, _step} ->
            # Newly engraved route is consumed on the next tick.
            {:skipped, :onboarded}

          # A route the guard did not follow is rewritten, then consumed on the next tick.
          {:rerouted, _route} ->
            {:skipped, :route_rerouted}

          {:restaged, _step} ->
            {:skipped, :route_restaged}

          # The same repair, a second time, without the ticket advancing: not made, the ticket
          # waits for its architect (`RouteGuard.repair/7`).
          {:braked, _route} ->
            {:skipped, :route_braked}

          # Its authorship could not be read: the ticket waits, the check runs again next tick.
          {:skipped, {:route_unverified, _why}} = skip ->
            skip

          {:error, {phase, reason}} ->
            Logger.warning(
              "StepDispatcher: #{phase} issue=#{repo}##{number} → #{inspect(reason)} (skip, no lock)"
            )

            {:error, {phase, reason}}
        end
    end
  end

  # Producer lock and enqueued issue number refer to the same issue.
  defp spawn_producer({:ok, brief, brief_kind, mandate}, who, where, wires) do
    %{pod_id: pod_id, role: role, profile: profile, number: number, slug: slug} = who
    %{project: project, route: route, repo: repo} = where
    {forge, spawner, task_queue, forge_opts, opts} = wires

    spawn_opts =
      build_spawn_opts(
        %{
          brief: brief,
          brief_kind: brief_kind,
          pod_id: pod_id,
          role: role,
          number: number,
          slug: slug,
          title: Map.get(who, :title),
          project: project,
          route: route,
          mandate: mandate
        },
        forge,
        repo,
        forge_opts
      )

    log_ctx =
      "issue=#{repo}##{number} " <>
        "project=#{if(project, do: project["base_sha"], else: "none")} route=#{inspect(route)}"

    Spawn.spawn_step(
      %Spawn.Seams{
        forge: forge,
        spawner: spawner,
        task_queue: task_queue,
        repo: repo,
        forge_opts: forge_opts,
        wake_recovery: Keyword.get(opts, :wake_recovery, &Fleet.Pilot.WakeRecovery.wake/3)
      },
      %Spawn.Order{
        pod_id: pod_id,
        role: role,
        profile: profile,
        brief: brief,
        spawn_opts: spawn_opts,
        lock_target: number,
        issue_number: number,
        log_ctx: log_ctx
      }
    )
  end

  # Brief resolution failure skips without a spawn lock, including worker pointer failures.
  defp spawn_producer({:error, {:criterion_unavailable, reason}}, who, where, _wires) do
    Logger.warning(
      "StepDispatcher: judge criterion unavailable issue=#{where.repo}##{who.number} " <>
        "role=#{who.role} → #{inspect(reason)} (skip, retry — refuse criterion-less judge)"
    )

    {:skipped, :criterion_unavailable}
  end

  @doc """
  Gates a PR on in-flight, draft and caller-supplied architect-wait state, then serves a
  pending architect's rework order (`ReviewLifecycle.ArchRework`) before anything else, or
  reads review state for its head SHA and delegates to ReviewLifecycle. Real forge reads
  reject a missing SHA; injected clients must implement that contract themselves.

  The feature branch identifies the parent issue and route. Requested account logins
  are translated to roles and unioned with review-record jury roles, then filtered
  against the PR's jury: the card engraved on its ticket, else the project's. Dispatch may spawn, adopt reviewers, merge or resolve
  a conflict; skipped reasons can be atoms or tuples (see the return spec).
  """
  # Successful non-spawn outcomes remain distinct; Fleet.Labels.wait_for/1 also consumes tuple skip reasons.
  @spec dispatch_review(map(), keyword()) ::
          {:ok, {:spawned, String.t(), String.t()}}
          | {:ok, {:merged, integer()}}
          | {:ok, {:adopted, integer(), [String.t()]}}
          | {:ok, {:auto_resolved, integer()}}
          | {:skipped, atom() | tuple()}
          | {:error, term()}
  def dispatch_review(pr, opts) when is_map(pr) do
    # Preserve the PR destination separately from the feature branch used to clone review work.
    opts = Keyword.put(opts, :pr_base_branch, Payload.base_ref(pr))
    ctx = review_ctx(opts)

    pr_number = pr["number"]
    head = Payload.head_ref(pr) || ""
    head_sha = Payload.head_sha(pr)
    labels = Payload.label_names(pr)

    # Requested fields carry forge accounts; translate those of the project's catalogue before
    # comparing with its roles (another catalogue's account stays foreign).
    requested_field =
      pr
      |> Map.get("requested_reviewers")
      |> List.wrap()
      |> Enum.map(&(&1 |> login_of() |> Fleet.Credentials.RoleIdentity.role_in(ctx.repo)))

    # Forge listing owns PR human scoping.
    cond do
      @in_flight_label in labels ->
        {:skipped, :in_flight}

      # Draft PR is explicitly parked by the human.
      Payload.draft?(pr) ->
        {:skipped, :draft}

      # Parent issue architect lock suppresses PR redispatch.
      awaits_arch_issue?(head, opts) ->
        {:skipped, :awaits_arch}

      true ->
        # The architect's order to send this PR back to its producer comes before the rest.
        case ReviewLifecycle.ArchRework.serve(pr_number, head, head_sha, ctx) do
          :none -> review_by_state(pr_number, head, head_sha, requested_field, ctx)
          served -> served
        end
    end
  end

  @doc """
  The jury a fleet PR on `head` is judged by, read as `dispatch_review/2` reads it: the card
  engraved on its ticket, else the project's. The poller's resumption of an interrupted review
  handoff completes a PR's jury against it (`Fleet.Pilot.Poller.ReviewVisibility`), so that the
  jurors it requests are the ones this dispatch then serves.
  """
  @spec review_jury(String.t(), keyword()) :: [String.t()]
  def review_jury(head, opts) when is_binary(head),
    do: ReviewLifecycle.issue_card_jury_of(head, review_ctx(opts))

  # Construct the review dependencies here; ReviewLifecycle does not call back into this module.
  defp review_ctx(opts) do
    %ReviewLifecycle.Ctx{
      forge: Keyword.get(opts, :forge_client, Fleet.Forge.Client),
      loader: Keyword.get(opts, :loader, CapProfile),
      # Keep the binary default so card policy resolves in the project's catalogue.
      workflow_map_loader: Keyword.get(opts, :workflow_map_loader, &Loader.load!/2),
      spawner: Keyword.get(opts, :spawner, Fleet.Spawner),
      task_queue: Keyword.get(opts, :task_queue, Fleet.TaskQueue),
      resolver: Keyword.get(opts, :project_resolver, &default_project_resolver/2),
      repo: Keyword.fetch!(opts, :repo),
      forge_opts: Keyword.get(opts, :forge_opts, []),
      wake_recovery: Keyword.get(opts, :wake_recovery, &Fleet.Pilot.WakeRecovery.wake/3),
      opts: opts
    }
  end

  defp review_by_state(pr_number, head, head_sha, requested_field, %ReviewLifecycle.Ctx{} = ctx) do
    # Pass the current SHA so the real forge client cannot reuse verdicts for an older head.
    verdict_opts = Keyword.put(ctx.forge_opts, :head_sha, head_sha)

    case ctx.forge.pr_review_state(ctx.repo, pr_number, verdict_opts) do
      {:ok, %{verdicts: verdicts, reviewers: jury} = state} ->
        # F-C061: only the jury of a card can dispatch or affect the verdict — the card engraved on
        # the ticket, else the project's, read as the adoption reads it (one jury per ticket).
        jury_roles =
          MapSet.new(ReviewLifecycle.issue_card_jury_of(head, ctx), &String.downcase/1)

        {requested, foreign} =
          Enum.split_with(Enum.uniq(requested_field ++ jury), &MapSet.member?(jury_roles, &1))

        warn_foreign_reviewers(foreign, ctx.repo, pr_number, jury_roles)

        # Findings come from the same read as verdicts; missing findings default to an empty map.
        ReviewLifecycle.dispatch_by_verdicts(
          requested,
          verdicts,
          Map.get(state, :findings, %{}),
          pr_number,
          head,
          ctx
        )

      {:error, reason} ->
        {:error, {:review_state, reason}}
    end
  end

  # Poller threads the already-listed set of architect-locked parent issues.
  defp awaits_arch_issue?(head, opts) do
    ids = Keyword.get(opts, :awaits_arch_ids, MapSet.new())

    case Fleet.Forge.Protocol.parse_feature_branch(head) do
      {:ok, {n, _role}} -> MapSet.member?(ids, n)
      :error -> false
    end
  end

  defp login_of(r), do: r |> Map.get("login", "") |> to_string() |> String.downcase()

  # Foreign reviewers are logged and excluded from the requested jury.
  defp warn_foreign_reviewers([], _repo, _pr_number, _jury_roles), do: :ok

  defp warn_foreign_reviewers(foreign, repo, pr_number, jury_roles) do
    Logger.warning(
      "StepDispatcher: dispatch_review (F-C061) — non-jury reviewer login(s) #{inspect(foreign)} on PR " <>
        "#{repo}##{pr_number} — IGNORED from the jury (reviewer_roles=#{inspect(MapSet.to_list(jury_roles))}). " <>
        "A non-fleet-judge (human?) reviewed/was-requested; the forge does not prevent it. Not dispatched, not counted."
    )
  end

  # Resolve the routed step's role and profile; a supplied card avoids a second load.
  @spec workflow_map_role(
          {String.t(), String.t()} | nil,
          (String.t() -> {:ok, CapProfile.t()} | {:error, term()}),
          (String.t() -> map()) | (String.t(), keyword() -> map()),
          map() | nil,
          String.t()
        ) :: {:ok, {String.t(), CapProfile.t(), map()}} | {:error, term()}
  # No nil clause: onboarding must resolve the route before role selection.
  defp workflow_map_role(
         {workflow_map_name, step},
         loader,
         workflow_map_loader,
         prefetched_workflow_map,
         repo
       ) do
    with {:ok, workflow_map} <-
           workflow_map_or_load(
             prefetched_workflow_map,
             workflow_map_name,
             workflow_map_loader,
             repo
           ),
         {:ok, role} <- workflow_map_step_role(workflow_map, workflow_map_name, step),
         # Resolve optional modops from the selected step; return its brief overrides too.
         step_spec = get_in(workflow_map, ["steps", step]),
         step_modops = step_modops(step_spec),
         {:ok, profile} <-
           CapProfile.resolve(
             loader,
             role,
             step_modops,
             Fleet.Catalogue.root_for_repo(repo)
           ) do
      {:ok, {role, profile, step_spec}}
    end
  end

  # Missing or non-list modops contribute no optional operations.
  defp step_modops(step_spec) when is_map(step_spec) do
    case Map.get(step_spec, "modops") do
      l when is_list(l) -> l
      _ -> []
    end
  end

  defp step_modops(_), do: []

  # WorkflowMap pre-loaded (poller) → reused; else loaded via the seam.
  defp workflow_map_or_load(nil, workflow_map_name, workflow_map_loader, repo),
    do: load_workflow_map(workflow_map_name, workflow_map_loader, repo)

  defp workflow_map_or_load(workflow_map, _pipeline, _workflow_map_loader, _repo),
    do: {:ok, workflow_map}

  # The route guard's verdict on the read route (`Fleet.Project.RouteGuard.check/5`): a route it
  # does not follow is rewritten — the default card at its entry step, or the system's last
  # stage — and said once on the ticket; nothing is dispatched on this tick. A rewrite that would
  # repeat the last one is braked instead (`RouteGuard.repair/7`): nothing is dispatched either.
  defp guard_route(nil, _ticket, _opts), do: {:ok, nil}

  defp guard_route(route, %{forge: forge, repo: repo, number: number} = ticket, opts) do
    guard_opts =
      [
        forge_opts: ticket.forge_opts,
        workflow_map_loader: ticket.loader,
        workflow_map: Keyword.get(opts, :prefetched_workflow_map)
      ] ++ Keyword.take(opts, [:card_names])

    case RouteGuard.check(forge, repo, number, route, guard_opts) do
      {:ok, route} ->
        {:ok, route}

      {:unverified, why} ->
        Logger.warning(
          "StepDispatcher: route #{inspect(route)} of #{repo}##{number} unverified " <>
            "(#{inspect(why)}) — not dispatched, checked again next tick"
        )

        {:skipped, {:route_unverified, why}}

      {:restore, step, why} ->
        restage(route, step, why, ticket)

      {:reject, why} ->
        reroute(route, why, ticket, opts)
    end
  end

  defp restage({card, _step} = route, step, why, %{forge: forge} = ticket) do
    with {:ok, step} <- restage_target(card, step, ticket),
         :ok <-
           RouteGuard.repair(
             forge,
             ticket.repo,
             ticket.number,
             route,
             {:restage, step},
             why,
             ticket.forge_opts
           ) do
      {:restaged, step}
    else
      :braked -> {:braked, route}
      {:error, reason} -> {:error, {:route_restage, reason}}
    end
  end

  # No stage of the system's on this card: its entry step, as onboarding writes it.
  defp restage_target(card, nil, ticket) do
    with {:ok, workflow_map} <- load_workflow_map(card, ticket.loader, ticket.repo),
         {:ok, {step, _role}} <- WorkflowMapNav.first_step(workflow_map) do
      {:ok, step}
    end
  end

  defp restage_target(_card, step, _ticket), do: {:ok, step}

  # The default card at its entry step, exactly as onboarding computes it for a routeless ticket.
  defp reroute(route, why, %{forge: forge, repo: repo} = ticket, opts) do
    labels = ticket.issue |> Map.get("labels", []) |> Enum.map(&(&1["name"] || &1))

    with {:ok, name} <- refute_missing_rail(RouteGuard.default_card(repo, labels)),
         {:ok, workflow_map} <- load_workflow_map(name, ticket.loader, repo),
         {:ok, {step, _role}} <- WorkflowMapNav.first_step(workflow_map),
         :ok <-
           RouteGuard.repair(
             forge,
             repo,
             ticket.number,
             route,
             {:reroute, {name, step}},
             why,
             ticket.forge_opts
           ) do
      {:rerouted, {name, step}}
    else
      :braked -> {:braked, route}
      err -> {:error, {:route_fallback, record_unloadable_card(repo, err, opts)}}
    end
  end

  # Route pre-read by the poller (classification) → reused here; absent → forge read.
  defp resolve_route(opts, forge, repo, number, forge_opts) do
    case Keyword.fetch(opts, :prefetched_route) do
      {:ok, route} -> {:ok, route}
      :error -> Spawn.route_for(forge, repo, number, forge_opts)
    end
  end

  # A missing route is written with the supplied forge identity, then consumed on a later poll.
  defp ensure_workflow_map_or_onboard(
         _forge,
         _repo,
         _number,
         route,
         _workflow_map_loader,
         _forge_opts,
         _issue,
         _opts
       )
       when not is_nil(route),
       do: {:ok, route}

  defp ensure_workflow_map_or_onboard(
         forge,
         repo,
         number,
         nil,
         workflow_map_loader,
         forge_opts,
         issue,
         opts
       ) do
    # Workshop destination selects the catalogue's workshop card; otherwise use the project default.
    labels = issue |> Map.get("labels", []) |> Enum.map(&(&1["name"] || &1))
    workshop? = Labels.destination_workshop() in labels

    default = fn -> RouteGuard.default_card(repo, labels) end

    # The architect's choice, when issue_create recorded one, replaces the default; any other
    # trace of a choice falls back to it, said on the ticket once the route is written.
    {workflow_map_name, unhonoured} = chosen_or_default(issue, repo, workshop?, default, opts)

    # A catalogue may omit a workshop card; a workshop ticket then receives a named refusal.
    with {:ok, workflow_map_name} <- refute_missing_rail(workflow_map_name),
         {:ok, workflow_map} <- load_workflow_map(workflow_map_name, workflow_map_loader, repo),
         {:ok, {step, _role}} <- WorkflowMapNav.first_step(workflow_map),
         {:ok, _} <- forge.post_route(repo, number, workflow_map_name, step, forge_opts) do
      note_unhonoured_choice(forge, {repo, number}, unhonoured, workflow_map_name, forge_opts)
      {:onboarded, step}
    else
      err -> {:error, {:onboard, record_unloadable_card(repo, err, opts)}}
    end
  end

  # No trace of a choice: the default, computed exactly as before. A proven choice is checked
  # again against the catalogue and the ticket's destination as they stand now.
  defp chosen_or_default(issue, repo, workshop?, default, opts) do
    case CardChoice.read(Map.get(issue, "body"), repo, Keyword.take(opts, [:ops_root])) do
      :none ->
        {default.(), nil}

      {:ok, card} ->
        face = if workshop?, do: :workshop, else: :code

        case CardChoice.choosable(card, face, Loader.card_opts_for_repo(repo)) do
          {:ok, card} -> {card, nil}
          {:error, reason} -> {default.(), {card, choice_refusal(reason)}}
        end

      {:unproven, card, why} ->
        {default.(), {card, why}}
    end
  end

  defp choice_refusal({_kind, _name, message}), do: message

  defp note_unhonoured_choice(_forge, _ticket, nil, _card, _forge_opts), do: :ok

  defp note_unhonoured_choice(forge, {repo, number}, {chosen, why}, card, forge_opts) do
    named = if chosen, do: "la carte `#{chosen}`", else: "une carte"

    body =
      "Ce ticket nomme #{named}, mais ce choix n'est pas suivi : #{why}. Seul un choix fait par " <>
        "l'architecte à la création du ticket (`issue_create`, paramètre `card`) est suivi. Le " <>
        "ticket suit sa carte par défaut, `#{card}`."

    case forge.post_comment(repo, number, body, forge_opts) do
      {:ok, _} ->
        :ok

      other ->
        Logger.warning(
          "StepDispatcher: unhonoured card choice on #{repo}##{number} NOT said on the ticket " <>
            "(#{inspect(other)}) — routed onto the default card #{card}"
        )
    end
  end

  # Do not silently substitute a card when writing a durable route: that would change declared policy.
  # Record load failures so repeated refusal can be surfaced beyond a transient log.
  defp record_unloadable_card(
         repo,
         {:error, {:workflow_map_load_failed, name, message}} = err,
         opts
       ) do
    # Call this domain's registry directly; Fleet.Project.Incidents is a private upward dependency adapter.
    incident =
      Keyword.get(opts, :incident_fun, &Fleet.Pilot.IncidentRegistry.record_or_escalate/4)

    _ =
      try do
        incident.("card", repo, :declared_card_unloadable,
          reason_detail: "#{inspect(name)}: #{message} (routeless issue NOT onboarded)"
        )
      catch
        kind, why ->
          Logger.warning(
            "StepDispatcher: unloadable-card incident NOT recorded (#{inspect(kind)}: #{inspect(why)})"
          )
      end

    err
  end

  # Missing workshop card is also recorded under op card, with a distinct reason.
  # Sharing op alone does not imply the same incident signature.
  defp record_unloadable_card(repo, {:error, :no_doc_rail_in_catalogue} = err, opts) do
    incident =
      Keyword.get(opts, :incident_fun, &Fleet.Pilot.IncidentRegistry.record_or_escalate/4)

    _ =
      try do
        incident.("card", repo, :no_doc_rail_in_catalogue,
          reason_detail:
            "le catalogue de ce depot ne declare aucun rail doc (routeless issue NOT onboarded)"
        )
      catch
        kind, why ->
          Logger.warning(
            "StepDispatcher: missing-doc-rail incident NOT recorded (#{inspect(kind)}: #{inspect(why)})"
          )
      end

    err
  end

  defp record_unloadable_card(_repo, err, _opts), do: err

  defp refute_missing_rail(nil), do: {:error, :no_doc_rail_in_catalogue}
  defp refute_missing_rail(name) when is_binary(name), do: {:ok, name}

  # Package decisions together for Spawn; downstream consumers should not rederive identity or brief kind.
  defp build_spawn_opts(decided, forge, repo, forge_opts) do
    project_slug = Fleet.Layout.project_slug(repo)

    [
      brief: decided.brief,
      # Effective kind chooses the physical artifact and remains in spawn options for completion.
      brief_kind: decided.brief_kind,
      pod_id: decided.pod_id,
      # ⚠ LE DEPOT EST UNE OPT DU POD, PAS SEULEMENT UN ARGUMENT DU DISPATCHER. `pod_info/1` ne rend
      # que `Keyword.get(data.opts, :repo)` : sans cette ligne, TOUT producteur est ne sans depot,
      # et `request_toolchain` refuse en `:pod_repo_unbound` — apres avoir cree sa branche. Mesure
      # du 2026-09-19 sur le banc 2005 : le rail d'outillage n'avait jamais ete parcouru parce
      # qu'il ne POUVAIT pas l'etre, et chaque tentative laissait une branche orpheline (les
      # `lcars/toolchain-*` de LCARS-beta). L'architecte, lui, le recevait (`Project.Architect`).
      repo: repo,
      # Keep the human label and machine slug separate; never parse one from the other.
      rc_name: Fleet.Layout.pod_label(project_slug, decided.role, decided.number),
      project_slug: project_slug,
      # Reuse the issue-title slug for fresh spawn and pipe workspace reset.
      slug: decided.slug
    ]
    |> Opts.maybe_put(:project, decided.project)
    # The ticket's title names the producer's PR; it travels with the pod to its completion.
    |> Opts.maybe_put(:issue_title, Map.get(decided, :title))
    |> Spawn.maybe_put_route(decided.route)
    |> Opts.maybe_put(:repo_id, Spawn.resolve_repo_id(forge, repo, forge_opts))
    # Forward the source chosen by BriefBuilder; inline orders have no mandate.
    |> Opts.maybe_put(:mandate, decided.mandate)
  end

  # A lot is workshop matter (`Fleet.MCP.PodTools.Delegation.Issues`, published from the workshop
  # face): on a workshop ticket it is the clone and gate base, on any other face it is matter
  # beside that face's code (`resolve_lot_beside/5`). Either way the PR targets the step's face.
  defp resolve_clone_and_pr_base(issue, opts, face_branch, resolver, {repo, _, _} = who) do
    with {:ok, lot} <- lot_of_issue(issue) do
      case {lot, face_branch == Fleet.Layout.workshop_branch()} do
        {nil, _} -> resume_or_face(opts, face_branch, resolver, who)
        {lot, true} -> resolve_lot(opts, lot, face_branch, resolver, repo)
        {lot, false} -> resolve_lot_beside(opts, lot, face_branch, resolver, who)
      end
    end
  end

  defp resolve_lot(opts, lot, face_branch, resolver, repo) do
    face_opts = lot_base_opts(opts, lot, face_branch)

    with {:ok, project} <- Opts.tag_err(resolver.(repo, face_opts), :project_resolution),
         :ok <- refute_moved_lot(lot, project) do
      {:ok, lot_pr_base(project, lot, face_branch)}
    end
  end

  # ⚠ A LOT IS PUBLISHED ORPHAN OF THE CODE FACE: it carries the workshop's history, which shares
  # no commit with `main`. Cloned as the base of a code ticket, it gave the producer a tree
  # without the code and a PR toward a lineage its head did not descend from: no delivery could
  # pass the gate (asterion#78, 2026-11-29). Off the workshop, the ticket resolves as one without
  # a lot — its face, or the delivery branch it resumes, is the clone and the gate base — and the
  # lot travels beside it, pinned: the workspace gets it at `refs/lcars/lot`
  # (`Fleet.PodRepo.Workspace`), the producer's order says where (`Fleet.Pilot.BriefBuilder`).
  # The pin is still checked against the forge first: a lot branch that moved is not matter the
  # ticket named.
  defp resolve_lot_beside(opts, {ref, _sha} = lot, face_branch, resolver, {repo, _, _} = who) do
    lot_opts = Keyword.put(opts, :base_branch, ref)

    with {:ok, pinned} <- Opts.tag_err(resolver.(repo, lot_opts), :project_resolution),
         :ok <- refute_moved_lot(lot, pinned),
         {:ok, project} <- resume_or_face(opts, face_branch, resolver, who) do
      {:ok, lot_beside(project, lot, face_branch)}
    end
  end

  defp lot_beside(nil, _lot, _face_branch), do: nil

  defp lot_beside(project, {ref, sha}, face_branch) do
    project
    |> Map.put_new("pr_base_branch", face_branch)
    |> Map.merge(%{"lot_branch" => ref, "lot_sha" => sha})
  end

  # ⚠ A TICKET WHOSE DELIVERY BRANCH ALREADY EXISTS ON THE FORGE RESUMES IT. The branch moved before
  # this dispatch — a `ci_trial` publishes the producer's HEAD there, a delivery did — and a pod cut
  # from the face cannot extend it: the push is never forced, so every delivery of that incarnation
  # was refused `non_fast_forward`, forever (beta, teenastro#61, 2026-10-18: a producer lost with its
  # workspace, the next one redid the work from `main` and could never deliver). Resuming is what the
  # rework of a PR already does: clone the branch, deliver back onto it, open the PR on the face.
  # The work already on the branch passed the delivery gate when it was pushed; what an org holds is
  # judged again at the merge seal (`Fleet.Pilot.OffLimits`), whatever path reached the branch.
  # Absent branch (or no forge to ask): the face, as before. Any other answer: the ticket is skipped
  # without a lock — falling back to the face would rebuild exactly the dead end.
  #
  # The probe is its own seam (`:delivery_resolver`, the real resolver by default): a test that
  # injects a `:project_resolver` answering every branch would otherwise read as « a branch exists ».
  defp resume_or_face(opts, face_branch, resolver, {repo, number, role}) do
    delivery = Fleet.Forge.Protocol.feature_branch(number, role)
    probe = Keyword.get(opts, :delivery_resolver, &default_project_resolver/2)

    case probe.(repo, Keyword.put(opts, :base_branch, delivery)) do
      {:ok, %{} = project} ->
        Logger.info(
          "StepDispatcher: #{repo}##{number} resumes its delivery branch #{delivery} " <>
            "@ #{String.slice(project["base_sha"] || "", 0, 12)} (PR onto #{face_branch})"
        )

        # `resumed_branch`: the publication judges what the forge does not have and calls « nothing
        # to deliver » only what the FACE already holds (`Deliverable.gate_base/1`) — an incarnation
        # that resumes a finished branch delivers it, instead of being refused for adding nothing.
        {:ok,
         Map.merge(project, %{"pr_base_branch" => face_branch, "resumed_branch" => delivery})}

      absent when absent in [{:error, :no_ref}, {:ok, nil}] ->
        Opts.tag_err(
          resolver.(repo, Keyword.put(opts, :base_branch, face_branch)),
          :project_resolution
        )

      {:error, reason} ->
        {:error, {:project_resolution, {:delivery_branch_unreadable, delivery, reason}}}
    end
  end

  # Invalid lot pointers must not silently dispatch against the ordinary face.
  defp lot_of_issue(issue) do
    case Fleet.Forge.Protocol.parse_lot_pointer(issue["body"]) do
      :none -> {:ok, nil}
      {:ok, {_ref, _sha}} = ok -> ok
      {:error, reason} -> {:error, {:lot_pointer, reason}}
    end
  end

  # On the workshop face the lot is the base: the deliverable gate checks only work since the
  # supplied lot, excluding matter commits and their identities.
  defp lot_base_opts(opts, {ref, _sha}, _face_branch), do: Keyword.put(opts, :base_branch, ref)

  # Set a separate PR destination only for lots, otherwise the completer would merge into the lot branch.
  defp lot_pr_base(nil, _lot, _face_branch), do: nil

  defp lot_pr_base(project, {_ref, _sha}, face_branch),
    do: Map.put(project, "pr_base_branch", face_branch)

  # Reject a lot branch whose current head differs from the ticket's pin. A forge that names no
  # project (`nil`) is no pin either.
  defp refute_moved_lot({ref, sha}, project) do
    case project && project["base_sha"] do
      ^sha -> :ok
      # Keep the phase/reason pair expected by the dispatch with/else.
      resolved -> {:error, {:lot_moved, {ref, sha, resolved}}}
    end
  end

  # Card names are catalogue-local: pass repo-derived options even when two catalogues share a name.
  defp load_workflow_map(workflow_map_name, workflow_map_loader, repo),
    do:
      WorkflowMapNav.safe_load(
        workflow_map_loader,
        workflow_map_name,
        Loader.card_opts_for_repo(repo)
      )

  defp workflow_map_step_role(workflow_map, workflow_map_name, step) do
    case WorkflowMapNav.step_role(workflow_map, step) do
      {:ok, role} when is_binary(role) -> {:ok, role}
      _ -> {:error, {:workflow_map_step_unknown, workflow_map_name, step}}
    end
  end

  # Preserve the public resolver seam while keeping its Git I/O in ProjectResolver.
  @spec default_project_resolver(String.t(), keyword()) :: {:ok, map() | nil} | {:error, term()}
  defdelegate default_project_resolver(repo, opts), to: Fleet.Pilot.StepDispatcher.ProjectResolver
end
