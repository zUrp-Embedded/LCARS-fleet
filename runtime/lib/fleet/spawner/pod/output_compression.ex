defmodule Fleet.Spawner.Pod.OutputCompression do
  @moduledoc """
  Carries token_saver's PreToolUse hook to a pod: the decision, the hook command written in the
  pod's settings (`Pod.Assets.pod_settings_json/4`) and the read-only mount of the brick
  (`LaunchSpec.pod_mounts_env/4`).

  OFF by default. A pod's Bash output is compressed only when ALL of these hold:

    * its role is in `@roles` — the engineer alone, for this trial (judges, the scoper and the
      scribe read diffs and documents: the full output is their work; architects and starfleet are
      interactive sessions);
    * its card does not opt out (`LaunchSpec.output_compression?/1`: card `output_compression`
      AND the fleet knob `:spawner_output_compression` — either may only cut);
    * the administrator named its project in `output_compression_projects` of
      `/etc/lcars/fleet.json` (`Fleet.SystemConfig`, read at boot into
      `:spawner_output_compression_projects`).

  When the decision is no, nothing is written and nothing is mounted: the settings and the launch
  environment are those of a fleet without this module.

  When it is yes but the hook cannot be carried — the calling script is not beside the Claude
  launcher, the brick is not at `brick_home/0`, or a Bash denial of the card cannot be guarded —
  the pod launches uncompressed and the log says why. Compression is never worth a launch.

  The calling script (`token_saver_hook.sh`) lives beside the Claude launcher, a directory the
  sandbox already mounts read-only (`LaunchSpec`, system mounts) or that sits under `/usr`. The
  brick is mounted read-only at its own path, LAST, so no earlier writable mount covers it. The
  pod can therefore rewrite neither what calls the compressor nor the compressor.

  The hook is also given the card's denied Bash prefixes (`Bash(git push --force:*)` →
  `git push --force`): a command that mentions one is left untouched, so the vendor's tool gate
  still sees it as typed. A rewritten command (`python3 …/lcars_wrap.py '<cmd>'`) would no longer
  match the denial's prefix, and the hook's `allow` would let it through. A denial that cannot be
  turned into a plain prefix (all of `Bash`, a wildcard inside) means no hook at all.
  """

  require Logger

  alias Fleet.CapProfile
  alias Fleet.Spawner.Pod.Backend
  alias Fleet.Spawner.Pod.LaunchSpec

  @roles ["engineer"]
  @hook_script "token_saver_hook.sh"
  @hook_timeout_sec 10
  # What a single-quoted shell word carries in bash, sh and fish alike: no quote, no backslash.
  @prefix_re ~r/\A[A-Za-z0-9][A-Za-z0-9 ._\/=@+,:-]*\z/

  @doc """
  Whether this pod's Bash output is to be compressed: role in scope, card AND fleet knob, project
  named by the administrator. Says nothing about whether the hook can be carried (`plan/4`).
  """
  @spec enabled?(term(), keyword() | nil) :: boolean()
  def enabled?(%CapProfile{metadata: %{"name" => role}} = cap_profile, opts)
      when role in @roles do
    LaunchSpec.output_compression?(cap_profile) and project_enabled?(project(opts, cap_profile))
  end

  def enabled?(_cap_profile, _opts), do: false

  @doc "The projects the administrator activated (`:spawner_output_compression_projects`)."
  @spec projects() :: [String.t()]
  def projects do
    case Application.get_env(:lcars_fleet, :spawner_output_compression_projects, []) do
      list when is_list(list) -> Enum.filter(list, &is_binary/1)
      _ -> []
    end
  end

  @doc """
  Where the brick is read on this machine: `:spawner_token_saver_home` (`token_saver_home` of
  `/etc/lcars/fleet.json`), else `Fleet.Layout.token_saver_home/0`.
  """
  @spec brick_home() :: String.t()
  def brick_home,
    do:
      Application.get_env(:lcars_fleet, :spawner_token_saver_home) ||
        Fleet.Layout.token_saver_home()

  @doc "The calling script: `token_saver_hook.sh` beside the Claude launcher."
  @spec hook_script(String.t()) :: String.t()
  def hook_script(claude_launch_path \\ Backend.claude_launch_path()),
    do: Path.join(Path.dirname(claude_launch_path), @hook_script)

  @doc """
  The hook as carried to this pod, or nil: `%{command: …, brick: …}`. Nil when compression is not
  enabled for it, silently; nil with a warning when it is enabled but cannot be carried.
  """
  @spec plan(term(), keyword() | nil, String.t(), String.t()) ::
          %{command: String.t(), brick: String.t()} | nil
  def plan(
        cap_profile,
        opts,
        claude_launch_path \\ Backend.claude_launch_path(),
        home \\ brick_home()
      ) do
    if enabled?(cap_profile, opts) do
      case carry(cap_profile, hook_script(claude_launch_path), home) do
        {:ok, plan} ->
          plan

        {:error, why} ->
          Logger.warning(
            "OutputCompression: #{CapProfile.name(cap_profile)} of " <>
              "#{project(opts, cap_profile)} is activated for Bash output compression but " <>
              "launches UNCOMPRESSED — #{why}"
          )

          nil
      end
    end
  end

  @doc "The hook command for the pod's settings, or nil (`plan/4`)."
  @spec hook_command(term(), keyword() | nil, String.t(), String.t()) :: String.t() | nil
  def hook_command(
        cap_profile,
        opts,
        claude_launch_path \\ Backend.claude_launch_path(),
        home \\ brick_home()
      ) do
    case plan(cap_profile, opts, claude_launch_path, home) do
      %{command: command} -> command
      nil -> nil
    end
  end

  @doc """
  The read-only mount of the brick for `LCARS_POD_MOUNTS`, or `[]`. A brick under `/usr` needs
  none: the sandbox mounts `/usr` read-only.
  """
  @spec mounts(term(), keyword() | nil, String.t(), String.t()) :: [map()]
  def mounts(
        cap_profile,
        opts,
        claude_launch_path \\ Backend.claude_launch_path(),
        home \\ brick_home()
      ) do
    case plan(cap_profile, opts, claude_launch_path, home) do
      %{brick: brick} -> if under_usr?(brick), do: [], else: [%{"mode" => "ro", "path" => brick}]
      nil -> []
    end
  end

  @doc "The settings entry of the hook: PreToolUse on Bash."
  @spec pre_tool_use(String.t()) :: map()
  def pre_tool_use(command) do
    %{
      "matcher" => "Bash",
      "hooks" => [%{"type" => "command", "command" => command, "timeout" => @hook_timeout_sec}]
    }
  end

  @doc """
  The card's denied Bash commands as plain prefixes, or `{:error, entry}` for the first denial no
  prefix can guard (all of `Bash`, a wildcard inside, a character a single-quoted shell word cannot
  carry). Reads the RESOLVED denials: the card's, the baseline's and `git_ops_denied`.
  """
  @spec denied_prefixes(CapProfile.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def denied_prefixes(%CapProfile{} = cap_profile) do
    resolved = CapProfile.with_resolved_disallowed_tools(cap_profile)

    (get_in(resolved.spec, ["scope", "disallowedTools"]) || [])
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case bash_prefix(entry) do
        :other -> {:cont, {:ok, acc}}
        {:prefix, prefix} -> {:cont, {:ok, [prefix | acc]}}
        :unguardable -> {:halt, {:error, inspect(entry)}}
      end
    end)
    |> case do
      {:ok, prefixes} -> {:ok, prefixes |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  rescue
    e -> {:error, "denied tools unresolved (#{Exception.message(e)})"}
  end

  defp bash_prefix("Bash"), do: :unguardable

  defp bash_prefix("Bash(" <> rest) do
    with true <- String.ends_with?(rest, ")"),
         inner = rest |> String.trim_trailing(")") |> strip_wildcard_suffix(),
         false <- String.contains?(inner, "*"),
         true <- Regex.match?(@prefix_re, inner) do
      {:prefix, inner |> String.split() |> Enum.join(" ")}
    else
      _ -> :unguardable
    end
  end

  defp bash_prefix("Bash" <> _), do: :unguardable
  defp bash_prefix(_entry), do: :other

  defp strip_wildcard_suffix(inner) do
    inner
    |> String.trim()
    |> String.replace_suffix(":*", "")
    |> String.replace_suffix(" *", "")
    |> String.trim()
  end

  defp carry(cap_profile, script, home) do
    with :ok <- check(plain_path?(script), "hook script path #{inspect(script)} is not plain"),
         :ok <- check(regular?(script), "hook script #{script} is not a regular file"),
         :ok <- check(plain_path?(home), "brick path #{inspect(home)} is not plain"),
         :ok <- check(directory?(home), "brick #{home} is not a directory"),
         :ok <-
           check(regular?(Path.join(home, "lcars_hook.py")), "brick #{home} has no lcars_hook.py"),
         {:ok, prefixes} <- guard_prefixes(cap_profile) do
      words = [script, home | Enum.map(prefixes, &"'#{&1}'")]
      {:ok, %{command: Enum.join(words, " "), brick: home}}
    end
  end

  defp guard_prefixes(cap_profile) do
    case denied_prefixes(cap_profile) do
      {:ok, prefixes} -> {:ok, prefixes}
      {:error, entry} -> {:error, "Bash denial #{entry} cannot be guarded by a prefix"}
    end
  end

  defp check(true, _why), do: :ok
  defp check(false, why), do: {:error, why}

  defp project(opts, cap_profile) when is_list(opts), do: LaunchSpec.rc_project(opts, cap_profile)
  defp project(_opts, _cap_profile), do: nil

  defp project_enabled?(nil), do: false
  defp project_enabled?(project), do: project in projects()

  # Neither a link nor a path a shell would split: the command is run by the harness's shell.
  defp plain_path?(path),
    do:
      is_binary(path) and Regex.match?(~r{\A/[A-Za-z0-9._/-]+\z}, path) and
        not String.contains?(path, "..")

  defp regular?(path), do: match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
  defp directory?(path), do: match?({:ok, %File.Stat{type: :directory}}, File.lstat(path))

  defp under_usr?(path), do: String.starts_with?(path, "/usr/")
end
