defmodule Fleet.Pilot.ProducerWordArchiveTest do
  @moduledoc """
  A producer's word is archived in ops before it is shown (#247): its delivery note
  (`StepRunCompleter.Emissions.post_eng_summary/2`) and its reason for blocking
  (`StepRunConsumer.TerminalEscalation.escalate_blocked_producer/4`). Read from a real ops face:
  the archived text, the commit's author and committer, and the version the comment cites. An
  archive that fails stops neither the completion nor the escalation.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Fleet.Credentials.ForgeIdentity
  alias Fleet.Pilot.ProducerNote
  alias Fleet.Pilot.StepRunCompleter.Emissions
  alias Fleet.Pilot.StepRunConsumer.TerminalEscalation
  alias Fleet.Pilot.StepRunConsumer.TerminalEscalation.Seams
  alias Fleet.Pilot.StubTaskQueue

  @moduletag :tmp_dir

  @repo "fleet/proj"
  @note_ref "producer-notes/issue-7-engineer.md"
  @block_ref "producer-blocks/issue-7-engineer.md"

  defmodule PostingForge do
    def post_comment(_repo, n, body, opts) do
      send(self(), {:posted, n, body, Keyword.get(opts, :token)})
      {:ok, :posted}
    end
  end

  defmodule OkCompleter do
    def await_arch(step_run, opts) do
      send(self(), {:await_arch, step_run, opts})
      {:ok, :awaiting_arch}
    end
  end

  defmodule StubSpawner do
    def wake_pod(pod_id) do
      send(self(), {:wake, pod_id})
      :ok
    end

    def spawn_pod(_cap, pod_id, _opts) do
      send(self(), {:spawned, pod_id})
      {:ok, self()}
    end
  end

  defp face!(tmp) do
    dir = Path.join(tmp, "proj")
    File.mkdir_p!(dir)
    {_, 0} = System.cmd("git", ["init", "-q"], cd: dir)
    dir
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    out
  end

  # Author and committer of `sha`, as `name <email>`.
  defp identities(dir, sha) do
    [author, committer] =
      dir
      |> git!(["show", "-s", "--format=%an <%ae>%n%cn <%ce>", sha])
      |> String.split("\n", trim: true)

    %{author: author, committer: committer}
  end

  defp engineer_and_system do
    {:ok, login} = Fleet.CapProfile.forge_login({"fleet", "engineer"})
    %{name: sys, email: sys_email} = ForgeIdentity.system_identity()
    refute login == sys, "the fixture must discriminate the author from the committer"

    %{
      author: "#{login} <#{ForgeIdentity.forge_email(login)}>",
      committer: "#{sys} <#{sys_email}>"
    }
  end

  defp step_run(summary),
    do: %{repo: @repo, issue_number: 7, role: "engineer", eng_summary: summary}

  defp post!(summary, opts) do
    {result, log} =
      with_log(fn ->
        Emissions.post_eng_summary(step_run(summary), [forge_client: PostingForge] ++ opts)
      end)

    assert result == :ok
    log
  end

  defp seams(tmp_opts),
    do: %Seams{
      repo: @repo,
      step_run_completer: OkCompleter,
      completer_opts: [forge_opts: []] ++ tmp_opts,
      spawner: StubSpawner,
      task_queue: StubTaskQueue,
      run_completion: fn _label, fun -> fun.() end
    }

  defp block!(summary, tmp_opts) do
    payload = %{"result" => %{"blocked" => true, "summary" => summary}}

    {result, log} =
      with_log(fn ->
        TerminalEscalation.escalate_blocked_producer(payload, 7, "engineer", seams(tmp_opts))
      end)

    assert result == {:ok, :awaiting_arch}
    assert_received {:await_arch, step_run, _opts}
    {step_run, log}
  end

  describe "#247 critère 1 — the delivery note is archived, then shown" do
    test "word for word, authored by the producer, committed by the system; the comment cites it",
         %{tmp_dir: tmp} do
      face = face!(tmp)
      summary = "J'ai livré le décodeur.\n\n- 12 tests ajoutés\n- `mix test` : 0 failure"

      post!(summary, ops_root: tmp)

      [sha] = face |> git!(["log", "--format=%H", "--", @note_ref]) |> String.split()
      assert git!(face, ["show", "#{sha}:#{@note_ref}"]) == summary
      assert identities(face, sha) == engineer_and_system()

      assert_received {:posted, 7, body, token}
      assert is_binary(token)
      assert String.starts_with?(body, ProducerNote.header("engineer") <> "\n\n" <> summary)
      assert body =~ "`#{@note_ref} @ #{sha}`"
      assert body =~ "l'éditer ne la change pas"
    end

    test "a second note is a new version of the same file", %{tmp_dir: tmp} do
      face = face!(tmp)
      post!("PREMIÈRE", ops_root: tmp)
      post!("APRÈS REWORK", ops_root: tmp)

      [latest, first] = face |> git!(["log", "--format=%H", "--", @note_ref]) |> String.split()

      assert git!(face, ["show", "#{first}:#{@note_ref}"]) == "PREMIÈRE"
      assert git!(face, ["show", "#{latest}:#{@note_ref}"]) == "APRÈS REWORK"
    end
  end

  describe "#247 critère 4 — an archive that fails does not fail the completion" do
    test "no ops face: the note is still shown, said unarchived, and the log says so",
         %{tmp_dir: tmp} do
      log = post!("NOTE SANS ARCHIVE", ops_root: Path.join(tmp, "nowhere"))

      assert_received {:posted, 7, body, _token}
      assert body =~ "NOTE SANS ARCHIVE"
      assert body =~ "n'a pas pu être archivée dans ops"
      refute body =~ "producer-notes/"
      assert log =~ "note NOT archived in ops"
    end

    test "an archive that raises: the note is still shown", %{tmp_dir: tmp} do
      face!(tmp)
      boom = fn _dir, _ref, _content, _opts -> raise "ops down" end

      log = post!("NOTE", ops_root: tmp, ops_commit_fun: boom)

      assert_received {:posted, 7, body, _token}
      assert body =~ "n'a pas pu être archivée dans ops"
      assert log =~ "ops down"
    end
  end

  describe "#247 critère 3 — the reason for blocking is archived, the escalation cites it" do
    test "word for word, authored by the producer; the escalation cites the version",
         %{tmp_dir: tmp} do
      face = face!(tmp)

      {step_run, _log} = block!("Manque la spec du protocole X", ops_root: tmp)

      [sha] = face |> git!(["log", "--format=%H", "--", @block_ref]) |> String.split()
      assert git!(face, ["show", "#{sha}:#{@block_ref}"]) == "Manque la spec du protocole X"
      assert identities(face, sha) == engineer_and_system()

      assert step_run.decision == :blocked_dep
      assert step_run.comment_body =~ "engineer BLOQUÉ"
      assert step_run.comment_body =~ "Manque la spec du protocole X"
      assert step_run.comment_body =~ "`#{@block_ref} @ #{sha}`"

      # The escalation keeps its effect: the architect is offered the mandate and woken.
      assert_received {:enqueued, "architect-proj", _attrs}
      assert_received {:wake, "architect-proj"}
    end

    test "a blocking without a reason archives nothing", %{tmp_dir: tmp} do
      face = face!(tmp)

      {step_run, _log} = block!("", ops_root: tmp)

      assert step_run.comment_body =~ "motif non fourni"
      refute File.exists?(Path.join(face, @block_ref))
    end
  end

  describe "#247 critère 4 — an archive that fails does not stop the escalation" do
    test "no ops face: the architect still waits and is woken, the log says so", %{tmp_dir: tmp} do
      {step_run, log} = block!("Manque l'accès au banc", ops_root: Path.join(tmp, "nowhere"))

      assert step_run.comment_body =~ "Manque l'accès au banc"
      assert step_run.comment_body =~ "Motif non archivé dans ops"
      refute step_run.comment_body =~ "producer-blocks/"
      assert log =~ "blocking reason NOT archived in ops"

      assert_received {:enqueued, "architect-proj", _attrs}
      assert_received {:wake, "architect-proj"}
    end

    test "an archive that raises: the escalation still leaves", %{tmp_dir: tmp} do
      face!(tmp)
      boom = fn _dir, _ref, _content, _opts -> raise "ops down" end

      {step_run, log} = block!("MOTIF", ops_root: tmp, ops_commit_fun: boom)

      assert step_run.comment_body =~ "MOTIF"
      assert log =~ "ops down"
      assert_received {:wake, "architect-proj"}
    end
  end
end
