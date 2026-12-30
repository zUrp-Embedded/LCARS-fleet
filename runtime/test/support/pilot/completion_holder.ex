defmodule Fleet.Test.CompletionHolder do
  @moduledoc """
  A completion held open: a process that runs `CompletionsInFlight.track/4` and waits
  until it is released — the state of a publication still fetching a pod's workspace.
  """
  use Boundary, deps: [Fleet.Pilot], exports: []

  alias Fleet.Pilot.CompletionsInFlight

  @doc """
  Starts the suite's registry of completions in flight, under the name `config/test.exs` gives
  (`:pilot_completions_registry`) — once, from `test_helper.exs`, for the whole run.
  """
  @spec start_registry() :: {:ok, pid()} | {:error, term()}
  def start_registry do
    Registry.start_link(
      keys: :duplicate,
      name: Application.fetch_env!(:lcars_fleet, :pilot_completions_registry)
    )
  end

  @doc "The suite's registry is up (started by `test_helper.exs`); returns :ok."
  @spec ensure_registry() :: :ok
  def ensure_registry do
    name = Application.fetch_env!(:lcars_fleet, :pilot_completions_registry)

    if Process.whereis(name),
      do: :ok,
      else: raise("CompletionHolder: #{inspect(name)} is not started")
  end

  @doc "Holds a completion of ticket `n` of `repo` by `pod_id` open; returns the holder's pid."
  @spec hold(String.t(), integer(), String.t()) :: pid()
  def hold(repo, n, pod_id) do
    test = self()

    pid =
      spawn(fn ->
        CompletionsInFlight.track(repo, n, pod_id, fn ->
          send(test, {:holding, self(), CompletionsInFlight.pod?(pod_id)})

          receive do
            :release -> :released
          end
        end)
      end)

    receive do
      {:holding, ^pid, true} -> pid
      {:holding, ^pid, false} -> raise "CompletionHolder: the completion is not in the registry"
    after
      2_000 -> raise "CompletionHolder: the completion did not register"
    end
  end

  @doc "Holds a completion open without checking it reads as in flight (a ceiling test)."
  @spec hold_unchecked(String.t(), integer(), String.t()) :: pid()
  def hold_unchecked(repo, n, pod_id) do
    test = self()

    pid =
      spawn(fn ->
        CompletionsInFlight.track(repo, n, pod_id, fn ->
          send(test, {:holding, self()})

          receive do
            :release -> :released
          end
        end)
      end)

    receive do
      {:holding, ^pid} -> pid
    after
      2_000 -> raise "CompletionHolder: the completion did not start"
    end
  end

  @doc "Ends the held completion and waits for its process to leave."
  @spec release(pid()) :: :ok
  def release(pid) do
    ref = Process.monitor(pid)
    send(pid, :release)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      2_000 -> raise "CompletionHolder: the holder did not leave"
    end
  end
end
