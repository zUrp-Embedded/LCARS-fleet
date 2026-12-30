defmodule Fleet.MCP.PodTools.Delegation.Arbitrate do
  @moduledoc """
  `issue_arbitrate`: the architect says its decision on a ticket of ITS project that waits for it
  (`lcars-awaits-arch`), and every worker dispatched on the ticket afterwards receives it in its
  order (`Fleet.Pilot.BriefBuilder`, through `Fleet.Workflow.Arbitration`) — workers never read
  the forge.

  The system writes, at the architect's call: the text, word for word, committed in the project's
  ops face at `Fleet.Layout.arbitration_ref/1` — authored by the architect's account, committed by
  the system — then a comment on the ticket, in the architect's name, that shows it with its
  version (`<ref> @ <commit>`). The comment is a view: the order reads ops.

  Refused, with a named cause and nothing written: another role than the architect, a ticket of
  another project (`repo` naming another one), a ticket that does not wait for the architect, a wait
  the brief's judge raised — at that stage the answer is the brief, rewritten (`issue_create` with
  `supersedes`) — or a wait whose origin cannot be established (the gesture refuses in doubt,
  `Fleet.Forge.Protocol.wait_origin/1`); an empty text or one carrying a protocol marker, a
  forge or an ops face that cannot be read. The same text as the ticket's last arbitration is not
  archived twice: its comment is posted only if the thread does not carry it yet.

  The gesture dispatches nothing and lifts nothing: the mandate still ends with `submit_result`.
  """

  require Logger

  alias Fleet.Credentials.ForgeIdentity
  alias Fleet.Credentials.RoleIdentity
  alias Fleet.Forge.Payload
  alias Fleet.Forge.Protocol
  alias Fleet.Layout
  alias Fleet.MCP.PodTools.Delegation.Gate
  alias Fleet.Workflow.Arbitration
  alias Fleet.Workflow.OpsObjectSync

  @awaits_arch Fleet.Labels.awaits_arch()

  @brief_remedy "corrige le brief par `issue_create` avec `supersedes: <n° de ce ticket>` — la " <>
                  "fleet retire l'ancien ticket elle-même"

  @doc """
  Archives `text` as the architect's arbitration on ticket `number` of its bound project and shows
  it on the ticket. `args["repo"]`, when given, must be that project. Options: `:ops_root`
  (default `Fleet.Layout.ops_root/0`), `:commit_fun` (default `OpsObjectSync.commit_object/4`).
  Returns the archived version; refusals are `{:error, cause}`.
  """
  @spec arbitrate(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def arbitrate(args, state, opts \\ [])

  def arbitrate(%{"number" => number, "text" => text} = args, state, opts)
      when is_integer(number) and number > 0 and is_binary(text) do
    with {:ok, %{role: role, repo: bound}} <- Gate.require_architect(state),
         :ok <- own_project(Map.get(args, "repo"), bound),
         :ok <- text_ok(text),
         {:ok, forge} <- Gate.conforming_forge(),
         :ok <- reads_threads(forge),
         {:ok, issue} <- read(forge.get_issue(bound, number, []), :ticket_unreadable, number),
         :ok <- awaits_arch(issue, number),
         {:ok, bodies} <- thread(forge, bound, number),
         :ok <- arbitrable(Protocol.wait_origin(bodies), number),
         {:ok, archived} <- archived(bound, number, opts),
         {:ok, author} <- architect_author(bound, role) do
      target = %{forge: forge, repo: bound, role: role, n: number, bodies: bodies}

      case List.last(archived) do
        %{text: ^text} = last -> show(target, last, true)
        _ -> archive(target, text, author, opts)
      end
    end
  end

  def arbitrate(_args, _state, _opts), do: {:error, :invalid_arguments}

  # An architect's project is its channel's: naming another one is refused, never silently swapped.
  defp own_project(named, bound) when named in [nil, bound], do: :ok
  defp own_project(named, _bound), do: {:error, {:not_your_project, named}}

  defp text_ok(text) do
    if String.trim(text) == "", do: {:error, :text_required}, else: no_marker(text)
  end

  # The rail reads its own markers back from the thread: a text carrying one would forge them.
  defp no_marker(text) do
    case Protocol.marker_in(text) do
      nil -> :ok
      found -> {:error, {:protocol_marker_in_text, found}}
    end
  end

  # `list_comments/3` is an optional callback of the forge seam: required here.
  defp reads_threads(forge) do
    if function_exported?(forge, :list_comments, 3),
      do: :ok,
      else: {:error, {:seam_misconfigured, forge, [list_comments: 3]}}
  end

  defp read({:ok, %{} = map}, _cause, _n), do: {:ok, map}
  defp read(other, cause, n), do: {:error, {cause, n, other}}

  defp awaits_arch(issue, n) do
    if @awaits_arch in Payload.label_names(issue),
      do: :ok,
      else: {:error, {:ticket_not_awaiting_arch, n, refused_hint()}}
  end

  defp thread(forge, repo, n) do
    case forge.list_comments(repo, n, []) do
      {:ok, comments} when is_list(comments) ->
        {:ok, for(%{} = c <- comments, do: Map.get(c, "body") || "")}

      other ->
        {:error, {:ticket_thread_unreadable, n, other}}
    end
  end

  defp arbitrable(:arbitrable, _n), do: :ok

  defp arbitrable(:brief_judge, n), do: {:error, {:brief_judge_escalation, n, refused_hint()}}
  defp arbitrable(:unknown, n), do: {:error, {:wait_origin_unknown, n, refused_hint()}}

  defp refused_hint,
    do:
      "aucun arbitrage n'est reçu ici : un arbitrage répond à une escalade d'un juge du " <>
        "livrable, d'un producteur bloqué ou d'une erreur terminale. Pour changer ce que le " <>
        "ticket demande, " <> @brief_remedy <> "."

  defp archived(repo, n, opts) do
    case Arbitration.archived(repo, n, Keyword.take(opts, [:ops_root])) do
      {:ok, _} = ok -> ok
      {:error, reason} -> {:error, {:ops_unreadable, n, reason}}
    end
  end

  # The architect is the author of its word; the system commits it.
  defp architect_author(repo, role) do
    case RoleIdentity.login(Fleet.Catalogue.role_key(repo, role)) do
      {:ok, login} -> {:ok, {login, ForgeIdentity.forge_email(login)}}
      {:error, reason} -> {:error, {:architect_account_unresolved, reason}}
    end
  end

  defp archive(target, text, author, opts) do
    ref = Layout.arbitration_ref(target.n)
    commit = Keyword.get(opts, :commit_fun, &OpsObjectSync.commit_object/4)
    work_dir = Arbitration.work_dir(target.repo, Keyword.take(opts, [:ops_root]))

    case commit.(work_dir, ref, text, label: "arbitration", push: :ops, author: author) do
      {:ok, sha, _push_state} ->
        show(target, %{text: text, ref: ref, sha: sha}, false)

      {:error, reason} ->
        {:error, {:arbitration_not_archived, target.n, reason}}
    end
  end

  # The comment that shows the archived version; a thread already carrying it is not written again.
  defp show(target, entry, already?) do
    shown? = entry.sha in Protocol.arbitration_shas(target.bodies, target.n)

    result = %{
      "issue" => target.n,
      "archived" => "#{entry.ref} @ #{entry.sha}",
      "already_archived" => already?
    }

    if shown? do
      {:ok, Map.merge(result, %{"commented" => false, "note" => note(:shown)})}
    else
      post(target, entry, result)
    end
  end

  defp post(target, entry, result) do
    body = comment(target.n, entry.text, entry.ref, entry.sha)

    with {:ok, identity} <-
           RoleIdentity.for_role(Fleet.Catalogue.role_key(target.repo, target.role)) do
      case target.forge.post_comment(target.repo, target.n, body, token: identity.token) do
        {:ok, _} ->
          {:ok, Map.merge(result, %{"commented" => true, "note" => note(:posted)})}

        {:error, reason} ->
          Logger.warning(
            "Delegation: issue_arbitrate #{target.repo}##{target.n} archived " <>
              "(#{entry.sha}) but its comment was NOT posted (#{inspect(reason)})"
          )

          {:error, {:arbitration_comment_not_posted, target.n, result["archived"], reason}}
      end
    end
  end

  # The ticket's view of the arbitration: the text, its version in ops, and the marker the system
  # reads back when the ops face is absent (`BriefBuilder`).
  defp comment(n, text, ref, sha) do
    "**Architecte** — arbitrage sur ce ticket. Il est archivé dans ops : tout worker dispatché " <>
      "ensuite sur ce ticket le reçoit dans son ordre, lu dans ops à ce commit. Ce commentaire " <>
      "en est une vue pour les humains : l'éditer ne change pas ce que les workers reçoivent." <>
      "\n\n" <>
      String.trim_trailing(text) <>
      "\n\nArbitrage : `#{ref} @ #{sha}`\n\n" <>
      Protocol.arbitration_marker(n, sha)
  end

  defp note(:posted),
    do:
      "arbitrage archivé dans ops et montré sur le ticket : chaque worker dispatché ensuite sur ce " <>
        "ticket le reçoit dans son ordre. Ton mandat se rend toujours par submit_result."

  defp note(:shown),
    do:
      "cet arbitrage est déjà archivé et montré sur le ticket : rien n'est écrit une seconde fois."
end
