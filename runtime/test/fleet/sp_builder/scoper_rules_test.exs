defmodule Fleet.SPBuilder.ScoperRulesTest do
  @moduledoc """
  The brief judge's rules, read where the scoper reads them: its composed prompt and the template
  of its order. A deducible finding is a correction and the ticket continues; a decision is sent
  back, mixed or not; a likely `blocked` is blocking (an exploration ticket excepted); the verdict
  says everything even when it continues; excess is flagged, never blocking. The architect's
  prompt says what this changes for it. Prose wraps anywhere, so every text is compared with its
  whitespace folded.
  """
  use ExUnit.Case, async: true

  alias Fleet.SPBuilder.Blocks
  alias Fleet.Workflow.GateBrief

  defp flat(text), do: String.replace(text, ~r/\s+/, " ")

  defp composed(role) do
    dir = Fleet.Catalogue.sp_blocks_root()
    blocks = Map.fetch!(Blocks.role_map(dir), role)
    role |> Blocks.compose!(blocks, dir) |> flat()
  end

  defp brief_template do
    %{step: "s", workflow_map_id: "p", gate: nil, subject: :brief, outputs: %{"brief" => "b"}}
    |> GateBrief.build()
    |> flat()
  end

  describe "the scoper's prompt" do
    setup do: %{sp: composed("scoper")}

    test "a deducible finding is a correction, and the ticket continues", %{sp: sp} do
      assert sp =~ "Un constat déductible se corrige, il ne se renvoie pas."
      assert sp =~ "un fait faux**, remplacé par le vrai cité"
      assert sp =~ "un lecteur à ajouter"
      assert sp =~ "une contradiction interne qui n'a qu'une lecture"
      assert sp =~ "la forme réécrite d'un critère"
      assert sp =~ "Une correction se rend **avec ses deux sources**"
    end

    test "it knows the engineer checks a correction against the source before following it",
         %{sp: sp} do
      assert sp =~ "L'engineer **vérifie** chaque correction contre la source qu'elle cite"
      assert sp =~ "celle que la source dément, il ne la suit pas"
    end

    test "a decision is sent back, mixed with corrections or not", %{sp: sp} do
      assert sp =~ "Une décision n'est **jamais** mineure"
      assert sp =~ "Le cas mixte renvoie aussi."
      assert sp =~ "ne laisse à l'architecte que les décisions"
    end

    test "a likely `blocked` is blocking, an exploration ticket excepted", %{sp: sp} do
      assert sp =~ "prévoir l'échec ne le rend pas acceptable"
      assert sp =~ "**Exception** : un ticket d'exploration"
    end

    test "the verdict says everything, even in a `continue`", %{sp: sp} do
      assert sp =~ "La règle vaut **aussi pour un `continue` avec corrections**"
    end

    test "excess is flagged in its own section, never blocking, never a dispensation", %{sp: sp} do
      assert sp =~ "### Ce qui est de trop"
      assert sp =~ "Cette section **ne bloque jamais**"
      assert sp =~ "elle ne dispense pas le producteur de suivre le brief"
    end

    test "the recurring defects are named, in no imposed order", %{sp: sp} do
      for defect <- [
            "un critère que le juge ne peut pas décider",
            "un fait faux",
            "une borne qui interdit la preuve",
            "un lecteur oublié",
            "une décision laissée ouverte",
            "une sortie `blocked` manquante"
          ] do
        assert sp =~ "**#{defect}**"
      end

      assert sp =~ "dans l'ordre qui te convient"
    end

    test "no text sends back what a correction settles", %{sp: sp} do
      refute sp =~ "propose la réécriture dans ton renvoi"
      refute sp =~ "obéit à la règle du renvoi"
      refute sp =~ "sinon tu le renvoies avec des consignes"
    end
  end

  test "the template of the scoper's order admits a `continue` with corrections" do
    brief = brief_template()

    refute brief =~ "A claim false against the source is sent back"
    assert brief =~ "`continue`, as it stands or with the corrections you write into your verdict"
    assert brief =~ "is a correction, and the brief continues"
    assert brief =~ "is sent back, even mixed with corrections"
    assert brief =~ "is blocking — unless it is an exploration ticket"
    assert brief =~ "`### Ce qui est de trop`"
  end

  test "the architect's prompt says what a scoper's `continue` now carries" do
    sp = composed("architect")

    assert sp =~ "Un `continue` peut porter des corrections."
    assert sp =~ "vérifie chaque correction contre la source avant de la suivre"
    assert sp =~ "Quand ton journal dit l'étape du scoper franchie"
    refute sp =~ "fausse ou invérifiable, il renvoie"
  end
end
