defmodule Fleet.Test.CardFixtures do
  use Boundary, deps: [], exports: []

  @moduledoc """
  Cards the tests read and the shipped catalogue does not carry, under
  `test/fixtures/catalogue/workflow_maps/`:

    * the technical cards (`status: smoke` / `demo`), test tools that left the shipped
      catalogue;
    * `jury-vide`, `jury-vide-ci`, `jury-qualifier` — project-scoped cards with no judge (twice,
      so a revision can change card without changing the jury's size) and with the qualifier
      alone, for the witnesses that measure a change of jury.

  `dir/0` is that directory, a Loader root on its own (`workflow_maps_root:`). `with_shipped!/1`
  copies the shipped cards next to the fixtures into a fresh directory, for a witness that needs
  both a fixture card and a shipped one in the same root: the shipped cards are copied from priv,
  never restated, so they cannot drift from what the release carries.
  """

  @dir Path.expand("../fixtures/catalogue/workflow_maps", __DIR__)

  @doc "The fixture card directory."
  @spec dir() :: Path.t()
  def dir, do: @dir

  @doc "The shipped catalogue's card directory."
  @spec shipped_dir() :: Path.t()
  def shipped_dir,
    do: Application.app_dir(:lcars_fleet, "priv/catalogue/workflow/workflow_maps")

  @doc "Writes the shipped cards and the fixture cards into `<tmp>/workflow_maps`; returns it."
  @spec with_shipped!(Path.t()) :: Path.t()
  def with_shipped!(tmp) do
    root = Path.join(tmp, "workflow_maps")
    File.mkdir_p!(root)

    for src <- [shipped_dir(), dir()], path <- Path.wildcard(Path.join(src, "*.yaml")) do
      File.cp!(path, Path.join(root, Path.basename(path)))
    end

    root
  end
end
