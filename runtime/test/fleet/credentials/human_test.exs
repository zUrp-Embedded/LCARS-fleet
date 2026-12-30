defmodule Fleet.Credentials.HumanTest do
  # Serial: mutates PATH (global to the VM) and the facts Human retains for the whole BEAM.
  use ExUnit.Case, async: false

  alias Fleet.Credentials.Human

  # Each test starts and ends without a retained fact, and with the PATH it found: a value
  # retained here, or a staged `id`, never reaches another test.
  setup do
    Human.forget()
    prev = System.get_env("PATH")

    on_exit(fn ->
      System.put_env("PATH", prev)
      Human.forget()
    end)

    real_id = System.find_executable("id") || flunk("no `id` on the PATH of the test VM")
    tmp = Fleet.TestEnv.tmp_path("human")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)

    {:ok, real_id: real_id, tmp: tmp, calls: Path.join(tmp, "calls"), path: prev}
  end

  # Puts a staged `id` first on the PATH. Every launch appends a line to the calls file, then
  # runs `body`: the subprocesses Human starts are counted, not guessed.
  defp stage_id(ctx, body) do
    bin = Path.join(ctx.tmp, "bin-#{System.unique_integer([:positive])}")
    File.mkdir_p!(bin)
    script = Path.join(bin, "id")
    File.write!(script, "#!/bin/sh\necho launched >> '#{ctx.calls}'\n#{body}\n")
    File.chmod!(script, 0o755)
    System.put_env("PATH", bin <> ":" <> ctx.path)
  end

  defp real_id(ctx), do: stage_id(ctx, ~s(exec '#{ctx.real_id}' "$@"))

  defp launches(ctx) do
    case File.read(ctx.calls) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> length()
      {:error, :enoent} -> 0
    end
  end

  defp os_answer(ctx, flag) do
    {out, 0} = System.cmd(ctx.real_id, [flag])
    String.trim(out)
  end

  describe "a resolved fact is served without a subprocess" do
    test "current_uid/0: one `id` launch, then the retained uid", ctx do
      real_id(ctx)
      expected = String.to_integer(os_answer(ctx, "-u"))

      assert {:ok, ^expected} = Human.current_uid()
      assert launches(ctx) == 1

      assert {:ok, ^expected} = Human.current_uid()
      assert Human.current_uid!() == expected

      assert launches(ctx) == 1,
             "current_uid/0 launched `id` again after a success (#{launches(ctx)} launches)"
    end

    test "current/0: one `id` launch, then the retained login", ctx do
      real_id(ctx)
      expected = os_answer(ctx, "-un")

      assert {:ok, ^expected} = Human.current()
      assert launches(ctx) == 1

      assert {:ok, ^expected} = Human.current()
      assert Human.current!() == expected

      assert launches(ctx) == 1,
             "current/0 launched `id` again after a success (#{launches(ctx)} launches)"
    end

    test "login and uid are retained apart: resolving one does not answer the other", ctx do
      real_id(ctx)

      assert {:ok, _} = Human.current()
      assert {:ok, _} = Human.current_uid()
      assert launches(ctx) == 2
    end

    test "forget/0 gives the pristine state back: the next call asks the OS again", ctx do
      real_id(ctx)

      assert {:ok, uid} = Human.current_uid()
      assert {:ok, login} = Human.current()
      assert launches(ctx) == 2

      Human.forget()

      assert {:ok, ^uid} = Human.current_uid()
      assert {:ok, ^login} = Human.current()
      assert launches(ctx) == 4
    end
  end

  describe "a failure is returned as before and not retained" do
    test "current_uid/0: `id` failing → {:uid_unresolved, _}, the next call asks again", ctx do
      stage_id(ctx, "exit 3")

      assert {:error, {:uid_unresolved, {:ok, {_, 3}}}} = Human.current_uid()

      assert_raise RuntimeError, ~r/^Fleet\.Credentials\.Human: current UID unresolvable/, fn ->
        Human.current_uid!()
      end

      assert launches(ctx) == 2

      real_id(ctx)
      expected = String.to_integer(os_answer(ctx, "-u"))
      assert {:ok, ^expected} = Human.current_uid()
      assert launches(ctx) == 3
    end

    test "current_uid/0: unreadable output → {:uid_unparseable, out}, the next call asks again",
         ctx do
      stage_id(ctx, "echo not-a-uid")

      assert {:error, {:uid_unparseable, "not-a-uid\n"}} = Human.current_uid()
      assert launches(ctx) == 1

      real_id(ctx)
      expected = String.to_integer(os_answer(ctx, "-u"))
      assert {:ok, ^expected} = Human.current_uid()
      assert launches(ctx) == 2
    end

    test "current_uid/0: `id` missing → {:uid_unresolved, _}, retried once it is back", ctx do
      System.put_env("PATH", ctx.tmp)

      assert {:error, {:uid_unresolved, {:error, {:exit, {:enoent, "id"}}}}} =
               Human.current_uid()

      real_id(ctx)
      assert {:ok, _} = Human.current_uid()
      assert launches(ctx) == 1
    end

    test "current/0: `id` failing → {:human_unresolved, _}, the next call asks again", ctx do
      stage_id(ctx, "exit 3")

      assert {:error, {:human_unresolved, {:ok, {_, 3}}}} = Human.current()

      assert_raise RuntimeError, ~r/^Fleet\.Credentials\.Human: current user unresolvable/, fn ->
        Human.current!()
      end

      assert launches(ctx) == 2

      real_id(ctx)
      expected = os_answer(ctx, "-un")
      assert {:ok, ^expected} = Human.current()
      assert launches(ctx) == 3
    end
  end
end
