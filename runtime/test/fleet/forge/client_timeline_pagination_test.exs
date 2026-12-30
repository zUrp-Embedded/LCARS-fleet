defmodule Fleet.Forge.ClientTimelinePaginationTest do
  @moduledoc """
  The timeline of an issue, read past its first page. Gitea 1.26.1 serves it by pages of 50 with
  an `X-Total-Count` equal to the size of the page served — not the timeline's length (measured
  on the local forge: 50 on page 1 and on page 2 of a 1 500-event timeline, 25 on a 25-event
  one). Trusting that header ended every read after page 1; the forge below reproduces it.
  """
  use ExUnit.Case, async: true

  alias Fleet.Forge.Client, as: ForgeClient
  alias Fleet.Forge.Client.Transport
  alias Fleet.Project.RouteGuard

  @bot "lcars-bot"
  @repo "fleet/proj"
  @n 223

  @card %{
    "steps" => %{
      "brief-review" => %{"role" => "engineer", "needs" => []},
      "build" => %{"role" => "engineer", "needs" => ["brief-review"]}
    },
    "max_rework_rounds" => 2,
    "jury" => ["qualifier"],
    "ci" => "ignore"
  }

  defmodule GiteaTimeline do
    @moduledoc false
    @behaviour Plug

    # `page`/`limit` honoured (limit capped at 50), X-Total-Count = the size of the page served.
    # `ignore_page: true` serves page 1 whatever the page asked.
    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, %{agent: agent, events: events} = opts) do
      Agent.update(agent, &(&1 + 1))
      conn = Plug.Conn.fetch_query_params(conn)
      page = String.to_integer(conn.query_params["page"] || "1")
      limit = min(String.to_integer(conn.query_params["limit"] || "50"), 50)
      page = if Map.get(opts, :ignore_page, false), do: 1, else: page
      served = events |> Enum.drop((page - 1) * limit) |> Enum.take(limit)

      conn
      |> Plug.Conn.put_resp_header("x-total-count", Integer.to_string(length(served)))
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.send_resp(200, JSON.encode!(served))
    end
  end

  defp forge(events, extra \\ %{}) do
    {:ok, agent} = Agent.start_link(fn -> 0 end)
    plug = {GiteaTimeline, Map.merge(%{agent: agent, events: events}, extra)}

    opts = [
      base_url: "http://fake.test",
      token: "t",
      forge_bot_login: @bot,
      req_options: [plug: plug]
    ]

    {opts, fn -> Agent.get(agent, & &1) end}
  end

  defp config(opts) do
    {:ok, config} = Transport.resolve_config(opts)
    config
  end

  defp label(id, name, body, who),
    do: %{
      "id" => id,
      "type" => "label",
      "body" => body,
      "user" => %{"login" => who},
      "label" => %{"name" => name}
    }

  defp comment(id),
    do: %{"id" => id, "type" => "comment", "body" => "c#{id}", "user" => %{"login" => @bot}}

  defp event(id, type, who), do: %{"id" => id, "type" => type, "user" => %{"login" => who}}

  # The system's own `wait/` label swings: label events, none of them a route.
  defp swing(id), do: label(id, "wait/capacity", if(rem(id, 2) == 0, do: "1", else: ""), @bot)

  defp ids(events), do: Enum.map(events, & &1["id"])

  describe "the timeline read (criterion 1)" do
    test "120 events by pages of 50 with the page's size as total: all 120, in id order" do
      {opts, requests} = forge(Enum.map(1..120, &comment/1))

      assert {:ok, got} = Transport.paginate_timeline(config(opts), @repo, @n)
      assert ids(got) == Enum.to_list(1..120)
      # 50, 50, then a short page of 20 ends it.
      assert requests.() == 3
    end

    test "exactly 100 events: two full pages, then an empty one ends it" do
      {opts, requests} = forge(Enum.map(1..100, &comment/1))

      assert {:ok, got} = Transport.paginate_timeline(config(opts), @repo, @n)
      assert ids(got) == Enum.to_list(1..100)
      assert requests.() == 3
    end

    test "a short timeline stays one request" do
      {opts, requests} = forge(Enum.map(1..25, &comment/1))

      assert {:ok, got} = Transport.paginate_timeline(config(opts), @repo, @n)
      assert ids(got) == Enum.to_list(1..25)
      assert requests.() == 1
    end

    test "50 events behind an endpoint that ignores page: the repeat ends it, nothing twice" do
      # Indistinguishable from page 1 of a longer timeline until page 2 is read.
      {opts, requests} = forge(Enum.map(1..50, &comment/1), %{ignore_page: true})

      assert {:ok, got} = Transport.paginate_timeline(config(opts), @repo, @n)
      assert ids(got) == Enum.to_list(1..50)
      assert requests.() == 2
    end

    test "the page budget still bounds a forge that never ends" do
      {:ok, agent} = Agent.start_link(fn -> 0 end)

      endless = fn conn ->
        n = Agent.get_and_update(agent, &{&1, &1 + 1})
        page = Enum.map((n * 50 + 1)..(n * 50 + 50), &comment/1)

        conn
        |> Plug.Conn.put_resp_header("x-total-count", "50")
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(page))
      end

      opts = [base_url: "http://fake.test", token: "t", req_options: [plug: endless]]

      assert {:error, {:pagination_budget_exceeded, _path, 200}} =
               Transport.paginate_timeline(config(opts), @repo, @n)

      assert Agent.get(agent, & &1) == 200
    end
  end

  describe "the readers of the timeline (criteria 2, 3)" do
    # #223's shape: routed at onboarding, `wait/` swings by the system, then the system moves the
    # ticket to `build` at event 61.
    defp late_stage_timeline do
      Enum.map(1..70, fn
        1 -> label(1, "wfmap/standard", "1", @bot)
        2 -> label(2, "stage/brief-review", "1", @bot)
        60 -> label(60, "stage/brief-review", "", @bot)
        61 -> label(61, "stage/build", "1", @bot)
        id when id < 60 -> swing(id)
        id -> comment(id)
      end)
    end

    test "system_route/3 sees the stage the system added past event 50" do
      {opts, _requests} = forge(late_stage_timeline())
      assert {:ok, {"standard", "build"}} = ForgeClient.system_route(@repo, @n, opts)
    end

    test "criterion 2 — RouteGuard.check/5 follows a stage the system posted past event 50" do
      {opts, _requests} = forge(late_stage_timeline())
      guard_opts = [forge_opts: opts, workflow_map: @card]

      # Read up to event 50 only, the guard restored `brief-review`: {:stage_by_hand, "build"}.
      assert {:ok, {"standard", "build"}} =
               RouteGuard.check(ForgeClient, @repo, @n, {"standard", "build"}, guard_opts)
    end

    test "criterion 3 — closed_by/3 names the author of the last close of a 120-event timeline" do
      events =
        Enum.map(1..120, fn
          10 -> event(10, "close", "alice")
          11 -> event(11, "reopen", "alice")
          100 -> event(100, "close", "bob")
          id -> comment(id)
        end)

      {opts, _requests} = forge(events)
      assert {:ok, "bob"} = ForgeClient.closed_by(@repo, @n, opts)
    end

    test "pr_rerequested_reviewers/3 counts a re-request past event 50" do
      request = fn id ->
        %{
          "id" => id,
          "type" => "review_request",
          "user" => %{"login" => "admin"},
          "assignee" => %{"login" => "qualifier"},
          "removed_assignee" => false
        }
      end

      events =
        Enum.map(1..90, fn
          1 -> request.(1)
          2 -> event(2, "review", "qualifier")
          90 -> request.(90)
          id -> comment(id)
        end)

      {opts, _requests} = forge(events)
      assert {:ok, ["qualifier"]} = ForgeClient.pr_rerequested_reviewers(@repo, @n, opts)
    end
  end
end
