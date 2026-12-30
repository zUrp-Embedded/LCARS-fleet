defmodule Fleet.MCP.ProjectContributeSasWiringTest do
  @moduledoc """
  What `project_contribute_sas_test.exs` injects, here left to the runtime:

    * the account: without `opts[:forge]`, the sas is held by the architect's account, its
      ordinary role token resolved by `Client.as_role/2`; never the master token of the forge
      configuration, never another role's;
    * time 2: `Fleet.MCP.SasWarden`, the process that runs `Sas.tick/1` with no one's gesture,
      sends J on the captain's yes, on demand and on its own timer.

  Serial: the forge configuration (`:pilot_forge`) and the role-token directory are global.
  """
  use ExUnit.Case, async: false

  alias Fleet.MCP.PodTools.ProjectContribute.Sas
  alias Fleet.MCP.SasWarden
  alias Fleet.Test.SasScene
  alias Fleet.TestEnv

  @moduletag :tmp_dir

  @master "tok-master"
  @architect "tok-architect"

  setup %{tmp_dir: tmp} do
    agent = start_supervised!({Agent, fn -> SasScene.forge_state(Path.join(tmp, "forge")) end})
    scene = SasScene.scene!(tmp, self())

    # The forge's own configuration carries a token of its own: the one a call falls back to
    # when no role identity replaces it.
    TestEnv.put_env_restoring(:lcars_fleet, :pilot_forge,
      base_url: "http://fake.test",
      token: @master,
      req_options: [plug: {SasScene.Gitea, agent}]
    )

    tokens = Path.join(tmp, "role-tokens")
    TestEnv.put_env_restoring(:lcars_fleet, :credentials_role_tokens_dir, tokens)
    TestEnv.put_role_token!("architect", @architect <> "\n")

    # Other accounts the sas could wrongly borrow, each with its own token on disk.
    for role <- ["engineer", "chief", "gatekeeper"],
        do: TestEnv.put_role_token!(role, "tok-" <> role)

    %{agent: agent, scene: scene}
  end

  defp forge(agent), do: Agent.get(agent, & &1)

  # A warden of its own per test, on the scene's seams: the application's is off in test.
  defp start_warden(ctx, interval_ms) do
    name = :"sas_warden_#{System.unique_integer([:positive])}"
    opts = [name: name, interval_ms: interval_ms, sas_opts: ctx.scene.base_opts]
    start_supervised!(Supervisor.child_spec({SasWarden, opts}, id: name))
    name
  end

  describe "open/2 without opts[:forge]: the account is the architect's, by its role" do
    test "every call on the forge carries the architect's role token, none other", ctx do
      assert {:ok, rec} = Sas.open(ctx.scene.params, ctx.scene.base_opts)
      calls = forge(ctx.agent).calls

      # the sas was really made: created, Actions off, the pull request
      assert Enum.any?(calls, &match?({"POST", "/api/v1/orgs/lcars-sas/repos", _}, &1))
      assert Enum.any?(calls, &match?({"POST", "/api/v1/repos/" <> _, _}, &1))
      assert rec["pr"] == 1

      auths = calls |> Enum.map(fn {_m, _p, auth} -> auth end) |> Enum.uniq()
      assert auths == ["token " <> @architect]
      refute ("token " <> @master) in auths

      membership = ~r{/(members|collaborators)(/|$)}
      refute Enum.any?(calls, fn {_m, path, _a} -> path =~ membership end)
    end

    test "time 2 reads the sas with the same account", ctx do
      assert {:ok, rec} = Sas.open(ctx.scene.params, ctx.scene.base_opts)
      Agent.update(ctx.agent, fn s -> %{s | calls: []} end)

      assert :pending = Sas.step(rec, ctx.scene.base_opts)
      calls = forge(ctx.agent).calls
      assert calls != []
      assert Enum.all?(calls, fn {_m, _p, auth} -> auth == "token " <> @architect end)
    end

    test "no architect token: nothing is created, and nothing falls back to another", ctx do
      TestEnv.delete_role_token!("architect")

      assert {:error, why} = Sas.open(ctx.scene.params, ctx.scene.base_opts)
      assert why =~ "jeton de l'architecte"
      assert forge(ctx.agent).calls == []
    end
  end

  describe "SasWarden: time 2 runs without anyone's gesture" do
    test "check_now: no yes, nothing leaves; on the captain's yes, J is sent", ctx do
      assert {:ok, rec} = Sas.open(ctx.scene.params, ctx.scene.base_opts)
      warden = start_warden(ctx, 3_600_000)

      assert [{"fleet/demo contrib/x", :pending}] = SasWarden.check_now(warden)
      refute_received {:cli, _, _, _}

      SasScene.review(ctx.agent, rec["sas"], SasScene.captain(), "APPROVED", ctx.scene.j)

      assert [{"fleet/demo contrib/x", :sent}] = SasWarden.check_now(warden)
      assert_received {:cli, ["contribute", "envoyer" | _], head, _text}
      assert head == ctx.scene.j
      assert forge(ctx.agent).deleted == [rec["sas"]]
      assert Sas.list_records(ctx.scene.base_opts) == []
    end

    test "its own timer sends the approved sas, with no call to check_now", ctx do
      assert {:ok, rec} = Sas.open(ctx.scene.params, ctx.scene.base_opts)
      SasScene.review(ctx.agent, rec["sas"], SasScene.captain(), "APPROVED", ctx.scene.j)
      warden = start_warden(ctx, 50)

      assert_receive {:cli, ["contribute", "envoyer" | _], head, _text}, 5_000
      assert head == ctx.scene.j
      # one call per step: the push, then the pull request
      assert_receive {:cli, ["contribute", "envoyer" | _], ^head, _text}, 5_000
      assert_receive {:emitted, :"project_contribute.done", %{"url" => url}}, 5_000
      assert url == SasScene.external()

      # a call waits for the pass in flight: once it answers, that pass is over, and it was the
      # only send — the sas is gone, nothing is left to send twice
      assert SasWarden.check_now(warden) == []
      assert forge(ctx.agent).deleted == [rec["sas"]]
      refute_received {:cli, _, _, _}
    end
  end
end
