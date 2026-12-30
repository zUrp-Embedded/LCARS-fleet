defmodule Fleet.Spawner.Pod.Assets do
  @moduledoc """
  Reads and provisions pod assets during `:projecting`: role prompts, user protocols,
  REPL settings, skills and the wake hook script. Asset failures return tagged errors
  for the pod’s projection failure path. Briefs belong to `Pod.Brief`; workspace
  cloning belongs to `Pod.Scaffold`.
  """

  alias Fleet.CapProfile
  alias Fleet.Spawner.Pod.Backend
  alias Fleet.Spawner.Pod.Fs
  alias Fleet.Spawner.Pod.OutputCompression
  alias Fleet.SPBuilder

  @doc """
  Builds the complete `.lcars/settings.json`; the vendor launcher passes it to `--settings`.
  Only `bypassPermissions` pre-accepts the dangerous-mode dialog, avoiding a headless
  prompt while keeping restricted modes unacknowledged. Onboarding is skipped and
  auto-memory is disabled because it is private to the pod rather than shared fleet state.
  Every pod, the seat included, accepts cross-session messages (`crossSessionInbound`) whatever
  the sender's permission mode: it does not widen what the pod may do without approval.

  Marketplace installation is controlled in the launcher’s `.claude.json` projection.
  The `extensions.marketplace.autoInstall` settings key was ineffective on CLI 2.1.221;
  keep that control at the vendor config layer.

  A pod that talks to the human (`interlocutor` `human` or `both`) answers in the host’s
  language: `language`, a code such as `fr`, defaults to `LCARS_LANGUAGE`, which the installer
  records in `/etc/lcars/services.env`. Without it the pod keeps the model’s own choice.

  Every pod gets a `statusLine`: `pod_statusline.sh`, next to the Claude launcher (its directory is
  mounted read-only in the sandbox, at the same path). It keeps the snapshot the deck reads for the
  human's quotas and draws the context gauge in the pod's tmux bar. A path that is not plain (spaces,
  quotes) would be a shell command, not a path: no `statusLine` then.

  Every pod but the fleet's own seat (`CapProfile.system_seat?/1`) is refused, by
  `permissions.deny`, the embedded skills of `refused_skills/0`. The seat runs as an admin would
  and keeps them all (captain, 2026-10-24).

  `compression_hook` is the token_saver hook command `OutputCompression.hook_command/2` built
  for this pod, or nil — the default, and the answer for every pod the administrator did not
  activate. Nil writes exactly what was written before the hook existed. A command adds one
  `PreToolUse` entry on Bash beside the wake hooks a long-lived pod already has.

  A pod with no human in front (`interlocutor: fleet`) answers every approval request with a
  refusal: a `PermissionRequest` hook (`permission_refusal_hook/0`), with no matcher, beside the
  other hooks. What the vendor would put in a dialog (a tool outside the pre-approved list, a file
  it classes sensitive) comes back to the agent as a refused tool call, never as a dialog nobody
  reads until `result_timeout`. Measured on Claude Code 2.1.332, interactive and `-p`: an `Edit` of
  `.cargo/mutants.toml` under `--permission-mode default` opens the dialog without the hook, and
  is refused with the hook's message with it. A pod that talks to a human keeps its dialogs.
  """
  @spec pod_settings_json(CapProfile.t(), String.t() | nil, String.t() | nil, String.t() | nil) ::
          String.t()
  def pod_settings_json(
        %CapProfile{} = cap_profile,
        language \\ System.get_env("LCARS_LANGUAGE"),
        statusline \\ default_statusline(),
        compression_hook \\ nil
      ) do
    base = %{
      "hasCompletedOnboarding" => true,
      "hasAcknowledgedCostThreshold" => true,
      "autoMemoryEnabled" => false,
      # The vendor CLI holds a peer session's message when its permission-mode class differs from
      # ours (the bypass seat to starfleet). "accept" is the only value that delivers: an unknown
      # one holds everything. A received message stays data for every pod.
      "crossSessionInbound" => "accept",
      # Fullscreen TUI is selected through settings; the tested CLI 2.1.221 has no equivalent flag.
      "tui" => "fullscreen"
    }

    settings =
      if Fleet.Spawner.Pod.LaunchSpec.permission_mode(cap_profile) == "bypassPermissions",
        do: Map.put(base, "skipDangerousModePermissionPrompt", true),
        else: base

    settings =
      if long_lived?(cap_profile), do: Map.put(settings, "hooks", wake_hooks()), else: settings

    settings = put_compression_hook(settings, compression_hook)

    settings =
      if CapProfile.interlocutor(cap_profile) == "fleet",
        do: put_hook(settings, "PermissionRequest", [permission_refusal_hook()]),
        else: settings

    settings =
      if CapProfile.system_seat?(cap_profile),
        do: settings,
        else: Map.put(settings, "permissions", %{"deny" => skill_denials()})

    settings =
      case {CapProfile.interlocutor(cap_profile), language_name(language)} do
        {who, name} when who in ["human", "both"] and is_binary(name) ->
          Map.put(settings, "language", name)

        _ ->
          settings
      end

    settings =
      if plain_path?(statusline),
        do: Map.put(settings, "statusLine", %{"type" => "command", "command" => statusline}),
        else: settings

    Jason.encode!(settings, pretty: true)
  end

  @refused_skills ~w(init update-config fewer-permission-prompts schedule loop plugin-authoring)

  @doc """
  The skills embedded in the vendor binary that the model of a pod may not call. Each writes the
  harness's settings or starts work outside the fleet's control: `init` rewrites the root
  `CLAUDE.md` the fleet extracts its sections from, `update-config` and `fewer-permission-prompts`
  change settings and permissions, `schedule` plans cloud agents, `loop` a recurring task,
  `plugin-authoring` hooks and mods. The other embedded skills stay available. A refusal closes
  the model's call, not a command a human types (anthropics/claude-code#30567): a producer has no
  human typing. A skill the vendor adds turns `claude_probe.sh` red, and this list is reviewed then.
  """
  @spec refused_skills() :: [String.t()]
  def refused_skills, do: @refused_skills

  # `Skill(<name>)` is the vendor's form of a targeted refusal: measured on 2.1.321 in bypass mode,
  # `Skill(init)` lands in `permission_denials` and the CLAUDE.md is left byte for byte.
  defp skill_denials, do: Enum.map(@refused_skills, &"Skill(#{&1})")

  # Beside the wake hooks of a long-lived pod, which stay as they are. Nil adds nothing.
  defp put_compression_hook(settings, hook) when is_binary(hook),
    do: put_hook(settings, "PreToolUse", [OutputCompression.pre_tool_use(hook)])

  defp put_compression_hook(settings, _no_hook), do: settings

  defp put_hook(settings, event, entries) do
    hooks =
      case settings do
        %{"hooks" => %{} = present} -> present
        _ -> %{}
      end

    Map.put(settings, "hooks", Map.put(hooks, event, entries))
  end

  @permission_refusal_message "Refused: this fleet pod has no human to approve the action, so " <>
                                "every approval request is answered with a refusal. Do without " <>
                                "it, or name what you needed in your result."

  @doc """
  The `PermissionRequest` entry of a pod with no human: no matcher (every tool), one command that
  reads the request and answers `deny` with a message the agent reads as the tool's error.

  The answer is a literal: no script to mount, nothing to resolve in the sandbox. The JSON sits
  between single quotes and carries neither a quote nor a backslash, so `sh`, `bash` and the
  human's `fish` on a host pod print it alike. The command reads its stdin to the end before
  answering: the harness writes the request there.
  """
  @spec permission_refusal_hook() :: map()
  def permission_refusal_hook do
    answer =
      Jason.encode!(%{
        "hookSpecificOutput" => %{
          "hookEventName" => "PermissionRequest",
          "decision" => %{"behavior" => "deny", "message" => @permission_refusal_message}
        }
      })

    %{"hooks" => [%{"type" => "command", "command" => "cat >/dev/null; printf '%s' '#{answer}'"}]}
  end

  @doc "The pod's `statusLine` command: `pod_statusline.sh` beside the Claude launcher."
  @spec default_statusline() :: String.t()
  def default_statusline,
    do: Path.join(Path.dirname(Backend.claude_launch_path()), "pod_statusline.sh")

  defp plain_path?(path), do: is_binary(path) and Regex.match?(~r{\A/[A-Za-z0-9._/-]+\z}, path)

  # The harness writes "Always respond in <language>" into the system prompt: a name reads better
  # than a code, and an unlisted code is still understood. A value that is not a language code
  # (`C`, `POSIX`, empty) sets nothing.
  @language_names %{
    "de" => "Deutsch",
    "en" => "English",
    "es" => "español",
    "fr" => "français",
    "it" => "italiano",
    "nl" => "Nederlands",
    "pt" => "português"
  }

  @doc false
  @spec language_name(String.t() | nil) :: String.t() | nil
  def language_name(code) when is_binary(code) do
    code = String.downcase(String.trim(code))

    cond do
      Map.has_key?(@language_names, code) -> @language_names[code]
      Regex.match?(~r/\A[a-z]{2,3}\z/, code) -> code
      true -> nil
    end
  end

  def language_name(_code), do: nil

  # Only a long-lived pod is woken more than once; a one-shot judge dies at submit_result.
  @long_lived_scopes ["pipe", "run", "forever"]

  defp long_lived?(cap_profile), do: long_lived_scope?(CapProfile.lifetime_scope(cap_profile))

  defp long_lived_scope?(scope) when scope in @long_lived_scopes, do: true
  defp long_lived_scope?(_scope), do: false

  # The harness wakes the pod when the fleet writes `turn.flag` (`wake_hook.sh`): SessionStart
  # declares the flag as a watched path, FileChanged turns each fresh token into a rewake. The pod
  # dir is `$HOME` under bwrap only: a host pod keeps the real home and reaches its dir through
  # LCARS_POD_DIR (host_launch.sh). The harness runs the command in the human's shell (fish on a
  # host pod, maybe): only a single-quoted `bash -c` reads the same in every shell.
  defp wake_hooks do
    hook = fn mode, extra ->
      Map.merge(
        %{
          "type" => "command",
          "command" =>
            ~s(bash -c 'd="${LCARS_POD_DIR:-$HOME}"; exec bash "$d/wake_hook.sh" #{mode} "$d/turn.flag"')
        },
        extra
      )
    end

    %{
      "SessionStart" => [%{"hooks" => [hook.("session-start", %{})]}],
      # a `cd` by the agent replaces the watched paths: the flag is declared again every time
      "CwdChanged" => [%{"hooks" => [hook.("cwd-changed", %{})]}],
      "FileChanged" => [
        %{
          "matcher" => "turn\\.flag",
          "hooks" => [hook.("file-changed", %{"asyncRewake" => true})]
        }
      ]
    }
  end

  @doc """
  Reads `agent-<role>-base.md` from the published image, or disk while unpublished.
  A missing prompt returns a tagged error; there is no generic worker fallback.
  `spec.systemPrompt` explicitly borrows another role’s prompt, allowing role renames
  without copying it. The value names a role, not a path, and must pass slug validation.
  """
  @spec read_agent_draft(CapProfile.t()) ::
          {:ok, String.t()}
          | {:error,
             {:agent_draft_missing, Path.t(), File.posix()}
             | {:agent_draft_invalid_role, String.t()}}
  def read_agent_draft(%CapProfile{spec: spec} = cap) do
    role =
      case spec do
        %{"systemPrompt" => borrowed} when is_binary(borrowed) -> borrowed
        _ -> CapProfile.name(cap)
      end

    if Fleet.Slug.valid?(role) do
      named_draft(role, cap.catalogue_root)
    else
      {:error, {:agent_draft_invalid_role, role}}
    end
  end

  defp named_draft(name, root) do
    case SPBuilder.image_draft(name, root) do
      {:ok, content} ->
        {:ok, content}

      :not_found ->
        {:error,
         {:agent_draft_missing, "agent-#{name}-base.md (absent from the published SP image)",
          :enoent}}

      :unpublished ->
        read_tagged(SPBuilder.sp_draft_path(name, root), :agent_draft_missing)
    end
  end

  @doc """
  Selects `protocole-user.md` from the profile's `interlocutor`.

  `fleet` receives the machine protocol, `human` the conversation protocol, and
  `both` receives machine then human. When reading from disk, the configured
  protocol path overrides only the machine half; a published image takes precedence.
  """
  @spec read_protocole_user(CapProfile.t()) ::
          {:ok, String.t()} | {:error, {atom(), Path.t(), File.posix()}}
  def read_protocole_user(%CapProfile{} = cap) do
    # Use the declaring catalogue’s protocol, not another installed catalogue’s.
    root = cap.catalogue_root

    case CapProfile.interlocutor(cap) do
      "human" ->
        read_human_protocol(root)

      "both" ->
        with {:ok, machine} <- read_worker_protocol(root),
             {:ok, human} <- read_human_protocol(root) do
          {:ok, machine <> "\n---\n\n" <> human}
        end

      _ ->
        read_worker_protocol(root)
    end
  end

  defp read_worker_protocol(root) do
    case SPBuilder.image_worker_protocol(root) do
      {:ok, content} -> {:ok, content}
      :unpublished -> read_worker_protocol_from_disk(root)
    end
  end

  defp read_human_protocol(root) do
    case SPBuilder.image_human_protocol(root) do
      {:ok, content} ->
        {:ok, content}

      :unpublished ->
        # Limit fallback lookup to this catalogue plus the system catalogue, matching the image.
        # System roles may need the human protocol even when all business roles use fleet.
        protocol_from_disk(root, "protocole-user-human.md", :protocole_user_human_missing)
    end
  end

  defp read_worker_protocol_from_disk(root) do
    case Application.get_env(:lcars_fleet, :spawner_protocole_user_path) do
      nil ->
        protocol_from_disk(root, "protocole-user-worker.md", :protocole_user_worker_missing)

      path when is_binary(path) ->
        read_tagged(path, :protocole_user_missing)
    end
  end

  # A nil root uses the bundled catalogue, matching image lookup. Missing-file errors
  # name a path in that catalogue so the author can repair the correct tree.
  defp protocol_from_disk(root, name, error_tag) do
    scope_root = root || Fleet.Catalogue.root()
    scope = Fleet.Catalogue.tree_scope(scope_root, :sp_drafts)

    path =
      Fleet.Catalogue.find_in(scope, name) ||
        Path.join([scope_root, Fleet.Catalogue.rel(:sp_drafts), name])

    read_tagged(path, error_tag)
  end

  defp read_tagged(path, error_tag) do
    case File.read(path) do
      {:ok, content} -> {:ok, content}
      {:error, reason} -> {:error, {error_tag, path, reason}}
    end
  end

  @doc """
  Returns an optional asset path when it is a regular file (never a link: the path lies in a
  pod_dir, which pods write).
  """
  @spec maybe_path(Path.t()) :: Path.t() | nil
  def maybe_path(path) do
    # A regular file only: a link a previous run left in the pod_dir is never read through.
    if match?({:ok, %File.Stat{type: :regular}}, File.lstat(path)), do: path, else: nil
  end

  @doc """
  The skills tree of the profile's own catalogue (`catalogue_root`, the project's catalogue it was
  loaded in), whether or not it exists: `SPBuilder.filter_skills/2` searches it, then the system's.
  A profile holds the skills of its catalogue and of the system, never another catalogue's — a
  catalogue that ships none has the system's alone. A profile with no recorded root (loaded
  without one) reads the default catalogue's, as before.
  """
  @spec skills_root(CapProfile.t()) :: Path.t()
  def skills_root(%CapProfile{catalogue_root: root}) when is_binary(root),
    do: Path.join(root, Fleet.Catalogue.rel(:skills))

  def skills_root(_profile), do: Fleet.Catalogue.skills_root()

  @doc """
  Filters the profile's skills under `root`; a nil root yields an empty selection.
  """
  @spec maybe_filter_skills(CapProfile.t(), Path.t() | nil) ::
          {:ok, [Path.t()]} | {:error, term()}
  def maybe_filter_skills(_cap_profile, nil), do: {:ok, []}

  def maybe_filter_skills(cap_profile, root) do
    SPBuilder.filter_skills(cap_profile, root)
  end

  @doc """
  Copies the bundled `wake_hook.sh` into the pod directory, where the settings hooks call it.

  Read and write failures propagate. Written under the pod_dir without following a link
  (`Fleet.NoFollow`), executable before it takes its name: never a chmod through a link left there.
  """
  @spec provision_wake_hook(map()) :: :ok | {:error, term()}
  def provision_wake_hook(state) do
    src = Application.app_dir(:lcars_fleet, "priv/spawner/wake_hook.sh")

    # A pod dir from the Monitor era keeps its watch.sh: a resumed agent re-arming it would write
    # .seen for a token it never delivered. Gone, the old command fails and nothing is acknowledged.
    _ = File.rm(Path.join(state.pod_dir, "watch.sh"))

    case File.read(src) do
      {:ok, content} ->
        Fs.safe_write(state.pod_dir, Path.join(state.pod_dir, "wake_hook.sh"), content,
          mode: 0o755
        )

      {:error, reason} ->
        {:error, {:wake_hook_asset_unreadable, reason}}
    end
  end
end
