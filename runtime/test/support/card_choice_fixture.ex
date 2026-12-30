defmodule Fleet.Test.CardChoiceFixture do
  use Boundary, deps: [Fleet.Catalogue, Fleet.TestEnv], exports: []

  @moduledoc """
  A test catalogue for per-ticket card choices, written under a tmp dir — never a real project's.

    * `brief-gate`     — project-scoped, code face (the catalogue's default card)
    * `deep-gate`      — project-scoped, code face, another pipeline than the default's (a
                         project-scoped card chosen per ticket is told apart from the default)
    * `light`          — `scope: ticket`, code face, no jury (choosable for a code ticket)
    * `workshop-direct`— the workshop RAIL (workshop face, scope derived)
    * `workshop-notes` — `choice_only: true`, workshop face (choosable, never the rail)

  `install!/2` writes it and points `:catalogue_root` at it (restored on exit), the catalogue named
  after the repo's owner so `Fleet.Workflow.Loader.card_opts_for_repo/1` resolves it.
  `ops!/2` makes the repo's ops face: a local Git repository under `<tmp>/ops/<project>`.
  """

  @cards %{
    "brief-gate" => """
    kind: WorkflowMap
    metadata:
      name: brief-gate
    spec:
      max_rework_rounds: 1
      jury: [qualifier]
      ci: ignore
      steps:
        brief-review:
          role: consultant
        build:
          role: engineer
          needs: [brief-review]
    """,
    "deep-gate" => """
    kind: WorkflowMap
    metadata:
      name: deep-gate
    spec:
      max_rework_rounds: 1
      jury: [qualifier]
      ci: ignore
      steps:
        design:
          role: engineer
    """,
    "light" => """
    kind: WorkflowMap
    metadata:
      name: light
      scope: ticket
    spec:
      max_rework_rounds: 1
      jury: []
      ci: ignore
      steps:
        quick:
          role: engineer
    """,
    "workshop-direct" => """
    kind: WorkflowMap
    metadata:
      name: workshop-direct
    spec:
      max_rework_rounds: 1
      jury: []
      ci: ignore
      steps:
        build:
          role: scribe
          face: workshop
    """,
    "workshop-notes" => """
    kind: WorkflowMap
    metadata:
      name: workshop-notes
      choice_only: true
    spec:
      max_rework_rounds: 1
      jury: []
      ci: ignore
      steps:
        notes:
          role: scribe
          face: workshop
    """
  }

  @doc "The fixture's card YAML, by name."
  @spec cards() :: %{String.t() => String.t()}
  def cards, do: @cards

  @doc "Writes the catalogue under `tmp/catalogue` for `owner`; returns its card directory."
  @spec install!(Path.t(), String.t()) :: Path.t()
  def install!(tmp, owner) do
    root = Path.join(tmp, "catalogue")
    maps = Path.join(root, Fleet.Catalogue.rel(:workflow_maps))
    File.mkdir_p!(maps)

    File.write!(
      Path.join(root, "catalogue.yaml"),
      "api_version: 1\nname: #{owner}\ndefault_card: brief-gate\n"
    )

    Enum.each(@cards, fn {name, yaml} -> File.write!(Path.join(maps, "#{name}.yaml"), yaml) end)
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :catalogue_root, root)
    maps
  end

  @doc "Creates the repo's ops face as a local Git repository; returns the ops ROOT."
  @spec ops!(Path.t(), String.t()) :: Path.t()
  def ops!(tmp, repo) do
    ops_root = Path.join(tmp, "ops")
    # The project's directory under the ops root is the repository's name (`Fleet.Layout`).
    work_dir = Path.join(ops_root, repo |> String.split("/") |> List.last())
    File.mkdir_p!(work_dir)
    {_, 0} = System.cmd("git", ["init", "-q"], cd: work_dir)
    ops_root
  end
end
