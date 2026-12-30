defmodule Fleet.Pilot.RouteForge do
  @moduledoc """
  A forge that remembers, in the test process's dictionary, an issue's labels AND who added or
  removed each one — the timeline Gitea keeps. Every write through the forge API is the fleet's
  account (`bot/0`); `by_hand/2` is a human's. `wfmap/` and `stage/` are exclusive scopes, as the
  forge creates them. `system_route/3` reads that timeline with the real parser
  (`Fleet.Forge.Client.system_route_from_timeline/2`) and counts its reads; `_test_timeline:
  {:error, why}` in the forge options makes it unreadable, `_test_blind: [label]` makes its read
  miss the fleet's additions of those labels (a page of the timeline never read). The comments
  posted are the issue's thread (`list_comments/3`), `_test_comments: {:error, why}` makes it
  unreadable. Every other call is `DispatcherBench.StubForge`'s, its spies included.
  """

  alias Fleet.Pilot.DispatcherBench.StubForge

  @bot "lcars-bot"
  @scopes ["wfmap/", "stage/"]

  @own [
    get_route: 3,
    route_from_labels: 1,
    system_route: 3,
    add_label: 4,
    remove_label: 4,
    post_route: 5,
    set_stage: 4,
    post_comment: 4,
    list_comments: 3,
    get_issue: 3
  ]

  for {name, arity} <- StubForge.__info__(:functions), {name, arity} not in @own do
    args = Macro.generate_arguments(arity, __MODULE__)

    def unquote(name)(unquote_splicing(args)),
      do: StubForge.unquote(name)(unquote_splicing(args))
  end

  @doc "The fleet's account, as the timeline names it."
  def bot, do: @bot

  @doc "Labels added by the fleet, in order, as onboarding and step changes leave them."
  def seed_by_system(n, labels), do: Enum.each(labels, &add(n, &1, @bot))

  @doc "A label a human adds in the forge's UI."
  def by_hand(n, label), do: add(n, label, "a-human")

  def labels(n), do: Process.get({__MODULE__, :labels, n}, [])
  def comments(n), do: Process.get({__MODULE__, :comments, n}, [])
  def timeline_reads(n), do: Process.get({__MODULE__, :reads, n}, 0)

  @doc "The issue as the poller lists it."
  def listed(n), do: %{"number" => n, "body" => "x", "labels" => label_maps(n), "assignees" => []}

  def get_route(_repo, n, _opts), do: route_from_labels(labels(n))
  def route_from_labels(labels), do: Fleet.Forge.Client.route_from_labels(labels)

  def system_route(_repo, n, opts) do
    Process.put({__MODULE__, :reads, n}, timeline_reads(n) + 1)

    case Keyword.get(opts, :_test_timeline) do
      {:error, _} = err -> err
      _ -> {:ok, Fleet.Forge.Client.system_route_from_timeline(read_events(n, opts), @bot)}
    end
  end

  defp read_events(n, opts) do
    blind = Keyword.get(opts, :_test_blind, [])
    Enum.reject(events(n), &(&1["body"] == "1" and &1["label"]["name"] in blind))
  end

  def add_label(_repo, n, label, _opts) do
    if label in labels(n) do
      {:ok, :already_present}
    else
      add(n, label, @bot)
      {:ok, :added}
    end
  end

  def remove_label(_repo, n, label, _opts) do
    if label in labels(n) do
      remove(n, label, @bot)
      {:ok, :removed}
    else
      {:ok, :already_absent}
    end
  end

  def post_route(repo, n, card, step, opts) do
    {:ok, _} = add_label(repo, n, "wfmap/" <> card, opts)
    set_stage(repo, n, step, opts)
  end

  def set_stage(repo, n, step, opts) do
    case add_label(repo, n, "stage/" <> step, opts) do
      {:ok, :added} -> {:ok, :posted}
      {:ok, :already_present} -> {:ok, :already}
    end
  end

  def post_comment(_repo, n, body, _opts) do
    Process.put({__MODULE__, :comments, n}, comments(n) ++ [body])
    send(self(), {:route_forge_comment, n, body})
    {:ok, :posted}
  end

  def list_comments(_repo, n, opts) do
    case Keyword.get(opts, :_test_comments) do
      {:error, _} = err -> err
      _ -> {:ok, Enum.map(comments(n), &%{"body" => &1, "user" => %{"login" => @bot}})}
    end
  end

  @doc "A label the fleet's account removes, as the architect's escalation end drains its wait."
  def lift(n, label), do: remove(n, label, @bot)

  def get_issue(_repo, n, _opts),
    do:
      {:ok,
       %{"number" => n, "state" => "open", "body" => "critère stub", "labels" => label_maps(n)}}

  defp label_maps(n), do: Enum.map(labels(n), &%{"name" => &1})

  # An exclusive scope replaces its current label, as the forge does, in the actor's name.
  defp add(n, label, who) do
    case Enum.find(@scopes, &String.starts_with?(label, &1)) do
      nil ->
        :ok

      scope ->
        labels(n)
        |> Enum.filter(&String.starts_with?(&1, scope))
        |> Enum.each(&remove(n, &1, who))
    end

    Process.put({__MODULE__, :labels, n}, labels(n) ++ [label])
    event(n, label, "1", who)
  end

  defp remove(n, label, who) do
    Process.put({__MODULE__, :labels, n}, labels(n) -- [label])
    event(n, label, "", who)
  end

  defp events(n), do: Process.get({__MODULE__, :events, n}, [])

  defp event(n, label, body, who) do
    seq = Process.get({__MODULE__, :seq}, 0) + 1
    Process.put({__MODULE__, :seq}, seq)

    e = %{
      "id" => seq,
      "type" => "label",
      "body" => body,
      "user" => %{"login" => who},
      "label" => %{"name" => label}
    }

    Process.put({__MODULE__, :events, n}, events(n) ++ [e])
  end
end
