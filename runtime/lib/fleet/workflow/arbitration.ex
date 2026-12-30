defmodule Fleet.Workflow.Arbitration do
  @moduledoc """
  The architect's arbitrations on a ticket, as ops holds them: its word, archived by the system
  (`Fleet.MCP.PodTools.Delegation.Arbitrate`), handed to every worker dispatched on the ticket
  afterwards (`Fleet.Pilot.BriefBuilder`) — the brief's judge excepted, whose answer is a rewritten
  brief.

  A ticket's arbitrations are the versions of ONE file of the project's ops face,
  `Fleet.Layout.arbitration_ref/1`: its history, oldest first, is what an order carries, each text
  read at its own commit. The comment posted on the ticket is a view for humans: editing it changes
  nothing a worker reads. What an order does when the face does not answer is the builder's to
  decide (`BriefBuilder`): it never composes an order without an arbitration that exists.
  """

  require Logger

  alias Fleet.Layout
  alias Fleet.Workflow.Git

  @typedoc "One arbitration: its text as archived, the ops ref and the commit that holds it."
  @type entry :: %{text: String.t(), ref: String.t(), sha: String.t()}

  # No ticket comes near it: reaching it means the oldest arbitrations would be dropped, and the
  # log says so.
  @history_bound 200

  @doc "The project's ops face, under `opts[:ops_root]` (default `Fleet.Layout.ops_root/0`)."
  @spec work_dir(String.t(), keyword()) :: Path.t()
  def work_dir(repo, opts \\ []) when is_binary(repo),
    do: Path.join(Keyword.get(opts, :ops_root, Layout.ops_root()), Layout.project_name(repo))

  @doc """
  The arbitrations ops holds for ticket `n`, oldest first: `{:ok, entries}`, or `{:error, reason}`
  — `{:ops_face_absent, dir}` when no git workspace stands at the face's path, any other reason
  when the face does not answer.
  """
  @spec archived(String.t(), integer(), keyword()) :: {:ok, [entry()]} | {:error, term()}
  def archived(repo, n, opts \\ []) when is_binary(repo) and is_integer(n) do
    dir = work_dir(repo, opts)
    ref = Layout.arbitration_ref(n)

    with :ok <- face(dir),
         {:ok, shas} <- history(dir, ref) do
      warn_bound(shas, repo, n)
      read_each(Enum.reverse(shas), dir, ref, [])
    end
  end

  # A face with no commit yet (a project whose ops branch holds nothing) holds no arbitration.
  defp history(dir, ref) do
    case Git.commits_touching(dir, ref, @history_bound) do
      {:ok, _shas} = ok ->
        ok

      {:error, _reason} = err ->
        if Git.unborn?(dir), do: {:ok, []}, else: err
    end
  end

  defp warn_bound(shas, repo, n) do
    if length(shas) >= @history_bound do
      Logger.warning(
        "Arbitration: #{repo}##{n} holds #{@history_bound}+ arbitrations — only the latest " <>
          "#{@history_bound} are read"
      )
    end
  end

  defp face(dir) do
    if File.dir?(dir) and File.exists?(Path.join(dir, ".git")),
      do: :ok,
      else: {:error, {:ops_face_absent, dir}}
  end

  defp read_each([], _dir, _ref, acc), do: {:ok, Enum.reverse(acc)}

  defp read_each([sha | rest], dir, ref, acc) do
    case Git.show(dir, sha, ref) do
      {:ok, text} -> read_each(rest, dir, ref, [%{text: text, ref: ref, sha: sha} | acc])
      {:error, reason} -> {:error, {:version_unreadable, sha, reason}}
    end
  end

  @doc """
  The section of a worker's order that hands it the arbitrations, oldest first; empty without one.
  """
  @spec section([entry()]) :: String.t()
  def section([]), do: ""

  def section(entries) when is_list(entries) do
    count = length(entries)

    blocks =
      entries
      |> Enum.with_index(1)
      |> Enum.map_join("\n\n", fn {entry, i} -> entry_block(entry, i, count) end)

    """

    ## Arbitrage de l'architecte — il fait foi sur ce qu'il tranche

    Ce ticket a été escaladé à l'architecte de ton projet, et il a tranché. Son texte t'est remis tel
    qu'il l'a écrit, lu dans ops à la version archivée, pas sur la forge. Sur ce qu'il tranche, il fait
    foi : il l'emporte sur le brief, sur les critères et sur les verdicts qui l'ont précédé. Sur ce
    qu'il ne tranche pas, ceux-ci tiennent.#{several(count)}

    #{blocks}

    """
  end

  defp several(1), do: ""

  defp several(count),
    do:
      " Il y a #{count} arbitrages, du plus ancien au plus récent : là où deux se contredisent, " <>
        "le plus récent l'emporte."

  defp entry_block(entry, i, count) do
    "### Arbitrage #{i} sur #{count} — `#{entry.ref}` @ `#{String.slice(entry.sha, 0, 12)}`\n\n" <>
      "**— Début de l'arbitrage —**\n\n" <>
      String.trim_trailing(entry.text) <> "\n\n**— Fin de l'arbitrage —**"
  end
end
