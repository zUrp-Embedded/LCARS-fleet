defmodule Fleet.Workflow.LoaderTest do
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  alias Fleet.Workflow.Loader

  setup %{tmp_dir: tmp_dir} do
    # Restore prior value or absence: runtime configuration may already set this key.
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :workflow_workflow_maps_root, tmp_dir)
    :ok
  end

  describe "load!/1" do
    test "minimal valid pipeline → map", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "minimal.yaml"), """
      kind: WorkflowMap
      metadata:
        name: minimal
      spec:
        max_rework_rounds: 1
        jury: []
        ci: ignore
        steps:
          only:
            role: noop
      """)

      # This partial match does not enumerate all retained normalized fields.
      assert %{"name" => "minimal", "steps" => %{"only" => _}} =
               Loader.load!("minimal")
    end

    test "invalid schema (missing steps field) → raise", %{tmp_dir: tmp_dir} do
      # Valid envelope but `spec.steps` absent → `spec` requires `steps`.
      File.write!(Path.join(tmp_dir, "invalid.yaml"), """
      kind: WorkflowMap
      metadata:
        name: invalid
      spec: {}
      """)

      assert_raise RuntimeError, ~r/schema .*invalid/, fn ->
        Loader.load!("invalid")
      end
    end

    test "invalid schema (unsupported gate type) → raise", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "bad_gate.yaml"), """
      kind: WorkflowMap
      metadata:
        name: bad_gate
      spec:
        max_rework_rounds: 1
        jury: []
        ci: ignore
        steps:
          s1:
            role: noop
            gate:
              type: hocus_pocus
      """)

      assert_raise RuntimeError, ~r/schema .*invalid/, fn ->
        Loader.load!("bad_gate")
      end
    end

    test "file not found → YamlElixir.FileNotFoundError", %{tmp_dir: _tmp_dir} do
      assert_raise YamlElixir.FileNotFoundError, fn ->
        Loader.load!("nonexistent")
      end
    end

    # Reject traversing names before constructing the YAML path.
    test "traversing pipeline name (../) → REFUSED before Path.join", %{tmp_dir: tmp_dir} do
      # Plants an escape target: `<root>/../escape.yaml`.
      File.write!(Path.join([tmp_dir, "..", "escape.yaml"]), """
      kind: WorkflowMap
      metadata:
        name: escape
      spec:
        max_rework_rounds: 1
        jury: []
        ci: ignore
        steps:
          only:
            role: noop
      """)

      # Without the slug guard, `Path.join(root, "../escape.yaml")` would read this out-of-catalog YAML.
      # `cast!` raises BEFORE the Path.join.
      assert_raise ArgumentError, ~r/invalid slug/, fn ->
        Loader.load!("../escape")
      end

      File.rm(Path.join([tmp_dir, "..", "escape.yaml"]))
    end

    test "pipeline name with a slash → REFUSED", %{tmp_dir: _tmp_dir} do
      assert_raise ArgumentError, ~r/invalid slug/, fn ->
        Loader.load!("a/b")
      end
    end

    # `all_tests_pass` is no system fact: the producer's own result would open the gate.
    test "step with needs + inputs + a hard gate citing a pod key → refused, named", %{
      tmp_dir: tmp_dir
    } do
      File.write!(Path.join(tmp_dir, "complex.yaml"), """
      kind: WorkflowMap
      metadata:
        name: complex
      spec:
        max_rework_rounds: 1
        jury: []
        ci: ignore
        steps:
          a:
            role: scout
            outputs:
              - result_id
          b:
            role: archivist
            needs: [a]
            inputs:
              - result_id
            gate:
              type: hard
              rules:
                - all_tests_pass
      """)

      error = assert_raise RuntimeError, fn -> Loader.load!("complex") end

      for said <- [
            "workflow_map complex step b",
            ~s(gate rule "all_tests_pass"),
            "cites `all_tests_pass`, which is not a system fact"
          ] do
        assert error.message =~ said, "#{inspect(said)} not in: #{error.message}"
      end
    end

    test "step with needs + inputs + valid hard gate on a system fact the step produces", %{
      tmp_dir: tmp_dir
    } do
      File.write!(Path.join(tmp_dir, "complex.yaml"), """
      kind: WorkflowMap
      metadata:
        name: complex
      spec:
        max_rework_rounds: 1
        jury: []
        ci: ignore
        steps:
          a:
            role: scout
            outputs:
              - result_id
          b:
            role: archivist
            needs: [a]
            inputs:
              - result_id
            outputs:
              - docs/b.md
            gate:
              type: hard
              rules:
                - outputs_exist AND outputs_non_empty
      """)

      assert %{"steps" => %{"a" => _, "b" => step_b}} = Loader.load!("complex")
      assert step_b["needs"] == ["a"]
      assert step_b["gate"]["type"] == "hard"
    end

    test "valid brief_kind/judge_target/timeout_sec → load OK", %{
      tmp_dir: tmp_dir
    } do
      File.write!(Path.join(tmp_dir, "typed.yaml"), """
      kind: WorkflowMap
      metadata:
        name: typed
      spec:
        max_rework_rounds: 1
        jury: []
        ci: ignore
        steps:
          review:
            role: reviewer
            brief_kind: judge
            judge_target: brief
      """)

      assert %{"steps" => %{"review" => step}} = Loader.load!("typed")
      assert step["brief_kind"] == "judge"
      assert step["judge_target"] == "brief"
    end

    # Schema validation rejects this out-of-vocabulary brief_kind.
    test "out-of-vocab brief_kind → rejected at load (raise)", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "bad_kind.yaml"), """
      kind: WorkflowMap
      metadata:
        name: bad_kind
      spec:
        max_rework_rounds: 1
        jury: []
        ci: ignore
        steps:
          review:
            role: reviewer
            brief_kind: reviewer
      """)

      assert_raise RuntimeError, ~r/schema .*invalid/, fn ->
        Loader.load!("bad_kind")
      end
    end

    # additionalProperties:false — an unknown step field is rejected at load (anti-typo /
    # anti-phantom-field) instead of being silently ignored.
    test "unknown step field → rejected at load (raise)", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "unknown_field.yaml"), """
      kind: WorkflowMap
      metadata:
        name: unknown_field
      spec:
        max_rework_rounds: 1
        jury: []
        ci: ignore
        steps:
          s:
            role: noop
            bogus_field: oops
      """)

      assert_raise RuntimeError, ~r/schema .*invalid/, fn ->
        Loader.load!("unknown_field")
      end
    end

    # A declared output the gate could not match would bounce every run: the card is refused.
    test "a declared output that is not a supported glob → rejected at load (raise)", %{
      tmp_dir: tmp_dir
    } do
      File.write!(Path.join(tmp_dir, "bad_output.yaml"), """
      kind: WorkflowMap
      metadata:
        name: bad_output
      spec:
        max_rework_rounds: 1
        jury: []
        ci: ignore
        steps:
          s:
            role: scribe
            outputs:
              - "audits/x[z-a].json"
      """)

      assert_raise RuntimeError, ~r/step s .*x\[z-a\]/, fn ->
        Loader.load!("bad_output")
      end
    end
  end

  describe "canon_names!/1 — guard enumeration" do
    # Missing and empty roots must not make boot enumeration guards vacuously pass.
    test "missing root → raise naming the root and its config sources", %{tmp_dir: tmp_dir} do
      missing = Path.join(tmp_dir, "nowhere")

      assert_raise RuntimeError, ~r/does not exist/, fn ->
        Loader.canon_names!(workflow_maps_root: missing)
      end
    end

    test "empty catalogue → raise naming the vacuous-truth consequence", %{tmp_dir: tmp_dir} do
      assert_raise RuntimeError, ~r/no \*\.yaml card/, fn ->
        Loader.canon_names!(workflow_maps_root: tmp_dir)
      end
    end

    test "populated catalogue → the same names as canon_names/1", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "one.yaml"), "kind: WorkflowMap\n")

      assert Loader.canon_names!(workflow_maps_root: tmp_dir) == ["one"]
      assert Loader.canon_names(workflow_maps_root: tmp_dir) == ["one"]
    end
  end

  describe "load!/2 — a gate rule cites a system fact the step produces" do
    # JSON is YAML: the card is written from a map, its one step `s` given whole.
    defp write_card!(dir, name, step) do
      card = %{
        "kind" => "WorkflowMap",
        "metadata" => %{"name" => name},
        "spec" => %{
          "max_rework_rounds" => 1,
          "jury" => [],
          "ci" => "ignore",
          "steps" => %{"s" => Map.put_new(step, "role", "engineer")}
        }
      }

      File.write!(Path.join(dir, "#{name}.yaml"), Jason.encode!(card))
    end

    defp refusal(dir, name, step) do
      write_card!(dir, name, step)
      assert_raise(RuntimeError, fn -> Loader.load!(name) end).message
    end

    defp gate(type, rules), do: %{"gate" => %{"type" => type, "rules" => rules}}

    @outputs %{"outputs" => ["docs/x.md"]}

    test "a hard or terminal rule citing a key that is not a system fact is refused, named", %{
      tmp_dir: tmp
    } do
      for {type, rule, id} <- [
            {"hard", "all_tests_pass", "all_tests_pass"},
            {"terminal", "severity_max != critical", "severity_max"},
            {"terminal", "verdict == approve", "verdict"},
            {"hard", "outputs_exist AND outputs_exsit", "outputs_exsit"},
            {"terminal", "true", "true"}
          ] do
        said = refusal(tmp, "podkey", Map.merge(@outputs, gate(type, [rule])))

        assert said =~ "workflow_map podkey step s — gate rule #{inspect(rule)}"
        assert said =~ "cites `#{id}`, which is not a system fact"
        refute said =~ "comparaison mal écrite"
      end
    end

    test "an output fact on a step that declares no `outputs` is refused", %{tmp_dir: tmp} do
      for {type, rule} <- [{"terminal", "outputs_exist"}, {"hard", "outputs_non_empty"}],
          declared <- [%{}, %{"outputs" => []}] do
        said = refusal(tmp, "nooutputs", Map.merge(declared, gate(type, [rule])))

        assert said =~ "workflow_map nooutputs step s — gate rule #{inspect(rule)}"
        assert said =~ "cites the system fact `#{rule}`, which this step does not produce"
        assert said =~ "declares no `outputs`"
      end
    end

    test "the bound on a step viewed for its outputs is refused", %{tmp_dir: tmp} do
      rules = ["outputs_exist", "diff_within_bound"]
      said = refusal(tmp, "both", Map.merge(@outputs, gate("terminal", rules)))

      assert said =~ ~s(workflow_map both step s — gate rule "diff_within_bound")
      assert said =~ "cites the system fact `diff_within_bound`, which this step does not produce"
      assert said =~ "viewed for its outputs"
    end

    # Without a rule citing the output facts, the delivery is viewed against the bound.
    test "the bound alone loads, with or without declared outputs", %{tmp_dir: tmp} do
      for extra <- [%{}, @outputs] do
        write_card!(tmp, "bound", Map.merge(extra, gate("terminal", ["diff_within_bound"])))
        assert %{"steps" => %{"s" => _}} = Loader.load!("bound")
      end
    end

    test "system facts the step produces load, in atoms and comparisons", %{tmp_dir: tmp} do
      for rules <- [
            ["outputs_exist AND outputs_non_empty"],
            ["outputs_exist", "outputs_non_empty == true"],
            ["outputs_exist != false"]
          ] do
        write_card!(tmp, "produced", Map.merge(@outputs, gate("hard", rules)))
        assert %{"steps" => %{"s" => _}} = Loader.load!("produced")
      end
    end

    test "a judge step's rules are refused: a judge's gate evaluates none", %{tmp_dir: tmp} do
      step =
        %{"role" => "reviewer", "brief_kind" => "judge", "judge_target" => "deliverable"}
        |> Map.merge(gate("terminal", ["diff_within_bound"]))

      said = refusal(tmp, "judged", step)
      assert said =~ "cites the system fact `diff_within_bound`, which this step does not produce"
      assert said =~ "`brief_kind: judge`"
    end

    test "a comparison that does not parse is refused as such, before its identifier", %{
      tmp_dir: tmp
    } do
      for {rule, term} <- [
            {"tasks count >= 1", "tasks count >= 1"},
            {"outputs_exist AND outputs exist == true", "outputs exist == true"},
            {">= 1", ">= 1"}
          ] do
        said = refusal(tmp, "malformed", Map.merge(@outputs, gate("hard", [rule])))

        assert said =~ "workflow_map malformed step s — gate rule #{inspect(rule)}"
        assert said =~ "comparaison mal écrite, #{inspect(term)}"
        refute said =~ "not a system fact"
      end
    end

    test "a soft gate's rules are not read: text for its gatekeeper", %{tmp_dir: tmp} do
      rules = ["all_tests_pass", "tasks count >= 1", "outputs_exist"]
      write_card!(tmp, "soft", gate("soft", rules))

      assert %{"steps" => %{"s" => %{"gate" => %{"rules" => ^rules}}}} = Loader.load!("soft")
    end

    test "a terminal gate without rules, or with none, loads", %{tmp_dir: tmp} do
      for g <- [%{"type" => "terminal"}, %{"type" => "terminal", "rules" => []}] do
        write_card!(tmp, "bare", %{"gate" => g})
        assert %{"steps" => %{"s" => _}} = Loader.load!("bare")
      end
    end
  end

  describe "GateRules — the citable facts come from their source" do
    alias Fleet.Workflow.{DocBound, GateRules, StepOutputs}

    test "they are the system keys of StepOutputs and DocBound, nothing else" do
      assert GateRules.citable_facts() == StepOutputs.system_keys() ++ DocBound.system_keys()
    end

    test "a fact withdrawn from its source refuses the card that cited it" do
      for fact <- GateRules.citable_facts() do
        outputs = if fact in StepOutputs.system_keys(), do: ["docs/x.md"], else: nil

        card = %{
          "steps" => %{
            "s" => %{"outputs" => outputs, "gate" => %{"type" => "hard", "rules" => [fact]}}
          }
        }

        assert :ok = GateRules.check(card)

        withdrawn = GateRules.citable_facts() -- [fact]
        assert {:error, "s", ^fact, why} = GateRules.check(card, withdrawn)
        assert why =~ "cites `#{fact}`, which is not a system fact"
      end
    end
  end

  describe "published image — what the boot proved IS what runs" do
    setup do
      on_exit(fn -> Loader.unpublish_all_images() end)
      :ok
    end

    defp write_card(dir, name) do
      File.write!(Path.join(dir, "#{name}.yaml"), """
      kind: WorkflowMap
      metadata:
        name: #{name}
      spec:
        max_rework_rounds: 1
        jury: []
        ci: ignore
        steps:
          only:
            role: noop
      """)
    end

    test "no-opts readers serve the image — a post-boot disk edit is INERT", %{tmp_dir: tmp} do
      write_card(tmp, "steady")
      assert :ok = Loader.publish_image!()

      # Post-publish mutations of the live catalogue: one card rewritten, one added.
      File.write!(Path.join(tmp, "steady.yaml"), """
      kind: WorkflowMap
      metadata:
        name: steady
      spec:
        max_rework_rounds: 9
        jury: [qualifier]
        ci: ignore
        steps:
          a:
            role: noop
          b:
            role: noop
            needs: [a]
      """)

      write_card(tmp, "late")

      # The image, not the disk: the proven single-step card, the proven enumeration.
      assert %{"max_rework_rounds" => 1, "steps" => steps} = Loader.load!("steady")
      assert map_size(steps) == 1
      assert Loader.canon_names() == ["steady"]
      assert Loader.canon_names!() == ["steady"]

      # An existing image refuses unknown names without disk fallback.
      assert_raise RuntimeError, ~r/not in the published catalogue image/, fn ->
        Loader.load!("late")
      end
    end

    test "explicit opts stay a direct disk read (the hermetic path bypasses the image)", %{
      tmp_dir: tmp
    } do
      write_card(tmp, "steady")
      assert :ok = Loader.publish_image!()
      write_card(tmp, "late")

      assert %{"name" => "late"} = Loader.load!("late", workflow_maps_root: tmp)
      assert Loader.canon_names(workflow_maps_root: tmp) == ["late", "steady"]
    end

    test "publish is all-or-nothing: one invalid card → raise, NOTHING published", %{
      tmp_dir: tmp
    } do
      write_card(tmp, "steady")

      File.write!(
        Path.join(tmp, "broken.yaml"),
        "kind: WorkflowMap\nmetadata:\n  name: broken\nspec: {}\n"
      )

      assert_raise RuntimeError, ~r/schema .*invalid/, fn -> Loader.publish_image!() end

      # Tests failure within one directory, not atomicity across catalogues.
      assert Loader.canon_names() == ["broken", "steady"]
    end
  end

  describe "load!/2 — graph validation" do
    # Schema accepts string dependencies; graph validation detects this phantom reference.
    test "workflow_map with a phantom needs (passes the schema) → graph linter raise", %{
      tmp_dir: tmp_dir
    } do
      File.write!(Path.join(tmp_dir, "phantom.yaml"), """
      kind: WorkflowMap
      metadata:
        name: phantom
      spec:
        max_rework_rounds: 1
        jury: []
        ci: ignore
        steps:
          a:
            role: noop
          b:
            role: noop
            needs: [typo]
      """)

      assert_raise RuntimeError, ~r/phantom edge/, fn ->
        Loader.load!("phantom")
      end
    end

    # Require a nonempty bundled catalogue and load every card through schema and graph checks.
    test "all canon workflow_maps pass the linter" do
      canon_dir = Application.app_dir(:lcars_fleet, "priv/catalogue/workflow/workflow_maps")

      names =
        canon_dir
        |> File.ls!()
        |> Enum.filter(&String.ends_with?(&1, ".yaml"))
        |> Enum.map(&Path.basename(&1, ".yaml"))

      refute names == [], "no canon workflow_map found in #{canon_dir}"

      for name <- names do
        assert %{"name" => _, "steps" => _} = Loader.load!(name, workflow_maps_root: canon_dir)
      end
    end
  end
end
