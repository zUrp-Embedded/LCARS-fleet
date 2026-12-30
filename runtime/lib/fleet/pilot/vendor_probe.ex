defmodule Fleet.Pilot.VendorProbe do
  @moduledoc """
  Plays the vendor contract probe, `claude_probe.sh` (`Fleet.Spawner.vendor_probe_path/0`), as it
  is — by its path, read by its exit codes — against the binary the pods launch
  (`Fleet.Spawner.vendor_bin/0`, the `LCARS_VENDOR_BIN` of their launch environment): once at
  boot, then each time that binary changes. A non-green result is told to the architect of
  `lcars-fleet` (`Fleet.Layout.system_project/0`) on the channel `Fleet.Pilot.MainCiWatch` uses:
  one line in its `fleet.feed` and an « info » wake (`"info : " <> line`), never a mandate. A
  green result writes one log line, with the version, and nothing else. Nothing is stopped on a
  red: no launch is refused, the architect decides.

  WHAT CHANGES THE BINARY. Each pass resolves the binary and reads its `--version` (first line,
  under a short deadline; `illisible` when it does not answer). The probe is played again only when
  that pair (path, version) differs from the one last probed: an updater that swaps the binary
  under `~/.local/bin/claude` changes both. A binary that cannot be resolved is not probed (there
  is nothing to give `--bin`): it is reported as an exit 2, the probe's own code for a vendor that
  is missing, with the resolution error as its cause.

  WHAT A RED SAYS. The text carries the version, the exit code and what the probe wrote on stderr
  (its stdout is dropped: it only prints the green line), cleaned of control characters and
  bounded — at most 12 lines of 240 characters, joined on one line, as `PodFeed.append/2`
  takes it. A couple (version, exit code) is told once: the same result on the same version does
  not wake twice. The memory lives in the process only: after a restart, the boot probe may tell a
  red once more (a duplicate of an information is harmless, as in `MainCiWatch`). A red with no
  architect in the registry is kept and told at the next pass that finds one; it is logged at
  `warning`, with its version and its cause, the first time it cannot be delivered.

  OUT OF THE BOOT AND LAUNCH PATHS. `init/1` returns before the first probe, which runs in this
  process right after (`handle_continue`); no pod launch consults this process. The probe runs
  under `Fleet.Credentials.Shell.run/3`, in a process group of its own, with a deadline
  (`:pilot_vendor_probe_timeout_ms`, default 2 min): a probe that does not answer is killed with
  its group (the binary it waits on included) and counts as an exit 2.

  The probe stays hermetic: it calls no model and uses no credential (its header); this process
  only chooses when it runs.

  Cadence of the version check: `:pilot_vendor_probe_interval_ms` (config), default 15 min. Started
  by `Fleet.Pilot.Application` unless `:pilot_start_vendor_probe` is false (config/test.exs). Options
  (seams): `name`, `interval_ms`, `probe_timeout_ms`, `version_timeout_ms`, `bin`
  (`(-> {:ok, path} | {:error, message})`), `probe` (the script's path), `architect` (`(-> pod_id)`),
  `pod_info`, `notify`.
  """

  use GenServer
  require Logger

  alias Fleet.Credentials.Shell
  alias Fleet.PeriodicCheck
  alias Fleet.Pilot.PodFeed
  alias Fleet.Project.Architect, as: ProjectArchitect

  @default_interval_ms 15 * 60_000
  @default_probe_timeout_ms 2 * 60_000
  @default_version_timeout_ms 10_000
  @max_cause_lines 12
  @max_line_chars 240
  @max_version_chars 80
  # The probe's own output is a few lines; a megabyte is far beyond any honest stderr.
  @max_output_bytes 1_000_000
  @unreadable_version "illisible"
  @unresolved_version "introuvable"

  @typedoc "The last probe played: the binary, its version, the exit code and the bounded cause."
  @type result :: %{
          bin: String.t() | nil,
          version: String.t(),
          exit: integer(),
          cause: String.t()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: PeriodicCheck.start_link(__MODULE__, opts)

  @doc """
  Runs one pass now (version check, probe if the binary changed, delivery of a red still owed),
  without re-arming the timer; returns the last probe result, `nil` before any.
  """
  @spec check_now(GenServer.server()) :: result() | nil
  def check_now(server \\ __MODULE__), do: GenServer.call(server, :check_now, :infinity)

  @impl GenServer
  def init(opts) do
    state = %{
      interval_ms:
        Keyword.get(opts, :interval_ms) ||
          Application.get_env(
            :lcars_fleet,
            :pilot_vendor_probe_interval_ms,
            @default_interval_ms
          ),
      probe_timeout_ms:
        Keyword.get(opts, :probe_timeout_ms) ||
          Application.get_env(
            :lcars_fleet,
            :pilot_vendor_probe_timeout_ms,
            @default_probe_timeout_ms
          ),
      version_timeout_ms: Keyword.get(opts, :version_timeout_ms, @default_version_timeout_ms),
      bin: Keyword.get(opts, :bin, &Fleet.Spawner.vendor_bin/0),
      probe: Keyword.get_lazy(opts, :probe, &Fleet.Spawner.vendor_probe_path/0),
      architect:
        Keyword.get(opts, :architect, fn ->
          ProjectArchitect.pod_id_for(Fleet.Layout.system_project())
        end),
      pod_info: Keyword.get(opts, :pod_info, &Fleet.Spawner.pod_info/1),
      notify: Keyword.get(opts, :notify, &Fleet.Spawner.notify_pod/2),
      # {bin, version} last probed; nil before the boot probe.
      observed: nil,
      last: nil,
      # {version, exit} couples already told to the architect.
      told: MapSet.new(),
      # A red not yet delivered (no architect in the registry): %{key, line, warned?}.
      pending: nil
    }

    # The boot probe runs after `init/1` has returned: the supervisor does not wait for it.
    {:ok, state, {:continue, :boot_probe}}
  end

  @impl GenServer
  def handle_continue(:boot_probe, state),
    do: PeriodicCheck.tick(state, :check_vendor, &do_check/1)

  @impl GenServer
  def handle_info(:check_vendor, state),
    do: PeriodicCheck.tick(state, :check_vendor, &do_check/1)

  def handle_info(_other, state), do: {:noreply, state}

  @impl GenServer
  def handle_call(:check_now, _from, state),
    do: PeriodicCheck.check_now(state, &do_check/1, & &1.last)

  defp do_check(state) do
    observed = observe(state)

    state =
      if observed == state.observed,
        do: state,
        else: observed |> probe(state) |> record(%{state | observed: observed})

    deliver(state)
  end

  defp observe(state) do
    case state.bin.() do
      {:ok, bin} when is_binary(bin) -> {bin, read_version(bin, state.version_timeout_ms)}
      {:error, reason} -> {nil, reason_text(reason)}
      other -> {nil, "résolution du binaire inattendue : #{inspect(other)}"}
    end
  end

  defp read_version(bin, timeout_ms) do
    case Shell.run(bin, ["--version"], timeout_ms: timeout_ms, max_output_bytes: 65_536) do
      {:ok, {out, 0}} ->
        case out |> String.split("\n") |> Enum.map(&clean/1) |> Enum.find(&(&1 != "")) do
          nil -> @unreadable_version
          line -> String.slice(line, 0, @max_version_chars)
        end

      _ ->
        @unreadable_version
    end
  end

  # The probe is played by its path, `--bin` the binary; only its stderr is kept (`2>&1 >/dev/null`).
  defp probe({nil, reason}, _state) do
    %{
      bin: nil,
      version: @unresolved_version,
      exit: 2,
      cause: bound(["claude_probe non jouée : " <> reason])
    }
  end

  defp probe({bin, version}, state) do
    args = ["-c", ~S(exec bash "$0" "$@" 2>&1 >/dev/null), state.probe, "--bin", bin]

    {code, lines} =
      case Shell.run("bash", args,
             timeout_ms: state.probe_timeout_ms,
             max_output_bytes: @max_output_bytes
           ) do
        {:ok, {out, code}} ->
          {code, String.split(out, "\n")}

        {:error, {:timeout, ms}} ->
          {2, ["claude_probe: pas de réponse en #{ms} ms — sonde tuée avec son groupe"]}

        {:error, {:output_overflow, bytes, _max}} ->
          {2, ["claude_probe: sortie de #{bytes} octets, au-delà de la borne — sonde tuée"]}

        {:error, reason} ->
          {2, ["claude_probe non lancée : #{inspect(reason)}"]}
      end

    %{bin: bin, version: version, exit: code, cause: bound(lines)}
  end

  defp record(%{exit: 0} = result, state) do
    Logger.info("VendorProbe: contrat vendor OK — claude #{result.version} (#{result.bin})")

    drop_pending(%{state | last: result})
  end

  defp record(result, state) do
    key = {result.version, result.exit}
    state = drop_pending(%{state | last: result})

    if MapSet.member?(state.told, key) do
      Logger.info(
        "VendorProbe: claude #{result.version} — exit #{result.exit}, déjà dit à l'architecte"
      )

      state
    else
      %{state | pending: %{key: key, line: red_line(result), warned?: false}}
    end
  end

  # A red owed for a binary that has changed since is superseded by the newer result.
  defp drop_pending(%{pending: %{line: line}} = state) do
    Logger.warning(
      "VendorProbe: rouge jamais délivré, remplacé par un résultat plus récent — #{line}"
    )

    %{state | pending: nil}
  end

  defp drop_pending(state), do: state

  defp deliver(%{pending: nil} = state), do: state

  defp deliver(%{pending: pending} = state) do
    with {:ok, pod_id} <- architect(state),
         {:ok, %{pod_dir: pod_dir}} when is_binary(pod_dir) <- state.pod_info.(pod_id) do
      _ = append(pod_dir, pending.line)
      _ = state.notify.(pod_id, "info : " <> pending.line)
      %{state | told: MapSet.put(state.told, pending.key), pending: nil}
    else
      other ->
        if not pending.warned?,
          do:
            Logger.warning(
              "VendorProbe: architecte de #{Fleet.Layout.system_project()} absent " <>
                "(#{inspect(other)}) — rouge gardé, redit à la prochaine passe qui le trouve : " <>
                pending.line
            )

        %{state | pending: %{pending | warned?: true}}
    end
  end

  defp architect(state) do
    {:ok, state.architect.()}
  rescue
    e -> {:error, {:architect_unresolved, Exception.message(e)}}
  end

  defp red_line(result) do
    "⚠ SONDE DU CONTRAT VENDOR ROUGE — claude #{result.version}, exit #{result.exit} " <>
      "(#{meaning(result.exit)}) : #{result.cause}"
  end

  defp meaning(1), do: "contrat rompu"
  defp meaning(2), do: "binaire introuvable ou muet"
  defp meaning(_), do: "la sonde n'a pas abouti"

  # The cause on one line: control characters dropped, empty lines skipped, lines and count bounded.
  defp bound(lines) do
    lines = lines |> Enum.map(&clean/1) |> Enum.reject(&(&1 == ""))

    shown =
      lines
      |> Enum.take(@max_cause_lines)
      |> Enum.map(&truncate/1)

    rest = length(lines) - length(shown)

    case {shown, rest} do
      {[], _} -> "rien sur stderr"
      {shown, 0} -> Enum.join(shown, " ⏎ ")
      {shown, rest} -> Enum.join(shown, " ⏎ ") <> " ⏎ … (+#{rest} lignes)"
    end
  end

  defp truncate(line) do
    if String.length(line) > @max_line_chars,
      do: String.slice(line, 0, @max_line_chars) <> "…",
      else: line
  end

  defp clean(text), do: text |> String.replace(~r/[[:cntrl:]]/u, "") |> String.trim()

  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason), do: inspect(reason)

  defp append(pod_dir, line) do
    case PodFeed.append(pod_dir, line) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "VendorProbe: feed write failed (#{inspect(reason)}) — line dropped (lossy by doctrine)"
        )
    end
  end
end
