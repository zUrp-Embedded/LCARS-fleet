defmodule Fleet.Project.Onboard.CardRevisionTest do
  @moduledoc """
  Card revision over real local Git repositories created by onboard.
  Inspect the bare repo for landed changes and recorded calls for protection lift/restore;
  the stub does not enforce forge protection.
  """
  use ExUnit.Case, async: false

  alias Fleet.Project.Onboard, as: ProjectOnboard

  @moduletag :tmp_dir

  defmodule RecordingFileForge do
    def generate_repo(_template, _name, _opts), do: {:error, :template_missing}

    def create_repo(name, _opts) do
      root = Process.get(:file_forge_root)
      src = Path.join(root, "_src_#{name}_#{System.unique_integer([:positive])}")
      bare = Path.join([root, "fleet", "#{name}.git"])
      File.mkdir_p!(src)
      File.mkdir_p!(Path.dirname(bare))

      {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", src], stderr_to_stdout: true)
      File.write!(Path.join(src, "SEED"), "seed")
      {_, 0} = System.cmd("git", ["-C", src, "add", "."], stderr_to_stdout: true)

      {_, 0} =
        System.cmd(
          "git",
          ["-C", src, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "init"],
          stderr_to_stdout: true
        )

      {_, 0} = System.cmd("git", ["clone", "-q", "--bare", src, bare], stderr_to_stdout: true)
      {:ok, "fleet/#{name}"}
    end

    def protect_branch(repo, rule, _fc) do
      send(self(), {:protect_branch, repo, rule})
      Process.get(:protect_result, {:ok, :created})
    end

    def default_branch(full_name, _fc) do
      if File.dir?(bare_path(full_name)), do: {:ok, "main"}, else: {:error, {:http, 404, "gone"}}
    end

    def delete_repo(full_name, _fc) do
      File.rm_rf!(bare_path(full_name))
      :ok
    end

    def branch_exists?(full_name, branch, _fc) do
      path = bare_path(full_name)

      {:ok,
       File.dir?(path) and
         match?(
           {_, 0},
           System.cmd(
             "git",
             ["-C", path, "rev-parse", "--verify", "--quiet", "refs/heads/#{branch}"],
             stderr_to_stdout: true
           )
         )}
    end

    defp bare_path(full_name), do: Path.join(Process.get(:file_forge_root), "#{full_name}.git")
  end

  defmodule Humans do
    def org_exists?(_o, _fc), do: {:ok, true}
  end

  defp opts(tmp) do
    forge_root = Path.join(tmp, "forge")
    File.mkdir_p!(forge_root)
    Process.put(:file_forge_root, forge_root)

    [
      org: "fleet",
      code_root: Path.join(tmp, "projects"),
      ops_root: Path.join(tmp, "work"),
      workshop_root: Path.join(tmp, "doc"),
      base_url: "file://" <> forge_root,
      forge_repo: RecordingFileForge,
      forge_users: Humans,
      sleeper: fn _ms -> :ok end,
      ensure_labels: fn _repo, _o -> :ok end,
      ensure_architect: fn _repo, _o -> {:ok, "arch-stub"} end
    ]
  end

  # Sync uses a fixture pull --ff-only, not WorktreeSync's full reset/error behavior.
  defp revision_opts(o, extra) do
    base = [
      justification: "le poc est devenu serieux",
      revised_by: "starfleet",
      sync_showcase: fn repo ->
        name = repo |> String.split("/") |> List.last()
        dir = Path.join(o[:code_root], name)

        {_, 0} =
          System.cmd("git", ["-C", dir, "pull", "-q", "--ff-only", "origin", "main"],
            stderr_to_stdout: true
          )

        send(self(), {:showcase_synced, repo})
        :ok
      end
    ]

    o ++ base ++ extra
  end

  defp flush_protects do
    receive do
      {:protect_branch, _, _} -> flush_protects()
    after
      0 -> :ok
    end
  end

  defp bare_path(o, repo), do: Path.join([Keyword.fetch!(o, :base_url_root), "#{repo}.git"])

  defp bare_git!(o, repo, args) do
    {out, 0} = System.cmd("git", ["-C", bare_path(o, repo) | args], stderr_to_stdout: true)
    out
  end

  setup %{tmp_dir: tmp} do
    # The shipped catalogue carries a single project card: the cards whose juries these witnesses
    # compare are fixtures, served next to the shipped ones from one root.
    Fleet.TestEnv.put_env_restoring(
      :lcars_fleet,
      :workflow_workflow_maps_root,
      Fleet.Test.CardFixtures.with_shipped!(tmp)
    )

    o = opts(tmp)

    assert {:ok, %{repo: "fleet/tetris"}} =
             ProjectOnboard.onboard("tetris", Keyword.put(o, :workflow_map, "jury-vide"))

    # Drop the onboarding's own lock_main record — the tests below assert the REVISION's calls.
    flush_protects()

    {:ok, o: Keyword.put(o, :base_url_root, Path.join(tmp, "forge"))}
  end

  test "a revision CARRIES FORWARD what it does not restate — it never erases the human's framing",
       %{
         o: o
       } do
    # Revision must carry max_fan forward; Declaration.compose reads only supplied options.
    proj = Path.join([o[:code_root], "tetris"])

    :ok =
      Fleet.Project.Declaration.write(proj,
        workflow_map: "jury-vide",
        justification: "entretien de cadrage",
        max_fan: 4,
        upstream: "https://github.com/zurp/tetris",
        org_block: %{"owns" => ["LICENSE"]},
        onboarded_by: "human"
      )

    # Explicit Git identity keeps commits independent of the developer's ~/.gitconfig.
    {_, 0} =
      System.cmd(
        "git",
        [
          "-C",
          proj,
          "-c",
          "user.email=t@t",
          "-c",
          "user.name=t",
          "commit",
          "-aqm",
          "seed declaration"
        ],
        stderr_to_stdout: true
      )

    {_, 0} =
      System.cmd("git", ["-C", proj, "push", "-q", "origin", "main"], stderr_to_stdout: true)

    assert {:ok, %{outcome: :revised}} =
             ProjectOnboard.revise_card(
               "fleet/tetris",
               revision_opts(o, workflow_map: "jury-qualifier")
             )

    landed = Jason.decode!(bare_git!(o, "fleet/tetris", ["show", "main:.lcars.json"]))

    assert landed["pipeline_default"] == "jury-qualifier"
    assert landed["justification"] == "le poc est devenu serieux"

    assert landed["max_fan"] == 4
    # The import's upstream is a fact of the project, not of the card: a revision keeps it.
    assert landed["upstream"] == "https://github.com/zurp/tetris"
    # A meta-project's org block is the human's: a revision carries it as it is.
    assert landed["org"] == %{"owns" => ["LICENSE"]}

    refute Map.has_key?(landed, "level")
    refute Map.has_key?(landed, "nature")
  end

  # Ticket 24: the doc bound is the human's decision, like the org block — a revision that dropped
  # it would take the doc card away from the project in silence.
  test "a revision CARRIES the project's doc bound as it is", %{o: o} do
    proj = Path.join([o[:code_root], "tetris"])
    bound = %{"paths" => ["README.md", "docs/**"], "max_lines" => 200, "max_files" => 5}

    :ok =
      Fleet.Project.Declaration.write(proj,
        workflow_map: "jury-vide",
        justification: "entretien de cadrage",
        doc_bound: bound,
        onboarded_by: "human"
      )

    {_, 0} =
      System.cmd(
        "git",
        ["-C", proj, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-aqm", "bound"],
        stderr_to_stdout: true
      )

    {_, 0} =
      System.cmd("git", ["-C", proj, "push", "-q", "origin", "main"], stderr_to_stdout: true)

    assert {:ok, %{outcome: :revised}} =
             ProjectOnboard.revise_card(
               "fleet/tetris",
               revision_opts(o, workflow_map: "jury-qualifier")
             )

    landed = Jason.decode!(bare_git!(o, "fleet/tetris", ["show", "main:.lcars.json"]))

    assert landed["pipeline_default"] == "jury-qualifier"
    assert landed["doc_bound"] == bound
  end

  test "a revision that REDUCES the jury names it — in the commit, the log and the payload", %{
    o: o
  } do
    # A two-to-zero jury reduction remains allowed but must be reported.
    assert {:ok, %{outcome: :revised}} =
             ProjectOnboard.revise_card(
               "fleet/tetris",
               revision_opts(o, workflow_map: "brief-gate")
             )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, %{jury_delta: -2}} =
                 ProjectOnboard.revise_card(
                   "fleet/tetris",
                   revision_opts(o, workflow_map: "jury-vide")
                 )
      end)

    assert log =~ "REDUCES the jury by 2"

    msg = bare_git!(o, "fleet/tetris", ["log", "-1", "--format=%s", "main"])
    assert msg =~ "JURY REDUIT DE 2"
  end

  test "a PREVIOUS card the catalogue no longer carries yields nil — never a delta of zero", %{
    o: o
  } do
    # An old card can disappear from the catalogue while the local declaration still names it.
    # A failed lookup must return nil, not the reassuring but false delta zero.
    proj = Path.join([o[:code_root], "tetris"])
    declaration = Path.join(proj, ".lcars.json")

    File.write!(
      declaration,
      File.read!(declaration)
      |> String.replace(
        ~s("pipeline_default": "jury-vide"),
        ~s("pipeline_default": "carte-disparue")
      )
    )

    assert {:ok, %{jury_delta: nil, previous_card: "carte-disparue"}} =
             ProjectOnboard.revise_card(
               "fleet/tetris",
               revision_opts(o, workflow_map: "brief-gate")
             )

    msg = bare_git!(o, "fleet/tetris", ["log", "-1", "--format=%s", "main"])
    refute msg =~ "JURY REDUIT"
  end

  test "a revision that does NOT shrink the jury says nothing about it", %{o: o} do
    # Both fixture cards have empty juries; zero must not produce a reduction warning.
    assert {:ok, %{jury_delta: 0}} =
             ProjectOnboard.revise_card(
               "fleet/tetris",
               revision_opts(o, workflow_map: "jury-vide-ci")
             )

    msg = bare_git!(o, "fleet/tetris", ["log", "-1", "--format=%s", "main"])
    refute msg =~ "JURY REDUIT"
  end

  test "revision lands on the forge main — attributed, lift then sized restore, showcase synced",
       %{o: o} do
    assert {:ok, result} =
             ProjectOnboard.revise_card(
               "fleet/tetris",
               revision_opts(o, workflow_map: "jury-qualifier")
             )

    assert %{
             repo: "fleet/tetris",
             outcome: :revised,
             card: "jury-qualifier",
             previous_card: "jury-vide",
             protection: :restored
           } = result

    raw = bare_git!(o, "fleet/tetris", ["show", "main:.lcars.json"])
    assert raw =~ ~s("pipeline_default": "jury-qualifier")
    assert raw =~ ~s("declared_by": "starfleet")

    log = bare_git!(o, "fleet/tetris", ["log", "-1", "--format=%an|%s", "main"])
    assert log =~ "system_starfleet"
    assert log =~ "card revision: jury-vide -> jury-qualifier"

    # Recorded lift precedes restore; the test checks an integer approval count, not its size.
    assert_received {:protect_branch, "fleet/tetris", lift}
    assert lift[:enable_push] == true
    assert lift[:enable_push_whitelist] == true
    assert lift[:push_whitelist_usernames] == ["system_starfleet"]
    refute Map.has_key?(lift, :required_approvals)

    assert_received {:protect_branch, "fleet/tetris", restore}
    assert restore[:enable_push] == false
    assert is_integer(restore[:required_approvals])

    assert_received {:showcase_synced, "fleet/tetris"}

    assert File.read!(Path.join([o[:code_root], "tetris", ".lcars.json"])) =~
             "jury-qualifier"
  end

  test "identical re-declaration is an honest no-op — no lift, nothing pushed", %{o: o} do
    ropts = revision_opts(o, workflow_map: "jury-qualifier")
    assert {:ok, %{outcome: :revised}} = ProjectOnboard.revise_card("fleet/tetris", ropts)
    flush_protects()

    sha_before = bare_git!(o, "fleet/tetris", ["rev-parse", "main"])

    assert {:ok, %{outcome: :unchanged, card: card, previous_card: card}} =
             ProjectOnboard.revise_card("fleet/tetris", ropts)

    assert card == "jury-qualifier"

    assert bare_git!(o, "fleet/tetris", ["rev-parse", "main"]) == sha_before
    refute_received {:protect_branch, _, _}
  end

  test "an unloadable card REFUSES before any touch — a typo must not reach the fallback",
       %{o: o} do
    sha_before = bare_git!(o, "fleet/tetris", ["rev-parse", "main"])

    assert {:error, {:unknown_card, "carte-fantome"}} =
             ProjectOnboard.revise_card(
               "fleet/tetris",
               revision_opts(o, workflow_map: "carte-fantome")
             )

    assert bare_git!(o, "fleet/tetris", ["rev-parse", "main"]) == sha_before
    refute_received {:protect_branch, _, _}
  end

  test "a refused push restores the rule and reports — the forge main is untouched", %{o: o} do
    hook = Path.join([bare_path(o, "fleet/tetris"), "hooks", "pre-receive"])
    File.write!(hook, "#!/bin/sh\nexit 1\n")
    File.chmod!(hook, 0o755)

    sha_before = bare_git!(o, "fleet/tetris", ["rev-parse", "main"])

    assert {:error, {:card_push_failed, _}} =
             ProjectOnboard.revise_card(
               "fleet/tetris",
               revision_opts(o, workflow_map: "jury-qualifier")
             )

    assert bare_git!(o, "fleet/tetris", ["rev-parse", "main"]) == sha_before

    # Push failure still requests restoration; the stub does not enforce the rule.
    assert_received {:protect_branch, "fleet/tetris", lift}
    assert lift[:enable_push] == true
    assert_received {:protect_branch, "fleet/tetris", restore}
    assert restore[:enable_push] == false
    refute_received {:showcase_synced, _}
  end

  test "a TICKET-scoped card is refused as a project declaration — loadable is not declarable", %{
    o: o
  } do
    # A loadable ticket card is still invalid as a project declaration.
    sha_before = bare_git!(o, "fleet/tetris", ["rev-parse", "main"])

    assert {:error, {:card_not_project_scoped, "workshop-direct", "ticket"}} =
             ProjectOnboard.revise_card(
               "fleet/tetris",
               revision_opts(o, workflow_map: "workshop-direct")
             )

    assert bare_git!(o, "fleet/tetris", ["rev-parse", "main"]) == sha_before
    refute_received {:protect_branch, "fleet/tetris", _}
    refute_received {:showcase_synced, _}
  end

  test "a revision without its WHY is refused — the untraced mutation this path exists to prevent",
       %{o: o} do
    assert {:error, :justification_required} =
             ProjectOnboard.revise_card(
               "fleet/tetris",
               o ++ [workflow_map: "jury-qualifier", revised_by: "starfleet"]
             )

    refute_received {:protect_branch, _, _}
  end

  test "a project not on the machine is refused", %{o: o} do
    assert {:error, {:not_on_machine, "fleet/ghost"}} =
             ProjectOnboard.revise_card(
               "fleet/ghost",
               revision_opts(o, workflow_map: "jury-qualifier")
             )

    refute_received {:protect_branch, _, _}
  end

  # Trois projets de beta, importés avant que l'import n'écrive leur amont (2026-10-04), ne savaient
  # plus d'où ils venaient ; leur liaison de publication, elle, le savait.
  describe "record_upstream — a project remembers where it comes from" do
    @url "https://github.com/zUrp-Astronomics/tetris"

    test "written on main through the revision rail; the second time changes nothing", %{o: o} do
      ro = revision_opts(o, [])

      assert {:ok, %{outcome: :recorded, protection: :restored}} =
               ProjectOnboard.record_upstream("fleet/tetris", @url, ro)

      decl = o |> bare_git!("fleet/tetris", ["show", "main:.lcars.json"]) |> Jason.decode!()
      assert decl["upstream"] == @url
      assert decl["pipeline_default"] == "jury-vide"
      assert_received {:showcase_synced, "fleet/tetris"}
      assert_received {:protect_branch, "fleet/tetris", _lifted}
      assert_received {:protect_branch, "fleet/tetris", _restored}

      log = bare_git!(o, "fleet/tetris", ["log", "-1", "--format=%s", "main"])
      assert log =~ "amont du projet"

      assert {:ok, :unchanged} =
               ProjectOnboard.record_upstream("fleet/tetris", @url <> ".git", ro)
    end

    test "another upstream already recorded is replaced only on purpose", %{o: o} do
      ro = revision_opts(o, [])

      assert {:ok, %{outcome: :recorded}} =
               ProjectOnboard.record_upstream("fleet/tetris", @url, ro)

      other = "https://github.com/autre/tetris"

      assert {:error, {:upstream_differs, @url}} =
               ProjectOnboard.record_upstream("fleet/tetris", other, ro)

      assert {:ok, %{outcome: :recorded}} =
               ProjectOnboard.record_upstream("fleet/tetris", other, ro ++ [replace: true])

      decl = o |> bare_git!("fleet/tetris", ["show", "main:.lcars.json"]) |> Jason.decode!()
      assert decl["upstream"] == other
    end

    # Revue 2026-10-08 : la révision suivante relisait la face LOCALE, que rien n'avait alignée, et
    # repoussait main sans l'amont qu'on venait d'écrire.
    test "a card revision after it keeps the upstream main has, whatever the local face says", %{
      o: o
    } do
      # the face is NOT aligned: what a release eval without a booted fleet would leave
      no_sync =
        o ++ [justification: "x", revised_by: "starfleet", sync_showcase: fn _repo -> :ok end]

      assert {:ok, %{outcome: :recorded}} =
               ProjectOnboard.record_upstream("fleet/tetris", @url, no_sync)

      refute o[:code_root] |> Path.join("tetris/.lcars.json") |> File.read!() =~ "upstream"

      assert {:ok, %{outcome: :revised}} =
               ProjectOnboard.revise_card("fleet/tetris", no_sync ++ [workflow_map: "brief-gate"])

      decl = o |> bare_git!("fleet/tetris", ["show", "main:.lcars.json"]) |> Jason.decode!()
      assert decl["upstream"] == @url
    end

    test "an address the declaration does not admit, a project not here: refused", %{o: o} do
      ro = revision_opts(o, [])

      for bad <- ["http://github.com/a/b", "https://github.com/seul", "git@github.com:a/b"] do
        assert {:error, :upstream_invalid} =
                 ProjectOnboard.record_upstream("fleet/tetris", bad, ro)
      end

      assert {:error, {:not_on_machine, "fleet/absent"}} =
               ProjectOnboard.record_upstream("fleet/absent", @url, ro)

      refute_received {:protect_branch, _, _}
    end
  end

  # ⚖ capitaine, 2026-10-08 : le méta-projet est le geste de l'humain. Aucun rail d'agent n'écrit le
  # bloc `org` (la révision de carte le porte, l'import le retire) : il lui faut le sien.
  describe "record_org — the human makes the org's site its meta-project" do
    @site "https://github.com/zUrp/zUrp.github.io"

    defp main_declaration(o),
      do: o |> bare_git!("fleet/tetris", ["show", "main:.lcars.json"]) |> Jason.decode!()

    test "only the org's site may lead it — no upstream, or a member's, refused before any push",
         %{
           o: o
         } do
      ro = revision_opts(o, [])

      assert {:error, {:not_an_org_site, nil}} = ProjectOnboard.record_org("fleet/tetris", [], ro)

      member = "https://github.com/zUrp/tetris"

      assert {:ok, %{outcome: :recorded}} =
               ProjectOnboard.record_upstream("fleet/tetris", member, ro)

      flush_protects()

      assert {:error, {:not_an_org_site, ^member}} =
               ProjectOnboard.record_org("fleet/tetris", [], ro)

      # another org's site is no site of this org: `zUrp/other.github.io`
      assert {:ok, %{outcome: :recorded}} =
               ProjectOnboard.record_upstream(
                 "fleet/tetris",
                 "https://github.com/zUrp/other.github.io",
                 ro ++ [replace: true]
               )

      flush_protects()
      assert {:error, {:not_an_org_site, _}} = ProjectOnboard.record_org("fleet/tetris", [], ro)
      refute_received {:protect_branch, _, _}
      refute Map.has_key?(main_declaration(o), "org")
    end

    test "written on main through the revision rail, read by the org, kept by the next revision",
         %{
           o: o
         } do
      ro = revision_opts(o, [])

      assert {:ok, %{outcome: :recorded}} =
               ProjectOnboard.record_upstream("fleet/tetris", @site, ro)

      flush_protects()

      assert {:ok, %{outcome: :recorded, org: "zUrp", owns: [], protection: :restored}} =
               ProjectOnboard.record_org("fleet/tetris", [], ro)

      assert main_declaration(o)["org"] == %{}
      assert main_declaration(o)["upstream"] == @site

      assert bare_git!(o, "fleet/tetris", ["log", "-1", "--format=%s", "main"]) =~
               "mène l'org zUrp"

      assert_received {:protect_branch, "fleet/tetris", _lifted}
      assert_received {:protect_branch, "fleet/tetris", _restored}

      assert {:ok, :unchanged} = ProjectOnboard.record_org("fleet/tetris", [], ro)

      # the face aligned on main: the org reads it, once the switch is on
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :project_org_enabled, true)

      assert {:ok, %{meta: "fleet/tetris", github: "zUrp", owns: []}} =
               Fleet.Project.Org.declared("fleet/tetris", code_root: o[:code_root])

      assert {:ok, %{outcome: :revised}} =
               ProjectOnboard.revise_card("fleet/tetris", ro ++ [workflow_map: "brief-gate"])

      assert main_declaration(o)["org"] == %{}
    end

    test "another block already written is replaced only on purpose; the paths as the org reads them",
         %{o: o} do
      ro = revision_opts(o, [])

      assert {:ok, %{outcome: :recorded}} =
               ProjectOnboard.record_upstream("fleet/tetris", @site, ro)

      assert {:ok, %{outcome: :recorded}} = ProjectOnboard.record_org("fleet/tetris", [], ro)
      flush_protects()

      owns = ["LICENSE", "9_Assets/"]

      assert {:error, {:org_differs, %{}}} = ProjectOnboard.record_org("fleet/tetris", owns, ro)
      refute_received {:protect_branch, _, _}

      assert {:ok, %{outcome: :recorded, owns: ["LICENSE", "9_Assets"]}} =
               ProjectOnboard.record_org("fleet/tetris", owns, ro ++ [replace: true])

      assert main_declaration(o)["org"] == %{"owns" => ["LICENSE", "9_Assets"]}
    end

    test "a path no reader would accept is refused before anything is cloned", %{o: o} do
      ro = revision_opts(o, [])

      assert {:ok, %{outcome: :recorded}} =
               ProjectOnboard.record_upstream("fleet/tetris", @site, ro)

      flush_protects()

      assert {:error, {:org_owns_not_relative_paths, ["../x", "*.md"]}} =
               ProjectOnboard.record_org("fleet/tetris", ["LICENSE", "../x", "*.md"], ro)

      assert {:error, {:org_owns_twice, ["a"]}} =
               ProjectOnboard.record_org("fleet/tetris", ["a", "a/"], ro)

      assert {:error, {:not_on_machine, "fleet/absent"}} =
               ProjectOnboard.record_org("fleet/absent", [], ro)

      refute_received {:protect_branch, _, _}
      refute Map.has_key?(main_declaration(o), "org")
    end

    test "retired: the project leads no org any more; retiring twice changes nothing", %{o: o} do
      ro = revision_opts(o, [])

      assert {:ok, %{outcome: :recorded}} =
               ProjectOnboard.record_upstream("fleet/tetris", @site, ro)

      assert {:ok, %{outcome: :recorded}} =
               ProjectOnboard.record_org("fleet/tetris", ["LICENSE"], ro)

      assert {:ok, %{outcome: :recorded, protection: :restored}} =
               ProjectOnboard.retire_org("fleet/tetris", ro)

      refute Map.has_key?(main_declaration(o), "org")
      assert main_declaration(o)["upstream"] == @site
      assert bare_git!(o, "fleet/tetris", ["log", "-1", "--format=%s", "main"]) =~ "ne mène plus"

      flush_protects()
      assert {:ok, :unchanged} = ProjectOnboard.retire_org("fleet/tetris", ro)
      refute_received {:protect_branch, _, _}
    end
  end
end
