defmodule Fleet.Pilot.StepDispatcher.ReviewLifecycle.ArchRework do
  @moduledoc """
  Serves the architect's order to send a PR back to its producer (`pr_rework`).

  The gesture archives the instruction in the project's ops face
  (`Fleet.Workflow.ArchReworkInstruction`, at `Fleet.Layout.arch_rework_ref/3`) and posts the
  order on the PR thread — a view of the instruction and an `[arch-rework:pr-N:sha8:k]` marker,
  `Fleet.Forge.Protocol.arch_rework_marker/3` — while the ticket waits for the architect. It
  dispatches nothing itself: the order is served here, by the poller's PR path
  (`StepDispatcher.dispatch_review/2`), once the PR is past the gates that come first — no
  `lcars-in-flight` on the PR, not a draft, its ticket no longer `lcars-awaits-arch`. So the
  rework leaves at the latest at the pass that follows the architect's `submit_result`, and every pass
  until then is the ordinary skip.

  A pending order — given on the PR's current head, no `[arch-rework-sent:…]` of its round — comes
  before everything the PR path would otherwise do (judges, CI-red ladder, merge, escalations):
  the producer reworks through the PR rework that already exists (`RoleDispatch.dispatch(:rework,
  …)`), which integrates the base first, takes the lock on the PR and picks the pod, and whose brief
  carries the instruction (`BriefBuilder.rework_brief/7`). No budget is read and no counter is
  written: it is one rework more, outside the card's budget; the reworks that follow stay under it.

  The thread carries state, ops carries the word. The instruction the producer receives is read
  in ops, at the version the gesture archived for that order — never on the thread, whose comment
  is a view anyone can edit. A pending marker with no version in ops was not given by the gesture (a
  forged comment, or an order older than the archive): it is not served, the log says so, and the
  PR follows its ordinary path. An ops face that does not answer holds the order back — the pass
  skips (`:criterion_unavailable`), the log says so, and the next pass retries —: a rework never
  leaves without its instruction, and never with one read elsewhere, as an order never leaves
  without an arbitration that exists (`BriefBuilder.rework_order/7`).

  The sent marker is posted once the rework is queued — started, or queued with an unconfirmed
  wake, as `Remediation` counts its CI reworks. A dispatch that queued nothing (busy, capacity)
  posts nothing and is served again at the next pass, and its skip comes back unchanged to the
  poller's wait labels. While the lock is on the PR, the pass skips it; once the producer hands a
  new head back, the order — keyed on the old head — is spent, whatever its marker became, and the
  PR follows its ordinary path. A head handed back unchanged leaves the order spent too, as long
  as its sent marker was posted.

  A thread that cannot be read serves nothing and lets the PR path decide, as before: the CI-red
  ladder, which reads the same thread, skips then. The markers are read without checking their
  author, as the CI markers are: a forged order marker finds no instruction in ops and serves
  nothing; a forged sent marker can only keep an order from leaving, never make one leave.
  """

  require Logger

  alias Fleet.Forge.Protocol
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Ctx
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.RoleDispatch
  alias Fleet.Workflow.ArchReworkInstruction

  @doc """
  Dispatches the producer's rework for the pending order on `head_sha`, its instruction read in
  ops, or `:none` when there is none the gesture gave (or the thread is unreadable): the caller then
  goes on with the PR's ordinary path. An ops face that does not answer is
  `{:skipped, :criterion_unavailable}`: nothing leaves at this pass.
  """
  @spec serve(integer(), String.t(), String.t() | nil, Ctx.t()) ::
          :none | {:ok, tuple()} | {:skipped, term()} | {:error, term()}
  def serve(pr_number, head, head_sha, %Ctx{} = ctx) do
    with sha8 when is_binary(sha8) <- sha8(head_sha),
         true <- Fleet.Opts.exported?(ctx.forge, :list_comments, 3),
         {:ok, bodies} <- thread(pr_number, ctx),
         [_ | _] = pending <- Protocol.arch_rework_pending_orders(bodies, pr_number, sha8),
         {:ok, order} <- archived(pending, pr_number, ctx) do
      dispatch(order, pr_number, head, ctx)
    else
      {:skipped, _} = held -> held
      _ -> :none
    end
  end

  # The first pending order whose instruction ops holds, with that instruction. A marker with no
  # version is passed over; a face that does not answer holds every order back for this pass.
  defp archived(pending, pr_number, %Ctx{} = ctx) do
    ops = Keyword.take(ctx.opts, [:ops_root])

    Enum.reduce_while(pending, :none, fn order, :none ->
      case ArchReworkInstruction.archived(ctx.repo, pr_number, order.sha8, order.round, ops) do
        {:ok, entry} ->
          {:halt, {:ok, Map.put(order, :instruction, entry)}}

        :none ->
          Logger.warning(
            "StepDispatcher: PR #{ctx.repo}##{pr_number} architect's rework order " <>
              "#{order.round} on #{order.sha8} has NO instruction in ops — not given by the " <>
              "gesture, not served"
          )

          {:cont, :none}

        {:error, reason} ->
          Logger.warning(
            "StepDispatcher: PR #{ctx.repo}##{pr_number} architect's rework order " <>
              "#{order.round} on #{order.sha8}: its instruction in ops is UNREADABLE " <>
              "(#{inspect(reason)}) — held, the next pass retries"
          )

          {:halt, {:skipped, :criterion_unavailable}}
      end
    end)
  end

  defp sha8(sha) when is_binary(sha) and byte_size(sha) >= 8,
    do: sha |> binary_part(0, 8) |> String.downcase()

  defp sha8(_sha), do: nil

  defp thread(pr_number, %Ctx{} = ctx) do
    case ctx.forge.list_comments(ctx.repo, pr_number, ctx.forge_opts) do
      {:ok, comments} when is_list(comments) ->
        {:ok, for(%{} = c <- comments, do: Map.get(c, "body") || "")}

      other ->
        Logger.warning(
          "StepDispatcher: PR #{ctx.repo}##{pr_number} thread UNREADABLE for the architect's " <>
            "rework orders (#{inspect(other)}) — none served this pass, ordinary path"
        )

        :unreadable
    end
  end

  defp dispatch(order, pr_number, head, %Ctx{} = ctx) do
    with {:ok, {issue_n, producer}} <- RoleDispatch.parse_feature_branch_or_skip(head) do
      Logger.info(
        "StepDispatcher: PR #{ctx.repo}##{pr_number} (issue ##{issue_n}) — architect's rework " <>
          "order #{order.round} on #{order.sha8} (#{order.instruction.ref} @ " <>
          "#{String.slice(order.instruction.sha, 0, 12)}) → #{producer} reworks"
      )

      ordered = %Ctx{ctx | opts: Keyword.put(ctx.opts, :arch_instruction, order.instruction.text)}

      case RoleDispatch.dispatch(:rework, pr_number, head, producer, ordered) do
        {:ok, _} = started ->
          mark_sent(order, pr_number, producer, ctx)
          started

        {:error, {:wake_unreached, _pod_id, _role, _reason}} = queued ->
          mark_sent(order, pr_number, producer, ctx)
          queued

        not_queued ->
          not_queued
      end
    end
  end

  # A marker not posted leaves the order pending on this head: while the lock holds the PR nothing
  # is served, and a new head spends the order. Only a head handed back unchanged, with its marker
  # lost, would be reworked once more.
  defp mark_sent(order, pr_number, producer, %Ctx{} = ctx) do
    marker = Protocol.arch_rework_sent_marker(pr_number, order.sha8, order.round)

    body =
      "**Reprise** — la reprise commandée par l'architecte sur `#{order.sha8}` est partie : " <>
        "`#{producer}` reprend la PR avec sa consigne.\n\n" <> marker

    opts =
      ctx.forge_opts
      |> Keyword.put(:dedup_signature, marker)
      |> Keyword.put(:dedup_any_author, true)

    case ctx.forge.post_comment(ctx.repo, pr_number, body, opts) do
      {:ok, _} ->
        :ok

      {:error, why} ->
        Logger.warning(
          "StepDispatcher: PR #{ctx.repo}##{pr_number} architect's rework sent, marker NOT " <>
            "posted (#{inspect(why)})"
        )
    end
  end
end
