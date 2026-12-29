defmodule HalC2.Steps.Terminal.Reconnect do
  @moduledoc "Steps for `features/terminal/reconnect.feature`."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.{Mc, WsClient}
  alias HalC2.Test.Mc.{Terminal, World}

  # --- attaching replays history, then streams --------------------------------------

  step "a running terminal that has printed {string}", %{args: [text]} = context do
    context |> attached(["default"]) |> print("default", text)
  end

  # The program shows each line it was sent, then asks again.
  step "a program in a terminal shared by two clients asks where the cursor is", context do
    context = attached(context, ["default", "second", "reader"])

    program =
      ~S(stty -echo; while printf 'ask''ing\033[6n\n' && IFS= read -r said; do printf '<%s>\n' "$said" | cat -v; done)

    context = Terminal.write(context, "default", program <> "\n")
    {_, _, context} = Terminal.await_output(context, "reader", "asking\e[6n")
    context
  end

  step "both clients answer it", context do
    context |> answers("default", "\e[12;40R") |> answers("second", "\e[12;40R")
  end

  step "the program gets one answer", context do
    was_sent(context, "^[[12;40R")
  end

  step "the client that answered leaves and the program asks again", context do
    client = Mc.unsub(World.client(context, "default"), context.terminal_subs["default"])
    client = WsClient.send_json(client, %{"t" => "ping"})
    {_pong, client} = Mc.await(client, &(&1["t"] == "pong"), 5_000)

    context
    |> World.put_client("default", client)
    |> Map.update!(:terminal_subs, &Map.delete(&1, "default"))
  end

  step "the other client's answer reaches the program", context do
    context |> answers("second", "\e[13;1R") |> was_sent("^[[13;1R")
  end

  defp answers(context, name, reply) do
    input = context |> attach_input() |> Map.put("data", reply)
    {nil, context} = World.call!(context, "terminal.write", input, name)
    context
  end

  # The line ends after the answers, so the program shows everything it was sent.
  defp was_sent(context, shown) do
    context = answers(context, "ctl", "\n")
    {output, _, context} = Terminal.await_output(context, "reader", ~r/<.*>\r?\nasking/)
    assert [[_, ^shown]] = Regex.scan(~r/<(.*)>/, output)
    context
  end

  step "a second client attaches to it", context do
    {snapshot, context} = Terminal.attach!(context, "second", attach_input(context))
    Map.put(context, :snapshot, snapshot)
  end

  step "the second client first receives a snapshot containing {string}",
       %{args: [text]} = context do
    assert context.snapshot["history"] =~ line(text)
    context
  end

  step "then receives new output as it happens", context do
    context = Terminal.write(context, "default", "echo n''ew-output\n")
    {_, _, context} = Terminal.await_output(context, "second", line("new-output"))
    context
  end

  step "two clients attached to the same terminal", context do
    attached(context, ["default", "second"])
  end

  # 3 MiB of numbered lines, saved: no client reads them as they are printed.
  step "a terminal has several megabytes of retained output on the MC", context do
    {_, context} = Terminal.open!(context, %{}, "ctl")

    print =
      ~s|awk 'BEGIN { s = sprintf("%1000s", ""); for (i = 1; i <= 3000; i++) printf "%05d%s\\n", i, s }'|

    context = Terminal.write(context, "ctl", "#{print}; echo __printed''__\n")
    Terminal.await_persisted(context, context.terminal, line("__printed__"), 20_000)
    Terminal.await_prompt(context.terminal, "")
    {snapshot, context} = Terminal.attach!(context, "whole", attach_input(context))
    assert byte_size(snapshot["history"]) > 3_000_000
    Map.put(context, :whole, snapshot)
  end

  step "a client attaches with a {int} KiB history limit", %{args: [kib]} = context do
    input = Map.put(attach_input(context), "maxHistoryBytes", kib * 1024)
    {snapshot, context} = Terminal.attach!(context, "later", input)
    Map.merge(context, %{snapshot: snapshot, history_limit: kib * 1024})
  end

  step "the MC sends only the trailing history within that byte limit", context do
    history = context.snapshot["history"]
    assert byte_size(history) in (context.history_limit - 100)..context.history_limit
    assert String.ends_with?(context.whole["history"], history)
    context
  end

  step "live output continues from where the trimmed snapshot ended", context do
    assert context.snapshot["sequence"] == context.whole["sequence"]
    context = Terminal.write(context, "later", "echo a''fter\n")
    {output, events, context} = Terminal.await_output_idle(context, "later", line("after"))
    assert hd(events)["sequence"] == context.snapshot["sequence"] + 1

    # No gap and nothing twice: together they end what the MC holds now.
    {whole, context} = Terminal.attach!(context, "third", attach_input(context))
    assert String.ends_with?(whole["history"], context.snapshot["history"] <> output)
    context
  end

  # Two subscriptions ("pages") of the one client, as the Qt client makes
  # when two of its pages watch one terminal.
  step "one client attached twice to the same terminal", context do
    {_snapshot, context} = Terminal.open!(context, %{}, "ctl")
    input = attach_input(context)
    shape = %{"type" => "terminal", "mc" => Atom.to_string(node()), "input" => input}

    {pages, context} =
      Enum.map_reduce(1..2, context, fn _, context ->
        id = System.unique_integer([:positive])
        client = Mc.sub(World.client(context, "default"), id, shape)
        {_frame, client} = Mc.await(client, &(&1["id"] == id), 5_000)
        {id, World.put_client(context, "default", client)}
      end)

    Map.put(context, :pages, pages)
  end

  step "the terminal prints {string}", %{args: [text]} = context do
    {first, rest} = String.split_at(text, 1)
    Terminal.write(context, "default", "echo #{first}''\"#{rest}\"\n")
  end

  step "both pages receive {string}", %{args: [text]} = context do
    await_pages(context, context.pages, text)
  end

  step "one page leaves", context do
    [first, second] = context.pages
    client = Mc.unsub(World.client(context, "default"), first)
    # An unsub has no reply; the pong to a ping sent after it says it is done.
    client = WsClient.send_json(client, %{"t" => "ping"})
    {_pong, client} = Mc.await(client, &(&1["t"] == "pong"), 5_000)

    context
    |> World.put_client("default", client)
    |> Map.put(:pages, [second])
    |> Map.put(:left_page, first)
  end

  step "the other page receives {string}", %{args: [text]} = context do
    context = await_pages(context, context.pages, text)
    assert context |> Map.get(:page_output, %{}) |> Map.get(context.left_page, "") == ""
    context
  end

  step "one client runs {string}", %{args: [command]} = context do
    context = Terminal.write(context, "default", "#{command}; echo __ran''__\n")
    {output, _, context} = Terminal.await_output(context, "default", "__ran__")
    Map.put(context, :ran, output)
  end

  step "both clients receive the date", context do
    year = Integer.to_string(Date.utc_today().year)
    [date] = Regex.run(~r/[^\r\n]*\d\d:\d\d:\d\d[^\r\n]*/, context.ran)
    assert date =~ year
    {output, _, context} = Terminal.await_output(context, "second", "__ran__")
    assert output =~ date
    context
  end

  step "the thread has no terminal {string}", %{args: [terminal]} = context do
    context = Terminal.ensure(context)
    input = Terminal.input(context, %{"terminalId" => terminal})
    assert Registry.lookup(HalC2.Terminal.Registry, {input["threadId"], terminal}) == []
    context
  end

  step "a client attaches to {string} in {string}", %{args: [terminal, path]} = context do
    input =
      Terminal.input(context, %{"terminalId" => terminal, "cwd" => Terminal.mkdir(context, path)})

    {frame, context} = Terminal.attach(context, "default", input)
    context |> Terminal.put_input(input) |> Map.merge(%{frame: frame, snapshot: snapshot(frame)})
  end

  step "the client receives its snapshot", context do
    %{"threadId" => thread, "terminalId" => terminal} = context.terminal

    assert %{"t" => "terminal", "event" => %{"type" => "snapshot"}} = context.frame

    assert %{"threadId" => ^thread, "terminalId" => ^terminal, "status" => "running"} =
             context.snapshot

    context
  end

  step "a client attaches asking to restart it if it is not running", context do
    input = Map.put(context.terminal, "restartIfNotRunning", true)
    {snapshot, context} = Terminal.attach!(context, "later", input)
    Map.put(context, :snapshot, snapshot)
  end

  step "a new shell starts", context do
    assert %{"status" => "running", "pid" => pid, "exitCode" => nil} = context.snapshot
    assert File.read_link!("/proc/#{pid}/cwd") == context.terminal["cwd"]
    Terminal.await_prompt(context.terminal, "")
    context
  end

  step "the client is told the terminal restarted", context do
    # The snapshot is the new shell's: the old one's output is gone.
    refute context.snapshot["history"] =~ line("done")
    {output, context} = Terminal.run(context, "later", "echo $$")
    assert output =~ line(Integer.to_string(context.snapshot["pid"]))
    context
  end

  step "a terminal whose shell has exited after printing {string}", %{args: [text]} = context do
    Terminal.exited(context, text)
  end

  step "a client attaches without asking for a restart", context do
    {snapshot, context} = Terminal.attach!(context, "later", context.terminal)
    Map.put(context, :snapshot, snapshot)
  end

  step "the client receives the history containing {string}", %{args: [text]} = context do
    assert context.snapshot["history"] =~ line(text)
    context
  end

  step "the terminal is reported as exited", context do
    assert %{"status" => "exited", "exitCode" => 0, "pid" => nil} = context.snapshot
    context
  end

  step "a client attached to a running terminal", context do
    attached(context, ["default", "viewer"])
  end

  step "the client disconnects", context do
    client = World.client(context, "viewer")
    Mint.HTTP.close(client.conn)

    context
    |> Map.update!(:clients, &Map.delete(&1, "viewer"))
    |> Map.update!(:terminal_subs, &Map.delete(&1, "viewer"))
  end

  step "its output keeps being recorded", context do
    {_, context} = Terminal.run(context, "default", "echo s''till-here")
    {snapshot, context} = Terminal.attach!(context, "later", attach_input(context))
    assert snapshot["history"] =~ line("still-here")
    context
  end

  # The MC's leaving is told to the sockets as their monitor of the terminal
  # would tell it: this MC never leaves its own cluster.
  step "the terminal's MC leaves the cluster for a moment", context do
    input = Terminal.input(context)
    key = {input["threadId"], input["terminalId"]}
    [{pid, _}] = Registry.lookup(HalC2.Terminal.Registry, key)
    sockets = Map.keys(:sys.get_state(pid).subscribers)
    away = :"hal-c2@away"
    for socket <- sockets, do: send(socket, {:hal_c2_terminal_down, away, key, :noconnection})
    Map.merge(context, %{lost_sockets: sockets, lost_mc: away})
  end

  step "the client is told in the terminal that the connection was lost", context do
    {_event, context} =
      Terminal.await_event(
        context,
        "viewer",
        &(&1["type"] == "error" and &1["message"] =~ "lost the connection")
      )

    context
  end

  step "the terminal's MC is back", context do
    for socket <- context.lost_sockets, do: send(socket, {:nodeup, context.lost_mc, []})
    context
  end

  step "the client is asked to attach again", context do
    id = Map.fetch!(context.terminal_subs, "viewer")

    {_frame, client} =
      Mc.await(World.client(context, "viewer"), &(&1["t"] == "resync" and &1["id"] == id), 5_000)

    World.put_client(context, "viewer", client)
  end

  step "attaching again follows the terminal's output", context do
    {_snapshot, context} = Terminal.attach!(context, "viewer", attach_input(context))
    context = Terminal.write(context, "default", "echo b''ack-again\n")
    {_, _, context} = Terminal.await_output(context, "viewer", line("back-again"))
    context
  end

  # --- history on disk and its limits -----------------------------------------------

  step "a terminal that has printed {string}", %{args: [text]} = context do
    context |> attached(["default"]) |> print("default", text)
  end

  step "a client closes the terminal without deleting its history", context do
    {nil, context} = World.call!(context, "terminal.close", session(context), "ctl")
    refute_running(context.terminal)
    context
  end

  step "later opens the same terminal again", context do
    {:ok, saved} = File.read(Terminal.history_file(context, context.terminal))
    {_, context} = Terminal.open!(context, %{}, "ctl")
    {snapshot, context} = Terminal.attach!(context, "later", attach_input(context))
    Map.merge(context, %{saved: saved, snapshot: snapshot})
  end

  step "the new shell's history begins with {string}", %{args: [text]} = context do
    assert context.saved =~ line(text)
    assert String.starts_with?(context.snapshot["history"], context.saved)
    context
  end

  # 2,200 numbered lines of 1 KiB, under the 5,000 lines a history keeps.
  step "a terminal that printed 2 MiB before its shell exited", context do
    {_, context} = Terminal.open!(context, %{}, "ctl")
    {_, context} = Terminal.attach!(context, "default", attach_input(context))

    print =
      ~s|awk 'BEGIN { s = sprintf("%1000s", ""); for (i = 1; i <= 2200; i++) printf "%05d%s\\n", i, s }'|

    context = Terminal.write(context, "default", "#{print}; exit 0\n")
    {_, context} = Terminal.await_event(context, "default", &(&1["type"] == "exited"), 30_000)
    evict(context)

    saved = File.read!(Terminal.history_file(context, context.terminal))
    assert byte_size(saved) >= 2 * 1024 * 1024
    assert saved =~ line("02200" <> String.duplicate(" ", 1000))
    Map.put(context, :saved, saved)
  end

  step "the new shell's history holds the newest 512 KiB of that output", context do
    history = context.snapshot["history"]
    assert byte_size(history) in (512 * 1024 - 3)..(512 * 1024)
    assert String.ends_with?(context.saved, history)
    context
  end

  # Its output saved, as the 2 MiB one's above. The program is `printf`: the mouse and the
  # keyboard before it switches to the alternate screen, the cursor on it.
  step "a terminal whose shell exited while a full-screen program had hidden the cursor and captured the mouse",
       context do
    context = context |> attached(["default"]) |> print("default", "before the program")

    program =
      "\\033[?1000h\\033[?1006h\\033[?1h\\033[?2004h\\033[>1u" <>
        "\\033[?1049h\\033[?25l\\033[2J~ a f''ile"

    context = Terminal.write(context, "default", "printf '#{program}'; exit 1\n")
    {_, context} = Terminal.await_event(context, "default", &(&1["type"] == "exited"))
    evict(context)

    saved = File.read!(Terminal.history_file(context, context.terminal))
    assert saved =~ "\e[?25l\e[2J~ a file" and saved =~ "\e[?1000h"
    context
  end

  step "the history is shown with the cursor visible", context do
    history = context.snapshot["history"]
    assert shown(history) =~ line("before the program")
    refute history =~ "~ a file"
    assert private_modes(history)["1049"] in [nil, "l"]
    assert private_modes(history)["25"] in [nil, "h"]
    context
  end

  step "keys and the mouse reach the new shell as ordinary input", context do
    history = context.snapshot["history"]
    modes = private_modes(history)
    # Mouse reports, cursor keys as an application's, a paste in brackets.
    for mode <- ~w(1000 1006 1 2004), do: assert(modes[mode] in [nil, "l"], "#{mode} is on")
    # Keys encoded by the Kitty protocol, pushed and popped.
    pushed = length(String.split(history, "\e[>1u"))
    assert length(String.split(history, "\e[<1u")) == pushed

    {_, context} = Terminal.attach!(context, "later", attach_input(context))
    {output, context} = Terminal.run(context, "later", "echo k''eys")
    assert output =~ line("keys")
    context
  end

  # The MC let an ended terminal go, as it does past its limit of them
  # (`HalC2.Terminal.Hub`): opened again, it starts from disk.
  defp evict(context) do
    pid = Terminal.session(context.terminal)
    ref = Process.monitor(pid)
    send(pid, :evict)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
  end

  # Each DEC private mode `output` sets, with how it leaves it: "h" (on) or "l".
  defp private_modes(output) do
    for [_, modes, final] <- Regex.scan(~r/\e\[\?([\d;]+)([hl])/, output),
        mode <- String.split(modes, ";"),
        into: %{},
        do: {mode, final}
  end

  # The busy terminals' output comes from a stand-in for their shells, gated on their
  # saves: each save of a busy terminal is answered with more output, so none goes quiet,
  # and nothing prints in between. The feeder also traces every save it sees, with
  # its time.
  step "four terminals that never stop printing", context do
    busy =
      for n <- 1..4 do
        {_, context} = Terminal.open!(context, %{"terminalId" => "busy-#{n}"}, "ctl")
        Terminal.session(context.terminal)
      end

    test = self()
    ref = make_ref()
    feeder = spawn_link(fn -> feed(test, ref) end)
    ExUnit.Callbacks.on_exit(fn -> Process.exit(feeder, :kill) end)

    for pid <- busy do
      :erlang.trace(pid, true, [:receive, :monotonic_timestamp, {:tracer, feeder}])
      send(feeder, {:busy, pid, :sys.get_state(pid).os_pid})
    end

    Map.merge(context, %{busy: busy, feeder: feeder, feed_ref: ref})
  end

  step "a fifth terminal whose output has just gone quiet", context do
    {_, context} = Terminal.open!(context, %{"terminalId" => "quiet"}, "ctl")
    pid = Terminal.session(context.terminal)
    :erlang.trace(pid, true, [:receive, :monotonic_timestamp, {:tracer, context.feeder}])
    send(pid, {:stdout, :sys.get_state(pid).os_pid, "quiet-output\r\n"})
    # Taken in by now, its save is due at most half a second from here.
    :sys.get_state(pid)
    Map.merge(context, %{quiet: pid, quiet_at: :erlang.monotonic_time()})
  end

  step "the MC next saves terminal history", context do
    ref = context.feed_ref
    quiet = context.quiet
    assert_receive {^ref, :saved, ^quiet, quiet_saved}, 5_000
    Map.put(context, :quiet_saved, quiet_saved)
  end

  step "the fifth terminal's history is saved after at most one batch of the busy terminals",
       context do
    ref = context.feed_ref
    send(context.feeder, {:report, self()})
    assert_receive {^ref, :saves, saves}, 5_000

    busy_saves =
      for {pid, at} <- saves,
          pid in context.busy,
          at > context.quiet_at and at < context.quiet_saved,
          do: pid

    assert busy_saves == Enum.uniq(busy_saves), "a busy terminal saved twice first"
    assert File.read!(Terminal.history_file(context, context.terminal)) =~ "quiet-output"
    context
  end

  defp feed(test, ref, busy \\ %{}, saves \\ []) do
    receive do
      {:busy, pid, os_pid} ->
        send(pid, {:stdout, os_pid, "busy\r\n"})
        feed(test, ref, Map.put(busy, pid, os_pid), saves)

      {:trace_ts, pid, :receive, :persist, at} ->
        if os_pid = busy[pid], do: send(pid, {:stdout, os_pid, "busy\r\n"})
        unless busy[pid], do: send(test, {ref, :saved, pid, at})
        feed(test, ref, busy, [{pid, at} | saves])

      {:report, to} ->
        send(to, {ref, :saves, Enum.reverse(saves)})
        feed(test, ref, busy, saves)

      _trace ->
        feed(test, ref, busy, saves)
    end
  end

  step "a terminal whose id is 200 characters long that has printed {string}",
       %{args: [text]} = context do
    {_, context} = Terminal.open!(context, %{"terminalId" => String.duplicate("x", 200)}, "ctl")
    {_, context} = Terminal.attach!(context, "default", attach_input(context))
    print(context, "default", text)
  end

  step "later opens the long terminal again", context do
    {_, context} = Terminal.open!(context, %{}, "ctl")
    {snapshot, context} = Terminal.attach!(context, "later", attach_input(context))
    Map.put(context, :snapshot, snapshot)
  end

  step "its history contains {string}", %{args: [text]} = context do
    assert context.snapshot["history"] =~ line(text)
    context
  end

  # A test cannot mount such a filesystem: the MC's own file names are held to it instead.
  step "the MC's home is on a filesystem that allows file names of at most {int} bytes",
       %{args: [max]} = context do
    Map.put(context, :max_file_name, max)
  end

  step "a delegated thread whose id and terminal id together are {int} characters long",
       %{args: [length]} = context do
    context = Terminal.ensure(context)
    thread = String.pad_trailing("delegated-task-", length - byte_size("setup"), "0123456789")
    input = Terminal.input(context, %{"threadId" => thread, "terminalId" => "setup"})
    Terminal.put_input(context, input)
  end

  step "the thread's setup terminal starts and prints {string}", %{args: [text]} = context do
    context = context |> attached(["default"]) |> print("default", text)
    {nil, context} = World.call!(context, "terminal.close", session(context), "ctl")
    refute_running(context.terminal)
    context
  end

  step "a client opens that terminal again", context do
    names = File.ls!(Path.dirname(Terminal.history_file(context, context.terminal)))
    assert names != []
    for name <- names, do: assert(byte_size(name) <= context.max_file_name, name)

    {_, context} = Terminal.open!(context, %{}, "ctl")
    {snapshot, context} = Terminal.attach!(context, "later", attach_input(context))
    Map.put(context, :snapshot, snapshot)
  end

  step "a client closes the terminal and deletes its history", context do
    input = Map.put(session(context), "deleteHistory", true)
    {nil, context} = World.call!(context, "terminal.close", input, "ctl")
    refute_running(context.terminal)
    context
  end

  step "no saved output remains for that terminal", context do
    refute File.exists?(Terminal.history_file(context, context.terminal))
    # Opening it again starts from nothing.
    {snapshot, _context} = Terminal.open!(context, %{}, "ctl")
    refute snapshot["history"] =~ "secret token"
    context
  end

  step "a thread with terminals 1, 2 and 3", context do
    {pids, context} =
      Enum.map_reduce(1..3, context, fn n, context ->
        {snapshot, context} = Terminal.open!(context, %{"terminalId" => "term-#{n}"}, "ctl")
        {snapshot["pid"], context}
      end)

    Map.put(context, :shell_pids, pids)
  end

  step "a client closes the thread's terminals without naming one", context do
    {nil, context} =
      World.call!(context, "terminal.close", %{"threadId" => context.terminal["threadId"]}, "ctl")

    context
  end

  step "all three shells stop", context do
    Enum.each(context.shell_pids, &Terminal.await_exit/1)

    for n <- 1..3,
        do:
          refute_running(%{
            "threadId" => context.terminal["threadId"],
            "terminalId" => "term-#{n}"
          })

    context
  end

  step "a terminal that keeps printing output", context do
    context = attached(context, ["default"])
    Terminal.write(context, "default", "for i in $(seq 1 50); do echo tick-$i; done\n")
  end

  step "the output stops for half a second", context do
    {_, _, context} = Terminal.await_output(context, "default", line("tick-50"))
    context
  end

  step "the history is written to the MC's terminal store", context do
    # The MC saves at most every 500 ms while output arrives.
    saved = Terminal.await_persisted(context, context.terminal, line("tick-50"))
    assert saved =~ line("tick-1")
    context
  end

  # Printed with no client attached, so the test does not stream it; the MC's
  # own save of the scrollback says when printing finished.
  step ~r/^a terminal that has printed (?<amount>6,000 lines|10 MiB of text)$/,
       %{args: [amount]} = context do
    command =
      case amount do
        "6,000 lines" -> "seq 1 6000"
        "10 MiB of text" -> "yes \"$(printf '%04095d' 7)\" | head -n 2560"
      end

    {_, context} = Terminal.open!(context, %{}, "ctl")
    context = Terminal.write(context, "ctl", "#{command}; echo __printed''__\n")
    Terminal.await_persisted(context, context.terminal, "__printed__", 20_000)
    context
  end

  step "a client attaches", context do
    {snapshot, context} = Terminal.attach!(context, "later", attach_input(context))
    Map.put(context, :snapshot, snapshot)
  end

  step ~r/^the replayed history keeps only the newest (?<kept>5,000 lines|8 MiB of text)$/,
       %{args: [kept]} = context do
    history = context.snapshot["history"]
    assert history =~ "__printed__"

    case kept do
      "5,000 lines" ->
        lines = String.split(history, "\n")
        assert length(lines) in 4_990..5_000

        numbers =
          for l <- lines, n = Regex.run(~r/^(\d+)\r?$/, l, capture: :all_but_first), do: hd(n)

        assert List.last(numbers) == "6000"
        assert String.to_integer(hd(numbers)) > 1_000

      "8 MiB of text" ->
        max = 8 * 1024 * 1024
        assert byte_size(history) in (max - 8 * 1024)..max
    end

    context
  end

  step "a program asked the terminal for its cursor position and colours", context do
    # The questions, and replies as a terminal would send them, in the output.
    context
    |> attached(["default"])
    |> printf(
      "default",
      "q-start\\033[6n\\033]11;?\\033\\\\\\033[12;40R\\033]11;rgb:0000/0000/0000\\033\\\\q-end",
      "q-end"
    )
  end

  step "a client attaches and the history is replayed", context do
    {snapshot, context} = Terminal.attach!(context, "later", attach_input(context))
    Map.put(context, :snapshot, snapshot)
  end

  step "the replay does not contain those questions or their answers", context do
    history = context.snapshot["history"]
    assert history =~ "q-startq-end"

    for sequence <- ["\e[6n", "\e]11;?", "\e[12;40R", "\e]11;rgb"],
        do: refute(history =~ sequence, "#{inspect(sequence)} replayed")

    context
  end

  step "the shell receives no stray replies", context do
    # Anything answered on attach would reach the shell's input before this.
    {output, context} = Terminal.run(context, "later", "true")
    refute output =~ "40R"
    refute output =~ "rgb:"
    context
  end

  step "a program changed the cursor shape and saved the cursor", context do
    context |> attached(["default"]) |> printf("default", "c-start\\033[2 q\\0337c-end", "c-end")
  end

  step "the replay keeps the cursor shape and the saved cursor", context do
    assert context.snapshot["history"] =~ "c-start\e[2 q\e7c-end"
    context
  end

  step "the shell prints an emoji whose bytes arrive in two reads", context do
    context
    |> attached(["default"])
    |> printf("default", "e-start\\360\\237'; sleep 0.2; printf '\\232\\200e-end", "e-end")
  end

  step "the emoji appears once and intact", context do
    history = context.snapshot["history"]
    assert history =~ "e-start🚀e-end"
    assert length(String.split(history, "🚀")) == 2
    refute history =~ "\uFFFD"
    context
  end

  step "the shell prints a colour change whose bytes arrive in two reads", context do
    context
    |> attached(["default"])
    |> printf("default", "s-start\\033['; sleep 0.2; printf '31mred\\033[0ms-end", "s-end")
  end

  step "the colour change is applied and no stray characters appear", context do
    assert context.snapshot["history"] =~ "s-start\e[31mred\e[0ms-end"
    context
  end

  # The typed command splits what it prints with `''`, so that its echo is no match for it.
  step "the terminal prints an unfinished CSI followed by {string}",
       %{args: ["é build done" = text]} = context do
    context
    |> attached(["default"])
    |> printf("default", "\\n\\033[31\\303\\251 build d''one", text)
  end

  step ~r/^the user reconnects to the (session|terminal)$/, context do
    reconnect(context)
  end

  step "a client reconnects and replays saved terminal history", context do
    reconnect(context)
  end

  step "the replay includes {string}", %{args: [text]} = context do
    assert shown(context.snapshot["history"]) =~ line(text)
    context
  end

  # A title of over 9 MiB, more than a history keeps. No client reads it: the MC's save
  # of the terminal says when it is printed.
  step "the history limit cuts through a long window title command followed by {string}",
       %{args: ["OK"]} = context do
    {_, context} = Terminal.open!(context)
    title = "yes 'window title' | head -n 750000 | tr '\\n' ' '"
    command = "printf '\\033]0;'; #{title}; printf '\\aO''K\\n'\n"
    context = Terminal.write(context, "default", command)
    Terminal.await_persisted(context, context.terminal, ~r/OK\r?\n/, 20_000)
    context
  end

  step "the replay shows {string} without exposing any of the title as output",
       %{args: [text]} = context do
    history = context.snapshot["history"]
    assert shown(history) =~ line(text)
    refute shown(history) =~ "title"
    # Something was cut: the whole title is not there either.
    assert byte_size(history) < 1_000_000
    context
  end

  step ~r/^the shell starts (?<sequence>a colour change|a window title|a device control string), cancels it with (?<cancel>CAN|SUB) and then prints "build done"$/,
       %{args: [sequence, cancel]} = context do
    start =
      case sequence do
        "a colour change" -> "\\033[31"
        "a window title" -> "\\033]0;a title"
        "a device control string" -> "\\033P1$ta payload"
      end

    cancel = if cancel == "CAN", do: "\\030", else: "\\032"

    context
    |> attached(["default"])
    |> printf("default", "\\n#{start}#{cancel}build d''one", "build done")
  end

  step "the replay shows {string}", %{args: [text]} = context do
    assert shown(context.snapshot["history"]) =~ line(text)
    context
  end

  step ~r/^the shell prints (?<string>a hyperlink cut short|a window title|a device control string) with no terminator, then coloured "build done", and exits$/,
       %{args: [string]} = context do
    start =
      case string do
        "a hyperlink cut short" -> "\\033]8;;https://example.com/bui"
        "a window title" -> "\\033]0;a title"
        "a device control string" -> "\\033P1$ta payload"
      end

    context = attached(context, ["default"])
    printed = "printf '\\n#{start}\\033[32mbuild d''one\\033[0m\\n'"
    context = Terminal.write(context, "default", "#{printed}; exit 0\n")
    {_, context} = Terminal.await_event(context, "default", &(&1["type"] == "exited"))
    context
  end

  step "the replay shows {string} in its colour, as the live terminal did",
       %{args: [text]} = context do
    drawn = without_strings(context.snapshot["history"])
    assert drawn =~ "\e[32m#{text}\e[0m\r\n"
    context
  end

  # The feature spells the C1 character as an escape.
  step "the shell prints a file holding the double-encoded text {string} and then {string}",
       %{args: [text, "build done" = done]} = context do
    text = String.replace(text, "\\u009d", "\u009d")
    assert text == "â€\u009d"
    context = attached(context, ["default"])
    File.write!(Path.join(context.terminal["cwd"], "garbled.txt"), "\n" <> text <> "\n")
    context = Terminal.write(context, "default", "cat garbled.txt; echo build d''one\n")
    {live, _, context} = Terminal.await_output_idle(context, "default", line(done))
    assert live =~ line(text)
    Map.merge(context, %{garbled: text})
  end

  step "the replay shows that text and {string}, as the live terminal did",
       %{args: [done]} = context do
    history = shown(context.snapshot["history"])
    assert history =~ line(context.garbled)
    assert history =~ line(done)
    context
  end

  # One that draws and one that asks (DECRQSS).
  step "terminal output contains a DCS sequence whose payload includes a BEL byte before ST",
       context do
    context
    |> attached(["default"])
    |> printf(
      "default",
      "d-start\\033P1$tdrawn\\apayload\\033\\\\\\033P$qasked\\apayload\\033\\\\d-end",
      "d-end"
    )
  end

  step "the entire DCS sequence is stripped or handled intact without leaking its trailing bytes",
       context do
    assert shown(context.snapshot["history"]) =~ line("d-startd-end")
    context
  end

  step "terminal output included an ESC Z \\(DECID) identity query", context do
    context |> attached(["default"]) |> printf("default", "z-start\\033Zz-end", "z-end")
  end

  step "the ESC Z query is omitted so the terminal sends no stray identity reply", context do
    assert context.snapshot["history"] =~ "z-startz-end"
    refute context.snapshot["history"] =~ "\eZ"
    context
  end

  step "terminal output contains a CSI device query with an embedded C0 control byte such as backspace or newline",
       context do
    context
    |> attached(["default"])
    |> printf("default", "x-one\\033[\\0106nx-two\\033[0\\ncx-three", "x-three")
  end

  step "the CSI query is stripped without triggering a reply while the embedded C0 control effect is preserved",
       context do
    assert context.snapshot["history"] =~ "x-one\bx-two\r\nx-three\r\n"
    context
  end

  step "terminal output contains an OSC sequence carrying UTF-8 U+009C before its real terminator",
       context do
    context
    |> attached(["default"])
    |> printf(
      "default",
      "o-start\\033]0;left\\302\\234right\\ao-mid\\033]0;left\\302\\234right\\033\\\\o-end",
      "o-end"
    )
  end

  step "the OSC sequence stays intact until its actual BEL or ESC backslash terminator",
       context do
    title = "\e]0;left\u009cright"
    assert context.snapshot["history"] =~ "o-start#{title}\ao-mid#{title}\e\\o-end"
    context
  end

  step "a terminal's recorded history contains a tertiary device-attribute query", context do
    context
    |> attached(["default"])
    |> printf("default", "t-start\\033[=c\\033[=0ct-end", "t-end")
  end

  step "a client attaches to that terminal", context do
    {snapshot, context} = Terminal.attach!(context, "later", attach_input(context))
    Map.put(context, :snapshot, snapshot)
  end

  step "the replayed history omits the tertiary device-attribute query", context do
    assert context.snapshot["history"] =~ "t-startt-end"
    context
  end

  # A client's terminal answers what it is sent, so it is sent nothing that asks.
  step "the client does not emit an unsolicited device-attribute reply into the shell", context do
    refute context.snapshot["history"] =~ ~r/\e\[[0-9;>=?]*c/
    {output, context} = Terminal.run(context, "later", "true")
    refute output =~ "!|"
    context
  end

  # The client's connection is gone, and it attaches from a new one.
  defp reconnect(context) do
    Mint.HTTP.close(World.client(context, "default").conn)
    input = Map.put(attach_input(context), "resume", true)

    {snapshot, context} =
      context
      |> Map.update!(:clients, &Map.delete(&1, "default"))
      |> Map.update(:terminal_subs, %{}, &Map.delete(&1, "default"))
      |> Terminal.attach!("default", input)

    Map.put(context, :snapshot, snapshot)
  end

  # What a terminal prints of `output`: without its strings (OSC, DCS, SOS, PM, APC), and
  # without the other sequences. A string runs to its terminator, a CAN or SUB, or the ESC
  # of the next sequence.
  defp shown(output),
    do: String.replace(without_strings(output), ~r/\e\[[0-?]*[ -\/]*[@-~]|\e[ -\/]*[0-~]/, "")

  defp without_strings(output) do
    String.replace(
      output,
      ~r/\e(\][^\a\e\x18\x1A]*(\a|\z)?|[PX^_][^\e\x18\x1A]*)(\e\\|\x18|\x1A)?/,
      ""
    )
  end

  step "the shell prints bytes that are not valid UTF-8", context do
    context = attached(context, ["default", "second"])
    Terminal.write(context, "default", "printf 'bad-\\377-bytes\\n'\n")
  end

  step "attached clients see a replacement character in their place", context do
    for name <- ["default", "second"], reduce: context do
      context ->
        {_, _, context} = Terminal.await_output(context, name, line("bad-\uFFFD-bytes"))
        context
    end
  end

  # --- watching the MC's terminals ------------------------------------------------

  step "the MC runs terminals for two threads", context do
    open_threads(context, ["th-one", "th-two"])
  end

  step "a client starts watching the MC's terminals", context do
    watch(context)
  end

  step "it first receives both terminals", context do
    assert %{"type" => "snapshot", "terminals" => terminals} = context.watch_frame["event"]
    assert Enum.sort(Enum.map(terminals, & &1["threadId"])) == ["th-one", "th-two"]
    context
  end

  step "then it is told each time a terminal is added, changes or goes away", context do
    input = Terminal.input(context, %{"threadId" => "th-three"})
    {_, context} = World.call!(context, "terminal.open", input, "ctl")

    context =
      await_watch(
        context,
        &match?(
          %{"type" => "upsert", "terminal" => %{"threadId" => "th-three", "status" => "running"}},
          &1
        )
      )

    write = Map.merge(Map.take(input, ["threadId", "terminalId"]), %{"data" => "exit 3\n"})
    {nil, context} = World.call!(context, "terminal.write", write, "ctl")

    context =
      await_watch(
        context,
        &match?(
          %{
            "type" => "upsert",
            "terminal" => %{"threadId" => "th-three", "status" => "exited", "exitCode" => 3}
          },
          &1
        )
      )

    {nil, context} =
      World.call!(context, "terminal.close", Map.take(input, ["threadId", "terminalId"]), "ctl")

    await_watch(context, &match?(%{"type" => "remove", "threadId" => "th-three"}, &1))
  end

  step "a client is watching the MC's terminals", context do
    context |> open_threads(["th-one", "th-two"]) |> watch()
  end

  step "another client closes one of the terminals", context do
    {nil, context} =
      World.call!(
        context,
        "terminal.close",
        %{"threadId" => "th-one", "terminalId" => "term-1"},
        "ctl"
      )

    context
  end

  step "the watching client is told that terminal was removed", context do
    await_watch(
      context,
      &match?(%{"type" => "remove", "threadId" => "th-one", "terminalId" => "term-1"}, &1)
    )
  end

  # --- terminals on other MCs -----------------------------------------------------

  step "a thread whose terminal runs on the second MC", context do
    peer = context.peer
    :ok = :erpc.call(peer, System, :put_env, ["SHELL", "/bin/sh"])

    input =
      Terminal.input(context, %{
        "threadId" => "th-peer",
        "cwd" => Terminal.mkdir(context, "/work/peer")
      })

    {:ok, _} = :erpc.call(peer, HalC2.Terminal, :open, [input])

    # Something printed there before anyone attaches. It is typed before the
    # shell's first prompt, so the leading newline keeps it on a line of its own.
    Task.async(fn ->
      {:ok, _} = :erpc.call(peer, HalC2.Terminal, :attach, [input, self()])
      data = "printf '\\n%s\\n' p''eer-history\n"
      {:ok, nil} = :erpc.call(peer, HalC2.Terminal, :write, [Map.put(input, "data", data)])

      await_peer_output(line("peer-history"), "")
    end)
    |> Task.await()

    Terminal.put_input(context, input)
  end

  step "a client connected to the first MC attaches to that terminal", context do
    input = attach_input(context)
    {frame, context} = Terminal.attach(context, "default", input, Atom.to_string(context.peer))
    Map.merge(context, %{frame: frame, snapshot: snapshot(frame)})
  end

  step "the client receives the terminal's history and live output from the second MC",
       context do
    assert context.snapshot["history"] =~ line("peer-history")
    assert context.snapshot["cwd"] == context.terminal["cwd"]
    data = Map.put(attach_input(context), "data", "echo l''ive-from-peer\n")
    {:ok, nil} = :erpc.call(context.peer, HalC2.Terminal, :write, [data])
    {_, _, context} = Terminal.await_output(context, "default", line("live-from-peer"))
    context
  end

  step "a client attaches to a terminal on an MC the cluster does not know", context do
    {frame, context} =
      Terminal.attach(context, "default", Terminal.input(context), "ghost@nowhere")

    Map.put(context, :frame, frame)
  end

  step "the subscription fails with {string}", %{args: [reason]} = context do
    assert %{"t" => "error", "reason" => ^reason} = context.frame
    context
  end

  # --- a shared terminal's size -----------------------------------------------------

  step "a desktop with room for {int} columns and {int} rows is attached to a terminal",
       %{args: [cols, rows]} = context do
    {_snapshot, context} = Terminal.open!(context, %{}, "ctl")
    input = Map.merge(attach_input(context), %{"cols" => cols, "rows" => rows})
    {snapshot, context} = Terminal.attach!(context, "desktop", input)
    Map.merge(context, %{sized: %{"desktop" => snapshot}, size_client: "desktop"})
  end

  step "a phone with room for {int} columns and {int} rows attaches to it",
       %{args: [cols, rows]} = context do
    input = Map.merge(attach_input(context), %{"cols" => cols, "rows" => rows})
    {snapshot, context} = Terminal.attach!(context, "phone", input)

    # The program is asked from the phone, so what the desktop is told stays unread.
    context
    |> Map.update!(:sized, &Map.put(&1, "phone", snapshot))
    |> Map.put(:size_client, "phone")
  end

  step "both clients are told the terminal is {int} columns and {int} rows",
       %{args: [cols, rows]} = context do
    assert %{"cols" => ^cols, "rows" => ^rows} = context.sized["phone"]

    {_event, context} =
      Terminal.await_event(
        context,
        "desktop",
        &(&1["type"] == "activity" and {&1["cols"], &1["rows"]} == {cols, rows})
      )

    context
  end

  # Done once the desktop is told the terminal grew back to its own size.
  step "the phone leaves", context do
    client = Mc.unsub(World.client(context, "phone"), context.terminal_subs["phone"])
    client = WsClient.send_json(client, %{"t" => "ping"})
    {_pong, client} = Mc.await(client, &(&1["t"] == "pong"), 5_000)
    %{"cols" => cols, "rows" => rows} = context.sized["desktop"]

    {_event, context} =
      context
      |> World.put_client("phone", client)
      |> Map.update!(:terminal_subs, &Map.delete(&1, "phone"))
      |> Map.put(:size_client, "desktop")
      |> Terminal.await_event(
        "desktop",
        &(&1["type"] == "activity" and {&1["cols"], &1["rows"]} == {cols, rows})
      )

    context
  end

  # --- a pane's size after a reconnect -------------------------------------------------

  step "a client attached to a running terminal and then made its pane larger", context do
    {_snapshot, context} = Terminal.open!(context, %{}, "ctl")
    opened = %{"cols" => 80, "rows" => 24}
    pane = %{"cols" => 140, "rows" => 45}
    {_, context} = Terminal.attach!(context, "viewer", Map.merge(attach_input(context), opened))
    {nil, context} = resize(context, "viewer", pane)
    Map.merge(context, %{opened_size: opened, pane_size: pane})
  end

  # The client attaches as it did at first, and says the size its pane has by now.
  step "the client's connection drops and comes back", context do
    Mint.HTTP.close(World.client(context, "viewer").conn)
    input = context |> attach_input() |> Map.merge(context.opened_size) |> Map.put("resume", true)

    {_, context} =
      context
      |> Map.update!(:clients, &Map.delete(&1, "viewer"))
      |> Map.update!(:terminal_subs, &Map.delete(&1, "viewer"))
      |> Terminal.attach!("viewer", input)

    {nil, context} = resize(context, "viewer", context.pane_size)
    context
  end

  step "the terminal is sized to the pane as it is now", context do
    {output, context} = Terminal.run(context, "viewer", "stty size")
    %{"cols" => cols, "rows" => rows} = context.pane_size
    assert output =~ line("#{rows} #{cols}")
    Map.put(context, :stty, output)
  end

  step "not to the size it had when it was first opened", context do
    %{"cols" => cols, "rows" => rows} = context.opened_size
    refute context.stty =~ line("#{rows} #{cols}")
    context
  end

  defp resize(context, name, size),
    do: World.call!(context, "terminal.resize", Map.merge(session(context), size), name)

  # --- resuming an attach after a reconnect -------------------------------------------

  step "a client attached to {string}", %{args: [terminal]} = context do
    {_snapshot, context} = Terminal.open!(context, %{"terminalId" => terminal}, "ctl")
    {_snapshot, context} = Terminal.attach!(context, "viewer", attach_input(context))
    context
  end

  step "the user closed {string}", %{args: [terminal]} = context do
    input = Map.put(session(context), "terminalId", terminal)
    {nil, context} = World.call!(context, "terminal.close", input, "ctl")
    context
  end

  # The client attaches again as it did before the connection dropped, cwd and all.
  step "the client reconnects and resumes its attach to {string}",
       %{args: [terminal]} = context do
    Mint.HTTP.close(World.client(context, "viewer").conn)

    input =
      context.terminal
      |> Map.merge(%{"terminalId" => terminal, "resume" => true, "restartIfNotRunning" => true})

    {frame, context} =
      context
      |> Map.update!(:clients, &Map.delete(&1, "viewer"))
      |> Map.update!(:terminal_subs, &Map.delete(&1, "viewer"))
      |> Terminal.attach("viewer", input)

    Map.put(context, :frame, frame)
  end

  step "the client is told {string} is closed", %{args: [terminal]} = context do
    assert %{"t" => "terminal", "event" => %{"type" => "closed", "terminalId" => ^terminal}} =
             context.frame

    context
  end

  step "no shell starts for {string}", %{args: [terminal]} = context do
    refute_running(Map.put(context.terminal, "terminalId", terminal))
    context
  end

  # --- helpers ----------------------------------------------------------------------

  # A line of output reading exactly `text`.
  defp line(text), do: ~r/(^|[\r\n])#{Regex.escape(text)}\r?\n/

  defp session(context), do: Map.take(context.terminal, ["threadId", "terminalId"])
  defp attach_input(context), do: Map.delete(context.terminal, "cwd")

  defp snapshot(%{"event" => %{"type" => "snapshot", "snapshot" => snapshot}}), do: snapshot
  defp snapshot(frame), do: flunk("no snapshot: #{inspect(frame)}")

  defp refute_running(input),
    do:
      assert(
        Registry.lookup(HalC2.Terminal.Registry, {input["threadId"], input["terminalId"]}) == []
      )

  # Output on the "default" client until each page in `ids` has been told a
  # line reading `text` and the prompt after it; what each page was told is kept
  # per page. With the prompt read, no output is left to reach a page that leaves,
  # and the next command typed prints its line at the start of one.
  defp await_pages(context, ids, text, seen \\ %{}) do
    told? = fn id ->
      output = Map.get(seen, id, "")
      output =~ line(text) and Terminal.at_prompt?(output)
    end

    if Enum.all?(ids, told?) do
      Map.put(context, :page_output, seen)
    else
      {frame, client} = HalC2.Test.WsClient.recv(World.client(context, "default"), 5_000)
      context = World.put_client(context, "default", client)

      seen =
        case frame do
          %{"t" => "terminal", "id" => id, "event" => %{"type" => "output", "data" => data}} ->
            Map.update(seen, id, data, &(&1 <> data))

          _ ->
            seen
        end

      await_pages(context, ids, text, seen)
    end
  end

  # Opens the scenario's terminal and attaches the named clients.
  defp attached(context, names) do
    {snapshot, context} = Terminal.open!(context, %{}, "ctl")

    names
    |> Enum.reduce(context, fn name, context ->
      {_, context} = Terminal.attach!(context, name, attach_input(context))
      context
    end)
    |> Map.put(:snapshot, snapshot)
  end

  # Prints `text` as a line of output; the typed command does not contain it. The leading
  # newline keeps it on a line of its own wherever the shell has drawn its prompt, as a
  # prompt can land between the echoed command and its output. Returns with the shell back
  # at its prompt, so the next command typed starts a line.
  defp print(context, name, text) do
    {first, rest} = String.split_at(text, 1)
    context = Terminal.write(context, name, "printf '\\n%s\\n' #{first}''\"#{rest}\"\n")
    {_, _, context} = Terminal.await_output_idle(context, name, line(text))
    context
  end

  # Runs `printf '<format>\n'` and waits for `done` at the end of the line, with
  # the shell back at its prompt like `print/3`, so the next command typed starts a line.
  defp printf(context, name, format, done) do
    context = Terminal.write(context, name, "printf '#{format}\\n'\n")
    {_, _, context} = Terminal.await_output_idle(context, name, ~r/#{Regex.escape(done)}\r?\n/)
    context
  end

  defp open_threads(context, threads) do
    Enum.reduce(threads, context, fn thread, context ->
      {_, context} = Terminal.open!(context, %{"threadId" => thread}, "ctl")
      context
    end)
  end

  defp watch(context) do
    id = System.unique_integer([:positive])

    client =
      Mc.sub(World.client(context, "watcher"), id, %{
        "type" => "terminals",
        "mc" => Atom.to_string(node())
      })

    {frame, client} = Mc.await(client, &(&1["id"] == id))

    context
    |> World.put_client("watcher", client)
    |> Map.merge(%{watch_id: id, watch_frame: frame})
  end

  defp await_watch(context, fun) do
    id = context.watch_id

    {_, client} =
      Mc.await(
        World.client(context, "watcher"),
        &(&1["t"] == "terminals" and &1["id"] == id and fun.(&1["event"])),
        5_000
      )

    World.put_client(context, "watcher", client)
  end

  defp await_peer_output(pattern, acc) do
    receive do
      {:hal_c2_terminal, _key, %{"type" => "output", "data" => data}} ->
        acc = acc <> data
        if acc =~ pattern, do: acc, else: await_peer_output(pattern, acc)

      {:hal_c2_terminal, _key, _event} ->
        await_peer_output(pattern, acc)
    after
      5_000 -> flunk("no #{inspect(pattern)} from the peer in #{inspect(acc)}")
    end
  end

  # --- across a close and reopen --------------------------------------------------------------

  step "the terminal is closed and then opened again", context do
    {{:ok, nil}, context} =
      World.call(
        context,
        "terminal.close",
        Map.take(context.terminal, ["threadId", "terminalId"]),
        "ctl"
      )

    {snapshot, context} =
      Terminal.open!(
        Terminal.put_input(
          context,
          Terminal.input(context, %{"cwd" => Terminal.mkdir(context, "/work/app")})
        ),
        %{},
        "ctl"
      )

    Map.put(context, :reopened, snapshot)
  end

  step "the client is told the terminal closed", context do
    {_, context} = Terminal.await_event(context, "default", &(&1["type"] == "closed"))
    context
  end

  step "receives a snapshot of the new shell", context do
    {event, context} = Terminal.await_event(context, "default", &(&1["type"] == "snapshot"))
    assert event["snapshot"]["pid"] == context.reopened["pid"]
    context
  end

  step "does not have to attach again", context do
    {output, context} = Terminal.run(context, "default", "echo still-''here")
    assert output =~ "still-here"
    context
  end

  # --- output during a snapshot ---------------------------------------------------------------

  step "a running terminal whose shell prints as a client attaches", context do
    {snapshot, context} = Terminal.open!(context)
    Map.put(context, :snapshot, snapshot)
  end

  # The terminal is held until the client's attach is in its mailbox, and the output is
  # put right behind it, the closest output can come to the snapshot.
  step "the shell prints {string} before the client has taken its snapshot",
       %{args: [text]} = context do
    session = Terminal.session(context.terminal)
    :sys.suspend(session)
    :erlang.trace(session, true, [:receive])

    id = System.unique_integer([:positive])
    input = Map.take(context.terminal, ["threadId", "terminalId"])
    shape = %{"type" => "terminal", "mc" => Atom.to_string(node()), "input" => input}
    client = Mc.sub(World.client(context, "default"), id, shape)

    assert_receive {:trace, ^session, :receive, {:"$gen_call", _, {:attach, _, _}}}, 5_000
    send(session, {:stdout, context.snapshot["pid"], text <> "\r\n"})
    :erlang.trace(session, false, [:receive])
    :sys.resume(session)

    context
    |> World.put_client("default", client)
    |> Map.update(:terminal_subs, %{"default" => id}, &Map.put(&1, "default", id))
    |> Map.put(:printed, text)
  end

  step "the client receives its snapshot first", context do
    {event, context} = Terminal.await_event(context, "default", fn _ -> true end)
    assert %{"type" => "snapshot", "snapshot" => %{"history" => history}} = event
    refute history =~ context.printed
    context
  end

  step "then receives {string} exactly once", %{args: [text]} = context do
    context = Terminal.write(context, "default", "echo after-''snapshot\n")
    {output, events, context} = Terminal.await_output(context, "default", ~r/after-snapshot\r?\n/)
    assert length(String.split(output, text)) == 2
    Map.put(context, :after_snapshot, events)
  end

  step "receives no second snapshot", context do
    refute Enum.any?(context.after_snapshot, &(&1["type"] == "snapshot"))
    context
  end

  # --- output through an exit -----------------------------------------------------------------

  step "the shell prints {string} and {string} and exits at once",
       %{args: [first, second]} = context do
    {_, context} = Terminal.attach!(context, "default", Map.delete(context.terminal, "cwd"))
    quoted = &(String.split_at(&1, 1) |> then(fn {a, b} -> "#{a}''#{b}" end))

    context =
      Terminal.write(
        context,
        "default",
        "printf '#{quoted.(first)}\\n'; printf '#{quoted.(second)}\\n'; exit 0\n"
      )

    {output, context} = until_exit(context, "")
    Map.put(context, :before_exit, output)
  end

  step "attached clients receive {string}, then {string}, then the exit",
       %{args: [first, second]} = context do
    # `until_exit/2` read up to the exit, so all of this came before it.
    assert context.before_exit =~ ~r/#{first}\r?\n#{second}/
    context
  end

  step "a client attaching afterwards receives a snapshot that already includes the exit",
       context do
    {snapshot, context} =
      Terminal.attach!(context, "later", Map.take(context.terminal, ["threadId", "terminalId"]))

    assert %{"status" => "exited", "exitCode" => 0, "history" => history} = snapshot
    assert history =~ ~r/first\r?\nsecond/
    context
  end

  defp until_exit(context, output) do
    {event, context} = Terminal.await_event(context, "default", fn _ -> true end)

    case event do
      %{"type" => "exited"} -> {output, context}
      %{"type" => "output", "data" => data} -> until_exit(context, output <> data)
      _ -> until_exit(context, output)
    end
  end

  # --- ended terminals in memory --------------------------------------------------------------

  step "the MC holds {int} terminals whose shells have ended", %{args: [count]} = context do
    {running, context} = Terminal.open!(context, %{"terminalId" => "still-running"})
    path = Path.join(context.mc.home, "short-shell")
    File.write!(path, "#!/bin/sh\necho ended-output\n")
    File.chmod!(path, 0o755)
    Terminal.put_env("SHELL", path)
    for n <- 1..count, do: end_shell(context, "ended-#{n}")
    Map.merge(context, %{running: running, ended_count: count})
  end

  step "another terminal's shell ends", context do
    keys = for n <- 1..context.ended_count, do: "ended-#{n}"
    watched = Map.new(keys, &{Process.monitor(Terminal.session(ended_input(context, &1))), &1})
    before = HalC2.Terminal.Hub.summaries()
    end_shell(context, "one-more")
    assert_receive {:DOWN, ref, :process, _, :normal}, 5_000
    Map.merge(context, %{evicted: Map.fetch!(watched, ref), before_eviction: before})
  end

  step "the ended terminal that changed least recently is dropped from the MC's list", context do
    summaries = HalC2.Terminal.Hub.summaries()
    refute Enum.any?(summaries, &(&1["terminalId"] == context.evicted))
    # One went: the limit holds, the newest terminal included.
    assert Enum.any?(summaries, &(&1["terminalId"] == "one-more"))
    assert Enum.count(summaries, &(&1["status"] in ~w(exited error))) == context.ended_count

    ended = Enum.filter(context.before_eviction, &(&1["status"] in ~w(exited error)))
    oldest = ended |> Enum.map(& &1["updatedAt"]) |> Enum.min()
    assert Enum.find(ended, &(&1["terminalId"] == context.evicted))["updatedAt"] == oldest
    context
  end

  step "its saved output stays on disk", context do
    file = Terminal.history_file(context, ended_input(context, context.evicted))
    assert File.read!(file) =~ "ended-output"
    context
  end

  step "a terminal whose shell is running is never dropped", context do
    assert File.exists?("/proc/#{context.running["pid"]}")
    assert Enum.any?(HalC2.Terminal.Hub.summaries(), &(&1["terminalId"] == "still-running"))
    context
  end

  defp ended_input(context, terminal), do: Terminal.input(context, %{"terminalId" => terminal})

  # Opens a terminal whose shell ends at once, as a process attached to it hears.
  defp end_shell(context, terminal) do
    input = ended_input(context, terminal)
    {:ok, _} = HalC2.Terminal.open(input)
    {:ok, snapshot} = HalC2.Terminal.attach(Map.delete(input, "cwd"), self())

    if snapshot["status"] not in ~w(exited error),
      do:
        assert_receive(
          {:hal_c2_terminal, _, %{"type" => type}} when type in ~w(exited error),
          5_000
        )

    HalC2.Terminal.detach(input["threadId"], terminal, self())
  end

  # --- the older log layout -------------------------------------------------------------------

  step "the terminal log folder holds an old per-thread file for {string} with the text {string}",
       %{args: [thread, text]} = context do
    context = Terminal.ensure(context)
    input = Terminal.input(context, %{"threadId" => thread})
    legacy = Path.join(Path.dirname(Terminal.history_file(context, input)), "#{thread}.log")
    File.mkdir_p!(Path.dirname(legacy))
    File.write!(legacy, text <> "\r\n")
    Map.put(context, :legacy_file, legacy)
  end

  step "a client opens the default terminal of {string}", %{args: [thread]} = context do
    {snapshot, context} =
      Terminal.open!(context, %{"threadId" => thread, "terminalId" => "term-1"})

    Map.put(context, :snapshot, snapshot)
  end

  step "the history begins with {string}", %{args: [text]} = context do
    assert String.starts_with?(context.snapshot["history"], text)
    context
  end

  step "the old file is replaced by the default terminal's own saved file", context do
    refute File.exists?(context.legacy_file)
    assert File.read!(Terminal.history_file(context, context.terminal)) =~ "old build"
    context
  end

  step "the terminal {string} of that thread does not receive the old text",
       %{args: [terminal]} = context do
    {snapshot, context} = Terminal.open!(context, %{"terminalId" => terminal})
    refute snapshot["history"] =~ "old build"
    context
  end
end
