defmodule Fleet.MCP.PodTools.CiTrialBridgeTest do
  @moduledoc """
  The pod's MCP bridge gives up reading an answer after `LCARS_MCP_READ_TIMEOUT`. A tool that waits
  longer for its run returns an error to the agent while the run goes on — and an agent that calls
  `ci_trial` again starts a second run. The bridge's default must exceed every tool's wait.
  """
  use ExUnit.Case, async: true

  @bridge "bin/fleet_mcp_stdio_bridge.py"

  defp bridge_read_timeout_ms do
    [_, seconds] =
      Regex.run(
        ~r/os\.environ\.get\("LCARS_MCP_READ_TIMEOUT",\s*"(\d+)"\)/,
        File.read!(Path.join(File.cwd!(), @bridge))
      )

    String.to_integer(seconds) * 1000
  end

  test "the bridge waits longer than the longest tool waits for its run" do
    longest =
      Enum.max([
        Fleet.MCP.PodTools.CiTrial.default_max_wait_ms(),
        Fleet.MCP.PodTools.Probe.default_max_wait_ms()
      ])

    assert bridge_read_timeout_ms() > longest,
           "the bridge reads for #{bridge_read_timeout_ms()} ms, a tool waits #{longest} ms"
  end
end
