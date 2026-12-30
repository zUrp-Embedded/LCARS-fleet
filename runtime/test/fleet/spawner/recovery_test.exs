defmodule Fleet.Spawner.RecoveryTest do
  use ExUnit.Case, async: true

  alias Fleet.Spawner.Pod.Recovery

  test "terminal phase → :release (nothing to relaunch)" do
    assert :release = Recovery.recovery_action(:succeeded)
    assert :release = Recovery.recovery_action(:released)
    assert :release = Recovery.recovery_action(:killed)
  end

  test "phase :failed / :pending / ambiguous → :recreate (from scratch, fresh session)" do
    assert :recreate = Recovery.recovery_action(:failed)
    assert :recreate = Recovery.recovery_action(:pending)
    assert :recreate = Recovery.recovery_action(:allocating)
  end

  test "IN-FLIGHT phase → :recreate (backend dead under :temporary, dead session unrecoverable)" do
    assert :recreate = Recovery.recovery_action(:launching)
    assert :recreate = Recovery.recovery_action(:monitoring)
    assert :recreate = Recovery.recovery_action(:extracting)
    assert :recreate = Recovery.recovery_action(:releasing)
  end

  # #220: a refusal met before the CLI ran says nothing of the session.
  describe "a failure before the CLI" do
    test "the launch-environment and preparation refusals are before the CLI" do
      for tag <- [
            :credentials_invalid,
            :launch_env_unresolved,
            :git_identity_unresolved,
            :allocate_failed,
            :project_failed
          ] do
        assert Recovery.before_cli?({tag, :detail}), "#{tag} is before the CLI"
      end
    end

    test "a launch backend failure, a crash, a timeout are not: the CLI may have run" do
      for reason <- [
            {:launch_failed, :bwrap_failed},
            {:exited_before_result, 137},
            {:result_timeout, "p"},
            {:pod_completed_undeliverable, 5},
            :credentials_invalid,
            nil
          ] do
        refute Recovery.before_cli?(reason), "#{inspect(reason)} is not before the CLI"
      end
    end

    test "a failed snapshot that says so redecides; any other keeps its action" do
      assert :redecide = Recovery.recovery_action(:failed, true)
      assert :recreate = Recovery.recovery_action(:failed, false)
      assert :recreate = Recovery.recovery_action(:monitoring, true)
      assert :release = Recovery.recovery_action(:killed, true)
    end

    test "the snapshot says it only for a failed phase carrying the mark" do
      assert Recovery.failed_before_cli?(%{"phase" => "failed", "failed_before_cli" => true})
      refute Recovery.failed_before_cli?(%{"phase" => "failed"})
      refute Recovery.failed_before_cli?(%{"phase" => "failed", "failed_before_cli" => "true"})
      refute Recovery.failed_before_cli?(%{"phase" => "monitoring", "failed_before_cli" => true})
    end
  end
end
