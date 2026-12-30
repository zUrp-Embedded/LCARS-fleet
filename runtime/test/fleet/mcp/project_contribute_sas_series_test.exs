defmodule Fleet.MCP.ProjectContributeSasSeriesTest do
  @moduledoc """
  The sort `"series"` of the sas (`ProjectContribute.Sas.Series`): B and the series re-signed at
  the launch are laid in the sas, its head pinned; the destination comment names where the push
  will really be made, each commit being in the pull request; on the captain's yes the series is
  pushed, then its PR/MR opened or found and read back — each step noted before the next, resumed
  alone after a failure; one record per branch, one trace line per send with the place, every
  commit's sha, the URL and the read-back; `contribute_info` shows it as it shows the other sorts.
  The CLI (`lcars contribute envoyer-serie`) is doubled here: what it does at the third party is
  witnessed in test/bin/lcars_contribute_serie.bats over simulated forges.

  The scene is `Fleet.Test.SasScene`'s, as in `project_contribute_sas_sorts_test.exs`.
  """
  use ExUnit.Case, async: true

  alias Fleet.Application.ContributeSas
  alias Fleet.MCP.PodTools.ProjectContribute.Sas
  alias Fleet.MCP.PodTools.ProjectContribute.Sas.Series
  alias Fleet.Test.SasScene
  alias Fleet.Test.SasScene.Gitea

  import SasScene, only: [after_flag: 2, review: 5]

  @moduletag :tmp_dir

  @captain "lordzurp"
  @mr "https://github.com/tiers/widget/pull/31"
  @read_back [
    "les 2 commits de la PR/MR sont ceux de la série envoyée, dans son ordre",
    "état open, conflit false",
    "CI du tiers : pending"
  ]

  setup %{tmp_dir: tmp} do
    agent = start_supervised!({Agent, fn -> SasScene.forge_state(Path.join(tmp, "forge")) end})
    scene = SasScene.scene!(tmp, self())

    forge = [
      base_url: "http://fake.test",
      token: "jeton-architecte",
      req_options: [plug: {Gitea, agent}]
    ]

    # The sas of a series, as `lcars contribute serie` builds it: B, the target's commit, then the
    # series re-signed on it.
    work = Path.join(tmp, "serie")
    _ = SasScene.git!(["init", "-q", work])
    _ = SasScene.commit!(work, "lib.txt", "ligne\n", "init de l'amont")
    b = SasScene.git!(["-C", work, "rev-parse", "HEAD"])
    _ = SasScene.commit!(work, "capteur.txt", "capteur\n", "Ajoute le capteur")
    c1 = SasScene.git!(["-C", work, "rev-parse", "HEAD"])
    _ = SasScene.commit!(work, "README.md", "documente\n", "Documente le capteur")
    c2 = SasScene.git!(["-C", work, "rev-parse", "HEAD"])

    params = %{
      kind: "series",
      target: "258-capteur",
      branch: "258-capteur",
      place: "designee",
      lot: "amont/258/serie.bundle",
      commits: [c1, c2],
      findings: ["la base « main » de la cible a avancé depuis B"],
      capabilities: %{"push" => "yes", "open_pr_from_branch" => "yes"},
      repo: "fleet/demo",
      commit: c2,
      source: String.duplicate("7", 40),
      base: b,
      title: "Capteur (#258)",
      description_file: scene.params.description_file,
      git_dir: Path.join(work, ".git"),
      requester: "fleet-demo-architect",
      dest: "github.com/tiers/widget",
      destination: SasScene.destination()
    }

    test_pid = self()

    cli = fn argv, _opts ->
      depot = after_flag(argv, "--depot")
      {head, 0} = System.cmd("git", ["-C", depot, "rev-parse", "refs/heads/contribution"])
      step = after_flag(argv, "--etape")
      send(test_pid, {:cli, step, argv, String.trim(head)})
      answer(step, argv)
    end

    opts = [{:forge, forge}, {:cli, cli} | Keyword.delete(scene.base_opts, :cli)]

    %{
      agent: agent,
      opts: opts,
      params: params,
      b: b,
      c1: c1,
      c2: c2,
      work: work,
      root: scene.root,
      dir: Keyword.fetch!(scene.base_opts, :dir)
    }
  end

  # The CLI's lines, as `contribute envoyer-serie` writes them; `Process.put(:fail, step)` makes
  # that step fail once.
  defp answer(step, argv) do
    branch = after_flag(argv, "--branche")

    if Process.get(:fail) == step do
      Process.delete(:fail)
      {:ok, {"HTTP 502\nlcars: contribute envoyer-serie: la PR/MR a échoué\n", 1}}
    else
      case step do
        "poussee" ->
          tete = after_flag(argv, "--tete")
          {:ok, {"contribute envoyer-serie: github.com/tiers/widget #{branch} = #{tete}\n", 0}}

        "pr" ->
          lines = Enum.map(@read_back, &"contribute envoyer-serie: relecture : #{&1}\n")
          last = "contribute envoyer-serie: github.com/tiers/widget #{branch} -> #{@mr}\n"
          {:ok, {Enum.join(lines) <> last, 0}}
      end
    end
  end

  defp opened!(params, opts) do
    assert {:ok, rec} = Sas.open(params, opts)
    rec
  end

  defp forge(agent), do: Agent.get(agent, & &1)
  defp later(opts), do: Keyword.put(opts, :now, ~U[2026-11-15 13:00:00Z])

  defp record(ctx, branch),
    do: Sas.read_record("fleet/demo", "tiers", "series", branch, ctx.opts)

  defp trace(opts) do
    "fleet/demo"
    |> Sas.trace_path(opts)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  describe "time 1: the sas of a series" do
    test "its record is keyed by its branch and holds what the launch saw; the sas carries " <>
           "B and the series; the destination comment names where the push is really made",
         ctx do
      rec = opened!(ctx.params, ctx.opts)

      assert %{
               "kind" => "series",
               "target" => "258-capteur",
               "branch" => "258-capteur",
               "place" => "designee",
               "lot" => "amont/258/serie.bundle",
               "commits" => commits,
               "findings" => ["la base « main » de la cible a avancé depuis B"],
               "capabilities" => %{"push" => "yes", "open_pr_from_branch" => "yes"},
               "commit" => head,
               "base" => base
             } = record(ctx, "258-capteur")

      assert commits == [ctx.c1, ctx.c2]
      assert head == ctx.c2
      assert base == ctx.b

      # what the captain reads commit by commit: the series on B, in the sas
      bare = Path.join(ctx.root, rec["sas"] <> ".git")
      assert SasScene.git!(["-C", bare, "rev-parse", "refs/heads/base"]) == ctx.b
      assert SasScene.git!(["-C", bare, "rev-parse", "refs/heads/contribution"]) == ctx.c2

      f = forge(ctx.agent)
      assert f.pulls[rec["sas"]]["title"] == "Capteur (#258)"
      assert [%{"body" => shown}] = f.comments[rec["sas"]]
      assert shown =~ "sorte `series`, 2 commit(s), place `designee`"
      assert shown =~ "la branche désignée `258-capteur` de tiers/widget"
      assert shown =~ "poussée : github.com/tiers/widget, branche `258-capteur`"
      assert shown =~ "une seule ref, en avance rapide, sans force"
      assert shown =~ "vers la base `main` de tiers/widget"
      assert shown =~ "lot : `amont/258/serie.bundle` de l'atelier publié"
      assert shown =~ "`open_pr_from_branch=yes`, `push=yes`"
      assert shown =~ "- la base « main » de la cible a avancé depuis B"
      assert shown =~ "la tête est épinglée, une poussée dans ce sas n'est pas un oui"
      assert shown =~ "correspondant : `tiers`"

      # two series to two branches never overwrite each other
      other = opened!(%{ctx.params | target: "259-autre", branch: "259-autre"}, ctx.opts)
      assert forge(ctx.agent).deleted == []
      assert record(ctx, "258-capteur")["sas"] == rec["sas"]
      assert record(ctx, "259-autre")["sas"] == other["sas"]
    end

    test "a series in the fork names the fork as where the push is made", ctx do
      d = Map.put(SasScene.destination(), "push_repo", "moi/widget")
      caps = %{"push" => "yes", "open_pr_from_fork" => "unknown"}

      params = %{
        ctx.params
        | place: "fork",
          destination: d,
          dest: "github.com/moi/widget",
          capabilities: caps,
          findings: nil
      }

      rec = opened!(params, ctx.opts)
      assert [%{"body" => shown}] = forge(ctx.agent).comments[rec["sas"]]
      assert shown =~ "une branche neuve `258-capteur` dans le fork moi/widget"
      assert shown =~ "poussée : github.com/moi/widget, branche `258-capteur`"
      assert shown =~ "vers la base `main` de tiers/widget"
      assert shown =~ "ce n'est pas un refus"
      refute shown =~ "Constats du lancement"
      refute Map.has_key?(record(ctx, "258-capteur"), "findings")
    end

    test "a place, a target or commits that do not hold open nothing", ctx do
      for {bad, said} <- [
            {%{place: "ailleurs"}, "designee, neuve ou fork"},
            {%{place: nil}, "designee, neuve ou fork"},
            {%{target: "autre"}, "la cible d'une série est sa branche"},
            {%{commits: [ctx.c2, ctx.c1]}, "ne finissent pas par sa tête"},
            {%{commits: []}, "ne finissent pas par sa tête"},
            {%{commits: nil}, "ne finissent pas par sa tête"},
            {%{commits: ["pas-un-sha", ctx.c2]}, "ne finissent pas par sa tête"}
          ] do
        assert {:error, why} = Sas.open(Map.merge(ctx.params, bad), ctx.opts)
        assert why =~ said
      end

      assert forge(ctx.agent).calls == []
    end

    test "the door reads the place, the bundle, the commits and the findings" do
      env = %{
        "LCARS_SAS_KIND" => "series",
        "LCARS_SAS_TARGET" => "258-capteur",
        "LCARS_SAS_BRANCH" => "258-capteur",
        "LCARS_SAS_PLACE" => "neuve",
        "LCARS_SAS_LOT" => "amont/258/serie.bundle",
        "LCARS_SAS_SERIE" => "#{String.duplicate("a", 40)} #{String.duplicate("b", 40)}",
        "LCARS_SAS_CONSTATS" => "la base a avancé\nune PR/MR existe déjà\n",
        "LCARS_SAS_CAPACITES" => "push=yes open_pr_from_branch=yes",
        "LCARS_SAS_REPO" => "fleet/demo"
      }

      assert %{
               kind: "series",
               target: "258-capteur",
               branch: "258-capteur",
               place: "neuve",
               lot: "amont/258/serie.bundle",
               commits: [_, _],
               findings: ["la base a avancé", "une PR/MR existe déjà"],
               capabilities: %{"push" => "yes", "open_pr_from_branch" => "yes"}
             } = Sas.params_from_env(env)

      # without them, the door is the code's, as it was
      assert %{place: nil, lot: nil, commits: nil, findings: nil} =
               Sas.params_from_env(%{"LCARS_SAS_BRANCH" => "contrib/x"})
    end

    test "the door's last line names the series' sas", ctx do
      env = %{
        "LCARS_CONTRIBUTE_DIR" => ctx.dir,
        "LCARS_SAS_KIND" => "series",
        "LCARS_SAS_TARGET" => "258-capteur",
        "LCARS_SAS_BRANCH" => "258-capteur",
        "LCARS_SAS_PLACE" => "designee",
        "LCARS_SAS_LOT" => "amont/258/serie.bundle",
        "LCARS_SAS_SERIE" => "#{ctx.c1} #{ctx.c2}",
        "LCARS_SAS_REPO" => "fleet/demo",
        "LCARS_SAS_COMMIT" => ctx.c2,
        "LCARS_SAS_SOURCE" => ctx.params.source,
        "LCARS_SAS_BASE" => ctx.b,
        "LCARS_SAS_TITLE" => ctx.params.title,
        "LCARS_SAS_DESCRIPTION_FILE" => ctx.params.description_file,
        "LCARS_SAS_GIT_DIR" => ctx.params.git_dir,
        "LCARS_SAS_CORRESPONDENT" => "tiers",
        "LCARS_SAS_DEST_FORGE" => "github",
        "LCARS_SAS_DEST_HOST" => "github.com",
        "LCARS_SAS_DEST_UPSTREAM" => "tiers/widget",
        "LCARS_SAS_DEST_PUSH" => "tiers/widget",
        "LCARS_SAS_DEST_BASE" => "main",
        "LCARS_SAS_DEST_NAME" => "Ti nicO",
        "LCARS_SAS_DEST_EMAIL" => "nico@example.org"
      }

      # the door starts its own transport, as a release eval does: here the app's is already up
      Process.flag(:trap_exit, true)

      assert {0, [{:stdio, first}, {:stdio, last}]} =
               ContributeSas.open(env, Keyword.delete(ctx.opts, :dir))

      assert first =~ "exactement ces commits (tête #{ctx.c2})"
      assert last =~ ~r{\Acontribute serie: sas de la série 258-capteur -> \S+/pulls/1\z}
    end
  end

  describe "time 2: the approved series leaves, then its PR/MR" do
    test "the push, then the PR/MR read back; one trace line with the place, every commit and " <>
           "the read-back; the requester told the URL and the read-back",
         ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.c2)

      assert :sent = Sas.step(rec, ctx.opts)

      assert_received {:cli, "poussee", push, head}
      assert head == ctx.c2

      for {flag, value} <- [
            {"--tete", ctx.c2},
            {"--base", ctx.b},
            {"--place", "designee"},
            {"--branche", "258-capteur"},
            {"--correspondant", "tiers"}
          ] do
        assert after_flag(push, flag) == value, flag
      end

      assert after_flag(push, "--destination-fichier") =~ ~r{/destination\.json\z}
      assert ["contribute", "envoyer-serie", "fleet/demo" | _] = push
      assert_received {:cli, "pr", pr, _}
      assert after_flag(pr, "--titre") == "Capteur (#258)"

      assert [line] = trace(ctx.opts)

      assert %{
               "outcome" => "sent",
               "kind" => "series",
               "target" => "258-capteur",
               "branch" => "258-capteur",
               "place" => "designee",
               "commit" => c2,
               "url" => @mr,
               "by" => @captain
             } = line

      assert c2 == ctx.c2
      assert line["commits"] == [ctx.c1, ctx.c2]
      assert line["relecture"] == Enum.join(@read_back, " ; ")
      assert line["steps"]["poussee"]["result"] == "github.com/tiers/widget 258-capteur = #{c2}"
      assert line["steps"]["pr"]["result"] == @mr
      assert line["steps"]["pr"]["relecture"] == Enum.join(@read_back, " ; ")
      assert line["destination"] == SasScene.destination()

      assert_received {:emitted, :"project_contribute.done",
                       %{"url" => @mr, "kind" => "series", "relecture" => told}}

      assert told =~ "ceux de la série envoyée"
      assert forge(ctx.agent).deleted == [rec["sas"]]
    end

    test "the head is pinned from the opening: a push in the sas is no yes", ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.c2)

      _ = SasScene.commit!(ctx.work, "ajout.txt", "du capitaine\n", "ajout dans le sas")
      k = SasScene.git!(["-C", ctx.work, "rev-parse", "HEAD"])
      bare = "file://" <> Path.join(ctx.root, rec["sas"] <> ".git")
      _ = SasScene.git!(["-C", ctx.work, "push", "-q", bare, "#{k}:refs/heads/contribution"])
      review(ctx.agent, rec["sas"], @captain, "APPROVED", k)

      assert :pending = Sas.step(rec, ctx.opts)
      refute_received {:cli, _, _, _}

      assert %{"sas" => [%{"waiting_for" => why}]} = Sas.info("fleet/demo", ctx.opts)
      assert why =~ "la tête de la série"
    end

    test "a failure after the push: the retry opens the PR/MR alone", ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.c2)
      Process.put(:fail, "pr")

      assert :failed = Sas.step(rec, ctx.opts)
      assert_received {:cli, "poussee", _, _}
      assert_received {:cli, "pr", _, _}

      failed = record(ctx, "258-capteur")
      assert %{"state" => "failed", "steps" => %{"poussee" => %{"sha" => sha}}} = failed
      assert sha == ctx.c2
      refute Map.has_key?(failed["steps"], "pr")
      assert failed["last_error"] =~ "la PR/MR a échoué"

      assert :sent = Sas.step(failed, later(ctx.opts))
      refute_received {:cli, "poussee", _, _}
      assert_received {:cli, "pr", _, _}

      assert [_, %{"outcome" => "sent", "url" => @mr, "relecture" => "les 2" <> _}] =
               trace(ctx.opts)
    end

    test "a PR/MR whose read-back says nothing is noted « non lue », and still sent", ctx do
      place = "contribute envoyer-serie: github.com/tiers/widget 258-capteur"

      silent = fn argv, _opts ->
        case after_flag(argv, "--etape") do
          "poussee" -> {:ok, {"#{place} = #{after_flag(argv, "--tete")}\n", 0}}
          "pr" -> {:ok, {"#{place} -> #{@mr}\n", 0}}
        end
      end

      opts = Keyword.put(ctx.opts, :cli, silent)
      rec = opened!(ctx.params, opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.c2)

      assert :sent = Sas.step(rec, opts)
      assert [%{"outcome" => "sent", "url" => @mr, "relecture" => "non lue"}] = trace(ctx.opts)
    end

    test "a push step that does not render the head on the branch is not noted", ctx do
      wrong = fn _argv, _opts ->
        {:ok, {"contribute envoyer-serie: github.com/tiers/widget 258-capteur = #{ctx.c1}\n", 0}}
      end

      opts = Keyword.put(ctx.opts, :cli, wrong)
      rec = opened!(ctx.params, opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.c2)

      assert :failed = Sas.step(rec, opts)
      assert record(ctx, "258-capteur")["steps"] == %{}
      assert record(ctx, "258-capteur")["last_error"] =~ "la poussée n'a pas rendu sa ligne"
    end

    test "the CLI's refusal for a changed destination (exit 5) holds the send, the sas kept",
         ctx do
      changed = fn _argv, _opts ->
        {:ok, {"lcars: contribute envoyer-serie: DESTINATION CHANGEE — rien n'est poussé\n", 5}}
      end

      opts = Keyword.put(ctx.opts, :cli, changed)
      rec = opened!(ctx.params, opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.c2)

      assert :destination_changed = Sas.step(rec, opts)
      assert forge(ctx.agent).deleted == []
      assert record(ctx, "258-capteur")["steps"] == %{}
    end
  end

  describe "contribute_info shows a series as it shows the other sorts" do
    test "each sas with its place, bundle, commits and findings; the trace keeps the sent one",
         ctx do
      rec = opened!(ctx.params, ctx.opts)

      assert %{"sas" => [view]} = Sas.info("fleet/demo", ctx.opts)

      assert %{
               "kind" => "series",
               "target" => "258-capteur",
               "place" => "designee",
               "lot" => "amont/258/serie.bundle",
               "state" => "ouvert"
             } = view

      assert view["commits"] == [ctx.c1, ctx.c2]
      assert view["findings"] == ["la base « main » de la cible a avancé depuis B"]

      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.c2)
      assert :sent = Sas.step(rec, ctx.opts)

      assert %{"sas" => [], "history" => [sent]} = Sas.info("fleet/demo", ctx.opts)

      assert %{
               "state" => "envoyé",
               "kind" => "series",
               "place" => "designee",
               "url" => @mr
             } = sent

      assert sent["commits"] == [ctx.c1, ctx.c2]
      assert sent["relecture"] =~ "CI du tiers : pending"
    end
  end

  test "where the captain reads the push is made, for each place" do
    d = Map.put(SasScene.destination(), "push_repo", "moi/widget")
    assert Series.push_repository("designee", d) == "tiers/widget"
    assert Series.push_repository("neuve", d) == "tiers/widget"
    assert Series.push_repository("fork", d) == "moi/widget"
    assert Series.place_text("neuve", "b", d) =~ "une branche neuve `b` chez la cible tiers/"
    assert Series.place?("fork")
    refute Series.place?("designated")
  end
end
