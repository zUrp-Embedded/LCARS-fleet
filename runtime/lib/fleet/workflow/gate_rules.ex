defmodule Fleet.Workflow.GateRules do
  @moduledoc """
  What a card's gate rules may cite, checked when the card loads (`Fleet.Workflow.Loader`).

  A rule of a `hard` or `terminal` gate is evaluated on a worker step only, against the system
  facts and every free top-level key of the pod's own result
  (`Fleet.Pilot.StepRunConsumer.GateEngine`). Nothing validates those free keys: a rule citing one
  is a gate the producer opens itself, and a typo is a gate nobody passes (an absent fact is
  false). So a rule may cite SYSTEM FACTS only — `citable_facts/0`, computed from the modules that
  derive them, never listed here — and only facts the step produces:

  - `outputs_exist`, `outputs_non_empty` (`Fleet.Workflow.StepOutputs`): on a step that declares
    `outputs`;
  - `diff_within_bound` (`Fleet.Workflow.DocBound`): on a step whose delivery is viewed against the
    doc bound, i.e. not one that declares `outputs` AND cites the output facts — that delivery is
    viewed for its outputs (`Fleet.Pilot.StepRunConsumer`, `judged_view`);
  - none on a step declaring `brief_kind: judge`: a judge's gate evaluates no rule.

  A term carrying an operator that does not parse as a comparison (`Gates.Predicate.read_term/1`)
  is refused on its own, before its identifier is read. A `soft` gate's rules are text for its
  gatekeeper and are not checked.

  Not read here: the step role's cap-profile. A role that is no producer (`deliverable_mode` other
  than `git_native`) delivers no commit, so no system fact is derived for it; that refusal needs
  the role catalogue and lives in `Fleet.Workflow.CatalogueGuards.validate_card_steps!/1`.
  """

  alias Fleet.Workflow.{DocBound, StepOutputs}
  alias Fleet.Workflow.Gates.Predicate

  @type refusal :: {:error, step :: String.t(), rule :: String.t(), why :: String.t()}

  @doc "The facts a rule may cite: every system fact, as the modules that derive them name them."
  @spec citable_facts() :: [String.t()]
  def citable_facts, do: StepOutputs.system_keys() ++ DocBound.system_keys()

  @doc """
  The rules a step's gate evaluates: those of a `hard` or `terminal` gate, `[]` for any other
  gate (a `soft` one hands its rules to a gatekeeper as text) or none.
  """
  @spec evaluated_rules(term()) :: [String.t()]
  def evaluated_rules(%{"gate" => %{"type" => type, "rules" => rules}})
      when type in ["hard", "terminal"] and is_list(rules),
      do: Enum.filter(rules, &is_binary/1)

  def evaluated_rules(_spec), do: []

  @doc """
  Checks every step of a normalized card: `:ok`, or the first refusal, steps in name order.
  `citable` defaults to `citable_facts/0`; it is a parameter so that a test can withdraw a fact
  from its source.
  """
  @spec check(map(), [String.t()]) :: :ok | refusal()
  def check(%{"steps" => steps}, citable \\ citable_facts()) when is_map(steps) do
    steps
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.find_value(:ok, fn {step, spec} ->
      case check_step(spec, citable) do
        :ok -> nil
        {:error, rule, why} -> {:error, step, rule, why}
      end
    end)
  end

  defp check_step(spec, citable) do
    spec
    |> evaluated_rules()
    |> Enum.find_value(:ok, fn rule ->
      case rule |> Predicate.terms() |> Enum.find_value(&term_flaw(&1, spec, citable)) do
        nil -> nil
        why -> {:error, rule, why}
      end
    end)
  end

  # nil for a term the step can be judged on, else why it cannot.
  defp term_flaw(term, spec, citable) do
    case Predicate.read_term(term) do
      {:malformed, _} ->
        "holds a comparaison mal écrite, #{inspect(term)}: it carries an operator but does not " <>
          "parse as `identifier op operand` — it would be read as a fact named by its whole " <>
          "text, always absent, and the gate would refuse every delivery"

      {:cmp, id, _op, _operand} ->
        fact_flaw(id, spec, citable)

      {:atom, id} ->
        fact_flaw(id, spec, citable)
    end
  end

  defp fact_flaw(id, spec, citable) do
    if id in citable do
      case unproduced(id, spec) do
        nil -> nil
        why -> "cites the system fact `#{id}`, which this step does not produce: #{why}"
      end
    else
      "cites `#{id}`, which is not a system fact (citable: " <>
        Enum.map_join(citable, ", ", &"`#{&1}`") <>
        ") — any other key comes from the producer's own result: the gate would be one the " <>
        "producer opens itself, or, misspelt, one no delivery passes"
    end
  end

  defp unproduced(id, spec) do
    cond do
      Map.get(spec, "brief_kind") == "judge" ->
        "it declares `brief_kind: judge`, and a judge's gate evaluates no rule"

      id in StepOutputs.system_keys() and StepOutputs.patterns(spec) == :none ->
        "it declares no `outputs`"

      id in DocBound.system_keys() and match?({:ok, _}, StepOutputs.judged_patterns(spec)) ->
        "it declares `outputs` and its rules cite the output facts, so its delivery is viewed " <>
          "for its outputs, never against the doc bound"

      true ->
        nil
    end
  end
end
