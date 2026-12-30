defmodule Fleet.Pilot.StepDispatcher.ReviewLifecycle.DocMerge do
  @moduledoc """
  The checks before the doc card's forced merge (`merge: forced_within_bound`), on the PR's head,
  in this order — any one that does not pass sends NO merge request, forced or not:

  1. THE CI, by `CiGate` exactly as before a juror (the card's `ci` is `required`, and the gate is
     run as `:required` whatever it says): green proceeds with the head it read; red is the
     producer's rework (`Remediation.ci_red_rework/4`, the card's budget); pending or absent is a
     bounded wait, then an escalation (`ci_stalled`, `ci_impossible`).
  2. THE BOUND, read now (`Fleet.Project.Declaration.doc_bound/2`): the project's `.lcars.json`'s,
     or else its catalogue's default; absent, invalid or unreadable is an escalation.
  3. THE DIFF of the head CI was read on, measured against its merge base with the PR's base in the
     project's code clone (`Fleet.Workflow.DocBound.measure/4`): outside the bound, or not
     measurable, is an escalation. The delivery's own check does not stand in for this one: the
     head merged is judged, whatever pushed it.
  4. THE HEAD, read again: moved since CI was read is an escalation.

  Then `{:merge, sha}`: the caller merges, forced and pinned to `sha` (`head_commit_id`). The
  window between step 4 and the merge is closed by the forge: Gitea 1.26.1 compares the field with
  the PR's head and refuses a stale one with `409 head out of date`, merging nothing (measure Q7,
  probe run 3798, `.gitea/probes/merge-protection/REPONSES.md`); the lifecycle escalates that
  refusal as `doc_head_refused_by_forge`. The CI check of step 1 is the runtime's own and nothing
  on the forge replaces it: a repository admin's `force_merge` skips the `CI / *` status rule too
  (measure Q5, same run).

  Escalations go to the architect (`lcars-awaits-arch`) with a comment naming the cause.
  """

  require Logger

  alias Fleet.Forge.Payload
  alias Fleet.Pilot.StepDispatcher.ArchEscalation
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.{CiGate, Ctx, Remediation}
  alias Fleet.Workflow.DocBound

  @doc """
  `{:merge, head_sha}` when every check passed, or `{:done, outcome}`: what the lifecycle returns
  instead (a rework, a wait, an escalation). Seams in `ctx.opts`: `:code_root` (the project's
  code clone), `:catalogue_root` (the catalogue whose default bound applies, default the
  project's), `:doc_diff_fun` (`(repo, head_branch, base_branch, sha) -> {:ok, entries} |
  {:error, why}`, default: fetch and measure in the code clone).
  """
  @spec preflight(integer(), String.t(), Ctx.t()) ::
          {:merge, String.t()} | {:done, {:ok, tuple()} | {:skipped, term()} | {:error, term()}}
  def preflight(pr_number, head, %Ctx{} = ctx) do
    case CiGate.decide(pr_number, head, ctx, fn -> :required end) do
      {:proceed, %{sha: sha}} when is_binary(sha) ->
        bounded(pr_number, head, sha, ctx)

      {:proceed, other} ->
        escalate(
          pr_number,
          head,
          ctx,
          :doc_bound_unverifiable,
          "la CI verte n'a pas nommé sa tête (#{inspect(other)})"
        )

      {:refuse, :ci_red, message} ->
        {:done, Remediation.ci_red_rework(pr_number, head, message, ctx)}

      {:wait, reason} ->
        {:done, {:skipped, reason}}

      {:escalate, class, message} ->
        {:done, Remediation.ci_stalled(pr_number, head, class, message, ctx)}
    end
  end

  defp bounded(pr_number, head, sha, %Ctx{} = ctx) do
    with {:bound, {:ok, bound}} <- {:bound, read_bound(ctx)},
         {:diff, {:ok, entries}} <- {:diff, measure(head, sha, ctx)},
         {:check, :ok} <- {:check, DocBound.check(bound, entries)},
         {:head, {:ok, ^sha}} <- {:head, current_head(pr_number, ctx)} do
      Logger.info(
        "StepDispatcher: doc PR #{ctx.repo}##{pr_number} — CI green, diff within the bound, head " <>
          "#{String.slice(sha, 0, 12)} unchanged → forced merge"
      )

      {:merge, sha}
    else
      {:bound, {:error, why}} ->
        escalate(
          pr_number,
          head,
          ctx,
          :doc_bound_absent,
          "le projet ne déclare plus de borne doc utilisable au moment du merge " <>
            "(#{DocBound.describe_absence(why)})"
        )

      {:diff, {:error, why}} ->
        escalate(
          pr_number,
          head,
          ctx,
          :doc_bound_unverifiable,
          "le diff de la tête #{short(sha)} n'a pas pu être mesuré (`#{inspect(why)}`)"
        )

      {:check, {:error, refusal}} ->
        escalate(
          pr_number,
          head,
          ctx,
          :doc_bound_outside,
          "le diff de la tête #{short(sha)} sort de la borne doc : #{DocBound.describe(refusal)}"
        )

      {:head, {:ok, other}} ->
        escalate(
          pr_number,
          head,
          ctx,
          :doc_head_moved,
          "la tête a bougé entre la vérification (#{short(sha)}) et le merge (#{short(other)})"
        )

      {:head, {:error, why}} ->
        escalate(
          pr_number,
          head,
          ctx,
          :doc_head_moved,
          "la tête n'a pas pu être relue avant le merge (`#{inspect(why)}`) : rien n'atteste " <>
            "qu'elle est encore #{short(sha)}"
        )
    end
  end

  defp read_bound(%Ctx{} = ctx) do
    opts = Keyword.take(ctx.opts, [:code_root, :catalogue_root])
    Fleet.Project.Declaration.doc_bound(ctx.repo, opts)
  end

  defp measure(head, sha, %Ctx{} = ctx) do
    base = Keyword.fetch!(ctx.opts, :pr_base_branch)
    diff_fun = Keyword.get(ctx.opts, :doc_diff_fun, &default_diff(&1, &2, &3, &4, ctx.opts))
    diff_fun.(ctx.repo, head, base, sha)
  end

  defp current_head(pr_number, %Ctx{} = ctx) do
    case ctx.forge.get_pull(ctx.repo, pr_number, ctx.forge_opts) do
      {:ok, pull} ->
        case Payload.head_sha(pull) do
          sha when is_binary(sha) -> {:ok, sha}
          _ -> {:error, :no_head_sha}
        end

      {:error, _} = err ->
        err
    end
  end

  @doc false
  # The head, measured in the project's code clone: both branches fetched from the forge, the SHA
  # required as a commit there, the diff against its merge base with the base branch.
  @spec default_diff(String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, [DocBound.entry()]} | {:error, term()}
  def default_diff(repo, head_branch, base_branch, sha, opts) do
    dir =
      Path.join(
        Keyword.get(opts, :code_root, Fleet.Layout.code_root()),
        Fleet.Layout.project_name(repo)
      )

    if File.dir?(dir),
      do: fetch_and_measure(dir, head_branch, base_branch, sha),
      else: {:error, :no_local_clone}
  end

  defp fetch_and_measure(dir, head_branch, base_branch, sha) do
    with :ok <-
           Fleet.Project.GitOps.run(
             ["-C", dir, "fetch", "-q", "origin", head_branch, base_branch],
             auth: true
           ),
         {:ok, _} <-
           Fleet.Project.GitOps.read(["-C", dir, "cat-file", "-e", "#{sha}^{commit}"]) do
      DocBound.measure(dir, "refs/remotes/origin/#{base_branch}", sha)
    end
  end

  defp escalate(pr_number, head, %Ctx{} = ctx, class, message) do
    Logger.warning("StepDispatcher: doc PR #{ctx.repo}##{pr_number} NOT merged — #{message}")

    {:done,
     ArchEscalation.escalate_merge_blocked(Ctx.arch_seams(ctx), pr_number, head, class, message)}
  end

  defp short(sha), do: "`#{String.slice(sha, 0, 12)}`"
end
