defmodule Fleet.MCP.ProjectContributeSasCommentTest do
  @moduledoc """
  The sort `"comment"` of the sas (`ProjectContribute.Sas.Comment`): its content is the head of
  the sas — `commentaire.md`, `pieces/` —, the captain corrects it by a commit and approves a head,
  and what he approved leaves; its attachments are published first, then the comment with their
  link, each step noted before the next and resumed alone after a failure; one record per target,
  one trace line per send with the comment's URL and the attachments'; `contribute_info` shows it
  as it shows code. The CLI (`lcars contribute envoyer-commentaire`) is doubled here: what it does
  at the third party, finding again what was published, is witnessed in
  test/bin/lcars_contribute.bats over simulated forges.

  The scene is `Fleet.Test.SasScene`'s, as in `project_contribute_sas_sorts_test.exs`.
  """
  use ExUnit.Case, async: true

  alias Fleet.Application.ContributeSas
  alias Fleet.MCP.PodTools.ProjectContribute.Sas
  alias Fleet.MCP.PodTools.ProjectContribute.Sas.Comment
  alias Fleet.Test.SasScene
  alias Fleet.Test.SasScene.Gitea

  import SasScene, only: [after_flag: 2, review: 5]

  @moduletag :tmp_dir

  @captain "lordzurp"
  @pieces "https://gist.github.com/lordzurp/0a1b"
  @comment "https://github.com/tiers/widget/issues/277#issuecomment-9"

  setup %{tmp_dir: tmp} do
    agent = start_supervised!({Agent, fn -> SasScene.forge_state(Path.join(tmp, "forge")) end})
    scene = SasScene.scene!(tmp, self())

    forge = [
      base_url: "http://fake.test",
      token: "jeton-architecte",
      req_options: [plug: {Gitea, agent}]
    ]

    # The head of a comment's sas, as `lcars contribute commenter` builds it: a base with nothing,
    # then `commentaire.md` and `pieces/`.
    work = Path.join(tmp, "commentaire")
    _ = SasScene.git!(["init", "-q", work])
    _ = SasScene.git!(["-C", work, "commit", "-q", "--allow-empty", "-m", "Base du sas : rien"])
    base = SasScene.git!(["-C", work, "rev-parse", "HEAD"])
    File.mkdir_p!(Path.join(work, "pieces"))
    File.write!(Path.join([work, "pieces", "mesures.csv"]), "t;v\n1;2\n")
    _ = SasScene.commit!(work, "commentaire.md", "Les mesures : {{pieces}}\n", "Commentaire")
    j = SasScene.git!(["-C", work, "rev-parse", "HEAD"])

    params = %{
      kind: "comment",
      target: "issue/277",
      capabilities: %{"comment_issue" => "yes", "attach" => "unknown"},
      pieces: "amont/mesures",
      repo: "fleet/demo",
      branch: nil,
      commit: j,
      source: String.duplicate("6", 40),
      base: base,
      title: "Commentaire sur l'issue #277 de github.com/tiers/widget",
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

      {text, 0} =
        System.cmd("git", ["-C", depot, "show", "#{after_flag(argv, "--tete")}:commentaire.md"])

      step = after_flag(argv, "--etape")
      send(test_pid, {:cli, step, argv, String.trim(head), text})
      answer(step, argv)
    end

    opts = [{:forge, forge}, {:cli, cli} | Keyword.delete(scene.base_opts, :cli)]

    %{
      agent: agent,
      opts: opts,
      params: params,
      j: j,
      work: work,
      root: scene.root,
      dir: Keyword.fetch!(scene.base_opts, :dir)
    }
  end

  # The CLI's last line, as `contribute envoyer-commentaire` writes it; `Process.put(:fail, step)`
  # makes that step fail once.
  defp answer(step, _argv) do
    if Process.get(:fail) == step do
      Process.delete(:fail)
      {:ok, {"HTTP 502\nlcars: contribute envoyer-commentaire: la publication a échoué\n", 1}}
    else
      case step do
        "pieces" ->
          {:ok,
           {"contribute envoyer-commentaire: pièces jointes tiers/widget#277 -> #{@pieces}\n", 0}}

        "commentaire" ->
          {:ok, {"contribute envoyer-commentaire: l'issue #277 -> #{@comment}\n", 0}}
      end
    end
  end

  defp opened!(params, opts) do
    assert {:ok, rec} = Sas.open(params, opts)
    rec
  end

  defp forge(agent), do: Agent.get(agent, & &1)
  defp later(opts), do: Keyword.put(opts, :now, ~U[2026-11-15 13:00:00Z])

  defp record(ctx, target),
    do: Sas.read_record("fleet/demo", "tiers", "comment", target, ctx.opts)

  defp trace(opts) do
    "fleet/demo"
    |> Sas.trace_path(opts)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  # The captain's correction: a commit on the sas's branch.
  defp correct!(ctx, rec, text) do
    _ = SasScene.commit!(ctx.work, "commentaire.md", text, "correction du capitaine")
    k = SasScene.git!(["-C", ctx.work, "rev-parse", "HEAD"])
    bare = "file://" <> Path.join(ctx.root, rec["sas"] <> ".git")
    _ = SasScene.git!(["-C", ctx.work, "push", "-q", bare, "#{k}:refs/heads/contribution"])
    k
  end

  describe "time 1: the sas of a comment" do
    test "its record is keyed by its target, holds what the launch saw, and the destination " <>
           "comment names the target, the capabilities and what leaves",
         ctx do
      rec = opened!(ctx.params, ctx.opts)

      assert %{
               "kind" => "comment",
               "target" => "issue/277",
               "branch" => nil,
               "commit" => j,
               "capabilities" => %{"comment_issue" => "yes", "attach" => "unknown"},
               "pieces" => "amont/mesures"
             } = record(ctx, "issue/277")

      assert j == ctx.j

      f = forge(ctx.agent)
      assert [%{"body" => shown}] = f.comments[rec["sas"]]
      assert shown =~ "cible `issue/277` — l'issue #277 de tiers/widget"
      assert shown =~ "`attach=unknown`"
      assert shown =~ "ce n'est pas un refus"
      assert shown =~ "la forge tranchera à l'envoi"
      assert shown =~ "Ce qui part est le contenu de la tête de ce sas"
      assert shown =~ "correspondant : `tiers`"
      assert f.pulls[rec["sas"]]["title"] == ctx.params.title

      # two comments to two issues never overwrite each other
      other = opened!(%{ctx.params | target: "issue/278"}, ctx.opts)
      assert forge(ctx.agent).deleted == []
      assert record(ctx, "issue/277")["sas"] == rec["sas"]
      assert record(ctx, "issue/278")["sas"] == other["sas"]

      assert Sas.record_path("fleet/demo", "tiers", "comment", "issue/277", ctx.opts) !=
               Sas.record_path("fleet/demo", "tiers", "comment", "issue/278", ctx.opts)
    end

    test "measured capabilities all known: no warning to the captain", ctx do
      caps = %{"comment_pr" => "yes", "attach" => "yes"}
      rec = opened!(%{ctx.params | target: "pr/12", capabilities: caps}, ctx.opts)
      assert [%{"body" => shown}] = forge(ctx.agent).comments[rec["sas"]]
      assert shown =~ "`attach=yes`, `comment_pr=yes`"
      refute shown =~ "unknown"
      assert shown =~ "la PR #12 de tiers/widget"
    end

    test "a target that is no issue or PR/MR opens nothing", ctx do
      for bad <- ["277", "issue/0", "mr/12", "issue/12/x", "pr/-1"] do
        assert {:error, why} = Sas.open(%{ctx.params | target: bad}, ctx.opts)
        assert why =~ "issue/<n> ou pr/<n>"
      end

      assert forge(ctx.agent).calls == []
    end

    test "the door reads the sort, the target, the capabilities and the workshop folder" do
      env = %{
        "LCARS_SAS_KIND" => "comment",
        "LCARS_SAS_TARGET" => "issue/277",
        "LCARS_SAS_CAPACITES" => "comment_issue=yes attach=unknown",
        "LCARS_SAS_PIECES" => "amont/mesures",
        "LCARS_SAS_BRANCH" => "",
        "LCARS_SAS_REPO" => "fleet/demo"
      }

      assert %{
               kind: "comment",
               target: "issue/277",
               branch: nil,
               capabilities: %{"comment_issue" => "yes", "attach" => "unknown"},
               pieces: "amont/mesures"
             } = Sas.params_from_env(env)

      # without them, the door is the code's, as it was
      assert %{kind: "code", target: nil, capabilities: nil, pieces: nil} =
               Sas.params_from_env(%{"LCARS_SAS_BRANCH" => "contrib/x"})
    end

    test "the door's last line names the comment's sas", ctx do
      env = %{
        "LCARS_CONTRIBUTE_DIR" => ctx.dir,
        "LCARS_SAS_KIND" => "comment",
        "LCARS_SAS_TARGET" => "issue/277",
        "LCARS_SAS_REPO" => "fleet/demo",
        "LCARS_SAS_COMMIT" => ctx.j,
        "LCARS_SAS_SOURCE" => ctx.params.source,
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
      assert {0, [_, {:stdio, last}]} = ContributeSas.open(env, Keyword.delete(ctx.opts, :dir))
      assert last =~ ~r{\Acontribute commenter: sas du commentaire issue/277 -> \S+/pulls/1\z}
    end
  end

  describe "time 2: what the captain approved leaves" do
    test "the attachments first, then the comment with their link; one trace line with both " <>
           "URLs; the requester told the comment's",
         ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)

      assert :sent = Sas.step(rec, ctx.opts)

      assert_received {:cli, "pieces", pieces, head, "Les mesures : {{pieces}}\n"}
      assert head == ctx.j
      assert after_flag(pieces, "--tete") == ctx.j
      assert after_flag(pieces, "--cible") == "issue/277"
      assert after_flag(pieces, "--correspondant") == "tiers"
      assert after_flag(pieces, "--pieces-url") == nil
      assert after_flag(pieces, "--destination-fichier") =~ ~r{/destination\.json\z}
      assert_received {:cli, "commentaire", commentaire, _, _}
      assert after_flag(commentaire, "--pieces-url") == @pieces

      assert [line] = trace(ctx.opts)

      assert %{
               "outcome" => "sent",
               "kind" => "comment",
               "target" => "issue/277",
               "url" => @comment,
               "pieces_url" => @pieces,
               "by" => @captain
             } = line

      assert line["steps"]["pieces"]["result"] == @pieces
      assert line["steps"]["commentaire"]["result"] == @comment
      assert line["destination"] == SasScene.destination()

      assert_received {:emitted, :"project_contribute.done",
                       %{"url" => @comment, "kind" => "comment", "target" => "issue/277"}}

      assert forge(ctx.agent).deleted == [rec["sas"]]
    end

    test "the captain corrects the head: his push withdraws his yes; the corrected head " <>
           "approved is what leaves",
         ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      k = correct!(ctx, rec, "Les mesures, corrigées : {{pieces}}\n")

      assert :pending = Sas.step(rec, ctx.opts)
      refute_received {:cli, _, _, _, _}

      review(ctx.agent, rec["sas"], @captain, "APPROVED", k)
      assert :sent = Sas.step(rec, ctx.opts)

      assert_received {:cli, "pieces", argv, ^k, "Les mesures, corrigées : {{pieces}}\n"}
      assert after_flag(argv, "--tete") == k
      assert_received {:cli, "commentaire", argv, ^k, _}
      assert after_flag(argv, "--tete") == k
      assert [%{"outcome" => "sent", "steps" => %{"pieces" => %{"sha" => ^k}}}] = trace(ctx.opts)
    end

    test "a failure after the attachments: the retry posts the comment alone, with their link; " <>
           "the head is pinned once they left",
         ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      Process.put(:fail, "commentaire")

      assert :failed = Sas.step(rec, ctx.opts)
      assert_received {:cli, "pieces", _, _, _}
      assert_received {:cli, "commentaire", _, _, _}

      failed = record(ctx, "issue/277")
      assert %{"state" => "failed", "steps" => %{"pieces" => %{"result" => @pieces}}} = failed
      refute Map.has_key?(failed["steps"], "commentaire")
      assert failed["last_error"] =~ "la publication a échoué"

      assert_received {:emitted, :"project_contribute.failed",
                       %{"reason" => "contribute_send", "reason_detail" => told}}

      assert told =~ "elles ne seront pas refaites : pieces"

      # a correction after the attachments left is no yes: they went with the approved head
      k = correct!(ctx, rec, "autre chose\n")
      review(ctx.agent, rec["sas"], @captain, "APPROVED", k)
      assert :pending = Sas.step(failed, later(ctx.opts))
      refute_received {:cli, _, _, _, _}

      # the head back where the attachments left from: the comment alone, with their link
      bare = "file://" <> Path.join(ctx.root, rec["sas"] <> ".git")
      back = ["-C", ctx.work, "push", "-q", "-f", bare, "#{ctx.j}:refs/heads/contribution"]
      _ = SasScene.git!(back)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)

      assert :sent = Sas.step(failed, later(ctx.opts))
      refute_received {:cli, "pieces", _, _, _}
      assert_received {:cli, "commentaire", argv, head, _}
      assert head == ctx.j
      assert after_flag(argv, "--pieces-url") == @pieces

      assert [_, %{"outcome" => "sent", "url" => @comment, "pieces_url" => @pieces}] =
               trace(ctx.opts)
    end

    test "a comment without attachments: the pieces step says none, no link is handed", ctx do
      no_pieces = fn argv, _opts ->
        step = after_flag(argv, "--etape")
        send(self(), {:cli, step, argv})

        case step do
          "pieces" ->
            {:ok, {"contribute envoyer-commentaire: aucune pièce jointe\n", 0}}

          "commentaire" ->
            {:ok, {"contribute envoyer-commentaire: l'issue #277 -> #{@comment}\n", 0}}
        end
      end

      opts = Keyword.put(ctx.opts, :cli, no_pieces)
      rec = opened!(%{ctx.params | pieces: nil}, opts)
      refute Map.has_key?(record(ctx, "issue/277"), "pieces")
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)

      assert :sent = Sas.step(rec, opts)
      assert_received {:cli, "commentaire", argv}
      assert after_flag(argv, "--pieces-url") == nil

      assert [%{"outcome" => "sent", "url" => @comment, "pieces_url" => nil} = line] =
               trace(ctx.opts)

      assert line["steps"]["pieces"]["result"] == "aucune"
    end

    test "a step that renders no URL is not noted", ctx do
      silent = fn _argv, _opts -> {:ok, {"contribute envoyer-commentaire: autre chose\n", 0}} end
      opts = Keyword.put(ctx.opts, :cli, silent)
      rec = opened!(ctx.params, opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)

      assert :failed = Sas.step(rec, opts)
      assert record(ctx, "issue/277")["steps"] == %{}
      assert record(ctx, "issue/277")["last_error"] =~ "pas rendu d'url"
    end

    test "the CLI's refusal for a changed destination (exit 5) holds the send, the sas kept",
         ctx do
      changed = fn _argv, _opts ->
        {:ok, {"lcars: contribute envoyer-commentaire: DESTINATION CHANGEE — rien ne part\n", 5}}
      end

      opts = Keyword.put(ctx.opts, :cli, changed)
      rec = opened!(ctx.params, opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)

      assert :destination_changed = Sas.step(rec, opts)
      assert forge(ctx.agent).deleted == []
      assert record(ctx, "issue/277")["steps"] == %{}

      assert_received {:emitted, :"project_contribute.failed",
                       %{"reason" => "contribute_destination", "target" => "issue/277"}}
    end
  end

  describe "contribute_info shows a comment as it shows code" do
    test "each sas in place with its sort, target, capabilities and folder; the trace keeps the " <>
           "sent one",
         ctx do
      rec = opened!(ctx.params, ctx.opts)
      _ = opened!(%{ctx.params | target: "pr/12"}, ctx.opts)

      views = Sas.info("fleet/demo", ctx.opts)["sas"] |> Enum.sort_by(& &1["target"])

      assert [
               %{"kind" => "comment", "target" => "issue/277", "state" => "ouvert"} = issue,
               %{"kind" => "comment", "target" => "pr/12"}
             ] = views

      assert issue["capabilities"] == %{"comment_issue" => "yes", "attach" => "unknown"}
      assert issue["pieces"] == "amont/mesures"
      assert issue["correspondent"] == "tiers"
      assert issue["destination"] == SasScene.destination()

      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      assert :sent = Sas.step(rec, ctx.opts)

      assert %{"sas" => [%{"target" => "pr/12"}], "history" => [sent]} =
               Sas.info("fleet/demo", ctx.opts)

      assert %{
               "state" => "envoyé",
               "kind" => "comment",
               "target" => "issue/277",
               "url" => @comment,
               "pieces_url" => @pieces
             } = sent
    end
  end

  test "how the captain reads a target, on each forge" do
    assert Comment.thread("gitlab", "issue/277") == "l'issue #277"
    assert Comment.thread("gitlab", "pr/12") == "la MR !12"
    assert Comment.thread("github", "pr/12") == "la PR #12"
    assert Comment.target?("pr/12")
    refute Comment.target?("pr/012x")
  end
end
