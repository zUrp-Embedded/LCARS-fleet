defmodule Fleet.Workflow.ProducerWord do
  @moduledoc """
  A producer's word to the judges and the architect, as ops holds it: the `summary` of its
  `submit_result` (`:note`, its delivery note) and the `summary` of a `blocked` (`:block`, its
  reason for blocking). The system archives each, word for word, before showing it on the ticket
  (`Fleet.Pilot.StepRunCompleter.Emissions`, `Fleet.Pilot.StepRunConsumer.TerminalEscalation`):
  authored by the producer's account, committed by the system — workers never read the forge.

  Each kind is ONE file per ticket and producer role (`Fleet.Layout.producer_note_ref/2`,
  `Fleet.Layout.producer_block_ref/2`), one version per word: the last version is the latest, read
  at the commit that holds it (`Fleet.Pilot.ProducerNote` hands a PR juror the latest note). The
  comment on the ticket is a view for humans: editing it, or posting one that imitates it, changes
  nothing a worker reads.
  """

  alias Fleet.Layout
  alias Fleet.Workflow.Git
  alias Fleet.Workflow.OpsObjectSync

  @typedoc "What the producer said: its delivery note, or its reason for blocking."
  @type kind :: :note | :block

  @typedoc "One archived word: its text, the ops ref and the commit that holds it."
  @type entry :: %{text: String.t(), ref: String.t(), sha: String.t()}

  @doc "The project's ops face, under `opts[:ops_root]` (default `Fleet.Layout.ops_root/0`)."
  @spec work_dir(String.t(), keyword()) :: Path.t()
  def work_dir(repo, opts \\ []) when is_binary(repo),
    do: Path.join(Keyword.get(opts, :ops_root, Layout.ops_root()), Layout.project_name(repo))

  @doc "The ops ref of `kind` for producer `role` on ticket `n`."
  @spec ref(kind(), integer(), String.t()) :: String.t()
  def ref(:note, n, role), do: Layout.producer_note_ref(n, role)
  def ref(:block, n, role), do: Layout.producer_block_ref(n, role)

  @doc """
  Commits `text`, word for word, as producer `role`'s `kind` on ticket `n` of `repo`: authored by
  the role's account (`OpsObjectSync.author_role/2` — a role that does not resolve archives under
  the system, said in the log), committed by the system. Options: `:ops_root`, `:commit_fun`
  (default `OpsObjectSync.commit_object/4`). Returns the archived entry.
  """
  @spec archive(String.t(), kind(), integer(), String.t(), String.t(), keyword()) ::
          {:ok, entry()} | {:error, term()}
  def archive(repo, kind, n, role, text, opts \\ [])
      when is_binary(repo) and kind in [:note, :block] and is_integer(n) and is_binary(role) and
             is_binary(text) do
    ref = ref(kind, n, role)
    commit = Keyword.get(opts, :commit_fun, &OpsObjectSync.commit_object/4)

    commit_opts = [
      label: label(kind),
      push: :ops,
      author_role: OpsObjectSync.author_role(repo, role)
    ]

    case commit.(work_dir(repo, opts), ref, text, commit_opts) do
      {:ok, sha, _push_state} -> {:ok, %{text: text, ref: ref, sha: sha}}
      {:error, _reason} = err -> err
    end
  end

  @doc """
  The latest `kind` of producer `role` on ticket `n`: `{:ok, entry}` at the last version committed
  at its ref, `:none` when the face answers and holds none, or `{:error, reason}` —
  `{:ops_face_absent, dir}` when no git workspace stands at the face's path, any other reason when
  the face or the version does not answer.
  """
  @spec latest(String.t(), kind(), integer(), String.t(), keyword()) ::
          {:ok, entry()} | :none | {:error, term()}
  def latest(repo, kind, n, role, opts \\ [])
      when is_binary(repo) and kind in [:note, :block] and is_integer(n) and is_binary(role) do
    dir = work_dir(repo, opts)
    ref = ref(kind, n, role)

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

  @doc "The citation of an archived entry, as a view shows it: `` `<ref> @ <commit>` ``."
  @spec citation(entry()) :: String.t()
  def citation(%{ref: ref, sha: sha}), do: "`#{ref} @ #{sha}`"

  defp label(:note), do: "producer-note"
  defp label(:block), do: "producer-block"

  # A face with no commit yet holds no word.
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
