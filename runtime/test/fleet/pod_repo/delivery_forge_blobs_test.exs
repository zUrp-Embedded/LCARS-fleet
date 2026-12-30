defmodule Fleet.PodRepo.DeliveryForgeBlobsTest do
  @moduledoc """
  On a forge that filters what it sends (`uploadpack.allowFilter`, as Gitea does), a delivery copies
  the forge's commits and trees without its blobs: a heavy file that no commit of the delivery
  touches never enters the quarantine. Each reader brings what it reads: the gate the old contents
  its diffs render (a change, a move, a merge of the base), the doc bound both sides of what it
  measures, the listing every size. On a forge that does not filter, the copy is whole, and nothing
  is pushed unjudged.
  """
  # Serial: the push seam is application configuration.
  use ExUnit.Case, async: false

  alias Fleet.PodRepo.Delivery
  alias Fleet.Workflow.{Deliverable, DocBound}

  @moduletag :tmp_dir
  @moduletag :requires_git
  @moduletag :requires_bwrap
  @moduletag :requires_prlimit

  @git_env [
    {"GIT_CONFIG_NOSYSTEM", "1"},
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_NO_LAZY_FETCH", "1"}
  ]
  @engineer "engineer@lcars.local"
  @heavy_bytes 3 * 1024 * 1024
  @old_lines Enum.map_join(1..8, "", &"ligne #{&1}\n")

  defp git(args), do: System.cmd("git", args, stderr_to_stdout: true, env: @git_env)
  defp g(dir, args), do: git(["-C", dir] ++ args)

  defp rev(dir, name) do
    {out, 0} = g(dir, ["rev-parse", "--verify", name])
    String.trim(out)
  end

  defp holds?(repo, oid), do: match?({_, 0}, g(repo, ["cat-file", "-e", oid]))

  defp commit(dir, files, message \\ "c") do
    for {path, content} <- files do
      full = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, content)
    end

    {_, 0} = g(dir, ["add", "-A"])

    {_, 0} =
      g(dir, ["-c", "user.email=#{@engineer}", "-c", "user.name=e", "commit", "-qm", message])

    rev(dir, "HEAD")
  end

  # Built here, never written whole in this file: a delivery's own scan would see it.
  defp secret, do: "sk-" <> "ant-" <> String.duplicate("Q7", 12)

  # A forge whose `main` carries a heavy file (a corpus of data, as an atelier holds) beside a text
  # file, and a pod's clone of it. `filter` says whether the forge filters what it sends.
  defp forge(tmp, filter) do
    forge = Path.join(tmp, "forge.git")
    {_, 0} = git(["init", "-q", "--bare", "-b", "main", forge])
    {_, 0} = g(forge, ["config", "uploadpack.allowFilter", to_string(filter)])
    seed = Path.join(tmp, "seed")
    {_, 0} = git(["init", "-q", "-b", "main", seed])

    base =
      commit(seed, [
        {"corpus/m101/frame.fits", :crypto.strong_rand_bytes(@heavy_bytes)},
        {"notes.md", "# notes\n"},
        {"docs/guide.md", @old_lines},
        {"README.md", "# demo\n"}
      ])

    {_, 0} = g(seed, ["push", "-q", forge, "main"])
    pod = Path.join(tmp, "pod")
    {_, 0} = git(["clone", "-q", forge, pod])

    %{
      tmp: tmp,
      forge: forge,
      seed: seed,
      pod: pod,
      base: base,
      heavy: rev(forge, "main:corpus/m101/frame.fits"),
      old: rev(forge, "main:docs/guide.md"),
      scratch: Path.join(tmp, "scratch")
    }
  end

  defp opts(ctx, extra \\ %{}) do
    Map.merge(
      %{
        mode: :git_native,
        workspace: ctx.pod,
        base_sha: ctx.base,
        allowed_emails: [@engineer],
        remote: ctx.forge,
        target_branch: "feat/1-engineer",
        delivery_opts: [scratch_root: ctx.scratch]
      },
      extra
    )
  end

  # The guide on the forge, one line rewritten.
  defp guide(line, by), do: String.replace(@old_lines, line, by)

  @plan_lines Enum.map_join(1..300, "", &"ligne #{&1} d'un plan publié\n")

  # A long document published on the forge after the pod's clone, the pod brought up to it, then
  # one line of it rewritten by the pod: sent as a delta against its old version (a thin pack),
  # the change would need a blob a copy of the forge without blobs does not hold. The new base,
  # the head, and the old version's blob.
  defp change_long_doc(ctx) do
    base = commit(ctx.seed, [{"docs/plan.md", @plan_lines}])
    {_, 0} = g(ctx.seed, ["push", "-q", ctx.forge, "main"])
    {_, 0} = g(ctx.pod, ["fetch", "-q", "origin"])
    {_, 0} = g(ctx.pod, ["reset", "-q", "--hard", "origin/main"])
    rewritten = String.replace(@plan_lines, "ligne 150 ", "ligne 150 revue ")
    head = commit(ctx.pod, [{"docs/plan.md", rewritten}])
    %{base: base, head: head, old: rev(ctx.forge, "main:docs/plan.md")}
  end

  defp delivered(ctx),
    do: elem(g(ctx.forge, ["rev-parse", "--verify", "-q", "feat/1-engineer"]), 0)

  # What the quarantine holds once judged, when the push leaves it: the push runs there.
  defp watch_push(oids) do
    test = self()

    runner = fn args, run_opts ->
      q = Keyword.fetch!(run_opts, :cd)
      send(test, {:quarantine, Map.new(oids, fn {name, oid} -> {name, holds?(q, oid)} end)})
      Fleet.Credentials.Shell.git(args, run_opts)
    end

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :workflow_git_push_runner, runner)
  end

  describe "a publication, on a forge that filters" do
    setup %{tmp_dir: tmp}, do: forge(tmp, true)

    test "a small change: the heavy file stays on the forge, the commit is pushed", ctx do
      head = commit(ctx.pod, [{"notes.md", "# notes\n\nUne ligne.\n"}])
      watch_push(heavy: ctx.heavy)

      assert {:ok, %{commit_sha: ^head, pushed?: true}} = Deliverable.publish(opts(ctx))
      assert_received {:quarantine, %{heavy: false}}
      assert String.trim(delivered(ctx)) == head
      # The forge still serves the heavy file whole.
      assert holds?(ctx.forge, ctx.heavy)
    end

    test "a change of a file whose old version is on the forge alone: judged, pushed", ctx do
      head = commit(ctx.pod, [{"docs/guide.md", guide("ligne 4", "ligne 4 revue")}])
      watch_push(heavy: ctx.heavy, old: ctx.old)

      assert {:ok, %{commit_sha: ^head, pushed?: true}} = Deliverable.publish(opts(ctx))
      # The gate read the old version: it was brought, and only it.
      assert_received {:quarantine, %{heavy: false, old: true}}
      assert String.trim(delivered(ctx)) == head
    end

    test "a change of a long document already on the forge: received, judged, pushed", ctx do
      %{base: base, head: head, old: old} = change_long_doc(ctx)
      watch_push(heavy: ctx.heavy, old: old)

      assert {:ok, %{commit_sha: ^head, pushed?: true}} =
               Deliverable.publish(opts(ctx, %{base_sha: base}))

      assert_received {:quarantine, %{heavy: false, old: true}}
      assert String.trim(delivered(ctx)) == head
    end

    test "the same change carrying a known secret is refused, nothing is pushed", ctx do
      changed = String.replace(@old_lines, "ligne 4", "ligne 4 KEY=\"#{secret()}\"")
      commit(ctx.pod, [{"docs/guide.md", changed}])

      assert {:error, {:secret_detected, "anthropic_key", _}} = Deliverable.publish(opts(ctx))
      assert delivered(ctx) == ""
    end

    test "a move of a file whose old version is on the forge alone: judged, pushed", ctx do
      {_, 0} = g(ctx.pod, ["mv", "docs/guide.md", "docs/manuel.md"])
      head = commit(ctx.pod, [{"docs/manuel.md", @old_lines <> "ligne 9\n"}])
      watch_push(heavy: ctx.heavy, old: ctx.old)

      assert {:ok, %{commit_sha: ^head, pushed?: true}} = Deliverable.publish(opts(ctx))
      assert_received {:quarantine, %{heavy: false, old: true}}
      assert String.trim(delivered(ctx)) == head
    end

    test "a merge of the base branch into the delivery is judged, then pushed", ctx do
      # The base moves on the forge while the pod works, on another line of the same file.
      commit(ctx.seed, [{"docs/guide.md", guide("ligne 7", "ligne 7 de main")}])
      {_, 0} = g(ctx.seed, ["push", "-q", ctx.forge, "main"])

      commit(ctx.pod, [{"docs/guide.md", guide("ligne 2", "ligne 2 du pod")}])
      {_, 0} = g(ctx.pod, ["fetch", "-q", "origin"])

      {_, 0} =
        g(ctx.pod, [
          "-c",
          "user.email=#{@engineer}",
          "-c",
          "user.name=e",
          "merge",
          "-q",
          "--no-edit",
          "origin/main"
        ])

      head = rev(ctx.pod, "HEAD")
      assert {"ligne 1\nligne 2 du pod\n" <> _, 0} = g(ctx.pod, ["show", "HEAD:docs/guide.md"])
      watch_push(heavy: ctx.heavy, old: ctx.old)

      assert {:ok, %{commit_sha: ^head, pushed?: true}} = Deliverable.publish(opts(ctx))
      # The merge was rendered against its base: the base's version of the file was read.
      assert_received {:quarantine, %{heavy: false, old: true}}
      assert String.trim(delivered(ctx)) == head
    end

    test "a merge whose parents have two merge bases is judged on the whole forge, then pushed",
         ctx do
      # Criss-cross: x and y each merge the other's first commit, then x merges y.
      x1 = commit(ctx.pod, [{"docs/guide.md", guide("ligne 1", "ligne 1 x")}])
      {_, 0} = g(ctx.pod, ["checkout", "-q", "-b", "y", ctx.base])
      y1 = commit(ctx.pod, [{"notes.md", "# notes de y\n"}])
      who = ["-c", "user.email=#{@engineer}", "-c", "user.name=e"]
      {_, 0} = g(ctx.pod, who ++ ["merge", "-q", "--no-edit", x1])
      {_, 0} = g(ctx.pod, ["checkout", "-q", "main"])
      {_, 0} = g(ctx.pod, who ++ ["merge", "-q", "--no-edit", y1])
      {_, 0} = g(ctx.pod, who ++ ["merge", "-q", "--no-edit", "y"])
      head = rev(ctx.pod, "HEAD")
      {bases, 0} = g(ctx.pod, ["merge-base", "--all", "HEAD^1", "HEAD^2"])
      assert length(String.split(bases, "\n", trim: true)) == 2
      watch_push(heavy: ctx.heavy)

      assert {:ok, %{commit_sha: ^head, pushed?: true}} = Deliverable.publish(opts(ctx))
      # No list of paths names what such a merge reads: the forge was copied whole again.
      assert_received {:quarantine, %{heavy: true}}
    end
  end

  describe "a publication, on a forge that does not filter" do
    setup %{tmp_dir: tmp}, do: forge(tmp, false)

    test "the copy is whole: a clean change is judged and pushed, a secret is refused", ctx do
      commit(ctx.pod, [{"docs/guide.md", @old_lines <> "KEY=\"#{secret()}\"\n"}])

      assert {:error, {:secret_detected, "anthropic_key", _}} = Deliverable.publish(opts(ctx))
      assert delivered(ctx) == ""

      {_, 0} = g(ctx.pod, ["reset", "-q", "--hard", ctx.base])
      head = commit(ctx.pod, [{"docs/guide.md", @old_lines <> "ligne 9\n"}])
      watch_push(heavy: ctx.heavy, old: ctx.old)

      assert {:ok, %{commit_sha: ^head, pushed?: true}} = Deliverable.publish(opts(ctx))
      assert_received {:quarantine, %{heavy: true, old: true}}
      assert String.trim(delivered(ctx)) == head
    end
  end

  describe "the doc bound, on a forge that filters" do
    setup %{tmp_dir: tmp}, do: forge(tmp, true)

    defp bound, do: DocBound.parse(%{"paths" => ["README.md", "docs/**"], "max_lines" => 10})

    defp bound_view(ctx),
      do: DocBound.view(ctx.pod, ctx.forge, bound(), scratch_root: ctx.scratch)

    test "a change of a file already on the forge, within the bound", ctx do
      head = commit(ctx.pod, [{"docs/guide.md", guide("ligne 3", "ligne 3 bis")}])

      assert {:ok, %{"head" => ^head, "bound" => %{"verdict" => "within"} = view}} =
               bound_view(ctx)

      assert DocBound.derive(%{"bound" => view}) == %{"diff_within_bound" => true}
    end

    test "a change of a long document already on the forge: received, two lines counted", ctx do
      %{head: head} = change_long_doc(ctx)

      assert {:ok, %{"head" => ^head, "bound" => %{"verdict" => "within"} = view}} =
               bound_view(ctx)

      assert DocBound.derive(%{"bound" => view}) == %{"diff_within_bound" => true}
    end

    test "a change of a file already on the forge, past the bound: its lines are counted", ctx do
      rewritten = Enum.map_join(1..8, "", &"autre #{&1}\n")
      commit(ctx.pod, [{"docs/guide.md", rewritten}])

      # Eight lines removed, eight added: sixteen for ten permitted, read from both sides.
      assert {:ok, %{"bound" => %{"verdict" => "outside", "remedy" => remedy} = view}} =
               bound_view(ctx)

      assert remedy =~ "16 lignes"
      assert DocBound.derive(%{"bound" => view}) == %{"diff_within_bound" => false}
    end
  end

  describe "the listing, on a forge that filters" do
    setup %{tmp_dir: tmp}, do: forge(tmp, true)

    test "every file tracked, with its size, a file whose blob is only on the forge included",
         ctx do
      head = commit(ctx.pod, [{"notes.md", "# notes\n\nUne ligne.\n"}])

      assert {:ok, %{head: ^head, files: files}} =
               Delivery.listing(ctx.pod, ctx.forge, [""], scratch_root: ctx.scratch)

      assert Enum.sort(files) == [
               {"README.md", 7},
               {"corpus/m101/frame.fits", @heavy_bytes},
               {"docs/guide.md", byte_size(@old_lines)},
               {"notes.md", 20}
             ]
    end
  end
end
