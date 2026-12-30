defmodule Fleet.Credentials.UntrustedRepo do
  @moduledoc """
  Admission check for a Git repository a pod can write, run BEFORE the engine executes Git in it.

  The engine runs on the host, outside the sandbox, under the human's uid. A pod that can write a
  repository's `.git/` can make Git, run there by the engine, execute commands or redirect its
  transfers and writes: hooks, `diff.<x>.textconv`, `filter.<x>.*`, `remote.<r>.receivepack`, a
  second `remote.origin.url`, `gpg.program`, `credential.helper`, `http.proxy`, `include.path`,
  `.git/info/attributes`, `objects/info/alternates`, and any symlink inside `.git` (Git appends
  reflogs and writes FETCH_HEAD through it). Overriding keys one by one is a blacklist against an
  open configuration; this check is an ALLOWLIST:

  - the directory and its `.git` are real directories, and every entry under `.git` is a regular
    file or a directory (no symlink, FIFO or device anywhere), with no `objects/info/alternates`,
    no `commondir`, no `info/grafts`, no `shallow` and no non-empty `info/attributes` (replacement
    refs are ignored by the engine's own Git: `core.useReplaceRefs=false`);
  - every key of `.git/config` is one a clone of the forge carries (`core` basics,
    `remote.origin.url`, `.fetch` and `.tagopt`, `branch.<b>.remote`, `.merge` and `.rebase`), a
    pod-set identity (`user.name`, `user.email`) or an agent's habit (`pull.rebase`,
    `push.autosetupremote`), each single-valued except
    `remote.origin.fetch`, read with `git config --file --no-includes`, which executes nothing;
  - `core.bare` read as Git reads it (last value, a bare key means true) is false;
  - `branch.<b>.remote` is `origin`;
  - `remote.origin.url` is under an admitted origin: same scheme, host and port as an admitted URL
    prefix and a path below its path, without userinfo; or, for an admitted absolute path, a path
    below it. Admitted origins are `:credentials_repo_origin_prefixes` when set, otherwise the forge
    prefix the auth header is scoped to (`:credentials_forge_auth`); none configured admits none.

  The check admits the repository AS IT IS NOW, and nothing more. Today every caller runs while the
  writing pod is alive (the architect on the workshop face, a producer still monitored at delivery),
  so a pod rewriting `.git/` between the check and the Git run wins the race. This closes the
  configuration planted before the engine arrives; it does not close the race. What does: not
  running Git in a pod-written repository at all (delivery and the pinning of a reference face read
  it through a sandboxed upload-pack, `Fleet.PodRepo.Fetch`), or running it in a sandbox that sees
  only that repository (the workshop face's alignment, publication and onboarding gestures,
  `Fleet.PodRepo.FaceGit`), where this check stays a first refusal, no longer the boundary.
  """

  alias Fleet.Credentials.Shell

  # user.name/user.email: an identity the pod may set in its own clone; it executes nothing, and the
  # deliverable gate judges every commit's identity anyway. pull.rebase, push.autosetupremote,
  # remote.origin.tagopt and branch.<b>.rebase: habits an agent sets (Git itself suggests some),
  # none of which the engine's commands consult to run or reach anything.
  @single_keys ~w(core.repositoryformatversion core.filemode core.bare core.logallrefupdates
                  remote.origin.url remote.origin.tagopt user.name user.email pull.rebase
                  push.autosetupremote)
  @multi_keys ~w(remote.origin.fetch)
  @branch_key ~r/\Abranch\.[^\x00-\x1F\x7F]+\.(remote|merge|rebase)\z/
  # grafts and shallow rewrite what history Git shows; the engine never clones shallow.
  @forbidden_files ["objects/info/alternates", "commondir", "info/grafts", "shallow"]

  @type reason ::
          {:not_a_directory, Path.t()}
          | {:forbidden_file, String.t()}
          | {:forbidden_config_keys, [String.t()]}
          | {:duplicate_config_keys, [String.t()]}
          | {:forbidden_config_value, String.t(), String.t() | nil}
          | {:branch_remote_not_origin, String.t(), String.t() | nil}
          | {:origin_not_admitted, String.t() | nil}
          | {:bare_repository, String.t() | nil}
          | {:config_unreadable, term()}

  @doc """
  Returns :ok when `dir` passes every rule, or `{:error, {:untrusted_repo, dir, reason}}` naming
  the first rule it breaks.

  `origin: :optional` admits a repository with NO `remote.origin.url` (a present one must still be
  admitted), for callers that transfer nothing — `git archive`. The default requires one: without
  it, `git push origin` reads `origin` as a local PATH, a repository the pod can create.
  """
  @spec check(Path.t(), keyword()) :: :ok | {:error, {:untrusted_repo, Path.t(), reason()}}
  def check(dir, opts \\ []) when is_binary(dir) do
    git_dir = Path.join(dir, ".git")

    with :ok <- real_dir(dir),
         :ok <- real_dir(git_dir),
         :ok <- only_files_and_dirs(git_dir, ""),
         :ok <- no_forbidden_files(git_dir),
         {:ok, entries} <- config_entries(Path.join(git_dir, "config")),
         :ok <- only_allowed_keys(entries),
         :ok <- single_valued(entries),
         :ok <- not_bare(entries),
         :ok <- no_tags_only(entries),
         :ok <- branches_on_origin(entries) do
      admitted_origin(entries, Keyword.get(opts, :origin, :required))
    end
    |> case do
      :ok -> :ok
      {:error, reason} -> {:error, {:untrusted_repo, dir, reason}}
    end
  end

  defp real_dir(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> :ok
      _ -> {:error, {:not_a_directory, path}}
    end
  end

  # lstat all the way down: Git follows a symlink when it appends a reflog or writes FETCH_HEAD,
  # COMMIT_EDITMSG or a ref, so one link anywhere under .git is a write to a file the pod chose.
  defp only_files_and_dirs(root, rel) do
    case File.ls(Path.join(root, rel)) do
      {:ok, names} ->
        Enum.find_value(names, :ok, &refused_entry(root, child_of(rel, &1)))

      {:error, _} ->
        {:error, {:forbidden_file, rel}}
    end
  end

  defp child_of("", name), do: name
  defp child_of(rel, name), do: Path.join(rel, name)

  # nil when the entry (and, for a directory, everything below it) is admitted; the error otherwise.
  defp refused_entry(root, child) do
    case File.lstat(Path.join(root, child)) do
      {:ok, %File.Stat{type: :regular}} ->
        nil

      {:ok, %File.Stat{type: :directory}} ->
        case only_files_and_dirs(root, child) do
          :ok -> nil
          err -> err
        end

      _ ->
        {:error, {:forbidden_file, child}}
    end
  end

  defp no_forbidden_files(git_dir) do
    found =
      Enum.find(@forbidden_files, &File.exists?(Path.join(git_dir, &1))) ||
        non_empty(git_dir, "info/attributes")

    if found, do: {:error, {:forbidden_file, found}}, else: :ok
  end

  defp non_empty(git_dir, rel) do
    case File.lstat(Path.join(git_dir, rel)) do
      {:ok, %File.Stat{size: size}} when size > 0 -> rel
      _ -> nil
    end
  end

  # `--file` reads that file only and `--no-includes` refuses to follow include.path; listing a
  # configuration executes nothing. `-z` keeps values with newlines intact. Git lists section and
  # variable names in lower case.
  defp config_entries(path) do
    case Shell.git(["config", "--file", path, "--no-includes", "--list", "-z"], env: []) do
      {:ok, {out, 0}} ->
        {:ok,
         out
         |> String.split(<<0>>, trim: true)
         |> Enum.map(fn entry ->
           case String.split(entry, "\n", parts: 2) do
             [key, value] -> {key, value}
             [key] -> {key, nil}
           end
         end)}

      other ->
        {:error, {:config_unreadable, other}}
    end
  end

  defp only_allowed_keys(entries) do
    case entries |> Enum.map(&elem(&1, 0)) |> Enum.reject(&allowed_key?/1) |> Enum.uniq() do
      [] -> :ok
      keys -> {:error, {:forbidden_config_keys, keys}}
    end
  end

  # Enum.member?/2, not `in` joined by `or`: that form crashes `cover` under OTP 27 (otp#11524),
  # and this module stays in the coverage measurement.
  defp allowed_key?(key) do
    Enum.member?(@single_keys, key) or Enum.member?(@multi_keys, key) or
      Regex.match?(@branch_key, key)
  end

  # Git keeps the LAST value of a single-valued key, and uses EVERY value of a multi-valued one
  # (`git push origin` pushes to each remote.origin.url): a second value is refused, not ignored.
  defp single_valued(entries) do
    duplicates =
      entries
      |> Enum.map(&elem(&1, 0))
      |> Enum.reject(&Enum.member?(@multi_keys, &1))
      |> Enum.frequencies()
      |> Enum.filter(fn {_key, n} -> n > 1 end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    if duplicates == [], do: :ok, else: {:error, {:duplicate_config_keys, duplicates}}
  end

  defp value_of(entries, key) do
    case List.keyfind(entries, key, 0) do
      {_, value} -> {:ok, value}
      nil -> :absent
    end
  end

  # Git's boolean reading: a key without a value is true, words are case-insensitive.
  defp not_bare(entries) do
    case value_of(entries, "core.bare") do
      {:ok, nil} ->
        {:error, {:bare_repository, nil}}

      {:ok, value} ->
        if git_true?(String.downcase(value)),
          do: {:error, {:bare_repository, value}},
          else: :ok

      :absent ->
        :ok
    end
  end

  # `--tags` would widen the engine's own fetches (and can make them fail on a clobbered tag): only
  # the narrowing value is admitted.
  defp no_tags_only(entries) do
    case value_of(entries, "remote.origin.tagopt") do
      {:ok, "--no-tags"} -> :ok
      :absent -> :ok
      {:ok, other} -> {:error, {:forbidden_config_value, "remote.origin.tagopt", other}}
    end
  end

  defp git_true?("true"), do: true
  defp git_true?("yes"), do: true
  defp git_true?("on"), do: true
  defp git_true?("1"), do: true
  defp git_true?(_), do: false

  # `git fetch`/`push` without a remote argument uses branch.<b>.remote, which may name a URL or
  # a path: only the vetted origin is admitted there.
  defp branches_on_origin(entries) do
    case Enum.find(entries, fn {key, value} ->
           String.ends_with?(key, ".remote") and Regex.match?(@branch_key, key) and
             value != "origin"
         end) do
      nil -> :ok
      {key, value} -> {:error, {:branch_remote_not_origin, key, value}}
    end
  end

  defp admitted_origin(entries, requirement) do
    case {value_of(entries, "remote.origin.url"), requirement} do
      {:absent, :optional} ->
        :ok

      {{:ok, url}, _} when is_binary(url) ->
        if Enum.any?(admitted_origins(), &under?(url, &1)),
          do: :ok,
          else: {:error, {:origin_not_admitted, url}}

      _ ->
        {:error, {:origin_not_admitted, nil}}
    end
  end

  defp admitted_origins do
    case Application.get_env(:lcars_fleet, :credentials_repo_origin_prefixes) do
      prefixes when is_list(prefixes) ->
        prefixes

      nil ->
        case Application.get_env(:lcars_fleet, :credentials_forge_auth) do
          %{url_prefix: prefix} when is_binary(prefix) and prefix != "" -> [prefix]
          _ -> []
        end
    end
  end

  # An absolute path admits local repositories below it (a forge on the local disk); anything else
  # is a URL compared by scheme, host and port, never as a string prefix — `http://forge@evil/`
  # and `http://forge.evil/` start with `http://forge`.
  defp under?(url, "/" <> _ = root) do
    root = root |> Path.expand() |> String.trim_trailing("/")
    String.starts_with?(url, "/") and path_below?(Path.expand(url), root)
  end

  # URI.new, not URI.parse: parse reads `host:3000.evil` as port 3000 on `host`.
  defp under?(url, prefix) do
    with {:ok, u} <- URI.new(url),
         {:ok, p} <- URI.new(prefix) do
      http_scheme?(u.scheme) and u.scheme == p.scheme and is_nil(u.userinfo) and
        is_binary(u.host) and u.host == p.host and u.port == p.port and
        path_below?(u.path || "/", String.trim_trailing(p.path || "", "/"))
    else
      _ -> false
    end
  end

  defp http_scheme?("http"), do: true
  defp http_scheme?("https"), do: true
  defp http_scheme?(_), do: false

  defp path_below?(path, ""), do: String.starts_with?(path, "/")
  defp path_below?(path, root), do: path == root or String.starts_with?(path, root <> "/")
end
