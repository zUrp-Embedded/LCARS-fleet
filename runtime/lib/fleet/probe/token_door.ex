defmodule Fleet.Probe.TokenDoor do
  @moduledoc """
  The client of the authority's `probe-token.sock` (`serve_probe_token` in
  `runtime/services/catalogue-executor.py`): this runtime asks it the forge token `probe-<name>`
  when a probe exchanges an enrollment code (`Fleet.Probe.Enrollment`).

  THE WIRE, one line each way:

      -> <name>\\n            [a-z0-9-]{1,32}
      <- <token>\\n           the token of `probe-<name>`; any token of that name is REPLACED
      <- FAIL:<cause>\\n      bad_name, not_a_worker, no_authority, no_seed, probe_refused, …

  The door names the caller from the kernel (`SO_PEERCRED`) and admits the humans of the `humans`
  team only: it answers this runtime because it runs under its human. The deck never reaches it —
  it is the seat's only piece exposed to the LAN.

  ⚠ THE TOKEN IS NEVER LOGGED, nor put in a refusal: `mint/1` returns it to its caller and that is
  all.
  """

  require Logger

  @default_socket "/run/lcars/authority/probe-token.sock"
  @connect_timeout_ms 5_000
  # The door asks the forge for membership, then deletes, creates and verifies the token.
  @reply_timeout_ms 60_000
  @token_rx ~r/\A[[:graph:]]{1,256}\z/

  @doc "How long a mint may take, connection and answer, in milliseconds."
  @spec timeout_ms() :: pos_integer()
  def timeout_ms, do: @connect_timeout_ms + @reply_timeout_ms

  @doc """
  The door's socket path: `:probe_token_socket` app config, then the built-in /run path.
  """
  @spec socket_path() :: Path.t()
  def socket_path, do: Application.get_env(:lcars_fleet, :probe_token_socket, @default_socket)

  @doc """
  Asks the door for the token `probe-<name>`. Returns `{:ok, token}`, or `{:error, cause}`:
  `{:refused, door_cause}` (the door's `FAIL:` token, as a string), `:token_door_off` (no socket,
  or nobody accepting), `:token_door_denied` (this account may not open it),
  `:token_door_unreachable` (no answer) or `:token_door_garbled`.
  """
  @spec mint(String.t()) :: {:ok, String.t()} | {:error, term()}
  def mint(name) when is_binary(name) do
    path = socket_path()

    case :gen_tcp.connect(
           {:local, path},
           0,
           [:binary, packet: :line, active: false],
           @connect_timeout_ms
         ) do
      {:ok, sock} ->
        try do
          ask(sock, name)
        after
          :gen_tcp.close(sock)
        end

      {:error, reason} ->
        Logger.error("Probe: #{path} unreachable (#{inspect(reason)}) — no probe token minted")
        {:error, connect_cause(reason)}
    end
  end

  defp ask(sock, name) do
    with :ok <- :gen_tcp.send(sock, name <> "\n"),
         {:ok, line} <- :gen_tcp.recv(sock, 0, @reply_timeout_ms) do
      reply(String.trim_trailing(line, "\n"))
    else
      {:error, reason} ->
        Logger.error("Probe: probe-token door gave no answer (#{inspect(reason)})")
        {:error, :token_door_unreachable}
    end
  end

  defp reply("FAIL:" <> cause), do: {:error, {:refused, cause}}

  defp reply(line) do
    if Regex.match?(@token_rx, line), do: {:ok, line}, else: {:error, :token_door_garbled}
  end

  defp connect_cause(:enoent), do: :token_door_off
  defp connect_cause(:econnrefused), do: :token_door_off
  defp connect_cause(:eacces), do: :token_door_denied
  defp connect_cause(_other), do: :token_door_unreachable
end
