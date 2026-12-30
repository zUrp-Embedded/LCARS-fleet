defmodule Fleet.Pilot.RouteGuardBrakeTest do
  @moduledoc """
  The route guard's brake (`Fleet.Project.RouteGuard.repair/7`): a repair that comes back
  identical, without the ticket advancing, is not made a second time — nothing is dispatched, the
  ticket waits for its architect, told once on the escalation channel.

  The loop of #223 is played with a forge whose timeline read misses the fleet's additions of
  `stage/build` (`RouteForge`, `_test_blind`): the guard judges every `stage/build` the system
  posts « by hand ». The card's `brief-review` step stands for the scoper; each tick starts with
  an empty guard memory, as after a restart of the BEAM.
  """
  use ExUnit.Case, async: false

  import Fleet.Pilot.DispatcherBench

  alias Fleet.Forge.Protocol
  alias Fleet.Labels
  alias Fleet.Pilot.RouteForge
  alias Fleet.Pilot.StepDispatcher
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Ctx
  alias Fleet.Pilot.StubTaskQueue
  alias Fleet.Project.RouteGuard

  @n 42
  @repo "lordzurp/lcars-test"
  @not_followed "La route de ce ticket n'est pas suivie"
  @blind [_test_blind: ["stage/build"]]

  @card %{
    "steps" => %{
      "brief-review" => %{"role" => "engineer", "needs" => []},
      "build" => %{"role" => "engineer", "needs" => ["brief-review"]}
    },
    "max_rework_rounds" => 2,
    "jury" => ["qualifier"],
    "ci" => "ignore"
  }

  # One poller tick on the ticket as the forge lists it. The guard keeps its verified routes in
  # the calling process: wiping them makes every tick a restart, so only the forge remembers.
  defp tick(forge_opts) do
    Process.delete({RouteGuard, :verified})

    StepDispatcher.dispatch_issue(
      %{"issue" => RouteForge.listed(@n)},
      dispatch_opts(
        forge_client: RouteForge,
        forge_opts: forge_opts,
        workflow_map_loader: fn _name -> @card end
      )
    )
  end

  # The pod's step ends: its lock is lifted, and the system posts the next stage, if any.
  defp step_done(next) do
    RouteForge.lift(@n, Labels.in_flight())
    if next, do: {:ok, _} = RouteForge.set_stage(@repo, @n, next, [])
  end

  defp spawned_steps do
    receive do
      {:spawned, _issue_id, opts} -> [opts[:step] | spawned_steps()]
    after
      0 -> []
    end
  end

  defp guard_comments, do: Enum.filter(RouteForge.comments(@n), &(&1 =~ @not_followed))
  defp escalations, do: Enum.filter(RouteForge.comments(@n), &Protocol.escalation_marker?/1)

  # #223: the scoper said `continue`, the system posted `stage/build`, the forge reads it by hand.
  # Tick 1 repairs, tick 2 dispatches the scoper, which says `continue` again; tick 3 is the
  # second identical repair.
  defp loop_to_the_brake do
    RouteForge.seed_by_system(@n, ["wfmap/standard", "stage/brief-review", "stage/build"])

    assert {:skipped, :route_restaged} = tick(@blind)
    assert RouteForge.labels(@n) == ["wfmap/standard", "stage/brief-review"]

    assert {:ok, {:spawned, _pod, "engineer"}} = tick(@blind)
    step_done("build")

    tick(@blind)
  end

  describe "the brake (criteria 1, 4, 5)" do
    test "the second identical repair is not made: one scoper pass, one guard comment" do
      assert {:skipped, :route_braked} = loop_to_the_brake()

      # Not rewritten, the ticket waits for its architect.
      assert "stage/build" in RouteForge.labels(@n)
      assert Labels.awaits_arch() in RouteForge.labels(@n)

      # Every later tick: nothing dispatched, nothing said.
      for _ <- 1..5, do: assert({:skipped, :awaits_arch} = tick(@blind))

      assert spawned_steps() == ["brief-review"]
      assert length(guard_comments()) == 1
      assert length(escalations()) == 1
    end

    test "the guard's memory is the ticket's thread: a repair said before a restart brakes" do
      RouteForge.seed_by_system(@n, ["wfmap/standard", "stage/brief-review", "stage/build"])

      {:ok, _} =
        RouteForge.post_comment(
          @repo,
          @n,
          "#{@not_followed} : …\n\n" <>
            Protocol.route_repair_marker(@n, "restage:standard/build>brief-review"),
          []
        )

      assert {:skipped, :route_braked} = tick(@blind)
      assert spawned_steps() == []
      assert length(escalations()) == 1
    end

    test "a thread that cannot be read: nothing is rewritten, nothing dispatched, retried" do
      RouteForge.seed_by_system(@n, ["wfmap/standard", "stage/brief-review", "stage/build"])

      assert {:error, {:route_restage, {:repair_history_unreadable, :timeout}}} =
               tick(@blind ++ [_test_comments: {:error, :timeout}])

      assert RouteForge.labels(@n) == ["wfmap/standard", "stage/build"]
      assert RouteForge.comments(@n) == []
      assert spawned_steps() == []

      assert {:skipped, :route_restaged} = tick(@blind)
    end

    test "a card rewritten twice the same way is braked like a stage" do
      RouteForge.seed_by_system(@n, ["wfmap/standard", "stage/brief-review"])

      RouteForge.by_hand(@n, "wfmap/nojury")
      assert {:skipped, :route_rerouted} = tick([])
      assert RouteForge.labels(@n) == ["wfmap/brief-gate", "stage/brief-review"]

      # The same label, by hand again before the ticket moved: the same rewrite would come back.
      # A repair that repeats is a human's decision, not a loop.
      RouteForge.by_hand(@n, "wfmap/nojury")
      assert {:skipped, :route_braked} = tick([])
      assert "wfmap/nojury" in RouteForge.labels(@n)
      assert length(guard_comments()) == 1
      assert length(escalations()) == 1
    end
  end

  describe "the escalation (criterion 2)" do
    test "the architect is told once: the route read, the repair refused, why" do
      assert {:skipped, :route_braked} = loop_to_the_brake()

      assert [escalation] = escalations()
      assert escalation =~ "`wfmap/standard` + `stage/build`"
      assert escalation =~ "l'étape `brief-review`"
      assert escalation =~ "`stage/build` n'a pas été posé par la fleet"
      assert escalation =~ Protocol.route_brake_marker(@n)
      refute escalation =~ @not_followed

      # The architect's inbox reads the last escalation-marked comment of the thread.
      assert Enum.find(Enum.reverse(RouteForge.comments(@n)), &Protocol.escalation_marker?/1) ==
               escalation
    end

    test "lifting the wait releases the ticket: one repair again, then the brake again" do
      assert {:skipped, :route_braked} = loop_to_the_brake()

      # The architect's escalation mandate ends: the system drains its wait (`StepRunConsumer`).
      RouteForge.lift(@n, Labels.awaits_arch())

      assert {:skipped, :route_restaged} = tick(@blind)
      assert {:ok, {:spawned, _pod, "engineer"}} = tick(@blind)
      step_done("build")
      assert {:skipped, :route_braked} = tick(@blind)

      assert spawned_steps() == ["brief-review", "brief-review"]
      assert length(guard_comments()) == 2
      assert length(escalations()) == 2
    end

    test "retiring the ticket stops it, as it stops any ticket" do
      assert {:skipped, :route_braked} = loop_to_the_brake()

      {:ok, _} = RouteForge.add_label(@repo, @n, "stage/" <> Labels.stage_retired(), [])

      assert {:skipped, :retired} = tick(@blind)
      assert length(escalations()) == 1
    end
  end

  describe "a legitimate repair passes (criterion 3)" do
    test "a label really posted by hand: repaired once, the ticket advances, no brake" do
      RouteForge.seed_by_system(@n, ["wfmap/standard", "stage/brief-review"])
      RouteForge.by_hand(@n, "stage/build")

      assert {:skipped, :route_restaged} = tick([])
      assert {:ok, {:spawned, _pod, "engineer"}} = tick([])
      step_done("build")
      assert {:ok, {:spawned, _pod, "engineer"}} = tick([])
      step_done(nil)

      # Another hand-posted label, later: another repair, made.
      RouteForge.by_hand(@n, "stage/brief-review")
      assert {:skipped, :route_restaged} = tick([])
      assert {:ok, {:spawned, _pod, "engineer"}} = tick([])

      assert spawned_steps() == ["brief-review", "build", "build"]
      refute Labels.awaits_arch() in RouteForge.labels(@n)
      assert length(guard_comments()) == 2
      assert escalations() == []
    end
  end

  describe "in review, the caller that repairs brakes the same way" do
    @pr 6
    @head "lcars/issue-42-engineer"

    defp review_ctx(forge_opts) do
      %Ctx{
        forge: RouteForge,
        loader: Fleet.Pilot.DispatcherBench.StubLoader,
        workflow_map_loader: fn _name, _opts -> Map.put(@card, "max_rework_rounds", 3) end,
        spawner: nil,
        task_queue: StubTaskQueue,
        resolver: fn _, _ -> {:ok, nil} end,
        repo: @repo,
        forge_opts: forge_opts,
        wake_recovery: fn _, f, _ -> f.() end,
        opts: [
          code_root: Path.join(System.tmp_dir!(), "lcars-void-projects"),
          pr_base_branch: "main"
        ]
      }
    end

    test "a second identical repair: no role dispatched, the readers keep their card" do
      # The forge misses the fleet's `stage/review`: the guard restores `build`.
      blind = [_test_blind: ["stage/review"]]
      ctx = review_ctx(blind)

      RouteForge.seed_by_system(@n, [
        "wfmap/standard",
        "stage/brief-review",
        "stage/build",
        "stage/review"
      ])

      assert {:ok, 3} = Ctx.rework_budget(ctx, @n)
      assert length(guard_comments()) == 1

      # The system posts its review stage again; the same repair would come back. A lock is on
      # the ticket: the brake lifts it with the wait, or reconciliation would reclaim it.
      {:ok, _} = RouteForge.set_stage(@repo, @n, "review", [])
      {:ok, _} = RouteForge.add_label(@repo, @n, Labels.in_flight(), [])
      Process.delete({RouteGuard, :verified})

      assert {:skipped, :route_braked} =
               ReviewLifecycle.RoleDispatch.dispatch(:judge, @pr, @head, "qualifier", ctx)

      assert "stage/review" in RouteForge.labels(@n)
      assert Labels.awaits_arch() in RouteForge.labels(@n)
      refute Labels.in_flight() in RouteForge.labels(@n)

      # Another reader while the architect has it: the card it reads, nothing rewritten nor said.
      assert {:ok, 3} = Ctx.rework_budget(ctx, @n)
      assert "stage/review" in RouteForge.labels(@n)

      assert spawned_steps() == []
      assert length(guard_comments()) == 1
      assert length(escalations()) == 1
    end
  end
end
