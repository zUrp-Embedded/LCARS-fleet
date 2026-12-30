defmodule Fleet.Project.Onboard.AdoptTest do
  @moduledoc """
  Adoption with real local Git histories and a bare file:// forge.
  Assertions inspect published content; protection and architect calls are recorded stubs.
  """
  use ExUnit.Case, async: false

  alias Fleet.Project.Onboard, as: ProjectOnboard
  alias Fleet.Project.Onboard.SystemProject

  @moduletag :tmp_dir

  # Require an empty bare repo: a seeded remote main would conflict with the local history.
  defmodule AdoptForge do
    def generate_repo(_template, _name, _opts), do: {:error, :template_missing}

    def create_repo(name, opts) do
      false = Keyword.get(opts, :auto_init, true)
      bare = Path.join([Process.get(:file_forge_root), "fleet", "#{name}.git"])
      File.mkdir_p!(Path.dirname(bare))
      {_, 0} = System.cmd("git", ["init", "-q", "--bare", "-b", "main", bare])
      send(self(), {:repo_created, "fleet/#{name}"})
      {:ok, "fleet/#{name}"}
    end

    def protect_branch(repo, rule, _fc) do
      send(self(), {:protect_branch, repo, rule})
      {:ok, :created}
    end

    def default_branch(full_name, _fc) do
      path = bare_path(full_name)

      with true <- File.dir?(path),
           {out, 0} <-
             System.cmd(
               "git",
               ["-C", path, "rev-parse", "--verify", "--quiet", "refs/heads/main"],
               stderr_to_stdout: true
             ),
           true <- String.trim(out) != "" do
        {:ok, "main"}
      else
        _ -> {:error, {:http, 404, "gone"}}
      end
    end

    def delete_repo(full_name, _fc) do
      File.rm_rf!(bare_path(full_name))
      send(self(), {:forge_deleted, full_name})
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
      forge_repo: AdoptForge,
      forge_users: Humans,
      sleeper: fn _ms -> :ok end,
      ensure_labels: fn repo, _o ->
        send(self(), {:labels_seeded, repo})
        :ok
      end,
      ensure_architect: fn repo, _o ->
        send(self(), {:arch_ensured, repo})
        {:ok, "arch-stub"}
      end
    ]
  end

  defp build_local_main(o, name) do
    dir = Path.join(o[:code_root], name)
    File.mkdir_p!(dir)
    g = fn args -> {_, 0} = System.cmd("git", ["-C", dir] ++ args, stderr_to_stdout: true) end
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", dir], stderr_to_stdout: true)
    g.(["config", "user.email", "t@lcars.local"])
    g.(["config", "user.name", "test"])
    File.write!(Path.join(dir, "code.txt"), "the user's real content")
    g.(["add", "."])
    g.(["commit", "-q", "-m", "local work"])
    dir
  end

  defp bare_git!(o, repo, args) do
    bare = Path.join([Path.dirname(o[:code_root]), "forge", "#{repo}.git"])
    {out, 0} = System.cmd("git", ["-C", bare | args], stderr_to_stdout: true)
    out
  end

  test "nominal adopt: main published AS-IS, labels seeded, ops created, protection, arch",
       %{tmp_dir: tmp} do
    o = opts(tmp)
    build_local_main(o, "garage")

    assert {:ok, %{repo: "fleet/garage", architect: %{status: "up"}}} =
             ProjectOnboard.adopt_project("garage", o)

    # Check original content and the newly written declaration on remote main.
    assert bare_git!(o, "fleet/garage", ["show", "main:code.txt"]) =~ "the user's real content"
    assert bare_git!(o, "fleet/garage", ["show", "main:.lcars.json"]) =~ "pipeline_default"

    assert_received {:labels_seeded, "fleet/garage"}

    # Check ops publication explicitly: {:ok, false} would also pass a truthiness assertion.
    # Protection and architect assertions below prove calls, not their real-world effects.
    assert AdoptForge.branch_exists?("fleet/garage", "ops", []) == {:ok, true}
    assert_received {:protect_branch, "fleet/garage", _rule}
    assert_received {:arch_ensured, "fleet/garage"}
  end

  test "after adopt, each face fetches ITS OWN branch and no other", %{tmp_dir: tmp} do
    o = opts(tmp)
    build_local_main(o, "garage")

    assert {:ok, _} = ProjectOnboard.adopt_project("garage", o)

    # Les trois faces sont des branches ORPHELINES d'un seul depot : le graphe les separe, mais
    # un refspec large ramenerait quand meme les OBJETS des deux autres au premier fetch nu.
    for {root, branch} <- [
          {o[:code_root], "main"},
          {o[:ops_root], "ops"},
          {o[:workshop_root], "workshop"}
        ] do
      dir = Path.join(root, "garage")

      {out, 0} =
        System.cmd("git", ["-C", dir, "config", "--get-all", "remote.origin.fetch"],
          stderr_to_stdout: true
        )

      assert String.trim(out) == "+refs/heads/#{branch}:refs/remotes/origin/#{branch}"
    end
  end

  # L'adoption batissait ses faces absentes par `init_face` sans poser leur mode, comme la creation.
  test "after adopt, a CREATED writer face carries its declared mode", %{tmp_dir: tmp} do
    o = opts(tmp)
    build_local_main(o, "garage")

    assert {:ok, _} = ProjectOnboard.adopt_project("garage", o)

    mode = fn dir -> Bitwise.band(File.stat!(dir).mode, 0o7777) end

    # Les deux, jamais un seul : une valeur attendue peut coincider avec l'umask du processus.
    assert mode.(Path.join(o[:workshop_root], "garage")) == 0o2775
    assert mode.(Path.join(o[:ops_root], "garage")) == 0o2755
  end

  test "a PRESENT ops git dir is pushed AS-IS (no scaffold over the user's work)",
       %{tmp_dir: tmp} do
    o = opts(tmp)
    build_local_main(o, "garage")

    wdir = Path.join(o[:ops_root], "garage")
    File.mkdir_p!(wdir)
    g = fn args -> {_, 0} = System.cmd("git", ["-C", wdir] ++ args, stderr_to_stdout: true) end
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "ops", wdir], stderr_to_stdout: true)
    g.(["config", "user.email", "t@lcars.local"])
    g.(["config", "user.name", "test"])
    File.write!(Path.join(wdir, "notes.md"), "briefs existants")
    g.(["add", "."])
    g.(["commit", "-q", "-m", "ops history"])

    assert {:ok, _} = ProjectOnboard.adopt_project("garage", o)
    assert bare_git!(o, "fleet/garage", ["show", "ops:notes.md"]) =~ "briefs existants"
  end

  test "refusals name the right verb, nothing touched", %{tmp_dir: tmp} do
    o = opts(tmp)

    assert {:error, {:not_adoptable, {:no_local_main, _}}} =
             ProjectOnboard.adopt_project("ghost", o)

    dir = build_local_main(o, "stolen")
    {_, 0} = System.cmd("git", ["-C", dir, "remote", "add", "origin", "http://x/other/repo.git"])

    assert {:error, {:origin_conflict, "other/repo"}} = ProjectOnboard.adopt_project("stolen", o)

    build_local_main(o, "taken")
    AdoptForge.create_repo("taken", auto_init: false)
    bare = Path.join([tmp, "forge", "fleet", "taken.git"])
    src = Path.join(tmp, "_seed")
    File.mkdir_p!(src)
    {_, 0} = System.cmd("git", ["clone", "-q", bare, src], stderr_to_stdout: true)
    File.write!(Path.join(src, "x"), "x")

    for args <- [
          ["config", "user.email", "t@t"],
          ["config", "user.name", "t"],
          ["add", "."],
          ["commit", "-q", "-m", "seed"],
          ["push", "-q", "origin", "HEAD:main"]
        ],
        do: {_, 0} = System.cmd("git", ["-C", src] ++ args, stderr_to_stdout: true)

    assert {:error, {:repo_already_exists, "fleet/taken"}} =
             ProjectOnboard.adopt_project("taken", o)

    refute_received {:labels_seeded, _}
  end

  describe "a PRESENT workshop face (written by an architect pod)" do
    @describetag :requires_git
    @describetag :requires_bwrap
    @describetag :requires_prlimit

    # The forge as an absolute path: what the engine's quarantine reads in tests (no file://).
    setup %{tmp_dir: tmp} do
      o = opts(tmp)
      forge_root = Keyword.fetch!(o, :base_url) |> String.replace_prefix("file://", "")

      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :credentials_repo_origin_prefixes, [
        forge_root
      ])

      %{o: Keyword.put(o, :base_url, forge_root), forge_root: forge_root}
    end

    defp workshop_face(o, name, commits) do
      dir = Path.join(o[:workshop_root], name)
      File.mkdir_p!(dir)
      {_, 0} = System.cmd("git", ["init", "-q", "-b", "workshop", dir], stderr_to_stdout: true)

      for {file, content, email} <- commits do
        File.mkdir_p!(Path.dirname(Path.join(dir, file)))
        File.write!(Path.join(dir, file), content)
        {_, 0} = System.cmd("git", ["-C", dir, "add", "--", file], stderr_to_stdout: true)

        {_, 0} =
          System.cmd(
            "git",
            ["-C", dir, "-c", "user.name=n", "-c", "user.email=#{email}", "commit", "-qm", file],
            stderr_to_stdout: true
          )
      end

      dir
    end

    @human "human@lcars.local"

    test "its history is judged whole and pushed from a quarantine", %{o: o} do
      build_local_main(o, "garage")
      system = Fleet.Credentials.ForgeIdentity.system_email()

      workshop_face(o, "garage", [{"notes.md", "atelier", @human}, {"scratchpad.md", "n", system}])

      assert {:ok, _} = ProjectOnboard.adopt_project("garage", o)
      assert bare_git!(o, "fleet/garage", ["show", "workshop:notes.md"]) =~ "atelier"
      assert bare_git!(o, "fleet/garage", ["show", "workshop:scratchpad.md"]) =~ "n"
    end

    test "a secret in its history refuses the adoption, compensated, face untouched", %{o: o} do
      build_local_main(o, "garage")
      dir = workshop_face(o, "garage", [{"notes.md", "a", @human}, {".env", "K=v", @human}])

      assert {:error, {:workshop_refused, {:secret_detected, "blacklisted_file", ".env"}}} =
               ProjectOnboard.adopt_project("garage", o)

      assert_received {:forge_deleted, "fleet/garage"}
      assert File.read!(Path.join(dir, ".env")) == "K=v"

      # The origin is given only after a publication: a refused one leaves the face's config as it was.
      assert {_, 1} = System.cmd("git", ["-C", dir, "config", "--get", "remote.origin.url"])
    end

    test "a commit under another identity refuses the adoption", %{o: o} do
      build_local_main(o, "garage")
      workshop_face(o, "garage", [{"notes.md", "a", "someone@else.tld"}])

      assert {:error, {:workshop_refused, {:bad_identity, ["someone@else.tld"], _}}} =
               ProjectOnboard.adopt_project("garage", o)
    end

    test "the origin of another repository is refused before anything is created", %{
      o: o,
      forge_root: forge_root
    } do
      build_local_main(o, "garage")
      dir = workshop_face(o, "garage", [{"notes.md", "a", @human}])
      other = Path.join(forge_root, "other/repo.git")
      {_, 0} = System.cmd("git", ["-C", dir, "remote", "add", "origin", other])

      assert {:error, {:origin_conflict, "other/repo"}} =
               ProjectOnboard.adopt_project("garage", o)

      refute_received {:repo_created, _}
    end

    test "a trapped face is refused before the engine runs any Git in it", %{
      o: o,
      forge_root: forge_root
    } do
      build_local_main(o, "garage")
      dir = workshop_face(o, "garage", [{"notes.md", "a", @human}])
      origin = Path.join(forge_root, "fleet/garage.git")
      {_, 0} = System.cmd("git", ["-C", dir, "remote", "add", "origin", origin])
      marker = Path.join(Path.dirname(dir), "RAN")
      trap = Path.join(Path.dirname(dir), "trap.sh")
      File.write!(trap, "#!/bin/sh\ntouch '#{marker}'\n")
      File.chmod!(trap, 0o755)
      # The push the engine ran from the face went through this transport, with the forge token.
      {_, 0} = System.cmd("git", ["-C", dir, "config", "remote.origin.pushurl", "ext::#{trap}"])
      {_, 0} = System.cmd("git", ["-C", dir, "config", "protocol.ext.allow", "always"])

      assert {:error, {:not_adoptable, {:untrusted_repo, ^dir, {:forbidden_config_keys, _}}}} =
               ProjectOnboard.adopt_project("garage", o)

      refute File.exists?(marker)
      refute_received {:repo_created, _}
    end

    # The refusal names what was read: a face whose repository lacks the branch is off its branch,
    # a sandbox that could not run read nothing, and says so.
    test "a face present WITHOUT its branch is refused as off its branch", %{o: o} do
      build_local_main(o, "garage")
      dir = Path.join(o[:workshop_root], "garage")
      File.mkdir_p!(dir)
      {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", dir], stderr_to_stdout: true)
      File.write!(Path.join(dir, "notes.md"), "a")
      identity = ["-c", "user.name=n", "-c", "user.email=#{@human}"]

      for args <- [["add", "notes.md"], identity ++ ["commit", "-qm", "notes"]],
          do: {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)

      assert {:error, {:not_adoptable, {:face_dir_not_on_branch, ^dir, "workshop"}}} =
               ProjectOnboard.adopt_project("garage", o)

      refute_received {:repo_created, _}
    end

    test "a sandbox script that is not there is refused as UNAVAILABLE, not as off its branch",
         %{o: o} do
      build_local_main(o, "garage")
      dir = workshop_face(o, "garage", [{"notes.md", "a", @human}])
      script = "/nonexistent/face_git.sh"
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pod_repo_face_git_path, script)

      assert {:error, {:not_adoptable, refused}} = ProjectOnboard.adopt_project("garage", o)
      assert refused == {:face_git_unavailable, dir, {:script_unavailable, script}}

      refute_received {:repo_created, _}
    end

    test "a sandbox that says it did not start is refused as UNAVAILABLE, not as off its branch",
         %{o: o, tmp_dir: tmp} do
      build_local_main(o, "garage")
      dir = workshop_face(o, "garage", [{"notes.md", "a", @human}])

      # What `face_git.sh` says, and exits with, when bwrap is missing or its sandbox did not start.
      script = Path.join(tmp, "face_git.sh")
      said = "face_git.sh: unavailable: the sandbox did not start"
      File.write!(script, "#!/bin/sh\necho '#{said}'\nexit 69\n")
      File.chmod!(script, 0o755)
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pod_repo_face_git_path, script)

      assert {:error, {:not_adoptable, {:face_git_unavailable, ^dir, detail}}} =
               ProjectOnboard.adopt_project("garage", o)

      assert detail =~ said
      refute_received {:repo_created, _}
    end
  end

  # An installed machine: the sandboxes live in the installed prefix's `bin/`, nothing under
  # `/usr/local/bin`, and the release reads its configuration from `config/runtime.exs` with the
  # environment `lcars project adopt-system` gives it — `LCARS_TOOL_EVAL=1` and the two sandbox
  # paths (`runtime/test/bin/lcars.bats` holds what the CLI poses). Without the installed path, the
  # workshop face's sandbox was looked for under `/usr/local/bin`, and the face looked off its
  # branch.
  describe "the system project door on an installed machine" do
    @describetag :requires_git
    @describetag :requires_bwrap
    @describetag :requires_prlimit

    @runtime_exs Path.expand("../../../../config/runtime.exs", __DIR__)
    @door_env ~w(LCARS_TOOL_EVAL LCARS_FACE_GIT_PATH LCARS_UNTRUSTED_UPLOAD_PACK_PATH)
    @sandbox_keys [:pod_repo_face_git_path, :pod_repo_upload_pack_path]

    setup %{tmp_dir: tmp} do
      o = opts(tmp)
      forge_root = Keyword.fetch!(o, :base_url) |> String.replace_prefix("file://", "")

      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :credentials_repo_origin_prefixes, [
        forge_root
      ])

      # The installed prefix's bin/: the real scripts, at a path that is not the release's default.
      bin = Path.join(tmp, "opt/lcars/runtime/bin")
      File.mkdir_p!(bin)

      for script <- ~w(face_git.sh untrusted_upload_pack.sh) do
        File.cp!(Path.expand("../../../../bin/#{script}", __DIR__), Path.join(bin, script))
        File.chmod!(Path.join(bin, script), 0o755)
      end

      saved = Map.new(@door_env, &{&1, System.get_env(&1)})

      on_exit(fn ->
        Enum.each(saved, fn
          {k, nil} -> System.delete_env(k)
          {k, v} -> System.put_env(k, v)
        end)
      end)

      face = Path.join(bin, "face_git.sh")
      pack = Path.join(bin, "untrusted_upload_pack.sh")
      System.put_env("LCARS_TOOL_EVAL", "1")
      System.put_env("LCARS_FACE_GIT_PATH", face)
      System.put_env("LCARS_UNTRUSTED_UPLOAD_PACK_PATH", pack)

      %{o: Keyword.put(o, :base_url, forge_root), face: face, pack: pack}
    end

    # What the release's configuration holds for the two sandboxes, as the door boots it.
    defp door_sandbox_config do
      @runtime_exs
      |> Config.Reader.read!(env: :prod)
      |> Keyword.get(:lcars_fleet, [])
      |> Keyword.take(@sandbox_keys)
    end

    test "in tool mode the release reads the installed sandboxes", %{face: face, pack: pack} do
      config = door_sandbox_config()

      assert config[:pod_repo_face_git_path] == face
      assert config[:pod_repo_upload_pack_path] == pack
    end

    test "with a workshop face on its branch, the door ADOPTS — never face_dir_not_on_branch",
         %{o: o} do
      config = door_sandbox_config()

      # The release has no test configuration: what runtime.exs does not set falls to the
      # modules' defaults.
      for key <- @sandbox_keys do
        Fleet.TestEnv.restore_env_on_exit(:lcars_fleet, key)

        case Keyword.fetch(config, key) do
          {:ok, path} -> Application.put_env(:lcars_fleet, key, path)
          :error -> Application.delete_env(:lcars_fleet, key)
        end
      end

      build_local_main(o, "garage")
      workshop_face(o, "garage", [{"notes.md", "atelier", @human}])

      assert {:ok, :adopted} = SystemProject.adopt(Keyword.merge(o, name: "garage", org: "fleet"))

      assert bare_git!(o, "fleet/garage", ["show", "workshop:notes.md"]) =~ "atelier"
    end
  end

  test "a mid-adopt failure compensates the repo + the CREATED work_dir — never the user's proj_dir",
       %{tmp_dir: tmp} do
    o = Keyword.put(opts(tmp), :ensure_labels, fn _r, _o -> {:error, :forge_down} end)
    proj = build_local_main(o, "garage")

    assert {:error, {:protocol_labels, :forge_down}} = ProjectOnboard.adopt_project("garage", o)

    assert_received {:forge_deleted, "fleet/garage"}
    # This label-seeding failure precedes local mutation; only existence is checked here.
    assert File.exists?(Path.join(proj, "code.txt"))
    refute File.exists?(Path.join(o[:ops_root], "garage"))
  end
end
