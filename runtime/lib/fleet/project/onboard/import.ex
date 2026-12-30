defmodule Fleet.Project.Onboard.Import do
  @moduledoc """
  Copies external or personal-space repositories into a new catalogue-org repository.
  Sources are retained. Both entry points share adoption checks and finish steps; returned
  finish errors attempt deletion of the new destination and three local faces. Exceptions
  bypass that compensation, while scratch cleanup is attempted in after.
  """

  alias Fleet.Credentials.Shell
  alias Fleet.Project.Declaration
  alias Fleet.Project.Onboard
  alias Fleet.Project.Onboard.Faces
  alias Fleet.Project.Onboard.Repo

  require Logger

  @doc """
  Copies a public personal-space source into an installed catalogue org.
  Source must be owner/name outside installed catalogue orgs. The destination name defaults
  to the source basename and may be overridden with name.

  Personal-space content passes the same adoption gate as an external repository:
  internal transport does not establish trusted provenance. The source is not consumed.
  The visibility probe precedes destination name/card admission, unlike import_external.
  """
  @spec import_deposit(String.t(), String.t(), keyword()) ::
          {:ok, Onboard.result()} | {:error, term()}
  def import_deposit(source, catalogue, opts \\ [])
      when is_binary(source) and is_binary(catalogue) do
    with {:ok, owner, src_name} <- split_repo(source),
         :ok <- refute_source_in_org(owner, source),
         :ok <- require_destination_catalogue(catalogue),
         # Source syntax and catalogue checks are local; destination name/card checks occur after this read.
         :ok <- require_public_source(source, opts) do
      name = Keyword.get(opts, :name, src_name)
      full_name = "#{catalogue}/#{name}"
      dirs = Faces.face_dirs(name, opts)

      with :ok <- Onboard.admit(catalogue, name, opts),
           :ok <- Repo.ensure_catalogue_org_on_forge(catalogue, opts),
           :ok <- require_machine_absent(full_name, dirs),
           :ok <- Repo.require_forge_absent(full_name, opts),
           {:ok, source_url} <- Repo.repo_url(source, opts) do
        scratch = external_scratch_dir(name)

        try do
          with :ok <- clone_deposit(source_url, scratch, opts),
               :ok <- adoption_gate(scratch),
               :ok <- normalize_default_branch(scratch),
               {:ok, forge_url} <- Repo.repo_url(full_name, opts),
               {:ok, full_name} <- Repo.create_empty_repo(name, catalogue, opts) do
            case finish_external(
                   full_name,
                   forge_url,
                   scratch,
                   dirs,
                   name,
                   Keyword.put(opts, :source_host, "depot:#{owner}")
                 ) do
              {:ok, result} ->
                {:ok, Map.put(result, :from, source)}

              {:error, reason} = err ->
                compensate_external(full_name, dirs, reason, opts)
                err
            end
          end
        after
          _ = File.rm_rf(scratch)
        end
      end
    end
  end

  @doc """
  Lists user repositories whose basenames are absent from every installed catalogue org.
  Name-based suppression avoids repeatedly offering the retained source copy; it is not a
  content or provenance comparison and can suppress unrelated same-name repositories.

  Reports name admissibility and guidance before import. It does not check source visibility
  or adoption material. An unreadable catalogue org aborts the listing rather than widening it.
  """
  @spec deposit_candidates(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def deposit_candidates(human, opts \\ []) when is_binary(human) do
    repo = Repo.repo_mod(opts)
    fc = Repo.fc_opts(opts)

    with {:ok, mine} <- repo.list_user_repos(human, fc),
         {:ok, enrolled} <- enrolled_names(repo, fc) do
      {:ok,
       mine
       |> Enum.reject(&(Fleet.Layout.project_name(&1) in enrolled))
       |> Enum.sort()
       |> Enum.map(&describe_candidate/1)}
    end
  end

  defp describe_candidate(full_name) do
    name = Fleet.Layout.project_name(full_name)

    case Onboard.validate_name(name) do
      :ok ->
        %{"source" => full_name, "name" => name, "admissible" => true}

      {:error, {:invalid_name, _}} ->
        %{
          "source" => full_name,
          "name" => name,
          "admissible" => false,
          "reason" =>
            "le nom doit être en kebab-case minuscule (`[a-z0-9]`, tirets internes) — " <>
              "renomme le dépôt sur la forge, ou donne-lui son nom de destination à l'import"
        }
    end
  end

  defp enrolled_names(repo, fc) do
    Enum.reduce_while(Onboard.installed_orgs(), {:ok, MapSet.new()}, fn org, {:ok, acc} ->
      case repo.list_org_repos(org, fc) do
        {:ok, names} ->
          {:cont, {:ok, Enum.into(Enum.map(names, &Fleet.Layout.project_name/1), acc)}}

        {:error, reason} ->
          {:halt, {:error, {:enrolled_scan_failed, org, reason}}}
      end
    end)
  end

  defp split_repo(full_name) do
    case String.split(full_name, "/") do
      [owner, name] when owner != "" and name != "" -> {:ok, owner, name}
      _ -> {:error, {:not_a_repo_name, full_name}}
    end
  end

  # A source in an installed catalogue org belongs to the import/migrate paths.
  defp refute_source_in_org(owner, source) do
    if owner in Onboard.installed_orgs(),
      do: {:error, {:source_already_enrolled, source, owner}},
      else: :ok
  end

  defp require_destination_catalogue(catalogue), do: Onboard.require_installed(catalogue)

  # Probe visibility before authenticated cloning: successful access does not authorize
  # copying private source content into an org repository with different visibility.
  defp require_public_source(source, opts) do
    case Repo.repo_mod(opts).private?(source, Repo.fc_opts(opts)) do
      {:ok, false} -> :ok
      {:ok, true} -> {:error, {:deposit_not_public, source}}
      {:error, reason} -> {:error, {:deposit_visibility_unreadable, source, reason}}
    end
  end

  defp clone_deposit(url, scratch, opts) do
    timeout = Keyword.get(opts, :clone_timeout_ms, 120_000)

    case Shell.git(["clone", "--no-recurse-submodules", url, scratch],
           timeout_ms: timeout
         ) do
      {:ok, {_, 0}} ->
        :ok

      {:ok, {out, code}} ->
        {:error, {:deposit_clone_failed, {code, String.slice(out, 0, 500)}}}

      {:error, reason} ->
        {:error, {:deposit_clone_failed, reason}}
    end
  end

  # External hosts admitted with no declaration; any other host is one the human declared in their
  # forge pool. Both bounds are the human's: widening past them is a deliberate scope change.
  @external_hosts ~w(github.com gitlab.com)

  @doc """
  Copies an external repository into a new catalogue-org project; it is not a mirror.

  The default URL gate accepts https, on #{inspect(@external_hosts)} and on the forges the human
  declared in their pool (the dest_host of ~/.lcars/forges/*.json, under the BEAM user's home): a
  declared host and port count together, and a port-less declaration means 443. The pool is only
  read; a file that does not read as a forge declaration admits nothing and does not stop the gate.

  Git clones without recursive submodules into a scratch directory using inherited
  credential-helper setup; clone_timeout_ms defaults to 120000. Adoption refuses .claude
  directories and scans CLAUDE.md files with ReceptionFilter, excluding .git paths. This is a
  bounded material check, not validation of the whole repository.

  Keeps main if it is current; otherwise renames the default branch unless origin/main
  already exists, which returns branch_collision. Publishes that main history, not all refs.
  Creates an empty destination, seeds labels, adds missing declaration/CI files, pushes,
  then imports local faces and applies protection.

  Existing local paths or a known forge destination are refusals. After successful creation,
  returned finish errors attempt direct forge deletion and all three local cleanups.
  Cleanup outcomes are logged; they do not replace the original error or guarantee a clean retry.
  Scratch removal is attempted in after, including exceptions; process death can bypass it.
  """
  @spec import_external(String.t(), String.t(), keyword()) ::
          {:ok, Onboard.result()} | {:error, term()}
  def import_external(url, name, opts \\ []) when is_binary(url) and is_binary(name) do
    dirs = Faces.face_dirs(name, opts)
    # Tests can override the URL gate for file:// fixtures.
    url_gate = Keyword.get(opts, :url_gate, &default_external_url_gate(&1, opts))

    with {:ok, org} <- Onboard.required_org(opts),
         :ok <- Onboard.admit(org, name, opts),
         full_name = "#{org}/#{name}",
         :ok <- url_gate.(url),
         :ok <- Repo.ensure_catalogue_org_on_forge(org, opts),
         :ok <- require_machine_absent(full_name, dirs),
         :ok <- Repo.require_forge_absent(full_name, opts) do
      scratch = external_scratch_dir(name)

      try do
        with :ok <- clone_external(url, scratch, opts),
             :ok <- adoption_gate(scratch),
             :ok <- normalize_default_branch(scratch),
             {:ok, forge_url} <- Repo.repo_url(full_name, opts),
             {:ok, full_name} <- Repo.create_empty_repo(name, org, opts) do
          source_host =
            case URI.parse(url).host do
              h when h in [nil, ""] -> "external"
              h -> h
            end

          # ⚖ capitaine, 2026-10-03 : « je veux qu'un projet importé de github garde son lien ».
          # L'amont devient un fait du projet, dans sa declaration — sans les identifiants qu'une
          # URL de clone peut porter.
          finish_opts =
            case Declaration.upstream_url(url) do
              {:ok, upstream} -> Keyword.put(opts, :upstream, upstream)
              :error -> opts
            end

          case finish_external(
                 full_name,
                 forge_url,
                 scratch,
                 dirs,
                 name,
                 Keyword.put(finish_opts, :source_host, source_host)
               ) do
            {:ok, result} ->
              {:ok, result}

            {:error, reason} = err ->
              compensate_external(full_name, dirs, reason, opts)
              err
          end
        end
      after
        _ = File.rm_rf(scratch)
      end
    end
  end

  # Keep provenance-specific commit wording for the shared external/deposit finish path.
  defp declaration_commit_message(opts) do
    door =
      case Keyword.get(opts, :source_host, "") do
        "depot:" <> _ -> "import-depot"
        _ -> "import-externe"
      end

    "chore(#{door}): déclaration de criticité (.lcars.json)"
  end

  defp finish_external(full_name, forge_url, scratch, dirs, name, opts) do
    with :ok <- Fleet.Forge.WriteSpacing.gap(opts),
         :ok <- Repo.seed_protocol_labels(full_name, opts),
         :ok <-
           Onboard.ensure_declaration(scratch, full_name, opts, declaration_commit_message(opts)),
         :ok <- record_upstream(scratch, opts),
         :ok <- drop_foreign_org(scratch),
         :ok <-
           Onboard.ensure_ci_workflows(
             scratch,
             name,
             Onboard.with_ci_stance(full_name, opts),
             "ci(import): rail CI du depot (.gitea/workflows, scripts/ci)"
           ),
         :ok <- Faces.set_origin(scratch, forge_url),
         :ok <- Faces.push(scratch, "main", true),
         :ok <- Fleet.Forge.WriteSpacing.gap(opts),
         {:ok, result} <- Onboard.finish_import(full_name, dirs, name, opts) do
      Logger.info(
        "ProjectOnboard: #{full_name} imported from EXTERNAL " <>
          "#{Keyword.get(opts, :source_host, "external")} — history preserved, origin " <>
          "re-pointed at the org (the source URL is never logged: it may carry the operator token)"
      )

      {:ok, result}
    end
  end

  # A declaration written by this import already carries `upstream` (Declaration.write/2). One the
  # imported repository brought (a project published by another fleet) gets it added, in its own
  # commit. One that does not read as a map is left as it is: the import goes on, and the lost link
  # is said — `lcars publish link` then asks for --forge/--as.
  # A door without an external source (a personal-space deposit) drops an upstream the repository
  # brought: it would name, as this project's own, a destination nobody here declared.
  defp record_upstream(scratch, opts) do
    case Keyword.get(opts, :upstream) do
      nil ->
        case Declaration.drop_upstream(scratch) do
          :ok ->
            Faces.commit(scratch, "chore(import-depot): amont étranger retiré (.lcars.json)")

          :unchanged ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "ProjectOnboard: a foreign upstream in the imported declaration was NOT removed " <>
                "(#{inspect(reason)}) — `lcars publish link` shows where it points before binding"
            )

            :ok
        end

      url ->
        case Declaration.put_upstream(scratch, url) do
          :unchanged ->
            :ok

          :ok ->
            Faces.commit(scratch, "chore(import-externe): amont du projet (.lcars.json)")

          {:error, reason} ->
            Logger.warning(
              "ProjectOnboard: upstream NOT recorded in the imported declaration " <>
                "(#{inspect(reason)}) — `lcars publish link` will ask for --forge/--as"
            )

            :ok
        end
    end
  end

  # An org block the imported repository brought is another fleet's norm: it would hold paths in the
  # projects of this machine. Dropped in its own commit, on both doors.
  defp drop_foreign_org(scratch) do
    case Declaration.drop_org(scratch) do
      :ok ->
        Faces.commit(scratch, "chore(import): bloc org étranger retiré (.lcars.json)")

      :unchanged ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "ProjectOnboard: a foreign org block in the imported declaration was NOT removed " <>
            "(#{inspect(reason)}) — the human removes it before declaring any org"
        )

        :ok
    end
  end

  defp default_external_url_gate(url, opts) do
    uri = URI.parse(url)

    cond do
      uri.scheme != "https" -> {:error, {:unsupported_forge, {:scheme, uri.scheme}}}
      uri.host in @external_hosts -> :ok
      declared_in_pool?(url, opts) -> :ok
      true -> {:error, {:unsupported_forge, uri.host}}
    end
  end

  # Both sides go through URI.new, which refuses what URI.parse lets by: URI.parse stops reading at
  # the digits of a port, so `https://host:443.elsewhere.example/` would read as `host`.
  defp declared_in_pool?(url, opts) do
    case URI.new(url) do
      {:ok, %URI{host: host, port: port}} when is_binary(host) ->
        {String.downcase(host), port} in declared_authorities(opts)

      _ ->
        false
    end
  end

  # `:forges_dir` is a test seam; the wire adapter builds its opts by name and never forwards it.
  defp declared_authorities(opts) do
    dir =
      Keyword.get_lazy(opts, :forges_dir, fn ->
        Path.join([System.user_home!(), ".lcars", "forges"])
      end)

    case File.ls(dir) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".json"))
        |> Enum.flat_map(&declared_authority(Path.join(dir, &1)))

      {:error, _} ->
        []
    end
  end

  # The format `lcars forge add` writes, whole: an entry missing part of it declares nothing, and
  # neither does a dest_host that is more than an authority (a scheme, a path, an identity).
  defp declared_authority(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, %{"host" => forge, "dest_host" => dest_host, "owner" => owner}}
         when forge in ["github", "gitlab"] and is_binary(dest_host) and is_binary(owner) <-
           Jason.decode(raw),
         {:ok, %URI{host: host, port: port, userinfo: nil, path: nil, query: nil, fragment: nil}}
         when is_binary(host) and host != "" <- URI.new("https://" <> dest_host) do
      [{String.downcase(host), port}]
    else
      _ -> []
    end
  end

  defp require_machine_absent(full_name, dirs) do
    if Enum.any?([dirs.code, dirs.ops, dirs.workshop], &File.exists?/1),
      do: {:error, {:already_on_machine, full_name}},
      else: :ok
  end

  # Scratch is unique within this VM; destination absence probes do not serialize concurrent imports.
  defp external_scratch_dir(name) do
    Path.join(
      System.tmp_dir!(),
      "lcars-import-#{name}-#{:erlang.unique_integer([:positive])}"
    )
  end

  defp clone_external(url, scratch, opts) do
    timeout = Keyword.get(opts, :clone_timeout_ms, 120_000)

    # Shell.git uses ForgeAuth's anti-prompt environment and configured internal-host auth;
    # external authentication depends on inherited credential helpers. Clone error output is
    # returned in bounded form and may contain the URL, despite the success log omitting it.
    case Shell.git(
           ["clone", "--no-recurse-submodules", url, scratch],
           timeout_ms: timeout
         ) do
      {:ok, {_, 0}} ->
        :ok

      {:ok, {out, code}} ->
        {:error, {:external_clone_failed, {code, String.slice(out, 0, 500)}}}

      {:error, reason} ->
        {:error, {:external_clone_failed, reason}}
    end
  end

  # Scan instruction material only, to avoid broad code/README false positives.
  # .gitmodules is not inspected; this clone does not fetch submodules. Any .claude entry
  # (directory or symlink) is refused, even empty; a regular file named .claude is not covered.
  # The walk never follows a link (HarnessMaterial): a foreign repository linking to `/` would
  # otherwise have the host's files read as its own, or loop the scan.
  defp adoption_gate(scratch) do
    case Fleet.HarnessMaterial.find(scratch) do
      {:ok, found} ->
        judge_material(found, scratch)

      {:error, {:walk, path, reason}} ->
        {:error, {:unreadable_material, Path.relative_to(path, scratch), reason}}
    end
  end

  defp judge_material(found, scratch) do
    case for({:claude_dir, path} <- found, do: Path.relative_to(path, scratch)) do
      [] -> scan_claude_mds(found, scratch)
      dirs -> {:error, {:foreign_claude_dir, dirs}}
    end
  end

  defp scan_claude_mds(found, scratch) do
    found
    |> Enum.filter(fn {kind, _} -> kind != :claude_dir end)
    |> Enum.reduce_while(:ok, fn {_kind, path}, :ok -> scan_one_md(path, scratch) end)
  end

  # A symlinked document is refused, never read: its text would come from outside the repository.
  defp scan_one_md(path, scratch) do
    rel = Path.relative_to(path, scratch)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} ->
        case File.read(path) do
          {:ok, content} -> filter_verdict(Fleet.ReceptionFilter.scan(content), rel)
          {:error, reason} -> {:halt, {:error, {:unreadable_material, rel, reason}}}
        end

      {:ok, %File.Stat{type: type}} ->
        {:halt, {:error, {:unreadable_material, rel, {:not_a_file, type}}}}

      {:error, reason} ->
        {:halt, {:error, {:unreadable_material, rel, reason}}}
    end
  end

  defp filter_verdict(:clean, _rel), do: {:cont, :ok}

  defp filter_verdict({:match, label, _excerpt}, rel),
    do: {:halt, {:error, {:hostile_material, label, rel}}}

  defp rename_to_main(scratch, head) do
    case Shell.git(["-C", scratch, "branch", "-m", head, "main"], env: []) do
      {:ok, {_, 0}} -> :ok
      {:ok, {out, code}} -> {:error, {:branch_rename_failed, {code, String.slice(out, 0, 300)}}}
      {:error, reason} -> {:error, {:branch_rename_failed, reason}}
    end
  end

  # If default differs from main but origin/main exists, let the operator resolve the ambiguity.
  defp normalize_default_branch(scratch) do
    with {:ok, {head_out, 0}} <-
           Shell.git(["-C", scratch, "symbolic-ref", "--short", "HEAD"],
             env: []
           ),
         {:ok, {remotes_out, 0}} <-
           Shell.git(
             ["-C", scratch, "branch", "-r", "--format=%(refname:short)"],
             env: []
           ) do
      head = String.trim(head_out)
      remote_main? = "origin/main" in String.split(remotes_out, "\n", trim: true)

      cond do
        head == "main" -> :ok
        remote_main? -> {:error, {:branch_collision, {head, "main"}}}
        true -> rename_to_main(scratch, head)
      end
    else
      other -> {:error, {:default_branch_unreadable, other}}
    end
  end

  # Delete the newly created repo directly: an empty repo can look absent to a default-branch probe.
  # Cleanup failures are logged; the caller still receives the original finish error.
  defp compensate_external(full_name, dirs, reason, opts) do
    forge =
      case Repo.repo_mod(opts).delete_repo(full_name, Repo.fc_opts(opts)) do
        :ok -> :deleted
        {:error, e} -> {:delete_failed, e}
      end

    Logger.warning(
      "ProjectOnboard: import_external #{full_name} FAILED (#{inspect(reason)}) — compensated: " <>
        "forge #{inspect(forge)}, project_dir #{inspect(Faces.compensate_dir(dirs.code))}, " <>
        "work_dir #{inspect(Faces.compensate_dir(dirs.ops))}, " <>
        "doc_dir #{inspect(Faces.compensate_dir(dirs.workshop))} (a clean retry is possible)"
    )
  end
end
