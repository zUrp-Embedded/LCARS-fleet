defmodule Fleet.Spawner.Pod.AssetsSettingsTest do
  @moduledoc """
  Verify permission-mode policy at the sole composer of pod settings.
  """
  use ExUnit.Case, async: true

  alias Fleet.Spawner.Pod.Assets

  defp profile(invocation) do
    %Fleet.CapProfile{
      kind: "CapabilityProfile",
      metadata: %{"name" => "engineer"},
      spec: %{"invocation" => invocation}
    }
  end

  test "default mode: autoMemory OFF, onboarding skipped, NO pre-accepted danger dialog" do
    settings = profile(%{}) |> Assets.pod_settings_json() |> Jason.decode!()

    assert settings["autoMemoryEnabled"] == false
    assert settings["hasCompletedOnboarding"] == true

    # Marketplace controls belong to the launcher’s .claude.json, not this settings file.
    refute Map.has_key?(settings, "extensions")
    refute Map.has_key?(settings, "skipDangerousModePermissionPrompt")
  end

  test "a RESTRICTED mode (plan) ships no pre-accepted dialog either" do
    settings =
      profile(%{"permission_mode" => "plan"}) |> Assets.pod_settings_json() |> Jason.decode!()

    refute Map.has_key?(settings, "skipDangerousModePermissionPrompt")
    assert settings["autoMemoryEnabled"] == false
  end

  test "bypassPermissions: the skip-dialog IS pre-accepted (a headless pod must not hang)" do
    settings =
      profile(%{"permission_mode" => "bypassPermissions"})
      |> Assets.pod_settings_json()
      |> Jason.decode!()

    assert settings["skipDangerousModePermissionPrompt"] == true
    assert settings["autoMemoryEnabled"] == false
  end

  # The vendor CLI holds a peer message when the sender's permission-mode class differs (the bypass
  # seat writing to a default-mode starfleet). Exactly "accept": an unknown value holds everything.
  describe "crossSessionInbound" do
    test "every lifetime scope, bypass or not, accepts cross-session messages" do
      for scope <- ["one-shot", "pipe", "run", "forever", nil],
          mode <- ["bypassPermissions", "plan", "default", nil] do
        invocation =
          %{"lifetime_scope" => scope, "permission_mode" => mode}
          |> Map.reject(fn {_, v} -> is_nil(v) end)

        settings = profile(invocation) |> Assets.pod_settings_json() |> Jason.decode!()

        assert settings["crossSessionInbound"] == "accept",
               "#{inspect(invocation)}: #{inspect(settings["crossSessionInbound"])}"
      end
    end

    test "the fleet's seat (bypassPermissions, host-native architect) carries it" do
      assert {:ok, architect} = Fleet.CapProfile.load("architect")
      seat = Fleet.CapProfile.as_system_seat(architect)
      assert Fleet.Spawner.Pod.LaunchSpec.permission_mode(seat) == "bypassPermissions"

      settings = seat |> Assets.pod_settings_json() |> Jason.decode!()
      assert settings["crossSessionInbound"] == "accept"
    end
  end

  # The vendor's embedded skills that write the harness's settings or start work outside the fleet
  # are refused to the model by `permissions.deny` — in place of `--disable-slash-commands`, which
  # cut every skill, the catalogue's included. Measured on 2.1.321: `Skill(init)` in a `--settings`
  # deny lands in `permission_denials`, even in bypass, and the CLAUDE.md is left intact.
  describe "embedded skills refused to the model" do
    @refused ~w[Skill(init) Skill(update-config) Skill(fewer-permission-prompts) Skill(schedule)
                Skill(loop) Skill(plugin-authoring)]
    @kept ~w(code-review simplify security-review run claude-api dataviz)

    @cards "priv/catalogue*/cap_profile/cap-profiles/*.yaml"
           |> Path.wildcard()
           |> Enum.filter(&(File.read!(&1) =~ ~r/^kind: CapabilityProfile$/m))

    defp shipped_cards do
      for path <- @cards do
        raw = YamlElixir.read_from_file!(path)
        %Fleet.CapProfile{kind: raw["kind"], metadata: raw["metadata"], spec: raw["spec"]}
      end
    end

    defp denials(cap),
      do: cap |> Assets.pod_settings_json() |> Jason.decode!() |> get_in(["permissions", "deny"])

    test "every shipped role, producer or not, is refused exactly the six" do
      cards = shipped_cards()
      assert length(cards) >= 9, "#{length(cards)} cards read — the witness lost its subject"

      for cap <- cards do
        assert Enum.sort(denials(cap) || []) == Enum.sort(@refused), cap.metadata["name"]
      end
    end

    test "whatever the permission mode or lifetime, bypass included" do
      for mode <- ["bypassPermissions", "plan", "default", "acceptEdits"],
          scope <- ["one-shot", "pipe", "forever"] do
        cap = profile(%{"permission_mode" => mode, "lifetime_scope" => scope})
        assert Enum.sort(denials(cap)) == Enum.sort(@refused), "#{mode}/#{scope}"
      end
    end

    test "the other embedded skills stay available" do
      deny = denials(profile(%{}))
      for skill <- @kept, do: refute("Skill(#{skill})" in deny, skill)
      assert Enum.all?(deny, &String.starts_with?(&1, "Skill(")), inspect(deny)
    end

    test "the list is the one the launcher's settings carry" do
      assert Enum.map(Assets.refused_skills(), &"Skill(#{&1})") == denials(profile(%{}))
    end

    # ⚖ captain, 2026-10-24: the fleet's seat runs as an admin would — no refusal at all.
    test "the fleet's seat is refused nothing" do
      assert {:ok, architect} = Fleet.CapProfile.load("architect")
      seat = Fleet.CapProfile.as_system_seat(architect)

      settings = seat |> Assets.pod_settings_json() |> Jason.decode!()
      refute Map.has_key?(settings, "permissions")
      # ... and the architect that is NOT the seat is refused like every other pod
      assert Enum.sort(denials(architect)) == Enum.sort(@refused)
    end
  end

  # A pod with no human answers every approval request with a refusal (`PermissionRequest`, no
  # matcher): measured on 2.1.332, an Edit of `.cargo/mutants.toml` under `default` opens a dialog
  # without it and is refused with it — interactive, in tmux, and under `-p`.
  describe "approval requests" do
    defp with_interlocutor(invocation, who),
      do: profile(invocation) |> Map.update!(:spec, &Map.put(&1, "interlocutor", who))

    defp refusal(cap),
      do:
        cap
        |> Assets.pod_settings_json()
        |> Jason.decode!()
        |> get_in(["hooks", "PermissionRequest"])

    test "a fleet pod refuses them, whatever its mode or lifetime" do
      for mode <- ["bypassPermissions", "default", nil], scope <- ["one-shot", "pipe", nil] do
        invocation =
          %{"lifetime_scope" => scope, "permission_mode" => mode}
          |> Map.reject(fn {_, v} -> is_nil(v) end)

        assert refusal(with_interlocutor(invocation, "fleet")) == [
                 Assets.permission_refusal_hook()
               ],
               inspect(invocation)
      end
    end

    test "a pod that talks to a human keeps its dialogs; the fleet's seat too" do
      for who <- ["human", "both", nil] do
        assert refusal(with_interlocutor(%{"lifetime_scope" => "pipe"}, who)) == nil, inspect(who)
      end

      assert {:ok, architect} = Fleet.CapProfile.load("architect")
      assert refusal(Fleet.CapProfile.as_system_seat(architect)) == nil
    end

    @tag :tmp_dir
    test "the hook answers deny, read from stdin, under sh, bash and fish", %{tmp_dir: dir} do
      %{"hooks" => [%{"type" => "command", "command" => cmd}]} = Assets.permission_refusal_hook()
      request = Path.join(dir, "request.json")
      File.write!(request, ~s({"hook_event_name":"PermissionRequest","tool_name":"Edit"}))

      shells = ["sh", "bash"] ++ List.wrap(System.find_executable("fish"))

      for shell <- shells do
        {out, 0} =
          System.cmd("bash", ["-c", ~s("$SHELL_UNDER_TEST" -c "$HOOK" < "$REQUEST")],
            env: [{"SHELL_UNDER_TEST", shell}, {"HOOK", cmd}, {"REQUEST", request}]
          )

        assert %{
                 "hookSpecificOutput" => %{
                   "hookEventName" => "PermissionRequest",
                   "decision" => %{"behavior" => "deny", "message" => "Refused: " <> _}
                 }
               } = Jason.decode!(out),
               shell
      end
    end
  end

  describe "language" do
    defp talker(interlocutor),
      do: profile(%{}) |> Map.update!(:spec, &Map.put(&1, "interlocutor", interlocutor))

    test "a pod that talks to the human answers in the host's language" do
      for who <- ["human", "both"] do
        settings = talker(who) |> Assets.pod_settings_json("fr") |> Jason.decode!()
        assert settings["language"] == "français"
      end
    end

    test "a pod that only talks to the fleet keeps the model's choice" do
      for who <- ["fleet", nil] do
        settings = talker(who) |> Assets.pod_settings_json("fr") |> Jason.decode!()
        refute Map.has_key?(settings, "language")
      end
    end

    test "no host language, or one that is not a language code: nothing is set" do
      for code <- [nil, "", "C", "POSIX", "fr_FR.UTF-8", "fr; rm"] do
        settings = talker("human") |> Assets.pod_settings_json(code) |> Jason.decode!()
        refute Map.has_key?(settings, "language"), "#{inspect(code)} set a language"
      end
    end

    test "an unlisted code is passed as is; case and spaces do not matter" do
      assert Assets.language_name("pl") == "pl"
      assert Assets.language_name(" FR\n") == "français"
    end
  end

  describe "wake hooks" do
    test "a long-lived pod is woken by the harness: SessionStart watches turn.flag, FileChanged rewakes" do
      for scope <- ["pipe", "run", "forever"] do
        hooks =
          profile(%{"lifetime_scope" => scope})
          |> Assets.pod_settings_json()
          |> Jason.decode!()
          |> Map.fetch!("hooks")

        assert [%{"hooks" => [start]}] = hooks["SessionStart"]
        assert start["command"] =~ ~s(exec bash "$d/wake_hook.sh" session-start "$d/turn.flag"')

        assert [%{"hooks" => [cwd]}] = hooks["CwdChanged"]
        assert cwd["command"] =~ ~s(exec bash "$d/wake_hook.sh" cwd-changed "$d/turn.flag"')

        assert [%{"matcher" => matcher, "hooks" => [changed]}] = hooks["FileChanged"]
        assert Regex.match?(Regex.compile!(matcher), "turn.flag")
        assert changed["asyncRewake"] == true
        assert changed["command"] =~ ~s(exec bash "$d/wake_hook.sh" file-changed "$d/turn.flag"')
      end
    end

    # bwrap: $HOME is the pod dir. host: $HOME is the real home, the pod dir comes in LCARS_POD_DIR.
    @tag :tmp_dir
    test "the hook command reaches the pod dir under bwrap AND on the host", %{tmp_dir: tmp} do
      pod = Path.join(tmp, "pod")
      home = Path.join(tmp, "home")
      File.mkdir_p!(pod)
      File.mkdir_p!(home)
      File.write!(Path.join(pod, "wake_hook.sh"), ~s(echo "$1 $2"\n))

      %{"hooks" => %{"SessionStart" => [%{"hooks" => [%{"command" => cmd}]}]}} =
        profile(%{"lifetime_scope" => "pipe"}) |> Assets.pod_settings_json() |> Jason.decode!()

      flag = Path.join(pod, "turn.flag")

      assert {"session-start #{flag}\n", 0} ==
               System.cmd("bash", ["-c", cmd], env: [{"HOME", pod}, {"LCARS_POD_DIR", nil}])

      assert {"session-start #{flag}\n", 0} ==
               System.cmd("bash", ["-c", cmd], env: [{"HOME", home}, {"LCARS_POD_DIR", pod}])

      # the harness may hand the command to a POSIX sh, or to the human's fish on a host pod
      assert {"session-start #{flag}\n", 0} ==
               System.cmd("sh", ["-c", cmd], env: [{"HOME", home}, {"LCARS_POD_DIR", pod}])

      if fish = System.find_executable("fish") do
        assert {"session-start #{flag}\n", 0} ==
                 System.cmd(fish, ["-c", cmd], env: [{"HOME", home}, {"LCARS_POD_DIR", pod}])
      end
    end

    @tag :tmp_dir
    test "provisioning the hook removes a Monitor-era watch.sh left in the pod dir", %{
      tmp_dir: dir
    } do
      File.write!(Path.join(dir, "watch.sh"), "old")
      assert :ok = Assets.provision_wake_hook(%{pod_dir: dir})
      refute File.exists?(Path.join(dir, "watch.sh"))
      assert File.exists?(Path.join(dir, "wake_hook.sh"))
    end

    test "a one-shot judge gets no wake hook: it dies at submit_result" do
      for invocation <- [%{"lifetime_scope" => "one-shot"}, %{}] do
        settings = profile(invocation) |> Assets.pod_settings_json() |> Jason.decode!()
        refute Map.has_key?(settings, "hooks")
      end
    end
  end

  # Chantier deck-jauges (2026-10-19): the statusLine keeps the quota snapshot and draws the context
  # gauge. It is the launcher's sibling — the only directory of ours the sandbox mounts.
  describe "statusLine" do
    test "every pod gets the script beside the Claude launcher, as a command" do
      settings = profile(%{}) |> Assets.pod_settings_json(nil) |> Jason.decode!()

      assert settings["statusLine"] == %{
               "type" => "command",
               "command" =>
                 Path.join(
                   Path.dirname(Fleet.Spawner.Pod.Backend.claude_launch_path()),
                   "pod_statusline.sh"
                 )
             }
    end

    # Beta, 2026-10-19: the script was in bin/ but not in the release manifest — every pod's statusLine
    # named a file the installation never laid down. What the default names must SHIP.
    test "the script the default statusLine names ships with the release (etc/release.manifest)" do
      name = Path.basename(Fleet.Spawner.Pod.Assets.default_statusline())
      manifest = File.read!(Path.join(File.cwd!(), "etc/release.manifest"))

      assert Regex.match?(~r/^#{Regex.escape(name)}\s+exec\b/m, manifest),
             "#{name} is not shipped as exec by etc/release.manifest"

      assert File.regular?(Path.join(File.cwd!(), "bin/#{name}"))
    end

    test "an explicit path is used as is" do
      settings =
        profile(%{})
        |> Assets.pod_settings_json(nil, "/opt/lcars/runtime/bin/pod_statusline.sh")
        |> Jason.decode!()

      assert settings["statusLine"]["command"] == "/opt/lcars/runtime/bin/pod_statusline.sh"
    end

    test "a path that would be a shell command, or a relative one, sets no statusLine" do
      for bad <- [
            "/usr/local/x y/pod_statusline.sh",
            "/usr/local/bin/x;rm -rf ~",
            "pod_statusline.sh",
            "",
            nil
          ] do
        settings = profile(%{}) |> Assets.pod_settings_json(nil, bad) |> Jason.decode!()
        refute Map.has_key?(settings, "statusLine"), "accepted #{inspect(bad)}"
      end
    end
  end
end
