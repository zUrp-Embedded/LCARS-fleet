defmodule Fleet.Forge.Client.Repo do
  @moduledoc """
  Repository provisioning, discovery, identity and branch protection.
  Admission membership is managed upstream by the human admin; this module reads it.
  `Fleet.Forge.Client` forwards seam operations such as `repo_id` and `list_org_repos`;
  `Fleet.Project.Onboard` calls provisioning operations directly.
  """

  import Fleet.Forge.Client.Transport,
    only: [
      resolve_config: 1,
      http_get: 2,
      http_post: 3,
      http_patch: 3,
      http_delete: 2,
      paginate: 3,
      paginate: 4
    ]

  import Fleet.Forge.Client.UrlSafe, only: [encode_repo: 1, encode_seg: 1]

  @doc """
  Creates an organization or token-owned repository, initialized on `main` by default.

  Any HTTP 409 returns `{:ok, :already_exists}` without checking the existing configuration —
  unless `exclusive: true`, where it is `{:error, :already_exists}`: a caller that must own what
  it creates (a contribution's sas, `Fleet.MCP.PodTools.ProjectContribute.Sas`) never takes a
  repository someone else left under that name for its own.
  """
  @spec create_repo(String.t(), Keyword.t()) ::
          {:ok, String.t() | :already_exists} | {:error, term()}
  def create_repo(name, opts \\ []) when is_binary(name) do
    with {:ok, config} <- resolve_config(opts) do
      body = %{
        name: name,
        description: Keyword.get(opts, :description, ""),
        private: Keyword.get(opts, :private, false),
        auto_init: Keyword.get(opts, :auto_init, true),
        default_branch: Keyword.get(opts, :default_branch, "main")
      }

      path =
        case Keyword.get(opts, :org) do
          org when is_binary(org) and org != "" -> "/orgs/#{encode_seg(org)}/repos"
          _ -> "/user/repos"
        end

      case http_post(config, path, body) do
        {:ok, %{"full_name" => full_name}} -> {:ok, full_name}
        {:error, {:http, 409, _}} -> conflict(Keyword.get(opts, :exclusive, false))
        {:error, _} = err -> err
      end
    end
  end

  defp conflict(true), do: {:error, :already_exists}
  defp conflict(_exclusive), do: {:ok, :already_exists}

  @doc """
  Turns Actions off on a repository (`PATCH /repos/{repo}` with `has_actions: false`) and returns
  the repository as the forge answers it, once that answer says `has_actions: false`. Gitea
  1.26.1 runs no workflow pushed afterwards (measured 2026-11-11: 0 run, 1 on the witness with
  Actions on). An answer that still says otherwise is `{:error, {:actions_still_on, answer}}`.
  """
  @spec disable_actions(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def disable_actions(repo, opts \\ []) when is_binary(repo) do
    with {:ok, config} <- resolve_config(opts) do
      case http_patch(config, "/repos/#{encode_repo(repo)}", %{has_actions: false}) do
        {:ok, %{"has_actions" => false} = answer} -> {:ok, answer}
        {:ok, answer} -> {:error, {:actions_still_on, answer}}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Requests template generation with git content, labels and topics; `opts[:org]` names the owner
  and is required (a catalogue names the org of its projects; this client has no default).
  The 2026-07-18 forge bench copied those fields but not branch protection.
  Maps HTTP 404 to `:template_missing`, 409 to `:already_exists`, without checking existing state.
  """
  @spec generate_repo(String.t(), String.t(), keyword()) ::
          {:ok, String.t() | :already_exists} | {:error, term()}
  def generate_repo(template_repo, name, opts \\ [])
      when is_binary(template_repo) and is_binary(name) do
    with {:ok, config} <- resolve_config(opts) do
      body = %{
        # No default owner: the caller names the org, a catalogue does (Forge cannot read Catalogue).
        owner: Keyword.fetch!(opts, :org),
        name: name,
        description: Keyword.get(opts, :description, ""),
        private: Keyword.get(opts, :private, false),
        git_content: true,
        labels: true,
        topics: true
      }

      case http_post(config, "/repos/#{encode_repo(template_repo)}/generate", body) do
        {:ok, %{"full_name" => full_name}} -> {:ok, full_name}
        {:error, {:http, 404, _}} -> {:error, :template_missing}
        {:error, {:http, 409, _}} -> {:ok, :already_exists}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Sets the template flag; HTTP success is accepted without readback.
  """
  @spec set_template(String.t(), boolean(), keyword()) :: :ok | {:error, term()}
  def set_template(repo, template?, opts \\ []) when is_binary(repo) and is_boolean(template?) do
    with {:ok, config} <- resolve_config(opts),
         {:ok, _} <- http_patch(config, "/repos/#{encode_repo(repo)}", %{template: template?}) do
      :ok
    end
  end

  @doc """
  Paginates organization repositories and extracts full_name, dropping nil values only.
  Visibility comes from the forge response; names and individual entries are not validated.
  """
  @spec list_org_repos(String.t(), Keyword.t()) :: {:ok, [String.t()]} | {:error, term()}
  def list_org_repos(org, opts \\ []) when is_binary(org) do
    # DR-016
    with {:ok, config} <- resolve_config(opts),
         {:ok, body} <- paginate(config, "/orgs/#{encode_seg(org)}/repos", "") do
      {:ok, body |> Enum.map(&Map.get(&1, "full_name")) |> Enum.reject(&is_nil/1)}
    end
  end

  @doc """
  Paginates a user's repositories, extracting full_name and dropping nil values only.
  Personal-space deposits are candidates; enrolled projects live in the catalogue organization.
  On the 2026-08-11 bench the system token's read:user scope succeeded, while a role token
  with write:issue/write:repository received 403 for the missing scope.
  """
  @spec list_user_repos(String.t(), Keyword.t()) :: {:ok, [String.t()]} | {:error, term()}
  def list_user_repos(login, opts \\ []) when is_binary(login) do
    with {:ok, config} <- resolve_config(opts),
         {:ok, body} <- paginate(config, "/users/#{encode_seg(login)}/repos", "") do
      {:ok, body |> Enum.map(&Map.get(&1, "full_name")) |> Enum.reject(&is_nil/1)}
    end
  end

  @doc """
  Paginates `/repos/search`, unwraps `data` and keeps map entries (without checking `ok`).
  On Gitea 1.26, 2026-08-16, the system token found admiral/sonde-depot here but not in
  `/user/repos`; making that deposit private removed it from these search results.
  Discovery relies on server visibility, with no local filter excluding all private repositories.
  """
  @spec search_repos(Keyword.t()) :: {:ok, [map()]} | {:error, term()}
  def search_repos(opts \\ []) do
    with {:ok, config} <- resolve_config(opts),
         {:ok, body} <- paginate(config, "/repos/search", "", "data") do
      {:ok, Enum.filter(body, &is_map/1)}
    end
  end

  @doc """
  Returns a binary default branch, including an empty string; no main-branch policy is enforced here.
  """
  @spec default_branch(String.t(), Keyword.t()) :: {:ok, String.t()} | {:error, term()}
  def default_branch(repo, opts \\ []) when is_binary(repo) do
    with {:ok, config} <- resolve_config(opts),
         {:ok, %{"default_branch" => b}} when is_binary(b) <-
           http_get(config, "/repos/#{encode_repo(repo)}") do
      {:ok, b}
    else
      {:ok, _} -> {:error, :no_default_branch}
      {:error, _} = err -> err
    end
  end

  @doc """
  Returns a binary branch tip for the seal's provenance check, without SHA format validation.
  HTTP 404 retains the transport error shape, unlike the readers that map it to `:not_found`.
  """
  @spec branch_head(String.t(), String.t(), Keyword.t()) :: {:ok, String.t()} | {:error, term()}
  def branch_head(repo, branch, opts \\ []) when is_binary(repo) and is_binary(branch) do
    with {:ok, config} <- resolve_config(opts),
         {:ok, %{"commit" => %{"id" => sha}}} when is_binary(sha) <-
           http_get(config, "/repos/#{encode_repo(repo)}/branches/#{encode_seg(branch)}") do
      {:ok, sha}
    else
      {:error, _} = err -> err
      other -> {:error, {:branch_head_unexpected, other}}
    end
  end

  @doc """
  Tells whether `sha` is already in the history of `ref` (a branch or a commit): `{:ok, true}`
  when `compare/<ref>...<sha>` lists no commit, `{:ok, false}` when it lists some. Gitea's
  three-dot compare lists what `sha` holds beyond its merge base with `ref`; none means `sha` is
  that merge base, an ancestor of `ref` or `ref` itself. An unknown SHA is the forge's error,
  returned as such: a caller never reads it as an answer.
  """
  @spec contains_commit(String.t(), String.t(), String.t(), Keyword.t()) ::
          {:ok, boolean()} | {:error, term()}
  def contains_commit(repo, ref, sha, opts \\ [])
      when is_binary(repo) and is_binary(ref) and is_binary(sha) do
    with {:ok, config} <- resolve_config(opts),
         {:ok, %{"total_commits" => n}} when is_integer(n) <-
           http_get(
             config,
             "/repos/#{encode_repo(repo)}/compare/#{encode_seg(ref)}...#{encode_seg(sha)}"
           ) do
      {:ok, n == 0}
    else
      {:error, _} = err -> err
      other -> {:error, {:compare_unexpected, other}}
    end
  end

  @doc """
  Lists every branch as `%{name, sha, message}`, paginated. HTTP 404 (no such repository) becomes
  `:not_found`, which a caller distinguishes from a repository that simply holds no branch.

  This is what answers "which catalogues are installed": one question about one repository,
  instead of a search across every visible repository. The head's commit message travels with it
  (measured on the 1.26.1 bench: the listing carries `commit.message`), so a catalogue store's
  `Source-Commit:` trailer needs no second read. A missing message is `""`.

  ⚠ WHY A TRAILER AND NOT A CONTENT HASH: a catalogue store is a FRESH commit at every projection,
  so two HEADs differ even when their trees are identical. On the 2026-08-16 Gitea 1.26.1 bench,
  `/git/trees/{sha}` echoed the input SHA and `/git/commits/{sha}` reported the commit SHA as
  tree.sha; neither supplied a usable tree hash. `push_store` therefore writes `Source-Commit:` in
  the message, and freshness compares that.
  Entries without a readable name or head are dropped — a listing that cannot be believed in part
  is not a reason to refuse the rest.
  """
  @spec list_branches(String.t(), Keyword.t()) ::
          {:ok, [%{name: String.t(), sha: String.t(), message: String.t()}]} | {:error, term()}
  def list_branches(repo, opts \\ []) when is_binary(repo) do
    with {:ok, config} <- resolve_config(opts) do
      case paginate(config, "/repos/#{encode_repo(repo)}/branches", "") do
        {:ok, items} -> {:ok, Enum.flat_map(items, &branch_entry/1)}
        {:error, {:http, 404, _}} -> {:error, :not_found}
        {:error, _} = err -> err
      end
    end
  end

  defp branch_entry(%{"name" => name, "commit" => %{"id" => sha} = commit})
       when is_binary(name) and is_binary(sha),
       do: [%{name: name, sha: sha, message: Map.get(commit, "message", "")}]

  defp branch_entry(_), do: []

  @doc """
  HTTP success => true, HTTP 404 => false; other errors propagate.
  Callers use this distinction for protection, import and publication decisions.
  It classifies the response, without validating its body or distinguishing a masked 404.
  """
  @spec branch_exists?(String.t(), String.t(), Keyword.t()) ::
          {:ok, boolean()} | {:error, term()}
  def branch_exists?(repo, branch, opts \\ []) when is_binary(repo) and is_binary(branch) do
    with {:ok, config} <- resolve_config(opts) do
      case http_get(config, "/repos/#{encode_repo(repo)}/branches/#{encode_seg(branch)}") do
        {:ok, _} -> {:ok, true}
        {:error, {:http, 404, _}} -> {:ok, false}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  HTTP success => :deleted, HTTP 404 => :absent, without readback.
  Other errors propagate so compensation callers can report an unsuccessful cleanup.
  """
  @spec delete_branch(String.t(), String.t(), Keyword.t()) ::
          {:ok, :deleted | :absent} | {:error, term()}
  def delete_branch(repo, branch, opts \\ []) when is_binary(repo) and is_binary(branch) do
    with {:ok, config} <- resolve_config(opts) do
      case http_delete(config, "/repos/#{encode_repo(repo)}/branches/#{encode_seg(branch)}") do
        {:ok, _} -> {:ok, :deleted}
        {:error, {:http, 404, _}} -> {:ok, :absent}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  HTTP success => true, HTTP 404 => false; other errors propagate.
  """
  @spec user_exists?(String.t(), Keyword.t()) :: {:ok, boolean()} | {:error, term()}
  def user_exists?(username, opts \\ []) when is_binary(username) do
    with {:ok, config} <- resolve_config(opts) do
      case http_get(config, "/users/#{encode_seg(username)}") do
        {:ok, _} -> {:ok, true}
        {:error, {:http, 404, _}} -> {:ok, false}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Tests `/orgs/{name}` with the same HTTP mapping as user_exists?/2.
  `/users/{name}` could also match a personal account, which cannot stand for a catalogue org.
  Organization existence alone does not verify all catalogue provisioning.
  """
  @spec org_exists?(String.t(), Keyword.t()) :: {:ok, boolean()} | {:error, term()}
  def org_exists?(org, opts \\ []) when is_binary(org) do
    with {:ok, config} <- resolve_config(opts) do
      case http_get(config, "/orgs/#{encode_seg(org)}") do
        {:ok, _} -> {:ok, true}
        {:error, {:http, 404, _}} -> {:ok, false}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Tests `/repos/{owner}/{name}` with the same HTTP mapping as user_exists?/2.

  ⚠ A transport failure is NOT an absence: it propagates, because a gesture that cannot read
  the forge must conclude nothing rather than report a repository as missing.
  """
  @spec repo_exists?(String.t(), Keyword.t()) :: {:ok, boolean()} | {:error, term()}
  def repo_exists?(repo, opts \\ []) when is_binary(repo) do
    with {:ok, config} <- resolve_config(opts) do
      case http_get(config, "/repos/#{encode_repo(repo)}") do
        {:ok, _} -> {:ok, true}
        {:error, {:http, 404, _}} -> {:ok, false}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Reads one branch-protection rule: the rule map, or `:absent` on HTTP 404.

  ⚠ THE FORGE ANSWERS JSON ON 404 TOO ("The target couldn't be found"), so the STATUS decides,
  never the body: a body alone would make an ABSENT protection look like a different one.
  Reading a protection needs admin rights on the repository; a 403 propagates as an error.
  """
  @spec branch_protection(String.t(), String.t(), Keyword.t()) ::
          {:ok, map() | :absent} | {:error, term()}
  def branch_protection(repo, rule_name, opts \\ [])
      when is_binary(repo) and is_binary(rule_name) do
    with {:ok, config} <- resolve_config(opts) do
      path = "/repos/#{encode_repo(repo)}/branch_protections/#{encode_seg(rule_name)}"

      case http_get(config, path) do
        {:ok, rule} when is_map(rule) -> {:ok, rule}
        {:ok, other} -> {:error, {:unexpected_protection_shape, other}}
        {:error, {:http, 404, _}} -> {:ok, :absent}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Paginates teams and selects the first matching name, then maps membership HTTP status
  as user_exists?/2 does. No matching team returns false; a matching team must carry an id.
  """
  @spec team_member?(String.t(), String.t(), String.t(), Keyword.t()) ::
          {:ok, boolean()} | {:error, term()}
  def team_member?(org, team, username, opts \\ [])
      when is_binary(org) and is_binary(team) and is_binary(username) do
    with {:ok, config} <- resolve_config(opts),
         {:ok, teams} <- paginated_teams(config, org) do
      teams
      |> Enum.find(&(is_map(&1) and &1["name"] == team))
      |> member_of_team(config, username)
    end
  end

  @doc """
  Logins of a named team of an org, sorted; an unknown team returns `{:ok, []}`.

  ⚠ A whitelist naming a team with NO member refuses every signature, so an empty list is an
  answer, never an absence: the caller decides what it means. Paginated like `team_member?/4`;
  entries without a `login` string are dropped rather than guessed.
  """
  @spec team_members(String.t(), String.t(), Keyword.t()) ::
          {:ok, [String.t()]} | {:error, term()}
  def team_members(org, team, opts \\ []) when is_binary(org) and is_binary(team) do
    with {:ok, config} <- resolve_config(opts),
         {:ok, teams} <- paginated_teams(config, org) do
      teams
      |> Enum.find(&(is_map(&1) and &1["name"] == team))
      |> members_of_team(config)
    end
  end

  defp members_of_team(nil, _config), do: {:ok, []}

  defp members_of_team(%{"id" => id}, config) do
    case paginate(config, "/teams/#{id}/members", "") do
      {:ok, membres} ->
        {:ok,
         membres
         |> Enum.flat_map(fn
           %{"login" => login} when is_binary(login) and login != "" -> [login]
           _ -> []
         end)
         |> Enum.sort()}

      {:error, {:unexpected_page_shape, _p, _page, body}} ->
        {:error, {:unexpected_team_members_shape, body}}

      {:error, _} = err ->
        err
    end
  end

  defp members_of_team(_no_id, _config), do: {:error, :team_without_id}

  @doc """
  The forge's own version string, and the only probe that answers "is it reachable at all".

  ⚠ REACHABILITY IS NOT AN OPINION: a gesture that cannot read this concludes NOTHING about
  what lives on the forge. A missing `version` key is a refusal, never a blank version.
  """
  @spec server_version(Keyword.t()) :: {:ok, String.t()} | {:error, term()}
  def server_version(opts \\ []) do
    with {:ok, config} <- resolve_config(opts) do
      case http_get(config, "/version") do
        {:ok, %{"version" => v}} when is_binary(v) and v != "" -> {:ok, v}
        {:ok, body} -> {:error, {:unexpected_version_shape, body}}
        {:error, _} = err -> err
      end
    end
  end

  defp member_of_team(nil, _config, _username), do: {:ok, false}

  defp member_of_team(%{"id" => id}, config, username) do
    case http_get(config, "/teams/#{id}/members/#{encode_seg(username)}") do
      {:ok, _} -> {:ok, true}
      {:error, {:http, 404, _}} -> {:ok, false}
      {:error, _} = err -> err
    end
  end

  defp paginated_teams(config, org) do
    case paginate(config, "/orgs/#{encode_seg(org)}/teams", "") do
      {:ok, teams} ->
        {:ok, teams}

      {:error, {:unexpected_page_shape, _p, _page, body}} ->
        {:error, {:unexpected_teams_shape, body}}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Returns the repository's numeric forge identity; it is never synthesized on failure.
  """
  @spec repo_id(String.t(), Keyword.t()) :: {:ok, integer()} | {:error, term()}
  def repo_id(repo, opts \\ []) when is_binary(repo) do
    with {:ok, config} <- resolve_config(opts),
         {:ok, %{"id" => id}} when is_integer(id) <-
           http_get(config, "/repos/#{encode_repo(repo)}") do
      {:ok, id}
    else
      {:ok, _} -> {:error, :no_id}
      {:error, _} = err -> err
    end
  end

  @doc """
  Compares a map response's private field to literal true. Missing/other values give false;
  a successful non-map response passes through unchanged despite the spec.
  Adoption asks explicitly because a successful clone with system credentials need not mean public.
  """
  @spec private?(String.t(), Keyword.t()) :: {:ok, boolean()} | {:error, term()}
  def private?(repo, opts \\ []) when is_binary(repo) do
    with {:ok, config} <- resolve_config(opts),
         {:ok, body} when is_map(body) <- http_get(config, "/repos/#{encode_repo(repo)}") do
      {:ok, Map.get(body, "private") == true}
    end
  end

  @doc """
  Creates a protection rule or reconciles an existing one. HTTP 403/409/422 with the
  case-sensitive substring "already exist" triggers reconciliation; other errors propagate.
  That path requires atom :rule_name and compares only whitelisted fields supplied by the caller.
  An empty projection returns :unchanged without reading; successful POST/PATCH has no readback.
  """
  @type protection_outcome :: :created | :updated | :unchanged

  @spec protect_branch(String.t(), map(), Keyword.t()) ::
          {:ok, protection_outcome()} | {:error, term()}
  def protect_branch(repo, rule, opts \\ []) when is_binary(repo) and is_map(rule) do
    with {:ok, config} <- resolve_config(opts) do
      config
      |> http_post("/repos/#{encode_repo(repo)}/branch_protections", rule)
      |> protection_outcome(config, repo, rule)
    end
  end

  defp protection_outcome({:ok, _}, _config, _repo, _rule), do: {:ok, :created}

  defp protection_outcome(
         {:error, {:http, code, %{"message" => msg}}} = err,
         config,
         repo,
         rule
       )
       when code in [403, 409, 422] and is_binary(msg) do
    if String.contains?(msg, "already exist"),
      do: converge_existing_protection(config, repo, rule),
      else: err
  end

  defp protection_outcome({:error, _} = err, _config, _repo, _rule), do: err

  defp converge_existing_protection(config, repo, rule) do
    rule_name = Map.fetch!(rule, :rule_name)
    path = "/repos/#{encode_repo(repo)}/branch_protections/#{encode_seg(rule_name)}"
    projected = projected_protection_fields(rule)

    if projected == %{} do
      {:ok, :unchanged}
    else
      case http_get(config, path) do
        {:ok, existing} when is_map(existing) ->
          converge_protection(config, path, projected, existing)

        {:ok, other} ->
          {:error, {:protection_readback_invalid, other}}

        {:error, reason} ->
          {:error, {:protection_readback_failed, reason}}
      end
    end
  end

  # Ignore extra server fields to avoid patching every time or overwriting operator additions.
  defp converge_protection(config, path, projected, existing) do
    if Map.take(existing, Map.keys(projected)) == projected do
      {:ok, :unchanged}
    else
      case http_patch(config, path, projected) do
        {:ok, _} -> {:ok, :updated}
        {:error, reason} -> {:error, {:protection_reconcile_failed, reason}}
      end
    end
  end

  # Caller-supplied keys only, stringified for wire comparison. Push whitelist fields support
  # revise_card's lift/push/restore without changing them when protect_main omits them.
  # Status-check fields are owned too: the 2026-08-03 bench merged red CI with checks disabled.
  @protectable_fields ~w(required_approvals dismiss_stale_approvals block_on_rejected_reviews enable_push enable_push_whitelist push_whitelist_usernames enable_status_check status_check_contexts)

  defp projected_protection_fields(rule) do
    for {k, v} <- rule, sk = to_string(k), sk in @protectable_fields, into: %{}, do: {sk, v}
  end

  @doc """
  Requests transfer and returns full_name, or constructs new_owner/name if the response omits it.
  HTTP success (including 202) does not prove completion: target approval may leave it pending.
  A Gitea 1.26 bench preserved issues, PRs, labels, protection and comment attribution, redirected
  the old URL with 301 and derived permissions from destination teams. This function verifies none
  of those effects; callers repointing locally must account for transfer state.
  """
  @spec transfer_repo(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def transfer_repo(repo, new_owner, opts \\ [])
      when is_binary(repo) and is_binary(new_owner) do
    with {:ok, config} <- resolve_config(opts) do
      case http_post(config, "/repos/#{encode_repo(repo)}/transfer", %{new_owner: new_owner}) do
        {:ok, %{"full_name" => full_name}} -> {:ok, full_name}
        {:ok, _} -> {:ok, "#{new_owner}/#{Fleet.Layout.project_name(repo)}"}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Deletes a repository. A missing repository succeeds; callers own confirmation policy.
  """
  @spec delete_repo(String.t(), keyword()) :: :ok | {:error, term()}
  def delete_repo(repo, opts \\ []) when is_binary(repo) do
    with {:ok, config} <- resolve_config(opts) do
      case http_delete(config, "/repos/#{encode_repo(repo)}") do
        {:ok, _} -> :ok
        {:error, {:http, 404, _}} -> :ok
        {:error, _} = err -> err
      end
    end
  end
end
