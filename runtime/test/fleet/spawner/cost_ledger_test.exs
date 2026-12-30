defmodule Fleet.Spawner.CostLedgerTest do
  @moduledoc """
  The session cost records a project's pod leaves (`Fleet.Spawner.CostLedger`), read in the local
  outbox where each trigger composes them — the writer into `ops` has its own tests
  (`Fleet.Workflow.SessionCostWriterTest`). Each case drives the ledger with explicit times (`:now`,
  the snapshot's mtime, the transcripts' timestamps) and a pod directory laid out as the CLI does.
  """
  use ExUnit.Case, async: true

  alias Fleet.Spawner.CostLedger
  alias Fleet.Spawner.CostLedger.Transcripts

  @moduletag :tmp_dir

  @sid "2badcafe-1001-4dad-babe-0007dec0de13"
  @sid_b "6f1c2a3b-1d2e-4f50-8a6b-7c8d9e0f1a2b"
  @sid_c "0a1b2c3d-4e5f-4a6b-9c7d-8e9f0a1b2c3d"
  @opus "claude-opus-5-5"
  @sonnet "claude-sonnet-5"
  @t0 ~U[2026-11-16 08:00:00Z]

  # The record files, `<session_id>-<segment>.json`.
  @r1 "#{@sid}-1.json"
  @r2 "#{@sid}-2.json"
  @rb1 "#{@sid_b}-1.json"

  defp ctx(tmp, over \\ %{}) do
    Map.merge(
      %{
        pod_id: "proj-issue-7-engineer",
        pod_dir: Path.join(tmp, "pod"),
        session_id: @sid,
        project: "org/proj",
        role: "engineer",
        issue: 7,
        rc?: false,
        long_lived?: false,
        root: Path.join(tmp, "ledger"),
        ops_root: Path.join(tmp, "ops"),
        human: "alice",
        host: "machine-a"
      },
      over
    )
  end

  defp at(seconds), do: DateTime.add(@t0, seconds, :second)
  defp ts(seconds), do: seconds |> at() |> DateTime.to_iso8601()
  defp unix(seconds), do: seconds |> at() |> DateTime.to_unix()

  # The status line snapshot as bin/pod_statusline.sh leaves it, written at `t` (seconds from @t0).
  defp snapshot(ctx, sid, usd, t, extra \\ %{}) do
    path = Path.join([ctx.pod_dir, ".lcars", "statusline.json"])
    File.mkdir_p!(Path.dirname(path))

    cost = %{
      "total_cost_usd" => usd,
      "total_duration_ms" => 60_000,
      "total_api_duration_ms" => 30_000,
      "total_lines_added" => 12,
      "total_lines_removed" => 4
    }

    body = Map.merge(%{"session_id" => sid, "cost" => cost, "rate_limits" => nil}, extra)
    File.write!(path, Jason.encode!(body))
    File.touch!(path, unix(t))
  end

  defp transcript_dir(ctx), do: Path.join([ctx.pod_dir, ".claude", "projects", "-home-proj"])

  defp transcript(ctx, sid, records),
    do: append(Path.join(transcript_dir(ctx), sid <> ".jsonl"), records)

  defp subagent(ctx, sid, name, records),
    do: append(Path.join([transcript_dir(ctx), sid, "subagents", "agent-#{name}.jsonl"]), records)

  defp append(path, records) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map_join(records, "", &(Jason.encode!(&1) <> "\n")), [:append])
    path
  end

  # One model response record as the CLI writes it: one per content block, each with the usage.
  defp response(model, id, req, t, {input, output, cache_read, cache_write}) do
    %{
      "type" => "assistant",
      "requestId" => req,
      "timestamp" => ts(t),
      "sessionId" => @sid,
      "message" => %{
        "id" => id,
        "model" => model,
        "role" => "assistant",
        "content" => [%{"type" => "text", "text" => "réponse"}],
        "usage" => %{
          "input_tokens" => input,
          "output_tokens" => output,
          "cache_read_input_tokens" => cache_read,
          "cache_creation_input_tokens" => cache_write
        }
      }
    }
  end

  # The records composed for the pod, by file name (`<session_id>-<segment>.json`).
  defp records(ctx) do
    ctx.root
    |> CostLedger.outbox_entries()
    |> Map.new(fn e -> {Path.basename(e.ref), e.path |> File.read!() |> Jason.decode!()} end)
  end

  defp requests(record, model), do: get_in(record, ["models", model, "requests"]) || 0

  # The only record composed for the pod.
  defp only(ctx) do
    recs = records(ctx)
    assert map_size(recs) == 1, "un seul relevé attendu, vu #{inspect(Map.keys(recs))}"
    recs
  end

  defp profile(metadata, spec \\ %{"invocation" => %{"lifetime_scope" => "forever"}}),
    do: %Fleet.CapProfile{kind: "CapabilityProfile", metadata: metadata, spec: spec}

  defp data(tmp, cap, opts) do
    %{
      pod_id: "pod-x",
      pod_dir: Path.join(tmp, "pod"),
      session_id: @sid,
      cap_profile: cap,
      issue_id: "issue-12",
      opts: opts
    }
  end

  describe "critère 3 — une session neuve du runtime ne fait pas perdre l'ancienne" do
    test "deux sessions successives sous le même identifiant laissent deux segments, sans double compte",
         %{tmp_dir: tmp} do
      c = ctx(tmp)

      # Session 1: two responses in the main transcript (the first written twice, one record per
      # content block) and one in a sub-agent's.
      :ok = CostLedger.session_start(c, false, now: at(0))
      transcript(c, @sid, [response(@opus, "m1", "r1", 60, {100, 10, 1_000, 50})])
      transcript(c, @sid, [response(@opus, "m1", "r1", 61, {100, 10, 1_000, 50})])
      transcript(c, @sid, [response(@opus, "m2", "r2", 70, {200, 20, 2_000, 0})])
      subagent(c, @sid, "a1", [response(@sonnet, "s1", "rs1", 90, {30, 3, 300, 0})])
      snapshot(c, @sid, 0.5, 120)

      # Session 2, fresh, same id: the previous transcript goes to .dead (Scaffold), the
      # sub-agents' directory stays where it was.
      :ok = CostLedger.session_start(c, false, now: at(3_600))
      main = Path.join(transcript_dir(c), @sid <> ".jsonl")
      File.rename!(main, main <> ".dead")

      # A reading before the new CLI drew its status line: the snapshot left by session 1 is not
      # session 2's.
      :ok = CostLedger.reading(c, now: at(3_630))

      transcript(c, @sid, [response(@opus, "m3", "r3", 3_660, {10, 1, 100, 0})])
      snapshot(c, @sid, 0.2, 3_700)
      :ok = CostLedger.session_end(c, now: at(3_800))

      recs = records(c)
      assert Map.keys(recs) == [@r1, @r2]
      one = recs[@r1]
      two = recs[@r2]

      assert {one["closed"], two["closed"]} == {true, true}
      assert {one["cost_usd"], two["cost_usd"]} == {0.5, 0.2}
      assert_in_delta one["cost_usd"] + two["cost_usd"], 0.7, 1.0e-9

      assert one["models"] == %{
               @opus => %{
                 "requests" => 2,
                 "input" => 300,
                 "output" => 30,
                 "cache_read" => 3_000,
                 "cache_write" => 50
               },
               @sonnet => %{
                 "requests" => 1,
                 "input" => 30,
                 "output" => 3,
                 "cache_read" => 300,
                 "cache_write" => 0
               }
             }

      # Session 1's sub-agent transcript is still there, under the reused id: not counted again.
      assert two["models"] == %{
               @opus => %{
                 "requests" => 1,
                 "input" => 10,
                 "output" => 1,
                 "cache_read" => 100,
                 "cache_write" => 0
               }
             }
    end

    test "une reprise (--resume) continue le même segment", %{tmp_dir: tmp} do
      c = ctx(tmp)
      :ok = CostLedger.session_start(c, false, now: at(0))
      snapshot(c, @sid, 0.33, 60)
      :ok = CostLedger.reading(c, now: at(100))

      :ok = CostLedger.session_start(c, true, now: at(200))
      snapshot(c, @sid, 0.37, 260)
      :ok = CostLedger.session_end(c, now: at(300))

      assert %{@r1 => rec} = only(c)
      assert rec["closed"]
      assert rec["cost_usd"] == 0.37
    end

    test "une reprise sans segment connu part du cumul que l'instantané porte déjà", %{
      tmp_dir: tmp
    } do
      c = ctx(tmp)
      snapshot(c, @sid, 300.0, 0)

      :ok = CostLedger.session_start(c, true, now: at(60))
      snapshot(c, @sid, 300.25, 120)
      :ok = CostLedger.reading(c, now: at(130))

      assert %{@r1 => rec} = only(c)
      assert_in_delta rec["cost_usd"], 0.25, 1.0e-9
      assert_in_delta rec["cost_by_day"]["2026-11-16"], 0.25, 1.0e-9
    end

    test "une reprise sur un instantané d'avant le relevé de coût part du premier cumul vu",
         %{tmp_dir: tmp} do
      c = ctx(tmp, %{long_lived?: true})
      path = Path.join([c.pod_dir, ".lcars", "statusline.json"])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, Jason.encode!(%{"rate_limits" => nil, "context_window" => nil}))
      File.touch!(path, unix(0))

      :ok = CostLedger.session_start(c, true, now: at(60))
      snapshot(c, @sid, 412.5, 120)
      :ok = CostLedger.observe(c, now: at(120))
      snapshot(c, @sid, 412.75, 180)
      :ok = CostLedger.reading(c, now: at(200))

      assert %{@r1 => rec} = only(c)
      assert_in_delta rec["cost_usd"], 0.25, 1.0e-9
      assert_in_delta Enum.sum(Map.values(rec["cost_by_day"])), 0.25, 1.0e-9
    end
  end

  describe "critère 4 — une conversation nouvelle ouverte par l'humain ne fait pas perdre l'ancienne" do
    test "l'identifiant change entre deux relevés, sans redémarrage du pod", %{tmp_dir: tmp} do
      c = ctx(tmp, %{rc?: true, long_lived?: true})
      :ok = CostLedger.session_start(c, true, now: at(0))
      transcript(c, @sid, [response(@opus, "a1", "ra1", 30, {10, 1, 100, 0})])
      transcript(c, @sid, [response(@opus, "a2", "ra2", 40, {10, 1, 100, 0})])
      snapshot(c, @sid, 0.1, 60)
      :ok = CostLedger.observe(c, now: at(60))

      # The human's /clear: a new UUID, a new transcript beside the first, a cumul from zero.
      transcript(c, @sid_b, [response(@opus, "b1", "rb1", 200, {5, 1, 50, 0})])
      snapshot(c, @sid_b, 0.02, 210)
      :ok = CostLedger.reading(c, now: at(300))

      recs = records(c)
      assert Map.keys(recs) == [@r1, @rb1]
      old = recs[@r1]
      new = recs[@rb1]

      assert {old["closed"], old["cost_usd"], requests(old, @opus)} == {true, 0.1, 2}
      assert {new["closed"], new["cost_usd"], requests(new, @opus)} == {false, 0.02, 1}
      assert new["session_id"] == @sid_b
      assert new["cost_by_day"] == %{"2026-11-16" => 0.02}
    end

    test "un identifiant sans transcript sous le pod, ou qui n'a pas la forme d'un UUID, est tenu pour absent",
         %{tmp_dir: tmp} do
      for sid <- [@sid_c, "../../../briefs/x", "2BADCAFE-1001-4DAD-BABE-0007DEC0DE13"] do
        c = ctx(Path.join(tmp, Base.url_encode64(sid)), %{rc?: true})
        :ok = CostLedger.session_start(c, false, now: at(0))
        snapshot(c, sid, 5.0, 60)
        :ok = CostLedger.reading(c, now: at(100))

        assert %{@r1 => rec} = only(c), "identifiant #{sid}"
        assert {rec["cost_usd"], rec["cost_source"], rec["cost_by_day"]} == {nil, "absent", %{}}
      end
    end

    test "dans un pod qui n'est pas remote-control, un autre identifiant vérifié est tenu pour absent",
         %{tmp_dir: tmp} do
      c = ctx(tmp, %{rc?: false})
      :ok = CostLedger.session_start(c, false, now: at(0))
      transcript(c, @sid_b, [response(@opus, "b1", "rb1", 30, {5, 1, 50, 0})])
      snapshot(c, @sid_b, 5.0, 60)
      :ok = CostLedger.reading(c, now: at(100))

      assert %{@r1 => rec} = only(c)
      assert rec["cost_source"] == "absent"
    end
  end

  describe "critère 6 — la ventilation par jour" do
    test "trois relevés sur deux jours : chaque hausse au jour UTC du relevé, la somme vaut cost_usd",
         %{tmp_dir: tmp} do
      c = ctx(tmp, %{long_lived?: true})
      :ok = CostLedger.session_start(c, false, now: at(0))

      snapshot(c, @sid, 0.1, 7_000)
      :ok = CostLedger.reading(c, now: at(7_200))
      snapshot(c, @sid, 0.25, 50_000)
      :ok = CostLedger.reading(c, now: at(50_400))
      # Day two, UTC: 2026-11-17 01:00.
      snapshot(c, @sid, 0.4, 61_000)
      :ok = CostLedger.reading(c, now: at(61_200))

      assert %{@r1 => rec} = only(c)
      assert rec["cost_usd"] == 0.4
      assert Map.keys(rec["cost_by_day"]) == ["2026-11-16", "2026-11-17"]
      assert_in_delta rec["cost_by_day"]["2026-11-16"], 0.25, 1.0e-9
      assert_in_delta rec["cost_by_day"]["2026-11-17"], 0.15, 1.0e-9
      assert_in_delta Enum.sum(Map.values(rec["cost_by_day"])), rec["cost_usd"], 1.0e-9
      refute rec["closed"]
    end
  end

  describe "critère 7 — le filet des segments" do
    test "un cumul qui redescend sous le même identifiant ouvre un segment, le précédent reste intact",
         %{tmp_dir: tmp} do
      c = ctx(tmp, %{long_lived?: true})
      :ok = CostLedger.session_start(c, false, now: at(0))
      transcript(c, @sid, [response(@opus, "m1", "r1", 30, {10, 1, 100, 0})])
      snapshot(c, @sid, 0.5, 60)
      :ok = CostLedger.reading(c, now: at(60))
      before = records(c)[@r1]

      # The CLI relaunched without its lastCost: same id, a cumul from zero.
      transcript(c, @sid, [response(@opus, "m2", "r2", 90, {20, 2, 200, 0})])
      snapshot(c, @sid, 0.05, 120)
      :ok = CostLedger.reading(c, now: at(150))

      recs = records(c)
      assert Map.keys(recs) == [@r1, @r2]
      one = recs[@r1]
      two = recs[@r2]

      assert Map.drop(one, ["closed", "updated_at"]) == Map.drop(before, ["closed", "updated_at"])
      assert one["closed"]
      assert {one["cost_usd"], requests(one, @opus)} == {0.5, 1}
      assert {two["cost_usd"], requests(two, @opus), two["closed"]} == {0.05, 1, false}
    end
  end

  describe "critère 8 — les tokens par modèle viennent des transcripts de la session" do
    test "doublons dédoublonnés par message et requête, sous-agents compris, sans suivre de lien",
         %{tmp_dir: tmp} do
      c = ctx(tmp)
      partial = response(@opus, "m1", "r1", 10, {100, 3, 1_000, 10})
      full = response(@opus, "m1", "r1", 11, {100, 40, 1_000, 10})

      transcript(c, @sid, [
        partial,
        full,
        # A recall seed's copy of the same response.
        full,
        response(@opus, "m2", "r2", 20, {7, 7, 7, 7}),
        %{"type" => "user", "message" => %{"content" => "the word \"usage\" in a prompt"}},
        response("<synthetic>", "m3", "r3", 30, {1, 1, 1, 1}),
        response(String.duplicate("x", 200), "m4", "r4", 30, {1, 1, 1, 1})
      ])

      subagent(c, @sid, "a1", [response(@sonnet, "s1", "rs1", 40, {5, 6, 7, 8})])

      # A sub-agent transcript that is a link to a file outside the pod is not read.
      outside =
        append(Path.join(tmp, "outside.jsonl"), [response(@sonnet, "x", "rx", 50, {9, 9, 9, 9})])

      link = Path.join([transcript_dir(c), @sid, "subagents", "agent-evil.jsonl"])
      :ok = File.ln_s(outside, link)

      assert {:ok, models, true} = Transcripts.usage(c.pod_dir, @sid, {nil, nil}, 5_000)

      assert models == %{
               @opus => %{
                 "requests" => 2,
                 "input" => 107,
                 "output" => 47,
                 "cache_read" => 1_007,
                 "cache_write" => 17
               },
               @sonnet => %{
                 "requests" => 1,
                 "input" => 5,
                 "output" => 6,
                 "cache_read" => 7,
                 "cache_write" => 8
               }
             }
    end

    test "un transcript de plusieurs Mo se lit entier, dans le budget", %{tmp_dir: tmp} do
      c = ctx(tmp)
      filler = String.duplicate("x", 300)

      path =
        transcript(
          c,
          @sid,
          for i <- 1..20_000 do
            put_in(response(@opus, "m#{i}", "r#{i}", 10, {1, 2, 3, 4}), ["message", "content"], [
              %{"type" => "text", "text" => filler}
            ])
          end
        )

      assert File.stat!(path).size > 8_000_000

      assert {:ok, %{@opus => %{"requests" => 20_000, "output" => 40_000}}, true} =
               Transcripts.usage(c.pod_dir, @sid, {nil, nil}, 30_000)
    end
  end

  describe "critère 9 — sans coût lisible, le relevé le dit" do
    test "un pod mort avant sa première réponse : cost_usd null, cost_by_day vide, source absent",
         %{tmp_dir: tmp} do
      c = ctx(tmp)
      :ok = CostLedger.session_start(c, false, now: at(0))
      transcript(c, @sid, [response(@opus, "m1", "r1", 30, {10, 1, 100, 0})])
      :ok = CostLedger.session_end(c, now: at(60))

      assert %{@r1 => rec} = only(c)
      assert {rec["cost_usd"], rec["cost_by_day"], rec["cost_source"]} == {nil, %{}, "absent"}
      assert rec["duration_ms"] == %{"total" => nil, "api" => nil}
      assert rec["lines"] == %{"added" => nil, "removed" => nil}
      assert requests(rec, @opus) == 1
      assert rec["closed"]
    end

    test "un coût hors bornes ne passe pas : le relevé dit absent", %{tmp_dir: tmp} do
      c = ctx(tmp)
      :ok = CostLedger.session_start(c, false, now: at(0))
      snapshot(c, @sid, -3, 60)
      :ok = CostLedger.session_end(c, now: at(90))

      assert %{@r1 => %{"cost_source" => "absent", "cost_usd" => nil}} = only(c)
    end
  end

  describe "critère 12 — ce qu'un relevé ne contient pas" do
    test "aucun contenu, aucun prompt, aucun secret, aucun chemin : des nombres et des identifiants",
         %{tmp_dir: tmp} do
      c = ctx(tmp)
      :ok = CostLedger.session_start(c, false, now: at(0))
      secret = "TOKEN-MARK-0f9e8d7c"

      transcript(c, @sid, [
        %{
          "type" => "user",
          "message" => %{"content" => "PROMPT-MARK lis /home/alice/.ssh #{secret}"}
        },
        put_in(response(@opus, "m1", "r1", 30, {1, 2, 3, 4}), ["message", "content"], [
          %{"type" => "text", "text" => "CONTENT-MARK #{secret}"}
        ])
      ])

      snapshot(c, @sid, 0.1, 60, %{
        "transcript_path" => "/home/alice/pods/x.jsonl",
        "note" => "PROMPT-MARK #{secret}"
      })

      :ok = CostLedger.session_end(c, now: at(90))
      [entry] = CostLedger.outbox_entries(c.root)
      raw = File.read!(entry.path)
      rec = Jason.decode!(raw)

      for mark <- ["PROMPT-MARK", "CONTENT-MARK", "TOKEN-MARK", "/home", ".ssh", tmp] do
        refute raw =~ mark, "le relevé porte #{inspect(mark)}"
      end

      assert rec |> Map.keys() |> Enum.sort() ==
               ~w(closed cost_by_day cost_source cost_usd duration_ms first_seen host human issue
                  lines models models_complete pod_id project role schema segment session_id
                  updated_at)

      strings = for {k, v} <- rec, is_binary(v), do: {k, v}
      assert Enum.all?(strings, fn {k, v} -> k == "project" or not String.contains?(v, "/") end)
    end
  end

  describe "critère 13 — les pods de portée fleet ne laissent aucun relevé" do
    test "starfleet (rôle 0) et un pod sans projet n'ont pas de contexte ; rien ne casse pour eux",
         %{tmp_dir: tmp} do
      starfleet = profile(%{"name" => "starfleet", "role_index" => 0})
      engineer = profile(%{"name" => "engineer", "role_index" => 3})
      opts = [repo: "org/proj", session_cost_root: Path.join(tmp, "ledger")]

      assert CostLedger.context(data(tmp, starfleet, opts)) == nil
      assert CostLedger.context(data(tmp, engineer, Keyword.delete(opts, :repo))) == nil
      assert CostLedger.context(data(tmp, engineer, Keyword.put(opts, :repo, "../x"))) == nil

      assert %{project: "org/proj", issue: 12, role: "engineer", long_lived?: true} =
               CostLedger.context(data(tmp, engineer, opts))

      for f <- [
            &CostLedger.session_start(&1, false),
            &CostLedger.session_end/1,
            &CostLedger.reading/1
          ] do
        assert f.(CostLedger.context(data(tmp, starfleet, opts))) == :ok
      end

      refute CostLedger.periodic?(nil)
      assert CostLedger.outbox_entries(Path.join(tmp, "ledger")) == []
    end
  end

  describe "critère 5 — la cadence" do
    test "un relevé par heure par défaut, la consultation de l'instantané par minute" do
      assert CostLedger.interval_ms() == 3_600_000
      assert CostLedger.observe_ms() == 60_000
    end

    test "chaque relevé d'un segment remplace le précédent", %{tmp_dir: tmp} do
      c = ctx(tmp, %{long_lived?: true})
      :ok = CostLedger.session_start(c, false, now: at(0))
      snapshot(c, @sid, 0.1, 60)
      :ok = CostLedger.reading(c, now: at(100))
      snapshot(c, @sid, 0.3, 160)
      :ok = CostLedger.reading(c, now: at(200))

      assert [%{"cost_usd" => 0.3, "updated_at" => "2026-11-16T08:03:20Z"}] =
               Map.values(records(c))
    end
  end
end
