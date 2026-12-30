defmodule Fleet.Forge.Client.PublishFailuresTest do
  @moduledoc """
  `count_publish_failures/3`, the publish brake's reader: the largest same-base group of
  publish-fail markers of the issue, counted after the last publication that succeeded (its
  publish-ok marker, posted by the system account). Over HTTP, on the thread as the forge lists it.
  """
  use ExUnit.Case, async: true

  alias Fleet.Forge.Client, as: ForgeClient
  alias Fleet.Forge.Protocol

  defmodule Thread do
    @moduledoc false
    @behaviour Plug

    @impl Plug
    def init(thread), do: thread

    @impl Plug
    def call(conn, thread) do
      conn
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.send_resp(200, JSON.encode!(thread))
    end
  end

  @base "daac6f93932a0000000000000000000000000000"
  @head "c7a13694f0000000000000000000000000000000"

  defp count(thread, bot \\ "lcars-bot") do
    ForgeClient.count_publish_failures("fleet/p", 42,
      base_url: "http://fake.test",
      token: "t",
      forge_bot_login: bot,
      req_options: [plug: {Thread, thread}]
    )
  end

  defp refused(base, n \\ 42),
    do: %{
      "user" => %{"login" => "lcars-bot"},
      "body" => "⚠ Publication du livrable REFUSÉE.\n\n" <> Protocol.publish_fail_marker(n, base)
    }

  defp published(sha, author \\ "lcars-bot", n \\ 42),
    do: %{
      "user" => %{"login" => author},
      "body" => "✓ Livrable publié.\n\n" <> Protocol.publish_ok_marker(n, sha)
    }

  defp refusals(k, base \\ @base), do: List.duplicate(refused(base), k)

  test "#514: six refusals, then a publication — the series is closed, nothing counts" do
    assert {:ok, 0} = count(refusals(6) ++ [published(@head)])
  end

  test "no publication after the refusals: the largest same-base group counts, as before" do
    assert {:ok, 6} = count(refusals(6))
    assert {:ok, 4} = count(refusals(2, @head) ++ refusals(4))
  end

  test "refusals after the last publication count, whatever came before it" do
    assert {:ok, 3} = count(refusals(6) ++ [published(@head)] ++ refusals(3, @head))

    twice = refusals(6) ++ [published(@head)] ++ refusals(2) ++ [published(@head), refused(@base)]
    assert {:ok, 1} = count(twice)
  end

  test "a publish-ok another account posted does not close the series" do
    assert {:ok, 6} = count(refusals(6) ++ [published(@head, "someone")])
  end

  test "another issue's publish-ok and refusals are not this issue's" do
    assert {:ok, 6} = count(refusals(6) ++ [published(@head, "lcars-bot", 7)])
    assert {:ok, 0} = count([refused(@base, 7), refused(@base, 7), refused(@base, 7)])
  end

  test "the bot login is read only when the thread carries a publish-ok marker" do
    # Without one, an identity that does not resolve changes nothing: the count is the old one.
    assert {:ok, 6} = count(refusals(6), {:error, :bot_login_unresolved})

    # With one, it must resolve: an unread author is an unread count, never a closed series.
    assert {:error, :bot_login_unresolved} =
             count(refusals(6) ++ [published(@head)], {:error, :bot_login_unresolved})
  end
end
