defmodule Fleet.Spawner.Pod.TurnFlag do
  @moduledoc """
  Writes the `turn.flag` the pod's harness watches (`FileChanged` hook, `wake_hook.sh`).

  Every write uses distinct content so consecutive wakes are observable. Write failures are logged
  but return `:ok`; tmux kick and response deadline provide fallback where enabled by the profile.
  """

  require Logger

  @doc """
  Writes the flag when pod info contains a directory; otherwise does nothing.
  """
  @spec touch(map()) :: :ok
  def touch(%{pod_dir: pod_dir}) when is_binary(pod_dir), do: write(pod_dir)
  def touch(_info), do: :ok

  @doc """
  Writes a single-line informational wake message after the unique token.
  """
  @spec touch(map(), String.t()) :: :ok
  def touch(%{pod_dir: pod_dir}, message) when is_binary(pod_dir) and is_binary(message),
    do: write(pod_dir, message)

  def touch(_info, _message), do: :ok

  @doc """
  Writes a unique token and optional flattened message. Failures are logged and remain non-fatal.
  """
  @spec write(Path.t(), String.t() | nil) :: :ok
  def write(pod_dir, message \\ nil) when is_binary(pod_dir) do
    token =
      "#{System.system_time(:millisecond)}-#{System.unique_integer([:positive, :monotonic])}"

    content =
      case message do
        nil -> token
        msg -> token <> " " <> pending_turn(pod_dir) <> String.replace(msg, ~r/\s*\n\s*/, " ")
      end

    # The running pod writes its pod_dir: a link it plants as turn.flag is replaced, not followed.
    case Fleet.NoFollow.write(pod_dir, "turn.flag", content <> "\n") do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "TurnFlag: write #{pod_dir}: flag write failed (#{inspect(reason)}) — flag rail mute this wake; send-keys fallback + result_deadline take over"
        )

        :ok
    end
  rescue
    e ->
      Logger.warning(
        "TurnFlag: write #{pod_dir}: flag write exception (#{inspect(e)}) — flag rail mute this wake; send-keys fallback + result_deadline take over"
      )

      :ok
  end

  # One slot: an info written over a turn not yet delivered would erase it, and its delivery would
  # stop the wake fallback for a turn the agent never saw. The turn rides along, first. A turn
  # written over a pending info replaces it: an info is best-effort.
  defp pending_turn(pod_dir) do
    case Fleet.NoFollow.read(pod_dir, "turn.flag") do
      {:ok, cur} ->
        tok = String.trim(cur)

        if tok != "" and not String.contains?(tok, " ") and not delivered?(pod_dir),
          do: "ton tour — ",
          else: ""

      _ ->
        ""
    end
  end

  @doc """
  Whether non-empty `turn.flag` and `turn.flag.seen` match after trimming whitespace.
  wake_hook.sh records .seen as it delivers the wake: this acknowledges hook delivery, not an
  agent get_work_item response. An informational turn may need no pull; delivery stops redundant
  wake input anyway. Missing/unreadable files or mismatches return false, leaving fallback eligible.
  """
  @spec delivered?(Path.t()) :: boolean()
  def delivered?(pod_dir) when is_binary(pod_dir) do
    # Regular files only, never opened otherwise: the pod writes .seen, and a link or a FIFO it
    # planted would read a host file or block this process.
    case {Fleet.NoFollow.read(pod_dir, "turn.flag"),
          Fleet.NoFollow.read(pod_dir, "turn.flag.seen")} do
      {{:ok, f}, {:ok, s}} ->
        ft = String.trim(f)
        ft != "" and ft == String.trim(s)

      _ ->
        false
    end
  end

  def delivered?(_), do: false

  @doc """
  Removes turn.flag and turn.flag.seen at launch to prevent acknowledgements surviving a restart.
  Removal errors are ignored; returns `:ok`.
  """
  @spec reset(Path.t() | nil) :: :ok
  def reset(pod_dir) when is_binary(pod_dir) do
    _ = File.rm(Path.join(pod_dir, "turn.flag"))
    _ = File.rm(Path.join(pod_dir, "turn.flag.seen"))
    :ok
  end

  def reset(_), do: :ok
end
