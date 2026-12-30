defmodule Fleet.Pilot.StepDispatcher.ArchEscalationTest do
  @moduledoc """
  Exercises returned label failures and escalation text through the public API.
  Stateless forge doubles observe neither persisted labels nor subsequent poller retries.
  """
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  alias Fleet.Pilot.StepDispatcher.ArchEscalation
  alias Fleet.Pilot.StepDispatcher.ArchEscalation.Seams

  defmodule LabelFailForge do
    # Comment succeeds but throttle write fails.
    def post_comment(_repo, _n, _body, _opts), do: {:ok, :posted}
    def add_label(_repo, _n, _label, _opts), do: {:error, {:http, 500, "label boom"}}
    def remove_label(_repo, _n, _label, _opts), do: {:ok, :removed}
  end

  defmodule OkForge do
    # Real `ForgeClient.post_comment/4` shape = {:ok, :posted | :already}, NOT {:ok, 1}.
    def post_comment(_repo, _n, _body, _opts), do: {:ok, :posted}
    def add_label(_repo, _n, _label, _opts), do: {:ok, :added}
    # awaits-arch ⇒ ¬in-flight (invariant 2026-07-19): verified removal on escalation.
    def remove_label(_repo, _n, _label, _opts), do: {:ok, :removed}
  end

  defmodule RemoveFailForge do
    # Throttle succeeds but stale in-flight removal fails.
    def post_comment(_repo, _n, _body, _opts), do: {:ok, :posted}
    def add_label(_repo, _n, _label, _opts), do: {:ok, :added}
    def remove_label(_repo, _n, _label, _opts), do: {:error, {:http, 500, "remove boom"}}
  end

  # Records the dedup marker the escalation is posted under.
  defmodule SignatureForge do
    def post_comment(_repo, _n, _body, opts) do
      send(self(), {:signature, Keyword.fetch!(opts, :dedup_signature)})
      {:ok, :posted}
    end

    def add_label(_repo, _n, _label, _opts), do: {:ok, :added}
    def remove_label(_repo, _n, _label, _opts), do: {:ok, :removed}
  end

  @head "lcars/issue-42-engineer"

  defp seams(forge), do: %Seams{forge: forge, repo: "fleet/proj", forge_opts: []}

  test "throttle label FAILS → return {:error, escalation_incomplete} AND log LOUD (honest tally, C-02)" do
    log =
      capture_log(fn ->
        assert {:error, {:escalation_incomplete, 5, {:awaits_arch_label_failed, _}}} =
                 ArchEscalation.escalate_rework(seams(LabelFailForge), 5, @head, %{
                   rounds: 4,
                   budget: 3
                 })
      end)

    # Use module-specific text to reduce false positives from concurrent captured logs.
    assert log =~ "ArchEscalation:"
    assert log =~ "until the label sticks"
  end

  test "throttle label OK → return {:skipped, _escalated}, NO churn log" do
    log =
      capture_log(fn ->
        assert {:skipped, {:rework_exhausted_escalated, 5}} =
                 ArchEscalation.escalate_rework(seams(OkForge), 5, @head, %{rounds: 4, budget: 3})
      end)

    # Avoid shared failure text from other modules; concurrent calls to this module can still overlap.
    refute log =~ "ArchEscalation:"
  end

  test "throttle OK but in-flight retrait FAILS → {:error, escalation_incomplete/in_flight_removal_failed} + LOUD (CI-04)" do
    log =
      capture_log(fn ->
        assert {:error, {:escalation_incomplete, 5, {:in_flight_removal_failed, _}}} =
                 ArchEscalation.escalate_rework(seams(RemoveFailForge), 5, @head, %{
                   rounds: 4,
                   budget: 3
                 })
      end)

    # Require both the module prefix and removal-specific text.
    assert log =~ "ArchEscalation:"
    assert log =~ "NOT removed"
    assert log =~ "invariant awaits-arch⇒¬in-flight violated"
  end

  describe "escalate_merge_blocked/5 — the architect reads the CAUSE, not the catch-all" do
    # CI causes must not fall through to an invented unclassified Git failure.
    defmodule CaptureForge do
      def post_comment(_repo, n, body, _opts) do
        send(self(), {:escalation_body, n, body})
        {:ok, :posted}
      end

      def add_label(_repo, _n, _label, _opts), do: {:ok, :added}
      def remove_label(_repo, _n, _label, _opts), do: {:ok, :removed}
    end

    defp body_for(class, reason) do
      assert {:skipped, {:merge_blocked_escalated, 6}} =
               ArchEscalation.escalate_merge_blocked(seams(CaptureForge), 6, @head, class, reason)

      assert_received {:escalation_body, 42, body}
      body
    end

    test "{:ci_stalled, :unclaimed} → names the runner, never « non classifié »" do
      body =
        body_for({:ci_stalled, :unclaimed}, "aucun runner ne réclame le job (label `lcars`).")

      assert body =~ "BLOQUÉE"
      refute body =~ "non classifié"
    end

    test "{:ci_stalled, :pending} → the pending clause" do
      body = body_for({:ci_stalled, :pending}, "plus de 45 min sans verdict")
      assert body =~ "PENDANTE"
      refute body =~ "non classifié"
    end

    test "{:ci_impossible, :no_workflow} → points at the CI rail, not at a rebase" do
      body = body_for({:ci_impossible, :no_workflow}, "aucun workflow déclaré.")
      assert body =~ "IMPOSSIBLE"
      assert body =~ "project_reset_ci_rail"
      refute body =~ "non classifié"
    end

    test ":ci_red_loop → the producer cannot turn it green" do
      body = body_for(:ci_red_loop, "deux têtes rouges.")
      assert body =~ "ROUGE"
      refute body =~ "non classifié"
    end

    test ":provenance_incoherent → the wall's refusal, a terminal state named to a human" do
      body = body_for(:provenance_incoherent, {:base_not_ancestor, "a", "b"})
      assert body =~ "PROVENANCE"
      assert body =~ "base_not_ancestor"
      refute body =~ "non classifié"
    end

    test ":off_limits → a path the org holds, the way out named, no conflict asked" do
      body = body_for(:off_limits, "LICENSE")
      assert body =~ "`LICENSE`"
      assert body =~ "DÉTIENT"
      refute body =~ "non classifié"
      refute body =~ ~r/fusionne `main`/
    end

    test "an unknown class still lands in the catch-all (the floor is kept)" do
      assert body_for(:something_new, "?") =~ "non classifié"
    end

    test "the gesture follows the cause: a non-Git cause never asks for a conflict resolution" do
      for {class, reason} <- [
            {{:ci_stalled, :unclaimed}, "m."},
            {{:ci_impossible, :no_workflow}, "m."},
            {:ci_red_loop, "m."},
            {:provenance_incoherent, :x}
          ] do
        body = body_for(class, reason)

        # Non-Git causes must not also instruct a merge of main.
        refute body =~ ~r/fusionne `main`/,
               "#{inspect(class)}: a cause with no conflict asks for a conflict resolution"
      end

      conflict =
        body_for(:conflict, {:conflict_rework_exhausted, ledger(2, 1, 0), :exception_pass_spent})

      # The architect cannot push: its gestures are the ones it has, a merge is its human's.
      assert conflict =~ "tu n'as aucun outil qui pousse dans la branche"
      assert conflict =~ "`issue_create` avec `supersedes`"
      assert conflict =~ "`issue_retire`"
      assert conflict =~ "ton humain, qui peut fusionner `main`"
      assert conflict =~ "Lever le mandat sans l'un d'eux te rend cette escalade"
      refute conflict =~ "Reprends : fusionne"
      # The fleet does not rewrite history: no gesture it suggests is a rebase.
      refute conflict =~ ~r/rebase/

      assert body_for(
               :conflict,
               {:conflict_rework_exhausted, ledger(2, 1, 0), :exception_pass_disabled}
             ) =~ "la passe chief n'est pas armée"
    end

    test "a forge that failed is not a conflict that does not converge: lifting resumes the ladder" do
      body = body_for(:conflict, {:conflict_budget_unreadable, :forge_down})

      assert body =~ "ILLISIBLE"
      assert body =~ "lever le mandat relance l'échelle"
      refute body =~ "te rend cette escalade"
    end

    test "the conflict ladder's own reasons are read, not replaced by a generic git conflict" do
      assert body_for(
               :conflict,
               {:conflict_rework_exhausted, ledger(2, 1, 0), :exception_pass_spent}
             ) =~
               "2 passe(s) du producteur et 1 du chief"

      assert body_for(:rerequest_read_failed, :forge_down) =~ "re-demandés"
      refute body_for(:rerequest_read_failed, :forge_down) =~ "non classifié"
    end

    # cyclops#310, 2026-10-23: three conflicts resolved in a row read « sans converger », and the
    # merge refusal, quoted as the chief's outcome, read as a forge error the chief had tripped on.
    test "an exhausted conflict says which conflict does not converge, and quotes no merge error" do
      body =
        body_for(
          :conflict,
          {:conflict_rework_exhausted, ledger(2, 1, 3), :exception_pass_spent}
        )

      assert body =~ "conflit git avec `main`, et ce conflit-ci ne converge pas"
      assert body =~ "la passe chief de ce conflit est déjà jouée"
      assert body =~ "3 passe(s) de cette PR ont intégré leur base"
      refute body =~ "Please try again later"
      refute body =~ "merge_blocked"
    end

    test "legacy markers are named apart: their outcome is unknown, never counted as resolved" do
      body =
        body_for(
          :conflict,
          {:conflict_rework_exhausted, %{ledger(2, 1, 0) | legacy: 3}, :exception_pass_spent}
        )

      assert body =~ "la PR porte 3 passe(s) d'avant l'enregistrement des bases, d'issue inconnue"
      refute body =~ "ont intégré leur base"
    end

    test "a first conflict that does not converge names no earlier conflict" do
      body =
        body_for(:conflict, {:conflict_rework_exhausted, ledger(2, 1, 0), :exception_pass_spent})

      refute body =~ "Avant lui"
    end

    test "the ceiling names the conflicts the PR resolved, not a conflict that does not converge" do
      body = body_for(:conflict, {:conflict_ceiling, %{ledger(0, 0, 6) | episodes: 6}, 6})

      assert body =~ "elle a déjà résolu 6 conflit(s) (plafond 6)"
      assert body =~ "`main` l'a rattrapée après chacun"
      refute body =~ "ne converge pas"
    end

    test "each cause gets its own marker, and a conflict its episode" do
      assert {:skipped, {:merge_blocked_escalated, 6}} =
               ArchEscalation.escalate_merge_blocked(
                 seams(SignatureForge),
                 6,
                 @head,
                 :conflict,
                 :real,
                 episode: "5ddf83bf"
               )

      assert_received {:signature, "[merge-blocked-escalation:pr-6:conflict:5ddf83bf]"}

      assert {:skipped, {:merge_blocked_escalated, 6}} =
               ArchEscalation.escalate_merge_blocked(seams(SignatureForge), 6, @head, :policy, :x)

      assert_received {:signature, "[merge-blocked-escalation:pr-6:policy]"}

      assert {:skipped, {:merge_blocked_escalated, 6}} =
               ArchEscalation.escalate_merge_blocked(
                 seams(SignatureForge),
                 6,
                 @head,
                 {:ci_stalled, :unclaimed},
                 "m."
               )

      assert_received {:signature, "[merge-blocked-escalation:pr-6:ci_stalled-unclaimed]"}
    end

    test "the architect's inbox reads these escalations: the marker is an escalation marker" do
      assert Fleet.Forge.Protocol.escalation_marker?(body_for(:policy, :x))
    end
  end

  defp ledger(rework, chief, resolved) do
    %{
      head: String.duplicate("a", 40),
      base: String.duplicate("b", 40),
      branch: "main",
      base_held?: false,
      rework: rework,
      chief: chief,
      resolved: resolved,
      episodes: resolved,
      legacy: 0,
      stale: 0,
      episode: "bbbbbbbb"
    }
  end

  # Records what a foreign-assignee escalation posts and labels.
  defmodule ForeignForge do
    def post_comment(_repo, n, body, opts) do
      send(self(), {:comment, n, body, Keyword.fetch!(opts, :dedup_signature)})
      {:ok, :posted}
    end

    def add_label(_repo, n, label, _opts) do
      send(self(), {:add_label, n, label})
      {:ok, :added}
    end

    def remove_label(_repo, n, label, _opts) do
      send(self(), {:remove_label, n, label})
      {:ok, :removed}
    end
  end

  test "a review PR assigned to another human: the parent issue awaits its architect, cause named" do
    assert {:ok, {:foreign_assignee_escalated, 7}} =
             ArchEscalation.escalate_foreign_assignee(seams(ForeignForge), 7, @head, %{
               assignees: ["alice", "bob"],
               human: "captain"
             })

    assert_received {:comment, 42, body, "[foreign-assignee-escalation:pr-7]"}
    assert body =~ "PR #7 (issue #42)"
    assert body =~ "`alice`, `bob`"
    assert body =~ "`captain`"
    assert_received {:add_label, 42, "lcars-awaits-arch"}
    assert_received {:remove_label, 42, "lcars-in-flight"}
  end
end
