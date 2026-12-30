defmodule Fleet.Project.ExplorationSnapshot do
  @moduledoc """
  A READ copy of the kept branch of a closed exploration of a project (`lcars/issue-<n>-<role>`,
  the `exploration` card's delivery: no PR, nothing merged), laid in its workshop face under
  `explored/<branch>/`, with the journal of the branch's commits since its base — the point where
  it leaves the code face (its merge base with `main`). What the project's architect reads to
  frame the ticket that follows an exploration: the note `explorations/issue-<n>.md` and the proof
  of concept live on that branch only, and no face mounted in a pod holds it.

  The SYSTEM copies the branch, as for `Fleet.Project.UpstreamSnapshot`: pods do not reach the
  forge. The branch is read from the forge into an engine quarantine (`Fleet.PodRepo.Fetch`):
  every commit and tree of the branch and of `main`, then only the blobs of the tree copied —
  nothing is written on the forge, the branch stays as it is, and nothing triggers a CI. The copy
  is made as every read copy is (`Fleet.Project.ReadCopy`): instruction material renamed
  `<name>.exploration-quarantine`, symbolic links removed, bounded at 500 MB, kept out of the
  workshop face's history by its `.gitignore` — so `workshop_publish` neither names nor pushes it,
  and no producer or judge sees it (they receive the workshop's committed HEAD only). What a
  ticket must read from it, the architect commits in its workshop or passes as a `lot`.

  `explored/` is not `ref/`: an upstream branch named `lcars/issue-…` would otherwise overwrite
  the copy of an exploration, and the other way round. Taking the same branch again replaces its
  copy, whatever its head; nothing else in the face is touched.
  """

  alias Fleet.Credentials.Shell
  alias Fleet.Forge.Protocol
  alias Fleet.PodRepo.Fetch
  alias Fleet.Project.ReadCopy

  require Logger

  @dir "explored"
  @quarantine_suffix ".exploration-quarantine"
  @note "LCARS-EXPLORATION.md"
  @log_max 200
  @git_timeout_ms 300_000
  @max_output_bytes 64 * 1_048_576

  @type commit_entry :: %{
          sha: String.t(),
          title: String.t(),
          author: String.t(),
          date: String.t()
        }

  @type result :: %{
          repo: String.t(),
          branch: String.t(),
          commit: String.t(),
          base: String.t() | nil,
          path: String.t(),
          subpath: String.t() | nil,
          files: non_neg_integer(),
          bytes: non_neg_integer(),
          quarantined: [String.t()],
          links_removed: [String.t()],
          replaced: boolean(),
          log: [commit_entry()],
          log_truncated: boolean()
        }

  @doc "The directory of the workshop face the copies land in, one per branch: `explored`."
  @spec dir() :: String.t()
  def dir, do: @dir

  @doc """
  Takes the copy of the branch `branch` of the forge repository of `full_name`. Options:
  `:path` (a sub-path of the tree: only it is copied, at its place), `:workshop_root` (default:
  `Fleet.Layout`), `:base_url` (as for `Fleet.Project.Onboard.repo_url/2`), `:scratch_root` (as
  for `Fleet.PodRepo.Fetch.scratch_root/1`), `:auth` and `:allow_file` (as for
  `Fleet.PodRepo.Fetch.fetch_forge/3`), `:max_bytes` (default 500 MB).

  Refusals: `{:not_an_exploration_branch, branch}` (not `lcars/issue-<n>-<role>`),
  `{:invalid_path, path}`, `{:workshop_absent, path}`, `{:branch_not_found, branch}`,
  `{:path_not_found, path}`, `{:snapshot_too_large, bytes}`, and those of the forge read.
  """
  @spec take(String.t(), String.t(), keyword()) :: {:ok, result()} | {:error, term()}
  def take(full_name, branch, opts \\ []) when is_binary(full_name) and is_binary(branch) do
    name = Fleet.Layout.project_name(full_name)
    workshop = Path.join(Keyword.get(opts, :workshop_root, Fleet.Layout.workshop_root()), name)

    with :ok <- exploration_branch(branch),
         {:ok, subpath} <- valid_subpath(Keyword.get(opts, :path)),
         :ok <- workshop_present(workshop),
         {:ok, url} <-
           Fleet.Project.Onboard.repo_url(full_name, Keyword.take(opts, [:base_url])) do
      parent = Path.join(workshop, @dir)
      staging = Path.join(parent, ".staging-#{System.unique_integer([:positive])}")
      read = %{url: url, branch: branch, subpath: subpath, staging: staging, opts: opts}

      try do
        opts
        |> Fetch.scratch_root()
        |> Fetch.with_quarantine(&copy_in(&1, read))
        |> landed(full_name, read, Path.join(parent, branch))
      after
        _ = File.rm_rf(staging)
      end
    end
  end

  # Only the delivery branch of a ticket: never `main`, the workshop or ops branch, or a tag.
  defp exploration_branch(branch) do
    if Fleet.GitRef.valid?(branch) and match?({:ok, _}, Protocol.parse_feature_branch(branch)),
      do: :ok,
      else: {:error, {:not_an_exploration_branch, branch}}
  end

  # A path of the tree, read literally: no `..`, no option, no pathspec magic or glob.
  defp valid_subpath(nil), do: {:ok, nil}

  defp valid_subpath(path) when is_binary(path) do
    trimmed = String.trim_trailing(path, "/")

    if trimmed != "" and Enum.all?(String.split(trimmed, "/"), &plain_segment?/1),
      do: {:ok, trimmed},
      else: {:error, {:invalid_path, path}}
  end

  defp valid_subpath(path), do: {:error, {:invalid_path, path}}

  # A guard, never `in` an expression: cover under OTP 27 crashes on the latter (mix.exs).
  defp plain_segment?(segment) when segment in ["", ".", ".."], do: false

  defp plain_segment?(segment),
    do:
      not String.starts_with?(segment, "-") and
        Regex.match?(~r/\A[^\x00-\x1F\x7F:*?\[\]\\]+\z/u, segment)

  defp workshop_present(workshop) do
    if File.dir?(workshop), do: :ok, else: {:error, {:workshop_absent, workshop}}
  end

  # Everything happens in the quarantine; the workshop face only receives the finished staging.
  defp copy_in(q, read) do
    fetch = Keyword.take(read.opts, [:auth, :allow_file])
    max_bytes = Keyword.get(read.opts, :max_bytes, ReadCopy.max_bytes())

    with :ok <- fetch_branch(q, read.url, read.branch, fetch),
         {:ok, main?} <- fetch_main(q, read.url, fetch),
         {:ok, tip} <- tip(q, read.branch),
         {:ok, base} <- base(q, tip, main?),
         {:ok, log, truncated} <- journal(q, base, tip),
         {:ok, tree, oids} <- selection(q, tip, read.subpath),
         :ok <- Fetch.fetch_forge_objects(q, read.url, oids, fetch),
         :ok <- archive(q, tree, read.staging, max_bytes),
         {:ok, links, quarantined} <- ReadCopy.disarm(read.staging, @quarantine_suffix),
         {:ok, files, bytes} <- ReadCopy.measure(read.staging),
         :ok <- ReadCopy.within_bound(bytes, max_bytes) do
      {:ok,
       %{
         commit: tip,
         base: base,
         log: log,
         log_truncated: truncated,
         files: files,
         bytes: bytes,
         quarantined: quarantined,
         links_removed: links
       }}
    end
  end

  # Every commit and tree of the branch, no blob: the journal and the base need no file content.
  defp fetch_branch(q, url, branch, fetch) do
    case Fetch.fetch_forge(q, url, [branch: branch, blobs: false] ++ fetch) do
      :ok ->
        :ok

      {:error, reason} ->
        if missing_ref?(reason), do: {:error, {:branch_not_found, branch}}, else: {:error, reason}
    end
  end

  # `main` gives the base. A forge without it leaves the base unknown, said, never invented.
  defp fetch_main(q, url, fetch) do
    case Fetch.fetch_forge(q, url, [branch: Fleet.Layout.code_branch(), blobs: false] ++ fetch) do
      :ok -> {:ok, true}
      {:error, reason} -> if missing_ref?(reason), do: {:ok, false}, else: {:error, reason}
    end
  end

  # Git names a branch the forge lacks this way (the engine's git speaks the C locale).
  defp missing_ref?({:forge_fetch_failed, _rc, out}) when is_binary(out),
    do: out =~ "couldn't find remote ref"

  defp missing_ref?(_reason), do: false

  defp tip(q, branch) do
    case git(q, ["rev-parse", "--verify", "-q", "refs/forge/#{branch}^{commit}"]) do
      {:ok, {out, 0}} -> commit_id(String.trim(out))
      {:ok, {_out, _}} -> {:error, {:branch_not_found, branch}}
      {:error, reason} -> {:error, {:git_failed, "rev-parse", reason}}
    end
  end

  defp base(_q, _tip, false), do: {:ok, nil}

  defp base(q, tip, true) do
    case git(q, ["merge-base", tip, "refs/forge/" <> Fleet.Layout.code_branch()]) do
      {:ok, {out, 0}} -> commit_id(String.trim(out))
      # No common ancestor: no base to name.
      {:ok, {_out, 1}} -> {:ok, nil}
      other -> failed("merge-base", other)
    end
  end

  defp commit_id(sha) do
    if sha =~ ~r/\A[0-9a-f]{40}([0-9a-f]{24})?\z/,
      do: {:ok, sha},
      else: {:error, {:git_failed, "rev-parse", :not_an_object_id}}
  end

  # The branch's commits since its base, newest first, bounded: one record per commit, its fields
  # separated by bytes no title carries.
  defp journal(q, base, tip) do
    range = if base, do: "#{base}..#{tip}", else: tip
    format = "--format=%x1e%H%x1f%an <%ae>%x1f%aI%x1f%s"

    case git(q, ["log", "--no-decorate", "--no-color", "-n", "#{@log_max + 1}", format, range]) do
      {:ok, {out, 0}} ->
        entries =
          out
          |> String.split("\x1e", trim: true)
          |> Enum.flat_map(&log_entry/1)

        {:ok, Enum.take(entries, @log_max), length(entries) > @log_max}

      other ->
        failed("log", other)
    end
  end

  defp log_entry(record) do
    case String.split(record, "\x1f") do
      [sha, author, date, title] ->
        [%{sha: sha, author: author, date: date, title: String.trim_trailing(title)}]

      _ ->
        []
    end
  end

  # What is archived, and the blobs it needs: the head's tree, or a tree that holds only the entry
  # at `subpath`, at its place — built in the quarantine. An archive restricted by a pathspec
  # still reads blobs outside it, and the copy holds only the sub-path's.
  defp selection(q, tip, nil) do
    with {:ok, oids} <- blobs_of(q, tip), do: {:ok, tip, oids}
  end

  defp selection(q, tip, subpath) do
    with {:ok, {mode, type, oid}} <- entry(q, tip, subpath),
         {:ok, oids} <- entry_blobs(q, type, oid),
         {:ok, tree} <- wrap(q, subpath, mode, oid) do
      {:ok, tree, oids}
    end
  end

  # The one entry at `subpath` (a directory, a file, a link); a sub-path the tree lacks is said.
  defp entry(q, tip, subpath) do
    case git(q, [
           "ls-tree",
           "-z",
           "--format=%(objectmode) %(objecttype) %(objectname)",
           tip,
           subpath
         ]) do
      {:ok, {out, 0}} ->
        with [line] <- String.split(out, <<0>>, trim: true),
             [_, mode, type, oid] <-
               Regex.run(~r/\A([0-7]{5,6}) (blob|tree|commit) ([0-9a-f]+)\z/, line) do
          {:ok, {mode, type, oid}}
        else
          _ -> {:error, {:path_not_found, subpath}}
        end

      other ->
        failed("ls-tree", other)
    end
  end

  # A submodule's commit carries no content of this repository: nothing to fetch for it.
  defp entry_blobs(q, "tree", oid), do: blobs_of(q, oid)
  defp entry_blobs(_q, "blob", oid), do: {:ok, [oid]}
  defp entry_blobs(_q, "commit", _oid), do: {:ok, []}

  defp blobs_of(q, treeish) do
    case git(q, ["ls-tree", "-r", "-z", "--format=%(objecttype) %(objectname)", treeish]) do
      {:ok, {out, 0}} ->
        {:ok, for("blob " <> oid <- String.split(out, <<0>>, trim: true), do: oid)}

      other ->
        failed("ls-tree", other)
    end
  end

  # The entry wrapped in one tree per segment of its path, innermost first: the root names nothing
  # else, so the archive lays the entry at its place and reads no other object.
  defp wrap(q, subpath, mode, oid) do
    subpath
    |> String.split("/")
    |> Enum.reverse()
    |> Enum.reduce_while({:ok, {mode, oid}}, fn name, {:ok, {entry_mode, entry_oid}} ->
      case tree_of(q, entry_mode, name, entry_oid) do
        {:ok, tree} -> {:cont, {:ok, {"40000", tree}}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, {_mode, tree}} -> {:ok, tree}
      {:error, _} = err -> err
    end
  end

  # One tree object of one entry, written in the quarantine from a file (Git's tree format: the
  # mode without its leading zero, the name, the binary object id).
  defp tree_of(q, mode, name, oid) do
    file =
      Path.join(System.tmp_dir!(), "lcars-exploration-tree-#{System.unique_integer([:positive])}")

    File.write!(file, [
      String.trim_leading(mode, "0"),
      " ",
      name,
      <<0>>,
      Base.decode16!(oid, case: :lower)
    ])

    try do
      case git(q, ["hash-object", "-t", "tree", "-w", file]) do
        {:ok, {out, 0}} -> commit_id(String.trim(out))
        other -> failed("hash-object", other)
      end
    after
      _ = File.rm(file)
    end
  end

  # The archive is measured BEFORE anything lands in the workshop face, and the staging directory
  # ignores itself from its creation: a `git add -A` in the face during the take stages nothing.
  defp archive(q, treeish, staging, max_bytes) do
    tar =
      Path.join(System.tmp_dir!(), "lcars-exploration-#{System.unique_integer([:positive])}.tar")

    :ok = ReadCopy.open_staging(staging)

    try do
      case git(q, ["archive", "--format=tar", "-o", tar, treeish]) do
        {:ok, {_, 0}} -> ReadCopy.unpack(tar, staging, max_bytes, @git_timeout_ms)
        {:ok, {out, code}} -> {:error, {:extract_failed, code, String.slice(out, 0, 300)}}
        {:error, reason} -> {:error, {:extract_failed, reason}}
      end
    after
      _ = File.rm(tar)
    end
  end

  defp failed(what, {:ok, {out, code}}),
    do: {:error, {:git_failed, what, code, String.slice(out, 0, 300)}}

  defp failed(what, {:error, reason}), do: {:error, {:git_failed, what, reason}}

  # Git in the quarantine: the engine's environment only (no lazy fetch, no host configuration).
  defp git(q, args) do
    Shell.run("git", Shell.git_safe_config_args() ++ ["-C", q | args],
      env: Fetch.engine_env(),
      timeout_ms: @git_timeout_ms,
      max_output_bytes: @max_output_bytes
    )
  end

  defp landed({:ok, copy}, full_name, read, dest) do
    :ok = write_marks(read.staging, full_name, read, copy)
    replaced = ReadCopy.land(read.staging, dest)

    Logger.info(
      "Project.ExplorationSnapshot: #{full_name} #{read.branch} @ " <>
        "#{String.slice(copy.commit, 0, 12)} -> #{dest} (#{copy.files} files, " <>
        "#{length(copy.quarantined)} quarantined)"
    )

    {:ok,
     Map.merge(copy, %{
       repo: full_name,
       branch: read.branch,
       path: dest,
       subpath: read.subpath,
       replaced: replaced
     })}
  end

  defp landed({:error, _} = err, _full_name, _read, _dest), do: err

  defp write_marks(staging, full_name, read, copy) do
    File.write!(Path.join(staging, ".gitignore"), "*\n")

    File.write!(Path.join(staging, @note), """
    # Copie de lecture d'une exploration

    - Projet : `#{full_name}`
    - Branche : `#{read.branch}` — tête `#{copy.commit}`
    - Base (où elle quitte `#{Fleet.Layout.code_branch()}`) : #{base_line(copy.base)}
    - Copié : #{if read.subpath, do: "`#{read.subpath}`", else: "l'arbre entier"}
    - Prise le : #{Date.to_iso8601(Date.utc_today())}

    Ce dossier est une COPIE pour lire, hors de l'historique de l'atelier (`.gitignore`) :
    `workshop_publish` ne la pousse pas, et aucun producteur ni juge ne la voit — ils ne reçoivent
    de l'atelier que ses commits. Ce qu'un ticket doit lire, commite-le dans l'atelier ou passe-le en
    `lot`. On ne l'édite pas : une reprise la remplace. La branche est intacte sur la forge.

    Mis en quarantaine (renommés `*#{@quarantine_suffix}`, matériel d'instruction) :
    #{ReadCopy.listed(copy.quarantined)}

    Liens symboliques retirés : #{ReadCopy.listed(copy.links_removed)}

    ## Journal de la branche depuis sa base

    #{journal_lines(copy.log, copy.log_truncated)}
    """)
  end

  defp base_line(nil),
    do: "inconnue (aucun ancêtre commun lisible) — le journal part de la racine"

  defp base_line(base), do: "`#{base}`"

  defp journal_lines([], _truncated), do: "aucun commit depuis la base"

  defp journal_lines(log, truncated) do
    lines =
      Enum.map_join(
        log,
        "\n",
        &"- `#{String.slice(&1.sha, 0, 12)}` #{&1.date} — #{&1.author} — #{&1.title}"
      )

    if truncated, do: lines <> "\n- … les #{@log_max} plus récents seulement", else: lines
  end
end
