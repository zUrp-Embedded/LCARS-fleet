defmodule Fleet.Forge.Client.FilesTest do
  @moduledoc """
  `get_file/3` on the shapes the contents API answers for what is NOT a readable file: a directory
  (a list), a symlink or a submodule (`type` other than `file`), a file past the forge's inline
  bound (`content: null`). Each is a named error — a crash here reached the pod as `tool_crashed`.
  """
  use ExUnit.Case, async: true

  alias Fleet.Forge.Client.Files

  defmodule Answer do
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

  defp read(body),
    do:
      Files.get_file("fleet/demo", "plans/x.md",
        base_url: "http://fake.test",
        token: "t",
        ref: "workshop",
        req_options: [plug: {Answer, body}]
      )

  test "a file comes back decoded, with its blob sha" do
    assert {:ok, %{content: "bonjour\n", sha: "b1"}} =
             read(%{"type" => "file", "content" => Base.encode64("bonjour\n"), "sha" => "b1"})
  end

  test "a directory is not a file" do
    assert {:error, :not_a_file} = read([%{"name" => "a.md", "type" => "file"}])
  end

  test "a symlink or a submodule is not a file" do
    assert {:error, :not_a_file} = read(%{"type" => "symlink", "content" => nil, "sha" => "s"})
    assert {:error, :not_a_file} = read(%{"type" => "submodule", "content" => nil, "sha" => "s"})
  end

  test "a file the API does not inline says so, with its size" do
    assert {:error, {:not_inlined, 12_000_000}} =
             read(%{"type" => "file", "content" => nil, "size" => 12_000_000, "sha" => "b2"})
  end

  defp opts(body, extra \\ []),
    do: [base_url: "http://fake.test", token: "t", req_options: [plug: {Answer, body}]] ++ extra

  test "directory entries keep their sha; a file is not a directory" do
    body = [
      %{"name" => "sessions", "type" => "dir", "sha" => "t1", "size" => 0},
      %{"name" => nil, "type" => "file", "sha" => "x"},
      "junk"
    ]

    assert {:ok, [%{name: "sessions", type: "dir", sha: "t1", size: 0}]} =
             Files.list_dir_entries("fleet/demo", "metrics", opts(body, ref: "ops"))

    assert {:error, :not_a_directory} =
             Files.list_dir_entries("fleet/demo", "metrics", opts(%{"type" => "file"}))
  end

  test "a tree that never ends within the page budget is an error, not a partial tree" do
    page = %{
      "tree" => [%{"path" => "a", "type" => "blob", "sha" => "s", "size" => 1}],
      "truncated" => true,
      "total_count" => 1_000_000
    }

    assert {:error, :tree_budget_exceeded} =
             Files.tree_entries("fleet/demo", "t1", opts(page, max_pages: 3))
  end

  test "a one-page tree ends on truncated false" do
    page = %{
      "tree" => [%{"path" => "a/b.json", "type" => "blob", "sha" => "s", "size" => 3}],
      "truncated" => false
    }

    assert {:ok, [%{path: "a/b.json", type: "blob", sha: "s", size: 3}]} =
             Files.tree_entries("fleet/demo", "t1", opts(page))
  end

  test "a blob comes back decoded; undecodable or of another shape, it says so" do
    assert {:ok, "hello"} =
             Files.get_blob(
               "fleet/demo",
               "b1",
               opts(%{"content" => Base.encode64("hello"), "encoding" => "base64"})
             )

    assert {:error, :decode_failed} =
             Files.get_blob(
               "fleet/demo",
               "b1",
               opts(%{"content" => "!!", "encoding" => "base64"})
             )

    assert {:error, :unexpected_blob_shape} =
             Files.get_blob("fleet/demo", "b1", opts(%{"content" => "x", "encoding" => "utf8"}))
  end
end
