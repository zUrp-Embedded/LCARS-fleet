defmodule Fleet.PodRepo.WorkspaceTest do
  @moduledoc """
  The engine's gestures on a pod workspace run in a sandbox fed by the gesture's own copy of the
  forge. What the clone witnesses (`Fleet.ProjectBootstrap.CloneTest`) do not see: that no copy
  outlives its gesture, what the engine keeps and where, and how each failure is classified (a
  stand-in script makes the swap fail or the build hang).
  """
  use ExUnit.Case, async: true

  alias Fleet.PodRepo.Workspace

  @moduletag :tmp_dir
  @moduletag :requires_git
  @moduletag :requires_bwrap
  @moduletag :requires_prlimit

  @git_env [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
  defp git(args), do: System.cmd("git", args, stderr_to_stdout: true, env: @git_env)

  defp forge(tmp) do
    src = Path.join(tmp, "src")
    {_, 0} = git(["init", "-q", "-b", "main", src])
    File.write!(Path.join(src, "CLAUDE.md"), "the project's own\n")
    {_, 0} = git(["-C", src, "add", "."])
    {_, 0} = git(["-C", src, "-c", "user.email=a@b", "-c", "user.name=a", "commit", "-qm", "c"])
    {_, 0} = git(["-C", src, "tag", "v1"])
    src
  end

  # The real script, except for one mode, which fails or hangs.
  defp stand_in(tmp, mode, action) do
    real = Application.fetch_env!(:lcars_fleet, :pod_repo_provision_path)
    path = Path.join(tmp, "stand-in-#{mode}.sh")

    File.write!(path, """
    #!/bin/sh
    if [ "$3" = "#{mode}" ]; then #{action}; fi
    exec "#{real}" "$@"
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp opts(tmp, extra \\ []), do: [scratch_root: Path.join(tmp, "scratch")] ++ extra

  # Every copy of the forge a gesture made is gone once it returns.
  # Nothing is left under the scratch root but its gesture-file directories and the boot directory
  # with its owner mark: no repository of any name, no quarantine.
  defp no_copy_left(tmp) do
    root = Path.join(tmp, "scratch")
    {boots, rest} = root |> File.ls!() |> Enum.split_with(&String.starts_with?(&1, "boot-"))

    Enum.all?(rest, &Enum.member?([".hooks", ".packs"], &1)) and
      Enum.all?(boots, &(File.ls!(Path.join(root, &1)) == ["pid"]))
  end

  test "provision: hook, tags, and what the engine keeps lives outside the home", %{tmp_dir: tmp} do
    home = Path.join([tmp, ".workspaces", "pod_x"])
    spec = %{base: "main", feature: "feature/x", hook: "#!/bin/sh\nexit 0\n"}

    assert {:ok, %{head: head}} = Workspace.provision(home, forge(tmp), spec, opts(tmp))
    assert head =~ ~r/\A[0-9a-f]{40}\z/

    tree = Path.join(home, "tree")
    assert File.read!(Path.join([tree, ".git", "hooks", "prepare-commit-msg"])) =~ "exit 0"
    assert {"v1\n", 0} = git(["-C", tree, "tag"])

    # The home holds the tree only; the engine's own files are beside, never mounted writable.
    assert File.ls!(home) == ["tree"]
    kept = Workspace.engine_dir(home)
    assert Enum.sort(File.ls!(kept)) == ["base", "original-CLAUDE.md"]
    assert File.read!(Path.join(kept, "base")) == head
    assert Workspace.original_claude_md(home) == {:ok, "the project's own\n"}
    assert File.ls!(Path.join([tmp, "scratch", ".hooks"])) == []
    assert no_copy_left(tmp)

    for dir <- [home, kept, Path.join(tmp, "scratch")] do
      assert {:ok, %File.Stat{mode: mode}} = File.stat(dir)
      assert Bitwise.band(mode, 0o777) == 0o700
    end
  end

  test "each gesture reads the forge as it is now: no copy survives to go stale", %{tmp_dir: tmp} do
    home = Path.join([tmp, ".workspaces", "pod_x"])
    src = forge(tmp)

    assert {:ok, %{head: first}} =
             Workspace.provision(home, src, %{base: "main", feature: "f/x"}, opts(tmp))

    File.write!(Path.join(src, "later.txt"), "later\n")
    {_, 0} = git(["-C", src, "add", "."])
    {_, 0} = git(["-C", src, "-c", "user.email=a@b", "-c", "user.name=a", "commit", "-qm", "l"])
    {now, 0} = git(["-C", src, "rev-parse", "HEAD"])

    assert {:ok, %{head: second}} =
             Workspace.provision(home, src, %{base: "main", feature: "f/x"}, opts(tmp))

    assert second == String.trim(now)
    refute second == first
    assert no_copy_left(tmp)
  end

  test "a base the forge does not have fails in the build — the tree as it was", %{tmp_dir: tmp} do
    home = Path.join([tmp, ".workspaces", "pod_x"])
    src = forge(tmp)
    assert {:ok, _} = Workspace.provision(home, src, %{base: "main", feature: "f/x"}, opts(tmp))
    File.write!(Path.join([home, "tree", "work.txt"]), "the pod's work")

    assert {:error, {:build_failed, {128, _}}} =
             Workspace.provision(home, src, %{base: "nope", feature: "f/x"}, opts(tmp))

    assert File.read!(Path.join([home, "tree", "work.txt"])) == "the pod's work"
    assert no_copy_left(tmp)
  end

  # The stand-in hangs before the real build runs: this proves how a build timeout is classified
  # and where it is cut, not what a half-done build leaves (the build only writes staging).
  test "a slow build is cut before the swap reserve, and changes nothing the pod sees", %{
    tmp_dir: tmp
  } do
    home = Path.join([tmp, ".workspaces", "pod_x"])
    src = forge(tmp)
    assert {:ok, _} = Workspace.provision(home, src, %{base: "main", feature: "f/x"}, opts(tmp))
    File.write!(Path.join([home, "tree", "work.txt"]), "the pod's work")
    hang = stand_in(tmp, "build", "sleep 30")

    started = System.monotonic_time(:millisecond)

    assert {:error, {:build_failed, {:timeout, _}}} =
             Workspace.provision(
               home,
               src,
               %{base: "main", feature: "f/x"},
               opts(tmp, script_path: hang, timeout_ms: 8_000)
             )

    # Cut with the swap's 5 s still in hand: at about 3 s, well before the 8 s deadline.
    assert System.monotonic_time(:millisecond) - started < 6_000
    assert File.read!(Path.join([home, "tree", "work.txt"])) == "the pod's work"
  end

  test "a root CLAUDE.md committed as a link is no document: absent", %{tmp_dir: tmp} do
    src = forge(tmp)
    File.rm!(Path.join(src, "CLAUDE.md"))
    File.ln_s!("/etc/passwd", Path.join(src, "CLAUDE.md"))
    {_, 0} = git(["-C", src, "add", "-A"])
    {_, 0} = git(["-C", src, "-c", "user.email=a@b", "-c", "user.name=a", "commit", "-qm", "l"])
    home = Path.join([tmp, ".workspaces", "pod_x"])

    assert {:ok, _} = Workspace.provision(home, src, %{base: "main", feature: "f/x"}, opts(tmp))
    assert Workspace.original_claude_md(home) == :absent
  end

  test "an empty root CLAUDE.md is kept as it is; one that is a directory is absent", %{
    tmp_dir: tmp
  } do
    src = forge(tmp)
    File.write!(Path.join(src, "CLAUDE.md"), "")
    {_, 0} = git(["-C", src, "add", "."])
    {_, 0} = git(["-C", src, "-c", "user.email=a@b", "-c", "user.name=a", "commit", "-qm", "e"])
    home = Path.join([tmp, ".workspaces", "pod_x"])

    assert {:ok, _} = Workspace.provision(home, src, %{base: "main", feature: "f/x"}, opts(tmp))
    assert Workspace.original_claude_md(home) == {:ok, ""}

    File.rm!(Path.join(src, "CLAUDE.md"))
    File.mkdir_p!(Path.join(src, "CLAUDE.md"))
    File.write!(Path.join([src, "CLAUDE.md", "inside.txt"]), "x")
    {_, 0} = git(["-C", src, "add", "-A"])
    {_, 0} = git(["-C", src, "-c", "user.email=a@b", "-c", "user.name=a", "commit", "-qm", "d"])

    assert {:ok, _} = Workspace.provision(home, src, %{base: "main", feature: "f/x"}, opts(tmp))
    assert Workspace.original_claude_md(home) == :absent
  end

  test "a failed swap is a lost workspace", %{tmp_dir: tmp} do
    home = Path.join([tmp, ".workspaces", "pod_x"])
    fail = stand_in(tmp, "swap", "echo 'swap refused' >&2; exit 1")

    assert {:error, {:workspace_lost, _}} =
             Workspace.provision(
               home,
               forge(tmp),
               %{base: "main", feature: "f/x"},
               opts(tmp, script_path: fail)
             )
  end

  test "a missing script is unavailable, not a lost workspace", %{tmp_dir: tmp} do
    home = Path.join([tmp, ".workspaces", "pod_x"])

    assert {:error, {:unavailable, _}} =
             Workspace.provision(
               home,
               forge(tmp),
               %{base: "main", feature: "f/x"},
               opts(tmp, script_path: Path.join(tmp, "absent.sh"))
             )

    refute File.exists?(Path.join(home, "tree"))
  end

  test "a forge that cannot be read fails before the tree exists", %{tmp_dir: tmp} do
    home = Path.join([tmp, ".workspaces", "pod_x"])

    assert {:error, {:forge, {:forge_fetch_failed, _, _}}} =
             Workspace.provision(
               home,
               Path.join(tmp, "nowhere"),
               %{base: "main", feature: "f/x"},
               opts(tmp)
             )

    refute File.exists?(Path.join(home, "tree"))
    assert no_copy_left(tmp)
  end

  test "a forge URL carrying credentials is refused — it would land in the origin of the pod", %{
    tmp_dir: tmp
  } do
    assert {:error, {:forge, {:unsafe_forge_url, _}}} =
             Workspace.provision(
               Path.join([tmp, ".workspaces", "pod_x"]),
               "https://user:token@forge.example/o/p.git",
               %{base: "main", feature: "f/x"},
               opts(tmp)
             )
  end

  describe "refresh_base" do
    setup %{tmp_dir: tmp} do
      home = Path.join([tmp, ".workspaces", "pod_x"])
      src = forge(tmp)
      assert {:ok, _} = Workspace.provision(home, src, %{base: "main", feature: "f/x"}, opts(tmp))
      %{home: home, src: src, tree: Path.join(home, "tree")}
    end

    test "moves the base; only what the pod lacks travels", %{tmp_dir: tmp} = ctx do
      File.write!(Path.join(ctx.src, "more.txt"), "more")
      {_, 0} = git(["-C", ctx.src, "add", "."])

      {_, 0} =
        git(["-C", ctx.src, "-c", "user.email=a@b", "-c", "user.name=a", "commit", "-qm", "m"])

      {tip, 0} = git(["-C", ctx.src, "rev-parse", "HEAD"])
      pack_dir = Path.join([ctx.tree, ".git", "objects", "pack"])
      before = MapSet.new(Path.wildcard(Path.join(pack_dir, "*.idx")))

      assert :ok = Workspace.refresh_base(ctx.home, ctx.src, "main", opts(tmp))
      assert {^tip, 0} = git(["-C", ctx.tree, "rev-parse", "refs/lcars/base"])
      assert File.read!(Path.join(Workspace.engine_dir(ctx.home), "base")) == String.trim(tip)

      # The new pack holds the new commit, its tree and the new blob: the delivered history is
      # excluded.
      [new_idx] =
        MapSet.to_list(
          MapSet.difference(MapSet.new(Path.wildcard(Path.join(pack_dir, "*.idx"))), before)
        )

      {verify, 0} = git(["verify-pack", "-v", new_idx])
      assert length(Regex.scan(~r/^[0-9a-f]{40} (commit|tree|blob) /m, verify)) == 3
      assert no_copy_left(tmp)
    end

    test "a link planted where the refresh writes is refused, named — the pod is stopped",
         %{
           tmp_dir: tmp
         } = ctx do
      # objects/pack → elsewhere: the pack would land outside the repository while the engine
      # records the base as delivered.
      pack = Path.join([ctx.tree, ".git", "objects", "pack"])
      File.rename!(pack, pack <> ".real")
      File.ln_s!(Path.join(tmp, "elsewhere"), pack)

      assert {:error, {:workspace_unusable, out}} =
               Workspace.refresh_base(ctx.home, ctx.src, "main", opts(tmp))

      assert out =~ "objects/pack is a link"
    end

    test "names the pod planted beside the ref are never written through",
         %{tmp_dir: tmp} = ctx do
      kept = Path.join(Workspace.engine_dir(ctx.home), "original-CLAUDE.md")
      {:ok, before} = File.read(kept)
      refs = Path.join([ctx.tree, ".git", "refs", "lcars"])
      File.mkdir_p!(refs)
      File.ln_s!(kept, Path.join(refs, ".lcars-new-base"))

      assert :ok = Workspace.refresh_base(ctx.home, ctx.src, "main", opts(tmp))
      assert File.read!(kept) == before
    end

    test "an unchanged base refreshes with an empty pack", %{tmp_dir: tmp} = ctx do
      assert :ok = Workspace.refresh_base(ctx.home, ctx.src, "main", opts(tmp))
      assert :ok = Workspace.refresh_base(ctx.home, ctx.src, "main", opts(tmp))
      {head, 0} = git(["-C", ctx.src, "rev-parse", "HEAD"])
      assert {^head, 0} = git(["-C", ctx.tree, "rev-parse", "refs/lcars/base"])
    end

    test "a tree without a usable .git is unusable, named", %{tmp_dir: tmp} = ctx do
      File.rm_rf!(Path.join(ctx.tree, ".git"))
      File.write!(Path.join(ctx.tree, ".git"), "gitdir: /nowhere\n")

      assert {:error, {:workspace_unusable, _}} =
               Workspace.refresh_base(ctx.home, ctx.src, "main", opts(tmp))
    end
  end

  describe "the copy of the forge holds what the workspace is built of" do
    # The forge of a project with a workshop: the code face `main` (tagged v1) and an orphan
    # `workshop`, heavier, sharing nothing with it — as the archives of a ready room make it.
    defp forge_with_workshop(tmp) do
      src = forge(tmp)
      commit = ["-C", src, "-c", "user.email=a@b", "-c", "user.name=a", "commit", "-q"]
      {_, 0} = git(["-C", src, "checkout", "-q", "--orphan", "workshop"])
      {_, 0} = git(["-C", src, "rm", "-rfq", "."])
      File.write!(Path.join(src, "archive.bin"), :crypto.strong_rand_bytes(256 * 1024))
      {_, 0} = git(["-C", src, "add", "."])
      {_, 0} = git(commit ++ ["-m", "w1"])
      File.write!(Path.join(src, "notes.md"), "the workshop's second commit\n")
      {_, 0} = git(["-C", src, "add", "."])
      {_, 0} = git(commit ++ ["-m", "w2"])
      {_, 0} = git(["-C", src, "checkout", "-q", "main"])
      src
    end

    # The real script, which first writes down what the copy of the forge holds when the build
    # starts: the copy is gone once the gesture returns.
    defp recorder(tmp) do
      stand_in(
        tmp,
        "build",
        ~s[git -C "$2" for-each-ref --format='%(refname)' > "#{tmp}/copy-refs"; ] <>
          ~s[git -C "$2" cat-file --batch-all-objects --batch-check='%(objectname)' ] <>
          ~s[> "#{tmp}/copy-objects"]
      )
    end

    defp recorded(tmp) do
      lines = &(Path.join(tmp, &1) |> File.read!() |> String.split("\n", trim: true))
      %{refs: lines.("copy-refs"), objects: MapSet.new(lines.("copy-objects"))}
    end

    # Every object `revs` reach in the forge.
    defp objects(src, revs) do
      {out, 0} = git(["-C", src, "rev-list", "--objects"] ++ revs)

      out
      |> String.split("\n", trim: true)
      |> MapSet.new(&hd(String.split(&1, " ")))
    end

    defp rev(dir, rev) do
      {sha, 0} = git(["-C", dir, "rev-parse", rev])
      String.trim(sha)
    end

    test "a code pod: its base and tags come, the workshop it does not read does not", %{
      tmp_dir: tmp
    } do
      src = forge_with_workshop(tmp)
      home = Path.join([tmp, ".workspaces", "pod_x"])
      spec = %{base: "main", base_sha: rev(src, "main"), pr_base: "main", feature: "f/x"}

      assert {:ok, %{head: head}} =
               Workspace.provision(home, src, spec, opts(tmp, script_path: recorder(tmp)))

      copy = recorded(tmp)
      assert MapSet.subset?(objects(src, ["main"]), copy.objects)
      workshop_own = objects(src, ["workshop", "--not", "main"])
      assert MapSet.size(workshop_own) >= 6
      assert MapSet.disjoint?(workshop_own, copy.objects)
      assert "refs/forge/main" in copy.refs
      assert "refs/tags/v1" in copy.refs
      refute "refs/forge/workshop" in copy.refs

      # The workspace is the one it always was: the base, its tag, the PR base, the feature.
      tree = Path.join(home, "tree")
      assert head == rev(src, "main")
      assert {"v1\n", 0} = git(["-C", tree, "tag"])
      assert rev(tree, "refs/lcars/base") == rev(src, "main")
      assert {"f/x\n", 0} = git(["-C", tree, "branch", "--show-current"])
      assert no_copy_left(tmp)
    end

    test "a workshop pod: its base comes whole, the code face it does not read does not", %{
      tmp_dir: tmp
    } do
      src = forge_with_workshop(tmp)
      home = Path.join([tmp, ".workspaces", "pod_w"])
      spec = %{base: "workshop", pr_base: "workshop", feature: "f/w"}

      assert {:ok, %{head: head}} =
               Workspace.provision(home, src, spec, opts(tmp, script_path: recorder(tmp)))

      copy = recorded(tmp)
      assert MapSet.subset?(objects(src, ["workshop"]), copy.objects)
      assert MapSet.disjoint?(objects(src, ["main", "--not", "workshop"]), copy.objects)
      refute "refs/forge/main" in copy.refs

      tree = Path.join(home, "tree")
      assert head == rev(src, "workshop")
      assert {"2\n", 0} = git(["-C", tree, "rev-list", "--count", "HEAD"])
      assert MapSet.subset?(objects(src, ["workshop"]), objects(tree, ["HEAD"]))
      {blob, 0} = git(["hash-object", Path.join(tree, "archive.bin")])
      assert String.trim(blob) == rev(src, "workshop:archive.bin")
    end

    test "a lot beside the code comes by its id, with its history, and no workshop branch", %{
      tmp_dir: tmp
    } do
      src = forge_with_workshop(tmp)
      lot = rev(src, "workshop")
      home = Path.join([tmp, ".workspaces", "pod_l"])
      spec = %{base: "main", pr_base: "main", lot_sha: lot, feature: "f/l"}

      assert {:ok, _} =
               Workspace.provision(home, src, spec, opts(tmp, script_path: recorder(tmp)))

      copy = recorded(tmp)
      assert "refs/pinned/#{lot}" in copy.refs
      refute "refs/forge/workshop" in copy.refs
      assert MapSet.subset?(objects(src, [lot]), copy.objects)

      tree = Path.join(home, "tree")
      assert rev(tree, "refs/lcars/lot") == lot
      assert MapSet.subset?(objects(src, [lot]), objects(tree, ["refs/lcars/lot"]))
    end

    test "a commit the forge does not serve by its id brings the whole copy, as before", %{
      tmp_dir: tmp
    } do
      src = forge_with_workshop(tmp)
      home = Path.join([tmp, ".workspaces", "pod_g"])
      ghost = String.duplicate("deadbeef", 5)
      spec = %{base: "main", base_sha: ghost, feature: "f/g"}

      assert {:error, {:build_failed, _}} =
               Workspace.provision(home, src, spec, opts(tmp, script_path: recorder(tmp)))

      copy = recorded(tmp)
      assert "refs/forge/workshop" in copy.refs
      assert MapSet.subset?(objects(src, ["workshop"]), copy.objects)
      assert no_copy_left(tmp)
    end
  end

  test "a workspace never provisioned has no original CLAUDE.md", %{tmp_dir: tmp} do
    assert Workspace.original_claude_md(tmp) == :absent
  end
end
