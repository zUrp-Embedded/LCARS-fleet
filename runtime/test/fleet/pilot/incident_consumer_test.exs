defmodule Fleet.Pilot.IncidentConsumerTest.FakeForge do
  @moduledoc false
  # The forge calls of `IncidentConsumer.default_brake/4`, sent to the calling test process;
  # the process dictionary under this module names the call to fail.

  def add_label(_repo, n, label, _opts), do: answer(:add_label, {:forge, :add_label, n, label})

  def remove_label(_repo, n, label, _opts),
    do: answer(:remove_label, {:forge, :remove_label, n, label})

  def post_comment(_repo, n, body, _opts),
    do: answer(:post_comment, {:forge, :post_comment, n, body})

  defp answer(call, msg) do
    send(self(), msg)

    case Map.get(Process.get(__MODULE__, %{}), call, {:ok, :done}) do
      :raise -> raise "forge #{call} a leve"
      other -> other
    end
  end
end

defmodule Fleet.Pilot.IncidentConsumerTest do
  use ExUnit.Case, async: true

  alias Fleet.Pilot.IncidentConsumer

  # Direct events, synchronous callbacks and a local routing table isolate routing
  # from Bus delivery, global configuration and the registry's escalation policy.
  defp routing do
    %{
      {:spawner, :"pod.failed"} => %{
        action: :incident,
        incident: %{op: "pod", subject: "pod_id", escalate_kind: nil, forward: []}
      },
      {:spawner, :"wake.failed"} => %{
        action: :incident,
        incident: %{op: "wake", subject: "pod_id", escalate_kind: :sp_suspect, forward: [:pane]}
      },
      {:spawner, :"spawn.failed"} => %{
        action: :incident,
        incident: %{op: "spawn", subject: "cap_profile_name", escalate_kind: nil, forward: []}
      },
      {:workflow, :"workflow_map.failed"} => %{
        action: :incident,
        incident: %{
          op: "workflow_map",
          subject: "workflow_map",
          gate: :immediate,
          escalate_kind: :workflow_map_failed,
          forward: []
        }
      }
    }
  end

  defp start(record_fun, opts \\ []) do
    start_supervised!(
      {IncidentConsumer,
       [subscribe: false, record_fun: record_fun, routing_fun: fn -> routing() end] ++ opts}
    )
  end

  defp echo_fun do
    me = self()

    fn op, subject, reason, opts ->
      send(me, {:rec, op, subject, reason, opts})
      :recorded
    end
  end

  defp failed_event(type, payload),
    do: Fleet.Event.new(:spawner, type, payload: payload)

  describe "LE FREIN — la recurrence d'UN ticket et d'UN role, pas celle de la signature" do
    defp brake_spy do
      me = self()
      fn repo, number, detail -> send(me, {:brake, repo, number, detail}) end
    end

    @repo "fleet/demo"

    defp issue_pod(n, role), do: Fleet.PodId.for_issue(@repo, n, role)
    defp pr_pod(n, role), do: Fleet.PodId.for_pr(@repo, n, role)

    defp timeout(pod_id, issue_n, reason \\ "result_timeout") do
      failed_event(:"pod.failed", %{
        "pod_id" => pod_id,
        "repo" => @repo,
        "issue_id" => "issue-#{issue_n}",
        "reason" => reason
      })
    end

    # The registry answers what the per-role signature would: seen, cooldown elapsed (escalated)
    # or not (suppressed). The brake must not read it.
    defp start_with(outcome) do
      start(fn _op, _s, _r, _o -> outcome end, brake_fun: brake_spy())
    end

    test "critere 1 — UN delai depasse ne freine pas, meme si la signature recidive hors cooldown" do
      # One ticket per registry outcome; escalated is the signature seen with its cooldown elapsed.
      outcomes = %{
        issue_pod(41, "engineer") => {:escalated, 77},
        issue_pod(42, "engineer") => {:escalation_suppressed, 77},
        issue_pod(43, "engineer") => :recorded
      }

      pid = start(fn _op, pod, _r, _o -> Map.fetch!(outcomes, pod) end, brake_fun: brake_spy())

      for n <- [41, 42, 43], do: send(pid, timeout(issue_pod(n, "engineer"), n))

      refute_receive {:brake, _, _, _}, 200
    end

    test "critere 2 — le 3e delai depasse du meme ticket et du meme role freine, cooldown ou pas" do
      pid = start_with({:escalation_suppressed, 77})

      send(pid, timeout(issue_pod(42, "engineer"), 42))
      send(pid, timeout(issue_pod(42, "engineer"), 42))
      refute_receive {:brake, _, _, _}, 150

      send(pid, timeout(issue_pod(42, "engineer"), 42))

      assert_receive {:brake, "fleet/demo", 42, detail}, 500

      assert detail == %{
               reason: "result_timeout",
               role: "engineer",
               count: 3,
               pod_id: issue_pod(42, "engineer")
             }
    end

    test "critere 2 — un pod de PR compte pour le ticket de la PR (payload issue_id)" do
      pid = start_with(:recorded)

      for _ <- 1..3, do: send(pid, timeout(pr_pod(157, "qualifier"), 151))

      assert_receive {:brake, "fleet/demo", 151, %{role: "qualifier", count: 3}}, 500
    end

    test "critere 2 — le registre en panne n'empeche pas le frein" do
      pid = start_with({:record_failed, :down})

      for _ <- 1..3, do: send(pid, timeout(issue_pod(42, "engineer"), 42))

      assert_receive {:brake, "fleet/demo", 42, %{count: 3}}, 500
    end

    test "critere 3 — deux tickets du meme role, deux delais chacun : aucun frein" do
      pid = start_with({:escalated, 77})

      for n <- [42, 43], _ <- 1..2, do: send(pid, timeout(issue_pod(n, "qualifier"), n))

      refute_receive {:brake, _, _, _}, 200
    end

    test "critere 4 — deux delais de l'engineer puis un du qualifier sur le meme ticket : aucun frein" do
      # Le cas de #151 : la PR 157 qualifiee une fois apres deux engineers morts.
      pid = start_with({:escalated, 77})

      send(pid, timeout(issue_pod(151, "engineer"), 151))
      send(pid, timeout(issue_pod(151, "engineer"), 151))
      send(pid, timeout(pr_pod(157, "qualifier"), 151))

      refute_receive {:brake, _, _, _}, 200
    end

    test "le frein remet le compteur a zero : trois nouveaux delais pour un second frein" do
      pid = start_with(:recorded)

      for _ <- 1..3, do: send(pid, timeout(issue_pod(42, "engineer"), 42))
      assert_receive {:brake, _, 42, %{count: 3}}, 500

      for _ <- 1..2, do: send(pid, timeout(issue_pod(42, "engineer"), 42))
      refute_receive {:brake, _, _, _}, 150

      send(pid, timeout(issue_pod(42, "engineer"), 42))
      assert_receive {:brake, _, 42, %{count: 3}}, 500
    end

    test "un resultat rendu par un pod du ticket et du role remet son compteur a zero" do
      pid = start_with(:recorded)
      pod = issue_pod(42, "engineer")

      for _ <- 1..2, do: send(pid, timeout(pod, 42))

      send(
        pid,
        Fleet.Event.new(:spawner, :"pod.completed",
          payload: %{
            "pod_id" => pod,
            "issue_id" => "issue-42",
            "repository" => %{"full_name" => @repo},
            "result" => %{}
          }
        )
      )

      for _ <- 1..2, do: send(pid, timeout(pod, 42))
      refute_receive {:brake, _, _, _}, 150

      send(pid, timeout(pod, 42))
      assert_receive {:brake, _, 42, %{count: 3}}, 500
    end

    test "une AUTRE categorie ne compte pas → aucun frein (restriction deliberee)" do
      # Other failures may be recoverable through rework; braking is deliberately narrow.
      pid = start_with({:escalated, 77})

      for _ <- 1..3, do: send(pid, timeout(issue_pod(42, "engineer"), 42, "exited_before_result"))

      refute_receive {:brake, _, _, _}, 200
    end

    test "payload SANS depot → aucun frein, et aucun crash du rail d'incident" do
      # An issue number without a repository cannot identify the ticket to brake.
      pid = start_with({:escalated, 77})

      for _ <- 1..3 do
        send(
          pid,
          failed_event(:"pod.failed", %{
            "pod_id" => issue_pod(42, "engineer"),
            "issue_id" => "issue-42",
            "reason" => "result_timeout"
          })
        )
      end

      refute_receive {:brake, _, _, _}, 200
      assert Process.alive?(pid)
    end
  end

  describe "default_brake/4 — le label, puis le commentaire qui dit la cause" do
    alias Fleet.Pilot.IncidentConsumerTest.FakeForge

    @detail %{
      reason: "result_timeout",
      role: "qualifier",
      count: 3,
      pod_id: "fleet-demo-pr-157-qualifier"
    }

    defp brake_with(behaviour) do
      Process.put(FakeForge, behaviour)

      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = IncidentConsumer.default_brake("fleet/demo", 151, @detail, FakeForge)
      end)
    end

    test "critere 5 — le commentaire nomme cause, role, nombre, dernier pod, et porte le marqueur" do
      brake_with(%{})

      assert_received {:forge, :add_label, 151, "lcars-awaits-arch"}
      assert_received {:forge, :post_comment, 151, body}
      assert_received {:forge, :remove_label, 151, "lcars-in-flight"}

      assert body =~ "result_timeout"
      assert body =~ "`qualifier`"
      assert body =~ "3 fois"
      assert body =~ "fleet-demo-pr-157-qualifier"
      assert body == IncidentConsumer.brake_comment(151, @detail)
      assert Fleet.Forge.Protocol.escalation_marker?(body)
      assert body =~ Fleet.Forge.Protocol.result_timeout_brake_marker(151, "qualifier")
    end

    test "critere 7 — un commentaire qui ECHOUE n'empeche pas le label (ni le retrait in-flight)" do
      log = brake_with(%{post_comment: {:error, :boom}})

      assert_received {:forge, :add_label, 151, "lcars-awaits-arch"}
      assert_received {:forge, :post_comment, 151, _}
      assert_received {:forge, :remove_label, 151, "lcars-in-flight"}
      assert log =~ "commentaire NON poste"
    end

    test "critere 7 — un commentaire qui LEVE n'empeche pas le label (ni le retrait in-flight)" do
      log = brake_with(%{post_comment: :raise})

      assert_received {:forge, :add_label, 151, "lcars-awaits-arch"}
      assert_received {:forge, :remove_label, 151, "lcars-in-flight"}
      assert log =~ "commentaire a leve"
    end

    test "critere 7 — un label qui echoue reste BRUYANT, et rien n'est commente" do
      log = brake_with(%{add_label: {:error, :forge_down}})

      assert log =~ "FREIN NON POSE"
      refute_received {:forge, :post_comment, _, _}
      refute_received {:forge, :remove_label, _, _}
    end
  end

  test "pod.failed → record_or_escalate(\"pod\", pod_id, reason, reason_detail threaded)" do
    pid = start(echo_fun())

    send(
      pid,
      failed_event(:"pod.failed", %{
        "pod_id" => "pod_1",
        "reason" => "result_timeout",
        "reason_detail" => "{:result_timeout, \"pod_1\"}"
      })
    )

    # `reason` = stable category (key of the dedup signature); the full detail travels as an opt
    # down to the issue body (Escalation.detail_block) without polluting the signature.
    assert_receive {:rec, "pod", "pod_1", "result_timeout", opts}
    assert Keyword.get(opts, :reason_detail) == "{:result_timeout, \"pod_1\"}"
  end

  test "wake.failed → record_or_escalate(\"wake\", …, escalate_kind: :sp_suspect, pane:)" do
    pid = start(echo_fun())

    send(
      pid,
      failed_event(:"wake.failed", %{
        "pod_id" => "pod_2",
        "reason" => "no_ack",
        "pane" => "sess:1.2"
      })
    )

    assert_receive {:rec, "wake", "pod_2", "no_ack", opts}
    assert Keyword.get(opts, :escalate_kind) == :sp_suspect
    assert Keyword.get(opts, :pane) == "sess:1.2"

    # Payload without reason_detail (pre-normalization producer or forged event) → nil, never a crash.
    assert Keyword.get(opts, :reason_detail) == nil
  end

  test "the classification is DATA: re-declaring the op in the table changes the recording, zero code" do
    # Changing the table must change routing for the same event.
    me = self()

    fun = fn op, subject, reason, opts ->
      send(me, {:rec, op, subject, reason, opts})
      :recorded
    end

    pid =
      start_supervised!(
        {IncidentConsumer,
         subscribe: false,
         record_fun: fun,
         routing_fun: fn ->
           %{
             {:spawner, :"wake.failed"} => %{
               action: :incident,
               incident: %{op: "reveil", subject: "pod_id", escalate_kind: nil, forward: []}
             }
           }
         end}
      )

    send(pid, failed_event(:"wake.failed", %{"pod_id" => "pod_9", "reason" => "no_ack"}))
    assert_receive {:rec, "reveil", "pod_9", "no_ack", _opts}
  end

  test "a routed incident whose subject key is MISSING → LOUD producer-bug warning, nothing recorded" do
    me = self()

    pid =
      start(fn _, _, _, _ ->
        send(me, :rec)
        :recorded
      end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(pid, failed_event(:"pod.failed", %{"reason" => "boom", "no_pod_id" => true}))
        refute_receive :rec, 100
      end)

    assert log =~ "producer bug"
  end

  test "failure event without pod_id → ignored (no record)" do
    me = self()

    pid =
      start(fn _, _, _, _ ->
        send(me, :rec)
        :recorded
      end)

    send(pid, failed_event(:"pod.failed", %{"reason" => "boom"}))

    refute_receive :rec, 100
  end

  test "out-of-scope event (other type) → ignored" do
    me = self()

    pid =
      start(fn _, _, _, _ ->
        send(me, :rec)
        :recorded
      end)

    send(pid, failed_event(:"pod.completed", %{"pod_id" => "pod_3"}))

    refute_receive :rec, 100
  end

  test "spawn.failed → record_or_escalate(\"spawn\", cap_profile_name, reason, opts)" do
    # Group failed spawns by role rather than per-request issue identity.
    pid = start(echo_fun())

    send(
      pid,
      failed_event(:"spawn.failed", %{
        "cap_profile_name" => "reviewer",
        "issue_id" => "issue_42",
        "reason" => "boom"
      })
    )

    assert_receive {:rec, "spawn", "reviewer", "boom", opts}
    assert Keyword.get(opts, :reason_detail) == nil
  end

  test "spawn.failed without cap_profile_name → ignored (guard)" do
    me = self()

    pid =
      start(fn _, _, _, _ ->
        send(me, :rec)
        :recorded
      end)

    send(pid, failed_event(:"spawn.failed", %{"reason" => "boom"}))

    refute_receive :rec, 100
  end

  describe "gate: immediate — la porte est un champ de la route, pas une classe de severite" do
    test "issue des la 1re occurrence : escalate_fun recoit le kind DECLARE et la signature op:sujet" do
      pid = self()

      consumer =
        start(fn _, _, _, _ -> flunk("gate=immediate ne passe JAMAIS par record_or_escalate") end,
          escalate_fun: fn kind, subject, reason, sig, _opts ->
            send(pid, {:escalated, kind, subject, reason, sig})
            {:ok, 42}
          end
        )

      send(
        consumer,
        Fleet.Event.new(:workflow, :"workflow_map.failed",
          payload: %{"workflow_map" => "carte-cassee", "reason" => "yaml illisible"}
        )
      )

      assert_receive {:escalated, :workflow_map_failed, "carte-cassee", "yaml illisible",
                      "workflow_map:carte-cassee"},
                     500
    end

    test "gate ABSENT de la table = recurrence (le defaut du YAML, pas un crash)" do
      pid = self()

      # La route pod.failed du harnais ne porte PAS :gate — elle doit passer par record_or_escalate.
      consumer =
        start(fn op, subject, _r, _o ->
          send(pid, {:recorded, op, subject})
          :recorded
        end)

      send(
        consumer,
        Fleet.Event.new(:spawner, :"pod.failed", payload: %{"pod_id" => "pod-7", "reason" => "x"})
      )

      assert_receive {:recorded, "pod", "pod-7"}, 500
    end
  end
end
