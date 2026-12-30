defmodule Fleet.Workflow.LoaderShippedCatalogueTest do
  @moduledoc """
  The shipped `fleet` catalogue carries exactly the cards that run: `brief-gate`, `code`,
  `workshop-direct`, `doc`, `ressources` and `exploration`. A card left in it is a card an
  architect can pick, so the list is pinned whole — on disk and in the image the boot guards
  publish — and the technical cards are read from the test fixtures, never from priv.
  Serial: publication writes node-global images, cleared on exit like `Fleet.CatalogueTest` does.
  """
  use ExUnit.Case, async: false

  alias Fleet.Test.CardFixtures
  alias Fleet.Workflow.Loader

  @shipped ~w(brief-gate code doc exploration ressources workshop-direct)

  test "the shipped catalogue lists exactly its six cards, on disk and published at boot" do
    dir = Fleet.Catalogue.workflow_maps_root()
    assert dir == CardFixtures.shipped_dir()

    # Disk: workflow_maps_root bypasses every image.
    assert Loader.canon_names!(workflow_maps_root: dir) == @shipped

    # Boot: the same publication and guards the step rail runs before it serves a ticket.
    on_exit(&Loader.unpublish_all_images/0)
    assert :ok = Fleet.Pilot.Application.verify_cards_and_roles!()
    assert Loader.canon_names(catalogue_root: dir) == @shipped

    for name <- @shipped do
      assert %{"name" => ^name} = Loader.load!(name, catalogue_root: dir)
    end
  end

  test "the default card is still brief-gate, and it loads" do
    assert Fleet.Catalogue.default_card() == "brief-gate"
    assert %{"name" => "brief-gate"} = Loader.load!("brief-gate")
  end

  test "the technical cards live in the test fixtures, out of the shipped catalogue" do
    fixtures = Loader.canon_names!(workflow_maps_root: CardFixtures.dir())

    statuses =
      for name <- fixtures,
          into: MapSet.new(),
          do: Loader.load!(name, workflow_maps_root: CardFixtures.dir())["status"]

    # Both technical statuses are represented, so the disjointness below cannot pass vacuously.
    assert MapSet.subset?(MapSet.new(~w(smoke demo)), statuses)
    assert MapSet.disjoint?(MapSet.new(fixtures), MapSet.new(@shipped))
  end
end
