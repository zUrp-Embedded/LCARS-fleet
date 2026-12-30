defmodule Fleet.Pilot.StepRunConsumer.BriefRedirect do
  @moduledoc """
  A brief sent back by its judge goes to the architect as a rewrite, up to `cap/0` times in one
  supersedes lineage; beyond, the redirect is an escalation and the human decides.

  The lineage is read on the forge: a ticket's body names the ticket it supersedes
  (`Fleet.Forge.Protocol.supersedes_line/1`), and a ticket its judge sent back carries the
  `brief_redirect` await marker on its thread. The walk stops at the first ancestor that was not
  sent back. An unreadable lineage escalates: the human decides rather than a loop running on.
  Markers are recognized by their text, not by their author.
  """

  alias Fleet.Forge.Protocol

  @cap 2
  # A guard against a cyclic or runaway chain, far beyond any lineage the cap lets grow.
  @max_depth 20

  @type route ::
          {:rewrite, pos_integer()}
          | {:escalate, {:lineage, [pos_integer()]} | {:unreadable, term()}}

  @doc "Redirects of one lineage the architect handles alone."
  @spec cap() :: pos_integer()
  def cap, do: @cap

  @doc """
  `{:rewrite, rank}` while this redirect is within the cap (rank counts it), else `{:escalate, why}`
  with the lineage oldest first, ending with `n`.
  """
  @spec route(module(), String.t(), pos_integer(), keyword()) :: route()
  def route(forge, repo, n, forge_opts) do
    case prior_redirects(forge, repo, n, forge_opts, [], @max_depth) do
      {:ok, prior} when length(prior) < @cap -> {:rewrite, length(prior) + 1}
      {:ok, prior} -> {:escalate, {:lineage, prior ++ [n]}}
      {:error, reason} -> {:escalate, {:unreadable, reason}}
    end
  end

  @doc "The line the architect's forge comment carries for a redirect it handles alone."
  @spec rank_line(pos_integer()) :: String.t()
  def rank_line(rank),
    do: "\n\n_Renvoi #{rank}/#{@cap} de cette lignée de briefs ; au-delà, ton humain tranche._"

  @doc "The lead of a redirect the cap hands to the human."
  @spec escalation_lead({:lineage, [pos_integer()]} | {:unreadable, term()}) :: String.t()
  def escalation_lead({:lineage, chain}) do
    "⚠ **Renvoi n° #{length(chain)} de cette lignée de briefs** (" <>
      Enum.map_join(chain, " → ", &"##{&1}") <>
      ") : au-delà de #{@cap}, ce n'est plus une réécriture de routine, ton humain tranche.\n\n"
  end

  def escalation_lead({:unreadable, reason}) do
    "⚠ **La lignée de ce brief n'a pas pu être lue** (`#{inspect(reason)}`) : le plafond de " <>
      "renvois n'est pas vérifiable, ton humain tranche.\n\n"
  end

  # Ancestors of n that their judge sent back, oldest first.
  defp prior_redirects(_forge, _repo, _n, _opts, acc, 0), do: {:ok, acc}

  defp prior_redirects(forge, repo, n, opts, acc, depth) do
    with {:ok, issue} <- forge.get_issue(repo, n, opts) do
      case Protocol.parse_supersedes(issue["body"]) do
        nil -> {:ok, acc}
        k -> ancestor(forge, repo, k, opts, acc, depth)
      end
    end
  end

  defp ancestor(forge, repo, k, opts, acc, depth) do
    with {:ok, comments} <- forge.list_comments(repo, k, opts) do
      if Enum.any?(comments, &Protocol.brief_redirect_marker?(&1["body"])),
        do: prior_redirects(forge, repo, k, opts, [k | acc], depth - 1),
        else: {:ok, acc}
    end
  end
end
