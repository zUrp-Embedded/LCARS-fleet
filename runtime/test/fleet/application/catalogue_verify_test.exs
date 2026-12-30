defmodule Fleet.Application.CatalogueVerifyTest do
  @moduledoc """
  Verifies bundled and mutated catalogue roots without starting pods or a release.
  Serial because image publication is global; cleanup unpublishes images rather
  than restoring previous snapshots. Cases check stage attribution, not all boot behavior.
  """
  use ExUnit.Case, async: false

  alias Fleet.Application.CatalogueVerify

  @moduletag :tmp_dir

  setup do
    on_exit(fn ->
      Fleet.CapProfile.Image.unpublish()
      Fleet.SPBuilder.Image.unpublish()
      Fleet.Workflow.Loader.unpublish_all_images()
    end)

    :ok
  end

  # Dereference the bundled priv symlink before mutation so fixtures cannot edit the source.
  defp catalogue_copy(tmp) do
    copy = Path.join(tmp, "catalogue")
    File.cp_r!(Fleet.Catalogue.root(), copy, dereference_symlinks: true)
    copy
  end

  test "the bundled catalogue passes every check" do
    assert {:ok, %{root: root, assumptions: assumptions}} =
             CatalogueVerify.verify(to_string(Fleet.Catalogue.root()))

    assert root == to_string(Fleet.Catalogue.root())

    assert Enum.any?(assumptions, &(&1 =~ "root read"))
    assert Enum.any?(assumptions, &(&1 =~ "IGNORED"))
  end

  # The demonstration catalogue the image ships (catalogues/web-demo), read where the repository
  # carries it: catalogue docs promise it passes the same checks as the bundled one.
  test "the shipped web-demo catalogue passes every check" do
    root = Path.expand("../../../../catalogues/web-demo", __DIR__)
    assert File.regular?(Path.join(root, "catalogue.yaml")), "web-demo not found at #{root}"

    assert {:ok, %{root: ^root}} = CatalogueVerify.verify(root)
  end

  test "a catalogue with NO cap-profiles of its own says so in the assumptions, and is not refused for it",
       %{tmp_dir: tmp} do
    copy = catalogue_copy(tmp)
    File.rm_rf!(Path.join(copy, "cap_profile/cap-profiles"))

    # Missing own profiles are named; success still depends on roles used by cards.
    {verdict, log} = ExUnit.CaptureLog.with_log(fn -> CatalogueVerify.verify(copy) end)

    assumptions =
      case verdict do
        {:ok, %{assumptions: a}} ->
          a

        {:error, %{assumptions: a, findings: findings}} ->
          refute Enum.any?(findings, &(&1.stage == "business catalogue advice")),
                 "the advice stage must not refuse an absent directory: #{inspect(findings)}"

          a
      end

    assert Enum.any?(assumptions, &(&1 =~ "cap-profiles: NONE of its own"))
    refute log =~ "declares NO judge", "no judge to advise about when there is no index at all"
  end

  test "the bundled catalogue's assumptions name where its cap-profiles were read" do
    assert {:ok, %{assumptions: assumptions}} =
             CatalogueVerify.verify(to_string(Fleet.Catalogue.root()))

    assert Enum.any?(assumptions, &(&1 =~ "cap-profiles: read from"))
  end

  test "a catalogue whose own roles carry NO judge gets the advice, as a warning and not a refusal",
       %{tmp_dir: tmp} do
    copy = catalogue_copy(tmp)
    dir = Path.join(copy, "cap_profile/cap-profiles")

    judges =
      dir
      |> File.ls!()
      |> Enum.map(&Path.join(dir, &1))
      |> Enum.filter(&(File.regular?(&1) and File.read!(&1) =~ "brief_kind: judge"))

    assert judges != [], "the bundled catalogue is expected to declare at least one judge"
    Enum.each(judges, &File.rm!/1)

    {verdict, log} = ExUnit.CaptureLog.with_log(fn -> CatalogueVerify.verify(copy) end)
    assert log =~ "declares NO judge"

    case verdict do
      {:ok, _} ->
        :ok

      {:error, %{findings: findings}} ->
        refute Enum.any?(findings, &(&1.stage == "business catalogue advice"))
    end
  end

  test "it restores the previous root on the way out", %{tmp_dir: tmp} do
    Application.delete_env(:lcars_fleet, :catalogue_root)
    _ = CatalogueVerify.verify(catalogue_copy(tmp))
    assert Application.fetch_env(:lcars_fleet, :catalogue_root) == :error
  end

  test "an absent manifest is refused at the precondition, nothing downstream runs", %{
    tmp_dir: tmp
  } do
    bare = Path.join(tmp, "bare")
    File.mkdir_p!(bare)

    assert {:error, %{findings: findings}} = CatalogueVerify.verify(bare)

    assert [%{stage: "catalogue manifest"}] = findings
  end

  test "a foreign api_version is refused, and the finding names the stage", %{tmp_dir: tmp} do
    copy = catalogue_copy(tmp)
    File.write!(Path.join(copy, "catalogue.yaml"), "api_version: 99\n")

    assert {:error, %{findings: [%{stage: "catalogue manifest", error: error}]}} =
             CatalogueVerify.verify(copy)

    assert error =~ "99"
  end

  test "a card naming a role the catalogue does not carry is refused at the card stage",
       %{tmp_dir: tmp} do
    copy = catalogue_copy(tmp)

    # Anchor the YAML mutation on a real step's indentation, not a role mention in comments.
    map = Path.join(copy, "workflow/workflow_maps/doc.yaml")

    content =
      map
      |> File.read!()
      |> String.replace(~r/^      role: \w+/m, "      role: ghost_role_absent", global: false)

    File.write!(map, content)

    refute File.read!(map) =~ "role: scribe",
           "the step mutation did not land on a real step role"

    assert {:error, %{findings: findings}} = CatalogueVerify.verify(copy)

    assert Enum.any?(findings, &(&1.stage == "cards + structural roles")),
           "a card pointing at a missing role should fail the card stage, got: #{inspect(findings)}"

    refute Enum.any?(findings, &(&1.stage =~ "image")),
           "the images were intact — they must not appear as findings"
  end

  # The verdict floor of a card with a jury (`important`) is not the catalogue's to lower: `code`
  # mutated to `critical`, then stripped of its policy, is refused at the card stage, by name.
  for {label, from, to} <- [
        {"at `critical`", "    block_at: important\n", "    block_at: critical\n"},
        {"with no policy", "  verdict_policy:\n    block_at: important\n", ""}
      ] do
    test "a card with a jury #{label} is refused at the card stage, naming the card",
         %{tmp_dir: tmp} do
      copy = catalogue_copy(tmp)
      map = Path.join(copy, "workflow/workflow_maps/code.yaml")
      original = File.read!(map)
      content = String.replace(original, unquote(from), unquote(to))

      refute content == original, "the mutation did not land on code.yaml's policy"
      File.write!(map, content)

      assert {:error, %{findings: findings}} = CatalogueVerify.verify(copy)

      assert [%{error: error}] = Enum.filter(findings, &(&1.stage == "cards + structural roles"))
      assert error =~ "workflow map code has a jury"
      assert error =~ "at `important` or stricter"
    end
  end

  test "a role that is schema-valid but not spawn-ready fails the canon spawn-proof stage",
       %{tmp_dir: tmp} do
    # Declare a nonexistent template explicitly: deleting a historically used template
    # stopped exercising spawn-proof once no role referenced it. Deleting a draft
    # fails earlier at image publication, so it cannot witness this stage.
    copy = catalogue_copy(tmp)
    profile = Path.join(copy, "cap_profile/cap-profiles/qualifier.yaml")

    File.write!(
      profile,
      String.replace(
        File.read!(profile),
        "subagent_template: null",
        "subagent_template: fantome-qui-nexiste-pas",
        global: false
      )
    )

    assert {:error, %{findings: findings}} = CatalogueVerify.verify(copy)

    assert Enum.any?(findings, &(&1.stage == "canon spawn-proof")),
           "a role missing its subagent template should fail the spawn-proof, got: #{inspect(findings)}"

    refute Enum.any?(findings, &(&1.stage =~ "image")),
           "the images were intact — they must not appear as findings"
  end

  test "a role DECLARED by a catalogue that carries no SP for it is refused at the image", %{
    tmp_dir: tmp
  } do
    copy = catalogue_copy(tmp)
    File.rm!(Path.join(copy, "sp_builder/sp_drafts/agent-engineer-base.md"))

    assert {:error, %{findings: findings}} = CatalogueVerify.verify(copy)

    assert Enum.any?(findings, &(&1.stage == "sp-builder image" and &1.error =~ "engineer")),
           "got: #{inspect(findings)}"
  end

  test "carrying a draft WITHOUT the role is a supersession, and stays silent", %{tmp_dir: tmp} do
    # A catalogue may override the prompt of a system role without redeclaring that role.
    copy = catalogue_copy(tmp)

    File.write!(
      Path.join(copy, "sp_builder/sp_drafts/agent-gatekeeper-base.md"),
      "# Gatekeeper, in my own words\n"
    )

    assert {:ok, _} = CatalogueVerify.verify(copy)
  end

  test "a business catalogue overriding a SYSTEM role BY NAME passes", %{tmp_dir: tmp} do
    # Same-name overrides are allowed; structural conflicts are checked on the merged index.
    copy = catalogue_copy(tmp)

    override =
      Fleet.Catalogue.system_root()
      |> Path.join("cap_profile/cap-profiles/architect.yaml")
      |> File.read!()

    # Keep the override byte-identical to isolate superposition from content validity.
    File.write!(Path.join(copy, "cap_profile/cap-profiles/architect.yaml"), override)

    assert {:ok, _} = CatalogueVerify.verify(copy)
  end

  test "a catalogue with NO sp_blocks/ passes — hand-written drafts owe no blocks", %{
    tmp_dir: tmp
  } do
    # Finished hand-written drafts need no build-time sp_blocks tree.
    copy = catalogue_copy(tmp)
    File.rm_rf!(Path.join(copy, "sp_builder/sp_blocks"))

    assert {:ok, _} = CatalogueVerify.verify(copy)
  end

  test "verify covers the CATALOGUE, not the deployment — no forge/token guard leaks in",
       %{tmp_dir: tmp} do
    # This calls the verifier with ambient test configuration; it does not explicitly
    # remove forge settings or tokens to prove independence from them.
    assert {:ok, _} = CatalogueVerify.verify(catalogue_copy(tmp))
  end

  describe "the socle — no catalogue replaces nor withdraws it, any may add on top" do
    # web-demo: four hand-written drafts, no modop declared — the catalogue that owes everything
    # to the composition. Its manifest name stays `web-demo`, so the refusal names it.
    defp web_demo_copy(tmp) do
      copy = Path.join(tmp, "web-demo")
      File.cp_r!(Path.expand("../../../../catalogues/web-demo", __DIR__), copy)
      copy
    end

    defp put_file(root, rel, content) do
      path = Path.join(root, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
      path
    end

    defp socle_refusal(copy) do
      assert {:error, %{findings: findings}} = CatalogueVerify.verify(copy)

      assert [%{error: error}] =
               Enum.filter(findings, &(&1.stage == "canon spawn-proof" and &1.error =~ "socle")),
             "expected one socle refusal at the canon spawn-proof, got: #{inspect(findings)}"

      assert error =~ "catalogue `web-demo`"
      error
    end

    test "a block at a socle block's path is a replacement: refused, catalogue/roles/block named",
         %{tmp_dir: tmp} do
      copy = web_demo_copy(tmp)
      shadow = put_file(copy, "sp_builder/sp_blocks/core/evidence.md", "## Preuve, plus tard\n")

      error = socle_refusal(copy)
      assert error =~ "`core/evidence`"
      assert error =~ shadow
      assert error =~ ~r/roles it is due to: [^)]*\bdev\b/
    end

    test "a bundle at the socle bundle's path is a replacement too", %{tmp_dir: tmp} do
      copy = web_demo_copy(tmp)
      put_file(copy, "cap_profile/modop-bundles/adresser-un-agent/sp.md", "# Obeis\n")

      assert socle_refusal(copy) =~ "`adresser-un-agent`"
    end

    test "a template that no longer renders @modop_fragments omits the socle bundle: refused",
         %{tmp_dir: tmp} do
      copy = web_demo_copy(tmp)
      put_file(copy, "sp_builder/templates/sp_template.eex", "# Prompt — <%= @pod_id %>\n")

      error = socle_refusal(copy)
      assert error =~ ~r/canon role "[a-z-]+"/
      assert error =~ "would not carry the socle adresser-un-agent"
    end

    test "a role that names the socle bundle in an incompatible: pair withdraws it: refused", %{
      tmp_dir: tmp
    } do
      copy = web_demo_copy(tmp)
      dev = Path.join(copy, "cap_profile/cap-profiles/dev.yaml")
      yaml = File.read!(dev)
      assert yaml =~ "    incompatible: []\n"

      withdrawal = "    incompatible: [[adresser-un-agent, tdd]]\n"
      File.write!(dev, String.replace(yaml, "    incompatible: []\n", withdrawal))

      error = socle_refusal(copy)
      assert error =~ ~s(canon role "dev")
      assert error =~ "names the socle adresser-un-agent"
    end

    test "adding on top is accepted: a mode and a rule of its own, beside the socle", %{
      tmp_dir: tmp
    } do
      copy = web_demo_copy(tmp)
      put_file(copy, "cap_profile/cap-profiles/modop/rigueur/profile.yaml", "{}\n")
      put_file(copy, "cap_profile/modop-bundles/rigueur/sp.md", "# Rigueur maison\n")

      dev = Path.join(copy, "cap_profile/cap-profiles/dev.yaml")
      yaml = String.replace(File.read!(dev), "    default: []\n", "    default: [rigueur]\n")
      File.write!(dev, yaml)

      draft = Path.join(copy, "sp_builder/sp_drafts/agent-dev-base.md")
      File.write!(draft, File.read!(draft) <> "\n## Regle de la maison — un test par bug\n")

      assert {:ok, _} = CatalogueVerify.verify(copy)

      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :catalogue_root, copy)
      :ok = Fleet.CapProfile.publish_image!()
      :ok = Fleet.SPBuilder.publish_image!()
      assert {:ok, prompt} = Fleet.Spawner.CanonProof.prompt("dev", copy)

      assert prompt =~ "Rigueur maison"
      assert prompt =~ "Regle de la maison"

      for id <- ~w(core/evidence core/producer-output adresser-un-agent),
          do: assert(prompt =~ String.trim(Fleet.SPBuilder.Socle.text_of!(id)), id)
    end
  end
end
