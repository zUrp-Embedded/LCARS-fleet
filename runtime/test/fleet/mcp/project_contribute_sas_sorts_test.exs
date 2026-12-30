defmodule Fleet.MCP.ProjectContributeSasSortsTest.Essai do
  @moduledoc false
  # A sort of send for the tests: two steps, `a` then `b`. Each one reads the approved head in the
  # depot the sas hands it and what the record says of the steps already noted, and tells the test
  # process (the one that runs `Sas.step/2`). `Process.put(:essai_fail, step)` makes that step fail.
  @behaviour Fleet.MCP.PodTools.ProjectContribute.Sas.Kind

  alias Fleet.MCP.PodTools.ProjectContribute.Sas

  @impl true
  def steps, do: ["a", "b"]

  @impl true
  def pinned_head(_rec), do: nil

  @impl true
  def run_step(name, rec, ctx, opts) do
    {content, 0} = System.cmd("git", ["-C", ctx.depot, "show", "#{ctx.head}:lib.txt"])

    noted =
      Sas.read_record(rec["repo"], rec["correspondent"], "essai", rec["target"], opts)["steps"]

    send(self(), {:step, name, ctx.head, content, Map.keys(noted)})

    if Process.get(:essai_fail) == name,
      do: {:error, "le tiers refuse l'étape #{name}"},
      else: {:ok, "https://tiers.test/#{rec["target"]}/#{name}"}
  end
end

