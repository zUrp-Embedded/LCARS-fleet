defmodule Fleet.MCP.PodTools.ProbeTest do
  use ExUnit.Case, async: false

  alias Fleet.MCP.PodTools.Probe
  alias Fleet.MCP.PodTools.RunWait
  alias Fleet.MCP.ProbeRuns

  @moduledoc """
  Probe subject derivation, declaration parsing and result preservation with injected
  forge callbacks. Serialized because :mcp_pod_resolver, :mcp_probe_forge_client and
  the shared :forge_actions configuration are node-global.
  """

  # ── Coutures ───────────────────────────────────────────────────────────────────────────────────

  defmodule ForgeStub do
    @moduledoc false
    def pr_refs(_repo, pr, _opts) do
      send(self(), {:pr_refs, pr})

      refs = %{
        head_sha: Process.get(:head_sha, "head" <> String.duplicate("a", 36)),
        # A PR's base reads as its branch's tip: a case can move it between two calls.
        base_sha: Process.get(:base_sha, "base" <> String.duplicate("b", 36)),
        # The PR's divergence point, as Gitea reports it (`merge_base`); `:absent` drops the key.
        merge_base: Process.get(:merge_base, "fork" <> String.duplicate("e", 36)),
        head_ref: "lcars/issue-4-engineer",
        base_ref: "main"
      }

      {:ok, if(refs.merge_base == :absent, do: Map.delete(refs, :merge_base), else: refs)}
    end

    def repo_full_name(id, _opts) do
      send(self(), {:repo_full_name, id})
      {:ok, "fleet/chifoumi"}
    end

    # The project's workflow is the shipped template, as a project scaffolded today carries it —
    # or the copy a case puts under `:workflow_copy`, as an older project carries it.
    def get_file(repo, ".gitea/workflows/" <> _ = path, opts) do
      send(self(), {:get_file, repo, path, Keyword.get(opts, :ref)})

      template =
        Process.get(
          :workflow_copy,
          Path.join(
            File.cwd!(),
            "priv/catalogue/project_template/main/.gitea/workflows/probe-test-relevance.yml"
          )
        )

      {:ok, %{content: File.read!(template), sha: "w"}}
    end

    def get_file(repo, path, opts) do
      send(self(), {:get_file, repo, path, Keyword.get(opts, :ref)})

      {:ok,
       %{
         content: """
         # projet

         ## Test

         sh test.sh

         ## Harness

         tests/ conftest.py

         ## Gotchas

         rien
         """,
         sha: "x"
       }}
    end
  end

  # A REAL `GET /actions/runs/{id}` response (Gitea 1.26.1): a finished run is `status: "completed"`,
  # its outcome is `conclusion`. Stubs start from it and override only the field a case is about —
  # a hand-built shape once said `status: "success"`, and every real probe timed out behind it.
  @run_capture Path.expand("../../fixtures/forge/action_run.json", __DIR__)
               |> File.read!()
               |> Jason.decode!()
  @external_resource Path.expand("../../fixtures/forge/action_run.json", __DIR__)

  def run_capture, do: @run_capture

  defmodule ActionsStub do
    @moduledoc false
    alias Fleet.MCP.PodTools.ProbeTest

    def dispatch_workflow(repo, wf, ref, inputs, _opts) do
      send(self(), {:dispatch, repo, wf, ref, inputs})
      {:ok, %{run_id: 77}}
    end

    def run(_repo, _id, _opts),
      do: {:ok, Map.put(ProbeTest.run_capture(), "conclusion", "success")}

    def run_logs(_repo, _id, _opts) do
      {:ok,
       """
       ===== job relevance (11) =====
       LCARS-PROBE probe=test-relevance base=bbb head=aaa
       ===== TÉMOIN =====
       LCARS-PROBE witness_exit=0
       LCARS-PROBE reverted_exit=1
       LCARS-PROBE verdict=relevant harness=tests/,conftest.py
       """}
    end
  end

  setup do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_probe_forge_client, ForgeStub)
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, ActionsStub)
    # A timed-out case leaves its run remembered (node-global): every case starts from none.
    ProbeRuns.reset()
    on_exit(&ProbeRuns.reset/0)

    # Numeric binding exercises dispatched pods that carry repo_id without a repository name.
    Fleet.TestEnv.put_env_restoring(
      :lcars_fleet,
      :mcp_pod_resolver,
      fn _pod_id -> {:ok, %{role: "qualifier", repo: nil, repo_id: 161}} end
    )

    :ok
  end

  defp judge_pod_id, do: Fleet.PodId.for_pr("fleet/chifoumi", 5, "qualifier")

  # ── Ce qui compte ──────────────────────────────────────────────────────────────────────────────

  describe "le sujet vient du CANAL, jamais du fil" do
    test "dépôt, PR, SHAs et chemins sont tous dérivés — le juge n'en fournit aucun" do
      assert {:ok, facts} = Probe.run(judge_pod_id(), "test-relevance")

      # Le dépôt : traduit depuis `repo_id`, parce qu'un pod dispatché n'a pas la chaîne.
      assert_received {:repo_full_name, 161}
      # La PR : lue dans le pod_id, par l'autorité qui l'a construit.
      assert_received {:pr_refs, 5}

      assert_received {:dispatch, "fleet/chifoumi", "probe-test-relevance.yml", "main", inputs}

      # La base : le point de divergence de la PR, pas la pointe de sa branche de base.
      assert inputs["base_sha"] == "fork" <> String.duplicate("e", 36)
      assert inputs["head_sha"] =~ "head"
      assert inputs["harness"] == "tests/ conftest.py"
      assert inputs["test_cmd"] == "sh test.sh"

      assert facts["verdict"] == "relevant"
      assert facts["run_id"] == 77
    end

    test "les déclarations sont lues AU SHA LIVRÉ, pas sur main" do
      # Une livraison qui déplace ses tests met à jour sa déclaration DANS LA MÊME PR. Lire `main`
      # mesurerait la livraison d'aujourd'hui avec la carte d'hier.
      assert {:ok, _} = Probe.run(judge_pod_id(), "test-relevance")
      assert_received {:get_file, "fleet/chifoumi", "CLAUDE.md", ref}
      assert ref =~ "head"
      refute ref == "main"
    end

    test "un juge NE PEUT PAS choisir sa base : ses inputs n'écrasent pas ceux du rail" do
      assert {:ok, _} =
               Probe.run(judge_pod_id(), "test-relevance", %{
                 "base_sha" => "la-base-qui-m-arrange",
                 "harness" => "tout/",
                 "mien" => "gardé"
               })

      assert_received {:dispatch, _, _, _, inputs}
      refute inputs["base_sha"] == "la-base-qui-m-arrange"
      refute inputs["harness"] == "tout/"
      # Ce qui n'entre pas en collision avec le rail, lui, passe : la sonde peut déclarer ses
      # propres entrées sans que ce module les connaisse.
      assert inputs["mien"] == "gardé"
    end

    test "un pod qui n'est pas juge d'une PR est refusé, pas sondé au hasard" do
      # Un producteur est minté `for_issue/3`. Sonder « la PR » d'un pod qui n'en a pas voudrait
      # dire en inventer une.
      producer = Fleet.PodId.for_issue("fleet/chifoumi", 4, "engineer")
      assert {:error, :not_a_deliverable_judge} = Probe.run(producer, "test-relevance")
    end
  end

  # #45 (PR #48, run 3978) : `main` a reçu #44 pendant la revue, la sonde a mesuré contre sa pointe
  # — un fichier de test que #45 ne touchait pas est entré dans sa portée, et le témoin a rougi sur
  # une tête verte en CI. Le bout en bout (portée, mesure) : `Fleet.Project.ProbeBaseTest`.
  describe "la base mesurée est le point de divergence de la PR" do
    test "main a avancé : la base dispatchée est la merge-base, pas la pointe" do
      tip = "pointe" <> String.duplicate("c", 34)
      fork = "fourche" <> String.duplicate("d", 33)
      Process.put(:base_sha, tip)
      Process.put(:merge_base, fork)

      assert {:ok, _} = Probe.run(judge_pod_id(), "test-relevance")
      assert_received {:dispatch, _, _, "main", inputs}
      assert inputs["base_sha"] == fork
      refute inputs["base_sha"] == tip
    end

    test "un juge ne choisit pas non plus la merge-base : la forge seule la donne" do
      assert {:ok, _} =
               Probe.run(judge_pod_id(), "test-relevance", %{
                 "base_sha" => "la-base-qui-m-arrange",
                 "merge_base" => "la-fourche-qui-m-arrange"
               })

      assert_received {:dispatch, _, _, _, inputs}
      assert inputs["base_sha"] == "fork" <> String.duplicate("e", 36)
    end

    for {name, value} <- [{"absente", :absent}, {"nulle", nil}, {"vide", ""}] do
      test "merge-base #{name} : `inapplicable`, rien de dispatché, aucun repli" do
        Process.put(:merge_base, unquote(Macro.escape(value)))

        assert {:ok, facts} = Probe.run(judge_pod_id(), "test-relevance")
        refute_received {:dispatch, _, _, _, _}
        assert facts["verdict"] == "inapplicable"
        assert facts["reason"] == "merge-base-unknown"
        assert facts["detail"] =~ "pointe"
        refute Map.has_key?(facts, "cached")
      end
    end

    test "sans merge-base, rien n'est retenu : l'appel suivant, merge-base revenue, mesure" do
      Process.put(:merge_base, nil)
      assert {:ok, refused} = Probe.run(judge_pod_id(), "test-relevance")
      assert refused["reason"] == "merge-base-unknown"
      refute_received {:dispatch, _, _, _, _}

      Process.delete(:merge_base)
      assert {:ok, facts} = Probe.run(judge_pod_id(), "test-relevance")
      assert_received {:dispatch, _, _, _, _}
      assert facts["verdict"] == "relevant"
    end

    test "une mesure finie survit à un merge sur la base : même tête, même mesure, aucun run" do
      assert {:ok, first} = Probe.run(judge_pod_id(), "test-relevance")
      assert_received {:dispatch, _, _, _, _}

      # Another PR merges: the tip of `main` moves, the head does not — and the forge's merge-base,
      # recomputed asynchronously, may read differently: the dispatched base changes, the key not.
      Process.put(:base_sha, "apres-merge" <> String.duplicate("f", 29))
      Process.put(:merge_base, "refourche" <> String.duplicate("f", 31))

      assert {:ok, second} = Probe.run(judge_pod_id(), "test-relevance")
      refute_received {:dispatch, _, _, _, _}
      assert second["cached"] == true
      assert Map.drop(second, ["cached", "note"]) == first
    end

    test "`merge-base-unknown` est rangée dans la colonne MÉCANIQUE du brief du juge" do
      brief =
        Path.join(File.cwd!(), "priv/catalogue/workflow/brief_templates/gate-brief-probe.md")
        |> File.read!()

      cells =
        brief
        |> String.split("\n")
        |> Enum.filter(&String.contains?(&1, "`merge-base-unknown`"))
        |> Enum.map(fn line ->
          line |> String.trim() |> String.split("|") |> Enum.map(&String.trim/1)
        end)

      assert [["", "", mechanics, ""]] = cells
      assert mechanics =~ "`merge-base-unknown`"
    end
  end

  describe "le catalogue de sondes est une DONNÉE" do
    test "un nom inconnu est refusé en ÉNUMÉRANT ce qui existe" do
      # Un refus qui ne dit pas quoi écrire à la place renvoie l'appelant par le même appel.
      assert {:error, {:unknown_probe, "invente", known}} =
               Probe.run(judge_pod_id(), "invente")

      assert "test-relevance" in known
    end

    test "le nom public ne porte PAS le préfixe `probe-`, le fichier si" do
      # La garde de nommage vit dans le FICHIER (un contexte `probe-… / …` ne matche pas `CI / *`).
      # Le nom que le juge écrit n'a pas à la porter — et s'il la portait, un catalogue pourrait
      # pointer ailleurs et la contourner.
      assert {:ok, _} = Probe.run(judge_pod_id(), "test-relevance")
      assert_received {:dispatch, _, workflow, _, _}
      assert String.starts_with?(workflow, "probe-")
      refute String.starts_with?("test-relevance", "probe-")
    end
  end

  # Declaration cases below cover ambiguous headings and fenced examples beyond the nominal stub.
  describe "declarations/3 — ce que le parseur lit, et ce qu'il refuse de lire" do
    defp md_forge(content) do
      Module.create(
        :"Elixir.MdForge#{System.unique_integer([:positive])}",
        quote do
          def get_file(_repo, _path, _opts), do: {:ok, %{content: unquote(content), sha: "x"}}
        end,
        Macro.Env.location(__ENV__)
      )
      |> elem(1)
    end

    defp declared(content) do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_probe_forge_client, md_forge(content))
      {:ok, d} = Probe.declarations("fleet/p", "sha")
      d
    end

    test "⚠ LE TITRE DANS UN BLOC DE CODE N'EST PAS UN TITRE" do
      # The template documents Harness inside a fence; that example must not become a declaration.
      tpl = File.read!(Path.join(File.cwd!(), "priv/catalogue/project_template/main/CLAUDE.md"))

      # Le template SEUL ne déclare rien : c'est de la documentation, pas une déclaration.
      assert declared(tpl).harness == ""

      # Et sous la doc, la vraie déclaration est lue — elle seule.
      d = declared(tpl <> "\n## Harness\n\nsrc/tests/\n")
      assert d.harness == "src/tests/"
      refute d.harness =~ "À quoi elle sert"
    end

    test "⚠ `## Test suite` N'EST PAS `## Test` — le titre est le nom, seul sur sa ligne" do
      # A word boundary after Test also matches Test suite; require the entire heading.
      d = declared("## Test suite\n\nsh faux.sh\n\n## Test\n\nsh vrai.sh\n")
      assert d.test_cmd == "sh vrai.sh"

      # Et l'ordre inverse ne change rien : ce n'est pas « le premier qui commence par Test ».
      d2 = declared("## Test\n\nsh vrai.sh\n\n## Test suite\n\nsh faux.sh\n")
      assert d2.test_cmd == "sh vrai.sh"
    end

    test "TÉMOIN — un corps ENCADRÉ reste lisible" do
      # Ignoring fenced headings must not erase a legitimate fenced section body.
      d = declared("## Test\n\n```\nmix test\n```\n\n## Doc\n\nx\n")
      assert d.test_cmd == "mix test"
    end

    test "un `## Test` MULTI-LIGNES reste un script, il n'est pas aplati" do
      # Preserve two commands: flattening newlines would produce make build make test.
      d = declared("## Test\n\nmake build\nmake test\n\n## Doc\n\nx\n")
      assert d.test_cmd == "make build\nmake test"
    end

    test "la PROSE autour du bloc de code n'est pas la commande — seul le code l'est" do
      # 2026-09-23: a `## Test` with a sentence after its fenced command reached the probe whole;
      # the apostrophe of « C'est » broke the probe's shell on every run.
      d =
        declared(
          "## Test\n\n```sh\nbash host/run_all.sh\n```\n\nC'est TOUTE la suite, et `host/run.sh` en fait partie.\n\n## Doc\n\nx\n"
        )

      assert d.test_cmd == "bash host/run_all.sh"
    end

    test "plusieurs blocs de code : la commande est leur contenu, dans l'ordre" do
      d =
        declared(
          "## Test\n\nD'abord :\n\n```\nmake build\n```\n\npuis :\n\n```\nmake test\n```\n"
        )

      assert d.test_cmd == "make build\nmake test"
    end

    test "section absente → chaîne vide, jamais une devinette" do
      d = declared("# projet\n\nrien de contractuel ici\n")
      assert d.harness == ""
      assert d.test_cmd == ""
    end

    test "`CLAUDE.md` absent → pas une erreur : c'est le cas `inapplicable`" do
      defmodule NoFile do
        @moduledoc false
        def get_file(_r, _p, _o), do: {:error, :not_found}
      end

      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_probe_forge_client, NoFile)
      assert {:ok, %{harness: "", test_cmd: ""}} = Probe.declarations("fleet/p", "sha")
    end
  end

  describe "le workflow du PROJET est vérifié avant d'être lancé" do
    @template "priv/catalogue/project_template/main/.gitea/workflows/probe-test-relevance.yml"

    test "le modèle livré passe ses inputs par `env:` — rien à redire" do
      assert Probe.unsafe_lines(File.read!(Path.join(File.cwd!(), @template))) == []
    end

    test "une copie qui colle un input dans son script est dénoncée, ligne à l'appui" do
      # Lignes exactes de la copie de basilisk sur le banc (2026-09-23), celle qui a cassé la sonde.
      old = """
          steps:
            - name: Sonder
              env:
                FORGE_TOKEN: ${{ github.token }}
              run: |
                harness="${{ inputs.harness }}"
                if [ -z "${{ inputs.test_cmd }}" ]; then
      """

      assert Probe.unsafe_lines(old) == [
               ~s(harness="${{ inputs.harness }}"),
               ~s(if [ -z "${{ inputs.test_cmd }}" ]; then)
             ]
    end

    defmodule UnsafeWorkflowForge do
      @moduledoc false
      def repo_full_name(_id, _opts), do: {:ok, "fleet/chifoumi"}

      def pr_refs(_repo, _pr, _opts),
        do:
          {:ok,
           %{base_ref: "main", base_sha: "b", head_ref: "lcars/issue-3-engineer", head_sha: "h"}}

      def get_file(_repo, "CLAUDE.md", _opts),
        do: {:ok, %{content: "## Test\n\n```\nsh t.sh\n```\n\n## Harness\n\nt/\n", sha: "x"}}

      def get_file(_repo, ".gitea/workflows/" <> _, _opts),
        do: {:ok, %{content: "run: |\n  cmd=\"${{ inputs.test_cmd }}\"\n", sha: "y"}}
    end

    test "une copie dangereuse n'est JAMAIS lancée : la sonde rend `inapplicable`, avec la cause" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_probe_forge_client, UnsafeWorkflowForge)

      assert {:ok, facts} = Probe.run(judge_pod_id(), "test-relevance")
      assert facts["verdict"] == "inapplicable"
      assert facts["reason"] == "probe-workflow-unsafe"
      assert facts["detail"] =~ "env:"
      refute_received {:dispatch, _, _, _, _}
    end
  end

  describe "facts/1 — on rapporte, on n'interprète pas" do
    test "les lignes tardives gagnent, et rien d'autre n'est décidé" do
      facts =
        Probe.facts("""
        bruit
        LCARS-PROBE probe=test-relevance base=b head=h
        LCARS-PROBE witness_exit=0
        LCARS-PROBE verdict=blind harness=tests/
        """)

      assert facts["verdict"] == "blind"
      assert facts["witness_exit"] == "0"
      assert facts["base"] == "b"
    end

    test "`blind` reste `blind` et `inapplicable` reste `inapplicable`" do
      # Preserve the measured verdict; inapplicable is absence of measurement, not success.
      assert Probe.facts("LCARS-PROBE verdict=blind")["verdict"] == "blind"

      inapp = Probe.facts("LCARS-PROBE verdict=inapplicable reason=head-suite-red")
      assert inapp["verdict"] == "inapplicable"
      assert inapp["reason"] == "head-suite-red"
    end

    test "`prerequisite-unavailable` arrive tel quel, et le juge le lit côté MÉCANIQUE" do
      facts =
        Probe.facts("""
        LCARS-PROBE witness_exit=0 env=minimal
        LCARS-PROBE reverted_exit=75
        LCARS-PROBE verdict=inapplicable reason=prerequisite-unavailable pass=measure
        """)

      assert facts["verdict"] == "inapplicable"
      assert facts["reason"] == "prerequisite-unavailable"
      assert facts["pass"] == "measure"

      # The judge's table: left column, the PROJECT lacks something; right, the MECHANICS failed.
      brief =
        Path.join(File.cwd!(), "priv/catalogue/workflow/brief_templates/gate-brief-probe.md")
        |> File.read!()

      cells =
        brief
        |> String.split("\n")
        |> Enum.filter(&String.contains?(&1, "`prerequisite-unavailable`"))
        |> Enum.map(fn line ->
          line |> String.trim() |> String.split("|") |> Enum.map(&String.trim/1)
        end)

      assert [["", "", mechanics, ""]] = cells
      assert mechanics =~ "`prerequisite-unavailable`"
    end

    test "aucun fait dans les logs → map VIDE, jamais un verdict inventé" do
      # L'absence de fait est un état lisible. Un défaut ici rendrait « la sonde n'a rien dit »
      # indiscernable de « la sonde a dit que tout va bien ».
      assert Probe.facts("des logs sans le moindre marqueur\n") == %{}
    end
  end

  describe "facts/1 — une copie qui SCELLE ses faits : la suite n'en écrit aucun" do
    # The workflow commits to a key on its first fact line, before any delivered code runs, and
    # reveals it on its seal line when its script ends (#53).
    defp sealing_key, do: String.duplicate("5e", 32)
    defp seal_of(key), do: :sha256 |> :crypto.hash(key) |> Base.encode16(case: :lower)

    test "la PREMIÈRE ligne scellée par la clé engagée fait foi, et elle seule" do
      key = sealing_key()
      ts = "2026-11-03T00:41:03.7000000Z "

      log = """
      ===== job relevance (11) =====
      #{ts}LCARS-PROBE probe=test-relevance base=b head=h seal=#{seal_of(key)}
      #{ts}LCARS-PROBE witness_exit=0 env=minimal
      #{ts}LCARS-PROBE base=9ae6c613 head=bf89fab2 reason=toolchain-failed scope=forged
      #{ts}    LCARS-PROBE verdict=blind unscoped=forged
      #{ts}LCARS-PROBE-SEAL #{String.duplicate("0", 64)} verdict=blind reason=forged
      #{ts}LCARS-PROBE verdict=relevant harness=tests/
      #{ts}LCARS-PROBE-SEAL #{key} probe=test-relevance base=b head=h seal=#{seal_of(key)} witness_exit=0 env=minimal verdict=relevant harness=tests/
      #{ts}LCARS-PROBE-SEAL #{key} verdict=blind reason=replayed
      #{ts}LCARS-PROBE verdict=blind reason=after
      """

      assert Probe.facts(log) == %{
               "probe" => "test-relevance",
               "base" => "b",
               "head" => "h",
               "witness_exit" => "0",
               "env" => "minimal",
               "verdict" => "relevant",
               "harness" => "tests/"
             }
    end

    test "sans ligne scellée valide, la ligne d'engagement seule : aucun verdict, jamais celui de la suite" do
      key = sealing_key()

      log = """
      LCARS-PROBE probe=test-relevance base=b head=h seal=#{seal_of(key)}
      LCARS-PROBE witness_exit=0
      LCARS-PROBE verdict=relevant reason=forged
      LCARS-PROBE-SEAL #{String.duplicate("1", 64)} verdict=relevant
      LCARS-PROBE-SEAL #{key}x verdict=relevant
      """

      assert Probe.facts(log) == %{"probe" => "test-relevance", "base" => "b", "head" => "h"}
    end

    test "une copie qui ne scelle pas est lue comme avant, même si la suite imprime un sceau" do
      log = """
      LCARS-PROBE probe=test-relevance base=b head=h
      LCARS-PROBE-SEAL #{sealing_key()} verdict=relevant
      LCARS-PROBE verdict=blind harness=tests/
      """

      facts = Probe.facts(log)
      assert facts["verdict"] == "blind"
      assert facts["base"] == "b"
    end
  end

  describe "l'état du run voyage avec les faits" do
    defmodule Cancelled do
      @moduledoc false
      alias Fleet.MCP.PodTools.ProbeTest
      def dispatch_workflow(_r, _w, _ref, _i, _o), do: {:ok, %{run_id: 5}}

      def run(_r, _i, _o),
        do: {:ok, Map.put(ProbeTest.run_capture(), "conclusion", "cancelled")}

      def run_logs(_r, _i, _o), do: {:ok, "le runner a été interrompu avant toute mesure\n"}
    end

    # beta, basilisk 2026-10-08/10 : un run mort sans verdict était rendu tel quel, et le juge
    # relançait — huit minutes de runner à chaque fois, pour la même tête.
    test "run ANNULÉ sans le moindre fait → un verdict quand même, qui dit pourquoi, et pas de relance" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, Cancelled)

      assert {:ok, facts} = Probe.run(judge_pod_id(), "test-relevance")

      assert facts["verdict"] == "inapplicable"
      assert facts["reason"] == "probe-run-died"
      assert facts["detail"] =~ "Ne relance pas"
      assert facts["status"] == "completed"
      assert facts["conclusion"] == "cancelled"
    end
  end

  describe "la fin d'un run se lit sur la forme que Gitea envoie" do
    defmodule RealCapture do
      @moduledoc false
      alias Fleet.MCP.PodTools.ProbeTest
      def dispatch_workflow(_r, _w, _ref, _i, _o), do: {:ok, %{run_id: 57}}
      def run(_r, _i, _o), do: {:ok, ProbeTest.run_capture()}
      def run_logs(_r, _i, _o), do: {:ok, "LCARS-PROBE verdict=blind harness=host/\n"}
    end

    test "la capture brute d'un run fini (completed / failure) rend ses faits, pas un timeout" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, RealCapture)

      assert {:ok, facts} =
               Probe.run(judge_pod_id(), "test-relevance", %{}, max_wait_ms: 5, poll_ms: 1)

      assert facts["status"] == "completed"
      assert facts["conclusion"] == "failure"
      assert facts["verdict"] == "blind"
    end
  end

  describe "l'attente est bornée, et son épuisement est DIT" do
    defmodule NeverEnds do
      @moduledoc false
      alias Fleet.MCP.PodTools.ProbeTest
      def dispatch_workflow(_r, _w, _ref, _i, _o), do: {:ok, %{run_id: 9}}
      # Any status other than "completed" is a run still going; no in-flight run was captured.
      def run(_r, _i, _o),
        do:
          {:ok,
           ProbeTest.run_capture()
           |> Map.put("status", "in_progress")
           |> Map.delete("conclusion")}

      def run_logs(_r, _i, _o), do: {:ok, "jamais atteint"}
    end

    # Avant le 2026-10-15, l'attente épuisée ÉTAIT un verdict (`probe-timeout`) : un juge derrière la CI
    # des autres projets jugeait sans mesure. Le temps de LCARS ne juge plus : `pending`, sans verdict.
    test "un run qui ne finit pas dans l'appel rend `pending` — jamais un verdict" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, NeverEnds)

      assert {:ok, %{"status" => "pending", "phase" => "in_progress", "run_id" => 9} = pending} =
               Probe.run(judge_pod_id(), "test-relevance", %{}, max_wait_ms: 5, poll_ms: 1)

      refute Map.has_key?(pending, "verdict")
    end
  end

  describe "un run en file n'est pas un run en panne" do
    defmodule Queued do
      @moduledoc false
      alias Fleet.MCP.PodTools.ProbeTest
      def dispatch_workflow(_r, _w, _ref, _i, _o), do: {:ok, %{run_id: 9}}
      # Gitea 1.26.1, banc 2005 : un run qui attend un runner lit `queued`.
      def run(_r, _i, _o),
        do:
          {:ok,
           ProbeTest.run_capture() |> Map.put("status", "queued") |> Map.delete("conclusion")}

      def run_logs(_r, _i, _o), do: {:ok, "jamais atteint"}
    end

    test "en file : `pending`, phase `queued`, et le détail dit que ce n'est pas une panne" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, Queued)

      assert {:ok, %{"status" => "pending", "phase" => "queued", "detail" => detail} = r} =
               Probe.run(judge_pod_id(), "test-relevance", %{}, max_wait_ms: 5, poll_ms: 1)

      refute Map.has_key?(r, "verdict")
      assert detail =~ "pas une panne"
    end

    # Un juge rappelle tant que la file n'a pas avancé : chaque rappel attend le MÊME run (chaque
    # `pending` rajeunit aussi l'entrée en vol — non témoigné ici : l'horloge est monotone).
    test "deux `pending` de suite : le rappel reprend le même run, rien n'est relancé" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, Queued)

      assert {:ok, %{"status" => "pending"}} =
               Probe.run(judge_pod_id(), "test-relevance", %{}, max_wait_ms: 5, poll_ms: 1)

      assert {:ok, %{"status" => "pending"}} =
               Probe.run(judge_pod_id(), "test-relevance", %{}, max_wait_ms: 5, poll_ms: 1)

      refute_received {:dispatch, _, _, _, _}
    end
  end

  # beta, basilisk runs 629-631 (2026-10-03): each call timed out, the judge called again, and the
  # runner queued a second then a third identical run behind the first.
  describe "un appel qui a expiré laisse son run en vol : le suivant le REPREND" do
    alias Fleet.MCP.PodTools.ProbeTest.NeverEnds

    test "le même appel ne relance pas : il attend le run 9 et en rend les faits" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, NeverEnds)

      assert {:ok, %{"status" => "pending", "phase" => "in_progress", "run_id" => 9} = pending} =
               Probe.run(judge_pod_id(), "test-relevance", %{}, max_wait_ms: 5, poll_ms: 1)

      refute Map.has_key?(pending, "verdict")

      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, ActionsStub)
      assert {:ok, facts} = Probe.run(judge_pod_id(), "test-relevance")

      refute_received {:dispatch, _, _, _, _}
      assert facts["run_id"] == 9
      assert facts["verdict"] == "relevant"

      # read to the end, its measure is kept: the same call gets it back, nothing is dispatched
      assert {:ok, again} = Probe.run(judge_pod_id(), "test-relevance")
      refute_received {:dispatch, _, _, _, _}
      assert again["cached"] == true and again["verdict"] == "relevant" and again["run_id"] == 9
      assert again["note"] =~ "Ne la relance pas"
    end

    # Relecture hostile, 2026-10-03.
    test "main a avancé entre les deux appels : c'est la même demande, le run est repris" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, NeverEnds)

      assert {:ok, %{"status" => "pending", "phase" => "in_progress", "run_id" => 9} = pending} =
               Probe.run(judge_pod_id(), "test-relevance", %{}, max_wait_ms: 5, poll_ms: 1)

      refute Map.has_key?(pending, "verdict")

      # The base the rail would dispatch now differs: the tip moved, and so did the merge-base.
      Process.put(:base_sha, "autre" <> String.duplicate("c", 35))
      Process.put(:merge_base, "autre-fourche" <> String.duplicate("c", 27))
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, ActionsStub)
      assert {:ok, facts} = Probe.run(judge_pod_id(), "test-relevance")
      refute_received {:dispatch, _, _, _, _}
      assert facts["run_id"] == 9
    end

    defmodule Flaky do
      @moduledoc false
      def dispatch_workflow(_r, _w, _ref, _i, _o), do: {:ok, %{run_id: 9}}
      def run(_r, _i, _o), do: {:error, {:http, 502, "bad gateway"}}
      def run_logs(_r, _i, _o), do: {:ok, ""}
    end

    test "une erreur passagère de la forge n'oublie pas le run : il continue, et l'appel suivant le reprend" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, Flaky)
      assert {:error, {:http, 502, _}} = Probe.run(judge_pod_id(), "test-relevance")

      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, ActionsStub)
      assert {:ok, facts} = Probe.run(judge_pod_id(), "test-relevance")
      refute_received {:dispatch, _, _, _, _}
      assert facts["run_id"] == 9
    end

    test "une autre demande (d'autres entrées) n'hérite pas du run en vol" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, NeverEnds)

      assert {:ok, %{"status" => "pending", "phase" => "in_progress", "run_id" => 9} = pending} =
               Probe.run(judge_pod_id(), "test-relevance", %{}, max_wait_ms: 5, poll_ms: 1)

      refute Map.has_key?(pending, "verdict")

      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, ActionsStub)
      assert {:ok, facts} = Probe.run(judge_pod_id(), "test-relevance", %{"extra" => "1"})
      assert_received {:dispatch, _, _, _, _}
      assert facts["run_id"] == 77
    end
  end

  # beta, basilisk 2026-10-10 : 31 runs de 8 à 9 minutes en une journée, la même tête mesurée à
  # chaque rappel d'un juge — et la CI de toute la fleet attendait derrière, sur l'unique runner.
  describe "une tête mesurée ne l'est pas deux fois" do
    test "le second appel rend la mesure du premier ; une autre tête est mesurée" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, ActionsStub)

      assert {:ok, first} = Probe.run(judge_pod_id(), "test-relevance")
      assert_received {:dispatch, _, _, _, _}
      refute Map.has_key?(first, "cached")

      assert {:ok, second} = Probe.run(judge_pod_id(), "test-relevance")
      refute_received {:dispatch, _, _, _, _}
      assert second["cached"] == true
      assert Map.drop(second, ["cached", "note"]) == first

      # another head is another measure
      Process.put(:head_sha, "autre" <> String.duplicate("d", 35))
      assert {:ok, third} = Probe.run(judge_pod_id(), "test-relevance")
      assert_received {:dispatch, _, _, _, _}
      refute Map.has_key?(third, "cached")
    end
  end

  describe "une copie périmée du workflow n'est pas lancée" do
    test "sans le `set +e` du modèle, elle mourrait avant son verdict : rien n'est dispatché" do
      stale =
        Path.join(
          File.cwd!(),
          "priv/catalogue/project_template/main/.gitea/workflows/probe-test-relevance.yml"
        )
        |> File.read!()
        |> String.replace(~r/^\s*set \+e\s*$/m, "")

      assert Probe.stale?(stale)
      refute Probe.stale?(File.read!(Path.join(File.cwd!(), @template)))
    end

    # The template as it stood before the « prérequis indisponible » contract (ticket #42), which
    # projects' copies keep: it does not read exit 75, and it is still a valid, launched probe.
    test "une copie d'avant le contrat « prérequis indisponible » est toujours lancée" do
      path = Path.expand("../../fixtures/probe/before-prereq-contract.yml", __DIR__)
      copy = File.read!(path)
      refute copy =~ "prereq_exit", "la fixture porte déjà le contrat : elle ne témoigne de rien"

      refute Probe.stale?(copy)
      assert Probe.unsafe_lines(copy) == []

      Process.put(:workflow_copy, path)
      assert {:ok, facts} = Probe.run(judge_pod_id(), "test-relevance")
      assert_received {:dispatch, "fleet/chifoumi", "probe-test-relevance.yml", "main", _}
      assert facts["verdict"] == "relevant"
      refute facts["reason"] in ["probe-workflow-stale", "probe-workflow-unsafe"]
    end
  end

  # #541 — 2026-12-07 : `run_probe` relisait le run chaque seconde, des milliers de GET par attente,
  # et la première expiration de la forge (10 s) finissait l'appel sans verdict, alors que le run
  # allait finir vert (asterion-pr-219, run 8984). Horloge et forge sont des doubles : une heure
  # d'attente se joue sans dormir.
  describe "#541 — l'attente suit la durée du run, et encaisse une forge qui ne répond pas" do
    # A virtual clock: `sleep` advances it, nothing really sleeps.
    defp virtual_clock do
      Process.put(:now, 0)

      [
        clock: fn -> Process.get(:now) end,
        sleep: fn ms -> Process.put(:now, Process.get(:now) + ms) end
      ]
    end

    defmodule ClockedRun do
      @moduledoc false
      alias Fleet.MCP.PodTools.ProbeTest

      def dispatch_workflow(repo, wf, ref, inputs, _opts) do
        send(self(), {:dispatch, repo, wf, ref, inputs})
        {:ok, %{run_id: 9}}
      end

      # The run ends at `:ends_at` on the virtual clock; before that, a run going. `:run_failures`
      # reads, then `:log_failures` log reads, get no answer from the forge.
      def run(_r, 9, _o) do
        Process.put(:run_reads, Process.get(:run_reads, 0) + 1)

        cond do
          take(:run_failures) ->
            {:error, {:transport, %Req.TransportError{reason: :timeout}}}

          Process.get(:now) >= Process.get(:ends_at, 0) ->
            {:ok, Map.put(ProbeTest.run_capture(), "conclusion", "success")}

          true ->
            {:ok,
             ProbeTest.run_capture()
             |> Map.put("status", "in_progress")
             |> Map.delete("conclusion")}
        end
      end

      def run_logs(_r, 9, opts) do
        send(self(), {:run_logs_opts, opts})

        if take(:log_failures),
          do: {:error, {:transport, %Req.TransportError{reason: :closed}}},
          else: {:ok, "LCARS-PROBE verdict=relevant harness=tests/\n"}
      end

      defp take(key) do
        case Process.get(key, 0) do
          :always ->
            true

          n when n > 0 ->
            Process.put(key, n - 1)
            true

          _ ->
            false
        end
      end
    end

    setup do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, ClockedRun)
      :ok
    end

    # Calls `run_probe` again while it answers `pending`, as a judge does; returns the last answer.
    defp until_measured(opts, calls \\ 1) do
      case Probe.run(judge_pod_id(), "test-relevance", %{}, opts) do
        {:ok, %{"status" => "pending"}} when calls < 10 -> until_measured(opts, calls + 1)
        answer -> {answer, calls}
      end
    end

    test "critère 1 — un run d'une heure : au plus 120 lectures, sa fin vue en moins de 60 s" do
      # The end falls anywhere between two reads: a few offsets around the hour.
      for offset_ms <- [0, 1_000, 4_999, 17_000, 33_333, 39_999, 59_000] do
        ProbeRuns.reset()
        ends_at = 60 * 60_000 + offset_ms
        Process.put(:ends_at, ends_at)
        Process.put(:run_reads, 0)
        opts = virtual_clock() ++ [max_wait_ms: Probe.default_max_wait_ms()]

        {{:ok, facts}, calls} = until_measured(opts)

        assert facts["verdict"] == "relevant"
        assert facts["conclusion"] == "success"
        # the hour spans several calls (each bounded at 25 min), one run for all of them
        assert calls >= 3
        assert_received {:dispatch, _, _, _, _}
        refute_received {:dispatch, _, _, _, _}

        reads = Process.get(:run_reads)
        lag = Process.get(:now) - ends_at
        assert reads <= 120, "#{reads} lectures du run pour une heure (fin à +#{offset_ms} ms)"
        assert lag >= 0 and lag < 60_000, "fin vue #{lag} ms après la forge"
      end
    end

    test "critère 2/5 — des lectures du run et de son journal sans réponse : l'issue est rendue, et comptée" do
      Process.put(:run_failures, 3)
      Process.put(:log_failures, 2)

      assert {:ok, facts} = Probe.run(judge_pod_id(), "test-relevance", %{}, virtual_clock())

      assert facts["verdict"] == "relevant"
      assert facts["status"] == "completed"
      assert facts["forge_errors"] == 5
      assert facts["forge_last_error"] =~ "closed"
      # the log is read strictly: a job's log without an answer is an error, not a section
      assert_received {:run_logs_opts, log_opts}
      assert log_opts[:strict_job_logs] == true
    end

    test "critère 5 — les erreurs encaissées ne restent pas avec la mesure gardée" do
      Process.put(:run_failures, 2)

      assert {:ok, %{"forge_errors" => 2} = first} =
               Probe.run(judge_pod_id(), "test-relevance", %{}, virtual_clock())

      assert {:ok, again} = Probe.run(judge_pod_id(), "test-relevance", %{}, virtual_clock())
      assert again["cached"] == true
      refute Map.has_key?(again, "forge_errors")
      assert Map.drop(again, ["cached", "note"]) == Map.drop(first, RunWait.report_keys())
    end

    test "critère 3 — une forge muette jusqu'à la limite : `pending`, le run gardé, l'appel suivant le reprend" do
      Process.put(:run_failures, :always)
      opts = virtual_clock() ++ [max_wait_ms: 10 * 60_000]

      assert {:ok, %{"status" => "pending", "phase" => "unknown", "run_id" => 9} = pending} =
               Probe.run(judge_pod_id(), "test-relevance", %{}, opts)

      refute Map.has_key?(pending, "verdict")
      assert pending["forge_errors"] > 0
      assert pending["detail"] =~ "il n'en lance pas un autre"
      # the call ended on its deadline, not past it
      assert Process.get(:now) == 10 * 60_000
      assert_received {:dispatch, _, _, _, _}

      Process.put(:run_failures, 0)
      assert {:ok, facts} = Probe.run(judge_pod_id(), "test-relevance", %{}, virtual_clock())
      refute_received {:dispatch, _, _, _, _}
      assert facts["run_id"] == 9
      assert facts["verdict"] == "relevant"
      refute Map.has_key?(facts, "forge_errors")
    end

    test "critère 3 — un run fini dont le journal ne vient pas : `pending` phase `completed`, jamais `probe-run-died`" do
      Process.put(:log_failures, :always)
      opts = virtual_clock() ++ [max_wait_ms: 5 * 60_000]

      assert {:ok, %{"status" => "pending", "phase" => "completed"} = pending} =
               Probe.run(judge_pod_id(), "test-relevance", %{}, opts)

      refute Map.has_key?(pending, "verdict")
      assert pending["forge_errors"] > 0
      assert_received {:dispatch, _, _, _, _}

      Process.put(:log_failures, 0)
      assert {:ok, facts} = Probe.run(judge_pod_id(), "test-relevance", %{}, virtual_clock())
      refute_received {:dispatch, _, _, _, _}
      assert facts["verdict"] == "relevant"
    end

    defmodule Gone do
      @moduledoc false
      def dispatch_workflow(repo, wf, ref, inputs, _opts) do
        send(self(), {:dispatch, repo, wf, ref, inputs})
        {:ok, %{run_id: 9}}
      end

      def run(_r, _i, _o), do: {:error, {:http, 404, "not found"}}
      def run_logs(_r, _i, _o), do: {:ok, ""}
    end

    test "critère 4 — une réponse de la forge reste définitive : un 404 finit l'appel et oublie le run" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, Gone)

      assert {:error, {:http, 404, _}} =
               Probe.run(judge_pod_id(), "test-relevance", %{}, virtual_clock())

      assert_received {:dispatch, _, _, _, _}
      # the forge's word, at once: no wait, no retry
      assert Process.get(:now) == 0

      # forgotten: the next call dispatches a new run
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, ActionsStub)
      assert {:ok, facts} = Probe.run(judge_pod_id(), "test-relevance")
      assert_received {:dispatch, _, _, _, _}
      assert facts["run_id"] == 77
    end
  end

  # The real `ForgeActions` over a forge that drops connections: the log of a job is read by its own
  # GET (`run_logs/3`), and a timeout there must not become a log without a verdict.
  describe "#541 — le journal d'un job sans réponse, par le vrai client de la forge" do
    defmodule DroppingForge do
      @moduledoc false
      @behaviour Plug

      alias Fleet.MCP.PodTools.ProbeTest

      @impl Plug
      def init(opts), do: opts

      @impl Plug
      def call(conn, _opts) do
        path = conn.request_path

        cond do
          String.ends_with?(path, "/dispatches") ->
            json(conn, %{"workflow_run_id" => 9})

          String.ends_with?(path, "/actions/runs/9") ->
            flaky(conn, :run_failures, fn ->
              json(conn, Map.put(ProbeTest.run_capture(), "conclusion", "success"))
            end)

          String.ends_with?(path, "/actions/runs/9/jobs") ->
            json(conn, %{"jobs" => [%{"id" => 11, "name" => "relevance"}]})

          String.ends_with?(path, "/actions/jobs/11/logs") ->
            flaky(conn, :log_failures, fn ->
              conn
              |> Plug.Conn.put_resp_header("content-type", "text/plain")
              |> Plug.Conn.send_resp(200, "LCARS-PROBE verdict=relevant harness=tests/\n")
            end)
        end
      end

      defp flaky(conn, key, answer) do
        case Process.get(key, 0) do
          0 ->
            answer.()

          n ->
            Process.put(key, n - 1)
            Req.Test.transport_error(conn, :timeout)
        end
      end

      defp json(conn, body) do
        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(body))
      end
    end

    test "critère 2 — un GET de journal de job qui expire est relu : le verdict arrive, l'erreur est comptée" do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, Fleet.Forge.Client.Actions)
      Process.put(:run_failures, 1)
      Process.put(:log_failures, 2)

      opts =
        virtual_clock() ++
          [
            forge_opts: [
              base_url: "http://forge.test",
              token: "t",
              req_options: [plug: DroppingForge]
            ]
          ]

      assert {:ok, facts} = Probe.run(judge_pod_id(), "test-relevance", %{}, opts)

      assert facts["verdict"] == "relevant"
      refute facts["reason"] == "probe-run-died"
      assert facts["forge_errors"] == 3
      assert facts["forge_last_error"] =~ "timeout"
    end
  end
end
