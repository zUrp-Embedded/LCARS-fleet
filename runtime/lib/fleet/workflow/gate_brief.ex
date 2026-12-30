defmodule Fleet.Workflow.GateBrief do
  @moduledoc """
  Renders judge context through catalogue gate-brief templates (F-23), read at each build.
  Mounted-brief instructions remain a French literal here; framing otherwise lives in templates.
  Blockquotes distinguish supplied context typographically, without guaranteeing model obedience
  or preventing prompt injection. This renderer neither validates a verdict nor mounts a file.
  """

  alias Fleet.Workflow.BriefTemplate
  alias Fleet.Workflow.ContractFloor

  # Shared vocabulary for a template's `{{decisions}}`; what each decision does is the contract
  # floor's to say, not the template's.
  @decisions Fleet.Workflow.GateDecision.decisions()

  @doc """
  Requires atom keys step and workflow_map_id; other fields default to deliverable subject,
  empty outputs and absent gate/request/repo. Only subject == :brief selects the brief template;
  repo (owner/name) selects the project's catalogue for every template rendered. The runtime's
  contract floor (`ContractFloor.judge/1`) follows the template: `judge_kind: :juror` for a PR
  judge, a step judge otherwise, a brief judge for subject :brief. `probe_section` is the rendered
  probe method for a judge whose profile grants the tool, empty otherwise. `producer_note_section`
  (a PR juror's, `Fleet.Pilot.ProducerNote`) follows the template, before the contract floor, so
  a project catalogue's own template cannot drop it; empty otherwise. `criteria_section` (the
  brief judge's, `Fleet.Pilot.BriefReviewCriteria`) follows the template the same way, for subject
  :brief only: a deliverable's judge never carries it, whatever its caller passes.
  `resolution_section` (a PR juror's reduced mandate, `Fleet.Pilot.JurorResolution`) follows the
  template for a deliverable only, before the producer's note; empty otherwise.
  `brief_verdict_section` (a PR juror's: the brief judge's verdict and how it weighs against the
  criteria, `Fleet.Pilot.BriefBuilder`) follows the template for a deliverable only, after the
  reduced mandate and before the producer's note — whose setting aside of a correction it lets the
  juror read; empty otherwise.
  `arbitration_section` (the architect's arbitrations on the ticket, `Fleet.Workflow.Arbitration`)
  follows the brief judge's verdict for a deliverable only, before the producer's note: an
  arbitration amends the criteria the judge reads above it. The brief's judge never carries it.
  For brief outputs, a binary brief_mount takes precedence over inline brief, otherwise outputs
  are rendered as JSON/inspect in a blockquote. Mount names and rendered values are not sanitized.
  Encoding errors returned by Jason fall back to inspect; template/read errors propagate.
  """
  @spec build(map()) :: String.t()
  def build(%{step: step, workflow_map_id: pid} = ctx) do
    subject = Map.get(ctx, :subject, :deliverable)
    outputs = Map.get(ctx, :outputs, %{})
    repo = Map.get(ctx, :repo)

    BriefTemplate.render(
      template_name(subject),
      %{
        "pipeline" => inspect(pid),
        "step" => step,
        "gate_type" => gate_type(Map.get(ctx, :gate)),
        "request_section" => request_section(Map.get(ctx, :request), repo),
        "subject_body" => subject_body(subject, outputs),
        "gate_rules" => render_json(Map.get(ctx, :gate)),
        "decisions" => Enum.join(@decisions, " | "),
        "probe_section" => Map.get(ctx, :probe_section, "")
      },
      repo: repo
    ) <>
      criteria_section(subject, ctx) <>
      resolution_section(subject, ctx) <>
      brief_verdict_section(subject, ctx) <>
      arbitration_section(subject, ctx) <>
      Map.get(ctx, :producer_note_section, "") <>
      ContractFloor.judge(judge_kind(subject, Map.get(ctx, :judge_kind)))
  end

  # The criteria the PR juror will judge against reach the brief's judge only.
  defp criteria_section(:brief, ctx), do: Map.get(ctx, :criteria_section, "")
  defp criteria_section(_deliverable, _ctx), do: ""

  # A PR juror's reduced mandate (`Fleet.Pilot.JurorResolution`) is about a deliverable, never a brief.
  defp resolution_section(:brief, _ctx), do: ""
  defp resolution_section(_deliverable, ctx), do: Map.get(ctx, :resolution_section, "")

  # The brief judge's verdict amends a deliverable's criteria; the brief's own judge never carries it.
  defp brief_verdict_section(:brief, _ctx), do: ""
  defp brief_verdict_section(_deliverable, ctx), do: Map.get(ctx, :brief_verdict_section, "")

  # The architect's arbitration answers a judge of the deliverable; at the brief, the brief answers.
  defp arbitration_section(:brief, _ctx), do: ""
  defp arbitration_section(_deliverable, ctx), do: Map.get(ctx, :arbitration_section, "")

  # The brief's judge is a brief judge whatever it is told; a deliverable's is a step judge unless
  # its caller dispatched it on a PR.
  defp judge_kind(:brief, _kind), do: :brief_judge
  defp judge_kind(_deliverable, :juror), do: :juror
  defp judge_kind(_deliverable, _kind), do: :step_judge

  defp template_name(:brief), do: "gate-brief-brief"
  defp template_name(_deliverable), do: "gate-brief-deliverable"

  # transport_brief_v2: BriefBuilder supplies the mount name; this branch emits no SHA citation.
  defp subject_body(:brief, %{"brief_mount" => file}) when is_binary(file) do
    "Ce que tu juges est le fichier `~/issues/#{file}`, monté en lecture seule dans ton pod : le " <>
      "brief d'auteur figé pour toi, adressé par contenu. Lis-le entièrement, puis évalue-le — est-il " <>
      "exécutable sans nouvelle question, et ce qu'il affirme est-il vrai contre la source ? Ne " <>
      "l'exécute pas : tu juges le brief, pas la tâche."
  end

  # Inline brief stays readable Markdown rather than a JSON-escaped string.
  defp subject_body(:brief, %{"brief" => brief}) when is_binary(brief), do: blockquote(brief)
  defp subject_body(:brief, outputs), do: blockquote(render_json(outputs))
  defp subject_body(_deliverable, outputs), do: render_json(outputs)

  defp gate_type(%{"type" => t}), do: t
  defp gate_type(_), do: "—"

  # Template frames the quoted request as material to judge.
  defp request_section(req, repo) when is_binary(req) and req != "" do
    BriefTemplate.render(
      "gate-brief-request-section",
      %{"request_quoted" => blockquote_tail(req)},
      repo: repo
    )
  end

  defp request_section(_, _repo), do: ""

  # Template owns the leading quote marker.
  defp blockquote_tail(text), do: String.replace(text, "\n", "\n> ")
  defp blockquote(text), do: "> " <> blockquote_tail(text)

  # Readable JSON with defensive fallback.
  defp render_json(nil), do: "(none)"

  defp render_json(term) do
    case Jason.encode(term, pretty: true) do
      {:ok, json} -> json
      {:error, _} -> inspect(term, pretty: true)
    end
  end
end
