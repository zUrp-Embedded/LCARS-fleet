defmodule Fleet.OrgMandate do
  use Boundary, deps: [], exports: []

  @moduledoc """
  The provenance of an org MANDATE: a ticket the org's lead (the fleet operator) opened in a member
  project (`Fleet.Project.Org`), `meta` naming the project that charters the org. Shared by MCP, which writes it, and Pilot, which routes on it.

  The provenance rides in the ticket's BODY, written by the system when the ticket is created —
  atomically with it, before any poll can see the ticket — as one machine line:

      <!-- lcars:org-mandate meta=fleet/site parent=12 -->

  `meta` is the meta-project in full, `parent` the campaign ticket in the meta-project (`-` when
  none). It counts only as the body's SYSTEM TRAILER: its last line, or the line just before a
  last `<!-- lcars-op:... -->` line — where the system writes it, after everything an agent
  supplied. And no agent text carries its vocabulary (`forged?/1`, refused by every tool that
  composes a ticket): no pod tool rewrites an issue body, so an agent can neither forge nor
  remove a provenance; a human can, on purpose. The `lcars-org-mandate` label
  (`Fleet.Labels.org_mandate/0`) is for the eye only.
  """

  @vocabulary "lcars:org-mandate"
  @marker ~r/\A<!-- lcars:org-mandate meta=([A-Za-z0-9._-]+\/[A-Za-z0-9._-]+) parent=(\d+|-) -->\z/
  @op_marker ~r/\A<!-- lcars-op:[0-9a-f]+ -->\z/

  @type t :: %{meta: String.t(), parent: pos_integer() | nil}

  @doc """
  Whether mandates route to the org's lead (`:pilot_org_mandate_routing`, default false;
  `LCARS_ORG_ROUTING`): who is woken on a waiting mandate, who may retire or replace one. It
  stands on the mandates lot (`:mcp_org_mandates`): the tools the org's lead answers with are
  that lot's, so routing without them would wake a lead that cannot act. Its readers
  also require the org lot itself (`Fleet.Project.Org.enabled?/0`).
  """
  @spec routing?() :: boolean()
  def routing? do
    Application.get_env(:lcars_fleet, :pilot_org_mandate_routing, false) == true and mandates?()
  end

  @doc "Whether the org's lead opens mandates (`:mcp_org_mandates`, default false)."
  @spec mandates?() :: boolean()
  def mandates?, do: Application.get_env(:lcars_fleet, :mcp_org_mandates, false) == true

  @doc """
  Whether the org follows its CAMPAIGNS (`:pilot_org_campaigns`, default false;
  `LCARS_ORG_CAMPAIGNS`): a campaign ticket lists its mandates, the system reports their arrival
  there and tells the org's lead. It stands on routing (`routing?/0`): a campaign's mandates
  are the org's to arbitrate.
  """
  @spec campaigns?() :: boolean()
  def campaigns? do
    routing?() and Application.get_env(:lcars_fleet, :pilot_org_campaigns, false) == true
  end

  @entry ~r/^<!-- lcars:org-campaign-entry mandate=([A-Za-z0-9._-]+\/[A-Za-z0-9._-]+)#(\d+) -->\r?$/m

  @doc """
  The machine line the system writes on a campaign ticket for each mandate it groups. Read back by
  `entries/1`; a line an agent copies is checked against the mandate it names, never trusted.
  """
  @spec entry_marker(String.t(), pos_integer()) :: String.t()
  def entry_marker(repo, n) when is_binary(repo) and is_integer(n),
    do: "<!-- lcars:org-campaign-entry mandate=#{repo}##{n} -->"

  @doc """
  Whether a ticket body is a mandate of `meta` grouped by its campaign `campaign` (names compared
  as the forge compares them, case aside).
  """
  @spec of_campaign?(String.t() | nil, String.t(), pos_integer()) :: boolean()
  def of_campaign?(body, meta, campaign) when is_binary(meta) and is_integer(campaign) do
    case parse(body) do
      {:ok, %{meta: m, parent: ^campaign}} -> project(m) == project(meta)
      _ -> false
    end
  end

  # The project a full name names (its last segment, case aside): one per machine, whatever owner.
  defp project(name), do: name |> String.split("/") |> List.last() |> String.downcase()

  @doc "The mandates a text names in entry lines, `{repo, n}`, in order, each once."
  @spec entries(String.t() | nil) :: [{String.t(), pos_integer()}]
  def entries(text) when is_binary(text) do
    @entry
    |> Regex.scan(text)
    |> Enum.map(fn [_, repo, n] -> {repo, String.to_integer(n)} end)
    |> Enum.uniq()
  end

  def entries(_), do: []

  @doc "The machine line for a mandate of `meta`, from its campaign ticket `parent` (or nil)."
  @spec marker(String.t(), pos_integer() | nil) :: String.t()
  def marker(meta, parent) when is_binary(meta) and (is_nil(parent) or is_integer(parent)) do
    "<!-- lcars:org-mandate meta=#{meta} parent=#{parent || "-"} -->"
  end

  @doc """
  The mandate a ticket body carries in its system trailer: `{:ok, %{meta, parent}}`, or `:none`.
  A marker anywhere else in the body is text, not a provenance. Line ends `\\r\\n` read as `\\n`.
  """
  @spec parse(String.t() | nil) :: {:ok, t()} | :none
  def parse(body) when is_binary(body) do
    case Regex.run(@marker, trailer(body)) do
      [_, meta, parent] -> {:ok, %{meta: meta, parent: parent_of(parent)}}
      nil -> :none
    end
  end

  def parse(_), do: :none

  @doc """
  Whether an agent-supplied text carries the provenance's vocabulary: such a text is refused, so
  that no ticket an agent composes reads as a mandate, nor a mandate as two.
  """
  @spec forged?(String.t() | nil) :: boolean()
  def forged?(text) when is_binary(text), do: String.contains?(text, @vocabulary)
  def forged?(_), do: false

  # The last line that is not the op marker, blank lines after it aside.
  defp trailer(body) do
    lines =
      body
      |> String.split(~r/\r?\n/)
      |> Enum.map(&String.trim_trailing/1)
      |> Enum.reverse()
      |> Enum.drop_while(&(&1 == ""))

    case lines do
      [last, before | _] -> if Regex.match?(@op_marker, last), do: before, else: last
      [last] -> last
      [] -> ""
    end
  end

  defp parent_of("-"), do: nil
  defp parent_of(n), do: String.to_integer(n)
end
