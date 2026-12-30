defmodule Fleet.Workflow.CardChoice do
  @moduledoc """
  An architect's per-ticket CARD CHOICE: the card a ticket follows instead of its default one,
  named at `issue_create` (`card`) and engraved at admission. Shared by MCP, which validates and
  records it, and Pilot, which honours it.

  WHICH CARDS: every card of the project's catalogue, on the face the ticket's destination names —
  a workshop-face card for a `workshop` ticket, any other for a `code` one. A card's `scope` does
  not restrict the choice: it says only which cards a PROJECT may declare as its own. The face
  check stays: a card of the other face would send its producer to write on the wrong face.

  NO ROUTE AROUND THE JURY: choosing a card with a smaller jury than the project's does not merge
  past that jury. The protection of `main` requires as many approvals as the jury of the
  PROJECT's card (`Fleet.Project.Onboard.Faces`, `required_approvals`), so such a ticket stays
  blocked at merge until it is migrated by hand. The one merge without a jury is the `doc` card's,
  forced by the system account inside the project's doc bound — and `issue_create` refuses that
  card where no bound is usable.

  WHO CHOOSES: only `issue_create`. The ticket body carries one machine line,

      <!-- lcars:card-choice card=<name> sha=<40-hex> -->

  but the line is NOT the authority: the system records the choice in the project's ops face,
  under `card-choices/<op>.md`, where `<op>` is the ticket's own `lcars-op` marker, BEFORE the
  ticket exists; `sha` is that record's commit. Admission (`read/3`) honours a line only when the
  record at that commit names the same project, the same card and the body's own op marker. A
  line a human wrote, edited or copied onto another ticket reads as `{:unproven, …}`: the ticket
  takes its default card and says so. No agent text carries the vocabulary (`forged?/1`, refused
  by `issue_create`), so no producer can smuggle a line into a ticket the architect composes.
  """

  alias Fleet.Workflow.{Git, Loader, OpsObjectSync}

  @vocabulary "lcars:card-choice"
  @line ~r/^<!-- lcars:card-choice card=([A-Za-z0-9][A-Za-z0-9._-]*) sha=([0-9a-f]{40}) -->\r?$/m
  @op_marker ~r/<!-- lcars-op:([0-9a-f]+) -->/
  @records_subdir "card-choices"

  @type face :: :code | :workshop

  @doc "Whether an agent-supplied text carries the choice's vocabulary (refused at creation)."
  @spec forged?(String.t() | nil) :: boolean()
  def forged?(text) when is_binary(text), do: String.contains?(text, @vocabulary)
  def forged?(_), do: false

  @doc """
  Validates `name` as a card a ticket landing on `face` may choose, in the catalogue the loader
  options select (`Loader.card_opts_for_repo/1`). `{:ok, name}`, or a refusal naming its reason:
  `{:card_unknown, name, message}`, `{:card_face_mismatch, name, message}`,
  `{:card_load_failed, name, message}`.
  """
  @spec choosable(String.t(), face(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def choosable(name, face, loader_opts) when is_binary(name) and face in [:code, :workshop] do
    if name in Loader.canon_names(loader_opts) do
      check_loaded(name, face, loader_opts)
    else
      {:error,
       {:card_unknown, name,
        "no card `#{name}` in this project's catalogue — " <> offer(face, loader_opts)}}
    end
  end

  def choosable(name, _face, _loader_opts),
    do: {:error, {:card_unknown, inspect(name), "a card is named by its slug"}}

  defp check_loaded(name, face, loader_opts) do
    card = Loader.load!(name, loader_opts)

    if face_of(card) == face do
      {:ok, name}
    else
      {:error,
       {:card_face_mismatch, name,
        "`#{name}` lands on the #{face_of(card)} face, this ticket's destination is " <>
          "#{face}: pass the matching `destination` — " <> offer(face, loader_opts)}}
    end
  rescue
    e -> {:error, {:card_load_failed, name, Exception.message(e)}}
  end

  @doc "The cards a ticket landing on `face` may choose in the selected catalogue, sorted."
  @spec choosable_names(face(), keyword()) :: [String.t()]
  def choosable_names(face, loader_opts) do
    loader_opts
    |> Loader.canon_names()
    |> Enum.filter(fn name ->
      try do
        face_of(Loader.load!(name, loader_opts)) == face
      rescue
        _ -> false
      end
    end)
  end

  defp offer(face, loader_opts) do
    case choosable_names(face, loader_opts) do
      [] -> "no card is choosable for a #{face} ticket here; omit `card`"
      names -> "choosable for a #{face} ticket: #{Enum.map_join(names, ", ", &"`#{&1}`")}"
    end
  end

  defp face_of(card), do: if(Loader.workshop_face?(card), do: :workshop, else: :code)

  @doc """
  Records the choice in the project's ops face (`:ops_root`, default `Fleet.Layout.ops_root/0`)
  under the op marker `op` the ticket's body will carry: `{:ok, sha}` (the record's commit), or
  the ops write's error — the caller refuses the ticket then, a choice it cannot prove would be
  dropped at admission.
  """
  @spec record(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def record(repo, card, op, opts \\ [])
      when is_binary(repo) and is_binary(card) and is_binary(op) do
    with {:ok, ref} <- record_ref(op) do
      case OpsObjectSync.commit_object(
             work_dir(repo, opts),
             ref,
             record_content(repo, card, op),
             label: "card-choice",
             push: :ops
           ) do
        {:ok, sha, _push} -> {:ok, sha}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "The body line of a recorded choice (`record/4`'s sha)."
  @spec line(String.t(), String.t()) :: String.t()
  def line(card, sha) when is_binary(card) and is_binary(sha),
    do: "<!-- #{@vocabulary} card=#{card} sha=#{sha} -->"

  @doc """
  The choice a ticket body carries: `:none` (no trace of the vocabulary — the ticket never chose),
  `{:ok, card}` (one line, proven by its ops record), or `{:unproven, card | nil, why}` — a line
  without its record, a record that names something else, several lines, a malformed one. An
  unproven choice is not honoured.
  """
  @spec read(String.t() | nil, String.t(), keyword()) ::
          :none | {:ok, String.t()} | {:unproven, String.t() | nil, String.t()}
  def read(body, repo, opts \\ [])

  def read(body, repo, opts) when is_binary(body) and is_binary(repo) do
    if forged?(body), do: prove(Regex.scan(@line, body), body, repo, opts), else: :none
  end

  def read(_body, _repo, _opts), do: :none

  defp prove(lines, body, repo, opts) do
    case lines do
      [[_, card, sha]] -> prove_line(card, sha, body, repo, opts)
      [] -> {:unproven, nil, "the body names a card choice in no form the system writes"}
      _ -> {:unproven, nil, "the body carries several card choices"}
    end
  end

  defp prove_line(card, sha, body, repo, opts) do
    with {:ok, op} <- op_of(body),
         {:ok, ref} <- record_ref(op),
         {:ok, content} <- show(repo, sha, ref, opts) do
      if content == record_content(repo, card, op),
        do: {:ok, card},
        else: {:unproven, card, "the system's record does not name this card for this ticket"}
    else
      {:error, why} -> {:unproven, card, why}
    end
  end

  defp show(repo, sha, ref, opts) do
    work_dir = work_dir(repo, opts)

    if File.dir?(work_dir) do
      case Git.show(work_dir, sha, ref) do
        {:ok, content} -> {:ok, content}
        {:error, _} -> {:error, "no record of this choice in the project's ops"}
      end
    else
      {:error, "the project's ops face is absent: the choice cannot be proven"}
    end
  end

  # The LAST op marker: it is the one the system appends.
  defp op_of(body) do
    case Regex.scan(@op_marker, body) do
      [] ->
        {:error, "the body carries no op marker: this ticket was not composed by issue_create"}

      markers ->
        {:ok, markers |> List.last() |> List.last()}
    end
  end

  defp record_ref(op) do
    if op =~ ~r/\A[0-9a-f]{8,64}\z/,
      do: {:ok, "#{@records_subdir}/#{op}.md"},
      else: {:error, "malformed op marker"}
  end

  defp record_content(repo, card, op) do
    "# Choix de carte au ticket\n\n" <>
      "Écrit par le système à la création du ticket (`issue_create`) : la carte que l'architecte " <>
      "a choisie. Lu à l'admission, qui ne suit le choix que si ce registre le porte.\n\n" <>
      "repo: #{repo}\ncard: #{card}\nop: #{op}\n"
  end

  defp work_dir(repo, opts),
    do: Path.join(Keyword.get(opts, :ops_root, Fleet.Layout.ops_root()), project_name(repo))

  defp project_name(repo), do: Fleet.Layout.project_name(repo)
end
