defmodule Fleet.Observation.ClaudeUsageTest do
  @moduledoc """
  The quotas the deck shows: the freshest snapshot per window, a rolled window at 0 %, and a snapshot
  read as untrusted input (written inside the pod).
  """
  use ExUnit.Case, async: true

  alias Fleet.Observation.ClaudeUsage

  @moduletag :tmp_dir
  @now 1_800_000_000

  defp pod(tmp, name, limits, mtime) do
    dir = Path.join(tmp, name)
    File.mkdir_p!(Path.join(dir, ".lcars"))
    path = Path.join(dir, ".lcars/statusline.json")
    File.write!(path, Jason.encode!(%{"rate_limits" => limits, "context_window" => %{}}))
    File.touch!(path, mtime)
    %{pod_id: name, pod_dir: dir}
  end

  defp w(pct, resets_at), do: %{"used_percentage" => pct, "resets_at" => resets_at}

  test "each window comes from the freshest snapshot that carries it", %{tmp_dir: tmp} do
    old =
      pod(
        tmp,
        "old",
        %{"five_hour" => w(10, @now + 100), "seven_day" => w(70, @now + 900)},
        @now - 60
      )

    new = pod(tmp, "new", %{"five_hour" => w(15.4, @now + 200)}, @now - 5)

    assert ClaudeUsage.current([old, new], @now) == %{
             five_hour: %{pct: 15, resets_at: @now + 200},
             seven_day: %{pct: 70, resets_at: @now + 900}
           }
  end

  test "a window whose reset has passed reads 0 %: it rolled over since the snapshot", %{
    tmp_dir: tmp
  } do
    p =
      pod(
        tmp,
        "p",
        %{"five_hour" => w(88, @now - 1), "seven_day" => w(82, @now + 3600)},
        @now - 10
      )

    assert %{five_hour: %{pct: 0}, seven_day: %{pct: 82}} = ClaudeUsage.current([p], @now)
  end

  test "no pods, or pods without a snapshot or a pod_dir: both windows are nil", %{tmp_dir: tmp} do
    File.mkdir_p!(Path.join(tmp, "bare"))
    empty = %{five_hour: nil, seven_day: nil}

    assert ClaudeUsage.current([], @now) == empty

    assert ClaudeUsage.current([%{pod_id: "x"}, %{pod_dir: Path.join(tmp, "bare")}], @now) ==
             empty
  end

  test "only bounded numbers come out of a window" do
    for bad <- [
          w(150, @now),
          w(-1, @now),
          w("82", @now),
          w(82, "soon"),
          w(82, 12),
          w(82, 99_999_999_999),
          %{"used_percentage" => 82},
          "82 %",
          nil
        ] do
      assert ClaudeUsage.window(bad) == nil, "accepted #{inspect(bad)}"
    end

    assert ClaudeUsage.window(w(81.6, @now + 0.9)) == %{pct: 82, resets_at: @now}
  end

  # Ticket #460: the calibration of the usage history reads the weekly percentage of a reading as the
  # highest of the fresh snapshots — a pod whose status line ran before the last point is one behind.
  test "current_and_highest: current/2, and the highest fresh % per window", %{tmp_dir: tmp} do
    pods = [
      pod(tmp, "stale", %{"seven_day" => w(60, @now + 900)}, @now - 400),
      pod(
        tmp,
        "ahead",
        %{"seven_day" => w(52, @now + 900), "five_hour" => w(30, @now + 100)},
        @now - 100
      ),
      pod(tmp, "late", %{"seven_day" => w(51, @now + 900)}, @now - 10),
      # rolled over since it was written: 0 %, as in current/2
      pod(tmp, "rolled", %{"five_hour" => w(99, @now - 1)}, @now - 5)
    ]

    assert ClaudeUsage.current_and_highest(pods, @now, 300) ==
             {ClaudeUsage.current(pods, @now), %{five_hour: 30, seven_day: 52}}

    assert ClaudeUsage.current(pods, @now).seven_day.pct == 51

    assert {_, %{five_hour: nil, seven_day: nil}} =
             ClaudeUsage.current_and_highest(pods, @now + 1_000, 300)
  end

  test "a link is not followed: it would aim the read at another file of the human", %{
    tmp_dir: tmp
  } do
    target = pod(tmp, "target", %{"seven_day" => w(99, @now + 60)}, @now)
    dir = Path.join(tmp, "linker")
    File.mkdir_p!(Path.join(dir, ".lcars"))

    File.ln_s!(
      Path.join(target.pod_dir, ".lcars/statusline.json"),
      Path.join(dir, ".lcars/statusline.json")
    )

    assert ClaudeUsage.current([%{pod_dir: dir}], @now) == %{five_hour: nil, seven_day: nil}
  end

  test "a FIFO does not hang the deck: skipped without opening it", %{tmp_dir: tmp} do
    dir = Path.join(tmp, "fifo")
    File.mkdir_p!(Path.join(dir, ".lcars"))
    {_, 0} = System.cmd("mkfifo", [Path.join(dir, ".lcars/statusline.json")])

    {us, usage} = :timer.tc(fn -> ClaudeUsage.current([%{pod_dir: dir}], @now) end)
    assert usage == %{five_hour: nil, seven_day: nil}
    assert us < 1_000_000
  end

  test "an oversized snapshot is not read", %{tmp_dir: tmp} do
    p = pod(tmp, "big", %{"seven_day" => w(50, @now + 60)}, @now)
    path = Path.join(p.pod_dir, ".lcars/statusline.json")

    File.write!(
      path,
      Jason.encode!(%{
        "rate_limits" => %{"seven_day" => w(50, @now + 60)},
        "pad" => String.duplicate("x", 70_000)
      })
    )

    assert ClaudeUsage.current([p], @now).seven_day == nil
  end
end
