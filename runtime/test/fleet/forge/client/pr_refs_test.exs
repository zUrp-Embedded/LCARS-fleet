defmodule Fleet.Forge.Client.PrRefsTest do
  @moduledoc """
  `pr_refs/3` carries the PR's divergence point (`merge_base`) beside the tip of its base branch
  (`base.sha`): the probe measures against the first, never the second (#50). Replayed on the real
  Gitea 1.26.1 pull response (test/fixtures/forge/pr.json), a field overridden only where a case is
  about it.
  """
  use ExUnit.Case, async: true

  alias Fleet.Forge.Client, as: ForgeClient
  alias Fleet.Forge.PayloadFixture

  defmodule Forge do
    @moduledoc false
    @behaviour Plug

    @impl Plug
    def init(body), do: body

    @impl Plug
    def call(conn, body) do
      conn
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.send_resp(200, JSON.encode!(body))
    end
  end

  defp refs(body) do
    ForgeClient.pr_refs("fleet/p", 48,
      base_url: "http://fake.test",
      token: "t",
      req_options: [plug: {Forge, body}]
    )
  end

  test "la capture réelle porte `merge_base`, et pr_refs le rend" do
    pr = PayloadFixture.raw(:pull)
    assert is_binary(pr["merge_base"]) and pr["merge_base"] != ""

    assert {:ok, %{merge_base: mb, base_sha: tip}} = refs(pr)
    assert mb == pr["merge_base"]
    assert tip == pr["base"]["sha"]
  end

  test "main a avancé : merge-base et pointe de la base sont rendues telles quelles" do
    pr = Map.put(PayloadFixture.raw(:pull), "merge_base", "fourche")
    assert {:ok, %{merge_base: "fourche", base_sha: tip}} = refs(pr)
    refute tip == "fourche"
  end

  test "sans `merge_base`, pr_refs ne l'invente pas : nil, jamais la pointe" do
    pr = Map.delete(PayloadFixture.raw(:pull), "merge_base")
    assert {:ok, %{merge_base: nil, head_sha: _, base_sha: _}} = refs(pr)
  end
end
