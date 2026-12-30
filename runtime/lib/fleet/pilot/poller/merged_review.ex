defmodule Fleet.Pilot.Poller.MergedReview do
  @moduledoc """
  Converges the ticket whose fleet PR is merged but which was left open in `stage/review`: the
  projection after the merge (`MergeAndPromote`) was cut — a forge timeout, a shutdown — and
  nothing replays it, while the ticket is dispatched again at every pass for a step its card does
  not have (zurp-o-matic #32, 2026-11-30). The merge is authoritative: nothing is merged again,
  the ticket's state alone is projected.

  A candidate is a listed ticket, open, in `stage/review`, WITHOUT `lcars-in-flight` (a lock is a
  rail still at work, the merge's own convergence among them), with no open fleet PR in this
  pass's sight (`pr_issue_ids`: the listed PRs and those `ReviewVisibility` found). A ticket
  awaiting its architect is a candidate too: a merge the rail took for a refusal (#456) leaves it
  there, and the merge has decided since.

  Only when candidates exist are the repository's closed PRs read, once, most recently updated
  first and down to the creation of the oldest candidate (`closed_pulls_since/3`): a PR updated
  before its ticket was created is not one of its PRs. Each closed PR is tied to its ticket by
  `Protocol.delivered_ticket/1` — its head branch, read from `head.ref` while the branch exists,
  from `head.label` once the merge deleted it (the forge then answers `head.ref` =
  `refs/pull/<n>/head`), else from the lead of the body the rail wrote. A ticket is converged
  when its LATEST closed fleet PR is merged, and only after an
  unscoped read of the open PRs shows it none: a PR closed without merge after it, or one still
  open, leaves it alone.

  The convergence is `MergeAndPromote.converge_out_of_band_merge/6`: `stage/merged`, close,
  synchronization of the PR's base, reaping of its producer — without the seal comment, whose
  attribution the rail cannot prove here. A converged ticket is returned: it is closed, the rest
  of the pass drops it from its snapshot.

  A ticket found without a merged PR is looked for again after 10 min, unless it shows an open
  PR in between (the memory is forgotten then: what this PR becomes is read again at once). The
  memory lives in the poller's process; a restart reads every candidate at its first pass. A read
  that fails, or a convergence whose close fails, remembers nothing: the next pass tries again.
  """

  require Logger

  alias Fleet.Forge.Payload
  alias Fleet.Forge.Protocol
  alias Fleet.Pilot.MergeAndPromote

  @stage_review Fleet.Labels.stage_prefix() <> Fleet.Labels.stage_review()
  @in_flight Fleet.Labels.in_flight()

  # The moduledoc spells this value out: change both together.
  @recheck_ms 600_000

  defmodule Seams do
    @moduledoc """
    Dependencies resolved by the poller: its forge client, the repository of this iteration and
    the transport options — the system account's, the listing's assignee filter dropped.
    """
    @enforce_keys [:forge, :repo, :forge_opts]
    defstruct [:forge, :repo, :forge_opts]

    @type t :: %__MODULE__{forge: module(), repo: String.t(), forge_opts: keyword()}
  end

  @doc """
  Converges the candidates of `issues` whose fleet PR is merged (moduledoc). `pr_issue_ids` are
  the tickets with an open fleet PR in this pass's sight. Returns the numbers converged.
  """
  @spec converge([map()], MapSet.t(), Seams.t()) :: MapSet.t()
  def converge(issues, pr_issue_ids, %Seams{} = seams) do
    now = System.monotonic_time(:millisecond)
    Enum.each(pr_issue_ids, &Process.delete(memory_key(seams.repo, &1)))

    case candidates(issues, pr_issue_ids, seams.repo, now) do
      [] ->
        MapSet.new()

      tickets ->
        if Fleet.Opts.exported?(seams.forge, :closed_pulls_since, 3),
          do: look_for_merges(tickets, seams, now),
          else: MapSet.new()
    end
  end

  defp candidates(issues, pr_issue_ids, repo, now) do
    for issue <- issues,
        n = Payload.number(issue),
        is_integer(n),
        labels = Payload.label_names(issue),
        @stage_review in labels,
        @in_flight not in labels,
        not MapSet.member?(pr_issue_ids, n),
        not recently_checked?(repo, n, now),
        do: issue
  end

  defp look_for_merges(tickets, %Seams{} = seams, now) do
    opts = unscoped(seams)

    case seams.forge.closed_pulls_since(seams.repo, since(tickets), opts) do
      {:ok, pulls} when is_list(pulls) ->
        latest = latest_by_ticket(pulls)

        {merged, unmerged} =
          tickets
          |> Enum.map(&Payload.number/1)
          |> Enum.split_with(&merged?(Map.get(latest, &1)))

        Enum.each(unmerged, &remember(seams.repo, &1, now))

        case merged do
          [] -> MapSet.new()
          numbers -> converge_merged(Map.take(latest, numbers), seams, now)
        end

      other ->
        Logger.warning(
          "Poller: #{seams.repo} — the closed PRs could not be read (#{inspect(other)}): the " <>
            "review tickets with no open PR stay unchecked for a merge this pass, read again at " <>
            "the next"
        )

        MapSet.new()
    end
  end

  # The oldest creation among the candidates; one that does not parse reads every page.
  defp since(tickets) do
    tickets
    |> Enum.map(&parse_time(Payload.created_at(&1)))
    |> Enum.reduce_while(nil, fn
      nil, _acc -> {:halt, :unbounded}
      dt, nil -> {:cont, dt}
      dt, acc -> {:cont, if(DateTime.compare(dt, acc) == :lt, do: dt, else: acc)}
    end)
    |> case do
      :unbounded -> nil
      dt -> dt
    end
  end

  defp parse_time(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp parse_time(_), do: nil

  # The closed fleet PR of highest number per ticket, with its producer role.
  defp latest_by_ticket(pulls) do
    Enum.reduce(pulls, %{}, fn pr, acc ->
      with {:ok, {n, role}} <- Protocol.delivered_ticket(pr),
           number when is_integer(number) <- Payload.number(pr) do
        Map.update(acc, n, {pr, role}, &later({pr, role}, number, &1))
      else
        _ -> acc
      end
    end)
  end

  defp later(candidate, number, {kept, _role} = current),
    do: if(number > Payload.number(kept), do: candidate, else: current)

  defp merged?({pr, _role}), do: Payload.merged?(pr)
  defp merged?(nil), do: false

  # Rare by construction (an interrupted projection): the unscoped read of the open PRs is only
  # paid when a merge was found, to make sure no other PR of the ticket is still in review.
  defp converge_merged(by_ticket, %Seams{} = seams, now) do
    case seams.forge.list_open_pulls(seams.repo, unscoped(seams)) do
      {:ok, pulls} when is_list(pulls) ->
        open = pulls |> Protocol.fleet_prs_by_issue() |> MapSet.new(fn {n, _pr} -> n end)
        Enum.reduce(by_ticket, MapSet.new(), &settle_merged(&1, open, seams, now, &2))

      other ->
        Logger.warning(
          "Poller: #{seams.repo} — review tickets #{inspect(Map.keys(by_ticket))} have a merged " <>
            "PR, but the open PRs could not be read (#{inspect(other)}) to rule out one still in " <>
            "review — converged at a later pass"
        )

        MapSet.new()
    end
  end

  # Another fleet PR of the ticket still open: the ticket is in that one's review.
  defp settle_merged({n, {pr, role}}, open, %Seams{} = seams, now, converged) do
    if MapSet.member?(open, n) do
      remember(seams.repo, n, now)
      converged
    else
      converge_ticket(n, pr, role, seams, converged)
    end
  end

  defp converge_ticket(n, pr, role, %Seams{} = seams, converged) do
    pr_number = Payload.number(pr)

    case Payload.base_ref(pr) do
      base when is_binary(base) and base != "" ->
        Logger.warning(
          "Poller: #{seams.repo}##{n} is open in stage/review but its PR ##{pr_number} is MERGED " <>
            "— the projection after the merge was cut; converging it (stage/merged, close), " <>
            "without the seal comment"
        )

        case MergeAndPromote.converge_out_of_band_merge(
               seams.forge,
               seams.repo,
               pr_number,
               n,
               seams.forge_opts,
               base_branch: base,
               producer: role
             ) do
          :ok ->
            MapSet.put(converged, n)

          {:error, reason} ->
            Logger.error(
              "Poller: #{seams.repo}##{n} merged PR ##{pr_number} — the ticket's convergence is " <>
                "INCOMPLETE (#{inspect(reason)}) — tried again at the next pass"
            )

            converged
        end

      _ ->
        Logger.error(
          "Poller: #{seams.repo}##{n} merged PR ##{pr_number} carries no base branch — the " <>
            "ticket is NOT converged (the base is what is synchronized after a merge), looked " <>
            "at again in 10 min"
        )

        remember(seams.repo, n, System.monotonic_time(:millisecond))
        converged
    end
  end

  defp unscoped(%Seams{forge_opts: forge_opts}), do: Keyword.delete(forge_opts, :assigned_by)

  defp remember(repo, n, now), do: Process.put(memory_key(repo, n), now)

  defp recently_checked?(repo, n, now) do
    case Process.get(memory_key(repo, n)) do
      at when is_integer(at) -> now - at < @recheck_ms
      _ -> false
    end
  end

  defp memory_key(repo, n), do: {__MODULE__, :checked, repo, n}
end
