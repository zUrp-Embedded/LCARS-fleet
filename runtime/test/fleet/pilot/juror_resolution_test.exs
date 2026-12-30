defmodule Fleet.Pilot.JurorResolutionTest do
  @moduledoc """
  A PR juror whose PR's head only integrates the base into a head the whole jury approved gets a
  reduced mandate — the resolution — and every other case keeps the full order, byte for byte.
  The forge is a local bare repository (the engine reads it into a quarantine, as in production);
  its reviews come from a stub `pull_reviews`, dismissed as Gitea leaves them after a push. These
  tests read the rendered order, not what a model does with it.
  """
  use ExUnit.Case, async: false

  @moduletag :requires_git
  @moduletag :requires_prlimit
  @moduletag :tmp_dir

  alias Fleet.Pilot.BriefBuilder
  alias Fleet.Pilot.JurorResolution
  alias Fleet.Workflow.BriefArtifact

  @repo "acme/widget"
  @jury ["qualifier", "reviewer"]
  @pr 7

  # PR 7 of issue 42: head and base as the forge reports them, reviews as `pull_reviews` projects
  # them, the criterion and the thread of the issue.
  defmodule PrForge do
    def get_predecessor_result(_repo, _n, _opts), do: :none

    def get_issue(_repo, 42, opts),
      do: {:ok, %{"body" => Keyword.get(opts, :_issue_body, "CRITÈRE-XYZ")}}

    def list_comments(_repo, 42, _opts), do: {:ok, []}

    def get_pull(_repo, 7, opts),
      do:
        {:ok,
         %{
           "head" => %{"sha" => Keyword.fetch!(opts, :_h2), "ref" => "feature"},
           "base" => %{"ref" => "main"}
         }}

    def pull_reviews(_repo, 7, opts), do: {:ok, Keyword.fetch!(opts, :_reviews)}
  end

  defp login(role) do
    {:ok, login} = Fleet.CapProfile.forge_login({"fleet", role})
    login
  end

  defp review(role_or_login, state, sha, opts \\ []) do
    author =
      case Keyword.get(opts, :login) do
        nil -> login(role_or_login)
        other -> other
      end

    %{
      "login" => author,
      "state" => state,
      "commit_id" => sha,
      "dismissed" => Keyword.get(opts, :dismissed, true),
      "body" => "CORPS-DE-L-AVIS-#{role_or_login}-#{state}",
      "submitted_at" => "2026-11-03T00:00:00Z"
    }
  end

  defp approvals(sha), do: Enum.map(@jury, &review(&1, "APPROVED", sha))

  defp git(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  defp git_rc(dir, args), do: System.cmd("git", args, cd: dir, stderr_to_stdout: true)

  defp commit_file(work, file, content, message) do
    File.write!(Path.join(work, file), content)
    git(work, ["add", file])
    git(work, ["commit", "-qm", message])
    git(work, ["rev-parse", "HEAD"])
  end

  # The forge at `tmp/forge` (`base_url` + `acme/widget.git`): `main` and `feature` both change
  # `f.txt` off a common base, `main` adds `sister.txt` (a sister brick). H1 is the approved
  # feature head; H2 merges `main` into it, the conflict resolved, then `extra` (`:slip` an ordinary
  # commit after the merge, `:none`), and `:merge` false makes H2 an ordinary commit on H1 instead.
  defp setup_forge(tmp, opts \\ []) do
    forge = Path.join(tmp, "forge")
    remote = Path.join(forge, "acme/widget.git")
    work = Path.join(tmp, "work")
    File.mkdir_p!(remote)
    git(remote, ["init", "-q", "--bare", "-b", "main"])
    File.mkdir_p!(work)
    git(work, ["init", "-q", "-b", "main"])
    git(work, ["config", "user.email", "t@example.test"])
    git(work, ["config", "user.name", "Test"])
    git(work, ["remote", "add", "origin", remote])

    commit_file(work, "f.txt", "a\nb\nc\nd\ne\n", "base")
    git(work, ["checkout", "-qb", "feature"])
    h1 = commit_file(work, "f.txt", "a\nb-feature\nc\nd\ne\n", "feature")
    git(work, ["checkout", "-q", "main"])
    commit_file(work, "f.txt", "a\nb-main\nc\nd\ne\n", "main change")
    base = commit_file(work, "sister.txt", "sister\n", "sister brick")
    git(work, ["checkout", "-q", "feature"])

    if Keyword.get(opts, :merge, true) do
      {_, 1} = git_rc(work, ["merge", "-q", "main"])
      commit_file(work, "f.txt", "a\nb-feature+main\nc\nd\ne\n", "merge main")
    else
      commit_file(work, "f.txt", "a\nb-feature (rework)\nc\nd\ne\n", "rework")
    end

    if Keyword.get(opts, :extra, :none) == :slip,
      do: commit_file(work, "slip.txt", "slipped\n", "an ordinary commit after the merge")

    h2 = git(work, ["rev-parse", "HEAD"])
    git(work, ["push", "-q", "origin", "main", "feature"])

    %{forge: forge, work: work, h1: h1, h2: h2, base: base}
  end

  defp profile(role, tools) do
    spec = %{"brief_kind" => "judge", "scope" => %{"allowedTools" => tools}}
    %Fleet.CapProfile{kind: "CapabilityProfile", metadata: %{"name" => role}, spec: spec}
  end

  defp build(fx, reviews, opts) do
    {forge_opts, opts} = Keyword.split(opts, [:_issue_body, :_h2])
    {tools, opts} = Keyword.pop(opts, :tools, [])

    BriefBuilder.build_brief(
      profile("qualifier", tools),
      "qualifier",
      %BriefBuilder.Access{
        forge: PrForge,
        repo: @repo,
        forge_opts: Keyword.merge([_h2: fx.h2, _reviews: reviews], forge_opts)
      },
      42,
      %{},
      {"pipe", "review"},
      %{},
      opts
    )
  end

  # A PR juror's order, everything the dispatcher hands it.
  defp juror_order(fx, reviews, opts \\ []) do
    {:ok, order, "judge", _mount} =
      build(
        fx,
        reviews,
        Keyword.merge(
          [
            judge_kind: :juror,
            pr_producer: "engineer",
            pr_number: @pr,
            pr_jury: @jury,
            resolution_git: [base_url: fx.forge, auth: false]
          ],
          opts
        )
      )

    order
  end

  # The full mandate of today: the same juror, no PR handed (nothing can reduce it).
  defp full_order(fx, opts \\ []) do
    {:ok, order, "judge", _mount} =
      build(fx, [], Keyword.merge([judge_kind: :juror, pr_producer: "engineer"], opts))

    order
  end

  defp mechanical_merge(fx) do
    {out, rc} =
      git_rc(fx.work, ["merge-tree", "--write-tree", "--no-messages", fx.h1, fx.base])

    assert rc in [0, 1]
    out |> String.split("\n") |> hd()
  end

  defp resolution_files(fx, tree),
    do: fx.work |> git(["diff", "--name-only", tree, fx.h2]) |> String.split("\n", trim: true)

  describe "criterion 1 — the reduced mandate, approvals dismissed by the push of H2" do
    test "the order names H1, each juror's decision, asks for the resolution and shows it",
         %{tmp_dir: tmp} do
      fx = setup_forge(tmp)
      order = juror_order(fx, approvals(fx.h1))

      assert order =~ "## Mandat réduit : tu juges la résolution d'une intégration de la base"
      assert order =~ "Tête approuvée (H1) : `#{fx.h1}`"
      assert order =~ "  - `qualifier` : APPROVED (avis retiré depuis par la forge)"
      assert order =~ "  - `reviewer` : APPROVED (avis retiré depuis par la forge)"
      assert order =~ "Commit de la base intégré (B) : `#{fx.base}`"
      assert order =~ "Tête à juger (H2) : `#{fx.h2}` — ton verdict porte sur elle"
      assert order =~ "tu juges ce que l'intégration a changé"

      # The juror is blind to the forge: the bodies of the reviews never reach it.
      refute order =~ "CORPS-DE-L-AVIS"

      # The means to see exactly the resolution, with the tree it must reach.
      assert order =~
               "R=$(git merge-tree --write-tree --no-messages #{fx.h1} #{fx.base} | head -n 1)"

      assert order =~ ~s(git diff "$R" #{fx.h2})
      tree = mechanical_merge(fx)
      assert order =~ "`R` doit valoir `#{tree}`"
      assert order =~ "Fichiers en conflit dans la fusion mécanique : `f.txt`."
      assert order =~ "Fichiers que ce diff touche, selon le runtime : `f.txt`."

      # The deliverable is no longer the whole PR diff.
      assert order =~ JurorResolution.outputs_line()
      refute order =~ "Le diff de la PR ="
    end

    test "running the order's commands in a clone shows the conflict resolved and nothing of the " <>
           "base",
         %{tmp_dir: tmp} do
      fx = setup_forge(tmp)
      tree = mechanical_merge(fx)
      diff = git(fx.work, ["diff", tree, fx.h2])

      assert diff =~ "-<<<<<<< #{fx.h1}"
      assert diff =~ "+b-feature+main"
      assert resolution_files(fx, tree) == ["f.txt"]
    end

    test "approvals that are not dismissed count the same", %{tmp_dir: tmp} do
      fx = setup_forge(tmp)
      reviews = Enum.map(@jury, &review(&1, "APPROVED", fx.h1, dismissed: false))
      order = juror_order(fx, reviews)

      assert order =~ "  - `qualifier` : APPROVED\n"
      assert order =~ "Tête approuvée (H1) : `#{fx.h1}`"
    end

    test "an approval of H2 by the first juror does not take the reduced mandate from the second",
         %{tmp_dir: tmp} do
      fx = setup_forge(tmp)

      reviews =
        approvals(fx.h1) ++ [review("qualifier", "APPROVED", fx.h2, dismissed: false)]

      assert juror_order(fx, reviews) =~ "Tête approuvée (H1) : `#{fx.h1}`"
    end
  end

  describe "criterion 2 — nothing escapes the juror" do
    test "an ordinary commit slipped in with the merge is part of what the juror judges",
         %{tmp_dir: tmp} do
      fx = setup_forge(tmp, extra: :slip)
      order = juror_order(fx, approvals(fx.h1))

      assert order =~ "Fichiers que ce diff touche, selon le runtime : `f.txt`, `slip.txt`."
      tree = mechanical_merge(fx)
      assert "slip.txt" in resolution_files(fx, tree)
      # The sister brick comes from the base: already merged, not the juror's to judge again.
      refute "sister.txt" in resolution_files(fx, tree)
      refute order =~ "`sister.txt`"
    end

    test "a resolution that undoes the base outside the conflict is in the diff", %{tmp_dir: tmp} do
      fx = setup_forge(tmp)
      File.rm!(Path.join(fx.work, "sister.txt"))
      git(fx.work, ["commit", "-qam", "merge drops the sister brick"])
      git(fx.work, ["push", "-q", "origin", "feature"])
      fx = %{fx | h2: git(fx.work, ["rev-parse", "HEAD"])}

      assert juror_order(fx, approvals(fx.h1)) =~
               "Fichiers que ce diff touche, selon le runtime : `f.txt`, `sister.txt`."
    end
  end

  describe "criterion 3 — every other case is the full mandate, byte for byte" do
    test "no approved head", %{tmp_dir: tmp} do
      fx = setup_forge(tmp)
      assert juror_order(fx, []) == full_order(fx)
      assert juror_order(fx, [review("qualifier", "COMMENT", fx.h1)]) == full_order(fx)
    end

    test "partial approval: one juror approved H1, the other did not", %{tmp_dir: tmp} do
      fx = setup_forge(tmp)
      only_one = [review("qualifier", "APPROVED", fx.h1)]
      assert juror_order(fx, only_one) == full_order(fx)

      # Each approved, but not the same head.
      split = [
        review("qualifier", "APPROVED", fx.h1),
        review("reviewer", "APPROVED", fx.base)
      ]

      assert juror_order(fx, split) == full_order(fx)
    end

    test "a juror's REQUEST_CHANGES after its APPROVED, on H1 or on a later commit",
         %{tmp_dir: tmp} do
      fx = setup_forge(tmp)
      on_h1 = approvals(fx.h1) ++ [review("reviewer", "REQUEST_CHANGES", fx.h1)]
      on_h2 = approvals(fx.h1) ++ [review("reviewer", "REQUEST_CHANGES", fx.h2, dismissed: false)]

      assert juror_order(fx, on_h1) == full_order(fx)
      assert juror_order(fx, on_h2) == full_order(fx)
    end

    test "an APPROVED from an account that is not the juror's role account", %{tmp_dir: tmp} do
      fx = setup_forge(tmp)

      human = [
        review("qualifier", "APPROVED", fx.h1),
        review("x", "APPROVED", fx.h1, login: "reviewer")
      ]

      other_role = [
        review("qualifier", "APPROVED", fx.h1),
        review("x", "APPROVED", fx.h1, login: login("engineer"))
      ]

      assert juror_order(fx, human) == full_order(fx)
      assert juror_order(fx, other_role) == full_order(fx)
    end

    test "H1 cannot be found in H2's history", %{tmp_dir: tmp} do
      fx = setup_forge(tmp)
      # A commit the forge holds, but on the base after H2 was cut: not an ancestor of H2.
      git(fx.work, ["checkout", "-q", "main"])
      later = commit_file(fx.work, "later.txt", "later\n", "later on main")
      git(fx.work, ["push", "-q", "origin", "main"])

      assert juror_order(fx, approvals(later)) == full_order(fx)
      # A commit no ref of the forge reaches.
      assert juror_order(fx, approvals(String.duplicate("ab", 20))) == full_order(fx)
    end

    test "an undecidable relation between H1, the base and H2", %{tmp_dir: tmp} do
      fx = setup_forge(tmp)
      reviews = approvals(fx.h1)

      # The forge cannot be read.
      assert juror_order(fx, reviews,
               resolution_git: [base_url: Path.join(tmp, "nowhere"), auth: false]
             ) ==
               full_order(fx)

      # The forge's head branch is no longer the head the PR reports.
      assert juror_order(fx, reviews, _h2: fx.base) == full_order(fx, _h2: fx.base)
    end

    test "H2 integrates nothing of the base: an ordinary rework of the approved head",
         %{tmp_dir: tmp} do
      fx = setup_forge(tmp, merge: false)
      assert juror_order(fx, approvals(fx.h1)) == full_order(fx)
    end
  end

  describe "criterion 5 — the rest of the juror's order is intact" do
    defp pinned_criteria(tmp) do
      work_dir = Path.join(tmp, "widget")
      File.mkdir_p!(work_dir)
      {_, 0} = System.cmd("git", ["init", "-q"], cd: work_dir)

      {:ok, %{ref: ref, sha: sha}} =
        BriefArtifact.commit(work_dir, "CRITÈRE-DU-JURÉ\n", kind: "judge")

      "résumé\n\n" <> Fleet.Layout.criteria_pointer_line(ref, sha, @repo)
    end

    test "criteria mounted, CI fact, probe, producer note and contract: the reduced order is the " <>
           "full one with the resolution section added and the deliverable line swapped",
         %{tmp_dir: tmp} do
      fx = setup_forge(tmp)

      same = [
        _issue_body: pinned_criteria(tmp),
        ops_root: tmp,
        ci_fact: %{state: :success, sha: fx.h2, contexts: ["CI / gate"]},
        tools: ["Read", "mcp__fleet__run_probe"]
      ]

      reduced = juror_order(fx, approvals(fx.h1), same)
      full = full_order(fx, same)

      assert reduced =~ "~/issues/criteria.md"
      assert reduced =~ "CI VERTE sur `#{String.slice(fx.h2, 0, 8)}`"
      assert reduced =~ "`mcp__fleet__run_probe`"
      assert reduced =~ "Note du producteur"
      assert String.ends_with?(reduced, Fleet.Workflow.ContractFloor.judge(:juror))

      {:reduced, info} =
        JurorResolution.decide(
          PrForge,
          @repo,
          @pr,
          {"qualifier", @jury},
          [_h2: fx.h2, _reviews: approvals(fx.h1)],
          base_url: fx.forge,
          auth: false
        )

      [_, native] = Regex.run(~r/"livrable": "([^"]*)"/, full)

      rebuilt =
        reduced
        |> String.replace(JurorResolution.section(info), "")
        |> String.replace(JurorResolution.outputs_line(), native)

      assert rebuilt == full
    end

    test "a step judge with the same PR in hand is not touched", %{tmp_dir: tmp} do
      fx = setup_forge(tmp)

      pr_opts = [
        pr_number: @pr,
        pr_jury: @jury,
        resolution_git: [base_url: fx.forge, auth: false]
      ]

      {:ok, with_pr, "judge", _} = build(fx, approvals(fx.h1), pr_opts)
      {:ok, without, "judge", _} = build(fx, approvals(fx.h1), [])
      assert with_pr == without
      refute with_pr =~ "Mandat réduit"
    end

    test "the gray-zone arbiter keeps the full mandate", %{tmp_dir: tmp} do
      fx = setup_forge(tmp)
      gray = [gray_zone: %{findings: %{}, policy: %{}}]
      assert juror_order(fx, approvals(fx.h1), gray) == full_order(fx, gray)
    end

    test "a role outside the card's jury keeps the full mandate", %{tmp_dir: tmp} do
      fx = setup_forge(tmp)

      assert juror_order(fx, approvals(fx.h1), pr_jury: ["reviewer"]) == full_order(fx)
    end

    test "the brief judge (scoper) is not touched", %{tmp_dir: tmp} do
      fx = setup_forge(tmp)

      scoper = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "scoper"},
        spec: %{"brief_kind" => "judge", "judge_target" => "brief"}
      }

      build_scoper = fn opts ->
        BriefBuilder.build_brief(
          scoper,
          "scoper",
          %BriefBuilder.Access{
            forge: PrForge,
            repo: @repo,
            forge_opts: [_h2: fx.h2, _reviews: approvals(fx.h1)]
          },
          42,
          %{"body" => "LE BRIEF"},
          {"pipe", "scoping"},
          %{},
          opts
        )
      end

      pr_opts = [
        pr_number: @pr,
        pr_jury: @jury,
        resolution_git: [base_url: fx.forge, auth: false]
      ]

      assert build_scoper.(pr_opts) == build_scoper.([])
    end
  end

  # The dispatcher's forge, plus the review read: the spy says which PR the juror's order read.
  defmodule ReviewsStubForge do
    alias Fleet.Pilot.DispatcherBench.StubForge

    for {name, arity} <- StubForge.__info__(:functions) do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(name)(unquote_splicing(args)),
        do: StubForge.unquote(name)(unquote_splicing(args))
    end

    def pull_reviews(_repo, n, _opts) do
      send(self(), {:pull_reviews_read, n})
      {:ok, []}
    end
  end

  describe "the dispatcher hands the juror's order its PR and its card's jury" do
    test "a judge dispatched on PR 6 reads that PR's reviews, the card naming it a juror" do
      import Fleet.Pilot.DispatcherBench

      pull = %{
        "number" => 6,
        "state" => "open",
        "draft" => false,
        "mergeable" => false,
        "head" => %{"sha" => String.duplicate("d", 40), "ref" => "lcars/issue-42-engineer"},
        "base" => %{"ref" => "main"},
        "updated_at" => DateTime.utc_now() |> DateTime.to_iso8601()
      }

      opts =
        dispatch_opts(
          forge_client: ReviewsStubForge,
          forge_opts: [_test_route: {:ok, {"g", "build"}}, _test_pull: pull],
          workflow_map_loader: fn _name ->
            %{
              "steps" => %{"build" => %{"role" => "engineer", "needs" => []}},
              "max_rework_rounds" => 2,
              "ci" => "ignore",
              "jury" => @jury
            }
          end
        )

      assert {:ok, {:spawned, _, "qualifier"}} =
               Fleet.Pilot.StepDispatcher.dispatch_review(pr(), opts)

      assert_received {:pull_reviews_read, 6}
      # No approved head: the order is the full mandate.
      assert_received {:spawned, "issue-42", spawn_opts}
      refute spawn_opts[:brief] =~ "Mandat réduit"
    end
  end

  describe "approved_head/4 — the § 7 reading of pull_reviews" do
    @h1 String.duplicate("1", 40)
    @h0 String.duplicate("0", 40)
    @h2 String.duplicate("2", 40)

    test "a commit every juror approved, dismissals accepted" do
      assert {:ok, %{sha: @h1, decisions: decisions}} =
               JurorResolution.approved_head(approvals(@h1), @jury, @h2, @repo)

      assert decisions == [
               %{role: "qualifier", dismissed: true},
               %{role: "reviewer", dismissed: true}
             ]
    end

    test "when two commits qualify, the one the jury finished approving last" do
      reviews = approvals(@h0) ++ approvals(@h1)
      assert {:ok, %{sha: @h1}} = JurorResolution.approved_head(reviews, @jury, @h2, @repo)
    end

    test "the current head is never the approved head" do
      assert {:error, :no_approved_head} =
               JurorResolution.approved_head(approvals(@h2), @jury, @h2, @repo)
    end

    test "an approval given again after a refusal counts" do
      reviews =
        approvals(@h1) ++
          [review("reviewer", "REQUEST_CHANGES", @h1), review("reviewer", "APPROVED", @h1)]

      assert {:ok, %{sha: @h1}} = JurorResolution.approved_head(reviews, @jury, @h2, @repo)
    end

    test "a refusal posted after the approval repeals it, whatever its commit or dismissal" do
      reviews = approvals(@h1) ++ [review("qualifier", "REQUEST_CHANGES", @h0, dismissed: true)]

      assert {:error, :no_approved_head} =
               JurorResolution.approved_head(reviews, @jury, @h2, @repo)
    end

    test "no jury, no approved head" do
      assert {:error, :no_jury} = JurorResolution.approved_head(approvals(@h1), [], @h2, @repo)
    end
  end
end
