defmodule Fleet.MCP.PodTools.Delegation.PrRework do
  @moduledoc """
  `pr_rework`: the architect sends an open fleet PR of ITS project back to its producer, with an
  instruction. The PR and its branch are kept; the producer resumes on them.

  The system writes, at the architect's call: the instruction, word for word, committed in the
  project's ops face at `Fleet.Layout.arch_rework_ref/3` — authored by the architect's account,
  committed by the system (`Fleet.Workflow.ArchReworkInstruction`) — then the order: a comment on
  the PR, in the architect's name (its role token, never the system's), that shows the instruction
  with its version (`<ref> @ <commit>`) and carries the order's marker
  (`Fleet.Forge.Protocol.arch_rework_marker/3`). The marker says an order exists; the comment is a
  view for humans: the producer's order reads the instruction in ops, never on the thread. An
  instruction ops cannot archive is not ordered: the cause is named and nothing is posted.

  It dispatches nothing: the poller's PR path serves the order (`Fleet.Pilot.StepDispatcher.
  ReviewLifecycle.ArchRework`) at the first pass where the PR is free — at the latest the pass after
  the architect lifts its mandate (`submit_result`), which is still how the mandate ends. That path
  reuses the PR rework that already exists, so the producer integrates the PR's base first, and its
  brief carries the instruction: the producer is forge-blind, the comment alone would not reach it.

  Refused, with a named cause and nothing written on the forge: a PR closed or merged, a PR whose
  head is not a fleet branch, a PR whose ticket does not wait for the architect
  (`lcars-awaits-arch`), `lcars-in-flight` on the PR or on its ticket (a role is in flight), an
  empty instruction or one carrying a protocol marker (`Fleet.Forge.Protocol.marker_in/1` — the
  rail would read it as its own), a forge that cannot be read. An order already pending on the
  PR's head — its marker on the thread, its instruction in ops — is not written twice: the answer
  says so. A marker with no instruction in ops was not given by this gesture and pends nothing.

  The rework ordered here is one more, outside the card's budget: no counter is read or written,
  no marker is removed. If the head handed back still does not pass, the rail escalates again.
  """

  alias Fleet.Credentials.RoleIdentity
  alias Fleet.Forge.Payload
  alias Fleet.Forge.Protocol
  alias Fleet.MCP.PodTools.Delegation.Gate
  alias Fleet.Workflow.ArchReworkInstruction
  alias Fleet.Workflow.OpsObjectSync

  @awaits_arch Fleet.Labels.awaits_arch()
  @in_flight Fleet.Labels.in_flight()

  @doc """
  Orders the rework of PR `pr` of the architect's bound project with `instruction`. Returns the
  order, or the order already pending on the PR's head; refusals are `{:error, cause}`. Options:
  `:ops_root` (default the `:mcp_ops_root` env, else `Fleet.Layout.ops_root/0`), `:commit_fun`
  (default `OpsObjectSync.commit_object/4`).
  """
  @spec order(integer(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def order(pr, instruction, state, opts \\ [])

  def order(pr, instruction, state, opts)
      when is_integer(pr) and pr > 0 and is_binary(instruction) do
    opts = Keyword.put_new_lazy(opts, :ops_root, &ops_root/0)
    text = String.trim(instruction)

    with {:ok, %{role: role, repo: repo}} <- Gate.require_architect(state),
         :ok <- instruction_ok(text),
         {:ok, forge} <- Gate.conforming_forge(),
         :ok <- reads_pulls(forge),
         {:ok, pull} <- read(forge.get_pull(repo, pr, []), :pr_unreadable, pr),
         :ok <- open_pr(pull, pr),
         {:ok, {issue_n, producer}} <- fleet_branch(pull, pr),
         {:ok, sha8} <- head_sha8(pull, pr),
         {:ok, issue} <- read(forge.get_issue(repo, issue_n, []), :ticket_unreadable, issue_n),
         :ok <- awaits_arch(issue, issue_n),
         :ok <- free(pull, {:in_flight_on_pr, pr}),
         :ok <- free(issue, {:in_flight_on_ticket, issue_n}),
         {:ok, comments} <- read(forge.list_comments(repo, pr, []), :pr_thread_unreadable, pr) do
      bodies = for %{} = c <- comments, do: Map.get(c, "body") || ""

      target = %{
        pr: pr,
        issue: issue_n,
        producer: producer,
        sha8: sha8,
        base: Payload.base_ref(pull)
      }

      case pending(repo, target, bodies, opts) do
        {:ok, pending} -> {:ok, already(target, pending)}
        :none -> post(forge, repo, role, target, text, bodies, opts)
        {:error, _cause} = refused -> refused
      end
    end
  end

  def order(_pr, _instruction, _state, _opts), do: {:error, :invalid_arguments}

  defp ops_root, do: Application.get_env(:lcars_fleet, :mcp_ops_root, Fleet.Layout.ops_root())

  # The first order pending on the head that the gesture gave — its instruction archived in ops.
  # A marker with none (forged, or older than the archive) pends nothing: the next order takes a
  # round past it. A face that does not answer cannot say: nothing is written.
  defp pending(repo, target, bodies, opts) do
    bodies
    |> Protocol.arch_rework_pending_orders(target.pr, target.sha8)
    |> Enum.reduce_while(:none, fn order, :none ->
      case ArchReworkInstruction.archived(repo, target.pr, order.sha8, order.round, opts) do
        {:ok, entry} -> {:halt, {:ok, Map.put(order, :entry, entry)}}
        :none -> {:cont, :none}
        {:error, reason} -> {:halt, {:error, {:ops_unreadable, target.pr, reason}}}
      end
    end)
  end

  defp instruction_ok(""), do: {:error, :instruction_required}

  defp instruction_ok(text) do
    case Protocol.marker_in(text) do
      nil -> :ok
      found -> {:error, {:protocol_marker_in_body, found}}
    end
  end

  # `get_pull/3` and `list_comments/3` are optional callbacks of the forge seam: required here.
  defp reads_pulls(forge) do
    missing =
      Enum.reject([get_pull: 3, list_comments: 3], fn {f, a} ->
        function_exported?(forge, f, a)
      end)

    if missing == [], do: :ok, else: {:error, {:seam_misconfigured, forge, missing}}
  end

  defp read({:ok, %{} = map}, _cause, _n), do: {:ok, map}
  defp read({:ok, list}, _cause, _n) when is_list(list), do: {:ok, list}
  defp read(other, cause, n), do: {:error, {cause, n, other}}

  defp open_pr(pull, pr) do
    cond do
      Payload.merged?(pull) -> {:error, {:pr_merged, pr}}
      Payload.state(pull) != "open" -> {:error, {:pr_not_open, pr, Payload.state(pull)}}
      true -> :ok
    end
  end

  defp fleet_branch(pull, pr) do
    head = Payload.head_ref(pull) || ""

    case Protocol.parse_feature_branch(head) do
      {:ok, _} = ok -> ok
      :error -> {:error, {:not_fleet_branch, pr, head}}
    end
  end

  defp head_sha8(pull, pr) do
    case Payload.head_sha(pull) do
      sha when is_binary(sha) and byte_size(sha) >= 8 ->
        {:ok, sha |> binary_part(0, 8) |> String.downcase()}

      _ ->
        {:error, {:pr_head_unreadable, pr}}
    end
  end

  defp awaits_arch(issue, issue_n) do
    if @awaits_arch in Payload.label_names(issue),
      do: :ok,
      else: {:error, {:ticket_not_awaiting_arch, issue_n}}
  end

  defp free(item, cause) do
    if @in_flight in Payload.label_names(item), do: {:error, cause}, else: :ok
  end

  # The instruction is archived first: an order posted without its version in ops would never be
  # served, while the architect believes the rework ordered.
  defp post(forge, repo, role, target, text, bodies, opts) do
    round = Protocol.arch_rework_next_round(bodies, target.pr, target.sha8)
    author = OpsObjectSync.author_role(repo, role)

    with {:ok, identity} <- RoleIdentity.for_role(Fleet.Catalogue.role_key(repo, role)),
         {:ok, entry} <- archive(repo, target, round, text, author, opts) do
      order = body(target, entry, round)
      archived = "#{entry.ref} @ #{entry.sha}"

      case forge.post_comment(repo, target.pr, order, token: identity.token) do
        {:ok, _} ->
          {:ok,
           result(target)
           |> Map.put("ordered", true)
           |> Map.put("archived", archived)
           |> Map.put(
             "note",
             "reprise commandée : elle part au tour du poller qui suit ton submit_result " <>
               "(ou au premier tour où la PR est libre). Ta consigne est archivée dans ops, " <>
               "c'est là que le producteur la lit ; le commentaire sur la PR en est une vue."
           )}

        {:error, reason} ->
          {:error, {:order_not_posted, target.pr, reason}}
      end
    end
  end

  defp archive(repo, target, round, text, author, opts) do
    key = {target.pr, target.sha8, round}

    case ArchReworkInstruction.archive(repo, key, text, author, opts) do
      {:ok, _entry} = ok -> ok
      {:error, reason} -> {:error, {:instruction_not_archived, target.pr, reason}}
    end
  end

  defp already(target, pending) do
    result(target)
    |> Map.put("ordered", false)
    |> Map.put("already_ordered", true)
    |> Map.put("archived", "#{pending.entry.ref} @ #{pending.entry.sha}")
    |> Map.put(
      "note",
      "une reprise est déjà commandée sur cette tête (ordre #{pending.round}) : elle part au tour " <>
        "qui suit ton submit_result. Rien n'est posté une seconde fois."
    )
  end

  defp result(target),
    do: %{
      "pr" => target.pr,
      "issue" => target.issue,
      "producer" => target.producer,
      "head" => target.sha8
    }

  defp body(target, entry, round) do
    base = if is_binary(target.base), do: "`#{target.base}`", else: "la base de la PR"

    "**Architecte** — reprise commandée sur la PR ##{target.pr} (ticket ##{target.issue}), tête " <>
      "`#{target.sha8}` : le producteur `#{target.producer}` reprend CETTE PR, sa branche est " <>
      "gardée. Sa reprise intègre d'abord #{base}, puis suit la consigne ci-dessous ; elle part " <>
      "au tour du poller qui suit la levée du mandat d'arbitrage. C'est une reprise de plus, hors " <>
      "budget : aucun compteur ne bouge, et une tête qui ne passe toujours pas revient à " <>
      "l'architecte.\n\n" <>
      "La consigne est archivée dans ops : le producteur la reçoit dans son ordre, lue " <>
      "dans ops à ce commit. Ce commentaire en est une vue pour les humains : l'éditer ne " <>
      "change pas ce que le producteur reçoit.\n\n**Consigne :**\n\n" <>
      String.trim_trailing(entry.text) <>
      "\n\nConsigne : `#{entry.ref} @ #{entry.sha}`\n\n" <>
      Protocol.arch_rework_marker(target.pr, target.sha8, round)
  end
end
