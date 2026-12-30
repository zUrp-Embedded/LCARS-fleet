defmodule Fleet.Spawner.PermanentWardenTest do
  @moduledoc """
  Exercises respawn scheduling with direct events and an injected launcher.
  """
  # Serial because these tests mutate the global Quiesce flag.
  use ExUnit.Case, async: false

  alias Fleet.Shutdown.Quiesce
  alias Fleet.Spawner.PermanentWarden

  defp start_warden(respawn_fun, opts \\ []) do
    # The test's options WIN: `Keyword.get` reads the first occurrence, so a plain `++` left every
    # test's own `backoff_base_ms` unread.
    start_supervised!(
      {PermanentWarden,
       Keyword.merge(
         [name: nil, subscribe: false, respawn_fun: respawn_fun, backoff_base_ms: 1],
         opts
       )}
    )
  end

  # A tick, handled before the test goes on: `:sys.get_state/1` waits for the warden's mailbox.
  defp reconcile_now(warden) do
    send(warden, :reconcile)
    _ = :sys.get_state(warden)
    :ok
  end

  defp pod_failed(pod_id) do
    %Fleet.Event{
      source: :spawner,
      type: :"pod.failed",
      timestamp: DateTime.utc_now(),
      payload: %{"pod_id" => pod_id, "reason" => "test"}
    }
  end

  defp pod_failed(pod_id, reason) do
    %{pod_failed(pod_id) | payload: %{"pod_id" => pod_id, "reason" => reason}}
  end

  # A login switch the test flips: what the warden reads of the pods' login.
  defp login_switch(value) do
    {:ok, agent} = Agent.start_link(fn -> value end)
    {agent, fn -> Agent.get(agent, & &1) end}
  end

  # #220 — 16/11: the pods' login stayed empty longer than the five attempts' ~155 s; starfleet
  # ended HALTED and only a `fleet restart` brought it back.
  test "a death for the pods' login while it is REFUSED: no relaunch, no attempt, however many " <>
         "ticks — the first tick that finds it valid relaunches" do
    parent = self()
    {login, login_ok_fun} = login_switch(false)

    warden =
      start_warden(
        fn role ->
          send(parent, {:respawn, role})
          {:ok, "permanent-#{role}"}
        end,
        reconcile_ms: nil,
        expected_roles_fun: fn -> ["starfleet"] end,
        live_roles_fun: fn -> [] end,
        login_ok_fun: login_ok_fun
      )

    send(warden, pod_failed("permanent-starfleet", "credentials_invalid"))
    # more ticks than the five attempts of a cycle: the wait outlasts any budget
    for _ <- 1..7, do: reconcile_now(warden)
    refute_receive {:respawn, _}, 100

    Agent.update(login, fn _ -> true end)
    reconcile_now(warden)
    assert_receive {:respawn, "starfleet"}, 1_000
  end

  test "the relaunch after the login's return starts a FRESH budget: five attempts, then HALT" do
    parent = self()
    {login, login_ok_fun} = login_switch(false)

    warden =
      start_warden(
        fn role ->
          send(parent, {:respawn, role})
          {:ok, "permanent-#{role}"}
        end,
        reconcile_ms: nil,
        expected_roles_fun: fn -> ["starfleet"] end,
        live_roles_fun: fn -> [] end,
        login_ok_fun: login_ok_fun
      )

    # four deaths counted before the login went away: one short of the HALT
    for _ <- 1..4 do
      send(warden, pod_failed("permanent-starfleet"))
      assert_receive {:respawn, "starfleet"}, 1_000
    end

    send(warden, pod_failed("permanent-starfleet", "credentials_invalid"))
    reconcile_now(warden)
    refute_receive {:respawn, _}, 100

    Agent.update(login, fn _ -> true end)
    reconcile_now(warden)
    assert_receive {:respawn, "starfleet"}, 1_000

    for _ <- 1..4 do
      send(warden, pod_failed("permanent-starfleet"))
      assert_receive {:respawn, "starfleet"}, 1_000
    end

    send(warden, pod_failed("permanent-starfleet"))
    refute_receive {:respawn, _}, 300
  end

  # The 05/10 intention stays: a pod refused for its credentials while the login reads valid would
  # relaunch at every tick if it waited; it is counted, and its HALT holds.
  test "a death for credentials whose login reads VALID is counted: the HALT still holds" do
    parent = self()

    warden =
      start_warden(
        fn role ->
          send(parent, {:respawn, role})
          {:ok, "permanent-#{role}"}
        end,
        min_uptime_ms: 1_000,
        reconcile_ms: nil,
        expected_roles_fun: fn -> ["starfleet"] end,
        live_roles_fun: fn -> [] end,
        login_ok_fun: fn -> true end
      )

    for _ <- 1..5 do
      send(warden, pod_failed("permanent-starfleet", "credentials_invalid"))
      assert_receive {:respawn, "starfleet"}, 1_000
    end

    send(warden, pod_failed("permanent-starfleet", "credentials_invalid"))
    refute_receive {:respawn, _}, 50

    Process.sleep(1_100)
    send(warden, :reconcile)
    send(warden, :reconcile)
    refute_receive {:respawn, _}, 300
  end

  test "pod.failed of a permanent → respawn (via backoff); death UNDER min-uptime → the counter CONTINUES" do
    parent = self()

    warden =
      start_warden(fn role ->
        send(parent, {:respawn, role})
        {:ok, "permanent-#{role}"}
      end)

    send(warden, pod_failed("permanent-architect"))
    assert_receive {:respawn, "architect"}, 1_000

    send(warden, pod_failed("permanent-architect"))
    assert_receive {:respawn, "architect"}, 1_000
  end

  test "OBSERVED survival (min_uptime_ms: 0) → counter reset: never HALT on spaced-out deaths" do
    parent = self()

    warden =
      start_warden(
        fn role ->
          send(parent, {:respawn, role})
          {:ok, "permanent-#{role}"}
        end,
        min_uptime_ms: 0
      )

    for _ <- 1..7 do
      send(warden, pod_failed("permanent-architect"))
      assert_receive {:respawn, "architect"}, 1_000
    end
  end

  test "boot-then-die loop (launch OK, death under min-uptime) → DURABLE HALT, bounded spend" do
    parent = self()

    warden =
      start_warden(fn role ->
        send(parent, {:respawn, role})
        {:ok, "permanent-#{role}"}
      end)

    for _ <- 1..5 do
      send(warden, pod_failed("permanent-architect"))
      assert_receive {:respawn, "architect"}, 1_000
    end

    send(warden, pod_failed("permanent-architect"))
    refute_receive {:respawn, _}, 300

    send(warden, pod_failed("permanent-architect"))
    refute_receive {:respawn, _}, 300
  end

  test "pod.failed of a NON-permanent pod (issue-*) → no-op (relaunch = the forge rail's job)" do
    parent = self()

    warden =
      start_warden(fn role ->
        send(parent, {:respawn, role})
        {:ok, role}
      end)

    send(warden, pod_failed("fleet-poc-issue-3-engineer"))
    refute_receive {:respawn, _}, 100
  end

  test "FAILING respawn → retry (backoff) then HALT at the bound (bounded spend, no churn)" do
    parent = self()

    warden =
      start_warden(fn role ->
        send(parent, {:respawn_attempt, role})
        {:error, {role, :launch_failed}}
      end)

    send(warden, pod_failed("permanent-architect"))

    for _ <- 1..5 do
      assert_receive {:respawn_attempt, "architect"}, 1_000
    end

    refute_receive {:respawn_attempt, _}, 300
  end

  test "POST-HALT pod.failed = external repair detected → NEW cycle (cattle, E2)" do
    parent = self()

    warden =
      start_warden(fn role ->
        send(parent, {:respawn_attempt, role})
        {:error, {role, :launch_failed}}
      end)

    send(warden, pod_failed("permanent-architect"))
    for _ <- 1..5, do: assert_receive({:respawn_attempt, "architect"}, 1_000)
    refute_receive {:respawn_attempt, _}, 200

    # A new failure event after exhausted launch failures starts another cycle.
    send(warden, pod_failed("permanent-architect"))
    assert_receive {:respawn_attempt, "architect"}, 1_000
  end

  # beta, 2026-10-05 : starfleet, refusé à chaque lancement pour ses credentials, mourait en 6 s ; la
  # réconciliation suivante, plus de 60 s après le dernier lancement, comptait ce temps comme une survie
  # et rouvrait un cycle de 5 lancements — toutes les ~4 minutes, HALT jamais tenu.
  test "boot-then-die HALT HOLDS through reconciliation: the death already counted is the one judged" do
    parent = self()

    warden =
      start_warden(
        fn role ->
          send(parent, {:respawn, role})
          {:ok, "permanent-#{role}"}
        end,
        min_uptime_ms: 1_000,
        reconcile_ms: nil,
        expected_roles_fun: fn -> ["architect"] end,
        live_roles_fun: fn -> [] end
      )

    for _ <- 1..5 do
      send(warden, pod_failed("permanent-architect"))
      assert_receive {:respawn, "architect"}, 1_000
    end

    send(warden, pod_failed("permanent-architect"))
    refute_receive {:respawn, _}, 50

    # well past min-uptime since the last launch, which itself lived a few milliseconds
    Process.sleep(1_100)
    send(warden, :reconcile)
    send(warden, :reconcile)
    refute_receive {:respawn, _}, 300
  end

  test "HALT on launch FAILURES holds through reconciliation: no pod lived, nothing was repaired" do
    parent = self()

    warden =
      start_warden(
        fn role ->
          send(parent, {:respawn_attempt, role})
          {:error, {role, :launch_failed}}
        end,
        reconcile_ms: nil,
        expected_roles_fun: fn -> ["architect"] end,
        live_roles_fun: fn -> [] end
      )

    send(warden, pod_failed("permanent-architect"))
    for _ <- 1..5, do: assert_receive({:respawn_attempt, "architect"}, 1_000)
    refute_receive {:respawn_attempt, _}, 100

    send(warden, :reconcile)
    send(warden, :reconcile)
    refute_receive {:respawn_attempt, _}, 300
  end

  test "out of a HALT: the role SEEN ALIVE across min-uptime (repaired) — its next death starts a new cycle" do
    parent = self()
    {:ok, live} = Agent.start_link(fn -> [] end)

    warden =
      start_warden(
        fn role ->
          send(parent, {:respawn, role})
          {:ok, "permanent-#{role}"}
        end,
        min_uptime_ms: 1_000,
        reconcile_ms: nil,
        expected_roles_fun: fn -> ["architect"] end,
        live_roles_fun: fn -> Agent.get(live, & &1) end
      )

    for _ <- 1..5 do
      send(warden, pod_failed("permanent-architect"))
      assert_receive {:respawn, "architect"}, 1_000
    end

    send(warden, pod_failed("permanent-architect"))
    refute_receive {:respawn, _}, 50

    # a pod seen once, then gone (the one torn down, or a relaunch still broken): no proof
    Agent.update(live, fn _ -> ["architect"] end)
    reconcile_now(warden)
    Agent.update(live, fn _ -> [] end)
    reconcile_now(warden)
    send(warden, pod_failed("permanent-architect"))
    refute_receive {:respawn, _}, 50

    # long after the last launch, a pod somebody launched: its first sighting proves nothing…
    Process.sleep(1_100)
    Agent.update(live, fn _ -> ["architect"] end)
    reconcile_now(warden)
    send(warden, pod_failed("permanent-architect"))
    refute_receive {:respawn, _}, 50

    # …seen alive across min-uptime, it was repaired: its death starts a new cycle
    reconcile_now(warden)
    Process.sleep(1_100)
    reconcile_now(warden)
    send(warden, pod_failed("permanent-architect"))
    assert_receive {:respawn, "architect"}, 1_000
  end

  # Relecture hostile, 2026-10-05 : une réconciliation pendant un HALT d'échecs de lancement marquait
  # le rôle « mort » sans qu'aucun pod ait vécu ; qu'un pod lancé ensuite par quelqu'un d'autre rouvre
  # un cycle dépendait alors du passage d'un tick.
  test "HALT on launch failures, ticks, then a pod somebody launched dies → NEW cycle, ticks or not" do
    parent = self()

    warden =
      start_warden(
        fn role ->
          send(parent, {:respawn_attempt, role})
          {:error, {role, :launch_failed}}
        end,
        reconcile_ms: nil,
        expected_roles_fun: fn -> ["architect"] end,
        live_roles_fun: fn -> [] end
      )

    send(warden, pod_failed("permanent-architect"))
    for _ <- 1..5, do: assert_receive({:respawn_attempt, "architect"}, 1_000)
    refute_receive {:respawn_attempt, _}, 100

    reconcile_now(warden)
    reconcile_now(warden)
    send(warden, pod_failed("permanent-architect"))
    assert_receive {:respawn_attempt, "architect"}, 1_000
  end

  # Relecture hostile, 2026-10-05 : pendant qu'un respawn attend, le pod mort peut encore figurer dans
  # list_pods (sa démolition) ; le voir « vivant » remboursait tout le budget.
  test "a reconciliation while a respawn is PENDING sees nothing: the pod torn down refunds no budget" do
    parent = self()

    warden =
      start_warden(
        fn role ->
          send(parent, {:respawn, role})
          {:ok, "permanent-#{role}"}
        end,
        backoff_base_ms: 20,
        min_uptime_ms: 50,
        reconcile_ms: nil,
        expected_roles_fun: fn -> ["architect"] end,
        live_roles_fun: fn -> ["architect"] end
      )

    for _ <- 1..4 do
      send(warden, pod_failed("permanent-architect"))
      assert_receive {:respawn, "architect"}, 2_000
    end

    # the fifth death: its respawn waits 320 ms, the dying pod still listed — seen twice, more than
    # min-uptime apart, which would read as a life past min-uptime
    send(warden, pod_failed("permanent-architect"))
    reconcile_now(warden)
    Process.sleep(80)
    reconcile_now(warden)
    assert_receive {:respawn, "architect"}, 2_000

    send(warden, pod_failed("permanent-architect"))
    refute_receive {:respawn, _}, 500
  end

  test "respawn REFUSED by the drain (fleet_quiescing) → dropped: no retry, no HALT, warden alive" do
    parent = self()

    warden =
      start_warden(fn role ->
        send(parent, {:respawn_attempt, role})
        {:error, {role, :fleet_quiescing}}
      end)

    send(warden, pod_failed("permanent-architect"))
    assert_receive {:respawn_attempt, "architect"}, 1_000

    refute_receive {:respawn_attempt, _}, 200
    assert Process.alive?(warden)
  end

  test "reconciliation tick: a permanent ABSENT from the Registry (no pod.failed emitted) → respawn" do
    parent = self()

    warden =
      start_warden(
        fn role ->
          send(parent, {:respawn, role})
          {:ok, "permanent-#{role}"}
        end,
        reconcile_ms: 10,
        expected_roles_fun: fn -> ["architect", "gatekeeper"] end,
        live_roles_fun: fn -> ["gatekeeper"] end
      )

    assert_receive {:respawn, "architect"}, 1_000
    refute_received {:respawn, "gatekeeper"}
    assert Process.alive?(warden)
  end

  test "reconciliation tick: permanent boot DISABLED (maintenance) → no respawn" do
    parent = self()

    start_warden(
      fn role ->
        send(parent, {:respawn, role})
        {:ok, "permanent-#{role}"}
      end,
      reconcile_ms: 10,
      expected_roles_fun: fn -> ["architect"] end,
      live_roles_fun: fn -> [] end,
      reconcile_enabled_fun: fn -> false end
    )

    refute_receive {:respawn, _}, 200
  end

  test "reconciliation tick: during a DRAIN (quiesce), DEFAULT gate off → no respawn" do
    # Exercise the default reconciliation gate by toggling Quiesce.
    parent = self()

    Quiesce.refuse!()
    on_exit(&Quiesce.resume!/0)

    start_warden(
      fn role ->
        send(parent, {:respawn, role})
        {:ok, "permanent-#{role}"}
      end,
      reconcile_ms: 10,
      expected_roles_fun: fn -> ["architect"] end,
      live_roles_fun: fn -> [] end
    )

    # The positive phase below proves quiescence, rather than disabled autoboot, blocked the spawn.
    refute_receive {:respawn, _}, 200

    Quiesce.resume!()
    assert_receive {:respawn, "architect"}, 1_000
  end

  test "reconciliation tick: RAISING enumeration → nothing respawned (the net never becomes a danger)" do
    parent = self()

    warden =
      start_warden(
        fn role ->
          send(parent, {:respawn, role})
          {:ok, "permanent-#{role}"}
        end,
        reconcile_ms: 10,
        expected_roles_fun: fn -> raise "unreadable catalog" end,
        live_roles_fun: fn -> [] end
      )

    refute_receive {:respawn, _}, 200
    assert Process.alive?(warden)
  end

  test "F-01 (codex audit): a BURST of pod.failed for one role schedules ONE respawn, not N" do
    parent = self()

    # Delay the timer until the entire burst has been handled, to exercise deduplication.
    warden =
      start_warden(
        fn role ->
          send(parent, {:respawn, role})
          {:ok, "permanent-#{role}"}
        end,
        backoff_base_ms: 150
      )

    for _ <- 1..5, do: send(warden, pod_failed("permanent-architect"))

    assert_receive {:respawn, "architect"}, 1_000
    refute_receive {:respawn, "architect"}, 400
  end

  test "F-01: after the pending timer fires, a NEW death re-schedules (dedup is per in-flight timer, not permanent)" do
    parent = self()

    warden =
      start_warden(fn role ->
        send(parent, {:respawn, role})
        {:ok, "permanent-#{role}"}
      end)

    send(warden, pod_failed("permanent-architect"))
    assert_receive {:respawn, "architect"}, 1_000

    send(warden, pod_failed("permanent-architect"))
    assert_receive {:respawn, "architect"}, 1_000
  end

  test "backoff_delay/2: capped exponential, pure" do
    assert PermanentWarden.backoff_delay(0, 5_000) == 5_000
    assert PermanentWarden.backoff_delay(1, 5_000) == 10_000
    assert PermanentWarden.backoff_delay(3, 5_000) == 40_000
    assert PermanentWarden.backoff_delay(10, 5_000) == 600_000
    assert PermanentWarden.backoff_delay(1_000_000, 5_000) == 600_000
  end
end
