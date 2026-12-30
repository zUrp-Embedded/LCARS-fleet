defmodule Fleet.Probe.SyncthingTest do
  @moduledoc """
  What a probe receives under `syncthing` (`Fleet.Probe.Syncthing`): the other probes of the list
  whose description carries a device ID, then the human's devices; the folder and the devices read
  from the fleet's configuration, an entry of the wrong form left out.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Fleet.Probe.Syncthing

  @a "AAAAAAA-BONSGYC-YLTMRWG-C43ENR5-QXGZDMM-FZWI3DP-BONSGYY-LTMRWAD"
  @b "BBBBBBB-BONSGYC-YLTMRWG-C43ENR5-QXGZDMM-FZWI3DP-BONSGYY-LTMRWAD"
  @human "P56IOI7-MZJNU2Y-IQGDREY-DM2MGTI-MGL3BXN-PQ6W5BM-TBBZ4TJ-XZWICQ2"

  defp entry(name, description), do: %{name: name, description: description}

  test "each probe receives the others, never itself, then the human's devices" do
    entries = [
      entry("a", %{"syncthing" => %{"appareil" => @a}}),
      entry("b", %{"syncthing" => %{"appareil" => @b}}),
      entry("nue", %{"hostname" => "nue"}),
      entry("faux", %{"syncthing" => %{"appareil" => "pas-un-id"}})
    ]

    conf = %{folder: "dossier-de-la-fleet", devices: [%{"nom" => "laptop", "appareil" => @human}]}

    assert Syncthing.for_probe(entries, "a", conf) == %{
             "dossier" => "dossier-de-la-fleet",
             "pairs" => [
               %{"nom" => "probe-b", "appareil" => @b},
               %{"nom" => "laptop", "appareil" => @human}
             ]
           }
  end

  test "the configuration: the folder ID and the human's devices, an entry of the wrong form left out" do
    Fleet.TestEnv.put_env_restoring(
      :lcars_fleet,
      :probe_syncthing_folder,
      " dossier-de-la-fleet "
    )

    Fleet.TestEnv.put_env_restoring(
      :lcars_fleet,
      :probe_syncthing_devices,
      "laptop=#{String.downcase(@human)}, sans-id, mauvais=PAS-UN-ID,=#{@a}"
    )

    log =
      capture_log(fn ->
        assert Syncthing.config() == %{
                 folder: "dossier-de-la-fleet",
                 devices: [%{"nom" => "laptop", "appareil" => @human}]
               }
      end)

    assert log =~ "sans-id"
    assert log =~ "mauvais=PAS-UN-ID"
  end

  test "nothing configured: no folder, no human device — the probes still mesh" do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :probe_syncthing_folder, nil)
    Application.delete_env(:lcars_fleet, :probe_syncthing_folder)
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :probe_syncthing_devices, "")
    assert Syncthing.config() == %{folder: nil, devices: []}
    assert Syncthing.folder("pas un id !") == nil
  end
end
