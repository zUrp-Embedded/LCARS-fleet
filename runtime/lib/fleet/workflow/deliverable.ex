defmodule Fleet.Workflow.Deliverable do
  @moduledoc """
  Publication sequence of a native-git deliverable (a pod committed its work): verify the head,
  optionally write provenance, then push through the system Git authority.

  The workspace is a pod's repository (a producer's workspace, the architect's workshop face),
  never a place Git runs. Its ref is fetched into an engine quarantine (`Fleet.PodRepo.Delivery`)
  where the commit is pinned; the gate, the provenance and the push all run there, on that commit,
  so a pod writing its repository meanwhile changes nothing. `remote` is the forge repository URL;
  what the forge already has is read from the forge into the quarantine, never from refs the pod
  writes. The push is never forced (`Fleet.Workflow.Git.push/3` never is): a delivery that does not
  extend the forge's branch is refused (`{:git_push_non_fast_forward, "refs/heads/<target>",
  output}`). With `:expected_head`, a delivery whose fetched commit is another one is refused
  (`{:head_moved, expected, fetched}`): what was judged before publication is what is pushed.

  `base_sha` is the commit the delivery starts from, or `:root`: no base, every commit the forge
  does not have is judged (a face's unpublished work, a lot, a history adopted into a new
  repository), and there is nothing to deliver only when the forge's `:reference_branch` (default:
  the target) already holds the head — a lot names `workshop`: matter the workshop already has is no
  lot.

  `:mode` names the one kind of deliverable there is, `:git_native`: the pod committed its work.
  The system never writes a deliverable in a pod's place; any other mode is `{:invalid_mode, m}`.

  No lock or rollback spans these operations.
  """

  require Logger

  alias Fleet.PodRepo.Delivery
  alias Fleet.Workflow.{DeliverableGate, Git}

  @type mode :: :git_native

  @type opts :: %{
          required(:mode) => mode(),
          required(:workspace) => Path.t(),
          required(:base_sha) => String.t() | :root,
          required(:allowed_emails) => [String.t()],
          required(:remote) => String.t(),
          optional(:source) => :quarantine,
          optional(:delivery_opts) => keyword(),
          optional(:expected_head) => String.t() | nil,
          optional(:target_branch) => String.t(),
          optional(:push?) => boolean(),
          optional(:local_ref) => String.t(),
          optional(:reference_branch) => String.t(),
          optional(:coauthor_role) => String.t() | nil,
          optional(:off_limits) => [String.t()] | {:unknown, term()}
        }

  @type result :: %{commit_sha: String.t(), pushed?: boolean(), mode: mode()}

  @common_keys [:mode, :workspace, :base_sha, :allowed_emails, :remote]

  @doc """
  Validates options, fetches the workspace's ref into a quarantine, verifies what the forge does
  not have of it, then pushes that commit. The gate checks known secret shapes, not absence of
  secrets (unprefixed 40-hex tokens resemble Git SHAs; see scan_secrets/2). Options are partly
  validated: unchecked downstream values can raise.

  push? defaults true; false/nil skips publication. local_ref (HEAD or a branch name, default
  HEAD) is the ref fetched, whose commit is the one verified and pushed; commit_sha reports it.
  Optional nonempty provenance is written in the quarantine and included in the same push;
  Git.push does not request atomic ref updates, so errors may follow partial remote changes.
  When the forge already has the provenance ref of that commit, the first statement published
  holds: none is written nor pushed, the forge's is left as it is.
  Without a push, no provenance is written: the quarantine is discarded.

  `delivery_opts` goes to `Fleet.PodRepo.Delivery.with_delivery/5` (its budget, scratch root);
  its refusals come back as they are, `{:delivery_unavailable, _}` for the engine's own. The
  quarantine holds the forge's commits and trees without its blobs (`forge_blobs: :read`), then
  the pod's commit, and, before the gate reads them, the blobs its diffs read
  (`Fleet.PodRepo.Delivery.fetch_commit_blobs/3`): a file of the forge that no commit judged
  touches is never copied, however heavy. A forge that does not filter sends them all.

  `off_limits` (default `[]`) goes to the gate (`Fleet.Workflow.DeliverableGate.verify/5`): the
  paths this delivery may not touch, as its caller knows them. A caller that cannot tell them
  passes `{:unknown, reason}`: nothing is fetched nor judged, the delivery is
  `{:delivery_unavailable, {:off_limits_unknown, reason}}` — the engine's, not the pod's, and never
  a delivery judged without the paths it may not touch.
  """
  @spec publish(opts()) :: {:ok, result()} | {:error, term()}
  def publish(opts) when is_map(opts) do
    with :ok <- validate(opts),
         {:ok, off_limits} <- off_limits(Map.get(opts, :off_limits, [])),
         do: publish_delivery(opts, off_limits)
  end

  defp off_limits({:unknown, reason}),
    do: {:error, {:delivery_unavailable, {:off_limits_unknown, reason}}}

  defp off_limits(paths) when is_list(paths) do
    if Enum.all?(paths, &is_binary/1),
      do: {:ok, paths},
      else: {:error, {:bad_opt, {:off_limits, paths}}}
  end

  defp off_limits(other), do: {:error, {:bad_opt, {:off_limits, other}}}

  @doc """
  What the pod does about a refusal of the gate, in plain words, or nil when it is not the pod's to
  fix (`Fleet.Workflow.DeliverableGate.remedy/2`, option `:base`).
  """
  @spec remedy(term(), keyword()) :: String.t() | nil
  defdelegate remedy(reason, opts \\ []), to: DeliverableGate

  @doc """
  The secrets and forbidden file names a tree adds over another, for a publication that puts out
  a TREE rather than commits (`lcars publish run`): the delivery scan's own patterns
  (`Fleet.Workflow.DeliverableGate.scan_tree_change/3`).
  """
  @spec scan_tree_change(Path.t(), String.t() | :empty, String.t()) ::
          {:ok, [DeliverableGate.tree_finding()]} | {:error, DeliverableGate.reason()}
  defdelegate scan_tree_change(git_dir, from_tree, to_tree), to: DeliverableGate

  @doc """
  The gate base of a producer's completion payload, and the branch « nothing to deliver » is read
  against: `{base_sha, nil}` as a rule — the work since the clone pin, refused when the head is that
  pin.

  A ticket that RESUMED its delivery branch (`"resumed_branch"`, set by the dispatcher) is judged
  from `:root` against its PR's base (`"pr_base_branch"`): every commit the forge does not have is
  judged, and there is nothing to deliver only when the face already holds the head. Its clone pin
  is the branch's head — a previous incarnation's work, already on the forge: judged from that pin,
  an incarnation that found the work finished would be refused for adding nothing, for good.
  """
  @spec gate_base(map()) :: {String.t() | :root | nil, String.t() | nil}
  def gate_base(%{"resumed_branch" => resumed, "pr_base_branch" => face})
      when is_binary(resumed) and resumed != "" and is_binary(face) and face != "",
      do: {:root, face}

  def gate_base(payload), do: {payload["gate_base_sha"] || payload["base_sha"], nil}

  @doc """
  The secret patterns of the delivery scan over ONE text the engine is about to carry somewhere
  (`{:secret_detected, kind, where}`) — for a file that leaves as a whole, not as commits
  (`ready_room_send`).
  """
  @spec scan_text(String.t(), String.t()) :: :ok | {:error, DeliverableGate.reason()}
  defdelegate scan_text(text, where), to: DeliverableGate

  @doc """
  Whether the reason of a `{:delivery_unavailable, reason}` refusal may clear on its own
  (`Fleet.PodRepo.Delivery.transient?/1`).
  """
  @spec transient_unavailability?(term()) :: boolean()
  # Paths held off limits that could not be told (a ticket the forge did not answer for, a
  # declaration being edited): what clears on its own, counted before anything is frozen.
  def transient_unavailability?({:off_limits_unknown, _reason}), do: true
  def transient_unavailability?(reason), do: Delivery.transient?(reason)

  # Git never runs in the pod's repository: its commit is judged and pushed from the quarantine.
  defp publish_delivery(opts, off_limits) do
    Delivery.with_delivery(
      opts.workspace,
      opts.remote,
      local_ref(opts),
      Keyword.put(Map.get(opts, :delivery_opts, []), :forge_blobs, :read),
      fn delivery ->
        sha = delivery.head
        q = delivery.quarantine
        judged = [head: sha, published: Delivery.published_args()]

        with :ok <- same_head(Map.get(opts, :expected_head), sha),
             :ok <- advanced(q, sha, opts),
             :ok <-
               Delivery.fetch_commit_blobs(
                 delivery,
                 DeliverableGate.revisions(opts.base_sha, judged)
               ),
             {:ok, :verified} <-
               DeliverableGate.verify(
                 q,
                 opts.base_sha,
                 opts.allowed_emails,
                 Map.get(opts, :coauthor_role),
                 judged ++ [off_limits: off_limits]
               ),
             {:ok, pushed?} <- push_delivery(delivery, opts) do
          {:ok, %{commit_sha: sha, pushed?: pushed?, mode: opts.mode}}
        end
      end
    )
  end

  # The pod moved its branch between what was judged (its step outputs) and this delivery.
  defp same_head(nil, _sha), do: :ok
  defp same_head(sha, sha), do: :ok
  defp same_head(expected, sha), do: {:error, {:head_moved, expected, sha}}

  # The pushed commit is the one judged, whatever the pod's branch says now.
  defp push_delivery(delivery, opts) do
    if push?(opts) do
      with {:ok, extra_refspecs} <- with_provenance(delivery.quarantine, opts, delivery.head) do
        refspec = "#{delivery.head}:refs/heads/#{opts.target_branch}"
        Git.push(delivery.quarantine, opts.remote, [refspec | extra_refspecs])
      end
    else
      {:ok, false}
    end
  end

  # Nothing to deliver: the head is the base; or, without a base, the target branch of the forge
  # already holds the head. A head the forge has on ANOTHER branch (a lot, main) is still delivered
  # to the target: nothing of it is unjudged, the gate passes, the push moves the target.
  defp advanced(_q, sha, %{base_sha: sha}), do: {:error, :no_deliverable_commit}

  defp advanced(q, sha, %{base_sha: :root} = opts) do
    reference = Map.get(opts, :reference_branch) || Map.get(opts, :target_branch)

    if push?(opts) and is_binary(reference),
      do: on_target(q, sha, reference),
      else: :ok
  end

  defp advanced(_q, _sha, _opts), do: :ok

  # A branch the forge does not have yet holds nothing; otherwise git answers 0 (the head is in it)
  # or 1 (it is not), anything else is an error, never read as either.
  defp on_target(q, sha, target) do
    ref = "refs/forge/#{target}"

    case git_in(q, ["rev-parse", "--verify", "-q", ref]) do
      {:ok, {_, 1}} -> :ok
      {:ok, {_, 0}} -> ancestor_of(q, sha, ref)
      other -> git_failed(other)
    end
  end

  defp ancestor_of(q, sha, ref) do
    case git_in(q, ["merge-base", "--is-ancestor", sha, ref]) do
      {:ok, {_, 0}} -> {:error, :no_deliverable_commit}
      {:ok, {_, 1}} -> :ok
      other -> git_failed(other)
    end
  end

  defp git_in(q, args) do
    Fleet.Credentials.Shell.run(
      "git",
      Fleet.Credentials.Shell.git_safe_config_args() ++ ["-C", q | args],
      env: Fleet.PodRepo.Fetch.engine_env()
    )
  end

  defp git_failed({:ok, {out, rc}}), do: {:error, {:git_error, {rc, String.slice(out, 0, 300)}}}
  defp git_failed({:error, _} = err), do: err

  # BL-6-43: bind supplied provenance to the published commit and write it before publication.
  # Failure here prevents this push; absent/empty/non-map provenance skips attestation entirely.
  #
  # The first statement published for a commit is the one that holds: it is the trace of the pod
  # that produced it. A publication of a commit whose provenance ref the forge already has (a
  # resumed publication, by another pod, whose attributes give other bytes) pushes no provenance
  # and leaves the forge's untouched — pushing its own would be refused for good ("fetch first"),
  # and the push is never forced. A ref created by a concurrent publication between this read and
  # the push is still refused, once: the next attempt reads it here.
  defp with_provenance(repo, opts, sha) do
    case Map.get(opts, :provenance) do
      attrs when is_map(attrs) and map_size(attrs) > 0 ->
        ref = Git.provenance_ref(sha)

        case Git.remote_ref(repo, opts.remote, ref) do
          {:ok, nil} -> write_provenance(repo, attrs, sha, ref)
          {:ok, published} -> keep_provenance(ref, published)
          {:error, reason} -> {:error, {:provenance_ref_unreadable, reason}}
        end

      _ ->
        {:ok, []}
    end
  end

  defp write_provenance(repo, attrs, sha, ref) do
    with {:ok, json} <-
           Fleet.Workflow.Provenance.statement_json(Map.put(attrs, :livrable_sha, sha)),
         :ok <- Git.write_provenance(repo, sha, json),
         do: {:ok, ["#{ref}:#{ref}"]}
  end

  defp keep_provenance(ref, published) do
    Logger.info(
      "Workflow.Deliverable: #{ref} already on the forge " <>
        "(#{String.slice(published, 0, 12)}): the first statement holds, none is pushed"
    )

    {:ok, []}
  end

  # A forge URL to read, a base that is a commit or :root (no name resolves in the quarantine), a
  # local ref the fetch takes (HEAD or a branch name), a target that is a branch name (pushed as
  # refs/heads/<target>) and, when given, an expected head that is a commit.
  defp validate(opts) do
    with :ok <- check_keys(opts, @common_keys),
         :ok <- check_mode(opts.mode),
         :ok <- check_source(Map.get(opts, :source, :quarantine)),
         :ok <- check_inputs(opts),
         :ok <- check_local_ref(local_ref(opts)) do
      if push?(opts), do: check_push_target(opts), else: :ok
    end
  end

  defp check_source(:quarantine), do: :ok
  defp check_source(other), do: {:error, {:bad_opt, {:source, other}}}

  defp check_inputs(opts) do
    emails = opts.allowed_emails

    cond do
      not is_binary(opts.workspace) ->
        {:error, {:bad_opt, {:workspace, opts.workspace}}}

      not is_binary(opts.remote) ->
        {:error, {:bad_opt, {:remote, opts.remote}}}

      not (is_list(emails) and Enum.all?(emails, &is_binary/1)) ->
        {:error, {:bad_opt, {:allowed_emails, emails}}}

      true ->
        check_commits(opts.base_sha, Map.get(opts, :expected_head))
    end
  end

  defp check_commits(base, expected) do
    cond do
      not (base == :root or sha?(base)) -> {:error, {:bad_opt, {:base_sha, base}}}
      not (is_nil(expected) or sha?(expected)) -> {:error, {:bad_opt, {:expected_head, expected}}}
      true -> :ok
    end
  end

  defp sha?(value), do: is_binary(value) and value =~ ~r/\A[0-9a-f]{40}\z/

  defp check_push_target(opts) do
    with :ok <- check_keys(opts, [:target_branch]),
         :ok <- check_branch_name(opts.target_branch) do
      case Map.get(opts, :reference_branch) do
        nil -> :ok
        reference -> check_branch_name(reference)
      end
    end
  end

  defp check_local_ref("HEAD"), do: :ok
  defp check_local_ref(ref), do: check_branch_name(ref)

  # GitRef is the single ref-validation authority.
  defp check_branch_name(name) do
    if is_binary(name) and name != "HEAD" and not String.starts_with?(name, "refs/") and
         Fleet.GitRef.valid?(name),
       do: :ok,
       else: {:error, {:invalid_ref, name}}
  end

  defp check_keys(opts, keys) do
    case Enum.reject(keys, &Map.has_key?(opts, &1)) do
      [] -> :ok
      missing -> {:error, {:missing_opts, missing}}
    end
  end

  # The system never writes a deliverable for a pod: a pod commits its work, the system judges it.
  defp check_mode(:git_native), do: :ok
  defp check_mode(m), do: {:error, {:invalid_mode, m}}

  defp push?(opts), do: Map.get(opts, :push?, true)
  defp local_ref(opts), do: Map.get(opts, :local_ref, "HEAD")
end
