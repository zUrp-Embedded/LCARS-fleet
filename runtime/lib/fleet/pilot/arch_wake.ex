defmodule Fleet.Pilot.ArchWake do
  @moduledoc """
  Shared offer/ensure/wake sequence for immediate escalation and the Poller retry net.
  Group by repository and choose its smallest issue number; groups are processed
  sequentially, while each architect has its own queue identity. The offered issue's kind
  picks its mandate: an escalation asks for an arbitration with the human, a brief sent back by
  its judge asks for a rewrite.

  Assigned means busy with no effects. Pending means ensure/wake the existing mandate.
  Other queue-status responses take the fresh-offer path: enqueue before ensure and
  wake so the pod cannot pull before content exists. An enqueue error sends no wake;
  returned ensure errors are logged and still permit a wake attempt.

  offered/woken_pending require wake_pod to return :ok, not proof the pod consumed it.
  Failed wake returns wake_unreached so callers can avoid a success cooldown. This
  module does not remove the forge escalation label or own retry scheduling.

  Aggregate prefers offered, then woken_pending, else the first outcome (nil for an
  empty set). Mixed outcomes lose per-repo detail; the single result cannot identify
  which repository's wake failed.
  """

  require Logger

  alias Fleet.Project.Architect, as: ProjectArchitect
  alias Fleet.Project.Org

  @type outcome ::
          :offered | :woken_pending | :busy | :wake_unreached | {:error, {:enqueue, term()}}

  @typedoc """
  What the architect is asked: arbitrate an escalation, or rewrite a brief its judge sent back.
  """
  @type kind :: :escalation | :brief_redirect

  @typedoc "A waiting issue; without a kind it is an escalation."
  @type await :: {String.t(), pos_integer()} | {String.t(), pos_integer(), kind()}

  @typedoc """
  Who arbitrates: a project's architect (its repository), or the org's lead (`{:org, meta}`, the
  fleet operator — `Fleet.Project.Org.lead_pod_id/0`) for a mandate of the org `meta` charters.
  """
  @type owner :: String.t() | {:org, String.t()}

  @doc """
  Offers and wakes the architect for each repository represented in `awaits`.
  """
  @spec offer_then_wake(module(), module(), await() | MapSet.t(), String.t(), keyword()) ::
          outcome()
  def offer_then_wake(task_queue, spawner, awaits, via, opts \\ []) do
    ensure = Keyword.get(opts, :ensure, &ProjectArchitect.ensure/2)
    owner_of = Keyword.get(opts, :owner_of, &owner_of/2)

    awaits
    |> normalize()
    |> Enum.flat_map(fn {repo, n, _kind} = entry ->
      case owner_of.(repo, n) do
        {:ok, owner} -> [{owner, entry}]
        :skip -> []
      end
    end)
    |> canonical_owners()
    |> Enum.group_by(fn {owner, _entry} -> owner end, fn {_owner, entry} -> entry end)
    |> Enum.map(fn {owner, entries} ->
      offer_one(task_queue, spawner, owner, entries, via, ensure)
    end)
    |> aggregate()
  end

  # Every mandate of every org waits for ONE lead: one group, one queue. A project owner spelled
  # with another case than the poller reads it: one owner, spelled as the poller does.
  defp canonical_owners(pairs) do
    targets = Enum.map(pairs, fn {_owner, {target, _n, _kind}} -> target end)

    Enum.map(pairs, fn
      {{:org, _meta}, entry} -> {:org_lead, entry}
      {owner, entry} -> {Enum.find(targets, owner, &Org.same_project?(&1, owner)), entry}
    end)
  end

  defp normalize(%MapSet{} = awaits), do: Enum.flat_map(awaits, &normalize/1)
  defp normalize({repo, n}) when is_binary(repo), do: [{repo, n, :escalation}]
  defp normalize({repo, n, kind}) when is_binary(repo), do: [{repo, n, kind}]

  @doc """
  WHO ARBITRATES the waiting ticket `n` of `repo`: `{:ok, repo}` — its project's architect — unless
  the ticket is a MANDATE (`Fleet.OrgMandate`) of the org `repo` is a member of: then
  `{:ok, {:org, meta}}`, the org's LEAD (the fleet operator), never the member's architect, which
  would rewrite the org's norm — the site's own architect included, when the mandate is the
  site's. `:skip` when that cannot be told: the ticket, or the org of a mandate, unreadable —
  waking the member's architect on a mandate is the drift this exists to prevent; the label stays,
  the net retries.

  Off (`Fleet.OrgMandate.routing?/0` and the org lot), and for a repository no org claims: the
  repository, with no forge read. A mandate of an org the repository has since left is its own.
  """
  @spec owner(String.t(), pos_integer()) :: {:ok, owner()} | :skip
  def owner(repo, n) do
    if Fleet.OrgMandate.routing?() and Org.enabled?(),
      do: org_owner(repo, n, Org.org_of(repo)),
      else: {:ok, repo}
  end

  defp owner_of(repo, n), do: owner(repo, n)

  defp org_owner(repo, _n, :none), do: {:ok, repo}

  defp org_owner(repo, n, org) do
    reader = Application.get_env(:lcars_fleet, :pilot_arch_wake_issue_reader, &read_issue/2)

    case reader.(repo, n) do
      {:ok, issue} ->
        by_provenance(Fleet.OrgMandate.parse(Map.get(issue, "body")), org, repo, n)

      other ->
        Logger.warning(
          "ArchWake: #{repo}##{n} unreadable (#{inspect(other)}) — who arbitrates it (its " <>
            "architect, or its org's if it is a mandate) cannot be told: not offered this time, " <>
            "the net retries"
        )

        :skip
    end
  end

  defp by_provenance(:none, _org, repo, _n), do: {:ok, repo}

  defp by_provenance({:ok, %{meta: m}}, {:ok, %{meta: meta}}, repo, _n),
    do: if(Org.same_project?(m, meta), do: {:ok, {:org, meta}}, else: {:ok, repo})

  defp by_provenance({:ok, %{meta: m}}, {:error, reason}, repo, n) do
    Logger.warning(
      "ArchWake: #{repo}##{n} is a mandate of #{m}, but the org of #{repo} cannot be read " <>
        "(#{inspect(reason)}) — not offered this time, the net retries; the declaration is the " <>
        "human's to fix"
    )

    :skip
  end

  defp read_issue(repo, n), do: Fleet.Forge.Client.get_issue(repo, n, [])

  # The smallest number is offered; the others travel IN the mandate, so the architect knows what
  # waits behind the escalation it holds — a queue it cannot see is a queue it can block. The
  # architect's own tickets come before the mandates of its org; a mandate is named with its
  # repository.
  defp offer_one(task_queue, spawner, :org_lead, entries, via, _ensure) do
    case Org.lead_pod_id() do
      {:ok, pod_id} ->
        offer_to(task_queue, spawner, {:org_lead, pod_id}, entries, via, &lead_alive/2)

      {:error, reason} ->
        Logger.warning(
          "ArchWake: [#{via}] mandates waiting (#{inspect(Enum.map(entries, &elem(&1, 0)))}) but " <>
            "the org's lead does not resolve (#{inspect(reason)}) — not offered; label intact, " <>
            "net retries"
        )

        {:error, {:enqueue, reason}}
    end
  end

  defp offer_one(task_queue, spawner, owner, entries, via, ensure),
    do:
      offer_to(
        task_queue,
        spawner,
        {owner, ProjectArchitect.pod_id_for(owner)},
        entries,
        via,
        ensure
      )

  # The org's lead is a permanent pod: its warden respawns it, nothing here ensures it.
  defp lead_alive(_owner, _opts), do: {:ok, :permanent}

  defp offer_to(task_queue, spawner, {owner, pod_id}, entries, via, ensure) do
    order = fn {target, m, _kind} -> {target != owner, target, m} end
    {target, n, kind} = Enum.min_by(entries, order)

    behind =
      entries
      |> Enum.sort_by(order)
      |> Enum.map(fn {t, m, _kind} -> {t, m} end)
      |> Enum.uniq()
      |> Enum.reject(&(&1 == {target, n}))
      |> Enum.map(fn {t, m} -> if t == owner, do: "##{m}", else: "#{t}##{m}" end)

    case task_queue.pod_status(pod_id) do
      {:ok, :assigned} ->
        :busy

      {:ok, :pending} ->
        ensure_arch(ensure, owner, spawner, via)

        case wake(spawner, pod_id, via, "pending mandate never fetched → re-wake only") do
          :ok -> :woken_pending
          {:error, _} -> :wake_unreached
        end

      _free_or_terminal_or_never ->
        offer_fresh_mandate(
          task_queue,
          spawner,
          {owner, target},
          {n, kind, behind},
          pod_id,
          {via, ensure}
        )
    end
  end

  # Enqueue before any bootstrap/explicit wake to avoid a signal-without-content race.
  defp offer_fresh_mandate(
         task_queue,
         spawner,
         {owner, repo},
         {n, kind, behind},
         pod_id,
         {via, ensure}
       ) do
    case enqueue_mandate(task_queue, pod_id, {owner, repo}, {n, kind}, behind) do
      :ok ->
        ensure_arch(ensure, owner, spawner, via)

        case wake(spawner, pod_id, via, "mandate #{repo}##{n} enqueued (arch was free)") do
          :ok -> :offered
          {:error, _} -> :wake_unreached
        end

      {:error, reason} ->
        Logger.warning(
          "ArchWake: [#{via}] mandate enqueue KO (#{repo}##{n}): #{inspect(reason)} — " <>
            "NO wake sent (signal without content is the spurious-wake race); label intact, net retries"
        )

        {:error, {:enqueue, reason}}
    end
  end

  # Fetch host-side through WorktreeSync: the architect's read-only code face cannot
  # write FETCH_HEAD itself. Include success/absence/failure in the mandate so arbitration
  # does not mistake a judge's description for direct access to the deliverable.
  defp deliverable_section(repo, n) do
    case fetch_refs().(repo, n) do
      {:ok, []} ->
        "\n\nLe livrable n'a AUCUNE branche sur la forge pour ce ticket : il n'y a rien à lire, " <>
          "l'escalade porte sur autre chose que du code livré."

      {:ok, refs} ->
        dir = Path.join(Fleet.Layout.face_root("code"), Fleet.Layout.project_name(repo))

        "\n\nLE LIVRABLE EST LISIBLE, va le voir avant d'arbitrer : les branches du ticket sont " <>
          "dans ta face code (`#{dir}`) sous #{Enum.map_join(refs, ", ", &"`#{&1}`")}. " <>
          "`git -C #{dir} diff main...<ref>` te donne le diff complet, `log --oneline` l'historique. " <>
          "Les rapports des juges DÉCRIVENT le livrable ; ils ne sont pas le livrable."

      {:error, reason} ->
        Logger.warning(
          "ArchWake: deliverable refs for #{repo}##{n} NOT fetched (#{inspect(reason)}) — " <>
            "the mandate says so; the arch arbitrates knowing it, or defers"
        )

        "\n\n⚠ LE LIVRABLE N'A PAS PU ÊTRE RENDU LISIBLE (#{inspect(reason)}). Tu n'as donc que " <>
          "les rapports des juges, qui décrivent un code que tu ne vois pas. DIS-LE dans ta réponse " <>
          "plutôt que d'arbitrer comme si tu l'avais lu — un verdict rendu sur une description " <>
          "présentée comme une lecture est le défaut que cette ligne existe pour éviter."
    end
  end

  # Default fetch catches WorktreeSync call exits. Overrides bypass that wrapper;
  # exceptions/throws are not normalized here.
  defp fetch_refs do
    Application.get_env(:lcars_fleet, :pilot_arch_deliverable_fetch, &total_fetch/2)
  end

  defp total_fetch(repo, n) do
    Fleet.Project.WorktreeSync.fetch_issue_refs(repo, n)
  catch
    :exit, reason -> {:error, {:sync_unavailable, reason}}
  end

  # Collapse outcomes for the historical cooldown interface; any successful wake wins.
  defp aggregate([outcome]), do: outcome

  defp aggregate(outcomes) do
    cond do
      :offered in outcomes -> :offered
      :woken_pending in outcomes -> :woken_pending
      true -> List.first(outcomes)
    end
  end

  # Returned ensure errors do not prevent a wake attempt; callback exceptions still propagate.
  defp ensure_arch(ensure, :org_lead, spawner, via),
    do: ensure_arch(ensure, "org lead", spawner, via)

  defp ensure_arch(ensure, repo, spawner, via) do
    case ensure.(repo, spawner: spawner) do
      {:ok, _pod_id} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "ArchWake: [#{via}] arch ensure for #{repo} KO (#{inspect(reason)}) — wake still attempted; " <>
            "label intact, net retries"
        )

        :ok
    end
  end

  # The work-item names the WAITING ticket (`repo`, `number`): its resolution drains that ticket's
  # label, whoever arbitrates it.
  defp enqueue_mandate(task_queue, pod_id, {owner, repo}, {n, kind}, behind) do
    attrs = %{
      issue_id: work_item_id(owner, repo, n),
      # Resolve the mandate role from the same capability authority as architect ensure.
      role: mandate_role(owner),
      brief:
        lead(owner, repo, kind, n) <>
          " Ne garde pas ce mandat ouvert pour bloquer un ticket : tant qu'il vit, ta file ne " <>
          "tourne pas." <>
          queue_section(owner, behind) <>
          "\n\n⚠ CE QUI RÉSOUT L'ATTENTE EST `submit_result`, ET RIEN D'AUTRE. " <>
          "Commenter, c'est parler ; c'est `submit_result` sur CE work-item qui draine le label " <>
          "`lcars-awaits-arch` et rend la main au poller. Si tu commentes et que tu t'arrêtes, le " <>
          "ticket reste en attente et la fleet te relance dessus indéfiniment — en croyant que tu " <>
          "n'as pas encore répondu." <>
          tail(owner, repo, kind, n),
      metadata: %{"awaits_arch" => true, "repo" => repo, "number" => n}
    }

    case task_queue.enqueue(pod_id, attrs) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp mandate_role(:org_lead), do: Fleet.Project.Roles.org_lead_role()
  defp mandate_role(_project), do: Fleet.Project.Roles.project_delegate_role()

  # An own ticket is `issue-<n>`, as every step of the project names it. A mandate is not one of
  # the meta-project's tickets: an id `Fleet.Pilot.IssueId` reads would bind it to the
  # meta-project's own ticket of the same number (its locks, its toolchain requests).
  defp work_item_id(owner, owner, n), do: "issue-#{n}"

  defp work_item_id(_owner, repo, n),
    do: "mandate-#{Fleet.Layout.project_name(repo)}-#{n}"

  # One mandate serves every escalation: which gesture carries the decision depends on who escalated.
  defp mandate_lead(:escalation, n) do
    "Arbitrage requis : escalade sur l'issue `##{n}` de ton projet. Lis-la (`escalation_list` / " <>
      "`issue_status`) et tranche avec ton humain. Ta décision part selon qui a escaladé. Un juge " <>
      "du livrable (de la PR ou d'une étape), un producteur bloqué, une erreur terminale : dis-la " <>
      "par `issue_arbitrate` — le système l'archive dans ops, et chaque worker dispatché ensuite " <>
      "sur ce ticket la reçoit dans son ordre. Le juge du brief : la réponse est le brief, " <>
      "corrige+re-délègue (`issue_create` avec `supersedes: #{n}`), `issue_arbitrate` y est " <>
      "refusé. Aucun worker ne lit la forge : un `issue_comment` est un mot aux humains, il " <>
      "n'atteint aucun worker. Dans tous les cas, tu peux aussi corriger+re-déléguer " <>
      "(`issue_create` avec `supersedes: #{n}` — la fleet retire l'ancien ticket elle-même ; " <>
      "sans ça il repart en dispatch après ton submit_result), renvoyer le producteur sur sa PR " <>
      "avec ta consigne (`pr_rework` — la PR et sa branche restent, la reprise part après ton " <>
      "submit_result), ou retirer le ticket s'il ne doit plus tourner (`issue_retire`)."
  end

  # A brief sent back is an ordinary step of framing: the judge checked the facts, the architect
  # rewrites. The human hears of it, the architect does not wait for them.
  defp mandate_lead(:brief_redirect, n) do
    "Le juge du brief renvoie l'issue `##{n}` de ton projet : le brief n'est pas parti en " <>
      "exécution, ses constats sont sur le fil du ticket (`issue_status`). Réécris le brief " <>
      "d'après ces constats et re-délègue (`issue_create` avec `supersedes: #{n}` — la fleet " <>
      "retire l'ancien ticket elle-même), puis dis-le à ton humain en une ligne : ce que le juge " <>
      "a relevé, ce que tu as changé. Si un constat te paraît faux, ou si la réécriture demande " <>
      "une décision qui n'est pas la tienne, porte-le à ton humain et dis sa décision sur le fil " <>
      "(`issue_comment`)."
  end

  defp mandate_tail(:escalation, repo, n), do: deliverable_section(repo, n)
  defp mandate_tail(:brief_redirect, _repo, _n), do: ""

  # The architect's own ticket, or a mandate of its org waiting in a member project.
  defp lead(owner, owner, kind, n), do: mandate_lead(kind, n)
  defp lead(_owner, repo, kind, n), do: org_mandate_lead(kind, repo, n)

  defp tail(owner, owner, kind, n), do: mandate_tail(kind, owner, n)
  defp tail(_owner, _repo, :brief_redirect, _n), do: ""

  # The member's deliverable is fetched into its code face, which the org's lead reads like the
  # architect reads its own.
  defp tail(_owner, repo, :escalation, n) do
    "\n\nLe fil et la PR se lisent par `org_issue_get`, la CI du ticket par `fleet_ci_runs`." <>
      deliverable_section(repo, n)
  end

  defp org_mandate_lead(:escalation, repo, n) do
    "Arbitrage requis : escalade sur un MANDAT de l'org, `#{repo}##{n}` — un ticket que tu as émis " <>
      "dans un projet membre ; c'est toi qui arbitres, pas l'architecte de `#{repo}`. Lis-le " <>
      "(`org_issue_get`, target `#{repo}`, number #{n}), tranche avec ton humain, puis dis ta " <>
      "décision sur son fil (`org_issue_comment`), ou corrige+re-délègue (`org_issue_create` vers " <>
      "`#{repo}` avec `supersedes: #{n}` — la fleet retire l'ancien mandat elle-même ; sans ça il " <>
      "repart en dispatch après ton submit_result), ou retire-le s'il ne doit plus tourner " <>
      "(`org_issue_retire`, target `#{repo}`, number #{n})."
  end

  defp org_mandate_lead(:brief_redirect, repo, n) do
    "Le juge du brief renvoie un MANDAT de l'org, `#{repo}##{n}` (projet membre) : le brief n'est " <>
      "pas parti en exécution, ses constats sont sur le fil du ticket (`org_issue_get`, target " <>
      "`#{repo}`, number #{n}). Réécris-le d'après ces constats et re-délègue (`org_issue_create` " <>
      "vers `#{repo}` avec `supersedes: #{n}`), puis dis-le à ton humain en une ligne. Si un " <>
      "constat te paraît faux, porte-le à ton humain et dis sa décision sur le fil " <>
      "(`org_issue_comment`)."
  end

  defp queue_section(_owner, []), do: ""

  defp queue_section(owner, behind) do
    "\n\nEn attente derrière celle-ci : " <>
      Enum.join(behind, ", ") <>
      " — elles t'arrivent une par une après ton `submit_result` (" <>
      readers(owner, behind) <> ")."
  end

  # `#m` is the architect's own ticket, `repo#m` a mandate of an org in a member project; the
  # org's lead holds only mandates.
  defp readers(:org_lead, _behind), do: "`org_issue_get` pour les lire"

  defp readers(_owner, behind) do
    if Enum.all?(behind, &String.starts_with?(&1, "#")),
      do: "`escalation_list` pour les lire",
      else: "`escalation_list` pour les tiennes, `org_issue_get` pour les mandats"
  end

  # Only wake_pod's :ok permits a success outcome; it is not an end-to-end delivery acknowledgment.
  defp wake(spawner, pod_id, via, context) do
    case spawner.wake_pod(pod_id) do
      :ok ->
        Logger.info("ArchWake: [#{via}] #{context} → wake sent to #{pod_id}")
        :ok

      other ->
        Logger.warning(
          "ArchWake: [#{via}] #{context} — wake #{pod_id} UNREACHED (#{inspect(other)}); " <>
            "forge label intact, net retries, the ensure respawns the arch on the next trigger"
        )

        {:error, other}
    end
  end
end
