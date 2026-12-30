defmodule Fleet.SPBuilder.SocleTest do
  @moduledoc """
  The socle's declaration and how it is read: which elements it names, who each is due to (read on
  the profile and the cards, never on the role name), how a prompt receives them and which
  catalogue files would shadow them. Serial: some cases move the system-root seam.
  """
  use ExUnit.Case, async: false

  alias Fleet.SPBuilder.Socle

  @moduletag :tmp_dir

  defp profile(name, spec) do
    %Fleet.CapProfile{kind: "CapabilityProfile", metadata: %{"name" => name}, spec: spec}
  end

  defp due_ids(profile, card_judges \\ []),
    do: profile |> Socle.due(card_judges) |> Enum.map(& &1.id)

  defp system_file(rel),
    do: Path.join(Application.app_dir(:lcars_fleet, "priv/catalogue-system"), rel)

  describe "the declaration" do
    test "names four elements, each with its audience — the socle, in one place" do
      assert Enum.map(Socle.entries(), &{&1.id, &1.kind, &1.for}) == [
               {"core/evidence", :block, :all},
               {"core/judge-verdict", :block, :judge},
               {"core/producer-output", :block, :producer},
               {"adresser-un-agent", :modop, :all}
             ]
    end

    test "its texts are the system's files, as the block composer reads them — unchanged" do
      for id <- ~w(core/evidence core/judge-verdict core/producer-output) do
        file = system_file("sp_builder/sp_blocks/#{id}.md")
        assert Socle.text_of!(id) == file |> File.read!() |> Socle.block_body()
      end

      assert Socle.text_of!("adresser-un-agent") ==
               File.read!(system_file("cap_profile/modop-bundles/adresser-un-agent/sp.md"))
    end

    test "is read from the release's system tree, not through the system-root seam", %{
      tmp_dir: tmp
    } do
      File.mkdir_p!(Path.join(tmp, "sp_builder"))
      decl = "socle:\n  - block: core/x\n    for: all\n"
      File.write!(Path.join(tmp, "sp_builder/socle.yaml"), decl)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :catalogue_system_root, tmp)

      assert Socle.source_root() == Application.app_dir(:lcars_fleet, "priv/catalogue-system")
      assert "core/evidence" in Enum.map(Socle.entries(), & &1.id)
      refute "core/x" in Enum.map(Socle.entries(), & &1.id)
    end

    test "an absent or malformed declaration, or an absent text, refuses (no socle, no pod)", %{
      tmp_dir: tmp
    } do
      assert_raise RuntimeError, ~r/unreadable/, fn -> Socle.parse!(tmp) end

      File.mkdir_p!(Path.join(tmp, "sp_builder"))
      decl = Path.join(tmp, "sp_builder/socle.yaml")

      File.write!(decl, "socle:\n  - block: core/evidence\n    for: everyone\n")
      assert_raise RuntimeError, ~r/is not `block/, fn -> Socle.parse!(tmp) end

      File.write!(decl, "socle:\n  - block: core/evidence\n    for: all\n")
      assert_raise RuntimeError, ~r/core\/evidence\.md unreadable/, fn -> Socle.parse!(tmp) end

      block = Path.join(tmp, "sp_builder/sp_blocks/core/evidence.md")
      File.mkdir_p!(Path.dirname(block))
      File.write!(block, "<!-- Date -->\n\n")
      assert_raise RuntimeError, ~r/is empty/, fn -> Socle.parse!(tmp) end

      File.write!(block, "<!-- D -->\n## Preuve\n")
      assert [%{id: "core/evidence", text: "## Preuve"}] = Socle.parse!(tmp)
    end
  end

  describe "who an element is due to — read on the profile and the cards, never on the name" do
    test "every role receives the `all` elements; a role named like a judge is not a judge" do
      assert due_ids(profile("reviewer", %{"brief_kind" => "worker"})) ==
               ["core/evidence", "adresser-un-agent"]
    end

    test "a judge by its profile: `brief_kind: judge`, or the exception_judge capability" do
      for spec <- [
            %{"brief_kind" => "judge"},
            %{"brief_kind" => "worker", "capabilities" => ["exception_judge"]}
          ] do
        assert due_ids(profile("x", spec)) ==
                 ["core/evidence", "core/judge-verdict", "adresser-un-agent"]
      end
    end

    test "a judge by its cards: a worker profile a card convokes as a judge" do
      worker = profile("x", %{"brief_kind" => "worker"})
      assert "core/judge-verdict" in due_ids(worker, ["x"])
      refute "core/judge-verdict" in due_ids(worker, ["someone-else"])
    end

    test "a producer by its capability, and only by it" do
      assert due_ids(profile("x", %{"capabilities" => ["producer"]})) ==
               ["core/evidence", "core/producer-output", "adresser-un-agent"]

      refute "core/producer-output" in due_ids(profile("engineer", %{"brief_kind" => "worker"}))
      resolver = profile("x", %{"capabilities" => ["conflict_resolver"]})
      refute "core/producer-output" in due_ids(resolver)
    end

    test "the cards' judges: jury members and judging steps, not a worker step with a target", %{
      tmp_dir: tmp
    } do
      dir = Path.join(tmp, "workflow/workflow_maps")
      File.mkdir_p!(dir)

      File.write!(Path.join(dir, "a.yaml"), """
      kind: WorkflowMap
      spec:
        jury: [juror]
        steps:
          gate:
            role: brief-judge
            judge_target: brief
          kind:
            role: step-judge
            brief_kind: judge
          masked:
            role: worker-with-target
            brief_kind: worker
            judge_target: deliverable
          build:
            role: maker
      """)

      File.write!(Path.join(dir, "broken.yaml"), "spec: [unclosed\n")

      assert Socle.card_judges(tmp) == ~w(brief-judge juror step-judge)
    end

    test "the shipped cards convoke their judges: fleet's and web-demo's" do
      assert ~w(qualifier reviewer scoper) -- Socle.card_judges(Fleet.Catalogue.root()) == []

      web_demo = Path.expand("../../../../catalogues/web-demo", __DIR__)
      assert ~w(code-reviewer spec-reviewer) -- Socle.card_judges(web_demo) == []
    end
  end

  describe "assembly — a prompt receives what is due and not already there" do
    defp due_of(ids), do: Enum.filter(Socle.entries(), &(&1.id in ids))

    test "a hand-written draft receives its blocks between the template and the draft" do
      due = due_of(~w(core/evidence core/producer-output))
      prompt = Socle.assemble("# TEMPLATE", "# MY HAND-WRITTEN ROLE", due)

      assert [head, socle, draft] = String.split(prompt, "\n\n---\n\n")
      assert head == "# TEMPLATE"
      assert draft == "# MY HAND-WRITTEN ROLE"
      assert socle =~ "<!-- socle:core/evidence -->"
      assert socle =~ Socle.text_of!("core/evidence")
      assert socle =~ Socle.text_of!("core/producer-output")
      assert Socle.missing(prompt, due) == []
    end

    test "a draft that already carries a block (a generated one) receives nothing twice" do
      due = due_of(~w(core/evidence))
      draft = "# Role\n\n" <> Socle.text_of!("core/evidence") <> "\n\n## Mine"

      assert Socle.assemble("# TEMPLATE", draft, due) == "# TEMPLATE\n\n---\n\n" <> draft
    end

    test "a bundle is not assembled here: a template that drops it leaves it missing" do
      due = due_of(~w(core/evidence adresser-un-agent))
      prompt = Socle.assemble("# TEMPLATE WITHOUT MODOPS", "# Role", due)

      assert Socle.missing(prompt, due) == ["adresser-un-agent"]
    end

    test "a profile naming a socle bundle as incompatible withdraws it — named" do
      pair = fn a, b -> profile("x", %{"modop_set" => %{"incompatible" => [[a, b]]}}) end

      assert Socle.withdrawn(pair.("adresser-un-agent", "m")) == ["adresser-un-agent"]
      assert Socle.withdrawn(pair.("a", "b")) == []
    end
  end

  describe "shadows — a catalogue file at a socle path" do
    test "names each one, the declaration's path included; a mechanics block is not one", %{
      tmp_dir: tmp
    } do
      for rel <- [
            "sp_builder/socle.yaml",
            "sp_builder/sp_blocks/core/evidence.md",
            "sp_builder/sp_blocks/core/runtime-contract.md",
            "cap_profile/modop-bundles/adresser-un-agent/sp.md"
          ] do
        path = Path.join(tmp, rel)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "mine\n")
      end

      bundle = Path.join(tmp, "cap_profile/modop-bundles/adresser-un-agent/sp.md")

      assert Enum.sort(Socle.shadows(tmp)) == [
               {"adresser-un-agent", bundle},
               {"core/evidence", Path.join(tmp, "sp_builder/sp_blocks/core/evidence.md")},
               {"socle.yaml", Path.join(tmp, "sp_builder/socle.yaml")}
             ]
    end

    test "the shipped catalogues shadow nothing, and the system tree is the socle, not a copy" do
      assert Socle.shadows(Fleet.Catalogue.root()) == []
      assert Socle.shadows(Path.expand("../../../../catalogues/web-demo", __DIR__)) == []
      assert Socle.shadows(Fleet.Catalogue.system_root()) == []
    end
  end
end
