defmodule Fleet.Forge.ClientSystemRouteTest do
  @moduledoc """
  `system_route_from_timeline/2`: the route the fleet's account last ADDED, read from Gitea's
  label events (`type: "label"`, `body: "1"` for an addition, `""` for a removal).
  """
  use ExUnit.Case, async: true

  alias Fleet.Forge.Client

  @bot "lcars-bot"

  defp added(id, label, who), do: event(id, label, "1", who)
  defp removed(id, label, who), do: event(id, label, "", who)

  defp event(id, label, body, who),
    do: %{
      "id" => id,
      "type" => "label",
      "body" => body,
      "user" => %{"login" => who},
      "label" => %{"name" => label}
    }

  test "the last wfmap/ and stage/ the system added; a human's additions do not count" do
    events = [
      added(1, "wfmap/standard-qa", @bot),
      added(2, "stage/brief-review", @bot),
      removed(3, "stage/brief-review", @bot),
      added(4, "stage/build", @bot),
      removed(5, "wfmap/standard-qa", "a-human"),
      added(6, "wfmap/workshop-direct", "a-human"),
      added(7, "stage/review", "a-human"),
      %{"id" => 8, "type" => "comment", "body" => "1", "user" => %{"login" => @bot}}
    ]

    assert Client.system_route_from_timeline(events, @bot) == {"standard-qa", "build"}
  end

  test "a removal is not an addition, and an issue the system never routed has no route" do
    assert Client.system_route_from_timeline([removed(1, "wfmap/x", @bot)], @bot) == {nil, nil}

    assert Client.system_route_from_timeline([added(1, "wfmap/x", "a-human")], @bot) ==
             {nil, nil}
  end

  test "events are taken in id order: a repeated page cannot bring an older addition last" do
    events = [
      added(1, "stage/brief-review", @bot),
      added(2, "stage/build", @bot),
      added(1, "stage/brief-review", @bot)
    ]

    assert {nil, "build"} = Client.system_route_from_timeline(events, @bot)
  end

  test "a deleted label (no name) is skipped" do
    events = [added(1, "stage/build", @bot), %{added(2, "x", @bot) | "label" => nil}]
    assert {nil, "build"} = Client.system_route_from_timeline(events, @bot)
  end
end
