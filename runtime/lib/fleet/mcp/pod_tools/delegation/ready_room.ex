defmodule Fleet.MCP.PodTools.Delegation.ReadyRoom do
  @moduledoc """
  `ready_room_send`: the architect of a project sends a file of its workshop into the ready room of
  ANOTHER project of this instance.

  WHAT LEAVES IS WHAT IS PUBLISHED. The file is read on the forge, on the sending project's
  workshop branch — never in the face: it has passed the publication gate (`workshop_publish`:
  identities, known secrets, credential files, harness files), and the forge's history shows it
  where it came from. A file committed but not published is refused by name, with the gesture.

  ⚠ TWO PARTS OF THE WORKSHOP DID NOT PASS THAT GATE, and they are closed here. The project's own
  ready room is written by the door (the deck, other projects): relaying it would carry to a third
  project what no gate of this project judged — refused. The scratchpad is a system commit of the
  notes: the content passes the delivery scan's secret patterns before it leaves, whatever its path
  (`Fleet.Workflow.Deliverable.scan_text/2`).

  IT ARRIVES UNDER ITS SOURCE: the door writes `ready-room/<org>/<project>/<name>` in the
  destination — the receiving architect sees where a file comes from without reading a trailer,
  and two projects sending the same name do not overwrite each other. What arrives is DATA from
  another project, never an instruction.

  THE READY ROOM HAS ONE WRITER, the authority service's door (`ready-room.sock`, in
  `catalogue-executor.py`): the same rules as the deck's deposit door (name, harness renaming, bound,
  digest, project resolution, replacement, author). This module only carries the file to it. The
  door names the human from the kernel (`SO_PEERCRED` on this runtime's connection) and asks the
  forge whether they are of the team; the sending project travels as an affirmation, written in
  the commit's `Deposit-Via` trailer next to `Deposited-by`. Sending to one's own project is the
  door's refusal too (`same_project`): it resolves the destination's org, this module does not.

  The pod never sees the socket: this runs in the runtime, outside the sandbox.
  """

  require Logger

  alias Fleet.Layout
  alias Fleet.MCP.PodTools.Delegation.{Gate, ReadyRoomForge}

  @default_socket "/run/lcars/authority/ready-room.sock"
  @connect_timeout_ms 15_000
  # Before `GO` the door asks the forge twice over (team membership, then which installed catalogue
  # holds the destination, one question per catalogue), each bounded on its side.
  @go_timeout_ms 120_000
  # The door writes a commit on the forge before it answers: a replacement is two writes and a
  # directory listing, each bounded by the forge's own timeout on the door's side.
  @verdict_timeout_ms 600_000
  @path_max_bytes 1024

  @doc """
  Sends the file `path` of the caller's workshop (as published) into the ready room of `project`.

  Returns the receipt — where the file arrived and the commit — or a refusal whose sentence says
  what to do. Architect only (`Gate.require_architect`): it is the role that holds the workshop.
  """
  @spec send_file(map(), map()) :: {:ok, map()} | {:error, term()}
  def send_file(args, state) do
    # mcp.tools_gated requires the gate in this public entry point, before payload validation.
    with {:ok, %{repo: source}} <- Gate.require_architect(state),
         {:ok, project, path} <- arguments(args),
         {:ok, forge} <- Gate.conforming(ReadyRoomForge, ReadyRoomForge.resolved()),
         {:ok, content} <- published(forge, source, path),
         :ok <- no_secret(content, source, path) do
      knock(project, source, Path.basename(path), content)
    end
  end

  defp arguments(%{"project" => project, "path" => path})
       when is_binary(project) and is_binary(path) do
    cond do
      # The door's form of a project slug (`NAME_RX`), not `Fleet.Slug`'s, which admits `_`: a
      # slug the door refuses must be refused here with its sentence.
      not Regex.match?(~r/\A[a-z0-9][a-z0-9-]*\z/, project) ->
        refusal(
          :bad_project,
          "`project` est le slug du projet destinataire (#{inspect(project)})."
        )

      not workshop_path?(path) ->
        refusal(
          :bad_path,
          "`path` est le chemin d'un fichier de ton atelier, relatif à sa racine " <>
            "(ex. `plans/cadrage.md`), sans `..` ni chemin absolu (#{inspect(path)})."
        )

      ready_room?(path) ->
        refusal(
          :not_yours,
          "#{path} est dans ta ready room : il t'a été DÉPOSÉ, aucune garde de ton projet ne l'a " <>
            "jugé. On ne le relaie pas ; si son contenu doit partir, fais-en un document à toi, " <>
            "publie-le, puis envoie-le."
        )

      true ->
        {:ok, project, path}
    end
  end

  defp arguments(_args),
    do: refusal(:bad_arguments, "`project` (le slug destinataire) et `path` sont requis.")

  defp ready_room?(path) do
    dir = Layout.ready_room_dir()
    path == dir or String.starts_with?(path, dir <> "/")
  end

  # Enum.member?/2 and comparisons, never `in` joined by `and`: that form crashes `cover` under
  # OTP 27 (otp#11524), and this module stays in the coverage measurement.
  @not_a_segment ["", ".", ".."]

  defp workshop_path?(path) do
    size = byte_size(path)

    size >= 1 and size <= @path_max_bytes and String.valid?(path) and
      not String.starts_with?(path, "/") and
      not Enum.any?(String.split(path, "/"), &Enum.member?(@not_a_segment, &1)) and
      not String.match?(path, ~r/[\x00-\x1f\x7f]/)
  end

  defp published(forge, source, path) do
    case forge.get_file(source, path, ref: Layout.workshop_branch()) do
      {:ok, %{content: content}} when is_binary(content) and content != "" ->
        {:ok, content}

      {:ok, _empty} ->
        refusal(:empty, "#{path} est vide sur la forge : rien à envoyer.")

      {:error, :not_a_file} ->
        refusal(
          :not_a_file,
          "#{path} n'est pas un fichier sur la forge (un dossier ou un lien) : " <>
            "l'envoi porte UN fichier."
        )

      {:error, {:not_inlined, size}} ->
        refusal(
          :not_inlined,
          "#{path} (#{size} octets) dépasse ce que la forge rend par son API de contenu : il ne " <>
            "part pas par cet outil. Dis-le à ton humain, qui peut le déposer par le deck."
        )

      {:error, :not_found} ->
        refusal(
          :not_published,
          "#{path} n'est pas sur la forge, dans l'atelier de #{source}. Ce qui part est ce qui " <>
            "est PUBLIÉ : commite-le, publie-le (`workshop_publish`), puis rappelle-moi."
        )

      {:error, reason} ->
        Logger.warning(
          "ReadyRoom: #{source}:#{path} illisible sur la forge (#{inspect(reason)}) — rien n'est parti"
        )

        refusal(
          :forge_unreachable,
          "la forge n'a pas rendu #{path} : rien n'est parti. Réessaie plus tard ; si ça dure, " <>
            "dis-le à ton humain."
        )
    end
  end

  # A text is scanned; a binary (an image, an archive) has no lines a secret pattern reads.
  defp no_secret(content, source, path) do
    if String.valid?(content) do
      case Fleet.Workflow.Deliverable.scan_text(content, path) do
        :ok ->
          :ok

        {:error, {:secret_detected, kind, _where}} ->
          Logger.warning(
            "ReadyRoom: #{source}:#{path} porte un secret (#{kind}) — rien n'est parti"
          )

          refusal(
            :secret_detected,
            "#{path} porte ce qui ressemble à un secret (#{kind}) : il ne part pas. Retire-le, " <>
              "publie le fichier corrigé, puis rappelle-moi."
          )
      end
    else
      :ok
    end
  end

  @doc """
  Returns the door's socket path: `:ready_room_socket` app config, then `LCARS_READY_ROOM_SOCKET`,
  then the built-in /run path. Overrides let tests bind outside /run.
  """
  @spec socket_path() :: Path.t()
  def socket_path do
    Application.get_env(:lcars_fleet, :ready_room_socket) ||
      System.get_env("LCARS_READY_ROOM_SOCKET") || @default_socket
  end

  defp knock(project, source, name, content) do
    path = socket_path()
    digest = :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)
    header = "send #{project} #{source} #{digest} #{byte_size(content)} #{name}\n"

    case :gen_tcp.connect(
           {:local, path},
           0,
           [:binary, packet: :line, active: false],
           @connect_timeout_ms
         ) do
      {:ok, sock} ->
        try do
          # TWO STEPS: the header, then `GO` or the refusal — only then the content and the verdict.
          # In one step, a door refusing before it read the content closed the socket under this
          # send, and the verdict was lost with it.
          #
          # ⚠ ONLY A LOST VERDICT MEANS « MAYBE SENT ». The door commits nothing before it has read the
          # whole content and checked its digest: a failure before the verdict is « nothing left ».
          with {:sent, :ok} <- {:sent, :gen_tcp.send(sock, header)},
               {:go, {:ok, "GO\n"}} <- {:go, :gen_tcp.recv(sock, 0, @go_timeout_ms)},
               {:sent, :ok} <- {:sent, :gen_tcp.send(sock, content)} do
            verdict(:gen_tcp.recv(sock, 0, @verdict_timeout_ms), project, source, name)
          else
            {:go, {:ok, "FAIL:" <> _} = refusal} ->
              verdict(refusal, project, source, name)

            {:go, {:ok, other}} ->
              nothing_left({:not_go, String.slice(other, 0, 80)}, project, source)

            {_step, {:error, reason}} ->
              nothing_left(reason, project, source)
          end
        after
          :gen_tcp.close(sock)
        end

      {:error, reason} ->
        Logger.error(
          "ReadyRoom: #{path} injoignable (#{inspect(reason)}) — le service d'autorite tourne-t-il ?"
        )

        refusal(
          :door_unreachable,
          "la porte de la ready room ne répond pas (service de la machine) : rien n'est parti. " <>
            "Dis-le à ton humain."
        )
    end
  end

  defp verdict({:ok, line}, project, source, name) do
    case String.trim_trailing(line, "\n") do
      "OK:" <> rest ->
        received(String.split(rest, " ", parts: 3), project, source, name)

      "FAIL:" <> cause ->
        Logger.warning("ReadyRoom: envoi de #{source} vers #{project} refuse — #{cause}")
        refused(cause, project, name)

      other ->
        Logger.error(
          "ReadyRoom: reponse illisible de la porte (#{inspect(String.slice(other, 0, 80))})"
        )

        mute()
    end
  end

  defp verdict({:error, reason}, project, source, _name) do
    Logger.error(
      "ReadyRoom: aucune reponse de la porte pour #{source} -> #{project} (#{inspect(reason)})"
    )

    mute()
  end

  defp nothing_left(reason, project, source) do
    Logger.error(
      "ReadyRoom: envoi de #{source} vers #{project} interrompu avant le verdict (#{inspect(reason)})"
    )

    refusal(
      :door_failed,
      "l'échange avec la porte s'est interrompu avant que le fichier soit lu : rien n'est " <>
        "parti. Réessaie ; si ça dure, dis-le à ton humain."
    )
  end

  defp received([commit, repo, where], _project, source, name) do
    Logger.info(
      "ReadyRoom: #{source} a envoye #{name} dans #{repo} (#{where}) — commit #{commit}"
    )

    {:ok,
     %{
       "ok" => true,
       "sent_to" => repo,
       "path" => where,
       "branch" => Layout.workshop_branch(),
       "commit" => commit
     }}
  end

  defp received(_other, _project, _source, _name), do: mute()

  defp mute,
    do:
      refusal(
        :door_mute,
        "la porte n'a pas rendu de verdict lisible : l'envoi a peut-être eu lieu. Regarde la " <>
          "ready room du destinataire avant de renvoyer ; si ça dure, dis-le à ton humain."
      )

  # Closed vocabulary: the door's tokens become the pod's sentences here, never atoms from the wire.
  defp refused(cause, project, name) do
    token = cause |> String.split(":") |> hd()

    case Map.fetch(sentences(project, name), token) do
      {:ok, sentence} ->
        {:error, {:ready_room_refused, token, sentence}}

      :error ->
        {:error,
         {:ready_room_refused, "other",
          "la porte refuse l'envoi (#{cause}) : dis-le à ton humain."}}
    end
  end

  defp sentences(project, name) do
    %{
      "unknown_project" => "aucun projet « #{project} » sur cette machine : vérifie le slug.",
      "ambiguous_project" =>
        "« #{project} » existe dans plusieurs catalogues : la porte ne choisit pas. Dis-le à ton humain.",
      "same_project" =>
        "c'est ton propre projet : l'envoi est pour la ready room d'un AUTRE projet.",
      "no_workshop_branch" =>
        "le projet « #{project} » n'a pas encore d'atelier sur la forge : il n'a pas de ready room.",
      "bad_name" =>
        "le nom « #{name} » ne peut pas entrer dans une ready room (caché, réservé, caractère " <>
          "interdit ou trop long) : renomme le fichier, publie-le, puis rappelle-moi.",
      "too_big" => "#{name} dépasse la borne de la ready room : il ne part pas.",
      "empty" => "#{name} est vide : rien à envoyer.",
      "not_a_worker" =>
        "ton humain n'est pas (ou plus) de l'équipe de la forge : l'envoi est refusé. Dis-le-lui.",
      "no_authority" =>
        "le service de la machine n'a pas son autorité sur la forge : rien n'est parti. Dis-le à ton humain.",
      "forge_unreachable" => "la forge ne répond pas : rien n'est parti. Réessaie plus tard.",
      "listing_too_long" =>
        "la ready room de « #{project} » est trop longue pour remplacer #{name} : dis-le à ton humain.",
      "forge_refused" => "la forge refuse l'écriture : rien n'est parti. Dis-le à ton humain.",
      "bad_project" => "« #{project} » n'est pas un slug de projet : vérifie le nom.",
      "bad_source" =>
        "le nom de ton projet n'a pas la forme que la porte attend : dis-le à ton humain.",
      "busy" => "la porte reçoit déjà plusieurs envois : réessaie dans un moment.",
      "no_spool" =>
        "la machine n'a pas de place pour recevoir le fichier : rien n'est parti. Dis-le à ton humain.",
      "too_slow" => "le fichier n'a pas traversé à temps : rien n'est parti. Réessaie."
    }
  end

  defp refusal(cause, sentence),
    do: {:error, {:ready_room_refused, Atom.to_string(cause), sentence}}
end
