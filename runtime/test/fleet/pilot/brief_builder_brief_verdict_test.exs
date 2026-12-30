defmodule Fleet.Pilot.BriefBuilderBriefVerdictTest do
  @moduledoc """
  The verdict of the step that judged a brief (`judge_target: brief`) reaches the producer's order:
  whole, the last one only, beside the delivery gate's pending refusal, absent when there is none,
  and said unread when the thread does not answer. The comments are built as the runtime posts
  them (`Verdict.verdict_comment/3`, `Pinning.render/2`, the `brief-verdict` step-run marker).
  """
  use ExUnit.Case, async: true

  alias Fleet.Forge.Protocol
  alias Fleet.Pilot.BriefBuilder
  alias Fleet.Pilot.StepRunConsumer.Verdict
  alias Fleet.Workflow.Pinning

  @repo "acme/widget"

  # The thread of issue 42 as the forge lists it, or the forge's error.
  defmodule ThreadForge do
    def list_comments(_repo, 42, opts) do
      case Keyword.fetch!(opts, :_thread) do
        {:error, _} = err -> err
        bodies -> {:ok, Enum.map(bodies, &%{"body" => &1})}
      end
    end

    def change_request_feedback(_repo, _pr, _opts), do: {:ok, []}
    def get_pull(_repo, _pr, _opts), do: {:error, :not_stubbed}
  end

  # A forge with no thread to read: the order as it was before any verdict reached it.
  defmodule NoThreadForge do
    @moduledoc false
  end

  defp profile do
    %Fleet.CapProfile{
      kind: "CapabilityProfile",
      metadata: %{"name" => "engineer"},
      spec: %{"brief_kind" => "worker"}
    }
  end

  defp order(forge, forge_opts, opts \\ []) do
    {:ok, brief, "worker", _mount} =
      BriefBuilder.build_brief(
        profile(),
        "engineer",
        %BriefBuilder.Access{forge: forge, repo: @repo, forge_opts: forge_opts},
        42,
        %{"number" => 42, "body" => "Fais X."},
        {"pipe", "build"},
        %{},
        opts
      )

    brief
  end

  defp order_of(thread, opts \\ []), do: order(ThreadForge, [_thread: thread], opts)

  # The comment the runtime posts for a brief judge's `continue` (`StepRunConsumer.apply_verdict`,
  # then `StepRunCompleter.complete/2`): the trace, archived when long, then the signature.
  defp brief_verdict(role, reason, pin \\ nil) do
    trace = Verdict.verdict_comment(role, "continue", %{"reason" => reason})

    trace =
      case pin do
        nil ->
          trace

        {sha, ref} ->
          Pinning.render(trace,
            work_dir: "/unused",
            ref: ref,
            kind: "Verdict",
            repo: @repo,
            force: true,
            commit_fun: fn _, _, _, _ -> {:ok, sha, :pushed} end
          )
      end

    trace <> "\n\n" <> Protocol.step_run_marker(role, Protocol.brief_verdict_sha())
  end

  @notes """
  Brief exécutable : le périmètre est borné et chaque critère a son oracle.

  ### Ce qui tient
  - le critère 2 cite `lib/x.ex:42`

  ### Notes for the engineer (non-blocking)
  - la constante `@buffer 512` du brief est fausse : `lib/x.ex:12` dit 1024
  - le test du critère 3 ne discrimine pas : il passe sans la garde\
  """

  defp refusal(remedy) do
    "⚠ Publication REFUSÉE.\n\n" <>
      Protocol.publish_fail_remedy_paragraph(remedy) <>
      "\n\n" <> Protocol.publish_fail_marker(42, "cafe1234")
  end

  describe "the brief judge's verdict reaches the producer" do
    test "a `continue` with notes is in the order, motive and notes whole, without the signature" do
      brief = order_of(["Prise en charge.", brief_verdict("scoper", @notes)])

      assert brief =~ "## Verdict du juge de brief"
      assert brief =~ "le juge de brief (`scoper`)"
      assert brief =~ "Verdict du **scoper** — décision : `continue`."
      assert brief =~ "Motif : Brief exécutable : le périmètre est borné"
      assert brief =~ "### Notes for the engineer (non-blocking)"
      assert brief =~ "la constante `@buffer 512` du brief est fausse : `lib/x.ex:12` dit 1024"
      assert brief =~ "le test du critère 3 ne discrimine pas : il passe sans la garde"
      refute brief =~ "[step_run:scoper:brief-verdict]"
      # The pinned brief is not touched: the order still points at the brief it mounts or inlines.
      assert brief =~ "Fais X."
    end

    test "any role judging the brief is read, not the scoper alone (web-demo's spec-reviewer)" do
      brief = order_of([brief_verdict("spec-reviewer", "Spec claire.")])

      assert brief =~ "le juge de brief (`spec-reviewer`)"
      assert brief =~ "Motif : Spec claire."
    end

    test "the order says how the verdict weighs against the brief" do
      brief = order_of([brief_verdict("scoper", @notes)])

      assert brief =~ "l'emporte sur le brief une fois vérifiée contre la source"
      assert brief =~ "si la source la dément"
      assert brief =~ "pas une dispense de le suivre"
    end

    @tag :tmp_dir
    test "an archived verdict is handed as archived, at its commit", %{tmp_dir: tmp} do
      ref = "gate-verdicts/issue-42-scoper.md"
      archived = Verdict.verdict_comment("scoper", "continue", %{"reason" => @notes})
      sha = ops_commit(tmp, ref, archived)

      brief = order_of([brief_verdict("scoper", @notes, {sha, ref})], ops_root: tmp)

      assert brief =~ "_Verdict archivé (`#{ref}` @ `#{String.slice(sha, 0, 12)}`)"
      assert brief =~ "la constante `@buffer 512` du brief est fausse"
      # The archive is the text handed: the forge's citation of it is not repeated.
      refute brief =~ "Verdict: ["
    end

    test "an archive that does not answer falls back to the forge copy, and says so" do
      ref = "gate-verdicts/issue-42-scoper.md"
      sha = String.duplicate("b", 40)

      brief =
        order_of([brief_verdict("scoper", @notes, {sha, ref})],
          ops_root: "/nonexistent-ops-root"
        )

      assert brief =~ "L'archive de ce verdict n'a pas répondu"
      assert brief =~ "la constante `@buffer 512` du brief est fausse"
    end

    test "the rework order carries it too" do
      brief =
        BriefBuilder.rework_brief(
          "engineer",
          ThreadForge,
          @repo,
          7,
          [_thread: [brief_verdict("scoper", @notes)]],
          {"pipe", "build"},
          issue: 42
        )

      assert brief =~ "## Verdict du juge de brief"
      assert brief =~ "### Notes for the engineer (non-blocking)"
    end
  end

  describe "the last verdict is the verdict" do
    # basilisk #298 and #322: one ticket, judged twice.
    test "of two verdicts, only the last is handed, and the order says the ticket was judged twice" do
      brief =
        order_of([
          brief_verdict("scoper", "PREMIER JUGEMENT : la constante est bonne."),
          "Ticket réinitialisé.",
          brief_verdict("scoper", "SECOND JUGEMENT : la constante est fausse.")
        ])

      assert brief =~ "SECOND JUGEMENT : la constante est fausse."
      refute brief =~ "PREMIER JUGEMENT"
      assert brief =~ "Ce ticket a été jugé 2 fois : seul le dernier verdict t'est remis"
    end

    test "a single verdict says nothing of earlier ones" do
      refute order_of([brief_verdict("scoper", "Seul.")]) =~ "a été jugé"
    end
  end

  describe "the delivery refusal is not lost" do
    test "a verdict, then a delivery refusal: the order carries both" do
      brief = order_of([brief_verdict("scoper", @notes), refusal("retire `secret.env`")])

      assert brief =~ "### Notes for the engineer (non-blocking)"
      assert brief =~ "### Ta livraison précédente a été refusée"
      assert brief =~ "retire `secret.env`"
    end

    # The brief verdict is a signed run but no delivery: it does not clear a pending refusal.
    test "a refusal, then a verdict (the ticket judged again): the refusal still stands" do
      brief = order_of([refusal("retire `secret.env`"), brief_verdict("scoper", @notes)])

      assert brief =~ "### Ta livraison précédente a été refusée"
      assert brief =~ "retire `secret.env`"
      assert brief =~ "### Notes for the engineer (non-blocking)"
    end

    test "a delivery taken after the refusal still clears it" do
      taken = "Livré.\n\n" <> Protocol.step_run_marker("engineer", String.duplicate("a", 40))

      refute order_of([brief_verdict("scoper", "ok"), refusal("x"), taken]) =~
               "Ta livraison précédente"
    end

    # #514: a delivery a PR carries signs no run on the issue; its publish-ok marker is the trace
    # that the refusals before it are behind the producer.
    test "a publication that reached the forge after the refusals clears them, in both orders" do
      published =
        "✓ Livrable publié.\n\n" <> Protocol.publish_ok_marker(42, String.duplicate("c", 40))

      thread = [refusal("retire `secret.env`"), refusal("retire `secret.env`"), published]

      refute order_of(thread) =~ "Ta livraison précédente"
      refute order_of(thread) =~ "retire `secret.env`"

      rework =
        BriefBuilder.rework_brief(
          "engineer",
          ThreadForge,
          @repo,
          7,
          [_thread: thread],
          {"pipe", "build"},
          issue: 42
        )

      refute rework =~ "Ta livraison précédente"
      refute rework =~ "retire `secret.env`"
    end

    test "a refusal after the publication is pending again; another issue's publication is not this one's" do
      published = fn n ->
        "✓ Livrable publié.\n\n" <> Protocol.publish_ok_marker(n, String.duplicate("c", 40))
      end

      assert order_of([refusal("x"), published.(42), refusal("retire `y`")]) =~ "retire `y`"
      assert order_of([refusal("retire `y`"), published.(7)]) =~ "Ta livraison précédente"
    end
  end

  describe "nothing when there is nothing" do
    # A card with no `judge_target: brief` step (the workshop, `doc`, `ressources`).
    test "a thread with no brief verdict leaves the order exactly as it was" do
      thread = [
        "Prise en charge.",
        "Livré.\n\n" <> Protocol.step_run_marker("scribe", String.duplicate("c", 40))
      ]

      assert order_of(thread) == order(NoThreadForge, [])
      refute order_of(thread) =~ "Verdict du juge de brief"
    end

    test "a step-run marker of another sha is not a brief verdict" do
      refute order_of([
               "Verdict.\n\n" <> Protocol.step_run_marker("scoper", String.duplicate("d", 40))
             ]) =~ "Verdict du juge de brief"
    end
  end

  describe "an unreadable verdict says so" do
    # The project's ops face answers, as in production: it says the ticket carries no arbitration
    # (`Fleet.Workflow.Arbitration`), so the order does not depend on the thread that did not answer.
    @tag :tmp_dir
    test "a thread the forge does not answer: the order says the verdict could not be read",
         %{tmp_dir: tmp} do
      ops_commit(tmp, "README.md", "ops\n")
      brief = order_of({:error, :timeout}, ops_root: tmp)

      assert brief =~ "## Verdict du juge de brief — NON LU"
      assert brief =~ "le verdict du juge de brief n'a pas pu être lu"
    end
  end

  defp ops_commit(tmp, ref, text) do
    dir = Path.join(tmp, "widget")
    File.mkdir_p!(Path.join(dir, Path.dirname(ref)))
    {_, 0} = System.cmd("git", ["init", "-q"], cd: dir)
    File.write!(Path.join(dir, ref), text)
    {_, 0} = System.cmd("git", ["-C", dir, "add", "."])

    {_, 0} =
      System.cmd("git", [
        "-C",
        dir,
        "-c",
        "user.email=t@l",
        "-c",
        "user.name=t",
        "commit",
        "-qm",
        "t"
      ])

    {sha, 0} = System.cmd("git", ["-C", dir, "rev-parse", "HEAD"])
    String.trim(sha)
  end
end
