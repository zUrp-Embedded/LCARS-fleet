defmodule Fleet.Probe.WhyTest do
  @moduledoc """
  The sentences of `Fleet.Probe.why/1`, pinned word for word: the human reads them in French
  beside the cause token, through `lcars probe`, the control socket and the architect's tool.
  The tokens themselves are the machine's word and are tested where they are produced.
  """
  use ExUnit.Case, async: true

  test "an unknown verb names the five verbs, in French" do
    assert Fleet.Probe.why(:unknown_verb) ==
             "le verbe n'est pas l'un de start, stop, restart, status, update"
  end

  test "each named cause has its French sentence" do
    assert Fleet.Probe.why(:unknown_probe) ==
             "aucune probe de ce nom n'a appele cette fleet depuis le demarrage du runtime — " <>
               "les noms qui l'ont fait sont dans la liste des probes"

    assert Fleet.Probe.why(:probe_expired) ==
             "cette probe est muette depuis plus de 150 s : elle a quitte la liste avec ses " <>
               "ordres, et y revient a son prochain appel"

    assert Fleet.Probe.why(:bad_args) ==
             "args doit etre un objet JSON de 4 Kio au plus une fois encode"

    assert Fleet.Probe.why(:queue_full) ==
             "cette probe a deja 16 ordres en attente : elle les prend a son prochain appel, " <>
               "puis la file a de nouveau de la place"

    assert Fleet.Probe.why(:no_code_free) ==
             "tous les codes d'enregistrement sont pris : reessaie dans l'heure"
  end

  test "a cause without a sentence is still refused in French, with its token" do
    assert Fleet.Probe.why(:something_else) == "refuse : :something_else"
  end
end
