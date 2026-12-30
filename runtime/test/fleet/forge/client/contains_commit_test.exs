defmodule Fleet.Forge.Client.ContainsCommitTest do
  @moduledoc """
  `contains_commit/4` reads Gitea's three-dot compare `<ref>...<sha>`: no commit listed means
  `sha` is in `ref`'s history. Read on beta, gitea 1.26.1, 2026-10-23 (cyclops PR #317):
  `4cbd7f16...fb65efd5` lists 0 commits (the chief's base, merged into the head), and
  `4cbd7f16...f08cabbd` lists 17 (main after it). These doubles replay that shape only.
  """
  use ExUnit.Case, async: true

  alias Fleet.Forge.Client, as: ForgeClient

  defmodule Forge do
    @moduledoc false
    @behaviour Plug

    @impl Plug
    def init(answer), do: answer

    @impl Plug
    def call(conn, {status, body}) do
      send(self(), {:hit, conn.method, conn.request_path})

      conn
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.send_resp(status, JSON.encode!(body))
    end
  end

  defp contains(answer) do
    ForgeClient.contains_commit("fleet/p", "head1", "base1",
      base_url: "http://fake.test",
      token: "t",
      req_options: [plug: {Forge, answer}]
    )
  end

  test "no commit beyond the merge base → the base is held" do
    assert {:ok, true} = contains({200, %{"total_commits" => 0, "commits" => []}})
    assert_received {:hit, "GET", "/api/v1/repos/fleet/p/compare/head1...base1"}
  end

  test "commits beyond the merge base → the base is not held" do
    assert {:ok, false} = contains({200, %{"total_commits" => 17, "commits" => []}})
  end

  test "an unknown SHA is the forge's error, never an answer" do
    assert {:error, _} = contains({404, %{"message" => "not found"}})
  end

  test "a payload without total_commits is not read as zero" do
    assert {:error, {:compare_unexpected, _}} = contains({200, %{"commits" => []}})
  end
end
