defmodule Fleet.LayoutTest do
  @moduledoc """
  Fixed layout values, project faces and artifact round-trips. The contract checker separately
  checks that consumers do not repeat structural roots.
  """
  use ExUnit.Case, async: true

  alias Fleet.Layout

  test "the three face roots are the imposed container roots" do
    assert Layout.code_root() == "/home/projects"
    assert Layout.ops_root() == "/home/projects.ops"
    assert Layout.workshop_root() == "/home/projects.workshop"
  end

  describe "brief pointer trailer — the ticket says which text is the order" do
    test "the block names the summary as a summary, and the parser still reads the line" do
      sha = String.duplicate("a", 40)
      block = Layout.brief_pointer_trailer("briefs/issue-7-engineer.md", sha, "fleet/demo")

      # The editable ticket summary must not be mistaken for the pinned order.
      assert block =~ "résumé"
      assert block =~ "éditer ce résumé ne le change pas"

      assert block =~
               "Brief: [le brief](/fleet/demo/src/commit/#{sha}/briefs/issue-7-engineer.md)"

      refute block =~ "Brief: briefs/issue-7-engineer.md @"

      body = "Résumé humain sur plusieurs\nlignes.\n\n---\n" <> block
      assert {:ok, {"briefs/issue-7-engineer.md", ^sha}} = Layout.parse_brief_pointer(body)
    end
  end

  describe "project_name vs project_slug — a coincidence turned into a contract" do
    # Onboarding restricts names so directory names and launch slugs agree; migrate repoints
    # an existing project rather than introducing a name. Read the real charset, not a copied regex.
    # These cases cover selected names, not every string the validator might admit after widening.
    @onboardable_charset Fleet.Project.Onboard.name_charset()

    test "every name the onboarding admits derives IDENTICALLY through both" do
      for name <- ~w(tetris poc-8 a1 lcars-fleet x9y my-long-project-name 42 a-b-c-d) do
        assert Regex.match?(@onboardable_charset, name),
               "fixture #{inspect(name)} is not onboardable — the test would prove nothing"

        repo = "fleet/#{name}"

        assert Layout.project_name(repo) == Layout.project_slug(repo),
               "onboardable name #{inspect(name)} derives to two different directories"
      end
    end

    # project_slug preserves uppercase while Fleet.Slug rejects it. If onboarding admits uppercase,
    # dispatch can fail with :project_required; agreement of the two name derivations is insufficient.
    test "tout nom onboardable produit un slug que le VALIDATEUR accepte" do
      for name <- ~w(tetris poc-8 a1 lcars-fleet x9y my-long-project-name 42 a-b-c-d) do
        slug = Layout.project_slug("fleet/#{name}")

        assert Fleet.Slug.valid?(slug),
               "project_slug/1 rend #{inspect(slug)}, que Fleet.Slug refuse — " <>
                 "producteur et validateur ont diverge"
      end
    end

    test "and OUTSIDE that charset they genuinely differ — the guard is not vacuous" do
      # A counterexample prevents an identity implementation of project_slug from passing unnoticed.
      assert Layout.project_name("fleet/my_project") == "my_project"
      assert Layout.project_slug("fleet/my_project") == "my-project"
      refute Regex.match?(@onboardable_charset, "my_project")
    end
  end

  describe "pod workspace — beside the pod directory, never in it" do
    test "the workspace is <pods>/.workspaces/<pod>/tree, outside the pod directory" do
      ws = Layout.pod_workspace_path("/home/h/pods/pod_x")
      assert ws == "/home/h/pods/.workspaces/pod_x/tree"
      assert Path.dirname(ws) == Layout.pod_workspace_home("/home/h/pods/pod_x")
      refute String.starts_with?(ws, "/home/h/pods/pod_x/")
    end

    test "a trailing slash or dot in the pod directory changes nothing" do
      for dir <- ["/home/h/pods/pod_x/", "/home/h/pods/pod_x/.", "/home/h/pods/./pod_x"] do
        assert Layout.pod_workspace_path(dir) == "/home/h/pods/.workspaces/pod_x/tree"
      end
    end

    test "no pod workspace is another pod's morgue, whatever its id" do
      morgue = Layout.pod_workspace_morgue_path("/home/h/pods/pod_abc")
      assert morgue == "/home/h/pods/.workspaces/.morgue/pod_abc"
      refute morgue == Layout.pod_workspace_path("/home/h/pods/pod_abc.morgue")
      refute String.starts_with?(Path.basename(Path.dirname(morgue)), "pod_")
    end
  end

  test "state_dir is `.lcars` under the resolved HOME (never fabricated)" do
    dir = Layout.state_dir()
    assert String.starts_with?(dir, System.user_home!())
    assert String.ends_with?(dir, "/.lcars")
  end

  describe "project reference — the single `owner/name → name`/`slug` authority (C-06)" do
    test "project_name: last `/`-segment of a repo (or a bare name unchanged)" do
      assert Layout.project_name("lordzurp/lcars-test") == "lcars-test"
      assert Layout.project_name("bare-name") == "bare-name"
    end

    test "project_slug: project_name with anything outside [A-Za-z0-9-] folded to `-`" do
      # `.`/`_` (legal in a name) become `-` so the slug is safe as a tmux/rc_name segment
      # (`<slug>_<role>`): the `_` separator stays unambiguous.
      assert Layout.project_slug("owner/my.proj_v2") == "my-proj-v2"
      assert Layout.project_slug("owner/clean-name") == "clean-name"
    end
  end

  describe "ops artifact layout (the producer/validator shared truth)" do
    test "brief_ref: worker → briefs/, judge → gate-briefs/, name sanitized" do
      assert Layout.brief_ref(nil, "issue-3-engineer") == "briefs/issue-3-engineer.md"
      assert Layout.brief_ref("worker", "issue-3-engineer") == "briefs/issue-3-engineer.md"

      assert Layout.brief_ref("judge", "issue-3-consultant") ==
               "gate-briefs/issue-3-consultant.md"

      assert Layout.brief_ref(nil, "a/b c") == "briefs/a-b-c.md"
    end

    test "provenance_ref: provenance/<name>.json, sanitized" do
      assert Layout.provenance_ref("issue-3-abc123d") == "provenance/issue-3-abc123d.json"
      assert Layout.provenance_ref("x/../y") == "provenance/x-..-y.json"
    end

    test "valid_brief_ref?: accepts exactly what brief_ref/2 composes (one truth, two sides)" do
      assert Layout.valid_brief_ref?(Layout.brief_ref(nil, "issue-3-engineer"))
      assert Layout.valid_brief_ref?(Layout.brief_ref("judge", "issue-3-consultant"))
      assert Layout.valid_brief_ref?("briefs/" <> String.duplicate("c", 64) <> ".md")

      refute Layout.valid_brief_ref?("../escape.md")
      refute Layout.valid_brief_ref?("other/x.md")
      refute Layout.valid_brief_ref?("briefs/a/b.md")
      refute Layout.valid_brief_ref?("briefs/.hidden.md")
      refute Layout.valid_brief_ref?("briefs/x.txt")
      refute Layout.valid_brief_ref?(nil)
    end

    test "sanitize_artifact_name: path-unsafe chars → `-`, leading dot never survives" do
      assert Layout.sanitize_artifact_name("issue-3-a/b c") == "issue-3-a-b-c"
      assert Layout.sanitize_artifact_name(".dotfile") == "x.dotfile"
    end

    test "sanitize_artifact_name: ONE dash per CHARACTER, not per byte" do
      # Without Unicode mode each UTF-8 byte becomes a dash, inflating otherwise valid references.
      assert Layout.sanitize_artifact_name("D: placement latéral des pièces") ==
               "D--placement-lat-ral-des-pi-ces"

      # Six replacements plus the prefix required when the result does not start alphanumeric.
      assert Layout.sanitize_artifact_name("éèêàçù") == "x------"
    end

    # Beta, 2026-10-04 : un titre de 239 caracteres nommait le fichier des criteres d'un juge ; sa
    # copie dans le pod passait 255 octets et le pod ne demarrait jamais.
    test "sanitize_artifact_name: bounded, suffix kept, two long titles stay two names, fixed point" do
      title = "audit F — driver INDI : " <> String.duplicate("la fin d'un déplacement ", 10)
      name = Layout.sanitize_artifact_name(title)
      criteria = Layout.sanitize_artifact_name(title, suffix: "--criteria")

      assert byte_size(name) == 120
      assert byte_size(criteria) == 120
      assert String.ends_with?(criteria, "--criteria")

      refute Layout.sanitize_artifact_name(title <> " A") ==
               Layout.sanitize_artifact_name(title <> " B")

      # brief_ref/2 re-sanitizes the hint it is given: a produced name passes through unchanged.
      assert Layout.sanitize_artifact_name(name) == name
      assert Layout.sanitize_artifact_name(criteria) == criteria
      assert Layout.brief_ref("judge", criteria) == "gate-briefs/" <> criteria <> ".md"
      assert Layout.valid_brief_ref?(Layout.brief_ref("judge", criteria))

      # A name under the bound is untouched — the refs already committed keep their names.
      assert Layout.sanitize_artifact_name("issue-3-engineer") == "issue-3-engineer"

      # The suffix is the caller's constant: one outside the charset or the bound is a bug, raised.
      assert_raise ArgumentError, fn -> Layout.sanitize_artifact_name("t", suffix: "/x") end

      assert_raise ArgumentError, fn ->
        Layout.sanitize_artifact_name("t", suffix: String.duplicate("s", 33))
      end
    end

    test "brief pointer notation: trailer round-trips through parse (one truth, two domains)" do
      sha = String.duplicate("a", 40)

      body =
        "Résumé humain.\n\n---\n" <> Layout.brief_pointer_trailer("briefs/my-slug.md", sha, "o/r")

      assert {:ok, {"briefs/my-slug.md", ^sha}} = Layout.parse_brief_pointer(body)
    end

    test "unified link pointer: one notation for Brief/Criteria/Verdict, parsed back from the URL" do
      sha = String.duplicate("b", 40)

      brief = Layout.pointer_line("Brief", "briefs/x.md", sha, "o/r")
      crit = Layout.criteria_pointer_line("gate-briefs/x--criteria.md", sha, "o/r")

      assert brief == "Brief: [le brief](/o/r/src/commit/#{sha}/briefs/x.md)"
      assert crit == "Criteria: [les critères](/o/r/src/commit/#{sha}/gate-briefs/x--criteria.md)"
      assert {:ok, {"briefs/x.md", ^sha}} = Layout.parse_brief_pointer(brief)
      assert {:ok, {"gate-briefs/x--criteria.md", ^sha}} = Layout.parse_criteria_pointer(crit)
    end

    test "legacy pointer shape is STILL parsed (tickets written before the link notation)" do
      sha = String.duplicate("c", 40)

      assert {:ok, {"briefs/old.md", ^sha}} =
               Layout.parse_brief_pointer("Brief: briefs/old.md @ #{sha}")

      assert {:ok, {"gate-briefs/old.md", ^sha}} =
               Layout.parse_criteria_pointer("Criteria: gate-briefs/old.md @ #{sha}")
    end

    test "parse_brief_pointer: no pointer line → :none (inline brief, the normal PoC path)" do
      assert Layout.parse_brief_pointer("just a plain brief") == :none
      assert Layout.parse_brief_pointer("Brief: not-a-pointer @ short") == :none
      assert Layout.parse_brief_pointer(nil) == :none
    end

    test "parse_brief_pointer: full pointer shape with an out-of-scheme ref → LOUD error, never prose" do
      sha = String.duplicate("a", 40)

      assert {:error, {:invalid_pointer_ref, "../evil.md"}} =
               Layout.parse_brief_pointer("Brief: ../evil.md @ #{sha}")
    end
  end

  describe "project faces (chantier face-projet — the branch half of the layout)" do
    test "face_branch/1: each declared face maps to its structural branch" do
      assert Layout.face_branch("code") == "main"
      assert Layout.face_branch("workshop") == "workshop"
      assert Layout.face_branch("ops") == "ops"
      assert Layout.code_branch() == "main"
      assert Layout.workshop_branch() == "workshop"
      assert Layout.ops_branch() == "ops"
    end

    test "face_root/1: each face pairs with its own host root — three branches, three clones" do
      assert Layout.face_root("code") == Layout.code_root()
      assert Layout.face_root("workshop") == Layout.workshop_root()
      assert Layout.face_root("ops") == Layout.ops_root()

      assert [Layout.code_root(), Layout.workshop_root(), Layout.ops_root()]
             |> Enum.uniq()
             |> length() == 3,
             "two faces sharing a root would make one of them uncheckoutable"
    end

    test "face_branch/1 and face_root/1: an unknown face RAISES — never soften a schema bypass" do
      for fun <- [&Layout.face_branch/1, &Layout.face_root/1] do
        err = assert_raise ArgumentError, fn -> fun.("backlog") end
        assert err.message =~ "unknown face"
      end
    end

    test "`ops` is NOT a card face — the enum is where that invariant lives" do
      # Read the shipped schema: producers may work on code/workshop, never their own ops record.
      enum =
        :code.priv_dir(:lcars_fleet)
        |> to_string()
        |> Path.join("workflow/schema/workflow-map.json")
        |> File.read!()
        |> Jason.decode!()
        |> get_in([
          "properties",
          "spec",
          "properties",
          "steps",
          "patternProperties",
          "^[a-zA-Z0-9_-]+$",
          "properties",
          "face",
          "enum"
        ])

      assert Enum.sort(enum) == ["code", "workshop"]
      refute "ops" in enum
    end

    test "face_of/1 NAMES the face — a non-face answers nil, never another face by default" do
      assert Layout.face_of("ops") == "ops"
      assert Layout.face_of("workshop") == "workshop"
      assert Layout.face_of("main") == "code"

      # Feature branches have no structural face; callers must choose their treatment explicitly.
      assert Layout.face_of("lcars/issue-3-scribe") == nil
      assert Layout.face_of(nil) == nil
    end

    test "face_of/1 covers EVERY face in the map — the two directions cannot drift apart" do
      # Preserve inverse mapping if generated clauses are ever replaced with handwritten ones.
      for face <- ["code", "workshop", "ops"] do
        assert Layout.face_of(Layout.face_branch(face)) == face,
               "#{face}: face_branch/1 and face_of/1 must be inverse on every declared face"
      end
    end
  end

  describe "system_project?/1 — the fleet's own project, by its name" do
    test "full name, bare name and case all name it; another project does not" do
      assert Layout.system_project?("fleet/lcars-fleet")
      assert Layout.system_project?("lcars-fleet")
      assert Layout.system_project?("fleet/LCARS-Fleet")
      refute Layout.system_project?("fleet/cyclops")
      refute Layout.system_project?("fleet/lcars-fleet-demo")
    end

    test "system_repo?/2 also requires the system org: a homonym elsewhere, or a bare name, is not it" do
      assert Layout.system_repo?("fleet/lcars-fleet", "fleet")
      assert Layout.system_repo?("Fleet/LCARS-fleet", "fleet")
      refute Layout.system_repo?("other/lcars-fleet", "fleet")
      refute Layout.system_repo?("lcars-fleet", "fleet")
      refute Layout.system_repo?("fleet/cyclops", "fleet")
    end
  end
end
