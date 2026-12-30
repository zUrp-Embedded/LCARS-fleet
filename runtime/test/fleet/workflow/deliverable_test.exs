defmodule Fleet.Workflow.DeliverableTest do
  # O5: native publication against isolated local bare forges, read through the engine's
  # quarantine, and the validation of the options. deliverable_quarantine_test.exs holds the
  # quarantine's own safety witnesses. These fixtures cover selected gate failures, not every unsafe
  # deliverable or remote partial-failure behavior.
  use ExUnit.Case, async: true

  alias Fleet.Workflow.Deliverable

  @moduletag :tmp_dir
  @moduletag :requires_git
  @moduletag :requires_bwrap
  @moduletag :requires_prlimit

  defp g(dir, args), do: System.cmd("git", ["-C", dir] ++ args, stderr_to_stdout: true)

  # A pod workspace and the bare forge it started from, seeded with the same base.
  defp setup_ws(tmp, name) do
    bare = Path.join(tmp, "#{name}.git")
    File.mkdir_p!(bare)
    {_, 0} = System.cmd("git", ["init", "--bare", "-b", "main", bare], stderr_to_stdout: true)

    ws = Path.join(tmp, "#{name}-ws")
    File.mkdir_p!(ws)
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", ws], stderr_to_stdout: true)
    {_, 0} = g(ws, ["config", "user.email", "engineer@lcars.local"])
    {_, 0} = g(ws, ["config", "user.name", "LCARS-engineer"])
    File.write!(Path.join(ws, "base.txt"), "base")
    {_, 0} = g(ws, ["add", "."])
    {_, 0} = g(ws, ["commit", "-q", "-m", "base"])
    {_, 0} = g(ws, ["push", "-q", bare, "main"])
    {out, 0} = g(ws, ["rev-parse", "HEAD"])
    {ws, bare, String.trim(out)}
  end

  defp commit(ws, file, content, email \\ "engineer@lcars.local") do
    File.write!(Path.join(ws, file), content)
    {_, 0} = g(ws, ["add", "."])
    {_, 0} = g(ws, ["-c", "user.email=#{email}", "-c", "user.name=n", "commit", "-q", "-m", file])
    {out, 0} = g(ws, ["rev-parse", "HEAD"])
    String.trim(out)
  end

  defp delivery(ws, bare, base, extra \\ %{}) do
    Map.merge(
      %{
        mode: :git_native,
        workspace: ws,
        base_sha: base,
        allowed_emails: ["engineer@lcars.local"],
        remote: bare,
        target_branch: "deliverables/engineer/native",
        delivery_opts: [scratch_root: Path.join(Path.dirname(ws), "scratch")]
      },
      extra
    )
  end

  describe "publication from the quarantine" do
    test "the agent committed → gate OK + push (system rewrites nothing)", %{tmp_dir: tmp} do
      {ws, bare, base} = setup_ws(tmp, "native-ok")
      sha = commit(ws, "feature.py", "x = 1\n")

      assert {:ok, %{pushed?: true, mode: :git_native, commit_sha: ^sha}} =
               Deliverable.publish(delivery(ws, bare, base))

      {pushed, 0} = g(bare, ["rev-parse", "deliverables/engineer/native"])
      assert String.trim(pushed) == sha
    end

    test "no commit produced (HEAD == base) → :no_deliverable_commit", %{tmp_dir: tmp} do
      {ws, bare, base} = setup_ws(tmp, "native-empty")
      assert {:error, :no_deliverable_commit} = Deliverable.publish(delivery(ws, bare, base))
    end

    test "identity forged by the agent → gate BLOCKS, NO push", %{tmp_dir: tmp} do
      {ws, bare, base} = setup_ws(tmp, "native-fraud")
      commit(ws, "x.py", "x = 1\n", "architect@lcars.local")

      assert {:error, {:bad_identity, ["architect@lcars.local"], _commits}} =
               Deliverable.publish(delivery(ws, bare, base, %{target_branch: "deliverables/x"}))

      assert {_, 128} = g(bare, ["rev-parse", "--verify", "deliverables/x"])
    end

    test "a secret in the delivery → gate BLOCKS, NO push", %{tmp_dir: tmp} do
      {ws, bare, base} = setup_ws(tmp, "native-secret")
      # Split: the secret scan reads this file's text, and must not find the fake key whole.
      commit(ws, "config.py", "KEY = \"sk-ant-" <> "AAAABBBBCCCCDDDDEEEE\"\n")

      assert {:error, {:secret_detected, "anthropic_key", _}} =
               Deliverable.publish(delivery(ws, bare, base))

      {_, rc} = g(bare, ["rev-parse", "--verify", "-q", "deliverables/engineer/native"])
      assert rc != 0
    end

    test "a held path in the delivery → gate BLOCKS, NO push", %{tmp_dir: tmp} do
      {ws, bare, base} = setup_ws(tmp, "native-held")
      commit(ws, "LICENSE", "GPL\n")

      assert {:error, {:off_limits_path, "LICENSE"}} =
               Deliverable.publish(delivery(ws, bare, base, %{off_limits: ["LICENSE"]}))

      {_, rc} = g(bare, ["rev-parse", "--verify", "-q", "deliverables/engineer/native"])
      assert rc != 0
    end

    test "held paths that cannot be told → the engine's unavailability, nothing fetched", %{
      tmp_dir: tmp
    } do
      {ws, bare, base} = setup_ws(tmp, "native-held-unknown")
      commit(ws, "a.txt", "a\n")

      assert {:error, {:delivery_unavailable, {:off_limits_unknown, :org_unreadable}}} =
               Deliverable.publish(
                 delivery(ws, bare, base, %{off_limits: {:unknown, :org_unreadable}})
               )

      assert {:error, {:bad_opt, {:off_limits, [:x]}}} =
               Deliverable.publish(delivery(ws, bare, base, %{off_limits: [:x]}))

      # counted before anything freezes: a timeout or an edit in progress clears on its own
      assert Deliverable.transient_unavailability?({:off_limits_unknown, :org_unreadable})
    end

    test "push? false → verified, no push, target_branch optional", %{tmp_dir: tmp} do
      {ws, bare, base} = setup_ws(tmp, "no-push")
      commit(ws, "a.txt", "a\n")

      opts = ws |> delivery(bare, base, %{push?: false}) |> Map.delete(:target_branch)
      assert {:ok, %{pushed?: false, mode: :git_native}} = Deliverable.publish(opts)
      assert {_, 128} = g(bare, ["rev-parse", "--verify", "deliverables/engineer/native"])
    end
  end

  describe "without a base (:root): every commit the forge does not have" do
    test "a secret in the ROOT commit of a history the forge has none of is refused", %{
      tmp_dir: tmp
    } do
      bare = Path.join(tmp, "empty.git")
      {_, 0} = System.cmd("git", ["init", "-q", "--bare", "-b", "main", bare])
      ws = Path.join(tmp, "root-ws")
      {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", ws])
      # Split: the secret scan reads this file's text, and must not find the fake key whole.
      commit(ws, "config.py", "KEY = \"sk-ant-" <> "AAAABBBBCCCCDDDDEEEE\"\n")
      commit(ws, "readme.md", "clean\n")

      assert {:error, {:secret_detected, "anthropic_key", _}} =
               Deliverable.publish(delivery(ws, bare, :root, %{target_branch: "main"}))

      assert {_, 128} = g(bare, ["rev-parse", "--verify", "main"])
    end

    test "what the forge already has is not judged, what it lacks is, root commit included", %{
      tmp_dir: tmp
    } do
      {ws, bare, _base} = setup_ws(tmp, "root-range")
      sha = commit(ws, "feature.py", "x = 1\n")

      assert {:ok, %{pushed?: true, commit_sha: ^sha}} =
               Deliverable.publish(delivery(ws, bare, :root))

      # Nothing new since: the target branch of the forge holds the head.
      assert {:error, :no_deliverable_commit} = Deliverable.publish(delivery(ws, bare, :root))

      # Held on another branch only: still delivered to this one, nothing left to judge.
      assert {:ok, %{pushed?: true, commit_sha: ^sha}} =
               Deliverable.publish(delivery(ws, bare, :root, %{target_branch: "main"}))
    end
  end

  describe "validation" do
    test "R2-07/10 : a MISTYPED required field → {:error, {:bad_opt, _}} (types validated, not just presence)" do
      base = delivery("/tmp/ws", "/tmp/forge.git", String.duplicate("a", 40))

      assert {:error, {:bad_opt, {:workspace, _}}} = Deliverable.publish(%{base | workspace: 42})
      assert {:error, {:bad_opt, {:base_sha, _}}} = Deliverable.publish(%{base | base_sha: nil})

      assert {:error, {:bad_opt, {:allowed_emails, _}}} =
               Deliverable.publish(%{base | allowed_emails: "e@x"})

      assert {:error, {:bad_opt, {:allowed_emails, _}}} =
               Deliverable.publish(%{base | allowed_emails: [42]})
    end

    test "JG-076 : un `base_sha` ni commit ni :root est refuse — le type ne fait pas la forme" do
      base = delivery("/tmp/ws", "/tmp/forge.git", String.duplicate("a", 40))

      for hostile <-
            [
              "--upload-pack=touch /tmp/pwned",
              "-x",
              "a b",
              "..HEAD",
              "",
              "main",
              "HEAD",
              "abc1234"
            ] do
        assert {:error, {:bad_opt, {:base_sha, ^hostile}}} =
                 Deliverable.publish(%{base | base_sha: hostile}),
               "#{inspect(hostile)} a franchi la porte de publication"
      end
    end

    test "TEMOIN JG-076 : un sha complet et :root passent la validation de forme" do
      base =
        delivery("/tmp/ws-inexistant-#{System.unique_integer([:positive])}", "/tmp/f.git", "x")

      for ok <- ["0123456789abcdef0123456789abcdef01234567", :root] do
        refute match?(
                 {:error, {:bad_opt, {:base_sha, _}}},
                 Deliverable.publish(Map.put(base, :base_sha, ok))
               ),
               "#{inspect(ok)} est une base legitime et la porte l'a refusee sur sa forme"
      end
    end

    test "the system never writes a deliverable: only native commits are published", %{
      tmp_dir: tmp
    } do
      {ws, bare, base} = setup_ws(tmp, "no-payload")

      for mode <- [:payload, :wat] do
        assert {:error, {:invalid_mode, ^mode}} =
                 Deliverable.publish(delivery(ws, bare, base, %{mode: mode}))
      end

      # The working tree is no source any more: Git never runs in a pod's repository.
      for source <- [:working_tree, :elsewhere] do
        assert {:error, {:bad_opt, {:source, ^source}}} =
                 Deliverable.publish(delivery(ws, bare, base, %{source: source}))
      end
    end

    test "a forge URL, commits for base and expected head, branch names", %{tmp_dir: tmp} do
      {ws, _bare, base} = setup_ws(tmp, "native-quarantine-shape")
      opts = delivery(ws, "origin", base, %{target_branch: "deliverables/x"})

      assert {:error, {:missing_opts, [:remote]}} =
               Deliverable.publish(opts |> Map.delete(:remote) |> Map.put(:push?, false))

      assert {:error, {:bad_opt, {:base_sha, "main"}}} =
               Deliverable.publish(%{opts | base_sha: "main"})

      assert {:error, {:bad_opt, {:expected_head, "HEAD"}}} =
               Deliverable.publish(Map.put(opts, :expected_head, "HEAD"))

      assert {:error, {:bad_opt, {:remote, 42}}} = Deliverable.publish(%{opts | remote: 42})

      assert {:error, {:invalid_ref, "refs/heads/x"}} =
               Deliverable.publish(%{opts | target_branch: "refs/heads/x"})

      assert {:error, {:invalid_ref, "HEAD"}} =
               Deliverable.publish(%{opts | target_branch: "HEAD"})

      for ref <- ["refs/heads/x", "HEAD~1"] do
        assert {:error, {:invalid_ref, ^ref}} =
                 Deliverable.publish(Map.merge(opts, %{local_ref: ref, push?: false}))
      end

      # push? nil skips publication and passes validation; "origin" is no forge the engine can
      # read: the engine's refusal, not the pod's.
      assert {:error, {:delivery_unavailable, {:forge, {:unsafe_forge_url, "origin"}}}} =
               Deliverable.publish(Map.put(opts, :push?, nil))

      {st, 0} = g(ws, ["status", "--porcelain"])
      assert String.trim(st) == ""
    end

    test "malformed target_branch (F-04 kept) → :invalid_ref, no write", %{tmp_dir: tmp} do
      {ws, bare, base} = setup_ws(tmp, "bad-ref")

      assert {:error, {:invalid_ref, "../evil"}} =
               Deliverable.publish(delivery(ws, bare, base, %{target_branch: "../evil"}))

      {st, 0} = g(ws, ["status", "--porcelain"])
      assert String.trim(st) == ""
    end
  end
end
