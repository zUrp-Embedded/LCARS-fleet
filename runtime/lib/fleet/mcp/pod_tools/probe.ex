defmodule Fleet.MCP.PodTools.Probe do
  @moduledoc """
  Dispatches a named project workflow and returns its LCARS-PROBE facts without
  interpreting verdicts. Public names map to workflow filenames in
  `Fleet.Layout.probe_workflows/0`; adding a name still requires updating that map as well as
  supplying the workflow.

  Repository identity comes from PodResolver and the PR number from PodId. This
  module checks the PR identity shape, not role capabilities. References come from
  the forge and declarations from the delivered SHA, never caller overrides.
  Other inputs are stringified and forwarded without checking workflow declarations.

  The base a delivery is measured against is its PR's divergence point (the forge's `merge_base`),
  never the tip of the base branch, which other PRs move during the review. Without it the probe
  is not dispatched (`merge-base-unknown`).

  Execution status accompanies facts, so an interrupted run without measurements
  remains distinguishable from a completed probe. Workflow success is not enforced here.

  Every FINISHED run carries a verdict, and none invites a second run of the same measure: a run
  that ended without a `verdict` fact is `inapplicable` (`probe-run-died`: the project's copy of the
  workflow, or the job's time cap, killed it before its measure); a measure already taken of this
  head is returned as it was (`cached`), never taken again (`Fleet.MCP.ProbeRuns`).

  A `relevant` comes with `suite_output`: what the suite printed when it ran without the delivered
  code, cut where it names what failed (`Fleet.MCP.PodTools.Probe.SuiteOutput`). It is the
  delivery's output, marked untrusted and kept apart from the facts; a copy of the workflow that
  does not seal gives none, and says why. A `relevant` proves the suite turns red, not that the
  tests of the criteria do: the excerpt is how a judge tells them apart.

  A run not finished when the call's wait runs out is `status: pending` — NO verdict, with its
  `phase`: `queued` (waiting its turn on the runner, behind other projects' jobs) or `in_progress`.
  The next identical call resumes waiting on THAT run. LCARS's clock never judges: the queue is not
  a fault, and the run's own time is bounded by the forge (`timeout-minutes` of the workflow, the
  runner's ceiling) — a run it kills ends `probe-run-died`. Before 2026-10-15 a wait that ran out was
  a verdict (`probe-timeout`), and a judge behind a queue of other projects' CI judged without it.

  The run is read at the rhythm of `Fleet.MCP.PodTools.RunWait` (tens of reads an hour, an end seen
  within 40 s), and a read the forge did not answer — the run's, or the log of one of its jobs — is
  absorbed and read again, never a verdict: an answer that absorbed some says how many
  (`forge_errors`). When the forge stays silent to the end of the wait, the call is `pending` like a
  run still going — phase `unknown` (no read answered) or `completed` (the log unread) — and the
  next identical call reads the same run again. Before 2026-12-07 one read every second ended on the
  first timeout of the forge, and judges judged without a measure of a run that went on to succeed.

  `resume_only: true` is the call of a duplicate whose single-flight wait ran out behind an
  identical call (`Fleet.MCP.PodSocketAcceptor`): it answers as any call does — the measure kept,
  or the run in flight waited on — but never dispatches. With neither, the identical call has not
  dispatched yet, and the answer is `{:identical_call_in_flight, "run_probe"}`.

  A project's copy of the workflow older than the template's `set +e`
  fix is not dispatched (`probe-workflow-stale`): it dies before its verdict.
  """

  alias Fleet.MCP.PodTools.Probe.SuiteOutput
  alias Fleet.MCP.PodTools.RunWait
  alias Fleet.MCP.ProbeRuns

  # Workflows live in the project; their names are Layout's (probe- naming kept distinct from the
  # CI / * contexts required by Onboard.Faces main-branch protection).
  @probes Fleet.Layout.probe_workflows()

  # Instructions-file sections read at the delivered SHA, by exact title (names: Fleet.Layout).
  @instructions Fleet.Layout.project_instructions_file()
  @test_section Fleet.Layout.probe_test_section()
  @harness_section Fleet.Layout.probe_harness_section()

  @fact_prefix "LCARS-PROBE"
  # The line on which a sealing copy of the workflow writes all its facts at its end (`facts/1`).
  @seal_prefix "LCARS-PROBE-SEAL"
  # What ONE call waits before answering `pending`: not a bound on the run (the forge bounds it), a
  # bound on how long a judge's tool call stays open. Under the bridge's read timeout.
  @default_max_wait_ms 25 * 60 * 1000

  @doc """
  How long one call waits for its probe run by default before answering `pending`. The pod's MCP
  bridge must wait longer for the answer (`LCARS_MCP_READ_TIMEOUT`).
  """
  @spec default_max_wait_ms() :: pos_integer()
  def default_max_wait_ms, do: @default_max_wait_ms

  @doc "Les noms de sondes que le rail sait résoudre."
  @spec known() :: [String.t()]
  def known, do: Map.keys(@probes)

  @doc "The project workflow files the known probes dispatch."
  @spec workflow_files() :: [String.t()]
  def workflow_files, do: Map.values(@probes)

  @doc "The CLAUDE.md sections a probe reads, by exact title."
  @spec declared_sections() :: [String.t()]
  def declared_sections, do: [@test_section, @harness_section]

  @doc """
  Runs a known probe for a PR-bound pod and returns facts plus execution metadata.
  """
  @spec run(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(pod_id, probe, inputs \\ %{}, opts \\ [])
      when is_binary(pod_id) and is_binary(probe) and is_map(inputs) do
    with {:ok, workflow} <- resolve_probe(probe),
         {:ok, %{repo: repo, refs: refs}} <-
           Fleet.MCP.PodTools.JudgeTarget.resolve(pod_id, forge(), forge_opts(opts)),
         {:ok, declared} <- declarations(repo, refs.head_sha, opts),
         :ok <- workflow_safe(repo, workflow, refs.base_ref, opts),
         inputs = rail_inputs(refs, declared, inputs),
         # `base_sha` is NOT part of the request: the measure is the head's. The tip of the base
         # branch moves whenever another PR merges, and the forge's merge base may be read before
         # or after it recomputes — a retry would miss its own run and dispatch a twin.
         key = {repo, workflow, Map.delete(inputs, "base_sha")},
         :none <- cached(key),
         {:ok, run_id} <- dispatch_once(key, repo, workflow, refs.base_ref, inputs, opts) do
      measured(key, probe, run_id, await_logs(repo, run_id, opts))
    else
      {:cached, facts} -> {:ok, facts}
      {:unsafe_workflow, file, lines} -> {:ok, unsafe_facts(probe, file, lines)}
      {:stale_workflow, file} -> {:ok, stale_facts(probe, file)}
      :no_merge_base -> {:ok, no_merge_base_facts(probe)}
      other -> other
    end
  end

  @same_measure "Même tête, même mesure : cette sonde a déjà tourné sur ce livrable. Ne la " <>
                  "relance pas — rends ton verdict avec ce résultat."

  defp cached(key) do
    case ProbeRuns.result(key) do
      nil -> :none
      facts -> {:cached, Map.merge(facts, %{"cached" => true, "note" => @same_measure})}
    end
  end

  # A run read to its end: its facts, with a verdict whatever the run gave — and remembered. The
  # forge errors the wait absorbed are said to this caller, never kept with the measure.
  defp measured(key, probe, run_id, {:done, {logs, run_state}, stats}) do
    facts =
      logs
      |> facts()
      |> Map.merge(run_state)
      |> Map.put("probe", probe)
      |> Map.put("run_id", run_id)
      |> with_verdict()
      |> with_suite_output(logs)

    ProbeRuns.done(key, facts)
    {:ok, RunWait.report(facts, stats)}
  end

  # The forge no longer knows the run: forgotten, and said.
  defp measured(key, _probe, _run_id, {:error, {:http, 404, _} = gone, _stats}) do
    ProbeRuns.forget(key)
    {:error, gone}
  end

  # The call's wait ran out, the run goes on — or the forge did not answer to the end of it: NO
  # verdict, the run stays in flight, its age renewed (a long queue is not a forgotten run, and a
  # re-call must not dispatch a twin).
  defp measured(key, probe, run_id, {:pending, phase, stats}) do
    ProbeRuns.remember(key, run_id)

    pending = %{
      "probe" => probe,
      "run_id" => run_id,
      "status" => "pending",
      "phase" => phase,
      "detail" => pending_detail(phase)
    }

    {:ok, RunWait.report(pending, stats)}
  end

  # Any other answer of the forge is its word, returned as it is; the run stays remembered.
  defp measured(_key, _probe, _run_id, {:error, reason, _stats}), do: {:error, reason}

  defp pending_detail("queued"),
    do:
      "la sonde attend son tour sur le runner, derrière les jobs d'autres projets : ce n'est pas " <>
        "une panne, et pas un verdict. Rappelle `run_probe` à l'identique : l'appel reprend " <>
        "l'attente de CE run, il n'en lance pas un autre."

  defp pending_detail("unknown"),
    do:
      "la forge n'a répondu à aucune lecture du run pendant cet appel (erreurs de transport, " <>
        "comptées dans `forge_errors`) : pas de verdict, et le run n'est pas perdu. Rappelle " <>
        "`run_probe` à l'identique : l'appel relit CE run, il n'en lance pas un autre."

  defp pending_detail("completed"),
    do:
      "le run est fini, mais la forge n'a pas rendu son journal pendant cet appel (erreurs de " <>
        "transport, comptées dans `forge_errors`) : pas encore de verdict. Rappelle `run_probe` " <>
        "à l'identique : l'appel relit le journal de CE run, il n'en lance pas un autre."

  defp pending_detail(_in_progress),
    do:
      "la sonde tourne : pas encore de verdict. Rappelle `run_probe` à l'identique pour reprendre " <>
        "l'attente de CE run. Son temps est borné par la forge, pas par toi : si elle le dépasse, " <>
        "le run finit en `probe-run-died`."

  # A run that ended without its verdict line died before its measure.
  defp with_verdict(%{"verdict" => _} = facts), do: facts

  defp with_verdict(facts) do
    Map.merge(facts, %{
      "verdict" => "inapplicable",
      "reason" => "probe-run-died",
      "detail" =>
        "le run s'est terminé (#{Map.get(facts, "conclusion", "?")}) sans rendre de verdict : " <>
          "le script de la sonde est mort avant sa mesure (copie du workflow à mettre à jour, " <>
          "ou plafond de temps du job atteint), ou sa ligne scellée n'est pas arrivée au " <>
          "journal — ce que la suite a imprimé n'en tient jamais lieu. Ce n'est pas un fait " <>
          "sur la livraison. Ne relance pas : la même tête referait la même chose."
    })
  end

  # Beside the facts, never among them: what the suite printed at the measure of a `relevant`, put
  # last so that no key of the log can stand in for it (`Probe.SuiteOutput`).
  defp with_suite_output(facts, logs) do
    case SuiteOutput.entry(logs, facts) do
      nil -> facts
      entry -> Map.put(facts, "suite_output", entry)
    end
  end

  # A run in flight for the same request is waited on, never doubled (`Fleet.MCP.ProbeRuns`): it is
  # remembered as soon as it is dispatched, so a retry after a timeout and a concurrent call whose
  # single-flight wait gave up both find it.
  defp dispatch_once(key, repo, workflow, ref, inputs, opts) do
    case {ProbeRuns.in_flight(key), Keyword.get(opts, :resume_only, false)} do
      {nil, true} ->
        {:error, {:identical_call_in_flight, "run_probe"}}

      {nil, false} ->
        with :ok <- merge_base_known(inputs),
             {:ok, %{run_id: run_id}} <-
               forge_actions().dispatch_workflow(repo, workflow, ref, inputs, forge_opts(opts)) do
          ProbeRuns.remember(key, run_id)
          {:ok, run_id}
        end

      {run_id, _resume_only} ->
        {:ok, run_id}
    end
  end

  # Without the PR's divergence point there is no base to measure against: said, never replaced by
  # the tip of the base branch, whose newer code under the head's harness reads `relevant` (#50).
  defp merge_base_known(%{"base_sha" => base}) when is_binary(base) do
    if String.trim(base) == "", do: :no_merge_base, else: :ok
  end

  defp merge_base_known(_inputs), do: :no_merge_base

  defp no_merge_base_facts(probe) do
    %{
      "probe" => probe,
      "verdict" => "inapplicable",
      "reason" => "merge-base-unknown",
      "detail" =>
        "la forge ne donne pas le point de divergence de cette PR (`merge_base`) : sans " <>
          "lui, la sonde n'a pas de base à mesurer, et elle ne se rabat pas sur la pointe " <>
          "de la branche de base, dont le code plus récent rougirait la suite pour une " <>
          "raison étrangère à la livraison. La sonde n'est pas lancée. Ce n'est pas un fait " <>
          "sur la livraison."
    }
  end

  # ── Le workflow qu'on s'apprête à lancer ────────────────────────────────────────────────────────

  # The project's copy of the workflow runs, not the template's. A copy that still writes
  # `${{ inputs.* }}` into a script turns the delivered CLAUDE.md into code; it is never dispatched.
  # The only accepted use is an env mapping (`NAME: ${{ inputs.x }}`), which the shell never re-reads.
  @env_mapping ~r/^\s*[A-Za-z_][A-Za-z0-9_]*:\s*\$\{\{\s*inputs\.[A-Za-z_][A-Za-z0-9_]*\s*\}\}\s*$/

  defp workflow_safe(repo, workflow, ref, opts) do
    path = Path.join(Fleet.Layout.workflows_dir(), workflow)

    case forge().get_file(repo, path, Keyword.put(forge_opts(opts), :ref, ref)) do
      {:ok, %{content: yaml}} ->
        case {unsafe_lines(yaml), stale?(yaml)} do
          {[_ | _] = lines, _stale?} -> {:unsafe_workflow, workflow, lines}
          {[], true} -> {:stale_workflow, workflow}
          {[], false} -> :ok
        end

      {:error, _} = err ->
        err
    end
  end

  @doc false
  @spec unsafe_lines(String.t()) :: [String.t()]
  def unsafe_lines(yaml) do
    yaml
    |> String.split("\n")
    |> Enum.reject(&String.starts_with?(String.trim_leading(&1), "#"))
    |> Enum.filter(&(String.contains?(&1, "inputs.") and String.contains?(&1, "${{")))
    |> Enum.reject(&Regex.match?(@env_mapping, &1))
    |> Enum.map(&String.trim/1)
  end

  # The template's measure step runs under `set +e` (2026-10-03): `shell: sh` is `sh -e`, and the
  # measure that finds the suite red — the `relevant` case — killed the script before its verdict.
  # A project's copy without it is never dispatched: it would burn the runner to say nothing.
  @doc false
  @spec stale?(String.t()) :: boolean()
  def stale?(yaml) do
    not Enum.any?(String.split(yaml, "\n"), &(String.trim(&1) == "set +e"))
  end

  defp stale_facts(probe, workflow) do
    %{
      "probe" => probe,
      "verdict" => "inapplicable",
      "reason" => "probe-workflow-stale",
      "detail" =>
        "la copie de #{workflow} de ce projet date d'avant le correctif du modèle (`set +e` " <>
          "avant la mesure) : elle meurt avant de rendre son verdict quand la suite rougit. La " <>
          "sonde n'est pas lancée. Ce n'est pas un fait sur la livraison : le workflow est à " <>
          "remettre à jour depuis le modèle."
    }
  end

  defp unsafe_facts(probe, workflow, lines) do
    %{
      "probe" => probe,
      "verdict" => "inapplicable",
      "reason" => "probe-workflow-unsafe",
      "detail" =>
        "le workflow #{workflow} de ce projet colle ses inputs dans son script " <>
          "(#{Enum.join(Enum.take(lines, 3), " | ")}) : la commande de test d'un CLAUDE.md livré " <>
          "y deviendrait du code. La sonde n'est pas lancée. Le modèle livré passe les inputs par " <>
          "`env:` : il faut remettre ce workflow à jour depuis le modèle."
    }
  end

  # ── Résolution ─────────────────────────────────────────────────────────────────────────────────

  defp resolve_probe(probe) do
    case Map.fetch(@probes, probe) do
      {:ok, wf} -> {:ok, wf}
      # Le refus ÉNUMÈRE, parce qu'un refus qui ne dit pas quoi écrire à la place renvoie l'appelant
      # par le même appel (même leçon que `declarable_card/3`).
      :error -> {:error, {:unknown_probe, probe, known()}}
    end
  end

  # ── Déclarations du projet ─────────────────────────────────────────────────────────────────────

  @doc """
  Reads exact `## Harness` and `## Test` sections from CLAUDE.md at `ref`.
  `run/4` passes the delivered SHA so declarations can change with the PR.
  Missing file or section yields empty strings; other forge errors propagate.
  """
  @spec declarations(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def declarations(repo, ref, opts \\ []) do
    case forge().get_file(repo, @instructions, Keyword.put(forge_opts(opts), :ref, ref)) do
      {:ok, %{content: md}} ->
        {:ok, %{harness: section(md, @harness_section), test_cmd: command(md)}}

      {:error, :not_found} ->
        {:ok, %{harness: "", test_cmd: ""}}

      {:error, _} = err ->
        err
    end
  end

  # RepoSections has a separate whitelist for prompt content and excludes Harness.
  # Scan headings outside backtick fences but retain fenced section bodies: removing
  # all code blocks first would also erase a legitimate fenced test command.
  defp section(md, name), do: md |> raw_section(name) |> strip_fences()

  # `## Test` is read by two parties: producers get the whole section as documentation, the probe
  # needs a command. The command is the section's fenced code; prose around it is documentation.
  # A section without any fence is the command as a whole (the template's original contract).
  # Prose once reached the probe as a command, and an apostrophe in it broke every probe run.
  defp command(md) do
    raw = raw_section(md, @test_section)

    case fenced_lines(raw) do
      [] -> strip_fences(raw)
      lines -> lines |> Enum.map_join("\n", &String.trim_trailing/1) |> String.trim()
    end
  end

  defp fenced_lines(raw) do
    raw
    |> String.split("\n")
    |> Enum.reduce({[], false}, fn line, {acc, inside?} ->
      cond do
        String.starts_with?(String.trim(line), "```") -> {acc, not inside?}
        inside? -> {[line | acc], inside?}
        true -> {acc, inside?}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp raw_section(md, name) do
    md
    |> String.split("\n")
    |> Enum.reduce({[], false, :before}, &scan_line(&1, &2, name))
    |> elem(0)
    |> Enum.reverse()
    |> Enum.join("\n")
    |> String.trim()
  end

  defp scan_line(_line, {acc, in_fence?, :done}, _name), do: {acc, in_fence?, :done}

  defp scan_line(line, {acc, in_fence?, state}, name) do
    fence? = String.starts_with?(String.trim_leading(line), "```")
    next_fence? = if fence?, do: not in_fence?, else: in_fence?
    heading? = not in_fence? and not fence? and String.starts_with?(line, "## ")

    case {state, heading?} do
      {:capturing, true} -> {acc, in_fence?, :done}
      {:capturing, false} -> {[line | acc], next_fence?, :capturing}
      {:before, true} -> {acc, in_fence?, if(ours?(line, name), do: :capturing, else: :before)}
      {:before, false} -> {acc, next_fence?, :before}
    end
  end

  # Match the entire heading: a word boundary would also accept ## Test suite.
  defp ours?(line, name), do: String.trim_trailing(line) == "## " <> name

  # Strip backtick delimiters, preserving newlines: joining make build and make test
  # with a space would turn two commands into one. Harness paths tolerate either whitespace.
  defp strip_fences(text) do
    text
    |> String.split("\n")
    |> Enum.reject(&String.starts_with?(String.trim(&1), "```"))
    |> Enum.map_join("\n", &String.trim_trailing/1)
    |> String.trim()
  end

  # Computed inputs override caller keys so a judge cannot choose a favorable comparison base.
  # The base is the PR's divergence point (the forge's `merge_base`), what `git diff base...head`
  # compares, not the tip of the base branch: measured against the tip, a harness file changed on
  # `main` after the divergence entered the scope, and `main`'s newer code ran under the head's
  # harness — a red that is not the delivery's, read `relevant` (#45, run 3978). Absent, it stays
  # absent: `merge_base_known/1` refuses to dispatch.
  defp rail_inputs(refs, declared, judge_inputs) do
    judge_inputs
    |> Map.new(fn {k, v} -> {to_string(k), to_string(v)} end)
    |> Map.merge(%{
      "base_sha" => Map.get(refs, :merge_base),
      "head_sha" => refs.head_sha,
      "harness" => declared.harness,
      "test_cmd" => declared.test_cmd
    })
  end

  # ── Attente et lecture ─────────────────────────────────────────────────────────────────────────

  # Wait within the tool call, not the shared Pilot tick, at the rhythm of `RunWait` (a probe runs
  # for tens of minutes: read at once, then 5 s, doubling up to 40 s). The deadline is checked
  # between forge calls; it does not interrupt a blocked call.
  defp await_logs(repo, run_id, opts) do
    max_wait =
      Keyword.get(opts, :max_wait_ms) ||
        Application.get_env(:lcars_fleet, :mcp_probe_max_wait_ms, @default_max_wait_ms)

    RunWait.until(fn -> read_run(repo, run_id, opts) end, RunWait.deadline(max_wait, opts), opts)
  end

  # Gitea 1.26.1 reports a finished run as `status: "completed"` and puts the outcome in
  # `conclusion` (capture: test/fixtures/forge/action_run.json). No other terminal status exists.
  # A finished run is read with its log in the same step: a log the forge did not answer for leaves
  # the run `completed`, read again at the next step — never a verdict on a log with a hole in it.
  defp read_run(repo, run_id, opts) do
    case forge_actions().run(repo, run_id, forge_opts(opts)) do
      {:ok, %{"status" => "completed"} = run} ->
        # Preserve execution state even when no LCARS-PROBE lines were emitted.
        case forge_actions().run_logs(repo, run_id, strict_logs(opts)) do
          {:ok, logs} -> {:done, {logs, Map.take(run, ["status", "conclusion"])}}
          {:error, reason} -> {:error, reason, "completed"}
        end

      {:ok, still_going} ->
        {:wait, run_phase(still_going)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A job's log the forge did not answer for fails the read instead of becoming a section
  # (`ForgeActions.run_logs/3`): the probe would read a run without its verdict as `probe-run-died`.
  defp strict_logs(opts), do: Keyword.put(forge_opts(opts), :strict_job_logs, true)

  # Gitea 1.26.1 (banc 2005, 2026-10-14): a run waiting for a runner reads `queued`, a running one
  # `in_progress`. Anything else unfinished is said as running — the forge bounds it either way.
  @queued_statuses ["queued", "waiting", "blocked"]

  defp run_phase(%{"status" => status}) when status in @queued_statuses, do: "queued"
  defp run_phase(_run), do: "in_progress"

  @doc """
  Extracts the facts the probe workflow wrote, as whitespace-separated key=value tokens after
  `LCARS-PROBE`. Values remain strings and no verdict is inferred.

  The suite the probe plays runs in the same job: what it prints is in the same log, and it is code
  of the delivery being measured. A copy of the workflow that SEALS its facts says so on its first
  fact line (`seal=`, the sha256 of a key drawn before any delivered code runs, held in the probe's
  shell and written nowhere else) and, when its script ends, writes every fact it emitted on one
  `LCARS-PROBE-SEAL <key> …` line. For such a log the facts are those of the first seal line
  whose key hashes to the commitment, and nothing else: no line of the suite, whatever its column or
  pass, adds, removes or changes one. Without that line (the run died, or the line never reached the
  log) only the commitment line counts — no verdict, never one the suite printed.

  A copy that does not seal (the template before 2026-11-03, still posed in projects) is read as
  before: every line containing `LCARS-PROBE`, later duplicate keys winning.
  """
  @spec facts(String.t()) :: map()
  def facts(logs) when is_binary(logs) do
    lines = logs |> String.split("\n") |> Enum.filter(&String.contains?(&1, @fact_prefix))

    case commitment(lines) do
      nil -> lines |> Enum.flat_map(&pairs/1) |> Map.new()
      {first, seal} -> sealed(lines, seal) || first
    end
  end

  # The first fact line is written before any delivered code runs: its `seal=` is the workflow's.
  defp commitment(lines) do
    first =
      lines
      |> Enum.reject(&String.contains?(&1, @seal_prefix))
      |> Enum.map(&pairs/1)
      |> Enum.find([], &(&1 != []))
      |> Map.new()

    case first do
      %{"seal" => seal} -> {Map.delete(first, "seal"), String.downcase(seal)}
      _ -> nil
    end
  end

  # The FIRST seal line that opens with the committed key: a forger learns the key only from it.
  defp sealed(lines, seal) do
    Enum.find_value(lines, fn line ->
      with true <- String.contains?(line, @seal_prefix),
           [key | rest] <- line |> String.split(@seal_prefix, parts: 2) |> List.last() |> tokens(),
           true <- digest(key) == seal do
        rest |> Enum.flat_map(&pair/1) |> Map.new() |> Map.delete("seal")
      else
        _ -> nil
      end
    end)
  end

  defp digest(key), do: :sha256 |> :crypto.hash(key) |> Base.encode16(case: :lower)

  defp pairs(line) do
    line
    |> String.split(@fact_prefix, parts: 2)
    |> List.last()
    |> tokens()
    |> Enum.flat_map(&pair/1)
  end

  defp tokens(text), do: String.split(text, ~r/\s+/, trim: true)

  defp pair(token) do
    case String.split(token, "=", parts: 2) do
      [k, v] when k != "" -> [{k, v}]
      _ -> []
    end
  end

  # Probe's forge seam is separate from Delegation's: these are independent call paths.
  defp forge, do: Application.get_env(:lcars_fleet, :mcp_probe_forge_client, Fleet.Forge.Client)

  # Shared with Pilot merge/promotion and CiGate for one Actions view across consumers.
  # This deliberate shared-domain key is the exception to owner-prefixed configuration.
  defp forge_actions,
    do: Application.get_env(:lcars_fleet, :forge_actions, Fleet.Forge.Client.Actions)

  defp forge_opts(opts), do: Keyword.get(opts, :forge_opts, [])
end
