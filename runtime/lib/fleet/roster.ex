defmodule Fleet.Roster do
  # Own boundary so roster projection carries its Credentials dependency rather than the OTP root.
  use Boundary,
    deps: [Fleet.CapProfile, Fleet.Catalogue, Fleet.Credentials, Fleet.ReleaseDoor],
    exports: []

  @moduledoc """
  Reads the forge-role logins a catalogue declares and projects provisioning data without
  starting a fleet. CapProfile owns metadata.forge_identity (absent defaults true) and
  forge-login derivation. Derivation avoids hand-maintained role lists drifting, as
  eng_doc/scribe did with role_token_unavailable, and supports catalogues beyond the bundled one.

  The catalogue selects names; the tofu recipe retains account permissions, org/team layout
  and restrictions on hooks/imports. This module emits data, never a recipe granting authority.

  Every reader swaps the global :lcars_fleet/:catalogue_root for its duration and restores it
  after: global application state, not isolated from concurrent readers/writers.
  """

  @doc """
  Forge LOGINS of the catalogue at `root`'s roles (`<catalogue>_<role>`, `system_<role>`), sorted.

  These are the account names a human login must never take: the human converger compares
  against them, so a bare role name here would let `fleet_engineer` through as a human.
  A root declaring no catalogue name is an error, never the merged system roles alone.
  Login projection errors can raise despite the error-return spec; report/1 catches them.
  """
  @spec logins(Path.t()) :: {:ok, [String.t()]} | {:error, term()}
  def logins(root) when is_binary(root) do
    with_root(root, fn ->
      with {:ok, cat} <- catalogue_name(),
           {:ok, roles} <- Fleet.CapProfile.forge_identity_roles(),
           {:ok, login_of} <- login_projection(cat) do
        {:ok, roles |> Enum.map(login_of) |> Enum.sort()}
      end
    end)
  end

  @doc """
  What `lcars tool roles` prints for `root`: `{:ok, logins}` (never empty), or `{:error, line}`
  with the stderr diagnostic. A raised projection is an error too, so the caller never prints
  half a roster: the human converger reads a missing login as a human it may admit.
  """
  @spec report(Path.t()) :: {:ok, [String.t(), ...]} | {:error, String.t()}
  def report(root) when is_binary(root) do
    case logins(root) do
      {:ok, []} -> {:error, "catalogue #{root}: no role login declared"}
      {:ok, logins} -> {:ok, logins}
      {:error, reason} -> {:error, "catalogue #{root}: roster unreadable (#{inspect(reason)})"}
    end
  rescue
    e -> {:error, "catalogue #{root}: roster unreadable (#{Exception.message(e)})"}
  end

  @doc """
  Forge recipe inputs from root.

      %{"roles" => [...], "system_roles" => [...],
        "writers" => [...], "judges" => [...], "externals" => [...],
        "role_names" => %{login => role}, "org" => name, "system_account" => login}

  CapProfile's seat?/judge? flags partition externals, non-seat judges and remaining writers.
  Logins beginning system_ form system_roles; other logins form roles. role_names supplies account
  full_name, org is the catalogue name, and system_account comes from ForgeIdentity.
  Login projection errors can raise despite the error-return spec.
  """
  @spec tfvars(Path.t()) :: {:ok, map()} | {:error, term()}
  def tfvars(root) when is_binary(root), do: with_root(root, &read_tfvars/0)

  defp read_tfvars do
    with {:ok, roster} <- Fleet.CapProfile.forge_roster(),
         {:ok, cat} <- catalogue_name(),
         {:ok, login_of} <- login_projection(cat) do
      names = Map.new(roster, fn r -> {login_of.(r.name), r.name} end)

      {system_logins, business_logins} =
        roster
        |> Enum.map(&login_of.(&1.name))
        |> Enum.split_with(&String.starts_with?(&1, "system_"))

      {:ok,
       %{
         # Instance-wide system accounts must not be recreated for each catalogue enrollment.
         "roles" => business_logins,
         "system_roles" => system_logins,
         "writers" =>
           roster |> Enum.reject(&(&1.seat? or &1.judge?)) |> Enum.map(&login_of.(&1.name)),
         "judges" =>
           roster
           |> Enum.filter(&(&1.judge? and not &1.seat?))
           |> Enum.map(&login_of.(&1.name)),
         "externals" => roster |> Enum.filter(& &1.seat?) |> Enum.map(&login_of.(&1.name)),
         # Lets DEFAULT_SHOW_FULL_NAME display the role while API/URLs retain the login prefix.
         "role_names" => names,
         "org" => cat,
         # Keep the recipe's owner account aligned with commit identity and default push account.
         "system_account" => Fleet.Credentials.ForgeIdentity.system_identity().name
       }}
    end
  end

  defp with_root(root, fun) do
    prev = Application.fetch_env(:lcars_fleet, :catalogue_root)
    Application.put_env(:lcars_fleet, :catalogue_root, root)

    try do
      fun.()
    after
      restore(prev)
    end
  end

  # The logins of THIS root's catalogue, installed or not (an enrolment runs before the install):
  # the tier prefix survives profile overrides (architect remains system_architect), and a role
  # another catalogue also declares is this one's. CapProfile checks role syntax and login length.
  defp login_projection(cat) do
    {:ok,
     fn role ->
       case Fleet.CapProfile.forge_login_in(cat, role) do
         {:ok, login} ->
           login

         {:error, reason} ->
           raise "Fleet.Roster: no forge login for #{role}: #{inspect(reason)}"
       end
     end}
  end

  defp catalogue_name do
    case Fleet.Catalogue.name() do
      n when is_binary(n) -> {:ok, n}
      _ -> {:error, :catalogue_declares_no_name}
    end
  end

  @doc """
  Prints tfvars JSON on stdout and halts 0; returned errors or empty business roles halt 1
  with stderr diagnostics (even if system_roles is nonempty).

      bin/lcars_fleet eval 'Fleet.Roster.eval_tfvars("/cat")'
  """
  @spec eval_tfvars(Path.t()) :: no_return()
  def eval_tfvars(root) when is_binary(root) do
    # Keep logs out of JSON consumed by roles.auto.tfvars.json and provision-lib's jq.
    Fleet.ReleaseDoor.claim_stdout!()

    case tfvars(root) do
      {:ok, %{"roles" => []}} ->
        IO.puts(
          :stderr,
          "catalogue #{root}: no role declares a forge identity — nothing to enroll"
        )

        System.halt(1)

      {:ok, vars} ->
        IO.puts(Jason.encode!(vars, pretty: true))
        System.halt(0)

      {:error, reason} ->
        IO.puts(:stderr, "catalogue #{root}: roster unreadable (#{inspect(reason)})")
        System.halt(1)
    end
  end

  @doc """
  Prints report/1: one role LOGIN per line and halt 0, or its diagnostic on stderr and halt 1.

      bin/lcars_fleet eval 'Fleet.Roster.eval_main("/cat")'

  Stdout is read by the human converger as the reserved logins: diagnostics there would become
  reserved names, and names missing from it would be admitted as humans.
  """
  @spec eval_main(Path.t()) :: no_return()
  def eval_main(root) when is_binary(root) do
    Fleet.ReleaseDoor.claim_stdout!()

    case report(root) do
      {:ok, logins} ->
        for login <- logins, do: IO.puts(login)
        System.halt(0)

      {:error, line} ->
        IO.puts(:stderr, line)
        System.halt(1)
    end
  end

  defp restore(:error), do: Application.delete_env(:lcars_fleet, :catalogue_root)
  defp restore({:ok, value}), do: Application.put_env(:lcars_fleet, :catalogue_root, value)
end
