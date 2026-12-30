defmodule Fleet.SystemConfig do
  use Boundary, deps: [], exports: []

  @moduledoc """
  Reads container-wide admin settings, normally /etc/lcars/fleet.json from runtime.exs at boot.
  Provisioning must restrict writes to root: a human-controlled environment variable would let
  workers override administrator policy. This reader neither checks ownership nor caches values;
  editing the deployed file requires restarting the fleet to reload runtime configuration.

  Missing files silently use defaults. Read/JSON errors warn and default; unknown keys warn and
  are ignored. Invalid fields warn and default individually.

    * `conflict_engine` (boolean, default false) opts into deterministic GitWand conflict
      resolution.
    * `output_compression_projects` (list of project slugs, default `[]`) names the projects whose
      engineer pods pass their Bash output through token_saver (`Fleet.Spawner.Pod.OutputCompression`).
      Compressing loses information: nothing is compressed unless the administrator names the
      project here.
    * `token_saver_home` (absolute path, default nil = `Fleet.Layout.token_saver_home/0`) is where
      the token_saver brick lives on this machine; it is mounted read-only in a compressed pod.
  """

  require Logger

  @known_keys ["conflict_engine", "output_compression_projects", "token_saver_home"]

  @type t :: %{
          conflict_engine: boolean(),
          output_compression_projects: [String.t()],
          token_saver_home: String.t() | nil
        }

  @doc """
  Reads the settings file. Absent → defaults, silent. Malformed → defaults, loud.
  """
  @spec read(Path.t()) :: t()
  def read(path) do
    case File.read(path) do
      {:error, :enoent} ->
        defaults()

      {:error, reason} ->
        Logger.warning(
          "Fleet.SystemConfig: #{path} exists but cannot be read (#{inspect(reason)}) — " <>
            "every container-wide setting falls back to its default"
        )

        defaults()

      {:ok, raw} ->
        case Jason.decode(raw) do
          {:ok, map} when is_map(map) ->
            warn_unknown_keys(path, map)

            %{
              conflict_engine: bool_key(path, map, "conflict_engine", false),
              output_compression_projects: projects_key(path, map, "output_compression_projects"),
              token_saver_home: abs_path_key(path, map, "token_saver_home")
            }

          _ ->
            Logger.warning(
              "Fleet.SystemConfig: #{path} is not a JSON object — every container-wide setting " <>
                "falls back to its default (fix the file, then restart the fleet)"
            )

            defaults()
        end
    end
  end

  defp defaults,
    do: %{conflict_engine: false, output_compression_projects: [], token_saver_home: nil}

  defp bool_key(path, map, key, default) do
    case Map.fetch(map, key) do
      :error ->
        default

      {:ok, v} when is_boolean(v) ->
        v

      {:ok, v} ->
        Logger.warning(
          "Fleet.SystemConfig: #{path} — #{key} must be true or false, got #{inspect(v)} — " <>
            "using the default (#{default})"
        )

        default
    end
  end

  # A list that is not wholly project names is refused WHOLE: dropping the bad entries would
  # compress the rest of a list the administrator wrote wrong, which is the lossy direction.
  defp projects_key(path, map, key) do
    case Map.fetch(map, key) do
      :error ->
        []

      {:ok, list} when is_list(list) ->
        if Enum.all?(list, &project_name?/1) do
          Enum.uniq(list)
        else
          Logger.warning(
            "Fleet.SystemConfig: #{path} — #{key} must be a list of project names " <>
              "([A-Za-z0-9-]), got #{inspect(list)} — no project is compressed"
          )

          []
        end

      {:ok, v} ->
        Logger.warning(
          "Fleet.SystemConfig: #{path} — #{key} must be a list of project names, got " <>
            "#{inspect(v)} — no project is compressed"
        )

        []
    end
  end

  defp project_name?(name),
    do: is_binary(name) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9-]*\z/, name)

  defp abs_path_key(path, map, key) do
    case Map.fetch(map, key) do
      :error ->
        nil

      {:ok, v} when is_binary(v) ->
        if Regex.match?(~r{\A/[A-Za-z0-9._/-]+\z}, v) and not String.contains?(v, "..") do
          v
        else
          Logger.warning(
            "Fleet.SystemConfig: #{path} — #{key} must be a plain absolute path, got " <>
              "#{inspect(v)} — using the default"
          )

          nil
        end

      {:ok, v} ->
        Logger.warning(
          "Fleet.SystemConfig: #{path} — #{key} must be a plain absolute path, got " <>
            "#{inspect(v)} — using the default"
        )

        nil
    end
  end

  defp warn_unknown_keys(path, map) do
    case Map.keys(map) -- @known_keys do
      [] ->
        :ok

      unknown ->
        Logger.warning(
          "Fleet.SystemConfig: #{path} carries unknown key(s) #{inspect(unknown)} — ignored. " <>
            "Known: #{inspect(@known_keys)}. A misspelled knob does nothing; this line is how " <>
            "you find out."
        )
    end
  end
end
