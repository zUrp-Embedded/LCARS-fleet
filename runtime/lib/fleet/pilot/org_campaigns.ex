defmodule Fleet.Pilot.OrgCampaigns do
  @moduledoc """
  Bus consumer of mandate arrivals, for the org's CAMPAIGNS (lot 4, `Fleet.OrgMandate.campaigns?/0`).

  When a member's mandate is delivered (`step.unlocked`, milestone `delivered`: merged, sealed),
  and its provenance names a campaign of its org — an open ticket of the meta-project carrying the
  campaign label (`Fleet.Labels.org_campaign/0`), never an ordinary ticket a mandate happens to
  name — the campaign says so in a comment and the org's lead is told (`notify_pod`,
  `Fleet.Project.Org.lead_pod_id/0`). Once
  every mandate the campaign lists (the system's entry lines, each checked against the mandate
  itself) is closed, the campaign says that too, one line per mandate, once per set: whether the
  campaign is complete is its lead's call (`org_campaign_close`) — a campaign issued one
  mandate at a time is not done when its first one lands.

  The forge is the truth: the bus is lossy, and `org_campaign_status` reads the same state
  whatever this consumer missed. A mandate retired or abandoned emits no arrival. Every step is
  best effort and logged; nothing here holds state of its own, and nothing it meets takes the
  step rail down with it (an exception is logged, the event dropped).

  Options: `subscribe` (true), `forge` (`Fleet.Forge.Client`), `notify` (`Fleet.Spawner.notify_pod/2`).
  Started with the step rail, only while campaigns are on at boot.
  """

  use GenServer
  require Logger

  alias Fleet.EventRouter.Bus
  alias Fleet.OrgMandate
  alias Fleet.Project.Org

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(opts) do
    if Keyword.get(opts, :subscribe, true), do: :ok = Bus.subscribe()

    {:ok,
     %{
       forge: Keyword.get(opts, :forge, Fleet.Forge.Client),
       notify: Keyword.get(opts, :notify, &Fleet.Spawner.notify_pod/2)
     }}
  end

  @impl true
  def handle_info(
        %Fleet.Event{type: :"step.unlocked", payload: %{"milestone" => "delivered"} = p},
        state
      ) do
    with repo when is_binary(repo) <- p["repo"],
         n when is_integer(n) <- p["number"],
         true <- OrgMandate.campaigns?() and Org.enabled?() do
      _ = safely(repo, n, state)
    end

    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp safely(repo, n, state) do
    arrived(repo, n, state)
  rescue
    e ->
      Logger.warning(
        "OrgCampaigns: arrival of #{repo}##{n} NOT followed (#{Exception.message(e)}) — " <>
          "org_campaign_status reads the same state from the forge"
      )

      :none
  end

  @doc false
  # The arrival of `repo`#`n`, delivered: `:ok`, or `:none` when it is no mandate of a campaign.
  @spec arrived(String.t(), pos_integer(), map()) :: :ok | :none
  def arrived(repo, n, state) do
    case campaign_of(repo, n, state.forge) do
      {:ok, meta, campaign} ->
        line = "Mandat `#{repo}##{n}` LIVRÉ — mergé, scellé."
        _ = say(state.forge, meta, campaign, line, [])
        tell(state, meta, "campagne ##{campaign} — " <> line)
        _ = when_all_landed(state, meta, campaign)
        :ok

      :none ->
        :none
    end
  end

  defp campaign_of(repo, n, forge) do
    with {:ok, %{meta: meta}} <- Org.org_of(repo),
         {:ok, issue} <- forge.get_issue(repo, n, []),
         {:ok, %{meta: m, parent: campaign}} when is_integer(campaign) <-
           OrgMandate.parse(Map.get(issue, "body")),
         true <- Org.same_project?(m, meta),
         true <- open_campaign?(forge, meta, campaign) do
      {:ok, meta, campaign}
    else
      _ -> :none
    end
  end

  # A mandate created while campaigns were off names its `campaign` unchecked: only a ticket that
  # IS an open campaign is written to.
  defp open_campaign?(forge, meta, campaign) do
    case forge.get_issue(meta, campaign, []) do
      {:ok, issue} ->
        Map.get(issue, "state") == "open" and
          Fleet.Labels.org_campaign() in label_names(issue)

      _ ->
        false
    end
  end

  defp when_all_landed(state, meta, campaign) do
    forge = state.forge

    with {:ok, comments} <- forge.list_comments(meta, campaign, []),
         [_ | _] = entries <-
           comments |> Enum.flat_map(&OrgMandate.entries(Map.get(&1, "body"))) |> Enum.uniq(),
         lines = Enum.flat_map(entries, &landed(forge, meta, campaign, &1)),
         true <- lines != [] and Enum.all?(lines, fn {_line, closed?} -> closed? end) do
      summary =
        "Tous les mandats émis à ce jour sont arrivés :\n\n" <>
          Enum.map_join(lines, "\n", fn {line, _} -> line end) <>
          "\n\nSi la campagne est complète, le chef des orgs la ferme (`org_campaign_close`)."

      # Once per set of mandates: a second delivery seen late says nothing new.
      signature = "[campaign-landed:#{campaign}:#{length(lines)}]"
      _ = say(forge, meta, campaign, summary <> "\n\n" <> signature, dedup_signature: signature)
      tell(state, meta, "campagne ##{campaign} — tous ses mandats émis sont arrivés")
    end
  end

  # A line naming a ticket that is no mandate of this campaign is dropped; one that cannot be read
  # holds the set open.
  defp landed(forge, meta, campaign, {repo, n}) do
    case forge.get_issue(repo, n, []) do
      {:ok, issue} ->
        if OrgMandate.of_campaign?(Map.get(issue, "body"), meta, campaign) do
          outcome = Org.mandate_outcome(Map.get(issue, "state"), label_names(issue))
          [{"- `#{repo}##{n}` — #{outcome}", Org.mandate_closed?(outcome)}]
        else
          []
        end

      _ ->
        [{"- `#{repo}##{n}` — illisible", false}]
    end
  end

  defp label_names(issue), do: Fleet.Forge.Payload.label_names(issue)

  # The org's lead hears it; one that does not resolve is said in the log, the campaign keeps the line.
  defp tell(state, meta, text) do
    case Org.lead_pod_id() do
      {:ok, pod_id} ->
        _ = state.notify.(pod_id, "info : org de `#{meta}` — " <> text)

      {:error, reason} ->
        Logger.warning(
          "OrgCampaigns: #{meta} — #{text}; the org's lead does not resolve (#{inspect(reason)})"
        )
    end
  end

  defp say(forge, meta, campaign, text, opts) do
    case forge.post_comment(meta, campaign, text, opts) do
      {:ok, _} ->
        :ok

      other ->
        Logger.warning(
          "OrgCampaigns: campaign #{meta}##{campaign} NOT told (#{inspect(other)}) — " <>
            "org_campaign_status reads the same state from the forge"
        )

        {:error, other}
    end
  end
end
