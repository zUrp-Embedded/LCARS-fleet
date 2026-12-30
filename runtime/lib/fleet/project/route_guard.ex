defmodule Fleet.Project.RouteGuard do
  @moduledoc """
  The one check every reader of an issue's route (`wfmap/<card>` + `stage/<step>`) passes before
  following it: the dispatch of a step, the seat count of the poller, and in review the jury, the
  rework budget, the verdict policy and the dispatch of a role. A route is followed only when

    * its card is in the project's catalogue and, when the card loads, its step is one of the
      card's steps or a PR lifecycle stage (`review`, `merged`, `retired`);
    * both halves equal what the fleet's own account last added on the issue
      (`forge.system_route/3`, read from the issue timeline).

  `check/5` says it, and nothing else; `review_route/4` and `repair/7` are what a reader does with
  the answer. Verdicts:

    * `{:ok, route}` — follow it (`{:ok, nil}`: the issue carries no route);
    * `{:reject, why}` — the card is absent, the step unknown, or the `wfmap/` label is not the
      system's: the ticket falls back to its default card (`default_card/3`);
    * `{:restore, step, why}` — the card is the system's, the `stage/` label is not: back to `step`,
      the last stage the system added (nil: none, the card's entry step);
    * `{:unverified, why}` — who added the labels could not be read: never followed as is.

  A card the catalogue lists but that does not load is not a verdict on the route: its step is not
  checked and the reader keeps its own conduct for an unloadable card (a commit that breaks a card
  must not send every ticket on it back to the start).

  A verified route is remembered, per forge, repository and issue, in the calling process: the
  poller's ticks run in its own long-lived process, so a route already verified costs no forge read
  until its labels change. Only the last verified route of an issue is kept; any other route is
  read again. Another caller (an MCP status read) starts empty and pays one timeline read.
  """

  require Logger

  alias Fleet.Forge.Protocol
  alias Fleet.Labels
  alias Fleet.Project.Declaration
  alias Fleet.Project.Roles
  alias Fleet.Workflow.Loader

  @type route :: {String.t(), String.t()}
  @type reason ::
          {:card_unknown, String.t()}
          | {:step_unknown, String.t(), String.t()}
          | {:wfmap_by_hand, String.t()}
          | {:stage_by_hand, String.t()}
  @type verdict ::
          {:ok, route() | nil}
          | {:reject, reason()}
          | {:restore, String.t() | nil, reason()}
          | {:unverified, term()}
  @type repair :: {:reroute, route()} | {:restage, String.t()}

  # PR lifecycle stages are written by the system on every card, and are no card's steps.
  @lifecycle [
    Labels.stage_review(),
    Labels.stage_merged(),
    Labels.stage_retired(),
    Labels.stage_explored()
  ]

  @memory {__MODULE__, :verified}
  @memory_bound 4096

  @doc """
  Judges `route` for issue `number`. Options: `:forge_opts`; `:workflow_map_loader` (function or
  module, `Loader.load!/2` by default); `:workflow_map`, the route's card when the caller already
  loaded it; `:card_names`, a `repo -> [name]` seam over the catalogue listing.
  """
  @spec check(module(), String.t(), integer(), route() | nil, keyword()) :: verdict()
  def check(forge, repo, number, route, opts \\ [])

  def check(_forge, _repo, _number, nil, _opts), do: {:ok, nil}

  def check(forge, repo, number, {card, step} = route, opts)
      when is_binary(card) and is_binary(step) do
    case shape(repo, route, opts) do
      {:reject, _why} = reject -> reject
      {:ok, map} -> provenance(forge, repo, number, route, map, opts)
    end
  end

  @doc """
  The route a review reader follows, read from the forge (`get_route/3`) and judged by `check/5`:

    * `{:ok, route}` — the verified route; for a rejected one, the default card at the review
      stage; for a hand-posted stage, the card at the last system stage (the review stage when the
      system never added one);
    * `{:ok, nil}` — no route, or a rejected one whose default card the catalogue does not have;
    * `{:unverified, why, default}` — the authorship could not be read: `default` is the default
      card at the review stage, what the jury, the budget and the policy read; a role dispatch
      waits instead;
    * `{:error, reason}` — the labels themselves could not be read (`get_route/3`);
    * `{:braked, route}` — with `repair: true` only: the rewrite was braked (`repair/7`), the
      ticket waits for its architect. `route` is what `{:ok, route}` would have said, for the
      readers of the card; a role dispatch waits instead.

  With `repair: true`, a rejected or restored route is rewritten on the issue (`repair/7`), said
  once in a comment. The default card depends on the ticket's destination, read from the issue.
  """
  @spec review_route(module(), String.t(), integer(), keyword()) ::
          {:ok, route() | nil}
          | {:unverified, term(), route() | nil}
          | {:braked, route()}
          | {:error, term()}
  def review_route(forge, repo, number, opts \\ []) do
    case forge.get_route(repo, number, Keyword.get(opts, :forge_opts, [])) do
      {:ok, {card, step} = route} when is_binary(card) and is_binary(step) ->
        in_review(forge, repo, number, route, opts)

      :none ->
        {:ok, nil}

      {:error, _reason} = err ->
        err
    end
  end

  defp in_review(forge, repo, number, {card, _step} = route, opts) do
    case check(forge, repo, number, route, opts) do
      {:ok, route} ->
        {:ok, route}

      {:restore, last, why} ->
        to = last || Labels.stage_review()

        forge
        |> maybe_repair(repo, number, route, {:restage, to}, why, opts)
        |> read_as({card, to})

      {:reject, why} ->
        case default_review_route(forge, repo, number, opts) do
          nil ->
            Logger.warning(
              "RouteGuard: #{repo}##{number} route #{inspect(route)} not followed " <>
                "(#{inspect(why)}) and no default card — the project card stands in"
            )

            {:ok, nil}

          default ->
            forge
            |> maybe_repair(repo, number, route, {:reroute, default}, why, opts)
            |> read_as(default)
        end

      {:unverified, why} ->
        Logger.warning(
          "RouteGuard: #{repo}##{number} route #{inspect(route)} unverified (#{inspect(why)}) " <>
            "— the review reads the default card"
        )

        {:unverified, why, default_review_route(forge, repo, number, opts)}
    end
  end

  # A braked rewrite is said to the reader; a failed one reads as rewritten (`maybe_repair/7`).
  defp read_as(:braked, route), do: {:braked, route}
  defp read_as(_repaired, route), do: {:ok, route}

  defp default_review_route(forge, repo, number, opts) do
    labels = destination_labels(forge, repo, number, Keyword.get(opts, :forge_opts, []))

    case default_card(repo, labels, opts) do
      name when is_binary(name) -> {name, Labels.stage_review()}
      _ -> nil
    end
  end

  # The ticket's labels, for its destination; an unreadable issue reads as no destination.
  defp destination_labels(forge, repo, number, forge_opts) do
    with true <- Fleet.Opts.exported?(forge, :get_issue, 3),
         {:ok, %{"labels" => labels}} when is_list(labels) <-
           forge.get_issue(repo, number, forge_opts) do
      Enum.map(labels, &label_name/1)
    else
      _ -> []
    end
  end

  defp label_name(%{"name" => name}), do: name
  defp label_name(name), do: name

  defp maybe_repair(forge, repo, number, route, to, why, opts) do
    if Keyword.get(opts, :repair, false) do
      case repair(forge, repo, number, route, to, why, Keyword.get(opts, :forge_opts, [])) do
        :ok ->
          :ok

        :braked ->
          :braked

        {:error, reason} = err ->
          Logger.warning(
            "RouteGuard: #{repo}##{number} route #{inspect(route)} NOT rewritten " <>
              "(#{inspect(reason)}) — read as #{inspect(to)}, rewritten on a later read"
          )

          err
      end
    else
      :ok
    end
  end

  @doc """
  The ticket's default card: the catalogue's workshop card for a `destination/workshop` ticket
  (nil when the catalogue has none), the project's declared card otherwise. The one notion of a
  default card that onboarding and every fallback of the guard share. Options: `:code_root`,
  `:workshop_workflow_map`, as their owners read them.
  """
  @spec default_card(String.t(), [String.t()], keyword()) :: String.t() | nil
  def default_card(repo, label_names, opts \\ []) when is_binary(repo) do
    if Labels.destination_workshop() in label_names do
      Roles.workshop_workflow_map(
        Keyword.take(opts, [:workshop_workflow_map]) ++ [catalogue_root: repo]
      )
    else
      Declaration.pipeline_default(repo, Keyword.take(opts, [:code_root]))
    end
  end

  @doc """
  Rewrites a route the guard did not follow, with the system's account (`forge_opts`), then says
  it once on the ticket. `{:reroute, {card, step}}` removes the issue's `wfmap/` and `stage/`
  labels and posts the new route; `{:restage, step}` removes the `stage/` label and posts `step`.
  Removing first is what converges: a label the system re-adds is its own from then on, even
  when a human had posted the same name. A write that fails returns its error and posts nothing
  more; a comment that fails is logged, the route stands rewritten.

  A legitimate repair is made once, so a repair that comes back identical is a guard that
  misjudges, or something that rewrites behind it: it is braked (`:braked`). Each repair comment
  carries its key, the route read and the route written (`Protocol.route_repair_marker/2`); the
  ticket's thread, read before any write, is the durable memory of it, across restarts. When the
  guard's last mark on the thread is this same repair, the ticket has not advanced since: nothing
  is rewritten, `lcars-awaits-arch` is posted and an escalation comment says the route read, the
  repair refused and why (`Protocol.route_brake_marker/1`), once — the poller offers the ticket to
  the architect as an escalation. Any other repair since, or the brake itself, counts as an
  advance: the architect's lifting of the wait lets one repair through again, then brakes again.
  While the brake's wait stands, nothing is rewritten nor said again. A thread that cannot be read
  returns its error and writes nothing.
  """
  @spec repair(module(), String.t(), integer(), route(), repair(), reason(), keyword()) ::
          :ok | :braked | {:error, term()}
  def repair(forge, repo, number, route, to, why, forge_opts) do
    key = repair_key(route, to)

    case last_mark(forge, repo, number, forge_opts) do
      {:ok, {:repair, ^key}} ->
        brake(forge, {repo, number}, route, to, why, forge_opts)

      {:ok, :brake} ->
        if awaits_arch?(forge, repo, number, forge_opts),
          do: :braked,
          else: rewrite(forge, {repo, number}, route, to, {why, key}, forge_opts)

      {:ok, _other} ->
        rewrite(forge, {repo, number}, route, to, {why, key}, forge_opts)

      {:error, _} = err ->
        err
    end
  end

  defp rewrite(forge, {repo, number}, {card, step}, {:reroute, {to_card, to_step}}, said, fo) do
    with :ok <- unlabel(forge, repo, number, Labels.wfmap_prefix() <> card, fo),
         :ok <- unlabel(forge, repo, number, Labels.stage_prefix() <> step, fo),
         {:ok, _} <- forge.post_route(repo, number, to_card, to_step, fo) do
      say(
        forge,
        {repo, number},
        said,
        "Le ticket suit sa carte par défaut, `#{to_card}`, depuis l'étape `#{to_step}`.",
        fo
      )
    end
  end

  defp rewrite(forge, {repo, number}, {_card, step}, {:restage, to_step}, said, fo) do
    with :ok <- unlabel(forge, repo, number, Labels.stage_prefix() <> step, fo),
         {:ok, _} <- forge.set_stage(repo, number, to_step, fo) do
      say(
        forge,
        {repo, number},
        said,
        "Le ticket reste à la dernière étape posée par la fleet, `#{to_step}`.",
        fo
      )
    end
  end

  # The route read and the route written: two repairs with the same key are the same repair.
  defp repair_key({card, step}, {:restage, to_step}), do: "restage:#{card}/#{step}>#{to_step}"

  defp repair_key({card, step}, {:reroute, {to_card, to_step}}),
    do: "reroute:#{card}/#{step}>#{to_card}/#{to_step}"

  # The guard's last mark on the ticket's thread, the durable trace of its repairs.
  defp last_mark(forge, repo, number, forge_opts) do
    if Fleet.Opts.exported?(forge, :list_comments, 3) do
      case forge.list_comments(repo, number, forge_opts) do
        {:ok, comments} when is_list(comments) ->
          {:ok, Protocol.last_route_mark(Enum.map(comments, &comment_body/1), number)}

        {:error, why} ->
          {:error, {:repair_history_unreadable, why}}

        other ->
          {:error, {:repair_history_unreadable, other}}
      end
    else
      {:error, {:repair_history_unreadable, {:list_comments_unsupported, forge}}}
    end
  end

  defp comment_body(%{"body" => body}), do: body
  defp comment_body(body), do: body

  defp awaits_arch?(forge, repo, number, forge_opts),
    do: Labels.awaits_arch() in destination_labels(forge, repo, number, forge_opts)

  # The label first, as the `result_timeout` brake does: it is what takes the ticket out of the
  # dispatch and what the poller offers to the architect; the comment is what the architect reads.
  # The in-flight lock goes with it: left under the wait, reconciliation would reclaim it and
  # dispatch the ticket again despite the brake.
  defp brake(forge, {repo, number}, route, to, why, forge_opts) do
    case forge.add_label(repo, number, Labels.awaits_arch(), forge_opts) do
      {:ok, _} ->
        Logger.warning(
          "RouteGuard: FREIN — #{repo}##{number} route #{inspect(route)} would be repaired " <>
            "a second time as #{inspect(to)} (#{inspect(why)}) without the ticket advancing: " <>
            "not rewritten, `#{Labels.awaits_arch()}` posted, the architect decides"
        )

        post_brake_comment(forge, {repo, number}, route, to, why, forge_opts)
        clear_in_flight(forge, {repo, number}, forge_opts)
        :braked

      {:error, reason} ->
        Logger.error(
          "RouteGuard: FREIN NON POSE sur #{repo}##{number} (#{inspect(reason)}) — rien n'est " <>
            "réécrit, le frein est retenté au prochain passage"
        )

        {:error, {:brake_unposted, reason}}
    end
  end

  defp post_brake_comment(forge, {repo, number}, route, to, why, forge_opts) do
    case forge.post_comment(repo, number, brake_comment(number, route, to, why), forge_opts) do
      {:ok, _} ->
        :ok

      other ->
        Logger.error(
          "RouteGuard: FREIN posé mais commentaire NON posté sur #{repo}##{number} " <>
            "(#{inspect(other)}) — l'architecte verra le label sans sa cause"
        )
    end
  end

  defp clear_in_flight(forge, {repo, number}, forge_opts) do
    case forge.remove_label(repo, number, Labels.in_flight(), forge_opts) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "RouteGuard: FREIN posé mais `#{Labels.in_flight()}` NON retiré sur " <>
            "#{repo}##{number} (#{inspect(reason)}) — le verrou orphelin sera repris par la " <>
            "réconciliation"
        )
    end
  end

  @doc false
  # The architect's inbox shows this body as the ticket's escalation (`escalation_verdict/3`). It
  # never repeats the repair comment's opening: that sentence counts the guard's repairs.
  @spec brake_comment(integer(), route(), repair(), reason()) :: String.t()
  def brake_comment(number, {card, step}, to, why) do
    "**Système** — ⚠ Frein de la garde de route. Route lue sur ce ticket : " <>
      "`#{Labels.wfmap_prefix()}#{card}` + `#{Labels.stage_prefix()}#{step}`. " <>
      "Réparation refusée : #{repair_text(to)}, pour la seconde fois à l'identique, " <>
      "sans que le ticket ait avancé depuis la première. Motif lu par la garde : " <>
      "#{because(why)}. Une réparation légitime ne revient pas — le label réécrit par " <>
      "la fleet est le sien — : celle-ci revient, donc la garde se trompe sur l'auteur " <>
      "des labels (lecture de la timeline, réponse de la forge), ou quelque chose " <>
      "réécrit la route derrière elle. Rien n'est réécrit ni dispatché : " <>
      "`#{Labels.awaits_arch()}` est posé. Lever `#{Labels.awaits_arch()}` remet le " <>
      "ticket au dispatch : la garde réparera au plus une fois encore avant de freiner " <>
      "de nouveau. Retirer le ticket l'arrête.\n\n" <> Protocol.route_brake_marker(number)
  end

  defp repair_text({:restage, to_step}),
    do: "remettre le ticket à l'étape `#{to_step}`"

  defp repair_text({:reroute, {to_card, to_step}}),
    do: "remettre le ticket sur la carte `#{to_card}`, à l'étape `#{to_step}`"

  defp unlabel(forge, repo, number, label, forge_opts) do
    case forge.remove_label(repo, number, label, forge_opts) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  defp say(forge, {repo, number}, {why, key}, outcome, forge_opts) do
    body =
      "La route de ce ticket n'est pas suivie : #{because(why)}. Seule une route posée par la " <>
        "fleet, sur une carte et une étape du catalogue de ce projet, est suivie. #{outcome}" <>
        "\n\n" <> Protocol.route_repair_marker(number, key)

    case forge.post_comment(repo, number, body, forge_opts) do
      {:ok, _} ->
        :ok

      other ->
        Logger.warning(
          "RouteGuard: route rewrite on #{repo}##{number} NOT said on the ticket " <>
            "(#{inspect(other)}) — #{outcome}"
        )

        :ok
    end
  end

  defp because({:card_unknown, card}),
    do: "le label `#{Labels.wfmap_prefix()}#{card}` nomme une carte absente du catalogue"

  defp because({:step_unknown, card, step}),
    do: "le label `#{Labels.stage_prefix()}#{step}` nomme une étape absente de la carte `#{card}`"

  defp because({:wfmap_by_hand, card}),
    do: "le label `#{Labels.wfmap_prefix()}#{card}` n'a pas été posé par la fleet"

  defp because({:stage_by_hand, step}),
    do: "le label `#{Labels.stage_prefix()}#{step}` n'a pas été posé par la fleet"

  # ── the check ──

  # `{:ok, map}` (a loaded card, or `:unloadable`) or the rejection of an absent card/step.
  defp shape(repo, {card, step}, opts) do
    case load_card(card, repo, opts) do
      {:ok, map} ->
        if step_known?(map, step), do: {:ok, map}, else: {:reject, {:step_unknown, card, step}}

      :error ->
        if card_listed?(card, repo, opts),
          do: {:ok, :unloadable},
          else: {:reject, {:card_unknown, card}}
    end
  end

  defp provenance(forge, repo, number, {card, step} = route, map, opts) do
    key = {forge, repo, number}

    if remembered(key) == route do
      {:ok, route}
    else
      case read_system_route(forge, repo, number, Keyword.get(opts, :forge_opts, [])) do
        {:ok, {^card, ^step}} ->
          remember(key, route)
          {:ok, route}

        {:ok, {^card, last}} ->
          restore_or_reject(map, last, {:stage_by_hand, step})

        {:ok, _other} ->
          {:reject, {:wfmap_by_hand, card}}

        {:error, why} ->
          {:unverified, why}
      end
    end
  end

  # A stage the system added is restored only if the card still has it; none at all restores the
  # entry step of a card whose steps are known, and rejects otherwise.
  defp restore_or_reject(map, last, why) do
    cond do
      is_binary(last) and step_known?(map, last) -> {:restore, last, why}
      is_map(steps_of(map)) -> {:restore, nil, why}
      true -> {:reject, why}
    end
  end

  defp read_system_route(forge, repo, number, forge_opts) do
    if Fleet.Opts.exported?(forge, :system_route, 3) do
      case forge.system_route(repo, number, forge_opts) do
        {:ok, {card, step}} -> {:ok, {card, step}}
        :none -> {:ok, {nil, nil}}
        {:error, why} -> {:error, why}
        other -> {:error, {:system_route_unexpected, other}}
      end
    else
      {:error, {:system_route_unsupported, forge}}
    end
  end

  # A card whose steps are not readable (unloadable, or a map without any step) has no step to
  # refuse: its own reader decides what it does with it.
  defp step_known?(map, step) do
    case steps_of(map) do
      %{} = steps -> step in @lifecycle or Map.has_key?(steps, step)
      nil -> true
    end
  end

  defp steps_of(%{"steps" => %{} = steps}) when map_size(steps) > 0, do: steps
  defp steps_of(_map), do: nil

  defp load_card(card, repo, opts) do
    case Keyword.get(opts, :workflow_map) do
      %{} = map ->
        {:ok, map}

      _ ->
        safe_load(
          Keyword.get(opts, :workflow_map_loader, &Loader.load!/2),
          card,
          Loader.card_opts_for_repo(repo)
        )
    end
  end

  defp safe_load(loader, name, card_opts) do
    map =
      cond do
        is_function(loader, 2) -> loader.(name, card_opts)
        is_function(loader, 1) -> loader.(name)
        Fleet.Opts.exported?(loader, :load!, 2) -> loader.load!(name, card_opts)
        true -> loader.load!(name)
      end

    if is_map(map), do: {:ok, map}, else: :error
  rescue
    _ -> :error
  end

  # A catalogue that cannot be listed proves no card absent: the card is taken as present.
  defp card_listed?(card, repo, opts) do
    names =
      case Keyword.get(opts, :card_names) do
        fun when is_function(fun, 1) -> fun.(repo)
        _ -> Loader.canon_names(Loader.card_opts_for_repo(repo))
      end

    card in names
  rescue
    _ -> true
  end

  defp remembered(key), do: Map.get(Process.get(@memory, %{}), key)

  defp remember(key, route) do
    memory = Process.get(@memory, %{})
    memory = if map_size(memory) >= @memory_bound, do: %{}, else: memory
    Process.put(@memory, Map.put(memory, key, route))
    :ok
  end
end
