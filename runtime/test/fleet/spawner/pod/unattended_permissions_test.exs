defmodule Fleet.Spawner.Pod.UnattendedPermissionsTest do
  @moduledoc """
  No pod of the fleet's catalogues can wait for a human's approval, and the fleet's interdicts
  are projected as they were.

  Every card of `runtime/priv/catalogue` and `catalogues/embedded` is projected the way a spawn
  projects it: the permission mode `Pod.LaunchEnv` exports (`LaunchSpec.permission_mode/1`), the
  settings `Pod.Assets.pod_settings_json/4` writes, and the argv `bin/claude_launch.sh` composes
  from both, against a stub `claude`.

  WAIT-FREE (`wait_reasons/2` returns nothing) means, for what the vendor would otherwise turn
  into a dialog:

    * the mode is one measured not to wait (`default`, `bypassPermissions`, Claude Code 2.1.332);
      a mode nobody measured is refused, not presumed;
    * `bypassPermissions` comes with its start dialog pre-accepted
      (`skipDangerousModePermissionPrompt`);
    * no `ask` rule and no settings-side `defaultMode` (an `ask` rule opens a dialog in any mode);
    * a `PermissionRequest` hook with no matcher answers `deny`: any request left — a sensitive
      file under `default`, a tool outside the pre-approved list — comes back to the agent as a
      refusal. The hook's command is RUN here, under `sh` and `bash`, on a request like the
      vendor's, and its answer parsed.
  """
  use ExUnit.Case, async: true

  alias Fleet.CapProfile
  alias Fleet.Spawner.Pod.Assets
  alias Fleet.Spawner.Pod.LaunchSpec

  @launcher Path.expand("bin/claude_launch.sh")
  @launcher_path "/opt/lcars/runtime/bin/claude_launch.sh"

  @catalogues [
    {"runtime/priv/catalogue", Path.expand("priv/catalogue/cap_profile/cap-profiles")},
    {"catalogues/embedded", Path.expand("../catalogues/embedded/cap_profile/cap-profiles")}
  ]

  @cards for {catalogue, dir} <- @catalogues,
             path <- Path.wildcard(Path.join(dir, "*.yaml")),
             File.read!(path) =~ ~r/^kind: CapabilityProfile$/m,
             do: {catalogue, path}

  @measured_modes ["default", "bypassPermissions"]

  # What the vendor writes on the hook's stdin (2.1.332), trimmed to the fields a refusal reads.
  @request %{
    "hook_event_name" => "PermissionRequest",
    "permission_mode" => "default",
    "tool_name" => "Edit",
    "tool_input" => %{"file_path" => "/w/.cargo/mutants.toml"}
  }

  # THE INTERDICTS AS THEY WERE PROJECTED BEFORE THE MODE CHANGED — literal, never recomputed by
  # the code under test. The engineer's is the list a live engineer pod received from `main`
  # (its `.cap-profile.json`, 2026-12-02); the others are the same composition: the card's
  # `disallowedTools`, the baseline `git-denied.yaml`, then the card's `git_ops_denied`.
  @base ~w(web_search web_fetch code_execution bash_code_execution text_editor_code_execution
           tool_search_python tool_search_bash WebSearch WebFetch)
  @baseline [
    "Bash(git push --force:*)",
    "Bash(git push -f:*)",
    "Bash(git push --force-with-lease:*)",
    "Bash(git reset --hard:*)",
    "Bash(git branch -D:*)",
    "Bash(git rebase main:*)",
    "Bash(git rebase master:*)",
    "Bash(git checkout main:*)",
    "Bash(git checkout master:*)"
  ]
  @disallowed %{
    "engineer" => @base ++ @baseline ++ ["Bash(git push:*)"],
    "scribe" => @base ++ @baseline ++ ["Bash(git push:*)"],
    "qualifier" =>
      @base ++ @baseline ++ ["Bash(git push:*)", "Bash(git rebase:*)", "Bash(git commit:*)"],
    "reviewer" =>
      @base ++ @baseline ++ ["Bash(git push:*)", "Bash(git rebase:*)", "Bash(git commit:*)"],
    "scoper" =>
      @base ++
        @baseline ++
        ["Bash(git push:*)", "Bash(git reset:*)", "Bash(git rebase:*)", "Bash(git commit:*)"]
  }

  @refused_skills ~w[Skill(init) Skill(update-config) Skill(fewer-permission-prompts)
                     Skill(schedule) Skill(loop) Skill(plugin-authoring)]

  defp card(path) do
    raw = YamlElixir.read_from_file!(path)
    %CapProfile{kind: raw["kind"], metadata: raw["metadata"], spec: raw["spec"]}
  end

  defp cards, do: Enum.map(@cards, fn {catalogue, path} -> {catalogue, card(path)} end)
  defp name(cap), do: cap.metadata["name"]
  defp settings(cap), do: cap |> Assets.pod_settings_json() |> Jason.decode!()

  defp without_mode(cap),
    do: update_in(cap.spec["invocation"], &Map.delete(&1 || %{}, "permission_mode"))

  # ── the predicate ────────────────────────────────────────────────────────────────────────────

  # The reasons a pod launched with `mode` and `settings` could wait for a human; [] = wait-free.
  defp wait_reasons(mode, settings) do
    perms = settings["permissions"] || %{}
    start_dialog_open? = settings["skipDangerousModePermissionPrompt"] != true

    checks = [
      {mode not in @measured_modes,
       "mode #{inspect(mode)} is not one measured to never open a dialog"},
      {mode == "bypassPermissions" and start_dialog_open?,
       "bypassPermissions without skipDangerousModePermissionPrompt: the start dialog waits"},
      {Map.get(perms, "ask", []) != [], "ask rules #{inspect(perms["ask"])} open a dialog"},
      {Map.has_key?(perms, "defaultMode"),
       "a settings-side defaultMode #{inspect(perms["defaultMode"])}"},
      {not refuses_every_request?(settings),
       "no PermissionRequest hook answers deny to every request: a dialog would wait"}
    ]

    for {true, reason} <- checks, do: reason
  end

  defp refuses_every_request?(settings) do
    entries = get_in(settings, ["hooks", "PermissionRequest"]) || []

    Enum.any?(entries, fn entry ->
      entry["matcher"] in [nil, "", "*"] and
        Enum.any?(entry["hooks"] || [], &(&1["type"] == "command" and denies?(&1["command"])))
    end)
  end

  # Runs the hook command as the harness would, the request on its stdin, under sh and bash.
  defp denies?(command) when is_binary(command) do
    dir = Path.join(System.tmp_dir!(), "unattended-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    request = Path.join(dir, "request.json")
    File.write!(request, Jason.encode!(@request))

    try do
      Enum.all?(["sh", "bash"], fn shell ->
        run = ~s("$SHELL_UNDER_TEST" -c "$HOOK" < "$REQUEST")
        env = [{"SHELL_UNDER_TEST", shell}, {"HOOK", command}, {"REQUEST", request}]

        case System.cmd("bash", ["-c", run], env: env, stderr_to_stdout: true) do
          {out, 0} ->
            match?(
              {:ok,
               %{
                 "hookSpecificOutput" => %{
                   "hookEventName" => "PermissionRequest",
                   "decision" => %{"behavior" => "deny", "message" => m}
                 }
               }}
              when is_binary(m) and m != "",
              Jason.decode(out)
            )

          _ ->
            false
        end
      end)
    after
      File.rm_rf!(dir)
    end
  end

  defp denies?(_), do: false

  # ── the launcher, as claude_launch_tools_test runs it ───────────────────────────────────────

  defp launch!(cap, dir) do
    pod = Path.join(dir, "#{name(cap)}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(pod, ".lcars"))
    File.write!(Path.join(pod, ".lcars/system-prompt.md"), "# SP\n")
    File.write!(Path.join(pod, ".lcars/settings.json"), Assets.pod_settings_json(cap))

    resolved = CapProfile.with_resolved_disallowed_tools(cap)
    File.write!(Path.join(pod, ".cap-profile.json"), Jason.encode!(Map.from_struct(resolved)))

    stub = Path.join(dir, "claude-stub")

    File.write!(stub, """
    #!/usr/bin/env bash
    [[ "${1:-}" == "--version" ]] && { echo "2.1.332 (Claude Code)"; exit 0; }
    printf 'ARG:%s\\n' "$@"
    """)

    File.chmod!(stub, 0o755)

    env = [
      {"LCARS_CLAUDE_BIN", stub},
      {"LCARS_JQ_BIN", System.find_executable("jq")},
      {"LCARS_POD_SESSION_ID", "sid"},
      {"LCARS_POD_SESSION_NAME_PREFIX", "bench_#{name(cap)}"},
      {"LCARS_POD_REMOTE_CONTROL", "false"},
      {"LCARS_POD_HOME", nil},
      {"LCARS_POD_CWD", nil},
      # what Pod.LaunchEnv exports for this card
      {"LCARS_PERMISSION_MODE", LaunchSpec.permission_mode(cap)},
      {"LCARS_SETTING_SOURCES", nil},
      {"LCARS_SKILLS_PLUGIN_DIR", nil},
      {"TMUX", nil}
    ]

    {out, 0} = System.cmd("bash", [@launcher, name(cap), "pod-1", pod], env: env)
    for "ARG:" <> arg <- String.split(out, "\n", trim: true), do: arg
  end

  defp flag(argv, f) do
    case Enum.find_index(argv, &(&1 == f)) do
      nil -> nil
      i -> Enum.at(argv, i + 1)
    end
  end

  # ── criterion 2: no pod can wait ─────────────────────────────────────────────────────────────

  test "the witness: both catalogues are read, five cards each, all of them `fleet`" do
    for {catalogue, _dir} <- @catalogues do
      names = for {^catalogue, cap} <- cards(), do: name(cap)
      assert Enum.sort(names) == ~w(engineer qualifier reviewer scoper scribe), catalogue
    end

    assert Enum.all?(cards(), fn {_, cap} -> CapProfile.interlocutor(cap) == "fleet" end)
  end

  @tag :tmp_dir
  test "every card of both catalogues projects a wait-free launch", %{tmp_dir: dir} do
    for {catalogue, cap} <- cards() do
      argv = launch!(cap, dir)
      mode = flag(argv, "--permission-mode")
      settings_file = flag(argv, "--settings")

      assert mode == LaunchSpec.permission_mode(cap), "#{catalogue}/#{name(cap)}"
      assert settings_file, "#{catalogue}/#{name(cap)}: no --settings passed"

      reasons = wait_reasons(mode, settings_file |> File.read!() |> Jason.decode!())
      assert reasons == [], "#{catalogue}/#{name(cap)} can wait: #{inspect(reasons)}"
    end
  end

  test "the producers write what the vendor classes sensitive: engineer and scribe bypass" do
    for {catalogue, cap} <- cards() do
      expected = if name(cap) in ~w(engineer scribe), do: "bypassPermissions", else: "default"
      assert LaunchSpec.permission_mode(cap) == expected, "#{catalogue}/#{name(cap)}"
    end
  end

  describe "the predicate bites" do
    defp engineer, do: cards() |> Enum.find(fn {_, c} -> name(c) == "engineer" end) |> elem(1)

    test "the projection of `main` — default mode, no refusal hook — can wait" do
      for {_, cap} <- cards() do
        before = settings(without_mode(cap)) |> Map.delete("hooks")
        assert wait_reasons("default", before) != [], name(cap)
      end
    end

    test "a pod that talks to a human keeps its dialogs, so it is not wait-free" do
      human = put_in(engineer().spec["interlocutor"], "human") |> without_mode()
      assert ["no PermissionRequest hook" <> _] = wait_reasons("default", settings(human))
    end

    test "bypass with its start dialog not pre-accepted" do
      s = settings(engineer()) |> Map.delete("skipDangerousModePermissionPrompt")
      assert ["bypassPermissions without" <> _] = wait_reasons("bypassPermissions", s)
    end

    test "an ask rule, a settings defaultMode, an unmeasured mode" do
      s = settings(engineer())
      assert [_] = wait_reasons("default", put_in(s, ["permissions", "ask"], ["Edit"]))
      assert [_] = wait_reasons("default", put_in(s, ["permissions", "defaultMode"], "default"))

      for mode <- ~w(acceptEdits plan dontAsk auto) do
        assert ["mode " <> _] = wait_reasons(mode, s), mode
      end
    end

    test "a hook that allows, one with a matcher, one that fails" do
      s = settings(engineer())
      [%{"hooks" => [hook]} = entry] = s["hooks"]["PermissionRequest"]

      allow = String.replace(hook["command"], ~s("behavior":"deny"), ~s("behavior":"allow"))
      refute allow == hook["command"]

      for bad <- [
            [%{entry | "hooks" => [%{hook | "command" => allow}]}],
            [Map.put(entry, "matcher", "Bash")],
            [%{entry | "hooks" => [%{hook | "command" => "exit 1"}]}],
            [%{entry | "hooks" => [%{hook | "command" => "cat >/dev/null; echo {}"}]}]
          ] do
        assert [_] = wait_reasons("default", put_in(s, ["hooks", "PermissionRequest"], bad)),
               inspect(bad)
      end
    end
  end

  test "the refusal is beside the wake hooks of a long-lived pod, which stay as they are" do
    for {_, cap} <- cards(), CapProfile.lifetime_scope(cap) == "pipe" do
      hooks = settings(cap)["hooks"]

      assert Map.keys(hooks) |> Enum.sort() ==
               ~w(CwdChanged FileChanged PermissionRequest SessionStart)

      assert Map.delete(hooks, "PermissionRequest") ==
               settings(put_in(cap.spec["interlocutor"], "human"))["hooks"]
    end
  end

  # ── criterion 3: the interdicts are projected as they were ──────────────────────────────────

  @tag :tmp_dir
  test "--disallowedTools of every card is the list projected before the change", %{tmp_dir: dir} do
    for {catalogue, cap} <- cards() do
      argv = launch!(cap, dir)
      expected = Map.fetch!(@disallowed, name(cap))

      assert flag(argv, "--disallowedTools") == Enum.join(expected, ","),
             "#{catalogue}/#{name(cap)}"

      assert launch!(without_mode(cap), dir) |> flag("--disallowedTools") ==
               flag(argv, "--disallowedTools")
    end
  end

  test "permissions.deny (the refused skills) is unchanged, mode or not" do
    for {catalogue, cap} <- cards() do
      deny = get_in(settings(cap), ["permissions", "deny"])
      assert Enum.sort(deny) == Enum.sort(@refused_skills), "#{catalogue}/#{name(cap)}"
      assert deny == get_in(settings(without_mode(cap)), ["permissions", "deny"])
      refute Map.has_key?(settings(cap)["permissions"], "allow"), "#{catalogue}/#{name(cap)}"
    end
  end

  test "the bwrap mounts: same containment, no card mount, the same LCARS_POD_MOUNTS" do
    opts = [
      mounts: [
        %{"mode" => "rw", "path" => "/home/acme"},
        %{"mode" => "ro", "path" => "/srv/ref/acme-docs"}
      ]
    ]

    for {catalogue, cap} <- cards() do
      assert cap.metadata["containment"] == "bwrap", "#{catalogue}/#{name(cap)}"
      assert cap.metadata["mounts"] == nil, "#{catalogue}/#{name(cap)}"

      projected = LaunchSpec.pod_mounts_env(cap, opts, @launcher_path)
      assert projected == LaunchSpec.pod_mounts_env(without_mode(cap), opts, @launcher_path)

      assert String.split(projected, "\n") |> Enum.take(1) == ["ro:/opt/lcars/runtime/bin"]

      assert String.split(projected, "\n") |> Enum.take(-2) ==
               ["rw:/home/acme", "ro:/srv/ref/acme-docs"]
    end
  end
end
