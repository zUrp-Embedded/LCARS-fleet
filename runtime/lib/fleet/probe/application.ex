defmodule Fleet.Probe.Application do
  @moduledoc """
  Supervises the probe list (`Fleet.Probe.Registry`), the enrollment codes
  (`Fleet.Probe.Enrollment`) and their door for the deck (`Fleet.Probe.Door`) on
  `<console_sock_root>/<human>/probe.sock`.

  THE DOOR OPENS TO THE DECK BY THE MECHANISM THE OBSERVATION DECK ALREADY USES, and by no other:
  the per-human directory is `2710 <human>:lcars-console` (`deploy/system.manifest`, made by
  `console.sh`), so its setgid bit gives the socket the console group, and the listener's `0660`
  lets that group in. The landing receives `lcars-console` at exec and nobody receives it by
  membership — no new group, no new manifest entry, no grant. The control socket (`0600`) is not
  involved.

  The registry and the codes always run; the listener is gated by `:probe_start_listener` (off in `:test`,
  where dedicated tests start isolated instances).
  """

  use Supervisor

  @spec start_link(term()) :: Supervisor.on_start()
  def start_link(init_arg \\ []) do
    Supervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @impl Supervisor
  def init(_init_arg) do
    children = [Fleet.Probe.Registry, Fleet.Probe.Enrollment | listener_children()]
    Supervisor.init(children, strategy: :one_for_one, max_restarts: 3, max_seconds: 60)
  end

  @doc "The door's UNIX listener, unless `:probe_start_listener` is false."
  @spec listener_children() :: [{module(), keyword()}]
  def listener_children do
    if Application.get_env(:lcars_fleet, :probe_start_listener, true) do
      door = [id: :probe_door, plug: Fleet.Probe.Door, socket: socket()]
      [{Fleet.EventRouter.UnixListener, door}]
    else
      []
    end
  end

  @doc """
  `<console_sock_root>/<human>/probe.sock` — the observation deck's directory
  (`Fleet.Observation.Application.deck_socket/0`, which a test holds equal), the deck's
  `probe_socket_for/1` on the other side.
  """
  @spec socket() :: String.t()
  def socket do
    root = Application.get_env(:lcars_fleet, :console_sock_root, "/run/lcars/console")
    Path.join([root, fleet(), "probe.sock"])
  end

  @doc """
  The login of the human who runs this BEAM: the fleet a probe joins when it exchanges a code
  issued here (`Fleet.Probe.Enrollment`), and the directory of the door.
  """
  @spec fleet() :: String.t()
  def fleet do
    case System.get_env("USER") do
      nil -> System.get_env("LOGNAME", "lcars")
      user -> user
    end
  end
end
