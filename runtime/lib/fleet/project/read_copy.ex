defmodule Fleet.Project.ReadCopy do
  @moduledoc """
  What a READ copy laid in a project's workshop face is made of, whatever it is a copy of: a staging
  directory that ignores itself from its creation, a tar archive measured before it is unpacked,
  every symbolic link removed, every piece of instruction material (`Fleet.HarnessMaterial`) renamed
  `<name><suffix>`, a size bound, and the copy moved in place of the previous one.

  The copy is data, never doctrine and never a way out: an agent reading a file beside a `CLAUDE.md`
  would load it, and a link reads elsewhere. The `.gitignore` (`*`) keeps the copy out of the
  workshop face's own history: neither `git status` nor `workshop_publish` sees it.

  Shared by `Fleet.Project.UpstreamSnapshot` (a ref of the upstream) and
  `Fleet.Project.ExplorationSnapshot` (the kept branch of a closed exploration).
  """

  alias Fleet.Credentials.Shell

  @max_bytes 500 * 1_000_000

  @doc "The bound of a copy, in bytes: its archive, then its unpacked files."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  Creates the staging directory `staging` and makes it ignore itself before anything lands in it:
  a `git add -A` in the face during the take stages nothing.
  """
  @spec open_staging(Path.t()) :: :ok
  def open_staging(staging) do
    File.mkdir_p!(staging)
    File.write!(Path.join(staging, ".gitignore"), "*\n")
  end

  @doc """
  Unpacks the tar archive `tar` into `staging`, once its size is within `max_bytes`. Refusals:
  `{:snapshot_too_large, bytes}`, `{:extract_failed, code, output}`, `{:extract_failed, reason}`.
  """
  @spec unpack(Path.t(), Path.t(), pos_integer(), pos_integer()) :: :ok | {:error, term()}
  def unpack(tar, staging, max_bytes, timeout_ms) do
    with :ok <- within_bound(File.stat!(tar).size, max_bytes) do
      case Shell.run("tar", ["-xf", tar, "-C", staging, "--no-same-owner"],
             timeout_ms: timeout_ms
           ) do
        {:ok, {_, 0}} -> :ok
        {:ok, {out, code}} -> {:error, {:extract_failed, code, String.slice(out, 0, 300)}}
        {:error, reason} -> {:error, {:extract_failed, reason}}
      end
    end
  end

  @doc """
  Every symbolic link under `root` removed, then every piece of instruction material renamed
  `<name><suffix>`: `{:ok, links_removed, quarantined}`, both relative to `root` and sorted.
  """
  @spec disarm(Path.t(), String.t()) ::
          {:ok, [String.t()], [String.t()]} | {:error, {:quarantine_failed, term()}}
  def disarm(root, suffix) do
    {:ok, links} = remove_links(root)

    with {:ok, quarantined} <- quarantine(root, suffix), do: {:ok, links, quarantined}
  end

  @doc "Every symbolic link under `root` removed: the copy is read in place, and a link reads elsewhere."
  @spec remove_links(Path.t()) :: {:ok, [String.t()]}
  def remove_links(root) do
    links = root |> walk() |> Enum.filter(&link?/1)
    Enum.each(links, &File.rm!/1)
    {:ok, Enum.map(links, &Path.relative_to(&1, root))}
  end

  @doc "Every piece of instruction material under `root` renamed `<name><suffix>`."
  @spec quarantine(Path.t(), String.t()) ::
          {:ok, [String.t()]} | {:error, {:quarantine_failed, term()}}
  def quarantine(root, suffix) do
    case Fleet.HarnessMaterial.find(root) do
      {:ok, found} ->
        moved =
          found
          |> Enum.map(fn {_kind, path} -> path end)
          # deepest first: a CLAUDE.md inside a .claude/ moves with its directory
          |> Enum.sort_by(&(-length(Path.split(&1))))
          |> Enum.filter(&File.exists?/1)
          |> Enum.map(fn path ->
            :ok = File.rename(path, path <> suffix)
            Path.relative_to(path, root)
          end)

        {:ok, Enum.sort(moved)}

      {:error, reason} ->
        {:error, {:quarantine_failed, reason}}
    end
  end

  @doc "The regular files under `root`: `{:ok, count, bytes}`."
  @spec measure(Path.t()) :: {:ok, non_neg_integer(), non_neg_integer()}
  def measure(root) do
    files = root |> walk() |> Enum.filter(&File.regular?/1)
    {:ok, length(files), files |> Enum.map(&File.stat!(&1).size) |> Enum.sum()}
  end

  @doc "`{:error, {:snapshot_too_large, bytes}}` past `max_bytes`."
  @spec within_bound(non_neg_integer(), pos_integer()) ::
          :ok | {:error, {:snapshot_too_large, non_neg_integer()}}
  def within_bound(bytes, max_bytes) when bytes > max_bytes,
    do: {:error, {:snapshot_too_large, bytes}}

  def within_bound(_bytes, _max_bytes), do: :ok

  @doc """
  Moves the finished `staging` to `dest`, in place of any previous copy there: true when one was
  replaced. Nothing else in the face is touched.
  """
  @spec land(Path.t(), Path.t()) :: boolean()
  def land(staging, dest) do
    replaced = File.exists?(dest)
    _ = File.rm_rf(dest)
    File.mkdir_p!(Path.dirname(dest))
    :ok = File.rename(staging, dest)
    replaced
  end

  @doc "A list of paths as the provenance note says it."
  @spec listed([String.t()]) :: String.t()
  def listed([]), do: "aucun"
  def listed(paths), do: Enum.map_join(paths, ", ", &"`#{&1}`")

  defp link?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  # Every path under root, links included and never followed.
  defp walk(root) do
    case File.ls(root) do
      {:ok, names} -> Enum.flat_map(names, &walk_entry(Path.join(root, &1)))
      {:error, _} -> []
    end
  end

  defp walk_entry(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> [path | walk(path)]
      _ -> [path]
    end
  end
end
