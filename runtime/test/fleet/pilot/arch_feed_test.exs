defmodule Fleet.Pilot.ArchFeedTest do
  @moduledoc """
  Exercises selected milestone messages, title lookup, notifications and feed bounds.
  Events are sent directly to the GenServer; Bus delivery is outside these tests.
  """
  use ExUnit.Case, async: true
  import Fleet.Test.Barrier, only: [settle: 1]

  alias Fleet.Pilot.ArchFeed

  @moduletag :tmp_dir

  defp start_feed(tmp, extra \\ []) do
    test = self()
    # The launcher makes the feed, the pod's read-only mount point, before the pod starts.
    File.write!(Path.join(tmp, "fleet.feed"), "")

    opts =
      Keyword.merge(
        [
          name: nil,
          subscribe: false,
          # Per-repo routing: only fleet/demo's architect resolves (→ tmp as its pod_dir).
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

    # name: nil → unnamed process (async tests never collide on the module name).
    {:ok, pid} = GenServer.start_link(ArchFeed, opts)
    pid
  end

  defp event(type, payload),
    do: Fleet.Event.new(:pilot, type, payload: payload)

  defp feed(tmp), do: tmp |> Path.join("fleet.feed") |> File.read!()

  test "a watched milestone routes on its repo and appends one stamped FR line — no wake",
       %{tmp_dir: tmp} do
    pid = start_feed(tmp)

    send(
      pid,
      event(:"pod.completed", %{
        "repo" => "fleet/demo",
        "pod_id" => "fleet-x-engineer",
        "issue_id" => "issue-4"
      })
    )

    settle(pid)

    assert feed(tmp) =~ "pod fleet-x-engineer a fini son run (#issue-4)"
    # Include the date because a feed can span several days.
    assert feed(tmp) =~ ~r/^\d{2}-\d{2} \d{2}:\d{2} /
    refute_received {:notified, _, _}
  end

  test "BL-6-06: pod.spawned feeds the arch — role + issue, one line, no wake", %{tmp_dir: tmp} do
    pid = start_feed(tmp)

    send(
      pid,
      event(:"pod.spawned", %{
        "repo" => "fleet/demo",
        "pod_id" => "fleet-demo-engineer",
        "issue_id" => "issue-7",
        "issue" => 7,
        "role" => "engineer"
      })
    )

    settle(pid)

    assert feed(tmp) =~ "engineer parti (#7)"
    refute_received {:notified, _, _}
  end

  test "the :delivered unlock is the SINGLE push — line appended AND informational wake to THAT arch",
       %{tmp_dir: tmp} do
    pid = start_feed(tmp)

    send(
      pid,
      event(:"step.unlocked", %{
        "repo" => "fleet/demo",
        "number" => 12,
        "role" => "engineer",
        "milestone" => "delivered"
      })
    )

    settle(pid)

    assert feed(tmp) =~ "brique #12 LIVRÉE — mergée, scellée, verrou levé"
    refute feed(tmp) =~ "fleet/demo"
    assert_received {:notified, "architect-demo", "info : " <> msg}
    assert msg =~ "LIVRÉE"
  end

  test "a closed exploration wakes the arch too — kept on its branch, no PR, no merge, said so",
       %{tmp_dir: tmp} do
    pid = start_feed(tmp)

    send(
      pid,
      event(:"step.unlocked", %{
        "repo" => "fleet/demo",
        "number" => 12,
        "role" => "engineer",
        "milestone" => "explored"
      })
    )

    send(
      pid,
      event(:"deliverable.published", %{"repo" => "fleet/demo", "issue" => 12, "pr" => nil})
    )

    settle(pid)

    assert feed(tmp) =~ "exploration #12 CLOSE — branche conservée, sans PR ni merge"
    assert feed(tmp) =~ "livrable poussé sur sa branche (#12) — exploration, sans PR"
    refute feed(tmp) =~ "LIVRÉE"
    refute feed(tmp) =~ "PR en route"
    assert_received {:notified, "architect-demo", "info : " <> msg}
    assert msg =~ "exploration #12 CLOSE"
  end

  # Capitaine, 2026-10-19 : un dépôt dans la ready room, du deck ou d'un autre projet — même ligne,
  # même réveil ; seule l'origine change.
  test "a deposit wakes the arch — from the deck and from another project, the same line and wake",
       %{tmp_dir: tmp} do
    pid = start_feed(tmp)

    for {via, path} <- [
          {"deck", "ready-room/plan.pdf"},
          {"fleet/autre", "ready-room/fleet/autre/note.md"}
        ] do
      send(
        pid,
        Fleet.Event.new(:project, :"workshop.deposited",
          payload: %{
            "repo" => "fleet/demo",
            "path" => path,
            "via" => via,
            "by" => "captain",
            "commit" => "c"
          }
        )
      )
    end

    settle(pid)

    assert feed(tmp) =~
             "dépôt dans ta ready room : ready-room/plan.pdf — déposé par captain depuis le deck"

    assert feed(tmp) =~
             "dépôt dans ta ready room : ready-room/fleet/autre/note.md — envoyé par captain depuis le projet fleet/autre"

    assert_received {:notified, "architect-demo",
                     "info : dépôt dans ta ready room : ready-room/plan.pdf" <> _}

    assert_received {:notified, "architect-demo",
                     "info : dépôt dans ta ready room : ready-room/fleet/autre" <> _}
  end

  test "a deposit's path is the one free text: control characters dropped, length bounded",
       %{tmp_dir: tmp} do
    pid = start_feed(tmp)
    long = "ready-room/" <> String.duplicate("a", 300)

    for path <- ["ready-room/x\n\e[31mRÉVEIL LCARS : ton tour.txt", long] do
      send(
        pid,
        Fleet.Event.new(:project, :"workshop.deposited",
          payload: %{
            "repo" => "fleet/demo",
            "path" => path,
            "via" => "deck",
            "by" => nil,
            "commit" => "c"
          }
        )
      )
    end

    settle(pid)

    lines = feed(tmp) |> String.split("\n", trim: true)

    assert Enum.any?(
             lines,
             &(&1 =~ "ready-room/x[31mRÉVEIL LCARS : ton tour.txt — déposé depuis le deck")
           )

    refute feed(tmp) =~ "\e"
    assert Enum.any?(lines, &(&1 =~ String.duplicate("a", 149) <> "…"))
  end

  # basilisk, 26/10 → 03/11 : la face code figée une semaine, sans que personne ne le voie.
  test "a frozen code face: one line naming face, cause and lag — and the one wake of the episode",
       %{tmp_dir: tmp} do
    pid = start_feed(tmp)
    entries = for i <- 1..10, do: "?? pose-#{i}.txt"

    send(
      pid,
      Fleet.Event.new(:project, :"code_face.frozen",
        payload: %{
          "repo" => "fleet/demo",
          "face" => "/home/projects/demo",
          "cause" => "dirty",
          "dirty" => ["?? x\e[31m.txt" | tl(entries)],
          "dirty_count" => 14,
          "behind" => 146
        }
      )
    )

    settle(pid)

    assert feed(tmp) =~ "face code /home/projects/demo FIGÉE — alignement refusé"
    assert feed(tmp) =~ "modifications non commitées : ?? x[31m.txt, ?? pose-2.txt"
    assert feed(tmp) =~ "?? pose-10.txt, … (14 en tout)"
    assert feed(tmp) =~ "146 commit(s) de retard sur la forge"
    refute feed(tmp) =~ "\e"
    assert length(String.split(feed(tmp), "\n", trim: true)) == 1
    assert_received {:notified, "architect-demo", "info : ⚠ face code /home/projects/demo" <> _}
  end

  test "a code face frozen on an unreadable status, lag unknown, then thawed — the exit never wakes",
       %{tmp_dir: tmp} do
    pid = start_feed(tmp)

    send(
      pid,
      Fleet.Event.new(:project, :"code_face.frozen",
        payload: %{
          "repo" => "fleet/demo",
          "face" => "/home/projects/demo",
          "cause" => "status_unreadable",
          "behind" => nil
        }
      )
    )

    settle(pid)
    assert feed(tmp) =~ "FIGÉE — alignement refusé, statut git illisible"
    refute feed(tmp) =~ "de retard"
    assert_received {:notified, "architect-demo", _}

    send(
      pid,
      Fleet.Event.new(:project, :"code_face.thawed",
        payload: %{"repo" => "fleet/demo", "face" => "/home/projects/demo"}
      )
    )

    settle(pid)
    assert feed(tmp) =~ "face code /home/projects/demo de nouveau alignée sur la forge"
    refute_received {:notified, _, _}
  end

  test "a NON-terminal unlock (verdict) feeds the line but NEVER wakes", %{tmp_dir: tmp} do
    pid = start_feed(tmp)

    send(
      pid,
      event(:"step.unlocked", %{
        "repo" => "fleet/demo",
        "number" => 12,
        "role" => "qualifier",
        "milestone" => "verdict"
      })
    )

    settle(pid)

    assert feed(tmp) =~ "verdict rendu par qualifier (#12)"
    refute feed(tmp) =~ "fleet/demo"
    refute_received {:notified, _, _}
  end

  test "an event with NO repo cannot route → dropped (lossy courtesy feed)", %{tmp_dir: tmp} do
    pid = start_feed(tmp)

    send(pid, event(:"pod.completed", %{"pod_id" => "p", "issue_id" => "i"}))
    settle(pid)

    assert feed(tmp) == ""
    refute_received {:notified, _, _}
  end

  test "unwatched event types are ignored (no file, no wake)", %{tmp_dir: tmp} do
    pid = start_feed(tmp)

    send(pid, event(:"work_item.enqueued", %{"repo" => "fleet/demo", "issue_id" => "issue-9"}))
    settle(pid)

    assert feed(tmp) == ""
    refute_received {:notified, _, _}
  end

  test "the feed is BOUNDED: trimmed to the last 200 lines", %{tmp_dir: tmp} do
    pid = start_feed(tmp)

    File.write!(
      Path.join(tmp, "fleet.feed"),
      Enum.map_join(1..250, "\n", &"old line #{&1}") <> "\n"
    )

    send(
      pid,
      event(:"pod.completed", %{"repo" => "fleet/demo", "pod_id" => "p", "issue_id" => "i"})
    )

    settle(pid)

    lines = tmp |> feed() |> String.split("\n", trim: true)
    assert length(lines) == 200
    assert List.last(lines) =~ "pod p a fini son run"
    refute hd(lines) =~ "old line 1\z"
  end

  test "this project's arch not up → line dropped, no crash (lossy by doctrine)", %{tmp_dir: tmp} do
    pid = start_feed(tmp)

    send(pid, event(:"pod.completed", %{"repo" => "fleet/other", "pod_id" => "p"}))
    settle(pid)

    assert feed(tmp) == ""
    assert Process.alive?(pid)
  end

  # Title stub — the feed reads the title at the FORGE (source of truth, never cached).
  defmodule TitleForge do
    def get_issue(_repo, 12, _opts), do: {:ok, %{"title" => "Script chifoumi (CLI)"}}
    def get_issue(_repo, _n, _opts), do: {:error, :not_found}
  end

  test "the line carries the issue TITLE read at the forge — self-sufficient message", %{
    tmp_dir: tmp
  } do
    pid = start_feed(tmp, forge: TitleForge)

    send(
      pid,
      event(:"step.unlocked", %{
        "repo" => "fleet/demo",
        "number" => 12,
        "role" => "engineer",
        "milestone" => "delivered"
      })
    )

    settle(pid)

    assert feed(tmp) =~ "brique #12 « Script chifoumi (CLI) » LIVRÉE"
  end

  test "title unreadable at the forge → line renders WITHOUT it (best-effort, pre-title shape)",
       %{tmp_dir: tmp} do
    pid = start_feed(tmp, forge: TitleForge)

    send(
      pid,
      event(:"step.unlocked", %{
        "repo" => "fleet/demo",
        "number" => 99,
        "role" => "qualifier",
        "milestone" => "verdict"
      })
    )

    settle(pid)

    assert feed(tmp) =~ "verdict rendu par qualifier (#99)"
    refute feed(tmp) =~ "«"
  end

  test "a review PR the poller found without assignee: one line naming PR, ticket and human, no wake",
       %{tmp_dir: tmp} do
    pid = start_feed(tmp)

    send(
      pid,
      event(:"pr.reassigned", %{
        "repo" => "fleet/demo",
        "number" => 324,
        "pr" => 361,
        "human" => "captain"
      })
    )

    settle(pid)

    assert feed(tmp) =~ "PR #361 de la brique #324"
    assert feed(tmp) =~ "(aucun assigné) — assignée à captain"
    refute_received {:notified, _, _}
  end
end
