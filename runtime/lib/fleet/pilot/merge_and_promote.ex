defmodule Fleet.Pilot.MergeAndPromote do
  @moduledoc """
  Merges with the configured conflict-resolver identity (default chief), then promotes
  with the gatekeeper identity. Execution and decision use separate credentials.
  Callers supply raw forge options; `Fleet.Project.Roles` selects the identities.
  The merge endpoint attributes its Git writes to the authenticating account;
  promotion comment and close use the decision account instead.

  Promotion follows a successful merge response or a readback reporting merged.
  The out-of-band path attempts terminal projections without a promotion comment.
  Neither path is transactional: later writes, synchronization and reaping can fail.
  """

  require Logger

  alias Fleet.Forge.Payload

  defmodule Seal do
    @moduledoc """
    Named PR, issue and producer context. Required keys do not validate their values.
    Keep forge connection options separate from behavior options (base branch, roots).
    """
    @enforce_keys [:forge, :repo, :pr_number, :issue_n, :producer, :forge_opts, :opts]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            forge: module(),
            repo: String.t(),
            pr_number: integer(),
            issue_n: integer(),
            producer: String.t(),
            forge_opts: keyword(),
            opts: keyword()
          }
  end

  @doc "The decision rail's role. Re-export of the single authority `Fleet.Project.Roles.gatekeeper_role/0`."
  @spec gatekeeper_role() :: String.t()
  defdelegate gatekeeper_role(), to: Fleet.Project.Roles

  @doc """
  Resolves the merge token, checks available provenance, and attempts the merge, always with a
  merge commit. Requires `opts[:base_branch]` for subsequent synchronization.

  `opts[:forced_merge]`, a head SHA, is the doc card's merge and nothing else: the caller has
  checked that head's CI, its diff against the project's doc bound and that it did not move. The
  merge then goes under `forge_opts` as given (the system account, admin of the repository) with
  `force_merge` and that head as `head_commit_id`, and the promotion text says so. Absent, the
  merge is the conflict-resolver role's, body `{"do": "merge"}`, exactly as before.
  `forge_opts` carries raw connection credentials; `opts` carries behavior and roots.

  The decision token is resolved only after merge: resolving it earlier would hide
  merge conflicts behind an unrelated credential error and prevent remediation.
  A returned merge error triggers readback; only a merged result starts promotion.

  A PR whose head is already in the history of its base while it reads not merged — a merge the
  forge wrote after the POST's delay cut it — is not merged again: before the POST, and after a
  failed one, the base's tip is compared with the head (`contains_commit/4`), and when it holds it
  the PR is marked merged on that commit (`mark_pr_merged_manually/4`), then the ticket converges
  as `converge_out_of_band_merge/6` does, without promotion comment. A seam that does not export
  the marking keeps the path above unchanged. A marking the forge refuses returns
  `{:error, {:merge, {:head_in_base_unmarked, facts}}}`.

  Promotion attempts a signed comment, stage/merged with raw forge options, signed
  close, worktree sync and ticket-producer reaping. Stage/close each get three immediate
  attempts. Returned comment/stage failures are logged; close failure or missing decision
  credentials yields `{:error, {:close_after_merge, reason}}`. Callers must retain their
  lock then; stage/merged is a redispatch guard only if its write succeeded.
  Other refusals are described by the return type. Exceptions are not caught globally.
  """
  @spec merge_and_promote(
          module(),
          String.t(),
          integer(),
          integer(),
          String.t(),
          keyword(),
          keyword()
        ) ::
          :ok
          | {:error,
             {:merge, term()}
             | {:close_after_merge, term()}
             | {:provenance_incoherent, term()}
             | {:off_limits, String.t()}
             | :role_token_unavailable}
  def merge_and_promote(forge, repo, pr_number, issue_n, producer, forge_opts, opts \\ []) do
    case merge_identity(forge_opts, repo, Keyword.get(opts, :forced_merge)) do
      {:error, :role_token_unavailable} = err ->
        err

      {:ok, merge_opts} ->
        seal(
          %Seal{
            forge: forge,
            repo: repo,
            pr_number: pr_number,
            issue_n: issue_n,
            producer: producer,
            forge_opts: forge_opts,
            opts: opts
          },
          merge_opts
        )
    end
  end

  # The jury's merge: the conflict-resolver role's account, the forge's protection deciding.
  defp merge_identity(forge_opts, repo, nil),
    do: Fleet.Forge.Client.as_role(forge_opts, repo, Fleet.Project.Roles.conflict_resolver_role())

  # The doc card's merge, and no other (`ReviewLifecycle` passes `:forced_merge` only for a card
  # whose merge is `forced_within_bound`, after its CI, head and bound checks): the pilot's own
  # account — the system account, owner of the org, hence admin of the repository — forcing the
  # protection of the base, pinned to the head the runtime verified. No new credential family.
  defp merge_identity(forge_opts, _repo, head_sha) when is_binary(head_sha),
    do: {:ok, forge_opts ++ [force_merge: true, head_commit_id: head_sha]}

  defp seal(%Seal{} = seal, merge_opts) do
    %Seal{forge: forge, repo: repo, pr_number: pr_number, issue_n: issue_n} = seal
    %Seal{forge_opts: forge_opts, opts: opts} = seal

    # Available statements are verified before merge; missing inputs or a failed head read
    # skip the check. Verifier errors refuse merge and attempt a PR comment.
    with :ok <- off_limits_wall(seal) do
      case verify_provenance_wall(forge, repo, pr_number, issue_n, forge_opts, opts) do
        {:error, {:provenance_incoherent, reason}} ->
          {:error, {:provenance_incoherent, reason}}

        wall ->
          do_seal(seal, merge_opts, wall)
      end
    end
  end

  # What the org of a member holds there reaches its base branch only through a mandate of the org
  # (`Fleet.Pilot.OffLimits`): judged here on the PR's own changes, whatever pushed them — the
  # delivery gate judges only what the forge did not have yet. Off, or outside every org, nothing is
  # read. A forge that cannot tell skips the wall, logged: a hiccup never blocks an approved merge.
  defp off_limits_wall(%Seal{forge: forge, repo: repo, issue_n: n} = seal) do
    case Fleet.Pilot.OffLimits.for_ticket(forge, repo, n, seal.forge_opts) do
      [] ->
        :ok

      {:unknown, reason} ->
        Logger.warning(
          "MergeAndPromote: #{repo}##{n} org-held paths UNKNOWN (#{inspect(reason)}) — sealing " <>
            "without the off-limits wall (the delivery gate judged the delivery)"
        )

        :ok

      held ->
        held_touched(seal, held)
    end
  end

  defp held_touched(%Seal{forge: forge, repo: repo, pr_number: pr, forge_opts: forge_opts}, held) do
    with true <- Fleet.Opts.exported?(forge, :pr_files, 3) || :seam_without_pr_files,
         {:ok, paths} <- forge.pr_files(repo, pr, forge_opts),
         path when is_binary(path) <- Fleet.Pilot.OffLimits.first_touched(paths, held) do
      Logger.error(
        "MergeAndPromote: #{repo} PR ##{pr} changes `#{path}`, held by its org — merge REFUSED " <>
          "(only a mandate of the org changes it)"
      )

      _ =
        comment(
          forge,
          repo,
          pr,
          "⛔ **Chemin de l'org** — merge refusé.\n\n`#{path}` est détenu par l'org dont ce " <>
            "projet est membre : seul un mandat de l'org le change, et ce ticket n'en est pas un.",
          Keyword.put(forge_opts, :dedup_signature, "[off-limits-wall:pr-#{pr}]")
        )

      {:error, {:off_limits, path}}
    else
      nil ->
        :ok

      other ->
        Logger.warning(
          "MergeAndPromote: #{repo} PR ##{pr} changed paths unreadable (#{inspect(other)}) — " <>
            "sealing without the off-limits wall (the delivery gate judged the delivery)"
        )

        :ok
    end
  end

  # The base is looked at before the POST: a merge the forge wrote while its answer was lost (the
  # POST cut by its delay, asterion PR #80 and cyclops PR #649) is marked, never merged again.
  defp do_seal(%Seal{} = seal, merge_opts, wall) do
    case head_in_base(seal) do
      {:in_base, facts} -> mark_and_converge(seal, facts)
      :not_in_base -> merge_then_seal(seal, merge_opts, wall)
    end
  end

  defp merge_then_seal(%Seal{} = seal, merge_opts, wall) do
    %Seal{forge: forge, repo: repo, pr_number: pr_number, issue_n: issue_n} = seal
    %Seal{producer: producer, forge_opts: forge_opts} = seal
    # ForgeProtocol also parses this marker to recover the delivered PR from an issue.
    signature = Fleet.Forge.Protocol.merge_marker(pr_number)

    approvers =
      case approving_judges(forge, repo, pr_number, forge_opts) do
        {:ok, logins} ->
          logins

        :unreadable ->
          Logger.warning(
            "MergeAndPromote: #{repo}##{pr_number} jury UNREADABLE at seal time — the comment " <>
              "claims NO advice instead of claiming there was none; read the PR reviews yourself"
          )

          :unreadable
      end

    # Probe results annotate readable approvals; they do not gate the merge. Skip the reads
    # when no approval sentence can use them.
    probe =
      if approvers in [[], :unreadable],
        do: :unknown,
        else: probe_state(forge, repo, pr_number, forge_opts)

    body =
      case Keyword.get(seal.opts, :forced_merge) do
        nil -> promote_comment(issue_n, pr_number, producer, approvers, wall, probe)
        head_sha -> forced_promote_comment(issue_n, pr_number, producer, head_sha, wall)
      end <> "\n\n" <> signature

    # Shared post-merge sequence for a successful response and a positive readback.
    after_merge = fn ->
      note_wall_not_run(forge, repo, pr_number, wall, forge_opts)

      converge_postconditions(seal, body, signature)
    end

    case do_merge(forge, repo, pr_number, merge_opts) do
      :ok ->
        after_merge.()

      {:error, _} = err ->
        # A timeout can occur after the server merged. Readback establishes merged state,
        # not which actor performed it; unreadable/non-merged results preserve the error.
        if merged_on_server?(forge, repo, pr_number, forge_opts) do
          Logger.warning(
            "MergeAndPromote: #{repo} PR ##{pr_number} merge call errored but the SERVER says " <>
              "merged — converging the seal postconditions from the forge state (the POST's " <>
              "verdict was a lie of the wire, not of the merge)"
          )

          after_merge.()
        else
          after_failed_merge(seal, err)
        end
    end
  end

  # A failed merge says nothing of the base: a POST cut by its delay may have been written. The
  # PR reads `merged: false`, the base is read — holding the head, the PR is marked and the
  # ticket converges; not holding it (or unknowable), the error goes on to its routing.
  defp after_failed_merge(%Seal{} = seal, err) do
    case head_in_base(seal) do
      {:in_base, facts} -> mark_and_converge(seal, facts)
      :not_in_base -> err
    end
  end

  # `{:in_base, facts}` when the PR, open and not merged, has its head in the history of its base's
  # tip — `facts.base_sha`, the commit the marking names. Guarded like `merged_on_server?/4`, on the
  # marking capability too: a forge seam that cannot mark (the test doubles of the other routings)
  # never reads the base, and keeps its path. A read that fails is `:not_in_base`, logged: nothing
  # is concluded from a missing answer.
  defp head_in_base(%Seal{forge: forge, repo: repo, pr_number: pr, forge_opts: forge_opts}) do
    with true <- base_check_capable?(forge),
         {:ok, pull} <- forge.get_pull(repo, pr, forge_opts),
         true <- open_unmerged?(pull) || :not_open,
         head when is_binary(head) <- Payload.head_sha(pull) || :no_head_sha,
         base_ref when is_binary(base_ref) <- Payload.base_ref(pull) || :no_base_ref,
         {:ok, base_sha} <- forge.branch_head(repo, base_ref, forge_opts),
         {:ok, true} <- forge.contains_commit(repo, base_sha, head, forge_opts) do
      {:in_base, %{head_sha: head, base_ref: base_ref, base_sha: base_sha}}
    else
      false ->
        :not_in_base

      {:ok, false} ->
        :not_in_base

      :not_open ->
        :not_in_base

      why ->
        Logger.warning(
          "MergeAndPromote: #{repo} PR ##{pr} — whether its base holds its head is UNKNOWN " <>
            "(#{inspect(why)}): nothing concluded, the merge rail goes on as it would"
        )

        :not_in_base
    end
  end

  defp base_check_capable?(forge) do
    Enum.all?(
      [get_pull: 3, branch_head: 3, contains_commit: 4, mark_pr_merged_manually: 4],
      fn {fun, arity} -> Fleet.Opts.exported?(forge, fun, arity) end
    )
  end

  defp open_unmerged?(pull),
    do: Map.get(pull, "state") == "open" and not Payload.merged?(pull)

  # The forge wrote the merge, the PR does not say it: the PR is marked merged on the base commit
  # that holds its head, then the ticket converges like a merge seen out of band — no seal comment,
  # the rail cannot prove its own POST wrote that commit. No new merge, no escalation. A marking
  # the forge refuses is returned as a merge failure the routing escalates with that answer.
  defp mark_and_converge(%Seal{} = seal, facts) do
    %Seal{forge: forge, repo: repo, pr_number: pr, issue_n: issue_n, forge_opts: forge_opts} =
      seal

    case forge.mark_pr_merged_manually(repo, pr, facts.base_sha, forge_opts) do
      :ok ->
        Logger.warning(
          "MergeAndPromote: #{repo} PR ##{pr} — its head #{short(facts.head_sha)} is ALREADY in " <>
            "`#{facts.base_ref}` (#{short(facts.base_sha)}) while the PR reads not merged: marked " <>
            "manually-merged on #{short(facts.base_sha)}, ticket ##{issue_n} converged"
        )

        converge_out_of_band_merge(forge, repo, pr, issue_n, forge_opts,
          base_branch: Keyword.fetch!(seal.opts, :base_branch),
          producer: seal.producer
        )

      {:error, reason} ->
        Logger.error(
          "MergeAndPromote: #{repo} PR ##{pr} — its head is in `#{facts.base_ref}` " <>
            "(#{short(facts.base_sha)}), but the forge REFUSED to mark it merged " <>
            "(#{inspect(reason)}): nothing converged, escalated"
        )

        {:error, {:merge, {:head_in_base_unmarked, Map.put(facts, :refusal, reason)}}}
    end
  end

  defp short(sha), do: String.slice(sha, 0, 12)

  defp converge_postconditions(%Seal{} = seal, body, signature) do
    %Seal{forge: forge, repo: repo, pr_number: pr_number, issue_n: issue_n} = seal
    %Seal{producer: producer, forge_opts: forge_opts, opts: opts} = seal

    decision = Fleet.Forge.Client.as_role(forge_opts, repo, gatekeeper_role())

    # Space comment and close to reduce same-second feed ties.
    Fleet.Forge.WriteSpacing.gap(opts)

    # Author-agnostic dedup also recognizes markers left by another signer on replay.
    case decision do
      {:ok, decision_opts} ->
        comment_opts =
          decision_opts
          |> Keyword.put(:dedup_signature, signature)
          |> Keyword.put(:dedup_any_author, true)

        case comment(forge, repo, issue_n, body, comment_opts) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "MergeAndPromote: #{repo}##{issue_n} seal comment NOT posted (#{inspect(reason)}) — " <>
                "merge done (authoritative), human-readable trace missing on the issue, nothing re-posts it"
            )
        end

      {:error, reason} ->
        Logger.error(
          "MergeAndPromote: #{repo}##{issue_n} MERGED but the DECISION rail has no token " <>
            "(#{inspect(reason)}) — no promotion comment, no close. Posting either under the " <>
            "system account or under the merge rail would name an owner that did not promote. " <>
            "`stage/merged` still lands below (guard against re-dispatch); an operator closes."
        )
    end

    _ = set_stage_merged_with_retry(forge, repo, issue_n, forge_opts)

    # Explicit close follows the comment; a PR body using Closes #N could auto-close earlier.
    Fleet.Forge.WriteSpacing.gap(opts)

    close_result =
      case decision do
        {:ok, decision_opts} ->
          close_with_retry(forge, repo, issue_n, decision_opts, pr_number)

        {:error, reason} ->
          {:error, reason}
      end

    # Sync uses the PR base to choose the face and runs even after a returned close failure.
    _ = worktree_sync().sync(repo, Keyword.fetch!(opts, :base_branch))

    # Reap at merge, not round completion: ticket-scoped producers retain rework context.
    # PodReaper leaves project-scoped producers alive; reaping exceptions can propagate.
    _ = reap_ticket_producer(repo, issue_n, producer)
    _ = clear_trial_branches(forge, repo, issue_n, forge_opts, close_result)

    case close_result do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, {:close_after_merge, reason}}
    end
  end

  defp reap_ticket_producer(repo, issue_n, producer),
    do: Fleet.Pilot.PodReaper.reap_producer(repo, issue_n, producer)

  # The delivered ticket's trial branches go with it (`Fleet.Forge.TrialBranches`); after the
  # reap, so no producer starts another. A run still live on one is logged: the forge cannot
  # cancel it. Raw forge options: the system account, not the decision
  # rail. Only a closed ticket's: a close that failed leaves the ticket open, and its trials too.
  defp clear_trial_branches(forge, repo, issue_n, forge_opts, :ok) do
    left =
      Fleet.Forge.TrialBranches.clear_ticket(forge, forge_actions(), repo, issue_n, forge_opts)

    if left.branches_left != [] or left.runs_left != [] do
      Logger.warning(
        "MergeAndPromote: #{repo}##{issue_n} closed, trial leftovers — branches not deleted " <>
          "#{inspect(left.branches_left)}, runs not cancelled #{inspect(left.runs_left)}"
      )
    end

    left
  end

  defp clear_trial_branches(_forge, _repo, _issue_n, _forge_opts, _close_failed), do: :open

  @doc """
  For a PR already observed merged, attempts stage/merged, explicit close, worktree
  sync and producer reaping using caller credentials, without a promotion comment.
  Requires `opts[:base_branch]`; optional `:producer` identifies the pod to reap.
  Returns `:ok` or `{:error, {:close_after_merge, reason}}` after returned close errors;
  the latter tells callers to retain their lock. Subsequent calls can still raise.
  """
  @spec converge_out_of_band_merge(
          module(),
          String.t(),
          integer(),
          integer(),
          keyword(),
          keyword()
        ) ::
          :ok | {:error, {:close_after_merge, term()}}
  def converge_out_of_band_merge(forge, repo, pr_number, issue_n, forge_opts, opts \\ []) do
    Logger.warning(
      "MergeAndPromote: #{repo} PR ##{pr_number} found merged OUT-OF-BAND — converging the " <>
        "terminal guards (stage/merged + close) without the seal comment (no attribution lie)"
    )

    _ = set_stage_merged_with_retry(forge, repo, issue_n, forge_opts)
    close_result = close_with_retry(forge, repo, issue_n, forge_opts, pr_number)

    _ = worktree_sync().sync(repo, Keyword.fetch!(opts, :base_branch))

    _ = reap_ticket_producer(repo, issue_n, Keyword.get(opts, :producer, ""))
    _ = clear_trial_branches(forge, repo, issue_n, forge_opts, close_result)

    case close_result do
      :ok -> :ok
      {:error, reason} -> {:error, {:close_after_merge, reason}}
    end
  end

  # Missing get_pull capability or a returned read error preserves the original merge error.
  defp merged_on_server?(forge, repo, pr_number, forge_opts) do
    with true <- Fleet.Opts.exported?(forge, :get_pull, 3),
         {:ok, pull} <- forge.get_pull(repo, pr_number, forge_opts) do
      Fleet.Pilot.MergeOutcome.classify(pull) == :merged
    else
      _ -> false
    end
  end

  defp worktree_sync,
    do: Application.get_env(:lcars_fleet, :pilot_worktree_sync, Fleet.Project.WorktreeSync)

  defp verify_provenance_wall(forge, repo, pr_number, issue_n, forge_opts, opts) do
    case wall_inputs(forge, repo, forge_opts, opts) do
      {:ok, %{statement: statement, project_dir: project_dir, work_dir: work_dir, ref: ref}} ->
        case Fleet.Workflow.Provenance.Verifier.verify_content(statement,
               work_dir: work_dir,
               project_dir: project_dir
             ) do
          :ok ->
            :ok

          {:error, reason} ->
            Logger.error(
              "MergeAndPromote: #{repo}##{issue_n} provenance INCOHERENT (#{inspect(reason)}) — " <>
                "merge REFUSED (the statement lies about the brick; deterministic wall, no LLM)"
            )

            _ =
              comment(
                forge,
                repo,
                pr_number,
                "⛔ **Provenance incohérente** — merge refusé par le mur déterministe.\n\n" <>
                  "Le statement `#{ref}` ne colle pas à la brique : `#{inspect(reason)}`.\n" <>
                  "Rien n'est mergé tant que la traçabilité ment.",
                Keyword.put(forge_opts, :dedup_signature, "[provenance-wall:pr-#{pr_number}]")
              )

            {:error, {:provenance_incoherent, reason}}
        end

      {:skip, why} ->
        Logger.warning(
          "MergeAndPromote: #{repo}##{issue_n} provenance wall SKIPPED (#{inspect(why)}) — " <>
            "sealing without the deterministic check (absence recorded, incoherence alone blocks)"
        )

        {:skipped, why}

      {:error, why} ->
        Logger.warning(
          "MergeAndPromote: #{repo}##{issue_n} provenance wall head-read failed (#{inspect(why)}) — " <>
            "sealing without the deterministic check (a forge hiccup never blocks an approved merge)"
        )

        {:skipped, {:head_read_failed, why}}
    end
  end

  defp wall_inputs(forge, repo, forge_opts, opts) do
    head_branch = Keyword.get(opts, :head_branch)

    project_dir =
      Path.join(
        Keyword.get(opts, :code_root, Fleet.Layout.code_root()),
        Fleet.Layout.project_name(repo)
      )

    work_dir =
      Path.join(
        Keyword.get(opts, :ops_root, Fleet.Layout.ops_root()),
        Fleet.Layout.project_name(repo)
      )

    with true <- is_binary(head_branch) || {:skip, :no_head_branch},
         true <-
           Fleet.Opts.exported?(forge, :branch_head, 3) ||
             {:skip, :seam_without_branch_head},
         {:ok, head_sha} <- forge.branch_head(repo, head_branch, forge_opts),
         true <- File.dir?(project_dir) || {:skip, :no_local_clone},
         true <- File.dir?(work_dir) || {:skip, :no_local_work_ops},
         prov_ref = Fleet.Workflow.Git.provenance_ref(head_sha),
         :ok <- fetch_head_and_proof(project_dir, head_branch, prov_ref),
         {:ok, statement} <- read_statement(project_dir, head_sha, prov_ref) do
      {:ok, %{statement: statement, project_dir: project_dir, work_dir: work_dir, ref: prov_ref}}
    end
  end

  # Fetch head and SHA-keyed proof separately. Returned fetch errors are ignored:
  # the following read may use a cached proof. This does not pin the head for the merge.
  defp fetch_head_and_proof(project_dir, head_branch, prov_ref) do
    _ =
      Fleet.Project.GitOps.run(["-C", project_dir, "fetch", "-q", "origin", head_branch],
        auth: true
      )

    _ =
      Fleet.Project.GitOps.run(
        ["-C", project_dir, "fetch", "-q", "origin", "#{prov_ref}:#{prov_ref}"],
        auth: true
      )

    :ok
  end

  defp read_statement(project_dir, head_sha, prov_ref) do
    case Fleet.Workflow.Git.read_provenance(project_dir, head_sha) do
      {:ok, json} -> {:ok, json}
      {:error, _} -> {:skip, {:no_statement, prov_ref}}
    end
  end

  # Post skipped-check notes only after merge, with a signature distinct from refusal.
  # Otherwise dedup could hide one status behind the other.
  defp note_wall_not_run(_forge, _repo, _pr_number, :ok, _forge_opts), do: :ok

  defp note_wall_not_run(forge, repo, pr_number, {:skipped, why}, forge_opts) do
    posted =
      comment(
        forge,
        repo,
        pr_number,
        "ℹ️ **Provenance NON vérifiée** — le mur déterministe n'a pas tourné sur cette PR " <>
          "(`#{inspect(why)}`).\n\n" <>
          "Le merge reste légitime : c'est le jury qui l'autorise, et seule une provenance " <>
          "INCOHÉRENTE bloque. Cette note existe pour qu'une PR mergée sans contrôle ne se lise " <>
          "pas comme une PR contrôlée.",
        Keyword.put(forge_opts, :dedup_signature, "[provenance-wall-skipped:pr-#{pr_number}]")
      )

    case posted do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "MergeAndPromote: PR ##{pr_number} merged WITHOUT the provenance wall (#{inspect(why)}), " <>
            "and the note saying so could NOT be posted (#{inspect(reason)}). The validation line " <>
            "of the seal carries the fact, so the ticket is not silent — but this PR now lacks its " <>
            "own dedicated mark on the forge."
        )

        :ok
    end
  end

  defp comment(forge, repo, issue_n, body, opts) do
    case forge.post_comment(repo, issue_n, body, opts) do
      {:ok, _} = ok -> ok
      {:error, reason} -> {:error, {:seal_comment, reason}}
    end
  end

  # Always a merge commit: the PR's commits land as they were delivered, never replayed (a rebase
  # rewrites them once main has moved, and dropped conflict-resolution merges on Gitea 1.26.1).
  defp do_merge(forge, repo, pr_number, opts) do
    case forge.merge_pr(repo, pr_number, Keyword.put(opts, :method, "merge")) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:merge, reason}}
    end
  end

  @set_stage_attempts 3
  defp set_stage_merged_with_retry(forge, repo, issue_n, forge_opts, attempt \\ 1) do
    case forge.set_stage(repo, issue_n, Fleet.Labels.stage_merged(), forge_opts) do
      {:error, reason} when attempt < @set_stage_attempts ->
        Logger.warning(
          "MergeAndPromote: #{repo}##{issue_n} stage/merged projection attempt " <>
            "#{attempt}/#{@set_stage_attempts} FAILED (#{inspect(reason)}) — retrying"
        )

        set_stage_merged_with_retry(forge, repo, issue_n, forge_opts, attempt + 1)

      {:error, reason} ->
        Logger.error(
          "MergeAndPromote: #{repo}##{issue_n} stage/merged NOT engraved after #{@set_stage_attempts} " <>
            "attempts (#{inspect(reason)}) — merge is authoritative + done; the in-flight lock backstops " <>
            "decide/1 and Delegation derives delivery from the merged PR (no arch-waits-forever)"
        )

        :ok

      _ ->
        :ok
    end
  end

  @close_attempts 3
  defp close_with_retry(forge, repo, issue_n, decision_opts, pr_number, attempt \\ 1) do
    case forge.close_issue(repo, issue_n, Keyword.put(decision_opts, :closure, :delivered)) do
      {:error, reason} when attempt < @close_attempts ->
        Logger.warning(
          "MergeAndPromote: PR ##{pr_number} MERGED, issue ##{issue_n} close attempt " <>
            "#{attempt}/#{@close_attempts} FAILED (#{inspect(reason)}) — retrying"
        )

        close_with_retry(forge, repo, issue_n, decision_opts, pr_number, attempt + 1)

      {:error, reason} ->
        Logger.error(
          "MergeAndPromote: PR ##{pr_number} MERGED but issue ##{issue_n} close FAILED after " <>
            "#{@close_attempts} attempts (#{inspect(reason)}) — merged brick stays OPEN; `decide/1` skips " <>
            "`stage/merged` (no re-dispatch), an operator must close it"
        )

        {:error, reason}

      _ ->
        :ok
    end
  end

  @doc """
  Builds the promotion text from supplied observations: approver logins, empty list
  or `:unreadable`; provenance status; and probe status. It performs no verification. Empty
  approvals are rendered as a zero-judge card, although that list alone does not establish the
  card's configuration. Defaults assume provenance passed.
  """
  @spec promote_comment(
          integer(),
          integer(),
          String.t(),
          [String.t()] | :unreadable,
          :ok | {:skipped, term()},
          :probed | :unprobed | :unknown
        ) :: String.t()
  def promote_comment(
        issue_n,
        pr_number,
        producer,
        approvers \\ [],
        wall \\ :ok,
        probe \\ :unknown
      ) do
    """
    ## ✅ Brique ##{issue_n} livrée et fusionnée

    - **Livrée par** : `#{producer}` — PR ##{pr_number} (le producteur a codé, le système a poussé).
    - #{validation_line(approvers, wall)}#{probe_note(approvers, probe)}
    - **Fusionnée par** : le **rail merge** (`chief`), en `merge` (les commits de la PR arrivent tels qu'ils ont été livrés, avec un commit de fusion ; aucun n'est réécrit).
    - **Promue par** : le **rail décision** (`gatekeeper`) — ce commentaire est son acte, et ce ticket sera fermé juste après.
    #{interim_note(approvers)}
    """
  end

  @doc """
  The promotion text of the doc card's forced merge (`:forced_merge`): no jury, the bound and the
  CI checked by the runtime on `head_sha`, merged by the system account forcing the protection.
  """
  @spec forced_promote_comment(
          integer(),
          integer(),
          String.t(),
          String.t(),
          :ok | {:skipped, term()}
        ) ::
          String.t()
  def forced_promote_comment(issue_n, pr_number, producer, head_sha, wall \\ :ok) do
    """
    ## ✅ Brique ##{issue_n} livrée et fusionnée — carte doc, sans juge

    - **Livrée par** : `#{producer}` — PR ##{pr_number} (le producteur a rédigé, le système a poussé).
    - **Avis de** : personne — la carte `doc` ne pose **aucun juge**. Ce qui a été vérifié, par le runtime, sur la tête `#{String.slice(head_sha, 0, 12)}` : la CI du projet **verte**, le diff **dans la borne doc** que le projet déclare, et une tête **inchangée** depuis ces vérifications.#{forced_wall_note(wall)}
    - **Fusionnée par** : le **compte système** (propriétaire de l'org, admin du dépôt), en `merge` **forcé** (`force_merge`, épinglé à la tête vérifiée) — la protection de `main` exige des approbations que cette carte ne produit pas ; aucune approbation n'a été posée.
    - **Promue par** : le **rail décision** (`gatekeeper`) — ce commentaire est son acte, et ce ticket sera fermé juste après.
    """
  end

  defp forced_wall_note(:ok), do: " Le mur de provenance a été franchi."

  defp forced_wall_note({:skipped, why}),
    do: " Le mur de provenance **n'a PAS tourné** (`#{inspect(why)}`)."

  # Unreadable reviews differ from an empty approval list; the latter is rendered as
  # zero-judge without consulting the card. Keep provenance status independent.
  defp validation_line(:unreadable, :ok),
    do:
      "**Avis** : NON LU — l'état des reviews de cette PR n'a pas pu être obtenu de la forge au " <>
        "moment du sceau. Ce merge n'est donc attesté ici par AUCUN avis ; allez les lire sur la " <>
        "PR. Le mur de provenance, lui, a été franchi."

  defp validation_line(:unreadable, {:skipped, why}),
    do:
      "**Avis** : NON LU — l'état des reviews n'a pas pu être obtenu de la forge, et le mur de " <>
        "provenance **n'a PAS tourné** (`#{inspect(why)}`). Rien n'atteste ce merge dans ce " <>
        "commentaire."

  defp validation_line([], :ok),
    do:
      "**Avis de** : personne — la carte de ce ticket ne pose **aucun juge** (chemin zéro-juge, " <>
        "nominal) ; le mur de provenance reste le plancher mécanique, lui, et il a été franchi."

  defp validation_line([], {:skipped, why}),
    do:
      "**Avis de** : personne — la carte de ce ticket ne pose **aucun juge** (chemin zéro-juge, " <>
        "nominal), et le mur de provenance **n'a PAS tourné** (`#{inspect(why)}`). Ce merge ne " <>
        "repose donc sur AUCUN contrôle mécanique : ni jury, ni provenance."

  defp validation_line(approvers, _wall),
    do:
      "**Avis favorable de** : " <>
        Enum.map_join(approvers, ", ", &"`#{&1}`") <>
        " — review(s) **APPROVED** natives, lues sur la PR. L'acceptation, elle, est l'acte du " <>
        "rail décision qui signe ce commentaire."

  # No branch-protection assertion when approvals are empty or unreadable.
  defp interim_note(approvers) when approvers in [[], :unreadable], do: ""

  # Capability wording must agree with the separate merge and decision identities.
  defp interim_note(_approvers),
    do:
      "\n> ⚠ **Interim (dev)** : la branch-protection native **EXIGE les approbations des juges** " <>
        "(push direct sur `main` bloqué) ; LCARS orchestre l'obtention des verdicts, le **rail " <>
        "merge** (`chief`) fusionne, et le **rail décision** (`gatekeeper`) promeut. Cible : y " <>
        "**ajouter le CI vert requis**.\n"

  # Read before merge for the eventual comment. Returned failures and exceptions become
  # unknown; throws and exits are not caught.
  defp probe_state(forge, repo, pr_number, forge_opts) do
    with true <- Fleet.Opts.exported?(forge, :pr_refs, 3),
         {:ok, %{head_sha: sha}} <- forge.pr_refs(repo, pr_number, forge_opts),
         {:ok, probed?} <- forge_actions().probed?(repo, sha, forge_opts) do
      if probed?, do: :probed, else: :unprobed
    else
      _ -> :unknown
    end
  rescue
    _ -> :unknown
  end

  # Shared :forge_actions seam with PodTools.Probe and ReviewLifecycle.CiGate so probe
  # execution and observation use the same backend in tests.
  defp forge_actions,
    do: Application.get_env(:lcars_fleet, :forge_actions, Fleet.Forge.Client.Actions)

  # Only an established unprobed head with readable approvals gets an absence warning.
  # Unknown means unreadable, not unprobed.
  defp probe_note(approvers, _probe) when approvers in [[], :unreadable], do: ""

  defp probe_note(_approvers, :unprobed),
    do:
      "\n    - ⚠ **Aucune sonde n'a tourné sur cette tête** — les avis ci-dessus sont rendus sans " <>
        "mesure de pertinence des tests. Le verdict reste valable ; sa base est plus étroite."

  defp probe_note(_approvers, _probed_or_unknown), do: ""

  # Read before merge for annotation, not quorum enforcement. Unscoped approvals can name
  # reviews of earlier commits. A returned read failure is :unreadable, never an empty jury;
  # exceptions propagate.
  @spec approving_judges(module(), String.t(), integer(), keyword()) ::
          {:ok, [String.t()]} | :unreadable
  defp approving_judges(forge, repo, pr_number, forge_opts) do
    case forge.pr_review_state(repo, pr_number, Keyword.put(forge_opts, :head_sha, :unscoped)) do
      {:ok, %{verdicts: verdicts}} when is_map(verdicts) ->
        {:ok,
         verdicts
         |> Enum.filter(fn {_login, verdict} -> verdict == :approved end)
         |> Enum.map(&elem(&1, 0))
         |> Enum.sort()}

      _ ->
        :unreadable
    end
  end
end
