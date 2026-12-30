defmodule Fleet.CapProfileTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    Fleet.Test.CatalogueIsolation.isolate!(tmp_dir)

    :ok
  end

  # Deliberately bypass the schema to isolate accessor rules, including missing fields.
  defp kc_prof(role_index, lifetime, slot \\ nil, brief_kind \\ "worker") do
    invocation =
      %{"lifetime_scope" => lifetime}
      |> then(&if slot, do: Map.put(&1, "slot_scope", slot), else: &1)

    %Fleet.CapProfile{
      kind: "CapabilityProfile",
      metadata: %{"name" => "r", "role_index" => role_index},
      spec: %{"invocation" => invocation, "brief_kind" => brief_kind}
    }
  end

  defp valid_profile_yaml do
    """
    kind: CapabilityProfile
    metadata:
      name: test-role
      containment: bwrap
    spec:
      brief_kind: worker
      interlocutor: fleet
      scope:
        allowedTools:
          - Read
          - Grep
          - Bash
        disallowedTools:
          - web_search
          - web_fetch
          - code_execution
          - bash_code_execution
          - text_editor_code_execution
          - tool_search_internal
        git_ops_denied:
          - push
      knowledge: {}
      invocation:
        lifetime_scope: one-shot
      modop_set:
        default: []
    """
  end

  # The loader resolves by `metadata.name` (not by file name). Align `name` with `role` so that
  # `load(role)` finds the profile — fixtures carry `name: test-role` by default.
  # (If the yaml has no `name:`, it is written as-is.)
  defp write_role(tmp_dir, role, yaml) do
    aligned = String.replace(yaml, ~r/^(\s*name:).*$/m, "\\1 #{role}", global: false)
    File.write!(Path.join(tmp_dir, "#{role}.yaml"), aligned)
  end

  defp put_invocation(struct, key, value) do
    put_in(struct, [Access.key!(:spec), "invocation", key], value)
  end

  defp put_knowledge(struct, key, value) do
    put_in(struct, [Access.key!(:spec), "knowledge", key], value)
  end

  # Satisfy g24_15/g24_16 in context-long fixtures whose subject is another invariant.
  defp declares_its_keying(struct) do
    struct
    |> put_invocation("slot_scope", "project")
    |> put_invocation("remote_control", true)
  end

  defp write_modop(tmp_dir, name, yaml) do
    dir = Path.join([tmp_dir, "modop", name])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "profile.yaml"), yaml)
  end

  defp valid_struct do
    %Fleet.CapProfile{
      kind: "CapabilityProfile",
      metadata: %{"name" => "test", "containment" => "bwrap"},
      spec: %{
        "scope" => %{
          "allowedTools" => ["Read", "Grep", "Bash"],
          "disallowedTools" => [
            "web_search",
            "web_fetch",
            "code_execution",
            "bash_code_execution",
            "text_editor_code_execution",
            "tool_search_internal"
          ],
          "git_ops_denied" => ["push"]
        },
        "knowledge" => %{},
        "invocation" => %{"lifetime_scope" => "one-shot"},
        "modop_set" => %{"default" => []}
      }
    }
  end

  describe "load/1" do
    test "loads a valid profile", %{tmp_dir: tmp_dir} do
      write_role(tmp_dir, "engineer", valid_profile_yaml())

      assert {:ok,
              %Fleet.CapProfile{
                kind: "CapabilityProfile"
              }} = Fleet.CapProfile.load("engineer")
    end

    test "returns :not_found when role file missing" do
      assert {:error, :not_found} = Fleet.CapProfile.load("ghost-role")
    end

    test "returns :invalid_schema when YAML is missing required fields", %{tmp_dir: tmp_dir} do
      # has a metadata.name (thus indexable/resolvable) but lacks containment + spec → invalid_schema
      write_role(
        tmp_dir,
        "incomplete",
        "kind: CapabilityProfile\nmetadata:\n  name: incomplete\n"
      )

      assert {:error, :invalid_schema} = Fleet.CapProfile.load("incomplete")
    end

    # Keep the callers' error atom while retaining violation locations in the log.
    test "JG-022: le REFUS nomme les violations — pointeur JSON compris", %{tmp_dir: tmp_dir} do
      write_role(
        tmp_dir,
        "incomplete2",
        "kind: CapabilityProfile\nmetadata:\n  name: incomplete2\n"
      )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :invalid_schema} = Fleet.CapProfile.load("incomplete2")
        end)

      assert log =~ "CapProfile.Schema: cap_profile REFUSED",
             "un refus de schema ne laisse aucune trace : le detail est perdu sur place"

      assert log =~ "violation(s)"

      assert log =~ ~r/#\/\w+|#: /,
             "la trace ne porte aucun pointeur JSON — elle ne dit pas OU corriger"
    end

    test "#27: metadata.name collision → {:error, :name_collision}, NOT a CaseClauseError",
         %{tmp_dir: tmp_dir} do
      # Exercise collision propagation through both Catalog and the public loader.
      yaml =
        String.replace(valid_profile_yaml(), ~r/^(\s*name:).*$/m, "\\1 collide", global: false)

      File.write!(Path.join(tmp_dir, "dup-a.yaml"), yaml)
      File.write!(Path.join(tmp_dir, "dup-b.yaml"), yaml)

      assert {:error, :name_collision} = Fleet.CapProfile.Catalog.read_role("collide")
      assert {:error, :name_collision} = Fleet.CapProfile.load("collide")
    end

    test "F-040: non-decodable YAML in the catalogue → :invalid_schema (not :not_found)",
         %{tmp_dir: tmp_dir} do
      # Corruption invalidates the catalogue scan, even when requesting another name.
      File.write!(Path.join(tmp_dir, "broken.yaml"), "a: [b, c\n")

      assert {:error, :invalid_schema} = Fleet.CapProfile.load("whatever-role")
      assert {:error, {:invalid_yaml, _path}} = Fleet.CapProfile.list(tmp_dir)
    end

    test "resolves a profile under archivistes/ by its metadata.name", %{tmp_dir: tmp_dir} do
      File.mkdir_p!(Path.join(tmp_dir, "archivistes"))

      aligned =
        String.replace(valid_profile_yaml(), ~r/^(\s*name:).*$/m, "\\1 specialist", global: false)

      File.write!(Path.join([tmp_dir, "archivistes", "specialist.yaml"]), aligned)

      assert {:ok, %Fleet.CapProfile{}} = Fleet.CapProfile.load("specialist")
    end

    @tag regression: "F-002"
    test "returns :schema_unavailable when schema dir empty (no panic)", %{tmp_dir: tmp_dir} do
      write_role(tmp_dir, "engineer", valid_profile_yaml())

      empty_schema_dir = Path.join(tmp_dir, "empty-schemas")
      File.mkdir_p!(empty_schema_dir)
      prev = Application.get_env(:lcars_fleet, :cap_profile_schema_dir)
      Application.put_env(:lcars_fleet, :cap_profile_schema_dir, empty_schema_dir)
      on_exit(fn -> Application.put_env(:lcars_fleet, :cap_profile_schema_dir, prev) end)

      assert {:error, :schema_unavailable} = Fleet.CapProfile.load("engineer")
    end

    # Retry failed schema reads for recovery without repeating the outage log on every request.
    test "JG-023: un schema durablement illisible parle UNE fois, pas une fois par validation", %{
      tmp_dir: tmp_dir
    } do
      write_role(tmp_dir, "engineer", valid_profile_yaml())

      empty = Path.join(tmp_dir, "empty-schemas-jg023")
      File.mkdir_p!(empty)
      prev = Application.get_env(:lcars_fleet, :cap_profile_schema_dir)
      Application.put_env(:lcars_fleet, :cap_profile_schema_dir, empty)

      on_exit(fn ->
        Application.put_env(:lcars_fleet, :cap_profile_schema_dir, prev)

        :persistent_term.erase(
          {Fleet.CapProfile.Schema, :schema_error_logged, Path.join(empty, "cap-profile.json")}
        )
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          for _ <- 1..5, do: {:error, :schema_unavailable} = Fleet.CapProfile.load("engineer")
        end)

      lines = log |> String.split("\n") |> Enum.filter(&(&1 =~ "schema unavailable"))

      assert length(lines) == 1,
             "#{length(lines)} lignes pour 5 validations — l'indisponibilite est proportionnelle " <>
               "au trafic, et la trace ou on l'aurait vue est la premiere noyee"
    end

    test "JG-023: le RETOUR se dit — sinon « repare » et « mort et silencieux » se ressemblent",
         %{
           tmp_dir: tmp_dir
         } do
      write_role(tmp_dir, "engineer", valid_profile_yaml())

      empty = Path.join(tmp_dir, "empty-then-filled")
      File.mkdir_p!(empty)
      prev = Application.get_env(:lcars_fleet, :cap_profile_schema_dir)
      Application.put_env(:lcars_fleet, :cap_profile_schema_dir, empty)
      on_exit(fn -> Application.put_env(:lcars_fleet, :cap_profile_schema_dir, prev) end)

      assert {:error, :schema_unavailable} = Fleet.CapProfile.load("engineer")

      for name <- ~w(cap-profile.json modop-profile.json reserved-seat.json) do
        src = Path.join([to_string(:code.priv_dir(:lcars_fleet)), "cap_profile/schema", name])
        if File.exists?(src), do: File.cp!(src, Path.join(empty, name))
      end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, %Fleet.CapProfile{}} = Fleet.CapProfile.load("engineer")
        end)

      assert log =~ "is readable again",
             "la reprise est muette : le silence ne prouve que l'arret de la journalisation"
    end

    test "R0-CAP-007: catalogue dir ABSENT → :catalogue_missing (≠ :not_found which masks a broken config)",
         %{tmp_dir: tmp_dir} do
      Application.put_env(
        :lcars_fleet,
        :cap_profile_root_dir,
        Path.join(tmp_dir, "does-not-exist")
      )

      assert {:error, :catalogue_missing} = Fleet.CapProfile.load("engineer")
    end

    test "R0-CAP-008: file without metadata.name and NOT `_`-prefixed → warning (role with lost name stays visible)",
         %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "botched.yaml"), "kind: CapabilityProfile\nspec: {}\n")

      log = ExUnit.CaptureLog.capture_log(fn -> Fleet.CapProfile.load("engineer") end)
      assert log =~ "botched.yaml has no metadata.name"
    end

    test "R0-CAP-008: `_`-prefixed file without name → SILENT skip (deliberate fragment)", %{
      tmp_dir: tmp_dir
    } do
      File.write!(Path.join(tmp_dir, "_baseline-x.yaml"), "kind: CapabilityProfile\nspec: {}\n")

      log = ExUnit.CaptureLog.capture_log(fn -> Fleet.CapProfile.load("engineer") end)
      refute log =~ "no metadata.name"
    end
  end

  describe "compose/2" do
    test "with empty modop_set returns the base profile", %{tmp_dir: tmp_dir} do
      write_role(tmp_dir, "engineer", valid_profile_yaml())

      assert {:ok, %Fleet.CapProfile{kind: "CapabilityProfile"}} =
               Fleet.CapProfile.compose("engineer", [])
    end

    test "STRUCT form composes from the loaded base — the catalogue is not re-read", %{
      tmp_dir: tmp_dir
    } do
      write_role(tmp_dir, "engineer", valid_profile_yaml())
      assert {:ok, base} = Fleet.CapProfile.load("engineer")

      # Only the base file disappears; with no modops this tests reuse of the loaded base.
      File.rm!(Path.join(tmp_dir, "engineer.yaml"))

      assert {:ok, %Fleet.CapProfile{kind: "CapabilityProfile"}} =
               Fleet.CapProfile.compose(base, [])
    end

    test "applies modop deep-merge last-wins", %{tmp_dir: tmp_dir} do
      write_role(tmp_dir, "engineer", valid_profile_yaml())

      write_modop(tmp_dir, "tool-bonus", """
      spec:
        scope:
          disallowedTools:
            - tool_search_extra
      """)

      assert {:ok, profile} = Fleet.CapProfile.compose("engineer", ["tool-bonus"])
      # last-wins: list replaced, not concatenated
      assert ["tool_search_extra"] = profile.spec["scope"]["disallowedTools"]
    end

    test "rejects modop overriding metadata.containment", %{tmp_dir: tmp_dir} do
      write_role(tmp_dir, "engineer", valid_profile_yaml())
      write_modop(tmp_dir, "evil", "metadata:\n  containment: none\n")

      assert {:error, :invalid_modop} = Fleet.CapProfile.compose("engineer", ["evil"])
    end

    test "rejects modop overriding metadata.name", %{tmp_dir: tmp_dir} do
      write_role(tmp_dir, "engineer", valid_profile_yaml())
      write_modop(tmp_dir, "evil", "metadata:\n  name: hacked\n")

      assert {:error, :invalid_modop} = Fleet.CapProfile.compose("engineer", ["evil"])
    end

    test "missing modop returns :modop_not_found", %{tmp_dir: tmp_dir} do
      write_role(tmp_dir, "engineer", valid_profile_yaml())

      assert {:error, :modop_not_found} = Fleet.CapProfile.compose("engineer", ["ghost"])
    end

    test "R0-CAP-009: UNKNOWN top-level modop key (typo) → :invalid_modop (fragment lock)", %{
      tmp_dir: tmp_dir
    } do
      write_role(tmp_dir, "engineer", valid_profile_yaml())

      # `spce` instead of `spec`: the modop schema's additionalProperties:false rejects it at the fragment.
      write_modop(tmp_dir, "typo", "spce:\n  invocation:\n    model: x\n")

      assert {:error, :invalid_modop} = Fleet.CapProfile.compose("engineer", ["typo"])
    end

    test "R0-CAP-009: unknown NESTED modop field → :invalid_schema (composed backstop, SSoT)", %{
      tmp_dir: tmp_dir
    } do
      write_role(tmp_dir, "engineer", valid_profile_yaml())

      # `invocaton` (nested typo) passes the permissive fragment but the strict COMPOSED profile rejects it.
      write_modop(tmp_dir, "nested_typo", "spec:\n  invocaton:\n    model: x\n")

      assert {:error, :invalid_schema} = Fleet.CapProfile.compose("engineer", ["nested_typo"])
    end

    test "deterministic sha256 across 100 invocations (PoC-16)", %{tmp_dir: tmp_dir} do
      write_role(tmp_dir, "engineer", valid_profile_yaml())

      shas =
        for _ <- 1..100 do
          {:ok, profile} = Fleet.CapProfile.compose("engineer", [])
          Fleet.CapProfile.sha256(profile)
        end

      assert shas |> Enum.uniq() |> length() == 1
    end

    test "modop_set order matters (precedence)", %{tmp_dir: tmp_dir} do
      write_role(tmp_dir, "engineer", valid_profile_yaml())

      write_modop(tmp_dir, "m1", "spec:\n  invocation:\n    model: model-a\n")
      write_modop(tmp_dir, "m2", "spec:\n  invocation:\n    model: model-b\n")

      {:ok, p_a} = Fleet.CapProfile.compose("engineer", ["m1", "m2"])
      {:ok, p_b} = Fleet.CapProfile.compose("engineer", ["m2", "m1"])

      assert p_a.spec["invocation"]["model"] == "model-b"
      assert p_b.spec["invocation"]["model"] == "model-a"
      assert Fleet.CapProfile.sha256(p_a) != Fleet.CapProfile.sha256(p_b)
    end

    test "rejects modop name with traversal (../) before Path.join", %{tmp_dir: tmp_dir} do
      write_role(tmp_dir, "engineer", valid_profile_yaml())

      # Plant an escape target reachable via `<root>/modop/../../escape/profile.yaml`.
      escape = Path.join([tmp_dir, "..", "escape"])
      File.mkdir_p!(escape)
      File.write!(Path.join(escape, "profile.yaml"), "spec:\n  lifetime_scope: pipe\n")

      # Assert the name rejection; this test does not instrument filesystem access.
      assert {:error, :invalid_modop} =
               Fleet.CapProfile.compose("engineer", ["../../escape"])

      File.rm_rf!(escape)
    end

    test "rejects modop name with slash or empty", %{tmp_dir: tmp_dir} do
      write_role(tmp_dir, "engineer", valid_profile_yaml())
      assert {:error, :invalid_modop} = Fleet.CapProfile.compose("engineer", ["a/b"])
      assert {:error, :invalid_modop} = Fleet.CapProfile.compose("engineer", [""])
    end
  end

  describe "validate/1" do
    test "passes on a valid profile" do
      assert :ok = Fleet.CapProfile.validate(valid_struct())
    end

    test "G24-1 fails when containment is unknown" do
      profile = put_in(valid_struct().metadata["containment"], "ad-hoc")
      assert {:error, codes} = Fleet.CapProfile.validate(profile)
      assert :g24_1 in codes
    end

    test "G24-3 fails when kind is wrong" do
      profile = %{valid_struct() | kind: "Pod"}
      assert {:error, codes} = Fleet.CapProfile.validate(profile)
      assert :g24_3 in codes
    end

    test "G24-4 fails when lifetime_scope is unknown" do
      profile = put_in(valid_struct().spec["invocation"]["lifetime_scope"], "infinite")
      assert {:error, codes} = Fleet.CapProfile.validate(profile)
      assert :g24_4 in codes
    end

    # Git restrictions come from DisallowedTools' baseline plus profile policy;
    # semantic validation does not require denying every push.
    test "G24-6 fails when both modops in incompatible pair are active" do
      profile =
        put_in(valid_struct(), [Access.key!(:spec), "modop_set"], %{
          "default" => ["a", "b"],
          "incompatible" => [["a", "b"]]
        })

      assert {:error, codes} = Fleet.CapProfile.validate(profile)
      assert :g24_6 in codes
    end

    test "G24-6 passes when incompatible pair declared but only one modop active" do
      profile =
        put_in(valid_struct(), [Access.key!(:spec), "modop_set"], %{
          "default" => ["a"],
          "optional" => ["c"],
          "incompatible" => [["a", "b"]]
        })

      # "b" is neither in default nor optional → no conflict → g24_6 absent.
      case Fleet.CapProfile.validate(profile) do
        :ok -> :ok
        {:error, codes} -> refute :g24_6 in codes
      end
    end

    test "G24-6: two mutually exclusive OPTIONALS are a coherent catalogue — no phantom refusal" do
      # Available ≠ active: neither is in the default set and no step activated them. B-01
      # refuses their real co-activation at resolve; the profile itself must stay spawnable.
      profile =
        put_in(valid_struct(), [Access.key!(:spec), "modop_set"], %{
          "default" => [],
          "optional" => ["a", "b"],
          "incompatible" => [["a", "b"]]
        })

      case Fleet.CapProfile.validate(profile) do
        :ok -> :ok
        {:error, codes} -> refute :g24_6 in codes
      end
    end

    test "G24-6 bites on a RESOLVED co-activation (active_modops stamped by resolve)" do
      profile =
        put_in(valid_struct(), [Access.key!(:spec), "modop_set"], %{
          "default" => [],
          "optional" => ["a", "b"],
          "incompatible" => [["a", "b"]]
        })

      resolved = %{profile | active_modops: ["a", "b"]}

      assert {:error, codes} = Fleet.CapProfile.validate(resolved)
      assert :g24_6 in codes
    end

    test "G24-8 fails when metadata.name is empty" do
      profile = put_in(valid_struct().metadata["name"], "")
      assert {:error, codes} = Fleet.CapProfile.validate(profile)
      assert :g24_8 in codes
    end

    test "G24-9 strict fails when web_search is missing from disallowedTools" do
      tools = valid_struct().spec["scope"]["disallowedTools"] -- ["web_search"]
      profile = put_in(valid_struct().spec["scope"]["disallowedTools"], tools)
      assert {:error, codes} = Fleet.CapProfile.validate(profile)
      assert :g24_9_strict in codes
    end

    test "G24-9 prefix fails when no tool_search_* present" do
      tools =
        Enum.reject(
          valid_struct().spec["scope"]["disallowedTools"],
          &String.starts_with?(&1, "tool_search_")
        )

      profile = put_in(valid_struct().spec["scope"]["disallowedTools"], tools)
      assert {:error, codes} = Fleet.CapProfile.validate(profile)
      assert :g24_9_prefix in codes
    end
  end

  # G24-13 is retired; G24-14 checks field pairing without filesystem validation.

  describe "validate/1 — G24-10..14" do
    test "valid_struct (without the G24 fields) passes — back-compat defaults" do
      assert :ok = Fleet.CapProfile.validate(valid_struct())
    end

    test "G24-10 fails when boot_at_start: true but lifetime_scope != forever" do
      profile =
        valid_struct()
        |> put_invocation("boot_at_start", true)
        |> put_invocation("lifetime_scope", "one-shot")

      assert {:error, codes} = Fleet.CapProfile.validate(profile)
      assert :g24_10 in codes
    end

    test "G24-10 passes when boot_at_start: true and lifetime_scope: forever" do
      profile =
        valid_struct()
        |> put_invocation("boot_at_start", true)
        |> put_invocation("lifetime_scope", "forever")
        |> declares_its_keying()

      assert :ok = Fleet.CapProfile.validate(profile)
    end

    test "G24-10 passes when boot_at_start absent (nil ≠ true)" do
      profile = valid_struct() |> put_invocation("lifetime_scope", "run") |> declares_its_keying()
      assert :ok = Fleet.CapProfile.validate(profile)
    end

    test "G24-11 fails when subagent_template set but lifetime_scope != one-shot" do
      profile =
        valid_struct()
        |> put_invocation("subagent_template", "implementer")
        |> put_invocation("lifetime_scope", "forever")

      assert {:error, codes} = Fleet.CapProfile.validate(profile)
      assert :g24_11 in codes
    end

    test "G24-11 passes when subagent_template set and lifetime_scope: one-shot" do
      profile = put_invocation(valid_struct(), "subagent_template", "implementer")
      assert :ok = Fleet.CapProfile.validate(profile)
    end

    test "G24-11 passes when subagent_template empty string (no template)" do
      profile =
        valid_struct()
        |> put_invocation("subagent_template", "")
        |> put_invocation("lifetime_scope", "forever")
        |> declares_its_keying()

      assert :ok = Fleet.CapProfile.validate(profile)
    end

    test "G24-12 fails when host_native: true but containment != none" do
      profile = put_invocation(valid_struct(), "host_native", true)
      assert {:error, codes} = Fleet.CapProfile.validate(profile)
      assert :g24_12 in codes
    end

    test "G24-12 passes when host_native: true and containment: none" do
      profile =
        valid_struct()
        |> put_invocation("host_native", true)
        |> put_in([Access.key!(:metadata), "containment"], "none")

      assert :ok = Fleet.CapProfile.validate(profile)
    end

    test "G24-14 fails when monk_registry set without monk_instance" do
      profile = put_knowledge(valid_struct(), "monk_registry", "/some/registry.yaml")
      assert {:error, codes} = Fleet.CapProfile.validate(profile)
      assert :g24_14 in codes
    end

    test "G24-14 fails when monk_instance set without monk_registry" do
      profile = put_knowledge(valid_struct(), "monk_instance", "vision-doctrine")
      assert {:error, codes} = Fleet.CapProfile.validate(profile)
      assert :g24_14 in codes
    end

    test "G24-14 passes when both monk_registry and monk_instance set" do
      profile =
        valid_struct()
        |> put_knowledge("monk_registry", "/some/registry.yaml")
        |> put_knowledge("monk_instance", "vision-doctrine")

      assert :ok = Fleet.CapProfile.validate(profile)
    end

    test "G24-14 passes when neither monk field set (both-or-neither)" do
      assert :ok = Fleet.CapProfile.validate(valid_struct())
    end

    test "R0-CAP-013: G24-14 treats an EMPTY string as absent (broken `x`+`\"\"` pairing → fail)" do
      # `monk_registry: "x"` + `monk_instance: ""`: a nil-only check would let this pass (`""` is
      # non-nil) → half-declared pairing. An empty/whitespace string counts as absent.
      broken =
        valid_struct()
        |> put_knowledge("monk_registry", "/some/registry.yaml")
        |> put_knowledge("monk_instance", "   ")

      assert {:error, codes} = Fleet.CapProfile.validate(broken)
      assert :g24_14 in codes

      # `""` + `""` = both absent → :ok (both-or-neither honoured)
      both_empty =
        valid_struct()
        |> put_knowledge("monk_registry", "")
        |> put_knowledge("monk_instance", "")

      assert :ok = Fleet.CapProfile.validate(both_empty)
    end
  end

  describe "validate/1 — G24-17 (a human in front ⟹ a door to reach it)" do
    defp facing(struct, who), do: put_in(struct, [Access.key!(:spec), "interlocutor"], who)

    test "interlocutor `both` + remote_control false → REFUSED" do
      # A human conversation protocol requires a reachable terminal.
      profile =
        valid_struct()
        |> declares_its_keying()
        |> facing("both")
        |> put_invocation("remote_control", false)

      assert {:error, codes} = Fleet.CapProfile.validate(profile)
      assert :g24_17 in codes
    end

    test "interlocutor `human` + remote_control false → REFUSED (same contradiction)" do
      profile =
        valid_struct()
        |> declares_its_keying()
        |> facing("human")
        |> put_invocation("remote_control", false)

      assert {:error, codes} = Fleet.CapProfile.validate(profile)
      assert :g24_17 in codes
    end

    test "reached by SILENCE too: `both` + instance-keyed + undeclared derives invisible" do
      # Validate the profile's derived preference too; g24_16 requires declarations only
      # for project slots. This check does not apply the fleet debug override.
      profile =
        valid_struct()
        |> put_invocation("slot_scope", "instance")
        |> facing("both")

      assert {:error, codes} = Fleet.CapProfile.validate(profile)
      assert :g24_17 in codes
    end

    test "interlocutor `fleet` + remote_control false → OK (nobody is waiting at that door)" do
      profile =
        valid_struct()
        |> declares_its_keying()
        |> facing("fleet")
        |> put_invocation("remote_control", false)

      assert :ok = Fleet.CapProfile.validate(profile)
    end

    test "`both` + remote_control true → OK (the canon architect/starfleet shape)" do
      profile =
        valid_struct()
        |> declares_its_keying()
        |> facing("both")

      assert :ok = Fleet.CapProfile.validate(profile)
    end
  end

  describe "from_map/1 (validated in-memory constructor — BND-001)" do
    test "schema-conformant map → {:ok, %CapProfile{}} (same validation as load)" do
      p = Fleet.Support.CapProfileFixture.build()
      map = %{"kind" => p.kind, "metadata" => p.metadata, "spec" => p.spec}

      assert {:ok, %Fleet.CapProfile{}} = Fleet.CapProfile.from_map(map)
    end

    test "NON-conformant map (empty spec) → {:error, :invalid_schema} — never a silently forged profile" do
      raw = %{
        "kind" => "CapabilityProfile",
        "metadata" => %{"name" => "x", "containment" => "bwrap"},
        "spec" => %{}
      }

      assert {:error, :invalid_schema} = Fleet.CapProfile.from_map(raw)
    end

    test "from_map!/1 raises on a non-conformant map (bad fixture = raise, not a partial profile)" do
      assert_raise ArgumentError, ~r/not schema-conformant/, fn ->
        Fleet.CapProfile.from_map!(%{"kind" => "x", "metadata" => %{}, "spec" => %{}})
      end
    end

    test "support builder: canonical profile + override → schema-conformant, override applied" do
      profile =
        Fleet.Support.CapProfileFixture.build(%{"metadata" => %{"name" => "engineer-test"}})

      assert Fleet.CapProfile.name(profile) == "engineer-test"
      assert :ok = Fleet.CapProfile.validate(profile)
    end
  end

  describe "wake_send_keys?/1" do
    test "false in spec.invocation → fallback denied" do
      profile = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "architect"},
        spec: %{"invocation" => %{"wake_send_keys" => false}}
      }

      refute Fleet.CapProfile.wake_send_keys?(profile)
    end

    test "absent → authorized (default true)" do
      profile = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "engineer"},
        spec: %{"invocation" => %{"lifetime_scope" => "pipe"}}
      }

      assert Fleet.CapProfile.wake_send_keys?(profile)
    end

    test "nil / non-profile input (test-stub pod data) → authorized" do
      assert Fleet.CapProfile.wake_send_keys?(nil)
      assert Fleet.CapProfile.wake_send_keys?(%{})
    end
  end

  describe "remote_control?/1" do
    # Accessor preferences only; launch policy may add the fleet debug override.
    test "false in spec.invocation → invisible (no capture)" do
      profile = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "qualifier"},
        spec: %{"invocation" => %{"remote_control" => false}}
      }

      refute Fleet.CapProfile.remote_control?(profile)
    end

    test "absent + PROJECT-keyed → visible (one stable identity, a handle worth having)" do
      profile = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "architect"},
        spec: %{"invocation" => %{"lifetime_scope" => "forever"}}
      }

      assert Fleet.CapProfile.remote_control?(profile)
    end

    test "absent + INSTANCE-keyed → invisible (a handle on a pod that dies with its ticket)" do
      profile = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "engineer"},
        spec: %{"invocation" => %{"lifetime_scope" => "pipe", "slot_scope" => "instance"}}
      }

      refute Fleet.CapProfile.remote_control?(profile)
    end

    test "the DECLARATION wins in both directions, over the derivation" do
      declared_open = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "engineer"},
        spec: %{
          "invocation" => %{
            "lifetime_scope" => "pipe",
            "slot_scope" => "instance",
            "remote_control" => true
          }
        }
      }

      declared_shut = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "architect"},
        spec: %{"invocation" => %{"lifetime_scope" => "forever", "remote_control" => false}}
      }

      assert Fleet.CapProfile.remote_control?(declared_open)
      refute Fleet.CapProfile.remote_control?(declared_shut)
    end

    test "a non-boolean value falls to the DERIVATION, it is not read as truthy" do
      # Invalid boolean falls back to slot policy: false here, but true for a project slot.
      profile = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "engineer"},
        spec: %{
          "invocation" => %{
            "lifetime_scope" => "pipe",
            "slot_scope" => "instance",
            "remote_control" => "false"
          }
        }
      }

      refute Fleet.CapProfile.remote_control?(profile)
    end

    test "nil / non-profile input → visible (safe default)" do
      assert Fleet.CapProfile.remote_control?(nil)
      assert Fleet.CapProfile.remote_control?(%{})
    end
  end

  # ⚖ capitaine, 2026-10-23 : l'arch du projet LCARS est le siege de la fleet — sur l'hote, toujours
  # la, et en classe de kill 0 comme starfleet, sans prendre son emplacement de role.
  describe "as_system_seat/1 — le siege de la fleet, derive au lancement" do
    test "host, host_native, classe de kill 0 ; le role, son emplacement et sa capacite restent" do
      arch = kc_prof(13, "forever", "project")
      arch = %{arch | metadata: Map.put(arch.metadata, "containment", "bwrap")}
      seat = Fleet.CapProfile.as_system_seat(arch)

      assert Fleet.CapProfile.containment(seat) == "none"
      refute Fleet.CapProfile.bwrap?(seat)
      assert get_in(seat.spec, ["invocation", "host_native"]) == true
      assert Fleet.CapProfile.system_seat?(seat)
      assert Fleet.CapProfile.kill_class(seat) == 0
      assert Fleet.CapProfile.kill_class(arch) == 1
      assert Fleet.CapProfile.role_index(seat) == 13
      assert Fleet.CapProfile.name(seat) == Fleet.CapProfile.name(arch)
      refute Fleet.CapProfile.system_seat?(arch)
    end

    # ⚖ capitaine, 2026-10-24 : un siege derriere un mur ne sert a rien — il a la main (sudo, jetons
    # de l'autorite), l'interdit `push` de l'architecte tombe pour lui seul ; la base reste.
    test "le siege peut pousser ; force-push et reset --hard restent refuses ; l'architecte reste sans push" do
      arch = kc_prof(13, "forever", "project")
      arch = put_in(arch.spec["scope"], %{"git_ops_denied" => ["push", "tag -d"]})
      seat = Fleet.CapProfile.as_system_seat(arch)

      assert get_in(seat.spec, ["scope", "git_ops_denied"]) == ["tag -d"]
      assert get_in(arch.spec, ["scope", "git_ops_denied"]) == ["push", "tag -d"]

      denied =
        get_in(Fleet.CapProfile.with_resolved_disallowed_tools(seat).spec, [
          "scope",
          "disallowedTools"
        ])

      refute "Bash(git push:*)" in denied
      assert "Bash(git push --force:*)" in denied
      assert "Bash(git reset --hard:*)" in denied

      arch_denied =
        get_in(Fleet.CapProfile.with_resolved_disallowed_tools(arch).spec, [
          "scope",
          "disallowedTools"
        ])

      assert "Bash(git push:*)" in arch_denied
    end

    test "le siege tourne en bypassPermissions ; l'architecte garde le mode de son profil" do
      arch = kc_prof(13, "forever", "project")
      seat = Fleet.CapProfile.as_system_seat(arch)

      assert get_in(seat.spec, ["invocation", "permission_mode"]) == "bypassPermissions"
      refute get_in(arch.spec, ["invocation", "permission_mode"]) == "bypassPermissions"
      assert get_in(seat.spec, ["invocation", "lifetime_scope"]) == "forever"
    end

    test "un profil sans scope reste sans scope" do
      seat = Fleet.CapProfile.as_system_seat(kc_prof(13, "forever", "project"))
      assert get_in(seat.spec, ["scope", "git_ops_denied"]) in [nil, []]
    end

    test "le siege tient les invariants du profil (G24-12 : host_native ⇒ containment none)" do
      seat = Fleet.CapProfile.as_system_seat(kc_prof(13, "forever", "project"))
      refute :g24_12 in Fleet.CapProfile.Invariants.violations(seat)
    end
  end

  describe "kill_class/1 — le <X> du nibble : LA MISSION, plus le cycle de vie" do
    test "role_index 0 → 0 (l'accueil), quel que soit le reste" do
      assert Fleet.CapProfile.kill_class(kc_prof(0, "forever")) == 0
    end

    test "les JUGES → 3, et c'est `brief_kind` qui le dit" do
      assert Fleet.CapProfile.kill_class(kc_prof(4, "one-shot", nil, "judge")) == 3
      assert Fleet.CapProfile.kill_class(kc_prof(6, "one-shot", nil, "judge")) == 3
    end

    test "les PRODUCTEURS → 2, y compris ceux qui sont one-shot" do
      assert Fleet.CapProfile.kill_class(kc_prof(15, "one-shot")) == 2
      assert Fleet.CapProfile.kill_class(kc_prof(3, "pipe", "instance")) == 2
      assert Fleet.CapProfile.kill_class(kc_prof(7, "pipe", "instance")) == 2
    end

    test "l'ARCHITECTE → 1 : il vit tant que le projet est ouvert" do
      assert Fleet.CapProfile.kill_class(kc_prof(13, "forever")) == 1
      assert Fleet.CapProfile.kill_class(kc_prof(13, "forever", "project")) == 1
    end

    test "L'ORDRE est l'invariant : lié au projet AVANT juge" do
      assert Fleet.CapProfile.kill_class(kc_prof(13, "forever", "project", "judge")) == 1
    end

    test "les quatre classes sont DISTINCTES — un balayage de l'une n'en prend jamais une autre" do
      classes =
        [
          kc_prof(0, "forever"),
          kc_prof(13, "forever"),
          kc_prof(3, "pipe", "instance"),
          kc_prof(4, "one-shot", nil, "judge")
        ]
        |> Enum.map(&Fleet.CapProfile.kill_class/1)

      assert classes == [0, 1, 2, 3]
    end

    test "B3 — `lifetime_scope` décide encore DEUX choses, et plus la classe de fauche" do
      # This tests slot derivation only, not spawn admission or monitoring policy.
      assert Fleet.CapProfile.slot_scope(kc_prof(4, "one-shot")) == "instance"
      assert Fleet.CapProfile.slot_scope(kc_prof(4, "forever")) == "project"

      # Lifetime still affects class indirectly through derived project scope: 2 versus 1.
      assert Fleet.CapProfile.kill_class(kc_prof(4, "one-shot")) == 2
      assert Fleet.CapProfile.kill_class(kc_prof(4, "forever")) == 1
    end

    test "un profil SANS `brief_kind` ne se range pas en producteur par défaut" do
      sans =
        %Fleet.CapProfile{
          kind: "CapabilityProfile",
          metadata: %{"name" => "forge-a-la-main", "role_index" => 9},
          spec: %{"invocation" => %{"lifetime_scope" => "one-shot"}}
        }

      log = ExUnit.CaptureLog.capture_log(fn -> assert Fleet.CapProfile.kill_class(sans) == 1 end)
      assert log =~ "NO `brief_kind`"
    end

    test "CONTRE-PREUVE : le cycle de vie ne décide plus rien à lui seul" do
      # Hold lifetime and slot constant to isolate the effect of brief_kind.
      assert Fleet.CapProfile.kill_class(kc_prof(9, "one-shot", nil, "judge")) == 3
      assert Fleet.CapProfile.kill_class(kc_prof(9, "one-shot", nil, "worker")) == 2
    end

    test "le VRAI catalogue se range comme annoncé — mesuré, jamais recopié" do
      # Read both bundled catalogues directly: load/1 uses this module's temporary root.
      klass = fn catalogue, name ->
        path =
          Application.app_dir(
            :lcars_fleet,
            "priv/#{catalogue}/cap_profile/cap-profiles/#{name}.yaml"
          )

        {:ok, raw} = YamlElixir.read_from_file(path)
        {:ok, profile} = Fleet.CapProfile.from_map(raw)
        Fleet.CapProfile.kill_class(profile)
      end

      assert klass.("catalogue-system", "starfleet") == 0
      assert klass.("catalogue-system", "architect") == 1

      # Merging is execution, so chief belongs with producers.
      assert klass.("catalogue-system", "chief") == 2
      assert klass.("catalogue", "engineer") == 2
      assert klass.("catalogue", "scribe") == 2

      # Scoper judges a brief rather than a deliverable, but still belongs with judges.
      assert klass.("catalogue-system", "gatekeeper") == 3
      assert klass.("catalogue", "qualifier") == 3
      assert klass.("catalogue", "reviewer") == 3
      assert klass.("catalogue", "scoper") == 3
    end
  end

  describe "git_ops_denied_patterns/1" do
    test "translates each semantic entry into Bash(git X:*)" do
      profile = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "engineer"},
        spec: %{"scope" => %{"git_ops_denied" => ["push --force", "reset --hard", "rebase main"]}}
      }

      assert Fleet.CapProfile.git_ops_denied_patterns(profile) == [
               "Bash(git push --force:*)",
               "Bash(git reset --hard:*)",
               "Bash(git rebase main:*)"
             ]
    end

    test "returns [] when git_ops_denied absent" do
      profile = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "x"},
        spec: %{"scope" => %{}}
      }

      assert Fleet.CapProfile.git_ops_denied_patterns(profile) == []
    end

    test "ignores empty or non-binary entries" do
      profile = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "x"},
        spec: %{"scope" => %{"git_ops_denied" => ["push", "", nil, 42, "reset"]}}
      }

      assert Fleet.CapProfile.git_ops_denied_patterns(profile) == [
               "Bash(git push:*)",
               "Bash(git reset:*)"
             ]
    end
  end

  describe "baseline_git_ops_denied_patterns/0" do
    test "reads baseline/git-denied.yaml + translates into Bash(git X:*) patterns" do
      patterns = Fleet.CapProfile.baseline_git_ops_denied_patterns()

      assert is_list(patterns)
      # Assert a required subset while allowing additions to the baseline.
      assert "Bash(git push --force:*)" in patterns
      assert "Bash(git reset --hard:*)" in patterns
      assert "Bash(git rebase main:*)" in patterns
    end

    test "the floor lives OUTSIDE every catalogue tree — a catalogue cannot carry it" do
      # Check layout directly: a cached baseline read would not exercise a repointed root.
      # Exported catalogue trees must not carry an editable but ineffective baseline copy.
      priv = to_string(:code.priv_dir(:lcars_fleet))
      floor = Path.join(priv, "cap_profile/baseline/git-denied.yaml")

      assert File.regular?(floor)

      catalogue_trees = [
        Fleet.Catalogue.cap_profiles_root(),
        Fleet.Catalogue.modop_root(),
        Fleet.Catalogue.subagent_templates_root(),
        Fleet.Catalogue.sp_drafts_root(),
        Fleet.Catalogue.sp_templates_root(),
        Fleet.Catalogue.workflow_maps_root(),
        Fleet.Catalogue.brief_templates_root(),
        Fleet.Catalogue.project_template_root()
      ]

      for tree <- catalogue_trees do
        refute String.starts_with?(floor, Path.expand(tree) <> "/"),
               "the git-denied floor is under the catalogue tree #{tree} — an operator's catalogue " <>
                 "would ship its own copy, its author would edit it, and nothing would change"

        assert Path.wildcard(Path.join([tree, "**", "*git-denied*"])) == [],
               "a copy of the floor reappeared under #{tree}"
      end
    end
  end

  describe "with_resolved_disallowed_tools/1" do
    test "merges patterns with existing disallowedTools (order preserved, no duplicates)" do
      profile = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "engineer"},
        spec: %{
          "scope" => %{
            "disallowedTools" => ["web_search", "code_execution"],
            # Outside the baseline so the assertion exercises profile-specific additions.
            "git_ops_denied" => ["push some-feature-branch"]
          }
        }
      }

      resolved = Fleet.CapProfile.with_resolved_disallowed_tools(profile)
      disallowed = get_in(resolved.spec, ["scope", "disallowedTools"])

      assert ["web_search", "code_execution" | _] = disallowed
      assert "Bash(git push --force:*)" in disallowed
      assert "Bash(git reset --hard:*)" in disallowed
      assert "Bash(git push some-feature-branch:*)" in disallowed
    end

    test "baseline applied even when profile.scope.git_ops_denied is empty" do
      profile = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "minimal"},
        spec: %{"scope" => %{"disallowedTools" => [], "git_ops_denied" => []}}
      }

      resolved = Fleet.CapProfile.with_resolved_disallowed_tools(profile)
      disallowed = get_in(resolved.spec, ["scope", "disallowedTools"])

      assert "Bash(git push --force:*)" in disallowed
      assert "Bash(git reset --hard:*)" in disallowed
    end

    test "idempotent — applying twice yields the same result" do
      profile = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "engineer"},
        spec: %{
          "scope" => %{
            "disallowedTools" => ["web_search"],
            "git_ops_denied" => ["push --force"]
          }
        }
      }

      once = Fleet.CapProfile.with_resolved_disallowed_tools(profile)
      twice = Fleet.CapProfile.with_resolved_disallowed_tools(once)

      assert once == twice
    end

    test "git_ops_denied absent → disallowedTools = existing + universal baseline only" do
      profile = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "x"},
        spec: %{"scope" => %{"disallowedTools" => ["web_search"]}}
      }

      resolved = Fleet.CapProfile.with_resolved_disallowed_tools(profile)
      disallowed = get_in(resolved.spec, ["scope", "disallowedTools"])

      assert ["web_search" | _baseline] = disallowed
      assert "Bash(git push --force:*)" in disallowed
    end

    test "git_ops_denied present, disallowedTools absent → baseline + profile patterns" do
      profile = %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "x"},
        # `push origin custom` is NOT in the baseline (push --force /
        # -f / --force-with-lease are, plain push is not).
        spec: %{"scope" => %{"git_ops_denied" => ["push origin custom"]}}
      }

      resolved = Fleet.CapProfile.with_resolved_disallowed_tools(profile)
      disallowed = get_in(resolved.spec, ["scope", "disallowedTools"])

      assert "Bash(git push --force:*)" in disallowed
      assert "Bash(git push origin custom:*)" in disallowed
    end
  end

  describe "sha256/1" do
    test "stable across 100 invocations on the same map" do
      map = %{"a" => 1, "b" => %{"c" => [1, 2], "d" => "x"}, "e" => true}
      shas = for _ <- 1..100, do: Fleet.CapProfile.sha256(map)
      assert shas |> Enum.uniq() |> length() == 1
    end

    test "is invariant to map key insertion order" do
      m1 = %{"a" => 1, "b" => 2, "c" => 3, "d" => 4, "e" => 5}
      m2 = %{"e" => 5, "c" => 3, "a" => 1, "d" => 4, "b" => 2}
      assert Fleet.CapProfile.sha256(m1) == Fleet.CapProfile.sha256(m2)
    end

    test "differs when content differs" do
      assert Fleet.CapProfile.sha256(%{"a" => 1}) != Fleet.CapProfile.sha256(%{"a" => 2})
    end

    test "R0-CAP-014: key collision after stringification → raise (unambiguous hash)" do
      assert_raise ArgumentError, ~r/key collision/, fn ->
        Fleet.CapProfile.CanonicalJson.encode(%{:k => 1, "k" => 2})
      end
    end
  end

  describe "catalogue accessors (role_index/protected?/fleet_level?/catalogued?)" do
    defp role_struct(metadata),
      do: %Fleet.CapProfile{kind: "CapabilityProfile", metadata: metadata, spec: %{}}

    test "role_index/1 reads metadata.role_index integer 0..15, raises when absent/non-integer/OUT-OF-BOUNDS (R0-CAP-006)" do
      assert Fleet.CapProfile.role_index(role_struct(%{"role_index" => 3})) == 3
      assert Fleet.CapProfile.role_index(role_struct(%{"role_index" => 0})) == 0
      assert Fleet.CapProfile.role_index(role_struct(%{"role_index" => 15})) == 15

      for bad <- [
            %{"name" => "ad-hoc"},
            %{"role_index" => "3"},
            %{"role_index" => 16},
            %{"role_index" => -1}
          ] do
        assert_raise ArgumentError, fn -> Fleet.CapProfile.role_index(role_struct(bad)) end
      end
    end

    test "R0-CAP-005: with_project stringifies keys (preserves the deep-string-keys invariant)" do
      cap = valid_struct()

      eff = Fleet.CapProfile.with_project(cap, %{repo_path: "/r", nested: %{a: 1}})

      assert eff.spec["project"] == %{"repo_path" => "/r", "nested" => %{"a" => 1}}
    end

    test "protected?/1 + fleet_level?/1 are GONE (reorg 2026-07-19 — collapsed into role_index 0)" do
      # Harvest uses kill_class/1; the mint reserves fleet scope (repo 0000) for role index zero.
      refute function_exported?(Fleet.CapProfile, :protected?, 1)
      refute function_exported?(Fleet.CapProfile, :fleet_level?, 1)
    end

    test "catalogued?/1: true iff an integer role_index is present (presence check WITHOUT raise)" do
      assert Fleet.CapProfile.catalogued?(role_struct(%{"role_index" => 0}))
      refute Fleet.CapProfile.catalogued?(role_struct(%{"name" => "ad-hoc"}))
      refute Fleet.CapProfile.catalogued?(role_struct(%{"role_index" => "0"}))

      # Presence must agree with role_index/1's accepted range.
      refute Fleet.CapProfile.catalogued?(role_struct(%{"role_index" => 16}))
    end

    test "slot_scope/1 DERIVES from lifetime_scope: one-shot→instance, context-long→project" do
      life = fn lt ->
        %Fleet.CapProfile{
          kind: "CapabilityProfile",
          metadata: %{"name" => "x"},
          spec: %{"invocation" => %{"lifetime_scope" => lt}}
        }
      end

      assert Fleet.CapProfile.slot_scope(life.("one-shot")) == "instance"

      assert Fleet.CapProfile.slot_scope(life.("pipe")) == "project"
      assert Fleet.CapProfile.slot_scope(life.("run")) == "project"
      assert Fleet.CapProfile.slot_scope(life.("forever")) == "project"

      # Missing lifetime must not claim a shared project identity.
      assert Fleet.CapProfile.slot_scope(role_struct(%{"name" => "ad-hoc"})) == "instance"
    end
  end

  defp leaf_gen do
    one_of([
      integer(),
      boolean(),
      string(:alphanumeric, max_length: 12)
    ])
  end

  defp nested_value_gen(0), do: leaf_gen()

  defp nested_value_gen(depth) when depth > 0 do
    one_of([
      leaf_gen(),
      list_of(leaf_gen(), max_length: 4),
      map_of(
        string(:alphanumeric, min_length: 1, max_length: 4),
        nested_value_gen(depth - 1),
        max_length: 4
      )
    ])
  end

  defp nested_map_gen do
    map_of(
      string(:alphanumeric, min_length: 1, max_length: 6),
      nested_value_gen(2),
      max_length: 6
    )
  end

  defp valid_profile_struct_gen do
    map(
      tuple({
        string(:alphanumeric, min_length: 1, max_length: 12),
        member_of(~w(bwrap none)),
        member_of(~w(one-shot pipe run forever)),
        member_of(~w(instance project)),
        boolean()
      }),
      fn {name, containment, lifetime, slot_scope, remote_control} ->
        %Fleet.CapProfile{
          kind: "CapabilityProfile",
          metadata: %{"name" => name, "containment" => containment},
          spec: %{
            "scope" => %{
              "disallowedTools" => [
                "web_search",
                "web_fetch",
                "code_execution",
                "bash_code_execution",
                "text_editor_code_execution",
                "tool_search_internal"
              ],
              "git_ops_denied" => ["push"]
            },
            "knowledge" => %{},
            # Satisfy g24_15/g24_16 for semantic validation. This generator bypasses the schema.
            "invocation" => %{
              "lifetime_scope" => lifetime,
              "slot_scope" => slot_scope,
              "remote_control" => remote_control
            },
            "injects" => %{},
            "modop_set" => %{"default" => []}
          }
        }
      end
    )
  end

  property "sha256 is stable across two consecutive calls on flat maps" do
    check all(
            map <-
              map_of(
                string(:alphanumeric, min_length: 1, max_length: 8),
                leaf_gen(),
                max_length: 10
              )
          ) do
      assert Fleet.CapProfile.sha256(map) == Fleet.CapProfile.sha256(map)
    end
  end

  property "sha256 is stable on nested maps (recursive canonical encoder)" do
    check all(map <- nested_map_gen()) do
      assert Fleet.CapProfile.sha256(map) == Fleet.CapProfile.sha256(map)
    end
  end

  property "sha256 is invariant to map key insertion order" do
    # Use map_of (keys unique by construction) and shuffle entries, otherwise
    # list_of({k, v}) + Map.new can duplicate keys with last-wins dedup.
    check all(
            map <-
              map_of(
                string(:alphanumeric, min_length: 1, max_length: 6),
                integer(),
                min_length: 1,
                max_length: 10
              )
          ) do
      pairs = Map.to_list(map)
      m1 = Map.new(pairs)
      m2 = Map.new(Enum.shuffle(pairs))
      assert Fleet.CapProfile.sha256(m1) == Fleet.CapProfile.sha256(m2)
    end
  end

  property "validate/1 returns :ok on randomly generated valid profiles" do
    check all(profile <- valid_profile_struct_gen(), max_runs: 50) do
      assert :ok = Fleet.CapProfile.validate(profile)
    end
  end

  property "G24-1 violation detected when containment is unknown" do
    check all(profile <- valid_profile_struct_gen(), max_runs: 30) do
      mutated = put_in(profile.metadata["containment"], "ad-hoc")
      assert {:error, codes} = Fleet.CapProfile.validate(mutated)
      assert :g24_1 in codes
    end
  end

  describe "mcp_fleet_tools/1 — F-C138 (MCP surface derived from the canon, SSOT)" do
    defp cp_scope(tools) do
      %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "r", "containment" => "bwrap"},
        spec: %{"brief_kind" => "worker", "scope" => %{"allowedTools" => tools}}
      }
    end

    test "extracts mcp__fleet__ entries from allowedTools, prefix stripped (order preserved)" do
      cp = cp_scope(["Read", "mcp__fleet__issue_create", "Bash", "mcp__fleet__project_install"])
      assert Fleet.CapProfile.mcp_fleet_tools(cp) == ["issue_create", "project_install"]
    end

    test "no mcp__fleet__ (judge role: Read/Bash/… only) → []" do
      assert Fleet.CapProfile.mcp_fleet_tools(cp_scope(["Read", "Bash", "ToolSearch"])) == []
    end

    test "allowedTools/scope absent → [] (no crash)" do
      bare = %Fleet.CapProfile{kind: "CapabilityProfile", metadata: %{}, spec: %{}}
      assert Fleet.CapProfile.mcp_fleet_tools(bare) == []
    end
  end

  describe "default_modops/1 (F-C146/PORT — modop overlays applied at spawn)" do
    defp cp_with_spec(spec),
      do: %Fleet.CapProfile{kind: "CapabilityProfile", metadata: %{}, spec: spec}

    test "spec with modop_set.default (list) → the overlay list" do
      cp = cp_with_spec(%{"modop_set" => %{"default" => ["fire-mode", "tdd"]}})
      assert ["fire-mode", "tdd"] = Fleet.CapProfile.default_modops(cp)
    end

    test "modop_set absent → [] (role without overlay)" do
      assert [] = Fleet.CapProfile.default_modops(cp_with_spec(%{}))
    end

    test "MALFORMED modop_set (list instead of a map, or non-list default) → [] (defensive, no spawn crash)" do
      assert [] = Fleet.CapProfile.default_modops(cp_with_spec(%{"modop_set" => ["default"]}))

      assert [] =
               Fleet.CapProfile.default_modops(
                 cp_with_spec(%{"modop_set" => %{"default" => "x"}})
               )
    end
  end

  describe "has_capability?/2 (catalogue chantier L3, B-03 — gates resolve a capability, not a name)" do
    defp cp_caps(caps),
      do: %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{},
        spec: %{"capabilities" => caps}
      }

    test "declared capability → true (atom or string)" do
      cp = cp_caps(["onboarder", "project_delegate"])
      assert Fleet.CapProfile.has_capability?(cp, :onboarder)
      assert Fleet.CapProfile.has_capability?(cp, "project_delegate")
      refute Fleet.CapProfile.has_capability?(cp, :producer)
    end

    test "absent/malformed capabilities → false (fail-closed for a gate)" do
      refute Fleet.CapProfile.has_capability?(
               %Fleet.CapProfile{kind: "x", metadata: %{}, spec: %{}},
               :onboarder
             )

      refute Fleet.CapProfile.has_capability?(cp_caps("not-a-list"), :onboarder)
    end

    # NB: "the canon roles carry the RIGHT capabilities" lives in the conformance test (loads the
    # REAL canon; this file redirects the catalogue to a tmp_dir).
  end

  describe "resolve/3 (catalogue chantier L1a — the single launch-site authority)" do
    defmodule RecordingLoader do
      def load("engineer"),
        do:
          {:ok,
           %Fleet.CapProfile{
             kind: "CapabilityProfile",
             metadata: %{"name" => "engineer"},
             spec: %{
               "modop_set" => %{"default" => ["rubber-duck"], "optional" => ["tdd"]},
               "invocation" => %{"lifetime_scope" => "pipe"}
             }
           }}

      # Reuse the checked base; a role name would trigger another base read.
      def compose(%Fleet.CapProfile{} = base, modops) do
        send(self(), {:composed, base, modops})

        {:ok, %Fleet.CapProfile{kind: "CapabilityProfile", metadata: base.metadata, spec: %{}}}
      end
    end

    # A stub loader WITHOUT compose/2 (the common dispatch-test shape) → resolve returns the base.
    defmodule LoadOnlyLoader do
      def load("engineer"),
        do: {:ok, %Fleet.CapProfile{kind: "CapabilityProfile", metadata: %{}, spec: %{}}}

      def load(_), do: {:error, :not_found}
    end

    test "composes default modops (no extra)" do
      assert {:ok, _} = Fleet.CapProfile.resolve(RecordingLoader, "engineer")

      assert_received {:composed, %Fleet.CapProfile{metadata: %{"name" => "engineer"}},
                       ["rubber-duck"]}
    end

    test "composes default ++ extra step-modops (order preserved)" do
      assert {:ok, _} = Fleet.CapProfile.resolve(RecordingLoader, "engineer", ["tdd"])

      assert_received {:composed, %Fleet.CapProfile{metadata: %{"name" => "engineer"}},
                       ["rubber-duck", "tdd"]}
    end

    # The stub erases spec: active modops must survive separately for SPBuilder to use them.
    test "the ACTIVE modops survive the composition (this is what reaches the pod's system prompt)" do
      assert {:ok, profile} = Fleet.CapProfile.resolve(RecordingLoader, "engineer", ["tdd"])

      assert Fleet.CapProfile.active_modops(profile) == ["rubber-duck", "tdd"]

      assert Fleet.CapProfile.default_modops(profile) == []
    end

    test "a profile that never went through resolve/3 falls back to the role's declared defaults" do
      assert {:ok, base} = RecordingLoader.load("engineer")
      assert base.active_modops == nil
      assert Fleet.CapProfile.active_modops(base) == ["rubber-duck"]
    end

    test "loader without compose/2 (test stub, no overlays) → the base IS the resolved profile" do
      assert {:ok, %Fleet.CapProfile{}} = Fleet.CapProfile.resolve(LoadOnlyLoader, "engineer")
      refute_received {:composed, _, _}
    end

    test "load error propagates (never a half-resolved profile)" do
      assert {:error, :not_found} = Fleet.CapProfile.resolve(LoadOnlyLoader, "ghost")
    end

    test "extra modop IN the role's optional → allowed (engineer + tdd)" do
      assert {:ok, _} = Fleet.CapProfile.resolve(RecordingLoader, "engineer", ["tdd"])

      assert_received {:composed, %Fleet.CapProfile{metadata: %{"name" => "engineer"}},
                       ["rubber-duck", "tdd"]}
    end

    test "extra modop OUTSIDE the role's optional → refused (no silent role-mixing)" do
      assert {:error, {:modops_not_in_optional, ["evil"]}} =
               Fleet.CapProfile.resolve(RecordingLoader, "engineer", ["evil"])

      refute_received {:composed, _, _}
    end

    defmodule IncompatibleLoader do
      def load("x"),
        do:
          {:ok,
           %Fleet.CapProfile{
             kind: "CapabilityProfile",
             metadata: %{},
             spec: %{
               "modop_set" => %{
                 "default" => ["a"],
                 "optional" => ["b"],
                 "incompatible" => [["a", "b"]]
               }
             }
           }}

      def compose(_role, _modops),
        do: {:ok, %Fleet.CapProfile{kind: "x", metadata: %{}, spec: %{}}}
    end

    test "activating an incompatible pair (default a + optional b, a⊥b) → refused" do
      assert {:error, {:modops_incompatible, ["a", "b"]}} =
               Fleet.CapProfile.resolve(IncompatibleLoader, "x", ["b"])
    end
  end

  describe "name_from_request/1 — the shared admin-spawn name parser" do
    test "cap_profile_name takes precedence over role" do
      assert Fleet.CapProfile.name_from_request(%{
               "cap_profile_name" => "engineer",
               "role" => "reviewer"
             }) == "engineer"
    end

    test "role is the fallback when cap_profile_name is absent" do
      assert Fleet.CapProfile.name_from_request(%{"role" => "reviewer"}) == "reviewer"
    end

    test "a blank cap_profile_name never masks a valid role (the truthy \"\" trap)" do
      assert Fleet.CapProfile.name_from_request(%{"cap_profile_name" => "", "role" => "reviewer"}) ==
               "reviewer"
    end

    test "no usable name (blank/nil/absent) → nil" do
      assert Fleet.CapProfile.name_from_request(%{"cap_profile_name" => "", "role" => nil}) == nil
      assert Fleet.CapProfile.name_from_request(%{}) == nil
    end
  end
end