defmodule Fleet.MCP.ProjectContributeSasSortsTest do
  @moduledoc """
  The sas as the socle of every send (`ProjectContribute.Sas` and its sorts): the destination
  frozen at the opening, its correspondent named, and checked at the send, the yes on the head the
  captain approved, the record keyed by (project, correspondent, sort, target), the send made of
  steps a retry resumes, one trace line per outcome. Each property for a sort of test (`Essai`,
  above) and for the sort `"code"`; the records written before the correspondents read and shown,
  never sent, and the trace lines written before the sorts still read.

  The scene is `Fleet.Test.SasScene`'s, as in `project_contribute_sas_test.exs`.
  """
  use ExUnit.Case, async: true

  alias Fleet.MCP.PodTools.ProjectContribute.Sas
  alias Fleet.MCP.ProjectContributeSasSortsTest.Essai
  alias Fleet.Test.SasScene
  alias Fleet.Test.SasScene.Gitea

  import SasScene, only: [after_flag: 2, cli_double: 2, review: 5]

  @moduletag :tmp_dir

  @captain "lordzurp"
  @token "jeton-architecte"
  @external "https://github.com/tiers/widget/pull/9"

  setup %{tmp_dir: tmp} do
    agent = start_supervised!({Agent, fn -> SasScene.forge_state(Path.join(tmp, "forge")) end})
    scene = SasScene.scene!(tmp, self())

    forge = [base_url: "http://fake.test", token: @token, req_options: [plug: {Gitea, agent}]]
    opts = [{:forge, forge}, {:kinds, %{"essai" => Essai}} | scene.base_opts]

    essai = Map.merge(%{scene.params | branch: nil}, %{kind: "essai", target: "issue/12"})

    %{
      agent: agent,
      opts: opts,
      params: scene.params,
      essai: essai,
      j: scene.j,
      root: scene.root,
      work: Path.join(tmp, "work"),
      dir: Keyword.fetch!(scene.base_opts, :dir)
    }
  end

  defp opened!(params, opts) do
    assert {:ok, rec} = Sas.open(params, opts)
    rec
  end

  defp forge(agent), do: Agent.get(agent, & &1)

  defp trace(opts) do
    "fleet/demo"
    |> Sas.trace_path(opts)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp later(opts, at \\ ~U[2026-11-15 13:00:00Z]), do: Keyword.put(opts, :now, at)

  # The record of the scene's correspondent `tiers`.
  defp record(ctx, kind, target),
    do: Sas.read_record("fleet/demo", "tiers", kind, target, ctx.opts)

  # Another correspondent of the project, written as `lcars contribute link` writes it.
  defp bind_other!(dir, %{"correspondent" => name} = destination) do
    path = Path.join([dir, "fleet__demo", name <> ".json"])
    fields = destination |> Map.delete("correspondent") |> Map.put("name", name)
    File.write!(path, Jason.encode!(fields))
  end

  defp pull_closed(agent, full) do
    Agent.update(agent, fn s ->
      s
      |> update_in([:pulls, full], &Map.put(&1, "state", "closed"))
      |> put_in([:timeline, full], [
        %{"id" => 7, "type" => "close", "user" => %{"login" => @captain}}
      ])
    end)
  end

  # A commit pushed on the sas's branch after the opening: the captain's correction, or anyone's.
  defp push_on_sas!(ctx, rec, content) do
    _ = SasScene.commit!(ctx.work, "lib.txt", content, "correction dans le sas")
    k = SasScene.git!(["-C", ctx.work, "rev-parse", "HEAD"])
    bare = "file://" <> Path.join(ctx.root, rec["sas"] <> ".git")
    _ = SasScene.git!(["-C", ctx.work, "push", "-q", bare, "#{k}:refs/heads/contribution"])
    k
  end

  # ── 1. the destination ────────────────────────────────────────────────────────────────────

  describe "the destination frozen at the opening" do
    test "the record freezes it whole; the sas PR shows it in a comment, never in what leaves",
         ctx do
      rec = opened!(ctx.params, ctx.opts)
      d = SasScene.destination()

      assert rec["destination"] == d
      assert record(ctx, "code", "contrib/x")["destination"] == d

      f = forge(ctx.agent)
      assert [%{"body" => shown}] = f.comments[rec["sas"]]

      for v <- Map.values(d), do: assert(shown =~ v)
      assert shown =~ "correspondant : `tiers`"

      # the title and the body are the third party's text: nothing of the destination there
      assert f.pulls[rec["sas"]]["title"] == "Corrige le lib"
      assert f.pulls[rec["sas"]]["body"] == "## Pourquoi\n\nLe *lib* etait faux.\n"

      # the comment is the architect's: it is not the captain's words the trace keeps
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      assert :sent = Sas.step(rec, ctx.opts)
      assert [%{"feedback" => []}] = trace(ctx.opts)
    end

    test "a destination missing a key opens nothing", ctx do
      partial = Map.delete(SasScene.destination(), "public_email")

      assert {:error, why} = Sas.open(%{ctx.params | destination: partial}, ctx.opts)
      assert why =~ "destination incomplète"
      assert forge(ctx.agent).calls == []
    end

    test "a destination that names no correspondent, or a malformed one, opens nothing", ctx do
      for name <- [nil, "", "Tiers", "../x"] do
        d = Map.put(SasScene.destination(), "correspondent", name)
        assert {:error, why} = Sas.open(%{ctx.params | destination: d}, ctx.opts)
        assert why =~ "correspondant"
      end

      assert forge(ctx.agent).calls == []
    end

    test "the correspondent changes between the yes and the send: refused, named, traced once; " <>
           "nothing leaves, the sas is kept; the frozen destination back, it leaves",
         ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      SasScene.bind!(ctx.dir, "fleet/demo", %{"push_repo" => "moi/widget"})

      assert :destination_changed = Sas.step(rec, ctx.opts)
      refute_received {:cli, _, _, _}
      assert forge(ctx.agent).deleted == []

      kept = record(ctx, "code", "contrib/x")
      assert kept["state"] == "open"
      assert kept["destination_error"] =~ "push_repo"
      assert kept["destination_error"] =~ "moi/widget"

      assert [%{"outcome" => "destination_changed", "by" => @captain, "detail" => detail} = line] =
               trace(ctx.opts)

      assert detail =~ "la destination a changé"
      assert line["destination"] == SasScene.destination()

      assert_received {:emitted, :"project_contribute.failed",
                       %{"reason" => "contribute_destination", "reason_detail" => told}}

      assert told =~ "PAS parti"

      # the next passes find the same: no new line, nobody told again, still nothing leaves
      assert :destination_changed = Sas.step(kept, later(ctx.opts))
      assert :destination_changed = Sas.step(kept, later(ctx.opts))
      refute_received {:cli, _, _, _}
      refute_received {:emitted, _, _}
      assert length(trace(ctx.opts)) == 1

      # in contribute_info, the sas says it
      assert %{"sas" => [%{"state" => "destination changée"}]} = Sas.info("fleet/demo", ctx.opts)

      SasScene.bind!(ctx.dir)
      assert :sent = Sas.step(kept, later(ctx.opts))
      assert_received {:cli, _, head, _}
      assert head == ctx.j
      assert [_, %{"outcome" => "sent", "url" => @external}] = trace(ctx.opts)
    end

    test "each key of the destination is compared, exactly", ctx do
      rec = opened!(ctx.params, ctx.opts)

      for {k, v} <- SasScene.destination() do
        SasScene.bind!(ctx.dir, "fleet/demo", %{k => v <> "x"})
        assert {:changed, why} = Sas.destination_holds(rec, ctx.opts)
        assert why =~ k
      end

      SasScene.bind!(ctx.dir)
      assert :ok = Sas.destination_holds(rec, ctx.opts)
    end

    test "a correspondent removed or unreadable is no destination: nothing leaves", ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      binding = SasScene.bind!(ctx.dir)

      File.rm!(binding)
      assert :destination_changed = Sas.step(rec, ctx.opts)
      assert [%{"detail" => absent}] = trace(ctx.opts)
      assert absent =~ "absent"

      File.write!(binding, "{pas du json")
      assert :destination_changed = Sas.step(rec, ctx.opts)
      assert [_, %{"detail" => unreadable}] = trace(ctx.opts)
      assert unreadable =~ "illisible"
      refute_received {:cli, _, _, _}
    end

    test "the CLI gets the frozen destination, and its own refusal (exit 5) is the same outcome",
         ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      test_pid = self()

      changed = fn argv, _opts ->
        send(test_pid, {:handed, File.read!(after_flag(argv, "--destination-fichier"))})

        out =
          "lcars: contribute envoyer: DESTINATION CHANGEE depuis l'ouverture du sas " <>
            "(push_repo : tiers/widget -> moi/widget) — rien n'est poussé, le sas est gardé\n"

        {:ok, {out, 5}}
      end

      assert :destination_changed = Sas.step(rec, Keyword.put(ctx.opts, :cli, changed))
      assert_received {:handed, json}
      assert Jason.decode!(json) == SasScene.destination()

      kept = record(ctx, "code", "contrib/x")
      assert kept["state"] == "open"
      assert kept["steps"] == %{}
      assert [%{"outcome" => "destination_changed", "detail" => detail}] = trace(ctx.opts)
      assert detail =~ "DESTINATION CHANGEE"
    end
  end

  # ── 2. the approved head ──────────────────────────────────────────────────────────────────

  describe "what leaves is the head the captain approved" do
    test "a sort without a pinned head: a push after the yes withdraws it; the corrected head " <>
           "approved is what leaves",
         ctx do
      rec = opened!(ctx.essai, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      k = push_on_sas!(ctx, rec, "corrigé par le capitaine\n")

      assert :pending = Sas.step(rec, ctx.opts)
      refute_received {:step, _, _, _, _}

      review(ctx.agent, rec["sas"], @captain, "APPROVED", k)
      assert :sent = Sas.step(rec, ctx.opts)

      assert_received {:step, "a", ^k, "corrigé par le capitaine\n", _}
      assert_received {:step, "b", ^k, "corrigé par le capitaine\n", _}

      assert [%{"outcome" => "sent", "kind" => "essai", "target" => "issue/12"} = line] =
               trace(ctx.opts)

      assert line["url"] == "https://tiers.test/issue/12/b"
      assert line["steps"]["a"]["sha"] == k
    end

    test "the sort code keeps J: a corrected head approved is no yes, nothing leaves", ctx do
      rec = opened!(ctx.params, ctx.opts)
      k = push_on_sas!(ctx, rec, "corrigé dans le sas\n")
      review(ctx.agent, rec["sas"], @captain, "APPROVED", k)

      assert :pending = Sas.step(rec, ctx.opts)
      refute_received {:cli, _, _, _}
      assert forge(ctx.agent).deleted == []
    end
  end

  # ── 3. the key ────────────────────────────────────────────────────────────────────────────

  describe "one record per (project, correspondent, sort, target)" do
    test "two sorts on the same target of one project do not overwrite each other", ctx do
      code = opened!(ctx.params, ctx.opts)
      essai = opened!(%{ctx.essai | target: "contrib/x"}, ctx.opts)

      assert forge(ctx.agent).deleted == []
      assert code["sas"] != essai["sas"]

      assert Sas.record_path("fleet/demo", "tiers", "code", "contrib/x", ctx.opts) !=
               Sas.record_path("fleet/demo", "tiers", "essai", "contrib/x", ctx.opts)

      assert record(ctx, "code", "contrib/x")["sas"] == code["sas"]
      assert record(ctx, "essai", "contrib/x")["sas"] == essai["sas"]

      assert Enum.sort(Enum.map(Sas.list_records(ctx.opts), & &1["kind"])) == ["code", "essai"]
      ticks = Sas.tick(ctx.opts) |> Enum.map(&elem(&1, 0)) |> Enum.sort()
      assert ticks == ["fleet/demo contrib/x", "fleet/demo essai contrib/x"]
    end

    test "the same sort and target to two correspondents: two sas, neither overwrites the other; " <>
           "each send goes to its own correspondent",
         ctx do
      autre =
        Map.merge(SasScene.destination(), %{"correspondent" => "autre", "push_repo" => "a/w"})

      bind_other!(ctx.dir, autre)

      tiers = opened!(ctx.params, ctx.opts)
      other = opened!(%{ctx.params | destination: autre}, ctx.opts)

      assert forge(ctx.agent).deleted == []
      assert tiers["sas"] != other["sas"]
      assert {tiers["correspondent"], other["correspondent"]} == {"tiers", "autre"}

      assert Sas.record_path("fleet/demo", "tiers", "code", "contrib/x", ctx.opts) !=
               Sas.record_path("fleet/demo", "autre", "code", "contrib/x", ctx.opts)

      assert record(ctx, "code", "contrib/x")["sas"] == tiers["sas"]

      assert Sas.read_record("fleet/demo", "autre", "code", "contrib/x", ctx.opts)["sas"] ==
               other["sas"]

      # a relaunch towards one replaces its own sas, never the other's
      again = opened!(%{ctx.params | destination: autre}, ctx.opts)
      assert forge(ctx.agent).deleted == [other["sas"]]
      assert record(ctx, "code", "contrib/x")["sas"] == tiers["sas"]

      # the send names its correspondent to the CLI, and the trace and contribute_info say it
      review(ctx.agent, again["sas"], @captain, "APPROVED", ctx.j)
      assert :sent = Sas.step(again, ctx.opts)
      assert_received {:cli, argv, _head, _text}
      assert after_flag(argv, "--correspondant") == "autre"
      assert [%{"outcome" => "sent", "correspondent" => "autre"} = line] = trace(ctx.opts)
      assert line["destination"]["correspondent"] == "autre"

      assert %{"sas" => [%{"correspondent" => "tiers", "state" => "ouvert"}]} =
               Sas.info("fleet/demo", ctx.opts)
    end

    test "a record written before the correspondents is read and shown, never sent; closed, it " <>
           "is refused",
         ctx do
      rec = opened!(ctx.params, ctx.opts)

      # its file name: the (project, branch) one of the first sas
      key =
        :crypto.hash(:sha256, "contrib/x") |> Base.encode16(case: :lower) |> binary_part(0, 16)

      first = Path.join([ctx.dir, ".sas", "fleet__demo@#{key}.json"])
      assert Sas.record_path("fleet/demo", nil, "code", "contrib/x", ctx.opts) == first

      # its content: no correspondent, no sort, no target, no frozen destination, no steps
      old = Map.drop(rec, ["correspondent", "kind", "target", "destination", "steps"])
      File.rm!(Sas.record_path("fleet/demo", "tiers", "code", "contrib/x", ctx.opts))
      File.write!(first, Jason.encode!(old))

      assert [listed] = Sas.list_records(ctx.opts)
      assert listed == old
      assert Sas.read_record("fleet/demo", nil, "code", "contrib/x", ctx.opts) == old

      assert %{"sas" => [%{"kind" => "code", "target" => "contrib/x", "state" => "ouvert"} = v]} =
               Sas.info("fleet/demo", ctx.opts)

      assert v["correspondent"] == nil

      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)

      # the project's correspondent gives its very `dest`: it names none, nothing leaves
      assert {:changed, why} = Sas.destination_holds(old, ctx.opts)
      assert why =~ "aucun correspondant"
      assert :destination_changed = Sas.step(old, ctx.opts)
      refute_received {:cli, _, _, _}

      # kept in its own file, the finding noted there
      kept = Sas.read_record("fleet/demo", nil, "code", "contrib/x", ctx.opts)
      assert kept["destination_error"] =~ "aucun correspondant"
      assert [_] = Sas.list_records(ctx.opts)

      # closed by the captain: refused, and gone
      pull_closed(ctx.agent, rec["sas"])
      assert :refused = Sas.step(kept, later(ctx.opts))
      refute_received {:cli, _, _, _}
      assert Sas.list_records(ctx.opts) == []

      assert [%{"outcome" => "destination_changed"}, %{"outcome" => "refused"} = refused] =
               trace(ctx.opts)

      assert refused["correspondent"] == nil
    end

    test "a relaunch on the same (sort, target) still replaces a sas that holds no yes", ctx do
      first = opened!(ctx.essai, ctx.opts)
      second = opened!(ctx.essai, ctx.opts)

      assert forge(ctx.agent).deleted == [first["sas"]]
      assert record(ctx, "essai", "issue/12")["sas"] == second["sas"]
    end
  end

  # ── 4. the retry resumes ──────────────────────────────────────────────────────────────────

  describe "a send is made of steps, and a retry resumes at the first one not noted" do
    test "a failure between two steps: the first noted before the second ran; the retry runs " <>
           "the second alone",
         ctx do
      rec = opened!(ctx.essai, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      Process.put(:essai_fail, "b")

      assert :failed = Sas.step(rec, ctx.opts)
      assert_received {:step, "a", _, _, []}
      # when `b` ran, `a` was already in the record
      assert_received {:step, "b", _, _, ["a"]}

      failed = record(ctx, "essai", "issue/12")
      assert %{"state" => "failed", "steps" => %{"a" => a}} = failed
      assert a["result"] == "https://tiers.test/issue/12/a"
      assert a["sha"] == ctx.j
      refute Map.has_key?(failed["steps"], "b")

      assert [%{"outcome" => "failed", "steps" => %{"a" => _} = steps}] = trace(ctx.opts)
      refute Map.has_key?(steps, "b")

      Process.delete(:essai_fail)
      assert :sent = Sas.step(failed, later(ctx.opts))
      refute_received {:step, "a", _, _, _}
      assert_received {:step, "b", _, _, ["a"]}

      assert [_, %{"outcome" => "sent", "url" => "https://tiers.test/issue/12/b"} = sent] =
               trace(ctx.opts)

      assert Map.keys(sent["steps"]) == ["a", "b"]
    end

    test "once a step has left, the head is pinned: a push and its approval are no yes", ctx do
      rec = opened!(ctx.essai, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      Process.put(:essai_fail, "b")
      assert :failed = Sas.step(rec, ctx.opts)
      Process.delete(:essai_fail)
      flush_steps()

      k = push_on_sas!(ctx, rec, "autre chose\n")
      review(ctx.agent, rec["sas"], @captain, "APPROVED", k)

      failed = record(ctx, "essai", "issue/12")
      assert :pending = Sas.step(failed, later(ctx.opts))
      refute_received {:step, _, _, _, _}

      assert %{"sas" => [%{"waiting_for" => why}]} = Sas.info("fleet/demo", ctx.opts)
      assert why =~ "dont l'envoi a commencé"
    end

    test "code: the push noted with its result; the retry opens the pull request alone", ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      test_pid = self()

      pr_fails_once = fn argv ->
        if after_flag(argv, "--etape") == "pr" and Process.put(:pr_failed, true) == nil do
          {:ok,
           {"HTTP 502\nlcars: contribute envoyer: la branche contrib/x est POSEE, la PR/MR a echoue\n",
            1}}
        else
          SasScene.sent(argv)
        end
      end

      opts = Keyword.put(ctx.opts, :cli, cli_double(test_pid, pr_fails_once))

      assert :failed = Sas.step(rec, opts)
      assert_received {:cli, push, _, _}
      assert after_flag(push, "--etape") == "poussee"
      assert_received {:cli, pr, _, _}
      assert after_flag(pr, "--etape") == "pr"

      failed = record(ctx, "code", "contrib/x")

      assert failed["steps"]["poussee"]["result"] ==
               "github.com/tiers/widget contrib/x = #{ctx.j}"

      refute Map.has_key?(failed["steps"], "pr")
      assert failed["last_error"] =~ "POSEE"

      assert :sent = Sas.step(failed, later(opts))
      assert_received {:cli, again, head, _}
      assert after_flag(again, "--etape") == "pr"
      assert head == ctx.j
      refute_received {:cli, _, _, _}

      assert [_, %{"outcome" => "sent", "url" => @external, "steps" => steps}] = trace(ctx.opts)
      assert steps["pr"]["result"] == @external
    end

    test "code: a push that does not say J is on the branch is not noted", ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      silent = fn _argv -> {:ok, {"contribute envoyer: quelque chose d'autre\n", 0}} end

      assert :failed = Sas.step(rec, Keyword.put(ctx.opts, :cli, cli_double(self(), silent)))
      assert record(ctx, "code", "contrib/x")["steps"] == %{}
    end
  end

  # ── 5. the trace ──────────────────────────────────────────────────────────────────────────

  describe "one trace line per outcome" do
    test "it carries the sort, the target, the frozen destination, the yes and the steps", ctx do
      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      assert :sent = Sas.step(rec, ctx.opts)

      assert [line] = trace(ctx.opts)

      assert %{
               "outcome" => "sent",
               "kind" => "code",
               "target" => "contrib/x",
               "branch" => "contrib/x",
               "by" => @captain,
               "url" => @external
             } = line

      assert line["destination"] == SasScene.destination()
      assert line["steps"]["poussee"]["result"] == "github.com/tiers/widget contrib/x = #{ctx.j}"
      assert line["steps"]["pr"]["result"] == @external
    end

    test "the lines written before the sorts still read, beside the new ones", ctx do
      path = Sas.trace_path("fleet/demo", ctx.opts)
      File.mkdir_p!(Path.dirname(path))

      old = %{
        "at" => "2026-11-14T10:00:00Z",
        "outcome" => "sent",
        "repo" => "fleet/demo",
        "branch" => "contrib/v",
        "dest" => "github.com/tiers/widget",
        "url" => @external,
        "by" => @captain
      }

      File.write!(path, Jason.encode!(old) <> "\n")

      rec = opened!(ctx.params, ctx.opts)
      review(ctx.agent, rec["sas"], @captain, "APPROVED", ctx.j)
      SasScene.bind!(ctx.dir, "fleet/demo", %{"base" => "develop"})
      assert :destination_changed = Sas.step(rec, ctx.opts)

      assert %{"history" => [first, second]} = Sas.info("fleet/demo", ctx.opts)
      assert %{"state" => "envoyé", "branch" => "contrib/v"} = first
      assert %{"state" => "destination changée", "kind" => "code"} = second
    end
  end

  # ── contribute_info ───────────────────────────────────────────────────────────────────────

  describe "contribute_info shows the sort, the target and the frozen destination" do
    test "of each sas in place", ctx do
      _ = opened!(ctx.params, ctx.opts)
      _ = opened!(ctx.essai, ctx.opts)

      views = Sas.info("fleet/demo", ctx.opts)["sas"] |> Enum.sort_by(& &1["kind"])

      assert [
               %{"kind" => "code", "target" => "contrib/x", "steps" => %{}} = code,
               %{"kind" => "essai", "target" => "issue/12"} = essai
             ] = views

      assert code["destination"] == SasScene.destination()
      assert essai["destination"] == SasScene.destination()
    end
  end

  # ── time 1's door ─────────────────────────────────────────────────────────────────────────

  test "the door reads the frozen destination from the gesture's environment" do
    env = %{
      "LCARS_SAS_REPO" => "fleet/demo",
      "LCARS_SAS_BRANCH" => "contrib/x",
      "LCARS_SAS_DEST" => "github.com/moi/widget",
      "LCARS_SAS_CORRESPONDENT" => "tiers",
      "LCARS_SAS_DEST_FORGE" => "github",
      "LCARS_SAS_DEST_HOST" => "github.com",
      "LCARS_SAS_DEST_UPSTREAM" => "tiers/widget",
      "LCARS_SAS_DEST_PUSH" => "moi/widget",
      "LCARS_SAS_DEST_BASE" => "main",
      "LCARS_SAS_DEST_NAME" => "Ti nicO",
      "LCARS_SAS_DEST_EMAIL" => "nico@example.org"
    }

    assert %{kind: "code", branch: "contrib/x", destination: d} = Sas.params_from_env(env)

    assert d == %{
             "correspondent" => "tiers",
             "host" => "github",
             "dest_host" => "github.com",
             "upstream_repo" => "tiers/widget",
             "push_repo" => "moi/widget",
             "base" => "main",
             "public_name" => "Ti nicO",
             "public_email" => "nico@example.org"
           }
  end

  defp flush_steps do
    receive do
      {:step, "a", _, _, _} -> flush_steps()
      {:step, "b", _, _, _} -> flush_steps()
    after
      0 -> :ok
    end
  end
end
