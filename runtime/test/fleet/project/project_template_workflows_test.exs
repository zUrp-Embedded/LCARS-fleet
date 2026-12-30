defmodule Fleet.Project.TemplateWorkflowsTest do
  use ExUnit.Case, async: true

  @moduledoc """
  Verifie les textes des workflows livres et leur accord avec les lecteurs Elixir.
  Les regex controlent des motifs, pas l'ensemble de la semantique YAML, les codes
  de sortie possibles ni les protections effectives d'un runner Gitea.
  """

  @workflows_dir "priv/catalogue/project_template/main/.gitea/workflows"
  @template_md "priv/catalogue/project_template/main/CLAUDE.md"

  defp wf_dir, do: Path.join(File.cwd!(), @workflows_dir)
  defp read_wf(name), do: wf_dir() |> Path.join(name) |> File.read!()

  defp workflow_name(content) do
    [_, name] = Regex.run(~r/^name:\s*(\S+)/m, content)
    name
  end

  # Comparateur local du nom avant /, adapte aux contextes actuels ; pas un moteur de glob Gitea.
  defp glob_prefix(glob), do: glob |> String.split("/") |> List.first() |> String.trim()
  defp matches_glob?(workflow_name, glob), do: workflow_name == glob_prefix(glob)

  describe "la garde de nommage — la seule chose qui empêche une sonde de devenir un mur" do
    test "AUCUN workflow `probe-*` ne matche les contextes exigés sur main" do
      # Lire les contextes chez Faces pour suivre les changements de protection.
      globs = Fleet.Project.Onboard.Faces.main_status_check_contexts()

      # Refuser un prefixe vide ; cela ne valide pas toute syntaxe de glob.
      prefixes = Enum.map(globs, &glob_prefix/1)
      refute Enum.any?(prefixes, &(&1 == "")), "glob non interprétable : #{inspect(globs)}"

      probes = wf_dir() |> File.ls!() |> Enum.filter(&String.starts_with?(&1, "probe-"))

      # Exiger au moins une sonde pour eviter une verification vide.
      assert probes != [], "aucun workflow `probe-*` trouvé — l'instrument mesure le vide"

      for file <- probes, glob <- globs do
        name = workflow_name(read_wf(file))

        refute matches_glob?(name, glob),
               "#{file} s'appelle #{inspect(name)} et matche #{inspect(glob)} : sa sonde " <>
                 "deviendrait un statut REQUIS de la protection de main, donc un mur qui bloque " <>
                 "le merge — l'inverse exact de son objet."
      end
    end

    test "TÉMOIN — `ci.yml`, lui, matche : sans ça la garde ci-dessus passerait pour rien" do
      # Temoin positif : un comparateur toujours faux doit echouer ici.
      [glob | _] = Fleet.Project.Onboard.Faces.main_status_check_contexts()
      assert matches_glob?(workflow_name(read_wf("ci.yml")), glob)
    end
  end

  describe "probe-test-relevance.yml — le contrat de dispatch" do
    setup do: %{wf: read_wf("probe-test-relevance.yml")}

    test "déclenchable HORS push, et seulement comme ça", %{wf: wf} do
      # Verifier dispatch et absence des deux declencheurs push/PR ; les autres ne sont pas examines.
      assert wf =~ ~r/^\s+workflow_dispatch:/m
      refute wf =~ ~r/^\s+push:/m
      refute wf =~ ~r/^\s+pull_request:/m
    end

    test "les quatre entrées que le rail doit fournir sont déclarées", %{wf: wf} do
      # Les quatre noms d'entree attendus doivent figurer dans le texte.
      for input <- ~w(base_sha head_sha harness test_cmd) do
        assert wf =~ ~r/^\s+#{input}:/m, "entrée `#{input}` absente du workflow_dispatch"
      end
    end

    test "`harness` est la seule entrée FACULTATIVE — l'absence est un cas, pas une panne", %{
      wf: wf
    } do
      # Seule l'option required:false de harness est verifiee ici.
      assert wf =~ ~r/harness:\s*\n\s+description:.*\n\s+required:\s*false/m
    end

    test "sort TOUJOURS en 0 : la sonde rapporte, elle ne tranche pas", %{wf: wf} do
      # Cherche exit 0 et l'absence de exit 1 ; ne prouve pas que toute execution termine en zero.
      refute wf =~ ~r/exit\s+1/
      assert wf =~ "exit 0"
    end

    test "le fait sort sous LE préfixe QUE LE RAIL CHERCHE, lisible dans les logs du JOB", %{
      wf: wf
    } do
      # Extraire le prefixe du consommateur pour detecter une divergence avec le workflow.
      prefixe =
        "lib/fleet/mcp/pod_tools/probe.ex"
        |> File.read!()
        |> then(&Regex.run(~r/@fact_prefix\s+"([^"]+)"/, &1))
        |> Enum.at(1)

      assert is_binary(prefixe) and prefixe != ""

      assert wf =~ prefixe,
             "le workflow livré n'écrit pas le préfixe que `Probe` cherche (#{prefixe}) — " <>
               "la sonde tournerait et le rail ne lirait aucun fait"

      for verdict <- ~w(relevant blind inapplicable) do
        assert wf =~ "verdict=#{verdict}", "le verdict `#{verdict}` n'est émis nulle part"
      end
    end

    test "la sonde tourne dans l'image de `ci.yml` — sinon une suite bash y est rouge au témoin",
         %{
           wf: wf
         } do
      image = fn text ->
        Regex.scan(~r/^\s+container:\s*(\S+)\s*$/m, text, capture: :all_but_first)
        |> List.flatten()
      end

      ci_images = image.(read_wf("ci.yml"))

      assert ci_images != [], "ci.yml ne nomme aucune image — l'instrument mesure le vide"
      assert image.(wf) == Enum.uniq(ci_images)
    end

    # Actions interpolates expressions in the WHOLE `run:` text, comments included: one it cannot
    # read killed the probe before its first line on every project (2026-09-23 → 2026-10-02).
    test "aucune expression d'Actions hors des affectations `env:` — pas même en commentaire", %{
      wf: wf
    } do
      env_mapping = ~r/^\s*[A-Z_][A-Z0-9_]*:\s*\$\{\{\s*[a-z_.]+\s*\}\}\s*$/

      stray =
        wf
        |> String.split("\n")
        |> Enum.filter(&String.contains?(&1, "${{"))
        |> Enum.reject(&Regex.match?(env_mapping, &1))

      assert stray == [], "expression(s) hors env: #{inspect(stray)}"
    end

    test "la commande `## Test` est jouée comme un `run:` de la CI : bash, -eo pipefail", %{
      wf: wf
    } do
      assert wf =~ ~s(bash --noprofile --norc -eo pipefail "$cmd_file")
      refute wf =~ ~s(sh -e "$cmd_file")
    end

    test "le TÉMOIN existe : une suite déjà rouge rend `inapplicable`, pas `relevant`", %{wf: wf} do
      # Une suite deja rouge doit rendre la mesure inapplicable ; ici on cherche le marqueur.
      assert wf =~ "verdict=inapplicable reason=head-suite-red"
    end
  end

  # The template's executed behaviour is proved by ProbePredicateTest; LCARS's copy cannot run
  # outside its privileged runner, so its agreement with the template is read here, on the text.
  @lcars_copy "../.gitea/workflows/probe-test-relevance.yml"

  # From the contract's banner to the closing brace of `prereq_unavailable`.
  defp prereq_block(text) do
    case Regex.run(~r/^ *# ── LE CONTRAT « PRÉREQUIS INDISPONIBLE ».*?\n *\}\n/ms, text) do
      [block] -> block
      nil -> nil
    end
  end

  describe "le contrat « prérequis indisponible » — gabarit et copie de LCARS ensemble" do
    setup do
      %{
        copies: %{
          "gabarit" => read_wf("probe-test-relevance.yml"),
          "copie de LCARS" => File.cwd!() |> Path.join(@lcars_copy) |> File.read!()
        }
      }
    end

    test "le bloc qui lit le signal est le même, octet pour octet", %{copies: copies} do
      blocks = Map.new(copies, fn {name, text} -> {name, prereq_block(text)} end)

      for {name, block} <- blocks do
        assert block =~ "prereq_exit=75", "#{name} : pas de bloc du contrat"
        assert block =~ "reason=prerequisite-unavailable"
      end

      assert blocks["gabarit"] == blocks["copie de LCARS"]
    end

    test "chaque passe lit le signal AVANT de lire un rouge", %{copies: copies} do
      for {name, text} <- copies,
          {var, pass} <- [{"witness", "witness"}, {"reverted", "measure"}] do
        signal = ~s(if [ "$#{var}" -eq "$prereq_exit" ]; then)
        red = ~s(if [ "$#{var}" -ne 0 ]; then)

        parts = String.split(text, signal, parts: 2)
        assert length(parts) == 2, "#{name} : la passe #{pass} ne lit pas le signal"
        [_, after_signal] = parts

        next_line = after_signal |> String.split("\n", parts: 3) |> Enum.at(1) |> String.trim()
        assert next_line == "prereq_unavailable #{pass}"

        assert String.contains?(after_signal, red), "#{name} : le signal est lu après le rouge"
      end
    end
  end

  # From a block's banner to the line that closes it.
  defp shared_block(text, banner, last) do
    case Regex.run(
           ~r/^ *# ── #{Regex.escape(banner)}.*?\n[^\n]*#{Regex.escape(last)}[^\n]*\n/ms,
           text
         ) do
      [block] -> block
      nil -> nil
    end
  end

  describe "le sceau des faits et la relecture de la sortie — gabarit et copie de LCARS ensemble" do
    setup do
      %{
        copies: %{
          "gabarit" => read_wf("probe-test-relevance.yml"),
          "copie de LCARS" => File.cwd!() |> Path.join(@lcars_copy) |> File.read!()
        }
      }
    end

    test "leurs deux blocs sont les mêmes, octet pour octet", %{copies: copies} do
      for {banner, last} <- [
            {"LE SCEAU DES FAITS", "seal=${seal}\""},
            {"LA SORTIE DU CODE DE LA TÊTE", "replay() {"}
          ] do
        blocks = Map.new(copies, fn {name, text} -> {name, shared_block(text, banner, last)} end)

        for {name, block} <- blocks, do: assert(block, "#{name} : pas de bloc « #{banner} »")
        assert blocks["gabarit"] == blocks["copie de LCARS"], banner
      end
    end

    test "chaque passe de la suite écrit dans le fichier relu, jamais au journal", %{
      copies: copies
    } do
      for {name, text} <- copies do
        assert text =~ ~s(run_suite >"$head_out" 2>&1 ; witness=$?\n), name
        assert text =~ ~s(run_suite >"$head_out" 2>&1 ; reverted=$?\n), name
        refute text =~ ~r/run_suite ;/, "#{name} : une passe écrit encore au journal"
      end
    end
  end

  describe "le CLAUDE.md du template — la huitième section" do
    setup do: %{md: File.cwd!() |> Path.join(@template_md) |> File.read!()}

    test "`## Harness` est documentée et NE PEUT PAS être confondue avec `## Test`", %{md: md} do
      assert md =~ "## Harness"

      # La frontiere de mot de RepoSections ferait de Test paths une section Test.
      refute md =~ ~r/^##\s+Test paths/m
    end

    test "PREUVE du piège : `## Test paths` serait bien extraite comme une section `## Test`" do
      # Temoin positif du comportement d'extraction qui motive le nom Harness.
      assert Fleet.SPBuilder.RepoSections.extract("## Test paths\n\ntests/\n") =~ "Test paths",
             "le parseur ignore ce titre : le piège n'existe pas, ce test non plus"
    end

    test "et `## Harness`, elle, NE voyage PAS au pod — même quand des sections voyagent", %{
      md: md
    } do
      # Ajouter une section Test reconnue pour que l'absence de Harness ne soit pas un resultat vide.
      rempli = md <> "\n## Test\n\nsh test.sh\n"
      extrait = Fleet.SPBuilder.RepoSections.extract(rempli)

      assert extrait =~ "sh test.sh",
             "le parseur n'a rien extrait : la mesure suivante ne vaut rien"

      # Harness appartient au lecteur du rail, pas aux sections envoyees au pod.
      refute extrait =~ "Harness"
    end
  end
end
