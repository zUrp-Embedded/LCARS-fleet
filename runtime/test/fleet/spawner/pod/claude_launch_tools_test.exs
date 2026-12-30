defmodule Fleet.Spawner.Pod.ClaudeLaunchToolsTest do
  @moduledoc """
  The tools the vendor CLI offers a pod, as `bin/claude_launch.sh` composes them for every SHIPPED
  card (`priv/catalogue*/cap_profile/cap-profiles`), resolved and written to `.cap-profile.json` the
  way `Fleet.Spawner.Pod` writes it, then launched against a stub `claude` that prints its argv.

  A role with no human in front (`interlocutor: fleet`) is offered its profile's built-in tools and
  no other: `--tools` restricts the built-in set, loaded and deferred alike, where `--allowedTools`
  only pre-approves. The MCP tools stay outside `--tools` and inside `--allowedTools`. A role that
  talks to a human (`both`, `human`) keeps the argv it had before `--tools` existed, byte for byte.
  """
  use ExUnit.Case, async: true

  alias Fleet.CapProfile
  alias Fleet.CapProfile.Schema

  @launcher Path.expand("bin/claude_launch.sh")
  @runtime_mcp ["mcp__fleet__get_work_item", "mcp__fleet__submit_result"]

  @cards "priv/catalogue*/cap_profile/cap-profiles/*.yaml"
         |> Path.wildcard()
         |> Enum.filter(&(File.read!(&1) =~ ~r/^kind: CapabilityProfile$/m))

  defp card(path) do
    raw = YamlElixir.read_from_file!(path)
    %CapProfile{kind: raw["kind"], metadata: raw["metadata"], spec: raw["spec"]}
  end

  defp cards, do: Enum.map(@cards, &card/1)
  defp name(cap), do: cap.metadata["name"]
  defp by(who), do: Enum.filter(cards(), &(CapProfile.interlocutor(&1) in who))

  # Writes the pod dir the launcher reads (resolved profile, SP file) and returns the stub's argv.
  defp launch!(cap, dir) do
    pod = Path.join(dir, name(cap))
    File.mkdir_p!(Path.join(pod, ".lcars"))

    resolved = CapProfile.with_resolved_disallowed_tools(cap)
    File.write!(Path.join(pod, ".cap-profile.json"), Jason.encode!(Map.from_struct(resolved)))

    {exec_launcher!(pod, dir, name(cap)), pod, resolved}
  end

  # Runs the launcher on a pod dir that already holds its `.cap-profile.json`; returns the argv.
  defp exec_launcher!(pod, dir, role) do
    File.mkdir_p!(Path.join(pod, ".lcars"))
    File.write!(Path.join(pod, ".lcars/system-prompt.md"), "# SP\n")

    stub = Path.join(dir, "claude-stub")

    File.write!(stub, """
    #!/usr/bin/env bash
    [[ "${1:-}" == "--version" ]] && { echo "2.1.321 (Claude Code)"; exit 0; }
    printf 'ARG:%s\\n' "$@"
    """)

    File.chmod!(stub, 0o755)

    env = [
      {"LCARS_CLAUDE_BIN", stub},
      {"LCARS_JQ_BIN", System.find_executable("jq")},
      {"LCARS_POD_SESSION_ID", "sid"},
      {"LCARS_POD_SESSION_NAME_PREFIX", "bench_#{role}"},
      {"LCARS_POD_REMOTE_CONTROL", "false"},
      {"LCARS_POD_HOME", nil},
      {"LCARS_POD_CWD", nil},
      {"LCARS_PERMISSION_MODE", nil},
      {"LCARS_SETTING_SOURCES", nil},
      {"LCARS_SKILLS_PLUGIN_DIR", nil},
      {"TMUX", nil}
    ]

    {out, 0} = System.cmd("bash", [@launcher, role, "pod-1", pod], env: env)

    for "ARG:" <> arg <- String.split(out, "\n", trim: true), do: arg
  end

  # The argv the launcher composed before `--tools`, from the profile's own fields: what a `both`
  # or `human` role must still get. `tools` inserts `--tools` where a `fleet` role gets it.
  defp expected_argv(cap, pod, resolved, tools) do
    inv = cap.spec["invocation"] || %{}
    scope = resolved.spec["scope"]
    sp = Path.join(pod, ".lcars/system-prompt.md")

    # The card's `system_prompt_mode` decides, never its name; absent = replace.
    sp_flag =
      case inv["system_prompt_mode"] do
        "append" -> "--append-system-prompt-file"
        nil -> "--system-prompt-file"
        "replace" -> "--system-prompt-file"
      end

    Enum.concat([
      [
        "--session-id",
        "sid",
        sp_flag,
        sp,
        "--permission-mode",
        inv["permission_mode"] || "default"
      ],
      if(tools, do: ["--tools", tools], else: []),
      ["--allowedTools", Enum.join(scope["allowedTools"] ++ @runtime_mcp, ",")],
      ["--disallowedTools", Enum.join(scope["disallowedTools"], ",")],
      if(inv["model"], do: ["--model", inv["model"]], else: []),
      if(inv["effort"], do: ["--effort", inv["effort"]], else: []),
      ["--setting-sources", "project,local"]
    ])
  end

  defp native(cap) do
    cap.spec["scope"]["allowedTools"]
    |> Enum.reject(&String.starts_with?(&1, "mcp__"))
    |> Enum.map(&String.replace(&1, ~r/\(.*$/, ""))
    |> Enum.uniq()
  end

  defp flag(argv, f) do
    case Enum.find_index(argv, &(&1 == f)) do
      nil -> nil
      i -> Enum.at(argv, i + 1)
    end
  end

  test "the witness: the shipped cards split along `interlocutor` as the decision says" do
    assert by(["fleet"]) |> Enum.map(&name/1) |> Enum.sort() ==
             ~w(chief engineer gatekeeper qualifier reviewer scoper scribe)

    assert by(["both", "human"]) |> Enum.map(&name/1) |> Enum.sort() ==
             ~w(admiral architect starfleet)
  end

  @tag :tmp_dir
  test "chief, the pod the captain intercepted: --tools is its profile's list, word for word",
       %{tmp_dir: dir} do
    chief = Enum.find(cards(), &(name(&1) == "chief"))
    {argv, _pod, _} = launch!(chief, dir)

    assert flag(argv, "--tools") ==
             "Read,Glob,Grep,Edit,Write,Monitor,ToolSearch,Bash,TaskCreate,TaskUpdate,TaskList,TaskGet,TaskStop"

    refute flag(argv, "--tools") =~ ~r/AskUserQuestion|Agent|Workflow|SendMessage|CronCreate/
  end

  @tag :tmp_dir
  test "every `fleet` card: --tools = its native allowedTools, nothing else, and once",
       %{tmp_dir: dir} do
    for cap <- by(["fleet"]) do
      {argv, pod, resolved} = launch!(cap, dir)
      tools = Enum.join(native(cap), ",")

      assert Enum.count(argv, &(&1 == "--tools")) == 1, "#{name(cap)}: --tools not passed once"
      assert flag(argv, "--tools") == tools, "#{name(cap)}: --tools is not the profile's list"
      assert argv == expected_argv(cap, pod, resolved, tools), "#{name(cap)}: argv drifted"
    end
  end

  @tag :tmp_dir
  test "every `fleet` card keeps its MCP tools: pre-approved, never cut by the built-in list",
       %{tmp_dir: dir} do
    for cap <- by(["fleet"]) do
      {argv, _pod, _} = launch!(cap, dir)
      tools = String.split(flag(argv, "--tools"), ",")
      allowed = String.split(flag(argv, "--allowedTools"), ",")

      profile_mcp =
        Enum.filter(cap.spec["scope"]["allowedTools"], &String.starts_with?(&1, "mcp__"))

      for t <- @runtime_mcp ++ profile_mcp do
        assert t in allowed, "#{name(cap)}: #{t} not in --allowedTools"
      end

      refute Enum.any?(tools, &String.starts_with?(&1, "mcp__")),
             "#{name(cap)}: an MCP name in --tools"

      # ToolSearch loads the deferred tools, MCP ones included: listed in the profile, it survives.
      if "ToolSearch" in cap.spec["scope"]["allowedTools"] do
        assert "ToolSearch" in tools, "#{name(cap)}: ToolSearch dropped"
      end
    end
  end

  @tag :tmp_dir
  test "every `both`/`human` card: the argv it had before, no --tools", %{tmp_dir: dir} do
    for cap <- by(["both", "human"]) do
      {argv, pod, resolved} = launch!(cap, dir)

      refute "--tools" in argv, "#{name(cap)}: a human-facing role got --tools"
      assert argv == expected_argv(cap, pod, resolved, nil), "#{name(cap)}: argv changed"
    end
  end

  # `spec.scope.fleet_tools: false` drops the fleet pair from the launcher's argv — the probe's
  # profile, posted without the fleet's runtime, says it. A catalogue card must NOT be able to: the
  # pair is the runtime invariant that keeps a pod able to answer. The schema refusing the key is
  # what holds it; the day the key is added to the schema, this test is the one that says what it
  # opens.
  test "no catalogue card can drop the fleet pair: the schema refuses spec.scope.fleet_tools" do
    validate = fn map ->
      {result, _log} = ExUnit.CaptureLog.with_log(fn -> Schema.validate(map, :cap_profile) end)
      result
    end

    # Only the cards the schema admits as shipped: the refusal below is then the key's alone.
    admitted =
      @cards
      |> Enum.map(&{Path.basename(&1), YamlElixir.read_from_file!(&1)})
      |> Enum.filter(fn {_file, raw} -> validate.(raw) == :ok end)

    assert "engineer.yaml" in Enum.map(admitted, &elem(&1, 0))

    for {file, raw} <- admitted, v <- [false, true] do
      with_key = put_in(raw, ["spec", "scope", "fleet_tools"], v)

      assert {:error, :invalid_schema} = validate.(with_key),
             "#{file}: a card declaring fleet_tools: #{v} was admitted"
    end
  end

  test "the SP mode: the architect is the only shipped card that declares append" do
    modes = Map.new(cards(), &{name(&1), get_in(&1.spec, ["invocation", "system_prompt_mode"])})

    assert modes["architect"] == "append"

    for {role, mode} <- modes, role != "architect" do
      assert mode in [nil, "replace"], "#{role}: system_prompt_mode #{inspect(mode)}"
    end
  end

  # The profile as the fleet derives it for an architect pod: resolved from the catalogue (schema
  # validated, default modops composed), the system repo's seat derivation on top, written to
  # `.cap-profile.json` the way `Fleet.Spawner.Pod` writes it in `:allocating`.
  @tag :tmp_dir
  test "the architect, as the fleet derives it: its .cap-profile.json carries append, the launcher appends",
       %{tmp_dir: dir} do
    assert {:ok, architect} = CapProfile.resolve(CapProfile, "architect")

    for {label, cap} <- [project: architect, system_seat: CapProfile.as_system_seat(architect)] do
      pod = Path.join(dir, "architect-#{label}")
      File.mkdir_p!(pod)
      resolved = CapProfile.with_resolved_disallowed_tools(cap)
      json = Jason.encode!(Map.from_struct(resolved), pretty: true)
      File.write!(Path.join(pod, ".cap-profile.json"), json)

      assert get_in(Jason.decode!(json), ["spec", "invocation", "system_prompt_mode"]) == "append",
             "#{label}: .cap-profile.json lost the architect's system_prompt_mode"

      argv = exec_launcher!(pod, dir, "architect")
      sp = Path.join(pod, ".lcars/system-prompt.md")

      assert flag(argv, "--append-system-prompt-file") == sp, "#{label}: not launched in append"
      refute "--system-prompt-file" in argv, "#{label}: both SP flags passed"
      refute Enum.any?(argv, &(&1 =~ "# SP")), "#{label}: the SP text entered the argv"
    end
  end
end
