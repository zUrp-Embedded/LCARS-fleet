defmodule Fleet.Spawner.Pod.Fs do
  @moduledoc """
  Non-raising filesystem writes for pod provisioning, under the pod's own directory.

  The pod writes its pod_dir, and a pod_dir outlives its pod (the identifier comes back): what a
  previous run left there must never carry the engine's next write elsewhere. Every write and
  directory goes through `Fleet.NoFollow`, relative to `root` (the pod_dir): no link is followed,
  a link at a target is replaced. The pod_dir itself is made under the engine's pods directory,
  which no pod writes (`make_root/1`).

  Failures retain the operation, path and filesystem reason so callers can enter their normal
  failed transition instead of crashing the pod process.
  """

  @doc "Creates the pod_dir itself and returns a contextual `:mkdir_failed` error."
  @spec make_root(Path.t()) :: :ok | {:error, {:mkdir_failed, Path.t(), term()}}
  def make_root(root) do
    case File.mkdir_p(root) do
      :ok -> :ok
      {:error, reason} -> {:error, {:mkdir_failed, root, reason}}
    end
  end

  @doc "Creates `path`, a directory under `root`, level by level, never through a link."
  @spec safe_mkdir_p(Path.t(), Path.t()) :: :ok | {:error, {:mkdir_failed, Path.t(), term()}}
  def safe_mkdir_p(root, path) do
    with {:ok, rel} <- relative(root, path),
         :ok <- Fleet.NoFollow.ensure_dir(root, rel) do
      :ok
    else
      {:error, reason} -> {:error, {:mkdir_failed, path, reason}}
    end
  end

  @doc """
  Writes `path`, a file under `root`, never through a link. Options: `:mode`. Returns a
  contextual `:write_failed` error.
  """
  @spec safe_write(Path.t(), Path.t(), iodata(), keyword()) ::
          :ok | {:error, {:write_failed, Path.t(), term()}}
  def safe_write(root, path, content, opts \\ []) do
    with {:ok, rel} <- relative(root, path),
         :ok <- Fleet.NoFollow.write(root, rel, content, opts) do
      :ok
    else
      {:error, reason} -> {:error, {:write_failed, path, reason}}
    end
  end

  defp relative(root, path) do
    case Path.relative_to(path, root) do
      ^path -> {:error, {:outside_root, root}}
      rel -> {:ok, rel}
    end
  end
end
