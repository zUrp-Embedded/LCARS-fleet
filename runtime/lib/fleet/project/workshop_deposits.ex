defmodule Fleet.Project.WorkshopDeposits do
  @moduledoc """
  The deposits that reach a writer face when it follows the forge: one `workshop.deposited` event
  per deposit commit, which `Fleet.Pilot.ArchFeed` turns into a line of the architect's journal and
  an `info` wake.

  ONE PATH FOR BOTH DOORS. A file the human drops through the deck and a file another project sends
  (`ready_room_send`) are written by the same gesture of the authority service
  (`catalogue-executor.py`, `ecrire_depot`): a commit on the project's `workshop` branch, under
  `ready-room/`, that carries `Deposit-Via:` (`deck`, or `<org>/<project>` for a send) and
  `Deposited-by: <login>`. Both arrive here the same way — `Fleet.Project.WorktreeSync` merging the
  forge's head into the face — and nothing below tells them apart beyond that trailer.

  A history may also hold commits from the time a probe deposited through the deck (removed,
  #571): they carry one more trailer, which is not read. Such a commit is announced like any deck
  deposit, `by` being the forge account `probe`.

  Read from the commits the merge brought (`<before>..HEAD`), so a deposit is announced once, when
  the face takes it, whether that is the tick's refresh or the alignment before a publication. A
  face that cannot merge (local work in the way) announces nothing until it does.

  ⚠ THE TRAILERS ARE TEXT IN A COMMIT, written by whoever can commit to `workshop`. The paths come
  from git (what the commit touched under `ready-room/`), the rest is kept only if it has the form
  the authority service writes; the journal line is built from these bounded fields alone.
  """

  require Logger

  alias Fleet.PodRepo.FaceGit

  @dir "ready-room/"
  @via ~r/\A(deck|[a-z0-9][a-z0-9_.-]*\/[a-z0-9][a-z0-9_.-]*)\z/
  @login ~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z/
  @sha ~r/\A[0-9a-f]{40}\z/

  @type deposit :: %{
          path: String.t(),
          via: String.t(),
          by: String.t() | nil,
          commit: String.t()
        }

  @doc "The face's current `HEAD`, or nil: what `announce/3` reads the merged commits from."
  @spec head(Path.t()) :: String.t() | nil
  def head(dir) do
    case FaceGit.read(dir, ["rev-parse", "-q", "--verify", "HEAD"]) do
      {:ok, sha} -> if Regex.match?(@sha, sha), do: sha, else: nil
      _ -> nil
    end
  end

  @doc """
  Emits one `workshop.deposited` per deposit commit in `before..HEAD` of the face `dir` of `repo`.
  A nil `before` (an unborn face) or an unreadable history announces nothing. Never raises.
  """
  @spec announce(String.t(), Path.t(), String.t() | nil) :: :ok
  def announce(_repo, _dir, nil), do: :ok

  def announce(repo, dir, before) do
    Enum.each(since(dir, before), fn d ->
      _ =
        Fleet.EventRouter.Bus.safe_emit(
          :project,
          :"workshop.deposited",
          [
            correlation_id: d.commit,
            payload: %{
              "repo" => repo,
              "path" => d.path,
              "via" => d.via,
              "by" => d.by,
              "commit" => d.commit
            }
          ],
          context: "WorkshopDeposits: workshop.deposited (journal + wake, non-fatal)"
        )
    end)
  rescue
    e ->
      Logger.warning(
        "WorkshopDeposits: #{repo} — deposits not announced: #{Exception.message(e)}"
      )

      :ok
  end

  @doc "The deposit commits in `before..HEAD`, oldest first, each with the file it put under `ready-room/`."
  @spec since(Path.t(), String.t()) :: [deposit()]
  def since(dir, before) do
    format =
      "%H%x1f%(trailers:key=Deposit-Via,valueonly,separator=%x2C)%x1f" <>
        "%(trailers:key=Deposited-by,valueonly,separator=%x2C)%x1e"

    case FaceGit.read(dir, [
           "log",
           "--reverse",
           "--no-merges",
           "--format=" <> format,
           before <> "..HEAD"
         ]) do
      {:ok, out} ->
        out
        |> String.split("\x1e", trim: true)
        |> Enum.flat_map(&deposit(dir, &1))

      {:error, reason} ->
        Logger.warning(
          "WorkshopDeposits: history #{before}..HEAD unreadable in #{dir}: #{inspect(reason)}"
        )

        []
    end
  end

  defp deposit(dir, record) do
    with [sha, via, by] <- record |> String.trim() |> String.split("\x1f"),
         true <- Regex.match?(@sha, sha),
         via = String.trim(via),
         true <- Regex.match?(@via, via) do
      for path <- deposited_paths(dir, sha),
          do: %{path: path, via: via, by: login(by), commit: sha}
    else
      _ -> []
    end
  end

  defp deposited_paths(dir, sha) do
    case FaceGit.paths(dir, [
           "diff-tree",
           "--no-commit-id",
           "--name-only",
           "-r",
           "-z",
           sha,
           "--",
           @dir
         ]) do
      {:ok, paths} -> Enum.filter(paths, &String.starts_with?(&1, @dir))
      _ -> []
    end
  end

  defp login(by) do
    by = String.trim(by)
    if Regex.match?(@login, by), do: by, else: nil
  end
end
