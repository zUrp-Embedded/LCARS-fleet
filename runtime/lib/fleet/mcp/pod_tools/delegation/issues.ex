defmodule Fleet.MCP.PodTools.Delegation.Issues do
  @moduledoc """
  Creates and reads issues in the channel-bound project behind the delegation gate.
  Creation uses the caller role's token and assigns the configured human. Poller
  admission owns route engraving; this module supplies destination labels and body artifacts.
  Body composition and retry readback stay with their issue/comment callers.
  """

  require Logger

  alias Fleet.Credentials.ForgeIdentity
  alias Fleet.Credentials.RoleIdentity
  alias Fleet.Forge.Payload
  alias Fleet.Labels
  alias Fleet.Layout
  alias Fleet.Project.Declaration
  alias Fleet.Workflow.CardChoice
  alias Fleet.Workflow.DocBound
  alias Fleet.Workflow.Loader
  alias Fleet.Workflow.Pinning

  alias Fleet.MCP.PodTools.Delegation.{
    Dependencies,
    Gate,
    IssuePR,
    Mandates,
    Render,
    Retirement,
    Workshop
  }

  alias Fleet.OrgMandate
  alias Fleet.Project.Org

  # Compile-time dependency on the wire-token authority keeps dispatch aligned with the schema.
  @workshop_destination Labels.destination_workshop_token()
  # An issue title, in code points (refuse_long_title/1). The tool's schema reads it from here.
  @title_max 100

  defmodule Request do
    @moduledoc """
    Named issue_create fields avoid positional swaps between compatible string/nil values.
    Only title and brief are enforced struct keys; optional fields default to nil.
    Downstream validation can still require criteria depending on destination.
    """
    @enforce_keys [:title, :brief]
    defstruct [
      :title,
      :brief,
      :brief_pointer,
      :summary,
      :supersedes,
      :destination,
      :depends_on,
      :lot,
      :criteria,
      :card
    ]

    @type t :: %__MODULE__{
            title: String.t(),
            brief: String.t(),
            # `{ref, sha}` de l'ordre deja materialise par l'appelant, ou `nil`.
            brief_pointer: {String.t(), String.t()} | nil,
            summary: String.t() | nil,
            # Le NUMERO du ticket que celui-ci remplace (l'ancien est retire par le systeme).
            supersedes: integer() | nil,
            destination: String.t() | nil,
            depends_on: [integer()] | nil,
            lot: String.t() | nil,
            criteria: String.t() | nil,
            # The card the architect chose for this ticket (`Fleet.Workflow.CardChoice`), or nil.
            card: String.t() | nil
          }
  end

  @doc """
  Creates a bound-project issue as the calling role and assigns the human owner.
  Missing role credentials refuse without a system-token fallback. Supersede state
  is checked before creation; later retirement failures can leave a warning on success.
  Artifact publication precedes issue creation and is not rolled back by a forge error.
  A lot failure refuses creation; brief/criteria materialization have separate degradations.
  """

  @spec create_issue(Request.t(), map()) :: {:ok, map()} | {:error, term()}
  def create_issue(%Request{title: title, brief: brief} = req, state)
      when is_binary(title) and is_binary(brief) do
    %Request{
      brief_pointer: brief_pointer,
      summary: summary,
      supersedes: supersedes,
      destination: destination,
      depends_on: depends_on,
      lot: lot,
      criteria: criteria,
      card: card
    } = req

    # Resolve the forge surface, then gate the channel and obtain its role credentials.
    # Supplied pointers are structurally checked by PodTools; no artifact fetch occurs here.
    with {:ok, forge} <- Gate.conforming_forge(),
         {:ok, %{role: role, repo: repo}} <- Gate.require_architect(state),
         {:ok, identity} <-
           RoleIdentity.for_role(Fleet.Catalogue.role_key(repo, role)),
         :ok <- refuse_long_title(title),
         :ok <- refuse_mandate_vocabulary(req),
         :ok <- refuse_pointing_criteria(criteria),
         :ok <- require_criteria_for_code(destination, criteria),
         # A chosen card is validated before anything is written, on the forge or in ops.
         :ok <- validate_card(repo, card, destination),
         :ok <- Mandates.refuse_member_hand(forge, repo, supersedes),
         {:ok, target_state} <- IssuePR.target_state_preflight(forge, repo, supersedes) do
      # A bridge timeout can outlive its forge write. Read the content marker before
      # republishing artifacts; reuse still retries supersede retirement if needed.
      # Reuse does not reattach depends_on edges or update destination.
      marker =
        op_marker_for(card, {title, brief, summary, supersedes, brief_pointer, lot, criteria})

      case find_open_issue_with_marker(forge, repo, marker) do
        {:ok, existing} ->
          {:ok,
           Retirement.retire_superseded(
             forge,
             repo,
             supersedes,
             target_state,
             idempotent_result(existing)
           )}

        dedup ->
          compose_and_create(
            forge,
            repo,
            role,
            {title, brief, brief_pointer, summary, criteria, lot, marker, card},
            {identity, destination, depends_on, supersedes, target_state},
            dedup
          )
      end
    else
      {:error, :role_token_unavailable} = err ->
        Logger.warning(
          "Delegation: create_issue REFUSED: calling role's token not found (incomplete provisioning) — " <>
            "no system-account fallback"
        )

        err

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Creates a MANDATE of the org in `target`, a member of an org (`Fleet.Project.Org`): the org's
  LEAD — the fleet operator, the `:onboarder` capability — delegates a brick to a member project,
  which runs it through its own rails (scoper, producer, judges, CI, merge). The org is the
  target's own; the ticket is written under the system identity (the lead holds no forge account). The brief and the
  criteria are materialized in the TARGET's ops, where its producer and judges read them; the
  ticket carries its provenance (`Fleet.OrgMandate`, `parent` = the campaign ticket in the
  meta-project, or nil) and the `lcars-org-mandate` label.

  Criteria are required: they carry the org's norm, which the member's judges apply. No lot, no
  workshop destination: a mandate is a code ticket of the member. `supersedes` replaces a mandate
  the org issued in `target` (`Delegation.Mandates.require_own_mandate/4`, which needs
  mandate routing on) — never a ticket of the member's own; the fleet retires the old one.

  Refused while `:mcp_org_mandates` or the org lot is off (`:org_mandates_disabled`), for a
  caller without the `:onboarder` capability (`:forbidden_not_onboarder`), a repository that is no
  org's member (`{:not_an_org_member, target}`), or one whose membership cannot be told
  (`{:org_membership_unknown, reason}`: `Fleet.Project.Org` never reads that as either answer).
  """
  @spec create_mandate(Request.t(), String.t(), pos_integer() | nil, map()) ::
          {:ok, map()} | {:error, term()}
  def create_mandate(%Request{title: title, brief: brief} = req, target, parent, state)
      when is_binary(title) and is_binary(brief) and is_binary(target) do
    with :ok <- mandates_enabled(),
         {:ok, forge} <- Gate.conforming_forge(),
         {:ok, _role} <- Gate.require_onboarder(state),
         {:ok, meta} <- charter_of_member(target),
         :ok <- refuse_long_title(title),
         :ok <- refuse_mandate_vocabulary(req),
         :ok <- require_mandate_criteria(req.criteria),
         :ok <- refuse_pointing_criteria(req.criteria),
         :ok <- Mandates.require_own_mandate(forge, target, req.supersedes, meta),
         :ok <- require_campaign(forge, meta, parent),
         {:ok, target_state} <- IssuePR.target_state_preflight(forge, target, req.supersedes) do
      # The provenance is part of what was asked: an ordinary ticket of the same text is not this
      # mandate, nor is the same mandate in another campaign (it takes the lot's slot, which a
      # mandate has none of).
      marker =
        op_marker(
          title,
          brief,
          req.summary,
          req.supersedes,
          req.brief_pointer,
          {:org_mandate, meta, parent},
          req.criteria
        )

      case find_open_issue_with_marker(forge, target, marker) do
        {:ok, existing} ->
          {:ok,
           forge
           |> Retirement.retire_superseded(
             target,
             req.supersedes,
             target_state,
             existing |> idempotent_result() |> Map.put("repo", target)
           )
           |> org_gestures(target)}

        dedup ->
          create_mandate_issue(forge, target, req, {meta, parent, marker, target_state}, dedup)
      end
    end
  end

  defp mandates_enabled do
    if Org.enabled?() and
         Application.get_env(:lcars_fleet, :mcp_org_mandates, false) == true,
       do: :ok,
       else: {:error, :org_mandates_disabled}
  end

  # The org's lead acts in every org of the fleet; the org a gesture concerns is its target's
  # own (one org per member).
  defp charter_of_member(target) do
    case Org.org_of(target) do
      {:ok, %{meta: meta}} -> {:ok, meta}
      :none -> {:error, {:not_an_org_member, target}}
      {:error, reason} -> {:error, {:org_membership_unknown, reason}}
    end
  end

  # A campaign gesture names its org (the GitHub name): its charter's project holds the campaign.
  defp chartered(github) do
    case Org.chartered(github) do
      {:ok, org} -> {:ok, org}
      :none -> {:error, {:no_such_org, github}}
      {:error, reason} -> {:error, {:org_invalid, reason}}
    end
  end

  defp require_mandate_criteria(criteria) when is_binary(criteria) and criteria != "", do: :ok
  defp require_mandate_criteria(_), do: {:error, :mandate_criteria_required}

  defp create_mandate_issue(forge, target, req, {meta, parent, marker, target_state}, dedup) do
    # A mandate is the onboarder's, not an architect's: its brief and criteria keep the system
    # author (no author_role).
    {corps, pointer} =
      ensure_pointer(target, req.title, req.brief, req.brief_pointer, req.summary, [])

    criteria_pointer = ensure_criteria_pointer(target, req.title, req.criteria, [])

    body =
      corps
      |> with_pointer(pointer, target)
      |> with_criteria_pointer(criteria_pointer, target)
      |> with_supersedes(req.supersedes)
      |> with_mandate(meta, parent)
      |> with_op_marker(marker)

    # Under the system identity: the org's lead holds no forge account, and the provenance is the
    # body's marker, never the author.
    case do_create_issue(forge, target, req.title, body, [], nil) do
      {:ok, %{"issue" => number} = result} ->
        # For the eye only, best effort: the body's marker is the provenance.
        _ = forge.add_label(target, number, Labels.org_mandate(), [])

        result =
          result
          |> Map.merge(%{"repo" => target, "mandate" => %{"meta" => meta, "parent" => parent}})
          |> with_dedup_unverified(dedup)
          |> with_campaign_entry(forge, meta, parent, {target, number, req.title})

        {:ok,
         forge
         |> Retirement.retire_superseded(target, req.supersedes, target_state, result)
         |> org_gestures(target)}

      err ->
        err
    end
  end

  # An incomplete supersede names the gesture that finishes it: for a mandate, the org's.
  defp org_gestures(%{"supersede_warning" => warning, "supersedes" => n} = result, target) do
    Map.put(
      result,
      "supersede_warning",
      String.replace(
        warning,
        "issue_retire(#{n})",
        "org_issue_retire (target `#{target}`, number #{n})"
      )
    )
  end

  defp org_gestures(result, _target), do: result

  defp with_mandate(body, meta, parent) do
    campaign = if parent, do: " (campagne #{meta}##{parent})", else: ""

    body <>
      "\n\n---\n" <>
      "Mandat de l'org de `#{meta}` — émis par le chef des orgs#{campaign}. Il porte la norme " <>
      "de l'org : il s'exécute tel quel, et ce qui le remettrait en cause remonte au chef des " <>
      "orgs, pas à l'architecte de ce projet.\n" <> OrgMandate.marker(meta, parent)
  end

  # Publish the lot first: it has no inline fallback, so refusal should precede brief work.
  # Brief materialization can fall back to full inline text. Criteria is a separate
  # gate-briefs artifact; if its materialization fails, its pointer is omitted and
  # no inline criteria is added here.
  defp compose_and_create(
         forge,
         repo,
         role,
         {title, brief, brief_pointer, summary, criteria, lot, marker, card},
         {identity, destination, depends_on, supersedes, target_state},
         dedup
       ) do
    with {:ok, card_line} <- record_card(repo, card, marker),
         {:ok, lot_pointer} <- publish_lot(repo, role, lot) do
      # The architect wrote the brief and the criteria: its account authors both archives.
      author = [author_role: Fleet.Workflow.OpsObjectSync.author_role(repo, role)]
      {corps, pointer} = ensure_pointer(repo, title, brief, brief_pointer, summary, author)
      criteria_pointer = ensure_criteria_pointer(repo, title, criteria, author)

      full_body =
        corps
        |> with_pointer(pointer, repo)
        |> with_criteria_pointer(criteria_pointer, repo)
        |> with_lot(lot_pointer)
        |> with_supersedes(supersedes)
        |> with_card_line(card_line)
        |> with_op_marker(marker)

      with {:ok, created} <-
             create_and_finish(
               forge,
               repo,
               {title, full_body},
               identity,
               %{destination: destination, depends_on: depends_on, supersedes: supersedes},
               target_state
             ) do
        {:ok, with_dedup_unverified(created, dedup)}
      end
    end
  end

  defp create_and_finish(forge, repo, {title, full_body}, identity, routing, target_state) do
    %{destination: destination, depends_on: depends_on, supersedes: supersedes} = routing

    case do_create_issue(forge, repo, title, full_body, [token: identity.token], destination) do
      {:ok, result} ->
        # Creation-time edges are best effort and report failures. Supersede instead
        # keeps the old issue open if carrying its edges fails.
        result = Dependencies.attach_dependencies(forge, repo, result, depends_on)
        {:ok, Retirement.retire_superseded(forge, repo, supersedes, target_state, result)}

      err ->
        err
    end
  end

  # Use shared label vocabulary for merge evidence.
  @merged_label Labels.stage_prefix() <> Labels.stage_merged()
  @explored_label Labels.stage_prefix() <> Labels.stage_explored()

  @doc """
  Reads issue and PR status behind the project-bound delegation gate.
  A closed issue needs a merge label or merged PR to report merged; a closed exploration
  (`stage/explored`, no PR) reports explored, with its kept delivery `branch`; closed alone
  reports closed_without_merge. Issue-read failure yields unknown. PR absence omits
  pr; PR-read failure renders an error object. This read does not enforce caller sequencing.
  """
  @spec issue_status(integer(), map()) :: {:ok, map()} | {:error, term()}
  def issue_status(number, state) when is_integer(number) do
    with {:ok, %{repo: repo}} <- Gate.require_architect(state),
         {:ok, forge} <- Gate.conforming_forge() do
      {issue_state, issue_labels, title} =
        case forge.get_issue(repo, number, []) do
          {:ok, issue} ->
            {Map.get(issue, "state", "unknown"), Payload.label_names(issue),
             Map.get(issue, "title")}

          # Log before reporting unknown so an outage has an operator trace.
          err ->
            Logger.warning(
              "Delegation: issue_status #{repo}##{number} forge unreachable (get_issue → " <>
                "#{inspect(err)}) — falling back to outcome=unknown"
            )

            {"unknown", [], nil}
        end

      pr = issue_pr_status(forge, repo, number)
      outcome = outcome(issue_state, issue_labels, pr)

      # Omit absent title/PR; the caller already has the project binding.
      # Include a thread-tool pointer in the result, where the caller needs the missing timestamps.
      result =
        %{
          "issue" => number,
          "outcome" => outcome,
          "voir_aussi" =>
            "`get_issue(#{number})` rend le fil de commentaires et leurs horodatages — " <>
              "ce status DÉRIVE un état, il ne restitue pas la matière."
        }
        |> Render.put_present("title", title)
        |> put_pr(pr)
        |> put_branch(outcome, forge, repo, number)

      {:ok, result}
    end
  end

  # F-C047 / CI-06: merged requires the seal label or an explicitly merged fleet PR.
  defp outcome("unknown", _labels, _pr), do: "unknown"

  defp outcome("closed", labels, pr) do
    cond do
      @merged_label in labels or pr_merged?(pr) -> "merged"
      # An exploration closes without a merge AND without an abandon: its own outcome.
      @explored_label in labels -> "explored"
      true -> "closed_without_merge"
    end
  end

  defp outcome(_open, _labels, {:ok, %{"state" => "open"}}), do: "in_review"
  defp outcome(_open, _labels, _none_error_or_closed_pr), do: "open"

  defp pr_merged?({:ok, pr}), do: Payload.merged?(pr)
  defp pr_merged?(_), do: false

  # An exploration's work lives on its delivery branch, kept after the closure: the status names
  # it, read on the forge (the branch that exists, not the one a formula would name). Several are
  # listed in order; none, or a list the forge cannot give, is said, never left out.
  defp put_branch(map, "explored", forge, repo, number),
    do: Map.put(map, "branch", explored_branch(forge, repo, number))

  defp put_branch(map, _outcome, _forge, _repo, _number), do: map

  defp explored_branch(forge, repo, number) do
    with true <- function_exported?(forge, :list_branches, 2),
         {:ok, branches} <- forge.list_branches(repo, []) do
      ticket_branches =
        branches
        |> Enum.map(& &1.name)
        |> Enum.filter(&match?({:ok, {^number, _role}}, forge.parse_feature_branch(&1)))
        |> Enum.sort()

      case ticket_branches do
        [branch] -> branch
        [] -> %{"error" => "not_found"}
        several -> several
      end
    else
      false -> %{"error" => "unreadable"}
      {:error, _} -> %{"error" => "forge_unreachable"}
    end
  end

  # Absence and forge uncertainty retain distinct JSON shapes.
  defp put_pr(map, {:ok, pr}), do: Map.put(map, "pr", pr)
  defp put_pr(map, :none), do: map

  defp put_pr(map, {:error, :forge_unreachable}),
    do: Map.put(map, "pr", %{"error" => "forge_unreachable"})

  @doc """
  Lists the current project's open issue board. An unreadable forge is an error, not an empty board.
  """
  @spec list_issues(map()) :: {:ok, map()} | {:error, term()}
  def list_issues(state) do
    with {:ok, %{repo: repo}} <- Gate.require_architect(state),
         {:ok, forge} <- Gate.conforming_escalation_forge() do
      case forge.list_open_issues(repo, []) do
        {:ok, issues} when is_list(issues) ->
          entries = Enum.map(issues, &issue_entry/1)
          {:ok, %{"count" => length(entries), "issues" => entries}}

        other ->
          Logger.warning(
            "Delegation: list_issues — board unreadable: repo #{repo} (#{inspect(other)}) — " <>
              "surfaced as error, not an empty board"
          )

          {:error, {:issues_unreadable, repo, other}}
      end
    end
  end

  defp issue_entry(issue) do
    %{
      "number" => Map.get(issue, "number"),
      "title" => Map.get(issue, "title"),
      "labels" => issue_label_names(issue)
    }
  end

  defp issue_label_names(issue) do
    Payload.labels(issue)
    |> Enum.filter(&is_map/1)
    |> Enum.map(& &1["name"])
    |> Enum.filter(&is_binary/1)
  end

  @doc """
  Reads one issue body and thread. A thread outage omits `comments` and sets `comments_error`.
  """
  @spec get_issue(integer(), map()) :: {:ok, map()} | {:error, term()}
  def get_issue(number, state) when is_integer(number) do
    with {:ok, %{repo: repo}} <- Gate.require_architect(state) do
      read_issue(repo, number)
    end
  end

  @doc """
  `get_issue/2` on a ticket of a MEMBER project of an org, for the org's lead (mandates it issued,
  or any ticket of the member). Refusals as `create_mandate/4`.
  """
  @spec org_get_issue(String.t(), integer(), map()) :: {:ok, map()} | {:error, term()}
  def org_get_issue(target, number, state) when is_binary(target) and is_integer(number) do
    with :ok <- mandates_enabled(),
         {:ok, _role} <- Gate.require_onboarder(state),
         {:ok, _meta} <- charter_of_member(target),
         {:ok, result} <- read_issue(target, number) do
      {:ok, Map.put(result, "repo", target)}
    end
  end

  # The archived gate traces a thread read resolves, newest first (`put_traces/3`).
  @trace_reads 10

  # Shared with the fleet operator (`FleetOps.ticket/2`), which reads any project's ticket.
  @doc false
  @spec read_issue(String.t(), integer()) :: {:ok, map()} | {:error, term()}
  def read_issue(repo, number) do
    with {:ok, forge} <- Gate.conforming_forge(),
         {:ok, esc_forge} <- Gate.conforming_escalation_forge() do
      case forge.get_issue(repo, number, []) do
        {:ok, issue} ->
          base =
            %{
              "issue" => number,
              "state" => Map.get(issue, "state", "unknown"),
              "body" => Map.get(issue, "body") || "",
              "labels" => issue_label_names(issue)
            }
            |> Render.put_present("title", Map.get(issue, "title"))

          {:ok, put_thread(base, esc_forge, repo, number)}

        err ->
          Logger.warning(
            "Delegation: get_issue #{repo}##{number} unreadable (#{inspect(err)}) — typed error"
          )

          {:error, {:issue_unreadable, number, err}}
      end
    end
  end

  defp put_thread(base, forge, repo, number) do
    case forge.list_comments(repo, number, []) do
      {:ok, comments} when is_list(comments) ->
        entries = comments |> Enum.map(&comment_entry/1) |> put_traces(repo, number)
        Map.put(base, "comments", entries)

      other ->
        Logger.warning(
          "Delegation: get_issue — thread of #{repo}##{number} unreadable (#{inspect(other)}) — " <>
            "comments omitted, comments_error set"
        )

        Map.put(base, "comments_error", "forge_unreachable")
    end
  end

  defp comment_entry(c) when is_map(c) do
    %{"body" => Map.get(c, "body")}
    |> Render.put_present("author", Payload.author_login(c))
    |> Render.put_present("created_at", Payload.created_at(c))
  end

  defp comment_entry(_), do: %{"body" => nil}

  # A gatekeeper trace the runtime archived is given WHOLE beside a comment that shows only its start:
  # no pod sees ops, and before 2026-10-12 the forge kept its first eight lines (starfleet on basilisk
  # #615). The comment stays as posted. Bounded: only the newest citing comments are read, each
  # archive cut by `Pinning.read_bound/1` — a thread anyone can comment on is not a fan-out.
  defp put_traces(comments, repo, number) do
    {entries, _reads} =
      comments
      |> Enum.reverse()
      |> Enum.map_reduce(0, fn entry, reads ->
        if reads < @trace_reads do
          {entry, used} = put_trace(entry, repo, number)
          {entry, reads + used}
        else
          {entry, reads}
        end
      end)

    Enum.reverse(entries)
  end

  defp put_trace(%{"body" => body} = entry, repo, number) when is_binary(body) do
    case Pinning.resolve_trace(body, repo, number, trace_ops_opts()) do
      {:ok, %{shown?: true, ref: ref, sha: sha}} ->
        {Map.put(entry, "archived", "#{ref} @ #{sha}"), 1}

      {:ok, %{text: text, ref: ref, sha: sha}} ->
        {entry
         |> Map.put(
           "archived_verdict",
           Pinning.read_bound(String.trim_trailing(text))
         )
         |> Map.put("archived", "#{ref} @ #{sha}"), 1}

      :none ->
        {entry, 0}

      {:error, reason} ->
        {Map.put(entry, "archive_error", Pinning.read_failure(reason)), 1}
    end
  end

  defp put_trace(entry, _repo, _number), do: {entry, 0}

  defp trace_ops_opts,
    do: [ops_root: Application.get_env(:lcars_fleet, :mcp_ops_root, Fleet.Layout.ops_root())]

  @doc """
  Posts an architect-owned issue comment; unavailable role credentials refuse without system fallback.
  """
  @spec comment_issue(integer(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def comment_issue(number, body, state)
      when is_integer(number) and is_binary(body) do
    with {:ok, %{role: role, repo: repo}} <- Gate.require_architect(state),
         :ok <- refuse_org_signature(body) do
      post_comment_as(repo, role, number, body)
    end
  end

  # The org's word is signed (`org_signed/2`): a project's architect does not sign as the org.
  # Only while orgs exist.
  defp refuse_org_signature(body) do
    if Org.enabled?() and String.starts_with?(String.trim_leading(body), "**Org `"),
      do: {:error, {:org_signature_reserved, "only the org's lead speaks as the org"}},
      else: :ok
  end

  @doc """
  `comment_issue/3` on a ticket of a MEMBER project, for the org's lead, signed as the org and
  written under the system identity — so a body carrying a protocol marker is refused
  (`Fleet.Forge.Protocol.marker_in/1`): the runtime would read it as its own. Refusals as `create_mandate/4`.
  """
  @spec org_comment_issue(String.t(), integer(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def org_comment_issue(target, number, body, state)
      when is_binary(target) and is_integer(number) and is_binary(body) do
    with :ok <- mandates_enabled(),
         {:ok, _role} <- Gate.require_onboarder(state),
         {:ok, meta} <- charter_of_member(target),
         :ok <- no_marker(body),
         {:ok, result} <- post_comment_as_system(target, number, org_signed(meta, body)) do
      {:ok, Map.put(result, "repo", target)}
    end
  end

  @doc """
  The orgs of this machine, live (`Fleet.Project.Org.all/1`), for their lead: each with its
  charter's project, its members and what it holds — or the reason its charter does not read,
  never dropped — and the switches the human set (an org lot off lists no org).
  """
  @spec list_orgs(map()) :: {:ok, map()} | {:error, term()}
  def list_orgs(state) do
    with {:ok, _role} <- Gate.require_onboarder(state) do
      {:ok, %{"orgs" => Enum.map(Org.all(), &org_row/1), "switches" => org_switches()}}
    end
  end

  defp org_row({:ok, org}),
    do: %{
      "org" => org.github,
      "charter" => org.meta,
      "members" => org.members,
      "owns" => org.owns
    }

  defp org_row({:error, {github, reason}}), do: %{"org" => github, "error" => inspect(reason)}

  defp org_switches do
    %{
      "org" => Org.enabled?(),
      "mandates" => OrgMandate.mandates?(),
      "routing" => OrgMandate.routing?(),
      "campaigns" => OrgMandate.campaigns?(),
      "owned_paths" => Org.owned_paths_guarded?()
    }
  end

  # CAMPAIGNS (`Fleet.OrgMandate.campaigns?/0`): off, a mandate's `campaign` is recorded in its
  # provenance and nothing more is read or written.
  defp campaigns_enabled do
    if OrgMandate.campaigns?() and Org.enabled?(),
      do: :ok,
      else: {:error, :org_campaigns_disabled}
  end

  defp require_campaign(_forge, _meta, nil), do: :ok

  defp require_campaign(forge, meta, parent) do
    if OrgMandate.campaigns?() and Org.enabled?(),
      do: require_open_campaign(forge, meta, parent),
      else: :ok
  end

  # A campaign is a ticket of the meta-project carrying the campaign label; one that takes new
  # mandates is open.
  defp require_open_campaign(forge, meta, n) do
    with {:ok, issue} <- read_campaign(forge, meta, n) do
      if Map.get(issue, "state") == "open", do: :ok, else: {:error, {:campaign_closed, n}}
    end
  end

  defp read_campaign(forge, meta, n) do
    case forge.get_issue(meta, n, []) do
      {:ok, issue} ->
        if Labels.org_campaign() in issue_label_names(issue),
          do: {:ok, issue},
          else: {:error, {:not_a_campaign, n}}

      other ->
        Logger.warning(
          "Delegation: campaign #{meta}##{n} unreadable (#{inspect(other)}) — typed error"
        )

        {:error, {:campaign_unreadable, n}}
    end
  end

  # The campaign lists its mandates in the system's own lines: best effort — a mandate the line
  # missed is still the campaign's by its provenance, and the result says the line is missing.
  defp with_campaign_entry(result, forge, meta, parent, {target, n, title})
       when is_integer(parent) do
    if OrgMandate.campaigns?() and Org.enabled?() do
      line =
        "Mandat émis : `#{target}##{n}` — #{title}\n" <> OrgMandate.entry_marker(target, n)

      case forge.post_comment(meta, parent, line, []) do
        {:ok, _} -> result
        other -> Map.put(result, "campaign_warning", "entry not recorded: #{inspect(other)}")
      end
    else
      result
    end
  end

  defp with_campaign_entry(result, _forge, _meta, _parent, _mandate), do: result

  @doc """
  Opens a CAMPAIGN of the org `github` (its GitHub name), in its charter's project: a ticket that
  groups the mandates of one pass (`create_mandate/4` with `campaign`), labelled at creation so the
  dispatcher never engages it, read back by `campaign_status/3`. Requires `:pilot_org_campaigns`
  (`:org_campaigns_disabled`), the org's lead, and an org this machine charters
  (`{:no_such_org, github}`). Written under the system identity.
  """
  @spec open_campaign(String.t(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def open_campaign(github, title, summary, state)
      when is_binary(github) and is_binary(title) and is_binary(summary) do
    with :ok <- campaigns_enabled(),
         {:ok, forge} <- Gate.conforming_forge(),
         {:ok, _role} <- Gate.require_onboarder(state),
         {:ok, %{meta: meta}} <- chartered(github),
         :ok <- refuse_long_title(title),
         :ok <- refuse_campaign_vocabulary(title, summary),
         {:ok, label_id} <- campaign_label(forge, meta) do
      marker = op_marker(title, summary, nil, nil, nil, :campaign, nil)

      case find_open_issue_with_marker(forge, meta, marker) do
        {:ok, existing} ->
          {:ok,
           %{
             "status" => "campaign_opened",
             "campaign" => existing["number"],
             "idempotent" => true
           }}

        dedup ->
          body =
            summary <>
              "\n\n---\nCampagne de l'org : ses mandats s'inscrivent ci-dessous, au fil de leur " <>
              "émission ; l'état se lit par `org_campaign_status`.\n" <> marker

          forge
          |> do_create_issue(meta, title, body, [labels: [label_id]], nil)
          |> campaign_opened(dedup)
      end
    end
  end

  def open_campaign(_github, _title, _summary, _state), do: {:error, :invalid_arguments}

  defp refuse_campaign_vocabulary(title, summary) do
    if Enum.any?(
         [title, summary],
         &(OrgMandate.forged?(&1) or &1 =~ "lcars:org-campaign" or
             Fleet.Forge.Protocol.body_pointer_in(&1) != nil)
       ),
       do: {:error, {:org_mandate_vocabulary, :campaign}},
       else: :ok
  end

  # The label must exist for the creation to carry it: a campaign the poller saw unlabelled would
  # be engaged as work.
  defp campaign_label(forge, meta) do
    with true <-
           function_exported?(forge, :ensure_label, 3) || {:error, :campaign_label_unsupported},
         :ok <- forge.ensure_label(meta, Labels.org_campaign(), []),
         {:ok, id} <- forge.repo_label_id(meta, Labels.org_campaign(), []) do
      {:ok, id}
    else
      {:error, reason} -> {:error, {:campaign_label_unresolved, inspect(reason)}}
    end
  end

  defp campaign_opened({:ok, %{"issue" => n} = created}, dedup),
    do:
      {:ok,
       created
       |> Map.take(["title", "assignee"])
       |> Map.merge(%{"status" => "campaign_opened", "campaign" => n})
       |> with_dedup_unverified(dedup)}

  defp campaign_opened(err, _dedup), do: err

  @doc """
  Closes a campaign of the org `github` — its lead's call: the fleet says when every mandate
  issued so far has landed, not whether more are coming. Closed as a marker (nothing
  stamped: a campaign is followed, never delivered); a closed campaign takes no new mandate. An
  already-closed campaign is a no-op. Refusals as `open_campaign/3`, and `{:not_a_campaign, n}`.
  """
  @spec close_campaign(String.t(), pos_integer(), map()) :: {:ok, map()} | {:error, term()}
  def close_campaign(github, campaign, state)
      when is_binary(github) and is_integer(campaign) and campaign > 0 do
    with :ok <- campaigns_enabled(),
         {:ok, forge} <- Gate.conforming_forge(),
         {:ok, _role} <- Gate.require_onboarder(state),
         {:ok, %{meta: meta}} <- chartered(github),
         {:ok, issue} <- read_campaign(forge, meta, campaign) do
      close_open_campaign(forge, meta, campaign, Map.get(issue, "state"))
    end
  end

  def close_campaign(_github, _campaign, _state), do: {:error, :invalid_arguments}

  defp close_open_campaign(forge, meta, campaign, "open") do
    case forge.close_issue(meta, campaign, closure: :marker) do
      {:ok, _} -> {:ok, %{"campaign" => campaign, "closed" => true}}
      {:error, reason} -> {:error, {:campaign_not_closed, campaign, inspect(reason)}}
    end
  end

  defp close_open_campaign(_forge, _meta, campaign, _closed),
    do: {:ok, %{"campaign" => campaign, "closed" => true, "idempotent" => true}}

  @doc """
  The state of a campaign of the org `github`, read from the forge: each mandate its
  campaign ticket lists (the system's entry lines), checked against the mandate itself — a line
  naming a ticket that is not a mandate of this campaign is dropped — with its outcome (`merged`,
  `retired`, `closed`, `awaits_org`, `in_review`, `open`, `unknown`). `done` once every listed
  mandate is closed.
  """
  @spec campaign_status(String.t(), pos_integer(), map()) :: {:ok, map()} | {:error, term()}
  def campaign_status(github, campaign, state)
      when is_binary(github) and is_integer(campaign) and campaign > 0 do
    with :ok <- campaigns_enabled(),
         {:ok, forge} <- Gate.conforming_forge(),
         {:ok, esc_forge} <- Gate.conforming_escalation_forge(),
         {:ok, _role} <- Gate.require_onboarder(state),
         {:ok, %{meta: meta}} <- chartered(github),
         {:ok, issue} <- read_campaign(forge, meta, campaign),
         {:ok, comments} <- campaign_comments(esc_forge, meta, campaign) do
      mandates =
        comments
        |> Enum.flat_map(&OrgMandate.entries(Map.get(&1, "body")))
        |> Enum.uniq()
        |> Enum.flat_map(&mandate_line(forge, meta, campaign, &1))

      {:ok,
       %{
         "campaign" => campaign,
         "title" => Map.get(issue, "title"),
         "state" => Map.get(issue, "state"),
         "mandates" => mandates,
         "done" => mandates != [] and Enum.all?(mandates, &Org.mandate_closed?(&1["outcome"]))
       }}
    end
  end

  def campaign_status(_github, _campaign, _state), do: {:error, :invalid_arguments}

  defp campaign_comments(forge, meta, n) do
    case forge.list_comments(meta, n, []) do
      {:ok, comments} when is_list(comments) -> {:ok, comments}
      other -> {:error, {:campaign_unreadable, n, inspect(other)}}
    end
  end

  # A line naming a ticket that is not a mandate of this campaign is dropped, never trusted.
  defp mandate_line(forge, meta, campaign, {repo, n}) do
    case forge.get_issue(repo, n, []) do
      {:ok, issue} ->
        if OrgMandate.of_campaign?(Map.get(issue, "body"), meta, campaign),
          do: [
            %{
              "repo" => repo,
              "issue" => n,
              "title" => Map.get(issue, "title"),
              "outcome" => Org.mandate_outcome(Map.get(issue, "state"), issue_label_names(issue))
            }
          ],
          else: []

      _ ->
        [%{"repo" => repo, "issue" => n, "outcome" => "unknown"}]
    end
  end

  # Written under the system identity, as the runtime's own lines are: the comment says whose word.
  defp org_signed(meta, body), do: "**Org `#{meta}`** — " <> body

  @doc """
  Retires the mandate `number` the org issued in its member `target`, without replacing it
  (`Retirement.retire_for/4`): the org's lead's gesture, the one the member's architect is refused
  (`Delegation.Mandates`). Refused for a ticket that is not the caller's mandate
  (`{:not_your_mandate, n}`) and while routing is off, as `create_mandate/4` with `supersedes`.
  """
  @spec org_retire_issue(String.t(), pos_integer(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def org_retire_issue(target, number, reason, state)
      when is_binary(target) and is_integer(number) and number > 0 and is_binary(reason) and
             reason != "" do
    with :ok <- mandates_enabled(),
         {:ok, forge} <- Gate.conforming_forge(),
         {:ok, _role} <- Gate.require_onboarder(state),
         {:ok, meta} <- charter_of_member(target),
         :ok <- Mandates.require_own_mandate(forge, target, number, meta),
         {:ok, result} <- Retirement.retire_for(forge, target, number, reason) do
      {:ok, Map.put(result, "repo", target)}
    end
  end

  def org_retire_issue(_target, _number, _reason, _state), do: {:error, :invalid_arguments}

  defp no_marker(body) do
    case Fleet.Forge.Protocol.marker_in(body) do
      nil -> :ok
      found -> {:error, {:protocol_marker_in_body, found}}
    end
  end

  # The org's lead holds no forge account: its comment goes out under the system identity, with the
  # same durable dedup as a role's.
  defp post_comment_as_system(repo, number, body) do
    with {:ok, forge} <- Gate.conforming_escalation_forge() do
      marker = comment_op_marker(number, body)

      case find_comment_with_marker(forge, repo, number, marker) do
        {:ok, _already_landed} ->
          {:ok, %{"status" => "commented", "number" => number, "idempotent" => true}}

        dedup ->
          repo
          |> forge.post_comment(number, with_op_marker(body, marker), [])
          |> comment_outcome(number, dedup)
      end
    end
  end

  defp post_comment_as(repo, role, number, body) do
    with {:ok, forge} <- Gate.conforming_escalation_forge(),
         {:ok, identity} <-
           RoleIdentity.for_role(Fleet.Catalogue.role_key(repo, role)) do
      # Durable marker readback converges bridge retries; intentionally identical comments collapse.
      marker = comment_op_marker(number, body)

      case find_comment_with_marker(forge, repo, number, marker) do
        {:ok, _already_landed} ->
          {:ok, %{"status" => "commented", "number" => number, "idempotent" => true}}

        dedup ->
          repo
          |> forge.post_comment(number, with_op_marker(body, marker), token: identity.token)
          |> comment_outcome(number, dedup)
      end
    else
      {:error, :role_token_unavailable} = err ->
        Logger.warning(
          "Delegation: comment_issue REFUSED: role token not found (incomplete provisioning) — " <>
            "no system-account fallback"
        )

        err

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Failed readback still allows posting, but dedup_unverified distinguishes unknown
  # prior effects from a successful empty read. A reused artifact carries idempotent: true.
  defp with_dedup_unverified(result, {:unverified, why}),
    do: Map.put(result, "dedup_unverified", inspect(why))

  defp with_dedup_unverified(result, _), do: result

  # Reused issues expose their stored assignee and an explicit idempotency flag.
  defp idempotent_result(issue) do
    %{
      "status" => "issue_created",
      "issue" => Map.get(issue, "number"),
      "title" => Map.get(issue, "title"),
      "assignee" => issue_assignee(issue),
      "idempotent" => true
    }
  end

  defp issue_assignee(issue) do
    case Payload.assignee_logins(issue) do
      [login | _] -> login
      [] -> Payload.assignee_login(issue)
    end
  end

  # Resolve the workshop destination label for the initial issue write; adding it
  # later lets a poller tick see the ticket as ordinary project work.
  defp with_destination_label(@workshop_destination, issue_opts, forge, repo, author_opts) do
    case forge.repo_label_id(repo, Labels.destination_workshop(), author_opts) do
      {:ok, id} -> {:ok, Keyword.put(issue_opts, :labels, [id])}
      {:error, reason} -> {:error, {:destination_label_unresolved, inspect(reason)}}
    end
  end

  defp with_destination_label(_destination, issue_opts, _forge, _repo, _author_opts),
    do: {:ok, issue_opts}

  defp do_create_issue(forge, repo, title, brief, author_opts, destination) do
    # Human ownership is distinct from the producing role.
    case Fleet.Credentials.Human.current() do
      {:ok, human} ->
        issue_opts = Keyword.put(author_opts, :assignees, [human])

        # The destination label rides the CREATE so polling cannot route an unlabeled workshop issue as
        # project work.
        issue_opts_result =
          with_destination_label(destination, issue_opts, forge, repo, author_opts)

        with {:ok, issue_opts} <- issue_opts_result do
          forge.create_issue(repo, title, brief, issue_opts)
          |> created_issue(forge, repo, title, human, destination)
        end

      {:error, reason} ->
        {:error, {:human_unresolved, inspect(reason)}}
    end
  end

  # Add the visual type label best effort; the poller owns route engraving.
  # Echo number/title/assignee so the caller can correlate the created issue.
  defp created_issue({:ok, number}, forge, repo, title, human, destination) do
    _ = forge.add_label(repo, number, Labels.type_for_destination(destination), [])

    {:ok,
     %{"status" => "issue_created", "issue" => number, "title" => title, "assignee" => human}}
  end

  defp created_issue({:error, reason}, _forge, _repo, _title, _human, _destination),
    do: {:error, {:issue_creation_failed, inspect(reason)}}

  # Reads the issue PR across open, closed, and merged states.
  defp issue_pr_status(forge, repo, number) do
    case IssuePR.find_issue_pr(forge, repo, number) do
      {:ok, pr} -> {:ok, render_pr(forge, repo, number, pr)}
      other -> other
    end
  end

  # Use the gate's shared policy resolution and computed review outcome;
  # otherwise status could say approved while the same card sends the PR to rework.
  defp render_pr(forge, repo, issue_number, pr) do
    policy = Fleet.Project.Roles.verdict_policy_for(forge, repo, issue_number)

    read_opts = [
      head_sha: Payload.head_sha(pr),
      verdict_policy: policy,
      # Include the arbiter so status reflects a gray-zone decision already made by the gate.
      verdict_arbiter: Fleet.Project.Roles.gatekeeper_role()
    ]

    {verdicts, records, review} =
      case forge.pr_review_state(repo, pr["number"], read_opts) do
        {:ok, %{verdicts: verdicts, outcome: outcome, records: records}} ->
          {verdicts, records, review_string(outcome)}

        # Missing records is a partial result, not an unavailable forge.
        {:ok, %{verdicts: verdicts, outcome: outcome}} ->
          Logger.warning(
            "Delegation: issue_status #{repo} PR##{pr["number"]} — the review seam returned no " <>
              ":records; verdicts rendered WITHOUT their bodies and timings"
          )

          {verdicts, [], review_string(outcome)}

        # Log a failed review read and render unknown, not an empty jury.
        err ->
          Logger.warning(
            "Delegation: issue_status #{repo} PR##{pr["number"]} forge unreachable " <>
              "(pr_review_state → #{inspect(err)}) — falling back to review=unknown"
          )

          {%{}, [], "unknown"}
      end

    # Bodies and timestamps distinguish reviews with the same verdict.
    %{
      "number" => pr["number"],
      "state" => pr["state"],
      "merged" => Payload.merged?(pr),
      "review" => review,
      "verdicts" => verdicts
    }
    |> Render.put_present("reviews", presence(records))
  end

  defp presence([]), do: nil
  defp presence(list), do: list

  defp review_string({:pending, _}), do: "pending"
  defp review_string(:no_jury), do: "no_jury"
  defp review_string(:changes_requested), do: "changes_requested"
  defp review_string(:approved), do: "approved"

  # gray_zone means favorable jury advice still needs policy arbitration;
  # neither approved nor changes_requested expresses that state.
  defp review_string(:gray_zone), do: "gray_zone"

  # A supplied pointer keeps its summary; failed materialization keeps the inline brief.
  # `author` is the archive's author option (`OpsObject`): [] leaves the system author.
  defp ensure_pointer(_repo, _title, brief, {_ref, _sha} = pointer, summary, _author),
    do: {summary || brief, pointer}

  defp ensure_pointer(repo, title, brief, nil, summary, author) do
    base =
      [name_hint: Layout.sanitize_artifact_name(title), kind: "worker", push: :ops] ++ author

    opts =
      case Application.get_env(:lcars_fleet, :mcp_brief_ops_root) do
        nil -> base
        root -> Keyword.put(base, :ops_root, root)
      end

    case Fleet.Workflow.BriefArtifact.physicalize(brief, repo, opts) do
      {ref, sha} when is_binary(sha) -> {summary || excerpt(brief), {ref, sha}}
      _ -> {brief, nil}
    end
  end

  # Forge-facing excerpt when no dedicated summary was supplied.
  defp excerpt(brief) do
    lines = String.split(brief, "\n")
    head = lines |> Enum.take(6) |> Enum.join("\n") |> String.trim_trailing()

    if length(lines) > 6,
      do: head <> "\n\n_(extrait — le brief complet est le doc pointé ci-dessous)_",
      else: head
  end

  defp with_pointer(brief, nil, _repo), do: brief

  defp with_pointer(brief, {ref, sha}, repo),
    do: brief <> "\n\n---\n" <> Layout.brief_pointer_trailer(ref, sha, repo)

  # Criteria uses gate-briefs; absent criteria or failed materialization yields no pointer.
  defp ensure_criteria_pointer(_repo, _title, criteria, _author)
       when not is_binary(criteria) or criteria == "",
       do: nil

  defp ensure_criteria_pointer(repo, title, criteria, author) do
    # Distinct basenames help humans reading logs without parent paths. Keep the suffix
    # here: the shared brief_ref primitive also names judge work orders that must stay unmarked.
    # Bounded WITH it: a long title is cut before the suffix, never the suffix itself.
    base =
      [
        name_hint: Layout.sanitize_artifact_name(title, suffix: "--criteria"),
        kind: "judge",
        push: :ops
      ] ++ author

    opts =
      case Application.get_env(:lcars_fleet, :mcp_brief_ops_root) do
        nil -> base
        root -> Keyword.put(base, :ops_root, root)
      end

    case Fleet.Workflow.BriefArtifact.physicalize(criteria, repo, opts) do
      {ref, sha} when is_binary(sha) -> {ref, sha}
      _ -> nil
    end
  end

  defp with_criteria_pointer(body, nil, _repo), do: body

  defp with_criteria_pointer(body, {ref, sha}, repo),
    do: body <> "\n" <> Layout.criteria_pointer_line(ref, sha, repo)

  # Reject canonical embedded Brief/Criteria pointers so the judge's criteria is self-contained.
  # Prose references cannot be distinguished from contextual mentions and remain authoring discipline.
  defp refuse_pointing_criteria(criteria) when is_binary(criteria) and criteria != "" do
    cond do
      match?({:ok, _}, Layout.parse_brief_pointer(criteria)) ->
        {:error, {:criteria_not_self_contained, :embeds_brief_pointer}}

      match?({:ok, _}, Layout.parse_criteria_pointer(criteria)) ->
        {:error, {:criteria_not_self_contained, :embeds_criteria_pointer}}

      true ->
        :ok
    end
  end

  defp refuse_pointing_criteria(_), do: :ok

  @doc "The longest issue title `issue_create` takes, in code points (Gitea counts runes)."
  @spec title_max() :: pos_integer()
  def title_max, do: @title_max

  # A title names the ticket; the brief and the summary carry it. Beta, 2026-10-04: titles of up
  # to 242 characters, the content of the ticket in one line, near Gitea's 255 — and the PR, the
  # brief's file and the criteria's file are named from it. Refused, never cut: the architect
  # rewrites a name, the runtime does not choose one for it. The tool's schema states the same
  # bound (maxLength, code points), so the acceptor refuses first; this holds for any other caller.
  defp refuse_long_title(title) do
    length = title |> String.codepoints() |> length()

    cond do
      title =~ ~r/[[:cntrl:]\x{2028}\x{2029}]/u ->
        {:error, {:title_not_one_line, "a title is one line: no newline, no control character"}}

      length > @title_max ->
        {:error,
         {:title_too_long,
          "#{length} characters, #{@title_max} at most: a title names the ticket, " <>
            "it does not summarize it — the detail goes in `summary` and `brief`"}}

      true ->
        :ok
    end
  end

  # The provenance of an org mandate is the system's word (`Fleet.OrgMandate`): no text an agent
  # supplies carries its vocabulary, or a ticket of its could read as a mandate, a mandate as none.
  # An agent's text carries neither the org's provenance nor a body pointer (`Lot:`, the
  # supersedes line): both are read from the body whoever wrote it.
  defp refuse_mandate_vocabulary(%Request{} = req) do
    fields = [:title, :brief, :summary, :criteria]

    with nil <- Enum.find(fields, &OrgMandate.forged?(Map.get(req, &1))),
         nil <- Enum.find(fields, &Fleet.Forge.Protocol.body_pointer_in(Map.get(req, &1))),
         nil <- Enum.find(fields, &CardChoice.forged?(Map.get(req, &1))) do
      :ok
    else
      field -> refused_field(req, field)
    end
  end

  defp refused_field(req, field) do
    cond do
      OrgMandate.forged?(Map.get(req, field)) -> {:error, {:org_mandate_vocabulary, field}}
      CardChoice.forged?(Map.get(req, field)) -> {:error, {:card_choice_vocabulary, field}}
      true -> {:error, {:protocol_pointer_in, field}}
    end
  end

  # A card is chosen by `issue_create` only (`Fleet.Workflow.CardChoice`): in this project's
  # catalogue, any card on the face the destination names. Absent = the default.
  defp validate_card(_repo, nil, _destination), do: :ok

  defp validate_card(repo, card, destination) when is_binary(card) do
    face = if destination == Labels.destination_workshop_token(), do: :workshop, else: :code

    loader_opts = Loader.card_opts_for_repo(repo)

    case CardChoice.choosable(card, face, loader_opts) do
      {:ok, _} -> require_doc_bound(repo, card, loader_opts)
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_card(_repo, card, _destination),
    do: {:error, {:card_unknown, inspect(card), "a card is named by its slug"}}

  # A card merged without a jury, under the project's doc bound (`doc`), exists only for a project
  # that has one: its own `.lcars.json`'s, or else its catalogue's default
  # (`Declaration.doc_bound/2`). Neither, or a declared bound the machine cannot read, and the
  # ticket is refused here, before any write — with the cause.
  defp require_doc_bound(repo, card, loader_opts) do
    if Loader.forced_within_bound?(Loader.load!(card, loader_opts)) do
      case Declaration.doc_bound(repo, code_root: code_root()) do
        {:ok, _bound} ->
          :ok

        {:error, why} ->
          {:error,
           {:card_bound_missing, card,
            "`#{card}` merges without a jury, inside the project's doc bound — its own " <>
              "(`#{DocBound.key()}` in its `.lcars.json`), or else its catalogue's default — " <>
              "and it has none usable (#{DocBound.describe_absence(why)}). A bound declared " <>
              "by the project replaces the catalogue's, and one it declares invalid never " <>
              "falls back on it: the project's bound (`paths`, `max_lines`) is its human's to " <>
              "declare or repair; until then, use the project's card"}}
      end
    else
      :ok
    end
  end

  defp code_root,
    do: Application.get_env(:lcars_fleet, :mcp_ops_code_root, Fleet.Layout.code_root())

  # The record precedes the ticket: admission reads it to honour the line, and a choice the
  # system could not record would be dropped there — refused here instead, before any forge write.
  defp record_card(_repo, nil, _marker), do: {:ok, nil}

  defp record_card(repo, card, marker) do
    [_, op] = Regex.run(~r/lcars-op:([0-9a-f]+)/, marker)

    opts =
      case Application.get_env(:lcars_fleet, :mcp_brief_ops_root) do
        nil -> []
        root -> [ops_root: root]
      end

    case CardChoice.record(repo, card, op, opts) do
      {:ok, sha} ->
        {:ok, CardChoice.line(card, sha)}

      {:error, reason} ->
        Logger.warning(
          "Delegation: create_issue REFUSED: card choice #{inspect(card)} not recorded in ops " <>
            "(#{inspect(reason)}) — a choice the system cannot prove would be dropped at admission"
        )

        {:error,
         {:card_choice_unrecorded, card,
          "the system could not record your choice in the project's ops (#{inspect(reason)}): " <>
            "retry, or omit `card` for the default card"}}
    end
  end

  defp with_card_line(body, nil), do: body
  defp with_card_line(body, line), do: body <> "\n\n---\n" <> line

  # Every destination except workshop requires nonempty criteria; this does not assess their quality.
  defp require_criteria_for_code(destination, criteria) do
    workshop = Labels.destination_workshop_token()

    cond do
      destination == workshop -> :ok
      is_binary(criteria) and criteria != "" -> :ok
      true -> {:error, {:criteria_required_for_code, destination || "code"}}
    end
  end

  # Lots are committed workshop material, not task text. Publish through Deliverable
  # to retain ancestry, identity and secret checks rather than introducing another push path.

  defp publish_lot(_repo, _role, nil), do: {:ok, nil}

  defp publish_lot(repo, role, name) when is_binary(name) do
    dir = Workshop.lot_workspace(repo)

    with {:ok, ref} <- Fleet.Forge.Protocol.lot_branch(name),
         {:ok, identity} <- ForgeIdentity.for_role(role),
         {:ok, url} <- Fleet.Project.Onboard.repo_url(repo),
         {:ok, %{commit_sha: sha}} <- publish_lot_commits(repo, dir, url, ref, identity) do
      {:ok, {ref, sha}}
    else
      # The lot branch already holds other commits on the forge, and the fleet never overwrites a
      # branch: the lot needs a name of its own.
      {:error, {:git_push_non_fast_forward, _, _} = reason} ->
        Logger.warning(
          "Delegation: create_issue REFUSED: lot #{inspect(name)} names a branch that already " <>
            "holds other commits on the forge (#{inspect(reason)}) — never overwritten; pick a " <>
            "new lot name"
        )

        {:error, {:lot_unpublishable, name, {:lot_name_taken, "choisis un nouveau nom de lot"}}}

      {:error, reason} ->
        Logger.warning(
          "Delegation: create_issue REFUSED: lot #{inspect(name)} unpublishable (#{inspect(reason)}) — " <>
            "a ticket that names matter it cannot carry is worse than no ticket"
        )

        {:error, {:lot_unpublishable, name, reason}}
    end
  end

  # No coauthor_role is required: a lot is human/delegator material, not a producer delivery.
  # It is the matter a producer works with — its base on a workshop ticket, matter beside the
  # code anywhere else (`Fleet.Pilot.StepDispatcher`) — and what it carries can reach the PR: in
  # a member project a lot that changes what the org holds is refused here, early
  # (`Org.off_limits/3`) — a lot is never a mandate. Early only: what the workshop already pushed
  # is not judged again, and the merge seal is the guarantee (`Fleet.Pilot.MergeAndPromote`).
  # The face's HEAD is read by the sandboxed upload-pack into an engine quarantine, and every commit
  # the forge does not have is judged there (identity, secrets, harness files) against the forge's
  # own refs, never the face's (`base_sha: :root`), then pushed from the quarantine to the
  # configured forge URL: no Git runs in the face.
  defp publish_lot_commits(repo, dir, url, ref, identity) do
    Fleet.Workflow.Deliverable.publish(%{
      mode: :git_native,
      workspace: dir,
      base_sha: :root,
      # The system's own commits on the face (a publication not yet pushed, a merge of the forge
      # made by the alignment) travel with the lot too.
      allowed_emails: [ForgeIdentity.system_email(), identity.author_email],
      remote: url,
      local_ref: "HEAD",
      target_branch: ref,
      # Matter the forge's workshop already holds is no lot.
      reference_branch: Layout.workshop_branch(),
      off_limits: Org.off_limits(repo, fn -> :none end),
      push?: true
    })
  end

  defp with_lot(body, nil), do: body

  defp with_lot(body, {ref, sha}) do
    body <>
      "\n\n---\n" <>
      "_Le paquet ci-dessous est la **matière** de ce ticket, épinglée à ce commit exact : tu " <>
      "n'as rien à cloner toi-même, ton ordre de mission dit où la trouver._\n" <>
      Fleet.Forge.Protocol.lot_pointer_line(ref, sha)
  end

  # Forge body carries supersession correlation across sessions.
  defp with_supersedes(body, nil), do: body

  defp with_supersedes(body, n),
    do: body <> "\n\n---\n" <> Fleet.Forge.Protocol.supersedes_line(n)

  # Persisted 64-bit digest prefix over Erlang term encoding. Preserve encoding/input
  # compatibility across deployments (check on OTP upgrades): changing it orphans
  # existing markers and can duplicate retries. This is not collision-free uniqueness.
  # Destination and depends_on are not in the digest; lot is its name, not its current commit.
  defp op_marker(title, brief, summary, supersedes, brief_pointer, lot, criteria) do
    sig =
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary({title, brief, summary, supersedes, brief_pointer, lot, criteria})
      )
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    "<!-- lcars-op:#{sig} -->"
  end

  defp with_op_marker(body, marker), do: body <> "\n" <> marker

  # A chosen card is part of what was asked: the same ticket on another card is another ticket.
  # Without a card the digest is the historical one, so existing markers keep converging.
  defp op_marker_for(nil, {title, brief, summary, supersedes, brief_pointer, lot, criteria}),
    do: op_marker(title, brief, summary, supersedes, brief_pointer, lot, criteria)

  defp op_marker_for(card, fields) do
    sig =
      :crypto.hash(:sha256, :erlang.term_to_binary({:card, card, fields}))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    "<!-- lcars-op:#{sig} -->"
  end

  # Retry-stable marker for a comment's issue and body.
  defp comment_op_marker(number, body) do
    sig =
      :crypto.hash(:sha256, :erlang.term_to_binary({:comment, number, body}))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    "<!-- lcars-op:#{sig} -->"
  end

  # A failed readback falls through: posting beats silently dropping a reply. Mais L'APPELANT
  # L'APPREND — cf. `find_open_issue_with_marker/3` juste au-dessus, meme arbitrage.
  defp find_comment_with_marker(forge, repo, number, marker) do
    case forge.list_comments(repo, number, []) do
      {:ok, comments} ->
        case Enum.find(comments, &String.contains?(Map.get(&1, "body") || "", marker)) do
          nil -> :none
          comment -> {:ok, comment}
        end

      err ->
        Logger.warning(
          "Delegation: comment_issue idempotency readback on #{repo}##{number} failed " <>
            "(#{inspect(err)}) — proceeding to post (dedup NOT verified, said in the result)"
        )

        {:unverified, err}
    end
  end

  defp comment_outcome({:ok, _}, number, dedup),
    do: {:ok, with_dedup_unverified(%{"status" => "commented", "number" => number}, dedup)}

  defp comment_outcome({:error, reason}, _number, _dedup), do: {:error, {:comment_failed, reason}}

  # Best-effort idempotency: a failed readback falls through to creation.
  defp find_open_issue_with_marker(forge, repo, marker) do
    case forge.list_open_issues(repo, []) do
      {:ok, issues} ->
        case Enum.find(issues, &String.contains?(Map.get(&1, "body") || "", marker)) do
          nil -> :none
          issue -> {:ok, issue}
        end

      err ->
        Logger.warning(
          "Delegation: create_issue idempotency readback on #{repo} failed (#{inspect(err)}) — " <>
            "proceeding to create (dedup NOT verified, said in the result)"
        )

        {:unverified, err}
    end
  end
end
