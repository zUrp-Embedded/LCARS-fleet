defmodule Fleet.Pilot.ArchMailTest do
  @moduledoc """
  The architects' mail: what a file arriving in `<exchange>/courrier/<project slug>/` tells the
  project's architect, what never wakes it, and what a restart, a first service, an architect out
  of the registry or a mailbox without architect leave behind. Passes are played by
  `check_now/1` — the timer is an hour away, no test waits for it. The registry (`pod_info`), the
  wake (`notify`) and the projects of the machine are stubs; the folder, the feed and the state
  file are real files under the test's tmp dir.
  """
  use ExUnit.Case, async: true

  alias Fleet.Pilot.ArchMail

  @moduletag :tmp_dir

  @mail "20261209T101500Z-linbench.md"

  defp setup_dirs(tmp) do
    [pod, other_pod] =
      for dir <- ["pod", "other-pod"] do
        pod = Path.join(tmp, dir)
        File.mkdir_p!(pod)
        File.write!(Path.join(pod, "fleet.feed"), "")
        pod
      end

    exchange = Path.join(tmp, "echanges")
    File.mkdir_p!(Path.join([exchange, "courrier", "als-app"]))

    %{
      pod: pod,
      other_pod: other_pod,
      exchange: exchange,
      state_path: Path.join([tmp, "state", "architect-mail.json"])
    }
  end

  # A server on the dirs of `tmp`; `notify` answers what the Agent `replies` holds (`:ok` by
  # default), and reports every wake to the test.
  defp start(tmp, extra \\ []) do
    test = self()
    dirs = setup_dirs(tmp)
    {:ok, replies} = Agent.start_link(fn -> [] end)

    opts =
      Keyword.merge(
        [
          name: nil,
          # Far away: the passes of a test are the ones it plays.
          interval_ms: 3_600_000,
          exchange_dir: dirs.exchange,
          state_path: dirs.state_path,
          projects: fn -> ["als-app", "my_proj", "quiet"] end,
          architect_pod_id: &("architect-" <> &1),
          pod_info: fn
            "architect-als-app" -> {:ok, %{pod_dir: dirs.pod}}
            "architect-my_proj" -> {:ok, %{pod_dir: dirs.other_pod}}
            _other -> {:error, :not_found}
          end,
          notify: fn pod_id, msg ->
            send(test, {:notified, pod_id, msg})

            Agent.get_and_update(replies, fn
              [reply | rest] -> {reply, rest}
              [] -> {:ok, []}
            end)
          end
        ],
        extra
      )

    {:ok, pid} = GenServer.start_link(ArchMail, opts)
    Map.merge(dirs, %{pid: pid, replies: replies})
  end

  # A mail as the convention writes it: under a dot name, then renamed.
  defp post(exchange, address, name, body \\ "# bonjour\n") do
    mailbox = Path.join([exchange, "courrier", address])
    File.mkdir_p!(mailbox)
    File.write!(Path.join(mailbox, "." <> name), body)
    File.rename!(Path.join(mailbox, "." <> name), Path.join(mailbox, name))
    Path.join(mailbox, name)
  end

  defp feed(pod), do: pod |> Path.join("fleet.feed") |> File.read!()

  # A feed line is `MM-DD HH:MM <line>`.
  defp lines(pod, prefix) do
    pod
    |> feed()
    |> String.split("\n", trim: true)
    |> Enum.filter(&String.starts_with?(String.slice(&1, 12..-1//1), prefix))
  end

  defp mail_lines(pod), do: lines(pod, "courrier")

  defp wakes do
    receive do
      {:notified, pod_id, msg} -> [{pod_id, msg} | wakes()]
    after
      0 -> []
    end
  end

  # What THIS test's processes log while `fun` runs: the test process itself and every process it
  # started — ArchMail's server, the Agent of `start/2` —, which carries it in its `$ancestors`.
  # `capture_log/1` would take the lines of every process of the node, and the module is async: a
  # line another test logs meanwhile lands in it (CI run 9596, « Probe: enrollment code issued »).
  # A `:logger` handler runs in the process that logs, so it reads that process's ancestry, not
  # the line's text. Each line reached this mailbox before its log call returned, and so before
  # the call or the start that `fun` waits on: the handler is removed, then the mailbox drained,
  # nothing to wait for.
  defp own_log(fun) do
    ref = make_ref()
    config = %{config: %{owner: self(), ref: ref}}
    :ok = :logger.add_handler(__MODULE__.OwnLog, __MODULE__.OwnLog, config)

    try do
      fun.()
    after
      :ok = :logger.remove_handler(__MODULE__.OwnLog)
    end

    own_lines(ref)
  end

  @line_format %{single_line: true, template: [:level, " ", :msg]}

  defp own_lines(ref) do
    receive do
      {^ref, event} ->
        line = :logger_formatter.format(event, @line_format)
        IO.chardata_to_string(line) <> "\n" <> own_lines(ref)
    after
      0 -> ""
    end
  end

  defmodule OwnLog do
    @moduledoc false
    # The handler of `own_log/1`: it keeps an event only when the process that logs it is the
    # owner or one it started.
    def log(event, %{config: %{owner: owner, ref: ref}}) do
      if self() == owner or owner in Process.get(:"$ancestors", []) do
        send(owner, {ref, event})
      end

      :ok
    end
  end

  describe "a mail in an architect's mailbox" do
    test "one feed line and one info wake, naming its absolute path and its sender",
         %{tmp_dir: tmp} do
      s = start(tmp)
      :ok = ArchMail.check_now(s.pid)
      assert wakes() == []

      path = post(s.exchange, "als-app", @mail)
      :ok = ArchMail.check_now(s.pid)

      assert [{"architect-als-app", "info : courrier" <> _ = msg}] = wakes()
      assert msg =~ path
      assert Path.type(path) == :absolute and File.regular?(path)
      assert msg =~ "linbench"
      assert [line] = mail_lines(s.pod)
      assert line =~ String.replace_prefix(msg, "info : ", "")

      # Told once: the next pass says nothing more.
      :ok = ArchMail.check_now(s.pid)
      assert wakes() == []
      assert length(mail_lines(s.pod)) == 1
    end

    test "a name out of the convention is still told, with an unknown sender", %{tmp_dir: tmp} do
      s = start(tmp)
      :ok = ArchMail.check_now(s.pid)
      path = post(s.exchange, "als-app", "notes.md")
      :ok = ArchMail.check_now(s.pid)
      assert [{_, msg}] = wakes()
      assert msg =~ path
      assert msg =~ "expéditeur inconnu"
    end

    test "several mails of one pass: ONE wake that names them all", %{tmp_dir: tmp} do
      s = start(tmp)
      :ok = ArchMail.check_now(s.pid)
      a = post(s.exchange, "als-app", "20261209T101500Z-linbench.md")
      b = post(s.exchange, "als-app", "20261209T101600Z-pibench.md")
      :ok = ArchMail.check_now(s.pid)

      assert [{"architect-als-app", "info : courrier" <> _ = msg}] = wakes()
      assert msg =~ a and msg =~ "linbench"
      assert msg =~ b and msg =~ "pibench"
    end

    test "many mails of one pass: one wake, bounded in length, the rest counted",
         %{tmp_dir: tmp} do
      s = start(tmp)
      :ok = ArchMail.check_now(s.pid)

      sender = String.duplicate("b", 40)
      for i <- 1..60, do: post(s.exchange, "als-app", "20261209T1#{10_000 + i}Z-#{sender}.md")

      :ok = ArchMail.check_now(s.pid)

      assert [{_, "info : courrier : 60 nouveaux" <> _ = msg}] = wakes()
      assert String.length(msg) <= 1_000
      assert msg =~ "autre(s)"
    end

    test "the address is the project's slug: `my_proj` reads `courrier/my-proj/`",
         %{tmp_dir: tmp} do
      s = start(tmp)
      :ok = ArchMail.check_now(s.pid)
      post(s.exchange, "my-proj", @mail)
      :ok = ArchMail.check_now(s.pid)
      assert [{"architect-my_proj", "info : courrier" <> _}] = wakes()
    end
  end

  describe "what never wakes" do
    setup %{tmp_dir: tmp} do
      s = start(tmp)
      :ok = ArchMail.check_now(s.pid)
      s
    end

    test "Syncthing's temporaries, `.syncthing.*` and `~syncthing~*`", s do
      mailbox = Path.join([s.exchange, "courrier", "als-app"])
      File.write!(Path.join(mailbox, ".syncthing.#{@mail}.tmp"), "partial")
      File.write!(Path.join(mailbox, "~syncthing~#{@mail}.tmp"), "partial")
      :ok = ArchMail.check_now(s.pid)
      assert wakes() == []
    end

    test "a dot name — a mail being written — until it is renamed", s do
      mailbox = Path.join([s.exchange, "courrier", "als-app"])
      File.write!(Path.join(mailbox, "." <> @mail), "en cours")
      :ok = ArchMail.check_now(s.pid)
      assert wakes() == []

      File.rename!(Path.join(mailbox, "." <> @mail), Path.join(mailbox, @mail))
      :ok = ArchMail.check_now(s.pid)
      assert [{"architect-als-app", _}] = wakes()
    end

    test "a sub-folder, nor what it holds", s do
      sub = Path.join([s.exchange, "courrier", "als-app", "20261209T101500Z-linbench"])
      File.mkdir_p!(sub)
      File.write!(Path.join(sub, @mail), "dedans")
      :ok = ArchMail.check_now(s.pid)
      assert wakes() == []
      assert mail_lines(s.pod) == []
    end
  end

  describe "neither duplicate nor loss" do
    test "a mail told is not told again after a restart; one that came while down is",
         %{tmp_dir: tmp} do
      s = start(tmp)
      :ok = ArchMail.check_now(s.pid)
      post(s.exchange, "als-app", @mail)
      :ok = ArchMail.check_now(s.pid)
      assert [{_, _}] = wakes()
      GenServer.stop(s.pid)

      # The fleet is down: a mail arrives.
      later = post(s.exchange, "als-app", "20261209T111500Z-pibench.md")

      s2 = start(tmp)
      :ok = ArchMail.check_now(s2.pid)
      assert [{"architect-als-app", msg}] = wakes()
      assert msg =~ later
      refute msg =~ @mail
    end

    test "first service: the files already there are recorded, not told", %{tmp_dir: tmp} do
      dirs = setup_dirs(tmp)
      post(dirs.exchange, "als-app", @mail)
      refute File.exists?(dirs.state_path)

      s = start(tmp)
      :ok = ArchMail.check_now(s.pid)
      assert wakes() == []
      assert File.regular?(s.state_path)

      new = post(s.exchange, "als-app", "20261209T121500Z-macbenth.md")
      :ok = ArchMail.check_now(s.pid)
      assert [{_, msg}] = wakes()
      assert msg =~ new
      refute msg =~ @mail
    end

    test "a state of another folder is a first service for this one", %{tmp_dir: tmp} do
      dirs = setup_dirs(tmp)
      File.mkdir_p!(Path.dirname(dirs.state_path))

      File.write!(
        dirs.state_path,
        Jason.encode!(%{"version" => 1, "dir" => "/elsewhere", "told" => []})
      )

      post(dirs.exchange, "als-app", @mail)
      s = start(tmp)
      :ok = ArchMail.check_now(s.pid)
      assert wakes() == []
    end

    test "a wake not delivered keeps the mail pending: told at the next pass, once",
         %{tmp_dir: tmp} do
      s = start(tmp)
      :ok = ArchMail.check_now(s.pid)
      Agent.update(s.replies, fn _ -> [{:error, :not_found}] end)
      post(s.exchange, "als-app", @mail)

      :ok = ArchMail.check_now(s.pid)
      assert [{_, _}] = wakes()

      :ok = ArchMail.check_now(s.pid)
      assert [{"architect-als-app", msg}] = wakes()
      assert msg =~ @mail

      :ok = ArchMail.check_now(s.pid)
      assert wakes() == []
    end

    test "an architect out of the registry: pending without a word, told once it is back",
         %{tmp_dir: tmp} do
      {:ok, registered} = Agent.start_link(fn -> false end)
      dirs = setup_dirs(tmp)

      s =
        start(tmp,
          pod_info: fn
            "architect-als-app" ->
              if Agent.get(registered, & &1),
                do: {:ok, %{pod_dir: dirs.pod}},
                else: {:error, :not_found}

            _other ->
              {:error, :not_found}
          end
        )

      :ok = ArchMail.check_now(s.pid)
      post(s.exchange, "als-app", @mail)

      log = own_log(fn -> :ok = ArchMail.check_now(s.pid) end)
      assert wakes() == []
      assert log == ""

      Agent.update(registered, fn _ -> true end)
      :ok = ArchMail.check_now(s.pid)
      assert [{"architect-als-app", msg}] = wakes()
      assert msg =~ @mail
    end
  end

  describe "without a recipient" do
    test "no exchange folder declared: nothing runs" do
      log =
        own_log(fn ->
          assert ArchMail.start_link(name: nil, exchange_dir: nil) == :ignore
          assert ArchMail.start_link(name: nil, exchange_dir: "") == :ignore
        end)

      assert log == ""
    end

    test "a mailbox no architect answers: no crash, no wake, said once to the log",
         %{tmp_dir: tmp} do
      s = start(tmp)
      :ok = ArchMail.check_now(s.pid)
      post(s.exchange, "linbench", "20261209T101500Z-als-app.md")

      log =
        own_log(fn ->
          :ok = ArchMail.check_now(s.pid)
          :ok = ArchMail.check_now(s.pid)
        end)

      assert wakes() == []
      assert Process.alive?(s.pid)
      assert length(String.split(log, "linbench is the address of no project")) == 2

      # The architects' own mail still goes through.
      post(s.exchange, "als-app", @mail)
      :ok = ArchMail.check_now(s.pid)
      assert [{"architect-als-app", _}] = wakes()
    end
  end

  describe "the folder's root, without a mail" do
    test "every architect in the registry finds it in its feed, once", %{tmp_dir: tmp} do
      s = start(tmp)
      :ok = ArchMail.check_now(s.pid)
      :ok = ArchMail.check_now(s.pid)

      # Each registered architect (`als-app`, `my_proj`) is given the root and its own mailbox;
      # the one out of the registry (`quiet`) has no feed to write.
      assert [als] = lines(s.pod, "dossier d'échange : #{s.exchange} —")
      assert als =~ Path.join([s.exchange, "courrier", "als-app"]) <> "/"
      assert [mine] = lines(s.other_pod, "dossier d'échange : #{s.exchange} —")
      assert mine =~ Path.join([s.exchange, "courrier", "my-proj"]) <> "/"
      assert wakes() == []
    end

    test "a feed that lost it gets it back", %{tmp_dir: tmp} do
      s = start(tmp)
      :ok = ArchMail.check_now(s.pid)
      File.write!(Path.join(s.pod, "fleet.feed"), "")
      :ok = ArchMail.check_now(s.pid)
      assert feed(s.pod) =~ "dossier d'échange : #{s.exchange} —"
    end
  end

  test "the watch passes at least once a minute" do
    assert ArchMail.interval_ms() <= 60_000
  end
end
