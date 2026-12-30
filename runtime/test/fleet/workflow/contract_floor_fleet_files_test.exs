defmodule Fleet.Workflow.ContractFloorFleetFilesTest do
  @moduledoc """
  The list of project files the fleet reads is rendered by the runtime from `Fleet.Layout` and given
  to the scoper in its order. The architect's prompt carries a copy in its `role/architect` block
  (a static block, not a runtime rendering), read here in the composed draft: the copy must be the
  rendering, and the rendering must name what the readers read.
  """
  use ExUnit.Case, async: true

  alias Fleet.Workflow.ContractFloor

  @heading "### Les fichiers du projet que la fleet lit"
  @architect "priv/catalogue-system/sp_builder/sp_drafts/agent-architect-base.md"

  # The table that follows the heading: its consecutive `|` lines.
  defp architect_table do
    [_, after_heading] =
      Application.app_dir(:lcars_fleet, @architect)
      |> File.read!()
      |> String.split(@heading, parts: 2)

    after_heading
    |> String.split("\n")
    |> Enum.drop_while(&(not String.starts_with?(&1, "|")))
    |> Enum.take_while(&String.starts_with?(&1, "|"))
    |> Enum.join("\n")
  end

  test "the architect's copy is the runtime's rendering" do
    assert architect_table() == String.trim_trailing(ContractFloor.fleet_files())
  end

  test "the brief judge is given the list; the other judges are not" do
    assert ContractFloor.judge(:brief_judge) =~ ContractFloor.fleet_files()
    refute ContractFloor.judge(:juror) =~ @heading
  end

  test "the rendering names what the readers actually read" do
    list = ContractFloor.fleet_files()

    read =
      Enum.map(Fleet.SPBuilder.RepoSections.section_names(), &"`## #{&1}`") ++
        Enum.map(Fleet.MCP.PodTools.Probe.declared_sections(), &"`## #{&1}`") ++
        Enum.map(Fleet.MCP.PodTools.Probe.workflow_files(), &"`.gitea/workflows/#{&1}`") ++
        ["`.gitea/workflows/#{Fleet.MCP.PodTools.CiTrial.workflow()}`"] ++
        ["`#{Fleet.Layout.project_declaration_file()}`"] ++
        Enum.map(Fleet.Project.Onboard.Faces.main_status_check_contexts(), &"`#{&1}`") ++
        Enum.map(Fleet.Workflow.DeliverableGate.harness_files(), &"`#{&1}`")

    for literal <- read, do: assert(list =~ literal, "the list does not name #{literal}")
  end
end
