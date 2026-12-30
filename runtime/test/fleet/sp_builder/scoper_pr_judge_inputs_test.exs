defmodule Fleet.SPBuilder.ScoperPrJudgeInputsTest do
  @moduledoc """
  The scoper decides whether a criterion is decidable by the PR judge from one list: what that
  judge receives and what it does not see (`method/brief-review`, « Un critère que le juge de la PR
  peut décider »). The list says what the PR judges are actually given:

    - the CI runs of their project, read and never launched — a criterion proved by a run the
      producer cites is decidable;
    - for the judges that carry the probe, a `relevant` comes with the excerpt naming the red
      tests, an untrusted output of the delivery, never a fact;
    - what they still do not see: the PR body and comments, the ticket thread beyond the
      producer's note, the fleet registry, what happens after the merge.

  Read in the rendered draft of `scoper`, in `fleet` and in the regenerated `embedded`. Prose wraps
  anywhere: the prompt is compared with its whitespace folded.
  """
  use ExUnit.Case, async: true

  @repo Path.expand("../../../..", __DIR__)
  @fleet Path.join(@repo, "runtime/priv/catalogue")
  @embedded Path.join(@repo, "catalogues/embedded")

  @section "### Un critère que le juge de la PR peut décider"

  @unseen [
    "le corps et les commentaires de la PR",
    "le fil du ticket hors la note du producteur",
    "le registre de la fleet",
    "tout ce qui arrive après le merge"
  ]

  defp flat(text), do: String.replace(text, ~r/\s+/u, " ")

  # The two lists of the section: what the PR judge receives, what it does not see.
  defp lists(root) do
    sp = "scoper" |> Fleet.SPBuilder.sp_draft_path(root) |> File.read!() |> flat()

    assert [_, section] = String.split(sp, @section, parts: 2)
    assert [opening, rest] = String.split(section, "Ce qu'il reçoit :", parts: 2)
    assert [received, rest] = String.split(rest, "Ce qu'il ne voit pas :", parts: 2)
    assert [not_seen, _] = String.split(rest, "Un critère qui dépend", parts: 2)

    {opening, received, not_seen}
  end

  for {name, root} <- [fleet: @fleet, embedded: @embedded] do
    describe "the scoper of #{name} knows what the PR judge receives" do
      setup do
        {opening, received, not_seen} = lists(unquote(root))
        %{opening: opening, received: received, not_seen: not_seen}
      end

      test "it reads the CI runs of its project, and the forge is no longer excluded whole",
           %{opening: opening, received: received, not_seen: not_seen} do
        assert received =~ "les **runs de CI de son projet**, en lecture"
        assert received =~ "Il lit des runs qui existent, il n'en lance aucun"

        refute not_seen =~ "la forge en général"
        assert not_seen =~ "la forge au-delà des runs de CI de son projet"
        refute opening =~ "aveugle à la forge"
      end

      test "a `relevant` probe comes with the excerpt of the red tests, untrusted",
           %{received: received} do
        assert received =~ "Quand elle rend `relevant`, elle s'accompagne d'un"
        assert received =~ "**extrait de la suite qui nomme les tests rouges**"
        assert received =~ "une sortie de la livraison, marquée non fiable"
        assert received =~ "ne prend jamais pour un fait"
      end

      test "what it still does not see is still said", %{not_seen: not_seen} do
        for unseen <- @unseen do
          assert not_seen =~ unseen, "the scoper no longer says the PR judge misses: #{unseen}"
        end
      end
    end
  end
end
