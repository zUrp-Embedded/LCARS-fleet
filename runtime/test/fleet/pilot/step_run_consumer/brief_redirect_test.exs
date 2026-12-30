defmodule Fleet.Pilot.StepRunConsumer.BriefRedirectTest do
  use ExUnit.Case, async: true

  alias Fleet.Forge.Protocol
  alias Fleet.Pilot.StepRunConsumer.BriefRedirect

  # The forge as the lineage reads it: issue bodies and threads, carried by the opts.
  defmodule LineageForge do
    def get_issue(_repo, n, opts) do
      case Map.fetch(Keyword.fetch!(opts, :bodies), n) do
        {:ok, :unreadable} -> {:error, {:http, 500, "boom"}}
        {:ok, body} -> {:ok, %{"number" => n, "body" => body}}
        :error -> {:error, :not_found}
      end
    end

    def list_comments(_repo, n, opts),
      do: {:ok, Enum.map(Map.get(Keyword.fetch!(opts, :threads), n, []), &%{"body" => &1})}
  end

  @sent_back Protocol.await_marker("scoper", "brief_redirect")

  defp supersedes(k), do: "brief\n\n---\n" <> Protocol.supersedes_line(k)

  defp route(n, bodies, threads),
    do: BriefRedirect.route(LineageForge, "fleet/alpha", n, bodies: bodies, threads: threads)

  test "a first brief sent back is a rewrite, rank 1" do
    assert {:rewrite, 1} = route(5, %{5 => "brief"}, %{})
  end

  test "the rewrite of a brief sent back, sent back again, is rank 2 — the cap" do
    assert BriefRedirect.cap() == 2
    assert {:rewrite, 2} = route(6, %{6 => supersedes(5), 5 => "brief"}, %{5 => [@sent_back]})
  end

  test "beyond the cap, the redirect escalates with its lineage, oldest first" do
    bodies = %{7 => supersedes(6), 6 => supersedes(5), 5 => "brief"}
    threads = %{6 => [@sent_back], 5 => ["un avis", @sent_back]}

    assert {:escalate, {:lineage, [5, 6, 7]}} = route(7, bodies, threads)
  end

  test "an ancestor superseded for another reason ends the lineage" do
    bodies = %{7 => supersedes(6), 6 => supersedes(5), 5 => "brief"}
    threads = %{6 => [Protocol.await_marker("scoper", "escalate_user")], 5 => [@sent_back]}

    assert {:rewrite, 1} = route(7, bodies, threads)
  end

  test "an unreadable lineage escalates: the human decides rather than a loop running on" do
    assert {:escalate, {:unreadable, {:http, 500, "boom"}}} = route(7, %{7 => :unreadable}, %{})
  end

  test "the leads say the rank, or the lineage handed to the human" do
    assert BriefRedirect.rank_line(1) =~ "Renvoi 1/2"
    assert BriefRedirect.escalation_lead({:lineage, [5, 6, 7]}) =~ "#5 → #6 → #7"
    assert BriefRedirect.escalation_lead({:unreadable, :x}) =~ "ton humain tranche"
  end
end
