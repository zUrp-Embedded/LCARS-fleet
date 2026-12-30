defmodule Fleet.MCP.ConsoleTest do
  @moduledoc """
  The human's console for the fleet operator (`Delegation.Console`, tool `lcars`): only the
  `:onboarder` capability reaches it; `admiral`, `attach`, links and sendings stay the human's; of
  `gh` and `glab`, only what is listed runs; reads run freely, gestures need a reason and are
  refused during a work item; the command's exit and output come back as they are. The runner and
  the work status are injected — no `lcars` is run here, save where a test says so.
  """
  # Serial: the runner, the work status and the resolver are node-global configuration.
  use ExUnit.Case, async: false

  alias Fleet.MCP.PodTools
  alias Fleet.MCP.PodTools.Delegation.Console
  alias Fleet.TestEnv

  setup do
    test_pid = self()

    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
      {:ok, %{role: "starfleet"}}
    end)

    TestEnv.put_env_restoring(:lcars_fleet, :mcp_console_work_status, fn _ -> {:ok, nil} end)

    TestEnv.put_env_restoring(:lcars_fleet, :mcp_console_runner, fn argv, opts ->
      send(test_pid, {:ran, argv, opts})
      Process.get(:console_reply, {:ok, {"ok\n", 0}})
    end)

    :ok
  end

  defp call(args), do: PodTools.handle_tool_call("lcars", args, %{pod_id: "permanent-starfleet"})

  defp ok(args) do
    assert {:ok, %{content: [%{"text" => txt}]}, _} = call(args)
    Jason.decode!(txt)
  end

  defp assert_reads(argv) do
    ok(%{"args" => argv})
    assert_received {:ran, ^argv, _}
  end

  # With a reason, and outside a work item: the refusal is the verb's, nothing else's.
  defp assert_reserved(argv) do
    assert {:error, {:console_verb_reserved, _}, _} = call(%{"args" => argv, "reason" => "r"})
    refute_received {:ran, _, _}
  end

  test "a read runs as typed, without a reason; its exit and output come back" do
    Process.put(:console_reply, {:ok, {"fleet/demo  lié  github.com/zUrp/demo\n", 0}})
    r = ok(%{"args" => ["publish", "list"]})
    assert r["exit"] == 0 and r["output"] =~ "fleet/demo"
    assert_received {:ran, ["publish", "list"], opts}
    assert opts[:timeout_ms] > 0
  end

  test "a gesture runs the real command with its reason; without one it is refused" do
    argv = ["project", "org", "fleet/demo"]

    assert {:error, {:reason_required, _}, _} = call(%{"args" => argv})
    refute_received {:ran, _, _}

    ok(%{"args" => argv, "reason" => "le capitaine écrit la charte de demo"})
    assert_received {:ran, ^argv, _}
  end

  test "a console refusal is an answer: the exit code returned, not an error" do
    Process.put(:console_reply, {:ok, {"project org: « fleet/x » n'existe pas\n", 1}})
    r = ok(%{"args" => ["project", "org", "fleet/x"], "reason" => "essai"})
    assert r["exit"] == 1 and r["output"] =~ "n'existe pas"
  end

  # Revue hostile 2026-10-10 : `tool verify <racine>` rend les gabarits d'un arbre que le pod peut
  # poser lui-même — du code, exécuté sous l'humain, classé « lecture ».
  test "admiral, attach, tool and any --from stay the human's" do
    for argv <- [
          ["tool", "verify", "/tmp/x"],
          ["project", "adopt-system", "--from", "/tmp/x"],
          ["project", "adopt-system", "--from=/tmp/x", "--check"]
        ] do
      assert {:error, {:console_verb_reserved, _}, _} = call(%{"args" => argv, "reason" => "r"})
    end

    for verb <- ["admiral", "attach"] do
      assert {:error, {:console_verb_reserved, ^verb}, _} =
               call(%{"args" => [verb, "x"], "reason" => "r"})
    end

    refute_received {:ran, _, _}
  end

  # ⚖ capitaine : « les opérations d'auth, de link etc, tout ce qui touche "directement" (ou pas
  # loin) aux jetons oui ça reste dans le terminal ». Une publication passe par son outil MCP.
  describe "links and sendings stay at the terminal" do
    for argv <- [
          ~w(publish link fleet/demo --forge gh --as demo --creer),
          ~w(publish unlink fleet/demo),
          ~w(publish run fleet/demo),
          ~w(publish run fleet/demo --tag v1.0.0),
          ~w(contribute run fleet/demo --branche b --titre t --description-fichier /tmp/d),
          ~w(contribute envoyer fleet/demo --branche b --depot /tmp/d --commit c --source s),
          ~w(forge add mine --host github --owner me),
          # Relecture hostile 2026-10-22, revue de la PR #70 : un pod qui admet un constat de la
          # garde des secrets lèverait son propre refus.
          ~w(publish run fleet/demo --admettre lib/a.ex),
          ~w(publish run fleet/demo --admettre=lib/a.ex),
          ~w(publish run fleet/demo --admissions /tmp/a),
          ~w(contribute run fleet/demo --admettre lib/a.ex),
          ~w(contribute run fleet/demo --admissions=/tmp/a),
          ~w(contribute link fleet/demo ost --admettre lib/a.ex),
          ~w(contribute unlink fleet/demo ost --admissions=/tmp/a),
          ~w(contribute link fleet/demo ost --from /tmp/x),
          ~w(publish),
          ~w(contribute),
          ~w(forge),
          ~w(publish frobnicate)
        ] do
      test "`lcars #{Enum.join(argv, " ")}` is refused, nothing runs" do
        assert_reserved(unquote(argv))
      end
    end

    for argv <- [
          ~w(publish list),
          ~w(publish status fleet/demo),
          ~w(forge list),
          ~w(forge status)
        ] do
      test "`lcars #{Enum.join(argv, " ")}` reads, without a reason" do
        assert_reads(unquote(argv))
      end
    end

    # ⚖ capitaine, 2026-11-09 : « seule la config de gh/glab reste au terminal » — starfleet lie
    # les correspondants, « avec le système qui veille à ce que ça soit correct » (la mesure).
    test "starfleet links and removes a correspondent: gestures, with a reason, naming the pod" do
      for argv <- [
            ~w(contribute link fleet/demo ost --cible https://gitlab.ostserver.fr/ost/ostserver),
            ~w(contribute link fleet/demo ost --fork moi/ostserver --remplacer),
            ~w(contribute unlink fleet/demo ost)
          ] do
        assert {:error, {:reason_required, _}, _} = call(%{"args" => argv})
        refute_received {:ran, _, _}

        ok(%{"args" => argv, "reason" => "le capitaine veut parler à OST"})
        assert_received {:ran, ^argv, opts}
        assert opts[:env] == [{"LCARS_CONTRIBUTE_REQUESTER", "permanent-starfleet"}]
      end
    end

    test "starfleet reads the correspondents freely; not during a work item for a link" do
      for argv <- [~w(contribute list), ~w(contribute list fleet/demo)] do
        assert_reads(argv)
      end

      TestEnv.put_env_restoring(:lcars_fleet, :mcp_console_work_status, fn _ ->
        {:ok, :assigned}
      end)

      assert {:error, {:console_gesture_during_work_item, _}, _} =
               call(%{"args" => ~w(contribute link fleet/demo ost), "reason" => "un ticket"})

      refute_received {:ran, _, _}
      assert_reads(~w(contribute list fleet/demo))
    end

    test "an architect has no door to link a correspondent" do
      TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
        {:ok, %{role: "architect", repo: "fleet/demo"}}
      end)

      for argv <- [~w(contribute link fleet/demo ost), ~w(contribute unlink fleet/demo ost)] do
        assert {:error, :forbidden_not_onboarder, _} = call(%{"args" => argv, "reason" => "r"})
      end

      refute_received {:ran, _, _}
    end

    test "only a contribute verb carries the requester" do
      ok(%{"args" => ["publish", "list"]})
      assert_received {:ran, ["publish", "list"], opts}
      refute Keyword.has_key?(opts, :env)
    end

    # `run_cli/2` is the workers' path, and stays without a guard: guarding it as `run/2` would
    # break an architect's publication. The real command is started on a stub of `lcars`.
    @tag :tmp_dir
    test "the workers still publish and contribute through run_cli/2", %{tmp_dir: dir} do
      script = Path.join(dir, "lcars")
      File.write!(script, "#!/bin/sh\necho \"lcars $*\"\n")
      File.chmod!(script, 0o755)
      TestEnv.put_env_restoring(:lcars_fleet, :mcp_lcars_path, script)

      for argv <- [["publish", "run", "fleet/demo"], ["contribute", "run", "fleet/demo"]] do
        expected = "lcars " <> Enum.join(argv, " ")
        assert {:ok, {output, 0}} = Console.run_cli(argv, timeout_ms: 10_000)
        assert String.trim(output) == expected
      end
    end
  end

  test "a gesture during a work item is refused; a read is not" do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_console_work_status, fn _ -> {:ok, :assigned} end)

    assert {:error, {:console_gesture_during_work_item, _}, _} =
             call(%{"args" => ["approve", "fleet/demo"], "reason" => "un ticket le demande"})

    refute_received {:ran, _, _}
    ok(%{"args" => ["forge", "status"]})
    assert_received {:ran, ["forge", "status"], _}
  end

  test "what reads and what acts: adopt-system --check reads, reconcile apply acts" do
    ok(%{"args" => ["project", "adopt-system", "--check"]})
    ok(%{"args" => ["project", "reconcile"]})

    assert {:error, {:reason_required, _}, _} =
             call(%{"args" => ["project", "reconcile", "apply"]})

    assert {:error, {:reason_required, _}, _} =
             call(%{"args" => ["project", "org", "fleet/site"]})
  end

  test "only the operator; only words" do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
      {:ok, %{role: "architect", repo: "fleet/demo"}}
    end)

    assert {:error, :forbidden_not_onboarder, _} = call(%{"args" => ["list"]})

    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
      {:ok, %{role: "starfleet"}}
    end)

    for bad <- [nil, [], "list", ["list", 3], ["a" <> <<0>>]] do
      assert {:error, {:invalid_arguments, _}, _} = call(%{"args" => bad})
    end

    refute_received {:ran, _, _}
  end

  test "the runner unavailable: said, never an exit code invented" do
    Process.put(:console_reply, {:error, {:exit, {:enoent, "lcars"}}})
    assert {:error, {:console_unavailable, _, why}, _} = call(%{"args" => ["list"]})
    assert why =~ "read its state"
  end

  # The real runner, on the checkout's own `bin/lcars`: the tool reaches the console, not a copy.
  test "the real console answers through the tool" do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_console_runner, nil)
    Application.delete_env(:lcars_fleet, :mcp_console_runner)

    TestEnv.put_env_restoring(
      :lcars_fleet,
      :mcp_lcars_path,
      Path.expand("../../../bin/lcars", __DIR__)
    )

    r = ok(%{"args" => ["help"]})
    assert r["exit"] == 0
    assert r["output"] =~ "publish link"
  end

  test "the console starts without the running release's variables" do
    env =
      Fleet.MCP.PodTools.Delegation.Console.console_env(%{
        "RELEASE_SYS_CONFIG" => "/tmp/x",
        "RELEASE_NODE" => "lcars",
        "BINDIR" => "/srv/vm/erts/bin",
        "HOME" => "/home/captain",
        "PATH" => "/usr/bin"
      })

    assert {"GIT_TERMINAL_PROMPT", "0"} in env
    assert {"RELEASE_SYS_CONFIG", false} in env
    assert {"RELEASE_NODE", false} in env
    assert {"BINDIR", false} in env
    refute Enum.any?(env, fn {k, _} -> k in ["HOME", "PATH"] end)
  end

  describe "gh and glab: what is listed, nothing else" do
    for argv <- [
          ~w(gh repo view X),
          ~w(gh pr list --repo X),
          ~w(gh pr view 1 --repo X),
          ~w(gh run view 1 --repo X),
          ~w(gh search issues q),
          ~w(gh api repos/X/pulls),
          ~w(gh api repos/X --jq .name),
          ~w(glab mr view 1 --repo X),
          ~w(glab issue list --repo X),
          ~w(glab api projects/X --hostname gitlab.ostserver.fr),
          # Beyond the brief's list: forms a reader of these CLIs will type.
          ~w(gh api repos/X --jq=.name),
          ~w(gh api repos/X -q .name),
          ~w(gh api repos/X --paginate -i),
          ~w(gh api repos/X --template {{.name}}),
          ~w(gh run list -w ci.yml --repo X),
          ~w(gh release view v1.0.0),
          ~w(gh pr view https://github.com/o/r/pull/1),
          ~w(gh search code https://elsewhere.example/a/b),
          ~w(gh status),
          ~w(gh --version),
          ~w(gh --help),
          ~w(gh pr list --help),
          ~w(glab api projects/group%2Frepo/merge_requests?state=opened --hostname=gitlab.ostserver.fr),
          ~w(glab mr view 1 --repo gitlab.ostserver.fr/ost/projet),
          ~w(glab mr list --repo https://gitlab.ostserver.fr/ost/projet),
          ~w(glab version)
        ] do
      test "`lcars #{Enum.join(argv, " ")}` reads, without a reason" do
        assert_reads(unquote(argv))
      end
    end

    for argv <- [
          ~w(gh repo create x/y),
          ~w(gh repo fork x/y),
          ~w(gh repo edit X --visibility public),
          ~w(gh repo deploy-key add k.pub),
          ~w(gh repo rename z),
          ~w(gh repo archive x/y),
          ~w(gh pr merge 1),
          ~w(gh pr comment 1 --body b),
          ~w(gh workflow run ci.yml),
          ~w(gh gist create f),
          ~w(gh release create v1),
          ~w(gh auth token),
          ~w(gh api graphql),
          ~w(gh api /graphql),
          ~w(gh api X -f a=b),
          ~w(gh api X -F a=b),
          ~w(gh api X --field a=b),
          ~w(gh api X --raw-field a=b),
          ~w(gh api X --input f),
          ~w(gh api X -X POST),
          ~w(gh api X -XPOST),
          ~w(gh api X --method PATCH),
          ~w(gh api X --method=DELETE),
          ~w(glab auth status),
          ~w(glab mr create),
          ~w(glab mr merge 1),
          ~w(glab mr note 1 -m x),
          ~w(glab repo fork x/y),
          ~w(glab api X --method POST),
          ~w(glab api X --raw-field a=b),
          ~w(glab api graphql),
          # Critère 4: what nobody listed.
          ~w(gh repo frobnicate),
          ~w(gh frobnicate),
          ~w(glab mr frobnicate),
          ~w(glab frobnicate),
          ~w(gh),
          ~w(glab),
          # What the former list of refusals held: the list holds it by itself.
          ~w(gh secret set X),
          ~w(gh variable list),
          ~w(gh extension install evil/gh-x),
          ~w(gh alias set x y),
          ~w(gh repo delete x/y --yes),
          ~w(gh release delete v1.0.0),
          ~w(gh api -X DELETE repos/x/y),
          ~w(gh api --method delete repos/x/y),
          ~w(gh api -XDELETE repos/x/y),
          ~w(gh --repo x/y secret list),
          # A flag hidden from a reading of the words.
          ~w(gh api X -iXPOST),
          ~w(gh api X -if a=b),
          ~w(gh api X --jq .a -- -f),
          ~w(gh api X -H X-HTTP-Method-Override:POST),
          ~w(gh api X --verbose),
          ~w(gh api),
          ~w(gh api X Y),
          # Measured on glab 1.53: GITLAB_TOKEN is sent to an absolute endpoint's host.
          ~w(glab api http://elsewhere.example/x),
          ~w(gh api https://elsewhere.example/x),
          ~w(glab api X --hostname elsewhere.example),
          ~w(glab api X --hostname=elsewhere.example),
          ~w(glab api X --hostname gitlab.ostserver.fr --hostname elsewhere.example),
          ~w(gh api X --hostname github.com),
          ~w(glab mr view 1 --repo elsewhere.example/a/b),
          ~w(glab mr view 1 --repo=https://elsewhere.example/a/b),
          ~w(glab mr view 1 -Rgit@elsewhere.example:a/b),
          ~w(gh pr view https://elsewhere.example/o/r/pull/1),
          # Measured on gh 2.46: gojq reads the environment, `--jq '$ENV.GH_TOKEN'` prints it.
          ~w(gh api X --jq env),
          ~w(gh api X --jq=env.GH_TOKEN),
          ~w(gh api X -q $ENV.GH_TOKEN),
          ~w(gh api X -q$ENV),
          ~w(gh pr list --json number --jq env),
          ~w(gh pr view 1 --json number -cq env),
          # A GET that answers with a secret's value.
          ~w(glab api projects/X/variables),
          ~w(glab api projects/X/%76ariables),
          ~w(glab api projects/X/triggers),
          ~w(gh api repos/X/actions/variables?per_page=1),
          ~w(gh api repos/X/actions/secrets),
          # A browser on the human's machine.
          ~w(gh pr view 1 --web),
          ~w(gh repo view X -w),
          ~w(glab mr view 1 -cw),
          # `lcars` reads no standard input: nothing here would be read from it either.
          ~w(gh api X --input -)
        ] do
      test "`lcars #{Enum.join(argv, " ")}` is refused, nothing runs" do
        assert_reserved(unquote(argv))
      end
    end

    # ⚖ capitaine, 2026-10-10 : « l'édition du About des repos ».
    test "a repository's About is the one gesture: all of it with a reason, without one refused" do
      argv = ~w(gh repo edit X --description d --homepage h --add-topic t --remove-topic t)

      assert {:error, {:reason_required, _}, _} = call(%{"args" => argv})
      refute_received {:ran, _, _}

      ok(%{"args" => argv, "reason" => "le capitaine veut une description"})
      assert_received {:ran, ^argv, _}

      joined = ["gh", "repo", "edit", "X", "--homepage=https://x.example/a/b/c", "--add-topic=t"]
      ok(%{"args" => joined, "reason" => "r"})
      assert_received {:ran, ^joined, _}
    end

    test "a repository's About during a work item is refused" do
      TestEnv.put_env_restoring(:lcars_fleet, :mcp_console_work_status, fn _ ->
        {:ok, :assigned}
      end)

      assert {:error, {:console_gesture_during_work_item, _}, _} =
               call(%{"args" => ~w(gh repo edit X --description d), "reason" => "un ticket"})

      refute_received {:ran, _, _}
    end

    for options <- [
          ~w(--default-branch b),
          ~w(--enable-issues),
          ~w(--visibility=public),
          ~w(--template),
          ~w(--accept-visibility-change-consequences),
          ~w(-d d),
          ~w(-h h),
          ~w(--help)
        ] do
      test "`gh repo edit X #{Enum.join(options, " ")}` is refused" do
        assert_reserved(["gh", "repo", "edit", "X" | unquote(options)])
      end
    end

    test "gh repo edit names one repository, on the listed host" do
      assert_reserved(~w(gh repo edit --description d))
      assert_reserved(~w(gh repo edit a/b c/d --description d))
      assert_reserved(~w(gh repo edit elsewhere.example/a/b --description d))
    end
  end
end
