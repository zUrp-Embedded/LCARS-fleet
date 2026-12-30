defmodule Fleet.MCP.PodTools.Delegation.OpsForge do
  @moduledoc """
  The forge calls of the fleet operator (`Fleet.MCP.PodTools.Delegation.FleetOps`), behind the
  `:mcp_ops_forge` seam. `Fleet.Forge.Client` is the default; `Gate.conforming/2` checks its
  exports at runtime, not its return values.
  """

  @doc "Open or closed issues (`state` in opts), every page, raw rows."
  @callback list_open_issues(repo :: String.t(), opts :: keyword()) ::
              {:ok, [map()]} | {:error, term()}

  @doc "Open pull requests, each expanded (head, base, mergeable)."
  @callback list_open_pulls(repo :: String.t(), opts :: keyword()) ::
              {:ok, [map()]} | {:error, term()}

  @doc "One pull request, raw."
  @callback get_pull(repo :: String.t(), number :: integer(), opts :: keyword()) ::
              {:ok, map()} | {:error, term()}

  @doc "Every review of a pull request, projected (`login`, `state`, `body`, `submitted_at`…)."
  @callback pull_reviews(repo :: String.t(), number :: integer(), opts :: keyword()) ::
              {:ok, [map()]} | {:error, term()}

  @doc """
  One page of runs, newest first, each projected by the forge domain (`id`, `workflow`, `event`,
  `status`, `conclusion`, `branch`, `head_sha`, `started_at`, `completed_at`), with the total the
  forge announces.
  """
  @callback list_runs(repo :: String.t(), filters :: keyword(), opts :: keyword()) ::
              {:ok, %{runs: [map()], total: non_neg_integer() | nil}} | {:error, term()}

  @doc "The jobs of one run, each projected (`id`, `name`, `status`, `conclusion`)."
  @callback run_jobs(repo :: String.t(), run_id :: pos_integer(), opts :: keyword()) ::
              {:ok, [map()]} | {:error, term()}

  @doc "One job's log text."
  @callback job_logs(repo :: String.t(), job_id :: pos_integer(), opts :: keyword()) ::
              {:ok, String.t()} | {:error, term()}

  @doc "Reruns a finished run, all its jobs or the failed ones."
  @callback rerun_run(
              repo :: String.t(),
              run_id :: pos_integer(),
              scope :: :all | :failed,
              opts :: keyword()
            ) :: {:ok, :rerun} | {:error, term()}

  @doc "Removes a label from an issue or PR; an absent one is `:already_absent`."
  @callback remove_label(
              repo :: String.t(),
              number :: integer(),
              label :: String.t(),
              opts :: keyword()
            ) :: {:ok, :removed | :already_absent} | {:error, term()}

  @doc "Posts a comment on an issue or PR."
  @callback post_comment(
              repo :: String.t(),
              number :: integer(),
              body :: String.t(),
              opts :: keyword()
            ) :: {:ok, :posted | :already} | {:error, term()}

  @doc false
  @spec resolved() :: module()
  def resolved, do: Application.get_env(:lcars_fleet, :mcp_ops_forge, Fleet.Forge.Client)
end
