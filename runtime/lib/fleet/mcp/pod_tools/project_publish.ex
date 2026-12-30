defmodule Fleet.MCP.PodTools.ProjectPublish do
  @moduledoc """
  Worker body for project_publish tasks under Fleet.MCP.PublishTaskSupervisor.
  The caller enqueues work so the fetch, scan and push do not block its tool turn.

  ONE gesture publishes, for the human and for the runtime: this worker runs
  `lcars publish run <owner/name> [--tag T] [--titre X]`, the human's own door, by the console's
  path and environment (`Delegation.Console.run_cli/2`). It publishes the tree of the code face as
  ONE new commit on top of the public head, fast-forward, never forced; with a tag, the version —
  tag and release. Agents publish: the human does not have to. The binding (`~/.lcars/publish/<owner__name>.json`,
  written by `lcars publish link`) and every refusal are the CLI's; the forge token is asked from
  Authority by the CLI itself, external authentication stays with the forge's authenticated CLI.

  Reports done/failed through the lossy Bus, including the requester, and keeps the last
  outcome per project (`info/1`, the `publish_info` tool). Returned failures and rescued
  exceptions become failed events; throws and exits are not caught, and publication is not
  rolled back by a reporting failure.
  """

  require Logger
  alias Fleet.EventRouter.Bus
  alias Fleet.MCP.PodTools.Delegation.Console

  # Wall deadline: a fetch of the code face and of the public base, the secret scan of what changes,
  # one push. Shell.run kills the whole process-group at the deadline.
  @publish_timeout_ms 15 * 60 * 1000

  @doc """
  Runs a linked publication — a version when `version` names a `tag` (and a `title`) — and reports
  its outcome through the Bus, returning :ok on handled paths. Rescues exceptions.
  """
  @spec run(String.t(), String.t() | nil, map()) :: :ok
  def run(repo, requester \\ nil, version \\ %{}) when is_binary(repo) do
    case do_run(repo, version) do
      {:ok, url} ->
        Logger.info("ProjectPublish: #{repo} -> #{outcome_log(url)}")
        payload = %{"repo" => repo, "url" => url, "requester_pod_id" => requester}

        record_last(repo, "done", payload)
        safe_emit(:"project_publish.done", payload, repo)

      {:error, reason} ->
        {cat, detail} = Fleet.Event.reason_fields(reason)
        Logger.warning("ProjectPublish: #{repo} FAILED — #{detail}")

        payload = %{
          "repo" => repo,
          "reason" => cat,
          "reason_detail" => detail,
          "requester_pod_id" => requester
        }

        record_last(repo, "failed", payload)
        safe_emit(:"project_publish.failed", payload, repo)
    end

    :ok
  rescue
    e ->
      Logger.error("ProjectPublish: #{repo} RAISED — #{Exception.message(e)}")

      payload = %{
        "repo" => repo,
        "reason" => "raised",
        "reason_detail" => Exception.message(e),
        "requester_pod_id" => requester
      }

      record_last(repo, "failed", payload)
      safe_emit(:"project_publish.failed", payload, repo)

      :ok
  end

  # ⚠ LE DERNIER RESULTAT SE GARDE, IL NE SE DEVINE PAS AU BUS. Starfleet relancait une publication
  # a l'aveugle : le resultat ne lui arrive que par un evenement lossy et un `turn.flag` a un seul emplacement, et rien ne lui disait ce que la precedente avait donne (beta, 2026-10-03). Un fichier par
  # projet, a cote des liaisons, dans un dossier cache que leurs listages ne voient pas.
  defp record_last(repo, outcome, payload) do
    dir = last_dir()
    path = last_path(repo)

    entry =
      payload
      |> Map.drop(["requester_pod_id"])
      |> Map.merge(%{"outcome" => outcome, "at" => DateTime.to_iso8601(DateTime.utc_now())})

    # The bindings' directory is the human's alone (0700, `lcars publish link`): so is this one.
    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(Path.dirname(dir), 0o700),
         :ok <- File.chmod(dir, 0o700),
         :ok <- File.write(path <> ".tmp", Jason.encode!(entry)),
         :ok <- File.chmod(path <> ".tmp", 0o600),
         :ok <- File.rename(path <> ".tmp", path) do
      :ok
    else
      {:error, why} ->
        Logger.warning("ProjectPublish: #{repo} outcome NOT recorded (#{inspect(why)})")
    end
  end

  defp last_dir, do: Path.join([System.user_home!(), ".lcars", "publish", ".last"])

  @doc "Where `run/2` keeps a project's last publication outcome."
  @spec last_path(String.t()) :: Path.t()
  def last_path(repo) when is_binary(repo),
    do: Path.join(last_dir(), binding_key(repo) <> ".json")

  @binding_fields ~w(host dest_host dest_repo base signe publish_name publish_email identity_source)

  @doc """
  What `publish_info` answers about a project: its binding as the human wrote it (destination,
  base, signature, public identity — no secret lives there) and the last publication's outcome kept
  by `run/2`. Unlinked is `"linked" => false`; an unreadable binding is said, never skipped.
  """
  @spec info(String.t()) :: map()
  def info(repo) when is_binary(repo) do
    binding =
      case File.read(binding_path(repo)) do
        {:ok, raw} ->
          case Jason.decode(raw) do
            {:ok, %{} = map} ->
              %{"linked" => true, "binding" => Map.take(map, @binding_fields)}

            _ ->
              %{"linked" => true, "binding_error" => "unreadable"}
          end

        {:error, :enoent} ->
          %{"linked" => false}

        {:error, why} ->
          %{"linked" => true, "binding_error" => inspect(why)}
      end

    last =
      with {:ok, raw} <- File.read(last_path(repo)),
           {:ok, %{} = map} <- Jason.decode(raw) do
        map
      else
        _ -> nil
      end

    Map.merge(binding, %{"repo" => repo, "last" => last})
  end

  @doc """
  Org-qualified binding filename key: owner/name becomes owner__name.
  Must match bin/lcars's encoding (`${repo//\\//__}`) so reads find the written binding.
  """
  @spec binding_key(String.t()) :: String.t()
  def binding_key(repo) when is_binary(repo), do: String.replace(repo, "/", "__")

  defp binding_path(repo),
    do: Path.join([System.user_home!(), ".lcars", "publish", binding_key(repo) <> ".json"])

  @doc """
  Refuses, before any work is queued, a binding that cannot publish: one without a public identity
  (an agent wrote it, before linking became the human's alone; `lcars publish link` freezes the
  human's). The caller learns it synchronously rather than from a failed event. An absent or
  unreadable binding is left to the gesture, which names it.
  """
  @spec check_publishable(String.t()) :: :ok | {:error, term()}
  def check_publishable(repo) when is_binary(repo) do
    with {:ok, raw} <- File.read(binding_path(repo)),
         {:ok, map} when is_map(map) <- Jason.decode(raw) do
      has_identity(map, repo)
    else
      _ -> :ok
    end
  end

  defp has_identity(binding, repo) do
    if human_binding?(binding),
      do: :ok,
      else: {:error, {:binding_without_identity, binding_key(repo)}}
  end

  @doc """
  Whether a binding was made by the human: `lcars publish link` freezes a public identity in it,
  one an agent wrote, before linking became the human's alone, has none. Only the human's can
  publish.
  """
  @spec human_binding?(map()) :: boolean()
  def human_binding?(%{"publish_email" => email}) when is_binary(email) and email != "", do: true
  def human_binding?(binding) when is_map(binding), do: false

  @doc """
  Whether a binding OTHER than `repo`'s targets `dest_host`/`dest_repo` (compared without case) —
  or could: an unreadable binding file, or an unlistable directory, counts as one (fail-closed). A
  destination receives from one project.
  """
  @spec destination_elsewhere?(String.t(), String.t(), String.t()) :: boolean()
  def destination_elsewhere?(repo, dest_host, dest_repo) do
    dir = Path.join([System.user_home!(), ".lcars", "publish"])
    own = binding_key(repo) <> ".json"

    case File.ls(dir) do
      {:ok, names} ->
        Enum.any?(names, fn name ->
          name != own and String.ends_with?(name, ".json") and
            toward?(Path.join(dir, name), dest_host, dest_repo)
        end)

      {:error, :enoent} ->
        false

      # A directory that cannot be listed may hold a binding toward this destination.
      {:error, _} ->
        true
    end
  end

  # Destinations compare WITHOUT case (GitHub and GitLab names are case-insensitive). A binding
  # file that cannot be read may target any destination: fail-closed, true.
  defp toward?(path, dest_host, dest_repo) do
    with {:ok, raw} <- File.read(path),
         {:ok, map} when is_map(map) <- Jason.decode(raw) do
      String.downcase(to_string(Map.get(map, "dest_host", ""))) == String.downcase(dest_host) and
        String.downcase(to_string(Map.get(map, "dest_repo", ""))) == String.downcase(dest_repo)
    else
      _ -> true
    end
  end

  # The human's CLI by the console's own path and environment (`Console.run_cli/2`): one way to
  # start `lcars` from the BEAM, without the running release's variables.
  defp do_run(repo, version) do
    argv = ["publish", "run", repo] ++ version_args(version)

    case Console.run_cli(argv, timeout_ms: @publish_timeout_ms) do
      {:ok, {out, 0}} -> {:ok, parse_url(out)}
      {:ok, {out, code}} -> {:error, {:publish_exit, code, tail(out)}}
      {:error, _} = err -> err
    end
  end

  # The last `-> <url>` line: the published commit (`lcars publish run` prints it last); a
  # successful no-op has none. This does not verify the commit remotely.
  defp parse_url(out) do
    out
    |> String.split("\n", trim: true)
    |> Enum.reverse()
    |> Enum.find_value("", fn line ->
      case Regex.run(~r{->\s*(https?://\S+)}, line) do
        [_, url] -> url
        _ -> false
      end
    end)
  end

  defp outcome_log(""), do: "nothing to publish"
  defp outcome_log(url), do: url

  # Each value is ONE argv element after its flag: a title that looks like a flag stays a title.
  defp version_args(%{"tag" => tag} = version) when is_binary(tag) do
    title = Map.get(version, "title")
    ["--tag", tag] ++ if(is_binary(title), do: ["--titre", title], else: [])
  end

  defp version_args(_version), do: []

  @doc """
  The version a publication asks for, checked before anything is queued: a `tag` as git and the
  gesture accept it (letters, digits, `. _ -`, no leading dash), a `title` without control
  characters, at most 200 bytes. No `tag`: a publication without version (`%{}`).
  """
  @spec version(map()) :: {:ok, map()} | {:error, term()}
  def version(%{"tag" => tag} = args) when is_binary(tag) do
    title = Map.get(args, "title")

    cond do
      not Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/, tag) or
        String.contains?(tag, "..") or
          String.ends_with?(tag, [".lock", "."]) ->
        {:error, {:invalid_tag, tag}}

      not (is_nil(title) or
               (is_binary(title) and byte_size(title) <= 200 and
                  not String.match?(title, ~r/[\x00-\x1f\x7f]/))) ->
        {:error, {:invalid_title, "a title: one line of text, 200 bytes at most"}}

      true ->
        {:ok, Map.take(args, ["tag", "title"])}
    end
  end

  def version(%{"tag" => _}), do: {:error, {:invalid_tag, "a tag is a string"}}
  def version(%{"title" => _}), do: {:error, {:invalid_title, "a title goes with a tag"}}
  def version(_args), do: {:ok, %{}}

  # A refusal names its cause on its last line, and what it judged above it (the secret scan's
  # findings): the end of the output, bounded, travels with the failure.
  @tail_lines 20
  defp tail(out) do
    out |> String.split("\n", trim: true) |> Enum.take(-@tail_lines) |> Enum.join("\n")
  end

  # Bus delivery is lossy; discard its return explicitly to preserve run's :ok contract.
  @spec safe_emit(atom(), map(), String.t()) :: :ok
  defp safe_emit(type, payload, repo) do
    _ = Bus.safe_emit(:mcp, type, [payload: payload], context: "ProjectPublish: #{repo}")
    :ok
  end
end
