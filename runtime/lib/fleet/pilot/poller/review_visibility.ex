defmodule Fleet.Pilot.Poller.ReviewVisibility do
  @moduledoc """
  Keeps every fleet PR of a listed ticket in its poller's sight. The poller lists issues and PRs
  assigned to its human only (`Fleet.Pilot.Poller`), so a fleet PR without that assignee is
  invisible to the PR path and to the reconciliation of its lock, while its ticket, still listed,
  is dispatched again at every pass for a step its card does not have.

  The repair starts from the listed tickets, never from a wider listing: a ticket in
  `stage/review`, not awaiting the architect, whose fleet PR (`lcars/issue-<N>-<role>`) is absent
  from the human-scoped PR listing. Only when such a ticket exists are the repository's open PRs
  read once without the assignee filter, and each of its fleet PRs is settled:

    * no assignee: the review handoff the completer did not finish is resumed
      (`Fleet.Pilot.StepRunCompleter`, intent `:review`: jury, build stopwatch, assignment, a
      chain the first forge error ends), the forge side only — no agent run is replayed:
      1. the jury: each juror of the PR's card (`seams.jury_of`, the jury
         `Fleet.Pilot.StepDispatcher.dispatch_review/2` serves) that is neither requested on the
         PR nor in its review records is requested — those only, so a request that landed
         despite its error is not asked again (a second request of a juror is a re-request);
      2. the build stopwatch, stopped under the producer's account (the role of the branch), as
         the completer stops it; without that account's token nothing can stop it, said and
         passed;
      3. the assignment to the poller's human, told to the architect's feed (`pr.reassigned`,
         written by `Fleet.Pilot.ArchFeed`).
      The assignment comes last: the PR stays out of the listing, and this repair sees it again
      at the next pass, until its jury is whole — so no juror is dispatched, and no partial
      jury's verdicts reach a promotion, before every juror of the card is requested. The next
      pass lists the PR and processes it: its judges, its lock's reconciliation;
    * assigned to another human: escalated to the architect with the cause
      (`ArchEscalation.escalate_foreign_assignee/4`), nothing reassigned — that PR is another
      poller's work;
    * already the human's (an assignment landed between the two reads): nothing to do.

  A resumption that fails stops at its failed step and is tried again at the next pass. A failure
  that lasts — 3 failed passes in a row at least, the first one 10 min ago at least
  (`seams.durable_ms`) — is escalated to the architect (`ArchEscalation.escalate_review_handoff/4`),
  naming the ticket, the PR and the step with the forge's answer: once per failing step, the
  memory living in the poller's process; its `lcars-awaits-arch` then keeps the ticket out of
  this repair.

  `repair/3` returns the tickets whose open fleet PR was found: for this pass the caller counts
  them with the listed PRs, so the ticket is held off producer dispatch (`Lease`, `:pr_open`) and
  its lock is read as the PR's, exactly as the next pass will see it.

  A failed read changes nothing and is tried again at the next pass. A ticket with no open fleet
  PR at all is looked for again only after 10 min, so that a PR closed by hand
  under a ticket left in review does not cost an unscoped listing at every pass; the memory lives in
  the poller's process. The assignment goes through `set_assignee`, which replaces the assignee
  list: it is only called on a PR read without one, so a human assigned in the instant between
  the read and the write is the one case it does not see.
  """

  require Logger

  alias Fleet.Forge.Payload
  alias Fleet.Forge.Protocol
  alias Fleet.Pilot.StepDispatcher.ArchEscalation

  @stage_review Fleet.Labels.stage_prefix() <> Fleet.Labels.stage_review()
  @awaits_arch Fleet.Labels.awaits_arch()

  # The moduledoc spells these values out: change both together.
  @absent_recheck_ms 600_000
  @durable_failures 3

  defmodule Seams do
    @moduledoc """
    Dependencies resolved by the poller: its forge client, the repository of this iteration, the
    transport options (without the listing's assignee filter), its human, and the jury a fleet PR
    is judged by, from its head branch (`Fleet.Pilot.StepDispatcher.review_jury/2`).
    `durable_ms` is how long a resumption must have been failing before it goes to the architect.
    """
    @enforce_keys [:forge, :repo, :forge_opts, :human, :jury_of]
    # The parent's moduledoc spells this default out: change both together.
    defstruct [:forge, :repo, :forge_opts, :human, :jury_of, durable_ms: 600_000]

    @type t :: %__MODULE__{
            forge: module(),
            repo: String.t(),
            forge_opts: keyword(),
            human: String.t(),
            jury_of: (String.t() -> [String.t()]),
            durable_ms: non_neg_integer()
          }
  end

  @doc """
  Settles the fleet PRs of the listed `stage/review` tickets absent from `listed_pr_issue_ids`
  (moduledoc). Returns the numbers of the tickets whose open fleet PR was found.
  """
  @spec repair([map()], MapSet.t(), Seams.t()) :: MapSet.t()
  def repair(issues, listed_pr_issue_ids, %Seams{} = seams) do
    now = System.monotonic_time(:millisecond)

    case candidates(issues, listed_pr_issue_ids, seams.repo, now) do
      [] -> MapSet.new()
      numbers -> seams |> open_fleet_prs() |> settle(numbers, seams, now)
    end
  end

  defp candidates(issues, listed_pr_issue_ids, repo, now) do
    for issue <- issues,
        n = issue["number"],
        is_integer(n),
        labels = Payload.label_names(issue),
        @stage_review in labels,
        @awaits_arch not in labels,
        not MapSet.member?(listed_pr_issue_ids, n),
        not recently_absent?(repo, n, now),
        do: n
  end

  defp open_fleet_prs(%Seams{} = seams) do
    unscoped = Keyword.delete(seams.forge_opts, :assigned_by)

    case seams.forge.list_open_pulls(seams.repo, unscoped) do
      {:ok, pulls} when is_list(pulls) ->
        {:ok,
         pulls
         |> Protocol.fleet_prs_by_issue()
         |> Enum.group_by(fn {n, _pr} -> n end, fn {_n, pr} -> pr end)}

      other ->
        Logger.warning(
          "Poller: #{seams.repo} — the open PRs could not be read without the assignee filter " <>
            "(#{inspect(other)}): the review tickets whose PR this poller does not list stay " <>
            "unrepaired this pass, read again at the next"
        )

        :error
    end
  end

  defp settle(:error, _numbers, _seams, _now), do: MapSet.new()

  defp settle({:ok, by_issue}, numbers, %Seams{} = seams, now) do
    Enum.reduce(numbers, MapSet.new(), fn n, found ->
      case Map.get(by_issue, n, []) do
        [] ->
          Process.put(absent_key(seams.repo, n), now)
          found

        prs ->
          Process.delete(absent_key(seams.repo, n))
          Enum.each(prs, &settle_pr(&1, n, seams))
          MapSet.put(found, n)
      end
    end)
  end

  defp settle_pr(pr, n, %Seams{} = seams) do
    logins = assignees(pr)

    cond do
      Enum.any?(logins, &same_login?(&1, seams.human)) -> :ok
      logins == [] -> resume(pr, n, seams)
      true -> escalate(pr, n, logins, seams)
    end
  end

  # The handoff's forge steps, in the order the moduledoc gives; the assignment, last, makes the PR
  # visible to the listing.
  defp resume(pr, n, %Seams{} = seams) do
    with :ok <- complete_jury(pr, n, seams),
         :ok <- stop_build_stopwatch(pr, seams),
         :ok <- assign(pr, n, seams) do
      Process.delete(failing_key(seams.repo, pr["number"]))
      :ok
    else
      {:error, {kind, reason}} -> failed(pr, n, kind, reason, seams)
    end
  end

  defp complete_jury(pr, n, %Seams{} = seams) do
    case seams.jury_of.(Payload.head_ref(pr) || "") do
      [] ->
        :ok

      jury ->
        with {:ok, seen} <- observed_jury(pr, seams) do
          jury
          |> Enum.uniq()
          |> Enum.reject(&MapSet.member?(seen, String.downcase(&1)))
          |> request_missing(pr, n, seams)
        end
    end
  end

  # What the dispatch reads of a PR's jury: the accounts requested on it and the review records
  # (requests included), as roles of the project's catalogue.
  defp observed_jury(pr, %Seams{} = seams) do
    requested =
      pr
      |> Map.get("requested_reviewers")
      |> List.wrap()
      |> Enum.map(&role_of(&1, seams.repo))

    opts = Keyword.put(seams.forge_opts, :head_sha, :unscoped)

    case seams.forge.pr_review_state(seams.repo, pr["number"], opts) do
      {:ok, %{reviewers: reviewers}} when is_list(reviewers) ->
        {:ok, MapSet.new(requested ++ reviewers, &String.downcase(to_string(&1)))}

      other ->
        {:error, {:review_state, other}}
    end
  end

  defp role_of(%{"login" => login}, repo) when is_binary(login),
    do: Fleet.Credentials.RoleIdentity.role_in(String.downcase(login), repo)

  defp role_of(_reviewer, _repo), do: ""

  defp request_missing([], _pr, _n, _seams), do: :ok

  defp request_missing(missing, pr, n, %Seams{forge: forge, repo: repo} = seams) do
    number = pr["number"]

    case forge.request_review(repo, number, missing, seams.forge_opts) do
      :ok ->
        Logger.warning(
          "Poller: #{repo} PR ##{number} (ticket ##{n}, in review) lacked juror(s) " <>
            "#{Enum.join(missing, ", ")} of its card — requested now, dispatched once the PR " <>
            "is listed"
        )

        :ok

      other ->
        {:error, {:request_review, other}}
    end
  end

  # As the completer stops it: under the account of the role that started it, the producer named
  # by the branch. A stopwatch already stopped answers ok (`Fleet.Forge.Client.stop_stopwatch/3`).
  defp stop_build_stopwatch(pr, %Seams{forge: forge, repo: repo} = seams) do
    with {:ok, {issue_n, role}} <- Protocol.parse_feature_branch(Payload.head_ref(pr)),
         {:ok, as_role} <- Fleet.Forge.Client.as_role(seams.forge_opts, repo, role) do
      case forge.stop_stopwatch(repo, issue_n, as_role) do
        :ok -> :ok
        other -> {:error, {:stop_stopwatch, other}}
      end
    else
      :error ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Poller: #{repo} PR ##{pr["number"]} — the build stopwatch is NOT stopped: no token " <>
            "for its producer's account (#{inspect(reason)}), as the completer would have it"
        )

        :ok
    end
  end

  defp assign(pr, n, %Seams{forge: forge, repo: repo, human: human} = seams) do
    number = pr["number"]

    case forge.set_assignee(repo, number, human, seams.forge_opts) do
      {:ok, _} ->
        Logger.warning(
          "Poller: #{repo} PR ##{number} (ticket ##{n}, in review) had NO assignee — outside this " <>
            "poller's listing, so no judge and no lock reconciliation reached it → assigned to " <>
            "#{human}, processed at the next pass"
        )

        _ =
          Fleet.EventRouter.Bus.safe_emit(
            :pilot,
            :"pr.reassigned",
            [payload: %{"repo" => repo, "number" => n, "pr" => number, "human" => human}],
            context: "Poller: pr.reassigned (#{repo}##{n}) NOT emitted — the feed misses it"
          )

        :ok

      other ->
        {:error, {:assign, other}}
    end
  end

  # A step failed: told, tried again at the next pass; a failure that lasts goes to the architect,
  # once per failing step (moduledoc).
  defp failed(pr, n, kind, reason, %Seams{} = seams) do
    key = failing_key(seams.repo, pr["number"])
    now = System.monotonic_time(:millisecond)

    streak =
      case Process.get(key) do
        %{failures: failures} = prior ->
          %{prior | failures: failures + 1}

        _ ->
          %{since: now, failures: 1, escalated: MapSet.new()}
      end

    Logger.warning(
      "Poller: #{seams.repo} PR ##{pr["number"]} (ticket ##{n}, in review) has NO assignee and " <>
        "its review handoff is NOT resumed: #{kind} FAILED (#{inspect(reason)}), " <>
        "#{streak.failures} pass(es) in a row — tried again at the next pass"
    )

    streak =
      if durable?(streak, now, seams) and not MapSet.member?(streak.escalated, kind),
        do: escalate_handoff(pr, n, {kind, reason}, streak, seams),
        else: streak

    Process.put(key, streak)
    :error
  end

  defp durable?(%{since: since, failures: failures}, now, %Seams{durable_ms: durable_ms}),
    do: failures >= @durable_failures and now - since >= durable_ms

  defp escalate_handoff(pr, n, {kind, reason}, streak, %Seams{} = seams) do
    arch = %ArchEscalation.Seams{
      forge: seams.forge,
      repo: seams.repo,
      forge_opts: seams.forge_opts
    }

    cause = %{kind: kind, reason: reason, failures: streak.failures, human: seams.human}
    head = Payload.head_ref(pr) || ""

    case ArchEscalation.escalate_review_handoff(arch, pr["number"], head, cause) do
      {:ok, _} ->
        Logger.error(
          "Poller: #{seams.repo} PR ##{pr["number"]} (ticket ##{n}) — its review handoff fails " <>
            "for good (#{kind}, #{streak.failures} passes) → the ticket goes to its architect"
        )

        %{streak | escalated: MapSet.put(streak.escalated, kind)}

      {:skipped, _} ->
        %{streak | escalated: MapSet.put(streak.escalated, kind)}

      {:error, why} ->
        Logger.error(
          "Poller: #{seams.repo} ticket ##{n} — escalation of its unresumable review handoff " <>
            "INCOMPLETE (#{inspect(why)}) — tried again at the next pass"
        )

        streak
    end
  end

  defp failing_key(repo, pr_number), do: {__MODULE__, :failing, repo, pr_number}

  defp escalate(pr, n, logins, %Seams{} = seams) do
    arch = %ArchEscalation.Seams{
      forge: seams.forge,
      repo: seams.repo,
      forge_opts: seams.forge_opts
    }

    head = Payload.head_ref(pr) || ""
    cause = %{assignees: logins, human: seams.human}

    Logger.warning(
      "Poller: #{seams.repo} PR ##{pr["number"]} (ticket ##{n}, in review) is assigned to " <>
        "#{Enum.join(logins, ", ")}, not to #{seams.human} — another poller's work, not " <>
        "reassigned → the ticket goes to its architect"
    )

    case ArchEscalation.escalate_foreign_assignee(arch, pr["number"], head, cause) do
      {:ok, _} ->
        :ok

      {:skipped, _} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Poller: #{seams.repo} ticket ##{n} — escalation of its foreign-assigned PR " <>
            "INCOMPLETE (#{inspect(reason)}) — tried again at the next pass"
        )

        :error
    end
  end

  # The plural first, the singular when the forge gave only that (as the delegation reads them).
  defp assignees(pr) do
    case Payload.assignee_logins(pr) do
      [] ->
        case Payload.assignee_login(pr) do
          login when is_binary(login) and login != "" -> [login]
          _ -> []
        end

      logins ->
        logins
    end
  end

  # Forge logins are case-insensitive.
  defp same_login?(a, b) when is_binary(a) and is_binary(b),
    do: String.downcase(a) == String.downcase(b)

  defp same_login?(_a, _b), do: false

  defp recently_absent?(repo, n, now) do
    case Process.get(absent_key(repo, n)) do
      at when is_integer(at) -> now - at < @absent_recheck_ms
      _ -> false
    end
  end

  defp absent_key(repo, n), do: {__MODULE__, :absent, repo, n}
end
