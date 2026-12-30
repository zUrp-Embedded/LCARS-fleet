defmodule Fleet.NoFollow do
  use Boundary, deps: [], exports: []

  @moduledoc """
  The engine's file writes and reads under a directory a pod writes (its `pod_dir`), never through
  a link the pod planted there. A pod directory outlives its pod: its identifier comes back, and
  what a previous run left in it (a link named `turn.flag`, `CLAUDE.md`, `.lcars`) would otherwise
  send the engine's next write to a file of the human.

  - `write/4` checks every directory from `root` down (lstat: a real directory, created one level
    at a time when missing, never through a link), writes a temporary file of a fresh name, opened
    exclusively (a name planted meanwhile fails the open instead of being followed), then renames
    it over the target: a link at the target is replaced, never followed. A regular file rewritten
    keeps its permissions; a temporary left by a crash between write and rename is named
    `.lcars-new-*`.
  - `write_in_place/3` writes the target's own inode, for a file mounted into the running pod (a
    rename would leave the pod reading the old one): an existing regular file only, checked with
    lstat. It holds only where the pod cannot replace the target meanwhile (a mount point).
  - `read/2` reads a regular file only, checked with lstat.
  - `ensure_dir/2` makes every level a real directory; `fresh_dir/2` removes what stands at a path
    (a link is removed, never followed) and makes a real, empty directory there.

  `root` itself must be a real directory. The paths are relative to it, without `..`. A check and
  the operation after it are two steps: a pod RUNNING in `root` could swap a directory between
  them; the writes that run while the pod lives go to `root` itself (nothing to swap above them)
  or to a mount point.
  """

  @doc "Writes `content` at `rel` under `root`. Options: `:mode` (octal permissions)."
  @spec write(Path.t(), Path.t(), iodata(), keyword()) :: :ok | {:error, term()}
  def write(root, rel, content, opts \\ []) do
    with {:ok, target} <- target(root, rel),
         :ok <- dirs(root, Path.dirname(rel)) do
      replace(target, content, Keyword.get_lazy(opts, :mode, fn -> kept_mode(target) end))
    end
  end

  # A regular file rewritten keeps its permissions (an executable stays one), as File.write on it
  # did; anything else takes the new file's.
  defp kept_mode(target) do
    case File.lstat(target) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o7777)
      _ -> nil
    end
  end

  @doc """
  Writes `content` into the regular file at `rel` under `root`, in place. The file must exist:
  what is written in place is a mount point made beforehand, never created here.
  """
  @spec write_in_place(Path.t(), Path.t(), iodata()) :: :ok | {:error, term()}
  def write_in_place(root, rel, content) do
    with {:ok, target} <- target(root, rel),
         :ok <- link_free(root, Path.dirname(rel)) do
      case File.lstat(target) do
        {:ok, %File.Stat{type: :regular}} -> File.write(target, content)
        {:ok, %File.Stat{type: type}} -> {:error, {:not_a_regular_file, target, type}}
        {:error, _} = err -> err
      end
    end
  end

  @doc "Reads the regular file at `rel` under `root`."
  @spec read(Path.t(), Path.t()) :: {:ok, binary()} | {:error, term()}
  def read(root, rel) do
    with {:ok, target} <- target(root, rel),
         :ok <- link_free(root, Path.dirname(rel)) do
      case File.lstat(target) do
        {:ok, %File.Stat{type: :regular}} -> File.read(target)
        {:ok, %File.Stat{type: type}} -> {:error, {:not_a_regular_file, target, type}}
        {:error, _} = err -> err
      end
    end
  end

  @doc "Makes every level of `rel` under `root` a real directory (kept when it already is one)."
  @spec ensure_dir(Path.t(), Path.t()) :: :ok | {:error, term()}
  def ensure_dir(root, rel) do
    with {:ok, _target} <- target(root, rel), do: dirs(root, rel)
  end

  @doc "Makes `rel` under `root` a new, empty, real directory. Returns its path."
  @spec fresh_dir(Path.t(), Path.t()) :: {:ok, Path.t()} | {:error, term()}
  def fresh_dir(root, rel) do
    with {:ok, target} <- target(root, rel),
         :ok <- dirs(root, Path.dirname(rel)),
         {:ok, _} <- File.rm_rf(target),
         :ok <- File.mkdir(target),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(target) do
      {:ok, target}
    else
      {:error, reason, path} -> {:error, {reason, path}}
      {:ok, %File.Stat{type: type}} -> {:error, {:not_a_directory, rel, type}}
      {:error, _} = err -> err
    end
  end

  defp target(root, rel) do
    cond do
      not plain_relative?(rel) -> {:error, {:unsafe_path, rel}}
      not real_dir?(root) -> {:error, {:not_a_directory, root}}
      true -> {:ok, Path.join(root, rel)}
    end
  end

  defp plain_relative?(rel) do
    Path.type(rel) == :relative and rel != "" and
      Enum.all?(Path.split(rel), &plain_part?/1)
  end

  defp plain_part?(".."), do: false
  defp plain_part?(_part), do: true

  # Each level: a real directory, or made one when missing; a link, or anything else, refused.
  defp dirs(root, rel_dir) do
    rel_dir
    |> components()
    |> Enum.reduce_while({:ok, root}, fn part, {:ok, dir} -> level(Path.join(dir, part)) end)
    |> case do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  defp level(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> {:cont, {:ok, path}}
      {:error, :enoent} -> made(path)
      {:ok, %File.Stat{type: type}} -> {:halt, {:error, {:not_a_directory, path, type}}}
      {:error, reason} -> {:halt, {:error, {reason, path}}}
    end
  end

  defp made(path) do
    with :ok <- File.mkdir(path), true <- real_dir?(path) do
      {:cont, {:ok, path}}
    else
      _ -> {:halt, {:error, {:not_a_directory, path, :unmade}}}
    end
  end

  defp link_free(root, rel_dir) do
    rel_dir
    |> components()
    |> Enum.reduce_while({:ok, root}, fn part, {:ok, dir} ->
      existing_level(Path.join(dir, part))
    end)
    |> case do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  # A level missing is a file missing (`:enoent`), as for File.read; a link, never descended.
  defp existing_level(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> {:cont, {:ok, path}}
      {:error, :enoent} -> {:halt, {:error, :enoent}}
      {:ok, %File.Stat{type: type}} -> {:halt, {:error, {:not_a_directory, path, type}}}
      {:error, reason} -> {:halt, {:error, {reason, path}}}
    end
  end

  defp components("."), do: []
  defp components(rel_dir), do: Path.split(rel_dir)

  defp real_dir?(path), do: match?({:ok, %File.Stat{type: :directory}}, File.lstat(path))

  defp replace(target, content, mode) do
    temp = Path.join(Path.dirname(target), ".lcars-new-" <> random())

    with :ok <- File.write(temp, content, [:exclusive]),
         :ok <- chmod(temp, mode),
         :ok <- File.rename(temp, target) do
      :ok
    else
      {:error, _} = err ->
        _ = File.rm(temp)
        err
    end
  end

  defp chmod(_path, nil), do: :ok
  defp chmod(path, mode), do: File.chmod(path, mode)

  defp random, do: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
end
