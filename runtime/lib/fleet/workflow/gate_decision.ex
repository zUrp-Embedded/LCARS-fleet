defmodule Fleet.Workflow.GateDecision do
  @moduledoc """
  Canonical gatekeeper decision vocabulary, shared by rendering and validation, and the one
  reading of a judge's submitted envelope: `unwrap/1` then `validate/1`. MCP's `submit_result`
  checks a live judge's envelope with them, the consumer decides with them; the two cannot read
  the same envelope differently. The wire schema mirror is regression-tested; internal
  `halt_invalid` is excluded.
  """

  @decisions ~w(continue abandon redirect escalate_user halt_wait_input)
  @schema_file "gate-decision.json"

  @doc "Canonical valid decisions in brief-rendering order."
  @spec decisions() :: [String.t()]
  def decisions, do: @decisions

  @doc """
  `{decision, nil}` for a valid envelope, `{"halt_invalid", what_is_wrong}` otherwise: the known
  vocabulary and a nonempty reason first, then gate-decision.json. The reason is written for the
  judge who must correct it. Schema loading can raise.
  """
  @spec validate(term()) :: {String.t(), String.t() | nil}
  def validate(result) when is_map(result) do
    reason = result["reason"]

    # Enum.member?, not `in … and`: OTP 27's cover refuses to compile that form.
    if Enum.member?(@decisions, result["decision"]) and is_binary(reason) and reason != "" do
      case ExJsonSchema.Validator.validate(schema(), result) do
        :ok -> {result["decision"], nil}
        {:error, errors} -> {"halt_invalid", describe_violations(errors)}
      end
    else
      {"halt_invalid", missing_envelope(result)}
    end
  end

  def validate(_), do: {"halt_invalid", "aucun verdict lisible dans le resultat"}

  # Give the judge JSON pointers and messages, capped at 600 characters.
  # Preserve unfamiliar list-entry shapes through inspect.
  defp describe_violations(errors) when is_list(errors) do
    errors
    |> Enum.map_join(" · ", fn
      {msg, path} when is_binary(msg) and is_binary(path) -> "#{path} : #{msg}"
      other -> inspect(other)
    end)
    |> String.slice(0, 600)
  end

  # The caller already established a map; name the first missing/invalid envelope field.
  defp missing_envelope(result) when is_map(result) do
    cond do
      is_nil(result["decision"]) ->
        "cle `decision` absente"

      not Enum.member?(@decisions, result["decision"]) ->
        "`decision` hors vocabulaire : #{inspect(result["decision"])}"

      true ->
        "cle `reason` absente ou vide — un verdict sans motif n'en est pas un"
    end
  end

  defp schema do
    path =
      :code.priv_dir(:lcars_fleet) |> to_string() |> Path.join("workflow/schema/#{@schema_file}")

    Fleet.SchemaCache.resolve_json_schema!({__MODULE__, :schema, path}, path)
  end

  @doc """
  Unwraps one worker envelope; non-map terms are kept for downstream defensive handling. A direct
  decision map is returned as is; a `{"status", "result"}` wrapper gives its inner map, the outer
  status kept only when the inner lacks one; a producer's BLOCKED/NEEDS_CONTEXT status becomes
  `"blocked": true` and an empty summary is filled from its concerns.
  """
  @spec unwrap(term()) :: term()
  def unwrap(%{"decision" => _} = direct), do: direct

  def unwrap(%{"status" => status, "result" => inner}) when is_map(inner),
    do: inner |> Map.put_new("status", status) |> normalize_producer()

  def unwrap(other), do: normalize_producer(other)

  @blocked_statuses ~w(blocked needs_context)

  # After normalization, status is transport metadata and removed; concerns remain.
  defp normalize_producer(m) when is_map(m) do
    m |> block_from_status() |> summary_from_concerns() |> Map.delete("status")
  end

  defp normalize_producer(other), do: other

  # Blocking status wins over explicit blocked:false; comparison ignores case and whitespace.
  defp block_from_status(m) do
    status = m |> Map.get("status") |> safe_str() |> String.downcase() |> String.trim()

    if status in @blocked_statuses, do: Map.put(m, "blocked", true), else: m
  end

  defp summary_from_concerns(m) do
    summary = m |> Map.get("summary") |> safe_str() |> String.trim()

    case {summary, Map.get(m, "concerns")} do
      {"", [_ | _] = concerns} ->
        Map.put(m, "summary", Enum.map_join(concerns, "\n", &"- #{safe_str(&1)}"))

      _ ->
        m
    end
  end

  defp safe_str(nil), do: ""
  defp safe_str(s) when is_binary(s), do: s
  defp safe_str(other), do: inspect(other)
end
