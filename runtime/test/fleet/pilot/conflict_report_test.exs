defmodule Fleet.Pilot.ConflictReportTest do
  @moduledoc """
  Checks rendered trace summaries, outcome attribution and selected missing-data
  fallbacks. Rendering claims are tested as text, not proof of a push or jury rerun;
  these cases do not establish totality over malformed nested values.
  """
  use ExUnit.Case, async: true

  alias Fleet.Conflict.{ConfidenceScore, DecisionTrace, Hunk, Report}
  alias Fleet.Pilot.{ConflictProbe, ConflictReport}

  defp hunk(opts \\ []) do
    %Hunk{
      base_lines: [],
      ours_lines: ["a"],
      theirs_lines: ["b"],
      start_line: Keyword.get(opts, :line, 1),
      type: Keyword.get(opts, :type, :complex),
      confidence: %ConfidenceScore{score: 10, label: Keyword.get(opts, :label, :low)},
      explanation: Keyword.get(opts, :explanation, ""),
      trace: %DecisionTrace{
        selected: Keyword.get(opts, :type, :complex),
        summary: Keyword.get(opts, :summary, ""),
        has_base: false
      },
      zdiff3: false
    }
  end

  defp diagnosis(hunks, totals \\ %{}) do
    %{
      files: %{"lib/a.ex" => %{hunks: hunks}},
      totals: Map.merge(%{total: length(hunks), trivial: 0, complex: 0, writable: 0}, totals)
    }
  end

  defp clean_report, do: %Report{hunks: [], stats: %{trivial: 0, complex: 0, total: 0}}
  defp residual_report, do: %Report{hunks: [], stats: %{trivial: 0, complex: 1, total: 1}}

  defp hunk_report,
    do: %Report{hunks: [hunk(line: 7)], stats: %{trivial: 0, complex: 1, total: 1}}

  defp probe_diagnosis(files) do
    %{files: files, totals: ConflictProbe.aggregate(files)}
  end

  describe "what the report carries" do
    test "each hunk arrives with its line, its type, its confidence and the TRACE'S OWN sentence" do
      body =
        [
          hunk(
            line: 12,
            type: :complex,
            label: :low,
            summary: "aucun motif trivial ne s'applique"
          )
        ]
        |> diagnosis()
        |> ConflictReport.render(:all_semantic)

      assert body =~ "ligne 12"
      assert body =~ "`complex`"
      assert body =~ "confiance `low`"
      assert body =~ "aucun motif trivial ne s'applique"
    end

    test "the summary written by the classifier wins over the generic explanation" do
      body =
        [hunk(summary: "la base prouve que seul ours a changé", explanation: "générique")]
        |> diagnosis()
        |> ConflictReport.render(:auto_resolved)

      assert body =~ "la base prouve"
      refute body =~ "générique"
    end

    test "a hunk with NO recorded reason says so — an empty bullet reads as nothing to say" do
      body =
        [hunk(summary: "", explanation: "")]
        |> diagnosis()
        |> ConflictReport.render(:all_semantic)

      assert body =~ "aucune trace enregistrée"
      assert body =~ "anomalie du classifieur"
    end
  end

  describe "the two outcomes are the same evidence, one sentence apart" do
    test "an auto-resolution says the machine wrote AND that the jury re-judges the new head" do
      body =
        [hunk(type: :one_side_change)] |> diagnosis() |> ConflictReport.render(:auto_resolved)

      assert body =~ "résolu automatiquement"
      assert body =~ "juges re-jugent"

      assert body =~ "system_starfleet"
      assert body =~ "posté par le chief"
    end

    test "an all-semantic hand-off says nothing was written to the branch" do
      body = [hunk()] |> diagnosis() |> ConflictReport.render(:all_semantic)

      assert body =~ "rien n'est résoluble mécaniquement"
      assert body =~ "Aucune écriture n'a été faite"
      refute body =~ "résolu automatiquement"
    end

    test "a conflict with no recognised hunk goes to the producer — the report no longer skips it" do
      body = [hunk()] |> diagnosis() |> ConflictReport.render(:all_semantic)

      assert body =~ "il part au producteur"
      assert body =~ "**producteur**, qui a le brief et le code"
      assert body =~ "la passe d'exception puis l'architecte"
      refute body =~ ~r/sauté/i
    end
  end

  describe "it must never break the act it describes" do
    test "a diagnosis with only TOTALS renders a thinner report and NAMES what it lacks" do
      body = ConflictReport.render(%{totals: %{none_trivial?: true}}, :all_semantic)

      assert body =~ "pas de détail par fichier"
      assert body =~ "seuls les totaux"
    end

    test "a diagnosis of an unexpected shape does not raise — the report is best-effort" do
      assert is_binary(ConflictReport.render(%{}, :all_semantic))
      assert is_binary(ConflictReport.render(:not_a_map, :auto_resolved))
      assert is_binary(ConflictReport.render(nil, :auto_resolved))
    end

    test "a file report with no hunks is named, not silently skipped" do
      body =
        ConflictReport.render(%{files: %{"lib/x.ex" => %{}}, totals: %{}}, :all_semantic)

      assert body =~ "lib/x.ex"
      assert body =~ "rien à détailler"
    end
  end

  # The probe reports every path changed on both sides: clean merges come back as
  # `hunks: []` with a zero total, its residual as `hunks: []` with a total of one.
  describe "which files the report lists" do
    test "a file that merges clean is not listed" do
      body =
        %{"lib/clean.ex" => clean_report(), "lib/a.ex" => hunk_report()}
        |> probe_diagnosis()
        |> ConflictReport.render(:all_semantic)

      refute body =~ "lib/clean.ex"
      assert body =~ "### `lib/a.ex`"
    end

    test "a conflict the probe could not analyse is listed and says to resolve it by hand" do
      body =
        %{"lib/residual.ex" => residual_report(), "lib/clean.ex" => clean_report()}
        |> probe_diagnosis()
        |> ConflictReport.render(:all_semantic)

      assert body =~ "### `lib/residual.ex`\n\n- **conflit non analysé**"
      assert body =~ "à résoudre à la main"
      refute body =~ "rien à détailler"
    end

    test "the count line matches the listed files, and all-clean shows no empty file section" do
      mixed =
        %{
          "lib/a.ex" => hunk_report(),
          "lib/residual.ex" => residual_report(),
          "lib/clean.ex" => clean_report()
        }
        |> probe_diagnosis()
        |> ConflictReport.render(:all_semantic)

      assert mixed =~ "**2 hunk(s)**"
      assert length(Regex.scan(~r/^### /m, mixed)) == 2

      all_clean =
        %{"lib/clean.ex" => clean_report(), "lib/other.ex" => clean_report()}
        |> probe_diagnosis()
        |> ConflictReport.render(:all_semantic)

      assert all_clean =~ "**0 hunk(s)**"
      refute all_clean =~ "### "
      refute all_clean =~ "lib/clean.ex"
      assert all_clean =~ "aucun fichier en conflit"
    end
  end
end
