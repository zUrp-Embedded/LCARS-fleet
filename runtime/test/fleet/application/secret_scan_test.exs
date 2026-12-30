defmodule Fleet.Application.SecretScanTest do
  @moduledoc """
  The door of `lcars tool secret-scan` on real trees: what a publication of a TREE puts out that
  was not out before, judged by the delivery scan's own patterns.

  Each witness names the hole it closes (lot 3b, plan relu deux fois) : a path read from a patch
  (quoted names, an added line mimicking a file header), a binary blob skipped, a `++` line dropped,
  a path evaluated as code, a terminal driven by a path's control characters.
  """
  # Some witnesses inject the gate's git runner (global config): not async.
  use ExUnit.Case, async: false

  alias Fleet.Application.SecretScan
  alias Fleet.Credentials.Shell
  alias Fleet.Workflow.Deliverable

  @moduletag :tmp_dir
  @moduletag :requires_git

  @token "ghp_" <> String.duplicate("A1b2C3d4", 4)

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", ["-C", dir | args],
        env: [
          {"GIT_CONFIG_GLOBAL", "/dev/null"},
          {"GIT_CONFIG_NOSYSTEM", "1"},
          {"GIT_AUTHOR_NAME", "t"},
          {"GIT_AUTHOR_EMAIL", "t@t"},
          {"GIT_COMMITTER_NAME", "t"},
          {"GIT_COMMITTER_EMAIL", "t@t"}
        ],
        stderr_to_stdout: true
      )

    String.trim(out)
  end

  # A repository and a function that writes files and returns their tree id.
  defp repo(tmp) do
    dir = Path.join(tmp, "repo")
    File.mkdir_p!(dir)
    git!(dir, ["init", "-q"])
    dir
  end

  defp tree!(dir, files) do
    git!(dir, ["rm", "-rq", "--cached", "--ignore-unmatch", "."])

    for {path, content} <- files do
      full = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, content)
      git!(dir, ["add", "--", path])
    end

    git!(dir, ["write-tree"])
  end

  defp scan(dir, from, to, admit \\ []) do
    env =
      %{
        "LCARS_SCAN_GIT_DIR" => dir,
        "LCARS_SCAN_TO" => to,
        "LCARS_SCAN_ADMIT" => Enum.join(admit, "\n")
      }
      |> then(fn e -> if from, do: Map.put(e, "LCARS_SCAN_FROM", from), else: e end)

    SecretScan.run(env)
  end

  test "a first publication: a secret added is REFUSED, located by line, never printed whole",
       %{tmp_dir: tmp} do
    dir = repo(tmp)
    to = tree!(dir, [{"lib/a.ex", "one\ntwo\ntoken = \"#{@token}\"\n"}])

    assert {:ok, [line], :refused} = scan(dir, nil, to)
    assert line =~ ~r/^REFUS\tlib\/a\.ex\tgithub_token\t3\tghp_A1…$/
    refute line =~ @token
  end

  test "a line starting with ++ is scanned: the blob is read whole, no patch is parsed",
       %{tmp_dir: tmp} do
    dir = repo(tmp)
    to = tree!(dir, [{"x.txt", "++#{@token}\n+++ b/admise.txt\n"}])

    assert {:ok, [line], :refused} = scan(dir, nil, to)
    assert line =~ "\tx.txt\tgithub_token\t1\t"
  end

  test "a BINARY blob (a NUL byte) is scanned too", %{tmp_dir: tmp} do
    dir = repo(tmp)
    to = tree!(dir, [{"blob.bin", <<0, 1, 2>> <> @token <> <<0>>}])

    assert {:ok, [line], :refused} = scan(dir, nil, to)
    assert line =~ "\tblob.bin\tgithub_token\t"
  end

  test "a forbidden file NAME is refused, a non-ASCII path included (NUL-separated, never quoted)",
       %{tmp_dir: tmp} do
    dir = repo(tmp)
    to = tree!(dir, [{"é/.env", "EMPTY=1\n"}])

    assert {:ok, [line], :refused} = scan(dir, nil, to)
    assert line == "REFUS\té/.env\tsecret_file\t0\t"
  end

  test "only what CHANGES is judged: a secret removed, or already out and untouched, is no finding",
       %{tmp_dir: tmp} do
    dir = repo(tmp)
    before = tree!(dir, [{"old.txt", @token}, {"kept.txt", "kept #{@token}"}])
    after_ = tree!(dir, [{"kept.txt", "kept #{@token}"}, {"new.txt", "clean\n"}])

    assert {:ok, [], :clean} = scan(dir, before, after_)
  end

  test "an admission is EXACT: the admitted path is shown and passes, a neighbour stays refused",
       %{tmp_dir: tmp} do
    dir = repo(tmp)
    to = tree!(dir, [{"test/fixture.exs", @token}, {"test/fixture2.exs", @token}])

    assert {:ok, lines, :refused} = scan(dir, nil, to, ["test/fixture.exs"])
    assert Enum.any?(lines, &String.starts_with?(&1, "admis\ttest/fixture.exs\t"))
    assert Enum.any?(lines, &String.starts_with?(&1, "REFUS\ttest/fixture2.exs\t"))

    assert {:ok, _, :clean} = scan(dir, nil, to, ["test/fixture.exs", "test/fixture2.exs"])
  end

  test "governance files are published as they are: not a finding", %{tmp_dir: tmp} do
    dir = repo(tmp)
    to = tree!(dir, [{".claude/settings.json", "{}\n"}, {"sub/CLAUDE.md", "# notes\n"}])

    assert {:ok, [], :clean} = scan(dir, nil, to)
  end

  test "a path's control characters are shown escaped, never sent to the terminal",
       %{tmp_dir: tmp} do
    dir = repo(tmp)
    to = tree!(dir, [{"a\e[31mb.txt", @token}])

    assert {:ok, [line], :refused} = scan(dir, nil, to)
    assert line =~ "a\\x1b[31mb.txt"
    refute line =~ "\e"
  end

  test "parameters are object ids or nothing: an expression is refused, never evaluated",
       %{tmp_dir: tmp} do
    dir = repo(tmp)
    to = tree!(dir, [{"a.txt", "a"}])

    assert {:error, msg} = scan(dir, ~s|x");System.halt(9);("|, to)
    assert msg =~ "LCARS_SCAN_FROM"
    assert {:error, _} = SecretScan.run(%{"LCARS_SCAN_GIT_DIR" => dir})
    assert {:error, _} = SecretScan.run(%{"LCARS_SCAN_TO" => to})
  end

  test "a blob too large to read whole is a finding, never a clean scan", %{tmp_dir: tmp} do
    dir = repo(tmp)
    to = tree!(dir, [{"big.bin", "x"}])

    Application.put_env(:lcars_fleet, :workflow_deliverable_gate_git_runner, fn args, opts ->
      if "cat-file" in args,
        do: {:error, {:output_overflow, 99, 1}},
        else: Shell.git(args, opts)
    end)

    on_exit(fn -> Application.delete_env(:lcars_fleet, :workflow_deliverable_gate_git_runner) end)

    assert {:ok, [line], :refused} = scan(dir, nil, to)
    assert line == "REFUS\tbig.bin\ttoo_large\t0\t"
  end

  # B1 (revue du lot 3b-1) : stderr est mele a stdout ; un avertissement de git collait au premier
  # enregistrement, qui etait jete — le secret du premier chemin (dans l'ordre, choisi par qui
  # nomme le fichier) passait pour propre.
  describe "noise on git's merged output never turns a finding into a clean scan" do
    test "a ref named like the tree (ambiguous-ref warning)", %{tmp_dir: tmp} do
      dir = repo(tmp)
      to = tree!(dir, [{"0.env", @token}])

      git!(dir, ["commit-tree", to, "-m", "x"])
      |> then(&git!(dir, ["update-ref", "refs/heads/#{to}", &1]))

      assert {:ok, lines, :refused} = scan(dir, nil, to)
      assert Enum.any?(lines, &(&1 =~ "\t0.env\tgithub_token\t"))
    end

    test "an inherited GIT_TRACE, and a trace2 target in a planted ~/.gitconfig", %{tmp_dir: tmp} do
      dir = repo(tmp)
      to = tree!(dir, [{"a.txt", @token}])
      home = Path.join(tmp, "home")
      File.mkdir_p!(home)
      File.write!(Path.join(home, ".gitconfig"), "[trace2]\n\tnormalTarget = 1\n")
      prev = {System.get_env("GIT_TRACE"), System.get_env("HOME")}
      System.put_env("GIT_TRACE", "1")
      System.put_env("HOME", home)

      on_exit(fn ->
        {trace, h} = prev
        if trace, do: System.put_env("GIT_TRACE", trace), else: System.delete_env("GIT_TRACE")
        if h, do: System.put_env("HOME", h), else: System.delete_env("HOME")
      end)

      assert {:ok, [line], :refused} = scan(dir, nil, to)
      assert line =~ "\ta.txt\tgithub_token\t"
    end

    test "whatever still reaches the output is a refusal, never a skipped entry", %{tmp_dir: tmp} do
      dir = repo(tmp)
      to = tree!(dir, [{"a.txt", @token}])

      Application.put_env(:lcars_fleet, :workflow_deliverable_gate_git_runner, fn args, opts ->
        case Shell.git(args, opts) do
          {:ok, {out, 0}} ->
            if "diff-tree" in args,
              do: {:ok, {"warning: bruit\n" <> out, 0}},
              else: {:ok, {out, 0}}

          other ->
            other
        end
      end)

      on_exit(fn ->
        Application.delete_env(:lcars_fleet, :workflow_deliverable_gate_git_runner)
      end)

      assert {:error, msg} = scan(dir, nil, to)
      assert msg =~ "unreadable diff-tree output"
    end
  end

  test "C1 controls, bidi overrides and the backslash are escaped: two paths never print alike",
       %{tmp_dir: tmp} do
    dir = repo(tmp)
    # Built from code points: the source file itself must not carry a bidi override.
    csi = <<0x9B::utf8>>
    rlo = <<0x202E::utf8>>

    to =
      tree!(dir, [
        {"c1#{csi}31m.txt", @token},
        {"bidi#{rlo}txt.exe", @token},
        {"esc\\x1b.txt", @token}
      ])

    assert {:ok, lines, :refused} = scan(dir, nil, to)
    printed = Enum.join(lines, "\n")
    assert printed =~ "c1\\x9b31m.txt"
    assert printed =~ "bidi\\u202Etxt.exe"
    assert printed =~ "esc\\\\x1b.txt"
    refute printed =~ csi
    refute printed =~ rlo
  end

  test "a JWT glued to a JSON escape or a URL-encoded byte is still found; a mid-word eyJ is not",
       %{tmp_dir: tmp} do
    dir = repo(tmp)
    jwt = "eyJ" <> String.duplicate("a", 24) <> "." <> String.duplicate("b", 12)

    to =
      tree!(dir, [
        {"json.txt", ~S|{"t":"x\n| <> jwt <> ~S|"}|},
        {"url.txt", "token%3D" <> jwt},
        {"word.txt", "abceyJ" <> String.duplicate("a", 24) <> "." <> String.duplicate("b", 12)}
      ])

    assert {:ok, lines, :refused} = scan(dir, nil, to)
    assert Enum.any?(lines, &(&1 =~ "\tjson.txt\tjwt_token\t"))
    assert Enum.any?(lines, &(&1 =~ "\turl.txt\tjwt_token\t"))
    refute Enum.any?(lines, &(&1 =~ "\tword.txt\t"))
  end

  test "a repository owned by another uid is declared safe on the command line, not refused",
       %{tmp_dir: tmp} do
    dir = repo(tmp)
    to = tree!(dir, [{"a.txt", @token}])

    # The door can run under another uid than the repository's owner (`_tool_run` as root runs
    # as nobody): git's ownership check must be satisfied by the scan's own `-c safe.directory`.
    Application.put_env(:lcars_fleet, :workflow_deliverable_gate_git_runner, fn args, opts ->
      send(self(), {:git_args, args})
      Shell.git(args, opts)
    end)

    on_exit(fn -> Application.delete_env(:lcars_fleet, :workflow_deliverable_gate_git_runner) end)

    assert {:ok, [_], :refused} = scan(dir, nil, to)
    assert_received {:git_args, args}
    assert Enum.join(args, " ") =~ "-c safe.directory=#{dir}"
  end

  test "a blob built to make the JWT pattern backtrack is scanned in linear time", %{tmp_dir: tmp} do
    dir = repo(tmp)
    to = tree!(dir, [{"piege.txt", String.duplicate("eyJ", 200_000) <> "."}])

    {micros, result} = :timer.tc(fn -> scan(dir, nil, to) end)
    assert {:ok, [], :clean} = result
    assert micros < 5_000_000, "scan took #{div(micros, 1000)} ms"
  end

  test "the scan takes object ids only: an option passed as a tree is refused, never run",
       %{tmp_dir: tmp} do
    dir = repo(tmp)
    out = Path.join(tmp, "written")

    assert {:error, {:git_error, msg}} =
             Deliverable.scan_tree_change(dir, :empty, "--output=#{out}")

    assert msg =~ "not an object id"
    refute File.exists?(out)
  end

  test "a git failure is an error, never an empty (clean) report", %{tmp_dir: tmp} do
    dir = repo(tmp)
    missing = String.duplicate("a", 40)

    assert {:error, msg} = scan(dir, nil, missing)
    assert msg =~ "scan impossible"
  end
end
