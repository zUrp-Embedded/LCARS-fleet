defmodule Fleet.PodRepo.FetchTest do
  @moduledoc """
  The engine fetches a pod's commits through a sandboxed upload-pack into a quarantine it filled
  from the forge first. Each repository that would hand over something outside itself is first
  fetched naively on the host, as the control that shows the trap is real, then through the fetch.
  The wrapper's own checks and what its sandbox sees are the bats of `test/bin/untrusted_upload_pack.bats`.
  """
  use ExUnit.Case, async: true

  alias Fleet.PodRepo.Fetch, as: PodFetch

  @moduletag :tmp_dir
  @moduletag :requires_git
  @moduletag :requires_bwrap
  @moduletag :requires_prlimit

  # The developer's own git configuration stays out of the fixtures, and a blob-less copy is read
  # as it is (no lazy fetch).
  @git_env [
    {"GIT_CONFIG_NOSYSTEM", "1"},
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_NO_LAZY_FETCH", "1"}
  ]

  defp git(args), do: System.cmd("git", args, stderr_to_stdout: true, env: @git_env)
  defp g(dir, args), do: git(["-C", dir] ++ args)

  defp commit(dir, files) do
    for {file, content} <- files, do: File.write!(Path.join(dir, file), content)
    {_, 0} = g(dir, ["add", "."])
    {_, 0} = g(dir, ["-c", "user.email=a@b", "-c", "user.name=a", "commit", "-q", "-m", "c"])
    {sha, 0} = g(dir, ["rev-parse", "HEAD"])
    String.trim(sha)
  end

  defp commit(dir, file, content), do: commit(dir, [{file, content}])

  defp has_object?(repo, sha), do: match?({_, 0}, g(repo, ["cat-file", "-e", sha]))

  defp repo_with_secret(ctx, name) do
    dir = Path.join(ctx.tmp, name)
    {_, 0} = git(["init", "-q", "-b", "main", dir])
    {dir, commit(dir, "s.txt", "TOPSECRET #{name}\n")}
  end

  # The control: a plain host fetch from the pod repository, as the engine must never do.
  defp naive_fetch(ctx, source, ref) do
    naive = Path.join(ctx.tmp, "naive-#{System.unique_integer([:positive])}.git")
    {_, 0} = git(["init", "-q", "--bare", naive])
    {_, rc} = g(naive, ["fetch", "-q", "file://" <> source, "+#{ref}:refs/naive"])
    {naive, rc}
  end

  # A malformed commit (an author without an email) on branch `bad` of `repo`.
  defp bad_commit(ctx, repo) do
    {tree, 0} = g(repo, ["hash-object", "-t", "tree", "-w", "/dev/null"])

    path = Path.join(ctx.tmp, "bad-commit")

    File.write!(
      path,
      "tree #{String.trim(tree)}\nauthor no email 0 +0000\ncommitter x <x@y> 0 +0000\n\nbad\n"
    )

    {sha, 0} = g(repo, ["hash-object", "-t", "commit", "--literally", "-w", path])
    {_, 0} = g(repo, ["update-ref", "refs/heads/bad", String.trim(sha)])
  end

  # A malformed commit (an author without an email) of `tree` on top of `parent`, as branch `bad`.
  defp bad_commit_on(ctx, repo, tree, parent) do
    path = Path.join(ctx.tmp, "bad-commit-on")

    File.write!(
      path,
      "tree #{tree}\nparent #{parent}\n" <>
        "author no email 0 +0000\ncommitter x <x@y> 0 +0000\n\nbad\n"
    )

    {sha, 0} = g(repo, ["hash-object", "-t", "commit", "--literally", "-w", path])
    {_, 0} = g(repo, ["update-ref", "refs/heads/bad", String.trim(sha)])
  end

  @long_lines Enum.map_join(1..300, "", &"ligne #{&1} d'un plan qui vit sur la forge\n")

  # A long document published on the forge (in the copy without blobs too), then one line of it
  # changed by the pod: the old version is the delta base a thin pack would use.
  defp change_long_file(ctx) do
    commit(ctx.seed, "plan.md", @long_lines)
    {_, 0} = g(ctx.seed, ["push", "-q", ctx.forge, "main"])
    :ok = PodFetch.fetch_forge(ctx.bare_q, ctx.forge, auth: false, allow_file: true, blobs: false)
    {_, 0} = g(ctx.pod, ["fetch", "-q", ctx.forge, "main"])
    {_, 0} = g(ctx.pod, ["reset", "-q", "--hard", "FETCH_HEAD"])
    {old, 0} = g(ctx.pod, ["rev-parse", "HEAD:plan.md"])

    head =
      commit(ctx.pod, "plan.md", String.replace(@long_lines, "ligne 150 ", "ligne 150 revue "))

    {new, 0} = g(ctx.pod, ["rev-parse", "HEAD:plan.md"])
    %{old: String.trim(old), new: String.trim(new), head: head}
  end

  # The control: the pod fetched by a plain `git fetch`, as the engine did before, into another
  # copy of the forge without its blobs, no lazy fetch.
  defp naive_partial_fetch(ctx) do
    {:ok, q} = PodFetch.open_quarantine(ctx.root)
    :ok = PodFetch.fetch_forge(q, ctx.forge, auth: false, allow_file: true, blobs: false)

    try do
      g(q, [
        "-c",
        "protocol.file.allow=always",
        "-c",
        "fetch.unpackLimit=1",
        "-c",
        "transfer.fsckObjects=false",
        "fetch",
        "--no-write-fetch-head",
        "file://" <> ctx.pod,
        "+HEAD:refs/naive"
      ])
    after
      PodFetch.close(q)
    end
  end

  defp packed(q) do
    {count, 0} = g(q, ["count-objects", "-v"])
    [_, packs] = Regex.run(~r/^packs: (\d+)$/m, count)
    [_, objects] = Regex.run(~r/^in-pack: (\d+)$/m, count)
    %{packs: String.to_integer(packs), objects: String.to_integer(objects), loose: count}
  end

  # A forge (bare), a quarantine filled from it, and a pod clone with one commit on top.
  setup %{tmp_dir: tmp} do
    forge = Path.join(tmp, "forge.git")
    {_, 0} = git(["init", "-q", "--bare", "-b", "main", forge])
    seed = Path.join(tmp, "seed")
    {_, 0} = git(["init", "-q", "-b", "main", seed])
    base = commit(seed, "base.txt", "base\n")
    {_, 0} = g(seed, ["push", "-q", forge, "main"])

    pod = Path.join(tmp, "pod")
    {_, 0} = git(["clone", "-q", forge, pod])
    head = commit(pod, "work.txt", "work\n")

    root = Path.join(tmp, "quarantine")
    {:ok, q} = PodFetch.open_quarantine(root)
    on_exit(fn -> PodFetch.close(q) end)
    :ok = PodFetch.fetch_forge(q, forge, auth: false, allow_file: true)

    %{
      tmp: tmp,
      forge: forge,
      seed: seed,
      pod: pod,
      base: base,
      head: head,
      root: root,
      q: q
    }
  end

  # (No quote in test names here: the tmp dir takes the name, and a quoted path is refused.)
  describe "fetch" do
    test "the head of the pod lands as one pack holding only what the forge lacks", ctx do
      before = packed(ctx.q)
      assert has_object?(ctx.q, ctx.base)

      assert {:ok, sha} = PodFetch.fetch(ctx.q, ctx.pod, "HEAD")
      assert sha == ctx.head

      # Exactly the delta (commit, tree, blob), in one more pack, nothing loose.
      after_fetch = packed(ctx.q)
      assert after_fetch.packs == before.packs + 1
      assert after_fetch.objects == before.objects + 3
      assert after_fetch.loose =~ ~r/^count: 0$/m
    end

    test "many small objects still arrive as a single pack", ctx do
      files = for i <- 1..150, do: {"f#{i}.txt", "content #{i}\n"}
      head = commit(ctx.pod, files)
      before = packed(ctx.q)

      assert {:ok, ^head} = PodFetch.fetch(ctx.q, ctx.pod, "HEAD")
      after_fetch = packed(ctx.q)
      assert after_fetch.packs == before.packs + 1
      assert after_fetch.loose =~ ~r/^count: 0$/m
    end

    test "a branch is fetched as a branch, never shadowed by a tag of the same name", ctx do
      {_, 0} = g(ctx.pod, ["branch", "work", ctx.head])
      {_, 0} = g(ctx.pod, ["tag", "work", ctx.base])
      assert {:ok, sha} = PodFetch.fetch(ctx.q, ctx.pod, "work")
      assert sha == ctx.head
    end

    test "a ref naming anything but a commit is refused", ctx do
      path = Path.join(ctx.tmp, "blob-content")
      File.write!(path, "just a blob\n")
      {blob, 0} = g(ctx.pod, ["hash-object", "-w", path])
      File.write!(Path.join([ctx.pod, ".git", "refs", "heads", "blob"]), blob)
      assert {:error, {:not_a_commit, "blob"}} = PodFetch.fetch(ctx.q, ctx.pod, "blob")
    end

    test "an object that fails the reception checks is refused by name", ctx do
      bad_commit(ctx, ctx.pod)
      assert {:error, {:fsck_refused, _}} = PodFetch.fetch(ctx.q, ctx.pod, "bad")
    end

    test "an object larger than the file-size bound is refused", ctx do
      commit(ctx.pod, "big.bin", :crypto.strong_rand_bytes(3 * 1024 * 1024))

      assert {:error, {:resource_limit, _}} =
               PodFetch.fetch(ctx.q, ctx.pod, "HEAD", limits: [fsize: 512 * 1024])
    end

    test "a pod without any commit has no ref to hand over", ctx do
      empty = Path.join(ctx.tmp, "empty")
      {_, 0} = git(["init", "-q", "-b", "main", empty])
      assert {:error, {:ref_not_found, _}} = PodFetch.fetch(ctx.q, empty, "HEAD")
    end

    test "a plain directory is not a repository, whatever its name", ctx do
      plain = Path.join(ctx.tmp, "fsck-tools")
      File.mkdir_p!(plain)
      assert {:error, {:source_not_a_repository, _}} = PodFetch.fetch(ctx.q, plain, "HEAD")
    end
  end

  describe "a pod repository that points outside itself hands over nothing" do
    test "borrowed objects (alternates)", ctx do
      {secret, secret_sha} = repo_with_secret(ctx, "secret")
      alternates = Path.join([ctx.pod, ".git", "objects", "info", "alternates"])
      File.write!(alternates, Path.join([secret, ".git", "objects"]) <> "\n")
      {_, 0} = g(ctx.pod, ["update-ref", "refs/heads/steal", secret_sha])

      {naive, 0} = naive_fetch(ctx, ctx.pod, "refs/heads/steal")
      assert has_object?(naive, secret_sha)

      assert {:error, {:source_incomplete, _}} = PodFetch.fetch(ctx.q, ctx.pod, "steal")
      refute has_object?(ctx.q, secret_sha)
    end

    test "a gitfile .git naming another repository", ctx do
      {other, other_sha} = repo_with_secret(ctx, "other")
      pod2 = Path.join(ctx.tmp, "pod2")
      File.mkdir_p!(pod2)
      File.write!(Path.join(pod2, ".git"), "gitdir: #{other}/.git\n")

      {naive, 0} = naive_fetch(ctx, pod2, "HEAD")
      assert has_object?(naive, other_sha)

      assert {:error, {:source_not_a_repository, _}} = PodFetch.fetch(ctx.q, pod2, "HEAD")
      refute has_object?(ctx.q, other_sha)
    end

    test "a .git that is a symlink to another repository", ctx do
      {other, other_sha} = repo_with_secret(ctx, "other")
      pod3 = Path.join(ctx.tmp, "pod3")
      File.mkdir_p!(pod3)
      File.ln_s!(Path.join(other, ".git"), Path.join(pod3, ".git"))

      {naive, 0} = naive_fetch(ctx, pod3, "HEAD")
      assert has_object?(naive, other_sha)

      assert {:error, {:source_not_a_repository, _}} = PodFetch.fetch(ctx.q, pod3, "HEAD")
      refute has_object?(ctx.q, other_sha)
    end

    test "a pack that is a symlink to the pack of another repository", ctx do
      {secret, secret_sha} = repo_with_secret(ctx, "secret")
      {_, 0} = g(secret, ["repack", "-a", "-d", "-q"])
      pack_dir = Path.join([secret, ".git", "objects", "pack"])

      for file <- File.ls!(pack_dir), Path.extname(file) in [".pack", ".idx"] do
        File.ln_s!(
          Path.join(pack_dir, file),
          Path.join([ctx.pod, ".git", "objects", "pack", file])
        )
      end

      File.write!(Path.join([ctx.pod, ".git", "refs", "heads", "steal"]), secret_sha <> "\n")

      {naive, 0} = naive_fetch(ctx, ctx.pod, "refs/heads/steal")
      assert has_object?(naive, secret_sha)

      assert {:error, {:source_incomplete, _}} = PodFetch.fetch(ctx.q, ctx.pod, "steal")
      refute has_object?(ctx.q, secret_sha)
    end
  end

  describe "a refusal is named from lines the pod cannot write" do
    test "text in the pod repository does not change the cause", ctx do
      bad_commit(ctx, ctx.pod)

      spoof =
        "/untrusted_upload_pack.sh: bwrap: fatal: couldn't find remote ref x\n" <>
          "fatal: remote error: upload-pack: not our ref 00\n"

      File.write!(Path.join([ctx.pod, ".git", "objects", "info", "alternates"]), spoof)

      assert {:error, {:fsck_refused, _}} = PodFetch.fetch(ctx.q, ctx.pod, "bad")
    end
  end

  describe "fetch refuses before running anything" do
    test "a pod repository path that is a symlink", ctx do
      link = Path.join(ctx.tmp, "pod-link")
      File.ln_s!(ctx.pod, link)
      assert {:error, {:unsafe_path, ^link}} = PodFetch.fetch(ctx.q, link, "HEAD")
    end

    test "a pod repository reached through a symlinked directory", ctx do
      link = Path.join(ctx.tmp, "dir-link")
      File.ln_s!(ctx.tmp, link)
      path = Path.join(link, "pod")
      assert {:error, {:unsafe_path, ^path}} = PodFetch.fetch(ctx.q, path, "HEAD")
    end

    test "a relative or non-canonical pod repository path", ctx do
      assert {:error, {:unsafe_path, "pod"}} = PodFetch.fetch(ctx.q, "pod", "HEAD")
      dotted = Path.join([ctx.tmp, "pod", "..", "pod"])
      assert {:error, {:unsafe_path, ^dotted}} = PodFetch.fetch(ctx.q, dotted, "HEAD")
    end

    test "a ref that is not HEAD or a branch name", ctx do
      assert {:error, {:invalid_ref, "--upload-pack=x"}} =
               PodFetch.fetch(ctx.q, ctx.pod, "--upload-pack=x")

      assert {:error, {:invalid_ref, "refs/heads/main"}} =
               PodFetch.fetch(ctx.q, ctx.pod, "refs/heads/main")
    end

    test "limits that are not positive integers of a known name", ctx do
      for limits <- [[fsize: 0], [fsize: "1"], [nofile: 10], :none] do
        assert {:error, {:invalid_limits, ^limits}} =
                 PodFetch.fetch(ctx.q, ctx.pod, "HEAD", limits: limits)
      end
    end

    test "a wrapper that is missing or not executable", ctx do
      plain = Path.join(ctx.tmp, "not-exec.sh")
      File.write!(plain, "#!/bin/sh\n")

      for wrapper <- [plain, Path.join(ctx.tmp, "absent.sh")] do
        assert {:error, {:wrapper_unavailable, ^wrapper}} =
                 PodFetch.fetch(ctx.q, ctx.pod, "HEAD", wrapper: wrapper)
      end
    end
  end

  describe "quarantines" do
    test "two quarantines are distinct, random and private", ctx do
      {:ok, q2} = PodFetch.open_quarantine(ctx.root)
      assert q2 != ctx.q
      assert Path.basename(q2) =~ ~r/\Aq-[0-9a-f]{32}\.git\z/

      for dir <- [ctx.root, Path.dirname(q2)] do
        assert {:ok, %File.Stat{mode: mode}} = File.stat(dir)
        assert Bitwise.band(mode, 0o777) == 0o700
      end

      PodFetch.close(q2)
    end

    test "closing a quarantine removes it, whatever it holds", ctx do
      {:ok, _} = PodFetch.fetch(ctx.q, ctx.pod, "HEAD")
      assert :ok = PodFetch.close(ctx.q)
      refute File.exists?(ctx.q)
    end

    test "close refuses anything that is not a quarantine", ctx do
      assert {:error, {:not_a_quarantine, _}} = PodFetch.close(ctx.pod)

      assert {:error, {:not_a_quarantine, _}} =
               PodFetch.close("q-" <> String.duplicate("0", 32) <> ".git")

      assert File.dir?(ctx.pod)
    end

    test "with_quarantine removes it even when the gesture raises", ctx do
      parent = self()

      assert_raise RuntimeError, fn ->
        PodFetch.with_quarantine(ctx.root, fn q ->
          send(parent, {:q, q})
          raise "gesture failed"
        end)
      end

      assert_received {:q, q}
      refute File.exists?(q)
    end

    test "with_quarantine names a quarantine that cannot be opened" do
      assert {:error, {:quarantine_unavailable, {:unsafe_path, "relative"}}} =
               PodFetch.with_quarantine("relative", fn _ -> :never end)
    end

    test "the sweep removes earlier boots and keeps this one, in use or not", ctx do
      earlier =
        Path.join([
          ctx.root,
          "boot-0000000000000000",
          "q-" <> String.duplicate("a", 32) <> ".git"
        ])

      File.mkdir_p!(earlier)
      keep = Path.join(ctx.root, "not-a-boot")
      File.mkdir_p!(keep)

      assert :ok = PodFetch.sweep_quarantines(ctx.root)

      refute File.exists?(Path.dirname(earlier))
      assert File.dir?(ctx.q)
      assert File.dir?(keep)
    end

    test "the sweep keeps the directory of a live node, and removes that of a dead one", ctx do
      live = Path.join(ctx.root, "boot-1111111111111111")
      dead = Path.join(ctx.root, "boot-2222222222222222")

      for dir <- [live, dead],
          do: File.mkdir_p!(Path.join(dir, "q-" <> String.duplicate("b", 32) <> ".git"))

      # pid 1 is always alive; a pid past the kernel's maximum never is.
      File.write!(Path.join(live, "pid"), "1")
      File.write!(Path.join(dead, "pid"), "99999999")

      assert :ok = PodFetch.sweep_quarantines(ctx.root)

      assert File.dir?(live)
      refute File.exists?(dead)
    end

    test "old quarantines go from every boot directory, a live one too (a reused pid)", ctx do
      live = Path.join(ctx.root, "boot-3333333333333333")
      old_q = Path.join(live, "q-" <> String.duplicate("c", 32) <> ".git")
      new_q = Path.join(live, "q-" <> String.duplicate("d", 32) <> ".git")
      for q <- [old_q, new_q], do: File.mkdir_p!(q)
      File.write!(Path.join(live, "pid"), "1")
      :ok = File.touch(old_q, System.os_time(:second) - 7_200)

      assert :ok = PodFetch.sweep_quarantines(ctx.root)

      refute File.exists?(old_q)
      assert File.dir?(new_q)
    end

    test "a boot directory still being made is left alone until it is old", ctx do
      young = Path.join(ctx.root, ".new-boot-4444444444444444")
      old = Path.join(ctx.root, ".new-boot-5555555555555555")
      for dir <- [young, old], do: File.mkdir_p!(dir)
      :ok = File.touch(old, System.os_time(:second) - 7_200)

      assert :ok = PodFetch.sweep_quarantines(ctx.root)

      assert File.dir?(young)
      refute File.exists?(old)
    end

    test "the first quarantines of a boot, opened at once, all open, and leave no attempt", ctx do
      root = Path.join(ctx.tmp, "fresh-root")

      results =
        1..20
        |> Task.async_stream(fn _ -> PodFetch.open_quarantine(root) end, max_concurrency: 20)
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.all?(results, &match?({:ok, _}, &1)), inspect(results)
      [boot] = Path.wildcard(Path.join(root, "boot-*"))
      assert File.read!(Path.join(boot, "pid")) == System.pid()
      refute Enum.any?(File.ls!(root), &String.starts_with?(&1, ".new-"))

      for {:ok, q} <- results, do: PodFetch.close(q)
    end

    test "the sweep removes the own quarantines of this node once older than any gesture", ctx do
      {:ok, old} = PodFetch.open_quarantine(ctx.root)
      two_hours_ago = System.os_time(:second) - 7_200
      :ok = File.touch(old, two_hours_ago)

      assert :ok = PodFetch.sweep_quarantines(ctx.root)

      refute File.exists?(old)
      assert File.dir?(ctx.q)
    end

    test "a relative or non-canonical root is refused", ctx do
      assert {:error, {:unsafe_path, _}} = PodFetch.open_quarantine("quarantine")

      assert {:error, {:unsafe_path, _}} =
               PodFetch.open_quarantine(Path.join(ctx.tmp, "a/../q"))

      assert {:error, {:unsafe_path, _}} = PodFetch.sweep_quarantines("quarantine")
    end
  end

  describe "the forge in a quarantine" do
    test "it holds what the forge has, branches under refs/forge/* and tags", ctx do
      {_, 0} = g(ctx.seed, ["tag", "v1", ctx.base])
      {_, 0} = g(ctx.seed, ["push", "-q", ctx.forge, "v1"])
      :ok = PodFetch.fetch_forge(ctx.q, ctx.forge, auth: false, allow_file: true)

      {refs, 0} = g(ctx.q, ["for-each-ref", "--format=%(refname) %(objectname)"])
      assert refs =~ "refs/forge/main #{ctx.base}"
      assert refs =~ "refs/tags/v1 #{ctx.base}"
      refute refs =~ ctx.head
    end

    test "only http or https is a forge, unless a local path is asked for", ctx do
      for url <- [ctx.forge, "file://" <> ctx.forge, "ext::sh -c x", "--upload-pack=x"] do
        assert {:error, {:unsafe_forge_url, ^url}} =
                 PodFetch.fetch_forge(ctx.q, url, auth: false, allow_file: false)
      end

      assert {:error, {:unsafe_forge_url, _}} =
               PodFetch.fetch_forge(ctx.q, "http://user:tok@forge/o/r.git", auth: false)
    end

    test "a forge that cannot be read is named, with the end of what git said", ctx do
      absent = Path.join(ctx.tmp, "absent.git")

      assert {:error, {:forge_fetch_failed, _rc, out}} =
               PodFetch.fetch_forge(ctx.q, absent, auth: false, allow_file: true)

      assert out =~ "absent.git"
    end

    test "the quarantine path is checked before anything runs", ctx do
      assert {:error, {:unsafe_path, "q.git"}} =
               PodFetch.fetch_forge("q.git", ctx.forge, auth: false, allow_file: true)
    end
  end

  describe "a few branches, or a few commits, of the forge" do
    # Beside main (tagged v1), an orphan workshop branch, tagged w1, sharing nothing with main.
    setup ctx do
      {_, 0} = g(ctx.seed, ["tag", "v1", ctx.base])
      {_, 0} = g(ctx.seed, ["checkout", "-q", "--orphan", "workshop"])
      {_, 0} = g(ctx.seed, ["rm", "-rfq", "."])
      workshop = commit(ctx.seed, "archive.bin", "lourd\n")
      {_, 0} = g(ctx.seed, ["tag", "w1", workshop])
      {_, 0} = g(ctx.seed, ["push", "-q", ctx.forge, "workshop", "v1", "w1"])
      {:ok, q} = PodFetch.open_quarantine(ctx.root)
      on_exit(fn -> PodFetch.close(q) end)
      %{few_q: q, workshop: workshop}
    end

    defp refs(q) do
      {refs, 0} = g(q, ["for-each-ref", "--format=%(refname)"])
      String.split(refs, "\n", trim: true)
    end

    test "the branches named, and the tags that point into them; no other branch", ctx do
      opts = [auth: false, allow_file: true]

      assert :ok = PodFetch.fetch_forge(ctx.few_q, ctx.forge, [branches: ["main"]] ++ opts)
      assert refs(ctx.few_q) == ["refs/forge/main", "refs/tags/v1"]
      assert has_object?(ctx.few_q, ctx.base)
      refute has_object?(ctx.few_q, ctx.workshop)
    end

    test "a commit named by its id, with its history, pinned by name; no tag", ctx do
      opts = [auth: false, allow_file: true]

      assert :ok = PodFetch.fetch_forge(ctx.few_q, ctx.forge, [commits: [ctx.workshop]] ++ opts)
      assert refs(ctx.few_q) == ["refs/pinned/#{ctx.workshop}"]
      assert has_object?(ctx.few_q, ctx.workshop)
      refute has_object?(ctx.few_q, ctx.base)
    end

    test "names are checked before anything runs; a missing branch fails the fetch", ctx do
      opts = [auth: false, allow_file: true]
      fetch = &PodFetch.fetch_forge(ctx.few_q, ctx.forge, &1 ++ opts)

      assert {:error, {:invalid_option, :branches}} = fetch.(branches: [])
      both = [branches: ["main"], commits: [ctx.base]]
      assert {:error, {:invalid_option, :branches}} = fetch.(both)
      assert {:error, {:invalid_option, :commits}} = fetch.(branch: "main", commits: [ctx.base])
      assert {:error, {:invalid_ref, "-x"}} = fetch.(branches: ["main", "-x"])
      assert {:error, {:invalid_object_id, "main"}} = fetch.(commits: ["main"])
      assert refs(ctx.few_q) == []

      assert {:error, {:forge_fetch_failed, _, _}} = fetch.(branches: ["absent"])
    end
  end

  describe "the tip of one branch, without its blobs" do
    # The forge filters what it sends, as Gitea does; a second commit makes a history to leave out.
    setup ctx do
      {_, 0} = g(ctx.forge, ["config", "uploadpack.allowFilter", "true"])
      tip = commit(ctx.seed, [{"base.txt", "base, revue\n"}, {"heavy.bin", "lourd\n"}])
      {_, 0} = g(ctx.seed, ["push", "-q", ctx.forge, "main"])
      {:ok, q} = PodFetch.open_quarantine(ctx.root)
      on_exit(fn -> PodFetch.close(q) end)
      blob = fn path -> String.trim(elem(g(ctx.forge, ["rev-parse", "#{tip}:#{path}"]), 0)) end
      %{tip_q: q, tip: tip, notes: blob.("base.txt"), heavy: blob.("heavy.bin")}
    end

    test "the tip commit and its trees only, then the one blob asked for", ctx do
      opts = [auth: false, allow_file: true]
      q = ctx.tip_q

      assert :ok = PodFetch.fetch_forge(q, ctx.forge, [branch: "main", tip_only: true] ++ opts)
      {head, 0} = g(q, ["rev-parse", "refs/forge/main"])
      assert String.trim(head) == ctx.tip
      assert has_object?(q, ctx.tip)
      {tree, 0} = g(q, ["rev-parse", "#{ctx.tip}^{tree}"])
      assert has_object?(q, String.trim(tree))
      refute has_object?(q, ctx.base)
      refute has_object?(q, ctx.notes)
      refute has_object?(q, ctx.heavy)

      assert :ok = PodFetch.fetch_forge_object(q, ctx.forge, ctx.notes, opts)
      assert {"base, revue\n", 0} = g(q, ["cat-file", "blob", ctx.notes])
      refute has_object?(q, ctx.heavy)
    end

    test "tip_only names one branch; an object is named by its id", ctx do
      opts = [auth: false, allow_file: true]

      assert {:error, {:invalid_option, :tip_only}} =
               PodFetch.fetch_forge(ctx.tip_q, ctx.forge, [tip_only: true] ++ opts)

      for oid <- ["main", "--upload-pack=x", String.duplicate("g", 40)] do
        assert {:error, {:invalid_object_id, ^oid}} =
                 PodFetch.fetch_forge_object(ctx.tip_q, ctx.forge, oid, opts)
      end

      assert {:error, {:unsafe_forge_url, _}} =
               PodFetch.fetch_forge_object(ctx.tip_q, ctx.forge, ctx.notes,
                 auth: false,
                 allow_file: false
               )
    end
  end

  describe "the whole forge, without its blobs" do
    # The forge filters what it sends; its second commit changes a file and keeps a heavy one.
    setup ctx do
      {_, 0} = g(ctx.forge, ["config", "uploadpack.allowFilter", "true"])
      tip = commit(ctx.seed, [{"base.txt", "base, revue\n"}, {"heavy.bin", "lourd\n"}])
      {_, 0} = g(ctx.seed, ["push", "-q", ctx.forge, "main"])
      {:ok, q} = PodFetch.open_quarantine(ctx.root)
      on_exit(fn -> PodFetch.close(q) end)
      :ok = PodFetch.fetch_forge(q, ctx.forge, auth: false, allow_file: true, blobs: false)
      blob = fn rev -> String.trim(elem(g(ctx.forge, ["rev-parse", rev]), 0)) end

      %{
        bare_q: q,
        tip: tip,
        old: blob.("#{ctx.base}:base.txt"),
        new: blob.("#{tip}:base.txt"),
        heavy: blob.("#{tip}:heavy.bin")
      }
    end

    test "every commit and tree of every branch, no blob", ctx do
      q = ctx.bare_q
      {refs, 0} = g(q, ["for-each-ref", "--format=%(refname) %(objectname)"])
      assert refs =~ "refs/forge/main #{ctx.tip}"
      assert has_object?(q, ctx.base)
      assert has_object?(q, String.trim(elem(g(q, ["rev-parse", "#{ctx.base}^{tree}"]), 0)))
      refute has_object?(q, ctx.old)
      refute has_object?(q, ctx.new)
      refute has_object?(q, ctx.heavy)
    end

    test "the commit of the pod arrives alone, its links to blobs of the forge held there", ctx do
      {_, 0} = g(ctx.pod, ["fetch", "-q", ctx.forge, "main"])
      {_, 0} = g(ctx.pod, ["reset", "-q", "--hard", ctx.tip])
      head = commit(ctx.pod, "work.txt", "work on the tip\n")
      before = packed(ctx.bare_q)

      assert {:ok, ^head} = PodFetch.fetch(ctx.bare_q, ctx.pod, "HEAD")
      # The commit, its tree, its new blob: the heavy file it keeps stayed on the forge.
      assert packed(ctx.bare_q).objects == before.objects + 3
      refute has_object?(ctx.bare_q, ctx.heavy)
    end

    test "an object the pod sends is checked once received, and refused by name", ctx do
      bad_commit(ctx, ctx.pod)
      assert {:error, {:fsck_refused, out}} = PodFetch.fetch(ctx.bare_q, ctx.pod, "bad")
      assert out =~ "missingEmail"
    end

    test "a change of a long file of the forge arrives whole, its old version left there", ctx do
      %{old: old, head: head, new: new} = change_long_file(ctx)

      # The control: the fetch asks for a thin pack, and the pod sends the change as a delta
      # against the old version, which only the forge has.
      {out, rc} = naive_partial_fetch(ctx)
      assert rc != 0
      assert out =~ ~r/could not fetch #{old} from promisor remote/

      before = packed(ctx.bare_q)
      assert {:ok, ^head} = PodFetch.fetch(ctx.bare_q, ctx.pod, "HEAD")
      assert {_, 0} = g(ctx.bare_q, ["cat-file", "-e", new])
      refute has_object?(ctx.bare_q, old)
      refute has_object?(ctx.bare_q, ctx.heavy)
      # The commit, its tree, the new version, in one more pack, no keep left behind.
      assert packed(ctx.bare_q).objects == before.objects + 3
      assert Path.wildcard(Path.join([ctx.bare_q, "objects", "pack", "*.keep"])) == []
    end

    test "a malformed object on top of such a change is still refused, and no ref is written",
         ctx do
      %{head: head} = change_long_file(ctx)
      {tree, 0} = g(ctx.pod, ["rev-parse", "#{head}^{tree}"])
      bad_commit_on(ctx, ctx.pod, String.trim(tree), head)

      assert {:error, {:fsck_refused, out}} = PodFetch.fetch(ctx.bare_q, ctx.pod, "bad")
      assert out =~ "missingEmail"
      assert {_, rc} = g(ctx.bare_q, ["rev-parse", "--verify", "-q", "refs/pod/head"])
      assert rc != 0
    end

    test "an object larger than the file-size bound is still a resource limit", ctx do
      commit(ctx.pod, "big.bin", :crypto.strong_rand_bytes(3 * 1024 * 1024))

      assert {:error, {:resource_limit, _}} =
               PodFetch.fetch(ctx.bare_q, ctx.pod, "HEAD", limits: [fsize: 512 * 1024])
    end

    test "a pod without any commit has no ref to hand over here either", ctx do
      empty = Path.join(ctx.tmp, "empty")
      {_, 0} = git(["init", "-q", "-b", "main", empty])
      assert {:error, {:ref_not_found, _}} = PodFetch.fetch(ctx.bare_q, empty, "HEAD")
      assert {:error, {:ref_not_found, _}} = PodFetch.fetch(ctx.bare_q, ctx.pod, "absent")
    end

    test "the blobs asked for, and only them; then the whole forge again", ctx do
      opts = [auth: false, allow_file: true]
      q = ctx.bare_q

      assert :ok = PodFetch.fetch_forge_objects(q, ctx.forge, [ctx.old, ctx.new, ctx.old], opts)
      assert {"base\n", 0} = g(q, ["cat-file", "blob", ctx.old])
      assert {"base, revue\n", 0} = g(q, ["cat-file", "blob", ctx.new])
      refute has_object?(q, ctx.heavy)

      assert :ok = PodFetch.fetch_forge(q, ctx.forge, [refetch: true] ++ opts)
      assert {"lourd\n", 0} = g(q, ["cat-file", "blob", ctx.heavy])
    end

    test "a list of objects is checked before anything runs; refetch is a whole copy", ctx do
      opts = [auth: false, allow_file: true]

      assert {:error, {:invalid_object_id, "main"}} =
               PodFetch.fetch_forge_objects(ctx.bare_q, ctx.forge, [ctx.old, "main"], opts)

      refute has_object?(ctx.bare_q, ctx.old)
      assert :ok = PodFetch.fetch_forge_objects(ctx.bare_q, ctx.forge, [], opts)

      both = [[refetch: true, blobs: false], [refetch: true, branch: "main", tip_only: true]]

      for bad <- both do
        assert {:error, {:invalid_option, :refetch}} =
                 PodFetch.fetch_forge(ctx.bare_q, ctx.forge, bad ++ opts)
      end
    end
  end

  describe "a refusal is named for its cause" do
    # What the engine's git printed when a delta base was missing from a copy without blobs
    # (fleet.log, 2026-11-11 00:49:53).
    @promisor_miss """
    warning: lazy fetching disabled; some objects may not be available
    fatal: could not fetch 8af5b7a8334d8b7c67c4f2d2bf2334983fd03a9f from promisor remote
    fatal: fetch-pack: invalid index-pack output
    """

    test "an object missing from the copy is no resource limit" do
      assert {:object_missing_from_copy, _} = PodFetch.classify_failure(@promisor_miss, 128)

      others = [
        "fatal: pack has 1 unresolved delta\nfatal: fetch-pack: invalid index-pack output\n",
        "fatal: missing blob object '#{String.duplicate("1", 40)}'\n"
      ]

      for out <- others do
        assert {:object_missing_from_copy, _} = PodFetch.classify_failure(out, 128)
      end
    end

    test "an index-pack killed by a bound is one, by the generic line or by its signal" do
      assert {:resource_limit, _} =
               PodFetch.classify_failure("fatal: fetch-pack: invalid index-pack output\n", 128)

      assert {:resource_limit, _} =
               PodFetch.classify_failure(
                 "error: index-pack died of signal 25\nfatal: index-pack failed\n",
                 128
               )
    end

    test "a line the sandbox printed names nothing" do
      out = "sandbox| fatal: could not fetch #{String.duplicate("a", 40)} from promisor remote\n"
      assert {:pod_fetch_failed, 1, _} = PodFetch.classify_failure(out, 1)
    end
  end

  describe "one branch of the forge, read without a transfer" do
    test "the head of the branch, and nil for a branch the forge lacks; no object moves", ctx do
      {:ok, empty} = PodFetch.open_quarantine(ctx.root)
      on_exit(fn -> PodFetch.close(empty) end)
      opts = [auth: false, allow_file: true]

      assert {:ok, base} = PodFetch.forge_branch_head(empty, ctx.forge, "main", opts)
      assert base == ctx.base
      assert {:ok, nil} = PodFetch.forge_branch_head(empty, ctx.forge, "absent", opts)
      assert %{packs: 0, objects: 0} = packed(empty)
    end

    test "no repository at all: the head is read from nowhere, nothing made for it", ctx do
      opts = [auth: false, allow_file: true]

      assert {:ok, base} = PodFetch.forge_branch_head(nil, ctx.forge, "main", opts)
      assert base == ctx.base
      assert {:ok, nil} = PodFetch.forge_branch_head(nil, ctx.forge, "absent", opts)
    end

    test "only the exact branch: a longer ref ending with its name does not answer", ctx do
      {_, 0} = g(ctx.seed, ["push", "-q", ctx.forge, "#{ctx.base}:refs/heads/x/feat"])

      assert {:ok, nil} =
               PodFetch.forge_branch_head(ctx.q, ctx.forge, "feat", auth: false, allow_file: true)
    end

    test "the forge URL and the quarantine are checked as for a fetch", ctx do
      assert {:error, {:unsafe_forge_url, _}} =
               PodFetch.forge_branch_head(ctx.q, "http://user:tok@forge/o/r.git", "main",
                 auth: false
               )

      assert {:error, {:unsafe_path, "q.git"}} =
               PodFetch.forge_branch_head("q.git", ctx.forge, "main",
                 auth: false,
                 allow_file: true
               )

      absent = Path.join(ctx.tmp, "absent.git")

      assert {:error, {:forge_ls_remote_failed, _rc, out}} =
               PodFetch.forge_branch_head(ctx.q, absent, "main", auth: false, allow_file: true)

      assert out =~ "absent.git"
    end
  end

  describe "the wrapper about its own environment" do
    test "an unavailable wrapper (its argument, its bwrap) is a refusal of the engine", ctx do
      wrapper = Path.join(ctx.tmp, "old_bwrap_upload_pack.sh")

      File.write!(wrapper, """
      #!/bin/sh
      echo "untrusted_upload_pack.sh: unavailable: bubblewrap 0.8 or later required" >&2
      exit 69
      """)

      File.chmod!(wrapper, 0o755)

      assert {:error, {:wrapper_unavailable, out}} =
               PodFetch.fetch(ctx.q, ctx.pod, "HEAD", wrapper: wrapper)

      assert out =~ "bubblewrap 0.8"
    end

    test "a sandbox line never reads as a wrapper refusal", ctx do
      wrapper = Path.join(ctx.tmp, "echoing_upload_pack.sh")

      File.write!(wrapper, """
      #!/bin/sh
      echo "sandbox| untrusted_upload_pack.sh: unavailable: forged" >&2
      exit 1
      """)

      File.chmod!(wrapper, 0o755)

      assert {:error, reason} = PodFetch.fetch(ctx.q, ctx.pod, "HEAD", wrapper: wrapper)
      refute elem(reason, 0) == :wrapper_unavailable
    end
  end
end
