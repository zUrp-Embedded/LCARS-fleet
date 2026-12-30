defmodule Fleet.Pilot.StepDispatcher.ReviewLifecycle.CiGateTest do
  use ExUnit.Case, async: true

  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.CiGate
  alias Fleet.Pilot.StepDispatcher.ReviewLifecycle.Ctx

  # Configure PR and CI reads together; additional probes use separate injected callbacks.
  defmodule Forge do
    def get_pull(_repo, n, opts) do
      case Keyword.get(opts, :_pull, :default) do
        :default ->
          {:ok,
           %{
             "number" => n,
             "head" => %{"sha" => "cafebabe1234567890"},
             "updated_at" => Keyword.get(opts, :_updated_at, iso_now(0))
           }}

        other ->
          other
      end
    end

    def commit_ci_state(_repo, _sha, opts), do: Keyword.get(opts, :_ci, {:ok, :none})

    defp iso_now(age_sec) do
      DateTime.utc_now() |> DateTime.add(-age_sec, :second) |> DateTime.to_iso8601()
    end

    def iso_ago(age_sec), do: iso_now(age_sec)
  end

  # Ignore must avoid both PR and CI reads.
  defmodule ForbiddenForge do
    def get_pull(_repo, _n, _opts), do: raise("get_pull called under an :ignore policy")
    def commit_ci_state(_repo, _sha, _opts), do: raise("commit_ci_state called under :ignore")
  end

  defp ctx(forge, forge_opts) do
    %Ctx{
      forge: forge,
      loader: nil,
      workflow_map_loader: fn _ -> {:ok, %{}} end,
      spawner: nil,
      task_queue: nil,
      resolver: fn _, _ -> {:ok, %{}} end,
      repo: "fleet/demo",
      forge_opts: forge_opts,
      wake_recovery: fn _, f, _ -> f.() end,
      opts: []
    }
  end

  defp decide(forge_opts, policy \\ :required, forge \\ Forge),
    do: CiGate.decide(42, "lcars/issue-7-engineer", ctx(forge, forge_opts), fn -> policy end)

  defp decide_with_lister(forge_opts, lister) do
    c = %{ctx(Forge, forge_opts) | opts: [list_dir_fun: lister]}
    CiGate.decide(42, "lcars/issue-7-engineer", c, fn -> :required end)
  end

  # This repository's recent runs and their jobs (what a runner has served), per test.
  defp history_runs, do: Process.get(:history_runs, [])
  defp history_jobs, do: Process.get(:history_jobs, [])

  # Gate with a readable run list for this head: the deadline needs to SEE no live run behind it.
  defp decide_with_runs(forge_opts, runs) do
    c = %{ctx(Forge, forge_opts) | opts: [runs_for_sha_fun: fn _r, _s, _f, _o -> runs end]}
    CiGate.decide(42, "lcars/issue-7-engineer", c, fn -> :required end)
  end

  # Inject job state independently from PR age and status.
  defp decide_unclaimed(forge_opts, jobs, lister \\ nil) do
    lister = lister || fn "fleet/demo", ".gitea/workflows", _ -> {:ok, ["ci.yml"]} end

    c = %{
      ctx(Forge, forge_opts)
      | opts: [
          list_dir_fun: lister,
          runs_for_sha_fun: fn _repo, _sha, _f, _o -> {:ok, [%{"id" => 7}]} end,
          run_jobs_fun: fn _repo, id, _o -> {:ok, if(id == 7, do: jobs, else: history_jobs())} end,
          recent_runs_fun: fn _repo, _f, _o -> {:ok, %{runs: history_runs(), total: nil}} end
        ]
    }

    CiGate.decide(42, "lcars/issue-7-engineer", c, fn -> :required end)
  end

  describe "un job que personne ne reclame" do
    # Bench responses used queued; waiting is a compatibility fixture, not an observed API guarantee.
    @queued [%{"status" => "queued", "runner_id" => 0, "labels" => ["ubuntu-22.04"]}]
    @waiting [%{"status" => "waiting", "runner_id" => 0, "labels" => ["ubuntu-22.04"]}]

    test "au-dela du delai court: escalade en NOMMANT le label, sans attendre 45 min" do
      # A ten-minute-old PR crosses the short deadline but not the generic deadline.
      stale = Forge.iso_ago(10 * 60)

      assert {:escalate, {:ci_stalled, :unclaimed}, msg} =
               decide_unclaimed([_ci: {:ok, :none}, _updated_at: stale], @queued)

      # Include the requested runner label so the escalation identifies what to investigate.
      assert msg =~ "ubuntu-22.04"
      assert msg =~ "AUCUN RUNNER"
    end

    test "sous le delai court: on attend, un runner met des secondes a reclamer" do
      fresh = Forge.iso_ago(30)

      assert {:wait, :ci_pending} =
               decide_unclaimed([_ci: {:ok, :none}, _updated_at: fresh], @queued)
    end

    test "le nom INTERNE `waiting` est accepte aussi — une conversion n'est pas un contrat" do
      stale = Forge.iso_ago(10 * 60)

      assert {:escalate, {:ci_stalled, :unclaimed}, _msg} =
               decide_unclaimed([_ci: {:ok, :none}, _updated_at: stale], @waiting)
    end

    # Capacité 1 : un job en file ATTEND son tour, runner_id 0 — exactement comme un job orphelin.
    # Ce qui les sépare : son label est-il servi ?
    # Relecture hostile, 2026-10-15 : sur une PR, Gitea pose `pending` dès qu'un job existe — le
    # contrôle des labels ne vivait que sur le chemin sans statut.
    test "STATUT `pending` et label jamais servi : l'escalade nomme le label aussi" do
      stale = Forge.iso_ago(10 * 60)

      assert {:escalate, {:ci_stalled, :unclaimed}, msg} =
               decide_unclaimed([_ci: {:ok, :pending}, _updated_at: stale], [
                 %{"status" => "queued", "runner_id" => 0, "labels" => ["gpu-x"]}
               ])

      assert msg =~ "gpu-x"
    end

    test "un job en file pour le label du GABARIT (`shell`) : c'est la file, on attend" do
      stale = Forge.iso_ago(10 * 60)
      queued = [%{"status" => "queued", "runner_id" => 0, "labels" => ["shell"]}]

      assert {:wait, :ci_pending} =
               decide_unclaimed([_ci: {:ok, :none}, _updated_at: stale], queued)
    end

    test "un job en file pour un label qu'un runner a DÉJÀ servi dans ce dépôt : c'est la file" do
      stale = Forge.iso_ago(10 * 60)
      Process.put(:history_runs, [%{id: 3}])

      Process.put(:history_jobs, [
        %{"status" => "completed", "runner_id" => 1, "labels" => ["gpu"]}
      ])

      queued = [%{"status" => "queued", "runner_id" => 0, "labels" => ["gpu"]}]

      assert {:wait, :ci_pending} =
               decide_unclaimed([_ci: {:ok, :none}, _updated_at: stale], queued)
    end

    test "job ASSIGNE: c'est du travail, pas une impasse — meme vieux" do
      # Queued status alone does not mean unclaimed when runner_id is present.
      stale = Forge.iso_ago(10 * 60)
      assigned = [%{"status" => "queued", "runner_id" => 3, "labels" => ["shell"]}]

      assert {:wait, :ci_pending} =
               decide_unclaimed([_ci: {:ok, :none}, _updated_at: stale], assigned)
    end

    test "aucun run lisible: on ne fabrique pas d'impasse, l'attente bornee reprend" do
      # Unreadable runs retain the generic wait, which can still expire later.
      stale = Forge.iso_ago(10 * 60)

      c = %{
        ctx(Forge, _ci: {:ok, :none}, _updated_at: stale)
        | opts: [
            list_dir_fun: fn "fleet/demo", ".gitea/workflows", _ -> {:ok, ["ci.yml"]} end,
            runs_for_sha_fun: fn _r, _s, _f, _o -> {:error, {:http, 500, "boom"}} end
          ]
      }

      assert {:wait, :ci_pending} =
               CiGate.decide(42, "lcars/issue-7-engineer", c, fn -> :required end)
    end

    test "AUCUN workflow: l'impasse d'origine passe AVANT — elle est plus precise" do
      # Missing workflow takes precedence over probing unclaimed jobs.
      lister = fn "fleet/demo", _dir, _ -> {:error, :not_found} end
      stale = Forge.iso_ago(10 * 60)

      assert {:escalate, {:ci_impossible, :no_workflow}, _} =
               decide_unclaimed([_ci: {:ok, :none}, _updated_at: stale], @waiting, lister)
    end
  end

  # #543 — 2026-12-07 02:04:53 : la lecture des 5 derniers runs expire au bout de 10 s, et PR #542
  # escalade « AUCUN RUNNER » sur `lcars-ci`, que le runner 7 servait. Une lecture ratée ne montre
  # aucun label non servi : la porte retombe sur ses autres bornes, jamais sur `:unclaimed`.
  describe "l'historique des labels servis ne se lit pas (#543)" do
    @lcars_ci [%{"status" => "queued", "runner_id" => 0, "labels" => ["lcars-ci"]}]
    @lcars_ci_taken [%{"status" => "completed", "runner_id" => 7, "labels" => ["lcars-ci"]}]
    @timeout {:error, {:transport, :timeout}}

    # Une PR de `min` minutes, statut `ci`.
    defp aged(min, ci \\ {:ok, :pending}), do: [_ci: ci, _updated_at: Forge.iso_ago(min * 60)]

    # Le run de la tête (id 7) se lit toujours : son job attend sur `lcars-ci`. Seul l'historique
    # suit le test : `recent_runs` (ce que rend la liste des runs récents) et `jobs_of` (les jobs
    # d'un run de l'historique, par id).
    defp decide_history(forge_opts, recent_runs, jobs_of, extra \\ []) do
      jobs_fun = fn
        _repo, 7, _o -> {:ok, @lcars_ci}
        _repo, id, _o -> jobs_of.(id)
      end

      seams = [
        list_dir_fun: fn "fleet/demo", ".gitea/workflows", _ -> {:ok, ["ci.yml"]} end,
        runs_for_sha_fun: fn _repo, _sha, _f, _o -> {:ok, [%{"id" => 7}]} end,
        run_jobs_fun: jobs_fun,
        recent_runs_fun: fn _repo, _f, _o -> recent_runs end
      ]

      c = %{ctx(Forge, forge_opts) | opts: Keyword.merge(seams, extra)}
      CiGate.decide(42, "lcars/issue-7-engineer", c, fn -> :required end)
    end

    test "critère 1 — la liste des runs récents expire (le cas du 2026-12-07) : attente, pas d'escalade" do
      served = fn _id -> {:ok, @lcars_ci_taken} end

      for ci <- [{:ok, :pending}, {:ok, :none}] do
        assert {:wait, {:ci_unreadable, {:served_labels, {:runs, {:transport, :timeout}}}}} =
                 decide_history(aged(10, ci), @timeout, served)
      end
    end

    test "critère 1 — la tête se lit, un run de l'historique a des jobs illisibles : attente" do
      runs = {:ok, %{runs: [%{id: 3}], total: nil}}
      jobs = fn 3 -> @timeout end

      assert {:wait, {:ci_unreadable, {:served_labels, {:jobs, 3, @timeout}}}} =
               decide_history(aged(10), runs, jobs)
    end

    test "une liste des runs récents sans `runs` n'est pas une lecture réussie" do
      jobs = fn _id -> {:ok, []} end

      assert {:wait, {:ci_unreadable, {:served_labels, {:runs, {:ok, %{total: 0}}}}}} =
               decide_history(aged(10), {:ok, %{total: 0}}, jobs)
    end

    test "lecture partielle : un label vu servi dans un run lisible reste servi — c'est la file" do
      runs = {:ok, %{runs: [%{id: 3}, %{id: 4}], total: nil}}

      jobs = fn
        3 -> {:ok, @lcars_ci_taken}
        4 -> @timeout
      end

      assert {:wait, :ci_pending} = decide_history(aged(10), runs, jobs)
    end

    test "lecture partielle : un label que les runs lisibles ne montrent pas servi fait attendre" do
      runs = {:ok, %{runs: [%{id: 3}, %{id: 4}], total: nil}}

      jobs = fn
        3 -> {:ok, [%{"status" => "completed", "runner_id" => 1, "labels" => ["shell"]}]}
        4 -> @timeout
      end

      assert {:wait, {:ci_unreadable, {:served_labels, {:jobs, 4, @timeout}}}} =
               decide_history(aged(10), runs, jobs)
    end

    test "TÉMOIN — l'historique lu, sans `lcars-ci` pris : l'escalade `:unclaimed` part comme avant" do
      runs = {:ok, %{runs: [%{id: 3}], total: nil}}
      jobs = fn 3 -> {:ok, []} end

      assert {:escalate, {:ci_stalled, :unclaimed}, msg} = decide_history(aged(10), runs, jobs)
      assert msg =~ "lcars-ci"
    end

    test "critère 3 — illisible tour après tour, 50 min, rien de vivant : la borne `:pending` escalade" do
      jobs = fn _id -> {:ok, []} end

      for _tour <- 1..3 do
        assert {:escalate, {:ci_stalled, :pending}, msg} =
                 decide_history(aged(50), @timeout, jobs)

        refute msg =~ "AUCUN RUNNER"
      end
    end

    test "critère 3 — illisible, 50 min, en file sur un runner inactif : la borne `:queue` escalade" do
      jobs = fn _id -> {:ok, []} end
      queued = fn _r, _s, _f, _o -> {:ok, [%{"id" => 7, "status" => "queued"}]} end
      idle = fn _org, _filters, _o -> {:ok, %{jobs: [], total: 0}} end

      extra = [runs_for_sha_fun: queued, org_jobs_fun: idle]

      assert {:escalate, {:ci_stalled, :queue}, _msg} =
               decide_history(aged(50), @timeout, jobs, extra)
    end

    test "critère 3 — illisible, 50 min, un run de la tête a démarré : attente nommée illisible" do
      jobs = fn _id -> {:ok, []} end
      running = fn _r, _s, _f, _o -> {:ok, [%{"id" => 7, "status" => "in_progress"}]} end

      assert {:wait, {:ci_unreadable, {:served_labels, {:runs, _}}}} =
               decide_history(aged(50), @timeout, jobs, runs_for_sha_fun: running)
    end
  end

  describe "the card governs" do
    test ":ignore short-circuits before touching the forge" do
      assert {:proceed, nil} = decide([], :ignore, ForbiddenForge)
    end
  end

  # Separate clients exercise report-capability presence and status-only compatibility.
  defmodule ForgeWithContexts do
    defdelegate get_pull(repo, n, opts),
      to: Fleet.Pilot.StepDispatcher.ReviewLifecycle.CiGateTest.Forge

    defdelegate iso_ago(age_sec), to: Fleet.Pilot.StepDispatcher.ReviewLifecycle.CiGateTest.Forge
    def commit_ci_state(_repo, _sha, opts), do: Keyword.get(opts, :_ci, {:ok, :none})

    def commit_ci_report(_repo, _sha, opts) do
      case Keyword.get(opts, :_ci, {:ok, :none}) do
        {:ok, state} -> {:ok, {state, Keyword.get(opts, :_contexts, [])}}
        other -> other
      end
    end
  end

  describe "6-140 — le vert ne dit pas QUI l'a produit" do
    test "les contextes remontent dans le FAIT remis au juge" do
      assert {:proceed, %{state: :success, contexts: ["CI / no-harness-yet (pull_request)"]}} =
               decide(
                 [_ci: {:ok, :success}, _contexts: ["CI / no-harness-yet (pull_request)"]],
                 :required,
                 ForgeWithContexts
               )
    end

    test "un seam qui ignore la lecture des contextes garde son contrat, contextes VIDES" do
      assert {:proceed, %{state: :success, contexts: []}} = decide(_ci: {:ok, :success})
    end
  end

  describe "the three states" do
    test "success -> proceed, and the FACT carries the sha the gate measured" do
      assert {:proceed, %{state: :success, sha: "cafebabe1234567890"}} =
               decide(_ci: {:ok, :success})
    end

    test "failure -> refuse, and the message names the sha (the marker keys on it)" do
      assert {:refuse, :ci_red, message} = decide(_ci: {:ok, :failure})
      assert message =~ "cafebabe"
      assert message =~ "ROUGE"
    end

    test "pending on a fresh head -> bounded wait, no judge" do
      assert {:wait, :ci_pending} = decide(_ci: {:ok, :pending})
    end

    test "NO status at all is NOT success — it waits like pending" do
      assert {:wait, :ci_pending} = decide(_ci: {:ok, :none})
    end
  end

  describe "the deadline is the point" do
    # Keep this expected threshold independent from production so changing the constant fails the test.
    @deadline_sec 45 * 60

    test "l'echeance EST de 45 minutes — le seul endroit qui nomme le nombre" do
      assert CiGate.pending_deadline_sec() == @deadline_sec,
             "l'echeance a bouge : si c'est voulu, ce temoin est l'endroit ou on le dit"
    end

    test "pending past the deadline, NOTHING live behind it: escalates instead of waiting forever" do
      stale = Forge.iso_ago(@deadline_sec + 60)

      assert {:escalate, {:ci_stalled, :pending}, message} =
               decide_with_runs([_ci: {:ok, :pending}, _updated_at: stale], {:ok, []})

      assert message =~ "runner"
    end

    test "an absent rail past the deadline escalates under its OWN name (:none, not :pending)" do
      stale = Forge.iso_ago(@deadline_sec + 60)

      assert {:escalate, {:ci_stalled, :none}, _} =
               decide_with_runs([_ci: {:ok, :none}, _updated_at: stale], {:ok, []})
    end

    # ⚖ capitaine, 2026-10-15 : une passe sur tous les projets à la fois, et la moitié escaladait
    # derrière la file. Une file n'est pas une panne : le run est borné par la forge, pas par l'âge.
    test "past the deadline, a run QUEUED or RUNNING for this head is a queue: the gate waits" do
      stale = Forge.iso_ago(@deadline_sec + 600)

      # ticket 38 : une file se lit sur le runner — ici actif, un job en cours dans l'org
      busy = fn _org, _f, _o -> {:ok, %{jobs: [%{"status" => "in_progress"}], total: 1}} end

      for status <- ["queued", "in_progress"] do
        c = %{
          ctx(Forge, _ci: {:ok, :pending}, _updated_at: stale)
          | opts: [
              runs_for_sha_fun: fn _r, _s, _f, _o -> {:ok, [%{"id" => 9, "status" => status}]} end,
              org_jobs_fun: busy
            ]
        }

        assert {:wait, :ci_pending} =
                 CiGate.decide(42, "lcars/issue-7-engineer", c, fn -> :required end)
      end
    end

    test "past the deadline, an unreadable run list waits under its OWN reason, not a queue's" do
      stale = Forge.iso_ago(@deadline_sec + 600)

      assert {:wait, {:ci_unreadable, {:runs, :boom}}} =
               decide_with_runs([_ci: {:ok, :pending}, _updated_at: stale], {:error, :boom})
    end

    # Relecture hostile, 2026-10-15 : une file qui ne bouge plus (un runner parti, que le runtime ne
    # voit pas) n'avait plus de borne que l'abandon de Gitea — un jour, puis un faux rouge.
    # Ticket 38 : la file se mesure sur le runner, plus sur l'âge de la PR (describe plus bas).
    test "a queue on an idle runner (every live run still queued) escalates by name" do
      six_h = Forge.iso_ago(6 * 3600 + 60)
      idle = fn _org, _f, _o -> {:ok, %{jobs: [], total: 0}} end

      c = %{
        ctx(Forge, _ci: {:ok, :pending}, _updated_at: six_h)
        | opts: [
            runs_for_sha_fun: fn _r, _s, _f, _o -> {:ok, [%{"id" => 9, "status" => "queued"}]} end,
            org_jobs_fun: idle
          ]
      }

      assert {:escalate, {:ci_stalled, :queue}, msg} =
               CiGate.decide(42, "lcars/issue-7-engineer", c, fn -> :required end)

      assert msg =~ "EN FILE"

      # a run that has started is not a stuck queue: the forge bounds it
      assert {:wait, :ci_pending} =
               decide_with_runs(
                 [_ci: {:ok, :pending}, _updated_at: six_h],
                 {:ok,
                  [%{"id" => 9, "status" => "queued"}, %{"id" => 8, "status" => "in_progress"}]}
               )
    end

    test "AUCUN workflow dans le depot → impasse nommee AU PREMIER TICK, pas au bout de 45 min" do
      # A readable absence of workflow names must not spend the full runner-wait interval.
      lister = fn "fleet/demo", _dir, _opts -> {:error, :not_found} end

      assert {:escalate, {:ci_impossible, :no_workflow}, msg} =
               decide_with_lister([_ci: {:ok, :none}], lister)

      # Mention both adding a workflow and choosing an explicit ignore policy.
      assert msg =~ "AUCUN WORKFLOW"
      assert msg =~ ".gitea/workflows"
      assert msg =~ "ignore"
    end

    test "un workflow declare → l'attente bornee reprend ses droits (rien ne change)" do
      lister = fn
        "fleet/demo", ".gitea/workflows", _ -> {:ok, ["ci.yml"]}
        "fleet/demo", _, _ -> {:error, :not_found}
      end

      assert {:wait, :ci_pending} = decide_with_lister([_ci: {:ok, :none}], lister)
    end

    test "`.github/workflows` compte aussi — Gitea sert les deux" do
      lister = fn
        "fleet/demo", ".github/workflows", _ -> {:ok, ["build.yaml"]}
        "fleet/demo", _, _ -> {:error, :not_found}
      end

      assert {:wait, :ci_pending} = decide_with_lister([_ci: {:ok, :none}], lister)
    end

    test "un repertoire sans fichier de workflow n'est pas un rail" do
      # Directory presence alone is insufficient; the gate looks for YAML filenames.
      lister = fn "fleet/demo", _dir, _ -> {:ok, ["README.md", ".keep"]} end

      assert {:escalate, {:ci_impossible, :no_workflow}, _} =
               decide_with_lister([_ci: {:ok, :none}], lister)
    end

    test "listing ILLISIBLE → on attend : inconnu n'est pas absent" do
      # An unreadable listing is not evidence of missing workflows; this fixture is below the deadline.
      lister = fn "fleet/demo", _dir, _ -> {:error, {:http, 500, "boom"}} end

      assert {:wait, :ci_pending} = decide_with_lister([_ci: {:ok, :none}], lister)
    end

    test "just under the deadline still waits — the bound is a threshold, not a mood" do
      fresh = Forge.iso_ago(@deadline_sec - 60)
      assert {:wait, :ci_pending} = decide(_ci: {:ok, :pending}, _updated_at: fresh)
    end

    test "an unreadable date waits rather than escalating on a date it could not read" do
      # Preserve the choice not to escalate on an unreadable date, while naming the unbounded wait.
      assert {:wait, {:ci_deadline_unreachable, :no_pull_date}} =
               decide(_ci: {:ok, :pending}, _updated_at: "pas-une-date")
    end

    test "TEMOIN — une date LISIBLE et fraiche rend le motif ordinaire, pas celui-la" do
      # Fresh readable dates distinguish the ordinary wait from the missing-clock case.
      fresh = Forge.iso_ago(60)
      assert {:wait, :ci_pending} = decide(_ci: {:ok, :pending}, _updated_at: fresh)
    end

    test "le motif hors-d'atteinte porte l'etiquette de sa porte — il n'invente pas un mur" do
      # Distinct reasons share the existing CI wait label.
      assert Fleet.Labels.wait_for({:ci_deadline_unreachable, :no_pull_date}) ==
               Fleet.Labels.wait_for({:ci_unreadable, :timeout})
    end
  end

  # Ticket 38 : « file bloquée » mesurée sur l'activité du runner partagé, pas sur l'âge de la PR. À
  # chaque reprise après un arrêt, toutes les PR avaient vieilli pendant l'arrêt et la porte
  # escaladait « EN FILE > 6 h » alors que le runner venait de repartir (9 escalades, 10-29..31).
  describe "la file mesurée sur le runner (ticket 38)" do
    # Les durées sont écrites ici, pas dérivées des constantes : une dérive de seuil doit rougir.
    @min 60
    @hour 3600
    @epoch "1970-01-01T00:00:00Z"

    defp job(repo, status, started_ago_sec) do
      started = if started_ago_sec, do: Forge.iso_ago(started_ago_sec), else: @epoch

      %{
        "id" => System.unique_integer([:positive]),
        "url" => "http://forge/api/v1/repos/#{repo}/actions/jobs/1",
        "status" => status,
        "runner_id" => if(started_ago_sec, do: 1, else: 0),
        "labels" => ["shell"],
        "started_at" => started
      }
    end

    # Le runner de la forge vu par l'org : les jobs `in_progress` et les jobs `completed` (paginés
    # comme la forge, 50 par page, dans l'ordre donné). Chaque lecture est envoyée au test.
    defp runner(in_progress, completed) do
      fn org, filters, _opts ->
        send(self(), {:org_jobs, org, filters})
        limit = Keyword.fetch!(filters, :limit)
        page = Keyword.get(filters, :page, 1)

        all =
          case Keyword.fetch!(filters, :status) do
            "in_progress" -> in_progress
            "completed" -> completed
          end

        {:ok, %{jobs: Enum.slice(all, (page - 1) * limit, limit), total: length(all)}}
      end
    end

    defp queued_ctx(pr_age_sec, org_jobs_fun) do
      %{
        ctx(Forge, _ci: {:ok, :pending}, _updated_at: Forge.iso_ago(pr_age_sec))
        | opts: [
            runs_for_sha_fun: fn "fleet/demo", _s, _f, _o ->
              {:ok, [%{"id" => 9, "status" => "queued"}, %{"id" => 8, "status" => "queued"}]}
            end,
            org_jobs_fun: org_jobs_fun
          ]
      }
    end

    defp gate(c), do: CiGate.decide(42, "lcars/issue-7-engineer", c, fn -> :required end)
    defp stalled?(c), do: CiGate.pending_stalled?(42, "lcars/issue-7-engineer", c)

    test "critère 1 — reprise : PR de 10 h en file, un job démarré il y a 10 min dans un AUTRE dépôt → attente" do
      # le job a démarré puis fini ; aucun job en cours au moment de la lecture
      c = queued_ctx(10 * @hour, runner([], [job("fleet/other", "success", 10 * @min)]))

      assert {:wait, :ci_pending} = gate(c)
      assert :waiting = stalled?(c)

      # la lecture porte sur l'org, tous dépôts confondus — pas sur le seul dépôt de la PR
      assert_received {:org_jobs, "fleet", [status: "in_progress", limit: 1]}
      assert_received {:org_jobs, "fleet", [status: "completed", limit: 50]}
    end

    test "critère 1 — le même job encore en cours : attente, en une seule lecture" do
      c = queued_ctx(10 * @hour, runner([job("fleet/other", "in_progress", 10 * @min)], []))

      assert {:wait, :ci_pending} = gate(c)
      assert :waiting = stalled?(c)
      refute_received {:org_jobs, _, [{:status, "completed"} | _]}
    end

    test "critère 2 — reprise, job GELÉ en cours depuis 20 h (basilisk #865) → attente, sans escalade" do
      frozen = job("fleet/basilisk", "in_progress", 20 * @hour)
      c = queued_ctx(10 * @hour, runner([frozen], [job("fleet/basilisk", "success", 30 * @hour)]))

      assert {:wait, :ci_pending} = gate(c)
      assert :waiting = stalled?(c)
    end

    test "critère 3 — runner mort, PR de 1 h (au-delà de 45 min, en deçà de 6 h) → escalade" do
      dead =
        runner([], [job("fleet/other", "success", 7 * @hour), job("fleet/demo", "cancelled", nil)])

      c = queued_ctx(1 * @hour, dead)

      assert {:escalate, {:ci_stalled, :queue}, msg} = gate(c)
      assert msg =~ "EN FILE"
      assert msg =~ "le runner n'a rien démarré ni exécuté depuis plus de 6 h"
      assert msg =~ "`fleet`"
      assert :stalled = stalled?(c)
    end

    test "critère 3 — runner mort, PR de 10 h → escalade aussi" do
      c = queued_ctx(10 * @hour, runner([], []))

      assert {:escalate, {:ci_stalled, :queue}, _} = gate(c)
      assert :stalled = stalled?(c)
    end

    test "la fenêtre est de 6 h : un job démarré il y a 5 h 50 garde le runner actif" do
      c =
        queued_ctx(1 * @hour, runner([], [job("fleet/other", "failure", 5 * @hour + 50 * @min)]))

      assert {:wait, :ci_pending} = gate(c)
      assert :waiting = stalled?(c)
    end

    test "les jobs de l'org ne sont pas ordonnés : la DERNIÈRE page est lue aussi" do
      old = for _ <- 1..119, do: job("fleet/other", "success", 30 * @hour)
      c = queued_ctx(1 * @hour, runner([], old ++ [job("fleet/other", "success", 10 * @min)]))

      assert {:wait, :ci_pending} = gate(c)
      assert_received {:org_jobs, "fleet", [status: "completed", limit: 50, page: 3]}

      # le même historique sans le job récent : le runner est inactif
      c = queued_ctx(1 * @hour, runner([], old))
      assert {:escalate, {:ci_stalled, :queue}, _} = gate(c)
    end

    test "critère 4 — plancher : PR de 2 min en file, runner inactif depuis 7 h → attente, rien n'est lu" do
      c = queued_ctx(2 * @min, runner([], [job("fleet/other", "success", 7 * @hour)]))

      assert {:wait, :ci_pending} = gate(c)
      assert :waiting = stalled?(c)
      refute_received {:org_jobs, _, _}
    end

    test "critère 5 — activité illisible : la porte attend sous sa propre raison, la remédiation attend" do
      boom = fn _org, _f, _o -> {:error, {:http, 500, "boom"}} end
      c = queued_ctx(10 * @hour, boom)

      assert {:wait, {:ci_runner_unreadable, {:org_jobs, {:http, 500, "boom"}}}} = gate(c)
      assert :waiting = stalled?(c)

      # la raison a sa place dans la table des attentes, sous l'étiquette de la porte CI
      assert Fleet.Labels.wait_for({:ci_runner_unreadable, :boom}) ==
               Fleet.Labels.wait_for(:ci_pending)
    end

    test "critère 5 — la seconde lecture (jobs finis) illisible : attente aussi, jamais d'escalade" do
      half = fn
        _org, [{:status, "in_progress"} | _], _o -> {:ok, %{jobs: [], total: 0}}
        _org, _f, _o -> {:ok, %{"unexpected" => true}}
      end

      assert {:wait, {:ci_runner_unreadable, {:org_jobs, _}}} = gate(queued_ctx(10 * @hour, half))
      assert :waiting = stalled?(queued_ctx(10 * @hour, half))
    end

    test "critère 6 — rien de vivant au-delà de 45 min : `:none` escalade comme avant, sans lire le runner" do
      c = queued_ctx(1 * @hour, runner([job("fleet/other", "in_progress", 60)], []))
      c = %{c | opts: Keyword.put(c.opts, :runs_for_sha_fun, fn _r, _s, _f, _o -> {:ok, []} end)}

      assert {:escalate, {:ci_stalled, :pending}, _} = gate(c)
      assert :stalled = stalled?(c)
      refute_received {:org_jobs, _, _}
    end
  end

  # The report as the forge serves it, one reading after another: each reading takes the next
  # answer of the test's script (the last one stays) and is sent to the test.
  defmodule ReplayForge do
    defdelegate get_pull(repo, n, opts),
      to: Fleet.Pilot.StepDispatcher.ReviewLifecycle.CiGateTest.Forge

    def commit_ci_state(_repo, _sha, _opts), do: raise("the report API is the one read here")

    def commit_ci_report(_repo, _sha, _opts) do
      [answer | rest] = Process.get(:reports)
      if rest != [], do: Process.put(:reports, rest)

      send(self(), {:report_read, answer})

      case answer do
        {:ok, state} -> {:ok, {state, ["CI / gates (pull_request)"]}}
        other -> other
      end
    end
  end

  # Issue #531 : PR #526, 2026-12-06 — le run 8781 (`pull_request`) finit en succès à 08:13:46Z, son
  # statut est posé à 08:13:47Z, et la porte, qui avait lu `pending` puis plus aucun run vivant,
  # escalade « AUCUN run de ce commit en file ni en cours » à 08:13:47Z. Deux lectures, pas un instant.
  describe "un run qui finit entre la lecture du statut et celle des runs (#531)" do
    # Écrit ici, pas dérivé de la constante : une dérive du seuil doit rougir.
    @past_deadline 45 * 60 + 60

    defp race_ctx(reports, runs, state_age \\ @past_deadline) do
      Process.put(:reports, reports)

      %{
        ctx(ReplayForge, _updated_at: Forge.iso_ago(state_age))
        | opts: [
            runs_for_sha_fun: fn _r, _s, _f, _o ->
              send(self(), :runs_read)
              {:ok, runs}
            end,
            run_jobs_fun: fn _r, _id, _o -> {:ok, []} end,
            list_dir_fun: fn "fleet/demo", ".gitea/workflows", _ -> {:ok, ["ci.yml"]} end,
            org_jobs_fun: fn _org, _f, _o -> raise("no queue here: the runner is not read") end
          ]
      }
    end

    defp race_gate(c), do: CiGate.decide(42, "lcars/issue-7-engineer", c, fn -> :required end)

    # `pending_stalled?/3` does not make the first reading (its caller did): its script starts at
    # the second.
    defp race_stalled?(reports, runs) do
      CiGate.pending_stalled?(42, "lcars/issue-7-engineer", race_ctx(reports, runs))
    end

    # Le run 8781, tel que `runs_for_sha` le sert une fois fini.
    defp pr_run(event \\ "pull_request"),
      do: %{"id" => 8781, "event" => event, "status" => "completed", "conclusion" => "success"}

    test "critère 1 — un run de PR de la tête vient de finir, statut encore pending : la porte attend" do
      for event <- ["pull_request", "pull_request_target"] do
        c = race_ctx([{:ok, :pending}], [pr_run(event)])

        assert {:wait, :ci_pending} = race_gate(c)
        assert :waiting = race_stalled?([{:ok, :pending}], [pr_run(event)])
      end
    end

    test "critère 1 — aucun run vivant, le rapport relu est vert : la porte procède sur ce vert" do
      c = race_ctx([{:ok, :pending}, {:ok, :success}], [])

      assert {:proceed,
              %{
                state: :success,
                sha: "cafebabe1234567890",
                contexts: ["CI / gates (pull_request)"]
              }} =
               race_gate(c)

      assert_received {:report_read, {:ok, :pending}}
      assert_received {:report_read, {:ok, :success}}
      assert :waiting = race_stalled?([{:ok, :success}], [])
    end

    test "critère 1 — aucun run vivant, le rapport relu est rouge : la porte refuse sur ce rouge" do
      c = race_ctx([{:ok, :pending}, {:ok, :failure}], [])

      assert {:refuse, :ci_red, msg} = race_gate(c)
      assert msg =~ "CI ROUGE sur cafebabe"
      assert :waiting = race_stalled?([{:ok, :failure}], [])
    end

    test "critère 2 — aucun run de PR, ni vivant ni fini : même message, essai fini ou pas" do
      # Un essai `ci_trial` rouge et une sonde, finis, sur le même sha : ce n'est pas la CI de la PR.
      dispatched = [
        %{
          "id" => 9001,
          "event" => "workflow_dispatch",
          "path" => "ci.yml@refs/heads/lcars/issue-7-engineer",
          "head_sha" => "cafebabe1234567890",
          "status" => "completed",
          "conclusion" => "failure"
        },
        %{
          "id" => 9002,
          "event" => "workflow_dispatch",
          "path" => "probe-test-relevance.yml@refs/heads/lcars/probe",
          "head_sha" => "cafebabe1234567890",
          "status" => "completed",
          "conclusion" => "success"
        }
      ]

      for state <- [:pending, :none], runs <- [[], dispatched] do
        {:escalate, {:ci_stalled, ^state}, reference} =
          decide_with_runs(
            [_ci: {:ok, state}, _updated_at: Forge.iso_ago(@past_deadline)],
            {:ok, []}
          )

        assert {:escalate, {:ci_stalled, ^state}, ^reference} =
                 race_gate(race_ctx([{:ok, state}], runs))

        assert reference =~ "AUCUN run de ce commit en file ni en cours"
        assert :stalled = race_stalled?([{:ok, state}], runs)
      end
    end

    test "critère 4 — la seconde lecture du rapport échoue : attente `ci_unreadable`, jamais d'escalade" do
      c = race_ctx([{:ok, :pending}, {:error, :timeout}], [])

      assert {:wait, {:ci_unreadable, :timeout}} = race_gate(c)
      assert :waiting = race_stalled?([{:error, :timeout}], [])
    end

    test "critère 5 — vert ou rouge à la première lecture : une seule lecture, aucun run lu" do
      for {state, decision} <- [success: :proceed, failure: :refuse] do
        c = race_ctx([{:ok, state}, {:error, :second_read}], [])

        assert ^decision = elem(race_gate(c), 0)
        assert_received {:report_read, {:ok, ^state}}
        refute_received {:report_read, _}
        refute_received :runs_read
      end
    end

    test "sous le plancher de 45 min, rien n'est relu : la règle n'est pas lue" do
      c = race_ctx([{:ok, :pending}, {:ok, :success}], [], 60)

      assert {:wait, :ci_pending} = race_gate(c)
      assert_received {:report_read, {:ok, :pending}}
      refute_received {:report_read, _}
      refute_received :runs_read
    end
  end

  describe "unknown is never green" do
    test "an unreadable PR defers, it does not guess a state" do
      assert {:wait, {:ci_head_unreadable, :boom}} = decide(_pull: {:error, :boom})
    end

    test "a PR without a head sha defers under its own name" do
      assert {:wait, {:ci_head_unreadable, {:no_head_sha, _}}} =
               decide(_pull: {:ok, %{"number" => 42}})
    end

    test "an unreadable CI status defers — assuming green would spend a jury on unmeasured code" do
      assert {:wait, {:ci_unreadable, :timeout}} = decide(_ci: {:error, :timeout})
    end
  end

  # Exercise authored card → loader → policy reader, beyond tests that inject a policy atom.
  describe "issue_card_ci/2 — la carte arme reellement la porte" do
    defmodule RoutingForge do
      @moduledoc false
      def get_route(_repo, 7, _opts), do: {:ok, {"brief-gate", "build"}}
      def get_route(_repo, 9, _opts), do: {:ok, {"workshop-direct", "build"}}
      def get_route(_repo, _n, _opts), do: :none
      def system_route(repo, n, opts), do: get_route(repo, n, opts)
    end

    defp card_ctx(loader, opts \\ []) do
      %Ctx{
        forge: RoutingForge,
        loader: nil,
        workflow_map_loader: loader,
        spawner: nil,
        task_queue: nil,
        resolver: fn _, _ -> {:ok, %{}} end,
        repo: "fleet/demo",
        forge_opts: [],
        wake_recovery: fn _, f, _ -> f.() end,
        opts: opts
      }
    end

    defp canon_loader do
      canon = Application.app_dir(:lcars_fleet, "priv/catalogue/workflow/workflow_maps")
      fn name -> Fleet.Workflow.Loader.load!(name, workflow_maps_root: canon) end
    end

    test "une carte canon qui declare `ci: required` rend :required — bout en bout" do
      # Use the real card loader's map, not an already-wrapped result.
      # Assert no warning: the malformed-policy fallback also returns required and could mask a bad read.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert ReviewLifecycle.issue_card_ci(
                   "lcars/issue-7-engineer",
                   card_ctx(canon_loader())
                 ) == :required
        end)

      refute log =~ "no readable `ci` policy",
             "brief-gate declare `ci: required` : ce :required doit venir de la LECTURE de la " <>
               "carte, pas de la clause de garde qui rend la meme valeur quand elle ne comprend pas"
    end

    test "une carte canon qui declare `ci: ignore` rend :ignore — la derogation traverse aussi" do
      # An explicit ignore card must take the permissive path, unlike an undeclared policy.
      assert ReviewLifecycle.issue_card_ci(
               "lcars/issue-9-scribe",
               card_ctx(canon_loader())
             ) == :ignore
    end

    test "une carte qui ne declare RIEN ne prend PAS la branche permissive" do
      # A malformed injected card bypasses schema validation; runtime must require CI and warn.
      loader = fn _ -> %{"name" => "muette", "steps" => %{}} end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert ReviewLifecycle.issue_card_ci(
                   "lcars/issue-7-engineer",
                   card_ctx(loader)
                 ) == :required
        end)

      assert log =~ "no readable `ci` policy",
             "l'alarme doit etre DITE : une carte qui contourne le schema est un defaut, pas un cas"
    end

    @tag :tmp_dir
    test "sans route gravee, la policy suit la carte du PROJET — comme le jury, enfin", %{
      tmp_dir: tmp
    } do
      # No engraved route must use the project's CI policy, as jury lookup does.
      proj = Path.join(tmp, "demo")
      File.mkdir_p!(proj)

      # Write the card before declaring it: declaration validates that an explicit card is loadable.
      maps = Path.join(tmp, "maps")
      File.mkdir_p!(maps)

      File.write!(Path.join(maps, "gated.yaml"), """
      kind: WorkflowMap
      metadata:
        name: gated
      spec:
        max_rework_rounds: 1
        jury: [qualifier]
        ci: required
        steps:
          only:
            role: engineer
      """)

      :ok =
        Fleet.Project.Declaration.write(proj,
          justification: "x",
          workflow_map: "gated",
          workflow_maps_root: maps
        )

      ctx = card_ctx(canon_loader(), code_root: tmp, workflow_maps_root: maps)

      assert ReviewLifecycle.issue_card_ci(
               "lcars/issue-8-engineer",
               ctx
             ) == :required
    end
  end

  describe "les labels servis par contrat" do
    # deploy/accept prouve qu'un runner en ligne sert les `runs-on` du gabarit livré : ce sont eux
    # qu'un job en file attend sans être orphelin. Deux listes qui divergent rendraient la file
    # d'un nouveau projet indistinguable d'une impasse.
    test "sont exactement les labels que l'installeur donne au runner (`PROV_RUNNER_LABELS`)" do
      constantes = Path.join([File.cwd!(), "..", "deploy", "installer-constants.env"])

      [ligne] =
        constantes
        |> File.read!()
        |> String.split("\n")
        |> Enum.filter(&String.starts_with?(&1, "PROV_RUNNER_LABELS="))

      runner =
        ligne
        |> String.replace_prefix("PROV_RUNNER_LABELS=", "")
        |> String.split(",")
        |> Enum.map(&(&1 |> String.split(":", parts: 2) |> hd()))
        |> Enum.sort()

      assert Enum.sort(CiGate.contract_labels()) == runner
    end

    test "couvrent les `runs-on` des workflows du gabarit de projet" do
      dir = Path.join([File.cwd!(), "priv/catalogue/project_template/main/.gitea/workflows"])

      gabarit =
        dir
        |> File.ls!()
        |> Enum.filter(&String.ends_with?(&1, [".yml", ".yaml"]))
        |> Enum.flat_map(fn f ->
          Regex.scan(~r/^\s*runs-on:\s*([A-Za-z0-9._-]+)\s*$/m, File.read!(Path.join(dir, f)),
            capture: :all_but_first
          )
        end)
        |> List.flatten()
        |> Enum.uniq()
        |> Enum.sort()

      assert gabarit != []
      assert gabarit -- CiGate.contract_labels() == []
    end
  end

  # ⚖ ticket #25 : le run de `ci_trial` (ci.yml, workflow_dispatch) vert sur le sha exact de la tête
  # tient lieu de la CI de la PR. Double de la forge : la PR, ses statuts, les runs de sa tête, les
  # jobs du run, le ci.yml lu à ce sha, et les statuts que le gate pose.
  describe "un essai ci_trial vert sur la tête" do
    @head "cafebabe1234567890"

    @ci_yaml """
    name: CI
    on: [pull_request, workflow_dispatch]
    jobs:
      gates:
        runs-on: shell
        steps: [{run: "true"}]
    """

    defp trial_run(fields) do
      Map.merge(
        %{
          "id" => 3001,
          "event" => "workflow_dispatch",
          "path" => "ci.yml@refs/heads/lcars/issue-7-engineer",
          "head_sha" => @head,
          "status" => "completed",
          "conclusion" => "success"
        },
        Map.new(fields, fn {k, v} -> {to_string(k), v} end)
      )
    end

    defp decide_with_trial(runs, forge_opts \\ [_ci: {:ok, :none}]) do
      me = self()

      c = %{
        ctx(ForgeWithContexts, forge_opts)
        | opts: [
            runs_for_sha_fun: fn "fleet/demo", sha, _f, _o ->
              send(me, {:runs_read, sha})
              {:ok, runs}
            end,
            run_jobs_fun: fn "fleet/demo", id, _o ->
              {:ok, [%{"id" => id * 10, "name" => "gates", "conclusion" => "success"}]}
            end,
            get_file_fun: fn "fleet/demo", ".gitea/workflows/ci.yml", o ->
              send(me, {:ci_yml_read_at, o[:ref]})
              {:ok, %{content: @ci_yaml, sha: "blob"}}
            end,
            post_status_fun: fn "fleet/demo", sha, attrs, _o ->
              send(me, {:status_posted, sha, attrs})
              Process.get(:post_result, {:ok, %{}})
            end,
            list_dir_fun: fn "fleet/demo", ".gitea/workflows", _ -> {:ok, ["ci.yml"]} end
          ]
      }

      CiGate.decide(42, "lcars/issue-7-engineer", c, fn -> :required end)
    end

    test "critère 1 — tête sans statut, essai vert sur ce sha : le jury est convoqué sans autre run" do
      assert {:proceed, fact} = decide_with_trial([trial_run([])])
      assert fact == %{state: :success, sha: @head, contexts: ["CI / gates (workflow_dispatch)"]}

      # the statuses the protection of main reads are posted on the head itself
      assert_received {:runs_read, @head}
      assert_received {:ci_yml_read_at, @head}
      assert_received {:status_posted, @head, %{state: "success"} = attrs}
      assert attrs.context == "CI / gates (workflow_dispatch)"
    end

    test "critère 1 — statuts déjà posés à l'ouverture de la PR : le vert passe tel quel" do
      opts = [_ci: {:ok, :success}, _contexts: ["CI / gates (workflow_dispatch)"]]

      assert {:proceed, %{state: :success, contexts: ["CI / gates (workflow_dispatch)"]}} =
               decide_with_trial([trial_run([])], opts)

      refute_received {:status_posted, _, _}
    end

    test "critère 3a — essai rouge, en cours ou annulé : on attend la CI de la PR comme avant" do
      for fields <- [
            [conclusion: "failure"],
            [status: "in_progress", conclusion: nil],
            [status: "queued", conclusion: nil],
            [conclusion: "cancelled"]
          ] do
        assert {:wait, :ci_pending} = decide_with_trial([trial_run(fields)])
      end

      refute_received {:status_posted, _, _}
    end

    test "critère 3a — un essai rouge après un vert sur le même sha : rien ne compte" do
      runs = [trial_run(id: 3001), trial_run(id: 3002, conclusion: "failure")]
      assert {:wait, :ci_pending} = decide_with_trial(runs)
      refute_received {:status_posted, _, _}
    end

    test "critère 3b — essai vert sur un autre sha (la tête a bougé après l'essai) : rien ne compte" do
      assert {:wait, :ci_pending} = decide_with_trial([trial_run(head_sha: "0ldc0ffee")])
      refute_received {:status_posted, _, _}
    end

    test "critère 3c — un essai trial-*.yml vert n'est pas ci.yml : rien ne compte" do
      run = trial_run(path: "trial-uart.yml@refs/heads/lcars/trial-7-engineer")
      assert {:wait, :ci_pending} = decide_with_trial([run])
      refute_received {:status_posted, _, _}
    end

    test "rouge sur la PR, même avec un essai vert : le rouge reste rouge" do
      assert {:refuse, :ci_red, _} = decide_with_trial([trial_run([])], _ci: {:ok, :failure})
      refute_received {:status_posted, _, _}
    end

    test "CI de la PR en cours : l'essai ne la court-circuite pas" do
      assert {:wait, :ci_pending} = decide_with_trial([trial_run([])], _ci: {:ok, :pending})
      refute_received {:status_posted, _, _}
    end

    # Ticket 210 : sur une reprise, l'essai `ci_trial` EST le run `pull_request` de la PR (le push l'a
    # créé, l'essai l'attend au lieu d'en dispatcher un second). La porte n'a rien de neuf à faire :
    # ces deux tests sont des GARDES du comportement conservé.
    test "critère 2 (210) GARDE — reprise : les statuts verts du run de la PR, qui est l'essai, passent seuls" do
      pr_run = trial_run(event: "pull_request", path: "ci.yml@refs/pull/12/head")
      opts = [_ci: {:ok, :success}, _contexts: ["CI / gates (pull_request)"]]

      assert {:proceed, %{state: :success, sha: @head, contexts: ["CI / gates (pull_request)"]}} =
               decide_with_trial([pr_run], opts)

      # ni run cherché ni statut posé : aucun second run n'est attendu
      refute_received {:runs_read, _}
      refute_received {:status_posted, _, _}
    end

    test "(210) GARDE — le run de la PR créé sans statut encore posé n'est pas une preuve : on attend" do
      pr_run =
        trial_run(
          event: "pull_request",
          path: "ci.yml@refs/pull/12/head",
          status: "in_progress",
          conclusion: nil
        )

      assert {:wait, :ci_pending} = decide_with_trial([pr_run])
      refute_received {:status_posted, _, _}
    end

    test "essai vert mais statut refusé par la forge : attente sous sa propre raison, sans jury" do
      Process.put(:post_result, {:error, {:http, 403, "forbidden"}})

      assert {:wait, {:ci_unreadable, {:trial_attest, {:status_not_posted, _, {:http, 403, _}}}}} =
               decide_with_trial([trial_run([])])
    end
  end
end
