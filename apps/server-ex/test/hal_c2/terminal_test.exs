defmodule HalC2.TerminalTest do
  use ExUnit.Case, async: false

  alias HalC2.Terminal
  alias HalC2.Terminal.History

  describe "history" do
    # What a terminal's history holds, and what an attach is sent, after `output`.
    defp stored(output), do: History.new() |> History.append(output) |> History.value()

    test "drops terminal queries and replies but keeps what draws" do
      colored = "\e[1;32mok\e[0m"
      queries = "\e[6n\e[12;5R\e[c\e[>0;276;0c\e]11;?\a\e]10;rgb:ffff/ffff/ffff\e\\\eP$qm\e\\"
      assert stored(queries <> colored) == colored
      # A window title (OSC 2) and DECSCUSR stay.
      assert stored("\e]2;title\a\e[2 q") == "\e]2;title\a\e[2 q"
      # DECID, tertiary device attributes, the clipboard, the window's size and title.
      assert stored("a\eZ\e[=c\e[=0c\e]52;clipboard;?\a\e[14t\e[21tb") == "ab"
      # Setting the clipboard, a palette colour and the window's title stack ask nothing.
      kept = "\e]52;c;aGk=\a\e]4;1;#ff0000\a\e[22;0t"
      assert stored(kept) == kept
    end

    test "holds a sequence split across reads until it completes" do
      history = History.append(History.new(), "a\e[12;")
      assert History.value(history) == "a"
      assert history |> History.append("5Rb") |> History.value() == "ab"
      assert history |> History.append("5Hb") |> History.value() == "a\e[12;5Hb"
      # A client attaching meanwhile is sent the start, for the live output to complete.
      assert History.replay(history) == "a\e[12;"
      assert "\e]11;?" |> then(&History.append(History.new(), &1)) |> History.value() == ""
    end

    test "a string is a query or not however it arrives" do
      for ask <- ["\e]4;1;?\a", "\e]4;#{String.duplicate("1", 40)};?\a", "\eP+q544e\e\\"] do
        split = for <<c <- ask>>, reduce: History.new(), do: (h -> History.append(h, <<c>>))
        assert History.value(split) == stored(ask)
      end
    end

    test "output after a cancelled sequence is kept" do
      assert stored("a\e[31\x18build done") == "abuild done"
      assert stored("a\e]0;tit\x1Abuild done") == "a\e]0;tit\x1Abuild done"
      assert stored("a\ePq#0\x18build done") == "a\ePq#0\x18build done"
      assert stored("a\e[31\e[32mbuild done") == "a\e[32mbuild done"
      # One that had read as a query is left out up to where it was cancelled.
      assert stored("a\e]11;?\x18build done") == "abuild done"
    end

    test "output after a string that never ended is kept" do
      for start <- ["\e]8;;https://exa", "\e]0;a title", "\eP1$tx", "\e^note", "\e_note"] do
        assert stored(start <> "\e[32mbuild done") == start <> "\e\\\e[32mbuild done"
      end
    end

    test "a character outside ASCII ends an incomplete CSI and is kept" do
      assert stored("a\e[31é build done") == "aé build done"
    end

    test "characters in U+0080 to U+009F are text, and end no string" do
      assert stored("â€\u009d\u0090\u009b build done") == "â€\u009d\u0090\u009b build done"
      title = "\e]0;a\u009cb\a"
      assert stored(title <> "done") == title <> "done"
    end

    test "a BEL ends an OSC, and is part of any other string" do
      assert stored("\e]0;t\aafter") == "\e]0;t\aafter"
      assert stored("\eP1$tpay\aload\e\\after") == "\eP1$tpay\aload\e\\after"
      assert stored("\eP$qpay\aload\e\\after") == "after"
    end

    test "a control character inside a sequence takes effect in front of it" do
      assert stored("ab\e[\b6nc") == "ab\bc"
      assert stored("ab\e[3\n1mc") == "ab\n\e[31mc"
    end

    test "a sequence without an end is held in bounded memory, and none of it is text" do
      history = History.append(History.new(), "a\e[" <> String.duplicate("1;", 1_000_000))
      assert byte_size(:erlang.term_to_binary(history)) < 4_096
      assert history |> History.append("mb") |> History.value() == "ab"

      # A string over the byte limit is dropped to its end, wherever its chunks fall.
      history = History.append(History.new(max_bytes: 100), "old\e]0;")

      history =
        Enum.reduce(1..100, history, fn _, history -> History.append(history, "a title ") end)

      assert History.value(history) == ""
      assert history |> History.append("more\aOK") |> History.value() == "OK"
    end

    test "keeps the last lines and bytes" do
      history = History.new(max_lines: 3, max_bytes: 1_000)
      history = Enum.reduce(1..5, history, &History.append(&2, "line #{&1}\n"))
      assert History.value(history) == "line 3\nline 4\nline 5\n"

      # A line that arrived in two chunks is kept whole when the first chunk is cut.
      history = History.new(max_lines: 2, max_bytes: 1_000)
      history = Enum.reduce(["a\nb", "c\n", "d\n"], history, &History.append(&2, &1))
      assert History.value(history) == "bc\nd\n"

      history = History.append(History.new(max_lines: 100, max_bytes: 8), "ab€cdefgh")
      # Never cuts through a character.
      assert History.value(history) == "cdefgh"
    end

    test "output longer than the history keeps its last lines, as when it came in pieces" do
      # Wider than the part of the output that is looked at first.
      lines = for n <- 1..5_000, do: "#{n} #{String.duplicate("x", 40)}\n"
      output = "\e[31m" <> Enum.join(lines) <> "partial"
      history = History.new(max_lines: 3_000) |> History.append("before\n")
      whole = History.append(history, output)

      assert History.value(whole) == Enum.join(Enum.drop(lines, 2_001)) <> "partial"
      assert whole.lines == 2_999
      assert whole.bytes == byte_size(History.value(whole))
      assert Enum.reduce(lines, history, &History.append(&2, &1)).lines == 3_000

      # A line limit inside a title starts after it.
      title = "\e]0;" <> String.duplicate("a\n", 10) <> "\a"
      history = History.new(max_lines: 3) |> History.append(title <> "OK")
      assert History.value(history) == "OK"
    end

    test "a limit that cuts through a sequence starts after it" do
      title = "\e]0;" <> String.duplicate("long title ", 20) <> "\a"

      for max <- 2..byte_size(title) do
        assert History.new(max_bytes: max) |> History.append(title <> "OK") |> History.value() ==
                 "OK"

        assert History.new() |> History.append(title <> "OK") |> History.replay(max) == "OK"
      end

      whole = History.append(History.new(), title <> "OK")
      assert History.replay(whole, byte_size(title) + 2) == title <> "OK"
      assert History.replay(whole, 1) == "K"
    end

    test "a replay cut inside a string still being printed goes on with the live output" do
      history = History.append(History.new(), "text\e]0;" <> String.duplicate("title ", 20))
      # The rest of the title follows live: it is a string here too, which nothing shows.
      assert History.replay(history, 50) == "\e]9999;"
      assert History.replay(history) == History.value(history)
    end

    test "a history saved while text ran on in the scanner's older form is read on" do
      older = %{History.new() | pending: "\e[3"}
      assert older |> History.append("1mred") |> History.value() == "\e[31mred"
      assert History.replay(older) == "\e[3"
    end

    test "a new shell starts without what the last one left on" do
      mouse = "\e[?25l\e[?1000h\e[?1006h\e[?2004h"
      reopened = History.value(History.reopen("$ top\r\n" <> mouse, 1_000))
      assert "$ top\r\n" <> ^mouse <> resets = reopened
      for reset <- ~w([?25h [?1000l [?1006l [?2004l), do: assert(resets =~ "\e" <> reset)

      # What was switched off again needs nothing, and saved twice says it once.
      assert History.value(History.reopen("a\e[31mb\e[0m\e[?25l\e[?25h", 1_000)) ==
               "a\e[31mb\e[0m\e[?25l\e[?25h"

      assert History.value(History.reopen(reopened, 1_000)) == reopened

      # Keyboard protocols, a link, line drawing and margins.
      left = "\e[>1u\e[>4;2m\e]8;;https://example.com\e\\\e(0\e[2;5r\e="
      "" <> rest = History.value(History.reopen(left, 1_000))
      resets = String.replace_prefix(rest, left, "")

      for reset <- ["\e[<1u", "\e[>4m", "\e]8;;\e\\", "\e(B", "\e[r", "\e>"],
          do: assert(resets =~ reset)

      # Any other character set, not only line drawing.
      assert History.value(History.reopen("\e(\\", 1_000)) == "\e(\\\e(B"
    end

    test "clearing keeps the modes that hold, for a client that attaches afterwards" do
      cleared = fn output -> History.new() |> History.append(output) |> History.clear() end

      # vim, with the mouse, a hidden cursor and its own keyboard flags; what it drew and
      # what it switched off again go.
      vim =
        "$ vim\r\n\e[?2004l\e[?1049h\e[?1003;1006h\e[?1003l\e[?1002h\e[>1u\e[2J~ a file\e[?25l"

      assert History.value(cleared.(vim)) ==
               "\e[?1049h\e[?1006h\e[?1002h\e[>1u\e[?25l"

      assert cleared.(vim <> "\e[<u\e[?25h\e[?1002;1006l\e[?1049l$ ") |> History.value() == ""
      assert cleared.(vim <> "\ec") |> History.value() == ""

      # Cleared twice says it once, and what holds is part of the history's size.
      twice = History.clear(cleared.(vim))
      assert twice == cleared.(vim)
      assert twice.bytes == byte_size(History.value(twice))

      # Colours add up until they are reset; each is said once.
      assert History.value(cleared.("\e[1mx\e[0;4mx\e[31mx\e[32mx\e[31mx")) ==
               "\e[0;4m\e[32m\e[31m"
    end

    test "a sequence the clear cuts through is still whole afterwards" do
      cut = fn before, rest ->
        History.new() |> History.append(before) |> History.clear() |> History.append(rest)
      end

      assert History.value(cut.("a\e[?10", "49hb")) == "\e[?1049hb"
      assert History.value(cut.("a\e]0;" <> String.duplicate("title", 9), "more\ab")) == "b"
    end

    test "a full-screen program that died with its shell is left out" do
      shell = "$ vim\r\n"
      program = "\e[?1049h\e[?1h\e[2J~ a file"
      assert History.value(History.reopen(shell <> program, 1_000)) == shell

      # Even when only it fits, and not one that had left.
      assert History.value(History.reopen(shell <> program <> String.duplicate("x", 99), 50)) ==
               shell

      left = shell <> "\e[?1049h~\e[?1049l$ "
      assert History.value(History.reopen(left, 1_000)) == left
    end

    test "a saved string that never ended does not take in the new shell's output" do
      long = "a\e]0;" <> String.duplicate("an unfinished title", 5)
      after_long = long |> History.reopen(1_000) |> History.append("$ ")
      assert History.value(after_long) == long <> "\e\\$ "

      # Too short to say whether it asks something: left out.
      after_short = "a\e]0;title" |> History.reopen(1_000) |> History.append("$ ")
      assert History.value(after_short) == "a$ "
    end

    test "PTY reads split inside a character are carried to the next read" do
      <<first::binary-size(2), rest::binary>> = "€x"
      assert {"", ^first} = History.utf8("", first)
      assert {"€x", ""} = History.utf8(first, rest)
      assert {"�a", ""} = History.utf8("", <<0xFF, ?a>>)
    end
  end

  describe "without the terminal services" do
    @describetag :tmp_dir

    # A thread deleted while no terminal runs (or on an MC with none started) still
    # loses its saved output: closing used to need the registry, and the cleanup
    # effect skipped the close without it.
    test "closing a thread's terminals deletes their saved output", %{tmp_dir: dir} do
      HalC2.Test.Mc.World.put_app_env(:home, dir)
      refute Process.whereis(HalC2.Terminal.Registry)

      Terminal.put_scrollback("thread-1", "a", "one")
      Terminal.put_scrollback("thread-1", "b", "two")
      Terminal.put_scrollback("thread-2", "a", "kept")

      assert {:ok, nil} = Terminal.close(%{"threadId" => "thread-1", "deleteHistory" => true})
      assert Terminal.saved_scrollback("thread-1") == []
      assert Terminal.saved_scrollback("thread-2") == [{"a", "kept"}]
    end

    # The archive and delete cleanups used to count a log that stayed as removed.
    test "saved output that cannot be removed is an error, and the rest still goes",
         %{tmp_dir: dir} do
      HalC2.Test.Mc.World.put_app_env(:home, dir)

      Terminal.put_scrollback("thread-1", "a", "one")
      stuck = terminals_dir("terminal_#{enc("thread-1")}_#{enc("b")}.log")
      File.mkdir_p!(Path.join(stuck, "inside"))

      assert {:error, message} =
               Terminal.close(%{"threadId" => "thread-1", "deleteHistory" => true})

      assert message =~ "terminal b could not be removed"
      assert File.dir?(stuck)
      refute File.exists?(terminals_dir("terminal_#{enc("thread-1")}_#{enc("a")}.log"))
    end

    # The older layout's `<thread>.log` is the default terminal's. Its name replaces
    # what is outside `[a-zA-Z0-9._-]` with `_`, so it goes with the thread only when
    # no other id can have it. Cleanup used to keep the logs of `thread:<uuid>` ids.
    test "the older layout's log goes with the thread only when its name is the thread's",
         %{tmp_dir: dir} do
      HalC2.Test.Mc.World.put_app_env(:home, dir)
      File.mkdir_p!(terminals_dir(""))
      uuid = "3b45b26e-8bda-401b-a0fd-470ca2bffaf3"

      owned = %{
        "thread-1" => "thread-1.log",
        uuid => "#{uuid}.log",
        "thread:#{uuid}" => "thread_#{uuid}.log",
        "mcp:#{uuid}" => "mcp_#{uuid}.log",
        "mcp:#{uuid}:fork" => "mcp_#{uuid}_fork.log"
      }

      # Other ids share these names: `thread/x`, or a launch key of `a/b`.
      shared = %{
        "thread:x" => "thread_x.log",
        "thread:mcp:#{uuid}:launch:a:b" => "thread_mcp_#{uuid}_launch_a_b.log",
        # The current layout's own prefix, in any case a disk may fold.
        "terminal_#{uuid}" => "terminal_#{uuid}.log",
        "Terminal:#{uuid}:fork" => "Terminal_#{uuid}_fork.log"
      }

      for {id, name} <- Map.merge(owned, shared) do
        File.write!(terminals_dir(name), "old")
        assert {:ok, nil} = Terminal.close(%{"threadId" => id, "deleteHistory" => true})
      end

      for {_, name} <- owned, do: refute(File.exists?(terminals_dir(name)), name)
      for {_, name} <- shared, do: assert(File.exists?(terminals_dir(name)), name)
    end

    # A thread id too long for the older layout's file name: removing that log failed
    # with `enametoolong` after the saved output had gone, so every cleanup retried.
    test "a thread id too long for the older layout's log still closes cleanly",
         %{tmp_dir: dir} do
      HalC2.Test.Mc.World.put_app_env(:home, dir)
      long = String.duplicate("a", 300)

      Terminal.put_scrollback(long, "term-1", "long thread")

      assert {:ok, nil} = Terminal.close(%{"threadId" => long, "deleteHistory" => true})
      assert Terminal.saved_scrollback(long) == []
    end
  end

  defp terminals_dir(name), do: Path.join([HalC2.Paths.state_dir(), "terminals", name])
  defp enc(id), do: Base.url_encode64(id, padding: false)

  describe "sessions" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      previous_shell = System.get_env("SHELL")
      System.put_env("SHELL", "/bin/sh")
      Application.put_env(:hal_c2, :home, dir)

      on_exit(fn ->
        if previous_shell, do: System.put_env("SHELL", previous_shell)
      end)

      start_supervised!({Registry, keys: :unique, name: HalC2.Terminal.Registry})

      start_supervised!(
        {DynamicSupervisor, name: HalC2.Terminal.Supervisor, strategy: :one_for_one}
      )

      start_supervised!(HalC2.Terminal.Hub)
      %{input: %{"threadId" => "thread-1", "terminalId" => "term-1", "cwd" => dir}}
    end

    test "a terminal id too long for a file name keeps its saved scrollback" do
      long = String.duplicate("x", 200)
      emoji = String.duplicate("🦀", 128)

      for id <- [long, emoji], do: Terminal.put_scrollback("thread-1", id, "from #{id}\n")
      Terminal.put_scrollback("thread-1", "term-1", "short\n")
      Terminal.put_scrollback(long, "term-1", "long thread\n")

      assert Enum.sort(Terminal.saved_scrollback("thread-1")) ==
               Enum.sort([
                 {long, "from #{long}\n"},
                 {emoji, "from #{emoji}\n"},
                 {"term-1", "short\n"}
               ])

      assert Terminal.saved_scrollback(long) == [{"term-1", "long thread\n"}]
      assert {:ok, %{"terminalIds" => ids}} = Terminal.list(%{"threadId" => "thread-1"})
      assert Enum.sort(ids) == Enum.sort([long, emoji, "term-1"])

      Terminal.close(%{"threadId" => "thread-1", "terminalId" => long, "deleteHistory" => true})
      refute List.keymember?(Terminal.saved_scrollback("thread-1"), long, 0)

      Terminal.close(%{"threadId" => "thread-1", "deleteHistory" => true})
      assert Terminal.saved_scrollback("thread-1") == []
      assert Terminal.saved_scrollback(long) == [{"term-1", "long thread\n"}]
    end

    test "a shell opened for an action that stops on settle is told from the others",
         %{input: input} do
      marked = Map.put(input, "stopOnSettle", true)
      {:ok, _} = Terminal.open(input)
      # The shell that already runs was not started for the action.
      {:ok, _} = Terminal.open(marked)
      assert Terminal.stopping_on_settle("thread-1") == []

      dev = %{marked | "terminalId" => "dev"}
      {:ok, _} = Terminal.open(dev)
      assert [{"dev", shell}] = Terminal.stopping_on_settle("thread-1")
      # A client that says nothing about it leaves it be, as does closing the idle ones.
      {:ok, _} = Terminal.open(Map.delete(dev, "stopOnSettle"))
      :ok = Terminal.close_idle("thread-1", fn -> true end)
      assert [{"dev", ^shell}] = Terminal.stopping_on_settle("thread-1")

      # Not the shell it was asked about.
      :ok = Terminal.close_launch(dev, make_ref())
      assert [{"dev", ^shell}] = Terminal.stopping_on_settle("thread-1")
      :ok = Terminal.close_launch(dev, shell)
      assert Terminal.stopping_on_settle("thread-1") == []
      assert Terminal.close_launch(dev, shell) == :ok

      {:ok, _} = Terminal.open(dev)
      {:ok, _} = Terminal.open(%{dev | "stopOnSettle" => false})
      assert Terminal.stopping_on_settle("thread-1") == []

      # Attaching to it says so as well.
      {:ok, _} = Terminal.restart(dev)
      assert [{"dev", _}] = Terminal.stopping_on_settle("thread-1")
      {:ok, _} = Terminal.attach(Map.delete(dev, "stopOnSettle"), self())
      assert [{"dev", _}] = Terminal.stopping_on_settle("thread-1")
      {:ok, _} = Terminal.attach(%{dev | "stopOnSettle" => false}, self())
      assert Terminal.stopping_on_settle("thread-1") == []
    end

    test "a shell started again in a terminal is not closed for the one before it",
         %{input: input} do
      {:ok, _, first} = Terminal.attach_if(input, self(), fn -> true end)
      {:ok, _} = Terminal.restart(input)

      for what <- [:shell, :all], do: :ok = Terminal.close_launch(input, first, what)
      assert Terminal.running("thread-1") == [input["terminalId"]]
    end

    # A hot reload that left `code_change/3` out for a terminal.
    test "a terminal from before the settle marks starts a shell and is asked about it",
         %{input: input} do
      {:ok, _} = Terminal.open(input)
      [{pid, _}] = Registry.lookup(Terminal.Registry, {"thread-1", input["terminalId"]})
      :sys.replace_state(pid, &Map.drop(&1, [:launch, :stop_on_settle]))

      assert Terminal.stopping_on_settle("thread-1") == []
      assert Terminal.close_launch(input, make_ref(), :all) == :ok
      {:ok, _} = Terminal.restart(Map.put(input, "stopOnSettle", true))
      assert [_] = Terminal.stopping_on_settle("thread-1")
    end

    test "a terminal of the MC's own opens only while it is wanted and its folder is there",
         %{input: input} do
      assert Terminal.attach_if(input, self(), fn -> false end) == :unwanted
      gone = %{input | "cwd" => Path.join(input["cwd"], "gone")}
      assert Terminal.attach_if(gone, self(), fn -> true end) == :unwanted
      refute File.exists?(gone["cwd"])
      assert Terminal.list(%{"threadId" => "thread-1"}) == {:ok, %{"terminalIds" => []}}

      # The terminal itself asks, with nothing left to do but start the shell.
      wanted? = fn ->
        [{pid, _}] = Registry.lookup(Terminal.Registry, {"thread-1", input["terminalId"]})
        pid == self()
      end

      assert {:ok, %{"status" => "running"}, _} = Terminal.attach_if(input, self(), wanted?)
      # One that is open already is not the MC's own to use.
      assert Terminal.attach_if(input, self(), fn -> true end) == :unwanted
      assert Terminal.running("thread-1") == [input["terminalId"]]
    end

    # A read used to adopt the older layout's log by its name alone, so `thread:x`
    # took the scrollback of whichever of `thread_x`, `thread/x`, ... wrote it.
    test "opening a terminal adopts the older layout's log only when it is the thread's",
         %{input: input} do
      File.mkdir_p!(terminals_dir(""))
      uuid = "3b45b26e-8bda-401b-a0fd-470ca2bffaf3"
      File.write!(terminals_dir("thread_#{uuid}.log"), "mine\n")
      File.write!(terminals_dir("thread_x.log"), "theirs\n")

      assert {:ok, %{"history" => history}} =
               Terminal.open(%{input | "threadId" => "thread:#{uuid}"})

      assert history =~ "mine"
      refute File.exists?(terminals_dir("thread_#{uuid}.log"))
      assert Terminal.saved_scrollback("thread:#{uuid}") |> Enum.any?(&(elem(&1, 1) =~ "mine"))

      assert {:ok, %{"history" => history}} = Terminal.open(%{input | "threadId" => "thread:x"})
      refute history =~ "theirs"
      assert File.read!(terminals_dir("thread_x.log")) == "theirs\n"

      # A name in the current layout's own prefix is never looked up as an older one.
      File.write!(terminals_dir("TERMINAL_#{uuid}.log"), "theirs\n")

      assert {:ok, %{"history" => history}} =
               Terminal.open(%{input | "threadId" => "TERMINAL:#{uuid}"})

      refute history =~ "theirs"
      assert File.read!(terminals_dir("TERMINAL_#{uuid}.log")) == "theirs\n"
    end

    test "a replay window cut inside a character starts on a character boundary" do
      # 2-, 3- and 4-byte characters; each cut offset lands inside one of them.
      text = "aé€🦀b" |> String.duplicate(3)
      Terminal.put_scrollback("thread-1", "term-1", text)
      size = byte_size(text)

      for max <- 1..(size - 1) do
        start = size - max
        # What the cut leaves, minus the leading continuation bytes.
        tail = binary_part(text, start, max)
        expected = drop_leading_continuation(tail)
        replayed = Terminal.read_scrollback("thread-1", "term-1", max)

        assert String.valid?(replayed), "max #{max}: #{inspect(replayed)}"
        assert replayed == expected, "max #{max}"
        # Only continuation bytes went, and the rest is kept byte for byte.
        assert byte_size(tail) - byte_size(replayed) <= 3
        assert String.ends_with?(text, replayed)
      end

      assert Terminal.read_scrollback("thread-1", "term-1", size) == text
    end

    defp drop_leading_continuation(<<byte, rest::binary>>) when byte in 0x80..0xBF,
      do: drop_leading_continuation(rest)

    defp drop_leading_continuation(data), do: data

    # 143 bytes is what an encrypted home allows; older MCs used names of up to 255.
    test "a history under an older MC's longer name is kept, under a shorter one" do
      dir = terminals_dir("")
      File.mkdir_p!(dir)
      thread = String.duplicate("t", 70)

      name = fn id ->
        "terminal_#{Base.url_encode64(thread)}" <> "_#{Base.url_encode64(id)}.log"
      end

      [read, written, deleted] = for c <- ~w(r w d), do: String.duplicate(c, 60)
      older = fn id -> Path.join(dir, String.replace(name.(id), "=", "")) end
      for id <- [read, written, deleted], do: File.write!(older.(id), "older #{id}\n")
      # An older MC run after this one wrote the older name last.
      Terminal.put_scrollback(thread, read, "stale\n")
      File.write!(older.(read), "older #{read}\n")

      assert Enum.sort(Terminal.saved_scrollback(thread)) ==
               Enum.sort(for id <- [read, written, deleted], do: {id, "older #{id}\n"})

      for id <- [written, deleted], do: File.write!(older.(id), "again\n")
      Terminal.put_scrollback(thread, written, "newer\n")

      assert {:ok, nil} =
               Terminal.close(%{
                 "threadId" => thread,
                 "terminalId" => deleted,
                 "deleteHistory" => true
               })

      assert Enum.sort(Terminal.saved_scrollback(thread)) ==
               Enum.sort([{read, "older #{read}\n"}, {written, "newer\n"}])

      for file <- File.ls!(dir), do: assert(byte_size(file) <= 143)
    end

    test "deleting the history of a terminal whose id is * leaves its siblings alone" do
      Terminal.put_scrollback("thread-1", "*", "star\n")
      Terminal.put_scrollback("thread-1", "term-1", "sibling\n")

      Terminal.close(%{"threadId" => "thread-1", "terminalId" => "*", "deleteHistory" => true})

      assert Terminal.saved_scrollback("thread-1") == [{"term-1", "sibling\n"}]
    end

    test "a state from before the attach capture gains its field on upgrade" do
      assert {:ok, %{attach_capture: nil}} = Terminal.code_change(0, %{}, nil)
    end

    # A terminal whose suspend timed out during a hot reload never ran
    # `code_change/3`, so it keeps running the new code with a state that
    # has no `attach_capture` field. Attaching to it must not crash it
    # (and its shell with it).
    test "attaching to a terminal whose state predates the attach capture works",
         %{input: input} do
      assert {:ok, %{"status" => "running"}} = Terminal.attach(input, self())
      [{pid, _}] = Registry.lookup(HalC2.Terminal.Registry, {"thread-1", "term-1"})
      :sys.replace_state(pid, &Map.delete(&1, :attach_capture))

      assert {:ok, %{"status" => "running"}} = Terminal.attach(input, self())
      assert [{^pid, _}] = Registry.lookup(HalC2.Terminal.Registry, {"thread-1", "term-1"})
      assert :sys.get_state(pid).attach_capture == nil

      {:ok, nil} = Terminal.write(Map.put(input, "data", "echo still-here\n"))
      await_output("still-here")
    end

    # An MC started from a git hook has GIT_DIR in its environment (#3101).
    test "a terminal's shell is told of no repository", %{input: input} do
      HalC2.Test.Mc.World.put_env("GIT_DIR", "/elsewhere/.git")
      HalC2.Test.Mc.World.put_env("GIT_WORK_TREE", "/elsewhere")

      assert {:ok, %{"status" => "running"}} = Terminal.attach(input, self())
      write = "echo \"names=[${GIT_DIR-unset} ${GIT_WORK_TREE-unset}]\"\n"
      {:ok, nil} = Terminal.write(Map.put(input, "data", write))
      await_output("names=[unset unset]")
    end

    # The error an attach's failed start produces reaches the attacher once:
    # as the plain event the attach handler sends, not again as a capture.
    test "a shell that cannot start tells the attaching pid its error once", %{input: input} do
      System.put_env("SHELL", "/nonexistent/sh")
      Application.put_env(:hal_c2, :terminal_shells, [])
      on_exit(fn -> Application.delete_env(:hal_c2, :terminal_shells) end)

      assert {:ok, %{"status" => "error"}} = Terminal.attach(input, self())

      key = {input["threadId"], input["terminalId"]}
      assert_received {:hal_c2_terminal, ^key, %{"type" => "error", "message" => message}}
      assert message =~ "No shell found"
      refute_received {:hal_c2_terminal_attach, ^key, %{"type" => "error"}}
      refute_received {:hal_c2_terminal, ^key, %{"type" => "error"}}
    end

    test "an attach is sent no more history than it asks for", %{input: input} do
      assert {:ok, %{"status" => "running"}} = Terminal.attach(input, self())
      {:ok, nil} = Terminal.write(Map.put(input, "data", "seq 2000; echo la''st\n"))
      await_output("last")
      attach = fn limit -> Terminal.attach(Map.put(input, "maxHistoryBytes", limit), self()) end

      {:ok, %{"history" => whole, "sequence" => sequence}} = Terminal.attach(input, self())
      assert {:ok, %{"history" => newest, "sequence" => ^sequence}} = attach.(1_000)
      assert byte_size(newest) in 900..1_000
      assert String.ends_with?(whole, newest)

      for nonsense <- [0, -1, 1.5, "512", nil, %{}],
          do: assert({:ok, %{"history" => ^whole}} = attach.(nonsense))
    end

    test "a shell runs commands, resizes, clears, and reports its exit", %{input: input} do
      assert {:ok, %{"status" => "running", "pid" => pid, "label" => "Terminal 1"}} =
               Terminal.attach(Map.merge(input, %{"cols" => 80, "rows" => 24}), self())

      assert is_integer(pid)

      {:ok, nil} = Terminal.write(Map.put(input, "data", "stty size; echo hi-$((1+2))\n"))
      output = await_output("hi-3")
      assert output =~ "24 80"
      # What the user types is echoed back, as in any terminal.
      assert output =~ "echo hi-$((1+2))"

      {:ok, nil} = Terminal.resize(Map.merge(input, %{"cols" => 100, "rows" => 30}))
      {:ok, nil} = Terminal.write(Map.put(input, "data", "stty size\n"))
      await_output("30 100")

      {:ok, snapshot} = Terminal.open(input)
      assert snapshot["history"] =~ "hi-3"

      {:ok, nil} = Terminal.clear(input)
      assert_receive {:hal_c2_terminal, {"thread-1", "term-1"}, %{"type" => "cleared"}}
      # What the shell printed is gone; a mode its prompt holds (bracketed paste) stays.
      assert {:ok, %{"history" => history}} = Terminal.open(input)
      refute history =~ "hi-3"
      refute history =~ "30 100"

      {:ok, nil} = Terminal.write(Map.put(input, "data", "exit 3\n"))

      assert_receive {:hal_c2_terminal, _, %{"type" => "exited", "exitCode" => 3}}, 5_000

      assert {:error, %{"_tag" => "TerminalNotRunningError"}} =
               Terminal.write(Map.put(input, "data", "x"))

      # Opening an exited terminal starts a fresh shell.
      assert {:ok, %{"status" => "running"}} = Terminal.open(input)
      assert_receive {:hal_c2_terminal, _, %{"type" => "restarted"}}
    end

    test "scrollback survives the terminal closing, unless deleted", %{input: input} do
      {:ok, _} = Terminal.attach(input, self())
      {:ok, nil} = Terminal.write(Map.put(input, "data", "echo kept\n"))
      await_output("kept")

      {:ok, nil} = Terminal.close(input)
      assert_receive {:hal_c2_terminal, _, %{"type" => "closed"}}

      assert {:error, %{"_tag" => "TerminalSessionLookupError"}} =
               Terminal.attach(Map.delete(input, "cwd"), self())

      assert {:ok, %{"history" => history}} = Terminal.open(input)
      assert history =~ "kept"

      {:ok, nil} = Terminal.close(Map.put(input, "deleteHistory", true))
      assert {:ok, %{"history" => ""}} = Terminal.open(input)
    end

    test "unreadable settings refuse a provider's terminal until they can be read",
         %{input: input} do
      settings = Path.join(HalC2.Paths.config_dir(), "settings.json")
      File.mkdir_p!(Path.dirname(settings))
      File.write!(settings, "{not json")
      start_supervised!(HalC2.Settings)
      server = Process.whereis(HalC2.Settings)

      for id <- ~w(codex work) do
        assert {:error, %{"_tag" => "TerminalProviderEnvironmentError", "message" => message}} =
                 Terminal.open(Map.put(input, "providerInstanceId", id))

        assert message =~ "settings.json cannot be read"
        assert Terminal.running("thread-1") == []
      end

      codex = Map.put(input, "providerInstanceId", "codex")

      assert {:error, %{"_tag" => "TerminalProviderEnvironmentError"}} =
               Terminal.restart(codex)

      assert {:error, %{"_tag" => "TerminalProviderEnvironmentError"}} =
               Terminal.attach(codex, self())

      assert Terminal.running("thread-1") == []

      # A terminal that names no provider needs nothing from them, and a client can
      # come back to a live shell whatever it names.
      assert {:ok, %{"pid" => shell}} = Terminal.open(input)
      assert {:ok, %{"pid" => ^shell}} = Terminal.attach(codex, self())

      # A shell that ended is not started again without the instance's variables.
      {:ok, nil} = Terminal.write(Map.put(input, "data", "exit 3\n"))
      assert_receive {:hal_c2_terminal, _, %{"type" => "exited", "exitCode" => 3}}, 5_000

      assert {:ok, %{"status" => "exited", "pid" => nil}} =
               Terminal.attach(Map.put(codex, "restartIfNotRunning", true), self())

      {:ok, nil} = Terminal.close(input)

      File.write!(settings, "{}")
      send(server, :check)
      _ = :sys.get_state(server)

      assert {:ok, _} = Terminal.open(Map.put(input, "providerInstanceId", "codex"))
    end

    test "a settings file that could not be read at all stops refusing once removed",
         %{input: input} do
      settings = Path.join(HalC2.Paths.config_dir(), "settings.json")
      File.mkdir_p!(settings)
      start_supervised!(HalC2.Settings)
      server = Process.whereis(HalC2.Settings)
      codex = Map.put(input, "providerInstanceId", "codex")

      assert {:error, %{"_tag" => "TerminalProviderEnvironmentError"}} = Terminal.open(codex)

      # Gone for one check can be an editor's save half done; for two, it was removed.
      File.rmdir!(settings)
      send(server, :check)
      send(server, :check)
      _ = :sys.get_state(server)

      assert {:ok, _} = Terminal.open(codex)
    end

    test "settings that break while running keep the last document's terminals",
         %{input: input} do
      settings = Path.join(HalC2.Paths.config_dir(), "settings.json")
      start_supervised!(HalC2.Settings)
      server = Process.whereis(HalC2.Settings)
      {:ok, _} = HalC2.Settings.update(&Map.put(&1, "nativeSubagents", "provider"))

      File.write!(settings, "{not json")
      send(server, :check)
      _ = :sys.get_state(server)

      assert {:ok, _} = Terminal.open(Map.put(input, "providerInstanceId", "codex"))
    end

    test "a provider instance's shell has its variables and home, and an unknown one is refused",
         %{input: input, tmp_dir: dir} do
      start_supervised!(HalC2.Settings)
      home = Path.join(dir, "work-claude")

      {:ok, _} =
        HalC2.Settings.update(fn settings ->
          Map.put(settings, "providerInstances", %{
            "claude_work" => %{
              "driver" => "claudeAgent",
              "config" => %{"homePath" => home},
              "environment" => [%{"name" => "WORK_FLAG", "value" => "from-instance"}]
            }
          })
        end)

      input = Map.merge(input, %{"providerInstanceId" => "claude_work", "env" => %{"A" => "1"}})
      assert {:ok, snapshot} = Terminal.attach(input, self())
      refute Map.has_key?(snapshot, "env")

      {:ok, nil} =
        Terminal.write(Map.put(input, "data", "echo \"$A:$WORK_FLAG:$CLAUDE_CONFIG_DIR\"\n"))

      await_output("1:from-instance:#{home}")

      assert {:error, %{"_tag" => "TerminalProviderInstanceNotFoundError"}} =
               Terminal.open(%{
                 input
                 | "providerInstanceId" => "nobody",
                   "terminalId" => "term-2"
               })
    end

    # On Windows the pick is PowerShell 7, then Windows PowerShell, then cmd,
    # by what is on the path; the stand-ins are links to this machine's shell.
    @tag :tmp_dir
    test "on Windows the shell is the first PowerShell installed, else cmd", %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :os_type, {:win32, :nt})
      previous = System.get_env("PATH")
      on_exit(fn -> Application.delete_env(:hal_c2, :os_type) end)
      on_exit(fn -> System.put_env("PATH", previous) end)

      for name <- ~w(powershell cmd), do: File.ln_s!("/bin/sh", Path.join(dir, name))
      System.put_env("PATH", dir)
      assert Terminal.shell() == [Path.join(dir, "powershell")]

      File.ln_s!("/bin/sh", Path.join(dir, "pwsh"))
      assert Terminal.shell() == [Path.join(dir, "pwsh")]

      File.rm!(Path.join(dir, "pwsh"))
      File.rm!(Path.join(dir, "powershell"))
      assert Terminal.shell() == [Path.join(dir, "cmd")]
    end

    # The stand-in named for each Windows shell prints how it was called, then
    # hands over to this machine's shell: a startup command must reach a
    # PowerShell as `-Command` and cmd as `/c`, never POSIX `-ic`.
    for {shells, waiting} <- [
          {~w(pwsh powershell cmd), "-Command echo ready"},
          {~w(cmd), "/c echo ready"}
        ] do
      test "on Windows a startup command is given to #{hd(shells)} as #{waiting}",
           %{input: input, tmp_dir: dir} do
        Application.put_env(:hal_c2, :os_type, {:win32, :nt})
        previous = System.get_env("PATH")
        on_exit(fn -> Application.delete_env(:hal_c2, :os_type) end)
        on_exit(fn -> System.put_env("PATH", previous) end)

        bin = Path.join(dir, "bin")
        File.mkdir_p!(bin)

        for name <- unquote(shells) do
          path = Path.join(bin, name)
          File.write!(path, "#!/bin/sh\necho \"shell-args:$*\"\nexec /bin/sh\n")
          File.chmod!(path, 0o755)
        end

        System.put_env("PATH", bin)

        assert {:ok, %{"status" => "running"}} =
                 Terminal.attach(Map.put(input, "command", "echo ready"), self())

        await_output("shell-args:#{unquote(waiting)}")
      end
    end

    # Nushell never ends a command given to an interactive shell (upstream #29461).
    test "a startup command is given to Nushell as -l -c", %{input: input, tmp_dir: dir} do
      shell = Path.join(dir, "nu")
      File.write!(shell, "#!/bin/sh\necho \"shell-args:$*\"\nexec /bin/sh\n")
      File.chmod!(shell, 0o755)
      previous = System.get_env("SHELL")
      System.put_env("SHELL", shell)

      on_exit(fn ->
        if previous, do: System.put_env("SHELL", previous), else: System.delete_env("SHELL")
      end)

      assert {:ok, %{"status" => "running"}} =
               Terminal.attach(Map.put(input, "command", "echo ready"), self())

      await_output("shell-args:-l -c echo ready")
    end

    test "a shared terminal is as large as its smallest client, and grows when it leaves",
         %{input: input} do
      phone = spawn_link(fn -> Process.sleep(:infinity) end)
      {:ok, _} = Terminal.attach(Map.merge(input, %{"cols" => 120, "rows" => 40}), self())

      # Each side is the smaller of the two clients'.
      assert {:ok, %{"cols" => 80, "rows" => 40}} =
               Terminal.attach(Map.merge(input, %{"cols" => 80, "rows" => 50}), phone)

      assert_receive {:hal_c2_terminal, _, %{"type" => "activity", "cols" => 80, "rows" => 40}}

      # A client resizing its own view still cannot make the terminal larger than another's.
      {:ok, nil} = Terminal.resize(Map.merge(input, %{"cols" => 200, "rows" => 60}), phone)
      assert_receive {:hal_c2_terminal, _, %{"type" => "activity", "cols" => 120, "rows" => 40}}

      # A restarted shell starts at the shared size too.
      {:ok, nil} = Terminal.resize(Map.merge(input, %{"cols" => 70, "rows" => 20}), phone)
      assert_receive {:hal_c2_terminal, _, %{"type" => "activity", "cols" => 70, "rows" => 20}}
      assert {:ok, %{"cols" => 70, "rows" => 20}} = Terminal.restart(input)

      Terminal.detach("thread-1", "term-1", phone)
      assert_receive {:hal_c2_terminal, _, %{"type" => "activity", "cols" => 120, "rows" => 40}}
    end

    test "a resumed attach to a closed terminal is told so, and follows it when it opens",
         %{input: input} do
      {:ok, _} = Terminal.open(input)
      {:ok, nil} = Terminal.close(input)
      resume = Map.merge(input, %{"resume" => true, "restartIfNotRunning" => true})

      assert {:closed, %{"type" => "closed", "terminalId" => "term-1"}} =
               Terminal.attach(resume, self())

      assert [] = Registry.lookup(HalC2.Terminal.Registry, {"thread-1", "term-1"})

      {:ok, _} = Terminal.open(input)
      assert_receive {:hal_c2_terminal, _, %{"type" => "snapshot"}}
      # Opened again, a resumed attach attaches as any other.
      assert {:ok, %{"status" => "running"}} = Terminal.attach(resume, self())
    end

    test "a program's question gets one answer from the clients that show it", %{input: input} do
      {:ok, _} = Terminal.attach(input, self())
      other = spawn_link(fn -> Process.sleep(:infinity) end)
      {:ok, _} = Terminal.attach(Map.delete(input, "cwd"), other)
      {:ok, nil} = Terminal.write(Map.put(input, "data", "stty -echo; echo rea''dy; cat -v\n"))
      await_output("ready")

      say = fn client, data ->
        input = Map.merge(input, %{"data" => data, client: client})
        assert {:ok, nil} = Terminal.write(input)
      end

      say.(self(), "\e[12;40R")
      say.(other, "\e[12;40R")
      # What the other types goes through, and so does an answer once the first has left.
      say.(other, "typed\n")
      assert await_output("typed") =~ ~r/(^|\n)\^\[\[12;40Rtyped/

      Terminal.detach("thread-1", "term-1", self())
      say.(other, "\e[13;1R")
      say.(other, "left\n")
      {:ok, _} = Terminal.attach(Map.delete(input, "cwd"), self())
      say.(other, "end\n")
      await_output("end")
      assert {:ok, %{"history" => history}} = Terminal.open(input)
      assert history =~ "^[[13;1Rleft"
    end

    test "a missing cwd is a contract error", %{input: input} do
      assert {:error, %{"_tag" => "TerminalCwdNotFoundError"} = error} =
               Terminal.open(%{input | "cwd" => "/nope/not/here"})

      # What is wrong, and beside it what to do about it.
      assert error["message"] == "Terminal cwd does not exist: /nope/not/here"
      assert error["advice"] == "Restore the folder /nope/not/here, then open the terminal again."
    end

    test "SHELL is one path, or a path and its flags when there is no such file", %{
      input: input,
      tmp_dir: dir
    } do
      program = fn path ->
        path = Path.join(dir, path)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "#!/bin/sh\nread _\n")
        File.chmod!(path, 0o755)
        path
      end

      spaced = program.("Jane Doe/bin/my sh")
      dashed = program.("a -l/sh")
      plain = program.("sh")
      # A folder is not a shell, though it is what a cut at the first space would leave.
      File.mkdir_p!(Path.join(dir, "Jane"))

      for {value, shell} <- [
            {spaced, spaced},
            {" #{spaced} ", spaced},
            {spaced <> " -l", spaced},
            {spaced <> "  --login -i", spaced},
            {dashed, dashed},
            {plain, plain},
            {plain <> " -l", plain},
            {plain <> " login", plain},
            {"", "/bin/sh"}
          ] do
        System.put_env("SHELL", value)
        Application.put_env(:hal_c2, :terminal_shells, ["/bin/sh"])
        on_exit(fn -> Application.delete_env(:hal_c2, :terminal_shells) end)
        assert {value, Terminal.shell()} == {value, [shell]}
      end

      # What no file answers to is named whole.
      System.put_env("SHELL", "/no/Jane Doe/sh -l")
      Application.put_env(:hal_c2, :terminal_shells, [])
      ExUnit.CaptureLog.capture_log(fn -> assert {:ok, _} = Terminal.attach(input, self()) end)

      assert_receive {:hal_c2_terminal, _,
                      %{"message" => "No shell found (tried /no/Jane Doe/sh)"}}
    end

    test "only Bash on macOS is told to be a login shell" do
      bash = System.find_executable("bash")

      for {os, shell, flags} <- [
            {{:unix, :darwin}, bash, ["-l"]},
            {{:unix, :darwin}, "/bin/sh", []},
            {{:unix, :linux}, bash, []}
          ] do
        Application.put_env(:hal_c2, :os_type, os)
        on_exit(fn -> Application.delete_env(:hal_c2, :os_type) end)
        System.put_env("SHELL", shell)
        assert Terminal.shell() == [shell | flags]
        # As a fallback too.
        System.put_env("SHELL", "/no/such/shell")
        Application.put_env(:hal_c2, :terminal_shells, [shell])
        on_exit(fn -> Application.delete_env(:hal_c2, :terminal_shells) end)
        assert Terminal.shell() == [shell | flags]
      end
    end

    test "watchers see terminals come and go, labelled by what runs in them", %{input: input} do
      assert [] = HalC2.Terminal.Hub.watch(self())
      {:ok, _} = Terminal.attach(input, self())

      assert_receive {:hal_c2_terminals, _,
                      %{"type" => "upsert", "terminal" => %{"status" => "running"}}}

      {:ok, nil} = Terminal.write(Map.put(input, "data", "sleep 30\n"))

      assert_receive {:hal_c2_terminals, _,
                      %{
                        "type" => "upsert",
                        "terminal" => %{"hasRunningSubprocess" => true, "label" => "sleep"}
                      }},
                     5_000

      assert_receive {:hal_c2_terminal, _, %{"type" => "activity", "label" => "sleep"}}

      {:ok, nil} = Terminal.close(input)
      assert_receive {:hal_c2_terminals, _, %{"type" => "remove", "terminalId" => "term-1"}}
    end
  end

  defp await_output(needle, acc \\ "") do
    receive do
      {:hal_c2_terminal, _, %{"type" => "output", "data" => data}} ->
        acc = acc <> data
        if acc =~ needle, do: acc, else: await_output(needle, acc)
    after
      5_000 -> flunk("no #{inspect(needle)} in #{inspect(acc)}")
    end
  end
end
