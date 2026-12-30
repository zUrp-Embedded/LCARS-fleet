defmodule Fleet.Pilot.IncidentRegistry.EscalationTest do
  @moduledoc """
  Checks marker reuse, the awaits_arch_stuck kind and the assignment to the forge's admins.
  Readback tests do not exercise concurrent creation or transport ambiguity.
  """
  use ExUnit.Case, async: false

  describe "Escalation idempotency (create is not idempotent, readback is)" do
    alias Fleet.Pilot.IncidentRegistry.Escalation

    test "an OPEN issue already carrying this occurrence's marker → reused, NO duplicate create" do
      me = self()
      sig = "wake:issue-7-engineer:dead"

      # The forge already holds the issue (a create that timed-out-after-commit, or a concurrent
      # escalation): the marker in its body is the idempotency key. create_issue must NOT be called.
      marker = "<!-- lcars-incident:#{sig} -->"

      result =
        Escalation.escalate(:reroll_failed, "issue-7-engineer", :dead, sig,
          list_issues_fun: fn _repo, _opts ->
            {:ok, [%{"number" => 42, "body" => "prior incident\n#{marker}\n"}]}
          end,
          create_issue_fun: fn _r, _t, _b, _o ->
            send(me, :created)
            {:ok, 999}
          end,
          add_label_fun: fn _r, num, _lbl, _o ->
            send(me, {:label, num})
            {:ok, :added}
          end
        )

      assert {:ok, 42} = result
      refute_received :created
      assert_received {:label, 42}
    end

    test "no open issue carries the marker → create as before" do
      me = self()
      sig = "wake:issue-9-engineer:dead"

      result =
        Escalation.escalate(:reroll_failed, "issue-9-engineer", :dead, sig,
          list_issues_fun: fn _repo, _opts -> {:ok, [%{"number" => 1, "body" => "unrelated"}]} end,
          create_issue_fun: fn _r, _t, _b, _o ->
            send(me, :created)
            {:ok, 7}
          end,
          add_label_fun: fn _r, _num, _lbl, _o -> {:ok, :added} end
        )

      assert {:ok, 7} = result
      assert_received :created
    end

    test "an UNREADABLE listing does NOT suppress the alarm → create (fail-closed toward escalating)" do
      me = self()

      result =
        Escalation.escalate(
          :reroll_failed,
          "issue-3-engineer",
          :dead,
          "wake:issue-3-engineer:dead",
          list_issues_fun: fn _repo, _opts -> {:error, :forge_down} end,
          create_issue_fun: fn _r, _t, _b, _o ->
            send(me, :created)
            {:ok, 5}
          end,
          add_label_fun: fn _r, _num, _lbl, _o -> {:ok, :added} end
        )

      assert {:ok, 5} = result
      assert_received :created
    end
  end

  describe "every kind that fires has a describe clause" do
    alias Fleet.Pilot.IncidentRegistry.Escalation

    # Drain tests stub escalate_fun; call real escalation here to catch a missing
    # kind_describe clause.
    test ":awaits_arch_stuck opens an issue instead of crashing on kind_describe" do
      pid = self()

      opts = [
        list_issues_fun: fn _r, _o -> {:ok, []} end,
        create_issue_fun: fn _r, title, _body, _o ->
          send(pid, {:title, title})
          {:ok, 91}
        end,
        add_label_fun: fn _r, _n, _l, _o -> {:ok, :added} end
      ]

      assert {:ok, 91} =
               Escalation.escalate(
                 :awaits_arch_stuck,
                 "o/r#7",
                 {:remove_label_failed, :forge_write_down},
                 "awaits_arch_stuck:o/r#7",
                 opts
               )

      assert_received {:title, title}
      assert title =~ "awaits-arch"
    end
  end

  # ⚖ capitaine, 2026-10-04 : le siège est le root de la machine, il n'intervient pas dans LCARS ;
  # ce sont les admins au sens forge qui font le job. Beta : `pilot.assignee` n'était posé que par
  # l'init du conteneur, l'installation hôte n'en avait pas — 11 issues système sans personne.
  describe "l'assignation va aux ADMINS de la forge — lus sur la forge, jamais un nom en dur" do
    alias Fleet.Pilot.IncidentRegistry.Escalation

    defmodule Forge do
      # La protection de tool_request nomme la team approbatrice ; ses membres sont les admins.
      @behaviour Plug
      @impl Plug
      def init(routes), do: routes

      @impl Plug
      def call(conn, routes) do
        {status, body} = Map.get(routes, conn.request_path, {404, %{"message" => "not found"}})

        conn
        |> Plug.Conn.put_resp_header("content-type", "application/json")
        |> Plug.Conn.send_resp(status, JSON.encode!(body))
      end
    end

    defp escalate_opts(pid, extra) do
      [
        list_issues_fun: fn _r, _o -> {:ok, []} end,
        create_issue_fun: fn _r, _t, _b, iopts ->
          send(pid, {:create, iopts})
          {:ok, 5}
        end,
        add_label_fun: fn _r, _n, _l, _o -> {:ok, :added} end
      ] ++ extra
    end

    defp forge(routes),
      do: [base_url: "http://fake.test", token: "t", req_options: [plug: {Forge, routes}]]

    test "lus sur la forge : la team qui signe tool_request, et ses membres en assignees" do
      routes = %{
        "/api/v1/repos/lcars/_ops/branch_protections/tool_request" =>
          {200, %{"approvals_whitelist_teams" => ["admins"]}},
        "/api/v1/orgs/lcars/teams" => {200, [%{"id" => 3, "name" => "admins"}]},
        "/api/v1/teams/3/members" => {200, [%{"login" => "zed"}, %{"login" => "alba"}]}
      }

      assert {:ok, 5} =
               Escalation.escalate(
                 :recurrence,
                 "s",
                 :r,
                 "sig-a",
                 escalate_opts(self(), repo: "lcars/_ops", forge_opts: forge(routes))
               )

      assert_received {:create, iopts}
      assert iopts[:assignees] == ["alba", "zed"]
    end

    test "admins illisibles : l'alarme part quand même, SANS assignee, en UN appel, et c'est dit" do
      pid = self()

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, 5} =
                   Escalation.escalate(
                     :recurrence,
                     "s",
                     :r,
                     "sig-b",
                     escalate_opts(pid, repo: "lcars/_ops", forge_opts: forge(%{}))
                   )
        end)

      assert_received {:create, iopts}
      refute Keyword.has_key?(iopts, :assignees)
      refute_received {:create, _}
      assert log =~ "les admins de lcars/_ops n'ont pas pu être lus"
    end

    test "une team sans membre, c'est aucun admin : sans assignee, et c'est dit" do
      pid = self()

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, 5} =
                   Escalation.escalate(
                     :recurrence,
                     "s",
                     :r,
                     "sig-c",
                     escalate_opts(pid, admins_fun: fn _repo -> {:ok, []} end)
                   )
        end)

      assert_received {:create, iopts}
      refute Keyword.has_key?(iopts, :assignees)
      assert log =~ "n'ont pas pu être lus"
    end

    test "une issue déjà ouverte est réutilisée : les admins ne sont pas relus" do
      marker = "<!-- lcars-incident:sig-d -->"

      assert {:ok, 9} =
               Escalation.escalate(:recurrence, "s", :r, "sig-d",
                 list_issues_fun: fn _r, _o -> {:ok, [%{"number" => 9, "body" => marker}]} end,
                 create_issue_fun: fn _r, _t, _b, _o -> flunk("no create on reuse") end,
                 add_label_fun: fn _r, _n, _l, _o -> {:ok, :added} end,
                 admins_fun: fn _repo -> flunk("admins read on reuse") end
               )
    end

    test "aucun login en dur ne survit dans ce module" do
      # Check the assignment syntax rather than a blacklist of known account names.
      # This source regex is a guard against literals, not a full data-flow proof.
      src = File.read!("lib/fleet/pilot/incident_registry/escalation.ex")

      suspects =
        for {l, i} <- Enum.with_index(String.split(src, "\n"), 1),
            not String.starts_with?(String.trim(l), "#"),
            Regex.match?(
              ~r/(assignees?|login|owner|account)\s*[:=>]+\s*(\[\s*)?"[a-z][a-z0-9_-]{2,}"/,
              l
            ),
            do: "#{i}: #{String.trim(l)}"

      assert suspects == [],
             "un login en dur est revenu dans ce module — les admins se LISENT sur la forge, ils " <>
               "ne se nomment pas :\n" <> Enum.join(suspects, "\n")
    end
  end
end
