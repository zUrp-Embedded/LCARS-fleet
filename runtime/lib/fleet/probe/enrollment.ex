defmodule Fleet.Probe.Enrollment do
  @moduledoc """
  The enrollment codes of this human's fleet: a 4-digit decimal code, single use, valid 15 minutes,
  that a probe exchanges for its forge token `probe-<name>` in its first call to the deck (D14).

  WHO HOLDS A CODE IS WHO THE PROBE JOINS. The human asks for a code (`lcars probe enroll`, the
  control socket); this runtime — the human's own — keeps it, and is the one that forges the token
  when the code comes back, through `probe-token.sock` (`Fleet.Probe.TokenDoor`), which admits the
  humans of the `humans` team only. The deck never forges: it only relays the code to the runtime
  that holds it (`Fleet.Probe.Door`, `/enroll/*`), and the fleet it answers is the one it asked.

  ⚠ THE CODES LIVE IN MEMORY ONLY. A restarted runtime has lost its codes, and the human asks for
  another: the accepted cost of a 15-minute code. Nothing here is logged with its code.

  A code's states, as `check/2` reports them:

    * `:live` — issued less than 15 minutes ago, never exchanged;
    * `:used` — exchanged once: refused ever after, nothing forged;
    * `:expired` — 15 minutes or more after its issue (checked on READ, against the clock: 14 min
      59 s is live, 15 min is not);
    * `:void` — cancelled by the deck because two fleets held the same code at once
      (`void/2`); the human asks for another;
    * `:unknown` — never issued here, or forgotten.

  A code issued is never drawn again while this runtime remembers it (any state), so a fleet never
  holds the same code twice. Entries older than one hour are forgotten at the next issue: that is
  the only bound, and it is enough — codes are issued by a human's gesture.

  No attempt limit, no brute-force guard beyond single use and expiry (D28, « pas besoin d'être
  RSA-proof »).

  The probe chooses its name at the exchange; the code fixes none.
  """

  use GenServer

  require Logger

  alias Fleet.Probe.TokenDoor

  @ttl_ms 15 * 60 * 1000
  @keep_ms 60 * 60 * 1000
  @codes 10_000
  # The mint asks the forge three times over (delete, create, verify), each bounded on the
  # authority's side; the call waits a little longer than the door itself.
  @redeem_timeout_ms TokenDoor.timeout_ms() + 5_000

  @type state_of_code :: :live | :used | :expired | :void | :unknown
  @type grant :: %{token: String.t(), fleet: String.t(), name: String.t()}

  @doc "How long a code lives after its issue, in milliseconds."
  @spec ttl_ms() :: pos_integer()
  def ttl_ms, do: @ttl_ms

  @doc """
  Options: `:name` (default `#{inspect(__MODULE__)}`; `nil` for an unnamed instance), `:clock` (a
  zero-arity function returning milliseconds, default `System.os_time/1`), `:mint` (a function of
  the probe's name returning `{:ok, token}` or `{:error, cause}`, default `TokenDoor.mint/1`) and
  `:fleet` (the login of this fleet's human, default `Fleet.Probe.Application.fleet/0`).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  Issues a new code: `{:ok, %{code: "0427", issued_at_ms: t, expires_at_ms: t + 15 min}}`. The
  code is four decimal digits, leading zeros kept.
  """
  @spec issue(GenServer.server()) ::
          {:ok, %{code: String.t(), issued_at_ms: integer(), expires_at_ms: integer()}}
          | {:error, :no_code_free}
  def issue(server) do
    with {:ok, issued} <- GenServer.call(server, :issue) do
      Logger.info("Probe: enrollment code issued, valid #{div(@ttl_ms, 60_000)} min")
      {:ok, issued}
    end
  end

  @doc "The state of `code` in this fleet, without touching it."
  @spec check(GenServer.server(), String.t()) :: state_of_code()
  def check(server, code), do: GenServer.call(server, {:check, code})

  @doc """
  Exchanges a live `code` for the token `probe-<name>`: marks the code used and returns the grant
  — `%{token, fleet, name}` — once the token is minted. Refusals, each with nothing minted:
  `:unknown_code`, `:code_used`, `:code_expired`, `:code_void`. A mint that fails returns
  `{:mint_failed, cause}` and LEAVES THE CODE LIVE: the probe may try again with it.
  """
  @spec redeem(GenServer.server(), String.t(), String.t()) ::
          {:ok, grant()} | {:error, atom() | {:mint_failed, term()}}
  def redeem(server, code, name) do
    case GenServer.call(server, {:redeem, code, name}, @redeem_timeout_ms) do
      {:ok, grant} = ok ->
        Logger.info("Probe: probe #{name} enrolled in fleet #{grant.fleet} by code")
        ok

      {:error, cause} = refusal ->
        Logger.warning("Probe: enrollment of probe #{name} refused (#{inspect(cause)})")
        refusal
    end
  end

  @doc "Cancels `code` if it is live (two fleets held it at once). Always `:ok`."
  @spec void(GenServer.server(), String.t()) :: :ok
  def void(server, code), do: GenServer.call(server, {:void, code})

  @impl GenServer
  def init(opts) do
    {:ok,
     %{
       codes: %{},
       clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
       mint: Keyword.get(opts, :mint, &TokenDoor.mint/1),
       fleet: Keyword.get_lazy(opts, :fleet, &Fleet.Probe.Application.fleet/0)
     }}
  end

  @impl GenServer
  def handle_call(:issue, _from, state) do
    now = state.clock.()
    codes = Map.reject(state.codes, fn {_code, e} -> now - e.issued_at_ms >= @keep_ms end)

    if map_size(codes) >= @codes do
      {:reply, {:error, :no_code_free}, %{state | codes: codes}}
    else
      code = draw(codes)
      codes = Map.put(codes, code, %{issued_at_ms: now, status: :live})
      issued = %{code: code, issued_at_ms: now, expires_at_ms: now + @ttl_ms}
      {:reply, {:ok, issued}, %{state | codes: codes}}
    end
  end

  def handle_call({:check, code}, _from, state) do
    {:reply, state_of(state, code), state}
  end

  def handle_call({:redeem, code, name}, _from, state) do
    case state_of(state, code) do
      :live -> mint(state, code, name)
      :unknown -> {:reply, {:error, :unknown_code}, state}
      :used -> {:reply, {:error, :code_used}, state}
      :expired -> {:reply, {:error, :code_expired}, state}
      :void -> {:reply, {:error, :code_void}, state}
    end
  end

  def handle_call({:void, code}, _from, state) do
    case state_of(state, code) do
      :live -> {:reply, :ok, put_in(state, [:codes, code, :status], :void)}
      _other -> {:reply, :ok, state}
    end
  end

  # Inside the server, so two calls presenting one code cannot both mint: the second finds it used.
  defp mint(state, code, name) do
    case state.mint.(name) do
      {:ok, token} ->
        grant = %{token: token, fleet: state.fleet, name: name}
        {:reply, {:ok, grant}, put_in(state, [:codes, code, :status], :used)}

      {:error, cause} ->
        {:reply, {:error, {:mint_failed, cause}}, state}
    end
  end

  defp state_of(state, code) do
    case Map.fetch(state.codes, code) do
      :error -> :unknown
      {:ok, %{status: :live, issued_at_ms: t}} -> if expired?(state, t), do: :expired, else: :live
      {:ok, %{status: status}} -> status
    end
  end

  defp expired?(state, issued_at_ms), do: state.clock.() - issued_at_ms >= @ttl_ms

  # A code this runtime does not remember, drawn at random; called only while one is free.
  defp draw(codes) do
    code = format(:rand.uniform(@codes) - 1)
    if Map.has_key?(codes, code), do: draw(codes), else: code
  end

  defp format(n), do: n |> Integer.to_string() |> String.pad_leading(4, "0")
end
