defmodule Fleet.Forge.Protocol do
  @moduledoc """
  Pure forge protocol vocabulary: branch names, comment markers, parked titles and result blocks.
  HTTP operations live in `Fleet.Forge.Client`; labels, including route position in stage/*,
  live in `Fleet.Labels`. MCP reaches parse_feature_branch through the forge-client seam.

  Keep builders and readers together when changing a format. Most builders interpolate without
  validating inputs, so recognition is not guaranteed for arbitrary arguments allowed by their guards.
  Marker recognition checks text only; author trust must be handled by the caller.
  """

  @feature_branch_prefix "lcars/issue-"
  @feature_branch_rx Regex.compile!("^" <> Regex.escape(@feature_branch_prefix) <> "(\\d+)-(.+)$")

  @trial_branch_prefix "lcars/trial-"
  @trial_branch_rx Regex.compile!("^" <> Regex.escape(@trial_branch_prefix) <> "(\\d+)-(.+)$")

  @doc """
  The throwaway branch a producer's CI trial runs on: created for the run, deleted after it. It
  is not a feature branch (`parse_feature_branch/1` refuses it): no PR, no delivery. It dies with
  its ticket: a retirement or a closure deletes it (`Fleet.Forge.TrialBranches`).

      iex> Fleet.Forge.Protocol.trial_branch(12, "engineer")
      "lcars/trial-12-engineer"
      iex> Fleet.Forge.Protocol.parse_feature_branch(Fleet.Forge.Protocol.trial_branch(12, "engineer"))
      :error
  """
  @spec trial_branch(integer(), String.t()) :: String.t()
  def trial_branch(n, role) when is_integer(n) and is_binary(role),
    do: "#{@trial_branch_prefix}#{n}-#{role}"

  @doc """
  Extracts the issue number and nonempty role of a trial branch (`trial_branch/2`), else :error.
  A feature branch is not a trial branch.

      iex> Fleet.Forge.Protocol.parse_trial_branch("lcars/trial-121-engineer")
      {:ok, {121, "engineer"}}
      iex> Fleet.Forge.Protocol.parse_trial_branch("lcars/issue-121-engineer")
      :error
  """
  @spec parse_trial_branch(term()) :: {:ok, {integer(), String.t()}} | :error
  def parse_trial_branch(ref) when is_binary(ref) do
    case Regex.run(@trial_branch_rx, ref) do
      [_, n, role] -> {:ok, {String.to_integer(n), role}}
      _ -> :error
    end
  end

  def parse_trial_branch(_), do: :error

  @doc """
  Builds lcars/issue-n-role without validating Git ref syntax. Negative n or empty role
  are accepted by the builder but not recognized by its parser.
  """
  @spec feature_branch(integer(), String.t()) :: String.t()
  def feature_branch(n, role) when is_integer(n) and is_binary(role),
    do: "#{@feature_branch_prefix}#{n}-#{role}"

  @doc """
  Extracts decimal issue number and nonempty role from the feature-branch pattern, else :error.
  Used to correlate a PR's head.ref with an issue; does not authenticate branch ownership or role.
  """
  @spec parse_feature_branch(String.t()) :: {:ok, {integer(), String.t()}} | :error
  def parse_feature_branch(head) when is_binary(head) do
    case Regex.run(@feature_branch_rx, head) do
      [_, n, role] -> {:ok, {String.to_integer(n), role}}
      _ -> :error
    end
  end

  def parse_feature_branch(_), do: :error

  @doc """
  Returns {issue_number, pull} for each readable head.ref matching the feature pattern,
  preserving order and duplicates. Malformed nested structures can raise.
  Pilot projects these pairs locally; MCP Delegation uses its own loop through the parser seam
  so forge stubs need not implement this selector.
  """
  @spec fleet_prs_by_issue([map()]) :: [{integer(), map()}]
  def fleet_prs_by_issue(pulls) when is_list(pulls) do
    Enum.flat_map(pulls, fn pr ->
      case parse_feature_branch(get_in(pr, ["head", "ref"]) || "") do
        {:ok, {n, _role}} -> [{n, pr}]
        :error -> []
      end
    end)
  end

  # The lead of the body the rail writes on every deliverable PR (`StepRunCompleter.Texts`), anchored
  # at the start of the body: a sentence quoted further down by a human is not a lead.
  @deliverable_lead_rx ~r/\ALivrable de la brique #(\d+), produit par \*\*([^*\n]+)\*\*/

  @doc """
  The lead of a deliverable PR's body: the ticket and the role that produced it. The PR keeps
  its body when its head branch is deleted after the merge, unlike its `head.ref` (see
  `merge_marker/1`), so this is the link that survives the deletion.

      iex> lead = Fleet.Forge.Protocol.deliverable_pr_lead(32, "engineer")
      iex> lead
      "Livrable de la brique #32, produit par **engineer**"
      iex> Fleet.Forge.Protocol.parse_deliverable_pr_lead(lead <> ". Le système a poussé le commit.")
      {:ok, {32, "engineer"}}
      iex> Fleet.Forge.Protocol.parse_deliverable_pr_lead("Voir : " <> lead)
      :error
  """
  @spec deliverable_pr_lead(integer(), String.t()) :: String.t()
  def deliverable_pr_lead(n, role) when is_integer(n) and is_binary(role),
    do: "Livrable de la brique ##{n}, produit par **#{role}**"

  @doc """
  Reads `deliverable_pr_lead/2` at the very start of a body, else `:error`. Text recognition only:
  it proves neither the author of the body nor that the rail opened the PR.
  """
  @spec parse_deliverable_pr_lead(term()) :: {:ok, {integer(), String.t()}} | :error
  def parse_deliverable_pr_lead(body) when is_binary(body) do
    case Regex.run(@deliverable_lead_rx, body) do
      [_, n, role] -> {:ok, {String.to_integer(n), role}}
      _ -> :error
    end
  end

  def parse_deliverable_pr_lead(_), do: :error

  @doc """
  The ticket and producer role of a fleet PR, open or closed. Measured on the deployment's Gitea
  (1.26.1, throwaway forge of its image, 2026-12-02): once its head branch is deleted after the
  merge, a PR answers `head.ref` = `refs/pull/<n>/head`, still `head.label` = the branch's name,
  and its body unchanged. So the branch is read from `head.ref`, else from `head.label`, and only
  then from the lead the rail writes at the start of the body (`deliverable_pr_lead/2`).

      iex> Fleet.Forge.Protocol.delivered_ticket(%{"head" => %{"ref" => "lcars/issue-7-engineer"}})
      {:ok, {7, "engineer"}}
      iex> Fleet.Forge.Protocol.delivered_ticket(%{
      ...>   "head" => %{"ref" => "refs/pull/35/head", "label" => "lcars/issue-32-engineer"}
      ...> })
      {:ok, {32, "engineer"}}
      iex> Fleet.Forge.Protocol.delivered_ticket(%{
      ...>   "head" => %{"ref" => "refs/pull/35/head"},
      ...>   "body" => "Livrable de la brique #32, produit par **engineer**. Reviews demandées."
      ...> })
      {:ok, {32, "engineer"}}
      iex> Fleet.Forge.Protocol.delivered_ticket(%{"head" => %{"ref" => "refs/pull/35/head"}})
      :error
  """
  @spec delivered_ticket(map()) :: {:ok, {integer(), String.t()}} | :error
  def delivered_ticket(pr) when is_map(pr) do
    with :error <- parse_feature_branch(get_in(pr, ["head", "ref"]) || ""),
         :error <- parse_feature_branch(get_in(pr, ["head", "label"]) || "") do
      parse_deliverable_pr_lead(pr["body"])
    end
  end

  # A lot is input material (docs/images/directories) committed on workshop by human/architect.
  # Lot: selects a branch/commit for the producer's matter (its starting tree on the workshop
  # face, beside the code elsewhere: Fleet.Pilot.StepDispatcher); Brief: selects the task text
  # in ops (Fleet.Layout). Their parsers must remain distinct when both share a ticket body.
  @lot_branch_prefix "lcars/lot-"
  @lot_branch_rx Regex.compile!(
                   "\\A" <> Regex.escape(@lot_branch_prefix) <> "[a-z0-9][a-z0-9_-]*\\z"
                 )
  @lot_pointer_re Regex.compile!("^Lot: (\\S+) @ ([0-9a-f]{40})$", "m")

  @doc """
  Builds lcars/lot-slug after Fleet.Slug.cast validation, without renaming the caller's lot.
  """
  @spec lot_branch(String.t()) :: {:ok, String.t()} | {:error, {:invalid_slug, term()}}
  def lot_branch(name) do
    with {:ok, slug} <- Fleet.Slug.cast(name), do: {:ok, @lot_branch_prefix <> slug}
  end

  @doc """
  Requires the exact lot-branch pattern, rejecting fully qualified refs, face/feature branches
  and an empty slug. This validates text from an editable ticket, not branch existence or authorship.
  """
  @spec valid_lot_branch?(term()) :: boolean()
  def valid_lot_branch?(ref) when is_binary(ref), do: Regex.match?(@lot_branch_rx, ref)
  def valid_lot_branch?(_), do: false

  @doc """
  Builds the ticket line Lot: ref @ sha without validating either argument.
  """
  @spec lot_pointer_line(String.t(), String.t()) :: String.t()
  def lot_pointer_line(ref, sha), do: "Lot: #{ref} @ #{sha}"

  @doc """
  Reads the first matching Lot: line with a 40-character lowercase hex SHA, then validates its ref.
  A matching line with an invalid ref returns an error so dispatch cannot silently discard material.
  Other malformed pointer lines (including invalid SHA) do not match and can yield :none;
  later matching lines are considered only if earlier lines did not match. No Git object lookup.
  """
  @spec parse_lot_pointer(String.t() | nil) ::
          {:ok, {String.t(), String.t()}} | :none | {:error, {:invalid_lot_ref, String.t()}}
  def parse_lot_pointer(nil), do: :none

  def parse_lot_pointer(body) when is_binary(body) do
    case Regex.run(@lot_pointer_re, body) do
      nil ->
        :none

      [_, ref, sha] ->
        if valid_lot_branch?(ref), do: {:ok, {ref, sha}}, else: {:error, {:invalid_lot_ref, ref}}
    end
  end

  @step_run_prefix "[step_run:"
  # Unanchored: markers may occur inside comment prose. Role/SHA must be nonempty without : or ].
  @step_run_marker_rx Regex.compile!(Regex.escape(@step_run_prefix) <> "[^:\\]]+:[^:\\]]+\\]")
  @step_run_role_rx Regex.compile!(Regex.escape(@step_run_prefix) <> "([^:\\]]+):[^:\\]]+\\]")

  @doc """
  Builds [step_run:role:sha] for completion counting and caller deduplication.
  Neither input is escaped or SHA-validated; recognition requires compatible tokens.

      iex> marker = Fleet.Forge.Protocol.step_run_marker("engineer", "deadbeef")
      iex> marker
      "[step_run:engineer:deadbeef]"
      iex> Fleet.Forge.Protocol.step_run_marker?(marker)
      true
      iex> Fleet.Forge.Protocol.step_run_marker?("juste un commentaire")
      false
  """
  @spec step_run_marker(String.t(), String.t()) :: String.t()
  def step_run_marker(role, sha) when is_binary(role) and is_binary(sha) do
    "#{@step_run_prefix}#{role}:#{sha}]"
  end

  # A brief judge's step publishes no commit: its run is signed with this word in the sha slot.
  @brief_verdict_sha "brief-verdict"
  @brief_verdict_rx Regex.compile!(
                      Regex.escape(@step_run_prefix) <>
                        "([^:\\]]+):" <> Regex.escape(@brief_verdict_sha) <> "\\]"
                    )

  @doc """
  The sha slot of a brief judge's step-run marker: a `judge_target: brief` step delivers no commit.
  """
  @spec brief_verdict_sha() :: String.t()
  def brief_verdict_sha, do: @brief_verdict_sha

  @doc """
  The role whose brief-judge verdict this comment signs (`[step_run:<role>:brief-verdict]`), or
  nil. Text recognition only, like every marker here: it proves no identity.

      iex> Fleet.Forge.Protocol.brief_verdict_role("ok\\n\\n[step_run:scoper:brief-verdict]")
      "scoper"
      iex> Fleet.Forge.Protocol.brief_verdict_role("[step_run:engineer:deadbeef]")
      nil
  """
  @spec brief_verdict_role(term()) :: String.t() | nil
  def brief_verdict_role(body) when is_binary(body) do
    case Regex.run(@brief_verdict_rx, body, capture: :all_but_first) do
      [role] when is_binary(role) -> role
      _ -> nil
    end
  end

  def brief_verdict_role(_), do: nil

  @doc """
  The verdict a brief judge posted, without the step-run signature the runtime appended after it.
  """
  @spec strip_brief_verdict_marker(String.t()) :: String.t()
  def strip_brief_verdict_marker(body) when is_binary(body) do
    body
    |> String.replace(@brief_verdict_rx, "")
    |> String.trim_trailing()
  end

  # The publish brake groups failures by abbreviated gate base. This format alone does not prove
  # consecutive failures; the caller counts history and decides which group matters.
  @publish_fail_prefix "[publish-fail:issue-"
  # Accept abbreviated test SHAs from 4 through 12 hex digits, not every binary the builder accepts.
  @publish_fail_rx Regex.compile!(
                     Regex.escape(@publish_fail_prefix) <> "(\\d+):base-([0-9a-f]{4,12})\\]"
                   )

  @doc """
  Builds a publish-failure marker for StepRunCompleter and the Remediation brake.
  Slices base_sha to 12 characters without validating hex or issue-number sign.

      iex> m = Fleet.Forge.Protocol.publish_fail_marker(7, String.duplicate("a", 40))
      iex> m
      "[publish-fail:issue-7:base-aaaaaaaaaaaa]"
      iex> Fleet.Forge.Protocol.parse_publish_fail_marker(m)
      {:ok, {7, "aaaaaaaaaaaa"}}
      iex> Fleet.Forge.Protocol.parse_publish_fail_marker("un commentaire")
      :error
      iex> Fleet.Forge.Protocol.parse_publish_fail_marker(
      ...>   Fleet.Forge.Protocol.publish_fail_marker(42, "cafe")
      ...> )
      {:ok, {42, "cafe"}}
  """
  @spec publish_fail_marker(integer(), String.t()) :: String.t()
  def publish_fail_marker(n, base_sha) when is_integer(n) and is_binary(base_sha) do
    "#{@publish_fail_prefix}#{n}:base-#{String.slice(base_sha, 0, 12)}]"
  end

  @doc "First publish-fail match with decimal issue number and 4–12 lowercase hex digits, else :error."
  @spec parse_publish_fail_marker(String.t()) :: {:ok, {integer(), String.t()}} | :error
  def parse_publish_fail_marker(body) when is_binary(body) do
    case Regex.run(@publish_fail_rx, body) do
      [_, n, base12] -> {:ok, {String.to_integer(n), base12}}
      _ -> :error
    end
  end

  def parse_publish_fail_marker(_), do: :error

  # A publication that reached the forge closes the series of failures before it: the brake counts
  # only the failures posted after the last one (`Fleet.Forge.Client.count_publish_failures/3`), and
  # the producer's next order no longer carries their remedy (`Fleet.Pilot.BriefBuilder`).
  @publish_ok_prefix "[publish-ok:issue-"
  @publish_ok_rx Regex.compile!(
                   Regex.escape(@publish_ok_prefix) <> "(\\d+):sha-([0-9a-f]{4,12})\\]"
                 )

  @doc """
  Builds the marker of a publication that succeeded, for StepRunCompleter. Slices the published
  sha to 12 characters, like `publish_fail_marker/2`.

      iex> m = Fleet.Forge.Protocol.publish_ok_marker(7, String.duplicate("b", 40))
      iex> m
      "[publish-ok:issue-7:sha-bbbbbbbbbbbb]"
      iex> Fleet.Forge.Protocol.parse_publish_ok_marker(m)
      {:ok, {7, "bbbbbbbbbbbb"}}
      iex> Fleet.Forge.Protocol.parse_publish_ok_marker(
      ...>   Fleet.Forge.Protocol.publish_fail_marker(7, String.duplicate("b", 40))
      ...> )
      :error
  """
  @spec publish_ok_marker(integer(), String.t()) :: String.t()
  def publish_ok_marker(n, sha) when is_integer(n) and is_binary(sha) do
    "#{@publish_ok_prefix}#{n}:sha-#{String.slice(sha, 0, 12)}]"
  end

  @doc "First publish-ok match with decimal issue number and 4–12 lowercase hex digits, else :error."
  @spec parse_publish_ok_marker(String.t()) :: {:ok, {integer(), String.t()}} | :error
  def parse_publish_ok_marker(body) when is_binary(body) do
    case Regex.run(@publish_ok_rx, body) do
      [_, n, sha12] -> {:ok, {String.to_integer(n), sha12}}
      _ -> :error
    end
  end

  def parse_publish_ok_marker(_), do: :error

  @publish_fail_remedy_lead "**Quoi corriger** : "

  @doc """
  The paragraph a publish-fail comment carries for what the producer must change.

      iex> Fleet.Forge.Protocol.publish_fail_remedy_paragraph("retire `x`")
      "**Quoi corriger** : retire `x`"
  """
  @spec publish_fail_remedy_paragraph(String.t()) :: String.t()
  def publish_fail_remedy_paragraph(remedy) when is_binary(remedy),
    do: @publish_fail_remedy_lead <> remedy

  @doc """
  What to change, read from a publish-fail comment: its remedy paragraph, else its first line.

      iex> body = "⚠ Publication REFUSÉE (`x`).\\n\\n" <>
      ...>   Fleet.Forge.Protocol.publish_fail_remedy_paragraph("retire `x`") <>
      ...>   "\\n\\n" <> Fleet.Forge.Protocol.publish_fail_marker(7, "cafe")
      iex> Fleet.Forge.Protocol.publish_fail_remedy(body)
      "retire `x`"
      iex> Fleet.Forge.Protocol.publish_fail_remedy("⚠ Publication REFUSÉE (`y`).\\n\\n[publish-fail:issue-7:base-cafe]")
      "⚠ Publication REFUSÉE (`y`)."
  """
  @spec publish_fail_remedy(String.t()) :: String.t()
  def publish_fail_remedy(body) when is_binary(body) do
    case String.split(body, @publish_fail_remedy_lead, parts: 2) do
      [_, rest] -> rest |> String.split(@publish_fail_prefix, parts: 2) |> hd() |> String.trim()
      [_] -> body |> String.split("\n", parts: 2) |> hd() |> String.trim()
    end
  end

  # A delivery the doc bound refused (`Fleet.Workflow.DocBound`, the gate of the doc card): its
  # gate-fail comment carries the remedy, under this marker, for the producer's next order.
  @doc_bound_prefix "[doc-bound-refused:issue-"

  @doc """
  The marker of a gate-fail comment whose delivery the doc bound refused.

      iex> Fleet.Forge.Protocol.doc_bound_marker(7)
      "[doc-bound-refused:issue-7]"
  """
  @spec doc_bound_marker(integer()) :: String.t()
  def doc_bound_marker(n) when is_integer(n), do: "#{@doc_bound_prefix}#{n}]"

  @doc """
  The remedy of a doc-bound refusal of issue `n`, read from its gate-fail comment, or :none for a
  comment that is not one.

      iex> body = "Gate en échec.\\n\\n" <>
      ...>   Fleet.Forge.Protocol.publish_fail_remedy_paragraph("sors `src/a.ex`") <>
      ...>   "\\n\\n" <> Fleet.Forge.Protocol.doc_bound_marker(7)
      iex> Fleet.Forge.Protocol.doc_bound_remedy(body, 7)
      {:ok, "sors `src/a.ex`"}
      iex> Fleet.Forge.Protocol.doc_bound_remedy(body, 8)
      :none
  """
  @spec doc_bound_remedy(String.t(), integer()) :: {:ok, String.t()} | :none
  def doc_bound_remedy(body, n) when is_binary(body) and is_integer(n) do
    with true <- String.contains?(body, doc_bound_marker(n)),
         [_, rest] <- String.split(body, @publish_fail_remedy_lead, parts: 2) do
      {:ok, rest |> String.split(@doc_bound_prefix, parts: 2) |> hd() |> String.trim()}
    else
      _ -> :none
    end
  end

  def doc_bound_remedy(_body, _n), do: :none

  # A delivery a gate refused on its declared outputs (`Fleet.Workflow.StepOutputs.report/3`): its
  # gate-fail comment carries what the gate expected, under this marker, for the producer's next
  # order. It follows the doc bound's paragraph when both are posted, so each reads its own.
  @gate_outputs_prefix "[gate-outputs-refused:issue-"
  @gate_outputs_lead "**Outputs attendus** : "

  @doc """
  The paragraph and marker a gate-fail comment of issue `n` carries for a refusal on the declared
  outputs.

      iex> Fleet.Forge.Protocol.gate_outputs_paragraph(7, "- `a.md` : absent")
      "**Outputs attendus** : - `a.md` : absent\\n\\n[gate-outputs-refused:issue-7]"
  """
  @spec gate_outputs_paragraph(integer(), String.t()) :: String.t()
  def gate_outputs_paragraph(n, text) when is_integer(n) and is_binary(text),
    do: @gate_outputs_lead <> text <> "\n\n#{@gate_outputs_prefix}#{n}]"

  @doc """
  What a gate expected of the outputs of issue `n`, read from its gate-fail comment, or :none for
  a comment that is not one.

      iex> body = "Gate en échec.\\n\\n" <>
      ...>   Fleet.Forge.Protocol.gate_outputs_paragraph(7, "- `a.md` : vide")
      iex> Fleet.Forge.Protocol.gate_outputs_refusal(body, 7)
      {:ok, "- `a.md` : vide"}
      iex> Fleet.Forge.Protocol.gate_outputs_refusal(body, 8)
      :none
  """
  @spec gate_outputs_refusal(String.t(), integer()) :: {:ok, String.t()} | :none
  def gate_outputs_refusal(body, n) when is_binary(body) and is_integer(n) do
    with true <- String.contains?(body, "#{@gate_outputs_prefix}#{n}]"),
         [_, rest] <- String.split(body, @gate_outputs_lead, parts: 2) do
      {:ok, rest |> String.split(@gate_outputs_prefix, parts: 2) |> hd() |> String.trim()}
    else
      _ -> :none
    end
  end

  def gate_outputs_refusal(_body, _n), do: :none

  # CI failure does not itself create a REQUEST_CHANGES review, so its rework needs a separate
  # marker budget. Posting the marker and dispatching work are caller operations, not atomic here.
  @ci_rework_prefix "[ci-rework:issue-"
  @ci_rework_rx Regex.compile!(
                  Regex.escape(@ci_rework_prefix) <> "(\\d+):head-([0-9a-f]{4,12})\\]"
                )

  @doc """
  Marqueur de rework CI : tete tronquee a 12 caracteres, sans validation hex ni du signe de n.

      iex> m = Fleet.Forge.Protocol.ci_rework_marker(7, String.duplicate("b", 40))
      iex> m
      "[ci-rework:issue-7:head-bbbbbbbbbbbb]"
      iex> Fleet.Forge.Protocol.parse_ci_rework_marker(m)
      {:ok, {7, "bbbbbbbbbbbb"}}
      iex> Fleet.Forge.Protocol.parse_ci_rework_marker("un commentaire")
      :error
  """
  @spec ci_rework_marker(integer(), String.t()) :: String.t()
  def ci_rework_marker(n, head_sha) when is_integer(n) and is_binary(head_sha) do
    "#{@ci_rework_prefix}#{n}:head-#{String.slice(head_sha, 0, 12)}]"
  end

  @doc """
  Prefixe utilise par count_comments_marked/4, partage avec le constructeur du marqueur.

      iex> Fleet.Forge.Protocol.ci_rework_prefix(7)
      "[ci-rework:issue-7:"
  """
  @spec ci_rework_prefix(integer()) :: String.t()
  def ci_rework_prefix(n) when is_integer(n), do: "#{@ci_rework_prefix}#{n}:"

  @doc "Premier ci-rework avec numero decimal et 4–12 caracteres hex minuscules ; :error sinon."
  @spec parse_ci_rework_marker(String.t()) :: {:ok, {integer(), String.t()}} | :error
  def parse_ci_rework_marker(body) when is_binary(body) do
    case Regex.run(@ci_rework_rx, body) do
      [_, n, head12] -> {:ok, {String.to_integer(n), head12}}
      _ -> :error
    end
  end

  def parse_ci_rework_marker(_), do: :error

  @doc """
  BL-6-34: post-push PR-opening failure, distinct from failure to push the deliverable.
  StepRunCompleter.record_pr_open_failure uses it to name the stall on the ticket.
  SHA is sliced to 12 characters, unchecked. No parser or counting brake is attached to this
  marker; adding such a consumer requires a reader here rather than reusing publish-fail counts.
  """
  @spec pr_open_fail_marker(integer(), String.t()) :: String.t()
  def pr_open_fail_marker(n, sha) when is_integer(n) and is_binary(sha) do
    "[pr-open-fail:issue-#{n}:sha-#{String.slice(sha, 0, 12)}]"
  end

  # Inbox lookup needs markers to avoid returning the architect's own later reply as escalation.
  # A label set without a marked comment (a brake whose comment failed) then reads as nil.
  @await_marker_rx Regex.compile!(Regex.escape(@step_run_prefix) <> "[^:\\]]+:await:[^:\\]]+\\]")
  @rework_exhausted_prefix "[rework-exhausted-escalation:"
  @rework_exhausted_rx Regex.compile!(Regex.escape(@rework_exhausted_prefix) <> "[^\\]]+\\]")

  @doc """
  Format du marqueur d'attente d'arbitrage `[step_run:<role>:await:<decision>]`.

  Avec des tokens non vides sans : ni ], await distingue une escalade d'un step-run acheve.
  Le constructeur n'echappe pas les arguments ; l'exemple montre les tokens attendus.

      iex> m = Fleet.Forge.Protocol.await_marker("engineer", "escalate_user")
      iex> m
      "[step_run:engineer:await:escalate_user]"
      iex> Fleet.Forge.Protocol.escalation_marker?(m)
      true
      iex> Fleet.Forge.Protocol.step_run_marker?(m)
      false
  """
  @spec await_marker(String.t(), String.t()) :: String.t()
  def await_marker(role, decision) when is_binary(role) and is_binary(decision),
    do: "#{@step_run_prefix}#{role}:await:#{decision}]"

  @brief_redirect_rx Regex.compile!(
                       Regex.escape(@step_run_prefix) <> "[^:\\]]+:await:brief_redirect\\]"
                     )

  @doc """
  Whether a comment carries the await marker of a brief sent back by its judge
  (`await_marker(role, "brief_redirect")`), whatever the judge's role.

      iex> Fleet.Forge.Protocol.brief_redirect_marker?(Fleet.Forge.Protocol.await_marker("scoper", "brief_redirect"))
      true
      iex> Fleet.Forge.Protocol.brief_redirect_marker?(Fleet.Forge.Protocol.await_marker("scoper", "escalate_user"))
      false
  """
  @spec brief_redirect_marker?(term()) :: boolean()
  def brief_redirect_marker?(body) when is_binary(body),
    do: Regex.match?(@brief_redirect_rx, body)

  def brief_redirect_marker?(_), do: false

  @await_fields_rx Regex.compile!(
                     Regex.escape(@step_run_prefix) <> "([^:\\]]+):await:([^:\\]]+)\\]"
                   )

  @doc """
  The `{role, decision}` of the LAST await marker `body` carries, or nil.

      iex> Fleet.Forge.Protocol.await_fields("x " <> Fleet.Forge.Protocol.await_marker("engineer", "blocked_dep"))
      {"engineer", "blocked_dep"}
      iex> Fleet.Forge.Protocol.await_fields("[step_run:engineer:abc]")
      nil
  """
  @spec await_fields(term()) :: {String.t(), String.t()} | nil
  def await_fields(body) when is_binary(body) do
    case Regex.scan(@await_fields_rx, body, capture: :all_but_first) do
      [] -> nil
      found -> found |> List.last() |> List.to_tuple()
    end
  end

  def await_fields(_), do: nil

  # Who froze the ticket to the architect, when the wait comes from a judge's verdict: the PR's jury,
  # a step judge before any PR, or the brief's judge. The arbitration gesture (`issue_arbitrate`)
  # reads it: an arbitration answers a judge of the deliverable, never the brief's — at that stage the
  # answer is a rewritten brief (`supersedes`).
  @await_origins ~w(pr-juror step-judge brief-judge)
  @await_origin_rx ~r/\[await-origin:(pr-juror|step-judge|brief-judge)\]/

  @doc """
  The marker an architect wait carries beside its await marker to say which judge froze it.

      iex> Fleet.Forge.Protocol.await_origin_marker("brief-judge")
      "[await-origin:brief-judge]"
      iex> Fleet.Forge.Protocol.await_origin(Fleet.Forge.Protocol.await_origin_marker("pr-juror"))
      "pr-juror"
  """
  @spec await_origin_marker(String.t()) :: String.t()
  def await_origin_marker(origin) when origin in @await_origins, do: "[await-origin:#{origin}]"

  @doc "The origin the LAST `await_origin_marker/1` of `body` names, or nil."
  @spec await_origin(term()) :: String.t() | nil
  def await_origin(body) when is_binary(body) do
    case Regex.scan(@await_origin_rx, body, capture: :all_but_first) do
      [] -> nil
      found -> found |> List.last() |> hd()
    end
  end

  def await_origin(_), do: nil

  @arbitration_rx ~r/\[arbitration:issue-(\d+):([0-9a-f]{40})\]/

  @doc """
  The marker of an architect's arbitration on ticket `n`, archived in ops at commit `sha`.

      iex> sha = String.duplicate("a", 40)
      iex> Fleet.Forge.Protocol.arbitration_shas(["x", Fleet.Forge.Protocol.arbitration_marker(7, sha)], 7)
      [sha]
      iex> Fleet.Forge.Protocol.arbitration_shas([Fleet.Forge.Protocol.arbitration_marker(8, sha)], 7)
      []
  """
  @spec arbitration_marker(integer(), String.t()) :: String.t()
  def arbitration_marker(n, sha) when is_integer(n) and is_binary(sha),
    do: "[arbitration:issue-#{n}:#{sha}]"

  @doc "The commits the arbitration markers of ticket `n` cite, in thread order."
  @spec arbitration_shas([term()], integer()) :: [String.t()]
  def arbitration_shas(bodies, n) when is_list(bodies) and is_integer(n) do
    for body <- bodies,
        is_binary(body),
        [_, num, sha] <- Regex.scan(@arbitration_rx, body),
        String.to_integer(num) == n,
        do: sha
  end

  @typedoc "Where a wait for the architect comes from, as far as an arbitration is concerned."
  @type wait_origin :: :arbitrable | :brief_judge | :unknown

  @doc """
  Where the wait a ticket's thread shows comes from, read on its LAST escalation comment
  (`escalation_marker?/1`) — what the arbitration gesture (`issue_arbitrate`) reads first:

  - `:brief_judge` — the brief's judge froze it: a brief sent back (`brief_redirect`, or a
    `redirect` beyond its cap), or a wait marked `[await-origin:brief-judge]`;
  - `:arbitrable` — a judge of the deliverable (`pr-juror`, `step-judge`), a blocked producer
    (`blocked_dep`), a terminal error (`terminal_error`), or an escalation only a PR can raise
    (`pr_stage_escalation?/1`);
  - `:unknown` — anything else: no escalation comment, a wait posted before its origin was marked,
    a brake keyed on a role. The gesture refuses in doubt.

      iex> alias Fleet.Forge.Protocol
      iex> Protocol.wait_origin(["x", Protocol.await_marker("engineer", "blocked_dep"), "réponse"])
      :arbitrable
      iex> Protocol.wait_origin([Protocol.await_marker("scoper", "brief_redirect")])
      :brief_judge
      iex> Protocol.wait_origin([Protocol.await_marker("scoper", "escalate_user")])
      :unknown
  """
  @spec wait_origin([term()]) :: wait_origin()
  def wait_origin(bodies) when is_list(bodies) do
    case bodies |> Enum.filter(&escalation_marker?/1) |> List.last() do
      nil -> :unknown
      body -> origin_of(body)
    end
  end

  # The lists are read in guards: under OTP 27, `cover` cannot compile a literal `in` outside one
  # (erlang/otp#11524, `Fleet.Test.CoverOtp27`).
  defp origin_of(body) do
    decision = with {_role, d} <- await_fields(body), do: d

    if brief_redirect_marker?(body),
      do: :brief_judge,
      else: origin_of(await_origin(body), decision, body)
  end

  defp origin_of("brief-judge", _decision, _body), do: :brief_judge
  defp origin_of(_origin, "redirect", _body), do: :brief_judge

  defp origin_of(origin, _decision, _body) when origin in ["pr-juror", "step-judge"],
    do: :arbitrable

  defp origin_of(_origin, decision, _body) when decision in ["blocked_dep", "terminal_error"],
    do: :arbitrable

  defp origin_of(_origin, nil, body),
    do: if(pr_stage_escalation?(body), do: :arbitrable, else: :unknown)

  defp origin_of(_origin, _decision, _body), do: :unknown

  @supersedes_lead "Remplace : #"
  @supersedes_rx Regex.compile!("^" <> Regex.escape(@supersedes_lead) <> "(\\d+)\\b", "m")

  @doc """
  The line an issue body ends with when it supersedes ticket `n`.

      iex> Fleet.Forge.Protocol.supersedes_line(12)
      "Remplace : #12 (supersede — l'ancien ticket est retiré par la fleet)"
  """
  @spec supersedes_line(pos_integer()) :: String.t()
  def supersedes_line(n) when is_integer(n),
    do: "#{@supersedes_lead}#{n} (supersede — l'ancien ticket est retiré par la fleet)"

  @doc """
  The ticket an issue body supersedes: the last supersedes line it carries, else nil.

      iex> Fleet.Forge.Protocol.parse_supersedes("brief\\n\\n---\\n" <> Fleet.Forge.Protocol.supersedes_line(7))
      7
      iex> Fleet.Forge.Protocol.parse_supersedes("brief")
      nil
  """
  @spec parse_supersedes(term()) :: pos_integer() | nil
  def parse_supersedes(body) when is_binary(body) do
    case Regex.scan(@supersedes_rx, body) do
      [] -> nil
      matches -> matches |> List.last() |> Enum.at(1) |> String.to_integer()
    end
  end

  def parse_supersedes(_), do: nil

  @doc """
  Format du marqueur d'escalade « budget de rework epuise » `[rework-exhausted-escalation:pr-<n>]`.

      iex> m = Fleet.Forge.Protocol.rework_exhausted_marker(42)
      iex> m
      "[rework-exhausted-escalation:pr-42]"
      iex> Fleet.Forge.Protocol.escalation_marker?(m)
      true
  """
  @spec rework_exhausted_marker(integer()) :: String.t()
  def rework_exhausted_marker(pr_number) when is_integer(pr_number),
    do: "#{@rework_exhausted_prefix}pr-#{pr_number}]"

  @result_timeout_brake_prefix "[result-timeout-brake:"
  @result_timeout_brake_rx ~r/\[result-timeout-brake:issue-\d+:[^:\]]+\]/

  @doc """
  Format du marqueur du frein `result_timeout` `[result-timeout-brake:issue-<n>:<role>]` : le
  systeme le pose sur le ticket qu'il sort du dispatch apres des delais de resultat depasses par
  les pods d'un meme role.

      iex> m = Fleet.Forge.Protocol.result_timeout_brake_marker(151, "qualifier")
      iex> m
      "[result-timeout-brake:issue-151:qualifier]"
      iex> Fleet.Forge.Protocol.escalation_marker?(m)
      true
  """
  @spec result_timeout_brake_marker(integer(), String.t()) :: String.t()
  def result_timeout_brake_marker(issue_n, role) when is_integer(issue_n) and is_binary(role),
    do: "#{@result_timeout_brake_prefix}issue-#{issue_n}:#{role}]"

  @route_repair_prefix "[route-repair:"
  @route_brake_prefix "[route-repair-brake:"
  @route_repair_rx ~r/\[route-repair:issue-(\d+):([^\]\s]+)\]|\[route-repair-brake:issue-(\d+)\]/
  @route_brake_rx ~r/\[route-repair-brake:issue-\d+\]/

  @doc """
  The marker a repair of the route guard (`Fleet.Project.RouteGuard.repair/7`) leaves on ticket
  `n`, `[route-repair:issue-<n>:<key>]`: `key` names the route read and the route written, so a
  second identical repair can be told from a first one across restarts. Not an escalation.

      iex> m = Fleet.Forge.Protocol.route_repair_marker(223, "restage:standard/build>brief-review")
      iex> m
      "[route-repair:issue-223:restage:standard/build>brief-review]"
      iex> Fleet.Forge.Protocol.escalation_marker?(m)
      false
  """
  @spec route_repair_marker(integer(), String.t()) :: String.t()
  def route_repair_marker(issue_n, key) when is_integer(issue_n) and is_binary(key),
    do: "#{@route_repair_prefix}issue-#{issue_n}:#{key}]"

  @doc """
  The marker of the route guard's brake `[route-repair-brake:issue-<n>]`: the system refused a
  second identical repair on ticket `n` and handed the ticket to the architect. An escalation.

      iex> m = Fleet.Forge.Protocol.route_brake_marker(223)
      iex> m
      "[route-repair-brake:issue-223]"
      iex> Fleet.Forge.Protocol.escalation_marker?(m)
      true
  """
  @spec route_brake_marker(integer()) :: String.t()
  def route_brake_marker(issue_n) when is_integer(issue_n),
    do: "#{@route_brake_prefix}issue-#{issue_n}]"

  @doc """
  The last mark the route guard left on ticket `n` in `bodies` (thread order): `{:repair, key}`
  for a repair, `:brake` for its brake, nil when it left none. Marks of another ticket are not read.

      iex> alias Fleet.Forge.Protocol
      iex> Protocol.last_route_mark(["x", Protocol.route_repair_marker(7, "k"), "y"], 7)
      {:repair, "k"}
      iex> Protocol.last_route_mark([Protocol.route_repair_marker(7, "k"), Protocol.route_brake_marker(7)], 7)
      :brake
      iex> Protocol.last_route_mark([Protocol.route_repair_marker(8, "k")], 7)
      nil
  """
  @spec last_route_mark([term()], integer()) :: {:repair, String.t()} | :brake | nil
  def last_route_mark(bodies, n) when is_list(bodies) and is_integer(n) do
    marks =
      for body <- bodies,
          is_binary(body),
          match <- Regex.scan(@route_repair_rx, body),
          {^n, mark} <- [route_mark(match)],
          do: mark

    List.last(marks)
  end

  defp route_mark([_, num, key]), do: {String.to_integer(num), {:repair, key}}
  defp route_mark([_, "", "", num]), do: {String.to_integer(num), :brake}

  @merge_blocked_prefix "[merge-blocked-escalation:"
  @merge_blocked_rx Regex.compile!(Regex.escape(@merge_blocked_prefix) <> "pr-\\d+[^\\]]*\\]")
  @publish_brake_rx ~r/\[publish-brake-escalation:pr-\d+\]/

  @doc """
  Format du marqueur d'escalade d'un merge bloque
  `[merge-blocked-escalation:pr-<n>:<classe>[:<episode>]]`. La classe nomme la cause, l'episode
  (optionnel) un conflit par sa base : une escalade d'une autre cause, ou d'un autre conflit de la
  meme PR, a son propre marqueur, donc son propre commentaire.

      iex> m = Fleet.Forge.Protocol.merge_blocked_marker(317, "conflict", "5ddf83bf")
      iex> m
      "[merge-blocked-escalation:pr-317:conflict:5ddf83bf]"
      iex> Fleet.Forge.Protocol.escalation_marker?(m)
      true
      iex> Fleet.Forge.Protocol.merge_blocked_marker(9, "ci_stalled-unclaimed", nil)
      "[merge-blocked-escalation:pr-9:ci_stalled-unclaimed]"
  """
  @spec merge_blocked_marker(integer(), String.t(), String.t() | nil) :: String.t()
  def merge_blocked_marker(pr_number, class, nil) when is_integer(pr_number) and is_binary(class),
    do: "#{@merge_blocked_prefix}pr-#{pr_number}:#{class}]"

  def merge_blocked_marker(pr_number, class, episode)
      when is_integer(pr_number) and is_binary(class) and is_binary(episode),
      do: "#{@merge_blocked_prefix}pr-#{pr_number}:#{class}:#{episode}]"

  @doc """
  Reconnait une escalade n'importe ou dans le corps, sans verifier l'auteur : l'attente d'arbitrage,
  le budget de rework epuise, le merge bloque (avant ou apres sa classe), le frein de publication et
  le frein `result_timeout` et le frein de la garde de route.
  Le marqueur rework-exhausted accepte tout contenu non vide sans ], pas seulement pr-numero.

      iex> Fleet.Forge.Protocol.escalation_marker?("x\\n\\n[merge-blocked-escalation:pr-6]")
      true
      iex> Fleet.Forge.Protocol.escalation_marker?("[publish-brake-escalation:pr-6]")
      true
      iex> Fleet.Forge.Protocol.escalation_marker?("[merge-blocked:pr-6]")
      false
  """
  @spec escalation_marker?(term()) :: boolean()
  def escalation_marker?(body) when is_binary(body),
    do:
      Regex.match?(@await_marker_rx, body) or Regex.match?(@rework_exhausted_rx, body) or
        Regex.match?(@merge_blocked_rx, body) or Regex.match?(@publish_brake_rx, body) or
        Regex.match?(@result_timeout_brake_rx, body) or Regex.match?(@route_brake_rx, body)

  def escalation_marker?(_), do: false

  @doc """
  Whether `body` carries an escalation of the PR stage — a rework budget spent, a merge blocked, the
  publication brake: escalations that only a PR (hence a brief already judged) can raise.

      iex> Fleet.Forge.Protocol.pr_stage_escalation?(Fleet.Forge.Protocol.rework_exhausted_marker(4))
      true
      iex> Fleet.Forge.Protocol.pr_stage_escalation?(Fleet.Forge.Protocol.result_timeout_brake_marker(4, "scoper"))
      false
  """
  @spec pr_stage_escalation?(term()) :: boolean()
  def pr_stage_escalation?(body) when is_binary(body),
    do:
      Regex.match?(@rework_exhausted_rx, body) or Regex.match?(@merge_blocked_rx, body) or
        Regex.match?(@publish_brake_rx, body)

  def pr_stage_escalation?(_), do: false

  # A conflict pass: `[conflict-<stage>:pr-<n>:round-<k>:base-<sha40|unknown>]`. Fields after the
  # base are read past, so a marker that grows stays a pass; a marker this pattern does not read is
  # not counted, and the budget it would have spent is spent no more.
  @conflict_pass_rx ~r/\[conflict-(rework|chief):pr-(\d+):round-(\d+)(?::base-([0-9a-f]{40}|unknown))?(?::[^\]]*)?\]/

  @doc """
  The marker a conflict pass is recorded under, with the base it must integrate. A base that is
  not a full lowercase SHA is recorded `unknown`.

      iex> Fleet.Forge.Protocol.conflict_pass_marker(:rework, 31, 1, String.duplicate("a", 40))
      "[conflict-rework:pr-31:round-1:base-" <> String.duplicate("a", 40) <> "]"
      iex> Fleet.Forge.Protocol.conflict_pass_marker(:chief, 31, 1, "5ddf83bf")
      "[conflict-chief:pr-31:round-1:base-unknown]"
  """
  @spec conflict_pass_marker(:rework | :chief, integer(), pos_integer(), term()) :: String.t()
  def conflict_pass_marker(stage, pr_number, round, base)
      when stage in [:rework, :chief] and is_integer(pr_number) and is_integer(round),
      do: "[conflict-#{stage}:pr-#{pr_number}:round-#{round}:base-#{base_token(base)}]"

  defp base_token(base) when is_binary(base) do
    if base =~ ~r/\A[0-9a-f]{40}\z/, do: base, else: "unknown"
  end

  defp base_token(_base), do: "unknown"

  @doc """
  The conflict passes of PR `pr_number` that `body` records, in order. `base` is the SHA, `:unknown`,
  or `:legacy` for a marker written before passes recorded their base.

      iex> sha = String.duplicate("b", 40)
      iex> Fleet.Forge.Protocol.conflict_passes(Fleet.Forge.Protocol.conflict_pass_marker(:chief, 31, 1, sha), 31)
      [%{stage: :chief, round: 1, base: String.duplicate("b", 40)}]
      iex> Fleet.Forge.Protocol.conflict_passes("[conflict-rework:pr-31:round-2]", 31)
      [%{stage: :rework, round: 2, base: :legacy}]
      iex> Fleet.Forge.Protocol.conflict_passes("[conflict-rework:pr-31:round-1:base-unknown:rearm-1]", 31)
      [%{stage: :rework, round: 1, base: :unknown}]
      iex> Fleet.Forge.Protocol.conflict_passes("[conflict-rework:pr-311:round-1]", 31)
      []
  """
  @spec conflict_passes(term(), integer()) :: [
          %{stage: :rework | :chief, round: pos_integer(), base: String.t() | :unknown | :legacy}
        ]
  def conflict_passes(body, pr_number) when is_binary(body) and is_integer(pr_number) do
    pr = Integer.to_string(pr_number)

    for [_, stage, ^pr, round | base] <- Regex.scan(@conflict_pass_rx, body),
        do: %{stage: pass_stage(stage), round: String.to_integer(round), base: pass_base(base)}
  end

  def conflict_passes(_body, _pr_number), do: []

  defp pass_stage("rework"), do: :rework
  defp pass_stage("chief"), do: :chief

  defp pass_base(["unknown" | _]), do: :unknown
  defp pass_base([<<_::binary-size(40)>> = sha | _]), do: sha
  defp pass_base(_none), do: :legacy

  @doc """
  Role declare par le premier motif step-run, ou nil. Le lecteur doit ensuite resoudre ce role
  et comparer l'auteur : le texte du marqueur ne prouve aucune identite.

      iex> Fleet.Forge.Protocol.step_run_marker_role("fait [step_run:engineer:deadbeef]")
      "engineer"
      iex> Fleet.Forge.Protocol.step_run_marker_role("rien a signaler")
      nil
  """
  @spec step_run_marker_role(term()) :: String.t() | nil
  def step_run_marker_role(body) when is_binary(body) do
    case Regex.run(@step_run_role_rx, body, capture: :all_but_first) do
      [role] when is_binary(role) -> role
      _ -> nil
    end
  end

  def step_run_marker_role(_), do: nil

  @doc false
  # Text recognition only; count_signed_step_runs handles author trust separately.
  @spec step_run_marker?(term()) :: boolean()
  def step_run_marker?(body) when is_binary(body), do: Regex.match?(@step_run_marker_rx, body)
  def step_run_marker?(_), do: false

  @parked_prefix "[lcars-parked]"

  @doc """
  BL-6-30 parked-issue title. An open issue with this prefix represents project closure;
  suffix/body are free. project_open closes all matching markers because concurrent closes
  may leave several; any remaining open marker keeps the project parked.
  Human UI mutation is intentional state mutation. The title predicate alone does not check open state.
  """
  @spec parked_issue_title() :: String.t()
  def parked_issue_title, do: "#{@parked_prefix} projet fermé — la fleet ne dispatche plus ici"

  @doc "Does this issue TITLE carry the parked prefix? (the state test, prefix-only)"
  @spec parked_issue_title?(term()) :: boolean()
  def parked_issue_title?(title) when is_binary(title),
    do: String.starts_with?(title, @parked_prefix)

  def parked_issue_title?(_), do: false

  @merge_marker_rx ~r/\[merge:pr-(\d+)\]/

  @doc """
  Issue-to-PR correlation posted by the seal, also used for deduplication. On the Gitea 1.26.4
  bench of 2026-07-19, deleting a merged head branch rewrote head.ref to refs/pull/N/head,
  so a later feature-branch scan could no longer recover this link.
  Builder accepts any integer; parser accepts decimal digits only. Neither authenticates authors.

      iex> marker = Fleet.Forge.Protocol.merge_marker(6)
      iex> marker
      "[merge:pr-6]"
      iex> Fleet.Forge.Protocol.parse_merge_marker("scellé.\\n\\n" <> marker)
      {:ok, 6}
      iex> Fleet.Forge.Protocol.parse_merge_marker("juste un commentaire")
      :error
  """
  @spec merge_marker(integer()) :: String.t()
  def merge_marker(pr_number) when is_integer(pr_number), do: "[merge:pr-#{pr_number}]"

  @doc """
  Returns the number in the first [merge:pr-digits] match anywhere in a binary, else :error.
  Recognizing a copied marker does not prove a merge occurred.
  """
  @spec parse_merge_marker(term()) :: {:ok, integer()} | :error
  def parse_merge_marker(body) when is_binary(body) do
    case Regex.run(@merge_marker_rx, body) do
      [_, n] -> {:ok, String.to_integer(n)}
      _ -> :error
    end
  end

  def parse_merge_marker(_), do: :error

  # The architect's order to send a PR back to its producer (`pr_rework`), and the rail's record that
  # the rework left. Both are keyed on the PR, the first eight hex digits of the head the order was
  # given on, and the order's round on that head: a head handed back unchanged can be ordered again.
  # They are state, never word: the instruction an order carries is archived in ops
  # (`Fleet.Workflow.ArchReworkInstruction`), and nothing here reads it back from the thread.
  @arch_rework_rx ~r/\[arch-rework:pr-(\d+):([0-9a-f]{8}):(\d+)\]/
  @arch_rework_sent_rx ~r/\[arch-rework-sent:pr-(\d+):([0-9a-f]{8}):(\d+)\]/

  @typedoc "An architect's rework order read back from a PR thread: its head and its round."
  @type arch_rework_order :: %{sha8: String.t(), round: pos_integer()}

  @doc """
  The marker of the architect's rework order `round` on the PR's head `sha8`.

      iex> Fleet.Forge.Protocol.arch_rework_marker(6, "abcdef01", 1)
      "[arch-rework:pr-6:abcdef01:1]"
  """
  @spec arch_rework_marker(integer(), String.t(), pos_integer()) :: String.t()
  def arch_rework_marker(pr, sha8, round)
      when is_integer(pr) and is_binary(sha8) and is_integer(round),
      do: "[arch-rework:pr-#{pr}:#{sha8}:#{round}]"

  @doc """
  The marker the rail posts once the rework of that order is queued.

      iex> Fleet.Forge.Protocol.arch_rework_sent_marker(6, "abcdef01", 1)
      "[arch-rework-sent:pr-6:abcdef01:1]"
  """
  @spec arch_rework_sent_marker(integer(), String.t(), pos_integer()) :: String.t()
  def arch_rework_sent_marker(pr, sha8, round)
      when is_integer(pr) and is_binary(sha8) and is_integer(round),
      do: "[arch-rework-sent:pr-#{pr}:#{sha8}:#{round}]"

  @doc """
  The orders of PR `pr` its thread carries, in thread order, one per marker. A marker says that an
  order was given, not what it says: whether the gesture gave it is ops's to say.

      iex> body = "consigne\\n\\n" <> Fleet.Forge.Protocol.arch_rework_marker(6, "abcdef01", 1)
      iex> Fleet.Forge.Protocol.arch_rework_orders([body], 6)
      [%{sha8: "abcdef01", round: 1}]
  """
  @spec arch_rework_orders([String.t()], integer()) :: [arch_rework_order()]
  def arch_rework_orders(bodies, pr) when is_list(bodies) and is_integer(pr) do
    for body <- bodies,
        is_binary(body),
        [_, ^pr, sha8, round] <- [marker_fields(@arch_rework_rx, body)],
        do: %{sha8: sha8, round: round}
  end

  @doc """
  The orders on head `sha8` of PR `pr` whose rework has not left (no sent marker of their round),
  in thread order. An order given on another head is never pending: once the producer hands a new
  head back, the order is spent, whether its sent marker was posted or not.

      iex> alias Fleet.Forge.Protocol
      iex> one = Protocol.arch_rework_marker(6, "abcdef01", 1)
      iex> two = Protocol.arch_rework_marker(6, "abcdef01", 2)
      iex> sent = Protocol.arch_rework_sent_marker(6, "abcdef01", 1)
      iex> Protocol.arch_rework_pending_orders([one, two, sent], 6, "abcdef01")
      [%{sha8: "abcdef01", round: 2}]
      iex> Protocol.arch_rework_pending_orders([one], 6, "12345678")
      []
  """
  @spec arch_rework_pending_orders([String.t()], integer(), String.t()) :: [arch_rework_order()]
  def arch_rework_pending_orders(bodies, pr, sha8) when is_list(bodies) and is_integer(pr) do
    sent =
      for body <- bodies,
          is_binary(body),
          [_, ^pr, s, round] <- [marker_fields(@arch_rework_sent_rx, body)],
          into: MapSet.new(),
          do: {s, round}

    bodies
    |> arch_rework_orders(pr)
    |> Enum.filter(&(&1.sha8 == sha8 and not MapSet.member?(sent, {&1.sha8, &1.round})))
    |> Enum.uniq()
  end

  @doc """
  The first of `arch_rework_pending_orders/3`, or `:none`.

      iex> alias Fleet.Forge.Protocol
      iex> order = Protocol.arch_rework_marker(6, "abcdef01", 1)
      iex> Protocol.arch_rework_pending([order], 6, "abcdef01")
      {:ok, %{sha8: "abcdef01", round: 1}}
      iex> sent = Protocol.arch_rework_sent_marker(6, "abcdef01", 1)
      iex> Protocol.arch_rework_pending([order, sent], 6, "abcdef01")
      :none
  """
  @spec arch_rework_pending([String.t()], integer(), String.t()) ::
          {:ok, arch_rework_order()} | :none
  def arch_rework_pending(bodies, pr, sha8) when is_list(bodies) and is_integer(pr) do
    case arch_rework_pending_orders(bodies, pr, sha8) do
      [order | _] -> {:ok, order}
      [] -> :none
    end
  end

  @doc """
  The round of the next order on head `sha8` of PR `pr`: one past the highest marker on that head.

      iex> Fleet.Forge.Protocol.arch_rework_next_round(["[arch-rework:pr-6:abcdef01:1]"], 6, "abcdef01")
      2
      iex> Fleet.Forge.Protocol.arch_rework_next_round([], 6, "abcdef01")
      1
  """
  @spec arch_rework_next_round([String.t()], integer(), String.t()) :: pos_integer()
  def arch_rework_next_round(bodies, pr, sha8) when is_list(bodies) and is_integer(pr) do
    Enum.reduce(bodies, 1, fn body, next ->
      case is_binary(body) && marker_fields(@arch_rework_rx, body) do
        [_, ^pr, ^sha8, round] when round >= next -> round + 1
        _ -> next
      end
    end)
  end

  defp marker_fields(rx, body) do
    case Regex.run(rx, body) do
      [all, pr, sha8, round] -> [all, String.to_integer(pr), sha8, String.to_integer(round)]
      _ -> nil
    end
  end

  @result_block_rx ~r/```result\n(.*?)\n```/s
  @result_fence_limit 8192

  @doc """
  Encodes a nonempty map with Jason.encode!, fencing JSON up to 8192 bytes and otherwise
  returning a size note without truncated JSON. Empty maps/non-maps return ""; encoding may raise.
  The body separator is included. Round-trip equality requires JSON-compatible string-key data;
  atom keys, for example, decode as strings.

  The builder has test callers only: StepRunBuild retains eng_summary rather than structured
  pod outputs. The parser is used by get_predecessor_result; the next judge's brief falls back
  to branch code when absent. A card's documentary outputs field does not wire up this block.
  """
  @spec result_block(map() | nil) :: String.t()
  def result_block(outputs) when is_map(outputs) and map_size(outputs) > 0 do
    json = Jason.encode!(outputs)

    if byte_size(json) <= @result_fence_limit do
      "\n\n```result\n#{json}\n```"
    else
      "\n\n_(result #{byte_size(json)} o — trop volumineux pour le comment ; livrable complet sur la branche système)_"
    end
  end

  def result_block(_), do: ""

  @doc false
  # First matching LF-delimited result fence, without line anchors or a parser size limit.
  # Invalid/non-map JSON returns nil without trying later fences in that body.
  # get_predecessor_result reverses server comment order to choose the last usable comment.
  @spec parse_result_block(binary()) :: {:ok, map()} | nil
  def parse_result_block(body) when is_binary(body) do
    case Regex.run(@result_block_rx, body) do
      [_, json] ->
        case Jason.decode(json) do
          {:ok, map} when is_map(map) -> {:ok, map}
          _ -> nil
        end

      _ ->
        nil
    end
  end

  def parse_result_block(_), do: nil

  @doc false
  # Exact user.login comparison with a nonempty binary bot login, not cryptographic validation.
  # Missing keys yield false; a malformed non-map user can raise during nested access.
  @spec system_authored?(term(), term()) :: boolean()
  def system_authored?(object, bot_login)
      when is_map(object) and is_binary(bot_login) and bot_login != "" do
    get_in(object, ["user", "login"]) == bot_login
  end

  def system_authored?(_object, _bot), do: false

  # Every machine marker the runtime re-reads from a comment or a body: a bracketed `[word:…]` — any
  # content up to the closing bracket, spaces included, as the runtime's own readers take it —, the
  # parked title, an HTML comment, a step's result fence; and the body pointers, `Lot: … @ <sha>`
  # and the supersedes line.
  @marker_rx ~r/\[[a-z][a-z0-9_-]*:[^\]\n]*\]|\[lcars-parked\]|<!--|```result/

  @doc """
  The first protocol marker `body` carries, or nil: a bracketed `[word:…]` (`[merge:pr-6]`,
  `[step_run:engineer:…]`, `[publish-fail:…]`… — whatever follows the colon, spaces included), the
  parked title (`[lcars-parked]`), the start of an HTML comment (`<!-- lcars-op…`,
  `<!-- lcars:org-mandate…`), a step's result fence (```` ```result ````, read back by
  `Fleet.Forge.Client.get_predecessor_result/3`), a lot pointer (`parse_lot_pointer/1`) or a
  supersedes line (`parse_supersedes/1`). A text written under the system identity on a human's or
  an agent's behalf must carry none: the runtime would read it as its own. A bracket with no
  lowercase word and colon (`[Note]`, `[voir #3](x)`) is a word, not a marker.

      iex> Fleet.Forge.Protocol.marker_in("ok [merge:pr-6]")
      "[merge:pr-6]"
      iex> Fleet.Forge.Protocol.marker_in("[step_run:scoper:await:escalate user]")
      "[step_run:scoper:await:escalate user]"
      iex> Fleet.Forge.Protocol.marker_in("[voir #3](x), [Note: lu]")
      nil
      iex> Fleet.Forge.Protocol.marker_in("a ```result fence")
      "```result"
  """
  @spec marker_in(String.t()) :: String.t() | nil
  def marker_in(body) when is_binary(body) do
    Enum.find_value([@marker_rx, @lot_pointer_re, @supersedes_rx], fn rx ->
      case Regex.run(rx, body) do
        [found | _] when is_binary(found) -> found
        _ -> nil
      end
    end)
  end

  @doc """
  The first BODY pointer `text` carries — a lot pointer (`parse_lot_pointer/1`) or a supersedes
  line (`parse_supersedes/1`), both read from any ticket body whoever wrote it — or nil. A brief an
  agent wrote must carry none: the dispatcher would read it as a real lot or a real replacement.
  """
  @spec body_pointer_in(String.t() | nil) :: String.t() | nil
  def body_pointer_in(text) when is_binary(text) do
    Enum.find_value([@lot_pointer_re, @supersedes_rx], fn rx ->
      case Regex.run(rx, text) do
        [found | _] when is_binary(found) -> found
        _ -> nil
      end
    end)
  end

  def body_pointer_in(_text), do: nil
end
