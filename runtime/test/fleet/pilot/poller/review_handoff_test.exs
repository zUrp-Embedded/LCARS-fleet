defmodule Fleet.Pilot.Poller.ReviewHandoffTest do
  @moduledoc """
  A producer's review handoff (`StepRunCompleter.complete_pr/2`, intent `:review`: the card's
  jury requested, the human assigned, the build stopwatch stopped, the PR's lock lifted) cut by a
  forge error, then resumed by the poller (`Poller.ReviewVisibility`) without a restart nor a
  hand — the incident of zurp-o-matic #52 (30/11): the jury request timed out after the forge
  had recorded `qualifier` alone.

  One forge double serves the completer and the poller, keeping its tickets, PRs, review records,
  verdicts and running stopwatches between calls, and failing each write as a test asks: nothing
  recorded, part of it, all of it despite the error, or a refusal that never ends. The errors
  are the transport's real shape, `{:transport, %Req.TransportError{reason: :timeout}}`.

  Serial: role tokens are global configuration, and the spawner reaches the test by a
  registered name.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Fleet.Forge.PayloadFixture
  alias Fleet.Pilot.Poller
  alias Fleet.Pilot.PollerBench.StepStubLoader
  alias Fleet.Pilot.StepRunCompleter

  @moduletag :tmp_dir

  @repo "lordzurp/lcars-test"
  @human "lordzurp"
  @issue 42
  @pr 7
  @head "lcars/issue-#{@issue}-engineer"
  @jury ["qualifier", "reviewer"]
  @in_flight "lcars-in-flight"
  @awaits_arch "lcars-awaits-arch"
  @listener :review_handoff_test

  defmodule HandoffForge do
    @moduledoc false
    alias Fleet.Forge.Payload
    alias Fleet.Pilot.PollerBench.StepStubForge

    defdelegate list_org_repos(org, opts), to: StepStubForge
    defdelegate issue_dependencies(repo, n, opts), to: StepStubForge
    defdelegate get_pull(repo, n, opts), to: StepStubForge
    defdelegate commit_ci_state(repo, sha, opts), to: StepStubForge
    defdelegate start_stopwatch(repo, n, opts), to: StepStubForge
    defdelegate route_from_labels(labels), to: StepStubForge
    defdelegate get_predecessor_result(repo, n, opts), to: StepStubForge
    defdelegate get_issue(repo, n, opts), to: StepStubForge
    defdelegate pr_review_verdicts(repo, n, opts), to: StepStubForge
    defdelegate count_change_request_rounds(repo, n, opts), to: StepStubForge
    defdelegate post_route(repo, n, map, step, opts), to: StepStubForge

    def timeout, do: {:transport, %Req.TransportError{reason: :timeout}}

    # ── the completer's side ──
    def open_pr(_repo, _head, _base, _title, _opts), do: {:ok, 7}
    def count_comments_marked(_repo, _n, _prefix, _opts), do: {:ok, 0}

    def set_stage(_repo, n, stage, opts) do
      update(opts, n, fn item ->
        kept = Enum.reject(Payload.label_names(item), &String.starts_with?(&1, "stage/"))
        put_labels(item, kept ++ ["stage/" <> stage])
      end)

      {:ok, :set}
    end

    # ── the writes a test can fail ──
    def request_review(_repo, n, reviewers, opts) do
      tell(opts, {:request_review, n, reviewers})

      case fault(opts, :request_review) do
        nil ->
          record_requests(opts, n, reviewers)
          :ok

        :timeout ->
          {:error, timeout()}

        {:partial, k} ->
          record_requests(opts, n, Enum.take(reviewers, k))
          {:error, timeout()}

        :landed ->
          record_requests(opts, n, reviewers)
          {:error, timeout()}

        :refused ->
          {:error, {:http, 403, %{"message" => "forbidden"}}}
      end
    end

    def set_assignee(_repo, n, login, opts) do
      tell(opts, {:set_assignee, n, login})
      assign = fn -> update(opts, n, &Map.put(&1, "assignees", [%{"login" => login}])) end

      case fault(opts, :set_assignee) do
        nil ->
          assign.()
          {:ok, :set}

        :timeout ->
          {:error, timeout()}

        :landed ->
          assign.()
          {:error, timeout()}

        :refused ->
          {:error, {:http, 403, %{"message" => "forbidden"}}}
      end
    end

    def stop_stopwatch(_repo, n, opts) do
      tell(opts, {:stop_stopwatch, n, Keyword.get(opts, :token)})

      case fault(opts, :stop_stopwatch) do
        nil ->
          Agent.update(agent(opts), fn st -> %{st | running: MapSet.delete(st.running, n)} end)
          :ok

        :timeout ->
          {:error, timeout()}
      end
    end

    # The review records (requests included) and the verdicts the test posts.
    def pr_review_state(_repo, _n, opts) do
      st = state(opts)
      {:ok, %{verdicts: st.verdicts, reviewers: st.records, findings: %{}}}
    end

    # ── the poller's side ──
    def list_open_issues(_repo, opts), do: {:ok, state(opts).issues}

    # Filtered by assignee, as the forge's `assigned_by`.
    def list_open_pulls(_repo, opts) do
      scope = Keyword.get(opts, :assigned_by)
      tell(opts, {:listed_pulls, scope})
      pulls = state(opts).pulls

      if scope,
        do: {:ok, Enum.filter(pulls, &(scope in Payload.assignee_logins(&1)))},
        else: {:ok, pulls}
    end

    def add_label(_repo, n, label, opts) do
      tell(opts, {:add_label, n, label})
      update(opts, n, &put_labels(&1, Enum.uniq(Payload.label_names(&1) ++ [label])))
      {:ok, :added}
    end

    def remove_label(_repo, n, label, opts) do
      tell(opts, {:remove_label, n, label})
      update(opts, n, &put_labels(&1, Payload.label_names(&1) -- [label]))
      {:ok, :removed}
    end

    def post_comment(_repo, n, body, opts) do
      tell(opts, {:comment, n, body})
      {:ok, :posted}
    end

    # The system wrote every route these fixtures carry.
    def system_route(_repo, n, opts) do
      case Enum.find(state(opts).issues, &(&1["number"] == n)) do
        %{"labels" => labels} -> route_from_labels(labels)
        _ -> :none
      end
    end

    def get_route(repo, n, opts), do: system_route(repo, n, opts)

    # A fault list is served in order, one per call; `{:always, f}` is served forever.
    defp fault(opts, op) do
      Agent.get_and_update(agent(opts), fn st ->
        case Map.get(st.faults, op, []) do
          [{:always, f}] -> {f, st}
          [f | rest] -> {f, %{st | faults: Map.put(st.faults, op, rest)}}
          [] -> {nil, st}
        end
      end)
    end

    defp record_requests(opts, n, reviewers) do
      Agent.update(agent(opts), fn st ->
        pulls = touch(st.pulls, n, &add_requested(&1, reviewers))
        %{st | pulls: pulls, records: Enum.uniq(st.records ++ reviewers)}
      end)
    end

    defp add_requested(pr, reviewers) do
      logins = Enum.map(pr["requested_reviewers"] || [], & &1["login"])
      all = Enum.uniq(logins ++ reviewers)
      Map.put(pr, "requested_reviewers", Enum.map(all, &%{"login" => &1}))
    end

    defp agent(opts), do: Keyword.fetch!(opts, :_test_agent)
    defp state(opts), do: Agent.get(agent(opts), & &1)
    defp tell(opts, msg), do: send(Keyword.fetch!(opts, :_test_pid), msg)

    defp update(opts, n, fun) do
      Agent.update(agent(opts), fn st ->
        %{st | issues: touch(st.issues, n, fun), pulls: touch(st.pulls, n, fun)}
      end)
    end

    defp touch(items, n, fun),
      do: Enum.map(items, fn item -> if item["number"] == n, do: fun.(item), else: item end)

    defp put_labels(item, names), do: Map.put(item, "labels", Enum.map(names, &%{"name" => &1}))
  end

  # The card: its jury is the one #52 lost half of.
  defmodule HandoffCardLoader do
    @moduledoc false
    def load!("brief-gate") do
      %{
        "name" => "brief-gate",
        "ci" => "ignore",
        "jury" => ["qualifier", "reviewer"],
        "max_rework_rounds" => 2,
        "steps" => %{
          "brief-review" => %{"role" => "qualifier", "needs" => []},
          "build" => %{"role" => "engineer", "needs" => ["brief-review"]}
        }
      }
    end
  end

  # Every pod the poller spawns is told to the test, by its pod id (which names its role).
  defmodule HandoffSpawner do
    @moduledoc false
    def spawn_pod(_profile, _issue_id, opts) do
      if pid = Process.whereis(:review_handoff_test),
        do: send(pid, {:spawned, Keyword.get(opts, :pod_id)})

      {:ok, self()}
    end

    def list_pods, do: []
    def wake_pod(_pod_id), do: :ok
  end

  defmodule StubDeliverable do
    @moduledoc false
    def publish(_opts), do: {:ok, %{commit_sha: "deadbeef", pushed?: true, mode: :git_native}}
  end

  setup %{tmp_dir: tmp} do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :credentials_role_tokens_dir, tmp)
    Fleet.TestEnv.put_role_token!("engineer", "tok-engineer")
    Fleet.TestEnv.put_role_token!("gatekeeper", "tok-gatekeeper")
    register_listener!(50)
    :ok
  end

  # The previous test's process may still hold the name for an instant.
  defp register_listener!(0), do: raise("#{inspect(@listener)} never freed")

  defp register_listener!(tries) do
    Process.register(self(), @listener)
  rescue
    ArgumentError ->
      Process.sleep(10)
      register_listener!(tries - 1)
  end

  # ── fixtures ──

  # The ticket at its build; the completer moves it to review.
  defp ticket do
    PayloadFixture.issue(
      number: @issue,
      body: "x",
      label_names: ["wfmap/brief-gate", "stage/build"],
      assignee_logins: [@human]
    )
  end

  # The PR the engineer's delivery just opened, its lock held until the handoff lifts it.
  defp delivered_pr do
    %{
      "number" => @pr,
      "state" => "open",
      "assignees" => [],
      "head" => %{"ref" => @head},
      "base" => %{"ref" => "main"},
      "requested_reviewers" => [],
      "labels" => [%{"name" => @in_flight}]
    }
  end

  defp forge(faults) do
    {:ok, agent} =
      Agent.start_link(fn ->
        %{
          issues: [ticket()],
          pulls: [delivered_pr()],
          records: [],
          verdicts: %{},
          running: MapSet.new([@issue]),
          faults: faults
        }
      end)

    {agent, [_test_agent: agent, _test_pid: self()]}
  end

  defp set_faults(agent, faults), do: Agent.update(agent, &%{&1 | faults: faults})

  defp review_step_run do
    %{
      repo: @repo,
      issue_number: @issue,
      role: "engineer",
      base_branch: "main",
      pr_role: :producer,
      intent: :review,
      next_assignee: nil,
      producer_branch: @head,
      deliverable_opts: %{
        mode: :git_native,
        workspace: "/tmp/ws",
        base_sha: "cafe",
        target_branch: @head
      }
    }
  end

  # The engineer's step ends: its review handoff, as the consumer runs it.
  defp hand_off(opts) do
    StepRunCompleter.complete_pr(review_step_run(),
      deliverable: StubDeliverable,
      forge_client: HandoffForge,
      forge_opts: opts,
      trial_proof: false,
      reviewer_roles: @jury,
      human_resolver: fn -> {:ok, @human} end
    )
  end

  defp start_poller(opts, durable_ms \\ nil) do
    if durable_ms,
      do: Fleet.TestEnv.put_env_restoring(:lcars_fleet, :review_handoff_durable_ms, durable_ms)

    name = :"P_handoff_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      Poller.start_link(
        name: name,
        repo: @repo,
        human: @human,
        start_tick?: false,
        protection_reconciler: fn _repo, _opts -> :ok end,
        forge_client: HandoffForge,
        forge_opts: opts,
        loader: StepStubLoader,
        workflow_map_loader: HandoffCardLoader,
        spawner: HandoffSpawner,
        architect_keeper: fn _repo, _opts -> {:ok, :stub} end
      )

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    name
  end

  defp poll(name) do
    {tally, _log} = with_log(fn -> Poller.force_poll(name) end)
    tally
  end

  defp drain(acc \\ []) do
    receive do
      msg -> drain([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp pr_state(agent), do: Agent.get(agent, fn st -> hd(st.pulls) end)
  defp assignees(agent), do: Enum.map(pr_state(agent)["assignees"], & &1["login"])
  defp running?(agent), do: Agent.get(agent, &MapSet.member?(&1.running, @issue))

  defp requested(agent),
    do: agent |> pr_state() |> Map.get("requested_reviewers") |> Enum.map(& &1["login"])

  defp spawned(msgs), do: for({:spawned, pod_id} <- msgs, do: pod_id)
  defp requests(msgs), do: for({:request_review, @pr, roles} <- msgs, do: roles)
  defp assignments(msgs), do: for({:set_assignee, @pr, login} <- msgs, do: login)
  defp escalations(msgs), do: for({:add_label, @issue, @awaits_arch} <- msgs, do: :escalated)

  # Polls until a pod of `role` is spawned, at most `max` passes; returns every message seen.
  defp poll_until_spawned(name, role, max, seen \\ [])

  defp poll_until_spawned(_name, role, 0, seen),
    do: flunk("no #{role} pod spawned; seen: #{inspect(seen, limit: :infinity)}")

  defp poll_until_spawned(name, role, max, seen) do
    assert %{errors: 0} = poll(name)
    msgs = seen ++ drain()

    if Enum.any?(spawned(msgs), &(&1 =~ role)),
      do: msgs,
      else: poll_until_spawned(name, role, max - 1, msgs)
  end

  describe "criterion 1 — a handoff cut by a timeout, resumed by the next pass (non-regression)" do
    test "at the jury request: the next pass assigns the PR, and its lock is reclaimed after" do
      {agent, opts} = forge(%{request_review: [:timeout]})

      assert {:error, {:request_review, {:transport, %Req.TransportError{reason: :timeout}}}} =
               hand_off(opts)

      assert assignees(agent) == []
      assert "stage/review" in Fleet.Forge.Payload.label_names(hd(Agent.get(agent, & &1.issues)))
      _ = drain()

      name = start_poller(opts)
      assert %{errors: 0} = poll(name)
      assert assignments(drain()) == [@human]
      assert assignees(agent) == [@human]

      # Listed from now on: its lock without a pod is a suspect, then reclaimed.
      poll(name)
      poll(name)
      assert {:remove_label, @pr, @in_flight} in drain()
    end

    test "at the assignment: the next pass assigns the PR, and its lock is reclaimed after" do
      {agent, opts} = forge(%{set_assignee: [:timeout]})

      assert {:error, {:assign_human, {:transport, %Req.TransportError{reason: :timeout}}}} =
               hand_off(opts)

      assert assignees(agent) == []
      _ = drain()

      name = start_poller(opts)
      poll(name)
      assert assignments(drain()) == [@human]

      poll(name)
      poll(name)
      assert {:remove_label, @pr, @in_flight} in drain()
    end
  end

  describe "criterion 2 — a jury the forge recorded in part (#52)" do
    test "every juror of the card ends requested on the PR and dispatched, none promoted before" do
      {agent, opts} = forge(%{request_review: [{:partial, 1}]})

      assert {:error, {:request_review, _}} = hand_off(opts)
      assert requested(agent) == ["qualifier"]
      _ = drain()

      name = start_poller(opts)

      # The first pass requests the missing juror alone, before the PR is made visible.
      assert %{errors: 0} = poll(name)
      msgs = drain()
      assert requests(msgs) == [["reviewer"]]
      assert assignments(msgs) == [@human]
      assert Enum.sort(requested(agent)) == @jury

      # Its lock reclaimed, the PR's first pending juror is dispatched…
      msgs = poll_until_spawned(name, "qualifier", 4)
      refute Enum.any?(spawned(msgs), &(&1 =~ "reviewer"))

      # …which approves and lifts its lock: the approval of half the jury does not promote, the
      # other juror is dispatched.
      Agent.update(agent, &%{&1 | verdicts: %{"qualifier" => :approved}})
      HandoffForge.remove_label(@repo, @pr, @in_flight, opts)
      _ = drain()

      msgs = poll_until_spawned(name, "reviewer", 2)
      refute Enum.any?(msgs, &match?({:request_review, _, _}, &1))

      # No agent run was replayed: the engineer's pod is never spawned again.
      refute Enum.any?(spawned(msgs), &(&1 =~ "engineer"))
    end

    test "a juror's approval already on the PR when it becomes visible does not promote it" do
      {agent, opts} = forge(%{request_review: [{:partial, 1}]})
      assert {:error, {:request_review, _}} = hand_off(opts)

      Agent.update(agent, &%{&1 | verdicts: %{"qualifier" => :approved}})
      HandoffForge.remove_label(@repo, @pr, @in_flight, opts)
      _ = drain()

      name = start_poller(opts)
      poll(name)
      assert requests(drain()) == [["reviewer"]]

      msgs = poll_until_spawned(name, "reviewer", 2)
      refute Enum.any?(spawned(msgs), &(&1 =~ "qualifier"))
    end
  end

  describe "criterion 3 — the build stopwatch" do
    test "a handoff cut at the jury request still stops it, under the producer's account" do
      {agent, opts} = forge(%{request_review: [:timeout]})

      assert {:error, {:request_review, _}} = hand_off(opts)
      assert {:stop_stopwatch, @issue, "tok-engineer"} in drain()
      refute running?(agent)
    end

    test "a stop that failed with the handoff is made by the poller, before the assignment" do
      {agent, opts} = forge(%{request_review: [:timeout], stop_stopwatch: [:timeout]})

      assert {:error, {:request_review, _}} = hand_off(opts)
      assert running?(agent)
      _ = drain()

      # The poller's own first stop fails too: the PR is not assigned, the next pass does both.
      set_faults(agent, %{stop_stopwatch: [:timeout]})
      name = start_poller(opts)

      poll(name)
      msgs = drain()
      assert {:stop_stopwatch, @issue, "tok-engineer"} in msgs
      assert assignments(msgs) == []
      assert running?(agent)

      poll(name)
      msgs = drain()
      assert {:stop_stopwatch, @issue, "tok-engineer"} in msgs
      assert assignments(msgs) == [@human]
      refute running?(agent)
    end
  end

  describe "criterion 4 — replaying spoils nothing" do
    test "a jury request recorded despite its timeout is not made again" do
      {agent, opts} = forge(%{request_review: [:landed]})

      assert {:error, {:request_review, _}} = hand_off(opts)
      assert Enum.sort(requested(agent)) == @jury
      _ = drain()

      name = start_poller(opts)
      assert %{errors: 0} = poll(name)
      msgs = drain()
      assert requests(msgs) == []
      assert assignments(msgs) == [@human]
    end

    test "an assignment set despite its timeout: nothing is written again, nothing fails" do
      {agent, opts} = forge(%{set_assignee: [:landed]})

      assert {:error, {:assign_human, _}} = hand_off(opts)
      assert assignees(agent) == [@human]
      refute running?(agent)
      _ = drain()

      name = start_poller(opts)
      assert %{errors: 0} = poll(name)
      msgs = drain()
      refute {:listed_pulls, nil} in msgs
      assert requests(msgs) == []
      assert assignments(msgs) == []
    end

    test "the poller's own request recorded despite its timeout is not made a second time" do
      {agent, opts} = forge(%{request_review: [{:partial, 1}]})
      assert {:error, {:request_review, _}} = hand_off(opts)
      _ = drain()

      set_faults(agent, %{request_review: [:landed]})
      name = start_poller(opts)

      poll(name)
      msgs = drain()
      assert requests(msgs) == [["reviewer"]]
      assert assignments(msgs) == []

      poll(name)
      msgs = drain()
      assert requests(msgs) == []
      assert assignments(msgs) == [@human]
      assert Enum.sort(requested(agent)) == @jury
    end
  end

  describe "criterion 5 — a failure that lasts goes to the architect" do
    test "an assignment refused without end: escalated once, naming the ticket, the PR, the cause" do
      {agent, opts} = forge(%{set_assignee: [:timeout]})
      assert {:error, {:assign_human, _}} = hand_off(opts)
      _ = drain()

      set_faults(agent, %{set_assignee: [{:always, :refused}]})
      name = start_poller(opts, 0)

      # Below the bound (3 failed passes): retried, not escalated.
      poll(name)
      poll(name)
      msgs = drain()
      assert length(assignments(msgs)) == 2
      assert escalations(msgs) == []

      poll(name)
      msgs = drain()
      assert escalations(msgs) == [:escalated]
      assert [body] = for({:comment, @issue, body} <- msgs, do: body)
      assert body =~ "PR ##{@pr}"
      assert body =~ "issue ##{@issue}"
      assert body =~ "l'assignation de la PR"
      assert body =~ "403"
      assert body =~ "[review-handoff-escalation:pr-#{@pr}:assign]"

      # The ticket now awaits its architect: nothing is tried nor escalated again.
      poll(name)
      poll(name)
      msgs = drain()
      assert assignments(msgs) == []
      assert escalations(msgs) == []

      # The architect lifts the wait while the cause stands: tried again, not escalated again.
      HandoffForge.remove_label(@repo, @issue, @awaits_arch, opts)
      _ = drain()
      poll(name)
      poll(name)
      msgs = drain()
      assert length(assignments(msgs)) == 2
      assert escalations(msgs) == []
    end

    test "a jury request refused without end: escalated with that cause, the PR left unassigned" do
      {agent, opts} = forge(%{request_review: [{:partial, 1}]})
      assert {:error, {:request_review, _}} = hand_off(opts)
      _ = drain()

      set_faults(agent, %{request_review: [{:always, :refused}]})
      name = start_poller(opts, 0)

      poll(name)
      poll(name)
      poll(name)
      msgs = drain()
      assert escalations(msgs) == [:escalated]
      assert assignments(msgs) == []
      assert [body] = for({:comment, @issue, body} <- msgs, do: body)
      assert body =~ "la demande de revue des jurés manquants"
      assert body =~ "[review-handoff-escalation:pr-#{@pr}:request_review]"
      assert assignees(agent) == []
    end

    test "the bound is a duration too: failures younger than it are not escalated" do
      {agent, opts} = forge(%{set_assignee: [:timeout]})
      assert {:error, {:assign_human, _}} = hand_off(opts)
      _ = drain()

      set_faults(agent, %{set_assignee: [{:always, :refused}]})
      name = start_poller(opts)

      for _ <- 1..5, do: poll(name)
      msgs = drain()
      assert length(assignments(msgs)) == 5
      assert escalations(msgs) == []
    end
  end

  describe "criterion 6 — the poller's scope" do
    test "the listing stays the human's; the unscoped read only while a review PR is out of it" do
      {_agent, opts} = forge(%{request_review: [:timeout]})
      assert {:error, {:request_review, _}} = hand_off(opts)
      _ = drain()

      name = start_poller(opts)
      poll(name)
      msgs = drain()
      assert {:listed_pulls, @human} in msgs
      assert {:listed_pulls, nil} in msgs

      poll(name)
      msgs = drain()
      assert {:listed_pulls, @human} in msgs
      refute {:listed_pulls, nil} in msgs
    end
  end

  test "the log says why a resumption failed" do
    {agent, opts} = forge(%{set_assignee: [:timeout]})
    assert {:error, {:assign_human, _}} = hand_off(opts)
    set_faults(agent, %{set_assignee: [:timeout]})
    name = start_poller(opts)

    log = capture_log(fn -> Poller.force_poll(name) end)
    assert log =~ "review handoff is NOT resumed: assign FAILED"
  end
end
