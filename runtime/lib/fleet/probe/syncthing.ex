defmodule Fleet.Probe.Syncthing do
  @moduledoc """
  The Syncthing peers this fleet gives each of its probes, in the answer to every call
  (`Fleet.Probe.Door`, `POST /poll`): the folder they all share, and the devices each one shares it
  with — every other probe of the fleet, and the devices the human declares.

  A probe's Syncthing runs under its agent's account (`probe/bin/probe_syncthing.py`); its
  supervisor puts the device ID in the description it sends (`description.syncthing.appareil`), and
  stores what comes back for that Syncthing to apply. The answer, under `syncthing`:

      %{"dossier" => "<folder id>" | nil,
        "pairs" => [%{"nom" => "probe-<name>", "appareil" => "<device id>"}, ...]}

  A MESH, NOT A STAR. Each probe receives every other probe whose description carries a device ID,
  so each one shares the folder with all the others directly; a probe already registered learns
  of a new one at its next call. The probe keeps the peers it learned (it ADDS them): a probe that
  went quiet and left the list stays its peer.

  The folder ID and the human's devices come from the fleet's configuration (`fleet.env`, read
  in `config/runtime.exs`), never from a value written here:

    * `LCARS_PROBE_SYNCTHING_DOSSIER` → `:probe_syncthing_folder`, the ID of the shared folder —
      the one already on the human's machines, so the probes join it rather than create another;
      unset, `dossier` is `nil` and the probes share nothing yet;
    * `LCARS_PROBE_SYNCTHING_APPAREILS` → `:probe_syncthing_devices`, `name=DEVICE-ID` entries
      separated by commas. An entry that is not of that form is left out and logged.

  Nothing is done on the human's machines: they accept each new probe by hand.
  """

  require Logger

  @device_rx ~r/\A[A-Z2-7]{7}(-[A-Z2-7]{7}){7}\z/
  @name_rx ~r/\A[A-Za-z0-9._-]{1,64}\z/

  @type peer :: %{required(String.t()) => String.t()}
  @type answer :: %{required(String.t()) => String.t() | nil | [peer()]}

  @doc """
  What the probe `name` receives under `syncthing`, given the live entries of the list
  (`Fleet.Probe.Registry.list/1`) and the fleet's configuration (`config/0` by default).
  """
  @spec for_probe([map()], String.t(), %{folder: String.t() | nil, devices: [peer()]}) :: answer()
  def for_probe(entries, name, conf \\ config()) do
    probes =
      entries
      |> Enum.reject(&(&1.name == name))
      |> Enum.flat_map(fn e ->
        case device_of(e.description) do
          nil -> []
          id -> [%{"nom" => "probe-" <> e.name, "appareil" => id}]
        end
      end)

    %{"dossier" => conf.folder, "pairs" => probes ++ conf.devices}
  end

  @doc "The fleet's configuration: the folder ID and the human's devices."
  @spec config() :: %{folder: String.t() | nil, devices: [peer()]}
  def config do
    %{
      folder: folder(Application.get_env(:lcars_fleet, :probe_syncthing_folder)),
      devices: devices(Application.get_env(:lcars_fleet, :probe_syncthing_devices, ""))
    }
  end

  @doc "The device ID a probe declares in its description, or `nil`."
  @spec device_of(term()) :: String.t() | nil
  def device_of(%{"syncthing" => %{"appareil" => id}}) when is_binary(id) do
    if Regex.match?(@device_rx, id), do: id
  end

  def device_of(_description), do: nil

  @doc """
  The human's devices, from `name=DEVICE-ID,name=DEVICE-ID`. A device ID is upcased; an entry that
  is not of that form is left out, and logged.
  """
  @spec devices(String.t() | nil) :: [peer()]
  def devices(nil), do: []

  def devices(raw) when is_binary(raw) do
    raw
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.flat_map(fn entry ->
      with [name, id] <- String.split(entry, "=", parts: 2),
           name = String.trim(name),
           id = id |> String.trim() |> String.upcase(),
           true <- Regex.match?(@name_rx, name) and Regex.match?(@device_rx, id) do
        [%{"nom" => name, "appareil" => id}]
      else
        _ ->
          Logger.warning(
            "Probe: LCARS_PROBE_SYNCTHING_APPAREILS entry #{inspect(entry)} is not name=DEVICE-ID — left out"
          )

          []
      end
    end)
  end

  @doc "The folder ID, or `nil` when unset or not of the form a folder ID takes."
  @spec folder(term()) :: String.t() | nil
  def folder(id) when is_binary(id) do
    id = String.trim(id)

    cond do
      id == "" ->
        nil

      Regex.match?(@name_rx, id) ->
        id

      true ->
        Logger.warning(
          "Probe: LCARS_PROBE_SYNCTHING_DOSSIER #{inspect(id)} is not a folder ID — unset"
        )

        nil
    end
  end

  def folder(_id), do: nil
end
