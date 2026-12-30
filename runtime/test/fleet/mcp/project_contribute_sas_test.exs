defmodule Fleet.MCP.ProjectContributeSasTest do
  @moduledoc """
  The contribution's sas on the local forge (`ProjectContribute.Sas`): time 1 (the sas created,
  Actions off before the first push, J and its base pushed, the pull request), the captain's yes
  (`decide/3`), time 2 (J read in the sas and handed to `contribute envoyer`, the refusal, the
  failure and its retry), the trace and `contribute_info`.

  The forge, the upstream work tree and the human's CLI double are the scene of
  `Fleet.Test.SasScene` (test/support): a Plug that answers as Gitea 1.26.1 does, over bare
  repositories on disk that the REAL git pushes to and fetches from. Here the architect's forge
  options are injected whole; the account resolved by the role, and the warden that runs time 2
  on its own, are tested in `project_contribute_sas_wiring_test.exs`. What reaches the third
  party is witnessed on the bench (`test/bin/lcars_contribute.bats`).
  """
  use ExUnit.Case, async: true

  alias Fleet.MCP.PodTools.ProjectContribute.Sas
  alias Fleet.Test.SasScene
  alias Fleet.Test.SasScene.Gitea

  import SasScene, only: [after_flag: 2, cli_double: 2, review: 5, review: 6]

  @moduletag :tmp_dir

  @org "lcars-sas"
  @captain "lordzurp"
  @token "jeton-architecte"
  @external "https://github.com/tiers/widget/pull/9"

  # ── the scene ─────────────────────────────────────────────────────────────────────────────

  setup %{tmp_dir: tmp} do
    agent = start_supervised!({Agent, fn -> SasScene.forge_state(Path.join(tmp, "forge")) end})
    scene = SasScene.scene!(tmp, self())

    forge = [base_url: "http://fake.test", token: @token, req_options: [plug: {Gitea, agent}]]
    opts = [{:forge, forge} | scene.base_opts]

    %{agent: agent, opts: opts, params: scene.params, j: scene.j, u: scene.u, root: scene.root}
  end

  defp refused_by_cli(_argv) do
    out =
      "gh: HTTP 401\nlcars: contribute envoyer: gh n'est pas authentifié sur github.com — " <>
        "rien n'est poussé\n"

    {:ok, {out, 1}}
  end

  defp opened!(params, opts) do
    assert {:ok, rec} = Sas.open(params, opts)
    rec
  end

  defp forge(agent), do: Agent.get(agent, & &1)

  defp pull_update(agent, full, fields),
    do: Agent.update(agent, &update_in(&1, [:pulls, full], fn p -> Map.merge(p, fields) end))

  defp fail(agent, method, path, status),
    do: Agent.update(agent, &put_in(&1, [:fail, {method, path}], status))

  defp trace(opts, repo \\ "fleet/demo") do
    opts
    |> then(&Sas.trace_path(repo, &1))
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp pull(sha, extra \\ %{}),
    do: Map.merge(%{"state" => "open", "merged" => false, "head" => %{"sha" => sha}}, extra)

  defp rev(login, state, sha, extra \\ %{}) do
    Map.merge(
      %{"login" => login, "state" => state, "commit_id" => sha, "dismissed" => false},
      extra
    )
  end

  defp merged_by(login),
    do: %{"state" => "closed", "merged" => true, "merged_by" => %{"login" => login}}

  defp decide(pull, reviews, j), do: Sas.decide(pull, reviews, %{commit: j, captain: @captain})

  # ── the yes ───────────────────────────────────────────────────────────────────────────────

  describe "decide/3: nothing leaves without a valid yes" do
    @j String.duplicate("a", 40)
    @old String.duplicate("b", 40)

    test "the captain's approval on J is a yes" do
      reviews = [rev(@captain, "APPROVED", @j)]
      assert {:yes, %{via: :approved, by: @captain}} = decide(pull(@j), reviews, @j)
    end

    test "no yes: no review of the captain at all" do
      assert {:pending, why} = decide(pull(@j), [rev(@captain, "COMMENT", @j)], @j)
      assert why =~ "aucune revue décisive"
    end

    test "a yes on an earlier commit is no yes on J" do
      assert {:pending, why} = decide(pull(@j), [rev(@captain, "APPROVED", @old)], @j)
      assert why =~ "pas sur J"
    end

    test "a yes from another account is no yes" do
      assert {:pending, _} = decide(pull(@j), [rev("system_architect", "APPROVED", @j)], @j)
    end

    test "APPROVED then REQUEST_CHANGES: the last decisive review asks for changes" do
      reviews = [rev(@captain, "APPROVED", @j), rev(@captain, "REQUEST_CHANGES", @j)]
      assert {:pending, why} = decide(pull(@j), reviews, @j)
      assert why =~ "demande des changements"
    end

    test "approved, then closed without merge: a refusal, the closed pull request wins" do
      closed = pull(@j, %{"state" => "closed"})
      assert {:refused, %{via: :closed}} = decide(closed, [rev(@captain, "APPROVED", @j)], @j)
    end

    test "REQUEST_CHANGES then APPROVED on J: the last decisive review is the yes" do
      reviews = [rev(@captain, "REQUEST_CHANGES", @old), rev(@captain, "APPROVED", @j)]
      assert {:yes, %{via: :approved}} = decide(pull(@j), reviews, @j)
    end

    test "a dismissed approval does not count" do
      reviews = [rev(@captain, "APPROVED", @j, %{"dismissed" => true})]
      assert {:pending, _} = decide(pull(@j), reviews, @j)
    end

    test "logins compare without case" do
      assert {:yes, _} = decide(pull(@j), [rev("LordZurp", "APPROVED", @j)], @j)

      merged = pull(@j, merged_by("LORDZURP"))
      assert {:yes, %{via: :merged}} = decide(merged, [], @j)
    end

    test "approved on J, but J is no longer the head of the sas: no yes" do
      assert {:pending, why} = decide(pull(@old), [rev(@captain, "APPROVED", @j)], @j)
      assert why =~ "plus J"
    end

    test "merged by the captain with J for head is a yes" do
      merged = pull(@j, merged_by(@captain))
      assert {:yes, %{via: :merged, by: @captain}} = decide(merged, [], @j)
    end

    test "merged with another head than J: a refusal, whoever merged" do
      merged = pull(@old, merged_by(@captain))
      reviews = [rev(@captain, "APPROVED", @j)]
      assert {:refused, %{via: :merged_elsewhere}} = decide(merged, reviews, @j)
    end

    test "merged by another account: a yes only with the captain's approval of J" do
      merged = pull(@j, merged_by("system_architect"))

      assert {:refused, %{via: :merged_without_yes, by: "system_architect"}} =
               decide(merged, [], @j)

      assert {:yes, %{via: :approved}} = decide(merged, [rev(@captain, "APPROVED", @j)], @j)
    end
  end

  # ── time 1 ────────────────────────────────────────────────────────────────────────────────

  describe "open/2: the sas, on our forge, by the architect's account" do
    test "created empty and private, Actions off BEFORE the first push, J, its base, the PR",
         ctx do
      rec = opened!(ctx.params, ctx.opts)
      full = rec["sas"]
      f = forge(ctx.agent)

      assert String.starts_with?(full, @org <> "/fleet--demo-")

      assert %{
               "private" => true,
               "auto_init" => false,
               "default_branch" => "base",
               "has_actions" => false
             } = f.repos[full]

      # Actions went off while the sas was still empty: before anything was pushed into it
      assert [{:patch, ^full, %{"has_actions" => false}, true}] = f.log

      bare = Path.join(ctx.root, full <> ".git")
      format = "--format=%(refname) %(objectname)"
      {refs, 0} = System.cmd("git", ["-C", bare, "for-each-ref", format])

      assert String.split(refs, "\n", trim: true) |> Enum.sort() == [
               "refs/heads/base #{ctx.u}",
               "refs/heads/contribution #{ctx.j}"
             ]

      refute refs =~ "refs/heads/ops"

      assert %{"title" => "Corrige le lib", "body" => body} = f.pulls[full]
      assert body == "## Pourquoi\n\nLe *lib* etait faux.\n"
      assert %{"head" => %{"ref" => "contribution"}, "base" => %{"ref" => "base"}} = f.pulls[full]

      # every call on the forge carries the architect's ordinary token, none another
      assert f.calls != []
      assert Enum.all?(f.calls, fn {_m, _p, auth} -> auth == "token " <> @token end)

      # nobody is made a member of anything: no membership call reaches the forge
      membership = ~r{/(members|collaborators)(/|$)}
      refute Enum.any?(f.calls, fn {_m, path, _a} -> path =~ membership end)

      assert %{
               "repo" => "fleet/demo",
               "branch" => "contrib/x",
               "sas" => ^full,
               "pr" => 1,
               "url" => "http://fake.test/" <> _,
               "commit" => j,
               "base" => u,
               "requester" => "fleet-demo-architect",
               "state" => "open"
             } = Sas.read_record("fleet/demo", "tiers", "code", "contrib/x", ctx.opts)

      assert j == ctx.j and u == ctx.u
      path = Sas.record_path("fleet/demo", "tiers", "code", "contrib/x", ctx.opts)
      {:ok, %File.Stat{mode: mode}} = File.stat(path)
      assert Bitwise.band(mode, 0o777) == 0o600
    end

    test "a 409 on creation is a refusal, never a reuse: nothing pushed, nothing recorded", ctx do
      fail(ctx.agent, "POST", "orgs/#{@org}/repos", 409)

      assert {:error, why} = Sas.open(ctx.params, ctx.opts)
      assert why =~ "existe déjà"
      assert why =~ "ne se réutilise jamais"

      f = forge(ctx.agent)
      refute Enum.any?(f.calls, fn {m, _p, _a} -> m == "PATCH" end)
      assert f.pulls == %{}
      assert Sas.read_record("fleet/demo", "tiers", "code", "contrib/x", ctx.opts) == nil
    end

    test "Actions that do not go off: the sas is deleted, nothing is pushed or recorded", ctx do
      # the forge answers the PATCH without `has_actions: false`
      bad_forge =
        put_in(ctx.opts, [:forge, :req_options], plug: {SasScene.ActionsStayOn, ctx.agent})

      assert {:error, why} = Sas.open(ctx.params, bad_forge)
      assert why =~ "Actions ne se coupe pas"
      f = forge(ctx.agent)
      assert [deleted] = f.deleted
      assert f.repos == %{}
      assert f.pulls == %{}
      refute File.exists?(Path.join(ctx.root, deleted <> ".git"))
      assert Sas.read_record("fleet/demo", "tiers", "code", "contrib/x", ctx.opts) == nil
    end

    test "a relaunch replaces a sas that holds no yes: deleted, created anew, checked", ctx do
      first = opened!(ctx.params, ctx.opts)
      review(ctx.agent, first["sas"], @captain, "REQUEST_CHANGES", ctx.j, "pas encore")

      second = opened!(ctx.params, ctx.opts)
      f = forge(ctx.agent)

      assert second["sas"] != first["sas"]
      assert f.deleted == [first["sas"]]
      assert Map.keys(f.repos) == [second["sas"]]

      assert Sas.read_record("fleet/demo", "tiers", "code", "contrib/x", ctx.opts)["sas"] ==
               second["sas"]
    end

    test "a relaunch of a sas approved and not sent yet is refused, and says so", ctx do
      first = opened!(ctx.params, ctx.opts)
      review(ctx.agent, first["sas"], @captain, "APPROVED", ctx.j)

      assert {:refused, why} = Sas.open(ctx.params, ctx.opts)
      assert why =~ "APPROUVÉ"
      assert why =~ "pas encore envoyé"

      f = forge(ctx.agent)
      assert f.deleted == []
      assert Map.keys(f.repos) == [first["sas"]]

      assert Sas.read_record("fleet/demo", "tiers", "code", "contrib/x", ctx.opts)["sas"] ==
               first["sas"]
    end

    test "a previous sas that does not delete: nothing is created", ctx do
      first = opened!(ctx.params, ctx.opts)
      fail(ctx.agent, "DELETE", "repos/#{first["sas"]}", 500)

      assert {:error, why} = Sas.open(ctx.params, ctx.opts)
      assert why =~ "ne se supprime pas"
      assert Map.keys(forge(ctx.agent).repos) == [first["sas"]]
    end

    test "one sas per (project, branch): another branch has its own", ctx do
      a = opened!(ctx.params, ctx.opts)
      b = opened!(%{ctx.params | branch: "contrib/y"}, ctx.opts)

      assert a["sas"] != b["sas"]
      assert forge(ctx.agent).deleted == []
      assert length(Sas.list_records(ctx.opts)) == 2
    end
  end

  # ── time 2 ────────────────────────────────────────────────────────────────────────────────

  describe "step/2: the send on the captain's yes, and nothing without it" do
    test "no yes: nothing is sent, the sas stays", ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], "system_architect", "APPROVED", ctx.j)

      assert :pending = Sas.step(rec, ctx.opts)
      refute_received {:cli, _, _, _}
      assert forge(ctx.agent).deleted == []
      refute File.exists?(Sas.trace_path("fleet/demo", ctx.opts))
    end

    test "on approval: J from the sas, its text AT THE SEND, the trace, the sas deleted", ctx do
      rec = opened!(ctx.params, ctx.opts)
      # the captain corrects the text in the sas, then approves
      edited = %{"title" => "Titre du capitaine", "body" => "Texte du capitaine.\n"}
      pull_update(ctx.agent, rec["sas"], edited)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j, "Bon pour moi.")

      Agent.update(ctx.agent, fn s ->
        c = %{"user" => %{"login" => @captain}, "body" => "Merci", "created_at" => "t1"}
        other = %{"user" => %{"login" => "system_architect"}, "body" => "ok", "created_at" => "0"}
        put_in(s, [:comments, rec["sas"]], [other, c])
      end)

      assert :sent = Sas.step(rec, ctx.opts)

      assert_received {:cli, argv, head, text}
      assert head == ctx.j
      assert text == "Texte du capitaine.\n"

      assert ["contribute", "envoyer", "fleet/demo", "--correspondant", "tiers" | rest] = argv
      assert ["--branche", "contrib/x" | _] = rest
      assert after_flag(argv, "--commit") == ctx.j
      assert after_flag(argv, "--source") == ctx.params.source
      assert after_flag(argv, "--titre") == "Titre du capitaine"

      assert [line] = trace(ctx.opts)

      assert %{
               "outcome" => "sent",
               "repo" => "fleet/demo",
               "branch" => "contrib/x",
               "requester" => "fleet-demo-architect",
               "commit" => j,
               "by" => @captain,
               "via" => "approved",
               "url" => @external,
               "at" => "2026-11-15T12:00:00Z"
             } = line

      assert j == ctx.j
      bodies = Enum.map(line["feedback"], & &1["body"])
      assert bodies == ["Bon pour moi.", "Merci"]

      assert_received {:emitted, :"project_contribute.done",
                       %{"url" => @external, "requester_pod_id" => "fleet-demo-architect"}}

      assert forge(ctx.agent).deleted == [rec["sas"]]
      assert Sas.read_record("fleet/demo", "tiers", "code", "contrib/x", ctx.opts) == nil
    end

    test "on merge by the captain: J leaves the same way", ctx do
      rec = opened!(ctx.params, ctx.opts)
      pull_update(ctx.agent, rec["sas"], merged_by(@captain))

      assert :sent = Sas.step(rec, ctx.opts)
      assert_received {:cli, argv, head, _text}
      assert head == ctx.j
      assert after_flag(argv, "--commit") == ctx.j
      assert [%{"outcome" => "sent", "via" => "merged"}] = trace(ctx.opts)
    end

    test "closed without merge: nothing sent, the sas deleted, the trace says who refused", ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      review(ctx.agent, rec["sas"], @captain, "COMMENT", ctx.j, "Finalement non : trop tôt.")
      pull_update(ctx.agent, rec["sas"], %{"state" => "closed"})

      Agent.update(ctx.agent, fn s ->
        closing = %{"id" => 7, "type" => "close", "user" => %{"login" => @captain}}
        put_in(s, [:timeline, rec["sas"]], [closing])
      end)

      assert :refused = Sas.step(rec, ctx.opts)
      refute_received {:cli, _, _, _}

      assert [line] = trace(ctx.opts)

      assert %{"outcome" => "refused", "by" => @captain, "detail" => "fermé sans fusion"} = line
      assert line["url"] == nil

      assert Enum.map(line["feedback"], & &1["body"]) == ["Finalement non : trop tôt."]
      assert_received {:emitted, :"project_contribute.refused", %{"by" => @captain}}
      assert forge(ctx.agent).deleted == [rec["sas"]]
      assert Sas.read_record("fleet/demo", "tiers", "code", "contrib/x", ctx.opts) == nil
    end

    test "a failed send: the sas kept, traced, told; retried later WITHOUT a new yes", ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      test_pid = self()
      failing = Keyword.put(ctx.opts, :cli, cli_double(test_pid, &refused_by_cli/1))

      assert :failed = Sas.step(rec, failing)
      assert_received {:cli, _, _, _}

      failed = Sas.read_record("fleet/demo", "tiers", "code", "contrib/x", ctx.opts)
      assert %{"state" => "failed", "attempts" => 1, "last_error" => error} = failed
      assert error =~ "n'est pas authentifié"
      assert forge(ctx.agent).deleted == []

      assert [%{"outcome" => "failed", "attempt" => 1, "detail" => detail}] = trace(ctx.opts)
      assert detail =~ "n'est pas authentifié"

      assert_received {:emitted, :"project_contribute.failed",
                       %{"reason" => "contribute_send", "reason_detail" => told}}

      assert told =~ "sans nouveau oui"

      # before its retry time, nothing is tried again
      assert :waiting = Sas.step(failed, ctx.opts)
      refute_received {:cli, _, _, _}

      # past it, the same yes sends it: no review was added
      later = Keyword.put(ctx.opts, :now, ~U[2026-11-15 12:06:00Z])
      assert :sent = Sas.step(failed, later)
      assert_received {:cli, argv, head, _}
      assert head == ctx.j and after_flag(argv, "--commit") == ctx.j

      assert [%{"outcome" => "failed"}, %{"outcome" => "sent", "url" => @external}] =
               trace(ctx.opts)

      assert forge(ctx.agent).deleted == [rec["sas"]]
    end

    test "a failed send whose yes is withdrawn is not retried", ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      failing = Keyword.put(ctx.opts, :cli, cli_double(self(), &refused_by_cli/1))
      assert :failed = Sas.step(rec, failing)
      assert_received {:cli, _, _, _}

      review(ctx.agent, rec["sas"], @captain, "REQUEST_CHANGES", ctx.j, "attends")
      later = Keyword.put(ctx.opts, :now, ~U[2026-11-15 13:00:00Z])

      assert :pending =
               Sas.step(
                 Sas.read_record("fleet/demo", "tiers", "code", "contrib/x", ctx.opts),
                 later
               )

      refute_received {:cli, _, _, _}
    end

    test "a sent sas whose deletion failed is deleted later, never sent twice", ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      fail(ctx.agent, "DELETE", "repos/#{rec["sas"]}", 500)

      assert :sent = Sas.step(rec, ctx.opts)
      # one call per step: the push, then the pull request
      assert_received {:cli, _, _, _}
      assert_received {:cli, _, _, _}
      kept = Sas.read_record("fleet/demo", "tiers", "code", "contrib/x", ctx.opts)
      assert %{"state" => "sent", "external_url" => @external} = kept

      Agent.update(ctx.agent, fn s -> %{s | fail: %{}} end)
      assert [{"fleet/demo contrib/x", :removed}] = Sas.tick(ctx.opts)
      refute_received {:cli, _, _, _}
      assert Sas.list_records(ctx.opts) == []
      assert [%{"outcome" => "sent"}] = trace(ctx.opts)
    end

    test "the retry delay doubles from 5 minutes and stops at 6 hours" do
      assert Sas.retry_delay(1) == 5 * 60 * 1000
      assert Sas.retry_delay(2) == 10 * 60 * 1000
      assert Sas.retry_delay(20) == 6 * 60 * 60 * 1000
    end
  end

  # ── contribute_info ───────────────────────────────────────────────────────────────────────

  describe "info/2: each sas with its state and the captain's words, then the trace" do
    test "open, approved, failed; sent and refused stay in the history", ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "REQUEST_CHANGES", ctx.j, "Reformule le titre.")
      review(ctx.agent, rec["sas"], "system_architect", "COMMENT", ctx.j, "pas le capitaine")

      assert %{"sas" => [open], "history" => []} = Sas.info("fleet/demo", ctx.opts)

      assert %{"branch" => "contrib/x", "state" => "ouvert", "url" => "http://fake.test/" <> _} =
               open

      assert open["waiting_for"] =~ "demande des changements"
      assert [%{"kind" => "review", "body" => "Reformule le titre."}] = open["feedback"]

      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)

      assert %{"sas" => [%{"state" => "approuvé", "by" => @captain}]} =
               Sas.info("fleet/demo", ctx.opts)

      failing = Keyword.put(ctx.opts, :cli, cli_double(self(), &refused_by_cli/1))
      assert :failed = Sas.step(rec, failing)

      assert %{"sas" => [%{"state" => "en échec", "last_error" => _}]} =
               Sas.info("fleet/demo", ctx.opts)

      later = Keyword.put(ctx.opts, :now, ~U[2026-11-15 12:10:00Z])

      assert :sent =
               Sas.step(
                 Sas.read_record("fleet/demo", "tiers", "code", "contrib/x", ctx.opts),
                 later
               )

      assert %{"sas" => [], "history" => [failed, sent]} = Sas.info("fleet/demo", ctx.opts)
      assert %{"outcome" => "failed", "state" => "en échec"} = failed
      assert %{"outcome" => "sent", "state" => "envoyé", "url" => @external} = sent

      other = opened!(%{ctx.params | branch: "contrib/z"}, ctx.opts)
      pull_update(ctx.agent, other["sas"], %{"state" => "closed"})
      assert :refused = Sas.step(other, ctx.opts)

      assert %{"history" => [_, _, %{"state" => "fermé", "branch" => "contrib/z"}]} =
               Sas.info("fleet/demo", ctx.opts)
    end

    test "a project without sas reads empty, without asking any token" do
      opts = [dir: Path.join(System.tmp_dir!(), "sas-vide-#{System.unique_integer([:positive])}")]
      assert %{"sas" => [], "history" => []} = Sas.info("fleet/rien", opts)
    end
  end
end
