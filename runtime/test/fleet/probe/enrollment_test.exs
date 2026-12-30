defmodule Fleet.Probe.EnrollmentTest do
  @moduledoc """
  The enrollment codes of one fleet: issued as four decimal digits valid 15 minutes, exchanged once
  for the token the mint forges for the probe's name, refused with a named cause otherwise — and
  nothing minted on any refusal. The clock is injected (14 min 59 s live, 15 min expired); the mint
  is a function that records the names it is asked. The mint over the real `probe-token.sock`
  protocol is `token_door_test.exs`; the deck's half, `console-deck_probe_enroll_test.py`.
  """
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  alias Fleet.Probe.Enrollment

  setup do
    {:ok, clock} = Agent.start_link(fn -> 1_000_000 end)
    {:ok, mint} = Agent.start_link(fn -> %{asked: [], answer: :ok} end)

    minter = fn name ->
      Agent.get_and_update(mint, fn st ->
        reply = if st.answer == :ok, do: {:ok, "jeton-#{name}"}, else: {:error, st.answer}
        {reply, %{st | asked: st.asked ++ [name]}}
      end)
    end

    srv =
      start_supervised!(
        {Enrollment,
         name: nil, clock: fn -> Agent.get(clock, & &1) end, mint: minter, fleet: "zoe"}
      )

    {:ok, srv: srv, clock: clock, mint: mint}
  end

  defp advance(clock, ms), do: Agent.update(clock, &(&1 + ms))
  defp asked(mint), do: Agent.get(mint, & &1.asked)
  defp other_than(code), do: if(code == "9999", do: "0000", else: "9999")

  test "a code is four decimal digits, valid 15 minutes from its issue", %{srv: srv} do
    assert {:ok, %{code: code, issued_at_ms: 1_000_000, expires_at_ms: 1_900_000}} =
             Enrollment.issue(srv)

    assert code =~ ~r/\A[0-9]{4}\z/
    assert Enrollment.check(srv, code) == :live
    assert Enrollment.ttl_ms() == 15 * 60 * 1000
  end

  test "the exchange: the token minted for the probe's name, and this fleet", ctx do
    {:ok, %{code: code}} = Enrollment.issue(ctx.srv)

    assert {:ok, %{token: "jeton-pi-bench", fleet: "zoe", name: "pi-bench"}} =
             Enrollment.redeem(ctx.srv, code, "pi-bench")

    assert asked(ctx.mint) == ["pi-bench"]
    assert Enrollment.check(ctx.srv, code) == :used
  end

  test "single use: the second exchange is refused, nothing minted", ctx do
    {:ok, %{code: code}} = Enrollment.issue(ctx.srv)
    {:ok, _} = Enrollment.redeem(ctx.srv, code, "pi-bench")

    assert {:error, :code_used} = Enrollment.redeem(ctx.srv, code, "pi-bench")
    assert {:error, :code_used} = Enrollment.redeem(ctx.srv, code, "pi-autre")
    assert asked(ctx.mint) == ["pi-bench"]
  end

  test "a wrong code is refused, nothing minted, the real one untouched", ctx do
    {:ok, %{code: code}} = Enrollment.issue(ctx.srv)

    assert {:error, :unknown_code} = Enrollment.redeem(ctx.srv, other_than(code), "pi-bench")
    assert Enrollment.check(ctx.srv, other_than(code)) == :unknown
    assert asked(ctx.mint) == []
    assert Enrollment.check(ctx.srv, code) == :live
  end

  test "14 min 59 s after its issue the code is accepted", ctx do
    {:ok, %{code: code}} = Enrollment.issue(ctx.srv)
    advance(ctx.clock, 14 * 60_000 + 59_000)

    assert Enrollment.check(ctx.srv, code) == :live
    assert {:ok, %{token: "jeton-pi-bench"}} = Enrollment.redeem(ctx.srv, code, "pi-bench")
  end

  test "15 min after its issue the code is refused, nothing minted", ctx do
    {:ok, %{code: code}} = Enrollment.issue(ctx.srv)
    advance(ctx.clock, 15 * 60_000)

    assert Enrollment.check(ctx.srv, code) == :expired
    assert {:error, :code_expired} = Enrollment.redeem(ctx.srv, code, "pi-bench")
    assert asked(ctx.mint) == []
  end

  test "a voided code is refused ever after; void touches nothing else", ctx do
    {:ok, %{code: code}} = Enrollment.issue(ctx.srv)
    {:ok, %{code: used}} = Enrollment.issue(ctx.srv)
    {:ok, _} = Enrollment.redeem(ctx.srv, used, "pi-bench")

    assert :ok = Enrollment.void(ctx.srv, code)
    assert :ok = Enrollment.void(ctx.srv, used)
    assert :ok = Enrollment.void(ctx.srv, other_than(code))
    assert Enrollment.check(ctx.srv, code) == :void
    assert Enrollment.check(ctx.srv, used) == :used
    assert {:error, :code_void} = Enrollment.redeem(ctx.srv, code, "pi-autre")
    assert asked(ctx.mint) == ["pi-bench"]
  end

  test "a mint that fails leaves the code live: the probe may try again", ctx do
    {:ok, %{code: code}} = Enrollment.issue(ctx.srv)
    Agent.update(ctx.mint, &%{&1 | answer: {:refused, "not_a_worker"}})

    assert {:error, {:mint_failed, {:refused, "not_a_worker"}}} =
             Enrollment.redeem(ctx.srv, code, "pi-bench")

    assert Enrollment.check(ctx.srv, code) == :live
    Agent.update(ctx.mint, &%{&1 | answer: :ok})
    assert {:ok, %{token: "jeton-pi-bench"}} = Enrollment.redeem(ctx.srv, code, "pi-bench")
  end

  test "a fleet never holds the same code twice; the hour after, codes come back", ctx do
    # Each issue writes its line: ten thousand of them stay out of the suite's output.
    capture_log(fn ->
      codes = for _ <- 1..10_000, do: elem(Enrollment.issue(ctx.srv), 1).code
      send(self(), {:codes, codes})
    end)

    assert_received {:codes, codes}
    assert length(Enum.uniq(codes)) == 10_000
    assert {:error, :no_code_free} = Enrollment.issue(ctx.srv)

    advance(ctx.clock, 60 * 60_000)
    assert {:ok, %{code: _}} = Enrollment.issue(ctx.srv)
  end

  test "neither the code nor the token is logged", ctx do
    log =
      capture_log([level: :debug], fn ->
        {:ok, %{code: code}} = Enrollment.issue(ctx.srv)
        {:ok, _} = Enrollment.redeem(ctx.srv, code, "pi-bench")
        {:error, :code_used} = Enrollment.redeem(ctx.srv, code, "pi-bench")
        send(self(), {:code, code})
      end)

    assert_received {:code, code}
    assert log =~ "probe pi-bench enrolled in fleet zoe"
    refute log =~ "jeton-pi-bench"
    # Isolated four digits: the log's timestamps carry two- and three-digit groups only.
    refute log =~ ~r/(?<![0-9])#{code}(?![0-9])/
  end

  test "the application runs the named instance, for this human's fleet" do
    assert is_pid(Process.whereis(Enrollment))
    door_dir = Path.dirname(Fleet.Probe.Application.socket())
    assert Fleet.Probe.Application.fleet() == Path.basename(door_dir)
  end
end
