defmodule Fleet.Workflow.ArchReworkInstruction do
  @moduledoc """
  The architect's instruction when it sends a PR back to its producer (`pr_rework`), as ops holds
  it: its word, archived by the system at the gesture (`Fleet.MCP.PodTools.Delegation.PrRework`),
  handed to the producer when the order is served (`Fleet.Pilot.StepDispatcher.ReviewLifecycle.
  ArchRework`) — workers never read the forge.

  Each order has its own file in the project's ops face, `Fleet.Layout.arch_rework_ref/3`, keyed
  as its marker on the PR thread: the marker says that an order exists and whether it left; the
  file says what it orders, read at the version the gesture committed. The order comment on the PR
  is a view for humans: editing it, or forging one, changes nothing a producer reads. An order
  whose marker has no version here is not an order the gesture gave.
  """

  alias Fleet.Layout
  alias Fleet.Workflow.Git
  alias Fleet.Workflow.OpsObjectSync

  @typedoc "One archived instruction: its text, the ops ref and the commit that holds it."
  @type entry :: %{text: String.t(), ref: String.t(), sha: String.t()}

  @typedoc "An order, as its marker keys it: the PR, its head's eight hex digits, the round."
  @type order :: {integer(), String.t(), pos_integer()}

  @doc "The project's ops face, under `opts[:ops_root]` (default `Fleet.Layout.ops_root/0`)."
  @spec work_dir(String.t(), keyword()) :: Path.t()
  def work_dir(repo, opts \\ []) when is_binary(repo),
    do: Path.join(Keyword.get(opts, :ops_root, Layout.ops_root()), Layout.project_name(repo))

  @doc """
  The instruction ops holds for order `round` on head `sha8` of PR `pr`: `{:ok, entry}` at the
  last version committed at its ref, `:none` when the face answers and holds none, or
  `{:error, reason}` — `{:ops_face_absent, dir}` when no git workspace stands at the face's path,
  any other reason when the face or the version does not answer.
  """
  @spec archived(String.t(), integer(), String.t(), pos_integer(), keyword()) ::
          {:ok, entry()} | :none | {:error, term()}
  def archived(repo, pr, sha8, round, opts \\ [])
      when is_binary(repo) and is_integer(pr) and is_binary(sha8) and is_integer(round) do
    dir = work_dir(repo, opts)
    ref = Layout.arch_rework_ref(pr, sha8, round)

    with :ok <- face(dir),
         {:ok, [sha | _]} <- last_version(dir, ref) do
      case Git.show(dir, sha, ref) do
        {:ok, text} -> {:ok, %{text: text, ref: ref, sha: sha}}
        {:error, reason} -> {:error, {:version_unreadable, sha, reason}}
      end
    else
      {:ok, []} -> :none
      {:error, _reason} = err -> err
    end
  end

  @doc """
  Commits `text`, word for word, as the instruction of order `round` on head `sha8` of PR `pr`:
  authored by `author_role` (`OpsObjectSync.author_role/2`), committed by the system. Options:
  `:ops_root`, `:commit_fun` (default `OpsObjectSync.commit_object/4`). Returns the archived
  entry.
  """
  @spec archive(String.t(), order(), String.t(), term(), keyword()) ::
          {:ok, entry()} | {:error, term()}
  def archive(repo, {pr, sha8, round}, text, author_role, opts \\ [])
      when is_binary(repo) and is_binary(text) do
    ref = Layout.arch_rework_ref(pr, sha8, round)
    commit = Keyword.get(opts, :commit_fun, &OpsObjectSync.commit_object/4)

    commit_opts = [label: "arch-rework", push: :ops, author_role: author_role]

    case commit.(work_dir(repo, opts), ref, text, commit_opts) do
      {:ok, sha, _push_state} -> {:ok, %{text: text, ref: ref, sha: sha}}
      {:error, _reason} = err -> err
    end
  end

  # A face with no commit yet holds no instruction.
  defp last_version(dir, ref) do
    case Git.commits_touching(dir, ref, 1) do
      {:ok, _shas} = ok -> ok
      {:error, _reason} = err -> if Git.unborn?(dir), do: {:ok, []}, else: err
    end
  end

  defp face(dir) do
    if File.dir?(dir) and File.exists?(Path.join(dir, ".git")),
      do: :ok,
      else: {:error, {:ops_face_absent, dir}}
  end
end
