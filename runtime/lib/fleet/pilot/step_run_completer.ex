defmodule Fleet.Pilot.StepRunCompleter do
  @moduledoc """
  Applies completion to the forge using system-held credentials on behalf of each role.

  complete/2 publishes (or uses an explicit step_run_sha), posts a signed trace, spaces
  writes, advances the engraved route or closes the issue, then removes the lock.
  The poller reads workflow/stage routing, not the human assignee. A nonterminal
  completion without workflow_map/next_step returns reassigned without writing a route.

  PR completion opens a producer PR or posts a judge review, then routes by intent. An
  exploration (`intent: :explore`) opens no PR: it publishes on the ticket's branch and closes the
  issue as explored (`deliver_on_branch/2`).
  Producer issue locks generally span review; judge PR locks cover one turn.
  Routing stays here because it shares promotion and unlock operations.

  There is no transaction or blanket exactly-once guarantee. CompletionOutbox supplies
  replay for retained entries, but the consumer's offload success can delete an entry
  before this sequence finishes. Signed issue traces request author-aware deduplication; open_pr resolves
  an existing head/base on conflict. Native reviews and producer summaries can repeat,
  writes may partly succeed, and exceptions can interrupt after publication or unlock.
  Recovery must also race with the poller's orphan reclamation.

  Seams: :deliverable, :forge_client and :forge_opts. With no deliverable_opts,
  step_run_sha must be provided. Texts supplies defaults (caller bodies take precedence),
  Attestations writes ops material, and Emissions handles publication events and summaries.
  """

  require Logger

  alias Fleet.Forge.Client, as: ForgeClient
  alias Fleet.Forge.Protocol, as: ForgeProtocol
  alias Fleet.Forge.TrialProof
  alias Fleet.Labels
  alias Fleet.Layout
  alias Fleet.Project.Roles

  alias Fleet.Pilot.DeliveryUnavailable
  alias Fleet.Pilot.StepRunCompleter.Attestations
  alias Fleet.Pilot.StepRunCompleter.Emissions

  alias Fleet.Pilot.StepRunCompleter.Texts

  # Keep Pinning distinct from the adjacent Emissions helper.
  alias Fleet.Workflow.Pinning

  @in_flight_label Labels.in_flight()

  # Resolutions of the human tried before a PR entering review is escalated unassigned.
  @human_attempts 3

  @typedoc """
  Completion data for a role on repo/issue_number. deliverable_opts passes unchanged
  to publish; without it, step_run_sha is required. A supplied step_run_sha overrides
  the published SHA. next_assignee selects advance vs terminal close, without assigning
  that login. comment_body overrides prose but the machine signature is appended.
  """
  # Includes keys used by complete_pr and await_arch as well as complete; callers select the shape.
  @type step_run :: %{
          required(:repo) => String.t(),
          required(:issue_number) => integer(),
          required(:role) => String.t(),
          optional(:deliverable_opts) => map() | nil,
          optional(:step_run_sha) => String.t(),
          optional(:next_assignee) => String.t() | nil,
          optional(:comment_body) => String.t(),
          optional(:pr_role) => :producer | :judge,
          optional(:intent) => atom(),
          optional(:producer_branch) => String.t() | nil,
          optional(:base_branch) => String.t(),
          optional(:review_event) => atom(),
          optional(:review_findings) => map() | nil,
          optional(:review_findings_refused) => boolean(),
          optional(:judge_target) => String.t() | nil,
          optional(:workflow_map) => String.t() | nil,
          optional(:next_step) => String.t() | nil,
          optional(:eng_summary) => String.t(),
          optional(:closure) => atom(),
          optional(:decision) => term(),
          optional(:escalated_verdict) => %{decision: String.t(), body: String.t()},
          optional(:gesture) => String.t(),
          optional(:origin) => String.t(),
          optional(:pod_id) => String.t() | nil
        }

  @doc """
  Publishes and traces a completed step, advances or closes its issue, then unlocks it.

  Accepts :deliverable, :forge_client and :forge_opts seams. Returns :completed,
  :reassigned or the failing supported operation; replay guarantees are operation-specific.
  """
  @spec complete(step_run(), keyword()) ::
          {:ok, :completed | :reassigned} | {:error, {atom(), term()}}
  def complete(step_run, opts \\ []) when is_map(step_run) do
    deliverable = Keyword.get(opts, :deliverable, Fleet.Workflow.Deliverable)
    forge = Keyword.get(opts, :forge_client, ForgeClient)
    forge_opts = Keyword.get(opts, :forge_opts, [])

    repo = Map.fetch!(step_run, :repo)
    n = Map.fetch!(step_run, :issue_number)
    role = Map.fetch!(step_run, :role)

    with {:ok, sha} <- step1_publish(step_run, deliverable),
         {:ok, _} <- step2_comment(forge, repo, n, role, sha, step_run, forge_opts),
         :ok <- space_writes(opts),
         {:ok, routed} <- step4_route(forge, repo, n, step_run, forge_opts),
         {:ok, _} <- unlock(forge, repo, n, forge_opts, role) do
      Logger.info("StepRunCompleter: #{repo}##{n} role=#{role} sha=#{sha} → #{routed}")

      {:ok, routed}
    end
  end

  # A seal wall refused the merge: the judge's PR lock is lifted and the architect takes it over.
  # Continue to await_arch despite returned judge-unlock errors; exceptions still interrupt.
  # Reconciliation may later reclaim the PR lock, subject to its own observations/grace.
  defp wall_refused(step_run, pr, decision, comment_body, opts) do
    forge = Keyword.get(opts, :forge_client, ForgeClient)
    forge_opts = Keyword.get(opts, :forge_opts, [])

    case unlock(forge, step_run.repo, lock_number(step_run, pr), forge_opts, step_run.role) do
      {:ok, _} ->
        :ok

      {:error, why} ->
        Logger.warning(
          "StepRunCompleter: #{step_run.repo}##{pr} judge PR-lock NOT lifted on #{decision} " <>
            "escalation (#{inspect(why)}) — the reconciliation reclaims it; escalating anyway"
        )
    end

    step_run
    |> Map.merge(%{decision: decision, comment_body: comment_body})
    |> await_arch(opts)
  end

  @awaits_arch_label Labels.awaits_arch()

  defp await_gesture(:provenance_incoherent),
    do:
      "Reprends : fais re-livrer la brique avec une attestation cohérente, ou re-cadre le ticket " <>
        "(`issue_create` avec `supersedes: <n° de CE ticket>`)."

  defp await_gesture(:off_limits),
    do:
      "Reprends : fais re-livrer la brique SANS ce changement, ou, s'il doit avoir lieu, demande-le " <>
        "à l'org — c'est elle qui l'émet en mandat. Si ce ticket aurait dû être un mandat, dis-le à " <>
        "ton humain."

  # The engine could not take the delivery: neither the brief nor the pod's work is in question.
  defp await_gesture(:delivery_unavailable),
    do:
      "Rien à reprendre dans le brief ni dans le travail du pod : la machine est à réparer " <>
        "(détail dans le journal du moteur). Une fois réparée, retire `lcars-awaits-arch` : " <>
        "l'issue repart."

  # The judge's envelope was unreadable: neither the brief nor the deliverable was judged.
  defp await_gesture("halt_invalid"),
    do:
      "Le verdict du juge est illisible (son enveloppe ne respecte pas le contrat) : ni le brief " <>
        "ni le livrable n'ont été jugés. Rends ton mandat (`submit_result`) pour que le juge " <>
        "soit relancé ; si l'échec se répète, dis-le à ton humain."

  # The brief judge sent the brief back: rewriting it is the architect's ordinary next step.
  defp await_gesture(:brief_redirect),
    do:
      "Réécris ce brief d'après les constats ci-dessus et re-délègue via `issue_create` avec " <>
        "`supersedes: <n° de CE ticket>` — la fleet retire alors l'ancien ticket elle-même."

  # A blocked producer, a terminal error, a step judge's escalation: the architect's word reaches the
  # next workers through the arbitration archived in ops, or the brief is reframed.
  defp await_gesture(_judge_decision),
    do:
      "Tes gestes : tranche, puis dis ta décision par `issue_arbitrate` — le système l'archive " <>
        "dans ops, et chaque worker dispatché ensuite sur ce ticket la reçoit dans son ordre (aucun " <>
        "ne lit la forge). Ou reprends ce brief : corrige-le puis re-soumets via `issue_create` " <>
        "avec `supersedes: <n° de CE ticket>` — la fleet retire alors l'ancien ticket elle-même " <>
        "(jamais deux tickets vivants pour la même brique)."

  # The brief's judge stopped the ticket before any delivery: the answer is the brief itself.
  defp brief_judge_gesture,
    do:
      "Le juge du brief a arrêté ce ticket avant toute livraison : la réponse est le brief " <>
        "lui-même. Réécris-le, avec sa section « Changements depuis #<n° de CE ticket> », et re-délègue via " <>
        "`issue_create` avec `supersedes: <n° de CE ticket>` — la fleet retire alors l'ancien " <>
        "ticket elle-même."

  # The origin of the wait picks the gesture where the decision alone does not: a brief judge's
  # escalation is answered by the brief, whatever its decision word. A brief sent back and an
  # unreadable envelope keep their own instruction.
  defp await_gesture(decision, "brief-judge")
       when decision not in [:brief_redirect, "halt_invalid"],
       do: brief_judge_gesture()

  defp await_gesture(decision, _origin), do: await_gesture(decision)

  # Read by the arbitration gesture (`Fleet.Forge.Protocol.wait_origin/1`): which judge froze it.
  defp origin_line(origin) when is_binary(origin),
    do: ForgeProtocol.await_origin_marker(origin) <> "\n"

  defp origin_line(_origin), do: ""

  # A brief sent back is the architect's to rewrite; every other wait is the human's to arbitrate.
  defp human_gesture(:brief_redirect), do: ""

  defp human_gesture(_decision),
    do: " Ou tranche avec ton humain (il n'a pas d'autre canal vers la fleet que toi)."

  defp add_kind_label(forge, repo, n, :brief_redirect, forge_opts),
    do: forge.add_label(repo, n, Labels.awaits_arch_redirect(), forge_opts)

  defp add_kind_label(_forge, _repo, _n, _decision, _forge_opts), do: {:ok, :none}

  @doc """
  Posts an architect-directed role verdict, adds lcars-awaits-arch, then unlocks. A brief sent
  back by its judge (`decision: :brief_redirect`) gets lcars-awaits-arch-redirect first. A
  `:gesture` replaces the decision's default instruction to the architect. An `:origin`
  (`"pr-juror"`, `"step-judge"`, `"brief-judge"`) names the judge that froze the ticket: the
  comment carries it (`Fleet.Forge.Protocol.await_origin_marker/1`), and a brief judge's wait gets
  the brief's gesture (`supersedes`) whatever its decision.

  On success the open issue stays outside dispatch while that label remains. Returned
  errors are wrapped as :await_arch; earlier writes remain and exceptions propagate.
  """
  @spec await_arch(map(), keyword()) :: {:ok, :awaiting_arch} | {:error, {:await_arch, term()}}
  def await_arch(step_run, opts \\ []) when is_map(step_run) do
    forge = Keyword.get(opts, :forge_client, ForgeClient)
    forge_opts = Keyword.get(opts, :forge_opts, [])
    repo = Map.fetch!(step_run, :repo)
    n = Map.fetch!(step_run, :issue_number)
    role = Map.fetch!(step_run, :role)
    decision = Map.get(step_run, :decision)
    origin = Map.get(step_run, :origin)

    signature = ForgeProtocol.await_marker(role, to_string(decision))

    lead =
      Map.get(step_run, :comment_body) ||
        "Verdict du juge **#{role}** : `#{inspect(decision)}`."

    # Provenance incoherence asks for redelivery or reframing; brief refusal asks for reframing.
    body =
      "**Architecte** (auteur du brief) — " <>
        lead <>
        "\n\n" <>
        (Map.get(step_run, :gesture) || await_gesture(decision, origin)) <>
        human_gesture(decision) <>
        " L'issue reste hors-dispatch tant que `lcars-awaits-arch` est posé.\n\n" <>
        origin_line(origin) <> signature

    with {:ok, role_opts} <- ForgeClient.as_role(forge_opts, repo, role),
         comment_opts = Keyword.put(role_opts, :dedup_signature, signature),
         {:ok, _} <- forge.post_comment(repo, n, body, comment_opts),
         :ok <- space_writes(opts),
         # The kind lands first: the Poller's net reads it beside awaits-arch to pick the mandate.
         {:ok, _} <- add_kind_label(forge, repo, n, decision, forge_opts),
         {:ok, _} <- forge.add_label(repo, n, @awaits_arch_label, forge_opts),
         # Shared unlock also stops the role's timer and emits a feed event after label removal.
         {:ok, _} <- unlock(forge, repo, n, forge_opts, role, :awaiting_arch) do
      Logger.info(
        "StepRunCompleter: #{repo}##{n} role=#{role} → awaiting_arch (decision=#{inspect(decision)})"
      )

      {:ok, :awaiting_arch}
    else
      {:error, reason} -> {:error, {:await_arch, reason}}
    end
  end

  @doc """
  Closes an exploration (`intent: :explore`, a card with `delivery: branch`): publishes the
  producer's commit on its delivery branch through the same delivery gate as any card, opens NO PR
  and merges nothing, traces the published commit on the issue, then closes it as explored
  (`stage/explored`) and lifts its lock. The branch stays: nothing here deletes it — only a
  ticket's retirement does. Its trial branches (`lcars/trial-<N>-*`) do not stay: they go with
  the closure (`Fleet.Forge.TrialBranches`). A refused publication is recorded on the issue as for a PR delivery
  and leaves the ticket open.
  """
  @spec deliver_on_branch(map(), keyword()) :: {:ok, :explored} | {:error, term()}
  def deliver_on_branch(step_run, opts \\ []) when is_map(step_run) do
    deliverable = Keyword.get(opts, :deliverable, Fleet.Workflow.Deliverable)
    forge = Keyword.get(opts, :forge_client, ForgeClient)
    forge_opts = Keyword.get(opts, :forge_opts, [])

    repo = Map.fetch!(step_run, :repo)
    n = Map.fetch!(step_run, :issue_number)
    role = Map.fetch!(step_run, :role)
    branch = Map.fetch!(Map.fetch!(step_run, :deliverable_opts), :target_branch)

    with {:ok, sha} <-
           step1_publish(step_run, deliverable)
           |> record_publish_failure(step_run, opts)
           |> record_publish_success(step_run, opts) do
      _ = Attestations.maybe_emit_provenance(step_run, sha, opts)
      _ = Emissions.post_eng_summary(step_run, opts)
      :ok = space_writes(opts)
      trace = Map.put(step_run, :comment_body, Texts.explored_comment(role, branch, sha))

      with {:ok, _} <- step2_comment(forge, repo, n, role, sha, trace, forge_opts),
           :ok <- space_writes(opts),
           {:ok, _} <- close_explored(forge, repo, n, forge_opts),
           {:ok, _} <- unlock(forge, repo, n, forge_opts, role, :explored) do
        _ = clear_trial_branches(forge, repo, n, forge_opts)
        _ = Emissions.deliverable_published(step_run, nil)
        Logger.info("StepRunCompleter: ##{n} #{role} → explored on #{branch} (sha=#{sha}, no PR)")
        {:ok, :explored}
      end
    end
  end

  defp close_explored(forge, repo, n, forge_opts) do
    case forge.close_issue(repo, n, Keyword.put(forge_opts, :closure, :explored)) do
      {:ok, _} = ok -> ok
      {:error, reason} -> {:error, {:close, reason}}
    end
  end

  @doc """
  Publishes and opens a role-signed PR. Requires base_branch and deliverable_opts.target_branch;
  face selection belongs upstream. Branch pre-creation is optional and returned failures
  only warn. Spacing separates selected writes; it is not a server timestamp guarantee.
  On a conflict response, the default forge client looks up an existing open head/base PR.
  A green `ci_trial` run of ci.yml on the published commit stands for the PR's CI: its statuses
  are posted before the PR opens, and a new PR skips the duplicate run when nothing else would be
  skipped (`Fleet.Forge.TrialProof`, seams in `opts[:trial_proof]`, `false` to turn it off).
  """
  @spec open_deliverable_pr(map(), keyword()) ::
          {:ok, %{commit_sha: String.t(), pr_number: integer()}} | {:error, {atom(), term()}}
  def open_deliverable_pr(step_run, opts \\ []) when is_map(step_run) do
    deliverable = Keyword.get(opts, :deliverable, Fleet.Workflow.Deliverable)
    forge = Keyword.get(opts, :forge_client, ForgeClient)
    forge_opts = Keyword.get(opts, :forge_opts, [])

    repo = Map.fetch!(step_run, :repo)
    n = Map.fetch!(step_run, :issue_number)
    role = Map.fetch!(step_run, :role)

    base =
      Map.fetch!(step_run, :base_branch) ||
        raise(ArgumentError,
          message:
            "StepRunCompleter.complete_pr: step_run ##{n} (role #{inspect(role)}) carries no " <>
              "base_branch — the face is decided at dispatch and threaded, never re-defaulted " <>
              "here (single-default-site doctrine, face-projet)."
        )

    head = Map.fetch!(Map.fetch!(step_run, :deliverable_opts), :target_branch)
    title = Map.get(step_run, :title, "Livrable ##{n} — brique livrée par #{role}")

    has_note? = match?(s when is_binary(s) and s != "", Map.get(step_run, :eng_summary))
    body = Map.get(step_run, :pr_body, Texts.pr_body(n, role, has_note?))

    ensure_branch_born_visible(
      forge,
      repo,
      Map.fetch!(step_run, :deliverable_opts),
      forge_opts,
      opts
    )

    with {:ok, sha} <-
           step1_publish(step_run, deliverable)
           |> record_publish_failure(step_run, opts)
           |> record_publish_success(step_run, opts),
         # Space the content push from PR creation to reduce same-second feed ties.
         :ok <- space_writes(opts),
         # Record returned role-token/PR failures on the issue after publication.
         {:ok, role_opts} <-
           ForgeClient.as_role(forge_opts, repo, role)
           |> record_pr_open_failure(step_run, sha, opts),
         trial = trial_plan(forge, {repo, head, base, sha}, forge_opts, opts),
         {:ok, pr} <-
           open_pr_step(forge, repo, head, base, opening_title(title, trial), body, role_opts)
           |> record_pr_open_failure(step_run, sha, opts) do
      :ok = restore_title(trial, forge, {repo, pr, title}, role_opts, opts)

      # Request provenance only after PR creation succeeds. Returned attestation errors degrade;
      # exceptions can still interrupt. complete/2 also accepts git deliverables but does not emit this.
      _ = Attestations.maybe_emit_provenance(step_run, sha, opts)

      # complete_producer projects stage/review after the summary and spacing.
      Logger.info("StepRunCompleter: ##{n} #{role} → PR ##{pr} (head=#{head}, sha=#{sha})")
      {:ok, %{commit_sha: sha, pr_number: pr}}
    end
  end

  # A green `ci_trial` run of ci.yml on the published commit stands for the PR's CI
  # (`Fleet.Forge.TrialProof`): its statuses are posted under the system's account, and a NEW PR
  # opens under a title that keeps Gitea from running the same CI again — when no other check of
  # the commit would be skipped with it, and when the title can be put back. An existing PR (a
  # rework: the push already ran its CI) or no proof opens as before. `opts[:trial_proof]` carries
  # the proof's seams; `false` turns it off.
  defp trial_plan(forge, target, forge_opts, opts) do
    case Keyword.get(opts, :trial_proof, []) do
      false -> :none
      seams -> trial_plan_with(forge, target, Keyword.put_new(seams, :forge_opts, forge_opts))
    end
  end

  defp trial_plan_with(forge, {repo, _head, _base, sha} = target, seams) do
    case TrialProof.stand_in(repo, sha, seams) do
      {:ok, proof} ->
        if skip_pr_run?(forge, target, seams), do: {:skip, proof}, else: {:attested, proof}

      {:none, _why} ->
        :none

      {:error, reason} ->
        Logger.warning(
          "StepRunCompleter: #{repo} #{String.slice(sha, 0, 8)} — a green ci_trial run was " <>
            "found but its statuses were not posted (#{inspect(reason)}); the PR runs its CI."
        )

        :none
    end
  end

  defp skip_pr_run?(forge, {repo, head, base, sha}, seams) do
    Fleet.Opts.exported?(forge, :set_pr_title, 4) and
      Fleet.Opts.exported?(forge, :get_pr_for_branch, 4) and
      forge.get_pr_for_branch(repo, head, base, Keyword.fetch!(seams, :forge_opts)) ==
        {:error, :pr_not_found} and
      TrialProof.pr_run_skippable?(repo, sha, seams)
  end

  defp opening_title(title, {:skip, _proof}), do: TrialProof.mark_skip(title)
  defp opening_title(title, _trial), do: title

  @title_attempts 3

  # The skip string must not outlive the opening: the next push of a rework would run no CI.
  # Retried; what still fails is logged loud — that push then shows no CI, and the gate's wait says so.
  defp restore_title({:skip, _proof}, forge, {repo, pr, title}, role_opts, opts) do
    result =
      Enum.reduce_while(1..@title_attempts, nil, fn attempt, _ ->
        if attempt > 1, do: space_writes(opts)

        case forge.set_pr_title(repo, pr, title, role_opts) do
          :ok -> {:halt, :ok}
          {:ok, _} -> {:halt, :ok}
          {:error, reason} -> {:cont, {:error, reason}}
        end
      end)

    case result do
      :ok ->
        Logger.info(
          "StepRunCompleter: #{repo} PR ##{pr} opened on a green ci_trial run — no duplicate CI"
        )

      {:error, reason} ->
        Logger.error(
          "StepRunCompleter: #{repo} PR ##{pr} still titled with #{TrialProof.skip_marker()} " <>
            "after #{@title_attempts} attempts (#{inspect(reason)}): a push to it runs NO CI until " <>
            "the title is fixed."
        )
    end

    :ok
  end

  defp restore_title(_trial, _forge, _pr, _role_opts, _opts), do: :ok

  defp open_pr_step(forge, repo, head, base, title, body, forge_opts) do
    case forge.open_pr(repo, head, base, title, Keyword.put(forge_opts, :body, body)) do
      {:ok, pr} -> {:ok, pr}
      {:error, reason} -> {:error, {:open_pr, reason}}
    end
  end

  @doc """
  Posts a native PR review using the judge's role token, then attempts judge reaping.

  Requires repo, pr_number, issue_number and review_event; role must resolve for signing.
  review_body overrides Texts. Upstream-validated review_findings are archived as ops JSON
  and appended outside prose pinning as FindingsWire, so the jury reads them in the review.
  The issue number names the prose/JSON archive; it is never guessed.

  Supported review errors are wrapped as :review; missing role token returns its bare error.
  Archival writes precede token lookup and posting. Returned archive/kill failures can
  degrade, but exceptions propagate, including after a successfully posted review.
  """
  @spec record_review(map(), keyword()) :: {:ok, :reviewed} | {:error, {:review, term()}}
  def record_review(step_run, opts \\ []) when is_map(step_run) do
    forge = Keyword.get(opts, :forge_client, ForgeClient)
    forge_opts = Keyword.get(opts, :forge_opts, [])
    repo = Map.fetch!(step_run, :repo)
    pr = Map.fetch!(step_run, :pr_number)
    event = Map.fetch!(step_run, :review_event)

    role = Map.get(step_run, :role, "juge")
    work_dir = Attestations.verdict_work_dir(repo, opts)

    # Archive before review posting. Returned failures warn; the same findings still travel
    # in the review body below, without relying on an archive read.
    :ok = Attestations.maybe_engrave_findings(step_run, work_dir, role)

    # Pin long prose for a versioned citation; short/default text remains inline.
    body =
      step_run
      |> Map.get(:review_body, Texts.review_body(role, event))
      |> Pinning.render(
        work_dir: work_dir,
        ref: Layout.verdict_ref(Map.fetch!(step_run, :issue_number), role),
        kind: "Verdict",
        label: "verdict",
        repo: repo,
        # The judge wrote this verdict: its account authors the archive, the system commits it.
        author_role: Fleet.Workflow.OpsObjectSync.author_role(repo, role)
      )

    # Append machine transport outside the pinned prose and its citation, including for long prose.
    # Jury reads review bodies, so superseding a review also supersedes its findings.
    body = body <> Fleet.FindingsWire.render(Map.get(step_run, :review_findings))

    # Sign as the judge, never silently as system. Accept both supported success shapes.
    case ForgeClient.as_role(forge_opts, repo, Map.get(step_run, :role)) do
      {:ok, role_opts} ->
        case forge.post_review(repo, pr, event, body, role_opts) do
          :ok -> verdict_ingested(repo, pr, role)
          {:ok, _} -> verdict_ingested(repo, pr, role)
          {:error, reason} -> {:error, {:review, reason}}
        end

      {:error, :role_token_unavailable} = err ->
        err
    end
  end

  # Judges can restart cold for rework after their review is ingested; producers retain
  # ticket context until merge. Reaper applies profile/scope guards, ignores returned
  # kill errors, but may raise after the review was already posted.
  defp verdict_ingested(repo, pr, role) do
    _ = Fleet.Pilot.PodReaper.reap_judge(repo, pr, role)
    {:ok, :reviewed}
  end

  @doc """
  Delegates merge method selection, sealing and issue closure to MergeAndPromote.

  Maps success to :promoted and propagates the explicitly listed errors. It does not
  unlock here. An unrecognized return raises through the case rather than becoming success.
  """
  @spec promote(map(), keyword()) ::
          {:ok, :promoted}
          | {:error,
             {:merge, term()}
             | {:close_after_merge, term()}
             | {:provenance_incoherent, term()}
             | {:off_limits, String.t()}
             | :role_token_unavailable}
  def promote(step_run, opts \\ []) when is_map(step_run) do
    forge = Keyword.get(opts, :forge_client, ForgeClient)
    forge_opts = Keyword.get(opts, :forge_opts, [])
    repo = Map.fetch!(step_run, :repo)
    pr = Map.fetch!(step_run, :pr_number)
    issue_n = Map.fetch!(step_run, :issue_number)
    producer = producer_of(Map.get(step_run, :producer_branch))

    seal_opts =
      opts
      |> Keyword.put(:head_branch, Map.get(step_run, :producer_branch))
      |> Keyword.put(:base_branch, Map.fetch!(step_run, :base_branch))

    case Fleet.Pilot.MergeAndPromote.merge_and_promote(
           forge,
           repo,
           pr,
           issue_n,
           producer,
           forge_opts,
           seal_opts
         ) do
      :ok -> {:ok, :promoted}
      {:error, {:merge, _}} = err -> err
      {:error, {:close_after_merge, _}} = err -> err
      {:error, :role_token_unavailable} = err -> err
      # Enumerate pre-write refusals too; an added return shape needs an explicit clause.
      {:error, {:provenance_incoherent, _}} = err -> err
      {:error, {:off_limits, _}} = err -> err
    end
  end

  defp producer_of(branch) when is_binary(branch) do
    case ForgeProtocol.parse_feature_branch(branch) do
      {:ok, {_n, producer}} -> producer
      :error -> "inconnu"
    end
  end

  defp producer_of(_), do: "inconnu"

  defp producer_stop_role(step_run, opts) do
    case ForgeProtocol.parse_feature_branch(Map.get(step_run, :producer_branch)) do
      {:ok, {_n, producer}} -> producer
      :error -> Roles.producer_role(opts)
    end
  end

  @doc """
  Runs PR-native completion for a resolved producer or judge step.

  `:intent` selects advance, promotion, rework, review or reviewed completion. Native
  review requests trigger judges; `post_route` remains the issue's workflow position.
  A review handoff assigns the PR to the human (`opts[:human_resolver]`, `Human.current/0` by
  default): a human still unresolved after its retries sends the issue to the architect
  (`{:ok, :awaiting_arch}`), never leaves the PR unassigned in silence.
  Producer issue locks span the whole PR lifecycle, while judge PR locks span one turn.
  """
  @spec complete_pr(map(), keyword()) ::
          {:ok,
           :promoted
           | :review_requested
           | :rework_requested
           | :reviewed
           | :explored
           | :awaiting_arch}
          | {:error, {atom(), term()}}
  def complete_pr(step_run, opts \\ []) when is_map(step_run) do
    case Map.fetch!(step_run, :pr_role) do
      :producer -> complete_producer(step_run, opts)
      :judge -> complete_judge(step_run, opts)
    end
  end

  defp complete_producer(%{intent: :rework} = step_run, opts), do: route(step_run, nil, opts)

  defp complete_producer(%{intent: :explore} = step_run, opts),
    do: deliver_on_branch(step_run, opts)

  defp complete_producer(step_run, opts) do
    with {:ok, %{pr_number: pr}} <- open_deliverable_pr(step_run, opts) do
      :ok = space_writes(opts)

      _ = Emissions.post_eng_summary(step_run, opts)

      :ok = space_writes(opts)
      forge = Keyword.get(opts, :forge_client, ForgeClient)
      forge_opts = Keyword.get(opts, :forge_opts, [])
      repo = Map.fetch!(step_run, :repo)
      n = Map.fetch!(step_run, :issue_number)

      case forge.set_stage(repo, n, Labels.stage_review(), forge_opts) do
        {:ok, _} ->
          :ok

        other ->
          Logger.warning(
            "StepRunCompleter: #{repo}##{n} stage/review projection NOT set (#{inspect(other)}) — " <>
              "best-effort (PR + review requests carry the authoritative progress); get_route may read stale"
          )
      end

      _ = Emissions.deliverable_published(step_run, pr)
      route(step_run, pr, opts)
    end
  end

  defp complete_judge(step_run, opts) do
    forge = Keyword.get(opts, :forge_client, ForgeClient)
    forge_opts = Keyword.get(opts, :forge_opts, [])
    repo = Map.fetch!(step_run, :repo)
    base = Map.fetch!(step_run, :base_branch)
    head = Map.get(step_run, :producer_branch)

    case resolve_pr(forge, repo, head, base, forge_opts) do
      {:ok, pr} when is_map_key(step_run, :invalid_verdict) ->
        freeze_juror(step_run, pr, opts)

      {:ok, pr} when is_map_key(step_run, :escalated_verdict) ->
        escalate_juror(step_run, pr, opts)

      {:ok, pr} ->
        with {:ok, :reviewed} <- record_review(review_step_run(step_run, pr), opts) do
          route(step_run, pr, opts)
        end

      {:error, {:pr_lookup, :no_producer_branch}} = err ->
        if Map.get(step_run, :judge_target) == "brief" do
          step_run
          |> Map.merge(%{deliverable_opts: nil, step_run_sha: ForgeProtocol.brief_verdict_sha()})
          |> complete(opts)
        else
          err
        end

      {:error, _} = err ->
        err
    end
  end

  defp resolve_pr(_forge, _repo, head, _base, _opts) when not is_binary(head),
    do: {:error, {:pr_lookup, :no_producer_branch}}

  defp resolve_pr(_forge, repo, head, nil, _opts) when is_binary(head) do
    raise ArgumentError,
          "StepRunCompleter.resolve_pr: PR lookup for #{inspect(repo)} head #{inspect(head)} " <>
            "carries no base_branch — the face is decided at dispatch and threaded, never " <>
            "re-defaulted here (face-projet)."
  end

  defp resolve_pr(forge, repo, head, base, forge_opts) do
    case forge.get_pr_for_branch(repo, head, base, forge_opts) do
      {:ok, pr} -> {:ok, pr}
      {:error, reason} -> {:error, {:pr_lookup, reason}}
    end
  end

  defp review_step_run(step_run, pr) do
    event =
      Map.get(step_run, :review_event) ||
        Fleet.Pilot.StepRunConsumer.Verdict.review_event(Map.fetch!(step_run, :intent))

    step_run
    |> Map.put(:pr_number, pr)
    |> Map.put(:review_event, event)
  end

  defp route(%{intent: :promote} = step_run, pr, opts) do
    forge = Keyword.get(opts, :forge_client, ForgeClient)
    forge_opts = Keyword.get(opts, :forge_opts, [])

    promote_step_run = %{
      repo: step_run.repo,
      pr_number: pr,
      issue_number: step_run.issue_number,
      producer_branch: Map.get(step_run, :producer_branch),
      base_branch: Map.fetch!(step_run, :base_branch)
    }

    case promote(promote_step_run, opts) do
      {:ok, :promoted} ->
        with :ok <- space_writes(opts),
             {:ok, _} <-
               unlock(forge, step_run.repo, lock_number(step_run, pr), forge_opts, step_run.role),
             {:ok, _} <-
               unlock(
                 forge,
                 step_run.repo,
                 step_run.issue_number,
                 forge_opts,
                 producer_stop_role(step_run, opts),
                 :delivered
               ) do
          {:ok, :promoted}
        end

      # Incoherent provenance needs architect action, not an unchanged merge retry.
      {:error, {:provenance_incoherent, reason}} ->
        wall_refused(
          step_run,
          pr,
          :provenance_incoherent,
          "la PROVENANCE de la brique est INCOHÉRENTE (`#{inspect(reason)}`) : le mur " <>
            "déterministe refuse le merge tant que l'attestation ment sur la brique. Aucun " <>
            "conflit git — relis le statement `refs/lcars/provenance/<sha>` et la base du " <>
            "livrable.",
          opts
        )

      # A path the org holds, changed outside its mandate: the same seal would refuse it again.
      {:error, {:off_limits, path}} ->
        wall_refused(
          step_run,
          pr,
          :off_limits,
          "la PR change `#{path}`, que l'org dont ce projet est membre DÉTIENT : le mur du merge " <>
            "la refuse, seul un mandat de l'org change ce chemin. Aucun conflit git.",
          opts
        )

      {:error, _} = err ->
        err
    end
  end

  defp route(%{intent: :advance} = step_run, pr, opts) do
    forge = Keyword.get(opts, :forge_client, ForgeClient)
    forge_opts = Keyword.get(opts, :forge_opts, [])
    repo = step_run.repo
    next = Map.fetch!(step_run, :next_assignee)

    with {:ok, _} <-
           post_route_if_present(forge, repo, step_run.issue_number, step_run, forge_opts, :route),
         :ok <- request_review_step(forge, repo, pr, next, forge_opts),
         :ok <- maybe_unlock_judge_advance(forge, repo, step_run, pr, forge_opts) do
      {:ok, :review_requested}
    end
  end

  defp route(%{intent: :rework} = step_run, pr, opts) do
    forge = Keyword.get(opts, :forge_client, ForgeClient)
    forge_opts = Keyword.get(opts, :forge_opts, [])
    repo = step_run.repo

    with {:ok, _} <-
           post_route_if_present(forge, repo, step_run.issue_number, step_run, forge_opts, :route),
         {:ok, _} <-
           unlock(forge, repo, lock_number(step_run, pr), forge_opts, step_run.role, :rework) do
      {:ok, :rework_requested}
    end
  end

  defp route(%{intent: :review} = step_run, pr, opts) do
    forge = Keyword.get(opts, :forge_client, ForgeClient)
    forge_opts = Keyword.get(opts, :forge_opts, [])
    repo = step_run.repo

    # The build is over whatever the handoff's writes do: its stopwatch is stopped first, so that a
    # forge failure on the jury or the assignment, which ends this chain, does not leave it running
    # (an interrupted handoff is resumed by the poller, `Fleet.Pilot.Poller.ReviewVisibility`).
    :ok = stop_build_stopwatch(forge, repo, step_run.issue_number, forge_opts, step_run.role)

    with :ok <- request_reviews_step(forge, repo, pr, step_run_jury(step_run, opts), forge_opts),
         {:ok, _} <- assign_human_step(forge, repo, pr, forge_opts, opts),
         {:ok, _} <- unlock(forge, repo, pr, forge_opts, step_run.role, :handoff) do
      {:ok, :review_requested}
    else
      {:no_human, reason} -> human_unresolved(step_run, pr, reason, opts)
      {:error, _} = err -> err
    end
  end

  defp route(%{intent: :reviewed} = step_run, pr, opts) do
    forge = Keyword.get(opts, :forge_client, ForgeClient)
    forge_opts = Keyword.get(opts, :forge_opts, [])

    with {:ok, _} <-
           unlock(
             forge,
             step_run.repo,
             lock_number(step_run, pr),
             forge_opts,
             step_run.role,
             :verdict
           ) do
      {:ok, :reviewed}
    end
  end

  # The poller lists only the PRs assigned to its human: a PR left without one is reviewed by
  # nobody, and nothing else says so. Its judges are requested already; the issue waits for the
  # architect, its lock and the PR's lifted as `await_arch` and `freeze_juror` lift them.
  defp human_unresolved(step_run, pr, reason, opts) do
    forge = Keyword.get(opts, :forge_client, ForgeClient)
    forge_opts = Keyword.get(opts, :forge_opts, [])
    %{repo: repo, issue_number: n, role: role} = step_run

    Logger.error(
      "StepRunCompleter: #{repo}##{n} PR ##{pr} entered review WITHOUT an assignee — the human " <>
        "is unresolvable after #{@human_attempts} attempts (#{inspect(reason)}); the poller " <>
        "would never see it → escalated to the architect"
    )

    # The build stopwatch was stopped before the handoff's writes (`route/3`, intent `:review`).
    waiting = %{
      repo: repo,
      issue_number: n,
      role: role,
      decision: :human_unresolved,
      comment_body:
        "la PR ##{pr} est entrée en revue SANS assigné : l'humain de la fleet ne s'est pas " <>
          "résolu (`#{inspect(reason)}`, #{@human_attempts} tentatives). Le poller ne liste que " <>
          "les PR assignées à son humain : en l'état, aucun juge de cette PR ne part.",
      gesture:
        "Reprends : fais réparer la résolution de l'humain sur la machine du runtime (`id -un`), " <>
          "puis retire `lcars-awaits-arch` — le poller assigne alors lui-même à son humain une PR " <>
          "de ticket sans assigné, et ses juges partent à la passe suivante."
    }

    with {:ok, :awaiting_arch} <- await_arch(waiting, opts),
         {:ok, _} <- unlock(forge, repo, pr, forge_opts, role, :awaiting_arch) do
      {:ok, :awaiting_arch}
    end
  end

  # A juror's unreadable envelope judges nothing: its issue waits for the architect, no review is
  # posted, and the juror's own lock on the PR is released.
  defp freeze_juror(step_run, pr, opts) do
    forge = Keyword.get(opts, :forge_client, ForgeClient)
    forge_opts = Keyword.get(opts, :forge_opts, [])

    frozen = %{
      repo: step_run.repo,
      issue_number: step_run.issue_number,
      role: step_run.role,
      decision: "halt_invalid",
      comment_body: step_run.invalid_verdict
    }

    with {:ok, :awaiting_arch} <- await_arch(frozen, opts),
         {:ok, _} <- unlock(forge, step_run.repo, pr, forge_opts, step_run.role, :awaiting_arch) do
      {:ok, :awaiting_arch}
    end
  end

  # A juror's escalation (`escalate_user`, `halt_wait_input`, `abandon`) says the producer has
  # nothing to correct. No review is posted: the forge keeps one approval short of the jury, the
  # pilot reads that juror as pending, and the issue's awaits-arch keeps the PR out of dispatch —
  # no rework, no merge. The juror's verdict is archived in ops and cited on the issue, where the
  # architect's `escalation_list` reads it.
  defp escalate_juror(step_run, pr, opts) do
    forge = Keyword.get(opts, :forge_client, ForgeClient)
    forge_opts = Keyword.get(opts, :forge_opts, [])
    repo = step_run.repo
    n = step_run.issue_number
    role = step_run.role
    %{decision: decision, body: verdict} = step_run.escalated_verdict

    work_dir = Attestations.verdict_work_dir(repo, opts)
    :ok = Attestations.maybe_engrave_findings(step_run, work_dir, role)

    archived =
      Pinning.render(verdict,
        work_dir: work_dir,
        ref: Layout.verdict_ref(n, role),
        kind: "Verdict",
        label: "verdict",
        repo: repo,
        author_role: Fleet.Workflow.OpsObjectSync.author_role(repo, role),
        force: true
      )

    escalated = %{
      repo: repo,
      issue_number: n,
      role: role,
      decision: decision,
      comment_body:
        "le juge **#{role}** a ESCALADÉ sa revue de la PR ##{pr} (décision `#{decision}`). " <>
          "Aucun ordre de rework n'est parti au producteur, et le pilote ne fusionne pas la PR " <>
          "pendant l'attente.\n\n" <> archived,
      gesture: juror_gesture(),
      origin: "pr-juror"
    }

    with {:ok, :awaiting_arch} <- await_arch(escalated, opts),
         {:ok, _} <- unlock(forge, repo, pr, forge_opts, role, :awaiting_arch) do
      {:ok, :awaiting_arch}
    end
  end

  # What lifting the wait does is the rail's ordinary resumption, read in `ReviewLifecycle`: the
  # juror posted nothing on the PR's head, so it is pending, and a pending juror is dispatched
  # before any rework — after the CI gate, which sends a red head back to its producer first.
  defp juror_gesture,
    do:
      "Tes gestes : tranche, puis dis ta décision par `issue_arbitrate` — le système l'archive dans " <>
        "ops, et chaque juge de la PR comme le producteur la reçoivent dans leur ordre ; aucun ne " <>
        "lit la forge, un `issue_comment` est un mot aux humains et n'atteint aucun worker. Ou " <>
        "re-cadre le ticket (`issue_create` avec `supersedes: <n° de CE ticket>`), ou retire-le " <>
        "(`issue_retire`). Rendre ton mandat " <>
        "(`submit_result`) sans retirer ni remplacer le ticket lève `lcars-awaits-arch` : la PR " <>
        "reprend son cycle de review, et ce juge, qui n'a posé aucune review sur la tête de la " <>
        "PR, est re-convoqué sur cette même tête. Aucun rework de juge ne part avant son nouveau " <>
        "verdict ; seule une CI rouge sur la tête renvoie le producteur au travail avant lui."

  defp maybe_unlock_judge_advance(forge, repo, %{pr_role: :judge} = step_run, pr, forge_opts) do
    case unlock(forge, repo, lock_number(step_run, pr), forge_opts, step_run.role, :verdict) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  defp maybe_unlock_judge_advance(forge, repo, %{pr_role: :producer} = step_run, _pr, forge_opts) do
    stop_build_stopwatch(forge, repo, step_run.issue_number, forge_opts, step_run.role)
    :ok
  end

  defp step_run_jury(step_run, opts) do
    # Arity 2 lets safe_load forward the repository catalogue to the loader.
    loader = Keyword.get(opts, :workflow_map_loader, &Fleet.Workflow.Loader.load!/2)

    with name when is_binary(name) and name != "" <- Map.get(step_run, :workflow_map),
         {:ok, %{"jury" => jury} = map} when is_list(jury) <-
           Fleet.Pilot.WorkflowMapNav.safe_load(
             loader,
             name,
             Fleet.Workflow.Loader.card_opts_for_repo(step_run.repo)
           ) do
      Roles.jury(map, opts)
    else
      {:error, reason} ->
        Logger.warning(
          "StepRunCompleter: engraved card unloadable (#{inspect(reason)}) — jury falls back " <>
            "to the project card"
        )

        Roles.project_jury(step_run.repo, opts)

      _no_map ->
        Roles.project_jury(step_run.repo, opts)
    end
  end

  defp request_reviews_step(_forge, _repo, _pr, [], _forge_opts), do: :ok

  defp request_reviews_step(forge, repo, pr, reviewers, forge_opts) do
    case forge.request_review(repo, pr, reviewers, forge_opts) do
      :ok -> :ok
      {:error, reason} -> {:error, {:request_review, reason}}
    end
  end

  defp assign_human_step(forge, repo, pr, forge_opts, opts) do
    case resolve_human(opts) do
      {:ok, login} ->
        case forge.set_assignee(repo, pr, login, forge_opts) do
          {:ok, _} = ok -> ok
          {:error, reason} -> {:error, {:assign_human, reason}}
        end

      {:error, reason} ->
        {:no_human, reason}
    end
  end

  # `id -un` can fail for a moment (a busy NSS backend, a fork refused): tried again, spaced like
  # the writes, before the review is declared unassignable (@human_attempts). The seam is
  # `opts[:human_resolver]`.
  defp resolve_human(opts) do
    resolver = Keyword.get(opts, :human_resolver, &Fleet.Credentials.Human.current/0)

    Enum.reduce_while(1..@human_attempts, nil, fn attempt, _ ->
      if attempt > 1, do: space_writes(opts)

      case resolver.() do
        {:ok, login} when is_binary(login) and login != "" ->
          {:halt, {:ok, login}}

        {:error, reason} ->
          Logger.warning(
            "StepRunCompleter: human unresolvable (attempt #{attempt}/#{@human_attempts}): " <>
              inspect(reason)
          )

          {:cont, {:error, reason}}

        other ->
          {:cont, {:error, {:human_unresolved, other}}}
      end
    end)
  end

  defp space_writes(opts), do: Fleet.Forge.WriteSpacing.gap(opts)

  defp lock_number(%{pr_role: :judge}, pr) when is_integer(pr), do: pr
  defp lock_number(%{issue_number: n}, _pr), do: n

  defp post_route_if_present(forge, repo, n, step_run, forge_opts, error_tag) do
    case {Map.get(step_run, :workflow_map), Map.get(step_run, :next_step)} do
      {p, s} when is_binary(p) and is_binary(s) ->
        case forge.post_route(repo, n, p, s, forge_opts) do
          {:ok, _} = ok -> ok
          {:error, reason} -> {:error, {error_tag, reason}}
        end

      _ ->
        {:ok, :no_route}
    end
  end

  defp request_review_step(forge, repo, pr, reviewer, forge_opts) do
    case forge.request_review(repo, pr, [reviewer], forge_opts) do
      :ok -> :ok
      {:error, reason} -> {:error, {:request_review, reason}}
    end
  end

  @doc """
  Attempts the role's stopwatch stop, removes lcars-in-flight, then emits step.unlocked.

  Returned stopwatch failures are ignored; label failure returns {:error, {:unlock, reason}}.
  Use the role that started the watch. Exceptions are not broadly rescued, and event
  construction can fail after label removal.
  """
  @spec unlock(module(), String.t(), integer(), keyword(), String.t()) ::
          {:ok, term()} | {:error, term()}
  def unlock(forge, repo, n, forge_opts, role, milestone \\ nil) do
    _ =
      with {:ok, ro} <- ForgeClient.as_role(forge_opts, repo, role),
           do: forge.stop_stopwatch(repo, n, ro)

    case forge.remove_label(repo, n, @in_flight_label, forge_opts) do
      {:ok, _} = ok ->
        _ = emit_step_unlocked(repo, n, role, milestone)
        ok

      {:error, reason} ->
        {:error, {:unlock, reason}}
    end
  end

  defp emit_step_unlocked(repo, n, role, milestone) do
    _ =
      Fleet.EventRouter.Bus.safe_emit(
        :pilot,
        :"step.unlocked",
        [
          payload: %{
            "repo" => repo,
            "number" => n,
            "role" => role,
            "milestone" => milestone && Atom.to_string(milestone)
          }
        ],
        context:
          "StepRunCompleter: step.unlocked (#{repo}##{n}) NOT emitted — unlock unaffected, arch feed misses a line"
      )

    :ok
  end

  defp stop_build_stopwatch(forge, repo, issue_n, forge_opts, role) do
    _ =
      with {:ok, ro} <- ForgeClient.as_role(forge_opts, repo, role),
           do: forge.stop_stopwatch(repo, issue_n, ro)

    :ok
  end

  defp ensure_branch_born_visible(forge, repo, d_opts, forge_opts, opts) do
    with true <- Map.get(d_opts, :push?, true),
         branch when is_binary(branch) <- Map.get(d_opts, :target_branch),
         base when is_binary(base) <- Map.get(d_opts, :base_sha),
         true <- Fleet.Opts.exported?(forge, :create_branch, 4) do
      case forge.create_branch(repo, branch, base, forge_opts) do
        :ok ->
          space_writes(opts)

        {:error, :branch_exists} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "StepRunCompleter: pre-create of #{branch} failed (#{inspect(reason)}) — " <>
              "single-push fallback (feed tie possible)"
          )
      end
    else
      _ -> :ok
    end

    :ok
  end

  # The engine could not take the delivery (forge, quarantine, sandbox): nothing counts against
  # the pod's brake (`Fleet.Pilot.DeliveryUnavailable`). Logged here; the consumer that ran this
  # completion counts it and freezes the issue to the architect when it will not clear.
  defp record_publish_failure(
         {:error, {:publish, {:delivery_unavailable, reason}}} = err,
         step_run,
         _opts
       ) do
    _ =
      DeliveryUnavailable.log(
        "StepRunCompleter",
        "delivery",
        Map.get(step_run, :repo),
        Map.get(step_run, :issue_number),
        reason
      )

    err
  end

  defp record_publish_failure({:error, {:publish, reason}} = err, step_run, opts) do
    with repo when is_binary(repo) <- Map.get(step_run, :repo),
         n when is_integer(n) <- Map.get(step_run, :issue_number),
         base when is_binary(base) and base != "" <- marker_base(step_run) do
      forge = Keyword.get(opts, :forge_client, ForgeClient)
      forge_opts = Keyword.get(opts, :forge_opts, [])
      marker = ForgeProtocol.publish_fail_marker(n, base)

      # A refusal of the gate says what to change (E3): the next order of this issue carries it
      # (`BriefBuilder`, the producer is forge-blind), and the architect reads it if the brake
      # takes the issue there.
      what_to_do =
        case Fleet.Workflow.Deliverable.remedy(reason, base: base) do
          nil -> ""
          text -> "\n\n" <> ForgeProtocol.publish_fail_remedy_paragraph(text)
        end

      body =
        "⚠ Publication du livrable REFUSÉE (`#{Fleet.Forge.describe_error(reason)}`) — le travail du pod n'a pas " <>
          "atteint la forge. Compteur de frein : les échecs sur une même base s'accumulent, " <>
          "l'architecte est saisi au-delà du budget." <> what_to_do <> "\n\n" <> marker

      case forge.post_comment(repo, n, body, forge_opts) do
        {:ok, _} ->
          :ok

        {:error, post_reason} ->
          Logger.warning(
            "StepRunCompleter: publish-fail marker NOT recorded on #{repo}##{n} " <>
              "(#{inspect(post_reason)}) — the brake cannot count this round (degrades to retry)"
          )
      end
    else
      _ -> :ok
    end

    err
  end

  defp record_publish_failure(outcome, _step_run, _opts), do: outcome

  # A publication that reached the forge closes the series of refusals before it: the brake
  # (`Fleet.Forge.Client.count_publish_failures/3`) counts only the failures after the last
  # publish-ok marker, and the producer's next order drops their remedy (`BriefBuilder`). The
  # marker is posted when the brake reads an open series, or cannot read it; a thread without
  # one gets no comment. A forge without the counter has no brake to reset. Best-effort: a marker
  # not posted leaves the brake counting the old series, never the delivery failed.
  defp record_publish_success({:ok, sha} = ok, step_run, opts) when is_binary(sha) do
    forge = Keyword.get(opts, :forge_client, ForgeClient)
    forge_opts = Keyword.get(opts, :forge_opts, [])

    _ =
      with repo when is_binary(repo) <- Map.get(step_run, :repo),
           n when is_integer(n) <- Map.get(step_run, :issue_number),
           true <- Fleet.Opts.exported?(forge, :count_publish_failures, 3),
           true <- open_publish_series?(forge, repo, n, forge_opts) do
        post_publish_ok({forge, repo, n, forge_opts}, sha, opts)
      end

    ok
  end

  defp record_publish_success(outcome, _step_run, _opts), do: outcome

  defp post_publish_ok({forge, repo, n, forge_opts}, sha, opts) do
    body =
      "✓ Livrable publié (`#{String.slice(sha, 0, 12)}`) — les refus de publication qui " <>
        "précèdent sont clos : le frein ne compte plus que les échecs qui suivent.\n\n" <>
        ForgeProtocol.publish_ok_marker(n, sha)

    case forge.post_comment(repo, n, body, forge_opts) do
      {:ok, _} ->
        space_writes(opts)

      {:error, post_reason} ->
        Logger.warning(
          "StepRunCompleter: publish-ok marker NOT recorded on #{repo}##{n} " <>
            "(#{inspect(post_reason)}) — the brake still counts the refusals before it"
        )
    end
  end

  defp open_publish_series?(forge, repo, n, forge_opts) do
    case forge.count_publish_failures(repo, n, forge_opts) do
      {:ok, 0} -> false
      _open_or_unread -> true
    end
  end

  # The brake counts on the gate's base; a resumed branch is judged from `:root`
  # (`Deliverable.gate_base/1`), and its failures count on its clone pin — the branch's head.
  defp marker_base(step_run) do
    case get_in(step_run, [:deliverable_opts, :base_sha]) do
      base when is_binary(base) -> base
      _root -> get_in(step_run, [:deliverable_opts, :provenance, :input_sha])
    end
  end

  # Name a post-publication role-token/PR error on the issue using caller credentials:
  # missing role credentials must not suppress that diagnosis. No dedup option is sent.
  # Returned marker failures warn and preserve the original error; exceptions propagate.
  defp record_pr_open_failure({:error, reason} = err, step_run, sha, opts) do
    with repo when is_binary(repo) <- Map.get(step_run, :repo),
         n when is_integer(n) <- Map.get(step_run, :issue_number) do
      forge = Keyword.get(opts, :forge_client, ForgeClient)
      forge_opts = Keyword.get(opts, :forge_opts, [])
      branch = get_in(step_run, [:deliverable_opts, :target_branch])
      marker = ForgeProtocol.pr_open_fail_marker(n, sha)

      body =
        "⚠ Livrable POUSSÉ (`#{branch}` @ `#{String.slice(sha, 0, 12)}`) mais la PR n'est PAS " <>
          "née (`#{Fleet.Forge.describe_error(reason)}`) — rien n'est perdu, la branche survit sur la forge, mais " <>
          "la brique reste verrouillée sans surface d'intégration. Intervention requise.\n\n" <>
          marker

      case forge.post_comment(repo, n, body, forge_opts) do
        {:ok, _} ->
          :ok

        {:error, post_reason} ->
          Logger.warning(
            "StepRunCompleter: pr-open-fail marker NOT recorded on #{repo}##{n} " <>
              "(#{inspect(post_reason)}) — the stall stays host-log-only for this round"
          )
      end
    else
      _ -> :ok
    end

    err
  end

  defp record_pr_open_failure(outcome, _step_run, _sha, _opts), do: outcome

  # Without a deliverable, an explicit signature anchor is required.
  defp step1_publish(step_run, deliverable) do
    case Map.get(step_run, :deliverable_opts) do
      nil -> step_run_sha_only(step_run)
      d_opts when is_map(d_opts) -> publish_deliverable(step_run, deliverable, d_opts)
    end
  end

  defp step_run_sha_only(step_run) do
    case Map.get(step_run, :step_run_sha) do
      sha when is_binary(sha) and sha != "" -> {:ok, sha}
      _ -> {:error, {:publish, :no_deliverable_no_step_run_sha}}
    end
  end

  # Protect a named pod from publish-deadline handling while publication runs.
  defp publish_deliverable(step_run, deliverable, d_opts) do
    publish = fn ->
      case deliverable.publish(d_opts) do
        {:ok, %{commit_sha: sha}} -> {:ok, Map.get(step_run, :step_run_sha, sha)}
        {:error, reason} -> {:error, {:publish, reason}}
      end
    end

    case Map.get(step_run, :pod_id) do
      pod_id when is_binary(pod_id) -> Fleet.Publish.InFlight.while_publishing(pod_id, publish)
      _ -> publish.()
    end
  end

  defp step2_comment(forge, repo, n, role, sha, step_run, forge_opts) do
    signature = ForgeProtocol.step_run_marker(role, sha)

    body =
      Map.get(step_run, :comment_body, Texts.step_run_comment(role, sha)) <>
        "\n\n" <> signature

    case ForgeClient.as_role(forge_opts, repo, role) do
      {:ok, role_opts} ->
        # Dedup must recognize the role author as well as system. Trusting any author would
        # let a third party suppress a legitimate trace by posting its signature first.
        comment_opts =
          role_opts
          |> Keyword.put(:dedup_signature, signature)
          |> Keyword.put(:dedup_role, Fleet.Catalogue.role_key(repo, role))

        case forge.post_comment(repo, n, body, comment_opts) do
          {:ok, _} = ok -> ok
          {:error, reason} -> {:error, {:comment, reason}}
        end

      {:error, :role_token_unavailable} = err ->
        err
    end
  end

  defp step4_route(forge, repo, n, step_run, forge_opts) do
    case Map.get(step_run, :next_assignee) do
      nil ->
        # Abandonment must close as retired, not delivered: downstream outcome readers use
        # delivery as evidence for dependent work. The caller sets closure; default is delivered.
        closure = Map.get(step_run, :closure, :delivered)

        case forge.close_issue(repo, n, Keyword.put(forge_opts, :closure, closure)) do
          {:ok, _} ->
            _ = clear_trial_branches(forge, repo, n, forge_opts)
            {:ok, :completed}

          {:error, reason} ->
            {:error, {:close, reason}}
        end

      next when is_binary(next) ->
        case post_route_if_present(forge, repo, n, step_run, forge_opts, :reassign) do
          {:ok, _} ->
            Logger.debug(
              "StepRunCompleter: advance #{repo}##{n} → next step role=#{next} (route recorded, assignee=human unchanged)"
            )

            {:ok, :reassigned}

          {:error, _} = err ->
            err
        end
    end
  end

  # A closed ticket's trial branches go with it (`Fleet.Forge.TrialBranches`): delivered, explored
  # or abandoned, nobody will resume their runs. A run still live on one is logged — the forge
  # cannot cancel it. Best-effort: what resists is logged, the closure stands.
  defp clear_trial_branches(forge, repo, n, forge_opts) do
    actions = Application.get_env(:lcars_fleet, :forge_actions, Fleet.Forge.Client.Actions)
    left = Fleet.Forge.TrialBranches.clear_ticket(forge, actions, repo, n, forge_opts)

    if left.branches_left != [] or left.runs_left != [] do
      Logger.warning(
        "StepRunCompleter: #{repo}##{n} closed, trial leftovers — branches not deleted " <>
          "#{inspect(left.branches_left)}, runs not cancelled #{inspect(left.runs_left)}"
      )
    end

    left
  end
end
