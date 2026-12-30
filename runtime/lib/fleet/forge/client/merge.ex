defmodule Fleet.Forge.Client.Merge do
  @moduledoc """
  Fusion, reprise bornee et nettoyage de branche, internes a `Fleet.Forge.Client`.
  Un 405 declenche une lecture de `mergeable` : false bloque la reprise ; toute autre
  reponse laisse le message du refus et le budget decider. La cause releve en amont
  de `Fleet.Pilot.MergeOutcome`, hors de cette boundary. L'appel de fusion porte son propre
  delai de reception (`Transport`, `:merge_receive_timeout`). Le marquage `manually-merged` d'une
  PR dont la base porte deja la tete vit ici aussi (`mark_manually_merged/4`).
  """

  alias Fleet.Forge.Client.Transport

  require Logger

  import Fleet.Forge.Client.Transport,
    only: [http_get: 2, http_post: 4, http_patch: 3, http_delete: 2]

  import Fleet.Forge.Client.UrlSafe, only: [encode_repo: 1, encode_seg: 1]

  @doc false
  # Toute reponse HTTP reussie lance le nettoyage ; aucune relecture ne confirme le merge.
  @spec do_merge(
          Transport.config(),
          String.t(),
          integer(),
          map(),
          non_neg_integer(),
          pos_integer()
        ) ::
          :ok | {:error, term()}
  def do_merge(config, repo, index, body, delay, attempts_left) do
    # Cle du contrat MergePullRequestOption : "do" ; "Do" dependait de la tolerance Go. Le corps est
    # compose par l'appelant : `{"do": methode}`, plus `force_merge` et `head_commit_id` pour le
    # seul merge force de la carte doc.
    case merge_post(config, repo, index, body) do
      {:ok, _} ->
        delete_head_branch_spaced(config, repo, index)
        :ok

      {:error, {:http, 405, refusal}} = err ->
        # Bench fleet/probe-rails#24, 2026-08-18 : un conflit git reel rendait aussi
        # "Please try again later". Le texte seul avait provoque des reprises repetees.
        # Gitea re-verifie chaque PR ouverte apres une poussee sur sa base, et `mergeable` vaut
        # false pendant ce calcul : le bit est relu une fois apres `delay` avant de nommer un
        # blocage, sans quoi une PR testee juste apres l'atterrissage d'une soeur partirait en
        # passe de conflit pour rien.
        case still_unmergeable?(config, repo, index) and
               settled_unmergeable?(config, repo, index, delay) do
          true ->
            Logger.warning(
              "ForgeClient: merge_pr ##{index} — 405 whose MESSAGE reads transient, but the PR " <>
                "state still reports `mergeable: false`: no retry. The cause is CLASSIFIED " <>
                "upstream (`MergeOutcome`), not here. body=#{inspect(refusal)}"
            )

            {:error, {:merge_blocked, refusal}}

          false ->
            do_merge_retry(config, repo, index, body, delay, attempts_left, refusal, err)
        end

      {:error, _} = err ->
        err
    end
  end

  # The merge's own receive delay (`Transport`), whatever `:req_options` says for the others.
  defp merge_post(config, repo, index, body) do
    http_post(config, "/repos/#{encode_repo(repo)}/pulls/#{index}/merge", body,
      receive_timeout: Transport.merge_receive_timeout_of_config(config)
    )
  end

  @doc false
  # Marks the PR merged on `merge_commit_id`, a commit of its base that already holds its head:
  # `{"do": "manually-merged", "merge_commit_id": …}`. Gitea accepts that style only while the
  # repository allows it (`allow_manual_merge`): the setting is read, turned on if it was off, and
  # put back to `false` afterwards — whatever the marking answered, and even if turning it on
  # failed (the write may have landed). Nothing else is written: no branch is deleted, the base
  # and the head are not touched. Returns the marking's answer.
  @spec mark_manually_merged(Transport.config(), String.t(), integer(), String.t()) ::
          :ok | {:error, term()}
  def mark_manually_merged(config, repo, index, merge_commit_id) do
    case http_get(config, "/repos/#{encode_repo(repo)}") do
      {:ok, %{"allow_manual_merge" => true}} ->
        manual_merge_post(config, repo, index, merge_commit_id)

      {:ok, %{"allow_manual_merge" => false}} ->
        with_manual_merge_allowed(config, repo, fn ->
          manual_merge_post(config, repo, index, merge_commit_id)
        end)

      {:ok, other} ->
        {:error, {:manual_merge_setting_unreadable, settings_shape(other)}}

      {:error, reason} ->
        {:error, {:manual_merge_setting_unreadable, reason}}
    end
  end

  defp settings_shape(%{} = repo), do: {:no_allow_manual_merge, Enum.sort(Map.keys(repo))}
  defp settings_shape(other), do: other

  defp with_manual_merge_allowed(config, repo, mark) do
    case put_manual_merge(config, repo, true) do
      {:ok, _} -> mark.()
      {:error, reason} -> {:error, {:manual_merge_not_allowed, reason}}
    end
  after
    restore_manual_merge(config, repo, 1)
  end

  # Gitea's API reads the pull-request settings of `PATCH /repos/{repo}` inside its
  # `has_pull_requests` branch only (`updateRepoUnits`, read in its source, not measured from this
  # pod): the body carries it, `true` — the PR being marked proves the unit is on. The unit's other
  # settings are kept as they are.
  defp put_manual_merge(config, repo, allowed?) do
    http_patch(config, "/repos/#{encode_repo(repo)}", %{
      "has_pull_requests" => true,
      "allow_manual_merge" => allowed?
    })
  end

  @restore_attempts 3
  defp restore_manual_merge(config, repo, attempt) do
    case put_manual_merge(config, repo, false) do
      {:ok, _} ->
        :ok

      {:error, reason} when attempt < @restore_attempts ->
        Logger.warning(
          "ForgeClient: #{repo} allow_manual_merge NOT put back to false, attempt " <>
            "#{attempt}/#{@restore_attempts} (#{inspect(reason)}) — retrying"
        )

        restore_manual_merge(config, repo, attempt + 1)

      {:error, reason} ->
        Logger.error(
          "ForgeClient: #{repo} allow_manual_merge LEFT ON after #{@restore_attempts} attempts " <>
            "(#{inspect(reason)}) — it was off before the marking: an admin of the repository " <>
            "puts it back (Settings → Pull requests → « manually merged »)"
        )

        :ok
    end
  end

  defp manual_merge_post(config, repo, index, merge_commit_id) do
    case merge_post(config, repo, index, %{
           "do" => "manually-merged",
           "merge_commit_id" => merge_commit_id
         }) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  defp settled_unmergeable?(config, repo, index, delay) do
    Process.sleep(delay)
    still_unmergeable?(config, repo, index)
  end

  # Une lecture echouee ou une autre forme vaut false pour permettre la reprise,
  # sans prouver la fusion possible. Le bit ne classe pas la cause ni sa duree.
  defp still_unmergeable?(config, repo, index) do
    case http_get(config, "/repos/#{encode_repo(repo)}/pulls/#{index}") do
      {:ok, %{"mergeable" => false}} -> true
      _ -> false
    end
  end

  @doc false
  # Reprend si budget > 1 et sous-chaine "try again later" (casse ignoree).
  # Un champ message present mais non binaire leve ; delay n'est pas valide ici.
  @spec do_merge_retry(
          term(),
          String.t(),
          integer(),
          map(),
          non_neg_integer(),
          pos_integer(),
          term(),
          term()
        ) ::
          :ok | {:error, term()}
  def do_merge_retry(config, repo, index, request, delay, attempts_left, body, err) do
    if attempts_left > 1 and merge_checking?(body) do
      Logger.info(
        "ForgeClient: merge_pr ##{index} mergeability in progress ('try again later') → " <>
          "retry in #{delay}ms (#{attempts_left - 1} remaining)"
      )

      Process.sleep(delay)
      do_merge(config, repo, index, request, delay, attempts_left - 1)
    else
      # Distingue budget epuise et texte inconnu pour rendre une reformulation visible.
      # Le log dit DEFINITIVE, mais l'heuristique ne prouve pas la permanence du refus.
      _ =
        if merge_checking?(body) do
          Logger.warning(
            # Budget fourni par l'appelant, pas necessairement le defaut du client.
            "ForgeClient: merge_pr ##{index} — mergeability still computing after the configured " <>
              "retry budget, giving up: #{inspect(body)}"
          )
        else
          Logger.warning(
            "ForgeClient: merge_pr ##{index} — HTTP 405 NOT recognised as transient " <>
              "(no \"try again later\" in the message) → treated as DEFINITIVE. If Gitea " <>
              "reworded it, this line is the only thing that says so: #{inspect(body)}"
          )
        end

      err
    end
  end

  defp merge_checking?(body) when is_map(body),
    do: body |> Map.get("message", "") |> String.downcase() |> String.contains?("try again later")

  defp merge_checking?(_), do: false

  @doc false
  # Supprime head.ref dans repo apres WriteSpacing.gap(), sans verifier le depot de tete.
  # Les erreurs retournees sont journalisees puis :ok ; une exception peut encore remonter.
  @spec delete_head_branch_spaced(Transport.config(), String.t(), integer()) :: :ok
  def delete_head_branch_spaced(config, repo, index) do
    with {:ok, pr} <- http_get(config, "/repos/#{encode_repo(repo)}/pulls/#{index}"),
         head_ref when is_binary(head_ref) and head_ref != "" <- get_in(pr, ["head", "ref"]) do
      Fleet.Forge.WriteSpacing.gap()

      case http_delete(config, "/repos/#{encode_repo(repo)}/branches/#{encode_seg(head_ref)}") do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "ForgeClient: post-merge delete of #{head_ref} failed (#{inspect(reason)}) — dead branch survives"
          )
      end
    else
      other ->
        Logger.warning(
          "ForgeClient: post-merge head.ref unreadable for #{repo}##{index} (#{inspect(other)}) — branch not deleted"
        )
    end

    :ok
  end
end
