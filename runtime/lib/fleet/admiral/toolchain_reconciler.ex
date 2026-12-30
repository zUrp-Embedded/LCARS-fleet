defmodule Fleet.Admiral.ToolchainReconciler do
  @moduledoc """
  Polls the toolchain branch against a local applied marker, then drains waiting
  issues associated with closed PRs. PeriodicCheck owns scheduling; manual checks
  share the pass. Convergence and label/comment writes are not transactional.

  toolchain.applied lives under LCARS_TOOLCHAIN_RUN_STATE, default /run/lcars/toolchain.
  Deployment must keep this container-scoped (normally tmpfs): a marker surviving
  rebuild can falsely claim that the new /usr is converged. This module does not
  enforce mount type. Marker reads do not inspect installed packages.

  The default converger opens the privileged UNIX socket and sends no command or SHA;
  the service selects its own branch head. Approval/protection enforcement belongs
  downstream, not to this call. Its reported applied SHA is recorded after success.

  Config: admiral_toolchain_reconcile_interval_ms defaults to 60_000;
  admiral_forge_client supplies reads, toolchain_converger supplies the operation.
  Socket path: toolchain_socket, then LCARS_TOOLCHAIN_SOCKET, then
  /run/lcars/privileged/toolchain.sock.
  """

  use GenServer

  require Logger

  alias Fleet.Forge.Payload
  alias Fleet.PeriodicCheck

  @default_interval_ms 60_000
  @default_run_state "/run/lcars/toolchain"

  # Separate local connection timeout (5 s) from package convergence response (30 min).
  @socket_connect_ms 5_000
  @converge_timeout_ms 30 * 60_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: PeriodicCheck.start_link(__MODULE__, opts)

  @doc """
  Runs an immediate check without re-arming the timer. Returns converged/up_to_date
  or a returned error. GenServer.call uses its default timeout, which can expire
  long before the privileged service's 30-minute response timeout; it does not cancel the pass.
  """
  @spec check_now(GenServer.server()) ::
          {:ok, :converged, String.t()} | {:ok, :up_to_date} | {:error, term()}
  def check_now(server \\ __MODULE__), do: GenServer.call(server, :check_now)

  @doc """
  Reads and trims the marker; absent, unreadable or empty returns nil and prompts
  convergence on the next readable head. A present string is not verified against /usr.
  """
  @spec applied_sha() :: String.t() | nil
  def applied_sha do
    case File.read(marker_path()) do
      {:ok, sha} -> String.trim(sha) |> nil_if_empty()
      {:error, _} -> nil
    end
  end

  @impl GenServer
  def init(opts) do
    state = %{
      interval_ms: Keyword.get(opts, :interval_ms) || config_interval(),
      repo: Keyword.get(opts, :repo),
      branch: Keyword.get(opts, :branch),
      last_result: nil,
      rejected_sha: nil,
      # La tete en echec, le nombre d'echecs de suite et l'instant du prochain essai (monotone).
      failed: nil,
      # Les branches de demande SANS PR vues au tick precedent : une seconde vue les condamne.
      orphelines_vues: MapSet.new()
    }

    _ = PeriodicCheck.schedule(:reconcile, state.interval_ms)
    {:ok, state}
  end

  @impl GenServer
  def handle_info(:reconcile, state), do: PeriodicCheck.tick(state, :reconcile, &do_check/1)
  def handle_info(_other, state), do: {:noreply, state}

  @impl GenServer
  # A manual check is an operator who has just repaired the host: it does not wait out a backoff.
  def handle_call(:check_now, _from, state),
    do: PeriodicCheck.check_now(%{state | failed: nil}, &do_check/1, & &1.last_result)

  # Exceptions become a last_result value and preserve the prior rejected SHA.
  # This wrapper does not catch throws/exits.
  defp do_check(state) do
    result =
      try do
        reconcile_pass(state)
      rescue
        e ->
          Logger.error("ToolchainReconciler: passe en échec — #{Exception.message(e)}")

          {{:error, {:raised, Exception.message(e)}}, state.rejected_sha, state.orphelines_vues,
           state.failed}
      end

    %{
      state
      | last_result: elem(result, 0),
        rejected_sha: elem(result, 1),
        orphelines_vues: elem(result, 2),
        failed: elem(result, 3)
    }
  end

  @max_backoff_ms 60 * 60_000

  # ⚠ UN ECHEC REJOUE A CHAQUE TICK EST UNE BOUCLE, PAS UNE REPRISE. Un convergeur qui echoue apres
  # avoir telecharge ou extrait recommencait chaque minute, en root, pour le meme resultat (beta,
  # 2026-09-26 -> 10-03 : 718 passes par jour). Un premier echec se retente au tick suivant (une
  # panne passagere) ; ensuite la meme tete attend 1, 3, 7… intervalles de plus, plafonnes a une
  # heure. Une NOUVELLE tete — un merge — repart aussitot. « Occupe » n'est pas un echec : une
  # convergence est deja en vol, sur le meme etat declare.
  defp backing_off?(%{head: head, retry_at: at}, head, _now) when is_nil(at), do: false
  defp backing_off?(%{head: head, retry_at: at}, head, now), do: now < at
  defp backing_off?(_failed, _head, _now), do: false

  defp failed_again(state, head, now) do
    count =
      case state.failed do
        %{head: ^head, count: n} -> n + 1
        _ -> 1
      end

    delay = min(state.interval_ms * (Integer.pow(2, count - 1) - 1), @max_backoff_ms)
    %{head: head, count: count, retry_at: now + delay}
  end

  # Cache the head rejected by {:converger_failed, 2, _} until a different head is read.
  # Exit 2 of lcars-toolchain-converge means the manifest itself is refused: replaying the
  # same head cannot succeed. The cache is process-local.
  defp reconcile_pass(state) do
    repo = state.repo || Fleet.Toolchain.ops_repo()
    branch = state.branch || Fleet.Toolchain.branch()

    now = System.monotonic_time(:millisecond)

    {result, rejected, failed} =
      case forge().branch_head(repo, branch, []) do
        {:ok, head} when head == state.rejected_sha ->
          Logger.debug(
            "ToolchainReconciler: head #{head} déjà REFUSÉ (document faux) — gelé jusqu'à un " <>
              "nouveau merge"
          )

          {{:error, {:manifest_rejected, head}}, head, state.failed}

        {:ok, head} ->
          if backing_off?(state.failed, head, now) do
            {{:error, {:backing_off, head, state.failed.count}}, nil, state.failed}
          else
            converge_head(state, head, now)
          end

        {:error, reason} ->
          {unreachable(reason), state.rejected_sha, state.failed}
      end

    {result, rejected, drain_pass(repo, branch, result, state.orphelines_vues), failed}
  end

  defp converge_head(state, head, now) do
    case converge_if_moved(head) do
      {:error, {:converger_failed, 2, _out}} = err ->
        Logger.error(
          "ToolchainReconciler: le convergeur a JUGÉ LE DOCUMENT FAUX (rc=2) à #{head} — " <>
            "gelé : aucun rejeu ne répare un manifeste refusé, seul un nouveau merge dégèle"
        )

        {err, head, nil}

      {:error, {:converger_refused, "busy"}} = err ->
        {err, nil, state.failed}

      {:error, _} = err ->
        failed = failed_again(state, head, now)

        Logger.warning(
          "ToolchainReconciler: convergence en échec à #{head} (#{failed.count} de suite) — " <>
            "prochain essai dans #{div(failed.retry_at - now, 1000)} s"
        )

        {err, nil, failed}

      ok ->
        {ok, nil, nil}
    end
  end

  # Closed-without-merge PRs leave the branch unchanged, so drain them separately.
  # Merged PRs require this pass's successful branch result. Issue labels carry the
  # waiting state; failures may leave partial effects for a later tick.
  defp drain_pass(repo, branch, branch_result, orphelines_vues) do
    # Request server-side base filtering, then recheck the base locally.
    case forge().list_pulls_for_base(repo, branch, []) do
      {:ok, prs} ->
        pending = pending_work_items(prs, branch, branch_result)
        Enum.each(prs, &maybe_drain(&1, repo, branch, branch_result, pending))
        balaie_orphelines(repo, branch, prs, branch_result, orphelines_vues)

      {:error, reason} ->
        Logger.warning(
          "ToolchainReconciler: passe de drain — PR illisibles (#{inspect(reason)}), " <>
            "les verrous restent posés, le tick suivant retentera"
        )

        orphelines_vues
    end
  rescue
    e ->
      Logger.warning("ToolchainReconciler: passe de drain en échec — #{Exception.message(e)}")
      orphelines_vues
  end

  # ⚠ UNE BRANCHE DE DEMANDE SANS PR N'EST VUE PAR PERSONNE. Le drain s'accroche aux PR : une
  # branche qui n'en a jamais eu — une demande morte entre sa création et l'ouverture de sa PR —
  # reste sur le dépôt du système pour toujours. Mesuré le 2026-09-19 sur le banc 2005, et les trois
  # `lcars/toolchain-*` de LCARS-beta sont dans ce cas. `forget_request_branch/2` disait déjà
  # l'intention : « leaving it would let the runtime grow branches on the system repo at will ».
  #
  # ⚠ DEUX TICKS, JAMAIS UN. Entre la création de la branche et l'ouverture de sa PR il y a deux
  # appels à la forge ; balayer sur une seule vue tuerait une demande en cours de route. Une branche
  # orpheline vue DEUX passes de suite est abandonnée pour de bon.
  #
  # ⚠ ET UNE BRANCHE DONT LA PR EST FINIE PART, VERROU OU PAS. Le drain ne l'effacait qu'en levant le
  # verrou du ticket ; deux demandes d'un meme ticket (une par ecosysteme), et la seconde trouvait le
  # verrou deja leve : sa branche restait pour toujours. Elle se repere dans la liste des branches,
  # deja lue ici — aucun appel de plus par PR historique.
  #
  # ⚠ PAR SA TETE, PAS PAR SON NOM. Un nom de branche de demande sert a chaque demande d'un meme pod
  # (ou ticket) pour un meme ecosysteme, et une demande qui corrige un outil deja declare le reprend.
  # Les PR sont lues AVANT les branches : une demande neuve dont la PR n'est pas encore dans la
  # liste porte le nom d'une PR finie. Supprimee sur son nom, sa branche partait sous elle — Gitea
  # fermait la PR, et le drain la lisait comme un REFUS. Seule part la branche dont la tete est
  # encore celle d'une PR finie ; une autre est une orpheline, qui a ses deux passes.
  defp balaie_orphelines(repo, branch, prs, branch_result, vues_avant) do
    case forge().list_branches(repo, []) do
      {:ok, branches} ->
        {finies, vivantes} = Enum.split_with(prs, &spent?(&1, branch_result))
        avec_pr = MapSet.new(vivantes, &Payload.head_ref/1)
        tetes_finies = MapSet.new(finies, &{Payload.head_ref(&1), Payload.head_sha(&1)})

        presentes =
          branches
          |> Enum.filter(&(Fleet.Toolchain.request_branch?(&1.name) and &1.name != branch))
          |> Enum.reject(&MapSet.member?(avec_pr, &1.name))

        {a_effacer, sans_pr} =
          Enum.split_with(presentes, &MapSet.member?(tetes_finies, {&1.name, &1.sha}))

        Enum.each(a_effacer, &supprime_epuisee(repo, &1.name))
        orphelines = MapSet.new(sans_pr, & &1.name)

        orphelines
        |> MapSet.intersection(vues_avant)
        |> Enum.each(&supprime_orpheline(repo, &1))

        orphelines

      {:error, reason} ->
        Logger.warning(
          "ToolchainReconciler: branches illisibles (#{inspect(reason)}) — le balayage des " <>
            "branches de demande sans PR attend le tick suivant"
        )

        vues_avant
    end
  end

  defp supprime_orpheline(repo, nom) do
    case forge().delete_branch(repo, nom, []) do
      {:ok, :deleted} ->
        Logger.info(
          "ToolchainReconciler: branche de demande ORPHELINE #{repo}:#{nom} supprimée — " <>
            "aucune PR ne l'a jamais portée (vue deux passes de suite)"
        )

      {:ok, :absent} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "ToolchainReconciler: orpheline #{repo}:#{nom} NON supprimée (#{inspect(reason)}) — " <>
            "le tick suivant retentera"
        )
    end
  end

  defp supprime_epuisee(repo, nom) do
    case forge().delete_branch(repo, nom, []) do
      {:ok, :deleted} ->
        Logger.info(
          "ToolchainReconciler: branche de demande #{repo}:#{nom} supprimée — sa PR est finie"
        )

      {:ok, :absent} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "ToolchainReconciler: branche de demande #{repo}:#{nom} NON supprimée (#{inspect(reason)}) — " <>
            "le tick suivant retentera"
        )
    end
  end

  # Merged and applied, or closed without merge: nothing more will come of this request.
  defp spent?(pr, branch_result) do
    case pr_outcome(pr) do
      :refused -> true
      :merged -> applied?(branch_result)
      :open -> false
    end
  end

  # ⚠ UN TICKET N'EST LIBERE QUE QUAND PLUS AUCUNE DE SES DEMANDES N'EST EN VOL. Une demande par
  # ecosysteme : un ticket peut en avoir deux, et la premiere drainee levait le verrou pendant que la
  # seconde attendait encore sa signature — le ticket repartait sans l'outil.
  defp pending_work_items(prs, branch, branch_result) do
    for pr <- prs,
        Payload.base_ref(pr) == branch,
        not spent?(pr, branch_result),
        {:ok, item_repo, item_issue} <- [Fleet.Toolchain.parse_workitem_marker(pr["body"])],
        into: MapSet.new(),
        do: {item_repo, item_issue}
  end

  defp maybe_drain(pr, repo, branch, branch_result, pending) do
    with true <- Payload.base_ref(pr) == branch,
         {:ok, item_repo, item_issue} <- Fleet.Toolchain.parse_workitem_marker(pr["body"]),
         false <- spent?(pr, branch_result) and MapSet.member?(pending, {item_repo, item_issue}) do
      drain_outcome(pr_outcome(pr), {item_repo, item_issue, pr}, repo, branch_result)
    else
      _ -> :ok
    end
  end

  defp drain_outcome(:open, _work_item, _repo, _branch_result), do: :ok

  defp drain_outcome(:merged, {item_repo, item_issue, pr}, repo, branch_result) do
    if applied?(branch_result),
      do: drain(item_repo, item_issue, pr, :merged, repo),
      else: :ok
  end

  defp drain_outcome(:refused, {item_repo, item_issue, pr}, repo, _branch_result),
    do: drain(item_repo, item_issue, pr, :refused, repo)

  # A request branch has done its work once its PR is drained. Leaving it would let the runtime
  # grow branches on the system repo at will — measured on the beta bench (⚖ user 2026-09-16): the
  # reconciler deletes what it created, and only that family (never the protected branch, never a
  # branch of another origin). It runs ONCE, with the drain: the PR list is `state=all`, so a
  # deletion retried at every tick would hit every historical PR every minute.
  defp forget_request_branch(repo, pr) do
    head = Payload.head_ref(pr)

    if is_binary(head) and Fleet.Toolchain.request_branch?(head) do
      case forge().delete_branch(repo, head, []) do
        {:ok, :deleted} ->
          Logger.info(
            "ToolchainReconciler: branche de demande #{repo}:#{head} supprimée (PR ##{pr["number"]} drainée)"
          )

        {:ok, :absent} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "ToolchainReconciler: branche de demande #{repo}:#{head} NON supprimée " <>
              "(#{inspect(reason)}) — le drain est fait et ne se rejoue pas : à supprimer à la main"
          )
      end
    else
      :ok
    end
  end

  defp pr_outcome(pr) do
    cond do
      Payload.merged?(pr) -> :merged
      pr["state"] == "closed" -> :refused
      true -> :open
    end
  end

  defp applied?({:ok, :up_to_date}), do: true
  defp applied?({:ok, :converged, _}), do: true
  defp applied?(_), do: false

  defp drain(repo, issue, pr, why, ops_repo) do
    lock = Fleet.Toolchain.waiting_label()

    case forge().get_issue(repo, issue, []) do
      {:ok, payload} ->
        if lock in Payload.label_names(payload) do
          do_drain(repo, issue, pr, why, lock, ops_repo)
        else
          :ok
        end

      {:error, reason} ->
        Logger.warning(
          "ToolchainReconciler: drain — issue #{repo}##{issue} illisible (#{inspect(reason)}), " <>
            "le verrou reste, le tick suivant retentera"
        )
    end
  end

  defp do_drain(repo, issue, pr, why, lock, ops_repo) do
    case forge().remove_label(repo, issue, lock, []) do
      {:ok, _} ->
        # Removing the wait label makes the issue eligible for normal redispatch checks.
        # Comment errors are ignored after removal, so that explanation may never be retried.
        _ = forge().post_comment(repo, issue, drain_comment(why, pr), [])

        Logger.info(
          "ToolchainReconciler: work-item #{repo}##{issue} drainé (#{why}, PR ##{pr["number"]})"
        )

        forget_request_branch(ops_repo, pr)

      {:error, reason} ->
        Logger.warning(
          "ToolchainReconciler: drain — verrou de #{repo}##{issue} non retiré " <>
            "(#{inspect(reason)}), le tick suivant retentera"
        )
    end
  end

  defp drain_comment(:merged, pr) do
    "Outillage APPLIQUÉ : la PR ##{pr["number"]} est mergée et le conteneur a convergé. " <>
      "Ce ticket redevient dispatchable."
  end

  defp drain_comment(:refused, pr) do
    "Demande d'outillage REFUSÉE : la PR ##{pr["number"]} a été fermée sans merge. " <>
      "Ce ticket redevient dispatchable — à l'humain du projet de décider la suite " <>
      "(autre approche, ou re-demande amendée)."
  end

  defp converge_if_moved(head) do
    case applied_sha() do
      ^head ->
        {:ok, :up_to_date}

      previous ->
        Logger.info(
          "ToolchainReconciler: écart détecté (appliqué=#{previous || "aucun"} head=#{head}) — convergence"
        )

        run_converger(head)
    end
  end

  # Record the SHA returned by the service: its head resolution can race ours.
  # Bare :ok uses the sampled head for legacy stubs. Marker write errors only warn;
  # convergence still succeeds and can drain issues, then repeat next tick.
  defp run_converger(head) do
    case converger().(head, []) do
      {:ok, applied} when is_binary(applied) and applied != "" ->
        if applied != head do
          Logger.info(
            "ToolchainReconciler: la branche a avancé entre la lecture (#{head}) et la " <>
              "convergence (#{applied}) — c'est l'état APPLIQUÉ qui est noté."
          )
        end

        _ = write_marker(applied)
        {:ok, :converged, applied}

      :ok ->
        _ = write_marker(head)
        {:ok, :converged, head}

      {:error, {:converger_failed, 2, _}} = err ->
        # the freeze is logged by reconcile_pass/1: a "next pass retries" line here would contradict it
        err

      {:error, reason} ->
        Logger.error(
          "ToolchainReconciler: le convergeur a REFUSÉ #{head} (#{inspect(reason)}) — le SHA " <>
            "appliqué reste inchangé, la passe suivante réessaiera. L'état déclaré n'est PAS appliqué."
        )

        {:error, reason}
    end
  end

  # Connecting is the request; privileged policy is enforced by the service.
  defp default_converger(_head, _opts) do
    path =
      Application.get_env(:lcars_fleet, :toolchain_socket) ||
        System.get_env("LCARS_TOOLCHAIN_SOCKET") ||
        "/run/lcars/privileged/toolchain.sock"

    opts = [:binary, packet: :line, active: false]

    case :gen_tcp.connect({:local, path}, 0, opts, @socket_connect_ms) do
      {:ok, sock} ->
        try do
          read_converge_answer(sock, path)
        after
          :gen_tcp.close(sock)
        end

      {:error, reason} ->
        # Connection failure differs from an explicit service refusal.
        {:error, {:privileged_unreachable, path, reason}}
    end
  end

  # Send no bytes: the socket selects the operation; callers supply no executable argument.
  defp read_converge_answer(sock, path) do
    case :gen_tcp.recv(sock, 0, @converge_timeout_ms) do
      {:ok, line} ->
        case String.trim_trailing(line, "\n") do
          "OK:" <> sha when byte_size(sha) > 0 ->
            {:ok, sha}

          "FAIL:" <> cause ->
            {:error, refusal(cause)}

          other ->
            {:error, {:converger_mute, path, other}}
        end

      {:error, reason} ->
        {:error, {:converger_mute, path, reason}}
    end
  end

  # The service reports a converger exit as FAIL:converger_failed:<rc>; its own refusals
  # (no_forge, forge_unreachable, busy, converger_absent) carry no exit code. Only a
  # parsed rc can reach the rc=2 freeze in reconcile_pass/1.
  defp refusal("converger_failed:" <> code = cause) do
    case Integer.parse(code) do
      {rc, ""} -> {:converger_failed, rc, ""}
      {rc, ":" <> detail} -> {:converger_failed, rc, detail}
      _ -> {:converger_refused, cause}
    end
  end

  defp refusal(cause), do: {:converger_refused, cause}

  defp unreachable(reason) do
    Logger.warning(
      "ToolchainReconciler: branche illisible (#{inspect(reason)}) — AUCUNE conclusion tirée, " <>
        "la passe suivante réessaiera. Ce n'est pas « à jour »."
    )

    {:error, {:branch_unreadable, reason}}
  end

  defp marker_path do
    dir =
      case System.get_env("LCARS_TOOLCHAIN_RUN_STATE") do
        d when is_binary(d) and d != "" -> d
        _unset -> @default_run_state
      end

    Path.join(dir, "toolchain.applied")
  end

  defp write_marker(head) do
    path = marker_path()
    _ = File.mkdir_p(Path.dirname(path))

    case File.write(path, head <> "\n") do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "ToolchainReconciler: convergé sur #{head} mais le marqueur est INÉCRIVABLE " <>
            "(#{inspect(reason)} sur #{path}) — la prochaine passe reconvergera. Le répertoire " <>
            "est posé par le provisioning (25-directories)."
        )

        :ok
    end
  end

  defp config_interval,
    do:
      Application.get_env(
        :lcars_fleet,
        :admiral_toolchain_reconcile_interval_ms,
        @default_interval_ms
      )

  # Domain-prefixed forge seam avoids colliding with unrelated per-call forge_client options.
  defp forge, do: Application.get_env(:lcars_fleet, :admiral_forge_client, Fleet.Forge.Client)

  defp converger,
    do:
      Application.get_env(:lcars_fleet, :toolchain_converger, &__MODULE__.default_converger_fun/2)

  @doc false
  @spec default_converger_fun(String.t(), keyword()) ::
          {:ok, String.t()}
          | {:error,
             {:converger_failed, integer(), binary()}
             | {:converger_refused, binary()}
             | {:converger_mute, Path.t(), term()}
             | {:privileged_unreachable, Path.t(), term()}}
  def default_converger_fun(head, opts), do: default_converger(head, opts)

  defp nil_if_empty(""), do: nil
  defp nil_if_empty(s), do: s
end
