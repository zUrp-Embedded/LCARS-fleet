defmodule Fleet.Credentials.RoleIdentity do
  @moduledoc """
  Constructs forge-role identities without fallback to the privileged system account.
  for_role/1 requires a non-empty token from RoleToken; it does not validate it with the forge.
  Direct struct construction bypasses that check: enforce_keys requires keys, not valid values.

  A role is named as the forge knows it (`Fleet.CapProfile.role_ref/0`): `{catalogue, role}`
  where a repository is in scope (`Fleet.Catalogue.role_key/2`), a bare name for a system role or
  one that a single catalogue declares.
  """
  alias Fleet.Credentials.RoleToken

  @enforce_keys [:role, :token]
  defstruct [:role, :token]

  @type t :: %__MODULE__{role: String.t(), token: String.t()}

  @doc """
  Resolves the role's forge account through RoleToken and accepts a non-empty token. `role` in the
  struct is the role's name, whatever catalogue it was resolved in.
  Unavailable tokens or invalid role input return role_token_unavailable without a system fallback.
  Authority transport exceptions and catalogue-map construction failures can still propagate.
  """
  @spec for_role(Fleet.CapProfile.role_ref() | nil) ::
          {:ok, t()} | {:error, :role_token_unavailable}
  def for_role(ref) do
    with name when is_binary(name) and name != "" <- role_name(ref),
         token when is_binary(token) and token != "" <- RoleToken.token(ref) do
      {:ok, %__MODULE__{role: name, token: token}}
    else
      _ -> {:error, :role_token_unavailable}
    end
  end

  defp role_name({catalogue, role}) when is_binary(catalogue) and is_binary(role), do: role
  defp role_name(role) when is_binary(role), do: role
  defp role_name(_), do: nil

  @doc """
  Performs a fresh token request, returning {:ok, token} or the detailed cause.
  Unlike for_role/1's collapsed refusal, boot callers can distinguish provisioning defects from
  transient authority/forge failures. Success contains secret material: this is not a token-free
  diagnostic or the saved cause of a previous request, and no fallback identity is supplied.
  """
  @spec token_cause(Fleet.CapProfile.role_ref() | nil) ::
          {:ok, String.t()} | {:error, Fleet.Credentials.Authority.cause() | :no_forge_login}
  defdelegate token_cause(role), to: RoleToken, as: :token_result

  @doc """
  Names <dir>/<forge-login>.gitea_token, or returns :error when login/path resolution fails.
  Does not read or check the file; runtime token requests go through the authority service.
  """
  @spec token_path(Fleet.CapProfile.role_ref()) :: {:ok, Path.t()} | :error
  defdelegate token_path(role), to: RoleToken, as: :path_for

  @doc """
  Resolves a role's forge login through CapProfile.forge_login/1, preserving its errors/raises.
  Forge requests need the tier-prefixed account, not the bare role, to reach provisioned reviewers.
  """
  @spec login(Fleet.CapProfile.role_ref()) :: {:ok, String.t()} | {:error, term()}
  defdelegate login(role), to: Fleet.CapProfile, as: :forge_login

  @doc """
  The `{catalogue, role}` behind a forge `login` (`"system"` for a system role), or
  `{:error, {:login_not_a_role, login}}`.
  """
  @spec role_of_login(String.t()) :: {:ok, {String.t(), String.t()}} | {:error, term()}
  defdelegate role_of_login(login), to: Fleet.CapProfile, as: :role_of_forge_login

  @doc """
  The role's name behind `login` when that account belongs to the catalogue of `repo` (its forge
  org) or to the system; otherwise the login itself. This is the jury's projection: a reviewer is
  one of the project's roles only in the project's catalogue — another catalogue's `engineer` is a
  stranger here, as an unknown human or bot is. Unknown humans/bots stay foreign. A repository
  whose org is not an installed catalogue has no catalogue to hold its reviewers to: any role's
  account is its role there. Installation is read from the same cached maps as the logins.
  """
  @spec role_in(String.t(), String.t()) :: String.t()
  def role_in(login, repo) when is_binary(login) and is_binary(repo) do
    catalogue = Fleet.Catalogue.of_repo(repo)
    installed? = Fleet.CapProfile.catalogue_installed?(catalogue)

    case role_of_login(login) do
      {:ok, {"system", role}} -> role
      {:ok, {^catalogue, role}} -> role
      {:ok, {_other, role}} when not installed? -> role
      _ -> login
    end
  end
end
