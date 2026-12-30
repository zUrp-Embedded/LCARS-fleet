defmodule Fleet.Spawner.Pod.AssetsSkillsTest do
  @moduledoc """
  C2 — a pod's skills come from its profile's catalogue and the system's, never another's.

  Every pod was served the DEFAULT catalogue's skills tree (plus the system's), whatever
  catalogue its profile came from: a business role could lean on a neighbour's skill, and its
  own catalogue's skills were never mounted. Measured on catalogue trees built here.
  """
  use ExUnit.Case, async: true

  alias Fleet.CapProfile
  alias Fleet.Spawner.Pod.Assets

  @moduletag :tmp_dir

  defp profile(root, skills),
    do: %CapProfile{
      kind: "CapabilityProfile",
      metadata: %{"name" => "dev"},
      spec: %{"knowledge" => %{"skills" => skills}},
      catalogue_root: root
    }

  defp skill!(root, name) do
    dir = Path.join([root, "skills", name])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "SKILL.md"), "---\nname: #{name}\n---\n")
    dir
  end

  test "a catalogue's own skill is mounted from its own tree", %{tmp_dir: tmp} do
    b = Path.join(tmp, "b")
    dir = skill!(b, "only-b")

    p = profile(b, ["only-b"])
    assert Assets.skills_root(p) == Path.join(b, "skills")
    assert {:ok, [^dir]} = Assets.maybe_filter_skills(p, Assets.skills_root(p))
  end

  test "a catalogue without a skills tree still has the system's", %{tmp_dir: tmp} do
    b = Path.join(tmp, "b")
    File.mkdir_p!(b)
    p = profile(b, ["card-revision"])

    # its own (absent) tree, never the default catalogue's as a stand-in
    assert Assets.skills_root(p) == Path.join(b, "skills")
    assert {:ok, [path]} = Assets.maybe_filter_skills(p, Assets.skills_root(p))
    assert String.starts_with?(path, Fleet.Catalogue.system_root())
  end

  test "another catalogue's skill is never lent", %{tmp_dir: tmp} do
    a = Path.join(tmp, "a")
    b = Path.join(tmp, "b")
    skill!(a, "only-a")
    File.mkdir_p!(b)
    p = profile(b, ["only-a"])

    assert {:error, _missing} = Assets.maybe_filter_skills(p, Assets.skills_root(p))
  end

  test "a profile with no recorded catalogue reads the default catalogue's, as before" do
    assert Assets.skills_root(profile(nil, [])) == Fleet.Catalogue.skills_root()
  end
end
