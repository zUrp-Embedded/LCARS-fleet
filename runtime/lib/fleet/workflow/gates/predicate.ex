defmodule Fleet.Workflow.Gates.Predicate do
  @moduledoc """
  Evaluates rule strings against self-reported pod outputs; orchestration belongs
  to `Fleet.Workflow.Gates`.

  Terms are split on uppercase `AND` surrounded by whitespace, then trimmed.
  Comparisons accept a word-character identifier and `>= <= == != > <`.
  A complete integer or float RHS becomes a number; otherwise it remains a string,
  including spaces. There is no quoting: `AND` inside an operand also splits it.

  Ordering requires two numbers. Equality and inequality use Elixir's `==` and
  `!=`; absent, nil or `:__absent__` facts return false for every comparison.
  Other terms look up the entire trimmed text and pass only when its value is true.

  Malformed comparisons may log a warning but still use that lookup fallback:
  `%{"tasks count >= 1" => true}` can therefore satisfy `"tasks count >= 1"`.
  The warning's claim that every delivery is rejected is broader than the behavior.
  Non-string rules or non-map outputs return false.

  Evaluation reads any key of `outputs`; what a CARD may cite is narrower. The workflow-map
  loader reads every rule of a `hard` or `terminal` gate with `terms/1` and `read_term/1`, and
  refuses a malformed comparison and any identifier that is not a system fact
  (`Fleet.Workflow.GateRules`). The examples below show evaluation only: a card citing
  `severity_max` or `all_tests_pass` does not load.
  """

  require Logger

  @ops ~w(>= <= == != > <)

  @doc """
  Evaluates a rule-string (conjunction of `AND` terms) against `outputs`.
  Returns `true` iff all terms are satisfied.

  ## Examples

      iex> alias Fleet.Workflow.Gates.Predicate
      iex> Predicate.eval?("spec_doc_exists AND spec_doc_non_empty",
      ...>   %{"spec_doc_exists" => true, "spec_doc_non_empty" => true})
      true

      iex> Fleet.Workflow.Gates.Predicate.eval?("severity_max != critical",
      ...>   %{"severity_max" => "important"})
      true

      iex> Fleet.Workflow.Gates.Predicate.eval?("tasks_count >= 1", %{"tasks_count" => 0})
      false

      iex> Fleet.Workflow.Gates.Predicate.eval?("all_tests_pass", %{})
      false
  """
  @spec eval?(term(), term()) :: boolean()
  def eval?(rule, outputs) when is_binary(rule) and is_map(outputs) do
    rule
    |> terms()
    |> Enum.all?(&eval_term(&1, outputs))
  end

  # Gates checks rule element types first to distinguish bad cards from failed rules.
  def eval?(_rule, _outputs), do: false

  @doc """
  The trimmed terms of a rule-string, split on ` AND ` exactly as `eval?/2` splits them.

      iex> Fleet.Workflow.Gates.Predicate.terms("outputs_exist AND  outputs_non_empty")
      ["outputs_exist", "outputs_non_empty"]
  """
  @spec terms(String.t()) :: [String.t()]
  def terms(rule) when is_binary(rule),
    do: rule |> String.split(~r/\s+AND\s+/) |> Enum.map(&String.trim/1)

  @doc """
  How `eval?/2` reads one trimmed term: `{:cmp, identifier, op, operand}` for a comparison,
  `{:atom, identifier}` for a bare fact, `{:malformed, term}` for a term that carries an operator
  (`malformed_comparison?/1`) but does not parse as `identifier op operand`. Evaluation looks a
  malformed term up as a whole, like an atom; the loader refuses it.

      iex> Fleet.Workflow.Gates.Predicate.read_term("tasks_count >= 1")
      {:cmp, "tasks_count", ">=", 1}

      iex> Fleet.Workflow.Gates.Predicate.read_term("tasks count >= 1")
      {:malformed, "tasks count >= 1"}
  """
  @spec read_term(String.t()) ::
          {:cmp, String.t(), String.t(), term()} | {:atom, String.t()} | {:malformed, String.t()}
  def read_term(term) when is_binary(term) do
    case Regex.run(~r/^(\w+)\s*(>=|<=|==|!=|>|<)\s*(.+)$/, term) do
      [_, lhs, op, rhs] when op in @ops ->
        {:cmp, lhs, op, operand(String.trim(rhs))}

      _ ->
        if malformed_comparison?(term), do: {:malformed, term}, else: {:atom, term}
    end
  end

  # A malformed term keeps the literal-key fallback: only the warning tells it apart.
  defp eval_term(term, outputs) do
    case read_term(term) do
      {:cmp, lhs, op, operand} ->
        compare(Map.get(outputs, lhs, :__absent__), op, operand)

      {:atom, id} ->
        Map.get(outputs, id) == true

      {:malformed, id} ->
        Logger.warning(
          "Gates.Predicate: rule term #{inspect(id)} carries an operator but does not parse " <>
            "as `identifier op operand` — evaluated as a (false) atom. The gate will reject " <>
            "EVERY delivery until the rule is fixed."
        )

        Map.get(outputs, id) == true
    end
  end

  @doc """
  Whether a term carries a comparison operator standing alone (at an end or between whitespace).
  It does not say the term parses: `read_term/1` does, and evaluation never uses this for a verdict.
  """
  @spec malformed_comparison?(String.t()) :: boolean()
  def malformed_comparison?(term) when is_binary(term),
    do: Regex.match?(~r/(^|\s)(>=|<=|==|!=|>|<)(\s|$)/, term)

  defp operand(rhs) do
    case Integer.parse(rhs) do
      {n, ""} ->
        n

      _ ->
        case Float.parse(rhs) do
          {f, ""} -> f
          _ -> rhs
        end
    end
  end

  # `nil` is absent: it cannot make `!=` pass.
  defp compare(:__absent__, _op, _operand), do: false
  defp compare(nil, _op, _operand), do: false
  defp compare(lhs, "==", operand), do: lhs == operand
  defp compare(lhs, "!=", operand), do: lhs != operand

  defp compare(lhs, op, operand) when is_number(lhs) and is_number(operand) do
    case op do
      ">=" -> lhs >= operand
      "<=" -> lhs <= operand
      ">" -> lhs > operand
      "<" -> lhs < operand
    end
  end

  defp compare(_lhs, _op, _operand), do: false
end
