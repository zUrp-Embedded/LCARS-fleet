defmodule Fleet.Pilot.BriefBuilderJurorBriefVerdictTest do
  @moduledoc """
  A PR juror's order carries the verdict of the step that judged the ticket's brief
  (`judge_target: brief`): the same text the producer was handed, with the rule that says how a
  correction weighs against the criteria. No verdict, no section; an unreadable thread, one line
  and the order built anyway; no other judge carries it; a project's own gate template cannot drop
  it. The comments are built as the runtime posts them (`Verdict.verdict_comment/3`,
  `Pinning.render/2`, the `brief-verdict` step-run marker). These tests read the rendered order,
  not what a model does with it.
  """
  # Serial: one case installs a project catalogue in the node-global configuration.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Fleet.Forge.Protocol
  alias Fleet.Pilot.BriefBuilder
  alias Fleet.Pilot.StepRunConsumer.Verdict
  alias Fleet.Workflow.Pinning

  @repo "acme/widget"
  @criterion "CRITÈRE-XYZ : la constante vaut 512."

  # Issue 42 as the forge gives it: its thread (or the forge's error, or a read that raises), no
  # predecessor payload (a git-native deliverable), an inline criterion.
  defmodule ThreadForge do
    def get_predecessor_result(_repo, _n, _opts), do: :none

    def get_issue(_repo, 42, _opts),
      do: {:ok, %{"body" => "CRITÈRE-XYZ : la constante vaut 512."}}

    def list_comments(_repo, 42, opts) do
      case Keyword.fetch!(opts, :_thread) do
        :raise -> raise "forge down"
        {:error, _} = err -> err
        bodies -> {:ok, Enum.map(bodies, &%{"body" => &1})}
      end
    end

    def change_request_feedback(_repo, _pr, _opts), do: {:ok, []}
    def get_pull(_repo, _pr, _opts), do: {:error, :not_stubbed}
  end

  @notes """
  Brief exécutable : le périmètre est borné et chaque critère a son oracle.

  ### Ce qui tient
  - le critère 2 cite `lib/x.ex:42`

  ### Notes for the engineer (non-blocking)
  - la constante `@buffer 512` du brief est fausse : `lib/x.ex:12` dit 1024
  - le test du critère 3 ne discrimine pas : il passe sans la garde\
  """

  defp profile(role, kind),
    do: %Fleet.CapProfile{
      kind: "CapabilityProfile",
      metadata: %{"name" => role},
      spec: %{"brief_kind" => kind}
    }

  defp access(thread, repo \\ @repo),
    do: %BriefBuilder.Access{forge: ThreadForge, repo: repo, forge_opts: [_thread: thread]}

  # The order of a judge on issue 42's deliverable: a PR juror by default.
  defp judge_order(thread, opts \\ [], repo \\ @repo) do
    {:ok, brief, "judge", _mount} =
      BriefBuilder.build_brief(
        profile("reviewer", "judge"),
        "reviewer",
        access(thread, repo),
        42,
        %{},
        {"pipe", "review"},
        %{},
        Keyword.merge([judge_kind: :juror, pr_producer: "engineer"], opts)
      )

    brief
  end

  defp producer_order(thread, opts) do
    {:ok, brief, "worker", _mount} =
      BriefBuilder.build_brief(
        profile("engineer", "worker"),
        "engineer",
        access(thread),
        42,
        %{"number" => 42, "body" => "Fais X."},
        {"pipe", "build"},
        %{},
        opts
      )

    brief
  end

  # The comment the runtime posts for a brief judge's `continue`: the trace, archived when long,
  # then the signature.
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

  # The verdict an order hands: what lies between its two markers.
  defp handed_verdict(order) do
    [_, rest] = String.split(order, "**— Début du verdict —**", parts: 2)
    [verdict, _] = String.split(rest, "**— Fin du verdict —**", parts: 2)
    String.trim(verdict)
  end

  describe "the juror is handed the verdict the producer was handed" do
    test "the same text, whole, on the same thread" do
      thread = ["Prise en charge.", brief_verdict("scoper", @notes)]

      juror = judge_order(thread)
      producer = producer_order(thread, [])

      assert handed_verdict(juror) == handed_verdict(producer)
      assert handed_verdict(juror) =~ "Verdict du **scoper** — décision : `continue`."
      assert handed_verdict(juror) =~ "la constante `@buffer 512` du brief est fausse"
      assert handed_verdict(juror) =~ "le test du critère 3 ne discrimine pas"
      assert juror =~ "le juge de brief (`scoper`)"
      refute juror =~ "[step_run:scoper:brief-verdict]"
    end

    @tag :tmp_dir
    test "its archive when the comment cites one, as the producer's", %{tmp_dir: tmp} do
      ref = "gate-verdicts/issue-42-scoper.md"
      archived = Verdict.verdict_comment("scoper", "continue", %{"reason" => @notes})
      sha = ops_commit(tmp, ref, archived)
      thread = [brief_verdict("scoper", @notes, {sha, ref})]

      juror = judge_order(thread, ops_root: tmp)

      assert handed_verdict(juror) == handed_verdict(producer_order(thread, ops_root: tmp))

      assert handed_verdict(juror) =~
               "_Verdict archivé (`#{ref}` @ `#{String.slice(sha, 0, 12)}`)"

      refute handed_verdict(juror) =~ "Verdict: ["
    end

    test "only the last verdict, as the producer's" do
      thread = [
        brief_verdict("scoper", "PREMIER JUGEMENT : la constante est bonne."),
        "Ticket réinitialisé.",
        brief_verdict("scoper", "SECOND JUGEMENT : la constante est fausse.")
      ]

      juror = judge_order(thread)

      assert handed_verdict(juror) == handed_verdict(producer_order(thread, []))
      assert juror =~ "SECOND JUGEMENT"
      refute juror =~ "PREMIER JUGEMENT"
      assert juror =~ "Ce ticket a été jugé 2 fois"
    end

    test "any role judging the brief (web-demo's spec-reviewer)" do
      juror = judge_order([brief_verdict("spec-reviewer", "Spec claire.")])

      assert juror =~ "le juge de brief (`spec-reviewer`)"
      assert handed_verdict(juror) =~ "Motif : Spec claire."
    end
  end

  describe "the rule is told to the juror" do
    test "a verified correction amends, a refuted one does not, the surplus is a signal" do
      juror = judge_order([brief_verdict("scoper", @notes)])
      [_, section] = String.split(juror, "## Verdict du juge de brief", parts: 2)

      assert section =~ "une correction **vérifiée contre la source**"
      assert section =~ "compte comme un **amendement des critères**"
      assert section =~ "Une correction que la source **dément** n'amende rien"
      assert section =~ "l'a écartée (sa note le dit) et que la source lui donne raison"
      assert section =~ "**pas un motif de"
      assert section =~ "**de trop** dans le brief est un signal, **pas une dispense"
      assert section =~ "Tu tranches toi-même, contre la\nsource, si une correction tient"
    end

    test "it comes before the producer's note, which may say a correction was set aside" do
      juror = judge_order([brief_verdict("scoper", @notes)])

      {verdict_at, _} = :binary.match(juror, "## Verdict du juge de brief")
      {note_at, _} = :binary.match(juror, "## Note du producteur")
      assert verdict_at < note_at
    end
  end

  describe "nothing when there is nothing" do
    # A card with no `judge_target: brief` step.
    test "no brief verdict on the thread: no section" do
      juror =
        judge_order([
          "Prise en charge.",
          "Livré.\n\n" <> Protocol.step_run_marker("engineer", String.duplicate("c", 40))
        ])

      refute juror =~ "Verdict du juge de brief"
      assert juror =~ @criterion
    end

    test "a step-run marker of another sha is not a brief verdict" do
      refute judge_order([
               "Verdict.\n\n" <> Protocol.step_run_marker("scoper", String.duplicate("d", 40))
             ]) =~ "Verdict du juge de brief"
    end
  end

  # The project's ops face answers, as in production: it says the ticket carries no arbitration
  # (`Fleet.Workflow.Arbitration`), so the order does not depend on the thread that did not answer.
  describe "an unreadable thread is one line, and the order is built" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp} do
      ops_commit(tmp, "README.md", "ops\n")
      {:ok, ops: [ops_root: tmp]}
    end

    test "a thread the forge does not answer", %{ops: ops} do
      capture_log(fn ->
        juror = judge_order({:error, :timeout}, ops)

        assert juror =~
                 "Verdict du juge de brief illisible (la lecture du ticket a échoué) : tu juges " <>
                   "contre les\ncritères seuls, tu ne l'attends pas."

        refute juror =~ "Début du verdict"
        refute juror =~ "NON LU"
        assert juror =~ @criterion
      end)
    end

    test "a read that raises", %{ops: ops} do
      capture_log(fn ->
        juror = judge_order(:raise, ops)

        assert juror =~ "Verdict du juge de brief illisible"
        assert juror =~ @criterion
      end)
    end
  end

  describe "only the PR juror carries it" do
    test "a step judge, on a thread that has a verdict" do
      brief = judge_order([brief_verdict("scoper", @notes)], judge_kind: :step_judge)

      refute brief =~ "Verdict du juge de brief"
      refute brief =~ "la constante `@buffer 512` du brief est fausse"
    end

    test "a judge dispatched with no kind" do
      {:ok, brief, "judge", _mount} =
        BriefBuilder.build_brief(
          profile("qualifier", "judge"),
          "qualifier",
          access([brief_verdict("scoper", @notes)]),
          42,
          %{},
          {"pipe", "qualify"},
          %{}
        )

      refute brief =~ "Verdict du juge de brief"
    end

    test "the brief judge itself, even dispatched as a juror" do
      {:ok, brief, "judge", _mount} =
        BriefBuilder.build_brief(
          profile("scoper", "judge"),
          "scoper",
          access([brief_verdict("scoper", "VERDICT-ANTÉRIEUR")]),
          42,
          %{"body" => "brief inline à juger"},
          {"brief-gate", "brief-review"},
          %{"judge_target" => "brief"},
          judge_kind: :juror,
          pr_producer: "engineer"
        )

      refute brief =~ "Verdict du juge de brief"
      refute brief =~ "VERDICT-ANTÉRIEUR"
    end

    test "GateBrief drops it for a brief, whatever its caller passes" do
      brief =
        Fleet.Workflow.GateBrief.build(%{
          step: "brief-review",
          workflow_map_id: "brief-gate",
          subject: :brief,
          outputs: %{"brief" => "b"},
          brief_verdict_section: "SECTION-PASSÉE"
        })

      refute brief =~ "SECTION-PASSÉE"
    end
  end

  describe "a project's own gate template cannot drop it" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp} do
      dir = Path.join([tmp, "catalogues", "mobile"])
      templates = Path.join(dir, Fleet.Catalogue.rel(:brief_templates))
      File.mkdir_p!(templates)
      File.write!(Path.join(dir, "catalogue.yaml"), "api_version: 1\nname: mobile\n")

      # No slot at all: not for the outputs, the request, nor any section.
      File.write!(
        Path.join(templates, "gate-brief-deliverable.md"),
        "<!-- h -->\nGABARIT-MOBILE sans emplacement.\n"
      )

      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :catalogue_install_dirs, [
        Path.join(tmp, "catalogues")
      ])

      :ok
    end

    test "the juror's order still carries the verdict and its rule" do
      juror = judge_order([brief_verdict("scoper", @notes)], [], "mobile/app")

      assert Fleet.Workflow.BriefTemplate.path("gate-brief-deliverable", "mobile/app") =~
               "catalogues/mobile"

      assert juror =~ "GABARIT-MOBILE sans emplacement."
      refute juror =~ @criterion
      assert juror =~ "## Verdict du juge de brief — il peut amender tes critères"
      assert juror =~ "compte comme un **amendement des critères**"
      assert handed_verdict(juror) =~ "la constante `@buffer 512` du brief est fausse"
    end
  end

  describe "the PR judges' prompts say the same rule" do
    # The prompts as the pods receive them: the fleet catalogue's generated drafts (composed from
    # `sp_blocks/` by `mix lcars.sp.gen`) and web-demo's hand-written one.
    @prompts [
      {"qualifier", "priv/catalogue/sp_builder/sp_drafts/agent-qualifier-base.md"},
      {"reviewer", "priv/catalogue/sp_builder/sp_drafts/agent-reviewer-base.md"},
      {"code-reviewer", "../catalogues/web-demo/sp_builder/sp_drafts/agent-code-reviewer-base.md"}
    ]

    @heading ~r/^### Le verdict du (juge de brief|relecteur de spec)$/m
    @set_aside ~r/l'a\s+écartée \((sa note|son résumé) le dit\) et que la source lui donne/
    @surplus ~r/\*\*ce qui est de trop\*\*.*est un signal, \*\*pas une dispense/s

    for {role, path} <- @prompts do
      @path path
      test "#{role}'s prompt" do
        prompt = File.read!(Path.expand(@path, File.cwd!()))
        [_, section] = String.split(prompt, @heading, parts: 2)

        assert section =~ "« Verdict du juge de brief »"
        assert section =~ "une correction **vérifiée contre la source**"
        assert section =~ "compte comme un **amendement des critères**"
        assert section =~ "une correction que la source **dément** n'amende rien"
        assert section =~ @set_aside
        assert section =~ "ce n'est **pas un motif de refus**"
        assert section =~ @surplus
      end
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
