defmodule Fleet.Test.SasScene do
  @moduledoc """
  The scene of a contribution's sas, shared by the sas's tests: a forge that answers as Gitea
  1.26.1 does for the calls `ProjectContribute.Sas` makes (`Gitea`, a Plug over bare repositories
  on disk that the REAL git pushes to and fetches from), the upstream work tree holding U and J,
  the parameters of time 1, and a double of the human's CLI that records what it is handed and
  reads the head of the depot it is given.

  Every call on the forge is logged in the agent's `:calls` as `{method, path, authorization}`:
  the token a call carries is what the tests read to know whose account made it.
  """

  # Its own boundary: the fake forge is a Plug, a dependency no domain boundary carries for tests.
  # Boundary checks the plug app module by module (`boundary` in mix.exs): `Plug.Conn` is its own.
  use Boundary, deps: [Plug, Plug.Conn], exports: []

  @org "lcars-sas"
  @captain "lordzurp"
  @external "https://github.com/tiers/widget/pull/9"

  # The project's correspondent `tiers`, as `lcars contribute link` writes it, under its name: the
  # destination a sas freezes.
  @destination %{
    "correspondent" => "tiers",
    "host" => "github",
    "dest_host" => "github.com",
    "upstream_repo" => "tiers/widget",
    "push_repo" => "tiers/widget",
    "base" => "main",
    "public_name" => "Ti nicO",
    "public_email" => "nico@example.org"
  }

  def org, do: @org
  def captain, do: @captain
  def external, do: @external
  def destination, do: @destination

  @doc """
  Writes the project's correspondent `tiers` in the contribute directory `dir`, as `lcars
  contribute link` does (`<owner__name>/tiers.json`, its name under `"name"`), `changes` over the
  scene's — a `"correspondent"` among them is the name the file carries.
  """
  def bind!(dir, repo \\ "fleet/demo", changes \\ %{}) do
    project = Path.join(dir, String.replace(repo, "/", "__"))
    File.mkdir_p!(project)
    path = Path.join(project, @destination["correspondent"] <> ".json")
    {name, fields} = Map.pop(Map.merge(@destination, changes), "correspondent")
    File.write!(path, JSON.encode!(Map.put(fields, "name", name)))
    path
  end

  @doc "The forge's state at start: no repository, no call."
  def forge_state(root) do
    %{
      root: root,
      repos: %{},
      pulls: %{},
      reviews: %{},
      comments: %{},
      timeline: %{},
      deleted: [],
      calls: [],
      log: [],
      fail: %{}
    }
  end

  @doc """
  The upstream work tree, its two commits (U then J), the description file, time 1's params and
  the project's binding (the destination the params freeze). Returns `%{root: forge_root, u: u,
  j: j, params: params, base_opts: opts}`; `base_opts` carries every seam but `:forge`, which each
  test sets (injected, or resolved by the architect's role).
  """
  def scene!(tmp, test_pid) do
    root = Path.join(tmp, "forge")
    File.mkdir_p!(root)

    work = Path.join(tmp, "work")
    _ = git!(["init", "-q", work])
    _ = commit!(work, "lib.txt", "ligne\n", "init de l'amont")
    u = git!(["-C", work, "rev-parse", "HEAD"])
    _ = commit!(work, "lib.txt", "corrige\n", "Corrige le lib")
    j = git!(["-C", work, "rev-parse", "HEAD"])

    description = Path.join(tmp, "description.md")
    File.write!(description, "## Pourquoi\n\nLe *lib* etait faux.\n")

    contribute_dir = Path.join(tmp, "contribute")
    _ = bind!(contribute_dir)

    base_opts = [
      git_base: "file://" <> root,
      org: @org,
      captain: @captain,
      dir: contribute_dir,
      cli: cli_double(test_pid, &sent/1),
      emit: fn _src, type, [payload: p], _ctx -> send(test_pid, {:emitted, type, p}) end,
      now: ~U[2026-11-15 12:00:00Z]
    ]

    params = %{
      repo: "fleet/demo",
      branch: "contrib/x",
      commit: j,
      source: String.duplicate("5", 40),
      base: u,
      title: "Corrige le lib",
      description_file: description,
      git_dir: Path.join(work, ".git"),
      requester: "fleet-demo-architect",
      dest: "github.com/tiers/widget",
      destination: @destination
    }

    %{root: root, u: u, j: j, params: params, base_opts: base_opts}
  end

  @doc "A review of `login` on the sas `full`, appended after the ones it already has."
  def review(agent, full, login, state, sha, body \\ "") do
    r = %{
      "user" => %{"login" => login},
      "state" => state,
      "commit_id" => sha,
      "body" => body,
      "dismissed" => false,
      "submitted_at" => "2026-11-15T11:00:00Z"
    }

    add = fn reviews -> Map.update(reviews, full, [r], &(&1 ++ [r])) end
    Agent.update(agent, fn s -> %{s | reviews: add.(s.reviews)} end)
  end

  def git!(args) do
    identity = ["-c", "user.name=t", "-c", "user.email=t@t.test", "-c", "commit.gpgsign=false"]
    {out, 0} = System.cmd("git", identity ++ args, stderr_to_stdout: true)

    String.trim(out)
  end

  def commit!(work, file, content, msg) do
    File.write!(Path.join(work, file), content)
    _ = git!(["-C", work, "add", file])
    git!(["-C", work, "commit", "-q", "-m", msg])
  end

  # The human's CLI: records its argv, the head of the depot it is handed and the text it reads.
  def cli_double(test_pid, answer) do
    fn argv, _opts ->
      depot = after_flag(argv, "--depot")
      {head, 0} = System.cmd("git", ["-C", depot, "rev-parse", "refs/heads/contribution"])
      text = File.read!(after_flag(argv, "--description-fichier"))
      send(test_pid, {:cli, argv, String.trim(head), text})
      answer.(argv)
    end
  end

  def after_flag(argv, flag) do
    case Enum.find_index(argv, &(&1 == flag)) do
      nil -> nil
      i -> Enum.at(argv, i + 1)
    end
  end

  # The CLI's last line: J on the branch for the push step, the external URL otherwise.
  def sent(argv) do
    branch = after_flag(argv, "--branche")

    case after_flag(argv, "--etape") do
      "poussee" ->
        j = after_flag(argv, "--commit")
        {:ok, {"contribute envoyer: github.com/tiers/widget #{branch} = #{j}\n", 0}}

      _ ->
        {:ok, {"contribute envoyer: github.com/tiers/widget #{branch} -> #{@external}\n", 0}}
    end
  end

  defmodule Gitea do
    @moduledoc false
    @behaviour Plug

    import Plug.Conn

    @impl Plug
    def init(agent), do: agent

    @impl Plug
    def call(conn, agent) do
      {:ok, raw, conn} = read_body(conn)
      body = if raw == "", do: %{}, else: JSON.decode!(raw)
      auth = conn |> get_req_header("authorization") |> List.first()
      call = {conn.method, conn.request_path, auth}
      Agent.update(agent, &Map.update!(&1, :calls, fn calls -> calls ++ [call] end))

      ["api", "v1" | path] = conn.path_info

      {status, resp} =
        case failure(agent, conn.method, path) do
          nil -> route(conn.method, path, body, agent)
          status -> {status, %{"message" => "injected"}}
        end

      conn
      |> put_resp_header("content-type", "application/json")
      |> send_resp(status, if(status == 204, do: "", else: JSON.encode!(resp)))
    end

    defp failure(agent, method, path) do
      Agent.get(agent, fn s -> Map.get(s.fail, {method, Enum.join(path, "/")}) end)
    end

    defp state(agent), do: Agent.get(agent, & &1)
    defp bare(agent, full), do: Path.join(state(agent).root, full <> ".git")

    defp route("POST", ["orgs", org, "repos"], body, agent) do
      full = "#{org}/#{body["name"]}"

      if File.exists?(bare(agent, full)) do
        {409, %{"message" => "repository already exists"}}
      else
        {_, 0} = System.cmd("git", ["init", "-q", "--bare", bare(agent, full)])
        repo = Map.take(body, ["private", "auto_init", "default_branch"])
        Agent.update(agent, &put_in(&1, [:repos, full], Map.put(repo, "has_actions", true)))
        {201, %{"full_name" => full}}
      end
    end

    defp route("PATCH", ["repos", o, r], body, agent) do
      full = "#{o}/#{r}"
      empty? = refs(agent, full) == []

      Agent.update(agent, fn s ->
        s
        |> update_in([:repos, full], &Map.merge(&1, body))
        |> Map.update!(:log, &(&1 ++ [{:patch, full, body, empty?}]))
      end)

      repo = get_in(state(agent), [:repos, full])

      {200,
       Map.merge(repo, %{"full_name" => full, "empty" => empty?, "owner" => %{"login" => o}})}
    end

    defp route("DELETE", ["repos", o, r], _body, agent) do
      full = "#{o}/#{r}"
      _ = File.rm_rf!(bare(agent, full))

      Agent.update(agent, fn s ->
        %{s | repos: Map.delete(s.repos, full), deleted: s.deleted ++ [full]}
      end)

      {204, nil}
    end

    defp route("GET", ["repos", o, r, "branches", b], _body, agent) do
      case head(agent, "#{o}/#{r}", b) do
        nil -> {404, %{"message" => "branch not found"}}
        sha -> {200, %{"name" => b, "commit" => %{"id" => sha}}}
      end
    end

    defp route("POST", ["repos", o, r, "pulls"], body, agent) do
      full = "#{o}/#{r}"

      pull = %{
        "number" => 1,
        "title" => body["title"],
        "body" => body["body"],
        "state" => "open",
        "merged" => false,
        "merged_by" => nil,
        "html_url" => "http://fake.test/#{full}/pulls/1",
        "head" => %{"ref" => body["head"]},
        "base" => %{"ref" => body["base"]}
      }

      Agent.update(agent, &put_in(&1, [:pulls, full], pull))
      {201, pull}
    end

    defp route("GET", ["repos", o, r, "pulls", "1"], _body, agent) do
      full = "#{o}/#{r}"

      case get_in(state(agent), [:pulls, full]) do
        nil ->
          {404, %{"message" => "not found"}}

        pull ->
          sha = pull["head_sha"] || head(agent, full, "contribution")
          {200, put_in(pull, ["head", "sha"], sha)}
      end
    end

    defp route("GET", ["repos", o, r, "pulls", "1", "reviews"], _b, agent),
      do: {200, Map.get(state(agent).reviews, "#{o}/#{r}", [])}

    defp route("GET", ["repos", o, r, "issues", "1", "comments"], _b, agent),
      do: {200, Map.get(state(agent).comments, "#{o}/#{r}", [])}

    # Its author is the account the call is made with: the fake forge knows no login, it says so.
    defp route("POST", ["repos", o, r, "issues", "1", "comments"], body, agent) do
      c = %{"user" => %{"login" => "architecte"}, "body" => body["body"], "created_at" => "t0"}
      add = fn comments -> Map.update(comments, "#{o}/#{r}", [c], &(&1 ++ [c])) end
      Agent.update(agent, fn s -> %{s | comments: add.(s.comments)} end)
      {201, Map.put(c, "id", 1)}
    end

    defp route("GET", ["repos", o, r, "issues", "1", "timeline"], _b, agent),
      do: {200, Map.get(state(agent).timeline, "#{o}/#{r}", [])}

    defp route(method, path, _body, _agent),
      do: {500, %{"message" => "fake forge: no route #{method} #{Enum.join(path, "/")}"}}

    defp refs(agent, full) do
      args = ["-C", bare(agent, full), "for-each-ref", "--format=%(refname)"]
      {out, 0} = System.cmd("git", args)
      String.split(out, "\n", trim: true)
    end

    defp head(agent, full, branch) do
      args = ["-C", bare(agent, full), "rev-parse", "--verify", "-q", "refs/heads/#{branch}"]

      case System.cmd("git", args) do
        {sha, 0} -> String.trim(sha)
        _ -> nil
      end
    end
  end

  defmodule ActionsStayOn do
    @moduledoc false
    @behaviour Plug

    @impl Plug
    def init(agent), do: agent

    # Gitea as it would answer a PATCH it did not apply; every other call as the fake forge does.
    @impl Plug
    def call(%Plug.Conn{method: "PATCH"} = conn, _agent) do
      conn
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.send_resp(200, JSON.encode!(%{"has_actions" => true, "empty" => true}))
    end

    def call(conn, agent), do: Fleet.Test.SasScene.Gitea.call(conn, agent)
  end
end
