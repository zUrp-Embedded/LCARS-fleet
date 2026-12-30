# The generator is a script of the catalogues tree, not a module of the runtime: it is required
# here, before the module below is compiled, so the calls to it resolve.
Code.require_file("../../../catalogues/embedded-overlay/generator.exs", __DIR__)

defmodule Fleet.CatalogueEmbeddedTest do
  @moduledoc """
  The `embedded` catalogue, generated from fleet (`runtime/priv/catalogue/`) and its overlay
  (`catalogues/embedded-overlay/`) by `LcarsCatalogues.Overlay`.

    - no drift: the committed `catalogues/embedded/` is the regeneration, byte for byte;
    - the pin: a replaced fleet file that changed stops the generator, which writes nothing;
    - no harness material in the output;
    - `embedded` passes the checks a boot plays;
    - a project of `embedded` is born from fleet's template (the catalogue has none).

  Serial: the drafts recomposition moves `catalogue_root`, and the discovery case moves
  `catalogue_install_dirs` — both global to the node.
  """
  use ExUnit.Case, async: false

  alias Fleet.Application.CatalogueVerify
  alias Fleet.Project.Onboard.Scaffold
  alias LcarsCatalogues.Overlay

  @moduletag :tmp_dir

  @repo Path.expand("../../..", __DIR__)
  @fleet Path.join(@repo, "runtime/priv/catalogue")
  @overlay Path.join(@repo, "catalogues/embedded-overlay")
  @embedded Path.join(@repo, "catalogues/embedded")
  @command "cd runtime && LCARS_TOOL_EVAL=1 mix run --no-start " <>
             "../catalogues/embedded-overlay/generate.exs"

  setup do
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      Fleet.CapProfile.Image.unpublish()
      Fleet.SPBuilder.Image.unpublish()
      Fleet.Workflow.Loader.unpublish_all_images()
    end)

    :ok
  end

  # ─── the committed tree ─────────────────────────────────────────────────────────────────────

  describe "no drift" do
    test "catalogues/embedded is the regeneration from fleet and the overlay, byte for byte", %{
      tmp_dir: tmp
    } do
      out = Path.join(tmp, "embedded")
      assert :ok = Overlay.generate(base: @fleet, overlay: @overlay, out: out)

      # The comparison has a subject: the regeneration carries fleet's roles and their drafts.
      assert File.regular?(Path.join(out, "cap_profile/cap-profiles/engineer.yaml"))
      assert File.regular?(Path.join(out, "sp_builder/sp_drafts/agent-engineer-base.md"))

      assert drift(@embedded, out) == [],
             "catalogues/embedded drifted from fleet + its overlay — run `#{@command}` and " <>
               "commit the result:\n" <> Enum.join(drift(@embedded, out), "\n")
    end

    test "the overlay's three gaps are what the committed tree carries" do
      assert YamlElixir.read_from_file!(Path.join(@embedded, "catalogue.yaml"))["name"] ==
               "embedded"

      assert YamlElixir.read_from_file!(Path.join(@embedded, "catalogue.yaml"))["default_card"] ==
               "code"

      refute File.exists?(Path.join(@embedded, "workflow/workflow_maps/brief-gate.yaml"))
      refute File.exists?(Path.join(@embedded, "project_template"))
      assert File.regular?(Path.join(@embedded, "workflow/workflow_maps/code.yaml"))
    end
  end

  # ─── the pin ────────────────────────────────────────────────────────────────────────────────

  describe "a replaced file is pinned to the fleet file it replaces" do
    setup %{tmp_dir: tmp}, do: fixture(tmp)

    test "the generator refuses when the pinned fingerprint differs, names the file and both " <>
           "fingerprints, and writes nothing",
         %{base: base, overlay: overlay, out: out} do
      pinned = Overlay.sha256(Path.join(base, "catalogue.yaml"))
      File.mkdir_p!(out)
      File.write!(Path.join(out, "sentinel"), "the tree before\n")

      File.write!(Path.join(base, "catalogue.yaml"), "api_version: 1\nname: base\n# changed\n")
      current = Overlay.sha256(Path.join(base, "catalogue.yaml"))

      assert {:error, message} = generate(base, overlay, out)
      assert message =~ "`catalogue.yaml`"
      assert message =~ "épinglé #{pinned}"
      assert message =~ "actuel #{current}"

      assert File.ls!(out) == ["sentinel"]
      assert File.read!(Path.join(out, "sentinel")) == "the tree before\n"
      refute File.exists?(staging(out))
    end

    test "the generator passes once the pin is redone", %{
      base: base,
      overlay: overlay,
      out: out
    } do
      File.write!(Path.join(base, "catalogue.yaml"), "api_version: 1\nname: base\n# changed\n")
      assert {:error, _} = generate(base, overlay, out)

      pin!(overlay, Overlay.sha256(Path.join(base, "catalogue.yaml")))

      assert :ok = generate(base, overlay, out)
      assert File.read!(Path.join(out, "catalogue.yaml")) == "api_version: 1\nname: derived\n"
    end

    test "a change of a fleet file the overlay does not replace reaches the output", %{
      base: base,
      overlay: overlay,
      out: out
    } do
      assert :ok = generate(base, overlay, out)
      assert File.read!(Path.join(out, "docs/keep.md")) == "kept\n"

      File.write!(Path.join(base, "docs/keep.md"), "kept, then corrected in fleet\n")

      assert :ok = generate(base, overlay, out)
      assert File.read!(Path.join(out, "docs/keep.md")) == "kept, then corrected in fleet\n"
      # the rest of the overlay still holds: replaced, added, removed
      assert File.read!(Path.join(out, "catalogue.yaml")) == "api_version: 1\nname: derived\n"
      assert File.read!(Path.join(out, "added.md")) == "added by the overlay\n"
      refute File.exists?(Path.join(out, "gone"))
    end

    test "a fleet file replaced without a pin is refused, with the pin to write", %{
      base: base,
      overlay: overlay,
      out: out
    } do
      put!(overlay, "files/docs/keep.md", "replaced, unpinned\n")

      assert {:error, message} = generate(base, overlay, out)
      assert message =~ "remplacement non épinglé : `files/docs/keep.md`"
      assert message =~ "docs/keep.md: #{Overlay.sha256(Path.join(base, "docs/keep.md"))}"
      refute File.exists?(out)
    end
  end

  # ─── harness material ───────────────────────────────────────────────────────────────────────

  describe "no harness material in the output" do
    setup %{tmp_dir: tmp}, do: fixture(tmp)

    test "a CLAUDE.md, a CLAUDE.local.md or a .claude path outside the removals is refused, " <>
           "each path named, nothing written",
         %{base: base, overlay: overlay, out: out} do
      put!(base, "docs/CLAUDE.md", "harness\n")
      put!(base, "deep/er/CLAUDE.local.md", "harness\n")
      put!(base, "tools/.claude/settings.json", "{}\n")

      assert {:error, message} = generate(base, overlay, out)
      assert message =~ "matière de harnais"
      assert message =~ "  - docs/CLAUDE.md"
      assert message =~ "  - deep/er/CLAUDE.local.md"
      assert message =~ "  - tools/.claude"
      refute File.exists?(out)
      refute File.exists?(staging(out))
    end

    test "the same material under a removed path passes: a removal is the way out", %{
      base: base,
      overlay: overlay,
      out: out
    } do
      put!(base, "gone/CLAUDE.md", "harness\n")
      put!(base, "gone/deeper/.claude/settings.json", "{}\n")

      assert :ok = generate(base, overlay, out)
      refute File.exists?(Path.join(out, "gone"))
    end

    test "an overlay file is held to the same rule", %{base: base, overlay: overlay, out: out} do
      put!(overlay, "files/added/CLAUDE.md", "harness\n")

      assert {:error, message} = generate(base, overlay, out)
      assert message =~ "  - added/CLAUDE.md"
      refute File.exists?(out)
    end
  end

  # ─── the catalogue it is ────────────────────────────────────────────────────────────────────

  test "embedded passes every check a boot plays" do
    assert File.regular?(Path.join(@embedded, "catalogue.yaml")),
           "embedded not found at #{@embedded}"

    assert {:ok, %{root: root}} = CatalogueVerify.verify(@embedded)
    assert root == @embedded
  end

  test "a project of embedded is born from fleet's template: it carries none, and is found" do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :catalogue_install_dirs, [
      Path.join(@repo, "catalogues")
    ])

    # discovered, so the fallback below is the one of a KNOWN catalogue, not of an unknown name
    assert Fleet.Catalogue.root_for("embedded") == @embedded

    assert Scaffold.template_root("embedded") ==
             {Fleet.Catalogue.project_template_root(), :fallback}

    # the contrast, through the same discovery: a catalogue that ships its template gets its own
    web_demo = Fleet.Catalogue.root_for("web-demo")
    assert {own, :own} = Scaffold.template_root("web-demo")
    assert own == Path.join(web_demo, "project_template")
  end

  # ─── helpers ────────────────────────────────────────────────────────────────────────────────

  # A base of four files, an overlay that replaces one (pinned), adds one and removes a tree. No
  # sp-map: nothing to compose, and a composition attempt would fail the case.
  defp fixture(tmp) do
    base = Path.join(tmp, "base")
    overlay = Path.join(tmp, "overlay")
    put!(base, "catalogue.yaml", "api_version: 1\nname: base\n")
    put!(base, "docs/keep.md", "kept\n")
    put!(base, "workflow/a.yaml", "kind: WorkflowMap\n")
    put!(base, "gone/x.md", "removed by the overlay\n")
    put!(overlay, "files/catalogue.yaml", "api_version: 1\nname: derived\n")
    put!(overlay, "files/added.md", "added by the overlay\n")
    pin!(overlay, Overlay.sha256(Path.join(base, "catalogue.yaml")))
    %{base: base, overlay: overlay, out: Path.join(tmp, "out")}
  end

  defp pin!(overlay, sha) do
    put!(overlay, "overlay.yaml", "removed:\n  - gone\nreplaced:\n  catalogue.yaml: #{sha}\n")
  end

  defp put!(root, rel, content) do
    path = Path.join(root, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp generate(base, overlay, out) do
    Overlay.generate(
      base: base,
      overlay: overlay,
      out: out,
      compose_drafts: fn root ->
        flunk("no sp-map in the fixture, yet drafts composed in #{root}")
      end
    )
  end

  defp staging(out), do: Path.join(Path.dirname(out), ".#{Path.basename(out)}.generating")

  # Every difference between two trees: a file on one side only, other bytes, another
  # executable bit (git keeps it).
  defp drift(committed, regenerated) do
    a = files(committed)
    b = files(regenerated)

    only_committed = for f <- a, f not in b, do: "only in catalogues/embedded: #{f}"
    only_regenerated = for f <- b, f not in a, do: "missing from catalogues/embedded: #{f}"

    changed =
      for f <- a,
          f in b,
          bytes_or_mode(Path.join(committed, f)) != bytes_or_mode(Path.join(regenerated, f)),
          do: "differs: #{f}"

    only_committed ++ only_regenerated ++ changed
  end

  defp files(root) do
    root
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, root))
    |> Enum.sort()
  end

  defp bytes_or_mode(path) do
    {File.read!(path), Bitwise.band(File.stat!(path).mode, 0o111) != 0}
  end
end
