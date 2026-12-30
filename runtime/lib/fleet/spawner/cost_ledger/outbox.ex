defmodule Fleet.Spawner.CostLedger.Outbox do
  @moduledoc """
  The session cost records composed and not yet written in `ops`: one file per record, at
  `<root>/outbox/<org>/<repo>/<ref>`, holding exactly the bytes to commit at `<ref>` in that project's
  `ops` face. Composing a record again for the same segment replaces its file: only the last one is
  ever written.

  The root lives beside the fleet's per-human state, outside every pod directory and pod state
  directory: neither of the two erasers of a terminal pod (`StateFs.rm_terminal_artifacts/3`,
  `StateFs.clear_terminal_snapshot/3`) touches it, and it survives a restart of the runtime.

  The writer (`Fleet.Workflow.SessionCostWriter`) CLAIMS a file before writing it — an atomic rename
  to `<file>.inflight` —, removes the claim once the record is pushed, and otherwise puts it back
  unless a newer composition of the same segment took its place in between (a hard link, which never
  replaces an existing file). A claim left by a crash goes back the same way at the writer's next
  pass.
  """

  require Logger

  @inflight ".inflight"

  @type entry :: %{project: String.t(), ref: String.t(), path: Path.t()}

  @doc "Directory of `project`'s pending records under `root`."
  @spec project_dir(Path.t(), String.t()) :: Path.t()
  def project_dir(root, project), do: Path.join([root, "outbox" | String.split(project, "/")])

  @doc "Replaces (atomically) the pending record of `project` at `ref` with `content`."
  @spec put(Path.t(), String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def put(root, project, ref, content) do
    path = Path.join(project_dir(root, project), ref)
    tmp = "#{path}.tmp-#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, content, [:sync]),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      error ->
        _ = File.rm(tmp)
        error
    end
  end

  @doc "The pending records under `root`, oldest first."
  @spec entries(Path.t()) :: [entry()]
  def entries(root) do
    base = Path.join(root, "outbox")

    [base, "*", "*", "metrics", "sessions", "*", "*", "*.json"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.flat_map(&entry(&1, base))
    |> Enum.sort_by(&mtime(&1.path))
  end

  defp entry(path, base) do
    case path |> Path.relative_to(base) |> Path.split() do
      [org, repo | ref] when ref != [] ->
        if Fleet.Slug.link_free_under?(path, base),
          do: [%{project: "#{org}/#{repo}", ref: Path.join(ref), path: path}],
          else: []

      _ ->
        []
    end
  end

  @doc """
  The segment numbers already pending under `dir_ref` (`metrics/sessions/<h>@<m>/<pod_id>`) of
  `project` for `session_id`, claimed ones included.
  """
  @spec segments(Path.t(), String.t(), String.t(), String.t()) :: [pos_integer()]
  def segments(root, project, dir_ref, session_id) do
    root
    |> project_dir(project)
    |> Path.join(dir_ref)
    |> File.ls()
    |> case do
      {:ok, names} -> Enum.flat_map(names, &segment_of(&1, session_id))
      _ -> []
    end
  end

  @doc """
  The segment number of a record file name `<session_id>-<n>.json` (or its claim), or nothing.
  """
  @spec segment_of(String.t(), String.t()) :: [pos_integer()]
  def segment_of(name, session_id) do
    prefix = session_id <> "-"

    with true <- String.starts_with?(name, prefix),
         rest = binary_part(name, byte_size(prefix), byte_size(name) - byte_size(prefix)),
         {n, suffix} when n > 0 and suffix in [".json", ".json.inflight"] <-
           Integer.parse(rest) do
      [n]
    else
      _ -> []
    end
  end

  @doc "Claims a pending record: `{:ok, claim, content}`, or `:gone` when it is no longer there."
  @spec claim(Path.t()) :: {:ok, Path.t(), String.t()} | :gone
  def claim(path) do
    claim = path <> @inflight

    with :ok <- File.rename(path, claim),
         {:ok, content} <- File.read(claim) do
      {:ok, claim, content}
    else
      _ -> :gone
    end
  end

  @doc "The claimed record is written: its claim goes."
  @spec done(Path.t()) :: :ok
  def done(claim) do
    _ = File.rm(claim)
    :ok
  end

  @doc """
  The claimed record was not written: it goes back to pending, unless a newer composition of the
  same segment is pending already — that one replaces it.
  """
  @spec release(Path.t()) :: :ok
  def release(claim) do
    path = String.replace_suffix(claim, @inflight, "")

    case File.ln(claim, path) do
      ok when ok in [:ok, {:error, :eexist}] ->
        _ = File.rm(claim)
        :ok

      {:error, reason} ->
        Logger.warning(
          "CostLedger: claim #{claim} not put back (#{inspect(reason)}) — kept as a claim, " <>
            "retried at the next pass"
        )
    end
  end

  @doc "Puts back every claim a previous writer left (a crash between claim and outcome)."
  @spec recover(Path.t()) :: :ok
  def recover(root) do
    [root, "outbox", "*", "*", "metrics", "sessions", "*", "*", "*.json" <> @inflight]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.each(&release/1)
  end

  defp mtime(path) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{mtime: m}} -> m
      _ -> 0
    end
  end
end
