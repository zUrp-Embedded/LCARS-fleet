defmodule Fleet.MCP.PodTools.Delegation.ReadyRoomTest do
  @moduledoc """
  `ready_room_send`: what leaves is what the forge holds of the sender's workshop, carried to the
  door over a REAL unix socket. The door here is a bench double that records what crossed the wire
  and answers what the case asks; the door's own rules are pinned by
  `test/services/catalogue-executor_test.py`.
  """
  use ExUnit.Case, async: false

  alias Fleet.MCP.PodTools
  alias Fleet.MCP.PodTools.Delegation.ReadyRoom

  defmodule Forge do
    @moduledoc false
    @behaviour Fleet.MCP.PodTools.Delegation.ReadyRoomForge

    @impl true
    def get_file(repo, path, opts) do
      send(
        Application.get_env(:lcars_fleet, :ready_room_test_pid),
        {:forge_read, repo, path, opts}
      )

      case Application.get_env(:lcars_fleet, :ready_room_test_files, %{})
           |> Map.fetch({repo, path}) do
        {:ok, {:error, _} = err} -> err
        {:ok, content} -> {:ok, %{content: content, sha: "blob-sha"}}
        :error -> {:error, :not_found}
      end
    end
  end

  @state %{pod_id: "pod-arch"}

  setup do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
      {:ok, %{role: "architect", repo: "fleet/emetteur"}}
    end)

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_forge_client, Forge)
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :ready_room_test_pid, self())

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :ready_room_test_files, %{
      {"fleet/emetteur", "plans/cadrage.md"} => "# Cadrage\n\nla note\n"
    })

    path = Fleet.TestEnv.tmp_path("rr") <> ".sock"
    on_exit(fn -> File.rm(path) end)
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :ready_room_socket, path)
    %{sock: path}
  end

  # The door double: one connection, the header read, then `GO` and the announced content — or the
  # answer straight away when the case refuses the request (`early: true`) — the answer, the close.
  # What it read goes back to the test.
  defp door(path, answer, opts \\ []) do
    {:ok, listen} =
      :gen_tcp.listen(0, [{:ifaddr, {:local, path}}, :binary, packet: :line, active: false])

    test = self()

    Task.start(fn ->
      {:ok, conn} = :gen_tcp.accept(listen, 5_000)
      {:ok, header} = :gen_tcp.recv(conn, 0, 5_000)

      body =
        if Keyword.get(opts, :early, false) do
          :not_read
        else
          size =
            header
            |> String.trim_trailing("\n")
            |> String.split(" ")
            |> Enum.at(4)
            |> String.to_integer()

          :ok = :gen_tcp.send(conn, "GO\n")
          :ok = :inet.setopts(conn, packet: :raw)
          {:ok, body} = :gen_tcp.recv(conn, size, 5_000)
          body
        end

      :ok = :gen_tcp.send(conn, answer <> "\n")
      :gen_tcp.close(conn)
      :gen_tcp.close(listen)
      send(test, {:door, header, body})
    end)

    :ok
  end

  defp send_file(args), do: ReadyRoom.send_file(args, @state)

  test "a published file crosses the socket whole, under its name, from its project", %{
    sock: sock
  } do
    :ok = door(sock, "OK:c0ffee12 reverse/destinataire ready-room/cadrage.md")

    assert {:ok, receipt} =
             send_file(%{"project" => "destinataire", "path" => "plans/cadrage.md"})

    assert receipt == %{
             "ok" => true,
             "sent_to" => "reverse/destinataire",
             "path" => "ready-room/cadrage.md",
             "branch" => "workshop",
             "commit" => "c0ffee12"
           }

    content = "# Cadrage\n\nla note\n"
    digest = :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)

    assert_receive {:door, header, ^content}

    assert header ==
             "send destinataire fleet/emetteur #{digest} #{byte_size(content)} cadrage.md\n"
  end

  test "the file is read on the FORGE, on the sender's workshop branch", %{sock: sock} do
    :ok = door(sock, "OK:c0ffee12 reverse/destinataire ready-room/cadrage.md")
    {:ok, _} = send_file(%{"project" => "destinataire", "path" => "plans/cadrage.md"})
    assert_receive {:forge_read, "fleet/emetteur", "plans/cadrage.md", opts}
    assert opts[:ref] == "workshop"
  end

  test "a binary file is carried byte for byte", %{sock: sock} do
    blob = :crypto.strong_rand_bytes(300_000)

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :ready_room_test_files, %{
      {"fleet/emetteur", "firmware.bin"} => blob
    })

    :ok = door(sock, "OK:c0ffee12 reverse/destinataire ready-room/firmware.bin")
    {:ok, _} = send_file(%{"project" => "destinataire", "path" => "firmware.bin"})
    assert_receive {:door, _header, ^blob}
  end

  test "a file the forge does not hold is NOT PUBLISHED — the gesture is named, the door untouched" do
    assert {:error, {:ready_room_refused, "not_published", why}} =
             send_file(%{"project" => "destinataire", "path" => "plans/brouillon.md"})

    assert why =~ "workshop_publish"
    refute_receive {:door, _, _}
  end

  test "a path that is not a workshop path is refused before any read" do
    for path <- ["../x", "/etc/passwd", "a//b", "a/./b", "", "a\nb"] do
      assert {:error, {:ready_room_refused, cause, _}} =
               send_file(%{"project" => "destinataire", "path" => path})

      assert cause in ["bad_path", "bad_arguments"], "#{inspect(path)} → #{cause}"
    end

    refute_receive {:forge_read, _, _, _}
  end

  test "a destination that is not a slug is refused before any read" do
    assert {:error, {:ready_room_refused, "bad_project", _}} =
             send_file(%{"project" => "Destinataire", "path" => "plans/cadrage.md"})

    refute_receive {:forge_read, _, _, _}
  end

  test "a refusal of the door becomes the pod's sentence", %{sock: sock} do
    :ok = door(sock, "FAIL:unknown_project")

    assert {:error, {:ready_room_refused, "unknown_project", why}} =
             send_file(%{"project" => "destinataire", "path" => "plans/cadrage.md"})

    assert why =~ "destinataire"
  end

  test "a request the door refuses BEFORE `GO`: the content never leaves, the verdict is read", %{
    sock: sock
  } do
    blob = :crypto.strong_rand_bytes(4_000_000)

    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :ready_room_test_files, %{
      {"fleet/emetteur", "gros.bin"} => blob
    })

    :ok = door(sock, "FAIL:too_big", early: true)

    assert {:error, {:ready_room_refused, "too_big", _}} =
             send_file(%{"project" => "destinataire", "path" => "gros.bin"})

    assert_receive {:door, _header, :not_read}
  end

  test "an unknown cause is said, never turned into an atom", %{sock: sock} do
    :ok = door(sock, "FAIL:jamais_vu:42")

    assert {:error, {:ready_room_refused, "other", why}} =
             send_file(%{"project" => "destinataire", "path" => "plans/cadrage.md"})

    assert why =~ "jamais_vu"
  end

  test "an unreadable verdict says the send MAY have happened", %{sock: sock} do
    :ok = door(sock, "bonjour")

    assert {:error, {:ready_room_refused, "door_mute", why}} =
             send_file(%{"project" => "destinataire", "path" => "plans/cadrage.md"})

    assert why =~ "peut-être"
  end

  test "a door that hangs up before `GO` left nothing: « rien n'est parti », not « peut-être »",
       %{sock: sock} do
    {:ok, listen} =
      :gen_tcp.listen(0, [{:ifaddr, {:local, sock}}, :binary, packet: :line, active: false])

    Task.start(fn ->
      {:ok, conn} = :gen_tcp.accept(listen, 5_000)
      {:ok, _header} = :gen_tcp.recv(conn, 0, 5_000)
      :gen_tcp.close(conn)
      :gen_tcp.close(listen)
    end)

    assert {:error, {:ready_room_refused, "door_failed", why}} =
             send_file(%{"project" => "destinataire", "path" => "plans/cadrage.md"})

    assert why =~ "rien n'est"
  end

  test "the sender's OWN ready room is not relayed — nobody here judged it" do
    for path <- ["ready-room/livraison.zip", "ready-room/fleet/autre/note.md", "ready-room"] do
      assert {:error, {:ready_room_refused, "not_yours", _}} =
               send_file(%{"project" => "destinataire", "path" => path})
    end

    refute_receive {:forge_read, _, _, _}
  end

  test "a name that merely starts like the ready room is a workshop file", %{sock: sock} do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :ready_room_test_files, %{
      {"fleet/emetteur", "ready-room-notes.md"} => "notes\n"
    })

    :ok =
      door(sock, "OK:c0ffee12 reverse/destinataire ready-room/fleet/emetteur/ready-room-notes.md")

    assert {:ok, _} = send_file(%{"project" => "destinataire", "path" => "ready-room-notes.md"})
  end

  test "a text carrying a secret does not leave", %{sock: sock} do
    # Split: the secret scan reads this file's text, and must not find the fake key whole.
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :ready_room_test_files, %{
      {"fleet/emetteur", "scratchpad.md"} => "note\nAKIA" <> "ABCDEFGHIJKLMNOP\n"
    })

    :ok = door(sock, "OK:jamais")

    assert {:error, {:ready_room_refused, "secret_detected", why}} =
             send_file(%{"project" => "destinataire", "path" => "scratchpad.md"})

    assert why =~ "aws_access_key"
    refute_receive {:door, _, _}
  end

  test "a path the forge does not hold as a file, or does not inline, is refused by name" do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :ready_room_test_files, %{
      {"fleet/emetteur", "plans"} => {:error, :not_a_file},
      {"fleet/emetteur", "gros.iso"} => {:error, {:not_inlined, 12_000_000}}
    })

    assert {:error, {:ready_room_refused, "not_a_file", _}} =
             send_file(%{"project" => "destinataire", "path" => "plans"})

    assert {:error, {:ready_room_refused, "not_inlined", why}} =
             send_file(%{"project" => "destinataire", "path" => "gros.iso"})

    assert why =~ "12000000"
  end

  test "a slug the door would refuse (`_`) is refused here, with its sentence" do
    assert {:error, {:ready_room_refused, "bad_project", _}} =
             send_file(%{"project" => "mon_projet", "path" => "plans/cadrage.md"})
  end

  test "no door: refused by name, nothing left" do
    assert {:error, {:ready_room_refused, "door_unreachable", _}} =
             send_file(%{"project" => "destinataire", "path" => "plans/cadrage.md"})
  end

  test "a role without the delegation capability is refused before anything" do
    Fleet.TestEnv.put_env_restoring(:lcars_fleet, :mcp_pod_resolver, fn _ ->
      {:ok, %{role: "producer", repo: "fleet/emetteur"}}
    end)

    assert {:error, :forbidden_not_architect} =
             send_file(%{"project" => "destinataire", "path" => "plans/cadrage.md"})

    refute_receive {:forge_read, _, _, _}
  end

  test "the tool routes to it and renders the receipt as JSON", %{sock: sock} do
    :ok = door(sock, "OK:c0ffee12 reverse/destinataire ready-room/cadrage.md")

    assert {:ok, %{content: [content]}, _state} =
             PodTools.handle_tool_call(
               "ready_room_send",
               %{"project" => "destinataire", "path" => "plans/cadrage.md"},
               @state
             )

    assert inspect(content) =~ "ready-room/cadrage.md"
  end
end
