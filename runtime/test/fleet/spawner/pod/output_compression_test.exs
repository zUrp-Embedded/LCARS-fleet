defmodule Fleet.Spawner.Pod.OutputCompressionTest do
  @moduledoc """
  Bash output compression reaches a pod only where the administrator activated its project, and
  only an engineer: the settings and the mounts of every other pod are those of a fleet without it.
  The cards are the SHIPPED ones (`priv/catalogue*/cap_profile/cap-profiles`), the calling script and
  the brick are the shipped ones too (`bin/token_saver_hook.sh`, `vendor/token_saver`).
  """
  # Serial: these tests change node-global application settings.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Fleet.TestEnv, only: [put_env_restoring: 3, restore_env_on_exit: 2]

  alias Fleet.Spawner.Pod.Assets
  alias Fleet.Spawner.Pod.LaunchSpec
  alias Fleet.Spawner.Pod.OutputCompression

  @project "lcars-fleet"
  @statusline "/opt/lcars/runtime/bin/pod_statusline.sh"

  @cards "priv/catalogue*/cap_profile/cap-profiles/*.yaml"
         |> Path.wildcard()
         |> Enum.filter(&(File.read!(&1) =~ ~r/^kind: CapabilityProfile$/m))

  defp card(path) do
    raw = YamlElixir.read_from_file!(path)
    %Fleet.CapProfile{kind: raw["kind"], metadata: raw["metadata"], spec: raw["spec"]}
  end

  defp cards, do: Enum.map(@cards, &card/1)
  defp engineer, do: Enum.find(cards(), &(&1.metadata["name"] == "engineer"))
  defp others, do: Enum.reject(cards(), &(&1.metadata["name"] == "engineer"))

  # The shipped script and brick, read where a launcher directory and a brick home would hold them.
  setup do
    launcher = Path.expand("bin/claude_launch.sh")
    brick = Path.expand("vendor/token_saver")
    assert File.regular?(OutputCompression.hook_script(launcher))
    assert File.regular?(Path.join(brick, "lcars_hook.py"))

    restore_env_on_exit(:lcars_fleet, :spawner_output_compression_projects)
    Application.delete_env(:lcars_fleet, :spawner_output_compression_projects)
    put_env_restoring(:lcars_fleet, :spawner_token_saver_home, brick)
    put_env_restoring(:lcars_fleet, :spawner_output_compression, true)

    %{launcher: launcher, brick: brick, opts: [project_slug: @project]}
  end

  defp activate(projects),
    do: Application.put_env(:lcars_fleet, :spawner_output_compression_projects, projects)

  defp settings(cap, hook), do: Assets.pod_settings_json(cap, "fr", @statusline, hook)
  defp settings_today(cap), do: Assets.pod_settings_json(cap, "fr", @statusline)

  defp assert_untouched(cap, opts, launcher, brick) do
    name = cap.metadata["name"]
    hook = OutputCompression.hook_command(cap, opts, launcher, brick)
    assert hook == nil, "#{name} got a compression hook"
    assert OutputCompression.mounts(cap, opts, launcher, brick) == []

    # byte for byte what the settings were before the hook existed
    assert settings(cap, hook) == settings_today(cap), "#{name}: settings changed"
    refute settings(cap, hook) =~ "PreToolUse"

    mounts = LaunchSpec.pod_mounts_env(cap, opts, launcher)
    refute mounts =~ brick, "#{name}: the brick is mounted"
    mounts
  end

  describe "OFF by default" do
    test "no activation: no shipped role gets a hook, a different settings file or a mount",
         %{launcher: l, brick: b, opts: opts} do
      assert length(cards()) >= 9, "#{length(cards())} cards read — the witness lost its subject"

      for cap <- cards(), do: assert_untouched(cap, opts, l, b)
    end

    test "an empty activation, or one naming other projects, changes nothing either",
         %{launcher: l, brick: b, opts: opts} do
      for cap <- cards() do
        baseline = assert_untouched(cap, opts, l, b)

        for projects <- [[], ["cyclops"], ["lcars"]] do
          activate(projects)
          assert assert_untouched(cap, opts, l, b) == baseline
        end

        Application.delete_env(:lcars_fleet, :spawner_output_compression_projects)
      end
    end

    test "a pod with no project slug is never compressed", %{launcher: l, brick: b} do
      activate([@project])

      for opts <- [[], [project_slug: nil], [project_slug: "not a slug"]],
          do: assert_untouched(engineer(), opts, l, b)
    end
  end

  describe "activated project: the engineer, and the engineer alone" do
    test "the engineer gets a PreToolUse hook on Bash naming the shipped script and the brick",
         %{launcher: l, brick: b, opts: opts} do
      activate([@project])
      hook = OutputCompression.hook_command(engineer(), opts, l, b)
      assert is_binary(hook)

      %{"hooks" => %{"PreToolUse" => [entry]}} = settings(engineer(), hook) |> Jason.decode!()
      assert entry["matcher"] == "Bash"
      assert [%{"type" => "command", "command" => ^hook, "timeout" => t}] = entry["hooks"]
      assert is_integer(t) and t > 0

      [script, brick | denied] = OptionParser.split(hook)
      assert script == OutputCompression.hook_script(l)
      assert File.regular?(script)
      assert {:ok, %File.Stat{access: access}} = File.stat(script)
      assert access in [:read, :read_write]
      assert brick == b

      # the script sits beside the launcher: the directory the sandbox already mounts read-only
      assert Path.dirname(script) == Path.dirname(l)
      assert LaunchSpec.pod_mounts_env(engineer(), opts, l) =~ "ro:#{Path.dirname(l)}"

      # the card's denials travel with it, so the hook leaves them to the tool gate
      assert "git push" in denied
      assert "git push --force" in denied
      assert "git reset --hard" in denied
    end

    test "the brick is mounted read-only, LAST, above any earlier mount",
         %{launcher: l, brick: b, opts: opts} do
      activate([@project])
      assert OutputCompression.mounts(engineer(), opts, l, b) == [%{"mode" => "ro", "path" => b}]

      lines = LaunchSpec.pod_mounts_env(engineer(), opts, l) |> String.split("\n")
      assert List.last(lines) == "ro:#{b}"

      # even when an earlier mount names the same tree writable
      rw = [project_slug: @project, mounts: [%{"mode" => "rw", "path" => b}]]
      lines = LaunchSpec.pod_mounts_env(engineer(), rw, l) |> String.split("\n")
      assert List.last(lines) == "ro:#{b}"
    end

    test "every other shipped role of the activated project stays byte-identical",
         %{launcher: l, brick: b, opts: opts} do
      activate([@project])
      assert length(others()) >= 8
      for cap <- others(), do: assert_untouched(cap, opts, l, b)
    end

    test "an engineer of a project that is not activated stays byte-identical",
         %{launcher: l, brick: b} do
      activate([@project])
      assert_untouched(engineer(), [project_slug: "cyclops"], l, b)
    end

    test "a card that declares output_compression: false is never compressed, whatever the activation",
         %{launcher: l, brick: b, opts: opts} do
      activate([@project])
      cap = engineer()
      cap = put_in(cap.spec["invocation"]["output_compression"], false)
      assert_untouched(cap, opts, l, b)
    end

    test "the fleet knob at false cuts it too", %{launcher: l, brick: b, opts: opts} do
      activate([@project])
      Application.put_env(:lcars_fleet, :spawner_output_compression, false)
      assert_untouched(engineer(), opts, l, b)
    end
  end

  describe "the wake hooks of a long-lived engineer are kept" do
    test "SessionStart, CwdChanged and FileChanged are unchanged beside PreToolUse",
         %{launcher: l, brick: b, opts: opts} do
      activate([@project])
      assert engineer().spec["invocation"]["lifetime_scope"] == "pipe"

      today = settings_today(engineer()) |> Jason.decode!()
      hook = OutputCompression.hook_command(engineer(), opts, l, b)
      with_hook = settings(engineer(), hook) |> Jason.decode!()

      # The refusal of every approval request (`interlocutor: fleet`) sits beside them as well.
      assert Map.keys(today["hooks"]) |> Enum.sort() ==
               ~w(CwdChanged FileChanged PermissionRequest SessionStart)

      assert Map.delete(with_hook["hooks"], "PreToolUse") == today["hooks"]
      assert Map.delete(with_hook, "hooks") == Map.delete(today, "hooks")
    end

    test "a one-shot pod given a hook gets PreToolUse alone" do
      cap = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "engineer"},
        spec: %{"invocation" => %{"lifetime_scope" => "one-shot"}}
      }

      hooks = settings(cap, "/x/token_saver_hook.sh /b") |> Jason.decode!() |> Map.fetch!("hooks")
      assert Map.keys(hooks) == ["PreToolUse"]
    end
  end

  describe "activated but not carriable: launched uncompressed, and the log says why" do
    test "the brick is absent", %{launcher: l, opts: opts} do
      activate([@project])
      missing = Path.join(System.tmp_dir!(), "no-brick-#{System.unique_integer([:positive])}")

      log =
        capture_log(fn ->
          assert OutputCompression.hook_command(engineer(), opts, l, missing) == nil
          assert OutputCompression.mounts(engineer(), opts, l, missing) == []
        end)

      assert log =~ "UNCOMPRESSED"
    end

    test "the calling script is not beside the launcher", %{brick: b, opts: opts} do
      activate([@project])
      launcher = Path.join(System.tmp_dir!(), "no-launcher-#{System.unique_integer()}/claude.sh")

      log =
        capture_log(fn ->
          assert OutputCompression.hook_command(engineer(), opts, launcher, b) == nil
        end)

      assert log =~ "hook script"
    end

    test "a Bash denial no prefix can guard means no hook", %{launcher: l, brick: b, opts: opts} do
      activate([@project])

      for denial <- ["Bash", "Bash(rm *tmp:*)", "Bash(echo 'x':*)", "Bash(git push"] do
        cap = engineer()
        cap = update_in(cap.spec["scope"]["disallowedTools"], &((&1 || []) ++ [denial]))

        capture_log(fn ->
          assert OutputCompression.hook_command(cap, opts, l, b) == nil, "accepted #{denial}"
        end)
      end
    end
  end

  describe "denied_prefixes/1" do
    defp denying(entries) do
      %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "engineer"},
        spec: %{"scope" => %{"disallowedTools" => entries}}
      }
    end

    test "reads the card, the baseline and git_ops_denied; other tools are not its business" do
      {:ok, prefixes} =
        OutputCompression.denied_prefixes(denying(["web_search", "Bash(npm publish:*)"]))

      assert "npm publish" in prefixes
      assert "git reset --hard" in prefixes
      refute "web_search" in prefixes
    end

    test "the three wildcard spellings, and spaces, give one plain prefix" do
      for entry <- ["Bash(git  push:*)", "Bash(git push *)", "Bash(git push)"] do
        {:ok, prefixes} = OutputCompression.denied_prefixes(denying([entry]))
        assert "git push" in prefixes, entry
      end
    end
  end

  # The settings command played as the harness plays it: through a shell, the JSON on stdin.
  test "the settings command, run as the harness runs it, rewrites git log through the brick",
       %{launcher: l, brick: b, opts: opts} do
    activate([@project])
    hook = OutputCompression.hook_command(engineer(), opts, l, b)

    payload =
      Jason.encode!(%{"tool_name" => "Bash", "tool_input" => %{"command" => "git log"}})

    {out, 0} =
      System.cmd("bash", ["-c", ~s(printf '%s' "$P" | #{hook})], env: [{"P", payload}])

    command = Jason.decode!(out)["hookSpecificOutput"]["updatedInput"]["command"]
    assert command =~ Path.join(b, "lcars_wrap.py")
    assert command =~ "'git log'"
  end
end
