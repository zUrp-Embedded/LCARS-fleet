defmodule Fleet.Project.ProbeBaseTest do
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  @moduledoc """
  The base the probe measures against is the PR's divergence point (its merge base), not the tip of
  its base branch — measured end to end: `Probe.run` reads the PR as the forge gives it (`base.sha`
  = the branch tip, `merge_base`), and the inputs it dispatches are handed to the `Sonder` block of
  the shipped workflows (the template, and LCARS's copy), run under sh on local Git repositories.

  The case is #45 (PR #48, run 3978): the PR's branch leaves `main` at D, `main` then moves to T
  with a change to a harness file the delivery does not touch. Measured against T, that file enters
  LCARS's scope (`head-suite-red` on a green head), and the template's measure runs T's code under
  the head's harness: a red that is not the delivery's, read `relevant`.

  Not covered: a real runner, HTTP authentication, the LCARS copy past its toolchain step (it
  needs root, apt and the `ci` account — `prepare.sh` is a failing stub here, after the scope).
  """

  alias Fleet.MCP.PodTools.Probe

  @template "priv/catalogue/project_template/main/.gitea/workflows/probe-test-relevance.yml"
  @lcars_copy "../.gitea/workflows/probe-test-relevance.yml"

  # ── Le rail : la PR telle que la forge la rend, les entrées qu'il dispatche ─────────────────────

  defmodule Forge do
    @moduledoc false
    # `base_sha` is the tip of the base branch, `merge_base` the divergence point: Gitea 1.26.1's
    # pull response carries both (test/fixtures/forge/pr.json).
    def pr_refs(_repo, _pr, _opts) do
      {:ok,
       %{
         head_sha: Process.get(:head_sha),
         base_sha: Process.get(:base_sha),
         merge_base: Process.get(:merge_base),
         head_ref: "lcars/issue-45-engineer",
         base_ref: "main"
       }}
    end

    def repo_full_name(_id, _opts), do: {:ok, "fleet/lcars"}

    def get_file(_repo, ".gitea/workflows/" <> _, _opts) do
      template = Path.join(File.cwd!(), Fleet.Project.ProbeBaseTest.template())
      {:ok, %{content: File.read!(template), sha: "w"}}
    end

    def get_file(_repo, "CLAUDE.md", _opts),
      do: {:ok, %{content: Process.get(:claude_md), sha: "x"}}
  end

  defmodule Actions do
    @moduledoc false
    def dispatch_workflow(_repo, _wf, _ref, inputs, _opts) do
      send(self(), {:dispatched, inputs})
      {:ok, %{run_id: 1}}
    end

    def run(_repo, _id, _opts), do: {:ok, %{"status" => "completed", "conclusion" => "success"}}
    def run_logs(_repo, _id, _opts), do: {:ok, ""}
  end

  def template, do: @template

  setup do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_probe_forge_client, Forge)
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :forge_actions, Actions)

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
      {:ok, %{role: "reviewer", repo: "fleet/lcars", repo_id: 1}}
    end)

    Fleet.MCP.ProbeRuns.reset()
    on_exit(&Fleet.MCP.ProbeRuns.reset/0)
    :ok
  end

  # What the rail dispatches for this PR — the base included, chosen by the rail alone.
  defp dispatched_inputs(repo, harness, test_cmd) do
    Process.put(:head_sha, repo.head)
    Process.put(:base_sha, repo.tip)
    Process.put(:merge_base, repo.divergence)
    Process.put(:claude_md, "## Test\n\n```\n#{test_cmd}\n```\n\n## Harness\n\n#{harness}\n")

    pod = Fleet.PodId.for_pr("fleet/lcars", 48, "reviewer")
    assert {:ok, _facts} = Probe.run(pod, "test-relevance")
    assert_received {:dispatched, inputs}
    inputs
  end

  # ── Le script LIVRÉ, extrait comme le runner le lit ─────────────────────────────────────────────

  defp probe_script(rel) do
    yaml = File.read!(Path.join(File.cwd!(), rel))

    [_, block] =
      Regex.run(
        ~r/- name: Sonder\n(?:\s+env:\n(?:\s+\S+:[^\n]*\n)+)?\s+run: \|\n(.*?)(?=\n[ ]{2,}- name: |\z)/s,
        yaml
      )

    lines = String.split(block, "\n")

    indent =
      lines
      |> Enum.find("", &(String.trim(&1) != ""))
      |> then(&(String.length(&1) - String.length(String.trim_leading(&1))))

    assert indent > 0, "aucun retrait mesuré : l'extraction ne rend pas le script du runner"
    prefix = String.duplicate(" ", indent)
    Enum.map_join(lines, "\n", &String.replace_prefix(&1, prefix, ""))
  end

  # As the runner does: `shell: sh` executes `sh -e {0}`, inputs through the step's `env:`.
  defp sonde(tmp, rel, repo, inputs, extra_env \\ []) do
    n = System.unique_integer([:positive])
    path = Path.join(tmp, "sonde-#{n}.sh")
    File.write!(path, probe_script(rel))
    work = Path.join(tmp, "job-#{n}")
    File.mkdir_p!(work)

    env =
      [
        {"GITHUB_SERVER_URL", "file://" <> Path.dirname(repo.origin)},
        {"GITHUB_REPOSITORY", Path.basename(repo.origin, ".git")},
        {"FORGE_TOKEN", ""},
        {"PROBE_HARNESS", inputs["harness"]},
        {"PROBE_BASE", inputs["base_sha"]},
        {"PROBE_HEAD", inputs["head_sha"]},
        {"PROBE_TEST_CMD", inputs["test_cmd"]}
      ] ++ extra_env

    {out, _code} = System.cmd("sh", ["-e", path], cd: work, env: env, stderr_to_stdout: true)
    %{out: out, facts: Probe.facts(out)}
  end

  # ── Un dépôt dont la base a avancé depuis la divergence ─────────────────────────────────────────

  defp git!(dir, args) do
    {out, code} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    assert code == 0, "git #{Enum.join(args, " ")} → #{out}"
    String.trim(out)
  end

  defp commit!(src, files, msg) do
    Enum.each(files, fn {path, content} ->
      full = Path.join(src, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, content)
      File.chmod!(full, 0o755)
    end)

    git!(src, ["add", "-A"])
    git!(src, ["commit", "-qm", msg])
    git!(src, ["rev-parse", "HEAD"])
  end

  # D (divergence) ─ T : `main`, after another PR merged.
  #               └─ H : the delivery, branched from D.
  defp diverged_repo(tmp, divergence, main_moves, delivery) do
    src = Path.join(tmp, "src")
    File.mkdir_p!(src)
    git!(src, ["init", "-q", "-b", "main"])
    git!(src, ["config", "user.email", "t@t"])
    git!(src, ["config", "user.name", "t"])

    d = commit!(src, divergence, "divergence")
    t = commit!(src, main_moves, "main avance")
    git!(src, ["checkout", "-q", "-b", "lcars/issue-45-engineer", d])
    h = commit!(src, delivery, "livraison")

    # What the forge computes for the PR's `merge_base`.
    assert git!(src, ["merge-base", t, h]) == d

    origin = Path.join(tmp, "projet.git")
    git!(tmp, ["clone", "-q", "--bare", src, origin])
    git!(origin, ["config", "uploadpack.allowReachableSHA1InWant", "true"])

    %{origin: origin, divergence: d, tip: t, head: h}
  end

  describe "le cas #45 : la portée de la copie de LCARS" do
    test "un fichier du harnais changé sur `main` après la divergence n'entre pas dans la portée",
         %{tmp_dir: tmp} do
      # `suite.sh --select` selects every file it is given; `prepare.sh` fails, after the scope.
      ci = %{
        ".gitea/ci/suite.sh" => "#!/bin/bash\n[ \"$1\" = --select ] && shift && echo \"$@\"\n",
        ".gitea/ci/prepare.sh" => "#!/bin/bash\nexit 1\n"
      }

      repo =
        diverged_repo(
          tmp,
          Map.merge(ci, %{
            "tests/ci_suite.bats" => "v1\n",
            "tests/other.bats" => "v1\n",
            "lib/core.sh" => "un\n"
          }),
          # #44, merged during the review: it changes a test file #45 does not touch.
          %{"tests/ci_suite.bats" => "v2\n"},
          %{"tests/other.bats" => "v2\n", "lib/new.sh" => "livré\n"}
        )

      inputs = dispatched_inputs(repo, "tests .gitea/ci", "bash .gitea/ci/suite.sh")

      # The job's image has no git: the copy installs it by apt, a no-op here.
      stub = Path.join(tmp, "stub")
      File.mkdir_p!(stub)
      File.write!(Path.join(stub, "apt-get"), "#!/bin/sh\nexit 0\n")
      File.chmod!(Path.join(stub, "apt-get"), 0o755)
      path = [{"PATH", stub <> ":" <> System.get_env("PATH")}]

      r = sonde(tmp, @lcars_copy, repo, inputs, path)

      assert r.facts["scope"] == "tests/other.bats", r.out
      assert r.facts["unscoped"] == "", r.out
      refute r.out =~ "ci_suite.bats", "le fichier de #44 est entré dans la portée : #{r.out}"
      assert r.facts["reason"] == "toolchain-failed", r.out
      assert inputs["base_sha"] == repo.divergence
    end
  end

  # The divergence's suite: it checks the code's output.
  @suite_un """
  #!/bin/sh
  [ "$(sh ./core.sh)" = un ] || exit 1
  exit 0
  """

  # Another PR changes the code AND its test, together, on `main`.
  @suite_deux """
  #!/bin/sh
  [ "$(sh ./core.sh)" = deux ] || exit 1
  exit 0
  """

  # The delivery's suite calls its code and throws the result away: blind to it.
  @suite_livree """
  #!/bin/sh
  [ "$(sh ./core.sh)" = un ] || exit 1
  sh ./hello.sh >/dev/null 2>&1
  exit 0
  """

  describe "la mesure du gabarit : pas de faux `relevant` venu de `main`" do
    test "le code de `main` plus récent ne rougit pas la mesure d'une suite aveugle au livrable",
         %{tmp_dir: tmp} do
      repo =
        diverged_repo(
          tmp,
          %{"core.sh" => "#!/bin/sh\necho un\n", "tests/run.sh" => @suite_un},
          %{"core.sh" => "#!/bin/sh\necho deux\n", "tests/run.sh" => @suite_deux},
          %{"hello.sh" => "#!/bin/sh\necho bonjour\n", "tests/run.sh" => @suite_livree}
        )

      inputs = dispatched_inputs(repo, "tests/", "sh tests/run.sh")

      r = sonde(tmp, @template, repo, inputs)

      assert r.facts["witness_exit"] == "0", r.out
      # Measured against `main`'s tip, the head's harness meets `deux` and reads `relevant`.
      assert r.facts["reverted_exit"] == "0", r.out
      assert r.facts["verdict"] == "blind", r.out
      assert inputs["base_sha"] == repo.divergence
    end
  end
end
