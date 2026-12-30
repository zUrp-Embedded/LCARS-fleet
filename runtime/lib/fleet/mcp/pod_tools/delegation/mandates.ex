defmodule Fleet.MCP.PodTools.Delegation.Mandates do
  @moduledoc """
  Who may retire, replace or rewire an org MANDATE (`Fleet.OrgMandate`): the org's lead (the fleet
  operator), never the architect of the member project it runs in — that architect would rewrite
  the org's norm, the drift the org exists to stop. A human is not
  concerned: no pod tool is a human's gesture.

  A mandate is one whose provenance names the org its repository is a member of NOW
  (`Fleet.Project.Org.org_of/2`): a mandate of an org the human has since taken the repository out
  of is an ordinary ticket again. Neither check guesses: a ticket that cannot be read, or an org
  that cannot be, refuses whoever asks about a mandate.

  Both checks read the ticket only while mandate routing is on (`Fleet.OrgMandate.routing?/0` and
  the org lot), and only for a repository some org claims: off, or outside every org, a mandate is
  an ordinary ticket of its project, and nothing is read.
  """

  require Logger

  alias Fleet.OrgMandate
  alias Fleet.Project.Org

  @doc """
  For the architect of `repo`, about to retire, replace or rewire its ticket `n`: `:ok`, or
  `{:error, {:org_mandate, meta}}` when `n` is a mandate of the org `repo` is a member of, or
  `{:error, {:org_campaign, n}}` when it is a campaign of the org (`Fleet.Labels.org_campaign/0`,
  in the site's repository: the site's architect does not close the org's campaigns). A ticket
  that cannot be read (`{:mandate_unverifiable, n}`), or a mandate whose org cannot be
  (`{:org_unverifiable, reason}`), is refused: it may be the org's.
  """
  @spec refuse_member_hand(module(), String.t(), integer() | nil) :: :ok | {:error, term()}
  def refuse_member_hand(_forge, _repo, nil), do: :ok

  def refuse_member_hand(forge, repo, n) when is_integer(n) do
    if on?(), do: member_hand(forge, repo, n, Org.org_of(repo)), else: :ok
  end

  defp member_hand(_forge, _repo, _n, :none), do: :ok

  defp member_hand(forge, repo, n, org) do
    case {provenance(forge, repo, n), org} do
      {:campaign, _} -> {:error, {:org_campaign, n}}
      {:none, _} -> :ok
      {{:error, _} = err, _} -> err
      {{:ok, %{meta: m}}, {:ok, %{meta: meta}}} -> if same?(m, meta), do: refused(meta), else: :ok
      {{:ok, _}, {:error, reason}} -> {:error, {:org_unverifiable, reason}}
    end
  end

  defp refused(meta), do: {:error, {:org_mandate, meta}}

  @doc """
  For the org's lead, about to retire or replace the ticket `n` of `target`, a member of the org
  `meta` charters: `:ok` when `n` is a mandate `meta` issued and `target` is still its member;
  `{:error, {:not_your_mandate, n}}` otherwise — the member's own tickets are not the org's.
  Requires routing on (`:org_mandate_routing_disabled`).
  """
  @spec require_own_mandate(module(), String.t(), integer() | nil, String.t()) ::
          :ok | {:error, term()}
  def require_own_mandate(_forge, _target, nil, _meta), do: :ok

  def require_own_mandate(forge, target, n, meta) when is_integer(n) do
    if on?() do
      with :member <- Org.membership(meta, target),
           {:ok, %{meta: m}} <- provenance(forge, target, n),
           true <- same?(m, meta) do
        :ok
      else
        {:error, {:mandate_unverifiable, _}} = err -> err
        {:error, reason} -> {:error, {:org_unverifiable, reason}}
        _ -> {:error, {:not_your_mandate, n}}
      end
    else
      {:error, :org_mandate_routing_disabled}
    end
  end

  defp on?, do: OrgMandate.routing?() and Org.enabled?()

  defp same?(a, b), do: Org.same_project?(a, b)

  defp provenance(forge, repo, n) do
    case forge.get_issue(repo, n, []) do
      {:ok, issue} ->
        if Fleet.Labels.org_campaign() in Fleet.Forge.Payload.label_names(issue),
          do: :campaign,
          else: OrgMandate.parse(Map.get(issue, "body"))

      other ->
        Logger.warning(
          "Delegation: provenance of #{repo}##{n} unreadable (#{inspect(other)}) — it may be an " <>
            "org mandate: REFUSED"
        )

        {:error, {:mandate_unverifiable, n}}
    end
  end
end
