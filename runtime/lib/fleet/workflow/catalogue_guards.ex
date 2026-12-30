defmodule Fleet.Workflow.CatalogueGuards do
  @moduledoc """
  Card checks used by Pilot.Application at boot and by CatalogueVerify before provisioning.
  Checks loaded card juries and the verdict floor every card with a jury must hold, worker
  self-judgement, gate rules on a role that is never judged on
  them and default-card loading; absence of a workshop card is only a warning. CardRoles
  separately inventories role references.
  """

  require Logger

  alias Fleet.Workflow.Loader

  # Keep each default card scope paired with its root for role resolution, avoiding a peer's image.
  defp card_scopes([]) do
    Enum.map(Loader.card_scopes(), &{[workflow_maps_root: &1.dir], &1.root})
  end

  # Explicit opts use one card scope but nil role root, even if opts includes catalogue_root.
  defp card_scopes(opts), do: [{opts, nil}]

  # The verdict floor of a card with a jury: a finding at least this severe refuses the PR even
  # when the juror who measured it approves. It lives here, not in a catalogue, because a
  # catalogue may only harden it (`minor`), never lower it: the schema keeps `verdict_policy`
  # optional for the jury-less cards, which have no threshold to hold.
  @jury_floor "important"

  @doc """
  Checks loaded cards' top-level jury roles resolve as judges, and that a card with a jury
  declares `verdict_policy.block_at` at the floor (`#{@jury_floor}`) or stricter. A jury-less card
  holds no threshold. Explicit opts use the default role root.
  """
  @spec validate_card_juries!(keyword()) :: :ok
  def validate_card_juries!(opts \\ []) do
    for {scope, root} <- card_scopes(opts),
        map_name <- Loader.canon_names!(scope),
        card = Loader.load!(map_name, scope) do
      for role <- card["jury"] || [],
          do: validate_jury_role!(Fleet.CapProfile.load(role, root), map_name, role)

      validate_jury_floor!(map_name, card)
    end

    :ok
  end

  @doc "The severity floor a card with a jury must block at, or below (stricter)."
  @spec jury_floor() :: String.t()
  def jury_floor, do: @jury_floor

  # Severities are ordered weakest first: the floor and every one before it are as strict or more.
  defp floor_or_stricter do
    severities = Fleet.FindingsWire.severities()
    Enum.take(severities, Enum.find_index(severities, &(&1 == @jury_floor)) + 1)
  end

  defp validate_jury_floor!(map_name, %{"jury" => [_ | _] = jury} = card) do
    accepted = floor_or_stricter()

    case below_floor(card["verdict_policy"], accepted) do
      nil ->
        :ok

      declared ->
        choices = Enum.map_join(accepted, " or ", &"`#{&1}`")

        raise "catalogue: workflow map #{map_name} has a jury #{inspect(jury)} and declares " <>
                "#{declared} — a card with a jury must declare `verdict_policy.block_at` at " <>
                "`#{@jury_floor}` or stricter (#{choices}): a juror's approval must not carry " <>
                "a finding that will cost. The floor is not a catalogue's to lower. Fix the card."
    end
  end

  defp validate_jury_floor!(_map_name, _card), do: :ok

  # What the card declares below the floor, said as the refusal quotes it; nil when it holds.
  defp below_floor(%{"block_at" => at}, accepted) when is_binary(at),
    do: if(at in accepted, do: nil, else: "`block_at: #{at}`")

  defp below_floor(_policy, _accepted), do: "no `verdict_policy`"

  defp validate_jury_role!({:ok, cp}, map_name, role) do
    kind = Fleet.CapProfile.brief_kind(cp)

    unless kind == "judge" do
      raise "catalogue: workflow map #{map_name} jury contains #{inspect(role)} whose cap-profile " <>
              "is NOT a judge (brief_kind=#{inspect(kind)}) — the jury must be judge roles. Fix the card."
    end
  end

  defp validate_jury_role!({:error, reason}, map_name, role) do
    raise "catalogue: workflow map #{map_name} jury contains #{inspect(role)} that does NOT resolve " <>
            "to a cap-profile (#{inspect(reason)}) — a non-role login in a jury WEDGES at dispatch " <>
            "(no cap-profile → :no_role). Fix the card."
  end

  @doc "Warns when a catalogue ships no card with a `face: workshop` producer — a legitimate deployment, said."
  # Workshop selection comes from the producer's face; duplicate-claimant rejection belongs to Loader.
  @spec validate_workshop_card!(keyword()) :: :ok
  def validate_workshop_card!(opts \\ []) do
    for {scope, _root} <- card_scopes(opts) do
      if Loader.workshop_card_name(scope) == nil do
        Logger.warning(
          "catalogue: no doc card in #{inspect(Keyword.get(scope, :workflow_maps_root))} — no " <>
            "card there carries a `face: workshop` producer, so this catalogue serves NO " <>
            "`destination/workshop` ticket. Ship one, or route those tickets elsewhere."
        )
      end
    end

    :ok
  end

  # Unlike role guards, the default-card guard honors explicit catalogue_root to read its manifest.
  defp default_card_scopes([]),
    do: Enum.map(Loader.card_scopes(), &{[workflow_maps_root: &1.dir], &1.root})

  defp default_card_scopes(opts), do: [{opts, Keyword.get(opts, :catalogue_root)}]

  @doc "Loads the manifest's default card; skips non-binary roots or default names (including absent explicit root)."
  # Checking name membership alone does not exercise Loader's YAML/schema/graph checks.
  @spec validate_default_card_loads!(keyword()) :: :ok
  def validate_default_card_loads!(opts \\ []) do
    for {scope, root} <- default_card_scopes(opts),
        is_binary(root),
        card_name = Fleet.Catalogue.default_card(root),
        is_binary(card_name) do
      _ = Loader.load!(card_name, scope)
    end

    :ok
  end

  @doc """
  Judges each catalogue's default doc bound (`doc_bound` in its manifest,
  `Fleet.Catalogue.doc_bound/1`) by the rules of a project's (`Fleet.Workflow.DocBound.parse/1`):
  an invalid one raises, naming the manifest and the cause. A catalogue that declares none
  passes — its projects then need their own. Every installed root, or the explicit
  `:catalogue_root` alone.
  """
  @spec validate_doc_bound!(keyword()) :: :ok
  def validate_doc_bound!(opts \\ []) do
    roots =
      case Keyword.get(opts, :catalogue_root) do
        nil -> Fleet.Catalogue.installed_roots()
        root -> [root]
      end

    # A root without its manifest is `Fleet.Catalogue.verify!/0`'s refusal, not this guard's.
    for root <- roots,
        File.regular?(Path.join(root, Fleet.Catalogue.manifest_file())),
        do: validate_root_doc_bound!(root)

    :ok
  end

  defp validate_root_doc_bound!(root) do
    manifest = Path.join(root, Fleet.Catalogue.manifest_file())

    case Fleet.Catalogue.doc_bound(root) do
      :none ->
        :ok

      {:ok, block} ->
        case Fleet.Workflow.DocBound.parse(block) do
          {:ok, _bound} ->
            :ok

          {:error, why} ->
            raise "catalogue: #{manifest} declares an invalid default `doc_bound` (#{why}) — " <>
                    "boot refused. Every project of this catalogue that declares no bound would " <>
                    "take it: fix it, or remove the key (its projects then need their own)."
        end

      {:error, reason} ->
        raise "catalogue: #{manifest} unreadable while reading its default `doc_bound` " <>
                "(#{inspect(reason)}) — boot refused."
    end
  end

  @doc """
  Resolves binary step roles and rejects worker roles on the card's top-level jury, and a gate
  whose rules its role is never judged on (a judge, or a role that delivers no commit); non-binary
  roles are skipped.
  """
  @spec validate_card_steps!(keyword()) :: :ok
  def validate_card_steps!(opts \\ []) do
    for {scope, root} <- card_scopes(opts),
        map_name <- Loader.canon_names!(scope),
        card = Loader.load!(map_name, scope),
        {step_name, spec} <- card["steps"] || %{},
        role = Map.get(spec, "role"),
        is_binary(role) do
      case Fleet.CapProfile.load(role, root) do
        {:ok, cp} ->
          refute_self_judgement!(map_name, step_name, role, cp, card["jury"])
          refute_unproduced_facts!(map_name, step_name, role, cp, spec)

        {:error, reason} ->
          raise "catalogue: workflow map #{map_name} step #{inspect(step_name)} has role " <>
                  "#{inspect(role)} that does NOT resolve to a cap-profile (#{inspect(reason)}) — a bad " <>
                  "canon role WEDGES at dispatch (CapProfile.resolve → :not_found, stuck ticket). Fix the card."
      end
    end

    :ok
  end

  # A gate's rules cite system facts only (`Fleet.Workflow.GateRules`, at load), and those are
  # derived from the commit a producer delivers. A role that delivers no commit, or that the step
  # runs as a judge, gets none of them: its gate could pass no delivery.
  defp refute_unproduced_facts!(map_name, step_name, role, cp, spec) do
    rules = Fleet.Workflow.GateRules.evaluated_rules(spec)
    kind = Map.get(spec, "brief_kind") || Fleet.CapProfile.brief_kind(cp)

    case unproduced_flaw(rules, kind, Fleet.CapProfile.deliverable_mode(cp)) do
      nil ->
        :ok

      flaw ->
        raise "catalogue: workflow map #{map_name} step #{inspect(step_name)} gates on " <>
                "#{inspect(rules)}, but its role #{inspect(role)} #{flaw} — the gate would " <>
                "refuse every delivery. Give the step a producer role, or drop its rules."
    end
  end

  defp unproduced_flaw([], _kind, _mode), do: nil

  defp unproduced_flaw(_rules, "judge", _mode),
    do: "runs as a judge, and a judge's gate evaluates no rule"

  defp unproduced_flaw(_rules, _kind, "git_native"), do: nil

  defp unproduced_flaw(_rules, _kind, mode),
    do:
      "is no producer (deliverable_mode=#{inspect(mode)}, not \"git_native\"): it delivers " <>
        "no commit, so no system fact is derived for it"

  # A worker must not approve its own delivery. Judge steps can also sit on the card jury
  # (a reviewer step on a card whose jury holds reviewer): role kind, not step position, decides
  # this restriction.
  defp refute_self_judgement!(map_name, step_name, role, cp, jury) do
    if Fleet.CapProfile.brief_kind(cp) == "worker" and is_list(jury) and role in jury do
      raise "catalogue: workflow map #{map_name} step #{inspect(step_name)} PRODUCES as " <>
              "#{inspect(role)}, and #{inspect(role)} is also in that card's jury " <>
              "#{inspect(jury)} — the producer would review its own PR and its approval would " <>
              "count toward the seal. Nothing downstream can tell that apart from a real review. " <>
              "Remove the role from the jury, or give the step a different producer."
    end

    :ok
  end
end
