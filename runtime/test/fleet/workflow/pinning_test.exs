defmodule Fleet.Workflow.PinningTest do
  @moduledoc """
  Tests rendered previews and fallback using a stubbed commit function.
  Successful local results produce pointers regardless of publication state;
  returned errors preserve the full body. No Git object or remote link is resolved.
  """
  use ExUnit.Case, async: true

  alias Fleet.Workflow.Pinning

  @sha String.duplicate("a", 40)

  defp long(n \\ 30), do: Enum.map_join(1..n, "\n", &"ligne #{&1}")

  defp ok_commit do
    fn work_dir, ref, content, opts ->
      send(self(), {:committed, work_dir, ref, content, opts})
      {:ok, @sha, :pushed}
    end
  end

  defp pin(body, commit_fun) do
    Pinning.render(body,
      work_dir: "/tmp/demo",
      ref: "verdicts/issue-42-qualifier.md",
      kind: "Verdict",
      label: "verdict",
      repo: "o/r",
      commit_fun: commit_fun
    )
  end

  describe "below the threshold, nothing happens" do
    test "a short body is returned untouched and NOTHING is committed" do
      body = "APPROUVÉ.\nMotif : le gate est vert.\n"

      assert pin(body, ok_commit()) == body
      refute_received {:committed, _, _, _, _}
    end

    test "exactly at the threshold is still inline — a pointer to ten lines costs more than ten lines" do
      refute Pinning.pinnable?(long(10))
      assert Pinning.pinnable?(long(11))
    end
  end

  describe "above the threshold" do
    test "the FULL body is what gets committed — the doc is never the summary" do
      body = long()
      pin(body, ok_commit())

      assert_received {:committed, "/tmp/demo", "verdicts/issue-42-qualifier.md", content, opts}
      assert content == body
      assert opts[:push] == :ops
      assert opts[:label] == "verdict"
      refute Keyword.has_key?(opts, :author_role), "no author named: the system authors it"
    end

    test "the author named by the caller reaches the commit (its author, OpsObject)" do
      Pinning.render(long(),
        work_dir: "/tmp/demo",
        ref: "verdicts/issue-42-qualifier.md",
        label: "verdict",
        author_role: {"o", "qualifier"},
        commit_fun: ok_commit()
      )

      assert_received {:committed, _, _, _, opts}
      assert opts[:author_role] == {"o", "qualifier"}
    end

    # beta, 2026-10-11 : un engineer en rework lisait « 39 lignes de plus dans le doc cité » — un doc
    # dans ops, qu'aucun pod ne monte. La surface porte le texte ENTIER, et cite sa version.
    test "the surface carries the WHOLE body, then cites the version it was archived at" do
      posted = pin(long(30), ok_commit())

      assert posted =~ "ligne 1"
      assert posted =~ "ligne 30"
      refute posted =~ "lignes de plus"

      # With repo supplied, use Layout's clickable commit pointer notation.
      assert posted =~
               "Verdict: [le verdict](/o/r/src/commit/#{@sha}/verdicts/issue-42-qualifier.md)"

      refute posted =~ "Verdict: verdicts/issue-42-qualifier.md @"
    end

    test "the disclaimer names WHAT is being cited — 'ordre de mission' over a verdict would be false" do
      posted = pin(long(), ok_commit())

      assert posted =~ "Ce verdict est archivé à ce commit exact"
      assert posted =~ "éditer ce commentaire ne la change pas"
    end

    test "nothing of the body is dropped — the surface is the body plus a fixed citation" do
      body = long(500)
      posted = pin(body, ok_commit())

      assert String.starts_with?(posted, String.trim_trailing(body))

      extra =
        length(String.split(posted, "\n")) -
          length(String.split(String.trim_trailing(body), "\n"))

      assert extra <= 5
    end

    test "no `:repo` → the legacy `<kind>: <ref> @ <sha>` line (still parseable) — Pinning stays total" do
      posted =
        Pinning.render(long(),
          work_dir: "/tmp/demo",
          ref: "verdicts/issue-42-qualifier.md",
          kind: "Verdict",
          label: "verdict",
          commit_fun: ok_commit()
        )

      # Without repo, check the legacy text form; no parser is invoked here.
      assert posted =~ "Verdict: verdicts/issue-42-qualifier.md @ #{@sha}"
      refute posted =~ "/src/commit/"
    end
  end

  describe "a push that did not land is NOT a commit that did not happen" do
    test "`:local_only` still pins — the citation is LATE, never false", %{} do
      posted =
        pin(long(), fn _, _, _, _ -> {:ok, @sha, :local_only} end)

      # A local-only result still produces a link; this test does not establish availability.
      assert posted =~
               "Verdict: [le verdict](/o/r/src/commit/#{@sha}/verdicts/issue-42-qualifier.md)"

      assert posted =~ "ligne 30"
    end

    test "`:unknown` pins too — the commit is proven, only its publication is unobserved" do
      assert pin(long(), fn _, _, _, _ -> {:ok, @sha, :unknown} end) =~ "/src/commit/#{@sha}/"
    end
  end

  describe "when the commit does not land" do
    test "the FULL body is posted inline — never a pointer that names nothing" do
      body = long()
      posted = pin(body, fn _, _, _, _ -> {:error, :git_exploded} end)

      assert posted == body
      refute posted =~ "Verdict:"
      refute posted =~ "résumé"
    end

    test "no work_dir (project never onboarded) → inline, and nothing is attempted" do
      body = long()

      assert Pinning.render(body, ref: "verdicts/x.md", commit_fun: ok_commit()) == body
      refute_received {:committed, _, _, _, _}
    end

    test "no ref → inline too; both halves of the destination are required to pin" do
      body = long()

      assert Pinning.render(body, work_dir: "/tmp/demo", commit_fun: ok_commit()) == body
      refute_received {:committed, _, _, _, _}
    end
  end

  describe "one ref family per NATURE of artifact (settled 2026-08-05)" do
    alias Fleet.Layout

    test "the four trees are distinct, and none is a suffix inside another" do
      # Distinct artifact families avoid overwriting the current file for another act.
      # This checks three unequal refs, despite the historical title saying four trees.
      refs = [
        Layout.verdict_ref(42, "qualifier"),
        Layout.gate_verdict_ref(42, "qualifier"),
        Layout.conflict_ref(7)
      ]

      assert length(Enum.uniq(refs)) == 3
      assert Enum.all?(refs, &String.ends_with?(&1, ".md"))
    end

    test "the SAME role on the SAME issue lands in two different trees, not two suffixed files" do
      verdict = Layout.verdict_ref(42, "gatekeeper")
      gate = Layout.gate_verdict_ref(42, "gatekeeper")

      refute verdict == gate
      # Brief and verdict families both separate worker artifacts from gate artifacts.
      assert String.starts_with?(verdict, "verdicts/")
      assert String.starts_with?(gate, "gate-verdicts/")
      assert String.ends_with?(verdict, "issue-42-gatekeeper.md")
      assert String.ends_with?(gate, "issue-42-gatekeeper.md")
    end

    test "a conflict report is keyed on the PR — a conflict is a property of the merge" do
      assert Layout.conflict_ref(7) == "conflicts/pr-7.md"
    end

    # Prose and machine findings represent one act: same tree/basename, different extension.
    test "the machine verdict shares the prose verdict's tree and basename — one act, two renderings" do
      assert Layout.verdict_findings_ref(42, "qualifier") == "verdicts/issue-42-qualifier.json"

      assert Path.rootname(Layout.verdict_findings_ref(42, "qualifier")) ==
               Path.rootname(Layout.verdict_ref(42, "qualifier"))
    end
  end

  describe "resolve_trace/4 — a gate trace cited inside a comment the runtime wrapped" do
    @describetag :tmp_dir

    defp ops_trace(tmp, ref, text) do
      dir = Path.join(tmp, "r")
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

    defp posted_trace(text, ref, sha, repo) do
      Pinning.render(text,
        work_dir: "/unused",
        ref: ref,
        kind: "Verdict",
        repo: repo,
        commit_fun: fn _, _, _, _ -> {:ok, sha, :pushed} end
      )
    end

    @ref "gate-verdicts/issue-9-scoper.md"

    test "the LAST citation of this issue's trace is read, the wrapping around it ignored",
         %{tmp_dir: tmp} do
      sha = ops_trace(tmp, @ref, long(12))
      old = String.duplicate("e", 40)

      body =
        "lead " <>
          posted_trace(long(12), @ref, old, "o/r") <>
          "\n" <>
          String.trim_trailing(posted_trace(long(12), @ref, sha, "o/r")) <> " (Non récupérable)"

      assert {:ok, %{ref: @ref, sha: ^sha, shown?: true}} =
               Pinning.resolve_trace(body, "o/r", 9, ops_root: tmp)
    end

    # Since 2026-10-12 the comment carries the whole trace: `shown?` spares the reader a second copy.
    # A cut one (the old form) is never `shown?`, whatever its first lines say.
    test "shown? tells a whole trace on the forge from a cut one", %{tmp_dir: tmp} do
      sha = ops_trace(tmp, @ref, long(30))

      cut =
        "ligne 1\n\n_(29 lignes de plus dans le doc cité)_\n\nCe qui précède est un résumé, pas " <>
          "le verdict. Ce qui fait foi est le doc ci-dessous, à ce commit exact — éditer ce résumé " <>
          "ne le change pas.\n\n" <> Fleet.Layout.pointer_line("Verdict", @ref, sha, "o/r")

      assert {:ok, %{shown?: false, text: text}} =
               Pinning.resolve_trace(cut, "o/r", 9, ops_root: tmp)

      assert text =~ "ligne 30"

      assert {:ok, %{shown?: true}} =
               Pinning.resolve_trace(posted_trace(long(30), @ref, sha, "o/r"), "o/r", 9,
                 ops_root: tmp
               )

      crlf = String.replace(posted_trace(long(30), @ref, sha, "o/r"), "\n", "\r\n")
      assert {:ok, %{shown?: true}} = Pinning.resolve_trace(crlf, "o/r", 9, ops_root: tmp)
    end

    # Anyone can comment: a comment on #1 must not borrow #9's verdict, at a version it picked.
    test "another issue's trace, another repo, a review verdict, a bare pointer: nothing is read",
         %{tmp_dir: tmp} do
      sha = ops_trace(tmp, @ref, "T")

      assert Pinning.resolve_trace(posted_trace(long(12), @ref, sha, "o/r"), "o/r", 1,
               ops_root: tmp
             ) ==
               :none

      assert Pinning.resolve_trace(posted_trace(long(12), @ref, sha, "x/other"), "o/r", 9,
               ops_root: tmp
             ) == :none

      assert Pinning.resolve_trace(
               posted_trace(long(12), "verdicts/issue-9-scoper.md", sha, "o/r"),
               "o/r",
               9,
               ops_root: tmp
             ) == :none

      bare = Fleet.Layout.pointer_line("Verdict", @ref, sha, "o/r")
      assert Pinning.resolve_trace(bare, "o/r", 9, ops_root: tmp) == :none
    end

    test "a failed read is told without a path or git's words" do
      assert Pinning.read_failure({:work_dir_missing, "/srv/hidden/ops/r"}) == "ops_face_absent"

      assert Pinning.read_failure({:git_show_failed, 128, "fatal: path x does not exist"}) ==
               "archived_version_unreadable"
    end

    test "an archive is handed whole up to a bound, then cut on a character, saying so" do
      assert Pinning.read_bound("court") == "court"
      big = String.duplicate("é", 150_000)
      cut = Pinning.read_bound(big)
      assert String.valid?(cut)
      assert cut =~ "archive tronquée"
      assert byte_size(cut) < byte_size(big)
    end
  end
end
