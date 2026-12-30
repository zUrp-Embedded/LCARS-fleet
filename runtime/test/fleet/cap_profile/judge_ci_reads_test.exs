defmodule Fleet.CapProfile.JudgeCiReadsTest do
  @moduledoc """
  The PR judges read the CI runs a producer cites as proof, and judge nothing they could choose.

    - `qualifier` and `reviewer`, resolved from `fleet` and from the regenerated `embedded`, are
      granted `project_ci_runs` and `project_ci_log` — the server refuses any tool outside
      `scope.allowedTools`, so the grant IS the access;
    - no judge of any catalogue of the repository is granted `project_ci_rerun` or `ci_trial`: a
      judge that reran or dispatched its own proof would choose what it measures;
    - the prompts of `qualifier` and `reviewer` say when to read a cited run, and that an
      unreadable run, or one that does not say what is claimed, goes into the verdict;
    - `scoper` and `gatekeeper` are left as they were: neither the reads nor the instruction.

  The judges are found the way the prompt composition finds them (`Socle.judge?/2`), so a judge
  added later is held to the same rule. Prose wraps anywhere: prompts are compared with their
  whitespace folded.
  """
  use ExUnit.Case, async: true

  alias Fleet.CapProfile
  alias Fleet.CapProfile.Catalog
  alias Fleet.SPBuilder.Socle

  @repo Path.expand("../../../..", __DIR__)
  @fleet Path.join(@repo, "runtime/priv/catalogue")
  @embedded Path.join(@repo, "catalogues/embedded")

  @reads ["mcp__fleet__project_ci_runs", "mcp__fleet__project_ci_log"]
  @forbidden ["mcp__fleet__project_ci_rerun", "mcp__fleet__ci_trial"]
  @pr_judges ["qualifier", "reviewer"]

  # The instruction, in the words both prompts share: when to read, with what, what to report.
  @instruction [
    "**Un run que le producteur cite comme preuve, tu le lis avant de t'appuyer dessus.**",
    "un run, un essai ou un résultat de CI",
    "**`project_ci_runs`**",
    "**`project_ci_log`**",
    "Un run cité que tu ne trouves pas ou que tu ne peux pas lire, ou qui ne dit pas ce que " <>
      "le producteur affirme, **se rapporte dans ton verdict**",
    "Il ne se crédite pas sur parole.",
    "tu ne relances rien et tu ne déclenches aucun run"
  ]

  # Every catalogue of the repository: the one the runtime ships, and those under `catalogues/`.
  defp catalogues do
    others =
      [@repo, "catalogues", "*", "catalogue.yaml"]
      |> Path.join()
      |> Path.wildcard()
      |> Enum.map(&Path.dirname/1)

    [@fleet | others]
  end

  defp resolved!(role, root) do
    assert {:ok, profile} = CapProfile.resolve(CapProfile, role, [], root),
           "#{role} does not resolve in #{root}"

    profile
  end

  defp allowed(%CapProfile{spec: spec}), do: get_in(spec, ["scope", "allowedTools"]) || []

  # The spawnable roles of `root`, its own and the system's, resolved; the judges among them.
  defp judges(root) do
    {:ok, index} = Catalog.snapshot_roles(Fleet.Catalogue.tree_scope(root, :cap_profiles))
    card_judges = Socle.card_judges(root)

    index
    |> Enum.filter(fn {_role, raw} -> Catalog.spawnable?(raw) end)
    |> Enum.map(fn {role, _raw} -> {role, resolved!(role, root)} end)
    |> Enum.filter(fn {_role, profile} -> Socle.judge?(profile, card_judges) end)
  end

  defp flat(text), do: String.replace(text, ~r/\s+/, " ")

  defp prompt(role, root),
    do: role |> Fleet.SPBuilder.sp_draft_path(root) |> File.read!() |> flat()

  describe "the PR judges read their project's CI" do
    for {name, root} <- [fleet: @fleet, embedded: @embedded], role <- @pr_judges do
      test "#{role} of #{name} is granted project_ci_runs and project_ci_log" do
        tools = allowed(resolved!(unquote(role), unquote(root)))

        for tool <- @reads do
          assert tool in tools, "#{unquote(role)} of #{unquote(name)} lacks #{tool}"
        end
      end
    end
  end

  describe "no judge reruns or dispatches a run" do
    test "every catalogue of the repository has judges, the four of fleet among them" do
      assert @embedded in catalogues()
      fleet = Enum.map(judges(@fleet), &elem(&1, 0))

      for role <- ~w(gatekeeper qualifier reviewer scoper) do
        assert role in fleet, "#{role} is not seen as a judge of fleet: #{inspect(fleet)}"
      end

      for root <- catalogues(), do: assert(judges(root) != [], "no judge found in #{root}")
    end

    test "no judge profile grants project_ci_rerun or ci_trial" do
      for root <- catalogues(), {role, profile} <- judges(root), tool <- @forbidden do
        refute tool in allowed(profile), "judge #{role} of #{root} is granted #{tool}"
      end
    end
  end

  describe "the PR judges' prompts say when to read a run" do
    for {name, root} <- [fleet: @fleet, embedded: @embedded], role <- @pr_judges do
      test "#{role} of #{name}: a cited run is read before it is relied on, a gap is reported" do
        sp = prompt(unquote(role), unquote(root))

        for phrase <- @instruction do
          assert sp =~ phrase, "#{unquote(role)} of #{unquote(name)} lost: #{phrase}"
        end
      end
    end
  end

  describe "scoper and gatekeeper are left as they were" do
    for {name, root} <- [fleet: @fleet, embedded: @embedded], role <- ~w(scoper gatekeeper) do
      test "#{role} of #{name}: neither the reads nor the instruction" do
        tools = allowed(resolved!(unquote(role), unquote(root)))

        for tool <- @reads do
          refute tool in tools, "#{unquote(role)} of #{unquote(name)} is granted #{tool}"
        end

        sp = prompt(unquote(role), unquote(root))
        refute sp =~ "project_ci_log"
        refute sp =~ "Un run que le producteur cite comme preuve"
      end
    end
  end
end
