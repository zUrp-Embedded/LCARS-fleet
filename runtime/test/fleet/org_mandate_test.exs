defmodule Fleet.OrgMandateTest do
  @moduledoc "The machine line of an org mandate: written, read back, never guessed."
  use ExUnit.Case, async: true

  alias Fleet.OrgMandate

  test "a marker reads back as what it was written from" do
    assert {:ok, %{meta: "fleet/site", parent: 12}} =
             OrgMandate.parse("brief\n\n---\n" <> OrgMandate.marker("fleet/site", 12) <> "\n")

    assert {:ok, %{meta: "fleet/site", parent: nil}} =
             OrgMandate.parse(OrgMandate.marker("fleet/site", nil))
  end

  test "no marker, or a marker quoted inside a line, is no mandate" do
    assert OrgMandate.parse("an ordinary ticket") == :none

    assert OrgMandate.parse("see `<!-- lcars:org-mandate meta=fleet/site parent=1 -->` above") ==
             :none

    assert OrgMandate.parse(nil) == :none
  end

  # Revue 2026-10-08 : un marqueur sur n'importe quelle ligne faisait foi — un agent l'écrivait
  # dans son résumé, ou en citait un second pour effacer la provenance.
  test "only the system trailer is a provenance: last line, or just before the op marker" do
    m = OrgMandate.marker("fleet/site", 3)
    op = "<!-- lcars-op:0123456789abcdef -->"

    assert {:ok, %{meta: "fleet/site"}} = OrgMandate.parse("corps\n" <> m <> "\n" <> op <> "\n")
    assert {:ok, %{meta: "fleet/site"}} = OrgMandate.parse("corps\r\n" <> m <> "\r\n" <> op)

    assert {:ok, %{meta: "fleet/site"}} =
             OrgMandate.parse(
               OrgMandate.marker("fleet/other", 1) <> "\ncorps\n" <> m <> "\n" <> op
             )

    assert OrgMandate.parse(m <> "\ncorps\n" <> op) == :none
    assert OrgMandate.parse("corps\n" <> m <> "\nune ligne de plus") == :none
  end

  test "an agent text carrying the vocabulary is a forgery" do
    assert OrgMandate.forged?("résumé\n" <> OrgMandate.marker("fleet/site", nil))
    assert OrgMandate.forged?("voir lcars:org-mandate")
    refute OrgMandate.forged?("un mandat de l'org, en mots")
    refute OrgMandate.forged?(nil)
  end

  test "a campaign's entry lines read back, each once, CRLF included; nothing else is one" do
    text =
      "Mandat émis\n" <>
        OrgMandate.entry_marker("fleet/basilisk", 5) <>
        "\r\nencore\n" <>
        OrgMandate.entry_marker("fleet/unicorn", 8) <>
        "\n" <>
        OrgMandate.entry_marker("fleet/basilisk", 5) <>
        "\nvoir aussi " <>
        OrgMandate.entry_marker("x/y", 1)

    assert OrgMandate.entries(text) == [{"fleet/basilisk", 5}, {"fleet/unicorn", 8}]
    assert OrgMandate.entries(nil) == []
  end

  test "a mandate of a campaign: its meta-project (case aside) and that campaign" do
    body = "brief\n" <> OrgMandate.marker("Fleet/Site", 12)
    assert OrgMandate.of_campaign?(body, "fleet/site", 12)
    refute OrgMandate.of_campaign?(body, "fleet/site", 13)
    refute OrgMandate.of_campaign?(body, "fleet/other", 12)

    refute OrgMandate.of_campaign?(
             "brief\n" <> OrgMandate.marker("fleet/site", nil),
             "fleet/site",
             12
           )
  end
end
