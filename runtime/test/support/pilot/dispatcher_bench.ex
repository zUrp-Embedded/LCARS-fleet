defmodule Fleet.Pilot.DispatcherBench do
  @moduledoc """
  Shared payloads, dependency stubs and default options for StepDispatcher tests.
  Import this module for helpers and alias nested modules for stubs.
  Spy messages use `self()`: direct dispatch calls from a test reach its mailbox.
  """

  alias Fleet.Pilot.StubTaskQueue

  def issue(fields) do
    %{
      "issue" =>
        Map.merge(
          %{"number" => 42, "body" => "fais le hello", "labels" => [], "assignees" => []},
          fields
        )
    }
  end

  def eng_issue(fields \\ %{}) do
    issue(Map.merge(%{"assignees" => [%{"login" => "lordzurp"}]}, fields))
  end

  def pr(fields \\ %{}) do
    Map.merge(
      %{
        "number" => 6,
        "head" => %{"ref" => "lcars/issue-42-engineer"},
        "requested_reviewers" => [%{"login" => "Qualifier"}],
        "labels" => []
      },
      fields
    )
  end

  defmodule StubForge do
    @moduledoc false
    def add_label(_repo, n, label, _opts) do
      send(self(), {:added_label, n, label})
      {:ok, :added}
    end

    # The ticket's blockers (`_test_dependencies`, the forge's issue list or an error); none by
    # default.
    def issue_dependencies(_repo, _n, opts), do: Keyword.get(opts, :_test_dependencies, {:ok, []})

    # Only CI rework, merge-blocked escalation and conflict pass comments produce spy messages. A
    # comment whose dedup signature the thread (`_test_comments`) already carries is `:already`,
    # as the real client answers, and posts nothing.
    def post_comment(_repo, n, body, opts) do
      cond do
        already_posted?(opts) ->
          {:ok, :already}

        # A forge that refuses the infrastructure-red markers (Remediation.CiInfra) only.
        String.contains?(body, "[ci-infra") and Keyword.has_key?(opts, :_test_infra_post) ->
          Keyword.fetch!(opts, :_test_infra_post)

        true ->
          post_new(n, body)
      end
    end

    defp already_posted?(opts) do
      with sig when is_binary(sig) <- Keyword.get(opts, :dedup_signature),
           {:ok, comments} <- Keyword.get(opts, :_test_comments, {:ok, []}) do
        Enum.any?(comments, &String.contains?(&1["body"] || "", sig))
      else
        _ -> false
      end
    end

    defp post_new(n, body) do
      case Fleet.Forge.Protocol.parse_ci_rework_marker(body) do
        {:ok, {^n, _head12}} -> send(self(), {:ci_rework_marked, n})
        _ -> :ok
      end

      if String.contains?(body, "[merge-blocked-escalation:"),
        do: send(self(), {:merge_blocked_escalation, n, body})

      spy_ci_red_markers(n, body)

      # Admission's word on a card choice it did not follow (Fleet.Workflow.CardChoice).
      if String.contains?(body, "ce choix n'est pas suivi"),
        do: send(self(), {:card_choice_unhonoured, n, body})

      # The conflict engine's report (ConflictLadder's tier 0), whatever its outcome.
      if String.contains?(body, "[conflict-engine:pr-#{n}:"),
        do: send(self(), {:conflict_reported, n, body})

      # The conflict ladder's passes, recorded once their pod is dispatched.
      if String.contains?(body, "[conflict-rework:pr-#{n}:") or
           String.contains?(body, "[conflict-chief:pr-#{n}:"),
         do: send(self(), {:conflict_marked, n, body})

      {:ok, :posted}
    end

    # The pre-jury CI markers (Remediation.ci_red_rework): the re-run, then the rework — and the
    # infrastructure red's paced markers (Remediation.CiInfra): first sighting, then each re-run.
    defp spy_ci_red_markers(n, body) do
      if String.contains?(body, "[ci-rerun:pr-#{n}:"),
        do: send(self(), {:ci_rerun_marked, n, body})

      if String.contains?(body, "[ci-red:pr-#{n}:"), do: send(self(), {:ci_red_marked, n, body})

      if String.contains?(body, "[ci-infra"), do: send(self(), {:ci_infra_marked, n, body})
    end

    def start_stopwatch(_repo, _n, _opts), do: :ok

    # Exposes the stopwatch target, distinguishing issue and PR; does not observe lock removal.
    def stop_stopwatch(_repo, n, _opts) do
      send(self(), {:stopped_watch, n})
      :ok
    end

    def request_review(_repo, index, reviewers, _opts) do
      send(self(), {:requested_review, index, reviewers})
      :ok
    end

    def get_route(_repo, _n, opts), do: Keyword.get(opts, :_test_route, :none)

    # The route the system last wrote: the engraved one (the fleet wrote every route of this bench).
    def system_route(repo, n, opts), do: get_route(repo, n, opts)

    def post_route(_repo, n, workflow_map, step, _opts) do
      send(self(), {:routed, n, workflow_map, step})
      {:ok, :posted}
    end

    def get_predecessor_result(_repo, _n, opts), do: Keyword.get(opts, :_test_pred, :none)

    def get_issue(_repo, n, opts),
      do: {:ok, %{"number" => n, "body" => Keyword.get(opts, :_test_issue_body, "critère stub")}}

    # Verdict map keys are lowercase logins.
    def pr_review_verdicts(_repo, _index, opts),
      do: {:ok, Keyword.get(opts, :_test_verdicts, %{})}

    # With no review-record jury, requested reviewers come from the PR fixture.
    def pr_review_state(_repo, _index, opts),
      do:
        {:ok,
         %{
           verdicts: Keyword.get(opts, :_test_verdicts, %{}),
           reviewers: Keyword.get(opts, :_test_reviewers, [])
         }}

    def change_request_feedback(_repo, _index, opts),
      do:
        {:ok,
         Keyword.get(opts, :_test_feedback, [%{"login" => "reviewer", "body" => "feedback stub"}])}

    def count_change_request_rounds(_repo, _index, opts),
      do: Keyword.get(opts, :_test_rework_rounds, {:ok, 0})

    # With `_test_publish_forge` (the client options of a forge serving the issue thread), the
    # count is the real client's — the brake's own reader; otherwise it is injected
    # (`_test_publish_fails`).
    def count_publish_failures(repo, n, opts) do
      case Keyword.fetch(opts, :_test_publish_forge) do
        {:ok, forge_opts} -> Fleet.Forge.Client.count_publish_failures(repo, n, forge_opts)
        :error -> Keyword.get(opts, :_test_publish_fails, {:ok, 0})
      end
    end

    # CI prefixes select _test_ci_reworks; the conflict ladder reads its passes from the thread
    # (`list_comments`), never from this counter.
    def count_comments_marked(_repo, _index, prefix, opts) do
      if String.starts_with?(prefix, "[ci-rework:"),
        do: Keyword.get(opts, :_test_ci_reworks, {:ok, 0}),
        else: Keyword.get(opts, :_test_marked, {:ok, 0})
    end

    # Records the label, not its issue number; removal failure is injectable.
    def remove_label(_repo, _n, label, opts) do
      send(self(), {:removed_label, label})
      Keyword.get(opts, :_test_remove_label, {:ok, :removed})
    end

    # Default success emits a spy; an injected result returns without emitting it.
    def merge_pr(_repo, index, opts) do
      case Keyword.get(opts, :_test_merge_result) do
        nil ->
          send(self(), {:merged, index})
          :ok

        result ->
          result
      end
    end

    def set_stage(_repo, _n, _stage, _opts), do: {:ok, :posted}
    def close_issue(_repo, _n, _opts), do: {:ok, :closed}

    # Default mergeability models conflict; the head also lets CiGate reach its policy check.
    def get_pull(_repo, n, opts) do
      {:ok,
       Keyword.get(opts, :_test_pull, %{
         "number" => n,
         "state" => "open",
         "draft" => false,
         "mergeable" => false,
         "head" => %{"sha" => "d15pa7c4ed0000000000"},
         "updated_at" => DateTime.utc_now() |> DateTime.to_iso8601()
       })}
    end

    def pr_rerequested_reviewers(_repo, _n, opts),
      do: {:ok, Keyword.get(opts, :_test_rerequested, [])}

    def commit_ci_state(_repo, _sha, opts),
      do: {:ok, Keyword.get(opts, :_test_ci, :none)}

    # The PR's comments, where the pre-jury CI and the conflict markers live.
    def list_comments(_repo, _n, opts), do: Keyword.get(opts, :_test_comments, {:ok, []})

    # `_test_contains` answers by `{ref, sha}`, or by `sha` for the PR's head. Unnamed, the head
    # holds no conflict base, and the base branch's history holds every one (no base was rewritten).
    def contains_commit(_repo, ref, sha, opts) do
      answers = Keyword.get(opts, :_test_contains, %{})
      head? = ref == get_in(Keyword.get(opts, :_test_pull, %{}), ["head", "sha"])

      cond do
        Map.has_key?(answers, {ref, sha}) -> Map.fetch!(answers, {ref, sha})
        head? and Map.has_key?(answers, sha) -> Map.fetch!(answers, sha)
        head? -> {:ok, false}
        true -> {:ok, true}
      end
    end
  end

  # Exporting branch_head/3 enables the provenance check.
  # Reflectively delegate the remaining API so additions to StubForge are inherited.
  defmodule WallStubForge do
    @moduledoc false
    for {name, arity} <- StubForge.__info__(:functions) do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(name)(unquote_splicing(args)),
        do: StubForge.unquote(name)(unquote_splicing(args))
    end

    def branch_head(_repo, _branch, opts), do: {:ok, Keyword.fetch!(opts, :__head_sha__)}
  end

  # A forge that REMEMBERS, in the test process's dictionary: labels (issues and PRs share their
  # numbers, as on Gitea), comment threads and pull requests. What one actor writes — the
  # architect's gesture through the MCP seam, the dispatcher's lock or markers — the next read sees,
  # so a sequence of passes can be played. Every other call is StubForge's, its spies included.
  defmodule LiveForge do
    @moduledoc false
    @own [
      add_label: 4,
      remove_label: 4,
      list_comments: 3,
      post_comment: 4,
      get_pull: 3,
      get_issue: 3
    ]

    for {name, arity} <- StubForge.__info__(:functions), {name, arity} not in @own do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(name)(unquote_splicing(args)),
        do: StubForge.unquote(name)(unquote_splicing(args))
    end

    @doc false
    def seed(n, labels, comments \\ []) do
      Process.put({__MODULE__, :labels, n}, labels)
      Process.put({__MODULE__, :comments, n}, Enum.map(comments, &comment/1))
      :ok
    end

    @doc false
    def seed_pull(n, fields), do: Process.put({__MODULE__, :pull, n}, fields)

    @doc false
    def labels(n), do: Process.get({__MODULE__, :labels, n}, [])

    @doc false
    def comments(n), do: Process.get({__MODULE__, :comments, n}, [])

    @doc false
    def set_head(n, sha) do
      pull = Process.get({__MODULE__, :pull, n}, %{})
      seed_pull(n, put_in(pull, ["head", "sha"], sha))
    end

    @doc "The PR as the poller lists it: its fields, its labels as they are now."
    def listed(n) do
      {__MODULE__, :pull, n}
      |> Process.get(%{})
      |> Map.put("labels", Enum.map(labels(n), &%{"name" => &1}))
    end

    def add_label(repo, n, label, opts) do
      _ = StubForge.add_label(repo, n, label, opts)
      Process.put({__MODULE__, :labels, n}, Enum.uniq(labels(n) ++ [label]))
      {:ok, :added}
    end

    def remove_label(repo, n, label, opts) do
      _ = StubForge.remove_label(repo, n, label, opts)
      Process.put({__MODULE__, :labels, n}, labels(n) -- [label])
      {:ok, :removed}
    end

    def list_comments(_repo, n, _opts), do: {:ok, comments(n)}

    # A dedup signature the thread already carries answers `:already` and posts nothing, as the
    # real client does. A posted comment reaches StubForge's spies too.
    def post_comment(repo, n, body, opts) do
      sig = Keyword.get(opts, :dedup_signature)

      if is_binary(sig) and Enum.any?(comments(n), &String.contains?(&1["body"], sig)) do
        {:ok, :already}
      else
        _ = StubForge.post_comment(repo, n, body, Keyword.delete(opts, :dedup_signature))
        send(self(), {:live_posted, n, body, opts})
        Process.put({__MODULE__, :comments, n}, comments(n) ++ [comment(body)])
        {:ok, :posted}
      end
    end

    def get_pull(_repo, n, _opts), do: {:ok, listed(n)}

    def get_issue(_repo, n, opts) do
      {:ok,
       %{
         "number" => n,
         "state" => "open",
         "body" => Keyword.get(opts, :_test_issue_body, "critère stub"),
         "labels" => Enum.map(labels(n), &%{"name" => &1})
       }}
    end

    # The rest of the MCP forge seam (`Delegation.ForgeClient`), which the architect's gesture
    # checks before it acts; none of it is exercised here.
    def create_issue(_repo, _title, _body, _opts), do: {:error, :live_forge_creates_nothing}
    def repo_label_id(_repo, _name, _opts), do: {:error, :live_forge_has_no_label_ids}
    def list_pulls(_repo, _opts), do: {:ok, []}
    def list_open_issues(_repo, _opts), do: {:ok, []}
    def parse_feature_branch(head), do: Fleet.Forge.Protocol.parse_feature_branch(head)
    def close_pr(_repo, _n, _opts), do: {:error, :live_forge_closes_nothing}
    def merged_pr_of_issue(_repo, _n, _opts), do: :none

    defp comment(%{} = c), do: c

    defp comment(body) when is_binary(body),
      do: %{"body" => body, "created_at" => DateTime.utc_now() |> DateTime.to_iso8601()}
  end

  defmodule StubLoader do
    @moduledoc false
    def load("engineer"),
      do:
        {:ok,
         %Fleet.CapProfile{
           kind: "CapabilityProfile",
           metadata: %{},
           spec: %{"brief_kind" => "worker", "invocation" => %{"lifetime_scope" => "pipe"}}
         }}

    # Brief kind comes from the profile, not a special role name.
    def load("gatekeeper"),
      do:
        {:ok,
         %Fleet.CapProfile{
           kind: "CapabilityProfile",
           metadata: %{"name" => "gatekeeper"},
           spec: %{"brief_kind" => "judge", "invocation" => %{"lifetime_scope" => "pipe"}}
         }}

    def load(role) when role in ["qualifier", "reviewer"],
      do:
        {:ok,
         %Fleet.CapProfile{
           kind: "CapabilityProfile",
           metadata: %{"name" => role},
           spec: %{"brief_kind" => "judge"}
         }}

    def load("consultant"),
      do:
        {:ok,
         %Fleet.CapProfile{
           kind: "CapabilityProfile",
           metadata: %{"name" => "consultant"},
           spec: %{"brief_kind" => "judge"}
         }}

    def load(_), do: {:error, :not_found}
  end

  defmodule StubSpawner do
    @moduledoc false
    # Return a pid as the real spawner does, exposing accidental pid-to-string interpolation.
    def spawn_pod(_profile, issue_id, opts) do
      send(self(), {:spawned, issue_id, opts})
      {:ok, self()}
    end

    def wake_pod(pod_id) do
      send(self(), {:woke, pod_id})
      :ok
    end

    # Records compensation without terminating a process.
    def kill_pod(pod_id) do
      send(self(), {:killed, pod_id})
      :ok
    end
  end

  # Reports a monitoring pod; does not model broker state or implement rebriefing.
  defmodule StubSpawnerAlive do
    @moduledoc false
    def spawn_pod(_profile, issue_id, opts) do
      send(self(), {:spawned, issue_id, opts})
      {:ok, self()}
    end

    def wake_pod(pod_id) do
      send(self(), {:woke, pod_id})
      :ok
    end

    def kill_pod(pod_id) do
      send(self(), {:killed, pod_id})
      :ok
    end

    def pod_info(pod_id) do
      send(self(), {:pod_info, pod_id})
      {:ok, %{phase: :monitoring}}
    end
  end

  # Enqueue failure after pod creation exercises compensation.
  defmodule FailTaskQueue do
    @moduledoc false
    def enqueue(_pod_id, _attrs), do: {:error, :broker_down}
  end

  defmodule StubLoaderPipe do
    @moduledoc false
    def load("engineer"),
      do:
        {:ok,
         %Fleet.CapProfile{
           kind: "CapabilityProfile",
           metadata: %{},
           spec: %{"brief_kind" => "worker", "invocation" => %{"lifetime_scope" => "pipe"}}
         }}

    def load(_), do: {:error, :not_found}
  end

  # Process-local :pipe_state models readiness, activity and probe failures;
  # :reprovision_result controls the recorded workspace operation.
  defmodule StubSpawnerPipe do
    @moduledoc false
    def spawn_pod(_p, t, o) do
      send(self(), {:spawned, t, o})
      {:ok, self()}
    end

    def wake_pod(p) do
      send(self(), {:woke, p})
      :ok
    end

    def kill_pod(p) do
      send(self(), {:killed, p})
      :ok
    end

    def reprovision_pipe_workspace(p, project, opts) do
      send(self(), {:reprovisioned, p, project, opts})
      Process.get(:reprovision_result, :ok)
    end

    def pod_info(p) do
      send(self(), {:pod_info, p})

      case Process.get(:pipe_state, :dead) do
        :dead -> {:error, :not_found}
        :ready -> {:ok, %{conditions: [], has_active_task: false}}
        :busy_active -> {:ok, %{conditions: [], has_active_task: true}}
        :publishing -> {:ok, %{conditions: [:publishing], has_active_task: false}}
        # A raised probe is unknown, not evidence that the pod is absent.
        :raise -> raise "F-C059: pod_info RAISED (transient probe failure on a LIVE pipe)"
        # Timeout must remain distinct from :not_found.
        :unreachable -> {:error, :unreachable}
      end
    end
  end

  # Observe load count to detect repeated profile resolution.
  defmodule CountingLoader do
    @moduledoc false
    def load(role) do
      send(self(), {:f075_loaded, role})

      {:ok,
       %Fleet.CapProfile{
         kind: "CapabilityProfile",
         metadata: %{},
         spec: %{"brief_kind" => "worker", "invocation" => %{"lifetime_scope" => "pipe"}}
       }}
    end
  end

  def dispatch_opts(extra \\ []) do
    Keyword.merge(
      [
        repo: "lordzurp/lcars-test",
        forge_client: StubForge,
        loader: StubLoader,
        spawner: StubSpawner,
        task_queue: StubTaskQueue,
        # Intended absent root for project defaults; this helper does not create or clean it.
        code_root: Path.join(System.tmp_dir!(), "lcars-void-projects"),
        # default stub resolver: no project (ordering tests clone nothing).
        project_resolver: fn _repo, _opts -> {:ok, nil} end,
        # Default route allows effect tests to reach dispatch; routing tests override it.
        forge_opts: [_test_route: {:ok, {"g", "build"}}],
        # One generic card for every name; catalogue-specific tests must replace this loader.
        workflow_map_loader: fn _name ->
          %{
            "steps" => %{"build" => %{"role" => "engineer", "needs" => []}},
            "max_rework_rounds" => 2,
            # Explicit ignore policy avoids exercising the gate for a missing mandatory card field.
            "ci" => "ignore"
          }
        end
      ],
      extra
    )
  end
end
