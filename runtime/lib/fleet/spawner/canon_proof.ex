defmodule Fleet.Spawner.CanonProof do
  @moduledoc """
  Checks catalogue profile compositions and prompt assets before readiness.

  Uses profile loading/composition, validation, SP composition and asset reads.
  It checks defaults and each optional modop individually, not all combinations
  or backend launch.

  It is also the socle's refusal, at boot and in `mix lcars.catalogue.verify`, for every installed
  catalogue: one that carries a file at the path of a socle element (`Fleet.SPBuilder.Socle`), or
  a role whose assembled prompt would not carry a socle element due to it, is refused with the
  catalogue, the role and the element named.
  """

  require Logger

  alias Fleet.CapProfile

  @doc """
  Checks roles in every installed catalogue against that catalogue's image.
  Raises on an empty role list, enumeration failure or invalid composition.
  """
  @spec prove_all!() :: :ok
  def prove_all! do
    roots = Fleet.Catalogue.installed_roots()

    proven =
      Enum.reduce(roots, 0, fn root, acc ->
        acc + prove_catalogue!(root)
      end)

    Logger.info(
      "CanonProof: #{proven} canon roles proven spawn-ready across " <>
        "#{length(roots)} catalogue(s) before readiness"
    )

    :ok
  end

  defp prove_catalogue!(root) do
    case CapProfile.list_from_published(root) do
      {:ok, roles} ->
        refuse_socle_shadows!(root, roles)
        prove_roles!(roles, root)

      {:error, :not_published} ->
        # Without a published image, use the global disk enumeration fallback.
        legacy_prove_all!()
    end
  end

  # A catalogue file at a socle path is never read, and it is refused whether or not a role
  # receives the element: a catalogue hardens on top of the socle, it never replaces it.
  defp refuse_socle_shadows!(root, roles) do
    case Fleet.SPBuilder.socle_shadows(root) do
      [] ->
        :ok

      shadows ->
        due = roles |> Enum.sort() |> Enum.map(&{&1, due_ids(&1, root)})
        lines = Enum.map_join(shadows, "; ", &shadow_line(&1, due))

        raise "Fleet.Spawner.CanonProof: catalogue #{catalogue_label(root)} replaces the " <>
                "socle — #{lines}. The socle (sp_builder/socle.yaml of the system catalogue) " <>
                "is read from the release only: a catalogue adds its own blocks and modes " <>
                "under other names, it never replaces nor withdraws one. Remove the file — " <>
                "fail-loud before readiness"
    end
  end

  defp shadow_line({id, path}, due) do
    concerned = for {role, ids} <- due, id in ids, do: role
    "#{path} at the path of `#{id}` (roles it is due to: #{roles_text(concerned)})"
  end

  defp due_ids(role, root) do
    case CapProfile.load(role, root) do
      {:ok, profile} -> Fleet.SPBuilder.socle_due(profile)
      {:error, _} -> []
    end
  end

  defp roles_text([]), do: "none today"
  defp roles_text(roles), do: Enum.join(roles, ", ")

  defp catalogue_label(nil), do: catalogue_label(Fleet.Catalogue.root())

  defp catalogue_label(root) do
    case Enum.find(Fleet.Catalogue.installed_catalogues(), &(&1.root == root)) do
      %{name: name} -> "`#{name}` (#{root})"
      nil -> root
    end
  end

  defp prove_roles!([], root) do
    raise "Fleet.Spawner.CanonProof: le catalogue #{root} ne declare AUCUN role — rien a prouver " <>
            "signifie que rien ne peut spawner ; deploy casse, fail-loud avant la readiness"
  end

  defp prove_roles!(roles, root) do
    Enum.each(roles, &prove_role!(&1, root))
    length(roles)
  end

  defp legacy_prove_all! do
    case CapProfile.list() do
      {:ok, []} ->
        raise "Fleet.Spawner.CanonProof: cap-profile catalogue is EMPTY — nothing to " <>
                "prove means nothing can spawn; broken deploy, fail-loud before readiness"

      {:ok, roles} ->
        Enum.each(Fleet.Catalogue.installed_roots(), &refuse_socle_shadows!(&1, roles))
        Enum.each(roles, &prove_role!/1)
        length(roles)

      {:error, reason} ->
        raise "Fleet.Spawner.CanonProof: cap-profile catalogue not enumerable " <>
                "(#{inspect(reason)}) — broken deploy, fail-loud before readiness"
    end
  end

  @doc """
  Proves one role: default composition first, then each declared `optional` modop
  individually. Raises with the role and the failing composition on refusal.
  """
  @spec prove_role!(String.t()) :: :ok
  def prove_role!(role) when is_binary(role), do: prove_role!(role, nil)

  @spec prove_role!(String.t(), Path.t() | nil) :: :ok
  def prove_role!(role, root) when is_binary(role) do
    profile = prove_composition!(role, [], root)

    Enum.each(optionals(profile), fn optional ->
      _ = prove_composition!(role, [optional], root)
    end)

    :ok
  end

  @doc """
  The system prompt a pod of `role` would receive from catalogue `root` with its default modops,
  as the spawn assembles it (template, socle blocks it lacks, draft) — or the spawn's refusal.
  The volatile pod identifiers are left at their defaults.
  """
  @spec prompt(String.t(), Path.t() | nil) :: {:ok, String.t()} | {:error, term()}
  def prompt(role, root \\ nil) when is_binary(role) do
    with {:ok, _profile, prompt} <- compose_prompt(role, [], root), do: {:ok, prompt}
  end

  defp compose_prompt(role, extras, root) do
    with {:ok, base} <- CapProfile.load(role, root),
         {:ok, profile} <- resolve_loaded(base, extras),
         :ok <- validate(profile),
         {:ok, sp} <-
           Fleet.SPBuilder.compose(profile, CapProfile.active_modops(profile), []),
         {:ok, draft} <- Fleet.Spawner.Pod.Assets.read_agent_draft(profile),
         {:ok, prompt} <- Fleet.SPBuilder.system_prompt(profile, sp.sp_md, draft),
         {:ok, _protocole} <- Fleet.Spawner.Pod.Assets.read_protocole_user(profile) do
      {:ok, profile, prompt}
    end
  end

  defp prove_composition!(role, extras, root) do
    label = if extras == [], do: "defaults", else: "optional #{inspect(extras)}"

    case compose_prompt(role, extras, root) do
      {:ok, profile, _prompt} ->
        profile

      {:error, reason} ->
        raise "Fleet.Spawner.CanonProof: canon role #{inspect(role)} (#{label}) of catalogue " <>
                "#{catalogue_label(root)} is NOT spawn-ready (#{refusal(reason)}) — a ready " <>
                "daemon would refuse this spawn; broken deploy, fail-loud before readiness"
    end
  end

  defp refusal({:socle_not_received, ids}),
    do:
      "its prompt would not carry the socle #{Enum.join(ids, ", ")} — a socle bundle travels " <>
        "with the modop fragments, so its sp_template.eex must render `@modop_fragments`"

  defp refusal({:socle_modop_withdrawn, ids}),
    do:
      "its modop_set.incompatible names the socle #{Enum.join(ids, ", ")} — a catalogue " <>
        "cannot withdraw the socle from a role"

  defp refusal(reason), do: inspect(reason)

  # Compose the already-loaded profile to preserve its catalogue root;
  # CapProfile.resolve/3 accepts a loader module but no root argument.
  defp resolve_loaded(base, extras) do
    active = CapProfile.default_modops(base) ++ extras

    case CapProfile.compose(base, active) do
      {:ok, composed} -> {:ok, %{composed | active_modops: active}}
      {:error, _} = err -> err
    end
  end

  defp validate(profile) do
    case CapProfile.validate(profile) do
      :ok -> :ok
      {:error, violations} -> {:error, {:cap_profile_invalid, violations}}
    end
  end

  defp optionals(%CapProfile{spec: spec}) do
    case spec do
      %{"modop_set" => %{"optional" => opt}} when is_list(opt) -> opt
      _ -> []
    end
  end
end
