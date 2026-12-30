defmodule Fleet.Test.ProbeTokenDouble do
  @moduledoc """
  A double of the authority's `probe-token.sock` (`serve_probe_token`, `catalogue-executor.py`):
  one line in, `<name>`, one line out — the token it FORGES for that name, or `FAIL:<cause>` — then
  the connection closes, as the service does. The real service, and its replacement of a token of
  the same name, are pinned by `runtime/test/services/catalogue-executor_probe_test.py`.

  Each token it forges is `jeton-<name>-<n>`, `n` counting the mints of this double, and every name
  it was asked is sent to the owner process as `{:probe_token_asked, name}`. `start/2` with
  `fail: cause` answers `FAIL:<cause>` instead.
  """

  use Boundary, deps: [], exports: []

  @doc """
  Listens on `path` (the caller points `:probe_token_socket` at it). Returns the listener, which
  `stop/1` closes. Options: `fail:` a cause to answer with, instead of a token.
  """
  @spec start(Path.t(), keyword()) :: :gen_tcp.socket()
  def start(path, opts \\ []) do
    _ = File.rm(path)

    {:ok, listen} =
      :gen_tcp.listen(0, [{:ifaddr, {:local, path}}, :binary, packet: :line, active: false])

    owner = self()
    fail = Keyword.get(opts, :fail)
    {:ok, _} = Task.start(fn -> loop(listen, owner, fail, 0) end)
    listen
  end

  @doc "Closes the listener."
  @spec stop(:gen_tcp.socket()) :: :ok
  def stop(listen) do
    _ = :gen_tcp.close(listen)
    :ok
  end

  @doc "The token this double forges for `name` at its `n`-th mint (0-based)."
  @spec token(String.t(), non_neg_integer()) :: String.t()
  def token(name, n), do: "jeton-#{name}-#{n}"

  defp loop(listen, owner, fail, n) do
    case :gen_tcp.accept(listen) do
      {:ok, conn} ->
        minted = serve(conn, owner, fail, n)
        loop(listen, owner, fail, n + minted)

      {:error, _closed} ->
        :ok
    end
  end

  defp serve(conn, owner, fail, n) do
    {answer, minted} =
      case :gen_tcp.recv(conn, 0, 5_000) do
        {:ok, line} ->
          name = String.trim_trailing(line, "\n")
          send(owner, {:probe_token_asked, name})
          if fail, do: {"FAIL:#{fail}", 0}, else: {token(name, n), 1}

        {:error, _} ->
          {"FAIL:bad_name", 0}
      end

    _ = :gen_tcp.send(conn, answer <> "\n")
    _ = :gen_tcp.close(conn)
    minted
  end
end
