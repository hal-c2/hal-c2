defmodule HalC2.TerminalRaceTest do
  @moduledoc """
  Regressions found by `prop/hal_c2/terminal_prop_test.exs`. The shell's output is
  simulated with the `{:stdout, os_pid, data}` message erlexec sends, which puts text in
  the scrollback and the pending output batch at a moment the test controls.
  """

  use ExUnit.Case, async: false

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Terminal
  alias HalC2.Terminal.Hub

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous_shell = System.get_env("SHELL")
    # cat on a PTY prints no prompt of its own.
    System.put_env("SHELL", System.find_executable("cat"))
    Application.put_env(:hal_c2, :home, dir)

    on_exit(fn ->
      if previous_shell, do: System.put_env("SHELL", previous_shell)
    end)

    start_supervised!({Registry, keys: :unique, name: HalC2.Terminal.Registry})

    start_supervised!(
      {DynamicSupervisor, name: HalC2.Terminal.Supervisor, strategy: :one_for_one}
    )

    start_supervised!(Hub)
    %{input: %{"threadId" => "thread-1", "terminalId" => "term-1", "cwd" => dir}}
  end

  defp session(input) do
    [{pid, _}] =
      Registry.lookup(HalC2.Terminal.Registry, {input["threadId"], input["terminalId"]})

    pid
  end

  defp print(input, text) do
    pid = session(input)
    send(pid, {:stdout, :sys.get_state(pid).os_pid, text})
  end

  defp gone?(os_pid) do
    {_, status} =
      System.cmd("timeout", ["5", "tail", "--pid=#{os_pid}", "-f", "/dev/null"],
        stderr_to_stdout: true
      )

    status == 0
  end

  test "an attach during the output batch gets the text once", %{input: input} do
    {:ok, _} = Terminal.open(input)
    print(input, "early\r\n")

    {:ok, %{"history" => history}} = Terminal.attach(input, self())
    {:ok, nil} = Terminal.write(Map.put(input, "data", "marker\n"))
    marker = receive_until("marker\r\nmarker\r\n")

    assert history <> marker =~ ~r/\Aearly\r\n/
    assert length(String.split(history <> marker, "early")) == 2
  end

  test "attaching again during the output batch does not resend it", %{input: input} do
    {:ok, _} = Terminal.attach(input, self())
    print(input, "once\r\n")

    {:ok, %{"history" => history, "sequence" => sequence}} = Terminal.attach(input, self())
    {:ok, nil} = Terminal.write(Map.put(input, "data", "marker\n"))
    events = receive_events("marker\r\nmarker\r\n")

    assert history == "once\r\n"
    assert Enum.all?(events, &(&1["sequence"] > sequence))
    output = for %{"type" => "output", "data" => data} <- events, do: data
    assert history <> Enum.join(output) == "once\r\nmarker\r\nmarker\r\n"
  end

  test "a clear drops what was printed before it, not what follows", %{input: input} do
    {:ok, _} = Terminal.attach(input, self())
    print(input, "stale\r\n")
    {:ok, nil} = Terminal.clear(input)
    print(input, "fresh\r\n")

    assert {:ok, %{"history" => "fresh\r\n"}} = Terminal.open(input)
    events = receive_events("fresh\r\n")

    text =
      Enum.reduce(events, "", fn
        %{"type" => "cleared"}, _ -> ""
        %{"type" => "output", "data" => data}, text -> text <> data
        _, text -> text
      end)

    assert text == "fresh\r\n"
  end

  test "a clear waits for one batch of the output ahead of it, not for each piece",
       %{input: input} do
    {:ok, _} = Terminal.attach(input, self())
    pid = session(input)
    os_pid = :sys.get_state(pid).os_pid
    test = self()

    count = fn
      count, {:in, {:stdout, _, _}}, _ -> send(test, :handled) && count
      count, _event, _ -> count
    end

    :sys.suspend(pid)
    :ok = :sys.install(pid, {:count, count, count}, :infinity)
    for n <- 1..2_000, do: send(pid, {:stdout, os_pid, "#{n}\r\n"})
    clear = :gen_server.send_request(pid, :clear)
    send(pid, {:stdout, os_pid, "last\r\n"})
    :sys.resume(pid)

    assert {:reply, {:ok, nil}} = :gen_server.receive_response(clear, 15_000)
    assert_received :handled
    refute_received :handled

    # Every piece reached the client, in order, before it was told of the clear.
    lines = Enum.map_join(1..2_000, "", &"#{&1}\r\n")
    assert_receive {:hal_c2_terminal, _, %{"type" => "output", "data" => printed}}
    assert printed == lines <> "last\r\n"
    assert_receive {:hal_c2_terminal, _, %{"type" => "cleared"}}
  end

  test "a restarted hub lists the terminals that are running", %{input: input} do
    {:ok, _} = Terminal.open(input)
    assert [%{"terminalId" => "term-1"}] = Hub.summaries()

    :ok = stop_supervised(Hub)
    start_supervised!(Hub)
    # Answered after the hub has asked the terminals to report.
    Hub.summaries()
    :sys.get_state(session(input))
    assert [%{"terminalId" => "term-1", "status" => "running"}] = Hub.summaries()
  end

  test "a reopened terminal is not dropped when the old one's DOWN arrives", %{input: input} do
    {:ok, _} = Terminal.open(input)
    old = session(input)
    session = {input["threadId"], input["terminalId"]}
    summary = hd(Hub.summaries())

    # The new session reports before the hub sees the old one go down.
    :sys.suspend(Hub)
    ref = Process.monitor(old)
    {:ok, nil} = Terminal.close(input)
    assert_receive {:DOWN, ^ref, _, _, _}
    {:ok, _} = Terminal.open(input)
    :sys.resume(Hub)

    assert [%{"terminalId" => "term-1"}] = Hub.summaries()
    assert session == {summary["threadId"], summary["terminalId"]}
  end

  test "a detach queued behind a close does not follow the next process", %{input: input} do
    {:ok, _} = Terminal.attach(input, self())
    old = session(input)
    down = Process.monitor(old)

    # The detach reaches the terminal only after the close, and the hub before the
    # close has told it anything to forget.
    :sys.suspend(old)
    ref = make_ref()
    send(old, {:"$gen_call", {self(), ref}, {:close, false}})
    :ok = Terminal.detach(input["threadId"], input["terminalId"], self())
    :sys.resume(old)
    assert_receive {^ref, {:ok, nil}}, 5_000
    assert_receive {:DOWN, ^down, _, _, _}
    flush_terminal_events()

    # A follower handed over gets a snapshot as soon as the new process has it.
    {:ok, _} = Terminal.open(input)
    :sys.get_state(Hub)
    :sys.get_state(session(input))
    refute_received {:hal_c2_terminal, _, %{"type" => "snapshot"}}
  end

  test "closing a terminal frees its shell before the call returns", %{input: input} do
    {:ok, %{"pid" => os_pid}} = Terminal.open(input)
    {:ok, nil} = Terminal.close(input)
    refute File.exists?("/proc/#{os_pid}")
  end

  test "a terminal opened right after it was closed is a new one", %{input: input} do
    for _ <- 1..20 do
      {:ok, %{"status" => "running"}} = Terminal.open(input)
      {:ok, nil} = Terminal.close(input)
    end
  end

  test "a closed terminal saves what its shell printed while stopping", %{
    input: input,
    tmp_dir: dir
  } do
    # Prints only once the SIGTERM of the close has arrived, so its output reaches the
    # terminal while the close waits for the shell to go.
    shell = Path.join(dir, "shell")

    File.write!(shell, """
    #!/bin/sh
    trap 'kill $p; echo bye; exit 0' TERM
    sleep 1000 & p=$!
    echo ready
    wait $p
    """)

    File.chmod!(shell, 0o755)
    System.put_env("SHELL", shell)

    {:ok, _} = Terminal.attach(input, self())
    receive_until("ready\r\n")
    {:ok, nil} = Terminal.close(input)

    assert [{"term-1", "ready\r\nbye\r\n"}] = Terminal.saved_scrollback(input["threadId"])
  end

  test "a killed terminal takes its shell with it", %{input: input} do
    {:ok, %{"pid" => os_pid}} = Terminal.open(input)
    pid = session(input)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert gone?(os_pid)
  end

  # hal-c2/hal-c2#100: erlexec's own SIGKILL escalation runs in the loop that also reads
  # its children's output, so a neighbour that keeps printing starves it, and a shell that
  # ignores SIGTERM outlived the restart that replaced it.
  test "a shell that ignores the stop request is gone when the restart returns, next to a busy neighbour",
       %{input: input, tmp_dir: dir} do
    System.put_env("SHELL", "/bin/sh")
    busy = %{input | "terminalId" => "busy"}
    {:ok, _} = Terminal.open(busy)
    {:ok, _} = Terminal.attach(busy, self())

    {:ok, nil} =
      Terminal.write(Map.put(busy, "data", "while :; do echo tick; sleep 0.02; done\n"))

    receive_until("tick\r\n")

    stubborn = Path.join(dir, "stubborn")
    File.write!(stubborn, "#!/bin/sh\ntrap '' TERM\necho ready\nwhile :; do sleep 0.1; done\n")
    File.chmod!(stubborn, 0o755)
    System.put_env("SHELL", stubborn)
    # The attach starts the shell, so "ready" comes as an event however soon it is said.
    {:ok, %{"pid" => old}} = Terminal.attach(input, self())
    receive_until("ready\r\n")

    {:ok, %{"pid" => new}} = Terminal.restart(input)
    assert new != old
    refute File.exists?("/proc/#{old}")
  end

  describe "closing idle terminals" do
    setup do
      System.put_env("SHELL", "/bin/sh")
      Application.put_env(:hal_c2, :terminal_quiet_ms, 0)
      on_exit(fn -> Application.delete_env(:hal_c2, :terminal_quiet_ms) end)
    end

    # A shell of the test's own, at its first prompt.
    defp prompt(input) do
      input = Map.put(input, "env", %{"PS1" => "ready$ ", "ENV" => "", "HOME" => input["cwd"]})
      {:ok, _} = Terminal.attach(input, self())
      receive_until("ready$ ")
      input
    end

    defp type(input, data), do: {:ok, nil} = Terminal.write(Map.put(input, "data", data))

    # Asks to close and answers once the terminal has decided: `:closed` or `:open`.
    defp close_idle(input, wanted? \\ fn -> true end) do
      pid = session(input)
      ref = Process.monitor(pid)
      :ok = Terminal.close_idle(input["threadId"], wanted?)

      # Two calls: the first is behind the reading, the second behind the closing.
      try do
        for _ <- 1..2, do: :sys.get_state(pid)
        Process.demonitor(ref, [:flush])
        :open
      catch
        :exit, _ ->
          assert_receive {:DOWN, ^ref, _, _, :normal}
          :closed
      end
    end

    test "closes a shell at its prompt, keeping its output", %{input: input} do
      input = prompt(input)
      assert close_idle(input) == :closed
      assert_receive {:hal_c2_terminal, _, %{"type" => "closed"}}
      assert [{"term-1", output}] = Terminal.saved_scrollback(input["threadId"])
      assert output =~ "ready$ "

      {:ok, %{"status" => "running", "history" => history}} = Terminal.open(input)
      assert history =~ "ready$ "
    end

    test "closes a shell beside its prompt theme's helper", %{input: input, tmp_dir: dir} do
      input = prompt(input)
      fifo = Path.join(dir, "helper")
      {_, 0} = System.cmd("mkfifo", [fifo])
      type(input, "set +m; { (read _ < #{sh(fifo)}) & }; echo he''re\n")
      receive_until("here")
      assert close_idle(input) == :closed
    end

    # What each leaves running once it has printed `here`, which the echoed line spells apart.
    for {name, line, prompt?} <- [
          {"a command", "sh -c 'echo he''re; exec sleep 60'", false},
          {"a background job", "sleep 60 & echo he''re", true},
          {"a job its subshell left behind", "(sleep 60 & echo he''re)", true},
          {"a job that ignores hangups", "nohup sleep 60 >/dev/null 2>&1 & echo he''re", true},
          {"a program in the shell's place", "exec sh -c 'echo he''re; exec sleep 60'", false},
          {"a shell inside the shell", "PS1='he''re$ ' sh", false},
          {"a busy shell", "echo he''re; while :; do :; done", false}
        ] do
      test "keeps #{name}", %{input: input} do
        input = prompt(input)
        type(input, unquote(line) <> "\n")
        [_, rest] = String.split(receive_until("here"), "here", parts: 2)
        if unquote(prompt?) and not (rest =~ "ready$ "), do: receive_until("ready$ ")
        assert close_idle(input) == :open
      end
    end

    test "keeps a stopped job", %{input: input} do
      input = prompt(input)
      type(input, "sh -c 'echo he''re; exec sleep 60'\n")
      receive_until("here")
      type(input, "\x1a")
      receive_until("ready$ ")
      assert close_idle(input) == :open
    end

    test "keeps a shell just started or just given a line", %{input: input} do
      input = prompt(input)
      Application.put_env(:hal_c2, :terminal_quiet_ms, 60_000)
      assert close_idle(input) == :open
      # Typing without Enter, or a client's answer to the shell, gives it nothing to run.
      at = :sys.get_state(session(input)).worked_at
      type(input, "ls -")
      type(input, "\e[I")
      assert :sys.get_state(session(input)).worked_at == at
      type(input, "a\r")
      assert :sys.get_state(session(input)).worked_at > at
    end

    test "keeps every shell when the processes can't be read, and off Linux", %{input: input} do
      input = prompt(input)
      Application.put_env(:hal_c2, :terminal_ps, "/no/such/ps")
      assert close_idle(input) == :open
      Application.delete_env(:hal_c2, :terminal_ps)

      Application.put_env(:hal_c2, :os_type, {:unix, :darwin})
      assert close_idle(input) == :open
      Application.delete_env(:hal_c2, :os_type)

      assert close_idle(input) == :closed
    after
      Application.delete_env(:hal_c2, :terminal_ps)
      Application.delete_env(:hal_c2, :os_type)
    end

    test "keeps a shell once closing is no longer wanted", %{input: input} do
      input = prompt(input)
      assert close_idle(input, fn -> false end) == :open
      # Wanted when asked, and not when it comes to closing.
      asked = :counters.new(1, [])

      wanted? = fn ->
        :counters.add(asked, 1, 1)
        :counters.get(asked, 1) == 1
      end

      assert close_idle(input, wanted?) == :open
      assert :counters.get(asked, 1) == 2
    end

    # The reading of the processes is held up while the line arrives.
    for {name, use} <- [
          {"a line typed", quote(do: &Terminal.write(Map.put(&1, "data", "echo r''an\n")))},
          {"an open", quote(do: &Terminal.open/1)},
          {"an attach", quote(do: &Terminal.attach(&1, self()))}
        ] do
      test "#{name} while the processes are read keeps the terminal", %{
        input: input,
        tmp_dir: dir
      } do
        input = prompt(input)
        test = self()
        reading = hold_ps(dir)
        pid = session(input)
        :ok = Terminal.close_idle(input["threadId"], fn -> true end)
        reading.()
        task = Task.async(fn -> send(test, {:used, unquote(use).(input)}) end)
        # Behind the reading in the terminal's mailbox, not answered yet.
        wait_queued(pid)
        File.write!(Path.join(dir, "go"), "")
        Task.await(task)
        assert_receive {:used, {:ok, _}}
        :sys.get_state(pid)
        assert session(input) == pid
        assert :sys.get_state(pid).os_pid
      end
    end

    test "an open that finds the terminal closing starts a new shell", %{input: input} do
      input = prompt(input)
      pid = session(input)
      :sys.suspend(pid)
      ref = make_ref()
      send(pid, {:"$gen_call", {self(), ref}, {:close, false}})
      opens = for id <- 1..3, do: Task.async(fn -> {id, Terminal.open(input)} end)
      for _ <- opens, do: wait_queued(pid)
      :sys.resume(pid)

      assert [%{"pid" => os_pid, "status" => "running"} = first | rest] =
               for({_, {:ok, snapshot}} <- Task.await_many(opens), do: snapshot)

      assert Enum.all?(rest, &(&1["pid"] == os_pid))
      assert first["history"] =~ "ready$ "
      assert session(input) != pid
    end

    # The open is held between finding the terminal and calling it (#3965's review).
    test "an open whose terminal closed once it was found starts a new shell", %{input: input} do
      input = prompt(input)
      pid = session(input)
      supervisor = Process.whereis(HalC2.Terminal.Supervisor)
      :sys.suspend(supervisor)
      open = asking(fn -> Terminal.open(input) end, :start_child)
      :erlang.suspend_process(open.pid)
      :sys.resume(supervisor)
      # The supervisor has answered with the running terminal.
      :sys.get_state(supervisor)
      assert close_idle(input) == :closed
      :erlang.resume_process(open.pid)

      assert {:ok, %{"status" => "running", "history" => history}} = Task.await(open)
      assert history =~ "ready$ "
      assert session(input) != pid
    end

    # It closes on the attach's first question, and is gone for the attach itself.
    test "an attach whose terminal closes as it asks starts a new shell", %{input: input} do
      input = prompt(input)
      pid = session(input)
      attach = attach_to_closing(input)
      assert {:ok, %{"status" => "running", "history" => history}} = Task.await(attach)
      assert history =~ "ready$ "
      assert session(input) != pid
    end

    test "a resumed attach whose terminal closes as it asks is told so", %{input: input} do
      input = prompt(input)
      attach = attach_to_closing(Map.put(input, "resume", true))
      assert {:closed, %{"type" => "closed"}} = Task.await(attach)
      assert Terminal.running(input["threadId"]) == []
    end

    defp attach_to_closing(input) do
      test = self()
      pid = session(input)
      :sys.suspend(pid)
      send(pid, {:"$gen_call", {test, make_ref()}, {:close, false}})
      attach = asking(fn -> Terminal.attach(input, test) end, :starts?)
      :sys.resume(pid)
      attach
    end

    # A task running `fun`, once it has sent its call named `request`.
    defp asking(fun, request) do
      task =
        Task.async(fn ->
          receive do: (:go -> fun.())
        end)

      pid = task.pid
      :erlang.trace(pid, true, [:send])
      send(pid, :go)

      assert_receive {:trace, ^pid, :send, {:"$gen_call", _, call}, _}
                     when elem(call, 0) == request

      :erlang.trace(pid, false, [:send])
      task
    end

    # A `ps` that says it was asked and answers once `go` is there.
    defp hold_ps(dir) do
      ps = Path.join(dir, "ps")
      asked = Path.join(dir, "asked")
      {_, 0} = System.cmd("mkfifo", [asked])

      File.write!(ps, """
      #!/bin/sh
      cd '#{dir}'
      echo asked > asked
      while [ ! -e go ]; do sleep 0.02; done
      exec /bin/ps "$@"
      """)

      File.chmod!(ps, 0o755)
      Application.put_env(:hal_c2, :terminal_ps, ps)
      on_exit(fn -> Application.delete_env(:hal_c2, :terminal_ps) end)
      fn -> assert {"asked\n", 0} = System.cmd("cat", [asked]) end
    end
  end

  # A message waits in the mailbox of `pid`, which is busy.
  defp wait_queued(pid) do
    case Process.info(pid, :message_queue_len) do
      {_, 0} ->
        Process.sleep(1)
        wait_queued(pid)

      _ ->
        :ok
    end
  end

  defp flush_terminal_events do
    receive do
      {:hal_c2_terminal, _, _} -> flush_terminal_events()
    after
      0 -> :ok
    end
  end

  defp receive_until(suffix, acc \\ "") do
    receive do
      {:hal_c2_terminal, _, %{"type" => "output", "data" => data}} ->
        acc = acc <> data
        if String.contains?(acc, suffix), do: acc, else: receive_until(suffix, acc)

      {:hal_c2_terminal, _, _} ->
        receive_until(suffix, acc)
    after
      5_000 -> flunk("no #{inspect(suffix)} in #{inspect(acc)}")
    end
  end

  # The events up to the output that ends in `suffix`, with a settling flush after it.
  defp receive_events(suffix, acc \\ [], text \\ "") do
    receive do
      {:hal_c2_terminal, _, event} ->
        text =
          case event do
            %{"type" => "output", "data" => data} -> text <> data
            %{"type" => "cleared"} -> ""
            _ -> text
          end

        acc = acc ++ [event]
        if String.ends_with?(text, suffix), do: acc, else: receive_events(suffix, acc, text)
    after
      5_000 -> flunk("no output ending in #{inspect(suffix)}: #{inspect(acc)}")
    end
  end
end
