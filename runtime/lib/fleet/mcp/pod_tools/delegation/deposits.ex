defmodule Fleet.MCP.PodTools.Delegation.Deposits do
  @moduledoc """
  Onboarder operations for personal deposit imports and the external forges, and who makes a project
  leave: an architect publishes its own project and launches its sends to its correspondents
  through the captain's sas, and the onboarder reads how both went on any project, an architect on
  its own. A publication binding stays the human's gesture, at the terminal. A correspondent is
  linked by the onboarder, through the human's console (`lcars contribute link|unlink`,
  `Delegation.Console`): the system measures it there, and no tool here writes one.
  The refusal is here, not only in the cap-profiles: a profile is bypassed by another calling path.
  """

  alias Fleet.EventRouter.Bus
  alias Fleet.MCP.PodTools.Delegation.{Gate, Render}
  alias Fleet.MCP.PodTools.ProjectContribute
  alias Fleet.MCP.PodTools.ProjectPublish

  @doc """
  Queues a publication of a project to its linked public destination (`lcars publish run`), a
  version with `tag` (and `title`). Only an architect publishes, and only ITS project, the one its
  channel is bound to: a `full_name` naming another is refused (`:not_your_project`), and the
  onboarder is refused like any role without the capability (`:forbidden_not_architect`). Returns
  queued after task start; completion/failure arrives on the lossy Bus with requester identity. A
  binding without public identity is refused before anything is queued; a missing binding is named
  by the worker.
  """
  @spec project_publish(map(), map()) :: {:ok, map()} | {:error, term()}
  def project_publish(args, state) when is_map(args) do
    # mcp.tools_gated requires the gate in this public entry point, not behind a private helper.
    with {:ok, %{repo: bound}} <- Gate.require_architect(state),
         {:ok, repo} <- own_project(named(args), bound),
         {:ok, version} <- ProjectPublish.version(args),
         :ok <- ProjectPublish.check_publishable(repo),
         do: enqueue_publish(repo, Map.get(state, :pod_id), version)
  end

  def project_publish(_args, _state), do: {:error, :invalid_arguments}

  @doc """
  The binding and last publication outcome of a project (`ProjectPublish.info/1`): an architect
  reads its own project, the onboarder any project it names. The onboarder reads without being able
  to publish: it reports a state to the human, it does not act on it.
  """
  @spec publish_info(map(), map()) :: {:ok, map()} | {:error, term()}
  def publish_info(args, state) when is_map(args) do
    with {:ok, repo} <- read_target(Gate.require_onboarder(state), args, state),
         do: {:ok, ProjectPublish.info(repo)}
  end

  def publish_info(_args, _state), do: {:error, :invalid_arguments}

  @doc """
  Queues a contribution of a project to one of its correspondents (`lcars contribute run`), or its
  dry run. The gesture lays the commit in a sas on our forge, a pull request the captain approves,
  merges or closes; the send to the third party follows his yes alone
  (`ProjectContribute.Sas`). Only an architect asks, and only for ITS project, the one its channel
  is bound to: a `full_name` naming another is refused (`:not_your_project`), and the onboarder is
  refused like any role without the capability (`:forbidden_not_architect`) — it reads
  `contribute_info`. The correspondent is resolved before anything is queued
  (`ProjectContribute.resolve/2`: none, several without a name, an unknown name are refused); the
  outcomes (sas opened, then sent, failed or refused) arrive on the lossy Bus with requester
  identity.
  """
  @spec project_contribute(map(), map()) :: {:ok, map()} | {:error, term()}
  def project_contribute(args, state) when is_map(args) do
    # mcp.tools_gated requires the gate in this public entry point, not behind a private helper.
    with {:ok, %{repo: bound}} <- Gate.require_architect(state),
         {:ok, repo} <- own_project(named(args), bound),
         {:ok, request} <- ProjectContribute.request(args),
         {:ok, name} <- ProjectContribute.resolve(repo, request["correspondent"]) do
      enqueue_contribute(repo, Map.get(state, :pod_id), %{request | "correspondent" => name})
    end
  end

  def project_contribute(_args, _state), do: {:error, :invalid_arguments}

  @doc """
  Queues a comment of a project to one of its correspondents (`lcars contribute commenter`): on an
  issue or a PR/MR of the correspondent's target, with a folder of the project's workshop as its
  attachments, or its dry run. The same door as `project_contribute/2` — an architect, for ITS
  project only, the correspondent resolved before anything is queued —, the same sas: the text and
  the attachments are the files of its head, the captain corrects and approves a head, and what he
  approved leaves on his yes alone.
  """
  @spec project_comment(map(), map()) :: {:ok, map()} | {:error, term()}
  def project_comment(args, state) when is_map(args) do
    # mcp.tools_gated requires the gate in this public entry point, not behind a private helper.
    with {:ok, %{repo: bound}} <- Gate.require_architect(state),
         {:ok, repo} <- own_project(named(args), bound),
         {:ok, request} <- ProjectContribute.comment_request(args),
         {:ok, name} <- ProjectContribute.resolve(repo, request["correspondent"]) do
      enqueue_contribute(repo, Map.get(state, :pod_id), %{request | "correspondent" => name})
    end
  end

  def project_comment(_args, _state), do: {:error, :invalid_arguments}

  @doc """
  Queues a series of commits of a project to one of its correspondents (`lcars contribute serie`):
  a git bundle of the project's workshop posed on a base B of the correspondent's target, pushed
  on a place (a designated branch, a new branch at the target, a new branch in its fork), then its
  PR/MR — or its dry run. The same door as `project_contribute/2` — an architect, for ITS project
  only, the correspondent resolved before anything is queued —, the same sas: B and the series
  re-signed at the launch, the head pinned; what the captain approved leaves on his yes alone.
  """
  @spec project_series(map(), map()) :: {:ok, map()} | {:error, term()}
  def project_series(args, state) when is_map(args) do
    # mcp.tools_gated requires the gate in this public entry point, not behind a private helper.
    with {:ok, %{repo: bound}} <- Gate.require_architect(state),
         {:ok, repo} <- own_project(named(args), bound),
         {:ok, request} <- ProjectContribute.series_request(args),
         {:ok, name} <- ProjectContribute.resolve(repo, request["correspondent"]) do
      enqueue_contribute(repo, Map.get(state, :pod_id), %{request | "correspondent" => name})
    end
  end

  def project_series(_args, _state), do: {:error, :invalid_arguments}

  @doc """
  Queues the fork of a correspondent's target (`lcars contribute fork`): created — in the
  account's personal namespace by default, or a namespace named —, or an existing copy linked as a
  fork (GitLab) — or its dry run. The same door as `project_contribute/2` — an architect, for ITS
  project only, the correspondent resolved before anything is queued —, the same sas: the gesture
  is the head's `fork.json`, the captain corrects and approves a head, the system makes it on his
  yes alone, then makes the fork the correspondent's push place.
  """
  @spec project_fork(map(), map()) :: {:ok, map()} | {:error, term()}
  def project_fork(args, state) when is_map(args) do
    # mcp.tools_gated requires the gate in this public entry point, not behind a private helper.
    with {:ok, %{repo: bound}} <- Gate.require_architect(state),
         {:ok, repo} <- own_project(named(args), bound),
         {:ok, request} <- ProjectContribute.fork_request(args),
         {:ok, name} <- ProjectContribute.resolve(repo, request["correspondent"]) do
      enqueue_contribute(repo, Map.get(state, :pod_id), %{request | "correspondent" => name})
    end
  end

  def project_fork(_args, _state), do: {:error, :invalid_arguments}

  @doc """
  The correspondents, last contribution outcome and sas of a project (`ProjectContribute.info/2`):
  the onboarder any project it names, an architect its own, the one it contributes.
  """
  @spec contribute_info(map(), map()) :: {:ok, map()} | {:error, term()}
  def contribute_info(args, state) when is_map(args) do
    with {:ok, repo} <- read_target(Gate.require_onboarder(state), args, state),
         do: {:ok, ProjectContribute.info(repo)}
  end

  def contribute_info(_args, _state), do: {:error, :invalid_arguments}

  defp enqueue_contribute(repo, requester, request) do
    case Task.Supervisor.start_child(Fleet.MCP.PublishTaskSupervisor, fn ->
           ProjectContribute.run(repo, requester, request)
         end) do
      {:ok, _pid} ->
        queued = %{
          "status" => "queued",
          "repo" => repo,
          "correspondent" => request["correspondent"],
          "dry_run" => request["dry_run"]
        }

        # A contribution of code names its branch; a comment, its target; a series, both and its
        # place; a fork, its gesture and the fork asked, when the call named it whole.
        {:ok, Map.merge(queued, Map.take(request, ["branch", "target", "place", "gesture"]))}

      {:error, reason} ->
        {:error, {:contribute_enqueue_failed, reason}}
    end
  end

  # Who READS what, from the onboarder gate's verdict: the onboarder any project it names, an
  # architect its bound project only. The gestures have their own gates, narrower than this one.
  defp read_target({:ok, _role}, args, _state), do: named_project(named(args))

  defp read_target({:error, :forbidden_not_onboarder}, args, state) do
    with {:ok, %{repo: bound}} <- Gate.require_architect(state),
         do: own_project(named(args), bound)
  end

  defp read_target({:error, _} = err, _args, _state), do: err

  # The tool's own argument (the internal `owner/name`), read by pattern.
  defp named(%{"full_name" => repo}), do: repo
  defp named(_args), do: nil

  defp named_project(repo) when is_binary(repo) do
    if valid_repo?(repo), do: {:ok, repo}, else: {:error, :invalid_arguments}
  end

  defp named_project(_repo), do: {:error, :invalid_arguments}

  # An architect's project is its channel's: naming another one is refused, never silently swapped.
  defp own_project(named, bound) do
    if named in [nil, bound], do: {:ok, bound}, else: {:error, {:not_your_project, named}}
  end

  # Carry the requesting pod id into the completion event consumed by Spawner.
  defp enqueue_publish(repo, requester, version) do
    case Task.Supervisor.start_child(Fleet.MCP.PublishTaskSupervisor, fn ->
           ProjectPublish.run(repo, requester, version)
         end) do
      {:ok, _pid} ->
        # The task is already started; losing this observability event does not cancel it.
        _ =
          Bus.safe_emit(
            :mcp,
            :"project_publish.started",
            [payload: %{"repo" => repo, "requester_pod_id" => requester}],
            context: "project_publish"
          )

        {:ok, %{"status" => "queued", "repo" => repo}}

      {:error, reason} ->
        {:error, {:publish_enqueue_failed, reason}}
    end
  end

  # owner/name, exactly two non-empty segments, no path-traversal component.
  defp valid_repo?(repo) do
    case String.split(repo, "/") do
      [owner, name] ->
        owner != "" and name != "" and owner not in ~w(. ..) and name not in ~w(. ..)

      _ ->
        false
    end
  end

  @doc """
  Lists deposit candidates from the configured human's personal space through Onboard.
  The login comes from Human.current, never a wire argument naming another person.
  """
  @spec list_deposits(map()) :: {:ok, map()} | {:error, term()}
  def list_deposits(state) do
    with {:ok, _role} <- Gate.require_onboarder(state),
         {:ok, onboard} <- Gate.conforming_onboard(),
         {:ok, human} <- Fleet.Credentials.Human.current() do
      case onboard.deposit_candidates(human, []) do
        {:ok, candidates} ->
          {:ok, %{"status" => "listed", "human" => human, "candidates" => candidates}}

        {:error, reason} ->
          {:error, {:deposit_scan_failed, inspect(reason)}}
      end
    end
  end

  @doc """
  Lists ~/.lcars/forges JSON registrations, sorted by filename, behind the onboarder gate.
  Directory read errors yield an empty list; unreadable/invalid files are skipped.
  Entry fields can be nil. CLI authentication is a separate lcars forge status check.
  """
  @spec list_forges(map()) :: {:ok, map()} | {:error, term()}
  def list_forges(state) do
    with {:ok, _role} <- Gate.require_onboarder(state) do
      dir = Path.join([System.user_home!(), ".lcars", "forges"])

      forges =
        case File.ls(dir) do
          {:ok, files} ->
            files
            |> Enum.filter(&String.ends_with?(&1, ".json"))
            |> Enum.sort()
            |> Enum.flat_map(&read_forge_entry(dir, &1))

          {:error, _} ->
            []
        end

      {:ok, %{"status" => "listed", "forges" => forges}}
    end
  end

  defp read_forge_entry(dir, file) do
    with {:ok, raw} <- File.read(Path.join(dir, file)),
         {:ok, m} when is_map(m) <- Jason.decode(raw) do
      [
        %{
          "name" => String.replace_suffix(file, ".json", ""),
          "host" => m["host"],
          "dest_host" => m["dest_host"],
          "owner" => m["owner"]
        }
      ]
    else
      _ -> []
    end
  end

  @doc """
  Imports a personal repository into the requested catalogue through Onboard.
  Forwards justification, workflow_map and the resolved acting role; reception
  filtering and source preservation belong to Onboard. Returns source and face paths.
  This adapter forwards no separate criticality field.
  """
  @spec import_deposit(String.t(), String.t(), map(), map()) :: {:ok, map()} | {:error, term()}
  def import_deposit(source, catalogue, args, state)
      when is_binary(source) and is_binary(catalogue) and is_map(args) do
    with {:ok, role} <- Gate.require_onboarder(state),
         {:ok, onboard} <- Gate.conforming_onboard() do
      opts = [
        justification: Map.get(args, "justification"),
        workflow_map: Map.get(args, "workflow_map"),
        onboarded_by: role
      ]

      case onboard.import_deposit(source, catalogue, opts) do
        {:ok, %{repo: repo, project_dir: pdir, work_dir: wdir, doc_dir: ddir} = result} ->
          {:ok,
           %{
             "status" => "imported",
             "repo" => repo,
             "from" => source,
             "project_dir" => pdir,
             "work_dir" => wdir,
             "doc_dir" => ddir,
             "delegation_target" => repo
           }
           |> Render.put_architect(result)}

        {:error, reason} ->
          {:error, {:deposit_import_failed, inspect(reason)}}
      end
    end
  end
end
