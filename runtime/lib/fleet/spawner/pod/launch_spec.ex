defmodule Fleet.Spawner.Pod.LaunchSpec do
  @moduledoc """
  Resolves pod launch paths, placement and environment values from profiles and spawn options.
  Also reads toolchain declarations and materializes pinned Git references. Shared with
  workspace setup, completion payloads, recall and seed handling to keep placement consistent.
  """

  require Logger

  alias Fleet.CapProfile
  alias Fleet.Credentials.Shell
  alias Fleet.PodRepo.Fetch
  alias Fleet.Spawner.Pod.OutputCompression

  # Where a sandboxed pod without a project slug sees its workspace: on the tmpfs /home, outside
  # every bind the pod can write.
  @sandbox_workspace "/home/.workspace"
  # Where a bwrap-contained pod sees its home, whatever its pod directory on the host.
  @sandbox_home "/home/.pod"

  @doc """
  Returns opts[:project], then the profile’s static project, then an empty map.
  Shared by launch placement and completion payload construction.
  """
  @spec effective_project(keyword() | nil, CapProfile.t()) :: map()
  def effective_project(opts, cap_profile) do
    Keyword.get(opts || [], :project) || get_in(cap_profile.spec, ["project"]) || %{}
  end

  @doc """
  Returns the explicit `:project_slug` when valid, otherwise nil (no project remap/seed).
  `:project` is the separate project map; `:rc_name` is a display label and is not parsed.

  Reference paths use this slug while `Fleet.Layout.project_name/1` normalizes host names.
  Their outputs agree for the narrower onboarding charset; `Fleet.LayoutTest` guards
  that invariant if accepted project names are widened.
  """
  @spec rc_project(keyword(), CapProfile.t()) :: String.t() | nil
  def rc_project(opts, _cap_profile) do
    # Keep project_slug explicit: parsing rc_name would make a display format govern paths
    # and silently lose remapping when labels gain a ticket suffix.
    case Keyword.get(opts, :project_slug) do
      p when is_binary(p) ->
        if Fleet.Slug.valid?(p), do: p, else: nil

      _ ->
        nil
    end
  end

  @doc """
  Returns the cwd visible to the agent.

  Sandboxed project workers use `/home/<project>`, a bind; on the host a project pod has no such
  path and takes its first RW mount, as orchestrators do. Other pods use their home, or, with a
  repository, `/home/.workspace` in a sandbox and the workspace itself on the host.

  In a sandbox the workspace is mounted on the tmpfs `/home`, never under the pod home: a mount
  point inside the pod directory would be created in it, where the pod can plant a symlink that
  redirects the mount (onto its `.claude`, say).
  """
  @spec pod_cwd(keyword(), CapProfile.t(), Path.t()) :: String.t()
  def pod_cwd(opts, cap_profile, pod_dir) do
    cond do
      project = sandboxed_project(opts, cap_profile) ->
        "/home/#{project}"

      rw = first_rw_mount(cap_profile, opts) ->
        rw

      true ->
        unnamed_pod_cwd(pod_cwd_real(opts, cap_profile, pod_dir), cap_profile, pod_dir)
    end
  end

  defp unnamed_pod_cwd(real, cap_profile, pod_dir) do
    cond do
      real == pod_dir -> sandbox_home(cap_profile, pod_dir)
      CapProfile.bwrap?(cap_profile) -> @sandbox_workspace
      true -> real
    end
  end

  @doc """
  Returns `/home/.pod` for bwrap containment and the real pod directory otherwise.
  """
  @spec sandbox_home(CapProfile.t(), Path.t()) :: String.t()
  def sandbox_home(cap_profile, pod_dir) do
    if CapProfile.bwrap?(cap_profile), do: @sandbox_home, else: pod_dir
  end

  # `/home/<project>` exists only inside bwrap, where the launcher binds it.
  defp sandboxed_project(opts, cap_profile),
    do: CapProfile.bwrap?(cap_profile) && rc_project(opts, cap_profile)

  defp first_rw_mount(cap_profile, opts) do
    (opts_mounts(opts) ++ cap_profile_mounts(cap_profile))
    |> Enum.find_value(fn m -> if (m["mode"] || m[:mode]) == "rw", do: m["path"] || m[:path] end)
  end

  defp pod_cwd_real(opts, cap_profile, pod_dir) do
    case effective_project(opts, cap_profile)["repo_path"] do
      nil -> pod_dir
      _ -> Fleet.Spawner.Pod.Paths.pod_workspace_path(pod_dir)
    end
  end

  @doc """
  Adds the agent-visible cwd and, when that cwd is a bind of something else (a project worker's
  workspace or pod directory, a sandboxed pod's workspace), its real source to the launch
  environment. An orchestrator's cwd is its own RW mount, a host pod's is the real path: no source.
  """
  @spec maybe_put_pod_cwd(map(), keyword(), CapProfile.t(), Path.t()) :: map()
  def maybe_put_pod_cwd(env, opts, cap_profile, pod_dir) do
    env = Map.put(env, "LCARS_POD_CWD", pod_cwd(opts, cap_profile, pod_dir))

    if cwd_is_a_bind?(opts, cap_profile, pod_dir),
      do: Map.put(env, "LCARS_POD_CWD_SRC", pod_cwd_real(opts, cap_profile, pod_dir)),
      else: env
  end

  # Same order as pod_cwd/3: the branch that names the cwd decides whether it is a bind.
  defp cwd_is_a_bind?(opts, cap_profile, pod_dir) do
    cond do
      sandboxed_project(opts, cap_profile) ->
        true

      first_rw_mount(cap_profile, opts) ->
        false

      true ->
        unnamed_pod_cwd(pod_cwd_real(opts, cap_profile, pod_dir), cap_profile, pod_dir) ==
          @sandbox_workspace
    end
  end

  @doc """
  Adds `LCARS_POD_HOME` for bwrap pods; host pods retain their native home.
  """
  @spec maybe_put_sandbox_home(map(), CapProfile.t(), Path.t()) :: map()
  def maybe_put_sandbox_home(env, cap_profile, pod_dir) do
    if CapProfile.bwrap?(cap_profile),
      do: Map.put(env, "LCARS_POD_HOME", sandbox_home(cap_profile, pod_dir)),
      else: env
  end

  # Where the launcher mounts the role's hooks directory in the pod (`bwrap_launch.sh`).
  @pod_hooks "/lcars/hooks"

  @doc """
  Adds `LCARS_POD_HOOKS_DIR` for a bwrap pod that WRITES a workshop face (the architect): a
  directory of the engine holding the role's `prepare-commit-msg`
  (`Fleet.Credentials.ForgeIdentity.trailer_hook/1`) and a global Git config whose
  `includeIf "gitdir:<face>/"` names it as `core.hooksPath` in those faces only. The launcher
  mounts it read-only at `#{@pod_hooks}` and points `GIT_CONFIG_GLOBAL` at that config, in place
  of `/dev/null`. The face is a repository the engine never writes: no clone hook there, and its
  commits carry the role's trailer this way. Every other repository the pod touches keeps its own
  hooks (a clone's, a project's husky, the tests' repositories); a repository nested in the face
  gets the trailer too. A `core.hooksPath` in the face's own config wins over this one: the
  trailer is then gone, silently — a cooperative mark, like the clone's hook the pod can rewrite.

  The directory is among the engine's own files, never in the pod_dir; its files are replaced
  whole at each launch (a running incarnation of the same pod never reads half a hook). A failure
  is logged and leaves the variable out: the trailer is a cooperative mark, the delivery gate the
  barrier. Options: `:mounts` (the pod's, beside its cap-profile's), `:workshop_root`.
  """
  @spec maybe_put_role_hooks(map(), CapProfile.t(), keyword(), String.t(), String.t()) :: map()
  def maybe_put_role_hooks(env, cap_profile, opts, pod_id, role) do
    faces = writable_workshop_faces(cap_profile, opts)

    with true <- CapProfile.bwrap?(cap_profile) and faces != [],
         {:ok, dir} <- write_role_hooks(pod_id, role, faces) do
      Map.put(env, "LCARS_POD_HOOKS_DIR", dir)
    else
      false ->
        env

      {:error, reason} ->
        Logger.warning(
          "LaunchSpec: role hooks NOT prepared for pod #{pod_id} (#{inspect(reason)}) — its " <>
            "commits in its workshop face carry no role trailer"
        )

        env
    end
  end

  # The faces as the pod sees them: the mount's destination when it has one, normalised — a
  # trailing slash or a `..` would make a `gitdir:` pattern that never matches.
  defp writable_workshop_faces(cap_profile, opts) do
    root = Path.expand(Keyword.get(opts || [], :workshop_root, Fleet.Layout.workshop_root()))

    for mount <- cap_profile_mounts(cap_profile) ++ opts_mounts(opts),
        (mount["mode"] || mount[:mode]) == "rw",
        path = mount["path"] || mount[:path],
        is_binary(path),
        source = Path.expand(path),
        source != root and pod_writable?(source, root),
        uniq: true,
        do: Path.expand(mount["dst"] || mount[:dst] || path)
  end

  defp write_role_hooks(pod_id, role, faces) do
    hooks = Path.join(Fetch.scratch_root(), "hooks")
    dir = Path.join(hooks, pod_id)

    with :ok <- valid_pod_id(pod_id),
         :ok <- Enum.find_value(faces, :ok, &unsafe_face/1),
         {:ok, hook} <- role_hook(role),
         :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(hooks, 0o700),
         :ok <- replace(Path.join(dir, "prepare-commit-msg"), hook, 0o755),
         :ok <- replace(Path.join(dir, "face.gitconfig"), face_config(), 0o644),
         :ok <- replace(Path.join(dir, "global.gitconfig"), global_config(faces), 0o644) do
      {:ok, dir}
    end
  end

  # A role that cleans to nothing raises in `coauthor_trailer/1`: said, never a failed launch.
  defp role_hook(role) do
    {:ok, Fleet.Credentials.ForgeIdentity.trailer_hook(role)}
  rescue
    e in [ArgumentError, FunctionClauseError] ->
      {:error, {:invalid_role, role, Exception.message(e)}}
  end

  defp face_config, do: "[core]\n\thooksPath = #{@pod_hooks}\n"

  defp global_config(faces) do
    Enum.map_join(faces, fn face ->
      "[includeIf \"gitdir:#{face}/\"]\n\tpath = #{@pod_hooks}/face.gitconfig\n"
    end)
  end

  # A face's path goes into a quoted config subsection and a gitdir glob: a quote, a backslash, a
  # line break or a glob character there would change what the section says or matches.
  defp unsafe_face(face) do
    if String.contains?(face, ["\"", "\\", "\n", "\r", "*", "?", "[", <<0>>]),
      do: {:error, {:unsafe_face_path, face}}
  end

  # Written aside, then renamed over: a running incarnation of the same pod reads the old file or
  # the new one, never a truncated one.
  defp replace(path, content, mode) do
    tmp = path <> ".new-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

    with :ok <- File.write(tmp, content, [:exclusive]),
         :ok <- File.chmod(tmp, mode),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      err ->
        _ = File.rm(tmp)
        err
    end
  end

  # A pod id names one directory under the engine's hooks, never a path.
  defp valid_pod_id(pod_id) when pod_id in ["", ".", ".."],
    do: {:error, {:invalid_pod_id, pod_id}}

  defp valid_pod_id(pod_id) do
    if String.contains?(pod_id, ["/", <<0>>]),
      do: {:error, {:invalid_pod_id, pod_id}},
      else: :ok
  end

  @doc """
  Returns the native human home for host containment and the pod directory otherwise. The
  fleet's own seat (`CapProfile.as_system_seat/1`) is on the host with a home of its own, its pod
  directory: its conversation lives where every transcript reader looks, and it resumes.
  """
  @spec launch_home(CapProfile.t(), String.t(), Path.t(), Path.t()) :: Path.t()
  def launch_home(cap_profile, containment, pod_dir, claude_dir) do
    if containment == "none" and not CapProfile.system_seat?(cap_profile),
      do: Path.dirname(claude_dir),
      else: pod_dir
  end

  @doc """
  Adds `LCARS_POD_OWN_HOME=1` for a host pod whose home is its pod directory: the host launcher
  links into it what bwrap would bind (the human's credentials file, plugins, skills). The same pod,
  the fleet's own seat, gets `LCARS_SYSTEM_SEAT=1`: the vendor launcher keeps its slash commands,
  though its cwd is a repository — the fleet's own, not a project's.
  """
  @spec maybe_put_own_home(map(), CapProfile.t(), String.t()) :: map()
  def maybe_put_own_home(env, cap_profile, containment) do
    if containment == "none" and CapProfile.system_seat?(cap_profile),
      do: env |> Map.put("LCARS_POD_OWN_HOME", "1") |> Map.put("LCARS_SYSTEM_SEAT", "1"),
      else: env
  end

  @permission_modes ~w(default acceptEdits bypassPermissions plan)

  @doc """
  Returns the profile's closed-enum Claude permission mode, defaulting to `"default"` when absent.

  A present value outside the enum raises instead of being normalized.
  """
  @spec permission_mode(term()) :: String.t()
  def permission_mode(%CapProfile{spec: spec}),
    do: bound_permission_mode(get_in(spec || %{}, ["invocation", "permission_mode"]) || "default")

  def permission_mode(_), do: "default"

  @doc """
  Returns declared/derived profile visibility OR the fleet debug-visibility setting.
  Debug can add visibility, never remove it. LaunchEnv exports this decision as
  `LCARS_POD_REMOTE_CONTROL`; the vendor only derives its own fallback outside that path.
  Changing the setting does not retrofit launch arguments of already running pods.
  """
  @spec remote_control?(term()) :: boolean()
  def remote_control?(cap_profile) do
    CapProfile.remote_control?(cap_profile) or Fleet.Spawner.debug_visibility?()
  end

  @doc """
  Returns profile compression AND the fleet compression setting; either can disable it.
  Neither may force lossy output on the other.

  This is what a pod's CARD and the fleet allow, not whether the pod is compressed:
  `Pod.OutputCompression.enabled?/2` adds the two conditions that decide it — the role is the
  engineer, and the administrator named the pod's project in `/etc/lcars/fleet.json`
  (`output_compression_projects`). Without that naming no pod is compressed. When all hold, the
  pod's settings carry token_saver's PreToolUse hook on Bash (`Pod.Assets.pod_settings_json/4`)
  and the brick is mounted read-only (`pod_mounts_env/4`).
  """
  @spec output_compression?(term()) :: boolean()
  def output_compression?(cap_profile) do
    CapProfile.output_compression?(cap_profile) and
      Fleet.Spawner.output_compression_allowed?()
  end

  defp bound_permission_mode(mode) when mode in @permission_modes, do: mode

  defp bound_permission_mode(other) do
    raise ArgumentError,
          "LaunchSpec: SECURITY REFUSAL — permission_mode #{inspect(other)} is out of the closed CLI " <>
            "enum #{inspect(@permission_modes)} (schema-bypassed profile). Pod projection refused — " <>
            "an invalid security setting is NOT normalized to a safe default."
  end

  @mount_modes ~w(ro rw)

  defp bound_mount_mode(mode) when mode in @mount_modes, do: mode

  defp bound_mount_mode(other) do
    raise ArgumentError,
          "LaunchSpec: SECURITY REFUSAL — mount mode #{inspect(other)} is out of the closed enum " <>
            "#{inspect(@mount_modes)} (schema-bypassed mount). Pod projection refused — an invalid " <>
            "mount mode is NOT normalized to ro."
  end

  @doc """
  Returns `LCARS_SKILLS_PLUGINS` with unique plugin prefixes from qualified `plugin:skill` entries.

  Unqualified skills are ignored; an empty result returns no environment entry.
  """
  @spec skills_plugins_env(CapProfile.t()) :: map()
  def skills_plugins_env(%CapProfile{spec: spec}) do
    plugins =
      (spec || %{})
      |> Map.get("knowledge", %{})
      |> Kernel.||(%{})
      |> Map.get("skills", [])
      |> Kernel.||([])
      |> Enum.filter(&(is_binary(&1) and String.contains?(&1, ":")))
      |> Enum.map(&(&1 |> String.split(":", parts: 2) |> hd()))
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    case plugins do
      [] -> %{}
      list -> %{"LCARS_SKILLS_PLUGINS" => Enum.join(list, " ")}
    end
  end

  @doc """
  Serializes filtered skill directories as newline-delimited `name:abs_path` entries.
  The first colon separates the basename (a validated skill slug) from its path;
  spaces and later colons remain part of the path. The composer contract returns paths,
  so names are derived with Path.basename. Empty input produces no environment entry.
  """
  @spec skills_paths_env([Path.t()]) :: map()
  def skills_paths_env([]), do: %{}

  def skills_paths_env(paths) when is_list(paths) do
    # Newlines inject extra bind entries; refuse the projection instead of dropping one mount.
    case Enum.find(paths, &String.match?(&1, ~r/[\n\r]/)) do
      nil ->
        :ok

      injecting ->
        raise ArgumentError,
              "LaunchSpec: SECURITY REFUSAL — newline in a skill path (LCARS_SKILLS_PATHS " <>
                "injection): #{inspect(injecting)}. Pod projection refused — an injecting " <>
                "bind is NOT dropped-and-launched."
    end

    %{
      "LCARS_SKILLS_PATHS" =>
        Enum.map_join(paths, "\n", fn path -> "#{Path.basename(path)}:#{path}" end)
    }
  end

  @doc """
  Serializes mounts in priority order: system, store, profile, spawn, other-face reference.
  The first entry for each source path wins, including its mode. Modes must be `ro` or `rw`;
  newlines in any field raise.

  The ops ledger is not mounted implicitly for producers: briefs and criteria arrive through
  work items or pinned files. An architect can receive ops through explicit spawn mounts.

  The token_saver brick of a pod activated for Bash output compression
  (`Pod.OutputCompression.mounts/3`) comes LAST, outside the first-wins rule: read-only, mounted
  after everything else, so no writable mount of an enclosing tree can cover it. A pod that is not
  activated gets no entry.
  """
  @spec pod_mounts_env(CapProfile.t(), keyword(), String.t(), Path.t() | nil) :: String.t()
  def pod_mounts_env(cap_profile, opts, claude_launch_path, pod_dir \\ nil) do
    (system_mounts(claude_launch_path) ++
       store_mounts() ++
       cap_profile_mounts(cap_profile) ++
       opts_mounts(opts) ++
       other_face_reference_mount(opts, cap_profile, pod_dir))
    |> Enum.uniq_by(fn m -> m["path"] || m[:path] end)
    |> Kernel.++(OutputCompression.mounts(cap_profile, opts, claude_launch_path))
    |> mounts_env()
  end

  @doc """
  The paths a pod of `cap_profile` is given whatever its spawn mounts say: the launcher's
  directory, the store, the profile's mounts (source and destination) and, under bwrap, the
  sandbox home. bwrap applies spawn mounts after them, so a writable spawn mount on one of these
  paths, an ancestor or a descendant would cover or replace what they give.
  """
  @spec implicit_mount_paths(CapProfile.t(), String.t()) :: [Path.t()]
  def implicit_mount_paths(cap_profile, claude_launch_path) do
    mounts =
      system_mounts(claude_launch_path) ++ store_mounts() ++ cap_profile_mounts(cap_profile)

    home = if CapProfile.bwrap?(cap_profile), do: [@sandbox_home], else: []

    mounts
    |> Enum.flat_map(fn m -> [m["path"] || m[:path], m["dst"] || m[:dst]] end)
    |> Enum.filter(&is_binary/1)
    |> Kernel.++(home)
    |> Enum.uniq()
  end

  # Mount the store RO, then its cache RW so pip/npm/cargo can write without changing tools.
  # bwrap applies mounts in order; reversing them hides the writable cache. An absent
  # LCARS_STORE_ROOT or unmounted directory contributes no mounts.
  defp store_mounts do
    case store_root() do
      nil ->
        []

      root ->
        [%{"mode" => "ro", "path" => root}] ++
          if File.dir?(Path.join(root, "cache")),
            do: [%{"mode" => "rw", "path" => Path.join(root, "cache")}],
            else: []
    end
  end

  @doc false
  @spec store_root() :: Path.t() | nil
  def store_root do
    case System.get_env("LCARS_STORE_ROOT") do
      root when is_binary(root) and root != "" -> if File.dir?(root), do: root, else: nil
      _unset -> nil
    end
  end

  # The converger freezes SDK environment deltas as data. Sourcing downloaded shell while
  # constructing the sandbox would execute it with the launcher’s authority.
  @doc """
  Serializes `<store>/state/env.d/*.env` as KEY=VALUE lines, in sorted filename order.
  No store/directory/declarations yields an empty string. Read failures log and omit the
  unreadable input; malformed declarations raise. Universal build variables are logged
  and dropped. Values are data passed to --setenv, never shell to source in the launcher.

  When the declarations carry `RUSTUP_HOME` (the shared rustup tree), the result also carries
  `RUSTUP_AUTO_INSTALL=0`, replacing any value a declaration gave it: rustup must never try to
  install into that read-only tree.
  """
  @spec toolchain_env() :: String.t()
  def toolchain_env do
    case store_root() do
      nil ->
        ""

      root ->
        root
        |> Path.join("state/env.d")
        |> read_env_dir()
        |> no_rustup_install()
        |> Enum.join("\n")
    end
  end

  # The shared rustup tree is read-only in the pod. A `rust-toolchain.toml` naming components or
  # a version the tree lacks (`cargo +1.85`, clippy under a minimal profile) makes rustup try to
  # install them into that tree on EVERY `cargo` call: a download, then `could not create temp
  # file`, and the command fails. With auto-install off, the toolchain present answers and a
  # missing component says it is not installed. Added here, at composition, not by the converger:
  # `env.d` is regenerated only when its manifest changes, so an existing `rust.env` would never
  # receive it. Without `RUSTUP_HOME`, the pod has no shared rustup, and gets nothing.
  defp no_rustup_install(pairs) do
    if Enum.any?(pairs, &String.starts_with?(&1, "RUSTUP_HOME=")) do
      Enum.reject(pairs, &String.starts_with?(&1, "RUSTUP_AUTO_INSTALL=")) ++
        ["RUSTUP_AUTO_INSTALL=0"]
    else
      pairs
    end
  end

  # Global CC/CFLAGS-style settings affect unrelated builds and can silently cross-compile
  # native dependencies. Cross-toolchain choices belong in the project’s own build files.
  @universal_build_vars ~w(CC CXX LD AR NM RANLIB STRIP CFLAGS CXXFLAGS LDFLAGS CPPFLAGS)
  @key_re ~r/\A[A-Z_][A-Z0-9_]*\z/

  defp read_env_dir(dir) do
    case File.ls(dir) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".env"))
        |> Enum.sort()
        |> Enum.flat_map(&read_env_file(Path.join(dir, &1)))

      {:error, :enoent} ->
        []

      {:error, reason} ->
        Logger.error(
          "LaunchSpec: toolchain env dir #{dir} present but UNREADABLE (#{inspect(reason)}) — " <>
            "the pod launches WITHOUT its toolchain environment. An installed toolchain it cannot see."
        )

        []
    end
  end

  defp read_env_file(path) do
    case File.read(path) do
      {:ok, body} ->
        body |> String.split("\n") |> Enum.flat_map(&parse_env_line(&1, path))

      {:error, reason} ->
        Logger.error("LaunchSpec: toolchain env file #{path} unreadable (#{inspect(reason)})")
        []
    end
  end

  defp parse_env_line(line, path) do
    trimmed = String.trim(line)

    cond do
      trimmed == "" or String.starts_with?(trimmed, "#") ->
        []

      not String.contains?(trimmed, "=") ->
        raise ArgumentError,
              "LaunchSpec: REFUSAL — #{path} carries a line with no `=`: #{inspect(trimmed)}. " <>
                "This file is KEY=VALUE, never shell. Pod projection refused."

      true ->
        [key, value] = String.split(trimmed, "=", parts: 2)
        validate_env_pair(String.trim(key), value, path)
    end
  end

  # Reject embedded CR/LF rather than injecting another environment entry. The reader splits
  # physical lines first; separate valid KEY=VALUE lines remain separate declarations.
  defp validate_env_pair(key, value, path) do
    cond do
      not Regex.match?(@key_re, key) ->
        raise ArgumentError,
              "LaunchSpec: REFUSAL — #{path} declares #{inspect(key)}, which is not a shell " <>
                "environment name (`[A-Z_][A-Z0-9_]*`). Pod projection refused."

      String.contains?(value, "\n") or String.contains?(value, "\r") ->
        raise ArgumentError,
              "LaunchSpec: SECURITY REFUSAL — newline in a toolchain env value for #{key} " <>
                "(#{path}). Pod projection refused — an injecting value is NOT dropped-and-launched."

      key in @universal_build_vars ->
        # Drop disallowed global build variables so one bad store file does not stop every pod.
        # Malformed syntax still refuses projection.
        Logger.error(
          "LaunchSpec: #{key} DROPPED from #{path} — universal build variables are refused. " <>
            "Set globally they make every pod cross-compile: `pip` succeeds and the import fails " <>
            "later with `Exec format error`, naming nothing. A cross build declares its toolchain " <>
            "in its own build files."
        )

        []

      true ->
        ["#{key}=#{value}"]
    end
  end

  defp opts_mounts(opts), do: Keyword.get(opts || [], :mounts, [])

  # Pin the other face into the pod so source edits/removal cannot change a successful copy.
  # Keep its canonical mount destination for existing pointers. Updating a frozen reference
  # requires relaunching the pod on a completed face.
  defp other_face_reference_mount(opts, cap_profile, pod_dir) do
    with path when is_binary(path) <- other_face_reference_path(opts, cap_profile),
         dir when is_binary(dir) <- pod_dir,
         {:ok, pinned} <- pin_reference_face(path, dir) do
      [%{"mode" => "ro", "path" => pinned, "dst" => path}]
    else
      # Missing reference or pod_dir returns no mount; a failed pin logs and falls back to a live
      # RO bind of the code face, so reference availability is favored over snapshot consistency.
      # Never of the workshop face: see live_reference_mount/2.
      nil ->
        []

      # A refused face is NOT mounted at all: a live mount would hand its planted .git to another
      # pod, whose own Git would then obey it. The pod starts without the reference, and says so.
      {:error, {:untrusted_repo, _, _} = refused} ->
        Logger.error(
          "LaunchSpec: reference face REFUSED (#{inspect(refused)}) — NOT mounted, the pod starts " <>
            "without it"
        )

        []

      _no_pod_dir_or_failed ->
        live_reference_mount(opts, cap_profile)
    end
  end

  # The workshop face is a pod's repository: whatever made its pin fail (a .git changed after the
  # admission, objects the sandbox refused to read), a live bind would hand that .git to another
  # pod, whose own Git would obey it. Pinned or not mounted.
  defp live_reference_mount(opts, cap_profile) do
    case other_face_reference_path(opts, cap_profile) do
      nil ->
        []

      path ->
        if pod_writable?(path, Fleet.Layout.workshop_root()) do
          Logger.error(
            "LaunchSpec: workshop face #{path} NOT pinned — NOT mounted live either, the pod " <>
              "starts without its reference"
          )

          []
        else
          [%{"mode" => "ro", "path" => path}]
        end
    end
  end

  @doc """
  Copies the reference face at its CURRENT head into `<pod_dir>/ref/<basename>` and returns that
  path. `git archive` + `tar`, so the copy carries no `.git` and no back-reference to the source:
  after this call the pod's reference depends on nothing outside the pod. A face under the
  workshop root (option `:workshop_root`, default `Fleet.Layout.workshop_root/0`) is a pod's
  repository: read through the sandboxed upload-pack (option `:wrapper`, as for
  `Fleet.PodRepo.Fetch.fetch/4`), archived in an engine quarantine.
  """
  @spec pin_reference_face(Path.t(), Path.t(), keyword()) :: {:ok, Path.t()} | {:error, term()}
  def pin_reference_face(source, pod_dir, opts \\ []) do
    tarball = engine_tarball()

    with :ok <- archive_reference(source, tarball, opts),
         {:ok, dest} <- extract(tarball, pod_dir, Path.join("ref", Path.basename(source))) do
      _ = File.rm(tarball)
      {:ok, dest}
    else
      {:error, reason} ->
        _ = File.rm(tarball)

        Logger.warning(
          "LaunchSpec: reference face #{source} NOT pinned (#{inspect(reason)}) — the pod falls " <>
            "back to the live bind of a code face, which moves under it; a workshop face is not " <>
            "mounted at all"
        )

        {:error, reason}
    end
  end

  @doc """
  Archives the requested path at a pinned SHA into `<pod_dir>/obj/<digest>/<path>`.
  For a file path this supplies only that version, without `.git` or other tickets’ files,
  so a mandate can be delivered without mounting the ops ledger.

  `<digest>` is fixed-length, taken from `path`: the directory once spelled the path itself
  (`gate-briefs_<name>.md`), so a file name the ops ledger held in 255 bytes overflowed one
  component by its directory's prefix — `enametoolong`, a pod that never starts (beta, 2026-10-04).

  Requires a lowercase 40-hex reference and a repository toplevel. Git resolves the object
  and reports missing references/paths; errors are surfaced rather than yielding an empty mount.
  """
  @spec pin_object(Path.t(), Path.t(), String.t(), String.t()) ::
          {:ok, Path.t()} | {:error, term()}
  def pin_object(source, pod_dir, sha, path)
      when is_binary(source) and is_binary(pod_dir) and is_binary(sha) and is_binary(path) do
    safe = :crypto.hash(:sha256, path) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    tarball = engine_tarball()

    # The mandate is read from the ops ledger, which no pod writes: a face a pod writes is never
    # archived in place.
    with :ok <- require_commit_sha(sha),
         :ok <- refuse_pod_writable(source),
         :ok <- archive_in_place(source, sha, tarball, ["--", path]),
         {:ok, dest} <- extract(tarball, pod_dir, Path.join("obj", safe)) do
      _ = File.rm(tarball)
      {:ok, Path.join(dest, path)}
    else
      {:error, reason} ->
        _ = File.rm(tarball)

        Logger.warning(
          "LaunchSpec: object #{path}@#{String.slice(sha, 0, 7)} NOT pinned from #{source} " <>
            "(#{inspect(reason)}) — the pod cannot be given a provable mandate and must not start"
        )

        {:error, reason}
    end
  end

  # Require a full lowercase object ID; branch names and short refs would let the mandate float.
  defp require_commit_sha(sha) do
    if Regex.match?(~r/\A[0-9a-f]{40}\z/, sha),
      do: :ok,
      else: {:error, {:not_a_commit_sha, sha}}
  end

  # Only the workshop face is mounted read-write in a pod: the engine never runs Git in it. Its HEAD
  # is read by the sandboxed upload-pack into an engine quarantine and archived there, with the
  # engine's configuration only (no filter of the face runs). It is admitted first all the same: a
  # refused face is not mounted at all, even live (a planted .git handed to another pod). The code
  # face is the human's own working tree, with the remotes they choose: archived in place.
  defp archive_reference(source, tarball, opts) do
    workshop_root = Keyword.get(opts, :workshop_root, Fleet.Layout.workshop_root())

    if pod_writable?(source, workshop_root),
      do: archive_from_quarantine(source, tarball, Keyword.take(opts, [:wrapper])),
      else: archive_in_place(source, "HEAD", tarball, [])
  end

  defp archive_from_quarantine(source, tarball, fetch_opts) do
    with :ok <- Fleet.Credentials.UntrustedRepo.check(source, origin: :optional) do
      Fetch.with_quarantine(
        Fetch.scratch_root(),
        &archive_in_quarantine(&1, source, tarball, fetch_opts)
      )
    end
  end

  defp archive_in_quarantine(q, source, tarball, fetch_opts) do
    with {:ok, sha} <- Fetch.fetch(q, source, "HEAD", fetch_opts) do
      archived(
        Shell.git(
          Shell.git_safe_config_args() ++ ["-C", q, "archive", "--format=tar", "-o", tarball, sha],
          env: Fetch.engine_env()
        )
      )
    end
  end

  # git -C walks up to enclosing repositories. Require the source itself to be the toplevel
  # so a plain directory beneath this checkout cannot archive the runtime by accident.
  defp archive_in_place(source, rev, tarball, paths) do
    with :ok <- require_repo_toplevel(source) do
      archived(
        Shell.git(
          Shell.git_safe_config_args() ++
            ["-C", source, "archive", "--format=tar", "-o", tarball, rev] ++ paths,
          env: []
        )
      )
    end
  end

  # The pod_dir outlives its pod: the archive is written among the engine's own files, and
  # extracted into a directory made anew, whose every level is a real directory — a link a
  # previous run left as `ref`, `obj` or the destination would carry the extraction outside.
  defp engine_tarball do
    dir = Path.join(Fetch.scratch_root(), "pins")
    _ = File.mkdir_p(dir)
    _ = File.chmod(dir, 0o700)
    Path.join(dir, "pin-#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}.tar")
  end

  # `ref` and `obj` are the engine's: a link a pod left as either is removed (never followed) and
  # a real directory made in its place.
  defp extract(tarball, pod_dir, rel) do
    [top | _] = Path.split(rel)
    top_path = Path.join(pod_dir, top)

    _ =
      if match?({:ok, %File.Stat{type: :symlink}}, File.lstat(top_path)),
        do: File.rm(top_path)

    with {:ok, dest} <- Fleet.NoFollow.fresh_dir(pod_dir, rel) do
      case Shell.run("tar", ["-xf", tarball, "-C", dest]) do
        {:ok, {_, 0}} -> {:ok, dest}
        other -> {:error, {:extract_failed, other}}
      end
    end
  end

  defp archived({:ok, {_, 0}}), do: :ok
  defp archived(other), do: {:error, {:archive_failed, other}}

  defp refuse_pod_writable(source) do
    if pod_writable?(source, Fleet.Layout.workshop_root()),
      do: {:error, {:pod_writable_source, source}},
      else: :ok
  end

  defp pod_writable?(source, root), do: source == root or String.starts_with?(source, root <> "/")

  defp require_repo_toplevel(source) do
    case Shell.git(["-C", source, "rev-parse", "--show-toplevel"], env: []) do
      {:ok, {out, 0}} ->
        same? = Path.expand(String.trim(out)) == Path.expand(source)
        if same?, do: :ok, else: {:error, {:not_a_face_repo, source, String.trim(out)}}

      other ->
        {:error, {:not_a_face_repo, source, other}}
    end
  end

  @doc """
  Returns the other production face’s existing worktree, using the explicit project slug:
  code gets workshop and workshop gets code. A pod that cloned a face works on that face, judge or
  producer. A producer that cloned another branch (a PR head, its delivery branch, a lot) works
  for its PR's target face, `pr_base_branch`; a judge on such a branch has no reference. An ops
  face, absent slugs and missing worktrees return nil.
  `roots` injects `%{"code" => path, "workshop" => path}`; defaults come from Fleet.Layout.
  """
  @spec other_face_reference_path(keyword(), CapProfile.t(), map()) :: String.t() | nil
  def other_face_reference_path(opts, cap_profile, roots \\ default_face_roots()) do
    with face when face in ["code", "workshop"] <- working_face(opts, cap_profile),
         project when is_binary(project) <- rc_project(opts, cap_profile),
         path = Path.join(Map.fetch!(roots, other_face(face)), project),
         true <- File.dir?(path) do
      path
    else
      _ -> nil
    end
  end

  # `base_branch` stays the cloned branch whatever the dispatch: a resumption reads it to keep its
  # work, so the face cannot be recovered from it alone.
  defp working_face(opts, cap_profile) do
    project = effective_project(opts, cap_profile)

    case Fleet.Layout.face_of(project["base_branch"]) do
      nil -> if producer?(opts, cap_profile), do: Fleet.Layout.face_of(project["pr_base_branch"])
      face -> face
    end
  end

  # The effective kind: the dispatch's stamp, which a step or a rework sets apart from the profile,
  # else the profile's. `pr_base_branch` cannot tell them apart: a PR judge carries it too.
  defp producer?(opts, cap_profile) do
    (Keyword.get(opts || [], :brief_kind) || CapProfile.brief_kind(cap_profile)) == "worker"
  end

  defp other_face("code"), do: "workshop"
  defp other_face("workshop"), do: "code"

  defp default_face_roots,
    do: %{
      "code" => Fleet.Layout.face_root("code"),
      "workshop" => Fleet.Layout.face_root("workshop")
    }

  defp cap_profile_mounts(%CapProfile{metadata: meta}) when is_map(meta) do
    Map.get(meta, "mounts") || Map.get(meta, :mounts) || []
  end

  defp cap_profile_mounts(_), do: []

  # bwrap already exposes /usr; launchers elsewhere need an explicit mount after /home is masked.
  defp system_mounts(claude_launch_path) do
    bin = Path.dirname(claude_launch_path)
    if String.starts_with?(bin, "/usr/"), do: [], else: [%{"mode" => "ro", "path" => bin}]
  end

  defp mounts_env(mounts) when is_list(mounts) do
    case Enum.find(mounts, &mount_has_newline?/1) do
      nil ->
        :ok

      injecting ->
        raise ArgumentError,
              "LaunchSpec: SECURITY REFUSAL — newline in a mount field (LCARS_POD_MOUNTS injection): " <>
                "#{inspect(injecting)}. Pod projection refused — an injecting mount is NOT dropped-and-launched."
    end

    Enum.map_join(mounts, "\n", fn m ->
      mode = bound_mount_mode(Map.get(m, "mode") || Map.get(m, :mode))
      path = Map.get(m, "path") || Map.get(m, :path)

      # An explicit dst produces mode:src:dst; otherwise keep the two-field form.
      case Map.get(m, "dst") || Map.get(m, :dst) do
        nil -> "#{mode}:#{path}"
        dst -> "#{mode}:#{path}:#{dst}"
      end
    end)
  end

  defp mount_has_newline?(m) do
    has_newline?(Map.get(m, "mode") || Map.get(m, :mode)) or
      has_newline?(Map.get(m, "path") || Map.get(m, :path)) or
      has_newline?(Map.get(m, "dst") || Map.get(m, :dst))
  end

  defp has_newline?(v), do: is_binary(v) and String.contains?(v, ["\n", "\r"])
end
