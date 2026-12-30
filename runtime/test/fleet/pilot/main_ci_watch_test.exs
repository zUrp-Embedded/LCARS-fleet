defmodule Fleet.Pilot.MainCiWatchTest do
  @moduledoc """
  The CI reader of `main`: what a finished run of `ci.yml` tells the architect, what it does not,
  and what an unreadable forge leaves behind. Passes are played by `check_now/1`; the forge is a
  stub answering from an Agent the test fills, and counting the reads it serves.

  The architect's pod id is a stub too (`architect_pod_id`): the real one resolves the delegate
  role from the catalogue on disk at every pass — several YAML reads and schema validations, the
  whole cost of a pass here, that a loaded runner stretches past `check_now`'s 5 s. The last test
  holds the stub to the real resolution, outside any pass.
  """
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  alias Fleet.Pilot.MainCiWatch
  alias Fleet.Project.Architect, as: ProjectArchitect

  @moduletag :tmp_dir

  @repo "fleet/demo"
  @sha "2733ded578047a35e504442a7ae1e4837d7bba04"

  defmodule Forge do
    @moduledoc false
    # Answers read from the Agent named in the forge opts; each read is counted there.
    def list_runs(repo, filters, opts) do
      agent = Keyword.fetch!(opts, :agent)
      read = {repo, filters}
      Agent.update(agent, fn st -> Map.update(st, :list_runs, [read], &[read | &1]) end)
      Agent.get(agent, & &1.runs)
    end

    def run_jobs(_repo, run_id, opts) do
      agent = Keyword.fetch!(opts, :agent)
      Agent.get(agent, & &1.jobs).(run_id)
    end
  end

  defp start_watch(tmp, extra \\ []) do
    test = self()
    File.write!(Path.join(tmp, "fleet.feed"), "")

    {:ok, agent} =
      Agent.start_link(fn ->
        %{runs: {:ok, %{runs: [], total: 0}}, jobs: fn _ -> {:ok, failed_jobs()} end}
      end)

    opts =
      Keyword.merge(
        [
          name: nil,
          # Far away: the passes of a test are the ones it plays.
          interval_ms: 3_600_000,
          forge: Forge,
          forge_opts: [agent: agent],
          projects: fn -> {:ok, [@repo]} end,
          architect_pod_id: &architect_pod_id/1,
          pod_info: fn
            "architect-demo" -> {:ok, %{pod_dir: tmp}}
            _other -> {:error, :not_found}
          end,
          notify: fn pod_id, msg ->
            send(test, {:notified, pod_id, msg})
            :ok
          end
        ],
        extra
      )

    {:ok, pid} = GenServer.start_link(MainCiWatch, opts)
    {pid, agent}
  end

  defp architect_pod_id(@repo), do: "architect-demo"

  defp runs(agent, runs), do: answer(agent, {:ok, %{runs: runs, total: length(runs)}})
  defp answer(agent, reply), do: Agent.update(agent, &%{&1 | runs: reply})
  defp list_reads(agent), do: agent |> Agent.get(&Map.get(&1, :list_runs, [])) |> length()

  defp run(over) do
    Map.merge(
      %{
        id: 2791,
        workflow: "ci.yml@refs/heads/main",
        event: "push",
        status: "completed",
        conclusion: "failure",
        branch: "main",
        head_sha: @sha,
        started_at: nil,
        completed_at: nil
      },
      Map.new(over)
    )
  end

  defp failed_jobs,
    do: [
      %{id: 1, name: "gates", status: "completed", conclusion: "failure"},
      %{id: 2, name: "lint", status: "completed", conclusion: "success"}
    ]

  defp feed(tmp), do: tmp |> Path.join("fleet.feed") |> File.read!()
  defp feed_lines(tmp), do: tmp |> feed() |> String.split("\n", trim: true)

  describe "a red main" do
    test "is told once: feed line and info wake with run_id, short sha and failed jobs",
         %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp)
      runs(agent, [run([])])

      assert MainCiWatch.check_now(pid) == %{@repo => 2791}

      assert_received {:notified, "architect-demo", "info : " <> line}
      assert line =~ "run_id 2791"
      assert line =~ "2733ded"
      refute line =~ "2733ded5"
      assert line =~ "gates"
      refute line =~ "lint"
      assert [stamped] = feed_lines(tmp)
      assert stamped =~ line

      # The same run at the next pass: nothing more.
      MainCiWatch.check_now(pid)
      refute_received {:notified, _, _}
      assert length(feed_lines(tmp)) == 1
    end

    test "a new red run after a told one is told too", %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp)
      runs(agent, [run([])])
      MainCiWatch.check_now(pid)
      assert_received {:notified, _, _}

      runs(agent, [run(id: 2800), run([])])
      assert MainCiWatch.check_now(pid) == %{@repo => 2800}
      assert_received {:notified, "architect-demo", "info : " <> line}
      assert line =~ "run_id 2800"
    end

    test "launched by push is told", %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp)
      runs(agent, [run(event: "push")])
      MainCiWatch.check_now(pid)
      assert_received {:notified, "architect-demo", "info : " <> line}
      assert line =~ "push"
    end

    test "launched by schedule is told the same way", %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp)
      runs(agent, [run(event: "schedule")])
      assert MainCiWatch.check_now(pid) == %{@repo => 2791}
      assert_received {:notified, "architect-demo", "info : " <> line}
      assert line =~ "run_id 2791"
      assert length(feed_lines(tmp)) == 1
    end

    test "the last FINISHED ci.yml run is the one read: one in flight above it does not hide it",
         %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp)
      runs(agent, [run(id: 2900, status: "in_progress", conclusion: nil), run([])])
      assert MainCiWatch.check_now(pid) == %{@repo => 2791}
      assert_received {:notified, _, _}
    end
  end

  describe "back to green" do
    test "a green after a told red is one feed line, without a wake", %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp)
      runs(agent, [run([])])
      MainCiWatch.check_now(pid)
      assert_received {:notified, _, _}

      runs(agent, [run(id: 2795, conclusion: "success"), run([])])
      assert MainCiWatch.check_now(pid) == %{}
      refute_received {:notified, _, _}
      assert [_red, green] = feed_lines(tmp)
      assert green =~ "`main` revenu au vert"
      assert green =~ "run_id 2795"

      # Green after green: nothing.
      runs(agent, [run(id: 2799, conclusion: "success")])
      MainCiWatch.check_now(pid)
      refute_received {:notified, _, _}
      assert length(feed_lines(tmp)) == 2
    end

    test "a green never preceded by a told red says nothing", %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp)
      runs(agent, [run(conclusion: "success")])
      MainCiWatch.check_now(pid)
      refute_received {:notified, _, _}
      assert feed(tmp) == ""
    end
  end

  describe "a rerun of a told red" do
    # The run N told red is rerun: it keeps its id and goes back to queued or in flight, and the
    # first finished ci.yml run of the list becomes M < N, already overtaken when N was read.
    for status <- ["queued", "in_progress"], older <- ["failure", "success"] do
      test "N #{status} above an older #{older} run: no feed line, no wake", %{tmp_dir: tmp} do
        {pid, agent} = start_watch(tmp)
        runs(agent, [run(id: 2800), run(id: 2791, conclusion: unquote(older))])
        assert MainCiWatch.check_now(pid) == %{@repo => 2800}
        assert_received {:notified, _, _}

        runs(agent, [
          run(id: 2800, status: unquote(status), conclusion: nil),
          run(id: 2791, conclusion: unquote(older))
        ])

        assert MainCiWatch.check_now(pid) == %{@repo => 2800}
        refute_received {:notified, _, _}
        assert length(feed_lines(tmp)) == 1
      end
    end

    test "the rerun finishing green is « revenu au vert », once", %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp)
      runs(agent, [run(id: 2800), run([])])
      MainCiWatch.check_now(pid)
      assert_received {:notified, _, _}

      runs(agent, [run(id: 2800, status: "in_progress", conclusion: nil), run([])])
      MainCiWatch.check_now(pid)

      runs(agent, [run(id: 2800, conclusion: "success"), run([])])
      assert MainCiWatch.check_now(pid) == %{}
      MainCiWatch.check_now(pid)
      refute_received {:notified, _, _}
      assert [_red, green] = feed_lines(tmp)
      assert green =~ "`main` revenu au vert"
      assert green =~ "run_id 2800"
    end

    test "the rerun finishing red again is the run already told: nothing more", %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp)
      runs(agent, [run(id: 2800), run([])])
      MainCiWatch.check_now(pid)
      assert_received {:notified, _, _}

      runs(agent, [run(id: 2800, status: "queued", conclusion: nil), run([])])
      MainCiWatch.check_now(pid)

      runs(agent, [run(id: 2800), run([])])
      assert MainCiWatch.check_now(pid) == %{@repo => 2800}
      refute_received {:notified, _, _}
      assert length(feed_lines(tmp)) == 1
    end

    test "a newer run read after the rerun is news as before", %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp)
      runs(agent, [run(id: 2800), run([])])
      MainCiWatch.check_now(pid)
      assert_received {:notified, _, _}

      runs(agent, [run(id: 2800, status: "queued", conclusion: nil), run([])])
      MainCiWatch.check_now(pid)

      runs(agent, [run(id: 2810), run(id: 2800), run([])])
      assert MainCiWatch.check_now(pid) == %{@repo => 2810}
      assert_received {:notified, "architect-demo", "info : " <> line}
      assert line =~ "run_id 2810"
    end

    test "another workflow finished above, on main, does not hide an older ci.yml red",
         %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp)
      probe = run(id: 2850, workflow: "probe-test-relevance.yml@refs/heads/main")

      runs(agent, [probe, run(id: 2800, status: "in_progress", conclusion: nil)])
      assert MainCiWatch.check_now(pid) == %{}

      runs(agent, [probe, run(id: 2800)])
      assert MainCiWatch.check_now(pid) == %{@repo => 2800}
      assert_received {:notified, "architect-demo", "info : " <> line}
      assert line =~ "run_id 2800"
    end
  end

  describe "what is not told" do
    for {label, over} <- [
          {"in flight", [status: "in_progress", conclusion: nil]},
          {"queued", [status: "queued", conclusion: nil]},
          {"cancelled", [conclusion: "cancelled"]},
          {"skipped", [conclusion: "skipped"]},
          {"ci.yml on another branch", [branch: "feature/x"]},
          {"the probe on main", [workflow: "probe-test-relevance.yml@refs/heads/main"]},
          {"an image workflow on main", [workflow: "image.yml@refs/heads/main"]}
        ] do
      test "a failing-looking run that is #{label}", %{tmp_dir: tmp} do
        {pid, agent} = start_watch(tmp)
        runs(agent, [run(unquote(over))])
        assert MainCiWatch.check_now(pid) == %{}
        refute_received {:notified, _, _}
        assert feed(tmp) == ""
      end
    end

    test "a cancelled run after a told red neither repeats nor clears it", %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp)
      runs(agent, [run([])])
      MainCiWatch.check_now(pid)
      assert_received {:notified, _, _}

      runs(agent, [run(id: 2796, conclusion: "cancelled"), run([])])
      assert MainCiWatch.check_now(pid) == %{@repo => 2791}
      refute_received {:notified, _, _}
      assert length(feed_lines(tmp)) == 1
    end

    test "a project without an architect: nothing told, its runs not even read",
         %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp, pod_info: fn _ -> {:error, :not_found} end)
      runs(agent, [run([])])
      assert MainCiWatch.check_now(pid) == %{}
      refute_received {:notified, _, _}
      assert list_reads(agent) == 0
    end

    test "a project without CI on main", %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp)
      runs(agent, [])
      assert MainCiWatch.check_now(pid) == %{}
      refute_received {:notified, _, _}
      assert feed(tmp) == ""
    end
  end

  describe "an unreadable forge" do
    test "a failed run listing writes nothing, is logged, and the next pass tells",
         %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp)
      answer(agent, {:error, {:http, 502, "bad gateway"}})

      log = capture_log(fn -> assert MainCiWatch.check_now(pid) == %{} end)
      assert log =~ "MainCiWatch"
      assert log =~ @repo
      assert log =~ "502"
      refute_received {:notified, _, _}
      assert feed(tmp) == ""

      runs(agent, [run([])])
      assert MainCiWatch.check_now(pid) == %{@repo => 2791}
      assert_received {:notified, _, _}
    end

    test "a failed read after a told red does not fake a green", %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp)
      runs(agent, [run([])])
      MainCiWatch.check_now(pid)
      assert_received {:notified, _, _}

      answer(agent, {:error, :timeout})
      capture_log(fn -> assert MainCiWatch.check_now(pid) == %{@repo => 2791} end)
      assert length(feed_lines(tmp)) == 1
    end

    test "unreadable jobs of a red run: nothing told, retried at the next pass",
         %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp)
      runs(agent, [run([])])
      Agent.update(agent, &%{&1 | jobs: fn _ -> {:error, {:http, 500, "boom"}} end})

      log = capture_log(fn -> assert MainCiWatch.check_now(pid) == %{} end)
      assert log =~ "jobs of run 2791"
      refute_received {:notified, _, _}
      assert feed(tmp) == ""

      Agent.update(agent, &%{&1 | jobs: fn _ -> {:ok, failed_jobs()} end})
      assert MainCiWatch.check_now(pid) == %{@repo => 2791}
      assert_received {:notified, _, _}
    end

    test "a failed discovery writes nothing and is logged", %{tmp_dir: tmp} do
      {pid, agent} = start_watch(tmp, projects: fn -> {:error, {"fleet", :timeout}} end)
      runs(agent, [run([])])
      log = capture_log(fn -> assert MainCiWatch.check_now(pid) == %{} end)
      assert log =~ "discovery failed"
      refute_received {:notified, _, _}
    end
  end

  test "one run listing per project per pass, on main, one page", %{tmp_dir: tmp} do
    {pid, agent} = start_watch(tmp)
    runs(agent, [run([])])
    MainCiWatch.check_now(pid)
    assert [{@repo, filters}] = Agent.get(agent, & &1.list_runs)
    assert filters[:branch] == "main"
    assert filters[:limit] == 50
  end

  test "the stubbed architect is the one production names, and production names it by default" do
    assert ProjectArchitect.pod_id_for(@repo) == architect_pod_id(@repo)

    {:ok, pid} =
      GenServer.start_link(MainCiWatch,
        name: nil,
        interval_ms: 3_600_000,
        projects: fn -> {:ok, []} end
      )

    assert :sys.get_state(pid, :infinity).architect_pod_id == (&ProjectArchitect.pod_id_for/1)
  end
end
