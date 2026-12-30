defmodule Fleet.Pilot.RouteGuardDispatchTest do
  @moduledoc """
  The route guard at the dispatch of a step and at the poller's seat count: a route is followed
  only when the fleet wrote it, on a card and a step of the catalogue. The forge double keeps who
  added each label (`Fleet.Pilot.RouteForge`), as the issue timeline does.
  """
  use ExUnit.Case, async: false

  import Fleet.Pilot.DispatcherBench

  alias Fleet.Pilot.Poller.Lease
  alias Fleet.Pilot.RouteForge
  alias Fleet.Pilot.StepDispatcher
  alias Fleet.Project.RouteGuard
  alias Fleet.TestEnv

  @n 42
  @repo "lordzurp/lcars-test"

  # The default cards, named literally: the project declares none, so a ticket falls back on the
  # catalogue's `default_card`; a `destination/workshop` ticket on the catalogue's workshop card.
  @pipeline_default "brief-gate"
  @workshop_card "workshop-direct"

  # Every name loads this two-step card, unless a test says otherwise.
  @card %{
    "steps" => %{
      "brief-review" => %{"role" => "engineer", "needs" => []},
      "build" => %{"role" => "engineer", "needs" => ["brief-review"]}
    },
    "max_rework_rounds" => 2,
    "jury" => ["qualifier"],
    "ci" => "ignore"
  }

  defp opts(extra) do
    [
      forge_client: RouteForge,
      forge_opts: [],
      workflow_map_loader: fn _name -> @card end
    ]
    |> Keyword.merge(extra)
    |> dispatch_opts()
  end

  defp payload, do: %{"issue" => RouteForge.listed(@n)}
  defp dispatch(extra \\ []), do: StepDispatcher.dispatch_issue(payload(), opts(extra))

  describe "a route the fleet wrote is followed (criteria 1, 8, 10)" do
    test "posted by the system at onboarding then advanced: the ticket is dispatched at its step" do
      RouteForge.seed_by_system(@n, ["wfmap/standard", "stage/brief-review", "stage/build"])

      assert {:ok, {:spawned, _pod, "engineer"}} = dispatch()
      assert RouteForge.comments(@n) == []
      assert RouteForge.labels(@n) -- ["lcars-in-flight"] == ["wfmap/standard", "stage/build"]
    end

    test "a verified route is not read again on the next tick; a new route is, once" do
      RouteForge.seed_by_system(@n, ["wfmap/standard", "stage/brief-review"])

      guard = fn ->
        RouteGuard.check(RouteForge, @repo, @n, {"standard", "brief-review"}, guard_opts())
      end

      assert {:ok, {"standard", "brief-review"}} = guard.()
      assert {:ok, {"standard", "brief-review"}} = guard.()
      assert RouteForge.timeline_reads(@n) == 1

      # The system moves the ticket on: the new route is read once, then remembered.
      {:ok, _} = RouteForge.set_stage(@repo, @n, "build", [])

      assert {:ok, {"standard", "build"}} =
               RouteGuard.check(RouteForge, @repo, @n, {"standard", "build"}, guard_opts())

      assert {:ok, {"standard", "build"}} =
               RouteGuard.check(RouteForge, @repo, @n, {"standard", "build"}, guard_opts())

      assert RouteForge.timeline_reads(@n) == 2
    end
  end

  describe "a wfmap/ posted by hand is not followed at the dispatch (criterion 2)" do
    test "the ticket falls back to its default card, at its entry step, and a comment says why" do
      RouteForge.seed_by_system(@n, ["wfmap/standard", "stage/brief-review"])
      RouteForge.by_hand(@n, "wfmap/nojury")

      assert {:skipped, :route_rerouted} = dispatch()
      refute_received {:spawned, _, _}

      assert RouteForge.labels(@n) == ["wfmap/#{@pipeline_default}", "stage/brief-review"]
      assert [comment] = RouteForge.comments(@n)
      assert comment =~ "`wfmap/nojury` n'a pas été posé par la fleet"
      assert comment =~ "`#{@pipeline_default}`"
    end

    test "on a destination/workshop ticket, the default card is the workshop card" do
      RouteForge.seed_by_system(@n, [
        "destination/workshop",
        "wfmap/#{@workshop_card}",
        "stage/brief-review"
      ])

      RouteForge.by_hand(@n, "wfmap/nojury")

      assert {:skipped, :route_rerouted} = dispatch()
      refute_received {:spawned, _, _}

      assert RouteForge.labels(@n) == [
               "destination/workshop",
               "wfmap/#{@workshop_card}",
               "stage/brief-review"
             ]

      assert [comment] = RouteForge.comments(@n)
      assert comment =~ "`wfmap/nojury` n'a pas été posé par la fleet"
      assert comment =~ "sa carte par défaut, `#{@workshop_card}`"
    end

    test "the route the poller prefetched passes the same check" do
      RouteForge.seed_by_system(@n, ["wfmap/standard", "stage/brief-review"])
      RouteForge.by_hand(@n, "wfmap/nojury")

      prefetched = RouteForge.route_from_labels(RouteForge.listed(@n)["labels"])
      assert {:ok, {"nojury", "brief-review"}} = prefetched
      {:ok, route} = prefetched

      assert {:skipped, :route_rerouted} =
               dispatch(prefetched_route: route, prefetched_workflow_map: @card)

      refute_received {:spawned, _, _}
    end
  end

  describe "the fallback converges (criterion 3)" do
    test "a hand-posted wfmap/ naming the default card: one comment, dispatched on the next tick" do
      RouteForge.by_hand(@n, "wfmap/#{@pipeline_default}")
      RouteForge.by_hand(@n, "stage/brief-review")

      # Tick 1: the same names, but not the fleet's — rewritten by the fleet, said once.
      assert {:skipped, :route_rerouted} = dispatch()
      assert length(RouteForge.comments(@n)) == 1

      # Tick 2: the labels are now the fleet's; the ticket is dispatched, nothing more is said.
      assert {:ok, {:spawned, _pod, "engineer"}} = dispatch()
      assert length(RouteForge.comments(@n)) == 1
    end
  end

  describe "a stage/ posted by hand is not followed (criterion 5)" do
    test "on a legitimate card, the ticket stays at the last stage the fleet posted" do
      RouteForge.seed_by_system(@n, ["wfmap/standard", "stage/brief-review"])
      RouteForge.by_hand(@n, "stage/build")

      assert {:skipped, :route_restaged} = dispatch()
      refute_received {:spawned, _, _}

      assert RouteForge.labels(@n) == ["wfmap/standard", "stage/brief-review"]
      assert [comment] = RouteForge.comments(@n)
      assert comment =~ "`stage/build` n'a pas été posé par la fleet"
      assert comment =~ "dernière étape posée par la fleet, `brief-review`"

      # Next tick: the fleet's stage is followed.
      assert {:ok, {:spawned, _pod, "engineer"}} = dispatch()
    end
  end

  describe "an unknown card or step is not followed (criteria 6, 7)" do
    test "a step the readable card does not have falls back like a hand-posted route" do
      RouteForge.seed_by_system(@n, ["wfmap/standard", "stage/deploy"])

      assert {:skipped, :route_rerouted} = dispatch()
      assert [comment] = RouteForge.comments(@n)
      assert comment =~ "`stage/deploy` nomme une étape absente de la carte `standard`"
      assert RouteForge.labels(@n) == ["wfmap/#{@pipeline_default}", "stage/brief-review"]
    end

    test "a card ABSENT from the catalogue falls back; a card PRESENT but unreadable does not" do
      default = @pipeline_default

      loader = fn
        name when name in ["ghost", "broken"] -> raise "card #{name} does not load"
        _name -> @card
      end

      catalogue = fn _repo -> [default, "broken"] end

      # Absent: rewritten onto the default card, said on the ticket.
      RouteForge.seed_by_system(@n, ["wfmap/ghost", "stage/build"])

      assert {:skipped, :route_rerouted} =
               dispatch(workflow_map_loader: loader, card_names: catalogue)

      assert [comment] = RouteForge.comments(@n)
      assert comment =~ "`wfmap/ghost` nomme une carte absente du catalogue"

      # Present but unreadable, posted by the system: the current conduct (a load error, no
      # rewrite), and the ticket's step is kept.
      n = 43
      RouteForge.seed_by_system(n, ["wfmap/broken", "stage/build"])

      assert {:error, {:role_resolution, {:workflow_map_load_failed, "broken", _}}} =
               StepDispatcher.dispatch_issue(
                 %{"issue" => RouteForge.listed(n)},
                 opts(workflow_map_loader: loader, card_names: catalogue)
               )

      assert RouteForge.labels(n) == ["wfmap/broken", "stage/build"]
      assert RouteForge.comments(n) == []
    end
  end

  describe "an unreadable forge never makes an unverified route followed (criterion 9, dispatch)" do
    test "the ticket waits under a named reason; the check runs again on the next tick" do
      RouteForge.seed_by_system(@n, ["wfmap/standard", "stage/build"])

      assert {:skipped, {:route_unverified, :timeout}} =
               dispatch(forge_opts: [_test_timeline: {:error, :timeout}])

      refute_received {:spawned, _, _}
      assert RouteForge.labels(@n) == ["wfmap/standard", "stage/build"]
      assert RouteForge.comments(@n) == []
      assert Fleet.Labels.wait_for({:route_unverified, :timeout}) == "wait/route"

      # The forge answers again: the route is checked, then followed.
      assert {:ok, {:spawned, _pod, "engineer"}} = dispatch()
    end
  end

  describe "the poller's seat count passes the same check (criterion 11)" do
    defmodule Recording do
      def dispatch_issue(payload, _opts) do
        send(self(), {:dispatched, get_in(payload, ["issue", "number"])})
        {:ok, {:spawned, "pod", "engineer"}}
      end
    end

    test "a hand-posted route at the entry step holds its seat instead of queueing" do
      TestEnv.put_env_restoring(:lcars_fleet, :pilot_max_fan, 1)

      # 44: a route at its entry step, by hand. Not followed, so it is no queued ticket: it holds
      # the only seat (and is dispatched, to be rewritten). 41, routeless, waits for a seat.
      RouteForge.by_hand(44, "wfmap/standard")
      RouteForge.by_hand(44, "stage/brief-review")

      Lease.process_issues(
        [%{"number" => 41, "labels" => []}, RouteForge.listed(44)],
        MapSet.new(),
        [forge_client: RouteForge, repo: "fleet/p", forge_opts: []],
        %Lease.Seams{
          forge: RouteForge,
          repo: "fleet/p",
          forge_opts: [],
          workflow_map_loader: fn _name -> @card end,
          incident_fun: fn _, _, _, _ -> :ok end,
          dispatcher: Recording
        }
      )

      assert_received {:dispatched, 44}
      refute_received {:dispatched, 41}
      assert "wait/capacity" in RouteForge.labels(41)
    end
  end

  defp guard_opts, do: [forge_opts: [], workflow_map_loader: fn _name -> @card end]
end
