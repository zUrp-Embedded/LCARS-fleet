defmodule Fleet.SystemConfigTest do
  @moduledoc """
  Defaults are silent for a missing settings file; malformed content and unknown keys are diagnosed.
  """
  use ExUnit.Case, async: true

  alias Fleet.SystemConfig

  @moduletag :tmp_dir

  # capture_log can include concurrent modules. Assert absence of this module's prefix,
  # not an empty global log, so unrelated activity cannot fail the silence test.
  test "absent file → defaults, in SILENCE (a fresh container is no event)", %{tmp_dir: dir} do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{conflict_engine: false} = SystemConfig.read(Path.join(dir, "nope.json"))
      end)

    refute log =~ "SystemConfig"
  end

  test "conflict_engine: true → armed", %{tmp_dir: dir} do
    p = Path.join(dir, "fleet.json")
    File.write!(p, ~s({"conflict_engine": true}))
    assert %{conflict_engine: true} = SystemConfig.read(p)
  end

  test "malformed JSON → defaults, OUT LOUD", %{tmp_dir: dir} do
    p = Path.join(dir, "fleet.json")
    File.write!(p, "{oops")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{conflict_engine: false} = SystemConfig.read(p)
      end)

    assert log =~ "not a JSON object"
  end

  test "a misspelled knob is NAMED, never silently inert", %{tmp_dir: dir} do
    p = Path.join(dir, "fleet.json")
    File.write!(p, ~s({"conflict_engin": true}))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{conflict_engine: false} = SystemConfig.read(p)
      end)

    assert log =~ "unknown key"
    assert log =~ "conflict_engin"
  end

  test "a non-boolean value falls back to the default, and says so", %{tmp_dir: dir} do
    p = Path.join(dir, "fleet.json")
    File.write!(p, ~s({"conflict_engine": "yes"}))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{conflict_engine: false} = SystemConfig.read(p)
      end)

    assert log =~ "must be true or false"
  end

  describe "Bash output compression: OFF unless the administrator names a project" do
    test "absent file or absent key → no project, default brick", %{tmp_dir: dir} do
      assert %{output_compression_projects: [], token_saver_home: nil} =
               SystemConfig.read(Path.join(dir, "nope.json"))

      p = Path.join(dir, "fleet.json")
      File.write!(p, ~s({"conflict_engine": true}))
      assert %{output_compression_projects: [], token_saver_home: nil} = SystemConfig.read(p)
    end

    test "named projects and a brick home are read as written", %{tmp_dir: dir} do
      p = Path.join(dir, "fleet.json")

      File.write!(
        p,
        ~s({"output_compression_projects": ["lcars-fleet"], ) <>
          ~s("token_saver_home": "/opt/lcars/vendor/token_saver"})
      )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert %{
                   output_compression_projects: ["lcars-fleet"],
                   token_saver_home: "/opt/lcars/vendor/token_saver",
                   conflict_engine: false
                 } = SystemConfig.read(p)
        end)

      refute log =~ "unknown key"
    end

    test "a list with one bad entry activates NOTHING, and says so", %{tmp_dir: dir} do
      p = Path.join(dir, "fleet.json")

      for bad <- [~s(["lcars-fleet", 3]), ~s(["lcars-fleet", "../x"]), ~s("lcars-fleet"), "true"] do
        File.write!(p, ~s({"output_compression_projects": #{bad}}))

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert %{output_compression_projects: []} = SystemConfig.read(p)
          end)

        assert log =~ "no project is compressed", bad
      end
    end

    test "a brick home that is not a plain absolute path falls back to the default", %{
      tmp_dir: dir
    } do
      p = Path.join(dir, "fleet.json")

      for bad <- [~s("relative/x"), ~s("/opt/lcars/x y"), ~s("/opt/lcars/../etc"), "42"] do
        File.write!(p, ~s({"token_saver_home": #{bad}}))

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert %{token_saver_home: nil} = SystemConfig.read(p)
          end)

        assert log =~ "plain absolute path", bad
      end
    end
  end
end
