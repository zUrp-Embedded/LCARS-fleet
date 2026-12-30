defmodule Fleet.Observation.CostsForge do
  @moduledoc """
  A fake Gitea for `Fleet.Observation.Costs`, behind the real `Fleet.Forge.Client` (Req's `plug`
  option): the org repo listing, the contents API on `metrics` at a ref, the trees API on the
  `sessions` tree — paged as Gitea 1.26 pages it, `truncated` on EVERY page of a tree longer than
  one page, `per_page` capped by `:page_cap` — and the blobs API. Each request is recorded,
  `{method, path}`, in the order served; anything else answers 404.

  State, in an Agent: `orgs` (`%{org => [repo]}`), `files` (`%{repo => %{path in ops => bytes}}`),
  `fail` (`%{repo => status}`: the tree read of that repo answers it), `page_cap`, and `hold`
  (a pid: each blob read first sends it `{:holding, self()}` and waits for `:release`).
  """

  @behaviour Plug

  @doc "Starts the fake's state: `orgs`, `files` and the options above."
  @spec start(map()) :: pid()
  def start(state) do
    {:ok, agent} =
      Agent.start_link(fn ->
        Map.merge(
          %{orgs: %{}, files: %{}, fail: %{}, page_cap: 1_000, hold: nil, calls: []},
          state
        )
      end)

    agent
  end

  @doc "The forge options that route `Fleet.Forge.Client` to this fake."
  @spec forge_opts(pid()) :: keyword()
  def forge_opts(agent),
    do: [base_url: "http://fake.test", token: "t", req_options: [plug: {__MODULE__, agent}]]

  @doc "Changes the fake's state."
  @spec update(pid(), (map() -> map())) :: :ok
  def update(agent, fun), do: Agent.update(agent, fun)

  @doc "The requests served so far, in order, and forgets them."
  @spec take_calls(pid()) :: [{String.t(), String.t()}]
  def take_calls(agent),
    do: Agent.get_and_update(agent, fn s -> {Enum.reverse(s.calls), %{s | calls: []}} end)

  @doc "The git blob sha of `bytes`, as git names it."
  @spec blob_sha(binary()) :: String.t()
  def blob_sha(bytes),
    do: :crypto.hash(:sha, "blob #{byte_size(bytes)}\0" <> bytes) |> Base.encode16(case: :lower)

  @doc """
  A schema-1 record as `Fleet.Spawner.CostLedger` composes it (its 19 keys), `overrides` merged
  over it, as the JSON bytes the `ops` branch holds.
  """
  @spec record(map()) :: binary()
  def record(overrides \\ %{}) do
    %{
      "schema" => 1,
      "project" => "acme/a",
      "human" => "alice",
      "host" => "m1",
      "pod_id" => "acme-a-issue-1-engineer",
      "role" => "engineer",
      "issue" => 1,
      "session_id" => "4f9c1d2e-0000-4000-8000-000000000001",
      "segment" => 1,
      "first_seen" => "2026-11-28T09:00:00Z",
      "updated_at" => "2026-11-29T09:00:00Z",
      "closed" => true,
      "cost_usd" => 1.0,
      "cost_source" => "cli",
      "cost_by_day" => %{"2026-11-29" => 1.0},
      "duration_ms" => %{"total" => 1_000, "api" => 500},
      "lines" => %{"added" => 1, "removed" => 0},
      "models" => %{},
      "models_complete" => true
    }
    |> Map.merge(overrides)
    |> Jason.encode!()
  end

  @impl Plug
  def init(agent), do: agent

  @impl Plug
  def call(conn, agent) do
    conn = Plug.Conn.fetch_query_params(conn)
    Agent.update(agent, fn s -> %{s | calls: [{conn.method, conn.request_path} | s.calls]} end)
    state = Agent.get(agent, & &1)

    if conn.method == "GET" do
      route(conn, String.split(conn.request_path, "/", trim: true), state)
    else
      answer(conn, 405, %{"message" => "read-only fake"})
    end
  end

  defp route(conn, ["api", "v1", "orgs", org, "repos"], state) do
    repos = if conn.query_params["page"] in [nil, "1"], do: Map.get(state.orgs, org, []), else: []
    answer(conn, 200, Enum.map(repos, &%{"full_name" => &1}))
  end

  defp route(conn, ["api", "v1", "repos", owner, name, "contents", "metrics"], state) do
    repo = "#{owner}/#{name}"

    if conn.query_params["ref"] == "ops" and sessions(state, repo) != %{} do
      answer(conn, 200, [
        %{"name" => "sessions", "type" => "dir", "sha" => tree_sha(repo), "size" => 0}
      ])
    else
      answer(conn, 404, %{"message" => "not found"})
    end
  end

  defp route(conn, ["api", "v1", "repos", owner, name, "git", "trees", sha], state) do
    repo = "#{owner}/#{name}"

    cond do
      Map.has_key?(state.fail, repo) ->
        answer(conn, state.fail[repo], %{"message" => "boom"})

      sha != tree_sha(repo) ->
        answer(conn, 404, %{"message" => "not found"})

      true ->
        tree_page(conn, tree(sessions(state, repo)), state.page_cap)
    end
  end

  defp route(conn, ["api", "v1", "repos", _owner, _name, "git", "blobs", sha], state) do
    if state.hold do
      send(state.hold, {:holding, self()})

      receive do
        :release -> :ok
      after
        5_000 -> :ok
      end
    end

    blobs = Enum.flat_map(state.files, fn {_repo, files} -> Map.values(files) end)

    case Enum.find(blobs, &(blob_sha(&1) == sha)) do
      nil ->
        answer(conn, 404, %{"message" => "not found"})

      bytes ->
        answer(conn, 200, %{
          "sha" => sha,
          "size" => byte_size(bytes),
          "encoding" => "base64",
          "content" => Base.encode64(bytes)
        })
    end
  end

  defp route(conn, _path, _state), do: answer(conn, 404, %{"message" => "not found"})

  defp sessions(state, repo) do
    for {"metrics/sessions/" <> rel, bytes} <- Map.get(state.files, repo, %{}),
        into: %{},
        do: {rel, bytes}
  end

  defp tree_sha(repo), do: blob_sha("tree of " <> repo)

  # The blobs and the subtrees leading to them, as a recursive tree lists them.
  defp tree(files) do
    dirs =
      for rel <- Map.keys(files),
          parts <- [String.split(rel, "/")],
          n <- 1..(length(parts) - 1)//1,
          uniq: true,
          do: parts |> Enum.take(n) |> Enum.join("/")

    Enum.map(dirs, &%{"path" => &1, "type" => "tree", "sha" => blob_sha("dir " <> &1)}) ++
      Enum.map(files, fn {rel, bytes} ->
        %{"path" => rel, "type" => "blob", "sha" => blob_sha(bytes), "size" => byte_size(bytes)}
      end)
  end

  defp tree_page(conn, entries, cap) do
    page = String.to_integer(conn.query_params["page"] || "1")
    per = min(String.to_integer(conn.query_params["per_page"] || "1000"), cap)

    answer(conn, 200, %{
      "sha" => "t",
      "tree" => entries |> Enum.drop(per * (page - 1)) |> Enum.take(per),
      "truncated" => length(entries) > per,
      "page" => page,
      "total_count" => length(entries)
    })
  end

  defp answer(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_header("content-type", "application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end
end
