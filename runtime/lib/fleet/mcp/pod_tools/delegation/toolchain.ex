defmodule Fleet.MCP.PodTools.Delegation.Toolchain do
  @moduledoc """
  Composes tooling requests from typed input and channel-derived work context.
  Target tooling repo/base come from Toolchain configuration; a related issue address
  comes from pod identity and its active work item. Direct calls check identity,
  not role capability; socket admission is upstream.
  """

  require Logger

  alias Fleet.MCP.PodTools.Delegation.{ForgeWriter, Gate}

  @doc """
  Creates/updates a tooling manifest and PR. Read active work through list_active:
  get_for_pod would assign/poll it and alter queue state as a side effect.

  With an active item, the PR carries its issue marker and the issue receives a
  waiting label; failure to set that label fails the request after PR creation.
  Without an item, use an identity-bound anticipation branch and no waiting marker,
  so the reconciler has no ticket to drain. Branch names use separate item/pod prefixes: one
  branch, hence one open PR, per requester and ecosystem — a second request rewrites it.

  A request REPLACES its ecosystem's declaration. One already declared on the base is updated, its
  PR saying so; a request with the same effect, one that omits declared entries or changes the
  form is refused before any branch exists, the refusal carrying the current declaration.

  Deterministic branches and existing-PR lookup support retries but are not a transaction. All returned
  branch-creation errors are ignored, not only already-exists: the write names a missing branch.
  """
  @spec request_toolchain(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def request_toolchain(args, pod_id) when is_map(args) and is_binary(pod_id) and pod_id != "" do
    with :ok <- Fleet.Toolchain.validate_form(args),
         {:ok, forge} <- Gate.conforming(ForgeWriter, ForgeWriter.resolved()) do
      case active_work_item(pod_id) do
        {:ok, work_item} -> toolchain_for_work_item(args, pod_id, work_item, forge)
        {:error, :no_active_work_item} -> toolchain_anticipated(args, pod_id, forge)
      end
    end
  end

  def request_toolchain(_args, _pod_id), do: {:error, :pod_id_required}

  # Associate the request with the active item using persisted forge markers and a waiting label.
  # The TaskQueue item itself is not changed to a waiting state here.
  defp toolchain_for_work_item(args, pod_id, work_item, forge) do
    repo = Fleet.Toolchain.ops_repo()
    base = Fleet.Toolchain.branch()
    eco = args["ecosystem"]

    content =
      Fleet.Toolchain.render(args,
        issue: work_item.issue_id,
        role: work_item.role,
        work_item_id: work_item.id
      )

    branch = Fleet.Toolchain.branch_for(work_item.id, eco)

    # ⚠ L'ADRESSE SE RESOUT AVANT QUE LA BRANCHE N'EXISTE. Elle ne demande rien a la forge — elle
    # lit l'identite du pod et le numero du work-item — donc la faire passer d'abord ne coute rien
    # et evite une branche que plus personne ne reclame : un refus laissait jusqu'ici un
    # `tool_request-<id>` orphelin, sans manifeste ni PR (les `lcars/toolchain-*` de LCARS-beta).
    with {:ok, item_repo, item_issue} <- workitem_address(pod_id, work_item),
         {:ok, declared, old} <- declared(forge, repo, base, args, content),
         # Already there = this requester's earlier request for the ecosystem: the write replaces it.
         # Other creation failures surface at the write.
         _ = forge.create_branch(repo, branch, base, []),
         # PR body identifies the issue for reconciler draining even on close-without-merge.
         # The issue label blocks dispatch; the comment adds human context and a PR marker.
         # Label failure aborts the remaining steps; comment failure is logged and tolerated.
         {:ok, written} <- write_manifest(forge, repo, branch, eco, content, old),
         {:ok, pr} <-
           forge.open_pr(repo, branch, base, "[toolchain] #{eco}",
             body:
               "Demande d'outillage — work-item `#{work_item.id}` (#{item_repo}##{item_issue}).\n\n" <>
                 update_note(declared, eco) <>
                 Fleet.Toolchain.workitem_marker(item_repo, item_issue)
           ),
         :ok <- note_rewrite(forge, repo, pr, written, update_note(declared, eco)),
         {:ok, _} <- forge.add_label(item_repo, item_issue, Fleet.Toolchain.waiting_label(), []) do
      case forge.post_comment(
             item_repo,
             item_issue,
             "Demande d'outillage en vol : PR #{repo}!#{pr_number(pr)} — ce ticket attend la " <>
               "signature d'un admin (ou son refus).\n" <>
               Fleet.Toolchain.marker(pr_number(pr) || 0),
             []
           ) do
        {:ok, _} ->
          :ok

        {:error, why} ->
          Logger.warning(
            "Delegation: toolchain_request — commentaire de lien NON posé sur " <>
              "#{item_repo}##{item_issue} (#{inspect(why)}) ; le verrou et le marqueur de PR " <>
              "portent le drain, seule la lisibilité humaine est perdue"
          )
      end

      arm_auto_merge(forge, repo, pr)

      {:ok, %{"status" => "toolchain_requested", "ecosystem" => eco, "pr" => pr_number(pr)}}
    end
  end

  # Optional auto-merge defaults off. Deployment must pair enablement with branch
  # protection or the forge may merge without review; this code does not inspect protection.
  # The setting uses truthiness. Scheduling errors leave manual approve/merge available.
  defp arm_auto_merge(forge, repo, pr) do
    if Application.get_env(:lcars_fleet, :toolchain_auto_merge, false) do
      case forge.schedule_auto_merge(repo, pr_number(pr), []) do
        {:ok, _} ->
          :ok

        :ok ->
          :ok

        {:error, why} ->
          Logger.warning(
            "Delegation: toolchain_request — auto-merge NON armé sur ##{pr_number(pr)} " <>
              "(#{inspect(why)}) ; le chemin deux-clics reste (approve puis merge)"
          )
      end
    end

    :ok
  end

  # Anticipation must work without an active item (toolchain.grant_reachable).
  # Omit waiting labels and workitem_marker: the reconciler skips unassociated PRs.
  # The PR body tells the approver there is no ticket waiting for redispatch.
  defp toolchain_anticipated(args, pod_id, forge) do
    with {:ok, %{role: role}} <- Gate.resolve_identity(pod_id) do
      repo = Fleet.Toolchain.ops_repo()
      base = Fleet.Toolchain.branch()
      eco = args["ecosystem"]
      content = Fleet.Toolchain.render(args, role: role)
      # Use the pod-derived branch for repeat anticipated requests.
      branch = Fleet.Toolchain.branch_for_pod(pod_id, eco)

      with {:ok, declared, old} <- declared(forge, repo, base, args, content),
           _ = forge.create_branch(repo, branch, base, []),
           {:ok, written} <- write_manifest(forge, repo, branch, eco, content, old),
           {:ok, pr} <-
             forge.open_pr(repo, branch, base, "[toolchain] #{eco} (anticipation)",
               body:
                 "Demande d'outillage ANTICIPÉE — rôle `#{role}`, AUCUN ticket en attente.\n\n" <>
                   update_note(declared, eco) <>
                   "Merger installe l'outil sur les conteneurs qui suivent cette branche. " <>
                   "Aucun work-item ne sera re-dispatché : il n'y en a pas."
             ),
           :ok <- note_rewrite(forge, repo, pr, written, update_note(declared, eco)) do
        arm_auto_merge(forge, repo, pr)
        {:ok, %{"status" => "toolchain_requested", "ecosystem" => eco, "pr" => pr_number(pr)}}
      end
    end
  end

  # A DECLARATION ALREADY MERGED IS UPDATED, NOT CREATED AGAIN. The contents API refuses a write over
  # an existing file without its blob sha (422 « already exists »): every correction of a merged
  # request — Ghidra merged without `bin`, beta 2026-10-03 — was left to a hand edit. Judged before
  # any branch exists (`Fleet.Toolchain.compare/2`): a pod cannot read the forge, so a refusal hands
  # it the declaration it would replace, to ask again with all of it. A drop is never blind: only a
  # request sent with `replace: true` after that refusal carries one, listed atop its PR.
  defp declared(forge, repo, base, args, content) do
    path = Fleet.Toolchain.manifest_path(args["ecosystem"])

    with :ok <- readable(content, path) do
      case forge.get_file(repo, path, ref: base) do
        {:ok, %{content: old}} -> against(old, content, path, args["replace"] == true)
        {:error, :not_found} -> {:ok, :create, nil}
        {:error, _} = err -> err
      end
    end
  end

  defp against(old, content, path, replace?) do
    with {:ok, update} <- judge_update(Fleet.Toolchain.compare(old, content), old, path, replace?),
         do: {:ok, update, old}
  end

  # A creation is held to it too: what the converger cannot read back, no admin should sign.
  defp readable(content, path) do
    if Fleet.Toolchain.readable?(content),
      do: :ok,
      else: judge_update({:unreadable, :new}, "", path, false)
  end

  defp judge_update({:update, removed, changed}, old, path, replace?) do
    if removed == [] or replace?,
      do: {:ok, {:update, removed, changed}},
      else: refuse_removal(removed, old, path)
  end

  defp judge_update(verdict, old, path, _replace?), do: judge_update(verdict, old, path)

  defp judge_update(:same, _old, path),
    do:
      {:error,
       {:toolchain_unchanged,
        "#{path} déclare déjà exactement cela — rien à demander (seuls `evidence` et le " <>
          "demandeur changeraient). Si l'outil manque quand même dans ton pod, la cause est " <>
          "ailleurs : dis-la."}}

  defp judge_update({:form_change, was, asked}, old, path),
    do:
      {:error,
       {:toolchain_form_change,
        "#{path} est déclaré en `#{was}`, ta demande en `#{asked}` : une déclaration n'a qu'une " <>
          "forme, et une demande n'en change pas. Demande sous un autre nom d'écosystème, ou " <>
          "fais retirer celui-ci par un admin.\n" <> current(old)}}

  defp judge_update({:unreadable, :new}, _old, path),
    do:
      {:error,
       {:toolchain_form,
        "ta demande se rend en un #{path} illisible (un guillemet ou un saut de ligne dans un " <>
          "champ ?) — corrige les champs."}}

  defp refuse_removal(gone, old, path),
    do:
      {:error,
       {:toolchain_removes,
        "ta demande omet ce que #{path} déclare déjà : #{Enum.join(gone, ", ")}. Une demande " <>
          "REMPLACE la déclaration de l'écosystème : redemande-la ENTIÈRE, avec ton changement. " <>
          "Si ce retrait est VOULU (une version dont le dossier `bin` change), redemande avec " <>
          "`replace: true` : la PR le dira en tête à l'admin qui signe.\n" <> current(old)}}

  defp current(old),
    do: "Déclaration actuelle :\n```yaml\n" <> Fleet.Toolchain.declared_effect(old) <> "\n```"

  # The sha is read on the REQUEST branch, not the base: a branch cut from the base carries the
  # declaration this request replaces, and a retry finds there what its first call wrote. Says
  # whether it rewrote a request still PENDING there (the branch held something else than `old`,
  # what the base declares): that request's PR is open, and keeps its body.
  defp write_manifest(forge, repo, branch, eco, content, old) do
    path = Fleet.Toolchain.manifest_path(eco)

    case forge.get_file(repo, path, ref: branch) do
      {:ok, %{content: ^content}} ->
        {:ok, :already_written}

      {:ok, %{content: there, sha: sha}} ->
        with {:ok, _} <- forge.put_file(repo, path, content, branch: branch, sha: sha),
             do: {:ok, if(there == old, do: :written, else: :pending_rewritten)}

      {:error, :not_found} ->
        with {:ok, _} <- forge.put_file(repo, path, content, branch: branch), do: {:ok, :written}

      {:error, _} = err ->
        err
    end
  end

  # ⚠ UNE PR DEJA OUVERTE GARDE SON CORPS. La forge rend le numero de la PR existante sans le
  # reecrire : une demande qui retire (`replace`) ou change une valeur, renvoyee par-dessus une
  # demande en attente, n'apparaissait jamais devant l'admin. La note part donc en commentaire.
  # Au mieux : le fichier est deja reecrit, et le diff de la PR reste la verite.
  defp note_rewrite(forge, repo, pr, :pending_rewritten, note)
       when note != "" and is_integer(pr) do
    body =
      "**Demande réécrite** par son demandeur — ce que la PR propose maintenant :\n\n" <> note

    case forge.post_comment(repo, pr, body, []) do
      {:ok, _} ->
        :ok

      {:error, why} ->
        Logger.warning(
          "Delegation: toolchain_request — note de réécriture NON posée sur #{repo}!" <>
            "#{pr_number(pr)} (#{inspect(why)}) ; le diff de la PR porte le changement"
        )
    end
  end

  defp note_rewrite(_forge, _repo, _pr, _written, _note), do: :ok

  # The admin who signs an update reads what it drops and what it changes, named first — not only a
  # diff in which a moved url or sha256 looks like any other line.
  defp update_note({:update, gone, changed}, eco),
    do:
      "**Mise à jour** de la déclaration de `#{eco}`, déjà mergée : le merge la réapplique.\n\n" <>
        listed("⚠ **Elle RETIRE** (le demandeur l'a dit, `replace`)", gone) <>
        listed("Elle **change**", changed)

  defp update_note(:create, _eco), do: ""

  defp listed(_title, []), do: ""

  defp listed(title, items),
    do: title <> " :\n" <> Enum.map_join(items, "\n", &("- `" <> &1 <> "`")) <> "\n\n"

  # Derive the related repo from identity and number from issue_id, never request arguments.
  # Unbound/unparseable addresses refuse BEFORE the branch exists: nothing is left behind.
  defp workitem_address(pod_id, work_item) do
    with {:ok, %{repo: repo}} when is_binary(repo) and repo != "" <-
           Gate.resolve_identity(pod_id),
         {:ok, n} <- Fleet.Toolchain.workitem_issue_number(work_item.issue_id) do
      {:ok, repo, n}
    else
      :error -> {:error, :work_item_issue_unparseable}
      {:ok, _} -> {:error, :pod_repo_unbound}
      {:error, _} = err -> err
    end
  end

  # Select the first active item for this pod without recording a poll or assignment.
  defp active_work_item(pod_id) do
    case Enum.find(Fleet.TaskQueue.list_active(), &(&1.pod_id == pod_id)) do
      nil -> {:error, :no_active_work_item}
      item -> {:ok, item}
    end
  end

  # The canonical writer returns a bare PR number, including existing-PR lookup on 409.
  defp pr_number(n) when is_integer(n), do: n
  defp pr_number(_), do: nil
end
