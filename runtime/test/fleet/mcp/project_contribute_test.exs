defmodule Fleet.MCP.ProjectContributeTest do
  @moduledoc """
  The tools' door (an architect contributes and reads its own project, never another; starfleet
  reads any project and does not contribute), the correspondent a send goes to (the only one, or the
  one named; none, several unnamed, an unknown one refused),
  the worker running the ONE gesture (`lcars contribute run`, doubled by `:mcp_lcars_path`) with the
  description in a temporary file, and its outcome on the bus and in `contribute_info`. The gesture
  itself is witnessed in test/bin/lcars_contribute.bats.
  """
  use ExUnit.Case, async: false

  alias Fleet.EventRouter.Bus
  alias Fleet.EventRouter.Catalog
  alias Fleet.MCP.PodTools
  alias Fleet.MCP.PodTools.ProjectContribute
  alias Fleet.TestEnv

  # The gesture's own end is the sas's pull request: nothing has left for the third party yet.
  @url "https://forge.lcars.test/lcars-sas/fleet--demo-0a1b2c3d/pulls/1"
  @success "contribute run: sas de la branche ma-branche -> #{@url}"

  defp call(args, state), do: PodTools.handle_tool_call("project_contribute", args, state)
  defp read_info(args, state), do: PodTools.handle_tool_call("contribute_info", args, state)

  defp valid_args(extra \\ %{}) do
    Map.merge(
      %{
        "branch" => "ma-branche",
        "title" => "Corrige le port",
        "description" => "Le **corps**.\n"
      },
      extra
    )
  end

  defp request(extra \\ %{}) do
    {:ok, request} = ProjectContribute.request(valid_args(extra))
    request
  end

  defp contribute_dir, do: Path.join([System.user_home!(), ".lcars", "contribute"])
  defp unique(prefix), do: "fleet/#{prefix}-#{System.unique_integer([:positive])}"

  # A correspondent under the REAL home (`user_home!/0` is frozen at VM start), as `lcars contribute
  # link` writes it: a unique project slug, removed after. `fields["name"]` names it (`ost`).
  defp bind!(repo, fields \\ %{}) do
    project = Path.join(contribute_dir(), String.replace(repo, "/", "__"))
    File.mkdir_p!(project)
    name = Map.get(fields, "name", "ost")
    path = Path.join(project, name <> ".json")

    binding =
      Map.merge(
        %{
          "name" => name,
          "forge" => "ost",
          "host" => "gitlab",
          "dest_host" => "gitlab.example",
          "upstream_repo" => "ost/server",
          "push_repo" => "ost/server",
          "base" => "main",
          "public_name" => "Lord",
          "public_email" => "lord@zurp.example",
          "identity_source" => "le compte connecte",
          "linked_by" => "permanent-starfleet",
          "linked_at" => "2026-11-18T10:00:00Z",
          "measure" => %{
            "at" => "2026-11-18T10:00:00Z",
            "target" => %{"forge" => "gitlab", "repo" => "ost/server", "access_level" => 30}
          },
          "capabilities" => %{
            "push" => "yes",
            "comment_issue" => "yes",
            "fork_create" => "unknown"
          }
        },
        fields
      )

    File.write!(path, Jason.encode!(binding))

    on_exit(fn ->
      File.rm_rf(project)
      File.rm(ProjectContribute.last_path(repo))
    end)

    repo
  end

  # The gesture, doubled: it records its argv and what it finds at --description-fichier, waits for
  # `go` when asked to, and answers with `out` and `code`.
  defp cli_double(out, code, opts \\ []) do
    dir = Path.join(System.tmp_dir!(), "cli-double-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    script = Path.join(dir, "lcars")
    wait = if opts[:hold], do: ~s(until [[ -e "#{dir}/go" ]]; do sleep 0.05; done), else: ""

    File.write!(script, """
    #!/usr/bin/env bash
    printf '%s\\n' "$@" > #{dir}/argv
    printf '%s|%s\\n' "${RELEASE_LCARS_WITNESS:-absent}" "${GIT_TERMINAL_PROMPT:-unset}" > #{dir}/env
    printf '%s\\n' "${LCARS_CONTRIBUTE_REQUESTER:-unset}" > #{dir}/requester
    while [[ $# -gt 0 ]]; do
      if [[ "$1" == --description-fichier || "$1" == --texte-fichier ]]; then
        printf '%s' "$2" > #{dir}/path
        cp "$2" #{dir}/text
        stat -c %a "$2" > #{dir}/mode
        stat -c %a "$(dirname "$2")" > #{dir}/dir_mode
      fi
      shift
    done
    #{wait}
    cat #{dir}/out
    exit #{code}
    """)

    File.write!(Path.join(dir, "out"), out <> "\n")
    File.chmod!(script, 0o755)
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_lcars_path, script)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp as_role(role, repo) do
    TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
      {:ok, %{role: role, repo: repo}}
    end)
  end

  # The worker runs off the call: its argv file appears when the gesture started.
  defp wait_for(path, tries \\ 100) do
    cond do
      File.exists?(path) -> :ok
      tries == 0 -> flunk("#{path} never appeared")
      true -> wait_for_later(path, tries)
    end
  end

  defp wait_for_later(path, tries) do
    Process.sleep(50)
    wait_for(path, tries - 1)
  end

  defp comment(args, state), do: PodTools.handle_tool_call("project_comment", args, state)

  defp comment_args(extra \\ %{}),
    do: Map.merge(%{"on" => "issue", "number" => 277, "text" => "Les **mesures**.\n"}, extra)

  defp description_dirs, do: Path.wildcard(Path.join(System.tmp_dir!(), "lcars-contribute-*"))

  defp series(args, state), do: PodTools.handle_tool_call("project_series", args, state)

  @b String.duplicate("b", 40)

  defp series_args(extra \\ %{}) do
    Map.merge(
      %{
        "bundle" => "amont/258/serie.bundle",
        "base" => @b,
        "place" => "designated",
        "branch" => "258-capteur",
        "title" => "Capteur (#258)",
        "description" => "Le **capteur**.\n"
      },
      extra
    )
  end

  describe "the door: an architect contributes its own project, starfleet reads any" do
    # Omitted or named and equal to its own: the same request, the same queue, the same sas.
    test "an ARCHITECT contributes its own project, by default and by name" do
      own = bind!(unique("own"))
      as_role("architect", own)
      dir = cli_double(@success, 0)
      :ok = Bus.subscribe()

      for args <- [valid_args(), valid_args(%{"full_name" => own})] do
        File.rm(Path.join(dir, "argv"))

        assert {:ok, %{content: [%{"text" => text}]}, _} = call(args, %{pod_id: "pod-arch"})

        assert %{
                 "status" => "queued",
                 "repo" => ^own,
                 "branch" => "ma-branche",
                 "dry_run" => false
               } = Jason.decode!(text)

        assert_receive %Fleet.Event{
                         type: :"project_contribute.sas",
                         payload: %{
                           "repo" => ^own,
                           "url" => @url,
                           "requester_pod_id" => "pod-arch"
                         }
                       },
                       5_000

        # the project's only correspondent, named to the gesture
        assert ["contribute", "run", ^own, "--correspondant", "ost" | _] =
                 dir |> Path.join("argv") |> File.read!() |> String.split("\n", trim: true)
      end

      assert {:ok, %{content: [%{"text" => essai}]}, _} =
               call(valid_args(%{"dry_run" => true}), %{pod_id: "pod-arch"})

      assert %{"status" => "queued", "repo" => ^own, "dry_run" => true} = Jason.decode!(essai)

      assert_receive %Fleet.Event{
                       type: :"project_contribute.essai",
                       payload: %{"repo" => ^own, "requester_pod_id" => "pod-arch"}
                     },
                     5_000
    end

    # The wire validates the declared schema before any dispatch: the omitted project must pass it.
    test "the declared schema lets an architect omit the project" do
      %{input_schema: schema} = PodTools.get_tools()["project_contribute"]
      resolved = ExJsonSchema.Schema.resolve(schema)

      assert :ok = ExJsonSchema.Validator.validate(resolved, valid_args())
      assert :ok = ExJsonSchema.Validator.validate(resolved, valid_args(%{"dry_run" => true}))
      assert Enum.sort(schema["required"]) == ["branch", "description", "title"]
    end

    # Another LINKED project: the refusal is the door's, not a missing binding's.
    test "an architect naming ANOTHER project is refused, nothing queued" do
      own = bind!(unique("own"))
      other = bind!(unique("autre"))
      as_role("architect", own)
      dir = cli_double(@success, 0)
      :ok = Bus.subscribe()

      for args <- [
            valid_args(%{"full_name" => other}),
            valid_args(%{"full_name" => other, "dry_run" => true}),
            valid_args(%{"full_name" => "../x"})
          ] do
        assert {:error, {:not_your_project, _}, _} = call(args, %{pod_id: "pod-arch"})
      end

      refute_receive %Fleet.Event{type: :"project_contribute.sas"}, 200
      refute_receive %Fleet.Event{type: :"project_contribute.essai"}, 50
      refute File.exists?(Path.join(dir, "argv"))
    end

    test "an architect reads its own project, by default and by name; another is refused" do
      own = bind!(unique("own"))
      as_role("architect", own)

      assert {:ok, %{content: [%{"text" => named}]}, _} =
               read_info(%{"full_name" => own}, %{pod_id: "pod-arch"})

      assert %{"repo" => ^own} = Jason.decode!(named)

      assert {:ok, %{content: [%{"text" => info}]}, _} = read_info(%{}, %{pod_id: "pod-arch"})
      assert %{"repo" => ^own, "linked" => true} = Jason.decode!(info)

      assert {:error, {:not_your_project, _}, _} =
               read_info(%{"full_name" => "fleet/autre"}, %{pod_id: "pod-arch"})
    end

    # Any LINKED project, named or not: a lesser refusal would prove nothing.
    test "STARFLEET does not contribute, any project, and reads any project" do
      repo = bind!(unique("sf"))
      as_role("starfleet", nil)
      dir = cli_double(@success, 0)
      :ok = Bus.subscribe()

      for args <- [
            valid_args(%{"full_name" => repo}),
            valid_args(%{"full_name" => repo, "dry_run" => true}),
            valid_args()
          ] do
        assert {:error, :forbidden_not_architect, _} = call(args, %{pod_id: "pod-sf"})
      end

      refute_receive %Fleet.Event{type: :"project_contribute.sas"}, 200
      refute File.exists?(Path.join(dir, "argv"))

      assert {:ok, %{content: [%{"text" => info}]}, _} =
               read_info(%{"full_name" => repo}, %{pod_id: "pod-sf"})

      assert %{"repo" => ^repo, "linked" => true} = Jason.decode!(info)
      assert {:error, :invalid_arguments, _} = read_info(%{}, %{pod_id: "pod-sf"})
    end

    test "another role, an architect without project, no pod: refused" do
      as_role("engineer", "fleet/demo")

      assert {:error, :forbidden_not_architect, _} =
               call(valid_args(%{"full_name" => "fleet/demo"}), %{pod_id: "pod-eng"})

      assert {:error, :forbidden_not_architect, _} =
               read_info(%{"full_name" => "fleet/demo"}, %{pod_id: "pod-eng"})

      as_role("architect", nil)
      assert {:error, :repo_unbound, _} = call(valid_args(), %{pod_id: "pod-arch"})
      assert {:error, :repo_unbound, _} = read_info(%{}, %{pod_id: "pod-arch"})

      assert {:error, :pod_id_required, _} = call(valid_args(%{"full_name" => "fleet/x"}), %{})
    end
  end

  describe "refused before anything is queued" do
    test "a project without correspondent, naming starfleet's gesture; the CLI never runs" do
      repo = unique("nonlie")
      as_role("architect", repo)
      dir = cli_double(@success, 0)

      assert {:error, {:not_linked, why}, _} = call(valid_args(), %{pod_id: "pod-arch"})

      assert why =~ "lcars contribute link #{repo}"
      assert why =~ "starfleet"

      assert {:error, {:not_linked, _}, _} =
               call(valid_args(%{"correspondent" => "ost"}), %{pod_id: "pod-arch"})

      refute File.exists?(Path.join(dir, "argv"))
    end

    test "several correspondents: the one named goes; none named, or an unknown one, is refused " <>
           "and lists them; the CLI never runs for those" do
      repo = bind!(unique("plusieurs"))
      _ = bind!(repo, %{"name" => "ailleurs", "upstream_repo" => "autre/projet"})
      as_role("architect", repo)
      dir = cli_double(@success, 0)
      state = %{pod_id: "pod-arch"}

      assert {:error, {:correspondent_required, why}, _} = call(valid_args(), state)
      assert why =~ "2 correspondents (ailleurs, ost)"

      assert {:error, {:unknown_correspondent, why}, _} =
               call(valid_args(%{"correspondent" => "inconnu"}), state)

      assert why =~ "ailleurs, ost"
      refute File.exists?(Path.join(dir, "argv"))

      assert {:ok, %{content: [%{"text" => text}]}, _} =
               call(valid_args(%{"correspondent" => "ailleurs"}), state)

      assert %{"status" => "queued", "correspondent" => "ailleurs"} = Jason.decode!(text)
      wait_for(Path.join(dir, "argv"))

      assert ["contribute", "run", ^repo, "--correspondant", "ailleurs" | _] =
               dir |> Path.join("argv") |> File.read!() |> String.split("\n", trim: true)
    end

    test "arguments the gesture could not take" do
      repo = bind!(unique("args"))
      as_role("architect", repo)
      state = %{pod_id: "pod-arch"}
      with_repo = fn extra -> valid_args(Map.put(extra, "full_name", repo)) end

      for bad <- ["--admettre", "-x", "a b", "a\nb", "", 7, nil] do
        assert {:error, {:invalid_branch, _}, _} = call(with_repo.(%{"branch" => bad}), state),
               inspect(bad)
      end

      for bad <- ["a\nb", "", "   ", String.duplicate("x", 201), 7] do
        assert {:error, {:invalid_title, _}, _} = call(with_repo.(%{"title" => bad}), state),
               inspect(bad)
      end

      for bad <- ["", " \n ", String.duplicate("x", 64_001), 7] do
        assert {:error, {:invalid_description, _}, _} =
                 call(with_repo.(%{"description" => bad}), state),
               String.slice(inspect(bad), 0, 20)
      end

      # A flag that reads as true must not become a real contribution.
      for bad <- ["true", "false", 1, nil] do
        assert {:error, {:invalid_dry_run, _}, _} = call(with_repo.(%{"dry_run" => bad}), state),
               inspect(bad)
      end

      # A name the CLI takes as a path or a flag, or no name at all.
      for bad <- ["../ost", "Ost", "--essai", "", "a b", 7, String.duplicate("o", 33)] do
        assert {:error, {:invalid_correspondent, _}, _} =
                 call(with_repo.(%{"correspondent" => bad}), state),
               inspect(bad)
      end
    end
  end

  describe "the worker: ONE gesture, `lcars contribute run`" do
    test "the argv, the description out of it, the file gone after a success" do
      repo = bind!(unique("argv"))
      dir = cli_double(@success, 0)
      before = description_dirs()
      :ok = Bus.subscribe()

      # a variable of the running release: the CLI's own release evals must not read it
      System.put_env("RELEASE_LCARS_WITNESS", "du-daemon")
      on_exit(fn -> System.delete_env("RELEASE_LCARS_WITNESS") end)

      assert :ok = ProjectContribute.run(repo, "pod-req", request())

      file = File.read!(Path.join(dir, "path"))

      assert File.read!(Path.join(dir, "argv")) ==
               "contribute\nrun\n#{repo}\n--branche\nma-branche\n--titre\nCorrige le port\n" <>
                 "--description-fichier\n#{file}\n"

      assert File.read!(Path.join(dir, "env")) == "absent|0\n"
      assert File.read!(Path.join(dir, "text")) == "Le **corps**.\n"
      assert File.read!(Path.join(dir, "mode")) == "600\n"
      assert File.read!(Path.join(dir, "dir_mode")) == "700\n"

      refute File.exists?(file)
      assert description_dirs() == before

      assert_receive %Fleet.Event{
                       type: :"project_contribute.sas",
                       payload: %{
                         "repo" => ^repo,
                         "url" => @url,
                         "branch" => "ma-branche",
                         "requester_pod_id" => "pod-req"
                       }
                     },
                     2_000

      # the sas keeps who asked: its send, later, reports to the same pod
      assert File.read!(Path.join(dir, "requester")) == "pod-req\n"

      assert %{"outcome" => "sas", "url" => @url, "at" => _} =
               ProjectContribute.info(repo)["last"]
    end

    test "a dry run adds --essai and reports the output, with its files and set-aside paths" do
      repo = bind!(unique("essai"))

      out =
        "contribute run: écarté (reste chez nous) : .lcars.json\n" <>
          "commit abc\nAuthor: Lord\n\n    Corrige -> https://ailleurs.example/x\n\n" <>
          " lib/a.ex | 2 +-\n 1 file changed\n" <>
          "contribute run: ESSAI — le commit abc est construit, RIEN n'a été poussé ni créé."

      dir = cli_double(out, 0)
      :ok = Bus.subscribe()

      assert :ok = ProjectContribute.run(repo, "pod-req", request(%{"dry_run" => true}))

      assert File.read!(Path.join(dir, "argv")) =~ ~r/--description-fichier\n[^\n]+\n--essai\n\z/
      refute File.exists?(File.read!(Path.join(dir, "path")))

      assert_receive %Fleet.Event{
                       type: :"project_contribute.essai",
                       payload: %{"output" => output, "requester_pod_id" => "pod-req"} = payload
                     },
                     2_000

      assert output =~ ".lcars.json"
      assert output =~ "lib/a.ex"
      assert output =~ "\n"
      refute Map.has_key?(payload, "url")

      assert %{"outcome" => "essai", "output" => ^output} = ProjectContribute.info(repo)["last"]
    end

    test "a dry run's long output is bounded, keeps both ends and says it was cut" do
      repo = bind!(unique("borne"))
      milieu = String.duplicate("é long milieu de sortie\n", 2_000)

      cli_double("contribute run: écarté (reste chez nous) : DEBUT\n#{milieu}FIN du stat", 0)
      :ok = Bus.subscribe()

      assert :ok = ProjectContribute.run(repo, "pod-req", request(%{"dry_run" => true}))

      assert_receive %Fleet.Event{
                       type: :"project_contribute.essai",
                       payload: %{"output" => output}
                     },
                     2_000

      assert byte_size(output) < 12_200
      assert output =~ "DEBUT"
      assert output =~ "FIN du stat"
      assert output =~ "sortie tronquée"
      assert String.valid?(output)
      assert %{"outcome" => "essai"} = ProjectContribute.info(repo)["last"]
    end

    test "only the LAST line gives the url: nothing to contribute is a success without one" do
      repo = bind!(unique("rien"))

      cli_double(
        "contribute run: écarté (reste chez nous) : x -> https://ailleurs.example/piege\n" <>
          "contribute run: rien a contribuer — aucun changement du projet à envoyer",
        0
      )

      :ok = Bus.subscribe()
      assert :ok = ProjectContribute.run(repo, "pod-req", request())

      assert_receive %Fleet.Event{
                       type: :"project_contribute.done",
                       payload: %{"url" => "", "detail" => detail}
                     },
                     2_000

      assert detail =~ "rien a contribuer"
    end

    test "a refusal of the secret scan: a failure with its findings, the cause first, the file gone" do
      repo = bind!(unique("garde"))

      dir =
        cli_double(
          "REFUS\tlib/a.ex\tgithub_token\t3\tghp_A1…\n" <>
            "lcars: contribute run: la garde REFUSE (constats ci-dessus) — rien n'est poussé",
          1
        )

      :ok = Bus.subscribe()
      assert :ok = ProjectContribute.run(repo, "pod-req", request())

      refute File.exists?(File.read!(Path.join(dir, "path")))

      assert_receive %Fleet.Event{
                       type: :"project_contribute.failed",
                       payload: %{
                         "repo" => ^repo,
                         "reason" => "contribute_exit",
                         "reason_detail" => detail,
                         "requester_pod_id" => "pod-req"
                       }
                     },
                     2_000

      assert String.starts_with?(detail, "contribute run: la garde REFUSE")
      assert detail =~ "lib/a.ex"

      last = ProjectContribute.info(repo)["last"]
      assert %{"outcome" => "failed", "reason" => "contribute_exit"} = last
      refute Map.has_key?(last, "requester_pod_id")

      {:ok, %File.Stat{mode: mode}} = File.stat(ProjectContribute.last_path(repo))
      assert Bitwise.band(mode, 0o777) == 0o600
    end

    test "an output without a `contribute run:` line still travels whole" do
      repo = bind!(unique("sansligne"))
      cli_double("lcars: HOME absent", 1)
      :ok = Bus.subscribe()
      assert :ok = ProjectContribute.run(repo, "pod-req", request())

      assert_receive %Fleet.Event{
                       type: :"project_contribute.failed",
                       payload: %{"reason_detail" => "lcars: HOME absent"}
                     },
                     2_000
    end

    test "a CLI that cannot start is a failure, and leaves no file behind" do
      repo = bind!(unique("absent"))
      TestEnv.put_env_restoring(:lcars_fleet, :mcp_lcars_path, "/nonexistent/lcars")
      before = description_dirs()
      :ok = Bus.subscribe()

      assert :ok = ProjectContribute.run(repo, "pod-req", request())

      assert_receive %Fleet.Event{
                       type: :"project_contribute.failed",
                       payload: %{"reason" => "exit"}
                     },
                     2_000

      assert description_dirs() == before
    end

    test "bytes that are not UTF-8 do not lose the outcome" do
      repo = bind!(unique("octets"))
      cli_double("contribute run: ESSAI " <> <<0xFF, 0xFE>> <> " fin", 0)
      :ok = Bus.subscribe()

      assert :ok = ProjectContribute.run(repo, "pod-req", request(%{"dry_run" => true}))

      assert_receive %Fleet.Event{
                       type: :"project_contribute.essai",
                       payload: %{"output" => output}
                     },
                     2_000

      assert String.valid?(output)
      assert %{"outcome" => "essai"} = ProjectContribute.info(repo)["last"]
    end
  end

  describe "asynchronous: the tool answers before the gesture ends" do
    test "queued at once, the outcome on the bus once the gesture is over" do
      repo = bind!(unique("async"))
      as_role("architect", repo)
      dir = cli_double(@success, 0, hold: true)
      :ok = Bus.subscribe()

      assert {:ok, %{content: [%{"text" => text}]}, _} =
               call(valid_args(%{"full_name" => repo, "dry_run" => false}), %{pod_id: "pod-arch"})

      assert %{
               "status" => "queued",
               "repo" => ^repo,
               "branch" => "ma-branche",
               "dry_run" => false
             } =
               Jason.decode!(text)

      # the gesture is still held: nothing has been reported yet
      refute_receive %Fleet.Event{type: :"project_contribute.sas"}, 100

      File.write!(Path.join(dir, "go"), "")

      assert_receive %Fleet.Event{
                       type: :"project_contribute.sas",
                       payload: %{"url" => @url, "requester_pod_id" => "pod-arch"}
                     },
                     5_000
    end
  end

  describe "no admission from a pod" do
    test "the tool declares no way to it, and the wire refuses the arguments" do
      %{input_schema: schema} = PodTools.get_tools()["project_contribute"]

      assert Enum.sort(Map.keys(schema["properties"])) ==
               ["branch", "correspondent", "description", "dry_run", "full_name", "title"]

      resolved = ExJsonSchema.Schema.resolve(schema)
      named = valid_args(%{"full_name" => "fleet/x"})
      assert :ok = ExJsonSchema.Validator.validate(resolved, named)

      for extra <- [%{"admettre" => "lib/a.ex"}, %{"admissions" => "/tmp/f"}] do
        assert {:error, _} = ExJsonSchema.Validator.validate(resolved, Map.merge(named, extra))
      end
    end

    test "arguments that name it never reach the gesture; a title that looks like a flag stays a title" do
      repo = bind!(unique("admission"))
      dir = cli_double(@success, 0)

      {:ok, request} =
        ProjectContribute.request(
          valid_args(%{
            "title" => "--admettre lib/a.ex",
            "admettre" => "lib/a.ex",
            "admissions" => "/tmp/f"
          })
        )

      assert Enum.sort(Map.keys(request)) ==
               ["branch", "correspondent", "description", "dry_run", "title"]

      assert :ok = ProjectContribute.run(repo, "pod-req", request)

      argv = dir |> Path.join("argv") |> File.read!() |> String.split("\n", trim: true)

      assert ["--titre", "--admettre lib/a.ex"] ==
               Enum.slice(argv, Enum.find_index(argv, &(&1 == "--titre")), 2)

      refute "--admettre" in argv
      refute "--admissions" in argv
    end
  end

  describe "contribute_info" do
    test "an unlinked project says so, with no outcome" do
      repo = unique("jamais")
      assert %{"repo" => ^repo, "linked" => false, "last" => nil} = ProjectContribute.info(repo)
    end

    test "each correspondent: forge, target, base, identity, capabilities with the date of the " <>
           "measure, who linked it and when; no fork when it pushes to the target" do
      repo = bind!(unique("sansfork"))
      _ = bind!(repo, %{"name" => "ailleurs", "upstream_repo" => "autre/projet"})

      assert %{
               "linked" => true,
               "last" => nil,
               "correspondents" => [ailleurs, ost]
             } = ProjectContribute.info(repo)

      assert %{"name" => "ailleurs", "target" => "autre/projet"} = ailleurs

      assert %{
               "name" => "ost",
               "forge" => "ost",
               "host" => "gitlab",
               "dest_host" => "gitlab.example",
               "target" => "ost/server",
               "push_repo" => "ost/server",
               "fork" => nil,
               "base" => "main",
               "public_name" => "Lord",
               "public_email" => "lord@zurp.example",
               "capabilities" => %{"push" => "yes", "fork_create" => "unknown"},
               "measured_at" => "2026-11-18T10:00:00Z",
               "measure" => %{"target" => %{"access_level" => 30}},
               "linked_by" => "permanent-starfleet",
               "linked_at" => "2026-11-18T10:00:00Z"
             } = ost
    end

    test "the fork when it pushes elsewhere; the same name in another case is no fork" do
      fork = bind!(unique("fork"), %{"push_repo" => "zurp/server"})
      assert %{"correspondents" => [%{"fork" => "zurp/server"}]} = ProjectContribute.info(fork)

      casse = bind!(unique("casse"), %{"push_repo" => "OST/Server"})
      assert %{"correspondents" => [%{"fork" => nil}]} = ProjectContribute.info(casse)
    end

    test "an unreadable correspondent is said, never skipped" do
      repo = unique("illisible")
      project = Path.join(contribute_dir(), String.replace(repo, "/", "__"))
      File.mkdir_p!(project)
      File.write!(Path.join(project, "ost.json"), "{pas du json")
      on_exit(fn -> File.rm_rf(project) end)

      assert %{
               "linked" => true,
               "correspondents" => [%{"name" => "ost", "error" => "unreadable"}]
             } =
               ProjectContribute.info(repo)
    end
  end

  describe "project_comment: the architect comments on a correspondent's issue or PR/MR" do
    test "what a call asks for is checked before anything is queued" do
      assert {:ok, request} =
               ProjectContribute.comment_request(comment_args(%{"attachments" => "amont/m/"}))

      assert request == %{
               "kind" => "comment",
               "target" => "issue/277",
               "on" => "issue",
               "number" => 277,
               "text" => "Les **mesures**.\n",
               "attachments" => "amont/m",
               "dry_run" => false,
               "correspondent" => nil
             }

      assert {:ok, %{"target" => "pr/12", "attachments" => nil}} =
               ProjectContribute.comment_request(comment_args(%{"on" => "pr", "number" => 12}))

      for {bad, why} <- [
            {%{"on" => "mr"}, :invalid_on},
            {%{"on" => nil}, :invalid_on},
            {%{"number" => 0}, :invalid_number},
            {%{"number" => "277"}, :invalid_number},
            {%{"number" => 1.5}, :invalid_number},
            {%{"text" => "  \n"}, :invalid_text},
            {%{"text" => String.duplicate("a", 64_001)}, :invalid_text},
            {%{"attachments" => "../dehors"}, :invalid_attachments},
            {%{"attachments" => "/etc"}, :invalid_attachments},
            {%{"attachments" => "a//b"}, :invalid_attachments},
            {%{"attachments" => "a\nb"}, :invalid_attachments},
            {%{"attachments" => ""}, :invalid_attachments},
            {%{"dry_run" => "true"}, :invalid_dry_run},
            {%{"correspondent" => "Ost"}, :invalid_correspondent}
          ] do
        assert {:error, {^why, _}} = ProjectContribute.comment_request(comment_args(bad)),
               inspect(bad)
      end
    end

    test "the architect's door queues `contribute commenter` for its own project: the text in a " <>
           "private file, the target, the attachments, the dry run; the sas reported" do
      own = bind!(unique("commente"))
      as_role("architect", own)
      out = "contribute commenter: sas du commentaire issue/277 -> #{@url}"
      dir = cli_double(out, 0)
      :ok = Bus.subscribe()

      args = comment_args(%{"attachments" => "amont/mesures", "correspondent" => "ost"})
      assert {:ok, %{content: [%{"text" => text}]}, _} = comment(args, %{pod_id: "pod-arch"})

      assert %{
               "status" => "queued",
               "repo" => ^own,
               "correspondent" => "ost",
               "target" => "issue/277",
               "dry_run" => false
             } = Jason.decode!(text)

      assert_receive %Fleet.Event{
                       type: :"project_contribute.sas",
                       payload: %{
                         "repo" => ^own,
                         "url" => @url,
                         "kind" => "comment",
                         "target" => "issue/277",
                         "requester_pod_id" => "pod-arch"
                       }
                     },
                     5_000

      argv = dir |> Path.join("argv") |> File.read!() |> String.split("\n", trim: true)
      file = File.read!(Path.join(dir, "path"))

      assert argv ==
               ["contribute", "commenter", own, "--correspondant", "ost"] ++
                 ["--sur", "issue", "--numero", "277", "--texte-fichier", file] ++
                 ["--pieces", "amont/mesures"]

      assert File.read!(Path.join(dir, "text")) == "Les **mesures**.\n"
      assert File.read!(Path.join(dir, "mode")) == "600\n"
      refute File.exists?(file)

      assert %{"outcome" => "sas", "kind" => "comment", "target" => "issue/277"} =
               ProjectContribute.info(own)["last"]

      # the dry run: --essai, no attachments named, the project's only correspondent
      File.rm(Path.join(dir, "argv"))

      cli_double(
        "contribute commenter: ESSAI — RIEN n'a été créé : ni sas, ni rien chez le tiers.",
        0
      )

      assert {:ok, %{content: [%{"text" => essai}]}, _} =
               comment(comment_args(%{"on" => "pr", "number" => 9, "dry_run" => true}), %{
                 pod_id: "pod-arch"
               })

      assert %{"dry_run" => true, "target" => "pr/9", "correspondent" => "ost"} =
               Jason.decode!(essai)

      assert_receive %Fleet.Event{
                       type: :"project_contribute.essai",
                       payload: %{"output" => output, "kind" => "comment"}
                     },
                     5_000

      assert output =~ "RIEN n'a été créé"
    end

    test "the door refuses another project, another role, a bad request, an unknown " <>
           "correspondent: nothing queued" do
      own = bind!(unique("commente"))
      other = bind!(unique("autre"))
      dir = cli_double("x", 0)

      as_role("architect", own)

      assert {:error, {:not_your_project, _}, _} =
               comment(comment_args(%{"full_name" => other}), %{pod_id: "pod-arch"})

      assert {:error, {:invalid_number, _}, _} =
               comment(comment_args(%{"number" => -1}), %{pod_id: "pod-arch"})

      assert {:error, {:unknown_correspondent, _}, _} =
               comment(comment_args(%{"correspondent" => "inconnu"}), %{pod_id: "pod-arch"})

      as_role("starfleet", nil)

      assert {:error, :forbidden_not_architect, _} =
               comment(comment_args(), %{pod_id: "pod-sf"})

      refute File.exists?(Path.join(dir, "argv"))
    end

    test "the declared schema: on, number and text required, the project omitted" do
      %{input_schema: schema} = PodTools.get_tools()["project_comment"]
      resolved = ExJsonSchema.Schema.resolve(schema)

      assert :ok = ExJsonSchema.Validator.validate(resolved, comment_args())

      assert :ok =
               ExJsonSchema.Validator.validate(
                 resolved,
                 comment_args(%{"attachments" => "amont/m", "dry_run" => true})
               )

      assert {:error, _} =
               ExJsonSchema.Validator.validate(resolved, comment_args(%{"on" => "mr"}))

      assert Enum.sort(schema["required"]) == ["number", "on", "text"]
      assert PodTools.tool_effect("project_comment") == :mutation
    end
  end

  describe "project_series: the architect sends a series of commits to a correspondent" do
    test "what a call asks for is checked before anything is queued; its place in the CLI's " <>
           "words" do
      assert {:ok, request} = ProjectContribute.series_request(series_args())

      assert request == %{
               "kind" => "series",
               "target" => "258-capteur",
               "branch" => "258-capteur",
               "bundle" => "amont/258/serie.bundle",
               "base" => @b,
               "place" => "designee",
               "title" => "Capteur (#258)",
               "description" => "Le **capteur**.\n",
               "dry_run" => false,
               "correspondent" => nil
             }

      for {place, said} <- [{"new", "neuve"}, {"fork", "fork"}] do
        assert {:ok, %{"place" => ^said}} =
                 ProjectContribute.series_request(series_args(%{"place" => place}))
      end

      for {bad, why} <- [
            {%{"bundle" => "../dehors.bundle"}, :invalid_bundle},
            {%{"bundle" => "/etc/x.bundle"}, :invalid_bundle},
            {%{"bundle" => nil}, :invalid_bundle},
            {%{"base" => "abc123"}, :invalid_base},
            {%{"base" => String.duplicate("B", 40)}, :invalid_base},
            {%{"base" => nil}, :invalid_base},
            {%{"place" => "designee"}, :invalid_place},
            {%{"place" => nil}, :invalid_place},
            {%{"branch" => "-x"}, :invalid_branch},
            {%{"branch" => "a b"}, :invalid_branch},
            {%{"title" => "deux\nlignes"}, :invalid_title},
            {%{"description" => " "}, :invalid_description},
            {%{"dry_run" => "true"}, :invalid_dry_run},
            {%{"correspondent" => "Ost"}, :invalid_correspondent}
          ] do
        assert {:error, {^why, _}} = ProjectContribute.series_request(series_args(bad)),
               inspect(bad)
      end
    end

    test "the door queues `contribute serie` for the architect's own project; the sas " <>
           "reported" do
      own = bind!(unique("serie"))
      as_role("architect", own)
      out = "contribute serie: sas de la série 258-capteur -> #{@url}"
      dir = cli_double(out, 0)
      :ok = Bus.subscribe()

      args = series_args(%{"place" => "fork", "correspondent" => "ost"})
      assert {:ok, %{content: [%{"text" => text}]}, _} = series(args, %{pod_id: "pod-arch"})

      assert %{
               "status" => "queued",
               "repo" => ^own,
               "correspondent" => "ost",
               "target" => "258-capteur",
               "branch" => "258-capteur",
               "place" => "fork",
               "dry_run" => false
             } = Jason.decode!(text)

      assert_receive %Fleet.Event{
                       type: :"project_contribute.sas",
                       payload: %{
                         "repo" => ^own,
                         "url" => @url,
                         "kind" => "series",
                         "target" => "258-capteur",
                         "requester_pod_id" => "pod-arch"
                       }
                     },
                     5_000

      argv = dir |> Path.join("argv") |> File.read!() |> String.split("\n", trim: true)
      file = File.read!(Path.join(dir, "path"))

      assert argv ==
               ["contribute", "serie", own, "--correspondant", "ost"] ++
                 ["--lot", "amont/258/serie.bundle", "--base", @b] ++
                 ["--place", "fork", "--branche", "258-capteur"] ++
                 ["--titre", "Capteur (#258)", "--description-fichier", file]

      assert File.read!(Path.join(dir, "text")) == "Le **capteur**.\n"
      assert File.read!(Path.join(dir, "mode")) == "600\n"
      refute File.exists?(file)

      assert %{"outcome" => "sas", "kind" => "series", "target" => "258-capteur"} =
               ProjectContribute.info(own)["last"]

      # the dry run: --essai, the project's only correspondent
      File.rm(Path.join(dir, "argv"))
      dir = cli_double("contribute serie: ESSAI — RIEN n'a été créé : ni sas, ni rien.", 0)

      assert {:ok, %{content: [%{"text" => essai}]}, _} =
               series(series_args(%{"dry_run" => true}), %{pod_id: "pod-arch"})

      assert %{"dry_run" => true, "place" => "designee", "correspondent" => "ost"} =
               Jason.decode!(essai)

      assert_receive %Fleet.Event{
                       type: :"project_contribute.essai",
                       payload: %{"output" => output, "kind" => "series"}
                     },
                     5_000

      assert output =~ "RIEN n'a été créé"
      assert "--essai" in (dir |> Path.join("argv") |> File.read!() |> String.split("\n"))
    end

    test "the door refuses another project, another role, a bad request, an unknown " <>
           "correspondent: nothing queued" do
      own = bind!(unique("serie"))
      other = bind!(unique("autre"))
      dir = cli_double("x", 0)

      as_role("architect", own)

      assert {:error, {:not_your_project, _}, _} =
               series(series_args(%{"full_name" => other}), %{pod_id: "pod-arch"})

      assert {:error, {:invalid_place, _}, _} =
               series(series_args(%{"place" => "ailleurs"}), %{pod_id: "pod-arch"})

      assert {:error, {:unknown_correspondent, _}, _} =
               series(series_args(%{"correspondent" => "inconnu"}), %{pod_id: "pod-arch"})

      as_role("starfleet", nil)

      assert {:error, :forbidden_not_architect, _} =
               series(series_args(), %{pod_id: "pod-sf"})

      refute File.exists?(Path.join(dir, "argv"))
    end

    test "the declared schema: bundle, base, place, branch, title, description required; no " <>
           "admission" do
      %{input_schema: schema} = PodTools.get_tools()["project_series"]
      resolved = ExJsonSchema.Schema.resolve(schema)

      assert :ok = ExJsonSchema.Validator.validate(resolved, series_args())
      assert :ok = ExJsonSchema.Validator.validate(resolved, series_args(%{"dry_run" => true}))

      for bad <- [%{"place" => "designee"}, %{"admettre" => "x"}, %{"admissions" => "f"}] do
        assert {:error, _} = ExJsonSchema.Validator.validate(resolved, series_args(bad))
      end

      assert Enum.sort(schema["required"]) ==
               ["base", "branch", "bundle", "description", "place", "title"]

      assert PodTools.tool_effect("project_series") == :mutation
    end
  end

  defp fork(args, state), do: PodTools.handle_tool_call("project_fork", args, state)

  describe "project_fork: the architect launches the fork of a correspondent's target" do
    test "what a call asks for is checked before anything is queued; its gesture in the CLI's " <>
           "words" do
      assert {:ok, request} = ProjectContribute.fork_request(%{"gesture" => "create"})

      assert request == %{
               "kind" => "fork",
               "gesture" => "creer",
               "target" => nil,
               "fork_name" => nil,
               "namespace" => nil,
               "copy" => nil,
               "dry_run" => false,
               "correspondent" => nil
             }

      assert {:ok, %{"gesture" => "creer", "target" => "zurp/widget-lcars"}} =
               ProjectContribute.fork_request(%{
                 "gesture" => "create",
                 "namespace" => "zurp",
                 "fork_name" => "widget-lcars"
               })

      assert {:ok, %{"gesture" => "relier", "target" => "moi/widget", "copy" => "moi/widget"}} =
               ProjectContribute.fork_request(%{"gesture" => "link", "copy" => "moi/widget"})

      for {bad, why} <- [
            {%{"gesture" => "fork"}, :invalid_gesture},
            {%{"gesture" => nil}, :invalid_gesture},
            {%{"gesture" => "create", "fork_name" => "a/b"}, :invalid_fork_name},
            {%{"gesture" => "create", "fork_name" => "-x"}, :invalid_fork_name},
            {%{"gesture" => "link", "copy" => "moi/w", "fork_name" => "w"}, :invalid_fork_name},
            {%{"gesture" => "create", "namespace" => "../x"}, :invalid_namespace},
            {%{"gesture" => "link", "copy" => "moi/w", "namespace" => "moi"}, :invalid_namespace},
            {%{"gesture" => "link"}, :invalid_copy},
            {%{"gesture" => "link", "copy" => "widget"}, :invalid_copy},
            {%{"gesture" => "create", "copy" => "moi/widget"}, :invalid_copy},
            {%{"gesture" => "create", "dry_run" => "true"}, :invalid_dry_run},
            {%{"gesture" => "create", "correspondent" => "Ost"}, :invalid_correspondent}
          ] do
        assert {:error, {^why, _}} = ProjectContribute.fork_request(bad), inspect(bad)
      end
    end

    test "the door queues `contribute fork` for the architect's own project; the sas reported; " <>
           "the dry run, and the link" do
      own = bind!(unique("fork"))
      as_role("architect", own)
      out = "contribute fork: sas du fork zurp/widget -> #{@url}"
      dir = cli_double(out, 0)
      :ok = Bus.subscribe()

      args = %{"gesture" => "create", "namespace" => "zurp", "correspondent" => "ost"}
      assert {:ok, %{content: [%{"text" => text}]}, _} = fork(args, %{pod_id: "pod-arch"})

      assert %{
               "status" => "queued",
               "repo" => ^own,
               "correspondent" => "ost",
               "gesture" => "creer",
               "dry_run" => false
             } = Jason.decode!(text)

      assert_receive %Fleet.Event{
                       type: :"project_contribute.sas",
                       payload: %{
                         "repo" => ^own,
                         "url" => @url,
                         "kind" => "fork",
                         "requester_pod_id" => "pod-arch"
                       }
                     },
                     5_000

      argv = dir |> Path.join("argv") |> File.read!() |> String.split("\n", trim: true)

      assert argv ==
               ["contribute", "fork", own, "--correspondant", "ost", "--creer"] ++
                 ["--espace", "zurp"]

      assert "pod-arch\n" == File.read!(Path.join(dir, "requester"))
      assert %{"outcome" => "sas", "kind" => "fork"} = ProjectContribute.info(own)["last"]

      # the dry run of a link: --relier and --essai, the project's only correspondent
      dir = cli_double("contribute fork: ESSAI — RIEN n'a été créé : ni sas, ni rien.", 0)
      link = %{"gesture" => "link", "copy" => "moi/widget", "dry_run" => true}

      assert {:ok, %{content: [%{"text" => essai}]}, _} = fork(link, %{pod_id: "pod-arch"})

      assert %{"dry_run" => true, "target" => "moi/widget", "gesture" => "relier"} =
               Jason.decode!(essai)

      assert_receive %Fleet.Event{
                       type: :"project_contribute.essai",
                       payload: %{"output" => output, "kind" => "fork"}
                     },
                     5_000

      assert output =~ "RIEN n'a été créé"
      wait_for(Path.join(dir, "argv"))

      assert dir |> Path.join("argv") |> File.read!() |> String.split("\n", trim: true) ==
               ["contribute", "fork", own, "--correspondant", "ost", "--relier", "moi/widget"] ++
                 ["--essai"]
    end

    test "the door refuses another project, another role, a bad request, an unknown " <>
           "correspondent: nothing queued" do
      own = bind!(unique("fork"))
      other = bind!(unique("autre"))
      dir = cli_double("x", 0)

      as_role("architect", own)

      assert {:error, {:not_your_project, _}, _} =
               fork(%{"gesture" => "create", "full_name" => other}, %{pod_id: "pod-arch"})

      assert {:error, {:invalid_copy, _}, _} =
               fork(%{"gesture" => "link"}, %{pod_id: "pod-arch"})

      assert {:error, {:unknown_correspondent, _}, _} =
               fork(%{"gesture" => "create", "correspondent" => "inconnu"}, %{pod_id: "pod-arch"})

      as_role("starfleet", nil)

      assert {:error, :forbidden_not_architect, _} =
               fork(%{"gesture" => "create"}, %{pod_id: "pod-sf"})

      refute File.exists?(Path.join(dir, "argv"))
    end

    test "the declared schema: the gesture required, nothing else from outside; a mutation" do
      %{input_schema: schema} = PodTools.get_tools()["project_fork"]
      resolved = ExJsonSchema.Schema.resolve(schema)

      for ok <- [
            %{"gesture" => "create"},
            %{
              "gesture" => "create",
              "namespace" => "zurp",
              "fork_name" => "w",
              "dry_run" => true
            },
            %{"gesture" => "link", "copy" => "moi/widget", "correspondent" => "ost"}
          ] do
        assert :ok = ExJsonSchema.Validator.validate(resolved, ok)
      end

      for bad <- [%{}, %{"gesture" => "relier"}, %{"gesture" => "create", "push_repo" => "x"}] do
        assert {:error, _} = ExJsonSchema.Validator.validate(resolved, bad)
      end

      assert schema["required"] == ["gesture"]
      assert PodTools.tool_effect("project_fork") == :mutation
    end

    test "contribute_info: the correspondent shows who set its push place, and the fork" do
      repo =
        bind!(unique("fork"), %{
          "push_repo" => "zurp/server",
          "push_by" => "système",
          "push_for" => "pod-arch",
          "push_at" => "2026-11-18T12:00:00Z"
        })

      assert [
               %{
                 "fork" => "zurp/server",
                 "push_repo" => "zurp/server",
                 "push_by" => "système",
                 "push_for" => "pod-arch",
                 "push_at" => "2026-11-18T12:00:00Z",
                 "linked_by" => "permanent-starfleet"
               }
             ] = ProjectContribute.info(repo)["correspondents"]

      tool = PodTools.get_tools()["contribute_info"]
      desc = to_string(tool[:description] || tool["description"])
      assert desc =~ "project_fork"
      assert desc =~ ~s("kind":"code"|"comment"|"series"|"fork")

      series = PodTools.get_tools()["project_series"]
      series_desc = to_string(series[:description] || series["description"])
      assert series_desc =~ "launch it first with `project_fork`"
      refute series_desc =~ "creating or linking a fork is not this tool"
    end
  end

  describe "declared where the fleet reads it" do
    # The registry is off in tests, so every `assert_receive` above would pass on an undeclared type.
    # In production `Bus.safe_emit` drops one with a warning: the requester is never woken.
    test "under the real events.yaml, the worker's three outcomes reach the bus" do
      prior_types = Bus.authorized_event_types()
      prior_routing = Bus.event_routing()

      on_exit(fn ->
        Bus.set_authorized_event_types(prior_types)
        Bus.set_event_routing(prior_routing)
      end)

      TestEnv.put_env_restoring(:lcars_fleet, :event_router_load_event_registry, true)
      assert :ok = Catalog.load!()

      # An empty registry lets every type through: this test would then prove nothing.
      refute Enum.empty?(Bus.authorized_event_types())

      repo = bind!(unique("registre"))
      :ok = Bus.subscribe()

      cli_double(@success, 0)
      assert :ok = ProjectContribute.run(repo, "pod-req", request())
      assert_receive %Fleet.Event{type: :"project_contribute.sas"}, 2_000

      # the sas's own outcomes, emitted on the captain's word (`ProjectContribute.Sas`)
      for type <- [:"project_contribute.done", :"project_contribute.refused"] do
        assert type in Bus.authorized_event_types()
      end

      cli_double("contribute run: ESSAI — RIEN n'a été poussé ni créé.", 0)
      assert :ok = ProjectContribute.run(repo, "pod-req", request(%{"dry_run" => true}))
      assert_receive %Fleet.Event{type: :"project_contribute.essai"}, 2_000

      cli_double("lcars: contribute run: CONFLIT — rien n'est poussé", 1)
      assert :ok = ProjectContribute.run(repo, "pod-req", request())
      assert_receive %Fleet.Event{type: :"project_contribute.failed"}, 2_000
    end

    defp priv_text(rel), do: File.read!(Application.app_dir(:lcars_fleet, "priv/#{rel}"))

    defp architect_paragraphs(sp) do
      [_, from_publish] = String.split(sp, "**Tu publies ton projet", parts: 2)
      [paragraphs, _] = String.split(from_publish, "Le web sortant, lui", parts: 2)
      paragraphs
    end

    test "the architect's SP: it contributes its own project, the sas decides; same text at both places" do
      sp = priv_text("catalogue-system/sp_builder/sp_drafts/agent-architect-base.md")
      block = priv_text("catalogue-system/sp_builder/sp_blocks/role/architect.md")

      assert architect_paragraphs(sp) == architect_paragraphs(block)

      for said <- [
            "project_contribute",
            "pour ton projet seulement",
            "dry_run: true",
            "sas",
            "contribute_info",
            "lcars contribute link",
            "conflit avec l'amont",
            "première publication d'un projet est l'acte de sortie"
          ] do
        assert sp =~ said, said
      end

      # the comment: the same sas, its head is what leaves
      for said <- ["project_comment", "{{pieces}}", "ce qui part est la tête qu'il approuve"] do
        assert architect_paragraphs(sp) =~ said, said
      end

      # the series: how it is launched, what a lot is, what leaves
      for said <- [
            "project_series",
            "**Le lot**",
            "git bundle create serie.bundle B..<tête>",
            "commité dans\nton atelier et publié",
            "`base` (le sha complet de `B`)",
            "`designated`",
            "`new`",
            "`fork`",
            "**re-signée**",
            "exactement ces commits"
          ] do
        assert architect_paragraphs(sp) =~ said, said
      end

      # the fork: how it is launched, the two gestures, what the system does after the yes
      for said <- [
            "project_fork",
            "`gesture: \"create\"`",
            "`gesture: \"link\"`",
            "`namespace`",
            "`fork_name`",
            "`copy`",
            "le geste de starfleet",
            "`fork.json`",
            "sous le nom que la forge rend",
            "lance-le d'abord avec `project_fork`"
          ] do
        assert architect_paragraphs(sp) =~ said, said
      end

      refute architect_paragraphs(sp) =~ "en créer\nun n'est pas ce geste"

      # the old split: nothing is signaled to starfleet for it to send
      for gone <- [
            "signale-le à starfleet",
            "dis-le à starfleet",
            "starfleet l'envoie",
            "Tu n'envoies rien toi-même"
          ] do
        refute architect_paragraphs(sp) =~ gone, gone
      end

      # the new one: starfleet links, at the human's word; the architect launches; the captain
      # approves — the link is no longer the human's own gesture
      assert architect_paragraphs(sp) =~ "lié par starfleet"
      assert architect_paragraphs(sp) =~ "qui le demande à starfleet"
      assert architect_paragraphs(sp) =~ "approuve chaque envoi dans le sas"
      refute architect_paragraphs(sp) =~ "La liaison est un geste de ton humain"
    end

    test "starfleet's SP: it reads contributions, the gesture is the architect's" do
      sp = priv_text("catalogue-system/sp_builder/sp_drafts/agent-starfleet-base.md")

      [_, contributing] = String.split(sp, "**Contribuer à un dépôt tiers**", parts: 2)
      [contributing, _] = String.split(contributing, "\n## ", parts: 2)

      assert contributing =~ "architecte du"
      assert contributing =~ "mcp__fleet__contribute_info"
      # starfleet links the correspondents, by its console, at its human's word
      assert contributing =~ "**Tu lies**"
      assert contributing =~ "contribute link <projet> <nom>"
      refute contributing =~ "La liaison est le geste de ton humain"
      refute sp =~ "`contribute link`, `forge add`"
      refute contributing =~ "mcp__fleet__project_contribute"
      refute contributing =~ "celui-là est le tien"
      refute contributing =~ "te signale"
      refute sp =~ "accordé (une contribution)"
    end

    test "the two classes; an architect contributes, reads and publishes its own, starfleet reads" do
      assert PodTools.tool_effect("project_contribute") == :mutation
      assert PodTools.tool_effect("contribute_info") == :read

      allowed = fn role ->
        path = "catalogue-system/cap_profile/cap-profiles/#{role}.yaml"

        YamlElixir.read_from_string!(priv_text(path))["spec"]["scope"]["allowedTools"]
      end

      architect = allowed.("architect")
      assert "mcp__fleet__contribute_info" in architect
      assert "mcp__fleet__project_publish" in architect
      assert "mcp__fleet__publish_info" in architect
      assert "mcp__fleet__project_contribute" in architect
      assert "mcp__fleet__project_comment" in architect
      assert "mcp__fleet__project_series" in architect
      assert "mcp__fleet__project_fork" in architect

      starfleet = allowed.("starfleet")
      refute "mcp__fleet__project_contribute" in starfleet
      refute "mcp__fleet__project_comment" in starfleet
      refute "mcp__fleet__project_series" in starfleet
      refute "mcp__fleet__project_fork" in starfleet
      assert "mcp__fleet__contribute_info" in starfleet
      assert "mcp__fleet__publish_info" in starfleet
      refute "mcp__fleet__project_publish" in starfleet
    end
  end
end
