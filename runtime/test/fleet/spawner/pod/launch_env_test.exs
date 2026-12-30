defmodule Fleet.Spawner.Pod.LaunchEnvTest do
  @moduledoc """
  Resolves the vendor binary of a launch environment without reading the runner's home:
  spawner_claude_bin stands in for ~/.local/bin/claude. The human is a login with no passwd
  entry, so the per-human lookup finds nothing. Credentials come from a temporary
  spawner_claude_dir; no pod is launched. Also the two logins of a human: `~/.claude` for a pod
  outside the sandbox, the file dedicated to the pods for a sandboxed one, with no fallback.
  """
  use ExUnit.Case, async: false

  alias Fleet.Spawner.Pod.LaunchEnv

  @moduletag :tmp_dir

  @no_such_human "lcars-no-such-human"

  @valid_login Jason.encode!(%{"claudeAiOauth" => %{"accessToken" => "launch-env-test-tok"}})
  @empty_login Jason.encode!(%{"claudeAiOauth" => %{"accessToken" => ""}})

  setup %{tmp_dir: tmp_dir} do
    claude_dir = Path.join(tmp_dir, ".claude")
    File.mkdir_p!(claude_dir)
    File.mkdir_p!(Path.join(tmp_dir, ".claude-pods"))

    File.write!(Path.join(claude_dir, ".credentials.json"), @valid_login)
    File.write!(Path.join([tmp_dir, ".claude-pods", ".credentials.json"]), @valid_login)

    prev_dir = Application.fetch_env(:lcars_fleet, :spawner_claude_dir)
    prev_bin = Application.fetch_env(:lcars_fleet, :spawner_claude_bin)
    Application.put_env(:lcars_fleet, :spawner_claude_dir, claude_dir)

    on_exit(fn ->
      restore(:spawner_claude_dir, prev_dir)
      restore(:spawner_claude_bin, prev_bin)
    end)

    {:ok, state: launch_state(tmp_dir)}
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:lcars_fleet, key, value)
  defp restore(key, :error), do: Application.delete_env(:lcars_fleet, key)

  defp launch_state(tmp_dir) do
    %{
      opts: [human: @no_such_human],
      env_vars: %{},
      cap_profile: %Fleet.CapProfile{
        kind: "CapabilityProfile",
        metadata: %{"name" => "engineer", "containment" => "none"},
        spec: %{}
      },
      pod_id: "pod-launch-env-#{System.unique_integer([:positive])}",
      session_id: "00000000-0000-4000-8000-000000000000",
      resume: false,
      pod_dir: Path.join(tmp_dir, "pod")
    }
  end

  defp sandboxed(state), do: put_in(state.cap_profile.metadata["containment"], "bwrap")
  defp human_creds(tmp_dir), do: Path.join([tmp_dir, ".claude", ".credentials.json"])
  defp pods_creds(tmp_dir), do: Path.join([tmp_dir, ".claude-pods", ".credentials.json"])

  defp build_bwrap(state),
    do: LaunchEnv.build(sandboxed(state), "engineer", "bwrap", "/opt/claude_launch.sh")

  defp build_host(state), do: LaunchEnv.build(state, "engineer", "none", "/opt/claude_launch.sh")

  describe "le login que lit le contrôle, par type de pod" do
    test "pod bwrap, login dédié valide, ~/.claude absent : admis, et le fichier lié est le dédié",
         %{
           state: state,
           tmp_dir: tmp_dir
         } do
      File.rm!(human_creds(tmp_dir))

      assert {:ok, env} = build_bwrap(state)
      assert env["LCARS_PODS_LOGIN_DIR"] == Path.join(tmp_dir, ".claude-pods")
      assert env["CLAUDE_DIR"] == Path.join(tmp_dir, ".claude")
    end

    test "pod bwrap, ~/.claude vide : admis sur le login dédié", %{state: state, tmp_dir: tmp_dir} do
      File.write!(human_creds(tmp_dir), "")

      assert {:ok, _env} = build_bwrap(state)
    end

    test "pas de repli : login dédié absent, ~/.claude valide → refus qui porte le fichier dédié",
         %{
           state: state,
           tmp_dir: tmp_dir
         } do
      File.rm!(pods_creds(tmp_dir))
      path = pods_creds(tmp_dir)

      assert {:error, {:credentials_invalid, {:credentials_unreadable, ^path, :enoent}}} =
               build_bwrap(state)
    end

    test "pas de repli : login dédié vide, ~/.claude valide → :not_logged_in sur le fichier dédié",
         %{
           state: state,
           tmp_dir: tmp_dir
         } do
      File.write!(pods_creds(tmp_dir), @empty_login)
      path = pods_creds(tmp_dir)

      assert {:error, {:credentials_invalid, {:not_logged_in, ^path}}} = build_bwrap(state)
    end

    test "~/.claude valide et dédié absent : pod hors sandbox admis, pod bwrap refusé", %{
      state: state,
      tmp_dir: tmp_dir
    } do
      File.rm!(pods_creds(tmp_dir))

      assert {:ok, env} = build_host(state)
      refute Map.has_key?(env, "LCARS_PODS_LOGIN_DIR")
      assert {:error, {:credentials_invalid, _}} = build_bwrap(state)
    end

    test "~/.claude vide et dédié valide : pod bwrap admis, pod hors sandbox refusé", %{
      state: state,
      tmp_dir: tmp_dir
    } do
      File.write!(human_creds(tmp_dir), @empty_login)
      path = human_creds(tmp_dir)

      assert {:ok, _env} = build_bwrap(state)
      assert {:error, {:credentials_invalid, {:not_logged_in, ^path}}} = build_host(state)
    end

    test "claude_login_status parle du login dédié, sans chemin ni jeton", %{tmp_dir: tmp_dir} do
      status = LaunchEnv.claude_login_status()
      assert status.status == :logged_in
      refute Map.has_key?(status, :path)
      refute inspect(status) =~ "launch-env-test-tok"

      File.rm!(pods_creds(tmp_dir))
      assert %{status: :not_logged_in, reason: :no_file} = LaunchEnv.claude_login_status()

      File.write!(pods_creds(tmp_dir), @valid_login)
      File.rm!(human_creds(tmp_dir))
      assert %{status: :logged_in} = LaunchEnv.claude_login_status()
    end
  end

  describe "le binaire claude d'un lancement" do
    test "la clé posée par la config de test suffit, sans ~/.local/bin/claude chez l'humain", %{
      state: state
    } do
      bin = Application.fetch_env!(:lcars_fleet, :spawner_claude_bin)

      assert {:ok, env} = LaunchEnv.build(state, "engineer", "none", "/opt/claude_launch.sh")
      assert env["LCARS_VENDOR_BIN"] == bin
    end

    test "une clé qui nomme un fichier absent refuse le lancement et nomme la clé", %{
      state: state,
      tmp_dir: tmp_dir
    } do
      absent = Path.join(tmp_dir, "no-claude")
      Application.put_env(:lcars_fleet, :spawner_claude_bin, absent)

      assert {:error, {:launch_env_unresolved, message}} =
               LaunchEnv.build(state, "engineer", "none", "/opt/claude_launch.sh")

      assert message =~ ":spawner_claude_bin"
      assert message =~ absent
    end

    test "sans la clé, l'humain sans binaire est refusé comme avant", %{state: state} do
      Application.delete_env(:lcars_fleet, :spawner_claude_bin)

      assert {:error, {:launch_env_unresolved, message}} =
               LaunchEnv.build(state, "engineer", "none", "/opt/claude_launch.sh")

      assert message =~ "claude binary not found in ~/.local/bin of #{inspect(@no_such_human)}"
    end

    # La sonde du contrat vendor (`Fleet.Pilot.VendorProbe`) se joue contre `vendor_bin` : c'est le
    # binaire que le lancement pose, ou le même refus.
    test "vendor_bin/1 rend le binaire que le lancement pose, ou son refus", %{state: state} do
      assert {:ok, env} = LaunchEnv.build(state, "engineer", "none", "/opt/claude_launch.sh")
      assert LaunchEnv.vendor_bin(@no_such_human) == {:ok, env["LCARS_VENDOR_BIN"]}

      Application.delete_env(:lcars_fleet, :spawner_claude_bin)

      assert {:error, {:launch_env_unresolved, message}} =
               LaunchEnv.build(state, "engineer", "none", "/opt/claude_launch.sh")

      assert LaunchEnv.vendor_bin(@no_such_human) == {:error, message}
    end
  end
end
