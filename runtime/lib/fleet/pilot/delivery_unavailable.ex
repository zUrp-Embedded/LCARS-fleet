defmodule Fleet.Pilot.DeliveryUnavailable do
  @moduledoc """
  The engine could not take a pod's delivery (`{:delivery_unavailable, reason}` of
  `Fleet.PodRepo.Delivery`, whether to see it or to publish it): nothing is said about the pod's
  work, so nothing counts against its brake. What may clear on its own
  (`Fleet.Workflow.Deliverable.transient_unavailability?/1`) is logged at warning level; what will
  not is logged at error level. The consumer counts them per issue and freezes the issue to the
  architect with `body/1` (`Fleet.Pilot.StepRunConsumer`).

  Pods read issues: what is said there carries the kind only, never the reason itself (a forge URL
  can carry credentials, paths name the host). The whole reason goes to the engine's log, with any
  URL userinfo redacted.
  """

  require Logger

  @doc """
  Logs the unavailability under the `rail` prefix (the facade the operator greps), naming `what`
  failed on `repo`#`n`, and tells whether it may clear on its own (`:transient`) or not
  (`:persistent`).
  """
  @spec log(String.t(), String.t(), String.t() | nil, integer() | nil, term()) ::
          :transient | :persistent
  def log(rail, what, repo, n, reason) do
    where = "#{inspect(repo)}##{inspect(n)}"

    if Fleet.Workflow.Deliverable.transient_unavailability?(reason) do
      Logger.warning(
        "#{rail}: #{what} of #{where} UNAVAILABLE on the engine side " <>
          "(#{redacted(reason)}) — not counted against the pod's brake"
      )

      :transient
    else
      Logger.error(
        "#{rail}: #{what} of #{where} UNAVAILABLE on the engine side and it will not " <>
          "clear on its own (#{redacted(reason)}) — the machine needs fixing; not counted " <>
          "against the pod's brake"
      )

      :persistent
    end
  end

  @doc """
  The human text of an unavailability on the issue: the kind, what it means for the pod's work.
  """
  @spec body(term()) :: String.t()
  def body(reason) do
    "⚠ Livraison IMPOSSIBLE côté moteur (`#{kind(reason)}`, détail dans le journal du moteur) — " <>
      "le travail du pod n'est pas en cause et ne compte pas dans son frein, mais rien ne sera " <>
      "livré tant que la machine n'est pas réparée. Intervention requise."
  end

  @doc """
  `inspect/1` of `reason` with the userinfo of any URL (user:token@, a raw @ in the token
  included: up to the last @ before the path) replaced by `<redacted>`.
  """
  @spec redacted(term()) :: String.t()
  def redacted(reason), do: Regex.replace(~r{://[^/\s"]*@}, inspect(reason), "://<redacted>@")

  @doc "The kind of a reason, safe to show a pod: `<stage>/<detail name>`, or `other`."
  @spec kind(term()) :: String.t()
  def kind({stage, detail}) when is_atom(stage), do: "#{stage}/#{detail_kind(detail)}"
  def kind(_reason), do: "other"

  defp detail_kind(detail) when is_atom(detail), do: detail
  defp detail_kind(detail) when is_tuple(detail) and is_atom(elem(detail, 0)), do: elem(detail, 0)
  defp detail_kind(_detail), do: "other"
end
