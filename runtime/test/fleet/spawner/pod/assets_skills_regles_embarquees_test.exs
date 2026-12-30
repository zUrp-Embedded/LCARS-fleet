defmodule Fleet.Spawner.Pod.AssetsSkillsReglesEmbarqueesTest do
  @moduledoc """
  The fleet catalogue's `regles-embarquees` skill reaches a pod whose profile declares it, and no
  shipped role declares it.

  The profile is a shipped card (`engineer`) with the skill added to its whitelist, here only: the
  skill's corpus is a fixture set the captain has not validated, so no card names it. Its skills are
  resolved the way the spawner resolves them (`Assets.skills_root/1`, `Assets.maybe_filter_skills/2`),
  serialized by `LaunchSpec.skills_paths_env/1`, and handed to the host launcher (`bin/host_launch.sh`),
  which composes the catalogue plugin. A tmux stand-in runs the pod's command in the environment the
  launcher gives it, and that command is the skill's own `search` line, read from its SKILL.md: the
  test sees what the pod sees. The bwrap launcher composes the same plugin from the same
  `LCARS_SKILLS_PATHS` (`test/bin/bwrap_launch.bats`). The engine and its index are held by
  `test/crosscutting/fleet_regles_embarquees.bats`.
  """
  use ExUnit.Case, async: true

  alias Fleet.CapProfile
  alias Fleet.Spawner.Pod.{Assets, LaunchSpec}

  @moduletag :tmp_dir

  @runtime Path.expand("../../../..", __DIR__)
  @root Path.join(@runtime, "priv/catalogue")
  @skill Path.join([@root, "skills", "regles-embarquees"])
  @launcher Path.join(@runtime, "bin/host_launch.sh")

  # Every profile tree of the repository: the catalogues the runtime ships, and the others.
  defp profile_files do
    shipped = Path.join(@runtime, "priv/catalogue*/cap_profile/**/*.{yaml,yml}")
    others = Path.expand("../catalogues/*/cap_profile/**/*.{yaml,yml}", @runtime)
    Path.wildcard(shipped) ++ Path.wildcard(others)
  end

  defp declaring(skills) do
    {:ok, card} = CapProfile.load("engineer", @root)
    assert card.catalogue_root == @root
    %{card | spec: put_in(card.spec, ["knowledge", "skills"], skills)}
  end

  defp search_line do
    @skill
    |> Path.join("SKILL.md")
    |> File.read!()
    |> String.split("\n")
    |> Enum.find(&(String.starts_with?(&1, "DISABLE_TELEMETRY=1 node ") and &1 =~ " search \""))
  end

  # tmux, as the launcher calls it (`-S <sock> new-session -d -s <name> <command…>`): it runs the
  # pod's command in the launcher's environment, notes the plugin the pod was named, and fails, which
  # stops the launcher there. Its teardown call (`kill-server`) is a no-op.
  defp tmux_stand_in!(tmp) do
    path = Path.join(tmp, "tmux")

    File.write!(path, """
    #!/usr/bin/env bash
    [ "${3:-}" = new-session ] || exit 0
    shift 6
    printf '%s' "${LCARS_SKILLS_PLUGIN_DIR:-unset}" > "$POD_PLUGIN"
    "$@" > "$POD_OUT" 2>&1
    exit 1
    """)

    File.chmod!(path, 0o755)
    path
  end

  test "no role of any catalogue declares the skill — its corpus is not validated" do
    files = profile_files()
    assert length(files) >= 20, "#{length(files)} profile files read — the sweep lost its subject"

    holders = Enum.filter(files, &(File.read!(&1) =~ "regles-embarquees"))
    assert holders == []
  end

  test "a profile that declares it resolves the fleet catalogue's own copy" do
    assert File.regular?(Path.join(@skill, "SKILL.md"))
    profile = declaring(["regles-embarquees"])

    assert {:ok, [@skill]} = Assets.maybe_filter_skills(profile, Assets.skills_root(profile))
  end

  test "the same profile without it receives nothing" do
    profile = declaring([])
    assert {:ok, []} = Assets.maybe_filter_skills(profile, Assets.skills_root(profile))
  end

  test "launched, the pod sees the skill and its search line answers", %{tmp_dir: tmp} do
    profile = declaring(["regles-embarquees"])
    {:ok, paths} = Assets.maybe_filter_skills(profile, Assets.skills_root(profile))
    env = LaunchSpec.skills_paths_env(paths)
    assert env == %{"LCARS_SKILLS_PATHS" => "regles-embarquees:#{@skill}"}

    pod = Path.join(tmp, "pod")
    socks = Path.join(tmp, "socks")
    File.mkdir_p!(pod)
    File.mkdir_p!(socks)
    out = Path.join(tmp, "pod.out")
    named = Path.join(tmp, "pod.plugin")

    line = search_line()
    assert line, "SKILL.md has no `search` line"
    command = String.replace(line, "<requête>", "watchdog panic")

    launch_env = [
      {"LCARS_SKILLS_PATHS", env["LCARS_SKILLS_PATHS"]},
      {"LCARS_TMUX_SOCK_BASE", socks},
      {"LCARS_TMUX_BIN", tmux_stand_in!(tmp)},
      {"LCARS_POD_SESSION_ID", "test-session-uuid"},
      {"LCARS_POD_SESSION_NAME_PREFIX", "lcars_engineer"},
      {"POD_OUT", out},
      {"POD_PLUGIN", named},
      {"HOME", tmp},
      {"DISABLE_TELEMETRY", nil},
      {"LCARS_SKILLS_PLUGIN_DIR", nil},
      {"LCARS_POD_OWN_HOME", nil},
      {"LCARS_POD_CWD", nil},
      {"LCARS_VENDOR_BIN", nil}
    ]

    args = [@launcher, "engineer", "pod-1", pod, "bash", "-c", command]
    {log, status} = System.cmd("bash", args, env: launch_env, stderr_to_stdout: true)

    assert status == 1, "the launcher should stop at the tmux stand-in:\n#{log}"
    plugin = Path.join(pod, ".lcars/plugins/lcars-catalogue")
    assert File.read!(named) == plugin, "the pod was not named its catalogue plugin:\n#{log}"
    assert File.read_link!(Path.join(plugin, "skills/regles-embarquees")) == @skill
    assert File.regular?(Path.join(plugin, "skills/regles-embarquees/SKILL.md"))

    answer = File.read!(out)
    assert String.starts_with?(answer, ~s([{"id":"twdt-avec-init-et-panic",)), answer
  end
end
