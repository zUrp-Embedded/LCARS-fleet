defmodule Fleet.Pilot.BriefBuilderTest do
  @moduledoc """
  Checks brief rendering, pinned mount metadata and read-error handling.
  Deliverable judges distinguish missing content from failed criterion or predecessor
  reads; rework orders instead expose missing feedback in their text and logs.
  These tests inspect orders and metadata, not pod behavior or physical mounts.
  """
  use ExUnit.Case, async: true

  alias Fleet.Pilot.BriefBuilder
  alias Fleet.Workflow.BriefArtifact

  # Configurable predecessor and criterion reads; unexpected calls are not simulated.
  defmodule StubForge do
    def get_predecessor_result(_repo, _n, opts),
      do: Keyword.get(opts, :_pred, {:ok, %{"livrable" => "diff stub"}})

    def get_issue(_repo, _n, opts),
      do: Keyword.get(opts, :_issue, {:ok, %{"body" => "CRITÈRE-XYZ"}})
  end

  # Absent judge_target selects deliverable judgment.
  defp judge_profile do
    %Fleet.CapProfile{
      kind: "CapabilityProfile",
      metadata: %{"name" => "reviewer"},
      spec: %{"brief_kind" => "judge"}
    }
  end

  # Text-focused assertions discard the mount; build4 and dispatcher tests retain and check it.
  defp build(forge_opts, opts \\ []) do
    case BriefBuilder.build_brief(
           judge_profile(),
           "reviewer",
           %BriefBuilder.Access{
             forge: StubForge,
             repo: "acme/widget",
             forge_opts: forge_opts
           },
           42,
           %{},
           {"pipe", "review"},
           %{},
           opts
         ) do
      {:ok, brief, kind, _mount} -> {:ok, brief, kind}
      other -> other
    end
  end

  # Keep mount metadata to identify the pinned document, which order text no longer cites.
  defp build4(forge_opts, opts) do
    BriefBuilder.build_brief(
      judge_profile(),
      "reviewer",
      %BriefBuilder.Access{
        forge: StubForge,
        repo: "acme/widget",
        forge_opts: forge_opts
      },
      42,
      %{},
      {"pipe", "review"},
      %{},
      opts
    )
  end

  describe "build_brief — the CI fact rides into the judge brief (porte CI)" do
    test "a measured green CI is HANDED to the judge, with the boundary of what it means" do
      assert {:ok, brief, "judge"} =
               build([], ci_fact: %{state: :success, sha: "cafebabe1234567890"})

      # Assert the supplied CI fact without rereading the forge.
      assert brief =~ "cafebabe"

      assert brief =~ "PROUVE"
    end

    test "no CI fact (card on `ci: ignore`) → NOTHING is said, rather than 'CI: unknown'" do
      assert {:ok, brief, "judge"} = build([])
      refute brief =~ "CI VERTE"
    end

    test "a non-success fact never reaches the judge — the gate does not summon on those" do
      assert {:ok, brief, "judge"} = build([], ci_fact: %{state: :failure, sha: "deadbeef00"})
      refute brief =~ "deadbeef"
    end

    test "6-140 : le brief NOMME ce qui a tourne, et ne dit plus qu'une preuve a ete executee" do
      # A named CI context reports execution without claiming that a meaningful proof ran.
      assert {:ok, brief, "judge"} =
               build([],
                 ci_fact: %{
                   state: :success,
                   sha: "cafebabe1234567890",
                   contexts: ["CI / no-harness-yet (pull_request)"]
                 }
               )

      refute brief =~ "EXECUTE la preuve"
      assert brief =~ "CI / no-harness-yet (pull_request)"

      assert brief =~ "EST une constatation"
    end

    test "6-140 : des contextes illisibles se DISENT, ils ne se fabriquent pas" do
      # Empty contexts must not imply that named checks were verified.
      assert {:ok, brief, "judge"} =
               build([], ci_fact: %{state: :success, sha: "cafebabe1234567890", contexts: []})

      assert brief =~ "n'ont pas pu etre lus"
      refute brief =~ "Ce qui a tourne, exactement"
    end
  end

  describe "build_brief — deliverable-judge, criterion read (F-C083)" do
    test "get_issue OK → {:ok, brief, \"judge\"} that CARRIES the criterion (defused by GateBrief)" do
      assert {:ok, brief, "judge"} = build(_issue: {:ok, %{"body" => "CRITÈRE-XYZ"}})
      assert is_binary(brief)

      assert brief =~ "CRITÈRE-XYZ"

      # Presence alone is insufficient: the do-not-execute framing must precede the criterion.
      assert brief =~ "DO NOT execute",
             "le critere est rendu BRUT : rien ne dit au juge que c'est du CONTEXTE"

      [avant, _apres] = String.split(brief, "CRITÈRE-XYZ", parts: 2)

      assert avant =~ "DO NOT execute",
             "la mention de desamorcage ne PRECEDE pas le critere — elle ne le couvre donc pas"
    end

    test "get_issue READ-ERROR → {:error, {:criterion_unavailable, reason}} (NEVER a criterion-less judge)" do
      assert {:error, {:criterion_unavailable, :boom}} = build(_issue: {:error, :boom})
    end

    test "genuinely absent issue body (get_issue OK, body nil) → {:ok, brief, kind}: absence ≠ read-error" do
      assert {:ok, _brief, "judge"} = build(_issue: {:ok, %{"number" => 42}})
    end

    @tag :tmp_dir
    test "the judge's criterion is the CRITERIA doc, not the brief, when both are pointed",
         %{tmp_dir: tmp} do
      # Distinct documents expose selecting the producer's procedure instead of judging criteria.
      work_dir = Path.join(tmp, "widget")
      File.mkdir_p!(Path.join(work_dir, "briefs"))
      File.mkdir_p!(Path.join(work_dir, "gate-briefs"))
      {_, 0} = System.cmd("git", ["init", "-q"], cd: work_dir)
      {_, 0} = System.cmd("git", ["-C", work_dir, "config", "user.email", "h@l"])
      {_, 0} = System.cmd("git", ["-C", work_dir, "config", "user.name", "H"])
      File.write!(Path.join([work_dir, "briefs", "issue-42-engineer.md"]), "PROCEDURAL-BRIEF")

      File.write!(
        Path.join([work_dir, "gate-briefs", "issue-42-reviewer.md"]),
        "ATTENDU-CRITERIA"
      )

      {_, 0} = System.cmd("git", ["-C", work_dir, "add", "."])
      {_, 0} = System.cmd("git", ["-C", work_dir, "commit", "-q", "-m", "docs"])
      {sha, 0} = System.cmd("git", ["-C", work_dir, "rev-parse", "HEAD"])
      sha = String.trim(sha)

      body =
        "résumé\n\n" <>
          Fleet.Layout.brief_pointer_line("briefs/issue-42-engineer.md", sha, "acme/widget") <>
          "\n" <>
          Fleet.Layout.criteria_pointer_line(
            "gate-briefs/issue-42-reviewer.md",
            sha,
            "acme/widget"
          )

      assert {:ok, brief, "judge", mount} =
               build4([_issue: {:ok, %{"body" => body}}], ops_root: tmp)

      # The selected source is observable in mount metadata; text only names the mounted file.
      assert brief =~ "~/issues/criteria.md"
      assert mount.ref == "gate-briefs/issue-42-reviewer.md"

      # Runtime metadata carries the pin; the order must not ask the agent to relay it.
      refute brief =~ "gate-briefs/issue-42-reviewer.md"
      refute brief =~ "briefs/issue-42-engineer.md"
      refute brief =~ sha

      refute brief =~ "ATTENDU-CRITERIA"
      refute brief =~ "PROCEDURAL-BRIEF"
    end

    @tag :tmp_dir
    test "no criteria pointer → the judge falls back to the brief (no regression)",
         %{tmp_dir: tmp} do
      work_dir = Path.join(tmp, "widget")
      File.mkdir_p!(Path.join(work_dir, "briefs"))
      {_, 0} = System.cmd("git", ["init", "-q"], cd: work_dir)
      {_, 0} = System.cmd("git", ["-C", work_dir, "config", "user.email", "h@l"])
      {_, 0} = System.cmd("git", ["-C", work_dir, "config", "user.name", "H"])
      File.write!(Path.join([work_dir, "briefs", "issue-42-engineer.md"]), "BRIEF-ONLY-CRITERION")
      {_, 0} = System.cmd("git", ["-C", work_dir, "add", "."])
      {_, 0} = System.cmd("git", ["-C", work_dir, "commit", "-q", "-m", "brief"])
      {sha, 0} = System.cmd("git", ["-C", work_dir, "rev-parse", "HEAD"])

      body =
        "résumé\n\n" <>
          Fleet.Layout.brief_pointer_line(
            "briefs/issue-42-engineer.md",
            String.trim(sha),
            "acme/widget"
          )

      assert {:ok, brief, "judge", mount} =
               build4([_issue: {:ok, %{"body" => body}}], ops_root: tmp)

      # Fallback changes the source to Brief but keeps the judge's filename criteria.md.
      assert brief =~ "~/issues/criteria.md"
      assert mount.ref == "briefs/issue-42-engineer.md"
      assert mount.filename == "criteria.md"
      refute brief =~ "briefs/issue-42-engineer.md"
      refute brief =~ "BRIEF-ONLY-CRITERION"
    end

    @tag :tmp_dir
    test "build_brief SURFACES the mandate mount (4th element) — what every dispatch path materializes",
         %{tmp_dir: tmp} do
      # Returning the referenced source lets dispatch pass :mandate to the spawner.
      # This test checks metadata; it does not prove that every caller materializes it.
      work_dir = Path.join(tmp, "widget")
      File.mkdir_p!(Path.join(work_dir, "gate-briefs"))
      {_, 0} = System.cmd("git", ["init", "-q"], cd: work_dir)
      {_, 0} = System.cmd("git", ["-C", work_dir, "config", "user.email", "h@l"])
      {_, 0} = System.cmd("git", ["-C", work_dir, "config", "user.name", "H"])
      File.write!(Path.join([work_dir, "gate-briefs", "issue-42-reviewer.md"]), "L'ATTENDU")
      {_, 0} = System.cmd("git", ["-C", work_dir, "add", "."])
      {_, 0} = System.cmd("git", ["-C", work_dir, "commit", "-q", "-m", "criteria"])
      {sha, 0} = System.cmd("git", ["-C", work_dir, "rev-parse", "HEAD"])
      sha = String.trim(sha)

      body =
        "résumé\n\n" <>
          Fleet.Layout.criteria_pointer_line(
            "gate-briefs/issue-42-reviewer.md",
            sha,
            "acme/widget"
          )

      assert {:ok, _brief, "judge", mount} =
               BriefBuilder.build_brief(
                 judge_profile(),
                 "reviewer",
                 %BriefBuilder.Access{
                   forge: StubForge,
                   repo: "acme/widget",
                   forge_opts: [_issue: {:ok, %{"body" => body}}]
                 },
                 42,
                 %{},
                 {"pipe", "review"},
                 %{},
                 ops_root: tmp
               )

      assert %{ref: "gate-briefs/issue-42-reviewer.md", sha: ^sha, ops_path: ops_path} = mount
      assert String.ends_with?(ops_path, "/widget")
    end
  end

  describe "build_brief — deliverable-judge, PREDECESSOR read (F-C083, l'autre moitié)" do
    # A failed predecessor read must not silently substitute branch code for the intended payload.
    test "prédécesseur PRÉSENT → le payload est le livrable jugé" do
      assert {:ok, brief, "judge"} = build(_pred: {:ok, %{"livrable" => "PAYLOAD-XYZ"}})
      assert brief =~ "PAYLOAD-XYZ"
      refute brief =~ "git-native"
    end

    test "AUCUN prédécesseur (`:none`) → git-native : le CODE est le livrable, et c'est légitime" do
      assert {:ok, brief, "judge"} = build(_pred: :none)
      assert brief =~ "git-native"
    end

    test "prédécesseur VIDE (`{:ok, %{}}`) → git-native aussi : vide ≠ erreur" do
      assert {:ok, brief, "judge"} = build(_pred: {:ok, %{}})
      assert brief =~ "git-native"
    end

    test "READ-ERROR sur le prédécesseur → fail-closed, JAMAIS un juge sur la mauvaise matière" do
      assert {:error, {:criterion_unavailable, {:predecessor, :boom}}} =
               build(_pred: {:error, :boom})
    end
  end

  describe "rework brief — le feedback de review NON LU ne se tait pas" do
    defmodule ReworkForge do
      def change_request_feedback(_repo, _pr, opts), do: Keyword.get(opts, :_fb, {:ok, []})

      # Default successful CI leaves the fallback section empty.
      def get_pull(_repo, _pr, opts),
        do: Keyword.get(opts, :_pull, {:ok, %{"head" => %{"sha" => "deadbeef"}}})

      def commit_ci_state(_repo, _sha, opts), do: Keyword.get(opts, :_ci, {:ok, :success})

      def commit_ci_failures(_repo, _sha, opts), do: Keyword.get(opts, :_reds, {:ok, []})
    end

    defp rework(forge_opts),
      do:
        BriefBuilder.rework_brief(
          "engineer",
          ReworkForge,
          "acme/widget",
          7,
          forge_opts,
          nil,
          []
        )

    defp rework_with(forge_opts, opts),
      do:
        BriefBuilder.rework_brief(
          "engineer",
          ReworkForge,
          "acme/widget",
          7,
          forge_opts,
          nil,
          opts
        )

    @ref "verdicts/issue-42-qualifier.md"

    defp ops_with_verdict(tmp, text, ref \\ @ref) do
      work_dir = Path.join(tmp, "widget")
      File.mkdir_p!(Path.join(work_dir, Path.dirname(ref)))
      {_, 0} = System.cmd("git", ["init", "-q"], cd: work_dir)
      {_, 0} = System.cmd("git", ["-C", work_dir, "config", "user.email", "h@l"])
      {_, 0} = System.cmd("git", ["-C", work_dir, "config", "user.name", "H"])
      File.write!(Path.join(work_dir, ref), text)
      {_, 0} = System.cmd("git", ["-C", work_dir, "add", "."])
      {_, 0} = System.cmd("git", ["-C", work_dir, "commit", "-q", "-m", "verdict"])
      {sha, 0} = System.cmd("git", ["-C", work_dir, "rev-parse", "HEAD"])
      String.trim(sha)
    end

    defp verdict_text(tag),
      do: Enum.map_join(1..40, "\n", &"#{tag}-L#{&1}") <> "\nLA-DEMANDE-PRÉCISE-#{tag}"

    # The review exactly as the completer posts it: the writer's own output, then the findings.
    defp posted_review(prose, sha, ref \\ @ref) do
      Fleet.Workflow.Pinning.render(prose,
        work_dir: "/unused",
        ref: ref,
        kind: "Verdict",
        repo: "acme/widget",
        commit_fun: fn _, _, _, _ -> {:ok, sha, :pushed} end
      ) <> Fleet.FindingsWire.render(%{"findings" => [%{"id" => "F-1"}]})
    end

    defp rework_reading(body, tmp),
      do:
        rework_with([_fb: {:ok, [%{"login" => "qualifier-bot", "body" => body}]}], ops_root: tmp)

    # beta, 2026-10-11 : l'engineer recevait 8 lignes et « 39 lignes de plus dans le doc cité », un
    # doc dans ops qu'il ne monte pas. Comme le brief épinglé devient `~/issues/brief.md`, le verdict
    # épinglé devient son texte ARCHIVÉ à son commit.
    @tag :tmp_dir
    test "verdict épinglé → le brief porte le texte ARCHIVÉ à son commit, findings compris",
         %{tmp_dir: tmp} do
      sha = ops_with_verdict(tmp, verdict_text("A"))
      brief = rework_reading(posted_review(verdict_text("A"), sha), tmp)

      assert brief =~ "LA-DEMANDE-PRÉCISE-A"
      assert brief =~ "Verdict archivé (`#{@ref}` @ `#{String.slice(sha, 0, 12)}`)"
      refute brief =~ "APRÈS le juge"
      assert brief =~ Fleet.FindingsWire.marker()
      assert brief =~ "F-1"
    end

    @tag :tmp_dir
    test "une review écrite sur la forge après le juge → l'archive, ET le texte de la forge, nommé",
         %{tmp_dir: tmp} do
      sha = ops_with_verdict(tmp, verdict_text("A"))
      brief = rework_reading(posted_review(verdict_text("A") <> "\nAJOUT-HUMAIN", sha), tmp)

      assert brief =~ "LA-DEMANDE-PRÉCISE-A"
      assert brief =~ "APRÈS le juge"
      assert brief =~ "AJOUT-HUMAIN"
    end

    # Avant ce correctif, la surface n'était que 8 lignes : l'archive est tout le verdict, et la
    # coupe n'est pas « une édition ».
    @tag :tmp_dir
    test "un verdict posté COUPÉ (ancienne forme) → le texte archivé entier", %{tmp_dir: tmp} do
      sha = ops_with_verdict(tmp, verdict_text("A"))

      cut =
        "A-L1\nA-L2\n\n_(39 lignes de plus dans le doc cité)_\n\n" <>
          "Ce qui précède est un résumé, pas le verdict. Ce qui fait foi est le doc ci-dessous, à ce " <>
          "commit exact — éditer ce résumé ne le change pas.\n\n" <>
          Fleet.Layout.pointer_line("Verdict", @ref, sha, "acme/widget") <> "\n"

      brief = rework_reading(cut, tmp)

      assert brief =~ "LA-DEMANDE-PRÉCISE-A"
      refute brief =~ "APRÈS le juge"
    end

    # Le juge cite le pointeur de la ronde précédente dans sa prose : c'est SA citation, la dernière,
    # qui est lue — pas la première ligne qui en a la forme.
    @tag :tmp_dir
    test "un pointeur cité DANS la prose n'est pas lu : seule la citation du système l'est",
         %{tmp_dir: tmp} do
      old = ops_with_verdict(tmp, verdict_text("ANCIEN"), "verdicts/issue-41-qualifier.md")
      sha = ops_with_verdict(tmp, verdict_text("A"))

      prose =
        Fleet.Layout.pointer_line("Verdict", "verdicts/issue-41-qualifier.md", old, "acme/widget") <>
          "\n" <> verdict_text("A")

      brief = rework_reading(posted_review(prose, sha), tmp)

      assert brief =~ "LA-DEMANDE-PRÉCISE-A"
      refute brief =~ "LA-DEMANDE-PRÉCISE-ANCIEN"
    end

    # Le corps d'une review est du texte de forge : un pointeur sans la citation du système autour
    # est une adresse, pas une permission.
    @tag :tmp_dir
    test "une review humaine qui recopie la ligne Verdict → lue telle quelle, rien n'est remplacé",
         %{tmp_dir: tmp} do
      sha = ops_with_verdict(tmp, verdict_text("A"))
      body = "MON-AVIS\n" <> Fleet.Layout.pointer_line("Verdict", @ref, sha, "acme/widget")

      brief = rework_reading(body, tmp)

      assert brief =~ "MON-AVIS"
      refute brief =~ "Verdict archivé"
    end

    @tag :tmp_dir
    test "un pointeur Verdict hors de `verdicts/` n'est PAS lu (un brief, un gate-verdict)",
         %{tmp_dir: tmp} do
      for ref <- ["briefs/issue-42-engineer.md", "gate-verdicts/issue-42-qualifier.md"] do
        sha = ops_with_verdict(tmp, verdict_text("A"), ref)
        brief = rework_reading(posted_review(verdict_text("A") <> "\nCOPIE-FORGE", sha, ref), tmp)

        assert brief =~ "COPIE-FORGE"
        refute brief =~ "Verdict archivé"
      end
    end

    @tag :tmp_dir
    test "archive qui ne répond pas (commit absent) → la copie de la forge, jamais un trou",
         %{tmp_dir: tmp} do
      _ = ops_with_verdict(tmp, "ARCHIVÉ")
      body = posted_review(verdict_text("FORGE"), String.duplicate("b", 40))

      brief = rework_reading(body, tmp)

      assert brief =~ "LA-DEMANDE-PRÉCISE-FORGE"
      refute brief =~ "Verdict archivé"
    end

    # `Fleet.FindingsWire` lit le DERNIER bloc : une prose qui cite le marqueur reste de la prose.
    @tag :tmp_dir
    test "une prose qui contient le marqueur de findings ne déplace pas la coupure",
         %{tmp_dir: tmp} do
      prose =
        verdict_text("A") <> "\n\n<details>\n<summary>" <> Fleet.FindingsWire.marker() <> " cité"

      sha = ops_with_verdict(tmp, prose)
      brief = rework_reading(posted_review(prose, sha), tmp)

      assert brief =~ "Verdict archivé"
      refute brief =~ "APRÈS le juge"
      assert brief =~ "F-1"
    end

    test "feedback PRÉSENT → les reviews sont dans le brief, nommées par leur auteur" do
      brief = rework(_fb: {:ok, [%{"login" => "reviewer-bot", "body" => "REVOIR-LE-NOMMAGE"}]})

      assert brief =~ "## Feedback de review à traiter (REQUEST_CHANGES)"
      assert brief =~ "reviewer-bot"
      assert brief =~ "REVOIR-LE-NOMMAGE"
    end

    test "AUCUN feedback + CI VERTE → silence : il n'y a rien à dire, et le dire serait du bruit" do
      brief = rework(_fb: {:ok, []}, _ci: {:ok, :success})

      # The order's header names the (unknown) motive; distinguish cases by section headings.
      refute brief =~ "## Feedback de review"
      refute brief =~ "## CI ROUGE"
      refute brief =~ "## Raison du rework — NON LUE"
    end

    test "CI ROUGE : les contextes en ECHEC sont NOMMES, et eux seuls" do
      # Names supplied failing contexts; this fixture does not test forge-side filtering.
      brief =
        rework(
          _fb: {:ok, []},
          _ci: {:ok, :failure},
          _reds:
            {:ok,
             [
               %{
                 context: "CI / test (pull_request)",
                 description: "checkout failed",
                 target_url: "http://forge/run/7"
               }
             ]}
        )

      assert brief =~ "Contexte(s) en ÉCHEC"
      assert brief =~ "CI / test (pull_request)"
      assert brief =~ "checkout failed"
      assert brief =~ "http://forge/run/7"
      assert brief =~ ".gitea/workflows/"
    end

    test "CI ROUGE : aucun contexte nommable → le brief ne nomme personne, il ne s'invente rien" do
      brief = rework(_fb: {:ok, []}, _ci: {:ok, :failure}, _reds: {:ok, []})

      assert brief =~ "## CI ROUGE"
      refute brief =~ "Contexte(s) en ÉCHEC"
      refute brief =~ "n'ont pas pu être lus"
    end

    test "CI ROUGE : contextes ILLISIBLES → le rouge est dit, et l'ignorance aussi" do
      brief = rework(_fb: {:ok, []}, _ci: {:ok, :failure}, _reds: {:error, :boom})

      assert brief =~ "## CI ROUGE"
      assert brief =~ "n'ont pas pu être lus"
      refute brief =~ "Contexte(s) en ÉCHEC"
    end

    test "AUCUN feedback + CI ROUGE → le brief DIT que c'est la CI (plus de rework aveugle)" do
      # No review feedback can still mean rework for failed CI.
      brief = rework(_fb: {:ok, []}, _ci: {:ok, :failure})

      assert brief =~ "## CI ROUGE"
      assert brief =~ "checkout"
      refute brief =~ "## Feedback de review à traiter"
      # The failure section supplies CI facts directly; pods cannot query the Actions page.
      refute brief =~ "onglet Actions"
    end

    test "AUCUN feedback + état CI ILLISIBLE → on TRACE et le brief le dit, jamais un ordre muet" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          brief = rework(_fb: {:ok, []}, _ci: {:error, :timeout})

          assert brief =~ "## Raison du rework — NON LUE"
          assert brief =~ "onglet Actions"
          refute brief =~ "## CI ROUGE"
        end)

      assert log =~ "rework CI state UNREADABLE"
      assert log =~ "timeout"
    end

    test "READ-ERROR → le brief DIT que les reviews n'ont pas été lues, sans en affirmer une" do
      # Read failure degrades rework with a visible warning; it does not defer as judging errors do.
      # A plain rework also comes from a red CI: an unread forge proves no review (als-app #318).
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          brief = rework(_fb: {:error, :timeout})

          assert brief =~ "## Feedback de review — NON LU"
          assert brief =~ "Ne suppose pas qu'il n'y avait rien à traiter"
          refute brief =~ "Elles EXISTENT"
          refute brief =~ "## Feedback de review à traiter"
        end)

      # Keep the facade log prefix stable.
      assert log =~ "StepDispatcher: rework feedback UNREADABLE"
      assert log =~ "timeout"
    end
  end

  describe "brief pointer (E4) — the ticket points at a ops-authored doc" do
    @moduletag :tmp_dir

    defp worker_profile do
      %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "engineer"},
        spec: %{"brief_kind" => "worker"}
      }
    end

    defp build_worker(issue, opts) do
      case BriefBuilder.build_brief(
             worker_profile(),
             "engineer",
             %BriefBuilder.Access{
               forge: StubForge,
               repo: "acme/widget",
               forge_opts: []
             },
             42,
             issue,
             {"pipe", "build"},
             %{},
             opts
           ) do
        {:ok, brief, kind, _mount} -> {:ok, brief, kind}
        other -> other
      end
    end

    defp authored_workops(tmp) do
      work_dir = Path.join(tmp, "widget")
      File.mkdir_p!(work_dir)
      {_, 0} = System.cmd("git", ["init", "-q"], cd: work_dir)

      {:ok, %{ref: ref, sha: sha}} =
        BriefArtifact.commit(work_dir, "LE DOC COMPLET.\n", name_hint: "my-slug")

      {ref, sha}
    end

    test "pointer ticket → the PINNED doc becomes the brief (worker order carries the doc, not the pointer)",
         %{tmp_dir: tmp} do
      {ref, sha} = authored_workops(tmp)
      body = "Résumé.\n\n---\n" <> Fleet.Layout.brief_pointer_trailer(ref, sha, "acme/widget")

      assert {:ok, brief, "worker"} =
               build_worker(%{"number" => 42, "body" => body}, ops_root: tmp)

      assert brief =~ "~/issues/brief.md"
      refute brief =~ "LE DOC COMPLET."
      refute brief =~ "Brief: #{ref}"

      # No full or abbreviated pin in the order; runtime metadata owns provenance.
      refute brief =~ sha
      refute brief =~ String.slice(sha, 0, 7)
      refute brief =~ "Source du brief"
    end

    test "unresolvable pointer (wrong sha) → DEFER via the criterion rail, never a guessed brief",
         %{tmp_dir: tmp} do
      {ref, _sha} = authored_workops(tmp)

      body =
        "Résumé.\n\n---\n" <>
          Fleet.Layout.brief_pointer_trailer(ref, String.duplicate("0", 40), "acme/widget")

      assert {:error, {:criterion_unavailable, {:brief_pointer, _}}} =
               build_worker(%{"number" => 42, "body" => body}, ops_root: tmp)
    end

    test "no pointer → inline body IS the brief (both channels honest, same downstream)", %{
      tmp_dir: tmp
    } do
      assert {:ok, brief, "worker"} =
               build_worker(%{"number" => 42, "body" => "inline brief"}, ops_root: tmp)

      assert brief =~ "inline brief"

      refute brief =~ "Source du brief"
    end
  end

  describe "deliverable-judge criterion — the gate-brief points at it, and cites no pin" do
    @describetag :tmp_dir

    defp authored_criterion(tmp) do
      work_dir = Path.join(tmp, "widget")
      File.mkdir_p!(work_dir)
      {_, 0} = System.cmd("git", ["init", "-q"], cd: work_dir)

      {:ok, %{ref: ref, sha: sha}} =
        BriefArtifact.commit(work_dir, "LE CRITÈRE COMPLET.\n", name_hint: "crit")

      {ref, sha}
    end

    test "pointer ticket → the judge gets a PURE POINTER, no pin cited (the runtime engraves it)",
         %{
           tmp_dir: tmp
         } do
      {ref, sha} = authored_criterion(tmp)
      body = "Résumé.\n\n---\n" <> Fleet.Layout.brief_pointer_trailer(ref, sha, "acme/widget")

      assert {:ok, brief, "judge", mount} =
               build4([_issue: {:ok, %{"body" => body}}], ops_root: tmp)

      # The order names a mount, without embedding its content; this test does not materialize it.
      assert brief =~ "~/issues/criteria.md"
      refute brief =~ "LE CRITÈRE COMPLET."

      # Pin stays in mount metadata, not in instructions for the judge to repeat.
      refute brief =~ "#{ref}"
      refute brief =~ String.slice(sha, 0, 7)
      assert %{ref: ^ref, sha: ^sha} = mount

      # Naming the ops environment variable would reintroduce dependence on an ops mount.
      refute brief =~ "LCARS_PROJECT_OPS"
    end

    test "the criterion says read-and-evaluate — defused means do-not-execute, not do-not-read",
         %{tmp_dir: tmp} do
      {ref, sha} = authored_criterion(tmp)
      body = "Résumé.\n\n---\n" <> Fleet.Layout.brief_pointer_trailer(ref, sha, "acme/widget")

      assert {:ok, brief, "judge"} =
               build([_issue: {:ok, %{"body" => body}}], ops_root: tmp)

      # Do-not-execute must coexist with read-and-evaluate; it must not discourage reading the criterion.
      assert brief =~ "DO NOT execute"
      assert brief =~ "ne l'exécute pas"
      assert brief =~ "lis-le"
    end

    test "INVERSE TWIN — an inline brief is still embedded: there is nothing to point at", %{
      tmp_dir: tmp
    } do
      assert {:ok, brief, "judge"} =
               build([_issue: {:ok, %{"body" => "CRITÈRE INLINE."}}], ops_root: tmp)

      assert brief =~ "CRITÈRE INLINE."
      refute brief =~ "LCARS_PROJECT_OPS"
    end
  end

  # als-app #318 (PR #327), 2026-11-15: an exception pass, with no review on the PR, was framed
  # as « une review REQUEST_CHANGES a été déposée » and its summary told to answer it point by point.
  describe "rework order — speaks of a review only when one is in force" do
    @forge Fleet.Pilot.BriefBuilderTest.ReworkForge
    @review {:ok, [%{"login" => "qualifier-bot", "body" => "RENOMME-LE-MODULE"}]}
    @ghost ["a été déposée", "point par point", "chaque point de la revue", "Elles EXISTENT"]

    # The four routes of a resumption without a review, each with the motive it must name: its
    # template's header, and the summary voice of the floor.
    @routes [:ci, :architect, :conflict, :exception]

    defp route_opts(:ci), do: []
    defp route_opts(:architect), do: [arch_instruction: "Retire le cache."]
    defp route_opts(:conflict), do: [conflict: :producer, base_branch: "main"]
    defp route_opts(:exception), do: [conflict: :exception, base_branch: "main"]

    defp header(:ci), do: "Reprise sur CI rouge"
    defp header(:architect), do: "Reprise sur consigne de l'architecte"
    defp header(:conflict), do: "Reprise sur conflit de merge"
    defp header(:exception), do: "Passe d'exception sur la PR #7"

    defp voice(:ci), do: "ce qui rendait la CI rouge"
    defp voice(:architect), do: "ce que tu as fait de la consigne de l'architecte"
    defp voice(:conflict), do: "comment tu as résolu le conflit de merge"
    defp voice(:exception), do: "comment tu as composé les deux apports"

    defp order(fb, route, ci \\ {:ok, :failure}) do
      forge_opts = [_fb: fb, _ci: ci]
      BriefBuilder.rework_brief("chief", @forge, "acme/widget", 7, forge_opts, nil, route)
    end

    test "no review in force → no review is announced, and the summary answers none" do
      for motive <- @routes do
        brief = order({:ok, []}, route_opts(motive))

        for ghost <- @ghost do
          refute brief =~ ghost, "#{motive} : « #{ghost} » sans review en vigueur"
        end

        assert brief =~ "# Ordre de reprise — chief — PR #7", "#{motive} : en-tête"
        assert brief =~ header(motive), "#{motive} : le motif réel n'est pas nommé en tête"
        assert brief =~ voice(motive), "#{motive} : la consigne du summary ne nomme pas le motif"
      end
    end

    test "a review in force → the order announces it and the summary answers it point by point" do
      for motive <- @routes do
        brief = order(@review, route_opts(motive))

        assert brief =~ "une review REQUEST_CHANGES a été déposée", "#{motive} : revue tue"
        assert brief =~ "## Feedback de review à traiter (REQUEST_CHANGES)"
        assert brief =~ "RENOMME-LE-MODULE"
        assert brief =~ "Ton `summary` répond à la review point par point"
        assert brief =~ "comment tu as répondu à chaque point de la revue"
        refute brief =~ header(motive), "#{motive} : l'en-tête d'une reprise sans revue"
      end
    end

    test "no review and no red CI → the motive is said to be unknown, never a review" do
      brief = order({:ok, []}, [], {:ok, :success})

      for ghost <- @ghost, do: refute(brief =~ ghost)
      assert brief =~ "Le runtime n'a pas pu en nommer le motif"
      assert brief =~ "sans répondre à une revue que tu n'as pas lue"
    end

    test "reviews unreadable → no route claims a review exists; a route with a motive keeps it" do
      ExUnit.CaptureLog.capture_log(fn ->
        for motive <- tl(@routes) do
          brief = order({:error, :timeout}, route_opts(motive))

          for ghost <- @ghost do
            refute brief =~ ghost, "#{motive} : « #{ghost} » sur une lecture en erreur"
          end

          assert brief =~ "## Reviews de la PR — NON LUES"
          assert brief =~ header(motive)
          assert brief =~ voice(motive)
        end

        plain = order({:error, :timeout}, [])
        for ghost <- @ghost, do: refute(plain =~ ghost)
        assert plain =~ "## Feedback de review — NON LU"
        assert plain =~ "le runtime ne sait pas si une review t'attend"
      end)
    end

    test "every motive's template ships in the system catalogue (any project's order renders)" do
      for motive <- [:conflict, :exception, :architect, :ci, :unknown] do
        path = Fleet.Workflow.BriefTemplate.path("work-order-rework-#{motive}", "acme/widget")
        assert String.starts_with?(path, Fleet.Catalogue.system_root()), path
        assert File.regular?(path), path
      end
    end
  end

  describe "conflict rework brief — one mechanic, two voices" do
    # An outsider has no original brief to resume; conflict voices must retain this distinction.
    defmodule ConflictForge do
      def change_request_feedback(_repo, _pr, _opts), do: {:ok, []}

      # Successful CI isolates the conflict section.
      def get_pull(_repo, _pr, _opts), do: {:ok, %{"head" => %{"sha" => "deadbeef"}}}
      def commit_ci_state(_repo, _sha, _opts), do: {:ok, :success}
    end

    # Require the actual PR base even though the executable ref is always lcars/base.
    defp conflict_brief(voice, base \\ "main") do
      BriefBuilder.rework_brief("engineer", ConflictForge, "fleet/x", 7, [], nil,
        conflict: voice,
        base_branch: base
      )
    end

    test "the PRODUCER is told its own brief is unchanged (it is resuming approved work)" do
      brief = conflict_brief(:producer)

      assert brief =~ "Ton brief est INCHANGÉ"
      assert brief =~ "l'intention de TON brief"
      refute brief =~ "Passe d'exception"
    end

    test "the OUTSIDER is told it has no brief, and must compose rather than pick a side" do
      # Voice depends on ownership, not whichever role holds the exception capability.
      brief = conflict_brief(:exception)

      assert brief =~ "Passe d'exception"
      assert brief =~ "tu n'as pas de brief à reprendre"
      assert brief =~ "tu ne choisis pas un camp"

      # The outsider must be allowed to return blocked when composition needs an external decision.
      assert brief =~ "blocked"

      refute brief =~ "Ton brief est INCHANGÉ"
      refute brief =~ "TON brief"
    end

    # Single-branch clones may lack origin/<base>. Commands use lcars/base;
    # prose must still identify the actual PR base, including non-code faces.
    test "JG-137+6-135: les DEUX voix visent un ref qui EXISTE, et nomment la vraie base" do
      for voice <- [:producer, :exception] do
        brief = conflict_brief(voice, "workshop")

        assert brief =~ "git merge lcars/base",
               "voix #{voice} : la procedure vise un ref absent du clone d'un pod de review"

        assert brief =~ "workshop",
               "voix #{voice} : la procedure ne nomme plus la base reelle de la PR"

        refute brief =~ "git merge origin/",
               "voix #{voice} : une commande executable vise encore un `origin/<base>` inexistant"
      end
    end

    test "TEMOIN JG-137 — la base SUIT la PR, elle n'a pas juste change de nom" do
      # A second base prevents a constant prose substitution from satisfying the witness.
      assert conflict_brief(:producer, "main") =~ "divergé de `main`"
      assert conflict_brief(:producer, "workshop") =~ "divergé de `workshop`"
    end

    test "no conflict → no section at all (the default path is untouched)" do
      brief = BriefBuilder.rework_brief("engineer", ConflictForge, "fleet/x", 7, [], nil)

      refute brief =~ "Conflit de merge"
      refute brief =~ "Passe d'exception"
      refute brief =~ "Avant ta reprise"
    end

    # cyclops PR #317, 2026-10-23: a REQUEST_CHANGES rework pushed a head without merging main,
    # which had moved 40 minutes before; both judges judged a head already in conflict.
    test "a rework that names its PR's base integrates it first, through a ref the clone has" do
      brief =
        BriefBuilder.rework_brief("engineer", ConflictForge, "fleet/x", 7, [], nil,
          pr_base_branch: "workshop"
        )

      assert brief =~ "Avant ta reprise : intègre `workshop`"
      assert brief =~ "git merge lcars/base"
      refute brief =~ "git merge origin/"
      refute brief =~ "Conflit de merge à résoudre"
    end
  end

  # als-app #318, PR #327, 2026-11-15 : le reviewer avait approuvé avec « conflit trivial, importer
  # les deux », et le chief a résolu le conflit sans l'avoir reçu — un APPROVE n'est pas un
  # REQUEST_CHANGES, rien de lui n'arrivait dans l'ordre.
  describe "conflict passes hand the judges' last verdicts, read in ops" do
    @describetag :tmp_dir

    # `ReworkForge`, plus the PR's reviews as `pull_reviews/3` projects them (oldest first).
    defmodule VerdictsForge do
      def change_request_feedback(_repo, _pr, opts), do: Keyword.get(opts, :_fb, {:ok, []})
      def get_pull(_repo, _pr, _opts), do: {:ok, %{"head" => %{"sha" => "deadbeef"}}}
      def commit_ci_state(_repo, _sha, opts), do: Keyword.get(opts, :_ci, {:ok, :success})
      def commit_ci_failures(_repo, _sha, _opts), do: {:ok, []}

      def pull_reviews(_repo, 7, opts) do
        case Keyword.get(opts, :_reviews, {:ok, []}) do
          :raise -> raise "forge answered nonsense"
          reply -> reply
        end
      end
    end

    @q_ref "verdicts/issue-42-qualifier.md"
    @r_ref "verdicts/issue-42-reviewer.md"
    @trivial "CONFLIT-TRIVIAL-IMPORTER-LES-DEUX"

    defp review(login, state, body, extra \\ %{}) do
      Map.merge(
        %{
          "login" => login,
          "state" => state,
          "body" => body,
          "commit_id" => "abcdef0123456789abcdef0123456789abcdef01",
          "dismissed" => false
        },
        extra
      )
    end

    # Two judges approved, each with a long (hence pinned) verdict; the reviewer's carries the
    # finding on the conflict. The reviewer had refused an earlier head: only its last verdict counts.
    defp two_approvals(tmp, reviewer_forge_suffix \\ "") do
      q_sha = ops_with_verdict(tmp, verdict_text("Q"), @q_ref)
      r_text = verdict_text("R") <> "\n" <> @trivial
      r_sha = ops_with_verdict(tmp, r_text, @r_ref)

      reviews = [
        review("Reviewer-Bot", "REQUEST_CHANGES", "ANCIEN-REFUS-DU-REVIEWER"),
        review("qualifier-bot", "APPROVED", posted_review(verdict_text("Q"), q_sha, @q_ref)),
        review("reviewer-bot", "COMMENT", "UN-SIMPLE-COMMENTAIRE"),
        review(
          "reviewer-bot",
          "APPROVED",
          posted_review(r_text <> reviewer_forge_suffix, r_sha, @r_ref),
          %{"dismissed" => true}
        )
      ]

      {reviews, q_sha, r_sha}
    end

    defp pass(voice, forge_opts, tmp) do
      BriefBuilder.rework_brief(
        "chief",
        VerdictsForge,
        "acme/widget",
        7,
        forge_opts,
        nil,
        conflict: voice,
        base_branch: "main",
        ops_root: tmp
      )
    end

    defp occurrences(text, part), do: length(String.split(text, part)) - 1

    test "critère 1 — the producer's pass carries each judge's last verdict, archived, findings included",
         %{tmp_dir: tmp} do
      {reviews, q_sha, r_sha} = two_approvals(tmp)
      brief = pass(:producer, [_reviews: {:ok, reviews}], tmp)

      assert brief =~ "## Verdicts des juges sur cette PR — pour information"
      assert brief =~ "Verdict archivé (`#{@q_ref}` @ `#{String.slice(q_sha, 0, 12)}`)"
      assert brief =~ "Verdict archivé (`#{@r_ref}` @ `#{String.slice(r_sha, 0, 12)}`)"
      assert brief =~ "LA-DEMANDE-PRÉCISE-Q"
      assert brief =~ @trivial
      assert occurrences(brief, "F-1") == 2
      assert brief =~ "### Verdict de `qualifier-bot` — avis favorable"
      assert brief =~ "### Verdict de `reviewer-bot` — avis favorable"
      # Only the last verdict: neither the earlier refusal nor a comment is one.
      refute brief =~ "ANCIEN-REFUS-DU-REVIEWER"
      refute brief =~ "UN-SIMPLE-COMMENTAIRE"
      assert occurrences(brief, "### Verdict de ") == 2
      # Still the producer's conflict pass, its section first.
      assert brief =~ "Ton brief est INCHANGÉ"

      {conflict_at, _} = :binary.match(brief, "Conflit de merge à résoudre")
      {verdicts_at, _} = :binary.match(brief, "## Verdicts des juges")
      assert conflict_at < verdicts_at
    end

    test "critère 2 — the exception pass carries the same verdicts, without the producer's ticket",
         %{tmp_dir: tmp} do
      {reviews, q_sha, r_sha} = two_approvals(tmp)
      brief = pass(:exception, [_reviews: {:ok, reviews}], tmp)

      assert brief =~ "Passe d'exception"
      assert brief =~ "## Verdicts des juges sur cette PR — pour information"
      assert brief =~ "Verdict archivé (`#{@q_ref}` @ `#{String.slice(q_sha, 0, 12)}`)"
      assert brief =~ "Verdict archivé (`#{@r_ref}` @ `#{String.slice(r_sha, 0, 12)}`)"
      assert brief =~ @trivial
      refute brief =~ "ANCIEN-REFUS-DU-REVIEWER"
    end

    test "critère 3 — a verdict edited on the forge after the judge: the archive, then the forge copy, named",
         %{tmp_dir: tmp} do
      {reviews, _q_sha, r_sha} = two_approvals(tmp, "\nAJOUT-SUR-LA-FORGE")
      brief = pass(:exception, [_reviews: {:ok, reviews}], tmp)

      assert brief =~ "Verdict archivé (`#{@r_ref}` @ `#{String.slice(r_sha, 0, 12)}`)"
      assert brief =~ "APRÈS le juge"
      assert brief =~ "AJOUT-SUR-LA-FORGE"

      {archived_at, _} = :binary.match(brief, @trivial)
      {edited_at, _} = :binary.match(brief, "AJOUT-SUR-LA-FORGE")
      assert archived_at < edited_at
    end

    test "critère 4 — reviews unreadable: one line says so, and the pass is still ordered",
         %{tmp_dir: tmp} do
      for reply <- [{:error, :timeout}, :raise] do
        log =
          ExUnit.CaptureLog.capture_log(fn ->
            brief = pass(:producer, [_reviews: reply], tmp)

            assert brief =~ "## Verdicts des juges sur cette PR — NON LUS"
            assert brief =~ "Conflit de merge à résoudre"
            refute brief =~ "### Verdict de "
          end)

        assert log =~ "PR reviews UNREADABLE"
      end
    end

    test "critère 4 — an archive that does not answer: one line says so, then the forge copy",
         %{tmp_dir: tmp} do
      _ = ops_with_verdict(tmp, "ARCHIVÉ", @q_ref)
      body = posted_review(verdict_text("FORGE"), String.duplicate("b", 40), @q_ref)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          brief =
            pass(:exception, [_reviews: {:ok, [review("qualifier-bot", "APPROVED", body)]}], tmp)

          assert brief =~ "L'archive de ce verdict n'a pas répondu : voici sa copie sur la forge"
          assert brief =~ "LA-DEMANDE-PRÉCISE-FORGE"
          refute brief =~ "Verdict archivé"
        end)

      assert log =~ "archived verdict UNREADABLE"
    end

    # A short verdict is not pinned (`Pinning.render`, ten lines): its forge copy is the verdict.
    test "a short verdict cites no archive: it is handed as posted, nothing is said missing",
         %{tmp_dir: tmp} do
      reviews = [
        review("reviewer-bot", "APPROVED", "OK, " <> @trivial),
        review("qualifier-bot", "APPROVED", "")
      ]

      brief = pass(:producer, [_reviews: {:ok, reviews}], tmp)

      assert brief =~ "OK, " <> @trivial
      assert brief =~ "### Verdict de `qualifier-bot` — avis favorable"
      assert brief =~ "_Verdict sans texte._"
      refute brief =~ "n'a pas répondu"
      refute brief =~ "Verdict archivé"
    end

    # Garde (5a) : passe aussi sans le code. Un REQUEST_CHANGES en vigueur garde son retour.
    test "garde 5a — a REQUEST_CHANGES in force is handed once, by the review feedback",
         %{tmp_dir: tmp} do
      fb = {:ok, [%{"login" => "qualifier-bot", "body" => "RENOMME-LE-MODULE"}]}

      reviews = [
        review("Qualifier-Bot", "REQUEST_CHANGES", "RENOMME-LE-MODULE"),
        review("reviewer-bot", "APPROVED", "OK, " <> @trivial)
      ]

      brief = pass(:producer, [_fb: fb, _reviews: {:ok, reviews}], tmp)

      assert brief =~ "## Feedback de review à traiter (REQUEST_CHANGES)"
      assert occurrences(brief, "RENOMME-LE-MODULE") == 1
      assert brief =~ @trivial

      forge_opts = [_fb: fb, _reviews: {:ok, reviews}]

      plain =
        BriefBuilder.rework_brief("engineer", VerdictsForge, "acme/widget", 7, forge_opts, nil,
          ops_root: tmp
        )

      assert plain =~ "RENOMME-LE-MODULE"
      refute plain =~ "## Verdicts des juges"
      refute plain =~ @trivial
    end

    # Garde (5b) : passe aussi sans le code. Ni la CI rouge ni la consigne de l'architecte ne sont
    # une passe de conflit.
    test "garde 5b — a red-CI or an architect's resumption carries no verdicts section",
         %{tmp_dir: tmp} do
      reviews = {:ok, [review("reviewer-bot", "APPROVED", "OK, " <> @trivial)]}

      for opts <- [[], [arch_instruction: "Retire le cache."]] do
        brief =
          BriefBuilder.rework_brief(
            "engineer",
            VerdictsForge,
            "acme/widget",
            7,
            [_reviews: reviews, _ci: {:ok, :failure}],
            nil,
            [ops_root: tmp] ++ opts
          )

        refute brief =~ "## Verdicts des juges"
        refute brief =~ @trivial
      end
    end

    # Garde (5d) : passe aussi sans le code. Des APPROVE ne font pas une revue à traiter ; les
    # fantômes sont ceux de « rework order — speaks of a review only when one is in force ».
    test "garde 5d — approvals are information: no review to answer is announced",
         %{tmp_dir: tmp} do
      {reviews, _q_sha, _r_sha} = two_approvals(tmp)

      for voice <- [:producer, :exception] do
        brief = pass(voice, [_reviews: {:ok, reviews}], tmp)

        refute brief =~ "## Feedback de review à traiter"

        for ghost <- @ghost do
          refute brief =~ ghost, "#{voice} : « #{ghost} » sur des verdicts favorables"
        end
      end
    end
  end

  describe "brief-judge (scoper) — mounts the brief it judges, cites no pin (transport_brief_v2)" do
    @describetag :tmp_dir

    defp scoper_profile do
      %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "scoper"},
        spec: %{"brief_kind" => "judge"}
      }
    end

    # Scoper mount metadata comes from the entry issue, not a fallback forge fetch.
    defp build_scoper(issue_map, opts) do
      BriefBuilder.build_brief(
        scoper_profile(),
        "scoper",
        %BriefBuilder.Access{
          forge: StubForge,
          repo: "acme/widget",
          forge_opts: []
        },
        42,
        issue_map,
        {"brief-gate", "brief-review"},
        %{"judge_target" => "brief"},
        opts
      )
    end

    test "pointer ticket → the scoper SURFACES a mount and judges a mounted file, no text, no pin",
         %{tmp_dir: tmp} do
      work_dir = Path.join(tmp, "widget")
      File.mkdir_p!(work_dir)
      {_, 0} = System.cmd("git", ["init", "-q"], cd: work_dir)

      {:ok, %{ref: ref, sha: sha}} =
        BriefArtifact.commit(work_dir, "LE BRIEF À JUGER.\n", name_hint: "brf")

      body = "Résumé.\n\n---\n" <> Fleet.Layout.brief_pointer_trailer(ref, sha, "acme/widget")

      assert {:ok, brief, "judge", mount} =
               build_scoper(%{"body" => body}, ops_root: tmp)

      # Check the mount source as well as the absence of inline content and pin citations.
      assert %{ref: ^ref, sha: ^sha, filename: "brief.md"} = mount
      assert brief =~ "~/issues/brief.md"
      refute brief =~ "LE BRIEF À JUGER."
      refute brief =~ "#{ref}"
      refute brief =~ sha
      refute brief =~ String.slice(sha, 0, 7)
    end

    test "inline ticket (no pointer) → the brief IS the thing to judge, embedded, no mount",
         %{tmp_dir: tmp} do
      assert {:ok, brief, "judge", mount} =
               build_scoper(%{"body" => "brief inline à juger"}, ops_root: tmp)

      assert is_nil(mount)
      assert brief =~ "brief inline à juger"
      refute brief =~ "~/issues/brief.md"
    end
  end

  describe "brief-judge (scoper) — receives the criteria the PR juror will judge against (ticket 52)" do
    @describetag :tmp_dir

    alias Fleet.Pilot.BriefReviewCriteria

    defp scoper_order(issue_map, forge_opts, opts) do
      BriefBuilder.build_brief(
        %Fleet.CapProfile{
          kind: "CapabilityProfile",
          metadata: %{"name" => "scoper"},
          spec: %{"brief_kind" => "judge"}
        },
        "scoper",
        %BriefBuilder.Access{forge: StubForge, repo: "acme/widget", forge_opts: forge_opts},
        42,
        issue_map,
        {"brief-gate", "brief-review"},
        %{"judge_target" => "brief"},
        opts
      )
    end

    defp ops_work_dir(tmp) do
      work_dir = Path.join(tmp, "widget")
      File.mkdir_p!(work_dir)
      {_, 0} = System.cmd("git", ["init", "-q"], cd: work_dir)
      work_dir
    end

    defp commit_doc(work_dir, content, opts) do
      {:ok, %{ref: ref, sha: sha}} = BriefArtifact.commit(work_dir, content, opts)
      {ref, sha}
    end

    defp criteria_line({ref, sha}),
      do: Fleet.Layout.criteria_pointer_line(ref, sha, "acme/widget")

    test "a Criteria pointer → the scoper's order quotes the criteria AT THE PINNED COMMIT, as what " <>
           "the PR juror will judge against",
         %{tmp_dir: tmp} do
      work_dir = ops_work_dir(tmp)
      {brief_ref, brief_sha} = commit_doc(work_dir, "LE BRIEF À JUGER.\n", name_hint: "brf")
      crit = [name_hint: "crit", kind: "judge"]
      pinned = commit_doc(work_dir, "1. CRITÈRE-ÉPINGLÉ\n2. la PR le dit\n", crit)

      # A later version of the same document: the juror gets the pinned one, so must the scoper.
      _later = commit_doc(work_dir, "CRITÈRE-POSTÉRIEUR\n", crit)
      trailer = Fleet.Layout.brief_pointer_trailer(brief_ref, brief_sha, "acme/widget")
      body = "Résumé.\n\n" <> criteria_line(pinned) <> "\n" <> trailer

      assert {:ok, order, "judge", mount} = scoper_order(%{"body" => body}, [], ops_root: tmp)

      # The brief stays the mounted file; the criteria ride in the order's text.
      assert %{ref: ^brief_ref, filename: "brief.md"} = mount
      assert order =~ BriefReviewCriteria.heading() <> " — ce contre quoi la livraison sera jugée"
      assert order =~ "contre ce document et contre rien d'autre"
      assert order =~ "> 1. CRITÈRE-ÉPINGLÉ\n> 2. la PR le dit"
      refute order =~ "CRITÈRE-POSTÉRIEUR"

      # Material, not an instruction — and it precedes the runtime's contract floor.
      assert order =~ "pas une consigne pour toi"
      [_before, after_criteria] = String.split(order, "CRITÈRE-ÉPINGLÉ", parts: 2)
      assert after_criteria =~ "Le contrat de ton verdict"

      # No pin to relay: neither ref nor sha appears in the order.
      refute order =~ elem(pinned, 0)
      refute order =~ elem(pinned, 1)
    end

    test "an inline brief with a Criteria pointer → the criteria are quoted too", %{tmp_dir: tmp} do
      pinned = tmp |> ops_work_dir() |> commit_doc("CRITÈRE-INLINE\n", kind: "judge")

      assert {:ok, order, "judge", nil} =
               scoper_order(
                 %{"body" => "brief inline\n\n" <> criteria_line(pinned)},
                 [],
                 ops_root: tmp
               )

      assert order =~ "brief inline"
      assert order =~ "> CRITÈRE-INLINE"
    end

    test "no Criteria pointer → one line says the juror will judge against the brief, and the " <>
           "order is built",
         %{tmp_dir: tmp} do
      assert {:ok, order, "judge", nil} =
               scoper_order(%{"body" => "brief sans critères"}, [], ops_root: tmp)

      assert order =~
               "\nLe ticket ne porte pas de pointeur `Criteria:` : le juge de la PR jugera la " <>
                 "livraison contre le brief.\n"

      refute order =~ "ce contre quoi la livraison sera jugée"
    end

    test "a Criteria pointer out of scheme → the order carries the runtime's blocking finding",
         %{tmp_dir: tmp} do
      {_ref, sha} = tmp |> ops_work_dir() |> commit_doc("X\n", kind: "judge")
      body = "brief\n\n" <> criteria_line({"notes/ailleurs.md", sha})

      assert {:error, {:invalid_pointer_ref, _}} = Fleet.Layout.parse_criteria_pointer(body)
      assert {:ok, order, "judge", _} = scoper_order(%{"body" => body}, [], ops_root: tmp)

      assert order =~ BriefReviewCriteria.heading() <> " — illisibles"
      assert order =~ "chemin hors du schéma"
      assert order =~ "**constat bloquant**"
    end

    test "a Criteria pointer to an object not at its commit → the same blocking finding, and the " <>
           "PR juror's dispatch would fail on it",
         %{tmp_dir: tmp} do
      {ref, _sha} = tmp |> ops_work_dir() |> commit_doc("X\n", kind: "judge")
      body = "brief\n\n" <> criteria_line({ref, String.duplicate("0", 40)})

      assert {:ok, order, "judge", _} = scoper_order(%{"body" => body}, [], ops_root: tmp)
      assert order =~ BriefReviewCriteria.heading() <> " — illisibles"
      assert order =~ "objet introuvable au commit épinglé"
      assert order =~ "**constat bloquant**"

      # What the scoper is warned of: the juror, given the same ticket, cannot be dispatched.
      assert {:error, {:criterion_unavailable, {:criteria_pointer, _}}} =
               build4([_issue: {:ok, %{"body" => body}}], ops_root: tmp)
    end

    test "an order built from a fetched ticket reads the Criteria pointer from that ticket",
         %{tmp_dir: tmp} do
      pinned = tmp |> ops_work_dir() |> commit_doc("CRITÈRE-RELU\n", kind: "judge")
      fetched = {:ok, %{"body" => "brief relu\n\n" <> criteria_line(pinned)}}

      assert {:ok, order, "judge", nil} = scoper_order(%{}, [_issue: fetched], ops_root: tmp)
      assert order =~ "> CRITÈRE-RELU"
    end

    test "an unreadable ticket → the order says the criteria were not read, never that there " <>
           "are none",
         %{tmp_dir: tmp} do
      assert {:ok, order, "judge", nil} =
               scoper_order(%{}, [_issue: {:error, :boom}], ops_root: tmp)

      assert order =~ "n'a pas pu lire le ticket"
      refute order =~ "ne porte pas de pointeur"
    end

    test "the PR juror's order does not change: no criteria section, criteria still mounted",
         %{tmp_dir: tmp} do
      pinned = tmp |> ops_work_dir() |> commit_doc("CRITÈRE-DU-JURÉ\n", kind: "judge")
      body = "résumé\n\n" <> criteria_line(pinned)

      assert {:ok, order, "judge", mount} =
               build4([_issue: {:ok, %{"body" => body}}],
                 ops_root: tmp,
                 judge_kind: :juror,
                 pr_producer: "engineer"
               )

      assert mount.filename == "criteria.md"
      assert order =~ "~/issues/criteria.md"
      assert order =~ "## Note du producteur"
      refute order =~ BriefReviewCriteria.heading()
      refute order =~ "CRITÈRE-DU-JURÉ"
    end
  end

  describe "a deliverable's judge is told of the probe only when it holds the tool" do
    defp judge_order(allowed_tools) do
      profile = %{
        judge_profile()
        | spec: %{"brief_kind" => "judge", "scope" => %{"allowedTools" => allowed_tools}}
      }

      {:ok, brief, "judge", _mount} =
        BriefBuilder.build_brief(
          profile,
          "reviewer",
          %BriefBuilder.Access{forge: StubForge, repo: "acme/widget", forge_opts: []},
          42,
          %{},
          {"pipe", "review"},
          %{}
        )

      brief
    end

    test "a judge granted run_probe gets the probe method" do
      assert judge_order(["Read", "mcp__fleet__run_probe"]) =~ "`mcp__fleet__run_probe`"
    end

    test "INVERSE TWIN — a judge without the tool (the gatekeeper) hears nothing of it" do
      refute judge_order(["Read"]) =~ "run_probe"
    end
  end

  describe "the work order speaks of ci_trial only to a pod that holds it" do
    defp producer_order(role, allowed_tools) do
      profile = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => role},
        spec: %{"brief_kind" => "worker", "scope" => %{"allowedTools" => allowed_tools}}
      }

      {:ok, brief, "worker", _mount} =
        BriefBuilder.build_brief(
          profile,
          role,
          %BriefBuilder.Access{forge: StubForge, repo: "acme/widget", forge_opts: []},
          42,
          %{"number" => 42, "body" => "Fais X."},
          {"pipe", "build"},
          %{}
        )

      brief
    end

    test "a producer granted ci_trial is told to run it before delivering" do
      assert producer_order("engineer", ["Read", "mcp__fleet__ci_trial"]) =~
               "`ci_trial` sans argument"
    end

    test "INVERSE TWIN — a producer without the tool hears nothing of it" do
      refute producer_order("scribe", ["Read", "mcp__fleet__toolchain_request"]) =~ "ci_trial"
    end
  end

  describe "the doc bound's refusal reaches the scribe's next order (ticket 24)" do
    # The thread of issue 42, as the forge lists it.
    defmodule ThreadForge do
      def list_comments(_repo, 42, opts), do: {:ok, Keyword.fetch!(opts, :_thread)}
    end

    defp scribe_order(thread) do
      profile = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "scribe"},
        spec: %{"brief_kind" => "worker"}
      }

      {:ok, brief, "worker", _mount} =
        BriefBuilder.build_brief(
          profile,
          "scribe",
          %BriefBuilder.Access{
            forge: ThreadForge,
            repo: "acme/widget",
            forge_opts: [_thread: Enum.map(thread, &%{"body" => &1})]
          },
          42,
          %{"number" => 42, "body" => "Corrige le README."},
          {"doc", "redaction"},
          %{}
        )

      brief
    end

    defp gate_fail(n, remedy) do
      "Gate en échec — step `redaction` : terminal gate: unsatisfied string rule(s)\n\n" <>
        Fleet.Forge.Protocol.publish_fail_remedy_paragraph(remedy) <>
        "\n\n" <>
        Fleet.Forge.Protocol.doc_bound_marker(n) <>
        "\n\n" <> Fleet.Forge.Protocol.step_run_marker("scribe", "gate-fail")
    end

    test "the last refusal of the bound is in the order, the path named" do
      brief = scribe_order([gate_fail(42, "`src/main.c` est hors de la borne doc")])

      assert brief =~ "Ta livraison précédente a été refusée"
      assert brief =~ "`src/main.c` est hors de la borne doc"
    end

    test "a delivery taken since clears it; another issue's refusal is not this one's" do
      taken =
        "Livré.\n\n" <> Fleet.Forge.Protocol.step_run_marker("scribe", String.duplicate("a", 40))

      refute scribe_order([gate_fail(42, "x"), taken]) =~ "Ta livraison précédente"
      refute scribe_order([gate_fail(7, "x")]) =~ "Ta livraison précédente"
    end

    test "any other gate failure stays what it was: no remedy in the order" do
      plain =
        "Gate en échec — step `audit` : terminal gate: unsatisfied string rule(s)\n\n" <>
          Fleet.Forge.Protocol.step_run_marker("scribe", "gate-fail")

      refute scribe_order([plain]) =~ "Ta livraison précédente"
    end
  end

  describe "a gate's refusal on the declared outputs reaches the producer's next order" do
    alias Fleet.Pilot.StepRunConsumer.GateEngine

    defmodule SigningForge do
      def post_comment(_repo, n, body, _opts) do
        send(self(), {:gate_fail, n, body})
        {:ok, %{}}
      end

      def count_signed_step_runs(_repo, _n, _opts), do: {:ok, 0}
    end

    # What the gate engine signs on issue 42 for a step declaring one note, the delivery given.
    defp signed_outputs_failure(files) do
      card = %{
        "max_rework_rounds" => 2,
        "steps" => %{
          "build" => %{
            "role" => "scribe",
            "needs" => [],
            "outputs" => ["explorations/issue-{n}.md"],
            "gate" => %{"type" => "terminal", "rules" => ["outputs_exist AND outputs_non_empty"]}
          }
        }
      }

      seams = %GateEngine.Seams{
        loader: fn _name -> card end,
        deliverable_mode_fun: fn _role, _root -> {:ok, "git_native"} end,
        repo: "acme/widget",
        forge_opts: [],
        forge_client: SigningForge,
        escalation: nil
      }

      payload = %{
        "workflow_map" => "exploration",
        "step" => "build",
        "role" => "scribe",
        "delivered" => %{"head" => String.duplicate("c", 40), "files" => files},
        "result" => %{}
      }

      assert {:ok, :rework, _} = GateEngine.resolve_next(payload, 42, seams)
      assert_received {:gate_fail, 42, body}
      body
    end

    test "the order names the declared note, resolved, its state and the failed rule" do
      brief = scribe_order([signed_outputs_failure([["bench/reports/x.md", 900]])])

      assert brief =~ "Ta livraison précédente a été refusée"
      assert brief =~ "- `explorations/issue-42.md` : absent"
      assert brief =~ "unsatisfied string rule `outputs_exist AND outputs_non_empty`"
      refute brief =~ "bench/reports"

      assert scribe_order([signed_outputs_failure([["explorations/issue-42.md", 0]])]) =~
               "- `explorations/issue-42.md` : vide"
    end

    test "a delivery taken since clears it; another issue's refusal is not this one's" do
      body = signed_outputs_failure([])

      taken =
        "Livré.\n\n" <> Fleet.Forge.Protocol.step_run_marker("scribe", String.duplicate("a", 40))

      refute scribe_order([body, taken]) =~ "Ta livraison précédente"
      refute scribe_order([String.replace(body, "issue-42]", "issue-7]")]) =~ "issue-42.md"
    end

    test "beside the doc bound's remedy, both reach the order, the bound's unchanged first" do
      both =
        "Gate en échec — step `build` : terminal gate: unsatisfied string rule `x`\n\n" <>
          Fleet.Forge.Protocol.publish_fail_remedy_paragraph("sors `src/a.c`") <>
          "\n\n" <>
          Fleet.Forge.Protocol.doc_bound_marker(42) <>
          "\n\n" <>
          Fleet.Forge.Protocol.gate_outputs_paragraph(42, "- `n.md` : vide") <>
          "\n\n" <> Fleet.Forge.Protocol.step_run_marker("scribe", "gate-fail")

      assert {:ok, "sors `src/a.c`"} = Fleet.Forge.Protocol.doc_bound_remedy(both, 42)
      assert scribe_order([both]) =~ "sors `src/a.c`\n\n- `n.md` : vide"
    end
  end
end
