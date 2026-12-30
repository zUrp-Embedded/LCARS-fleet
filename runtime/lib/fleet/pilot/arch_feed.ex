defmodule Fleet.Pilot.ArchFeed do
  @moduledoc """
  Lossy per-project activity feed for step milestones. Route event repo through
  Project.Architect.pod_id_for and append via PodFeed to the architect's fleet.feed.
  Events without repo or resolvable pod_dir lose their line. A delivered step.unlocked, a
  workshop deposit and a code face entering the frozen state (`code_face.frozen`, emitted once
  per episode by `Project.WorktreeSync`) also attempt notify_pod, even if append did not
  succeed; other events only append — among them a review PR the poller found without assignee
  and assigned to its human (`pr.reassigned`, `Poller.ReviewVisibility`).

  Titles are read synchronously from the forge at render time, best effort, without
  a cache. The feed is not replayed as state. Formatting adds no explicit repo field,
  but embedded titles/pod ids are not redacted. PodFeed owns stamping and bounds.

  Options: subscribe (true), pod_info (Spawner.pod_info), notify (Spawner.notify_pod)
  and forge (Forge.Client). Title lookup catches failures; other injected callbacks
  can still raise. Started with the step rail because its vocabulary is Pilot's.
  """

  use GenServer
  require Logger

  alias Fleet.EventRouter.Bus
  alias Fleet.Pilot.PodFeed
  alias Fleet.Project.Architect, as: ProjectArchitect

  # Unlock milestones describe progress; other watched events add execution/failure context.
  @watched [
    :"step.unlocked",
    :"deliverable.published",
    :"work_item.completed",
    :"pod.spawned",
    :"pod.completed",
    :"pod.failed",
    :"spawn.failed",
    :"workshop.deposited",
    :"code_face.frozen",
    :"code_face.thawed",
    :"pr.reassigned"
  ]

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(opts) do
    if Keyword.get(opts, :subscribe, true), do: :ok = Bus.subscribe()

    {:ok,
     %{
       pod_info: Keyword.get(opts, :pod_info, &Fleet.Spawner.pod_info/1),
       notify: Keyword.get(opts, :notify, &Fleet.Spawner.notify_pod/2),
       forge: Keyword.get(opts, :forge, Fleet.Forge.Client)
     }}
  end

  @impl true
  def handle_info(%Fleet.Event{type: type, payload: payload}, state) when type in @watched do
    case payload["repo"] || payload[:repo] do
      repo when is_binary(repo) and repo != "" ->
        pod_id = ProjectArchitect.pod_id_for(repo)
        line = render_line(type, annotate_title(payload, repo, state))
        _ = append(pod_id, line, state)

        if wakes?(type, payload), do: _ = state.notify.(pod_id, "info : " <> line)

      _ ->
        :ok
    end

    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # A delivery, a closed exploration and a deposit wake the architect; the rest only lands in its
  # journal.
  defp wakes?(:"step.unlocked", %{"milestone" => "delivered"}), do: true
  defp wakes?(:"step.unlocked", %{"milestone" => "explored"}), do: true
  defp wakes?(:"workshop.deposited", _payload), do: true
  # Emitted only on entering the state, never per tick: the architect is told once, and tells its
  # human, who alone can clean the face. Its exit lands in the journal only.
  defp wakes?(:"code_face.frozen", _payload), do: true
  defp wakes?(_type, _payload), do: false

  defp render_line(:"step.unlocked", %{"milestone" => "delivered"} = p),
    do: "brique ##{p["number"]}#{title_part(p)} LIVRÉE — mergée, scellée, verrou levé"

  defp render_line(:"step.unlocked", %{"milestone" => "verdict"} = p),
    do: "verdict rendu par #{p["role"]}#{ctx(p)}"

  defp render_line(:"step.unlocked", %{"milestone" => "rework"} = p),
    do: "retour au producteur (rework)#{ctx(p)}"

  defp render_line(:"step.unlocked", %{"milestone" => "handoff"} = p),
    do: "livraison remise aux juges#{ctx(p)}"

  defp render_line(:"step.unlocked", %{"milestone" => "explored"} = p),
    do: "exploration ##{p["number"]}#{title_part(p)} CLOSE — branche conservée, sans PR ni merge"

  defp render_line(:"step.unlocked", p),
    do: "étape franchie par #{p["role"] || "?"}#{ctx(p)}"

  defp render_line(:"deliverable.published", %{"pr" => nil} = p),
    do: "livrable poussé sur sa branche#{ctx(p)} — exploration, sans PR"

  defp render_line(:"deliverable.published", p),
    do: "livrable poussé#{ctx(p)} — PR en route"

  defp render_line(:"work_item.completed", p),
    do: "work-item terminé#{ctx(p)}"

  defp render_line(:"pod.spawned", p),
    do: "#{p["role"] || "?"} parti#{ctx(p)}"

  defp render_line(:"pod.completed", p),
    do: "pod #{p["pod_id"] || p[:pod_id] || "?"} a fini son run#{ctx(p)}"

  defp render_line(:"pod.failed", p),
    do: "⚠ pod #{p["pod_id"] || p[:pod_id] || "?"} en ÉCHEC#{ctx(p)}"

  defp render_line(:"spawn.failed", p),
    do: "⚠ spawn en ÉCHEC#{ctx(p)}"

  # The same line for both doors; only the origin differs. Every field was bounded by its producer
  # (`Project.WorkshopDeposits`); the path is cut again here, it is the one free text.
  defp render_line(:"workshop.deposited", p) do
    by = if is_binary(p["by"]), do: " par #{p["by"]}", else: ""

    origin =
      case p["via"] do
        "deck" -> "déposé#{by} depuis le deck"
        via when is_binary(via) -> "envoyé#{by} depuis le projet #{via}"
        _ -> "déposé"
      end

    "dépôt dans ta ready room : #{deposit_path(p["path"])} — #{origin}"
  end

  # The code face (`Project.WorktreeSync`): its alignment refused, the fleet waits and says so. The
  # porcelain entries are free text from the human's tree: cut like a deposit's path.
  defp render_line(:"code_face.frozen", p) do
    "⚠ face code #{face(p["face"])} FIGÉE — alignement refusé, #{frozen_cause(p)}" <>
      "#{behind_part(p["behind"])}. La fleet n'y touche pas (ni reset, ni stash, ni clean) : " <>
      "qu'elle soit nettoyée, avec ton humain, et le tick suivant l'aligne. D'ici là, ce qui " <>
      "lit la face (la référence des pods de l'atelier, .lcars.json) lit une version périmée"
  end

  # The poller found a review PR outside its listing, without assignee, and gave it its human.
  defp render_line(:"pr.reassigned", p),
    do:
      "PR ##{p["pr"]} de la brique ##{p["number"]}#{title_part(p)} hors de la vue du poller " <>
        "(aucun assigné) — assignée à #{p["human"] || "?"}, ses juges repartent à la passe suivante"

  defp render_line(:"code_face.thawed", p),
    do: "face code #{face(p["face"])} de nouveau alignée sur la forge"

  defp frozen_cause(%{"cause" => "dirty", "dirty" => entries} = p) when is_list(entries) do
    shown = entries |> Enum.filter(&is_binary/1) |> Enum.map_join(", ", &deposit_path/1)

    more =
      case p["dirty_count"] do
        n when is_integer(n) and n > length(entries) -> ", … (#{n} en tout)"
        _ -> ""
      end

    "modifications non commitées : #{shown}#{more}"
  end

  defp frozen_cause(%{"cause" => "status_unreadable"}),
    do: "statut git illisible (refus plutôt qu'un reset sur un état inconnu)"

  defp frozen_cause(_), do: "cause inconnue"

  # The face is the engine's own path, never cut: only what could break the line is dropped.
  defp face(dir) when is_binary(dir), do: String.replace(dir, ~r/[[:cntrl:]]/u, "")
  defp face(_), do: "?"

  defp behind_part(n) when is_integer(n), do: " ; #{n} commit(s) de retard sur la forge"
  defp behind_part(_), do: ""

  defp deposit_path(path) when is_binary(path) do
    clean = String.replace(path, ~r/[[:cntrl:]]/u, "")
    if String.length(clean) > 160, do: String.slice(clean, 0, 160) <> "…", else: clean
  end

  defp deposit_path(_), do: "?"

  # Payload producers use different issue-number keys; include title when available.
  defp ctx(p) when is_map(p) do
    case ctx_number(p) do
      nil -> ""
      issue -> " (##{issue}#{title_part(p)})"
    end
  end

  defp ctx(_), do: ""

  defp ctx_number(p) when is_map(p),
    do: p["issue"] || p[:issue] || p["number"] || p[:number] || p["issue_id"] || p[:issue_id]

  defp ctx_number(_), do: nil

  defp title_part(%{"_title" => t}) when is_binary(t) and t != "", do: " « #{t} »"
  defp title_part(_), do: ""

  # Accept integer/digit-string issue numbers; failed lookup leaves the original payload.
  defp annotate_title(payload, repo, state) do
    with n when is_integer(n) <- normalize_number(ctx_number(payload)),
         {:ok, %{"title" => t}} when is_binary(t) and t != "" <-
           state.forge.get_issue(repo, n, []) do
      Map.put(payload, "_title", t)
    else
      _ -> payload
    end
  rescue
    _ -> payload
  catch
    _, _ -> payload
  end

  defp normalize_number(n) when is_integer(n), do: n

  defp normalize_number(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp normalize_number(_), do: nil

  # -- Feed file: the FORMAT belongs to `PodFeed`; the RAIL belongs here. --

  defp append(pod_id, line, state) do
    with {:ok, %{pod_dir: pod_dir}} when is_binary(pod_dir) <- state.pod_info.(pod_id),
         {:error, reason} <- PodFeed.append(pod_dir, line) do
      Logger.warning(
        "ArchFeed: feed write failed (#{inspect(reason)}) — line dropped (lossy by doctrine)"
      )
    else
      # A successful append or missing pod location needs no warning here.
      _ -> :ok
    end
  end
end
