defmodule Fleet.Probe.Master do
  @moduledoc """
  The master of the fleet's probes, given to each of them in the answer to every call
  (`Fleet.Probe.Door`, `POST /poll`): the one probe that serves the file depot of the LAN, and the
  URL of that depot.

  A probe's agent takes the role by a local gesture (`superviseur.py master pose`, never on
  Windows); its supervisor then puts it in the description it sends:

      "master" => %{"role" => true, "url" => "http://<address>:<port>/depot/",
                    "depuis_epoch" => <epoch of the taking>}

  The URL is the probe's own address on its route to the deck, its port and the depot's route —
  nothing in this runtime or in the probe's code names an address. The answer, under `master`:

      %{"probe" => "<name>" | nil, "url" => "<depot URL>" | nil, "autres" => ["<name>", ...]}

  `probe` and `url` are `nil` when no live probe of the list declares the role — so a probe knows
  there is no master as well as which one there is. A probe without mDNS (Windows) learns it this
  way like the others.

  ONE MASTER, ELECTED BY THE OLDEST TAKING. The probe's gesture refuses the role when the master it
  last heard of is another probe; two probes that take it within the same call window still both
  declare it. The one that took it first (`depuis_epoch`, then its name) is the master; the others
  are listed under `autres`, and their agents see it. The set is THIS fleet's list
  (`Fleet.Probe.Registry.list/1`): a probe that went quiet leaves it after its expiry, and its role
  with it.

  A declaration whose URL is not of the depot's form (`http://<address>:<port>/depot/`) is not one.
  """

  @url_rx ~r"\Ahttp://(\[[0-9A-Fa-f:.]{2,45}\]|[A-Za-z0-9.-]{1,253}):[0-9]{1,5}/depot/\z"

  @type answer :: %{required(String.t()) => String.t() | nil | [String.t()]}

  @doc "What every probe receives under `master`, given the live entries of the list."
  @spec of_fleet([map()]) :: answer()
  def of_fleet(entries) do
    claims =
      entries
      |> Enum.flat_map(fn e ->
        case claim(e.description) do
          nil -> []
          {url, since} -> [%{name: e.name, url: url, since: since}]
        end
      end)
      |> Enum.sort_by(&{&1.since, &1.name})

    case claims do
      [] ->
        %{"probe" => nil, "url" => nil, "autres" => []}

      [first | rest] ->
        others = Enum.map(rest, & &1.name)
        %{"probe" => first.name, "url" => first.url, "autres" => others}
    end
  end

  @doc """
  A description's claim to the role: `{url, since}` — `since` the epoch of the taking, or `nil` when
  the description does not say it (such a claim comes after every dated one) — or `nil`.
  """
  @spec claim(term()) :: {String.t(), non_neg_integer() | nil} | nil
  def claim(%{"master" => %{"role" => true, "url" => url} = role}) when is_binary(url) do
    if Regex.match?(@url_rx, url), do: {url, since(role["depuis_epoch"])}
  end

  def claim(_description), do: nil

  defp since(t) when is_integer(t) and t >= 0, do: t
  defp since(_), do: nil
end
