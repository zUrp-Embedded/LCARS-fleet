defmodule Fleet.Probe do
  @moduledoc """
  The probes of this human's fleet: machines of the LAN outside the fleet, which call the deck
  like a runner and fetch their orders from it.

  A probe never receives a connection. It calls the seat's deck with its forge token, its name, its
  description and the results of the orders it ran; the deck checks the token and hands the call to
  THIS runtime through a dedicated door (`Fleet.Probe.Door`, `probe.sock` beside the observation
  deck's socket). The call stays open until an order arrives for that probe, or until its wait runs
  out (about 50 s): it is at once the announcement, the status and the order channel.

  The list lives in memory only (`Fleet.Probe.Registry`). A restarted runtime starts empty, by
  design: each probe is back after one call. An entry expires 150 s after its last call — the
  runtime writes `expires_at` when the call arrives, and expiry is checked on READ, never by a
  timer that sweeps.

  Three entry points, and they do not share a door:

    * `enqueue/4` — deposit an order (`start`, `stop`, `restart`, `status`, `update`), naming who
      gives it. A function, not a route of the probe door: that door is reachable by the deck's
      console group, and ordering a probe is the architect's gesture, never the deck's. Its two
      callers are the architects' MCP tool `probe_order` (the giver is the pod_id) and the human's
      control socket, `POST /api/probes/<name>/orders` behind `lcars probe` (the giver is
      `"human"`).
    * `list/0` — what `GET /api/probes` serves on the observation socket, read-only, and what the
      tool `probe_list` and `lcars probe list` show.
    * `enroll/0` — issue an enrollment code (`Fleet.Probe.Enrollment`): the human's gesture,
      `POST /api/probes/enroll` behind `lcars probe enroll`. A probe that presents the code to the
      deck within 15 minutes receives its forge token and joins THIS fleet; the deck relays the
      exchange to this runtime by the probe door, which mints the token through
      `probe-token.sock`.
  """

  use Boundary,
    deps: [
      Fleet.EventRouter,
      Plug,
      Plug.Builder,
      Plug.Conn,
      Plug.Conn.Unfetched,
      Plug.Conn.WrapperError,
      Plug.Router,
      Plug.Router.Utils
    ],
    exports: []

  alias Fleet.Probe.{Enrollment, Registry}

  @human "human"

  @doc "The verbs an order may carry (D7). Anything else is refused at deposit."
  @spec verbs() :: [String.t()]
  defdelegate verbs, to: Registry

  @doc "The giver of an order deposited through the human's control socket (`lcars probe`)."
  @spec human() :: String.t()
  def human, do: @human

  @doc """
  Deposits an order for the probe `name`, given by `ordered_by` — an architect's pod_id, or
  `human/0`. Returns `{:ok, order}` (`id`, `verb`, `args`), or `{:error, cause}` with a named
  cause: `:unknown_verb`, `:bad_args`, `:unknown_probe` (never called, or forgotten after a
  restart), `:probe_expired` (silent for more than 150 s), `:queue_full`. A refused order is not
  deposited.

  The giver stays in the order's entry of `list/0` (`ordered_by`) and in the log line each deposit
  writes. A probe whose call is open receives the order at once; otherwise at its next call.
  """
  @spec enqueue(String.t(), term(), term(), String.t()) ::
          {:ok, Registry.order()} | {:error, atom()}
  def enqueue(name, verb, args, ordered_by) do
    Registry.enqueue(registry(), name, verb, args, ordered_by)
  end

  @doc """
  A refusal of `enqueue/4` (or of `enroll/0`), as a sentence a reader acts on: what the cause
  means and what to do. The sentence is in French, without accents, like the `lcars probe` output
  that prints it; the callers render it beside the cause itself, which stays the machine's word.
  """
  @spec why(atom()) :: String.t()
  def why(:unknown_probe) do
    "aucune probe de ce nom n'a appele cette fleet depuis le demarrage du runtime — " <>
      "les noms qui l'ont fait sont dans la liste des probes"
  end

  def why(:probe_expired) do
    "cette probe est muette depuis plus de #{div(Registry.ttl_ms(), 1000)} s : elle a quitte " <>
      "la liste avec ses ordres, et y revient a son prochain appel"
  end

  def why(:unknown_verb), do: "le verbe n'est pas l'un de #{Enum.join(Registry.verbs(), ", ")}"
  def why(:bad_args), do: "args doit etre un objet JSON de 4 Kio au plus une fois encode"

  def why(:queue_full) do
    "cette probe a deja 16 ordres en attente : elle les prend a son prochain appel, " <>
      "puis la file a de nouveau de la place"
  end

  def why(:no_code_free), do: "tous les codes d'enregistrement sont pris : reessaie dans l'heure"
  def why(other), do: "refuse : #{inspect(other)}"

  @doc "The live probes (expired entries are not served), sorted by name."
  @spec list() :: [Registry.entry()]
  def list, do: Registry.list(registry())

  @doc """
  Issues an enrollment code held by this fleet: `{:ok, %{code, issued_at_ms, expires_at_ms}}`,
  four decimal digits, single use, valid 15 minutes. `{:error, :no_code_free}` when every code is
  taken (ten thousand issued within the hour).
  """
  @spec enroll() ::
          {:ok, %{code: String.t(), issued_at_ms: integer(), expires_at_ms: integer()}}
          | {:error, :no_code_free}
  def enroll, do: Enrollment.issue(enrollment())

  # Tests point the read side at an isolated registry; the runtime uses the named one.
  defp registry, do: Application.get_env(:lcars_fleet, :probe_registry, Registry)

  # Likewise for the codes.
  defp enrollment, do: Application.get_env(:lcars_fleet, :probe_enrollment, Enrollment)
end
