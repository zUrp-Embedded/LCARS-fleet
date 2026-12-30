defmodule Fleet.MCP.PodTools.ProjectContribute.Sas.Kind do
  @moduledoc """
  A sort of send through the sas (`Fleet.MCP.PodTools.ProjectContribute.Sas`): what it does at the
  third party, step by step. The sas holds everything a sort shares — the frozen destination, the
  captain's yes on a precise head of the sas, the record, the retry and the trace —; a sort says
  only:

    * `steps/0` — its steps, in order. The sas notes each one in the record, with its result,
      before the next starts; a retry starts at the first step not noted and never runs a noted
      one again;
    * `pinned_head/1` — the head its yes must stay on from the opening (`"code"`: J, built and
      checked at time 1), or nil: then the yes covers whatever head the captain approved, and a
      push after it withdraws it;
    * `run_step/4` — one step, with what the sas gives it (`ctx`): `:depot`, a bare repository
      holding the approved head on `refs/heads/contribution`; `:head`, that head; `:title` and
      `:text_file`, the sas pull request's text at the send; `:destination_file`, the frozen
      destination as JSON. It answers its result (an URL, a ref: what the trace keeps) — with,
      if it has any, what else the step learnt, a map noted beside the result in the step's
      record (`"series"`: the read-back of its PR/MR) —, `{:destination_changed, why}` when the
      third party's side is no longer the frozen destination, or `{:error, why}`. The result of
      the last step is the send's external URL.
  """

  @type ctx :: %{
          depot: Path.t(),
          head: String.t(),
          title: String.t(),
          text_file: Path.t(),
          destination_file: Path.t()
        }

  @callback steps() :: [String.t(), ...]
  @callback pinned_head(record :: map()) :: String.t() | nil
  @callback run_step(step :: String.t(), record :: map(), ctx(), opts :: keyword()) ::
              {:ok, String.t()}
              | {:ok, String.t(), %{optional(String.t()) => String.t()}}
              | {:destination_changed, String.t()}
              | {:error, String.t()}
end
