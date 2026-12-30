defmodule Fleet.Project.Declaration do
  @moduledoc """
  Reads and writes the project declaration named by Layout.project_declaration_file/0.
  Card choice represents the human's criticality decision; this module records
  caller-supplied choices and attribution, without verifying who made them.
  No card choice writes an undeclared record using the delegation default.

  Explicit nonempty card names must be listed, loadable and project-scoped in the
  selected catalogue. Ticket-scoped workshop cards cannot become project defaults.
  max_fan is project-wide throughput, not a per-card setting; omission preserves
  runtime default resolution rather than freezing today's fleet limit in the file.

  Read paths deliberately skip whole-schema validation for legacy declarations.
  pipeline_default/2 accepts any binary card value without loading it, including
  an empty string; subsequent consumers decide whether the card can run.

  The doc bound (doc_bound/2) is the declaration's when it carries one, else the
  default its catalogue declares — taken whole, never merged with the project's. A
  declared but invalid bound, or an unreadable declaration, does not fall back on
  that default: it refuses the doc card with its cause.
  """

  require Logger

  alias Fleet.Layout
  alias Fleet.Project.Roles
  alias Fleet.Workflow.{DocBound, Loader}

  # Layout shares this name with DeliverableGate across domain boundaries.
  # The .json suffix distinguishes the tool's config file from .lcars state directories.
  @file_name Layout.project_declaration_file()

  # The declaration schema lives in the cap_profile canon (data, not a module frontier —
  # priv paths carry no boundary edge).
  @schema_rel Path.join(["cap_profile", "schema", "declaration.json"])

  @doc """
  Composes a declaration, checks any explicit nonempty :workflow_map, validates
  its schema and replaces the destination through a sibling .tmp file.
  The project directory must already exist; concurrent writers share the temp name.

  Options include :repo for catalogue selection, :workflow_maps_root for explicit
  disk reads, :justification, :onboarded_by, integer :max_fan (schema range 1..15), :upstream,
  :org_block (a meta-project's org block, carried as the human wrote it — Fleet.Project.Org reads
  it; not `:org`, which onboarding passes for the forge org) and :doc_bound (the project's doc
  bound, a map carried as the human wrote it — `doc_bound/2` reads it).
  Non-integer max_fan is omitted. Returns validation/file errors; configuration or
  composition exceptions are not universally rescued.
  """
  @spec write(Path.t(), keyword()) :: :ok | {:error, term()}
  def write(proj_dir, opts) when is_binary(proj_dir) and is_list(opts) do
    declaration = compose(opts)

    with :ok <- refute_unloadable_card(Keyword.get(opts, :repo), opts),
         :ok <- validate(declaration) do
      atomic_write(
        Path.join(proj_dir, @file_name),
        Jason.encode!(declaration, pretty: true) <> "\n"
      )
    end
  end

  @doc """
  Checks a nonempty binary :workflow_map with declarable_card/3.
  Missing, empty or non-binary options skip this preflight; write/2 still validates
  the composed declaration. Creation verbs can use it before creating a repo.
  """
  @spec refute_unloadable_card(String.t() | nil, keyword()) :: :ok | {:error, term()}
  def refute_unloadable_card(repo, opts) when is_list(opts) do
    case Keyword.get(opts, :workflow_map) do
      name when is_binary(name) and name != "" -> declarable_card(name, repo, opts)
      _ -> :ok
    end
  end

  @doc """
  Requires the named card to appear in Loader.canon_names/1 and load with scope project.
  Presence selects the load/error path; absence reports unknown_card or names other
  catalogues carrying it. Enumeration and loading are separate reads and can race.

  Explicit workflow_maps_root takes precedence, otherwise use the repo's catalogue
  options. No repo falls back to loader defaults. Exceptions during loading become
  card_load_failed with their original message; enumeration errors are not rescued.
  """
  @spec declarable_card(String.t(), String.t() | nil, keyword()) :: :ok | {:error, term()}
  def declarable_card(name, repo, opts \\ []) when is_binary(name) do
    lopts = loader_opts(repo, opts)

    # Test membership explicitly so load failures do not all become unknown_card.
    # Disk enumeration can include invalid slug filenames; loading then reports its error.
    if name in Loader.canon_names(lopts) do
      load_declared(name, lopts)
    else
      refuse_absent(name, repo, lopts)
    end
  end

  # Preserve load failure details for onboarding preflight; membership is not a schema check.
  defp load_declared(name, lopts) do
    case Loader.load!(name, lopts) do
      %{"scope" => "project"} ->
        :ok

      %{"scope" => scope} ->
        {:error, {:card_not_project_scoped, name, scope}}
    end
  rescue
    e ->
      Logger.error(
        "ProjectDeclaration: card #{inspect(name)} IS declared by the catalogue but FAILED TO LOAD — " <>
          "#{inspect(e.__struct__)}: #{Exception.message(e)} (looked in #{inspect(lopts)})"
      )

      {:error, {:card_load_failed, name, Exception.message(e)}}
  end

  # Absence from this catalogue can still mean the caller selected the wrong catalogue.
  defp refuse_absent(name, repo, lopts) do
    # Name alternative catalogues without silently choosing a different project org.
    elsewhere = carriers_of(name, repo)

    Logger.warning(
      "ProjectDeclaration: card #{inspect(name)} is not declarable by a project — REFUSED " <>
        "(available: #{Enum.join(Loader.canon_names(lopts), ", ")})" <>
        case elsewhere do
          [] ->
            ""

          cats ->
            " — it EXISTS in #{Enum.join(cats, ", ")}: pass `catalogue`, the project's org is fixed for life"
        end
    )

    case elsewhere do
      [] -> {:error, {:unknown_card, name}}
      cats -> {:error, {:card_in_another_catalogue, name, cats}}
    end
  end

  # Reuse Loader's offer enumeration and exclude the project's own catalogue.
  defp carriers_of(name, repo) do
    mine =
      case Loader.card_root_for_repo(repo) do
        nil ->
          nil

        dir ->
          Enum.find_value(
            Loader.card_scopes(),
            &if(&1.dir == dir, do: &1.catalogue)
          )
      end

    Loader.catalogues_carrying(name) -- [mine]
  end

  # Match reader selection: explicit disk-root key, else project catalogue.
  defp loader_opts(repo, opts) do
    case Keyword.take(opts, [:workflow_maps_root]) do
      [] -> Loader.card_opts_for_repo(repo)
      given -> given
    end
  end

  # Rename replaces the destination; fixed temp names require serialized writers.
  defp atomic_write(path, content) do
    tmp = path <> ".tmp"

    with :ok <- File.write(tmp, content),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, _} = err ->
        _ = File.rm(tmp)
        err
    end
  end

  @doc """
  Reads the binary pipeline_default field without whole-schema validation.
  A missing file silently uses the delegation default. Returned read/JSON/field
  errors log, attempt an incident and use that default. Some decoded non-map shapes
  raise during field access; this function has no outer rescue.
  """
  @spec pipeline_default(String.t(), keyword()) :: String.t()
  def pipeline_default(repo, opts \\ []) when is_binary(repo) do
    root = Keyword.get(opts, :code_root, Layout.code_root())
    path = Path.join([root, Layout.project_name(repo), @file_name])

    # Retired schema keys must not discard an otherwise named legacy card.
    with {:ok, raw} <- File.read(path),
         {:ok, declaration} <- Jason.decode(raw),
         true <- is_binary(declaration["pipeline_default"]) do
      declaration["pipeline_default"]
    else
      {:error, :enoent} ->
        Roles.delegation_workflow_map(opts)

      other ->
        Logger.warning(
          "ProjectDeclaration: #{path} unreadable/invalid (#{inspect(other)}) — " <>
            "falling back to the delegation default card (re-declare to repair)"
        )

        incident =
          Keyword.get(opts, :incident_fun, &Fleet.Project.Incidents.emit/4)

        _ =
          try do
            incident.("declaration", repo, :declaration_invalid,
              reason_detail: "#{path}: #{inspect(other)}"
            )
          catch
            kind, why ->
              Logger.warning(
                "ProjectDeclaration: fallback incident NOT recorded (#{inspect(kind)}: #{inspect(why)})"
              )
          end

        Roles.delegation_workflow_map(opts)
    end
  end

  @doc """
  Reads an integer max_fan, or nil for missing/unreadable/invalid data.
  It does not enforce positivity or the schema ceiling on existing files, despite
  the narrower spec. Admission owns default resolution and clamping. This reader
  stays quiet to avoid a second incident for a file whose card read already reports one.
  """
  @spec declared_max_fan(String.t(), keyword()) :: pos_integer() | nil
  def declared_max_fan(repo, opts \\ []) when is_binary(repo) do
    root = Keyword.get(opts, :code_root, Layout.code_root())
    path = Path.join([root, Layout.project_name(repo), @file_name])

    with {:ok, raw} <- File.read(path),
         {:ok, %{"max_fan" => n}} when is_integer(n) <- Jason.decode(raw) do
      n
    else
      _ -> nil
    end
  end

  @doc """
  The project's DOC BOUND (`Fleet.Workflow.DocBound`): the one its `.lcars.json` declares under the
  code root (`:code_root`, default `Fleet.Layout.code_root/0`) — the declaration as `main` has it,
  which no delivery can change — or else the DEFAULT its catalogue declares (`doc_bound` in
  `catalogue.yaml`, `Fleet.Catalogue.doc_bound/1`).

  The catalogue is the one the repository's owner names (`Fleet.Catalogue.root_for_repo/1`), the
  default catalogue otherwise — the same fallback as the project's card (`pipeline_default/2`), so
  a project outside every catalogue org, lcars-fleet among them, takes the default catalogue's
  bound. Option `:catalogue_root` names it explicitly.

  - A declared `doc_bound` REPLACES the catalogue's whole: nothing is merged key by key.
  - No key, or no `.lcars.json` at all: the catalogue's bound, judged by the same rules
    (`{:error, {:catalogue_invalid, why}}`, `{:error, {:catalogue_unreadable, why}}`); a catalogue
    that declares none gives today's `:absent` and `:no_declaration`.
  - A declared bound that is invalid (`{:invalid, why}`), or a declaration that cannot be read
    (`{:unreadable, why}`), NEVER falls back on the catalogue's: the declaration says something
    the machine cannot read, and a default taken in its place would be a bound nobody chose.

  Every error means no doc card for this project.
  """
  @spec doc_bound(String.t(), keyword()) ::
          {:ok, Fleet.Workflow.DocBound.t()}
          | {:error,
             :absent
             | :no_declaration
             | {:invalid, String.t()}
             | {:unreadable, term()}
             | {:catalogue_invalid, String.t()}
             | {:catalogue_unreadable, term()}}
  def doc_bound(repo, opts \\ []) when is_binary(repo) do
    root = Keyword.get(opts, :code_root, Layout.code_root())
    path = Path.join([root, Layout.project_name(repo), @file_name])

    with {:read, {:ok, raw}} <- {:read, File.read(path)},
         {:decode, {:ok, %{} = declaration}} <- {:decode, Jason.decode(raw)},
         {:key, {:ok, block}} <- {:key, Map.fetch(declaration, DocBound.key())} do
      case DocBound.parse(block) do
        {:ok, bound} -> {:ok, bound}
        {:error, why} -> {:error, {:invalid, why}}
      end
    else
      {:read, {:error, :enoent}} -> catalogue_doc_bound(repo, opts, :no_declaration)
      {:read, {:error, why}} -> {:error, {:unreadable, why}}
      {:decode, {:ok, _not_a_map}} -> {:error, {:unreadable, :not_a_map}}
      {:decode, {:error, _}} -> {:error, {:unreadable, :invalid_json}}
      {:key, :error} -> catalogue_doc_bound(repo, opts, :absent)
    end
  end

  # The catalogue's default, whole; `none` is what the project's side said when it has none either.
  defp catalogue_doc_bound(repo, opts, none) do
    root =
      Keyword.get_lazy(opts, :catalogue_root, fn ->
        Fleet.Catalogue.root_for_repo(repo) || Fleet.Catalogue.root()
      end)

    case Fleet.Catalogue.doc_bound(root) do
      :none ->
        {:error, none}

      {:ok, block} ->
        case DocBound.parse(block) do
          {:ok, bound} -> {:ok, bound}
          {:error, why} -> {:error, {:catalogue_invalid, why}}
        end

      {:error, why} ->
        {:error, {:catalogue_unreadable, why}}
    end
  end

  defp compose(opts) do
    justification = Keyword.get(opts, :justification)
    card = Keyword.get(opts, :workflow_map)

    # Naming a card IS the declaration (crit_quarantine): there is no separate level. A write with
    # no card is an undeclared project — recorded honestly, running on the delegation default.
    declared? = is_binary(card)

    onboarded_by = Keyword.get(opts, :onboarded_by) || "unknown"

    base = %{
      "_schema" => "lcars/declaration",
      "declared_at" => Date.to_iso8601(Date.utc_today()),
      "declared_by" => if(declared?, do: onboarded_by, else: "system-default"),
      "justification" => justification || default_justification(card),
      "pipeline_default" => card || Roles.delegation_workflow_map(opts)
    }

    base
    # Omit an unspecified limit so future fleet defaults can still apply.
    |> put_given("max_fan", Keyword.get(opts, :max_fan), &is_integer/1)
    |> put_given("upstream", Keyword.get(opts, :upstream), &is_binary/1)
    # The org block is the human's: carried as it is, validated with the rest.
    |> put_given("org", Keyword.get(opts, :org_block), &is_map/1)
    # The doc bound is the human's too: carried as written, validated with the rest.
    |> put_given(DocBound.key(), Keyword.get(opts, :doc_bound), &is_map/1)
  end

  defp put_given(declaration, key, value, given?) do
    if given?.(value), do: Map.put(declaration, key, value), else: declaration
  end

  @doc """
  The import's source URL as the declaration keeps it: `https://host/owner/name`, without the
  credentials a clone URL may carry (`https://<token>@github.com/...`), its query, fragment, trailing
  slash or `.git`. `:error` for anything that is not such a URL — never a guess.
  """
  @spec upstream_url(String.t()) :: {:ok, String.t()} | :error
  def upstream_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host, port: port, path: path}
      when is_binary(host) and host != "" and is_binary(path) ->
        clean = path |> String.trim("/") |> String.replace_suffix(".git", "")
        # A self-hosted forge on another port keeps it: it is part of where the pool finds it.
        authority = String.downcase(host) <> if(port in [nil, 443], do: "", else: ":#{port}")

        if Regex.match?(~r{\A[^/\s]+(/[^/\s]+)+\z}, clean),
          do: {:ok, "https://" <> authority <> "/" <> clean},
          else: :error

      _ ->
        :error
    end
  end

  @doc """
  Removes an `org` block the declaration carries — one an imported repository BROUGHT: another
  fleet's norm, which would hold paths in the projects of this machine once the import is an org's
  site (`Fleet.Project.Org`). What an org holds is declared by this machine's human.
  `:unchanged` when there is none, or when the declaration does not read as a map.
  """
  @spec drop_org(Path.t()) :: :ok | :unchanged | {:error, term()}
  def drop_org(proj_dir) when is_binary(proj_dir) do
    path = Path.join(proj_dir, @file_name)

    with {:ok, raw} <- File.read(path),
         {:ok, %{"org" => _} = declaration} <- Jason.decode(raw) do
      atomic_write(path, Jason.encode!(Map.delete(declaration, "org"), pretty: true) <> "\n")
    else
      {:error, reason} when is_atom(reason) and reason != :enoent -> {:error, reason}
      _ -> :unchanged
    end
  end

  @doc """
  Removes an `upstream` the declaration carries — one an imported repository BROUGHT, on a door
  that has no external source to record (a personal-space deposit). `:unchanged` when there is
  none, or when the declaration does not read as a map (left as it is, like at any import).
  """
  @spec drop_upstream(Path.t()) :: :ok | :unchanged | {:error, term()}
  def drop_upstream(proj_dir) when is_binary(proj_dir) do
    path = Path.join(proj_dir, @file_name)

    with {:ok, raw} <- File.read(path),
         {:ok, %{"upstream" => _} = declaration} <- Jason.decode(raw) do
      atomic_write(path, Jason.encode!(Map.delete(declaration, "upstream"), pretty: true) <> "\n")
    else
      {:error, reason} when is_atom(reason) and reason != :enoent -> {:error, reason}
      _ -> :unchanged
    end
  end

  @doc """
  Records `upstream` (an `upstream_url/1` result) in the project's EXISTING declaration — an
  imported repository that already carried one keeps it, plus this fact. The rest of the
  declaration is kept as it is, unvalidated, like any existing declaration at import; one that does
  not read as a map is left alone and the refusal said.
  """
  @spec put_upstream(Path.t(), String.t()) :: :ok | :unchanged | {:error, term()}
  def put_upstream(proj_dir, url) when is_binary(proj_dir) and is_binary(url),
    do: put_key(proj_dir, "upstream", url)

  @doc """
  Records the human's `org` block (`Fleet.Project.Org`: `%{}`, or `%{"owns" => paths}` already
  judged by `Org.owned/1`) in the project's EXISTING declaration, the rest kept as it is, like
  `put_upstream/2`. Written by the console verb `lcars project org` alone (the human's, or the fleet operator's on
  the human's word), never by an import or a delivery.
  """
  @spec put_org(Path.t(), map()) :: :ok | :unchanged | {:error, term()}
  def put_org(proj_dir, block) when is_binary(proj_dir) and is_map(block),
    do: put_key(proj_dir, "org", block)

  defp put_key(proj_dir, key, value) do
    path = Path.join(proj_dir, @file_name)

    with {:ok, raw} <- File.read(path),
         {:ok, %{} = declaration} <- Jason.decode(raw) do
      if Map.get(declaration, key) == value,
        do: :unchanged,
        else:
          atomic_write(
            path,
            Jason.encode!(Map.put(declaration, key, value), pretty: true) <> "\n"
          )
    else
      {:ok, _not_a_map} -> {:error, {:declaration_not_a_map, path}}
      {:error, %Jason.DecodeError{}} -> {:error, {:declaration_unreadable, path}}
      {:error, _} = err -> err
    end
  end

  defp default_justification(card) do
    if is_binary(card) do
      "Carte choisie explicitement par l'humain : #{card}."
    else
      "NON DÉCLARÉ — défaut système : l'humain n'a pas choisi de carte " <>
        "(on ne sait pas, donc on juge)."
    end
  end

  defp validate(declaration) do
    case ExJsonSchema.Validator.validate(schema(), declaration) do
      :ok -> :ok
      {:error, errors} -> {:error, {:invalid_declaration, errors}}
    end
  end

  defp schema do
    path = Path.join([to_string(:code.priv_dir(:lcars_fleet)), @schema_rel])
    Fleet.SchemaCache.resolve_json_schema!({__MODULE__, :schema, path}, path)
  end
end
