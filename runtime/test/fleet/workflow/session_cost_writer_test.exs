defmodule Fleet.Workflow.SessionCostWriterTest do
  @moduledoc """
  The session cost records go from the local outbox (`Fleet.Spawner.CostLedger`) into a project's
  `ops` face, pushed to its forge (`Fleet.Workflow.SessionCostWriter`). Real Git: a bare forge, the
  face cloned from it under an `ops_root`, as the fleet keeps them; the erasers of a terminal pod
  are the real ones (`Fleet.Spawner.Pod.StateFs`).
  """
  use ExUnit.Case, async: true

  alias Fleet.Credentials.ForgeIdentity
  alias Fleet.Spawner.CostLedger
  alias Fleet.Spawner.Pod.Paths
  alias Fleet.Spawner.Pod.StateFs
  alias Fleet.Workflow.SessionCostWriter

  @moduletag :tmp_dir

  @sid "2badcafe-1001-4dad-babe-0007dec0de13"
  @pod_id "proj-pr-4-qualifier"
  @t0 ~U[2026-11-16 21:00:00Z]

  defp at(seconds), do: DateTime.add(@t0, seconds, :second)

  defp git!(dir, args) do
    {out, 0} =
      System.cmd(
        "git",
        ["-C", dir, "-c", "user.name=fixture", "-c", "user.email=f@lcars.local" | args],
        stderr_to_stdout: true
      )

    String.trim(out)
  end

  # The project's forge, and its ops face cloned from it under `<tmp>/ops/proj`.
  defp ops_face(tmp) do
    forge = Path.join(tmp, "forge.git")
    {_, 0} = System.cmd("git", ["init", "-q", "--bare", "-b", "ops", forge])
    face = Path.join([tmp, "ops", "proj"])
    File.mkdir_p!(face)
    git!(face, ["init", "-q", "-b", "ops"])
    File.write!(Path.join(face, "README.md"), "ops\n")
    git!(face, ["add", "."])
    git!(face, ["commit", "-q", "-m", "ops"])
    git!(face, ["remote", "add", "origin", forge])
    git!(face, ["push", "-q", "origin", "ops"])
    {forge, face}
  end

  defp cap do
    %Fleet.CapProfile{
      kind: "CapabilityProfile",
      metadata: %{"name" => "qualifier", "role_index" => 5},
      spec: %{"invocation" => %{"lifetime_scope" => "one-shot"}}
    }
  end

  defp roots(tmp),
    do: [pod_dir_root: Path.join(tmp, "pods"), state_fs_root: Path.join(tmp, "state")]

  defp ctx(tmp, over \\ %{}) do
    Map.merge(
      %{
        pod_id: @pod_id,
        pod_dir: Paths.pod_dir_for(@pod_id, roots(tmp)),
        session_id: @sid,
        project: "org/proj",
        role: "qualifier",
        issue: nil,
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

  defp snapshot(ctx, usd, t) do
    path = Path.join([ctx.pod_dir, ".lcars", "statusline.json"])
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      Jason.encode!(%{"session_id" => @sid, "cost" => %{"total_cost_usd" => usd}})
    )

    File.touch!(path, t |> at() |> DateTime.to_unix())
  end

  # One life of the pod: a fresh session, a cost, its terminal phase.
  defp life(ctx, usd, start) do
    :ok = CostLedger.session_start(ctx, false, now: at(start))
    snapshot(ctx, usd, start + 60)
    :ok = CostLedger.session_end(ctx, now: at(start + 120))
  end

  # The pod's state left terminal, as the pod writes it at its end.
  defp tombstone(tmp) do
    path = Paths.state_fs_path_for(@pod_id, cap(), roots(tmp))
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!(%{"phase" => "succeeded", "session_id" => @sid}))
    path
  end

  defp flush(tmp),
    do: SessionCostWriter.flush(root: Path.join(tmp, "ledger"), ops_root: Path.join(tmp, "ops"))

  defp pending(tmp), do: CostLedger.outbox_entries(Path.join(tmp, "ledger"))

  defp ref(n), do: "metrics/sessions/alice@machine-a/#{@pod_id}/#{@sid}-#{n}.json"

  defp on_forge(forge, ref) do
    case System.cmd("git", ["--git-dir", forge, "show", "ops:" <> ref], stderr_to_stdout: true) do
      {out, 0} -> Jason.decode!(out)
      _ -> nil
    end
  end

  describe "critère 2 — un relevé à la fin de chaque pod, que les effaceurs ne font pas perdre" do
    test "rm_terminal_artifacts (le warden) efface le pod : le relevé composé à la fin est écrit après",
         %{tmp_dir: tmp} do
      {forge, _face} = ops_face(tmp)
      c = ctx(tmp)
      life(c, 0.8, 0)
      [entry] = pending(tmp)
      composed = File.read!(entry.path)

      state = tombstone(tmp)
      assert :ok = StateFs.rm_terminal_artifacts(Path.dirname(state), c.pod_dir, roots(tmp))
      refute File.exists?(c.pod_dir)

      assert %{written: 1, kept: 0} = flush(tmp)
      assert pending(tmp) == []

      rec = on_forge(forge, ref(1))
      assert rec == Jason.decode!(composed)
      assert {rec["closed"], rec["cost_usd"], rec["cost_source"]} == {true, 0.8, "cli"}
      # Composed at 21:02 on the 16th: the day of the end, not the day it was written.
      assert rec["cost_by_day"] == %{"2026-11-16" => 0.8}
      assert rec["updated_at"] == "2026-11-16T21:02:00Z"
    end

    test "clear_terminal_snapshot (avant de relancer le pod) efface le pod : le relevé est écrit après",
         %{tmp_dir: tmp} do
      {forge, _face} = ops_face(tmp)
      c = ctx(tmp)
      life(c, 0.6, 0)
      tombstone(tmp)

      assert :ok = StateFs.clear_terminal_snapshot(@pod_id, cap(), roots(tmp))
      refute File.exists?(c.pod_dir)

      assert %{written: 1} = flush(tmp)
      assert %{"closed" => true, "cost_usd" => 0.6} = on_forge(forge, ref(1))
    end

    test "le système écrit le relevé : auteur et committer sont le système", %{tmp_dir: tmp} do
      {_forge, face} = ops_face(tmp)
      life(ctx(tmp), 0.1, 0)
      assert %{written: 1} = flush(tmp)

      %{name: name, email: email} = ForgeIdentity.system_identity()
      who = "#{name} <#{email}>"

      assert git!(face, ["log", "-1", "--format=%an <%ae>|%cn <%ce>", "--", ref(1)]) ==
               "#{who}|#{who}"
    end
  end

  describe "C1 — une nouvelle vie du même pod_id ouvre le segment suivant" do
    test "deux vies séparées par clear_terminal_snapshot laissent deux fichiers, le premier intact",
         %{tmp_dir: tmp} do
      {forge, face} = ops_face(tmp)
      c = ctx(tmp)

      life(c, 0.4, 0)
      assert %{written: 1} = flush(tmp)
      first = File.read!(Path.join(face, ref(1)))

      tombstone(tmp)
      assert :ok = StateFs.clear_terminal_snapshot(@pod_id, cap(), roots(tmp))
      refute File.exists?(c.pod_dir)

      life(c, 0.3, 3_600)
      assert %{written: 1} = flush(tmp)

      assert File.read!(Path.join(face, ref(1))) == first
      assert %{"segment" => 1, "cost_usd" => 0.4} = on_forge(forge, ref(1))
      assert %{"segment" => 2, "cost_usd" => 0.3, "closed" => true} = on_forge(forge, ref(2))
    end

    test "même sans l'état local du registre, le numéro suit ops", %{tmp_dir: tmp} do
      {forge, _face} = ops_face(tmp)
      c = ctx(tmp)
      life(c, 0.4, 0)
      assert %{written: 1} = flush(tmp)

      File.rm_rf!(Path.join(c.root, "pods"))
      File.rm_rf!(c.pod_dir)

      life(c, 0.3, 3_600)
      assert %{written: 1} = flush(tmp)
      assert %{"cost_usd" => 0.4} = on_forge(forge, ref(1))
      assert %{"cost_usd" => 0.3} = on_forge(forge, ref(2))
    end
  end

  describe "critère 10 — jamais bloquant, et repris plus tard" do
    test "un push refusé parce que ops a avancé passe au tour suivant, sans réécrire l'historique",
         %{tmp_dir: tmp} do
      {forge, face} = ops_face(tmp)

      # Another writer moves ops on the forge.
      other = Path.join(tmp, "other")

      {_, 0} =
        System.cmd("git", ["clone", "-q", "-b", "ops", forge, other], stderr_to_stdout: true)

      File.write!(Path.join(other, "theirs.md"), "theirs\n")
      git!(other, ["add", "."])
      git!(other, ["commit", "-q", "-m", "theirs"])
      git!(other, ["push", "-q", "origin", "ops"])
      theirs = git!(other, ["rev-parse", "HEAD"])

      life(ctx(tmp), 0.9, 0)
      [entry] = pending(tmp)
      composed = File.read!(entry.path)

      assert %{written: 0, kept: 1} = flush(tmp)
      assert [%{ref: kept}] = pending(tmp)
      assert kept == ref(1)
      assert on_forge(forge, ref(1)) == nil
      # Committed in the face, not pushed: the record is not written yet.
      assert File.read!(Path.join(face, ref(1))) == composed

      # The face merges the forge's head, as WorktreeSync does at each tick: no rebase.
      git!(face, ["fetch", "-q", "origin"])
      git!(face, ["merge", "-q", "--no-edit", "origin/ops"])

      assert %{written: 1, kept: 0} = flush(tmp)
      assert pending(tmp) == []
      assert on_forge(forge, ref(1)) == Jason.decode!(composed)

      {_, 0} =
        System.cmd("git", ["--git-dir", forge, "merge-base", "--is-ancestor", theirs, "ops"])
    end

    test "une forge injoignable garde le relevé, retenté depuis ce qui a été composé", %{
      tmp_dir: tmp
    } do
      {forge, face} = ops_face(tmp)
      git!(face, ["remote", "set-url", "origin", Path.join(tmp, "nowhere.git")])
      life(ctx(tmp), 0.2, 0)
      [entry] = pending(tmp)
      composed = File.read!(entry.path)

      assert %{written: 0, kept: 1} = flush(tmp)
      assert %{written: 0, kept: 1} = flush(tmp)

      git!(face, ["remote", "set-url", "origin", forge])
      assert %{written: 1} = flush(tmp)
      assert on_forge(forge, ref(1)) == Jason.decode!(composed)
    end

    test "un projet sans face ops garde ses relevés, sans rien bloquer", %{tmp_dir: tmp} do
      life(ctx(tmp), 0.2, 0)
      assert %{written: 0, kept: 1} = flush(tmp)
      assert [_] = pending(tmp)
    end

    test "un relevé recomposé pendant qu'il s'écrit n'est pas perdu", %{tmp_dir: tmp} do
      {forge, _face} = ops_face(tmp)
      c = ctx(tmp, %{long_lived?: true})
      :ok = CostLedger.session_start(c, false, now: at(0))
      snapshot(c, 0.1, 60)
      :ok = CostLedger.reading(c, now: at(100))

      # The pod composes a newer record of the same segment while the writer holds the old one.
      commit = fn work_dir, ref, content, opts ->
        snapshot(c, 0.5, 160)
        :ok = CostLedger.reading(c, now: at(200))
        Fleet.Workflow.OpsObject.commit_object(work_dir, ref, content, opts)
      end

      root = Path.join(tmp, "ledger")
      ops_root = Path.join(tmp, "ops")

      assert %{written: 1} =
               SessionCostWriter.flush(root: root, ops_root: ops_root, commit_fun: commit)

      assert %{"cost_usd" => 0.1} = on_forge(forge, ref(1))

      assert [_] = pending(tmp)
      assert %{written: 1} = SessionCostWriter.flush(root: root, ops_root: ops_root)
      assert %{"cost_usd" => 0.5} = on_forge(forge, ref(1))
    end
  end

  describe "critère 10 — un relevé non écrit retourne en file sans écraser un plus récent" do
    test "le push échoue pendant qu'un relevé plus récent du même segment est composé : le plus récent reste",
         %{tmp_dir: tmp} do
      {forge, _face} = ops_face(tmp)
      c = ctx(tmp, %{long_lived?: true})
      :ok = CostLedger.session_start(c, false, now: at(0))
      snapshot(c, 0.1, 60)
      :ok = CostLedger.reading(c, now: at(100))

      failing = fn _work_dir, _ref, _content, _opts ->
        snapshot(c, 0.5, 160)
        :ok = CostLedger.reading(c, now: at(200))
        {:error, :forge_down}
      end

      root = Path.join(tmp, "ledger")
      ops_root = Path.join(tmp, "ops")

      assert %{written: 0, kept: 1} =
               SessionCostWriter.flush(root: root, ops_root: ops_root, commit_fun: failing)

      assert [entry] = pending(tmp)
      assert %{"cost_usd" => 0.5} = entry.path |> File.read!() |> Jason.decode!()
      assert Path.wildcard(Path.join(root, "**/*.inflight")) == []

      assert %{written: 1} = SessionCostWriter.flush(root: root, ops_root: ops_root)
      assert %{"cost_usd" => 0.5} = on_forge(forge, ref(1))
    end

    test "une réclamation laissée par un écrivain interrompu retourne en file", %{tmp_dir: tmp} do
      {forge, _face} = ops_face(tmp)
      life(ctx(tmp), 0.3, 0)
      [entry] = pending(tmp)
      assert {:ok, _claim, _content} = CostLedger.outbox_claim(entry.path)
      assert pending(tmp) == []

      assert %{written: 1} = flush(tmp)
      assert %{"cost_usd" => 0.3} = on_forge(forge, ref(1))
    end
  end

  describe "critère 11 — plusieurs humains" do
    test "deux fleets, de deux humains ou de deux machines, n'écrivent jamais le même fichier",
         %{tmp_dir: tmp} do
      {forge, _face} = ops_face(tmp)

      fleets = [{"alice", "machine-a"}, {"bob", "machine-a"}, {"alice", "machine-b"}]

      for {{human, host}, i} <- Enum.with_index(fleets) do
        c = ctx(tmp, %{human: human, host: host, root: Path.join(tmp, "ledger-#{i}")})
        life(c, 0.1 * (i + 1), 0)
        assert %{written: 1} = SessionCostWriter.flush(root: c.root, ops_root: c.ops_root)
      end

      for {{human, host}, i} <- Enum.with_index(fleets) do
        ref = "metrics/sessions/#{human}@#{host}/#{@pod_id}/#{@sid}-1.json"
        assert %{"human" => ^human, "host" => ^host, "cost_usd" => usd} = on_forge(forge, ref)
        assert_in_delta usd, 0.1 * (i + 1), 1.0e-9
      end
    end
  end

  describe "l'écrivain" do
    test "une passe au démarrage écrit ce que l'arrêt a composé, sans geste", %{tmp_dir: tmp} do
      {forge, _face} = ops_face(tmp)
      life(ctx(tmp), 0.7, 0)

      name = :"session_cost_writer_#{System.unique_integer([:positive])}"

      start_supervised!(
        {SessionCostWriter,
         name: name, first_ms: 0, root: Path.join(tmp, "ledger"), ops_root: Path.join(tmp, "ops")}
      )

      assert eventually(fn -> on_forge(forge, ref(1)) end)["cost_usd"] == 0.7
      assert eventually(fn -> pending(tmp) == [] end)
    end
  end

  defp eventually(fun, tries \\ 100) do
    case fun.() do
      falsy when falsy in [nil, false] and tries > 0 ->
        Process.sleep(50)
        eventually(fun, tries - 1)

      value ->
        value
    end
  end
end
