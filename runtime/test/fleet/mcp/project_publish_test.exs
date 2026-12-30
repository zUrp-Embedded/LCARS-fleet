defmodule Fleet.MCP.ProjectPublishTest do
  @moduledoc """
  The tool's gates (an architect its own project; starfleet does not publish, it reads any), the
  worker running the ONE publication gesture (`lcars publish run`, doubled by `:mcp_lcars_path`) and
  reporting its outcome on the bus and in `publish_info`. The gesture itself is witnessed in
  test/bin/lcars_publish_run.bats.
  """
  use ExUnit.Case, async: false

  alias Fleet.EventRouter.Bus
  alias Fleet.MCP.PodTools
  alias Fleet.MCP.PodTools.ProjectPublish
  alias Fleet.TestEnv

  defp call(args, state), do: PodTools.handle_tool_call("project_publish", args, state)

  defp publish_dir, do: Path.join([System.user_home!(), ".lcars", "publish"])

  defp last_path(repo),
    do: Path.join([publish_dir(), ".last", ProjectPublish.binding_key(repo) <> ".json"])

  # A binding under the REAL home (`user_home!/0` is frozen at VM start): a unique slug, removed after.
  defp bind!(repo, json) do
    File.mkdir_p!(publish_dir())
    path = Path.join(publish_dir(), ProjectPublish.binding_key(repo) <> ".json")
    File.write!(path, json)
    on_exit(fn -> Enum.each([path, last_path(repo)], &File.rm/1) end)
    path
  end

  defp unique(prefix), do: "fleet/#{prefix}-#{System.unique_integer([:positive])}"

  # The gesture, doubled: it records its argv and answers with `out` and `code`.
  defp cli_double(out, code) do
    dir = Path.join(System.tmp_dir!(), "lcars-publish-cli-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    argv = Path.join(dir, "argv")
    script = Path.join(dir, "lcars")

    File.write!(script, """
    #!/usr/bin/env bash
    printf '%s\\n' "$@" > #{argv}
    printf '%s|%s\\n' "${RELEASE_LCARS_WITNESS:-absent}" "${GIT_TERMINAL_PROMPT:-unset}" > #{argv}.env
    printf '%s\\n' #{Enum.map_join(String.split(out, "\n"), " ", &shell_quote/1)}
    exit #{code}
    """)

    File.chmod!(script, 0o755)
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_lcars_path, script)
    on_exit(fn -> File.rm_rf(dir) end)
    argv
  end

  defp shell_quote(s), do: "'" <> String.replace(s, "'", ~S('\'')) <> "'"

  defp as_role(role, repo) do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
      {:ok, %{role: role, repo: repo}}
    end)
  end

  @identified ~s("publish_name":"Lord","publish_email":"lord@zurp.example")

  describe "the worker: ONE gesture, `lcars publish run <repo>`, without a tag" do
    test "a publication reports the commit's url — done on the bus, kept for publish_info" do
      repo = unique("pub")

      bind!(
        repo,
        ~s({"host":"github","dest_host":"github.com","dest_repo":"zurp/w","base":"main",#{@identified}})
      )

      argv =
        cli_double(
          "publish run: github.com/zurp/w main -> https://github.com/zurp/w/commit/abc123",
          0
        )

      :ok = Bus.subscribe()
      # a variable of the running release: the CLI's own release evals must not read it
      System.put_env("RELEASE_LCARS_WITNESS", "du-daemon")
      on_exit(fn -> System.delete_env("RELEASE_LCARS_WITNESS") end)
      assert :ok = ProjectPublish.run(repo, "pod-req")

      # the human's own door, the project alone: never a tag, never an option
      assert File.read!(argv) == "publish\nrun\n#{repo}\n"
      # started as the console starts it: without the release's variables, no prompt
      assert File.read!(argv <> ".env") == "absent|0\n"

      assert_receive %Fleet.Event{
                       type: :"project_publish.done",
                       payload: %{
                         "repo" => ^repo,
                         "url" => "https://github.com/zurp/w/commit/abc123",
                         "requester_pod_id" => "pod-req"
                       }
                     },
                     2_000

      assert %{
               "last" => %{
                 "outcome" => "done",
                 "url" => "https://github.com/zurp/w/commit/abc123"
               }
             } =
               ProjectPublish.info(repo)
    end

    test "nothing to publish is a success without url" do
      repo = unique("rien")

      bind!(
        repo,
        ~s({"host":"github","dest_host":"github.com","dest_repo":"zurp/r","base":"main",#{@identified}})
      )

      cli_double("publish run: rien a publier — la tete publique porte deja l'arbre de x", 0)
      :ok = Bus.subscribe()
      assert :ok = ProjectPublish.run(repo)

      assert_receive %Fleet.Event{
                       type: :"project_publish.done",
                       payload: %{"repo" => ^repo, "url" => ""}
                     },
                     2_000
    end

    test "a refusal of the gesture is a failure carrying the end of its output — kept, 0600" do
      repo = unique("refus")

      bind!(
        repo,
        ~s({"host":"github","dest_host":"github.com","dest_repo":"zurp/f","base":"main",#{@identified}})
      )

      cli_double(
        "REFUS\tlib/a.ex\tgithub_token\t3\tghp_A1…\n" <>
          "lcars: publish run: la garde REFUSE (constats ci-dessus) — rien n'est publie",
        1
      )

      :ok = Bus.subscribe()
      assert :ok = ProjectPublish.run(repo, "pod-req")

      assert_receive %Fleet.Event{
                       type: :"project_publish.failed",
                       payload: %{
                         "repo" => ^repo,
                         "reason" => "publish_exit",
                         "reason_detail" => detail
                       }
                     },
                     2_000

      # the cause on the last line, and what was judged above it: the findings travel with it
      assert detail =~ "la garde REFUSE"
      assert detail =~ "lib/a.ex"

      assert %{"last" => %{"outcome" => "failed", "reason" => "publish_exit"}} =
               ProjectPublish.info(repo)

      refute Map.has_key?(ProjectPublish.info(repo)["last"], "requester_pod_id")
      assert {:ok, %File.Stat{mode: mode}} = File.stat(last_path(repo))
      assert Bitwise.band(mode, 0o777) == 0o600
    end
  end

  # Beta, 2026-10-03 : starfleet relancait une publication a l'aveugle — le resultat ne lui arrivait
  # que par un evenement lossy, et rien ne lui disait comment le projet etait lie.
  describe "info/1 — the binding and the LAST outcome" do
    test "an unlinked project says so, with no outcome" do
      repo = unique("jamais")
      assert %{"repo" => ^repo, "linked" => false, "last" => nil} = ProjectPublish.info(repo)
    end

    test "a binding written in the days of two rails: its `mode` is no longer a field of it" do
      repo = unique("ancien")

      bind!(
        repo,
        ~s({"host":"github","dest_host":"github.com","dest_repo":"zurp/a","base":"main","mode":"jalon","signe":true,#{@identified}})
      )

      assert %{"linked" => true, "binding" => binding} = ProjectPublish.info(repo)

      assert %{"dest_repo" => "zurp/a", "signe" => true, "publish_email" => "lord@zurp.example"} =
               binding

      refute Map.has_key?(binding, "mode")
    end
  end

  describe "check_publishable/1 — refused before anything is queued" do
    test "a binding WITHOUT public identity (an agent wrote it) cannot publish" do
      repo = unique("sansid")

      bind!(
        repo,
        ~s({"host":"github","dest_host":"github.com","dest_repo":"zurp/s","base":"main"})
      )

      assert {:error, {:binding_without_identity, _}} = ProjectPublish.check_publishable(repo)
    end

    test "an absent binding is left to the gesture, which names it" do
      assert :ok = ProjectPublish.check_publishable(unique("absent"))
    end
  end

  # ⚖ capitaine, 2026-10-22 : « je publie rien, je paye des agents pour ça » — une version est un
  # geste d'agent.
  describe "a VERSION: tag and title, checked before queueing, one argv element each" do
    test "the tag and its title travel to the gesture — a title that looks like a flag stays a title" do
      repo = unique("version")

      bind!(
        repo,
        ~s({"host":"github","dest_host":"github.com","dest_repo":"zurp/v","base":"main",#{@identified}})
      )

      argv =
        cli_double(
          "publish run: release v1.2.0 -> https://github.com/zurp/v/releases/tag/v1.2.0",
          0
        )

      :ok = Bus.subscribe()

      assert :ok =
               ProjectPublish.run(repo, "pod-req", %{"tag" => "v1.2.0", "title" => "--admettre x"})

      assert File.read!(argv) == "publish\nrun\n#{repo}\n--tag\nv1.2.0\n--titre\n--admettre x\n"

      assert_receive %Fleet.Event{
                       type: :"project_publish.done",
                       payload: %{"url" => "https://github.com/zurp/v/releases/tag/v1.2.0"}
                     },
                     2_000
    end

    test "version/1: a tag git and the gesture accept, a one-line title, nothing else" do
      assert {:ok, %{}} = ProjectPublish.version(%{"full_name" => "fleet/x"})
      assert {:ok, %{"tag" => "v1.0.0"}} = ProjectPublish.version(%{"tag" => "v1.0.0"})

      assert {:ok, %{"tag" => "1.0", "title" => "Première"}} =
               ProjectPublish.version(%{"tag" => "1.0", "title" => "Première"})

      for bad <- ["-rm", "--admettre", "v1..0", "v1.lock", "v 1", "", "v1."] do
        assert {:error, {:invalid_tag, _}} = ProjectPublish.version(%{"tag" => bad}), bad
      end

      assert {:error, {:invalid_tag, _}} = ProjectPublish.version(%{"tag" => 1})

      assert {:error, {:invalid_title, _}} =
               ProjectPublish.version(%{"tag" => "v1", "title" => "a\nb"})

      assert {:error, {:invalid_title, _}} = ProjectPublish.version(%{"title" => "sans tag"})
    end

    test "the tool refuses a bad version before anything is queued" do
      as_role("architect", "fleet/demo")

      assert {:error, {:invalid_tag, "-x"}, _} = call(%{"tag" => "-x"}, %{pod_id: "pod-arch"})
    end
  end

  describe "destination_elsewhere?/3 — a destination receives from one project" do
    test "another binding toward it (case ignored) or an unreadable one counts; one's own does not" do
      n = System.unique_integer([:positive])
      repo = "fleet/mine-#{n}"

      bind!(
        repo,
        ~s({"host":"github","dest_host":"github.com","dest_repo":"zurp/dest#{n}","base":"main"})
      )

      refute ProjectPublish.destination_elsewhere?(repo, "github.com", "zurp/dest#{n}")

      bind!(
        "fleet/other-#{n}",
        ~s({"host":"github","dest_host":"github.com","dest_repo":"zurp/Dest#{n}"})
      )

      assert ProjectPublish.destination_elsewhere?(repo, "GitHub.com", "zurp/dest#{n}")
    end
  end

  describe "the door: who publishes what" do
    test "an ARCHITECT on its own project: queued, and the outcome on the bus" do
      own = unique("queued")

      bind!(
        own,
        ~s({"host":"github","dest_host":"github.com","dest_repo":"zurp/q","base":"main",#{@identified}})
      )

      as_role("architect", own)
      argv = cli_double("publish run: #{own} -> https://github.com/zurp/q/commit/abc", 0)
      :ok = Bus.subscribe()

      assert {:ok, %{content: [%{"text" => text}]}, _} = call(%{}, %{pod_id: "pod-arch"})
      assert %{"status" => "queued", "repo" => ^own} = Jason.decode!(text)

      assert_receive %Fleet.Event{
                       type: :"project_publish.done",
                       payload: %{"requester_pod_id" => "pod-arch"}
                     },
                     5_000

      assert File.exists?(argv)
    end

    test "an ARCHITECT publishes its own project; naming another one is refused, never swapped" do
      own = unique("own")

      bind!(
        own,
        ~s({"host":"github","dest_host":"github.com","dest_repo":"zurp/o","base":"main"})
      )

      as_role("architect", own)

      # the bound project's binding is the one judged (no identity: refused before queueing)
      assert {:error, {:binding_without_identity, key}, _} = call(%{}, %{pod_id: "pod-arch"})
      assert key == ProjectPublish.binding_key(own)

      assert {:error, {:binding_without_identity, ^key}, _} =
               call(%{"full_name" => own}, %{pod_id: "pod-arch"})

      assert {:error, {:not_your_project, "fleet/someone-else"}, _} =
               call(%{"full_name" => "fleet/someone-else"}, %{pod_id: "pod-arch"})

      assert {:ok, %{content: [%{"text" => text}]}, _} =
               PodTools.handle_tool_call("publish_info", %{}, %{pod_id: "pod-arch"})

      assert %{"repo" => ^own, "linked" => true} = Jason.decode!(text)

      assert {:error, {:not_your_project, _}, _} =
               PodTools.handle_tool_call("publish_info", %{"full_name" => "fleet/x"}, %{
                 pod_id: "pod-arch"
               })
    end

    test "an architect with no bound project, or a role that is neither, is refused" do
      as_role("architect", nil)
      assert {:error, :repo_unbound, _} = call(%{}, %{pod_id: "pod-arch"})

      as_role("engineer", "fleet/demo")

      assert {:error, :forbidden_not_architect, _} =
               call(%{"full_name" => "fleet/demo"}, %{pod_id: "pod-eng"})
    end

    # A project it could publish: a refusal for any lesser reason would pass here and prove nothing.
    test "STARFLEET does not publish: refused, nothing queued, the gesture never runs" do
      repo = unique("sfnopub")

      bind!(
        repo,
        ~s({"host":"github","dest_host":"github.com","dest_repo":"zurp/n","base":"main",#{@identified}})
      )

      as_role("starfleet", nil)
      argv = cli_double("publish run: #{repo} -> https://github.com/zurp/n/commit/abc", 0)
      :ok = Bus.subscribe()

      for args <- [%{"full_name" => repo}, %{"full_name" => repo, "tag" => "v1.0.0"}, %{}] do
        assert {:error, :forbidden_not_architect, _} = call(args, %{pod_id: "pod-sf"})
      end

      refute_receive %Fleet.Event{type: :"project_publish.started"}, 200
      refute_receive %Fleet.Event{type: :"project_publish.done"}, 50
      refute File.exists?(argv)
    end

    test "STARFLEET keeps publish_info on any project, and has to name it" do
      repo = unique("sfread")

      bind!(
        repo,
        ~s({"host":"github","dest_host":"github.com","dest_repo":"zurp/r","base":"main",#{@identified}})
      )

      as_role("starfleet", nil)

      assert {:ok, %{content: [%{"text" => text}]}, _} =
               PodTools.handle_tool_call("publish_info", %{"full_name" => repo}, %{
                 pod_id: "pod-sf"
               })

      assert %{"repo" => ^repo, "linked" => true} = Jason.decode!(text)

      assert {:error, :invalid_arguments, _} =
               PodTools.handle_tool_call("publish_info", %{}, %{pod_id: "pod-sf"})
    end

    test "no pod_id -> the gate refuses before any work" do
      assert {:error, :pod_id_required, _} = call(%{"full_name" => "fleet/demo"}, %{})
    end
  end

  describe "binding_key/1 — org-qualified, homonyms do not collide (defect #2)" do
    test "owner/name -> owner__name, and two orgs of the same name stay apart" do
      assert ProjectPublish.binding_key("fleet/demo") == "fleet__demo"

      assert ProjectPublish.binding_key("fleet/demo") !=
               ProjectPublish.binding_key("archives/demo")
    end
  end
end
