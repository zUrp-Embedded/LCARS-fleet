defmodule Fleet.Probe.Door do
  @moduledoc """
  The door of this runtime for the seat's deck, served on `probe.sock` beside the observation deck's
  socket: the deck hands it a probe's call once it has checked the probe's token, and relays to it
  the exchange of an enrollment code.

  TWO KINDS OF ROUTE, and neither deposits an order. Depositing an order is NOT a route of this
  door: the socket opens to the deck's console group, and ordering a probe is the architect's
  gesture (`Fleet.Probe.enqueue/4`). The observation deck stays read-only; the control socket
  stays closed to the deck.

  `POST /poll` — the probe's call. The request (JSON):

      {"name": "pi-bench", "description": {...}, "results": [{"id": "…", "ok": true, "sortie": "…"}],
       "wait_ms": 50000}

  `name` is `[a-z0-9-]{1,32}` (the form of the probe's token name); `description` an object, kept as
  sent (its bound is the deck's, 64 KiB — this door only caps the whole body at 1 MiB); `results` at
  most 16, each `id` a string, `ok` a boolean, `sortie` a string of at most 16 KiB; `wait_ms`
  0..55000, default 50000 (under Cowboy's 60 s idle timeout).

  Answers `200 {"orders": [{"id", "verb", "args"}], "syncthing": {"dossier", "pairs"}, "master":
  {"probe", "url", "autres"}}` — `orders` empty when the wait ran out; `syncthing` the folder and the
  peers this probe's Syncthing shares it with (`Fleet.Probe.Syncthing`); `master` the probe that
  serves the fleet's file depot and its URL, or none (`Fleet.Probe.Master`); both read from the list
  when the call is answered — or a refusal
  `{"error": <cause>}`: 400 `bad_request` · `bad_name` · `bad_description` · `bad_results` ·
  `bad_wait`, 413 `too_big`, 429 `too_many_probes`.

  `POST /enroll/check`, `/enroll/redeem`, `/enroll/void` — the exchange of a code
  (`Fleet.Probe.Enrollment`), in the deck's three steps: it asks every fleet whether it holds the
  code, redeems it in the one fleet that does, and voids it where two do. Requests
  `{"code": "0427"}` (four decimal digits), plus `"name"` for `redeem`.

    * `check` answers `200 {"state": "live" | "used" | "expired" | "void" | "unknown"}` and touches
      nothing;
    * `redeem` answers `200 {"token", "fleet", "name"}` — the token `probe-<name>` minted by
      `probe-token.sock`, and the login of this fleet's human — or a refusal, nothing minted:
      404 `unknown_code`, 409 `code_used`, 410 `code_expired` · `code_void`, 502 `mint_failed`
      (with `"detail"`, the door's cause; the code stays live);
    * `void` answers `200 {"state": <state before>}`.

  Their malformed requests: 400 `bad_request` · `bad_code` · `bad_name`.

  ⚠ THE TOKEN A PROBE PRESENTS NEVER CROSSES THIS DOOR. The deck keeps it to itself (it only asks
  the forge who carries it); nothing here would know what to do with one, and the list never holds
  one. The only token that crosses is the one `redeem` MINTS, once, outward to the deck, which
  hands it to the probe that presented the code.
  """
  # The door's options (the registry, for tests) reach the route through `conn.assigns`.
  use Plug.Router, copy_opts_to_assign: :door_opts

  alias Fleet.Probe.{Enrollment, Master, Registry, Syncthing}

  @max_body 1_048_576
  @max_results 16
  @max_id_bytes 64
  @max_sortie_bytes 16_384
  @default_wait_ms 50_000
  @max_wait_ms 55_000
  @name_rx ~r/\A[a-z0-9-]{1,32}\z/
  @code_rx ~r/\A[0-9]{4}\z/

  plug(:match)
  plug(:dispatch)

  post "/poll" do
    server = Keyword.get(conn.assigns.door_opts, :registry, Registry)

    with {:ok, raw, conn} <- read_all(conn),
         {:ok, req} <- decode(raw),
         {:ok, call} <- validate(req) do
      case Registry.poll(server, call.name, call.description, call.results, call.wait_ms) do
        {:ok, orders} ->
          entries = Registry.list(server)
          peers = Syncthing.for_probe(entries, call.name)
          json(conn, 200, %{orders: orders, syncthing: peers, master: Master.of_fleet(entries)})

        {:error, cause} ->
          json(conn, 429, %{error: cause})
      end
    else
      {:error, :too_big, conn} -> json(conn, 413, %{error: :too_big})
      {:error, cause} -> json(conn, 400, %{error: cause})
    end
  end

  post "/enroll/check" do
    enroll(conn, fn server, code, _req ->
      {200, %{state: Enrollment.check(server, code)}}
    end)
  end

  post "/enroll/redeem" do
    enroll(conn, fn server, code, req ->
      with {:ok, name} <- name(req["name"]) do
        redeemed(Enrollment.redeem(server, code, name))
      end
    end)
  end

  post "/enroll/void" do
    enroll(conn, fn server, code, _req ->
      before = Enrollment.check(server, code)
      :ok = Enrollment.void(server, code)
      {200, %{state: before}}
    end)
  end

  match _ do
    json(conn, 404, %{error: "probe door route not found"})
  end

  @doc "The door's default wait for an open call, in milliseconds."
  @spec default_wait_ms() :: pos_integer()
  def default_wait_ms, do: @default_wait_ms

  # The common half of the three enrollment routes: the body, the code, then the step.
  defp enroll(conn, step) do
    server = Keyword.get(conn.assigns.door_opts, :enrollment, Enrollment)

    with {:ok, raw, conn} <- read_all(conn),
         {:ok, req} <- decode(raw),
         {:ok, code} <- code(req["code"]) do
      case step.(server, code, req) do
        {:error, cause} -> json(conn, 400, %{error: cause})
        {status, payload} -> json(conn, status, payload)
      end
    else
      {:error, :too_big, conn} -> json(conn, 413, %{error: :too_big})
      {:error, cause} -> json(conn, 400, %{error: cause})
    end
  end

  defp redeemed({:ok, grant}), do: {200, grant}
  defp redeemed({:error, :unknown_code}), do: {404, %{error: :unknown_code}}
  defp redeemed({:error, :code_used}), do: {409, %{error: :code_used}}
  defp redeemed({:error, :code_expired}), do: {410, %{error: :code_expired}}
  defp redeemed({:error, :code_void}), do: {410, %{error: :code_void}}

  defp redeemed({:error, {:mint_failed, cause}}),
    do: {502, %{error: :mint_failed, detail: mint_detail(cause)}}

  defp mint_detail({:refused, cause}) when is_binary(cause), do: cause
  defp mint_detail(cause) when is_atom(cause), do: Atom.to_string(cause)
  defp mint_detail(_cause), do: "unknown"

  defp code(c) when is_binary(c) do
    if Regex.match?(@code_rx, c), do: {:ok, c}, else: {:error, :bad_code}
  end

  defp code(_), do: {:error, :bad_code}

  defp read_all(conn) do
    case Plug.Conn.read_body(conn, length: @max_body) do
      {:ok, raw, conn} -> {:ok, raw, conn}
      {:more, _partial, conn} -> {:error, :too_big, conn}
      {:error, _reason} -> {:error, :bad_request}
    end
  end

  defp decode(raw) do
    case Jason.decode(raw) do
      {:ok, %{} = req} -> {:ok, req}
      _ -> {:error, :bad_request}
    end
  end

  defp validate(req) do
    with {:ok, name} <- name(req["name"]),
         {:ok, description} <- description(req["description"]),
         {:ok, results} <- results(Map.get(req, "results", [])),
         {:ok, wait_ms} <- wait(Map.get(req, "wait_ms", @default_wait_ms)) do
      {:ok, %{name: name, description: description, results: results, wait_ms: wait_ms}}
    end
  end

  defp name(n) when is_binary(n) do
    if Regex.match?(@name_rx, n), do: {:ok, n}, else: {:error, :bad_name}
  end

  defp name(_), do: {:error, :bad_name}

  defp description(%{} = d), do: {:ok, d}
  defp description(_), do: {:error, :bad_description}

  defp results(list) when is_list(list) and length(list) <= @max_results do
    Enum.reduce_while(list, {:ok, []}, fn r, {:ok, acc} ->
      case result(r) do
        {:ok, one} -> {:cont, {:ok, acc ++ [one]}}
        :error -> {:halt, {:error, :bad_results}}
      end
    end)
  end

  defp results(_), do: {:error, :bad_results}

  defp result(%{"id" => id, "ok" => ok, "sortie" => sortie})
       when is_binary(id) and byte_size(id) in 1..@max_id_bytes and is_boolean(ok) and
              is_binary(sortie) and byte_size(sortie) <= @max_sortie_bytes,
       do: {:ok, %{id: id, ok: ok, sortie: sortie}}

  defp result(_), do: :error

  defp wait(w) when is_integer(w) and w >= 0 and w <= @max_wait_ms, do: {:ok, w}
  defp wait(_), do: {:error, :bad_wait}

  defp json(conn, status, payload) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(payload))
  end
end
