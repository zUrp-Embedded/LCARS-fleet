defmodule Fleet.Forge.Client.Files do
  @moduledoc """
  Reads and writes repository files through the forge contents API.

  The system performs the publication; pods remain forge-blind. Callers may attribute the worker
  as author and the commissioning human as committer.
  """

  import Fleet.Forge.Client.Transport,
    only: [resolve_config: 1, http_get: 2, http_put: 3]

  import Fleet.Forge.Client.UrlSafe, only: [encode_repo: 1, encode_path: 1]

  @doc """
  Sends base64 content by PUT, branch default main, and returns the response's commit.sha
  without validating its type. :sha supplies the existing blob id for an update; omission
  still uses PUT and leaves acceptance to the forge. :new_branch requests a branch from :branch.
  :author/:committer are included only as atom-keyed maps with binary name/email; other identity
  shapes are ignored. A successful write with unexpected response shape returns an error afterward.
  """
  @spec put_file(String.t(), String.t(), String.t(), Keyword.t()) ::
          {:ok, String.t()} | {:error, term()}
  def put_file(repo, path, content, opts \\ [])
      when is_binary(repo) and is_binary(path) and is_binary(content) do
    with {:ok, config} <- resolve_config(opts) do
      body =
        %{
          content: Base.encode64(content),
          message: Keyword.get(opts, :message, "feat(fleet): #{path}"),
          branch: Keyword.get(opts, :branch, "main")
        }
        |> maybe_put_new_branch(Keyword.get(opts, :new_branch))
        |> maybe_put_identity(:author, Keyword.get(opts, :author))
        |> maybe_put_identity(:committer, Keyword.get(opts, :committer))
        |> maybe_put_sha(Keyword.get(opts, :sha))

      case http_put(config, "/repos/#{encode_repo(repo)}/contents/#{encode_path(path)}", body) do
        {:ok, %{"commit" => %{"sha" => sha}}} -> {:ok, sha}
        {:ok, other} -> {:error, {:unexpected_put_shape, other}}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Reads at :ref (default main), decodes base64 ignoring whitespace and returns content plus
  the unvalidated blob SHA. HTTP 404 maps to not_found; invalid base64 to decode_failed.
  A path that is not a file (a directory listing, a symlink, a submodule) maps to not_a_file; a
  file the contents API does not inline (`content: null` past the forge's
  `[api] DEFAULT_MAX_BLOB_SIZE`, 10 MiB by default) to `{:not_inlined, size}`.
  """
  @spec get_file(String.t(), String.t(), Keyword.t()) ::
          {:ok, %{content: String.t(), sha: String.t()}} | {:error, term()}
  def get_file(repo, path, opts \\ []) when is_binary(repo) and is_binary(path) do
    with {:ok, config} <- resolve_config(opts) do
      ref = Keyword.get(opts, :ref, "main")

      case http_get(
             config,
             "/repos/#{encode_repo(repo)}/contents/#{encode_path(path)}?ref=#{URI.encode_www_form(ref)}"
           ) do
        {:ok, entries} when is_list(entries) ->
          {:error, :not_a_file}

        {:ok, %{"type" => type}} when type != "file" ->
          {:error, :not_a_file}

        {:ok, %{"content" => b64, "sha" => sha}} when is_binary(b64) ->
          decoded_file(Base.decode64(b64, ignore: :whitespace), sha)

        {:ok, %{"content" => nil} = file} ->
          {:error, {:not_inlined, Map.get(file, "size")}}

        {:error, {:http, 404, _}} ->
          {:error, :not_found}

        {:error, _} = err ->
          err
      end
    end
  end

  # An undecodable file must not be mistaken for an absent file by a subsequent writer.
  defp decoded_file({:ok, content}, sha), do: {:ok, %{content: content, sha: sha}}
  defp decoded_file(:error, _sha), do: {:error, :decode_failed}

  @doc """
  Reads directory entry names at :ref (default main), without downloading file contents, e.g.
  to distinguish declared workflows from runs not yet seen. No pagination or entry validation:
  missing names yield nil and non-map entries raise. A map body returns not_a_directory,
  HTTP 404 returns not_found, and other successful body shapes have no fallback clause.
  """
  @spec list_dir(String.t(), String.t(), Keyword.t()) :: {:ok, [String.t()]} | {:error, term()}
  def list_dir(repo, path, opts \\ []) when is_binary(repo) and is_binary(path) do
    with {:ok, config} <- resolve_config(opts) do
      ref = Keyword.get(opts, :ref, "main")

      case http_get(
             config,
             "/repos/#{encode_repo(repo)}/contents/#{encode_path(path)}?ref=#{URI.encode_www_form(ref)}"
           ) do
        {:ok, entries} when is_list(entries) ->
          {:ok, Enum.map(entries, &Map.get(&1, "name"))}

        # A FILE at that path is not a directory, and answering `[]` would read as "empty".
        {:ok, %{}} ->
          {:error, :not_a_directory}

        {:error, {:http, 404, _}} ->
          {:error, :not_found}

        {:error, _} = err ->
          err
      end
    end
  end

  @doc """
  Reads directory entries at :ref (default main), each as `%{name, type, sha, size}` — the `sha`
  of a `dir` entry is its tree's, which `tree_entries/3` reads. Entries that are not maps, or whose
  name or sha is not a string, are left out. A map body returns not_a_directory, HTTP 404 not_found.
  """
  @spec list_dir_entries(String.t(), String.t(), Keyword.t()) ::
          {:ok, [%{name: String.t(), type: term(), sha: String.t(), size: term()}]}
          | {:error, term()}
  def list_dir_entries(repo, path, opts \\ []) when is_binary(repo) and is_binary(path) do
    with {:ok, config} <- resolve_config(opts) do
      ref = Keyword.get(opts, :ref, "main")

      case http_get(
             config,
             "/repos/#{encode_repo(repo)}/contents/#{encode_path(path)}?ref=#{URI.encode_www_form(ref)}"
           ) do
        {:ok, entries} when is_list(entries) ->
          {:ok,
           for(
             %{"name" => name, "sha" => sha} = e when is_binary(name) and is_binary(sha) <-
               entries,
             do: %{name: name, type: Map.get(e, "type"), sha: sha, size: Map.get(e, "size")}
           )}

        {:ok, _file} ->
          {:error, :not_a_directory}

        {:error, {:http, 404, _}} ->
          {:error, :not_found}

        {:error, _} = err ->
          err
      end
    end
  end

  @tree_page 1_000
  @tree_max_pages 100

  @doc """
  Every entry of the git tree `sha`, recursively, each as `%{path, type, sha, size}` (`path`
  relative to that tree; `size` is nil for a subtree).

  Gitea pages a recursive tree (`per_page`, capped by its `[api] DEFAULT_GIT_TREES_PER_PAGE`, 1000
  by default) and sets `truncated` on EVERY page of a tree longer than one page, the last one
  included: `truncated` alone never ends the read. The pages are read until `total_count` entries
  are collected, a page comes back empty, or a page says it is not truncated — within :max_pages
  (default #{@tree_max_pages}), past which the read is `{:error, :tree_budget_exceeded}` rather
  than a partial tree. HTTP 404 returns not_found.
  """
  @spec tree_entries(String.t(), String.t(), Keyword.t()) ::
          {:ok, [%{path: String.t(), type: term(), sha: String.t(), size: term()}]}
          | {:error, term()}
  def tree_entries(repo, sha, opts \\ []) when is_binary(repo) and is_binary(sha) do
    with {:ok, config} <- resolve_config(opts) do
      base = "/repos/#{encode_repo(repo)}/git/trees/#{URI.encode_www_form(sha)}?recursive=true"
      tree_pages(config, base, 1, Keyword.get(opts, :max_pages, @tree_max_pages), [])
    end
  end

  defp tree_pages(_config, _base, page, max, _acc) when page > max,
    do: {:error, :tree_budget_exceeded}

  defp tree_pages(config, base, page, max, acc) do
    case http_get(config, "#{base}&page=#{page}&per_page=#{@tree_page}") do
      {:ok, %{"tree" => items} = body} when is_list(items) ->
        acc = [tree_items(items) | acc]
        got = Enum.reduce(acc, 0, &(length(&1) + &2))

        if items == [] or Map.get(body, "truncated") != true or
             (is_integer(body["total_count"]) and got >= body["total_count"]),
           do: {:ok, acc |> Enum.reverse() |> Enum.concat()},
           else: tree_pages(config, base, page + 1, max, acc)

      {:ok, other} ->
        {:error, {:unexpected_tree_shape, other}}

      {:error, {:http, 404, _}} ->
        {:error, :not_found}

      {:error, _} = err ->
        err
    end
  end

  defp tree_items(items) do
    for %{"path" => path, "sha" => sha} = e when is_binary(path) and is_binary(sha) <- items,
        do: %{path: path, type: Map.get(e, "type"), sha: sha, size: Map.get(e, "size")}
  end

  @doc """
  The content of the git blob `sha`, decoded from the base64 the blobs API serves. HTTP 404
  returns not_found; invalid base64 decode_failed; any other body shape unexpected_blob_shape.
  """
  @spec get_blob(String.t(), String.t(), Keyword.t()) :: {:ok, binary()} | {:error, term()}
  def get_blob(repo, sha, opts \\ []) when is_binary(repo) and is_binary(sha) do
    with {:ok, config} <- resolve_config(opts) do
      case http_get(config, "/repos/#{encode_repo(repo)}/git/blobs/#{URI.encode_www_form(sha)}") do
        {:ok, %{"content" => b64, "encoding" => "base64"}} when is_binary(b64) ->
          decoded_blob(Base.decode64(b64, ignore: :whitespace))

        {:ok, _other} ->
          {:error, :unexpected_blob_shape}

        {:error, {:http, 404, _}} ->
          {:error, :not_found}

        {:error, _} = err ->
          err
      end
    end
  end

  defp decoded_blob({:ok, content}), do: {:ok, content}
  defp decoded_blob(:error), do: {:error, :decode_failed}

  defp maybe_put_new_branch(body, nil), do: body
  defp maybe_put_new_branch(body, nb) when is_binary(nb), do: Map.put(body, :new_branch, nb)

  defp maybe_put_sha(body, nil), do: body
  defp maybe_put_sha(body, sha) when is_binary(sha), do: Map.put(body, :sha, sha)

  defp maybe_put_identity(body, key, %{name: name, email: email})
       when is_binary(name) and is_binary(email),
       do: Map.put(body, key, %{name: name, email: email})

  defp maybe_put_identity(body, _key, _), do: body
end
