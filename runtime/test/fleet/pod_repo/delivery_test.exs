defmodule Fleet.PodRepo.DeliveryTest do
  @moduledoc """
  A delivery reads the forge into a quarantine of its own, then the pod's ref, and removes the
  quarantine however `fun` ends; its refusals say whether the engine or the pod failed.
  """
  use ExUnit.Case, async: true

  alias Fleet.PodRepo.Delivery

  @moduletag :tmp_dir
  @moduletag :requires_git
  @moduletag :requires_bwrap
  @moduletag :requires_prlimit

  @git_env [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]

  defp git(args), do: System.cmd("git", args, stderr_to_stdout: true, env: @git_env)
  defp g(dir, args), do: git(["-C", dir] ++ args)

  setup %{tmp_dir: tmp} do
    forge = Path.join(tmp, "forge.git")
    {_, 0} = git(["init", "-q", "--bare", "-b", "main", forge])
    pod = Path.join(tmp, "pod")
    {_, 0} = git(["init", "-q", "-b", "main", pod])
    File.write!(Path.join(pod, "a.txt"), "a\n")
    {_, 0} = g(pod, ["add", "."])
    {_, 0} = g(pod, ["-c", "user.email=a@b", "-c", "user.name=a", "commit", "-q", "-m", "a"])
    {_, 0} = g(pod, ["push", "-q", forge, "main"])
    {base, 0} = g(pod, ["rev-parse", "HEAD"])
    File.write!(Path.join(pod, "b.txt"), "b\n")
    {_, 0} = g(pod, ["add", "."])
    {_, 0} = g(pod, ["-c", "user.email=a@b", "-c", "user.name=a", "commit", "-q", "-m", "b"])
    {head, 0} = g(pod, ["rev-parse", "HEAD"])

    %{
      forge: forge,
      pod: pod,
      base: String.trim(base),
      head: String.trim(head),
      root: Path.join(tmp, "scratch")
    }
  end

  defp quarantines(ctx), do: Path.wildcard(Path.join([ctx.root, "boot-*", "q-*"]))

  test "fun sees the forge and the pinned head in one quarantine, gone afterwards", ctx do
    result =
      Delivery.with_delivery(ctx.pod, ctx.forge, "HEAD", [scratch_root: ctx.root], fn d ->
        {refs, 0} = g(d.quarantine, ["for-each-ref", "--format=%(refname) %(objectname)"])
        {d.head, refs}
      end)

    head = ctx.head
    assert {^head, refs} = result
    assert refs =~ "refs/forge/main #{ctx.base}"
    assert refs =~ "refs/pod/head #{ctx.head}"
    assert quarantines(ctx) == []
  end

  test "what the forge already has is named from the forge refs read into the quarantine", ctx do
    listed =
      Delivery.with_delivery(ctx.pod, ctx.forge, "HEAD", [scratch_root: ctx.root], fn d ->
        {out, 0} =
          g(
            d.quarantine,
            ["log", "--format=%H", d.head, "--not"] ++ Delivery.published_args()
          )

        String.split(out, "\n", trim: true)
      end)

    assert listed == [ctx.head]
  end

  test "the forge first, then only what it lacks from the pod: two packs, the delta alone", ctx do
    {forge_objects, 0} = git(["--git-dir", ctx.forge, "rev-list", "--objects", "--all"])
    forge_count = forge_objects |> String.split("\n", trim: true) |> length()

    counts =
      Delivery.with_delivery(ctx.pod, ctx.forge, "HEAD", [scratch_root: ctx.root], fn d ->
        {out, 0} = g(d.quarantine, ["count-objects", "-v"])
        out
      end)

    assert counts =~ ~r/^packs: 2$/m
    # The pod's commit, its tree and its new blob: nothing the forge already had travelled.
    assert counts =~ ~r/^in-pack: #{forge_count + 3}$/m
  end

  test "refs the pod plants under forge names never count as what the forge has", ctx do
    {_, 0} = g(ctx.pod, ["update-ref", "refs/forge/main", ctx.head])
    {_, 0} = g(ctx.pod, ["update-ref", "refs/forge/feat/1-engineer", ctx.head])
    {_, 0} = g(ctx.pod, ["tag", "planted", ctx.head])

    {refs, unpublished} =
      Delivery.with_delivery(ctx.pod, ctx.forge, "HEAD", [scratch_root: ctx.root], fn d ->
        {refs, 0} = g(d.quarantine, ["for-each-ref", "--format=%(refname) %(objectname)"])

        {log, 0} =
          g(d.quarantine, ["log", "--format=%H", d.head, "--not"] ++ Delivery.published_args())

        {refs, String.split(log, "\n", trim: true)}
      end)

    assert refs == "refs/forge/main #{ctx.base}\nrefs/pod/head #{ctx.head}\n"
    assert unpublished == [ctx.head]
  end

  test "a fun that raises leaves no quarantine", ctx do
    assert_raise RuntimeError, fn ->
      Delivery.with_delivery(ctx.pod, ctx.forge, "HEAD", [scratch_root: ctx.root], fn _ ->
        raise "boom"
      end)
    end

    assert quarantines(ctx) == []
  end

  test "an engine-side failure is delivery_unavailable, a pod-side one is pod_fetch", ctx do
    never = fn _ -> flunk("fun must not run") end
    opts = [scratch_root: ctx.root]

    assert {:error, {:delivery_unavailable, {:forge, {:unsafe_forge_url, "forge"}}}} =
             Delivery.with_delivery(ctx.pod, "forge", "HEAD", opts, never)

    assert {:error, {:delivery_unavailable, {:forge, {:forge_fetch_failed, _, _}}}} =
             Delivery.with_delivery(ctx.pod, Path.join(ctx.root, "none.git"), "HEAD", opts, never)

    assert {:error, {:delivery_unavailable, {:fetch, {:wrapper_unavailable, _}}}} =
             Delivery.with_delivery(
               ctx.pod,
               ctx.forge,
               "HEAD",
               opts ++ [wrapper: Path.join(ctx.root, "absent.sh")],
               never
             )

    assert {:error, {:pod_fetch, {:ref_not_found, _}}} =
             Delivery.with_delivery(ctx.pod, ctx.forge, "absent", opts, never)

    assert {:error, {:delivery_unavailable, {:options, {:timeout_ms, 5_000}}}} =
             Delivery.with_delivery(
               ctx.pod,
               ctx.forge,
               "HEAD",
               opts ++ [timeout_ms: 5_000],
               never
             )

    assert quarantines(ctx) == []
  end

  describe "listing/4" do
    # On top of the pod head: an output, an executable, a link, a submodule, a file elsewhere.
    setup ctx do
      audits = Path.join(ctx.pod, "audits")
      File.mkdir_p!(audits)
      File.write!(Path.join(audits, "x.json"), "{}\n")
      File.write!(Path.join(audits, "tool.sh"), "#!/bin/sh\n")
      File.chmod!(Path.join(audits, "tool.sh"), 0o755)
      File.ln_s!("/etc/passwd", Path.join(audits, "link.json"))
      File.mkdir_p!(Path.join(ctx.pod, "other"))
      File.write!(Path.join(ctx.pod, "other/y.txt"), "y\n")
      {_, 0} = g(ctx.pod, ["add", "."])
      gitlink = "160000,#{ctx.base},audits/sub"
      {_, 0} = g(ctx.pod, ["update-index", "--add", "--cacheinfo", gitlink])
      {_, 0} = g(ctx.pod, ["-c", "user.email=a@b", "-c", "user.name=a", "commit", "-qm", "c"])
      {head, 0} = g(ctx.pod, ["rev-parse", "HEAD"])
      %{head: String.trim(head)}
    end

    test "regular files under the prefixes, executables included, links and submodules not",
         ctx do
      assert {:ok, %{head: head, files: files}} =
               Delivery.listing(ctx.pod, ctx.forge, ["audits/"], scratch_root: ctx.root)

      assert head == ctx.head
      assert Enum.sort(files) == [{"audits/tool.sh", 10}, {"audits/x.json", 3}]
      assert quarantines(ctx) == []
    end

    test "the empty prefix is the whole tree; a card path is never pathspec magic", ctx do
      assert {:ok, %{files: files}} =
               Delivery.listing(ctx.pod, ctx.forge, [""], scratch_root: ctx.root)

      assert Enum.map(files, &elem(&1, 0)) |> Enum.sort() ==
               ["a.txt", "audits/tool.sh", "audits/x.json", "b.txt", "other/y.txt"]

      assert {:ok, %{files: []}} =
               Delivery.listing(ctx.pod, ctx.forge, [":(glob)**"], scratch_root: ctx.root)
    end

    test "a listing past its buffer refuses the tree of the pod, it is never cut", ctx do
      assert {:error, {:pod_listing, {:too_many_files, 16}}} =
               Delivery.listing(ctx.pod, ctx.forge, [""],
                 scratch_root: ctx.root,
                 max_listing_bytes: 16
               )

      assert quarantines(ctx) == []
    end
  end

  test "what may clear on its own, and what stays until someone fixes it" do
    unreachable = "fatal: unable to access 'http://f/r.git/': Failed to connect to f port 3000"
    denied = "fatal: unable to access 'http://f/r.git/': The requested URL returned error: 403"

    for reason <- [
          {:forge, {:timeout, 1}},
          {:forge, {:forge_fetch_failed, 128, unreachable}},
          {:forge, {:forge_fetch_failed, 128, "error: RPC failed; HTTP 502"}},
          {:forge, {:forge_fetch_failed, 128, "fatal: the remote end hung up unexpectedly"}},
          {:forge, {:forge_fetch_failed, 128, "error: gnutls_handshake() failed: x"}},
          {:forge, {:forge_fetch_failed, 128, "HTTP/2 stream 1 was not closed cleanly"}},
          {:forge, {:exit, {:port_open, :emfile}}},
          {:listing, {:timeout, 1}},
          {:listing, {:exit, {:port_open, :emfile}}}
        ] do
      assert Delivery.transient?(reason), inspect(reason)
    end

    for reason <- [
          {:forge, {:unsafe_forge_url, "x"}},
          {:forge, {:forge_fetch_failed, 128, denied}},
          {:forge, {:forge_fetch_failed, 128, "fatal: fsck error in packed object"}},
          {:forge, {:exit, {:enoent, "prlimit"}}},
          {:fetch, {:wrapper_unavailable, "x"}},
          {:quarantine, {:quarantine_root, "/x", :eacces}},
          {:options, {:timeout_ms, 5}},
          {:listing, {:listing_failed, 128, "fatal: x"}},
          {:listing, {:unparsed, "x"}}
        ] do
      refute Delivery.transient?(reason), inspect(reason)
    end
  end
end
