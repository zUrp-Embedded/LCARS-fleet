defmodule Fleet.Application.CatalogueVerifyDocsTest do
  @moduledoc """
  The catalogue docs name the stages `mix lcars.catalogue.verify` runs, in the order it runs them:
  `catalogues/README.md` and `catalogues/web-demo/GUIDE.md` each carry one list, delimited by
  `<!-- catalogue-verify-stages … -->` and `<!-- /catalogue-verify-stages -->`, one bullet per stage
  opening on its label in backticks. Those labels must equal the ones `catalogue_verify.ex` passes
  to its guard, the labels a refusal prints (`x <stage>: <error>`).

  The stages live in private functions, so the source is read as an AST rather than called: a stage
  is a binary label given to `guard/2` directly, or paired with an `fn` in a stage list. Both docs
  once listed an escalation-policy stage the verifier no longer had; this holds the two sides equal.
  """
  use ExUnit.Case, async: true

  @repo Path.expand("../../../..", __DIR__)
  @source Path.join(@repo, "runtime/lib/fleet/application/catalogue_verify.ex")
  @docs ["catalogues/README.md", "catalogues/web-demo/GUIDE.md"]

  @block ~r/<!-- catalogue-verify-stages\b.*?-->(.*?)<!-- \/catalogue-verify-stages -->/s
  @bullet ~r/^- `([^`]+)`/m

  defp executed_stages do
    {_ast, stages} =
      @source
      |> File.read!()
      |> Code.string_to_quoted!()
      |> Macro.prewalk([], fn node, acc -> {node, stage_of(node) ++ acc} end)

    Enum.reverse(stages)
  end

  defp stage_of({:guard, _, [label, {:fn, _, _}]}) when is_binary(label), do: [label]
  defp stage_of({label, {:fn, _, _}}) when is_binary(label), do: [label]
  defp stage_of(_node), do: []

  defp documented_stages(rel) do
    text = File.read!(Path.join(@repo, rel))

    case Regex.scan(@block, text, capture: :all_but_first) do
      [[block]] ->
        @bullet |> Regex.scan(block, capture: :all_but_first) |> List.flatten()

      other ->
        flunk("#{rel}: expected one catalogue-verify-stages block, found #{length(other)}")
    end
  end

  test "the verifier's stages are read from its source — an empty read would hold nothing" do
    stages = executed_stages()
    assert "catalogue manifest" in stages
    assert length(stages) > 2
    assert stages == Enum.uniq(stages), "a stage label is given twice: #{inspect(stages)}"
  end

  for rel <- @docs do
    test "#{rel} names exactly the stages catalogue_verify.ex runs, in its order" do
      assert documented_stages(unquote(rel)) == executed_stages()
    end
  end
end
