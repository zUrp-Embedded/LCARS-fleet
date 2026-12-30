defmodule Fleet.Observation.UsageHistory.TokensTest do
  @moduledoc """
  The tokens of the usage history, read in the pods' transcripts: from where the previous reading
  stopped, each response once whatever repeats it (content blocks, a recall seed, another pod), a
  new file only for what was written since the previous reading, and the transcripts read as
  untrusted input.
  """
  use ExUnit.Case, async: true

  alias Fleet.Observation.UsageHistory.Tokens

  @moduletag :tmp_dir
  @t0 1_800_000_000

  # One record of a model response, as the CLI writes it: one per content block, each with the usage.
  defp rec(id, req, ts, [i, cw, cr, o]) do
    Jason.encode!(%{
      "type" => "assistant",
      "requestId" => req,
      "timestamp" => ts && DateTime.to_iso8601(DateTime.from_unix!(ts)),
      "message" => %{
        "id" => id,
        "model" => "claude-opus-4-1",
        "usage" => %{
          "input_tokens" => i,
          "cache_creation_input_tokens" => cw,
          "cache_read_input_tokens" => cr,
          "output_tokens" => o
        }
      }
    }) <> "\n"
  end

  defp transcript(pod, name \\ "s1.jsonl"),
    do: Path.join([pod, ".claude", "projects", "-w", name])

  # Appends `lines` to `path`, and dates the file at `mtime`.
  defp write(path, lines, mtime) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, lines, [:append])
    File.touch!(path, mtime)
  end

  defp pods(dirs), do: Enum.map(dirs, &%{pod_id: Path.basename(&1), pod_dir: &1})

  # Readings a minute apart from @t0: returns the counts of each and the last state.
  defp readings(state, pods, steps) do
    Enum.map_reduce(steps, state, fn {since, now, before}, st ->
      before.()
      Tokens.read(st, pods, since, now)
    end)
  end

  test "the first reading only takes the files' ends: what was written before is never counted",
       %{tmp_dir: tmp} do
    pod = Path.join(tmp, "p")
    write(transcript(pod), rec("m1", "r1", @t0 - 30, [5, 10, 1_000, 7]), @t0 - 30)

    {counts, state} = Tokens.read(Tokens.new(), pods([pod]), @t0 - 60, @t0)
    assert counts == [0, 0, 0, 0]

    write(transcript(pod), rec("m2", "r2", @t0 + 30, [1, 2, 300, 4]), @t0 + 30)
    assert {[1, 2, 300, 4], _} = Tokens.read(state, pods([pod]), @t0, @t0 + 60)
  end

  test "a response written in several blocks counts once; a block that adds output counts what it adds",
       %{tmp_dir: tmp} do
    pod = Path.join(tmp, "p")
    write(transcript(pod), "", @t0)
    {_, state} = Tokens.read(Tokens.new(), pods([pod]), nil, @t0)

    write(
      transcript(pod),
      [
        rec("m1", "r1", @t0 + 10, [3, 100, 5_000, 1]),
        rec("m1", "r1", @t0 + 11, [3, 100, 5_000, 1]),
        rec("m1", "r1", @t0 + 12, [3, 100, 5_000, 40])
      ],
      @t0 + 12
    )

    {[3, 100, 5_000, 40], state} = Tokens.read(state, pods([pod]), @t0, @t0 + 60)

    # The last block of the same response arrives after the reading: only what it adds.
    write(transcript(pod), rec("m1", "r1", @t0 + 70, [3, 100, 5_000, 90]), @t0 + 70)
    assert {[0, 0, 0, 50], _} = Tokens.read(state, pods([pod]), @t0 + 60, @t0 + 120)
  end

  test "a line still being written waits for the next reading", %{tmp_dir: tmp} do
    pod = Path.join(tmp, "p")
    write(transcript(pod), "", @t0)
    {_, state} = Tokens.read(Tokens.new(), pods([pod]), nil, @t0)

    line = rec("m1", "r1", @t0 + 10, [1, 1, 1, 1])
    {head, tail} = String.split_at(line, 40)
    write(transcript(pod), [rec("m0", "r0", @t0 + 5, [2, 0, 0, 0]), head], @t0 + 10)
    {[2, 0, 0, 0], state} = Tokens.read(state, pods([pod]), @t0, @t0 + 60)

    write(transcript(pod), tail, @t0 + 61)
    assert {[1, 1, 1, 1], _} = Tokens.read(state, pods([pod]), @t0 + 60, @t0 + 120)
  end

  test "a new file counts only what was written since the previous reading: a seed's copies are not",
       %{tmp_dir: tmp} do
    pod = Path.join(tmp, "p")
    write(transcript(pod), "", @t0)
    {_, state} = Tokens.read(Tokens.new(), pods([pod]), nil, @t0)

    # A session born after the reading at @t0, seeded with records of an hour ago.
    write(
      transcript(pod, "s2.jsonl"),
      [
        rec("old1", "ro1", @t0 - 3_600, [9, 9, 9_000, 9]),
        rec("old2", "ro2", nil, [8, 8, 8_000, 8]),
        rec("new1", "rn1", @t0 + 20, [1, 50, 2_000, 30])
      ],
      @t0 + 20
    )

    assert {[1, 50, 2_000, 30], _} = Tokens.read(state, pods([pod]), @t0, @t0 + 60)
  end

  test "a record already counted, copied in another pod's new file, is not counted again",
       %{tmp_dir: tmp} do
    [a, b] = for n <- ~w(a b), do: Path.join(tmp, n)
    write(transcript(a), "", @t0)
    write(transcript(b), "", @t0)
    {_, state} = Tokens.read(Tokens.new(), pods([a, b]), nil, @t0)

    write(transcript(a), rec("m1", "r1", @t0 + 10, [1, 2, 3, 4]), @t0 + 10)
    {[1, 2, 3, 4], state} = Tokens.read(state, pods([a, b]), @t0, @t0 + 60)

    # A recall seed in pod b, written right after: the copy is recent, its key is known.
    write(
      transcript(b, "seeded.jsonl"),
      [rec("m1", "r1", @t0 + 10, [1, 2, 3, 4]), rec("m2", "r2", @t0 + 70, [0, 0, 10, 1])],
      @t0 + 70
    )

    assert {[0, 0, 10, 1], _} = Tokens.read(state, pods([a, b]), @t0 + 60, @t0 + 120)
  end

  test "the sub-agents' transcripts count with their session's", %{tmp_dir: tmp} do
    pod = Path.join(tmp, "p")
    sub = Path.join([pod, ".claude", "projects", "-w", "s1", "subagents", "agent-x.jsonl"])
    write(transcript(pod), "", @t0)
    write(sub, "", @t0)
    {_, state} = Tokens.read(Tokens.new(), pods([pod]), nil, @t0)

    write(transcript(pod), rec("m1", "r1", @t0 + 10, [1, 0, 0, 1]), @t0 + 10)
    write(sub, rec("m2", "r2", @t0 + 10, [0, 5, 0, 2]), @t0 + 10)
    assert {[1, 5, 0, 3], _} = Tokens.read(state, pods([pod]), @t0, @t0 + 60)
  end

  test "an old file written to again counts only its new records", %{tmp_dir: tmp} do
    pod = Path.join(tmp, "p")
    write(transcript(pod), rec("m0", "r0", @t0 - 86_400, [7, 7, 7, 7]), @t0 - 86_400)
    {_, state} = Tokens.read(Tokens.new(), pods([pod]), nil, @t0)
    {[0, 0, 0, 0], state} = Tokens.read(state, pods([pod]), @t0, @t0 + 60)

    write(transcript(pod), rec("m1", "r1", @t0 + 100, [1, 1, 1, 1]), @t0 + 100)
    assert {[1, 1, 1, 1], _} = Tokens.read(state, pods([pod]), @t0 + 60, @t0 + 120)
  end

  test "after a gap, a known file counts what was added, an unknown one is only a base",
       %{tmp_dir: tmp} do
    pod = Path.join(tmp, "p")
    write(transcript(pod), "", @t0)
    {_, state} = Tokens.read(Tokens.new(), pods([pod]), nil, @t0)

    write(transcript(pod), rec("m1", "r1", @t0 + 300, [1, 0, 0, 0]), @t0 + 300)
    write(transcript(pod, "s2.jsonl"), rec("m2", "r2", @t0 + 300, [0, 1, 0, 0]), @t0 + 300)
    {[1, 0, 0, 0], state} = Tokens.read(state, pods([pod]), nil, @t0 + 600)

    write(transcript(pod, "s2.jsonl"), rec("m3", "r3", @t0 + 610, [0, 0, 1, 0]), @t0 + 610)
    assert {[0, 0, 1, 0], _} = Tokens.read(state, pods([pod]), @t0 + 600, @t0 + 660)
  end

  test "only bounded integers of a transcript count; a link is never followed", %{tmp_dir: tmp} do
    [good, link, dirlink] = dirs = for n <- ~w(good link dirlink), do: Path.join(tmp, n)
    elsewhere = Path.join(tmp, "elsewhere")
    write(transcript(good), "", @t0)
    write(Path.join([elsewhere, "-w", "s1.jsonl"]), "", @t0)
    File.mkdir_p!(Path.dirname(transcript(link)))
    File.ln_s!(transcript(good), transcript(link))
    File.mkdir_p!(Path.join(dirlink, ".claude"))
    File.ln_s!(elsewhere, Path.join([dirlink, ".claude", "projects"]))
    {_, state} = Tokens.read(Tokens.new(), pods(dirs), nil, @t0)

    bad =
      for {u, n} <- Enum.with_index([[-1, 0, 0, 0], [1.5, 0, 0, 0], [2_000_000_000, 0, 0, 0]]),
          do: rec("b#{n}", "rb#{n}", @t0 + 10, u)

    garbage = ["not json\n", ~s({"type":"user","message":{"usage":{"input_tokens":5}}}\n)]
    write(transcript(good), bad ++ garbage ++ [rec("m1", "r1", @t0 + 10, [1, 2, 3, 4])], @t0 + 10)

    write(
      Path.join([elsewhere, "-w", "s1.jsonl"]),
      rec("e", "re", @t0 + 10, [100, 0, 0, 0]),
      @t0 + 10
    )

    assert {[1, 2, 3, 4], _} = Tokens.read(state, pods(dirs), @t0, @t0 + 60)
  end

  test "a pod that disappears takes its offsets; back, what it wrote since counts, never twice",
       %{tmp_dir: tmp} do
    pod = Path.join(tmp, "p")
    write(transcript(pod), "", @t0)

    {counts, state} =
      readings(Tokens.new(), pods([pod]), [
        {nil, @t0, fn -> :ok end},
        {@t0, @t0 + 60,
         fn -> write(transcript(pod), rec("m1", "r1", @t0 + 30, [1, 0, 0, 0]), @t0 + 30) end}
      ])

    assert counts == [[0, 0, 0, 0], [1, 0, 0, 0]]

    {[0, 0, 0, 0], gone} = Tokens.read(state, [], @t0 + 60, @t0 + 120)
    assert gone.files == %{}

    write(transcript(pod), rec("m2", "r2", @t0 + 150, [0, 0, 0, 2]), @t0 + 150)
    assert {[0, 0, 0, 2], _} = Tokens.read(gone, pods([pod]), @t0 + 120, @t0 + 180)
  end
end
