defmodule Fleet.MCP.ProjectContributeSasForkTest do
  @moduledoc """
  The sort `"fork"` of the sas (`ProjectContribute.Sas.Fork`): its content is the head of the sas,
  `fork.json`, which the captain corrects by a commit and approves; on his yes the gesture is made,
  the fork awaited, then the correspondent pushes into it — each step noted before the next,
  resumed alone after a failure, a retry after the correspondent's write not noted reading it as
  its own; a fork does not open while another sas aims at the correspondent, nor another sas while
  a fork does; one trace line per send with the gesture, the fork the forge rendered and its URL;
  `contribute_info` shows it as it shows the other sorts. The CLI (`lcars contribute envoyer-fork`)
  is doubled here: what it does at the third party — never two forks, the wait, the write of the
  correspondent — is witnessed in test/bin/lcars_contribute_fork.bats over simulated forges.

  The scene is `Fleet.Test.SasScene`'s, as in `project_contribute_sas_sorts_test.exs`.
  """
  use ExUnit.Case, async: true

  alias Fleet.Application.ContributeSas
  alias Fleet.MCP.PodTools.ProjectContribute.Sas
  alias Fleet.MCP.PodTools.ProjectContribute.Sas.Fork
  alias Fleet.Test.SasScene
  alias Fleet.Test.SasScene.Gitea

  import SasScene, only: [after_flag: 2, review: 5]

  @moduletag :tmp_dir

  @captain "lordzurp"
  @fork "lordzurp/widget"
  @url "https://github.com/lordzurp/widget"

  setup %{tmp_dir: tmp} do
    agent = start_supervised!({Agent, fn -> SasScene.forge_state(Path.join(tmp, "forge")) end})
    scene = SasScene.scene!(tmp, self())

    forge = [
      base_url: "http://fake.test",
      token: "jeton-architecte",
      req_options: [plug: {Gitea, agent}]
    ]

    # The head of a fork's sas, as `lcars contribute fork` builds it: a base with nothing, then
    # `fork.json`, the gesture.
    work = Path.join(tmp, "fork")
    _ = SasScene.git!(["init", "-q", work])
    _ = SasScene.git!(["-C", work, "commit", "-q", "--allow-empty", "-m", "Base du sas : rien"])
    base = SasScene.git!(["-C", work, "rev-parse", "HEAD"])

    gesture =
      ~s({"geste": "creer", "cible": "tiers/widget", "espace": "lordzurp", "nom": "widget"}\n)

    _ = SasScene.commit!(work, "fork.json", gesture, "Fork de github.com/tiers/widget")
    j = SasScene.git!(["-C", work, "rev-parse", "HEAD"])

    params = %{
      kind: "fork",
      target: @fork,
      gesture: "creer",
      capabilities: %{"fork_create" => "unknown"},
      findings: ["la capacité fork_create est mesurée « unknown »"],
      repo: "fleet/demo",
      branch: nil,
      commit: j,
      source: nil,
      base: base,
      title: "Fork de github.com/tiers/widget : créer #{@fork}",
      description_file: scene.params.description_file,
      git_dir: Path.join(work, ".git"),
      requester: "fleet-demo-architect",
      dest: "github.com/tiers/widget",
      destination: SasScene.destination()
    }

    test_pid = self()
    dir = Keyword.fetch!(scene.base_opts, :dir)

    cli = fn argv, _opts ->
      step = after_flag(argv, "--etape")
      gesture = depot_gesture(argv)
      send(test_pid, {:cli, step, argv, gesture})
      answer(step, argv, dir)
    end

    opts = [{:forge, forge}, {:cli, cli} | Keyword.delete(scene.base_opts, :cli)]

    %{
      agent: agent,
      opts: opts,
      params: params,
      scene: scene,
      j: j,
      work: work,
      root: scene.root,
      dir: dir
    }
  end

  # What the step `fork` reads in the depot the sas hands it: the gesture of the approved head.
  defp depot_gesture(argv) do
    case after_flag(argv, "--depot") do
      nil ->
        nil

      depot ->
        {text, 0} =
          System.cmd("git", ["-C", depot, "show", "#{after_flag(argv, "--tete")}:fork.json"])

        text
    end
  end

  # The CLI's last lines, as `contribute envoyer-fork` writes them. `Process.put(:fail, step)` makes
  # that step fail once; `Process.put(:write_then_fail, true)` makes the correspondent's step write
  # the correspondent, as the CLI does, then fail before its line — a write the sas never noted.
  defp answer(step, argv, dir) do
    cond do
      Process.get(:fail) == step ->
        Process.delete(:fail)
        {:ok, {"HTTP 502\nlcars: contribute envoyer-fork: la création du fork a échoué\n", 1}}

      step == "correspondant" and Process.get(:write_then_fail) ->
        Process.delete(:write_then_fail)

        _ =
          SasScene.bind!(dir, "fleet/demo", %{
            "push_repo" => @fork,
            "push_sas" => after_flag(argv, "--sas")
          })

        {:ok, {"lcars: contribute envoyer-fork: interrompu\n", 1}}

      true ->
        line(step)
    end
  end

  defp line("fork"), do: {:ok, {"contribute envoyer-fork: fork creer = #{@fork}\n", 0}}
  defp line("attente"), do: {:ok, {"contribute envoyer-fork: prêt = #{@fork}\n", 0}}

  defp line("correspondant"),
    do: {:ok, {"contribute envoyer-fork: le correspondant « tiers » pousse dans -> #{@url}\n", 0}}

  defp opened!(params, opts) do
    assert {:ok, rec} = Sas.open(params, opts)
    rec
  end

  defp forge(agent), do: Agent.get(agent, & &1)
  defp later(opts), do: Keyword.put(opts, :now, ~U[2026-11-15 13:00:00Z])
  defp record(ctx), do: Sas.read_record("fleet/demo", "tiers", "fork", @fork, ctx.opts)

  defp trace(opts) do
    "fleet/demo"
    |> Sas.trace_path(opts)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  # Another sort's sas toward the same correspondent: a comment on issue 277.
  defp comment_params(ctx) do
    %{
      ctx.params
      | kind: "comment",
        target: "issue/277",
        gesture: nil,
        capabilities: %{"comment_issue" => "yes"},
        findings: nil,
        source: String.duplicate("6", 40)
    }
  end

  describe "time 1: the sas of a fork" do
    test "its record is keyed by the fork asked and holds the gesture; the destination comment " <>
           "says the gesture, what the system writes after it, the capability and the findings",
         ctx do
      rec = opened!(ctx.params, ctx.opts)

      assert %{
               "kind" => "fork",
               "target" => @fork,
               "gesture" => "creer",
               "capabilities" => %{"fork_create" => "unknown"},
               "findings" => ["la capacité fork_create est mesurée « unknown »"],
               "commit" => head
             } = record(ctx)

      assert head == ctx.j
      bare = Path.join(ctx.root, rec["sas"] <> ".git")
      assert SasScene.git!(["-C", bare, "show", "refs/heads/contribution:fork.json"]) =~ "creer"

      assert [%{"body" => shown}] = forge(ctx.agent).comments[rec["sas"]]

      assert shown =~
               "sorte `fork`, geste `creer` — créer le fork `lordzurp/widget` de tiers/widget"

      assert shown =~ "aujourd'hui la cible tiers/widget"
      assert shown =~ "sous le nom que la forge rend"
      assert shown =~ "la seule écriture du correspondant permise sous ce sas"
      assert shown =~ "`fork_create=unknown`"
      assert shown =~ "ce n'est pas un refus"
      assert shown =~ "- la capacité fork_create est mesurée « unknown »"
      assert shown =~ "le geste que décrit `fork.json` dans la tête de ce sas"
      assert shown =~ "correspondant : `tiers`"
      assert forge(ctx.agent).pulls[rec["sas"]]["title"] =~ "créer lordzurp/widget"
    end

    test "linking a copy is said so", ctx do
      params = %{ctx.params | gesture: "relier", target: "moi/widget"}
      rec = opened!(params, ctx.opts)
      assert [%{"body" => shown}] = forge(ctx.agent).comments[rec["sas"]]
      assert shown =~ "relier la copie `moi/widget` comme fork de tiers/widget (GitLab)"
    end

    test "a gesture or a target that does not hold opens nothing", ctx do
      for {bad, said} <- [
            {%{gesture: "supprimer"}, "creer ou relier"},
            {%{gesture: nil}, "creer ou relier"},
            {%{target: "widget"}, "le fork demandé, <owner>/<nom>"},
            {%{target: "moi/../x y"}, "le fork demandé, <owner>/<nom>"}
          ] do
        assert {:error, why} = Sas.open(Map.merge(ctx.params, bad), ctx.opts)
        assert why =~ said
      end

      assert forge(ctx.agent).calls == []
    end

    test "no fork while another sas aims at the correspondent, no other sas while a fork " <>
           "does; the refusal names the sas; one sent, or toward another correspondent, " <>
           "does not count",
         ctx do
      comment = opened!(comment_params(ctx), ctx.opts)

      assert {:refused, why} = Sas.open(ctx.params, ctx.opts)
      assert why =~ "un autre sas vise le correspondant tiers"
      assert why =~ comment["url"]
      assert why =~ "sorte comment"
      assert why =~ "aucun fork ne s'ouvre pendant un autre envoi"
      assert Sas.read_record("fleet/demo", "tiers", "fork", @fork, ctx.opts) == nil

      # the comment sent: the fork opens
      sent =
        Map.put(
          Sas.read_record("fleet/demo", "tiers", "comment", "issue/277", ctx.opts),
          "state",
          "sent"
        )

      path = Sas.record_path("fleet/demo", "tiers", "comment", "issue/277", ctx.opts)
      File.write!(path, Jason.encode!(sent))
      fork = opened!(ctx.params, ctx.opts)

      # now the fork lives: no other sas toward this correspondent
      File.rm!(path)
      assert {:refused, why} = Sas.open(comment_params(ctx), ctx.opts)
      assert why =~ "un sas de fork vise le correspondant tiers"
      assert why =~ fork["url"]
      assert why =~ "aucun autre envoi ne s'ouvre vers lui"

      code = %{ctx.scene.params | destination: SasScene.destination()}
      assert {:refused, _} = Sas.open(code, ctx.opts)

      # toward another correspondent, nothing blocks
      other = put_in(comment_params(ctx), [:destination, "correspondent"], "autre")
      assert {:ok, _} = Sas.open(other, ctx.opts)

      # a fork asked again replaces its own sas not approved: it is not « another » sas
      assert {:ok, again} = Sas.open(ctx.params, ctx.opts)
      assert again["sas"] != fork["sas"]
      assert fork["sas"] in forge(ctx.agent).deleted
    end

    test "the door reads the gesture; its last line names the fork's sas", ctx do
      assert %{kind: "fork", gesture: "relier", target: "moi/widget"} =
               Sas.params_from_env(%{
                 "LCARS_SAS_KIND" => "fork",
                 "LCARS_SAS_GESTE" => "relier",
                 "LCARS_SAS_TARGET" => "moi/widget"
               })

      assert %{gesture: nil} = Sas.params_from_env(%{"LCARS_SAS_BRANCH" => "contrib/x"})

      env = %{
        "LCARS_CONTRIBUTE_DIR" => ctx.dir,
        "LCARS_SAS_KIND" => "fork",
        "LCARS_SAS_TARGET" => @fork,
        "LCARS_SAS_GESTE" => "creer",
        "LCARS_SAS_CAPACITES" => "fork_create=unknown",
        "LCARS_SAS_REPO" => "fleet/demo",
        "LCARS_SAS_BRANCH" => "",
        "LCARS_SAS_COMMIT" => ctx.j,
        "LCARS_SAS_SOURCE" => "",
        "LCARS_SAS_BASE" => ctx.params.base,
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

      assert first =~ "le capitaine lit le geste (fork.json)"
      assert last =~ ~r{\Acontribute fork: sas du fork lordzurp/widget -> \S+/pulls/1\z}

      assert %{"gesture" => "creer", "capabilities" => %{"fork_create" => "unknown"}} =
               record(ctx)
    end
  end

  describe "time 2: the approved gesture is made, the fork awaited, the correspondent written" do
    test "three steps in order, the approved head's gesture; one trace line with the gesture, " <>
           "the fork rendered and its URL; the requester told",
         ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)

      assert :sent = Sas.step(rec, ctx.opts)

      assert_received {:cli, "fork", fork, gesture}
      assert gesture =~ ~s("espace": "lordzurp")
      assert ["contribute", "envoyer-fork", "fleet/demo" | _] = fork
      assert after_flag(fork, "--tete") == ctx.j
      assert after_flag(fork, "--correspondant") == "tiers"
      assert after_flag(fork, "--sas") == rec["sas"]
      assert after_flag(fork, "--demandeur") == "fleet-demo-architect"
      assert after_flag(fork, "--destination-fichier") =~ ~r{/destination\.json\z}
      assert after_flag(fork, "--fork") == nil

      assert_received {:cli, "attente", wait, nil}
      assert after_flag(wait, "--fork") == @fork
      assert after_flag(wait, "--depot") == nil
      assert_received {:cli, "correspondant", written, nil}
      assert after_flag(written, "--fork") == @fork
      assert after_flag(written, "--demandeur") == "fleet-demo-architect"

      assert [line] = trace(ctx.opts)

      assert %{
               "outcome" => "sent",
               "kind" => "fork",
               "target" => @fork,
               "correspondent" => "tiers",
               "gesture" => "creer",
               "fork" => @fork,
               "url" => @url,
               "by" => @captain
             } = line

      assert line["steps"]["fork"] == %{
               "result" => @fork,
               "gesture" => "creer",
               "sha" => ctx.j,
               "at" => "2026-11-15T12:00:00Z"
             }

      assert line["steps"]["attente"]["result"] == @fork
      assert line["steps"]["correspondant"]["result"] == @url

      assert_received {:emitted, :"project_contribute.done",
                       %{"url" => @url, "kind" => "fork", "fork" => @fork, "gesture" => "creer"}}

      assert forge(ctx.agent).deleted == [rec["sas"]]
    end

    test "the captain's correction is what is made: a push after his yes withdraws it", ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)

      corrected =
        ~s({"geste": "creer", "cible": "tiers/widget", "espace": "zurp", "nom": "widget"}\n)

      _ = SasScene.commit!(ctx.work, "fork.json", corrected, "l'espace de l'organisation")
      k = SasScene.git!(["-C", ctx.work, "rev-parse", "HEAD"])
      bare = "file://" <> Path.join(ctx.root, rec["sas"] <> ".git")
      _ = SasScene.git!(["-C", ctx.work, "push", "-q", bare, "#{k}:refs/heads/contribution"])

      assert :pending = Sas.step(rec, ctx.opts)
      refute_received {:cli, _, _, _}

      review(ctx.agent, rec["sas"], @captain, "APPROVED", k)
      assert :sent = Sas.step(rec, ctx.opts)
      assert_received {:cli, "fork", fork, gesture}
      assert after_flag(fork, "--tete") == k
      assert gesture =~ ~s("espace": "zurp")
    end

    test "a failure after the gesture: the retry starts at the wait, never makes it again", ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      Process.put(:fail, "attente")

      assert :failed = Sas.step(rec, ctx.opts)
      assert_received {:cli, "fork", _, _}
      assert_received {:cli, "attente", _, _}
      refute_received {:cli, "correspondant", _, _}

      failed = record(ctx)
      assert %{"state" => "failed", "steps" => %{"fork" => %{"result" => @fork}}} = failed
      refute Map.has_key?(failed["steps"], "attente")

      assert :sent = Sas.step(failed, later(ctx.opts))
      refute_received {:cli, "fork", _, _}
      assert_received {:cli, "attente", wait, _}
      assert after_flag(wait, "--fork") == @fork
      assert_received {:cli, "correspondant", _, _}

      assert [%{"outcome" => "failed"}, %{"outcome" => "sent", "fork" => @fork}] = trace(ctx.opts)
    end

    test "the correspondent written but the step not noted: the retry reads that write as its " <>
           "own, not as a destination changed",
         ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      Process.put(:write_then_fail, true)

      assert :failed = Sas.step(rec, ctx.opts)
      failed = record(ctx)
      assert Map.keys(failed["steps"]) |> Enum.sort() == ["attente", "fork"]

      # the correspondent now pushes into the fork this sas rendered, set by this sas
      assert :ok = Sas.destination_holds(failed, ctx.opts)
      assert :sent = Sas.step(failed, later(ctx.opts))
      assert_received {:cli, "correspondant", _, _}
      assert_received {:cli, "correspondant", _, _}
    end

    test "a correspondent moved by anyone else, or into another fork, is a destination changed",
         ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      Process.put(:fail, "correspondant")
      assert :failed = Sas.step(rec, ctx.opts)
      assert_received {:cli, "correspondant", _, _}
      failed = record(ctx)

      for changes <- [
            %{"push_repo" => @fork},
            %{"push_repo" => "moi/autre", "push_sas" => rec["sas"]},
            %{"push_repo" => @fork, "push_sas" => "lcars-sas/un-autre"}
          ] do
        _ = SasScene.bind!(ctx.dir, "fleet/demo", changes)
        assert {:changed, why} = Sas.destination_holds(failed, ctx.opts)
        assert why =~ "push_repo"
      end

      assert :destination_changed = Sas.step(failed, later(ctx.opts))
      refute_received {:cli, "correspondant", _, _}
    end

    test "a step whose line does not say the fork is not noted", ctx do
      for {step, out} <- [
            {"fork", "contribute envoyer-fork: fork creer = widget\n"},
            {"attente", "contribute envoyer-fork: prêt = moi/autre\n"},
            {"correspondant", "contribute envoyer-fork: écrit\n"}
          ] do
        lying = fn argv, _opts ->
          if after_flag(argv, "--etape") == step,
            do: {:ok, {out, 0}},
            else: line(after_flag(argv, "--etape"))
        end

        opts = Keyword.put(ctx.opts, :cli, lying)
        rec = opened!(ctx.params, opts)
        review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)

        assert :failed = Sas.step(rec, opts)
        refute Map.has_key?(record(ctx)["steps"], step)
        File.rm!(Sas.record_path("fleet/demo", "tiers", "fork", @fork, ctx.opts))
      end
    end

    test "the CLI's refusal for a changed destination (exit 5) holds the send, the sas kept",
         ctx do
      changed = fn _argv, _opts ->
        {:ok, {"lcars: contribute envoyer-fork: DESTINATION CHANGEE — rien ne part\n", 5}}
      end

      opts = Keyword.put(ctx.opts, :cli, changed)
      rec = opened!(ctx.params, opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)

      assert :destination_changed = Sas.step(rec, opts)
      assert forge(ctx.agent).deleted == []
      assert record(ctx)["steps"] == %{}
    end
  end

  describe "contribute_info shows a fork as it shows the other sorts" do
    test "each sas with its gesture, capability and findings; the trace keeps the sent one",
         ctx do
      rec = opened!(ctx.params, ctx.opts)

      assert %{"sas" => [view]} = Sas.info("fleet/demo", ctx.opts)

      assert %{
               "kind" => "fork",
               "target" => @fork,
               "gesture" => "creer",
               "capabilities" => %{"fork_create" => "unknown"},
               "state" => "ouvert"
             } = view

      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      assert :sent = Sas.step(rec, ctx.opts)

      assert %{"sas" => [], "history" => [sent]} = Sas.info("fleet/demo", ctx.opts)

      assert %{
               "state" => "envoyé",
               "kind" => "fork",
               "gesture" => "creer",
               "fork" => @fork,
               "url" => @url
             } = sent
    end
  end

  test "whose write the correspondent's is: this sas, into the fork it rendered" do
    rec = %{"sas" => "lcars-sas/x", "steps" => %{"fork" => %{"result" => "Moi/Widget"}}}
    assert Fork.written_by?(rec, %{"push_repo" => "moi/widget", "push_sas" => "lcars-sas/x"})
    refute Fork.written_by?(rec, %{"push_repo" => "moi/widget"})
    refute Fork.written_by?(rec, %{"push_repo" => "moi/autre", "push_sas" => "lcars-sas/x"})
    refute Fork.written_by?(%{"sas" => "lcars-sas/x"}, %{"push_sas" => "lcars-sas/x"})
    assert Fork.target?("groupe/sous/widget")
    refute Fork.target?("widget")
    assert Fork.gesture?("relier")
    refute Fork.gesture?("link")
  end
end
