defmodule Fleet.HarnessMaterial do
  use Boundary, deps: [], exports: []

  @moduledoc """
  Finds the agent-harness instruction material in a tree a repository provides: `.claude`
  entries (directories or symlinks), `CLAUDE.md` and `CLAUDE.local.md` files, at any depth, Git
  internals left alone.

  The tree is untrusted, so the walk reads each entry with lstat and NEVER enters a symlink: a
  repository can carry a link to a directory elsewhere (the human's home, `/`), and following it
  would make the caller read or remove what lies there, or loop forever. A name that is not valid
  UTF-8 is still seen (raw listing), so it cannot hide material. The walk fails closed: an entry
  that cannot be listed or examined is an error, except one that vanished meanwhile.

  Callers decide what to do with each kind (onboarding refuses or scans them). The workspace
  gesture removes the same kinds inside its sandbox (`bin/workspace_provision.sh`, `sanitize`):
  the two lists move together. A found path is never under a symlink at the time of the walk; a
  caller that acts on it later re-checks, the tree may have changed since.
  """

  @type kind :: :claude_dir | :claude_md | :claude_local_md
  @type found :: {kind(), Path.t()}

  @doc """
  Returns every harness entry under `root`, sorted, or the first entry the walk could not read.
  """
  @spec find(Path.t()) :: {:ok, [found()]} | {:error, {:walk, Path.t(), term()}}
  def find(root) when is_binary(root) do
    with {:ok, found} <- walk(root, []), do: {:ok, Enum.sort_by(found, &elem(&1, 1))}
  end

  @doc """
  True when `path` is strictly under `root` and no component of it below `root` is a symlink right
  now (the last one included). A caller about to remove a found path re-checks it: the tree may
  have changed since the walk.
  """
  @spec no_symlink_below?(Path.t(), Path.t()) :: boolean()
  def no_symlink_below?(root, path) when is_binary(root) and is_binary(path) do
    String.starts_with?(path, root <> "/") and
      path
      |> Path.relative_to(root)
      |> Path.split()
      |> Enum.scan(root, &Path.join(&2, &1))
      |> Enum.all?(&(not match?({:ok, %File.Stat{type: :symlink}}, File.lstat(&1))))
  end

  defp walk(dir, acc) do
    case :file.list_dir_all(dir) do
      {:ok, names} -> Enum.reduce_while(names, {:ok, acc}, &visit_name(dir, &1, &2))
      {:error, :enoent} -> {:ok, acc}
      {:error, reason} -> {:error, {:walk, dir, reason}}
    end
  end

  defp visit_name(dir, name, {:ok, acc}) do
    name = name_binary(name)

    case visit(Path.join(dir, name), name, acc) do
      {:ok, _} = ok -> {:cont, ok}
      {:error, _} = err -> {:halt, err}
    end
  end

  # Raw names that are not valid UTF-8 come back as binaries; decodable ones as charlists.
  defp name_binary(name) when is_binary(name), do: name
  defp name_binary(name), do: List.to_string(name)

  defp visit(_path, ".git", acc), do: {:ok, acc}

  defp visit(path, name, acc) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: type}} -> classify(path, name, type, acc)
      {:error, :enoent} -> {:ok, acc}
      {:error, reason} -> {:error, {:walk, path, reason}}
    end
  end

  defp classify(path, ".claude", :directory, acc), do: {:ok, [{:claude_dir, path} | acc]}
  defp classify(path, ".claude", :symlink, acc), do: {:ok, [{:claude_dir, path} | acc]}
  defp classify(path, "CLAUDE.md", _type, acc), do: {:ok, [{:claude_md, path} | acc]}
  defp classify(path, "CLAUDE.local.md", _type, acc), do: {:ok, [{:claude_local_md, path} | acc]}
  defp classify(path, _name, :directory, acc), do: walk(path, acc)
  defp classify(_path, _name, _type, acc), do: {:ok, acc}
end
