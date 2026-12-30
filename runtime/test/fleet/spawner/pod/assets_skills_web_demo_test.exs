defmodule Fleet.Spawner.Pod.AssetsSkillsWebDemoTest do
  @moduledoc """
  web-demo's Modern Web Guidance reaches `dev` and `code-reviewer`, and no other role of the catalogue.

  Each role is loaded from the shipped catalogue tree, and its skills are resolved the way the
  spawner resolves them (`Assets.skills_root/1`, then `Assets.maybe_filter_skills/2`). The vendored
  copy itself is held to its pinned archive by `test/crosscutting/web_demo_modern_web_guidance.bats`.
  """
  use ExUnit.Case, async: true

  alias Fleet.CapProfile
  alias Fleet.Spawner.Pod.Assets

  @root Path.expand("../../../../../catalogues/web-demo", __DIR__)
  @skill Path.join([@root, "skills", "modern-web-guidance"])

  defp roles do
    [@root, "cap_profile", "cap-profiles", "*.yaml"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.map(&Path.basename(&1, ".yaml"))
    |> Enum.sort()
  end

  defp resolved_skills(role) do
    {:ok, profile} = CapProfile.load(role, @root)
    assert profile.catalogue_root == @root
    {:ok, paths} = Assets.maybe_filter_skills(profile, Assets.skills_root(profile))
    paths
  end

  test "the catalogue's four roles are all read here — an empty sweep would hold no one" do
    assert roles() == ["code-reviewer", "dev", "spec-reviewer", "writer"]
  end

  test "the skill is resolved for dev and code-reviewer, from the catalogue's own copy" do
    assert File.regular?(Path.join(@skill, "SKILL.md"))

    for role <- ["dev", "code-reviewer"] do
      assert @skill in resolved_skills(role), "#{role} does not receive modern-web-guidance"
    end
  end

  test "no other role of the catalogue receives it" do
    holders = Enum.filter(roles(), &(@skill in resolved_skills(&1)))
    assert holders == ["code-reviewer", "dev"]
  end
end
