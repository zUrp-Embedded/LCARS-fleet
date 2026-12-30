defmodule Fleet.Workflow.CodeCardTest do
  @moduledoc """
  The shipped `code` card: the card of the code, born identical to `brief-gate` so that a project
  migrates from one to the other without changing behaviour, and so that the hardenings of the code
  land on `code` alone. Here: it loads and is published at boot, it IS `brief-gate` outside its
  metadata, a project can declare it, and the catalogue's default stays `brief-gate`.

  The identity test is the guard of the copy: it fails the day the two cards diverge, so a
  divergence is made on purpose — the card and this test in the same change.
  """
  # Serialized: boot publication writes node-global card images.
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  alias Fleet.Project.Declaration
  alias Fleet.Workflow.{CardChoice, Loader}

  @shipped Path.expand("../../../priv/catalogue/workflow/workflow_maps", __DIR__)
  @shipped_root Path.expand("../../../priv/catalogue", __DIR__)

  # The normalized keys that come from `metadata` and name or present a card, not its behaviour.
  @presentation ~w(name description presentation)

  setup do
    on_exit(&Loader.unpublish_all_images/0)
  end

  defp shipped(name), do: Loader.load!(name, workflow_maps_root: @shipped)

  defp raw(name),
    do: YamlElixir.read_from_file!(Path.join(@shipped, "#{name}.yaml"))

  describe "the card" do
    test "loads from the shipped catalogue, project-scoped, and the boot guards publish it" do
      assert %{
               "name" => "code",
               "scope" => "project",
               "choice_only" => false,
               "status" => "canon"
             } =
               shipped("code")

      assert :ok = Fleet.Pilot.Application.verify_cards_and_roles!()
      assert "code" in Loader.canon_names()
      assert %{"name" => "code"} = Loader.load!("code")
    end

    test "states what it does today, what it is for, and that brief-gate stays the default" do
      card = shipped("code")

      for field <- ~w(description presentation) do
        text = card[field]
        assert is_binary(text) and text != "", "code has no #{field}"
        assert text =~ "identique à brief-gate", "#{field} does not say it is brief-gate today"
        assert text =~ "durcissements", "#{field} does not say what it is for"
        assert text =~ "défaut", "#{field} does not say brief-gate stays the default"
      end
    end
  end

  describe "the same behaviour as brief-gate" do
    test "the loaded cards are equal field by field, outside the presentation metadata" do
      code = shipped("code")
      brief_gate = shipped("brief-gate")

      # The same keys, so a field the loader starts carrying is compared too.
      assert Map.keys(code) == Map.keys(brief_gate)

      for key <- Map.keys(code) -- @presentation do
        assert code[key] == brief_gate[key],
               "`code` and `brief-gate` diverge on #{key}: #{inspect(code[key])} vs " <>
                 "#{inspect(brief_gate[key])}. A divergence is a deliberate change of the code " <>
                 "card — make it in its yaml AND here, never by drift"
      end
    end

    test "the declared spec is the same document, key by key" do
      # Normalization keeps the keys it knows; the raw spec catches a key it would drop.
      assert raw("code")["spec"] == raw("brief-gate")["spec"]
      assert raw("code")["kind"] == raw("brief-gate")["kind"]

      # Outside its presentation, metadata says nothing either card does not say.
      assert Map.drop(raw("code")["metadata"], @presentation) ==
               Map.drop(raw("brief-gate")["metadata"], @presentation)
    end

    test "that behaviour is the scoper on the brief, then the engineer, judged by the PR jury" do
      code = shipped("code")

      assert %{"role" => "scoper", "judge_target" => "brief", "needs" => []} =
               code["steps"]["brief-review"]

      assert %{"role" => "engineer", "needs" => ["brief-review"]} = code["steps"]["build"]
      assert code["jury"] == ["qualifier", "reviewer"]
      assert code["ci"] == "required"
      assert code["verdict_policy"] == %{"block_at" => "important"}
      assert code["max_rework_rounds"] == 2
      assert code["merge"] == "judged"
    end
  end

  describe "choosable and declarable" do
    test "chosen for a code ticket, refused for a workshop one" do
      lopts = [workflow_maps_root: @shipped]
      assert {:ok, "code"} = CardChoice.choosable("code", :code, lopts)

      assert {:error, {:card_face_mismatch, "code", _}} =
               CardChoice.choosable("code", :workshop, lopts)
    end

    test "a project declares it as its card, and reads it back", %{tmp_dir: tmp} do
      assert :ok = Declaration.declarable_card("code", nil, workflow_maps_root: @shipped)

      proj = Path.join(tmp, "demo")
      File.mkdir_p!(proj)
      assert :ok = Declaration.write(proj, justification: "x", workflow_map: "code")

      d = proj |> Path.join(".lcars.json") |> File.read!() |> Jason.decode!()
      assert d["pipeline_default"] == "code"
      assert "code" == Declaration.pipeline_default("fleet/demo", code_root: tmp)
    end
  end

  describe "the default does not change" do
    test "the catalogue's default card and the declaration template stay brief-gate" do
      assert Fleet.Catalogue.default_card() == "brief-gate"

      template =
        @shipped_root
        |> Path.join("cap_profile/config/declaration-template.json")
        |> File.read!()
        |> Jason.decode!()

      assert template["pipeline_default"] == "brief-gate"
    end

    test "a project without a declaration takes brief-gate", %{tmp_dir: tmp} do
      assert "brief-gate" == Declaration.pipeline_default("fleet/ghost", code_root: tmp)

      assert :ok = Declaration.write(tmp, justification: "x")
      d = tmp |> Path.join(".lcars.json") |> File.read!() |> Jason.decode!()
      assert d["pipeline_default"] == "brief-gate"
    end
  end
end
