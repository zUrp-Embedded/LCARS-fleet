defmodule Fleet.Workflow.GateDecisionTest do
  @moduledoc """
  Compares GateDecision vocabulary with priv/workflow/schema/gate-decision.json and validates
  parsed template examples. GateBrief and Pilot.StepRunConsumer share decisions/0.
  """
  use ExUnit.Case, async: true

  alias Fleet.Workflow.GateDecision

  test "decisions/0 = the 5 canon decisions" do
    assert GateDecision.decisions() ==
             ~w(continue abandon redirect escalate_user halt_wait_input)
  end

  test "the module is the EXACT mirror of the `decision` enum in the gate-decision.json wire schema" do
    schema =
      :lcars_fleet
      |> Application.app_dir("priv/workflow/schema/gate-decision.json")
      |> File.read!()
      |> Jason.decode!()

    schema_enum = get_in(schema, ["properties", "decision", "enum"])

    # SET equality (the JSON's order is not contractual, its content is).
    assert MapSet.new(schema_enum) == MapSet.new(GateDecision.decisions())
  end

  # Regression: an unspecified chain item shape led to object items rejected at #/chain/0.
  # The examples a judge is shown are the runtime's own (ContractFloor): they must pass the wire.
  test "the envelope example every judge is shown validates against gate-decision.json" do
    example = Jason.decode!(Fleet.Workflow.ContractFloor.envelope_example())

    assert :ok == ExJsonSchema.Validator.validate(schema("gate-decision.json"), example)
    assert Map.keys(example) |> Enum.sort() == ~w(chain decision details reason)
  end

  test "the findings example a juror is shown validates against findings.json" do
    example = Jason.decode!(Fleet.Workflow.ContractFloor.findings_example())

    assert :ok == ExJsonSchema.Validator.validate(schema("findings.json"), example)
  end

  defp schema(file) do
    :lcars_fleet
    |> Application.app_dir("priv/workflow/schema/" <> file)
    |> File.read!()
    |> Jason.decode!()
    |> ExJsonSchema.Schema.resolve()
  end
end
