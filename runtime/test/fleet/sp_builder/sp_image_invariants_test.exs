defmodule Fleet.SPBuilder.SpImageInvariantsTest do
  @moduledoc """
  Negative lexical checks over shipped role drafts plus default overlays, selected bundle
  files and worker protocols. They catch known contradictions across fragments without
  pinning replacement prose. This helper is not the complete launch composition: it does
  not append protocols, follow borrowed role drafts or exercise every catalogue scope.
  """
  use ExUnit.Case, async: true

  @judges ~w(reviewer qualifier)

  # Named regression patterns; review removals deliberately. Labels are historical test data
  # (including the stale claim that the implementer subagent template is current).
  @retired_dialect [
    {"cycle_regime (retired cap-profile field)", ~r/cycle_regime/},
    {"L-scale intensity levels (current scheme is C0..C4)", ~r/\bL[0-9]\+?\b/},
    {"implementer as a CAP-PROFILE (retired role — the SUBAGENT template is current)",
     ~r/cap-profile\s*:?\s+implementer/i},
    {"workers M2 architecture doc (retired)", ~r/workers M2/},
    {"audits/*.json review rail (retired — verdicts go through the forge review)",
     ~r/audits\/[a-zA-Z0-9_{}-]+\.json/}
  ]

  # Include the draft: checking compose/3 alone would miss the role's base instructions.
  defp composed_image(role) do
    {:ok, profile} = Fleet.CapProfile.load(role)
    defaults = Fleet.CapProfile.default_modops(profile)
    {:ok, %{sp_md: overlay}} = Fleet.SPBuilder.compose(profile, defaults)

    # Resolve across business/system rather than assuming every draft lives in business.
    draft = role |> Fleet.SPBuilder.sp_draft_path() |> File.read!()

    draft <> "\n" <> overlay
  end

  describe "judge images (reviewer/qualifier) — one doctrine, executable on THIS architecture" do
    test "every git range is origin-anchored: the local ref `main` DOES NOT EXIST in a judge's clone" do
      # Reject bare main ranges. The historical title/message overstate this check:
      # it neither requires origin/main nor verifies ref existence; bootstrap supplies lcars/base.
      for role <- @judges do
        image = composed_image(role)

        bare_main = Regex.scan(~r/(?<!origin\/)\bmain\.\.\.?/, image)

        assert bare_main == [],
               "#{role}: composed image instructs a git range on the LOCAL ref `main` " <>
                 "(#{inspect(bare_main)}) — that ref does not exist in the judge's mono-branch " <>
                 "clone; every range must anchor on origin/main"
      end
    end

    test "no retired dialect in a judge's composed image" do
      for role <- @judges, {label, re} <- @retired_dialect do
        image = composed_image(role)

        refute Regex.match?(re, image),
               "#{role}: composed image speaks a retired dialect — #{label}"
      end
    end
  end

  describe "architect image — the card is the authority, the prompt promises no chain" do
    test "no hardcoded validation chain (role→…→role): a jury-less card runs a DIFFERENT one" do
      # The engine runs the workflow CARD; an SP promising `engineer → judges → gatekeeper` as THE
      # chain misrepresents to the human every delegation whose card differs (the human overestimates
      # the proofs behind a delivery). The prompt must not name a fixed chain — the effective card is
      # data (card_list / the engraved route), not prose.
      image = composed_image("architect")

      # Spans sentence-internal newlines (prose wraps); stops at a sentence end — a chain promise
      # is one sentence naming roles joined by arrows.
      chains = Regex.scan(~r/engineer[^.]{0,200}(?:→|->)[^.]{0,300}gatekeeper/su, image)

      assert chains == [],
             "architect: composed image hardcodes a validation chain #{inspect(chains)} — " <>
               "the workflow card is the authority, the prompt must not promise a fixed chain"
    end

    test "an order between EXISTING tickets is an edge, not a replacement — and the image says its limits" do
      image = composed_image("architect")

      for tool <- ["mcp__fleet__dependency_add", "mcp__fleet__dependency_remove"] do
        assert image =~ tool, "architect: composed image never names #{tool}"
      end

      # (a) the edge, not the replacement; (b) an in-flight ticket is not stopped, only its
      # closure is blocked (`portee`); (c) the Précondition prose is still owed.
      assert image =~ ~r/tu ne\s+remplaces pas le ticket/u
      assert image =~ ~r/déjà en vol ne l'arrête pas/u
      assert image =~ ~r/\*\*clôture\*\*/u
      assert image =~ "`portee`"
      assert image =~ "La prose de la Précondition reste exigée"

      # The supersede gesture must not be presented as THE way to change such an order.
      refute image =~
               ~r/(?:seul|unique)\w*\s+(?:geste|moyen|façon)[^.]{0,160}(?:ordre|arête|dépendance)/iu
    end
  end

  # The pre-delivery walk section of the engineer image: from its `## …critère…` heading to the
  # next H2 (the role block) — or flunk, which is what the base image does.
  defp engineer_walk do
    image = composed_image("engineer")
    section_re = ~r/^## [^\n]*critère[^\n]*\n(.*?)(?=^## |\z)/msu

    case Regex.run(section_re, image, capture: :all_but_first) do
      [section] ->
        section

      nil ->
        flunk(
          "engineer: composed image has no pre-delivery section walking the criteria " <>
            "(a `## …critère…` heading) — the engineer delivers without the reviewer's walk"
        )
    end
  end

  # The producer-side mirror of the reviewer's walk (`method/review-conformance`): before delivering,
  # the engineer walks every acceptance criterion with its proof. These checks read the section the
  # walk lives in, not the whole image — the image already says « message de commit » and
  # « forge-aveugle » elsewhere, which would let the commit-message clause pass without the walk.
  describe "engineer image — every criterion walked, proof in hand, before delivering" do
    test "each criterion, one by one, gets a cited proof — no citable proof means not done" do
      walk = engineer_walk()

      assert walk =~ ~r/chaque critère d'acceptation/u
      assert walk =~ ~r/un par un/u
      # The three proof kinds the brief names: file and line, a test, a command with its output.
      assert walk =~ ~r/fichier:ligne/u
      assert walk =~ ~r/le test qui le tient/u
      assert walk =~ ~r/la commande jouée et\s+sa sortie/u
      assert walk =~ ~r/Un critère sans preuve citable n'est pas fait/u
    end

    test "an oracle written in a criterion is run as written, on the deliverable" do
      walk = engineer_walk()

      assert walk =~ ~r/oracle écrit dans un critère se rejoue tel quel/u
      assert walk =~ ~r/`grep`/u
      assert walk =~ ~r/liste de fichiers/u
      assert walk =~ ~r/exécute-la telle qu'elle est\s+écrite, sur ton livrable/u
    end

    test "a test added for a criterion is seen failing without its code, and that is noted" do
      walk = engineer_walk()

      assert walk =~ ~r/\*\*échouer\*\* sans le code qui le\s+satisfait/u
      assert walk =~ ~r/code retiré, garde mutée, ou test joué sur la base/u
      assert walk =~ ~r/Note ce constat dans la preuve/u
    end

    test "the criterion → proof table goes in the commit message, because judges read git log" do
      walk = engineer_walk()

      assert walk =~ ~r/table critère → preuve va dans le message de commit/u
      # The WHY: the judges' only window is the commit range, not submit_result nor the PR note.
      assert walk =~ ~r/forge-aveugles/u
      assert walk =~ "`git log lcars/base..HEAD`"
      assert walk =~ ~r/`summary`/u
      assert walk =~ ~r/note de PR/u
    end

    test "the walk stays proportionate: a doc deliverable, a criterion without oracle" do
      # An unappliable rule teaches the engineer to skip the whole block — the text names the cases
      # where a part does not apply instead of demanding the impossible.
      walk = engineer_walk()

      assert walk =~ ~r/livrable de doc n'a pas de test à faire mordre/u
      assert walk =~ ~r/critère sans oracle écrit n'a rien à rejouer/u
    end

    test "the existing delivery rules still hold next to the walk" do
      # Regression guard (passes on the base by design): the walk must not displace these.
      image = composed_image("engineer")

      assert image =~ ~r/Jamais `apt`/u
      assert image =~ "`toolchain_request`"
      assert image =~ ~r/retire tes essais/u
      assert image =~ ~r/`ci_trial`\s+sans argument/u
    end
  end

  describe "active modop bundles — only doctrine executable on the CURRENT architecture is activable" do
    # Business YAML references only; malformed profiles and absent local bundle files are skipped.
    # Unlike the consumption suite, this does not enumerate the system root.
    test "no retired dialect in any ACTIVE bundle's sp.md" do
      canon = Application.app_dir(:lcars_fleet, "priv/catalogue/cap_profile")

      referenced =
        Path.join([canon, "cap-profiles", "*.yaml"])
        |> Path.wildcard()
        |> Enum.flat_map(fn f ->
          case YamlElixir.read_from_file(f) do
            {:ok, %{"spec" => %{"modop_set" => ms}}} when is_map(ms) ->
              List.wrap(ms["default"]) ++ List.wrap(ms["optional"])

            _ ->
              []
          end
        end)
        |> Enum.uniq()

      assert referenced != [], "no active bundles resolved — canon unreadable?"

      for bundle <- referenced,
          path = Path.join([canon, "modop-bundles", bundle, "sp.md"]),
          File.exists?(path),
          {label, re} <- @retired_dialect do
        content = File.read!(path)

        refute Regex.match?(re, content),
               "active bundle #{bundle}: sp.md speaks a retired dialect — #{label} " <>
                 "(an activation could order an operation impossible on the current architecture)"
      end
    end
  end

  # Worker instructions must not deny the human protocol that Assets appends for interlocutor both.
  # These checks reject known exclusivity phrases without prescribing replacement prose.
  describe "6-138 — protocole `both` : la moitie worker ne nie plus la composition" do
    test "un role declare `both`, donc la negation d'exclusivite est une contradiction" do
      roots = ["priv/catalogue", "priv/catalogue-system"]

      both_roles =
        roots
        |> Enum.flat_map(&Path.wildcard(Path.join([&1, "cap_profile/cap-profiles", "*.yaml"])))
        |> Enum.filter(fn f ->
          case YamlElixir.read_from_file(f) do
            {:ok, %{"spec" => %{"interlocutor" => "both"}}} -> true
            _ -> false
          end
        end)
        |> Enum.map(&Path.basename(&1, ".yaml"))

      # Require a real both-role population so this regression cannot become vacuous.
      assert both_roles != [],
             "aucun role `interlocutor: both` — cet invariant ne mesure plus rien ; " <>
               "si le mode a ete retire, retirer aussi la composition dans `read_protocole_user/1`"

      worker =
        roots
        |> Enum.map(&Path.join(&1, "sp_builder/sp_drafts/protocole-user-worker.md"))
        |> Enum.filter(&File.regular?/1)

      assert worker != [], "aucun protocole worker trouve — instrument casse"

      for path <- worker do
        content = File.read!(path)

        refute content =~ ~r/ne cohabitent jamais/i,
               "#{path} nie la cohabitation alors que #{inspect(both_roles)} declare(nt) `both` — " <>
                 "le pod recoit les deux moities ET une phrase disant que la seconde n'existe pas"

        refute content =~ ~r/seul qui fasse autorit/i,
               "#{path} se declare seule autorite alors que #{inspect(both_roles)} declare(nt) " <>
                 "`both` : la moitie conversation est servie juste apres, dans le meme fichier"
      end
    end
  end
end
