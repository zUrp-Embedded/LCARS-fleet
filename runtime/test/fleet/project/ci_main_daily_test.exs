defmodule Fleet.Project.CiMainDailyTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir

  @moduledoc """
  Le step « Déjà vert sur ce commit » du `ci.yml` du gabarit, tel que `Scaffold.ci_workflows/3`
  le pose, et le déclenchement du gabarit (`schedule:` quotidien, plus de `push`). Le step est
  joué sous bash contre une réponse de l'API des runs servie par un faux `curl`, sous chaque
  déclencheur (`pull_request`, `workflow_dispatch`, `schedule`, et `push`, qui n'est pas dans
  `on:` mais que le script lit de même). Il ne rend `already_green=true` que si le plus récent
  des AUTRES runs de `ci.yml` sur ce commit — toute branche, tout déclencheur — est terminé en
  `success` ; tout le reste — rouge, annulé, en cours plus récent que le vert, aucun autre run de
  `ci.yml`, le seul vert d'un autre workflow, page incomplète, API en échec, réponse illisible —
  laisse la sortie vide, et le step de test joue la suite. Ce harnais ne reproduit pas
  la forge : ce que Gitea répond vraiment au run quotidien est mesuré par le banc
  `.gitea/probes/main-schedule`.
  """

  alias Fleet.Project.Onboard.Scaffold

  @template_ci "priv/catalogue/project_template/main/.gitea/workflows/ci.yml"
  @sha String.duplicate("ab", 20)
  @other String.duplicate("cd", 20)
  @self_id 100
  @suite_if "steps.scope.outputs.doc_only != 'true' && steps.green.outputs.already_green != 'true'"

  defp scaffolded_ci(tmp) do
    dir = Path.join(tmp, "importe")
    File.mkdir_p!(dir)
    assert {:ok, added} = Scaffold.ci_workflows(dir, "importe", [])
    assert ".gitea/workflows/ci.yml" in added
    path = Path.join(dir, ".gitea/workflows/ci.yml")
    {:ok, wf} = YamlElixir.read_from_file(path)
    {wf, File.read!(path)}
  end

  defp steps(wf), do: get_in(wf, ["jobs", "no-harness-yet", "steps"])
  defp green_step(wf), do: Enum.find(steps(wf), &(&1["id"] == "green"))

  setup %{tmp_dir: tmp} do
    {wf, text} = scaffolded_ci(tmp)
    %{wf: wf, text: text}
  end

  # ── Le faux `curl` : la réponse de la forge, et ce qui lui a été demandé ──────────────────────

  # Écrit `FAKE_BODY` dans le fichier de `-o`, imprime `FAKE_CODE` (le `-w '%{http_code}'`), sort
  # sur `FAKE_EXIT` ; chaque appel laisse ses arguments, un par ligne, dans `FAKE_CALLS`.
  @fake_curl ~S"""
  #!/usr/bin/env bash
  printf '%s\n' "$@" >>"$FAKE_CALLS"
  out=""
  while [ $# -gt 0 ]; do
    case "$1" in -o) out="$2"; shift ;; esac
    shift
  done
  [ -n "$out" ] && cat "$FAKE_BODY" >"$out"
  printf '%s' "${FAKE_CODE:-200}"
  exit "${FAKE_EXIT:-0}"
  """

  defp run(id, attrs \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "path" => "ci.yml@refs/heads/main",
        "head_branch" => "main",
        "head_sha" => @sha,
        "event" => "schedule",
        "status" => "completed",
        "conclusion" => "success"
      },
      attrs
    )
  end

  # Ce run-ci, tel que la forge le liste pendant qu'il tourne : le plus récent, en cours.
  defp me, do: run(@self_id, %{"status" => "in_progress", "conclusion" => nil})

  defp page(runs, total \\ :exact) do
    runs = [me() | runs]
    total = if total == :exact, do: length(runs), else: total
    Jason.encode!(%{"total_count" => total, "workflow_runs" => runs})
  end

  defp green(tmp, wf, body, env \\ []) do
    n = System.unique_integer([:positive])
    bin = Path.join(tmp, "bin")
    File.mkdir_p!(bin)
    curl = Path.join(bin, "curl")
    File.write!(curl, @fake_curl)
    File.chmod!(curl, 0o755)

    script = Path.join(tmp, "green-#{n}.sh")
    File.write!(script, green_step(wf)["run"])
    output = Path.join(tmp, "green-#{n}.out")
    File.write!(output, "")
    body_file = Path.join(tmp, "body-#{n}.json")
    File.write!(body_file, body)
    calls = Path.join(tmp, "calls-#{n}")
    File.write!(calls, "")

    base = [
      PATH: bin <> ":" <> System.get_env("PATH", "/usr/bin:/bin"),
      GITHUB_EVENT_NAME: "schedule",
      GITHUB_SHA: @sha,
      GITHUB_RUN_ID: Integer.to_string(@self_id),
      GITHUB_REPOSITORY: "o/importe",
      GITHUB_API_URL: "",
      RUNS_API: "http://forge.test/api/v1",
      RUNS_TOKEN: "jeton-du-job",
      GITHUB_OUTPUT: output,
      FAKE_BODY: body_file,
      FAKE_CALLS: calls
    ]

    env = base |> Keyword.merge(env) |> Enum.map(fn {k, v} -> {Atom.to_string(k), v} end)

    {out, code} =
      System.cmd("bash", ["--noprofile", "--norc", "-eo", "pipefail", script],
        env: env,
        stderr_to_stdout: true
      )

    assert code == 0, "le step « Déjà vert » a échoué (#{code}) — le job serait rouge :\n#{out}"

    %{
      green: File.read!(output) =~ ~r/^already_green=true$/m,
      output: File.read!(output),
      out: out,
      calls: File.read!(calls)
    }
  end

  defp assert_plays(r, why) do
    refute r.green, "la suite devait jouer (#{why}) :\n#{r.out}"
    assert r.output == ""
    assert r.out =~ "la suite joue", r.out
    r
  end

  # ── Le déclenchement ──────────────────────────────────────────────────────────────────────────

  describe "main tourne une fois par jour, plus sur chaque fusion" do
    test "`on:` porte `schedule:` quotidien, `pull_request`, `workflow_dispatch`, et pas `push`",
         %{wf: wf} do
      on = Map.get(wf, "on") || Map.get(wf, true)
      assert Enum.sort(Map.keys(on)) == ["pull_request", "schedule", "workflow_dispatch"]

      assert [%{"cron" => cron}] = on["schedule"]
      assert [minute, hour, "*", "*", "*"] = String.split(cron)
      assert String.match?(minute, ~r/^\d{1,2}$/) and String.to_integer(minute) < 60
      assert String.match?(hour, ~r/^\d{1,2}$/) and String.to_integer(hour) < 24
    end

    test "le run du jour est le même job, sous le même nom : `CI / *` le reconnaît", %{wf: wf} do
      assert wf["name"] == "CI"
      assert Map.keys(wf["jobs"]) == ["no-harness-yet"]
      refute Map.has_key?(wf["jobs"]["no-harness-yet"], "if")
    end

    # Le step de test du gabarit de ci-banc s'appelle « Suite » (#380).
    test "le step de test se saute sur un vert repris, joue quand rien n'est rendu", %{wf: wf} do
      [suite_step] = Enum.filter(steps(wf), &(&1["name"] == "Suite"))
      assert suite_step["if"] == @suite_if
    end

    test "le saut reste au niveau du step : ni `paths-ignore:`, ni `if:` sur le job", %{
      wf: wf,
      text: text
    } do
      on = Map.get(wf, "on") || Map.get(wf, true)

      for {_event, conf} <- on, is_map(conf) do
        refute Map.has_key?(conf, "paths-ignore")
        refute Map.has_key?(conf, "paths")
      end

      refute text =~ ~r/^\s*paths-ignore:/m
      for {_name, job} <- wf["jobs"], do: refute(Map.has_key?(job, "if"))
    end

    test "la garde lit l'API avec le jeton du job, sans secret, sans expression dans son script",
         %{wf: wf, text: text} do
      step = green_step(wf)
      # L'enveloppe de mesure joue le script comme `shell: bash` (#380, en tête de mesure.sh).
      assert step["shell"] == "bash scripts/ci/mesure.sh run deja-vert {0}"
      assert step["env"]["RUNS_API"] == "${{ github.api_url }}"
      assert step["env"]["RUNS_TOKEN"] == "${{ github.token }}"
      assert map_size(step["env"]) == 2
      refute step["run"] =~ "${{"
      refute text =~ "secrets."
      refute Map.has_key?(step, "if")
    end

    test "le scaffold ne réécrit rien du script de la garde", %{wf: wf} do
      {:ok, template} = YamlElixir.read_from_file(Path.join(File.cwd!(), @template_ci))
      assert green_step(wf)["run"] == green_step(template)["run"]

      for var <- ~w(REPO_NAME CI_STANCE REPO_DESCRIPTION YEAR MONTH DAY) do
        refute green_step(template)["run"] =~ "${#{var}}", var
      end
    end
  end

  # ── Un vert sur ce commit : la suite ne rejoue pas, quel que soit le déclencheur ─────────────

  # L'essai `ci_trial` d'un producteur : un `workflow_dispatch` de `ci.yml`, sur sa branche.
  defp trial_green(id),
    do: run(id, %{"event" => "workflow_dispatch", "head_branch" => "lcars/issue-1-engineer"})

  describe "un commit qui a déjà un vert de ci.yml ne rejoue pas la suite" do
    test "sous `pull_request`, l'essai vert de la branche est repris, et nommé", %{
      tmp_dir: tmp,
      wf: wf
    } do
      r = green(tmp, wf, page([trial_green(99)]), GITHUB_EVENT_NAME: "pull_request")
      assert r.green, r.out
      assert r.output == "already_green=true\n"
      assert r.out =~ "Déjà vert : #{@sha}"
      assert r.out =~ "run 99 (workflow_dispatch, branche lcars/issue-1-engineer)"
      assert r.out =~ "Ce run (pull_request) le reprend tel quel"
    end

    test "sous `workflow_dispatch` et sous `push`, de même", %{tmp_dir: tmp, wf: wf} do
      for event <- ["workflow_dispatch", "push"] do
        r = green(tmp, wf, page([trial_green(99)]), GITHUB_EVENT_NAME: event)
        assert r.green, "#{event} : #{r.out}"
        assert r.out =~ "run 99 (workflow_dispatch, branche lcars/issue-1-engineer)"
      end
    end

    test "sous `schedule`, un vert de `schedule` ou de `workflow_dispatch` sur main", %{
      tmp_dir: tmp,
      wf: wf
    } do
      r = green(tmp, wf, page([run(99)]))
      assert r.green, r.out
      assert r.out =~ "run 99 (schedule, branche main)"

      r = green(tmp, wf, page([run(99, %{"event" => "workflow_dispatch"})]))
      assert r.green, r.out
    end

    # Un vert de `pull_request` ou de `push` a pu prendre le chemin court de la doc : il est
    # repris quand même (décision du 09/12, en tête du `ci.yml`).
    test "sous `schedule`, un vert de n'importe quel déclencheur, de n'importe quelle branche", %{
      tmp_dir: tmp,
      wf: wf
    } do
      for last <- [
            run(99, %{"event" => "pull_request", "head_branch" => nil}),
            run(99, %{"event" => "push"}),
            trial_green(99)
          ] do
        r = green(tmp, wf, page([last]))
        assert r.green, "#{inspect(last)} : #{r.out}"
        assert r.out =~ "run 99 (#{last["event"]}, branche "
      end
    end

    test "un run `pull_request`, sans branche de tête, est repris sous son nom", %{
      tmp_dir: tmp,
      wf: wf
    } do
      last = run(99, %{"event" => "pull_request", "head_branch" => nil})
      r = green(tmp, wf, page([last]), GITHUB_EVENT_NAME: "workflow_dispatch")
      assert r.green, r.out
      assert r.out =~ "run 99 (pull_request, branche -)"
    end

    test "le plus récent des autres runs de ci.yml décide, d'où qu'ils viennent", %{
      tmp_dir: tmp,
      wf: wf
    } do
      runs = [
        run(99, %{"event" => "pull_request", "head_branch" => nil}),
        run(98, %{"conclusion" => "failure"}),
        trial_green(97)
      ]

      r = green(tmp, wf, page(runs), GITHUB_EVENT_NAME: "pull_request")
      assert r.green, r.out
      assert r.out =~ "run 99 (pull_request"
    end

    test "les runs d'un autre workflow, d'un autre commit, et ce run-ci sont ignorés", %{
      tmp_dir: tmp,
      wf: wf
    } do
      runs = [
        run(99, %{"path" => "probe-test-relevance.yml@refs/heads/main", "conclusion" => "x"}),
        run(98, %{"path" => "trial-569-x.yml@refs/heads/b", "status" => "running"}),
        run(97, %{"head_sha" => @other, "status" => "running", "conclusion" => nil}),
        run(96, %{"path" => ".gitea/workflows/ci.yml@refs/heads/main"})
      ]

      r = green(tmp, wf, page(runs), GITHUB_EVENT_NAME: "pull_request")
      assert r.green, r.out
      assert r.out =~ "run 96 "
    end

    test "la requête : les runs de ce commit, toute branche, avec le jeton du job", %{
      tmp_dir: tmp,
      wf: wf
    } do
      r = green(tmp, wf, page([run(99)]), GITHUB_EVENT_NAME: "pull_request")

      assert r.calls =~
               "http://forge.test/api/v1/repos/o/importe/actions/runs?head_sha=#{@sha}&limit=50"

      refute r.calls =~ "branch="
      assert r.calls =~ "Authorization: token jeton-du-job"
    end

    test "sans `github.api_url`, l'adresse que le runner exporte", %{tmp_dir: tmp, wf: wf} do
      env = [RUNS_API: "", GITHUB_API_URL: "http://runner.test/api/v1"]
      r = green(tmp, wf, page([run(99)]), env)
      assert r.green, r.out
      assert r.calls =~ "http://runner.test/api/v1/repos/o/importe/actions/runs?"
    end
  end

  # ── Tout le reste : la suite joue ─────────────────────────────────────────────────────────────

  describe "hors d'un vert repris, la suite joue" do
    test "dernier run rouge, même après un vert du même commit (#213)", %{tmp_dir: tmp, wf: wf} do
      for event <- ["schedule", "pull_request"] do
        runs = [run(99, %{"conclusion" => "failure"}), trial_green(98)]
        r = assert_plays(green(tmp, wf, page(runs), GITHUB_EVENT_NAME: event), "rouge")

        assert r.out =~
                 "dernier autre run 99 de ci.yml sur ce commit : schedule, completed, failure"
      end
    end

    test "dernier run annulé ou sauté", %{tmp_dir: tmp, wf: wf} do
      for c <- ~w(cancelled skipped) do
        assert_plays(green(tmp, wf, page([run(99, %{"conclusion" => c}), run(98)])), c)
      end
    end

    test "un autre run en cours ou en file, plus récent que le vert", %{tmp_dir: tmp, wf: wf} do
      for s <- ~w(in_progress queued waiting running) do
        runs = [run(99, %{"status" => s, "conclusion" => nil}), trial_green(98)]
        assert_plays(green(tmp, wf, page(runs), GITHUB_EVENT_NAME: "pull_request"), s)
      end
    end

    test "aucun autre run de ci.yml sur ce commit", %{tmp_dir: tmp, wf: wf} do
      for event <- ["schedule", "pull_request", "workflow_dispatch"] do
        r = assert_plays(green(tmp, wf, page([]), GITHUB_EVENT_NAME: event), "absent")
        assert r.out =~ "aucun autre run de ci.yml sur ce commit"
      end
    end

    test "le seul vert vient d'un autre workflow : un essai `trial-*`, une sonde `probe-*`", %{
      tmp_dir: tmp,
      wf: wf
    } do
      for path <- [
            ".gitea/workflows/trial-569-x.yml@refs/heads/lcars/issue-1-engineer",
            "trial-ci.yml@refs/heads/lcars/trial-1-engineer",
            "probe-test-relevance.yml@refs/heads/main",
            "ci.yml.bak@refs/heads/main",
            nil
          ] do
        runs = [run(99, %{"path" => path, "event" => "workflow_dispatch"})]
        r = assert_plays(green(tmp, wf, page(runs), GITHUB_EVENT_NAME: "pull_request"), path)
        assert r.out =~ "aucun autre run de ci.yml"
      end
    end

    test "le seul vert est sur un autre commit", %{tmp_dir: tmp, wf: wf} do
      runs = [run(99, %{"head_sha" => @other})]
      assert_plays(green(tmp, wf, page(runs), GITHUB_EVENT_NAME: "pull_request"), "autre commit")
    end

    test "un run ne se reprend jamais lui-même", %{tmp_dir: tmp, wf: wf} do
      for event <- ["pull_request", "schedule"] do
        body = Jason.encode!(%{"total_count" => 1, "workflow_runs" => [run(@self_id)]})
        r = assert_plays(green(tmp, wf, body, GITHUB_EVENT_NAME: event), "lui-même")
        assert r.out =~ "aucun autre run"
      end
    end

    test "une page qui ne porte pas tous les runs du commit", %{tmp_dir: tmp, wf: wf} do
      r = assert_plays(green(tmp, wf, page([run(99), run(98)], 51)), "page")
      assert r.out =~ "ne porte pas tous les runs"
      assert_plays(green(tmp, wf, page([run(99)], nil)), "total absent")
      assert_plays(green(tmp, wf, page([run(99)], "2")), "total illisible")
    end

    test "lecture de l'API en échec : code HTTP, curl en panne", %{tmp_dir: tmp, wf: wf} do
      body = page([run(99)])

      for {code, exit} <- [{"401", "0"}, {"403", "0"}, {"500", "0"}, {"000", "7"}] do
        env = [FAKE_CODE: code, FAKE_EXIT: exit, GITHUB_EVENT_NAME: "pull_request"]
        r = assert_plays(green(tmp, wf, body, env), code)
        assert r.out =~ "en échec (HTTP #{code})"
      end
    end

    test "historique illisible", %{tmp_dir: tmp, wf: wf} do
      for body <- [
            "pas du json",
            "",
            "[]",
            ~s({"workflow_runs": "non"}),
            ~s({"total_count": 1}),
            Jason.encode!(%{"workflow_runs" => [Map.delete(run(99), "id")]}),
            Jason.encode!(%{"workflow_runs" => [run("99")]})
          ] do
        assert_plays(green(tmp, wf, body, GITHUB_EVENT_NAME: "pull_request"), inspect(body))
      end
    end

    test "un environnement de run qu'il ne sait pas lire", %{tmp_dir: tmp, wf: wf} do
      body = page([run(99)])

      for env <- [
            [GITHUB_SHA: ""],
            [GITHUB_SHA: "zz"],
            [GITHUB_SHA: String.slice(@sha, 0, 12)],
            [GITHUB_RUN_ID: ""],
            [GITHUB_RUN_ID: "12a"],
            [GITHUB_REPOSITORY: "sans-org"],
            [RUNS_API: "", GITHUB_API_URL: ""],
            [RUNS_TOKEN: ""]
          ] do
        r = assert_plays(green(tmp, wf, body, env), inspect(env))
        assert r.calls == "", "#{inspect(env)} : l'API a été lue"
      end
    end

    test "ce run-ci n'est pas confondu avec un autre : un id différent en cours fait jouer", %{
      tmp_dir: tmp,
      wf: wf
    } do
      assert_plays(green(tmp, wf, page([run(99)]), GITHUB_RUN_ID: "101"), "id du run")
    end
  end

  # ── L'invariant que lit `MainCiWatch` ─────────────────────────────────────────────────────────

  # Toutes les combinaisons du dernier autre run : la garde ne rend `already_green=true` que sur
  # un run de ci.yml terminé, `success`, du même commit — de n'importe quel déclencheur, sous
  # n'importe quel déclencheur.
  test "invariant : aucun saut sans run `success` de ci.yml sur le même commit", %{
    tmp_dir: tmp,
    wf: wf
  } do
    for current <- ~w(schedule pull_request),
        event <- ~w(schedule workflow_dispatch pull_request push),
        status <- ~w(completed in_progress),
        conclusion <- [nil, "success", "failure", "cancelled"],
        sha <- [@sha, @other] do
      last =
        run(99, %{"event" => event, "status" => status, "conclusion" => conclusion})
        |> Map.put("head_sha", sha)

      r = green(tmp, wf, page([last]), GITHUB_EVENT_NAME: current)
      expected = status == "completed" and conclusion == "success" and sha == @sha
      assert r.green == expected, "#{current} : #{inspect(last)} → #{r.out}"
    end
  end
end
