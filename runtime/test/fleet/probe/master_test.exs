defmodule Fleet.Probe.MasterTest do
  @moduledoc """
  What a probe receives under `master` (`Fleet.Probe.Master`): the live probe of the list that
  declares the role with a depot URL, the oldest taking first; none when no probe declares it.
  """
  use ExUnit.Case, async: true

  alias Fleet.Probe.Master

  @url "http://192.168.1.20:10090/depot/"

  defp entry(name, description), do: %{name: name, description: description}

  defp role(url, since) do
    %{"master" => %{"role" => true, "url" => url, "depuis_epoch" => since}}
  end

  test "no entry declares the role: no master" do
    lifted = entry("a", %{"master" => %{"role" => false}})
    entries = [lifted, entry("b", %{"hostname" => "b"})]
    assert Master.of_fleet(entries) == %{"probe" => nil, "url" => nil, "autres" => []}
    assert Master.of_fleet([]) == %{"probe" => nil, "url" => nil, "autres" => []}
  end

  test "the oldest taking is the master; a taking without a date comes after the dated ones" do
    entries = [
      entry("sans-date", %{"master" => %{"role" => true, "url" => @url}}),
      entry("tard", role("http://10.0.0.2:10090/depot/", 200)),
      entry("tot", role(@url, 100))
    ]

    assert Master.of_fleet(entries) == %{
             "probe" => "tot",
             "url" => @url,
             "autres" => ["tard", "sans-date"]
           }
  end

  test "a URL not of the depot's form is no claim; an IPv6 address in brackets is one" do
    for url <- [
          "https://192.168.1.20:10090/depot/",
          "http://192.168.1.20/depot/",
          "http://192.168.1.20:10090/partage/",
          "http://192.168.1.20:10090/depot/../etc",
          "http://a b:1/depot/",
          42
        ] do
      assert Master.claim(role(url, 1)) == nil, inspect(url)
    end

    assert Master.claim(role("http://[fe80::1]:10090/depot/", 7)) ==
             {"http://[fe80::1]:10090/depot/", 7}
  end
end
