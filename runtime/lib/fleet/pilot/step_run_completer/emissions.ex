defmodule Fleet.Pilot.StepRunCompleter.Emissions do
  @moduledoc """
  Side effects after producer publication: a slot-release event and a role-signed issue summary,
  archived in ops before it is shown.

  Callers discard results. deliverable_published rescues exceptions; post_eng_summary rescues
  its archive, not its forge calls. Missing role identity skips the summary, but only absent role
  names, failed archives and returned post failures log here; token lookup errors return :ok
  without a local warning. Summary posts have no dedup signature and may repeat during completion
  replay; an unchanged note archived again cites the version that already holds it.
  """

  require Logger

  alias Fleet.Forge.Client, as: ForgeClient
  alias Fleet.Pilot.ProducerNote
  alias Fleet.Workflow.ProducerWord

  @doc """
  Emits the publication event when pod_id is a binary; otherwise returns :noop. `pr` is nil for
  an exploration, published on its branch without a PR.

  Event failures are logged and exceptions rescued. The pod's publish deadline can
  release a missed notification; it does not confirm publication by itself.
  """
  @spec deliverable_published(map(), integer() | nil) :: :ok | :noop
  def deliverable_published(step_run, pr) do
    case Map.get(step_run, :pod_id) do
      pod_id when is_binary(pod_id) ->
        _ =
          Fleet.EventRouter.Bus.safe_emit(
            :workflow,
            :"deliverable.published",
            [
              pod_id: pod_id,
              correlation_id: to_string(Map.fetch!(step_run, :issue_number)),
              payload: %{
                "repo" => Map.fetch!(step_run, :repo),
                "issue" => Map.fetch!(step_run, :issue_number),
                "pr" => pr
              }
            ],
            context: "StepRunCompleter: deliverable.published (slot-freeze release, non-fatal)"
          )

        :ok

      _ ->
        :noop
    end
  rescue
    # Payload construction is non-blocking too.
    e ->
      Logger.warning("StepRunCompleter: deliverable.published raised (#{inspect(e)})")
      :ok
  end

  @doc """
  Archives a nonempty producer note in ops, then posts it on the issue using the producer's role
  token. The note is the `summary` word for word, committed at `Fleet.Layout.producer_note_ref/2`
  (`Fleet.Workflow.ProducerWord`), authored by the producer's account, committed by the system —
  what a PR juror is handed. The comment is a view for humans: it shows the note and cites the
  archived version (`<ref> @ <commit>`). A note ops cannot archive is still shown, whole and said
  unarchived, and the log says so: a juror then judges without it.

  The PR opening may link here before the summary is posted. Missing identity, a failed archive
  and returned post errors do not fail completion; exceptions, throws and exits from the forge can
  propagate. Options: `:ops_root`, `:ops_commit_fun` (the archive's `:commit_fun`).
  """
  @spec post_eng_summary(map(), keyword()) :: :ok | :noop
  def post_eng_summary(step_run, opts) do
    case Map.get(step_run, :eng_summary) do
      summary when is_binary(summary) and summary != "" ->
        forge = Keyword.get(opts, :forge_client, ForgeClient)
        forge_opts = Keyword.get(opts, :forge_opts, [])
        repo = Map.fetch!(step_run, :repo)
        n = Map.fetch!(step_run, :issue_number)
        role = Map.get(step_run, :role)

        with true <- role_present?(role, repo, n),
             archived = archive_note(repo, n, role, summary, opts),
             {:ok, role_opts} <- ForgeClient.as_role(forge_opts, repo, role),
             {:error, reason} <-
               forge.post_comment(
                 repo,
                 n,
                 note_body(role, summary, archived),
                 role_opts
               ) do
          Logger.warning(
            "StepRunCompleter: #{repo}##{n} eng note NOT posted (#{inspect(reason)}) — " <>
              "ticket without the #{role} summary, no re-post rail (deliverable truth unaffected)"
          )
        end

        :ok

      _ ->
        :noop
    end
  end

  # Archived before it is shown: the comment cites the version a juror is handed. An archive that
  # fails or raises never fails the completion — the note is shown unarchived, and the log says so.
  defp archive_note(repo, n, role, summary, opts) do
    archive_opts =
      opts
      |> Keyword.take([:ops_root])
      |> Fleet.Opts.maybe_put(:commit_fun, Keyword.get(opts, :ops_commit_fun))

    case ProducerWord.archive(repo, :note, n, role, summary, archive_opts) do
      {:ok, entry} ->
        {:ok, entry}

      {:error, reason} ->
        not_archived(repo, n, role, reason)
    end
  rescue
    e -> not_archived(repo, n, role, {:raised, Exception.message(e)})
  catch
    kind, why -> not_archived(repo, n, role, {kind, why})
  end

  defp not_archived(repo, n, role, reason) do
    Logger.warning(
      "StepRunCompleter: #{repo}##{n} #{role} note NOT archived in ops (#{inspect(reason)}) — " <>
        "shown on the ticket unarchived; a PR juror judges without it"
    )

    :not_archived
  end

  defp note_body(role, summary, {:ok, entry}) do
    "#{ProducerNote.header(role)}\n\n#{String.trim_trailing(summary)}\n\n" <>
      "Cette note est archivée dans ops : c'est cette version que les juges reçoivent. Ce " <>
      "commentaire en est une vue pour les humains — l'éditer ne la change pas.\n\n" <>
      "Note : #{ProducerWord.citation(entry)}"
  end

  defp note_body(role, summary, :not_archived) do
    "#{ProducerNote.header(role)}\n\n#{String.trim_trailing(summary)}\n\n" <>
      "_Cette note n'a pas pu être archivée dans ops : les juges ne la reçoivent pas._"
  end

  defp role_present?(role, _repo, _n) when is_binary(role) and role != "", do: true

  defp role_present?(_role, repo, n) do
    Logger.warning(
      "StepRunCompleter: #{repo}##{n} eng note NOT posted — the step_run carries no role, and " <>
        "the note is a role's VOICE posted with a role's TOKEN. Attributing it to a default " <>
        "would sign one producer's work as another's (deliverable truth unaffected)."
    )

    false
  end
end
