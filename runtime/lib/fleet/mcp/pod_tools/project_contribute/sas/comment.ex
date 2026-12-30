defmodule Fleet.MCP.PodTools.ProjectContribute.Sas.Comment do
  @moduledoc """
  The sort `"comment"` of the sas: a comment on an issue or a PR/MR of the correspondent's target
  (`issue/<n>` or `pr/<n>`, the target of its send), with its attachments, if any, published at
  the third party first — a public snippet of the target project on GitLab, a public gist on
  GitHub — and their link in it. `lcars contribute commenter` opens it, time 1.

  THE CONTENT IS THE HEAD OF THE SAS, not the text of its pull request (unlike `"code"`):
  `commentaire.md` and `pieces/`. The captain corrects it by a commit in the sas and approves the
  head he corrected; no head is pinned at the opening (`pinned_head/1`), a push after the yes
  withdraws it, and once a step has left the sas pins the head itself.

  Two steps, both by the human's CLI (`lcars contribute envoyer-commentaire`), which reads the
  approved head in the depot the sas hands it and judges it again (internal references, secret
  scan, the attachments' limits) before anything leaves:

    * `"pieces"` — the attachments found already published, or published (`--etape pieces`). Its
      result: their URL, or `"aucune"` when the head carries none;
    * `"commentaire"` — the text, the attachments' URL (the result noted of `"pieces"`) in the
      place of `{{pieces}}` or as its last paragraph, found already posted, or posted
      (`--etape commentaire`). Its result: the comment's URL, the send's.

  A retry runs again only the step not noted, and that step finds what it would make before it
  makes it — the attachments by the account, their title and their contents, the comment by its
  author and its exact text —: nothing is published nor posted twice, and no mark is laid in what
  leaves.

  Every call names the frozen correspondent and hands the CLI the frozen destination: it refuses
  with exit code 5 when the correspondent no longer gives it.
  """

  @behaviour Fleet.MCP.PodTools.ProjectContribute.Sas.Kind

  alias Fleet.MCP.PodTools.Delegation.Console
  alias Fleet.MCP.PodTools.ProjectContribute

  @send_timeout_ms 15 * 60 * 1000

  # `contribute envoyer-commentaire`'s exit code when the correspondent no longer gives the frozen
  # destination.
  @destination_changed 5

  @target ~r/\A(issue|pr)\/[1-9][0-9]{0,9}\z/
  @no_pieces "aucune"

  @impl true
  def steps, do: ["pieces", "commentaire"]

  @impl true
  def pinned_head(_rec), do: nil

  @impl true
  def run_step(step, rec, ctx, opts) when step in ["pieces", "commentaire"] do
    argv =
      ["contribute", "envoyer-commentaire", rec["repo"]] ++
        ["--correspondant", to_string(rec["correspondent"]), "--cible", rec["target"]] ++
        ["--depot", ctx.depot, "--tete", ctx.head] ++
        ["--destination-fichier", ctx.destination_file, "--etape", step] ++
        pieces_flag(step, rec)

    outcome(step, cli(opts).(argv, timeout_ms: @send_timeout_ms))
  end

  @doc "Whether `target` names an issue or a PR/MR: `issue/<n>` or `pr/<n>`."
  @spec target?(term()) :: boolean()
  def target?(target), do: is_binary(target) and Regex.match?(@target, target)

  @doc "The attachments' URL a record noted, nil when there are none or none is noted yet."
  @spec pieces_url(map()) :: String.t() | nil
  def pieces_url(rec) do
    case get_in(rec, ["steps", "pieces", "result"]) do
      "http" <> _ = url -> url
      _ -> nil
    end
  end

  @doc "How the captain reads a target: « l'issue #277 », « la MR !12 », « la PR #12 »."
  @spec thread(String.t() | nil, String.t()) :: String.t()
  def thread(_host, "issue/" <> n), do: "l'issue ##{n}"
  def thread("gitlab", "pr/" <> n), do: "la MR !#{n}"
  def thread(_host, "pr/" <> n), do: "la PR ##{n}"
  def thread(_host, target), do: to_string(target)

  @doc """
  What the captain reads of the capabilities the launch measured: each one, and what an `unknown`
  means — not a refusal; the forge decides at the send, and its refusal leaves nothing there.
  """
  @spec capabilities_text(map() | nil) :: String.t()
  def capabilities_text(caps) when is_map(caps) and map_size(caps) > 0 do
    listed = caps |> Enum.sort() |> Enum.map_join(", ", fn {k, v} -> "`#{k}=#{v}`" end)

    unknown =
      if Enum.any?(caps, fn {_k, v} -> v == "unknown" end),
        do:
          " ⚠ `unknown` : la mesure ne dit pas si le compte le peut — ce n'est pas un refus ; " <>
            "la forge tranchera à l'envoi, et un refus n'y laisse rien.",
        else: ""

    "Capacités remesurées au lancement : #{listed}.#{unknown}\n\n"
  end

  def capabilities_text(_caps), do: ""

  # The second step carries the first one's result: the link the system places in the text.
  defp pieces_flag("commentaire", rec) do
    case pieces_url(rec) do
      nil -> []
      url -> ["--pieces-url", url]
    end
  end

  defp pieces_flag(_step, _rec), do: []

  defp outcome(step, {:ok, {out, 0}}) do
    out = ProjectContribute.clean(out)
    last = out |> String.split("\n", trim: true) |> List.last() |> to_string()
    result(step, last, out)
  end

  defp outcome(_step, {:ok, {out, @destination_changed}}),
    do:
      {:destination_changed, out |> ProjectContribute.clean() |> ProjectContribute.cause_first()}

  defp outcome(_step, {:ok, {out, _code}}),
    do: {:error, out |> ProjectContribute.clean() |> ProjectContribute.cause_first()}

  defp outcome(_step, {:error, why}),
    do: {:error, "le geste n'a pas pu tourner (#{inspect(why)})"}

  defp result(step, last, out) do
    cond do
      url = url_of(last) ->
        {:ok, url}

      step == "pieces" and String.ends_with?(last, "aucune pièce jointe") ->
        {:ok, @no_pieces}

      true ->
        {:error, "l'étape #{step} n'a pas rendu d'url : " <> ProjectContribute.cause_first(out)}
    end
  end

  defp url_of(line) do
    case Regex.run(~r{->\s*(https?://\S+)\s*\z}, line) do
      [_, url] -> url
      nil -> nil
    end
  end

  defp cli(opts), do: Keyword.get(opts, :cli, &Console.run_cli/2)
end
