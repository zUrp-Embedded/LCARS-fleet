defmodule Fleet.MCP.PodTools.Delegation.Scratchpad do
  @moduledoc """
  Appends project-bound notes to the workshop scratchpad behind the delegation gate: a commit of
  the system on the forge's workshop tip, pushed alone (`Fleet.Workflow.ForgeNote`), then followed
  by the face. The engine never writes the note into the face: a local copy would conflict with
  the forge's at the next alignment. A note the forge does not take is refused, said, and the
  architect sends it again.
  """

  require Logger

  alias Fleet.Credentials.ForgeIdentity
  alias Fleet.MCP.PodTools.Delegation.{Gate, Workshop}
  alias Fleet.Workflow.ForgeNote

  @scratch_file "scratchpad.md"
  # Count note headings rather than physical lines in multiline blocks.
  @scratch_nudge_at 150

  @doc """
  Appends one timestamped note to the forge's workshop scratchpad (the note alone), then lets the
  face follow the forge. One text argument avoids path/format choices while recording context
  that session compaction would lose. The tool only appends; manual triage edits the mounted file,
  commits it and publishes it through `workshop_publish` before the next note.

  At #{@scratch_nudge_at} counted headings, the receipt asks for triage. Counting is
  based on #### lines (including any in note content), not authenticated note records.
  The receipt says whether the face has the note (`in_face`) and, when not, why. A note the forge
  does not take is `{:error, {:note_not_recorded, kind}}`: nothing was written anywhere.
  """
  @spec scratch(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def scratch(state, note) when is_binary(note) do
    # mcp.tools_gated requires the gate in this public entry point, before payload validation.
    with {:ok, %{repo: repo, role: role}} <- Gate.require_architect(state) do
      case String.trim(note) do
        "" -> {:error, :note_empty}
        trimmed -> scratch_write(repo, role, trimmed)
      end
    end
  end

  # Nothing the architect committed in its face travels with the note: that goes through
  # `workshop_publish` and its gate.
  defp scratch_write(repo, role, note) do
    dir = Workshop.lot_workspace(repo)

    if File.dir?(dir) do
      case publish_note(repo, role, scratch_block(role, note)) do
        {:ok, %{content: content}} ->
          {:ok, Map.merge(scratch_receipt(content), follow_forge(repo, dir))}

        {:error, reason} ->
          # The pod reads the refusal: its kind only; the whole reason goes to the engine's log.
          Logger.warning("Delegation: scratch note NOT recorded (#{repo}) — #{inspect(reason)}")
          {:error, not_recorded(reason)}
      end
    else
      {:error, {:no_workshop_face, dir}}
    end
  end

  defp publish_note(repo, role, block) do
    message =
      "chore(scratch): note d'atelier (#{role})\n\n" <> ForgeIdentity.coauthor_trailer(role)

    with {:ok, url} <- Fleet.Project.Onboard.repo_url(repo) do
      ForgeNote.append(url, Fleet.Layout.workshop_branch(), @scratch_file, block, message)
    end
  end

  # No .git of its own: the note is on the forge only, and NO Git runs here — Git would climb to
  # the first parent repository. Otherwise the alignment admits the face before any Git runs in it.
  defp follow_forge(repo, dir) do
    if match?({:error, :enoent}, File.lstat(Path.join(dir, ".git"))) do
      %{
        "in_face" => false,
        "why" => "ta face n'est pas un dépôt git : la note est sur la forge seulement."
      }
    else
      case Workshop.align(repo, dir) do
        {:error, reason} -> %{"in_face" => false, "why" => not_in_face(reason)}
        _aligned -> %{"in_face" => true}
      end
    end
  end

  defp not_in_face({:local_work_in_the_way, _branch, paths}) do
    "la note est sur la forge, mais tes modifications locales (#{Enum.join(paths, ", ")}) " <>
      "bloquent l'alignement de ta face : commite-les et publie-les (workshop_publish) ou fusionne " <>
      "origin/workshop toi-même ; la note arrivera alors."
  end

  defp not_in_face({:face_busy, _branch, _what}) do
    "la note est sur la forge, mais ta face est au milieu d'une opération git (fusion, rebase…) " <>
      "ou hors de sa branche : le moteur n'y touche pas. Termine-la ; la note arrivera au " <>
      "prochain alignement."
  end

  defp not_in_face(reason) do
    "la note est sur la forge, mais ta face ne l'a pas reçue (#{kind(reason)}) : elle arrivera " <>
      "au prochain alignement réussi."
  end

  # A scratchpad past what the engine reads back takes no note until it is triaged: sending it
  # again would fail the same way.
  defp not_recorded({:file_too_large, _file, _size}),
    do:
      {:note_not_recorded, "scratchpad_too_large",
       "trie le scratchpad, commite le tri et publie-le (workshop_publish) : il dépasse ce que " <>
         "le moteur relit"}

  defp not_recorded(reason), do: {:note_not_recorded, kind(reason)}

  # What a pod may read of a reason: its shape, never a host path or a tool's output.
  defp kind({:untrusted_repo, _dir, {rule, _}}), do: "untrusted_repo/#{rule}"
  defp kind({:untrusted_repo, _dir, rule}) when is_atom(rule), do: "untrusted_repo/#{rule}"
  defp kind({:secret_detected, pattern, _where}), do: "secret_detected/#{pattern}"

  defp kind({stage, detail}) when is_atom(stage) and is_tuple(detail),
    do: "#{stage}/#{elem(detail, 0)}"

  defp kind({stage, detail}) when is_atom(stage) and is_atom(detail), do: "#{stage}/#{detail}"
  defp kind(tuple) when is_tuple(tuple) and is_atom(elem(tuple, 0)), do: "#{elem(tuple, 0)}"
  defp kind(atom) when is_atom(atom), do: "#{atom}"
  defp kind(_other), do: "other"

  # A blank line before --- prevents a Setext heading. Use #### so manual triage can
  # group notes under ### headings without rewriting their blocks.
  #
  # LE ROLE EST DANS LE TITRE DU BLOC parce que c'est le seul endroit qui se lit SANS git — et une
  # note relue trois semaines plus tard sans auteur ne vaut rien. Le commit le porte aussi (sujet et
  # trailer) ; ce qui ne peut pas le porter, c'est sa SIGNATURE : elle reste celle du systeme, sinon
  # la livraison suivante faite depuis cette face serait refusee dessus.
  defp scratch_block(role, note) do
    {{y, mo, d}, {h, mi, _s}} = :calendar.local_time()

    stamp =
      :io_lib.format("~4..0B-~2..0B-~2..0B - ~2..0B:~2..0B", [y, mo, d, h, mi])
      |> IO.iodata_to_binary()

    "\n#### #{stamp} — #{role}\n\n#{String.trim(note)}\n\n---\n"
  end

  # Counts headings in the scratchpad as the forge now holds it.
  defp scratch_receipt(content) do
    notes = Regex.scan(~r/^#### /m, content) |> length()

    base = %{"ok" => true, "published" => true, "notes" => notes}

    if notes >= @scratch_nudge_at do
      Map.put(
        base,
        "next",
        "Le scratchpad porte #{notes} notes. Propose un tri a ton humain : ce qui reste a faire " <>
          "part au backlog, ce qui est specifie part en plans/, ce qui attend son jour de neige " <>
          "reste nomme, le reste se jette. Puis vide ce qui a ete range — l'append-only vaut pour " <>
          "l'ecriture au fil de l'eau, pas contre le menage."
      )
    else
      base
    end
  end
end
