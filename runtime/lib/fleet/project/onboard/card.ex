defmodule Fleet.Project.Onboard.Card do
  @moduledoc """
  Revises project declarations (the card; the upstream of a project imported before the import
  wrote it; the human's `org` block of a meta-project) and resets CI templates through temporary main clones. Every operation lifts
  direct-push protection, pushes, then attempts canonical protection restoration. These steps are
  not transactional; exceptions can bypass restoration.
  """

  alias Fleet.Project.Declaration
  alias Fleet.Project.GitOps
  alias Fleet.Project.Onboard
  alias Fleet.Project.Onboard.Faces
  alias Fleet.Project.Onboard.Repo
  alias Fleet.Project.Onboard.Scaffold
  alias Fleet.Project.Org
  alias Fleet.Project.Roles

  require Logger

  @doc """
  Replaces CI files on main with the shipped templates, requiring a nonempty justification.

  This repairs workflows that cannot satisfy main's required CI status; templates do not
  guarantee a passing run. Unlike adoption's add-missing operation, existing files are replaced.
  Existing PR branches and the local showcase are not updated.

  CI stance comes from options/the explicitly supplied workflow map, otherwise required.
  The justification is checked but not recorded; `:reset_by` is not consumed.
  A landed push returns `:reset` with the protection restoration outcome as a string;
  an unchanged clone returns `:unchanged`.
  """
  @spec reset_ci_rail(String.t(), keyword()) ::
          {:ok, Onboard.reset_ci_result()} | {:error, term()}
  def reset_ci_rail(full_name, opts \\ []) when is_binary(full_name) do
    name = Fleet.Layout.project_name(full_name)
    proj_dir = Path.join(Faces.code_root(opts), name)

    with :ok <- Onboard.require_on_machine(full_name, proj_dir),
         :ok <- require_justification(opts),
         {:ok, url} <- Repo.repo_url(full_name, opts) do
      scratch = scratch_dir(name)

      try do
        with :ok <- Faces.clone_main(url, scratch),
             {:ok, files} <-
               Scaffold.reset_ci_workflows(scratch, name, Onboard.with_ci_stance(full_name, opts)),
             {:ok, :changed} <- revision_changed(scratch) do
          publish_ci_rail(full_name, scratch, files, opts)
        else
          {:ok, :unchanged} ->
            {:ok, %{repo: full_name, outcome: :unchanged, files: []}}

          {:error, _} = err ->
            err
        end
      after
        _ = File.rm_rf(scratch)
      end
    end
  end

  defp publish_ci_rail(full_name, scratch, files, opts) do
    msg = "ci(reset): rail CI remis a l'etat livre (#{Enum.join(files, ", ")})"

    with :ok <- Faces.commit(scratch, msg),
         :ok <- lift_protection(full_name, opts) do
      case Faces.push(scratch, "main", false) do
        :ok ->
          protection = restore_protection(full_name, opts)

          Logger.info(
            "ProjectOnboard: #{full_name} rail CI remis a l'etat livre — #{Enum.join(files, ", ")}"
          )

          {:ok,
           %{repo: full_name, outcome: :reset, files: files, protection: to_string(protection)}}

        {:error, reason} ->
          _ = restore_protection(full_name, opts)
          {:error, {:ci_rail_push_failed, reason}}
      end
    end
  end

  @doc """
  Revises a project card, requiring a loadable workflow map and nonempty justification.

  Writes and commits in a disposable clone. What the revision carries (max_fan, upstream, the org
  block) comes from main, the clone — never from the local face, which may lag it and would drop
  what main gained since; the previous card, named in the commit, from the local declaration. After pushing, showcase sync is best-effort,
  then protection is rebuilt from local state; failed sync can leave the old jury in that rule.
  Existing issues retain their recorded route.

  Push errors attempt protection restoration and return an error. After a successful push,
  restoration failure is reported in the successful result. An identical declaration returns
  `:unchanged`; the recorded revision date can make a later-day repeat differ.
  """
  @spec revise_card(String.t(), keyword()) :: {:ok, Onboard.revise_result()} | {:error, term()}
  def revise_card(full_name, opts \\ []) when is_binary(full_name) do
    name = Fleet.Layout.project_name(full_name)
    proj_dir = Path.join(Faces.code_root(opts), name)
    card = Keyword.get(opts, :workflow_map)

    with :ok <- Onboard.require_on_machine(full_name, proj_dir),
         :ok <- require_justification(opts),
         :ok <- require_loadable_card(card, full_name, opts),
         {:ok, url} <- Repo.repo_url(full_name, opts) do
      previous = declared_card(proj_dir)
      scratch = scratch_dir(name)

      try do
        with :ok <- Faces.clone_main(url, scratch),
             :ok <-
               Onboard.write_declaration(
                 scratch,
                 full_name,
                 revision_write_opts(opts, current_declaration(scratch))
               ),
             {:ok, :changed} <- revision_changed(scratch) do
          publish_revision(full_name, scratch, card, previous, opts)
        else
          {:ok, :unchanged} ->
            {:ok, %{repo: full_name, card: card, previous_card: previous, outcome: :unchanged}}

          {:error, _} = err ->
            err
        end
      after
        _ = File.rm_rf(scratch)
      end
    end
  end

  @doc """
  Records `url` as the UPSTREAM of `full_name` in its declaration on main — where the project
  comes from and goes back to (`Declaration.upstream_url/1`): a project imported
  before the import wrote it remembers it again, through the same rail as a card revision.

  `{:ok, :unchanged}` when the declaration already says so; `{:ok, %{outcome: :recorded,
  protection: :restored | :restore_failed}}` once main says it (the local code face is then aligned
  on main, as after a merge); `{:error, {:upstream_differs, recorded}}` when it names another —
  replaced only with `replace: true`, the human's gesture (`lcars project upstream --remplacer`).
  `{:error, :upstream_invalid}` for a URL the declaration does not admit.
  """
  @spec record_upstream(String.t(), String.t(), keyword()) ::
          {:ok, :unchanged | %{outcome: :recorded, protection: :restored | :restore_failed}}
          | {:error, term()}
  def record_upstream(full_name, url, opts \\ []) when is_binary(full_name) and is_binary(url) do
    proj_dir = Path.join(Faces.code_root(opts), Fleet.Layout.project_name(full_name))

    with {:ok, url} <- valid_upstream(url),
         :ok <- Onboard.require_on_machine(full_name, proj_dir),
         :ok <- same_or_none(current_declaration(proj_dir), url, opts),
         {:ok, repo_url} <- Repo.repo_url(full_name, opts) do
      scratch = scratch_dir(Fleet.Layout.project_name(full_name))

      try do
        with :ok <- Faces.clone_main(repo_url, scratch),
             :ok <- same_or_none(current_declaration(scratch), url, opts),
             :ok <- Declaration.put_upstream(scratch, url) do
          publish_upstream(full_name, scratch, url, opts)
        else
          :unchanged -> {:ok, :unchanged}
          {:error, _} = err -> err
        end
      after
        _ = File.rm_rf(scratch)
      end
    else
      :unchanged -> {:ok, :unchanged}
      {:error, _} = err -> err
    end
  end

  defp valid_upstream(url) do
    case Declaration.upstream_url(url) do
      {:ok, url} -> {:ok, url}
      :error -> {:error, :upstream_invalid}
    end
  end

  # The local face may lag main: both are read, the local one before any clone.
  defp same_or_none(%{"upstream" => url}, url, _opts), do: :unchanged

  defp same_or_none(%{"upstream" => other}, _url, opts) when is_binary(other) do
    if Keyword.get(opts, :replace) == true, do: :ok, else: {:error, {:upstream_differs, other}}
  end

  defp same_or_none(_declaration, _url, _opts), do: :ok

  defp publish_upstream(full_name, scratch, url, opts),
    do:
      publish_declaration(
        full_name,
        scratch,
        "chore(declaration): amont du projet, #{url} (.lcars.json)",
        :upstream_push_failed,
        opts
      )

  # A declaration written in the clone reaches main through the card's rail: protection lifted,
  # pushed, restored; the local code face then aligned on main, as after a merge.
  defp publish_declaration(full_name, scratch, msg, push_failed, opts) do
    with :ok <- Faces.commit(scratch, msg),
         :ok <- lift_protection(full_name, opts) do
      case Faces.push(scratch, "main", false) do
        :ok ->
          protection = restore_protection(full_name, opts)
          sync_showcase(full_name, opts)
          {:ok, %{outcome: :recorded, protection: protection}}

        {:error, reason} ->
          _ = restore_protection(full_name, opts)
          {:error, {push_failed, reason}}
      end
    end
  end

  @doc """
  The console gesture (`lcars project org`) that makes `full_name` the META-PROJECT of its GitHub
  org (`Fleet.Project.Org`): writes the `org` block in its declaration on main — `%{}`, or the
  paths the org holds in its members (`owns`, judged by `Org.owned/1`). The human's norm: typed by
  the human, or by the fleet operator on the human's word; no project's agent writes it — a card
  revision only carries it, an import drops the one a repository brought, a delivery that touches
  the declaration is refused.

  Only the project whose upstream (on main) is its org's site, `https://github.com/<org>/<org>.github.io`,
  may lead it: `{:error, {:not_an_org_site, upstream | nil}}` otherwise. A block already written
  and different is replaced only with `replace: true` (`lcars project org --remplacer`):
  `{:error, {:org_differs, recorded}}`. `{:ok, %{outcome: :recorded, org: org, owns: owns,
  protection: _}}` once main says it, `{:ok, :unchanged}` when it already did. Inert while
  `:project_org_enabled` is off, like every reader of the block.
  """
  @spec record_org(String.t(), [String.t()], keyword()) ::
          {:ok, :unchanged | map()} | {:error, term()}
  def record_org(full_name, owns, opts \\ []) when is_binary(full_name) and is_list(owns) do
    with {:ok, owns} <- Org.owned(%{"owns" => owns}) do
      block = if owns == [], do: %{}, else: %{"owns" => owns}

      on_main(full_name, opts, &write_org(full_name, &1, &2, block, opts))
    end
  end

  defp write_org(full_name, scratch, declaration, block, opts) do
    with {:ok, org} <- require_site(declaration),
         :ok <- same_org_or_none(declaration, block, opts),
         :ok <- Declaration.put_org(scratch, block),
         {:ok, done} <-
           publish_declaration(
             full_name,
             scratch,
             "chore(declaration): #{full_name} mène l'org #{org} (.lcars.json)",
             :org_push_failed,
             opts
           ) do
      {:ok, Map.merge(done, %{org: org, owns: Map.get(block, "owns", [])})}
    end
  end

  @doc """
  The reverse gesture: removes the `org` block from the declaration of `full_name` on main — the
  project leads no org any more; its members are members of none (`Fleet.Project.Org`).
  `{:ok, :unchanged}` when there was none; otherwise as `record_org/3`.
  """
  @spec retire_org(String.t(), keyword()) :: {:ok, :unchanged | map()} | {:error, term()}
  def retire_org(full_name, opts \\ []) when is_binary(full_name) do
    on_main(full_name, opts, fn scratch, _declaration ->
      with :ok <- Declaration.drop_org(scratch) do
        publish_declaration(
          full_name,
          scratch,
          "chore(declaration): #{full_name} ne mène plus d'org (.lcars.json)",
          :org_push_failed,
          opts
        )
      end
    end)
  end

  # Main's declaration, read in a disposable clone, handed to `write`: main is the authority, the
  # local face may lag it. `:unchanged` from `write` is `{:ok, :unchanged}`.
  defp on_main(full_name, opts, write) do
    proj_dir = Path.join(Faces.code_root(opts), Fleet.Layout.project_name(full_name))

    with :ok <- Onboard.require_on_machine(full_name, proj_dir),
         {:ok, repo_url} <- Repo.repo_url(full_name, opts) do
      scratch = scratch_dir(Fleet.Layout.project_name(full_name))

      try do
        with :ok <- Faces.clone_main(repo_url, scratch),
             {:ok, declaration} <- main_declaration(scratch) do
          case write.(scratch, declaration) do
            :unchanged -> {:ok, :unchanged}
            other -> other
          end
        end
      after
        _ = File.rm_rf(scratch)
      end
    end
  end

  defp main_declaration(scratch) do
    path = Path.join(scratch, Fleet.Layout.project_declaration_file())

    with {:ok, raw} <- File.read(path),
         {:ok, %{} = declaration} <- Jason.decode(raw) do
      {:ok, declaration}
    else
      {:error, :enoent} -> {:error, :declaration_absent}
      _ -> {:error, :declaration_unreadable}
    end
  end

  defp require_site(declaration) do
    upstream = Map.get(declaration, "upstream")

    case Org.site_org(upstream) do
      {:ok, org} -> {:ok, org}
      :error -> {:error, {:not_an_org_site, upstream}}
    end
  end

  defp same_org_or_none(%{"org" => block}, block, _opts), do: :unchanged

  defp same_org_or_none(%{"org" => other}, _block, opts) do
    if Keyword.get(opts, :replace) == true, do: :ok, else: {:error, {:org_differs, other}}
  end

  defp same_org_or_none(_declaration, _block, _opts), do: :ok

  @doc """
  Runs `record_upstream/3` from a release eval, prints its result and halts.

      bin/lcars_fleet eval 'Fleet.Project.Onboard.eval_record_upstream("fleet/basilisk", "https://github.com/zUrp-Astronomics/basilisk", false)'

  Starts the forge HTTP pool without booting a second fleet. Exit codes: 0 recorded or already
  so, 1 a named refusal (another upstream recorded, an invalid URL, a project not on this
  machine), 2 another error.
  """
  @spec eval_record_upstream(String.t(), String.t(), boolean()) :: no_return()
  def eval_record_upstream(full_name, url, replace)
      when is_binary(full_name) and is_binary(url) and is_boolean(replace) do
    # Release eval: no fleet booted — the HTTP pool, and the face aligner the write ends with.
    {:ok, _sup} =
      Supervisor.start_link([Fleet.Forge.finch_spec(), Fleet.Project.WorktreeSync],
        strategy: :one_for_one
      )

    Fleet.ReleaseDoor.claim_stdout!()

    full_name |> record_upstream(url, replace: replace) |> told(full_name, url) |> System.halt()
  end

  # What the eval says, and its exit code: 0 written or already so, 1 a named refusal (or main left
  # unprotected), 2 another error.
  defp told({:ok, %{outcome: :recorded, protection: :restored}}, full_name, url) do
    IO.puts("AMONT #{full_name} -> #{url} : écrit dans sa déclaration")
    0
  end

  defp told({:ok, %{outcome: :recorded, protection: :restore_failed}}, full_name, url) do
    IO.puts("AMONT #{full_name} -> #{url} : écrit dans sa déclaration")

    IO.puts(
      :stderr,
      "ATTENTION : la protection de main n'a pas été rétablie — la passe périodique la " <>
        "reconverge ; « #{full_name} » reste poussable directement d'ici là"
    )

    1
  end

  defp told({:ok, :unchanged}, full_name, url) do
    IO.puts("DEJA #{full_name} -> #{url}")
    0
  end

  defp told({:error, {:upstream_differs, recorded}}, full_name, _url) do
    IO.puts(
      :stderr,
      "REFUSE : la déclaration de #{full_name} nomme déjà un autre amont, #{recorded} — " <>
        "rien n'est écrasé ; le remplacer : lcars project upstream #{full_name} <url> --remplacer"
    )

    1
  end

  defp told({:error, :upstream_invalid}, _full_name, url) do
    IO.puts(:stderr, "REFUSE : #{inspect(url)} n'est pas un amont https://<hôte>/<owner>/<nom>")
    1
  end

  defp told({:error, {:not_on_machine, _} = reason}, _full_name, _url) do
    IO.puts(:stderr, "REFUSE : #{inspect(reason)}")
    1
  end

  defp told({:error, reason}, _full_name, _url) do
    IO.puts(:stderr, "ECHEC : #{inspect(reason)}")
    2
  end

  @doc """
  Runs `record_org/3` (`mode` `"record"` or `"replace"`, `owns` one path per line) or
  `retire_org/2` (`"retire"`) from a release eval, prints its result and halts.

      bin/lcars_fleet eval 'Fleet.Project.Onboard.eval_record_org("fleet/site", "LICENSE", "record")'

  Exit codes as `eval_record_upstream/3`: 0 written or already so, 1 a named refusal (or main left
  unprotected), 2 another error.
  """
  @spec eval_record_org(String.t(), String.t(), String.t()) :: no_return()
  def eval_record_org(full_name, owns, mode)
      when is_binary(full_name) and is_binary(owns) and is_binary(mode) do
    {:ok, _sup} =
      Supervisor.start_link([Fleet.Forge.finch_spec(), Fleet.Project.WorktreeSync],
        strategy: :one_for_one
      )

    Fleet.ReleaseDoor.claim_stdout!()

    full_name
    |> org_gesture(String.split(owns, "\n", trim: true), mode)
    |> told_org(full_name)
    |> System.halt()
  end

  defp org_gesture(full_name, _owns, "retire"), do: retire_org(full_name)
  defp org_gesture(full_name, owns, "replace"), do: record_org(full_name, owns, replace: true)
  defp org_gesture(full_name, owns, "record"), do: record_org(full_name, owns)
  defp org_gesture(_full_name, _owns, mode), do: {:error, {:unknown_mode, mode}}

  defp told_org({:ok, %{outcome: :recorded, org: org, owns: owns} = done}, full_name) do
    IO.puts("ORG #{org} : sa charte est portée par #{full_name} — #{owned_said(owns)}")

    IO.puts(
      "  Lu dès que LCARS_ORG=1 est posé dans fleet.env ; starfleet mène l'org " <>
        "(`org_list` pour la voir)."
    )

    protection_told(done, full_name)
  end

  defp told_org({:ok, %{outcome: :recorded} = done}, full_name) do
    IO.puts("ORG : #{full_name} ne mène plus d'org — ses membres ne sont plus ceux d'aucune")
    protection_told(done, full_name)
  end

  defp told_org({:ok, :unchanged}, full_name) do
    IO.puts("DEJA #{full_name} : sa déclaration le dit déjà")
    0
  end

  defp told_org({:error, {:not_an_org_site, upstream}}, full_name) do
    IO.puts(
      :stderr,
      "REFUSE : seul le site d'une org GitHub la mène (amont https://github.com/<org>/<org>.github.io) ; " <>
        "l'amont de #{full_name} est #{inspect(upstream)} — s'il manque : lcars project upstream #{full_name}"
    )

    1
  end

  defp told_org({:error, {:org_differs, recorded}}, full_name) do
    IO.puts(
      :stderr,
      "REFUSE : la déclaration de #{full_name} porte déjà un autre bloc org, #{Jason.encode!(recorded)} — " <>
        "rien n'est écrasé ; le remplacer : lcars project org #{full_name} [--owns <chemin>]… --remplacer"
    )

    1
  end

  defp told_org({:error, {:org_owns_not_relative_paths, bad}}, _full_name) do
    IO.puts(
      :stderr,
      "REFUSE : #{Enum.map_join(bad, ", ", &inspect/1)} — un chemin détenu est relatif à la " <>
        "racine d'un membre : ni absolu, ni « .. », ni motif (* ? [), ni segment vide"
    )

    1
  end

  defp told_org({:error, {:org_owns_twice, twice}}, _full_name) do
    IO.puts(:stderr, "REFUSE : nommé deux fois — #{Enum.join(twice, ", ")}")
    1
  end

  defp told_org({:error, {:not_on_machine, _} = reason}, _full_name) do
    IO.puts(:stderr, "REFUSE : #{inspect(reason)}")
    1
  end

  defp told_org({:error, reason}, _full_name) do
    IO.puts(:stderr, "ECHEC : #{inspect(reason)}")
    2
  end

  defp owned_said([]), do: "elle ne détient aucun chemin chez ses membres"
  defp owned_said(owns), do: "elle détient chez ses membres : #{Enum.join(owns, ", ")}"

  defp protection_told(%{protection: :restored}, _full_name), do: 0

  defp protection_told(%{protection: :restore_failed}, full_name) do
    IO.puts(
      :stderr,
      "ATTENTION : la protection de main n'a pas été rétablie — la passe périodique la " <>
        "reconverge ; « #{full_name} » reste poussable directement d'ici là"
    )

    1
  end

  defp require_justification(opts) do
    case Keyword.get(opts, :justification) do
      j when is_binary(j) and j != "" -> :ok
      _ -> {:error, :justification_required}
    end
  end

  # Use Declaration's shared validation, but require a card here: creation may omit one.
  defp require_loadable_card(card, repo, opts) when is_binary(card) and card != "",
    do: Declaration.declarable_card(card, repo, opts)

  defp require_loadable_card(_absent, _repo, _opts), do: {:error, :workflow_map_required}

  defp declared_card(proj_dir) do
    with {:ok, raw} <- File.read(Path.join(proj_dir, Fleet.Layout.project_declaration_file())),
         {:ok, %{"pipeline_default" => card}} when is_binary(card) <- Jason.decode(raw) do
      card
    else
      _ -> nil
    end
  end

  defp scratch_dir(name) do
    Path.join(
      System.tmp_dir!(),
      "lcars-card-revision-#{name}-#{System.unique_integer([:positive])}"
    )
  end

  # Carry max_fan, upstream, org and the doc bound from the local declaration when no truthy
  # override is supplied; composing from revision options alone would silently delete them — a card
  # revised on an imported project lost its upstream, and `lcars publish link` its default
  # destination. declared_by names
  # the last writer, including for carried fields: the schema has no per-field provenance.
  # This rebuilt list drops other options, including workflow_maps_root used by preflight.
  defp revision_write_opts(opts, previous) do
    [
      workflow_map: Keyword.get(opts, :workflow_map),
      justification: Keyword.get(opts, :justification),
      max_fan: Keyword.get(opts, :max_fan) || Map.get(previous, "max_fan"),
      upstream: carried_upstream(previous),
      # The org block of a meta-project, whatever :project_org_enabled says: it is the human's
      # declaration, never the revision's to drop.
      org_block: carried_org(previous),
      # The doc bound, the human's decision like the org block: a revision never drops it. Carried
      # as written; one the schema refuses refuses the revision, loud, rather than vanishing.
      doc_bound: carried_doc_bound(previous),
      onboarded_by: Keyword.get(opts, :revised_by) || "unknown"
    ]
  end

  defp carried_doc_bound(previous) do
    case Map.get(previous, Fleet.Workflow.DocBound.key()) do
      %{} = bound -> bound
      _ -> nil
    end
  end

  defp carried_org(previous) do
    case Map.get(previous, "org") do
      %{} = org -> org
      _ -> nil
    end
  end

  # Only an upstream the declaration schema admits is carried: a malformed one would make the
  # revision itself fail validation.
  defp carried_upstream(previous) do
    with url when is_binary(url) <- Map.get(previous, "upstream"),
         {:ok, ^url} <- Declaration.upstream_url(url) do
      url
    else
      _ -> nil
    end
  end

  defp current_declaration(proj_dir) do
    with {:ok, raw} <- File.read(Path.join(proj_dir, Fleet.Layout.project_declaration_file())),
         {:ok, %{} = decl} <- Jason.decode(raw) do
      decl
    else
      _ -> %{}
    end
  end

  defp revision_changed(scratch) do
    case GitOps.read(["-C", scratch, "status", "--porcelain"], auth: false) do
      {:ok, ""} -> {:ok, :unchanged}
      {:ok, _dirty} -> {:ok, :changed}
      {:error, _} = err -> err
    end
  end

  defp publish_revision(full_name, scratch, card, previous, opts) do
    jury_delta = jury_delta(previous, card, opts)
    msg = "card revision: #{previous || "(undeclared)"} -> #{card}#{jury_suffix(jury_delta)}"

    with :ok <- Faces.commit(scratch, msg),
         :ok <- lift_protection(full_name, opts) do
      case Faces.push(scratch, "main", false) do
        :ok ->
          sync_showcase(full_name, opts)
          protection = restore_protection(full_name, opts)
          announce_jury_delta(full_name, previous, card, jury_delta)

          {:ok,
           %{
             repo: full_name,
             card: card,
             previous_card: previous,
             outcome: :revised,
             jury_delta: jury_delta,
             protection: protection
           }}

        {:error, reason} ->
          _ = restore_protection(full_name, opts)
          {:error, {:card_push_failed, reason}}
      end
    end
  end

  # A jury reduction is allowed but reported in the commit, log and result alongside the card.
  # An uncomputable delta is nil, not zero. This lookup uses workflow_maps_root, not repo scope.
  defp jury_delta(previous, card, opts) do
    with {:ok, before} <- jury_size(previous, opts),
         {:ok, after_} <- jury_size(card, opts) do
      after_ - before
    else
      _ -> nil
    end
  end

  defp jury_size(nil, _opts), do: :error

  defp jury_size(name, opts) do
    loader_opts = Keyword.take(opts, [:workflow_maps_root])
    {:ok, length(Roles.jury(Fleet.Workflow.Loader.load!(name, loader_opts), []))}
  rescue
    _ -> :error
  end

  defp jury_suffix(delta) when is_integer(delta) and delta < 0,
    do: " (JURY REDUIT DE #{abs(delta)} — moins de juges sur chaque livrable a venir)"

  defp jury_suffix(_not_a_reduction), do: ""

  defp announce_jury_delta(repo, previous, card, delta) when is_integer(delta) and delta < 0 do
    Logger.warning(
      "ProjectOnboard: #{repo} card revision #{previous} -> #{card} REDUCES the jury by " <>
        "#{abs(delta)} — future deliverables carry fewer judges and main-protection re-projects " <>
        "with fewer required approvals. Justified and recorded; named here because the card name " <>
        "alone does not say it."
    )

    :ok
  end

  defp announce_jury_delta(_repo, _previous, _card, _delta), do: :ok

  defp lift_protection(repo, opts) do
    rule = %{
      rule_name: "main",
      enable_push: true,
      enable_push_whitelist: true,
      push_whitelist_usernames: [Fleet.Credentials.ForgeIdentity.system_identity().name]
    }

    case Repo.repo_mod(opts).protect_branch(repo, rule, Repo.fc_opts(opts)) do
      {:ok, _outcome} -> :ok
      {:error, reason} -> {:error, {:protection_lift_failed, reason}}
    end
  end

  defp restore_protection(repo, opts) do
    case Faces.protect_main(repo, opts) do
      :ok ->
        :restored

      {:error, reason} ->
        Logger.error(
          "ProjectOnboard: card revision of #{repo} — protection restore FAILED " <>
            "(#{inspect(reason)}) — the periodic protection pass will converge the rule"
        )

        :restore_failed
    end
  end

  defp sync_showcase(repo, opts) do
    sync =
      Keyword.get(opts, :sync_showcase, fn r -> Fleet.Project.WorktreeSync.sync_now(r, "main") end)

    case sync.(repo) do
      :ok ->
        :ok

      other ->
        Logger.warning(
          "ProjectOnboard: card revision of #{repo} landed but the showcase sync degraded " <>
            "(#{inspect(other)}) — burns read the OLD card until the next worktree sync"
        )

        :ok
    end
  catch
    kind, why ->
      Logger.warning(
        "ProjectOnboard: card revision of #{repo} landed but the showcase sync degraded " <>
          "(#{inspect(kind)}: #{inspect(why)}) — burns read the OLD card until the next worktree sync"
      )

      :ok
  end
end
