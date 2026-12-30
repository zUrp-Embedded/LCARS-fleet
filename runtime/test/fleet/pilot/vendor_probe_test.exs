defmodule Fleet.Pilot.VendorProbeTest do
  @moduledoc """
  The runtime's caller of the vendor contract probe: when `bin/claude_probe.sh` is played, against
  which binary, what a red tells the architect of `lcars-fleet` and what a green does not, and how
  a probe that never answers is ended. The REAL probe is played, against a fake `claude` written
  per test in its tmp dir: its `--version` reads the file `version`, its `--help` answers by the
  file `mode` and counts its calls in `help.log`, its `-p` prints the `system/init` message of the
  attested surface, then waits as the real binary does.
  """
  # Global config is mutated by the boot and cadence tests (`spawner_claude_bin`, the interval).
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Fleet.Pilot.VendorProbe

  @moduletag :tmp_dir

  @probe Path.expand("../../../bin/claude_probe.sh", __DIR__)
  @architect "architect-lcars-fleet"

  # The load-bearing flags and the embedded surface the probe attests, copied BY HAND as its bats
  # witnesses copy them: a green here is the probe's own green.
  @flags ~w(--system-prompt-file --append-system-prompt-file --setting-sources --settings
            --mcp-config --strict-mcp-config --permission-mode --tools --allowedTools
            --disallowedTools --model --effort --session-id --resume --remote-control --plugin-dir)
  @skills ~w(batch claude-api code-review dataviz debug deep-research doctor
             fewer-permission-prompts loop plugin-authoring run run-skill-generator simplify
             update-config verify workflow-authoring)
  @commands ~w(__remote-workflow agents auto-mode-setup autocompact clear color compact config
               context effort fast focus goal heapdump init insights list-agents mcp model
               output-style recap reload-plugins reload-skills rename security-review
               team-onboarding usage workflow-launch-exec)

  @fake ~S"""
  #!/usr/bin/env bash
  D="$(cd "$(dirname "$0")" && pwd)"
  case "$1" in
    --version) cat "$D/version" ;;
    --help)
      echo call >> "$D/help.log"
      case "$(cat "$D/mode")" in
        hang) echo $$ > "$D/hang.pid"; exec sleep 600 ;;
        mute) : ;;
        *) cat "$D/help-$(cat "$D/mode")" ;;
      esac
      ;;
    -p) cat "$D/init.jsonl"; exec sleep 60 ;;
  esac
  """

  setup %{tmp_dir: tmp} do
    bin_dir = Path.join(tmp, "vendor")
    File.mkdir_p!(bin_dir)
    bin = Path.join(bin_dir, "claude")
    File.write!(bin, @fake)
    File.chmod!(bin, 0o755)

    help = fn flags -> Enum.map_join(flags, "\n", &"  #{&1} <x>") <> "\n" end
    File.write!(Path.join(bin_dir, "help-green"), help.(@flags))
    # One load-bearing flag gone: the contract is broken (exit 1), and the probe names it.
    File.write!(Path.join(bin_dir, "help-red"), help.(@flags -- ["--plugin-dir"]))
    # Every flag gone: a stderr longer than the bound.
    File.write!(Path.join(bin_dir, "help-bare"), "  --verbose\n")

    init = %{
      type: "system",
      subtype: "init",
      skills: @skills,
      slash_commands: @skills ++ @commands
    }

    File.write!(Path.join(bin_dir, "init.jsonl"), Jason.encode!(init) <> "\n")

    pod_dir = Path.join(tmp, "pod")
    File.mkdir_p!(pod_dir)
    File.write!(Path.join(pod_dir, "fleet.feed"), "")

    set(bin_dir, version: "2.1.400 (Claude Code)", mode: "green")
    {:ok, bin: bin, bin_dir: bin_dir, pod_dir: pod_dir}
  end

  defp set(bin_dir, kv) do
    Enum.each(kv, fn {file, value} ->
      File.write!(Path.join(bin_dir, "#{file}"), value <> "\n")
    end)
  end

  defp start_probe(ctx, extra \\ []) do
    test = self()

    opts =
      Keyword.merge(
        [
          name: nil,
          # Far away: the passes of a test are the ones it plays, unless it sets its cadence.
          interval_ms: 3_600_000,
          probe: @probe,
          bin: fn -> {:ok, ctx.bin} end,
          architect: fn -> @architect end,
          pod_info: fn
            @architect -> {:ok, %{pod_dir: ctx.pod_dir}}
            _other -> {:error, :not_found}
          end,
          notify: fn pod_id, msg ->
            send(test, {:notified, pod_id, msg})
            :ok
          end
        ],
        extra
      )
      # `:default` drops the seam: the server's own default applies.
      |> Enum.reject(fn {_key, value} -> value == :default end)

    {:ok, pid} = GenServer.start_link(VendorProbe, opts)

    on_exit(fn ->
      try do
        GenServer.stop(pid)
      catch
        :exit, _ -> :ok
      end
    end)

    pid
  end

  # The boot probe has run once `:sys.get_state` answers: the continue is handled before any message.
  defp booted(pid), do: :sys.get_state(pid, :infinity)

  defp help_calls(bin_dir) do
    case File.read(Path.join(bin_dir, "help.log")) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> length()
      {:error, :enoent} -> 0
    end
  end

  defp feed_lines(pod_dir),
    do: pod_dir |> Path.join("fleet.feed") |> File.read!() |> String.split("\n", trim: true)

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(50)
        eventually(fun, tries - 1)
    end
  end

  # Gone, or a zombie its new parent has not reaped yet: either way it no longer runs.
  defp dead?(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} ->
        state = stat |> String.split(") ") |> List.last() |> String.first()
        state in ["Z", "X"]

      {:error, _} ->
        true
    end
  end

  describe "at boot" do
    test "the probe is played once, against the binary a pod's launch environment resolves",
         ctx do
      # No `bin` seam: the default resolver, the one `LaunchEnv` puts in `LCARS_VENDOR_BIN`.
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :spawner_claude_bin, ctx.bin)
      assert Fleet.Spawner.vendor_bin() == {:ok, ctx.bin}

      log =
        capture_log(fn ->
          pid = start_probe(ctx, bin: :default)
          booted(pid)
          result = VendorProbe.check_now(pid)
          assert %{bin: bin, version: "2.1.400 (Claude Code)", exit: 0} = result
          assert bin == ctx.bin
        end)

      assert help_calls(ctx.bin_dir) == 1
      # Exit 0: one log line with the version, and nothing told.
      assert log =~ "contrat vendor OK — claude 2.1.400 (Claude Code)"
      refute_received {:notified, _, _}
      assert feed_lines(ctx.pod_dir) == []
    end

    test "the supervisor does not wait for it: a probe that never answers is killed, exit 2",
         ctx do
      set(ctx.bin_dir, mode: "hang")

      {elapsed_us, pid} = :timer.tc(fn -> start_probe(ctx, probe_timeout_ms: 1_500) end)
      assert elapsed_us < 1_000_000

      assert %{exit: 2, cause: cause} = VendorProbe.check_now(pid)
      assert cause =~ "pas de réponse en 1500 ms"
      assert_received {:notified, @architect, "info : " <> line}
      assert line =~ "exit 2"

      # The fake binary the probe waited on is ended with the probe's group.
      hung = ctx.bin_dir |> Path.join("hang.pid") |> File.read!() |> String.trim()

      assert eventually(fn -> dead?(hung) end),
             "the hung binary #{hung} outlived the probe's deadline"
    end

    test "a red is told to the architect of lcars-fleet by default", ctx do
      test = self()
      set(ctx.bin_dir, mode: "red")

      capture_log(fn ->
        pid =
          start_probe(ctx,
            architect: :default,
            pod_info: fn id ->
              send(test, {:asked, id})
              {:error, :not_found}
            end
          )

        booted(pid)
      end)

      expected = Fleet.Project.Architect.pod_id_for("lcars-fleet")
      assert_received {:asked, ^expected}
    end
  end

  describe "on a version change" do
    test "the probe is played again; an unchanged version does not replay it", ctx do
      pid = start_probe(ctx)
      booted(pid)
      assert help_calls(ctx.bin_dir) == 1

      VendorProbe.check_now(pid)
      VendorProbe.check_now(pid)
      assert help_calls(ctx.bin_dir) == 1

      set(ctx.bin_dir, version: "2.1.401 (Claude Code)")
      assert %{version: "2.1.401 (Claude Code)", exit: 0} = VendorProbe.check_now(pid)
      assert help_calls(ctx.bin_dir) == 2
    end

    test "the cadence of the check is read from configuration", ctx do
      Fleet.TestEnv.put_env_restoring(:lcars_fleet, :pilot_vendor_probe_interval_ms, 50)
      pid = start_probe(ctx, interval_ms: nil)
      assert booted(pid).interval_ms == 50
      assert help_calls(ctx.bin_dir) == 1

      set(ctx.bin_dir, version: "2.1.402 (Claude Code)")
      assert eventually(fn -> help_calls(ctx.bin_dir) == 2 end), "no pass replayed the probe"
    end
  end

  describe "a red" do
    test "wakes the architect of lcars-fleet: feed line and info wake, version, exit and stderr",
         ctx do
      set(ctx.bin_dir, mode: "red")
      pid = start_probe(ctx)
      assert %{exit: 1} = VendorProbe.check_now(pid)

      assert_received {:notified, @architect, "info : " <> line}
      assert line =~ "SONDE DU CONTRAT VENDOR ROUGE"
      assert line =~ "claude 2.1.400 (Claude Code)"
      assert line =~ "exit 1"
      # The probe's own stderr: the missing flag it names.
      assert line =~ "drapeaux absents de --help"
      assert line =~ "--plugin-dir"
      refute line =~ "\n"
      assert [feed] = feed_lines(ctx.pod_dir)
      assert feed =~ line
    end

    test "is told once per (version, exit): the same result on the same version is not retold",
         ctx do
      set(ctx.bin_dir, mode: "red")
      pid = start_probe(ctx)
      booted(pid)
      assert_received {:notified, @architect, _}

      set(ctx.bin_dir, version: "2.1.401 (Claude Code)")
      assert %{exit: 1} = VendorProbe.check_now(pid)
      assert_received {:notified, @architect, "info : " <> line}
      assert line =~ "2.1.401"

      # Back to the first version, same result: played again, not told again.
      set(ctx.bin_dir, version: "2.1.400 (Claude Code)")
      assert %{version: "2.1.400 (Claude Code)", exit: 1} = VendorProbe.check_now(pid)
      assert help_calls(ctx.bin_dir) == 3
      refute_received {:notified, _, _}

      # Same version, another result: a new couple, told.
      set(ctx.bin_dir, version: "2.1.401 (Claude Code)", mode: "mute")
      assert %{exit: 2} = VendorProbe.check_now(pid)
      assert_received {:notified, @architect, "info : " <> mute}
      assert mute =~ "exit 2"
      assert mute =~ "n'a rien rendu"
      assert length(feed_lines(ctx.pod_dir)) == 3
    end

    test "carries a bounded stderr on one line", ctx do
      set(ctx.bin_dir, mode: "bare")
      pid = start_probe(ctx)
      assert %{exit: 1} = VendorProbe.check_now(pid)
      assert_received {:notified, @architect, "info : " <> line}
      refute line =~ "\n"
      assert line =~ ~r/… \(\+\d+ lignes\)$/
      assert line |> String.split(" ⏎ ") |> length() == 13
    end

    test "with no architect in the registry, is logged and told at the next pass that finds one",
         ctx do
      set(ctx.bin_dir, mode: "red")
      present = :counters.new(1, [])

      pod_info = fn @architect ->
        if :counters.get(present, 1) == 1,
          do: {:ok, %{pod_dir: ctx.pod_dir}},
          else: {:error, :not_found}
      end

      {pid, log} =
        with_log(fn ->
          pid = start_probe(ctx, pod_info: pod_info)
          booted(pid)
          pid
        end)

      assert log =~ "absent"
      assert log =~ "2.1.400 (Claude Code)"
      assert log =~ "--plugin-dir"
      refute_received {:notified, _, _}

      :counters.put(present, 1, 1)
      VendorProbe.check_now(pid)
      assert_received {:notified, @architect, "info : " <> line}
      assert line =~ "exit 1"
      assert help_calls(ctx.bin_dir) == 1
    end
  end

  test "an unresolved binary is not probed: exit 2 with the resolution error", ctx do
    pid = start_probe(ctx, bin: fn -> {:error, "vendor: claude binary not found"} end)
    assert %{bin: nil, version: "introuvable", exit: 2, cause: cause} = VendorProbe.check_now(pid)
    assert cause =~ "claude binary not found"
    assert help_calls(ctx.bin_dir) == 0
    assert_received {:notified, @architect, _}
  end
end
