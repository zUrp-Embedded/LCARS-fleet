defmodule Fleet.Workflow.StepOutputsTest do
  # derive/2 is a pure function of the declaration and the view of the delivered commit; view/4
  # reads a real pod repository through the quarantine (its own describe, tagged).
  use ExUnit.Case, async: true

  alias Fleet.Workflow.StepOutputs

  @moduledoc false

  # What a view hands the gate: the commit and delivered regular files with their sizes.
  defp delivered(files), do: %{"head" => String.duplicate("a", 40), "files" => files}

  # Under a literal directory, as every pattern a card may declare.
  defp exists?(pattern, path) do
    spec = %{"outputs" => ["d/" <> pattern]}
    StepOutputs.derive(spec, delivered([["d/" <> path, 1]]))["outputs_exist"]
  end

  describe "the glob" do
    test "a class is one character of one segment, never a /" do
      assert exists?("out[!x]file", "outyfile")
      refute exists?("out[!x]file", "out/file")
      refute exists?("out[^x]file", "out/file")
      assert exists?("a[bc]d", "acd")
      refute exists?("a[bc]d", "a/d")
    end

    test "both negations, a leading ] is a member, ranges hold" do
      assert exists?("x[!ab].md", "xc.md")
      refute exists?("x[^ab].md", "xa.md")
      assert exists?("x[]a].md", "x].md")
      assert exists?("v[0-9].txt", "v7.txt")
      refute exists?("v[0-9].txt", "vx.txt")
    end

    test "? and a class match one character, multibyte included" do
      assert exists?("?.md", "é.md")
      assert exists?("[é].md", "é.md")
    end

    test "a backslash is a character; ** crosses segments wherever it stands" do
      assert exists?("a\\b", "a\\b")
      assert exists?("a**b", "a/x/b")
    end

    test "a path that is not valid UTF-8 matches nothing" do
      refute exists?("*", <<0xFF, 0xFE>>)
    end
  end

  describe "patterns/1 — what a card may declare" do
    test "valid declarations, and the absence of one" do
      assert StepOutputs.patterns(%{"outputs" => ["a/{date}.json", "b/**"]}) ==
               {:ok, ["a/{date}.json", "b/**"]}

      assert StepOutputs.patterns(%{}) == :none
      assert StepOutputs.patterns(%{"outputs" => []}) == :none
    end

    test "a glob the matcher cannot read is refused, named" do
      for bad <- ["[!]", "[[:alpha:]]", "x[z-a]", "a[/]b", "unclosed["] do
        assert {:error, reason} = StepOutputs.patterns(%{"outputs" => ["ok.md", bad]})
        assert reason =~ inspect(bad)
      end
    end

    test "a glob with no literal directory before it would list the whole repository: refused" do
      for wide <- ["*.md", "**/x.md", "{date}.json", "?/x"] do
        assert {:error, reason} = StepOutputs.patterns(%{"outputs" => [wide]})
        assert reason =~ "no literal directory"
      end

      assert {:ok, ["README.md"]} = StepOutputs.patterns(%{"outputs" => ["README.md"]})
    end

    test "the facts are judged only for a gate whose rules read them" do
      outputs = ["audits/x.json"]
      cited = %{"type" => "terminal", "rules" => ["outputs_exist AND outputs_non_empty"]}
      other = %{"type" => "terminal", "rules" => ["ok"]}

      assert StepOutputs.judged_patterns(%{"outputs" => outputs, "gate" => cited}) ==
               {:ok, outputs}

      assert StepOutputs.judged_patterns(%{"outputs" => outputs, "gate" => other}) == :none
      assert StepOutputs.judged_patterns(%{"outputs" => outputs}) == :none
      assert StepOutputs.judged_patterns(%{"gate" => cited}) == :none
    end

    test "a refused declaration judges both facts false, the others still count nothing" do
      assert StepOutputs.derive(%{"outputs" => ["x[z-a]"]}, delivered([["xa", 1]])) ==
               %{"outputs_exist" => false, "outputs_non_empty" => false}
    end
  end

  describe "derive/2 — the declared output is in the delivered commit" do
    test "a `{date}` template resolves as a GLOB, whatever graphie the pod used" do
      spec = %{"outputs" => ["audits/scribe-{date}.json"]}

      # The placeholder accepts this compact date without requiring a card-level date format.
      assert StepOutputs.derive(spec, delivered([["audits/scribe-20260813.json", 15]])) == %{
               "outputs_exist" => true,
               "outputs_non_empty" => true
             }
    end

    test "an empty file exists but is not non-empty — the two facts are distinct" do
      spec = %{"outputs" => ["audits/scribe-{date}.json"]}

      assert StepOutputs.derive(spec, delivered([["audits/scribe-2026-08-13.json", 0]])) == %{
               "outputs_exist" => true,
               "outputs_non_empty" => false
             }
    end

    test "nothing delivered → both false (the whole point of the gate)" do
      spec = %{"outputs" => ["audits/scribe-{date}.json"]}

      assert StepOutputs.derive(spec, delivered([["README.md", 10]])) == %{
               "outputs_exist" => false,
               "outputs_non_empty" => false
             }
    end

    test "ALL declared outputs must be delivered, not just one" do
      spec = %{"outputs" => ["audits/a.json", "audits/b.json"]}

      assert %{"outputs_exist" => false} =
               StepOutputs.derive(spec, delivered([["audits/a.json", 1]]))
    end

    test "a single-segment wildcard stays in its segment; ** crosses them" do
      files = [["audits/2026/scribe.json", 5]]

      assert %{"outputs_exist" => false} =
               StepOutputs.derive(%{"outputs" => ["audits/*.json"]}, delivered(files))

      assert %{"outputs_exist" => true} =
               StepOutputs.derive(%{"outputs" => ["audits/**/*.json"]}, delivered(files))

      assert %{"outputs_exist" => true} =
               StepOutputs.derive(%{"outputs" => ["audits/????/scribe.json"]}, delivered(files))
    end

    test "regex characters in a declared path are literal" do
      spec = %{"outputs" => ["out/a+b.(1).json"]}

      assert %{"outputs_exist" => true} =
               StepOutputs.derive(spec, delivered([["out/a+b.(1).json", 3]]))

      assert %{"outputs_exist" => false} =
               StepOutputs.derive(spec, delivered([["out/aab.x1y.json", 3]]))
    end
  end

  describe "derive/2 — absence of a declaration is not a verdict" do
    test "no `outputs` → no facts at all (NOT false)" do
      assert StepOutputs.derive(%{"role" => "scribe"}, delivered([])) == %{}
      assert StepOutputs.derive(%{"outputs" => []}, nil) == %{}
    end
  end

  describe "derive/2 — fail-closed on shape, and on no view of the delivery" do
    test "malformed `outputs` → both false" do
      assert StepOutputs.derive(%{"outputs" => "audits/x.json"}, delivered([])) ==
               %{"outputs_exist" => false, "outputs_non_empty" => false}

      assert StepOutputs.derive(%{"outputs" => [42]}, delivered([])) ==
               %{"outputs_exist" => false, "outputs_non_empty" => false}
    end

    test "a path escaping the workspace is refused even when such a file is delivered" do
      files = [["../outside.json", 12], ["/abs.json", 12]]

      for declared <- ["../outside.json", "/abs.json"] do
        assert StepOutputs.derive(%{"outputs" => [declared]}, delivered(files)) ==
                 %{"outputs_exist" => false, "outputs_non_empty" => false}
      end
    end

    test "no view of the delivered commit → both false, never a silent absence of facts" do
      spec = %{"outputs" => ["audits/x.json"]}

      for none <- [nil, %{"error" => "{:pod_fetch, ...}"}, %{}] do
        assert StepOutputs.derive(spec, none) ==
                 %{"outputs_exist" => false, "outputs_non_empty" => false}
      end
    end
  end

  describe "report/3 — what the gate saw of each declared output" do
    @rule %{"type" => "terminal", "rules" => ["outputs_exist AND outputs_non_empty"]}
    @note %{"outputs" => ["explorations/issue-{n}.md"], "gate" => @rule}

    test "a declared note not delivered is named, resolved for the ticket, and absent" do
      files = [["bench/reports/decoupage-entree.md", 900]]

      assert StepOutputs.report(@note, delivered(files), 391) ==
               "- `explorations/issue-391.md` : absent"
    end

    test "an empty delivered note is vide; a nonempty one is présent" do
      assert StepOutputs.report(@note, delivered([["explorations/issue-391.md", 0]]), 391) ==
               "- `explorations/issue-391.md` : vide"

      assert StepOutputs.report(@note, delivered([["explorations/issue-391.md", 3]]), 391) ==
               "- `explorations/issue-391.md` : présent"
    end

    test "each pattern on its line; `{n}` only is resolved, the gate still judges the glob" do
      spec = Map.put(@note, "outputs", ["audits/scribe-{date}.json", "explorations/issue-{n}.md"])
      # Another ticket's note matches the glob the gate judges: it is not absent.
      files = [["audits/scribe-2026-11-16.json", 4], ["explorations/issue-12.md", 0]]

      assert StepOutputs.report(spec, delivered(files), 391) ==
               "- `audits/scribe-{date}.json` : présent\n" <>
                 "- `explorations/issue-391.md` : vide"
    end

    test "a gate that could not judge says why, and names no state" do
      unviewed = StepOutputs.report(@note, nil, 391)
      assert unviewed =~ "outputs non vérifiés : aucune vue du commit livré"
      assert unviewed =~ "`explorations/issue-391.md`"
      refute unviewed =~ "absent"

      refused = StepOutputs.report(Map.put(@note, "outputs", ["../x.md"]), delivered([]), 391)
      assert refused =~ "la déclaration de la carte est refusée"

      undeclared = StepOutputs.report(Map.delete(@note, "outputs"), delivered([]), 391)
      assert undeclared =~ "ne déclare aucun output"
    end

    test "no rule of the gate reads the facts → nil" do
      assert StepOutputs.report(Map.delete(@note, "gate"), delivered([]), 391) == nil

      soft = Map.put(@note, "gate", %{"type" => "soft", "rules" => ["outputs_exist"]})
      assert StepOutputs.report(soft, delivered([]), 391) == nil

      other = Map.put(@note, "gate", %{"type" => "terminal", "rules" => ["all_tests_pass"]})
      assert StepOutputs.report(other, delivered([]), 391) == nil
    end
  end

  describe "the canon rule it was built for" do
    alias Fleet.Workflow.Gates

    test "the outputs_exist rule reads system facts, and a lying pod cannot pass it" do
      spec = %{
        "outputs" => ["audits/scribe-{date}.json"],
        "gate" => %{"type" => "terminal", "rules" => ["outputs_exist AND outputs_non_empty"]}
      }

      # This explicit merge gives system facts precedence; no production merger is called here.
      lying = %{"outputs_exist" => true, "outputs_non_empty" => true}
      system = StepOutputs.derive(spec, delivered([]))

      assert {:fail, _} = Gates.evaluate(spec, Map.merge(lying, system), %{})

      # Same claim, but the document is really delivered.
      delivered = delivered([["audits/scribe-2026-08-13.json", 16]])

      assert Gates.evaluate(spec, Map.merge(lying, StepOutputs.derive(spec, delivered)), %{}) ==
               :pass
    end
  end

  describe "view/4 — taken in a quarantine, on what is committed" do
    @describetag :tmp_dir
    @describetag :requires_git
    @describetag :requires_bwrap
    @describetag :requires_prlimit

    @git_env [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
    defp git(args), do: System.cmd("git", args, stderr_to_stdout: true, env: @git_env)

    setup %{tmp_dir: tmp} do
      forge = Path.join(tmp, "forge.git")
      {_, 0} = git(["init", "-q", "--bare", "-b", "main", forge])
      pod = Path.join(tmp, "pod")
      {_, 0} = git(["init", "-q", "-b", "main", pod])
      File.mkdir_p!(Path.join(pod, "audits"))
      File.write!(Path.join(pod, "audits/scribe-1.json"), "")
      File.write!(Path.join(pod, "audits/scribe-2.json"), "{}")
      File.ln_s!("/etc/passwd", Path.join(pod, "audits/scribe-link.json"))
      File.write!(Path.join(pod, "notes.md"), "elsewhere")
      {_, 0} = git(["-C", pod, "add", "."])
      {_, 0} = git(["-C", pod, "-c", "user.email=a@b", "-c", "user.name=a", "commit", "-qm", "c"])
      {_, 0} = git(["-C", pod, "push", "-q", forge, "main"])
      File.write!(Path.join(pod, "audits/scribe-3.json"), "not committed")
      {head, 0} = git(["-C", pod, "rev-parse", "HEAD"])

      %{
        forge: forge,
        pod: pod,
        head: String.trim(head),
        opts: [scratch_root: Path.join(tmp, "s")]
      }
    end

    test "one committed match per pattern travels, a nonempty one first; links never", ctx do
      assert {:ok, %{"head" => head, "files" => files}} =
               StepOutputs.view(ctx.pod, ctx.forge, ["audits/scribe-*.json"], ctx.opts)

      assert head == ctx.head
      assert files == [["audits/scribe-2.json", 2]]

      assert {:ok, %{"files" => [["audits/scribe-1.json", 0]]}} =
               StepOutputs.view(ctx.pod, ctx.forge, ["audits/scribe-1.json"], ctx.opts)

      assert {:ok, %{"files" => []}} =
               StepOutputs.view(ctx.pod, ctx.forge, ["audits/scribe-3.json"], ctx.opts)
    end

    test "refusals keep who failed: the pod repository, or the engine", ctx do
      plain = Path.join(Path.dirname(ctx.pod), "plain")
      File.mkdir_p!(plain)

      assert {:error, {:pod_fetch, _}} = StepOutputs.view(plain, ctx.forge, ["x"], ctx.opts)

      assert {:error, {:delivery_unavailable, {:forge, _}}} =
               StepOutputs.view(ctx.pod, Path.join(ctx.pod, "absent.git"), ["x"], ctx.opts)
    end
  end
end
