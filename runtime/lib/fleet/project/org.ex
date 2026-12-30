defmodule Fleet.Project.Org do
  @moduledoc """
  An organisation of projects, read where it lives: on the public forge. A GitHub organisation
  shows itself through the repositories GitHub imposes on it — `<org>.github.io`, its site, and
  `.github`, its profile — and every project of this machine knows where it comes from (its
  `upstream`, written by the import, `Fleet.Project.Declaration`). So:

    * the META-PROJECT of the org `<org>` is the project whose upstream is
      `https://github.com/<org>/<org>.github.io`, the org's site, AND whose declaration carries the
      human's `org` block — the org's CHARTER, the one gesture by which the human says this org is
      one (an import of an org's site, by a human or an agent, makes no org by itself);
    * its MEMBERS are the projects whose upstream is `https://github.com/<org>/<name>` — the site
      among them: it is an ordinary project, run by its own architect, that carries the charter
      (`.github`, the profile, is no member: the site's CI writes it).

  The org is LED by the fleet operator (`Fleet.Project.Roles.org_lead_role/1`, the `:onboarder`
  role — starfleet; `lead_pod_id/0`): it issues the org's mandates and arbitrates their
  escalations, never a project's architect.

  Nobody lists the members: a project imported from the organisation is a member from its import
  on. What the human declares, in the `org` block of the site's declaration — a governance path no
  pod may deliver, dropped from any imported repository — is that the org is one, and what it
  HOLDS in its members, a norm the forge does not know:

      "org": {"owns": ["9_Assets/zurp.yml", "LICENSE"]}     (or "org": {} to hold nothing)

  written by the console verb `lcars project org` alone (`Fleet.Project.Onboard.record_org/3`) —
  the human's, or the fleet operator's on the human's word; never an import, never a delivery.

  `owns` lists paths relative to a member's root (read by the delivery gate and the merge seal,
  lot 5): a path covers itself and everything below it, so a trailing `/` adds nothing and is
  dropped; no absolute path, no `..`, no empty segment, no pattern (`*`, `?`, `[`: a path is a
  path), no backslash, no surrounding space, none twice.

  A project is its directory on this machine, case aside (`same_project?/2`); its fleet name is
  its code face's origin (`<owner>/<name>` on this machine's forge, whichever catalogue holds it),
  else `<owner of the name asked>/<directory>`. An `org` block on an upstream that is no GitHub
  site is an error, said to the members its bytes may concern — never an org that vanishes. An org that cannot be
  read — the code root, a declaration that may be the meta-project's, an `org` block — is never
  read as « no org » by a repository it may concern: every reader says so (`{:error, _}`), and its
  caller refuses rather than guesses.

  INERT while `:project_org_enabled` is off (the default; `LCARS_ORG` in fleet.env): every reader
  answers `:none`, whatever the declarations say. The `org` block is kept by every rewrite of the
  declaration either way (`Fleet.Project.Onboard.Card`): it is the human's.
  """

  alias Fleet.Labels
  alias Fleet.Layout

  @type t :: %{
          meta: String.t(),
          github: String.t(),
          members: [String.t()],
          owns: [String.t()]
        }

  @doc "Whether org declarations are read at all (`:project_org_enabled`, default false)."
  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:lcars_fleet, :project_org_enabled, false) == true

  @doc """
  The org that `meta_repo` declares, validated: `{:ok, org}`, `:none` (no block, no declaration,
  or the lot is off), or `{:error, reason}` for a block that is not a valid org. Options:
  `:code_root` (default: the test seam `:project_org_code_root`, else `Fleet.Layout.code_root/0`).
  """
  @spec declared(String.t(), keyword()) :: {:ok, t()} | :none | {:error, term()}
  def declared(meta_repo, opts \\ []) when is_binary(meta_repo) do
    if enabled?(), do: read_declared(meta_repo, root(opts)), else: :none
  end

  @doc """
  The org `repo` is a member of: `{:ok, org}`, `:none` (member of no org, or the lot is off), or
  `{:error, reason}` — claimed by several orgs (`{:claimed_by_several, metas}`), or claimed by a
  block that is not a valid org (`{:org_invalid, meta_dir, reason}`): an org that cannot be read is
  never read as « no org ». The site that carries the charter is a member of its org. Options as
  `declared/2`.
  """
  @spec org_of(String.t(), keyword()) :: {:ok, t()} | :none | {:error, term()}
  def org_of(repo, opts \\ []) when is_binary(repo) do
    if enabled?(), do: find_org(repo, root(opts)), else: :none
  end

  @doc """
  The org whose GitHub name is `github` (case aside), as its charter declares it: `{:ok, org}`,
  `:none` (no project of this machine charters it, or the lot is off), or `{:error, reason}` — its
  charter unreadable, or several projects claiming it. Options as `declared/2`.
  """
  @spec chartered(String.t(), keyword()) :: {:ok, t()} | :none | {:error, term()}
  def chartered(github, opts \\ []) when is_binary(github) do
    if enabled?(), do: find_chartered(github, root(opts)), else: :none
  end

  @doc """
  Every org this machine charters, sorted by GitHub name: `{:ok, org}` for each one that reads,
  `{:error, {dir, reason}}` for each charter that does not — never dropped from the list. `[]`
  while the lot is off. Options as `declared/2`.
  """
  @spec all(keyword()) :: [{:ok, t()} | {:error, {String.t(), term()}}]
  def all(opts \\ []) do
    if enabled?(), do: all_chartered(root(opts)), else: []
  end

  @doc """
  Whether `repo` is a member of the org of `meta_repo`: `:member`, `:not_member` (no org, another
  org's, or the lot is off), or `{:error, reason}` when that cannot be told (`org_of/2`) — never
  read as either answer. Options as `declared/2`.
  """
  @spec membership(String.t(), String.t(), keyword()) :: :member | :not_member | {:error, term()}
  def membership(meta_repo, repo, opts \\ []) when is_binary(meta_repo) and is_binary(repo) do
    case org_of(repo, opts) do
      {:ok, %{meta: meta}} -> if same_project?(meta, meta_repo), do: :member, else: :not_member
      :none -> :not_member
      {:error, _} = err -> err
    end
  end

  @closed_outcomes ["merged", "retired", "closed"]

  @doc """
  Where an org mandate stands (`Fleet.OrgMandate`), from its ticket's state and label names: `merged`, `retired`, `closed`
  (closed otherwise), `awaits_org` (waiting for the org's arbitration), `open`.
  """
  @spec mandate_outcome(String.t() | nil, [String.t()]) :: String.t()
  def mandate_outcome("closed", labels) do
    cond do
      merged_label() in labels -> "merged"
      retired_label() in labels -> "retired"
      true -> "closed"
    end
  end

  def mandate_outcome(_open, labels) do
    cond do
      Labels.awaits_arch() in labels or Labels.awaits_arch_redirect() in labels ->
        "awaits_org"

      retired_label() in labels ->
        "retired"

      true ->
        "open"
    end
  end

  @doc "Whether an outcome of `mandate_outcome/2` is a closed mandate."
  # A guard, never `in` an expression: cover under OTP 27 crashes on the latter (mix.exs).
  @spec mandate_closed?(String.t()) :: boolean()
  def mandate_closed?(outcome) when outcome in @closed_outcomes, do: true
  def mandate_closed?(_outcome), do: false

  defp merged_label, do: Labels.stage_prefix() <> Labels.stage_merged()
  defp retired_label, do: Labels.stage_prefix() <> Labels.stage_retired()

  @doc """
  Whether deliveries are kept off what the org holds in its members (`:project_org_owned_paths`,
  default false; `LCARS_ORG_OWNED_PATHS`), on top of the org lot itself.
  """
  @spec owned_paths_guarded?() :: boolean()
  def owned_paths_guarded? do
    enabled?() and Application.get_env(:lcars_fleet, :project_org_owned_paths, false) == true
  end

  @doc """
  What a pod's delivery in `repo` may not touch (`Fleet.Workflow.DeliverableGate`, `:off_limits`):
  the paths the org of `repo` holds there (`owns`), unless the delivery answers a MANDATE of that
  org — `provenance` tells, read only when it matters: `{:ok, meta}` for a mandate of `meta`,
  `:none`, or `{:error, reason}`. A human's commit is never a pod's delivery: it is not concerned.

  `[]` while the guard is off (`owned_paths_guarded?/0`), for a repository in no org, or an org that
  holds nothing. `{:unknown, reason}` when it cannot be told — the org (`{:org_unreadable, _}`) or
  the provenance (`{:provenance_unreadable, _}`) unreadable: never read as « nothing held ».
  Options as `declared/2`.
  """
  @spec off_limits(String.t(), (-> {:ok, String.t()} | :none | {:error, term()}), keyword()) ::
          [String.t()] | {:unknown, term()}
  def off_limits(repo, provenance, opts \\ [])
      when is_binary(repo) and is_function(provenance, 0) do
    if owned_paths_guarded?(), do: held(org_of(repo, opts), provenance), else: []
  end

  defp held(:none, _provenance), do: []
  defp held({:error, reason}, _provenance), do: {:unknown, {:org_unreadable, reason}}
  defp held({:ok, %{owns: []}}, _provenance), do: []

  defp held({:ok, %{meta: meta, owns: owns}}, provenance) do
    case provenance.() do
      {:ok, issuer} -> if same_project?(issuer, meta), do: [], else: owns
      :none -> owns
      {:error, reason} -> {:unknown, {:provenance_unreadable, reason}}
    end
  end

  @doc "Whether two full names are one repository, as the forge reads them (case aside)."
  @spec same_repo?(String.t(), String.t()) :: boolean()
  def same_repo?(a, b) when is_binary(a) and is_binary(b),
    do: String.downcase(a) == String.downcase(b)

  @doc """
  Whether two names are one PROJECT of this machine: its directory, case aside — whatever owner a
  name carries (a project migrated to another catalogue keeps its directory, and its org).
  """
  @spec same_project?(String.t(), String.t()) :: boolean()
  def same_project?(a, b) when is_binary(a) and is_binary(b),
    do: String.downcase(Layout.project_name(a)) == String.downcase(Layout.project_name(b))

  @doc """
  The pod that leads the orgs: the permanent pod of `Fleet.Project.Roles.org_lead_role/1`.
  `{:error, reason}` when the catalogue names no such role, or several — then no mandate is
  routed, rather than routed to a guess.
  """
  @spec lead_pod_id() :: {:ok, String.t()} | {:error, term()}
  def lead_pod_id do
    {:ok, Fleet.Spawner.PermanentBoot.pod_id_for(Fleet.Project.Roles.org_lead_role())}
  rescue
    e in RuntimeError -> {:error, {:org_lead_unresolved, Exception.message(e)}}
  end

  @doc """
  The org whose site `upstream` names — `https://github.com/<org>/<org>.github.io`, case aside —
  the only project that may lead it; `:error` for any other upstream, or none.
  """
  @spec site_org(String.t() | nil) :: {:ok, String.t()} | :error
  def site_org(upstream) do
    case github_repo(upstream) do
      {:ok, {org, name}} -> if site_of?(org, name), do: {:ok, org}, else: :error
      :none -> :error
    end
  end

  @doc """
  The paths an `org` block holds, judged as every reader judges them (the moduledoc's rules):
  `{:ok, owns}` with trailing `/` dropped, or the refusal. The human's gesture writing the block
  (`Fleet.Project.Onboard.record_org/3`) refuses what a reader would refuse.
  """
  @spec owned(term()) :: {:ok, [String.t()]} | {:error, term()}
  def owned(block), do: owns_block(block)

  # `:code_root` given by the caller, else the test seam `:project_org_code_root`, else the layout.
  defp root(opts) do
    Keyword.get(opts, :code_root) ||
      Application.get_env(:lcars_fleet, :project_org_code_root, Layout.code_root())
  end

  @github "github.com"

  # The org `meta_repo` leads, read from its own declaration: the human's `org` block says it leads
  # one (an import of an org's site does not), its upstream says which.
  defp read_declared(meta_repo, root) do
    dir = Layout.project_name(meta_repo)

    with {:ok, declaration} <- read_declaration(root, dir) do
      upstream = Map.get(declaration, "upstream")

      leads(
        Map.fetch(declaration, "org"),
        github_repo(upstream),
        {meta_repo, dir, upstream, root}
      )
    end
  end

  defp leads(:error, _github, _meta), do: :none

  defp leads({:ok, block}, {:ok, {org, name}}, {meta_repo, dir, upstream, root}) do
    if site_of?(org, name),
      do: org_led_by(meta_repo, dir, {org, block}, root),
      else: {:error, {:org_meta_not_a_site, upstream}}
  end

  defp leads({:ok, _block}, :none, {_meta_repo, _dir, upstream, _root}),
    do: {:error, {:org_meta_not_a_site, upstream}}

  defp org_led_by(meta_repo, dir, {org, block}, root) do
    with {:ok, owns} <- owns_block(block),
         {:ok, dirs} <- project_dirs(root) do
      owner = owner_of(meta_repo)

      # A member whose declaration does not read is not listed here; `org_of/2` refuses it. The
      # site is one of them: it carries the charter, it is run like any other.
      members =
        for d <- dirs,
            {:ok, {o, n}} <- [upstream_of(root, d)],
            String.downcase(o) == String.downcase(org),
            d == dir or not site_of?(o, n),
            String.downcase(n) != ".github",
            do: member_name(root, d, {dir, meta_repo}, owner)

      {:ok, %{meta: meta_repo, github: org, members: Enum.sort(members), owns: owns}}
    end
  end

  # The site is named as the org is asked for; every other member by its own origin.
  defp member_name(_root, dir, {dir, meta_repo}, _owner), do: meta_repo
  defp member_name(root, d, _site, owner), do: full_name_of(root, d, owner)

  # The org `repo` is a member of: its upstream names the GitHub org, whose site's project leads it.
  defp find_org(repo, root) do
    dir = Layout.project_name(repo)

    case upstream_of(root, dir) do
      {:ok, {org, name}} ->
        if String.downcase(name) == ".github",
          do: :none,
          else: org_of_member(repo, org, root)

      :none ->
        :none

      {:error, _} = err ->
        err
    end
  end

  defp org_of_member(repo, org, root) do
    with {:ok, dirs} <- project_dirs(root) do
      case Enum.flat_map(dirs, &meta_claim(root, &1, org)) do
        [] -> :none
        [{:ok, meta_dir}] -> read_declared(full_name_of(root, meta_dir, owner_of(repo)), root)
        [{:error, _} = err] -> err
        several -> {:error, {:several_meta_projects, org, Enum.map(several, &claim_label/1)}}
      end
    end
  end

  defp find_chartered(github, root) do
    with {:ok, dirs} <- project_dirs(root) do
      case Enum.flat_map(dirs, &meta_claim(root, &1, github)) do
        [] -> :none
        [{:ok, meta_dir}] -> read_charter(root, meta_dir)
        [{:error, _} = err] -> err
        several -> {:error, {:several_meta_projects, github, Enum.map(several, &claim_label/1)}}
      end
    end
  end

  defp all_chartered(root) do
    case project_dirs(root) do
      {:ok, dirs} ->
        claims = Enum.flat_map(dirs, &charter_claim(root, &1))

        orgs =
          for({:org, github} <- claims, do: github)
          |> Enum.uniq_by(&String.downcase/1)
          |> Enum.map(&chartered_or_error(&1, root))

        unreadable = for {:unreadable, dir, reason} <- claims, do: {:error, {dir, reason}}
        Enum.sort_by(orgs ++ unreadable, &sort_key/1)

      {:error, reason} ->
        [{:error, {"", reason}}]
    end
  end

  # The GitHub org a project directory charters: its upstream is the site, its declaration has
  # the block. A declaration that does not read, while its bytes name a site, may be a charter:
  # listed as unreadable, never dropped.
  defp charter_claim(root, dir) do
    case read_declaration(root, dir) do
      {:ok, declaration} -> charter_of_declaration(declaration)
      :none -> []
      {:error, reason} -> if names_a_site?(root, dir), do: [{:unreadable, dir, reason}], else: []
    end
  end

  defp charter_of_declaration(declaration) do
    with true <- Map.has_key?(declaration, "org"),
         {:ok, {org, name}} <- github_repo(Map.get(declaration, "upstream")),
         true <- site_of?(org, name) do
      [{:org, org}]
    else
      _ -> []
    end
  end

  defp names_a_site?(root, dir) do
    case File.read(declaration_path(root, dir)) do
      {:ok, raw} -> String.contains?(String.downcase(raw), ".github.io")
      {:error, _} -> true
    end
  end

  defp chartered_or_error(github, root) do
    case find_chartered(github, root) do
      {:ok, org} -> {:ok, org}
      {:error, reason} -> {:error, {github, reason}}
      :none -> {:error, {github, :charter_unreadable}}
    end
  end

  defp sort_key({:ok, %{github: g}}), do: String.downcase(g)
  defp sort_key({:error, {g, _}}), do: String.downcase(g)

  # The charter's project by its own origin — no other name to fall back on.
  defp read_charter(root, meta_dir) do
    case origin_full_name(root, meta_dir) do
      {:ok, full_name} -> read_declared(full_name, root)
      :error -> {:error, {:charter_origin_unreadable, meta_dir}}
    end
  end

  defp origin_full_name(root, dir) do
    case full_name_of(root, dir, nil) do
      "/" <> _ -> :error
      full_name -> {:ok, full_name}
    end
  end

  # A project directory that leads `org`: the org's site, with the human's `org` block. Or one that
  # may, and cannot be judged — its declaration does not read, or it carries an `org` block on an
  # upstream that is no site — while its bytes name the site: never « no org » for the members of
  # an org it may lead.
  defp meta_claim(root, dir, org) do
    case read_declaration(root, dir) do
      {:ok, declaration} -> declared_claim(root, dir, org, declaration)
      :none -> []
      {:error, reason} -> unjudged(root, dir, org, reason)
    end
  end

  defp declared_claim(root, dir, org, declaration) do
    leads? = Map.has_key?(declaration, "org")

    case github_repo(Map.get(declaration, "upstream")) do
      {:ok, {o, n}} ->
        cond do
          not (String.downcase(o) == String.downcase(org) and site_of?(o, n)) -> []
          leads? -> [{:ok, dir}]
          true -> []
        end

      :none ->
        if leads?, do: unjudged(root, dir, org, :org_meta_not_a_site), else: []
    end
  end

  defp unjudged(root, dir, org, reason) do
    if may_be_site?(root, dir, org), do: [{:error, {:org_invalid, dir, reason}}], else: []
  end

  defp claim_label({:ok, dir}), do: dir
  defp claim_label({:error, {:org_invalid, dir, _}}), do: dir

  defp may_be_site?(root, dir, org) do
    case File.read(declaration_path(root, dir)) do
      {:ok, raw} -> String.contains?(String.downcase(raw), String.downcase(site_name(org)))
      {:error, _} -> true
    end
  end

  defp site_name(org), do: org <> ".github.io"
  defp site_of?(org, name), do: String.downcase(name) == String.downcase(site_name(org))

  defp owner_of(repo), do: repo |> String.split("/", parts: 2) |> hd()

  # The fleet name of a project directory: its code face's origin (`<owner>/<name>` on this
  # machine's forge), else `<fallback_owner>/<dir>` — the projects of one catalogue share an owner.
  defp full_name_of(root, dir, fallback_owner) do
    with {:ok, config} <- File.read(Path.join([root, dir, ".git", "config"])),
         [_, url] <- Regex.run(~r/\[remote "origin"\][^\[]*?\burl\s*=\s*(\S+)/s, config),
         [owner, name] <-
           url
           # the scp form, `git@host:owner/name.git`, names its path after the colon
           |> String.replace(~r{\A[^/@]+@[^:/]+:}, "/")
           |> String.replace_suffix(".git", "")
           |> String.split("/")
           |> Enum.take(-2),
         true <- String.downcase(name) == String.downcase(dir) do
      "#{owner}/#{name}"
    else
      _ -> "#{fallback_owner}/#{dir}"
    end
  end

  # {:ok, {github_org, name}} from a declaration whose upstream is a GitHub repository, :none
  # without a declaration or a GitHub upstream, an error for a declaration that does not read.
  defp upstream_of(root, dir) do
    with {:ok, declaration} <- read_declaration(root, dir) do
      github_repo(Map.get(declaration, "upstream"))
    end
  end

  defp github_repo(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host, path: path} when is_binary(path) ->
        if String.downcase(host || "") == @github,
          do: github_path(path |> String.trim("/") |> String.replace_suffix(".git", "")),
          else: :none

      _ ->
        :none
    end
  end

  defp github_repo(_), do: :none

  defp github_path(path) do
    case String.split(path, "/") do
      [org, name] when org != "" and name != "" -> {:ok, {org, name}}
      _ -> :none
    end
  end

  defp read_declaration(root, dir) do
    case File.read(declaration_path(root, dir)) do
      {:ok, raw} ->
        case Jason.decode(raw) do
          {:ok, %{} = declaration} -> {:ok, declaration}
          _ -> {:error, {:declaration_unreadable, dir}}
        end

      {:error, :enoent} ->
        :none

      {:error, reason} ->
        {:error, {:declaration_unreadable, dir, reason}}
    end
  end

  defp project_dirs(root) do
    case File.ls(root) do
      {:ok, names} -> {:ok, Enum.filter(names, &File.regular?(declaration_path(root, &1)))}
      {:error, reason} -> {:error, {:code_root_unreadable, reason}}
    end
  end

  defp declaration_path(root, dir), do: Path.join([root, dir, Layout.project_declaration_file()])

  # The `org` block of the meta-project: the human's norm, `owns` only.
  defp owns_block(block) when not is_map(block), do: {:error, :org_not_an_object}

  defp owns_block(block) do
    case Map.keys(block) -- ["owns"] do
      [] -> owns(block)
      extra -> {:error, {:org_unknown_keys, Enum.sort(extra)}}
    end
  end

  defp owns(%{"owns" => owns}) when is_list(owns) do
    case Enum.reject(owns, &relative_path?/1) do
      [] -> distinct_owned(Enum.map(owns, &String.trim_trailing(&1, "/")))
      bad -> {:error, {:org_owns_not_relative_paths, bad}}
    end
  end

  defp owns(%{"owns" => _}), do: {:error, :org_owns_not_a_list}
  defp owns(_block), do: {:ok, []}

  defp distinct_owned(owns) do
    case owns -- Enum.uniq(owns) do
      [] -> {:ok, owns}
      twice -> {:error, {:org_owns_twice, Enum.uniq(twice)}}
    end
  end

  # One trailing `/` is allowed (and dropped by the caller): a directory written as one.
  defp relative_path?(path) when is_binary(path) and path != "" do
    segments = path |> String.replace_suffix("/", "") |> String.split("/")

    not String.starts_with?(path, "/") and String.trim(path) == path and
      not String.contains?(path, ["*", "?", "[", "\\"]) and
      not String.match?(path, ~r/[\x00-\x1f\x7f]/) and
      Enum.all?(segments, &named_segment?/1)
  end

  defp relative_path?(_), do: false

  # A guard, never `in` an expression: cover under OTP 27 crashes on the latter (mix.exs).
  defp named_segment?(segment) when segment in ["", ".", ".."], do: false
  defp named_segment?(_segment), do: true
end
