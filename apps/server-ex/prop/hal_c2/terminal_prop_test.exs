defmodule HalC2.TerminalPropTest.Client do
  @moduledoc false
  # A stand-in for a client socket: attaches to terminals from its own process (so the
  # snapshot is handled before any later event, as a real stream does), rebuilds each
  # terminal's text from the snapshot and the output events, and answers questions
  # about it. `:stall` makes it stop reading its mailbox, a slow client.

  alias HalC2.Terminal

  def start, do: spawn(fn -> loop(%{terms: %{}, hub: nil, waiting: []}) end)

  defp loop(st) do
    receive do
      {:hal_c2_terminal, key, event} ->
        loop(st |> event(key, event) |> settle())

      {:hal_c2_terminals, _node, event} ->
        loop(%{st | hub: hub_event(st.hub, event)})

      {:attach, from, ref, input} ->
        key = {input["threadId"], input["terminalId"]}
        result = Terminal.attach(input, self())
        send(from, {ref, result})

        st =
          case result do
            {:ok, snap} ->
              term = %{
                text: snap["history"],
                status: snap["status"],
                seq: snap["sequence"],
                bad: []
              }

              put_in(st.terms[key], term)

            # A resumed attach to a closed terminal follows it, as a client that was
            # attached when it closed does.
            {:closed, _} ->
              put_in(st.terms[key], %{text: "", status: "closed", seq: 0, bad: []})

            _ ->
              st
          end

        loop(settle(st))

      {:detach, from, ref, {thread_id, terminal_id} = key} ->
        Terminal.detach(thread_id, terminal_id, self())
        send(from, {ref, :ok})
        loop(%{st | terms: Map.delete(st.terms, key)})

      {:watch, from, ref} ->
        summaries = HalC2.Terminal.Hub.watch(self())
        send(from, {ref, :ok})
        loop(%{st | hub: Map.new(summaries, &{{&1["threadId"], &1["terminalId"]}, &1["status"]})})

      {:unwatch, from, ref} ->
        HalC2.Terminal.Hub.unwatch(self())
        send(from, {ref, :ok})
        loop(%{st | hub: nil})

      {:await, from, ref, key, conds} ->
        loop(settle(%{st | waiting: st.waiting ++ [{from, ref, key, conds}]}))

      {:get, from, ref, key} ->
        send(from, {ref, Map.get(st.terms, key)})
        loop(st)

      {:get_hub, from, ref} ->
        send(from, {ref, st.hub})
        loop(st)

      {:stall, from, ref} ->
        send(from, {ref, :ok})

        receive do
          :resume -> loop(st)
        end
    end
  end

  # Only terminals this client is attached to count; a stray event after a detach is
  # one the terminal sent before it processed the detach.
  defp event(st, key, ev) do
    case st.terms do
      %{^key => term} ->
        seq = ev["sequence"]

        bad =
          if is_integer(seq) and seq <= term.seq,
            do: [{:seq, term.seq, ev} | term.bad],
            else: term.bad

        term = %{
          term
          | seq: if(is_integer(seq), do: max(seq, term.seq), else: term.seq),
            bad: bad
        }

        put_in(st.terms[key], apply_event(term, ev))

      _ ->
        st
    end
  end

  defp apply_event(term, %{"type" => "output", "data" => data}),
    do: %{term | text: term.text <> data}

  defp apply_event(term, %{"type" => type, "snapshot" => snap})
       when type in ~w(snapshot restarted),
       do: %{term | text: snap["history"], status: snap["status"]}

  defp apply_event(term, %{"type" => "cleared"}), do: %{term | text: ""}
  defp apply_event(term, %{"type" => "exited"}), do: %{term | status: "exited"}
  # The terminal's next process counts its own sequences.
  defp apply_event(term, %{"type" => "closed"}), do: %{term | status: "closed", seq: 0}
  defp apply_event(term, _), do: term

  defp hub_event(nil, _), do: nil

  defp hub_event(hub, %{"type" => "upsert", "terminal" => t}),
    do: Map.put(hub, {t["threadId"], t["terminalId"]}, t["status"])

  defp hub_event(hub, %{"type" => "remove", "threadId" => th, "terminalId" => te}),
    do: Map.delete(hub, {th, te})

  defp hub_event(hub, _), do: hub

  defp settle(st) do
    {ready, waiting} =
      Enum.split_with(st.waiting, fn {_, _, key, conds} -> met?(st.terms[key], conds) end)

    for {from, ref, _, _} <- ready, do: send(from, {ref, :ready})
    %{st | waiting: waiting}
  end

  defp met?(nil, _), do: false

  defp met?(term, conds) do
    Enum.all?(conds, fn
      {:tokens, tokens} -> Enum.all?(tokens, fn {str, k} -> count(term.text, str) >= k end)
      :exited -> term.status == "exited"
    end)
  end

  def count(text, str), do: length(String.split(text, str)) - 1
end

defmodule HalC2.TerminalPropTest.Reference do
  @moduledoc false
  # A terminal that has the whole stream before it, one character or sequence at a time:
  # what `HalC2.Terminal.History`, which reads it in pieces, is held against. Written from
  # how xterm and libghostty read a UTF-8 stream, not from the scanner.

  # A control inside a sequence takes effect at once; DEL does nothing.
  @inside "[\\x00-\\x17\\x19\\x1c-\\x1f\\x7f]"

  @osc ~r/\A\]([^\a\x18\x1a\e]*)(\a|\x18|\x1a|\e\\|(?=\e)|\z)/
  @other_string ~r/\A([PX^_])([^\x18\x1a\e]*)(\x18|\x1a|\e\\|(?=\e)|\z)/
  @csi Regex.compile!("\\A\\[((?:[ -?]|#{@inside})*)([@-~]|[\\x18\\x1a]|\\z)?")
  @escape Regex.compile!("\\A((?:[ -/]|#{@inside})*)([0-~]|[\\x18\\x1a]|\\z)?")
  @leading Regex.compile!("\\A#{@inside}*")

  @doc "What the terminal does with `text`, in order. `:query` is one it answers."
  def effects(text), do: text |> read() |> Enum.flat_map(fn {_at, effects} -> effects end)

  @doc "The places in `text` where a character starts outside any sequence."
  def boundaries(text) do
    tokens = read(text)
    ends = if Enum.any?(effects(text), &open?/1), do: [], else: [byte_size(text)]
    Enum.map(tokens, &elem(&1, 0)) ++ ends
  end

  @doc "The characters `text` prints, control characters included."
  def printed(text), do: for(<<_, _::binary>> = char <- effects(text), into: "", do: char)

  @doc "`text` up to the full-screen program it leaves on the alternate screen, if any."
  def shell_screen(text) do
    entered =
      for {at, effects} <- read(text), effect <- effects, reduce: byte_size(text) do
        entered ->
          case screen(effect) do
            :alternate -> min(entered, at)
            :shell -> byte_size(text)
            nil -> entered
          end
      end

    binary_part(text, 0, entered)
  end

  defp screen({:escape, "c"}), do: :shell

  defp screen({:csi, "?" <> modes, final}) when final in ["h", "l"] do
    cond do
      modes |> String.split(";") |> Enum.all?(&(&1 not in ["47", "1047", "1049"])) -> nil
      final == "h" -> :alternate
      true -> :shell
    end
  end

  defp screen(_effect), do: nil

  @doc "What `text` leaves on that a new shell does not expect."
  def modes(text) do
    on = text |> effects() |> Enum.reduce(%{}, &mode/2)
    Enum.sort(for {mode, true} <- on, do: mode)
  end

  defp mode({:escape, "c"}, _on), do: %{}
  defp mode({:escape, <<"(", set::binary-size(1)>>}, on), do: Map.put(on, :charset, set != "B")
  defp mode({:escape, "="}, on), do: Map.put(on, :keypad, true)
  defp mode({:escape, ">"}, on), do: Map.put(on, :keypad, false)

  defp mode({:csi, "?" <> modes, final}, on) when final in ["h", "l"] do
    for mode <- String.split(modes, ";"), mode != "", into: on do
      # Wrapping and a visible cursor are what a shell expects.
      {mode, final == if(mode in ["7", "25"], do: "l", else: "h")}
    end
  end

  defp mode({:csi, ">4;" <> level, "m"}, on), do: Map.put(on, :modifiers, level not in ["", "0"])
  defp mode({:csi, ">4", "m"}, on), do: Map.put(on, :modifiers, false)

  defp mode({:csi, style, "m"}, on),
    do: if(style =~ ~r/^[\d;]*$/, do: Map.put(on, :style, style =~ ~r/[1-9]/), else: on)

  defp mode({:csi, shape, "q"}, on),
    do: if(shape =~ ~r/^\d* $/, do: Map.put(on, :shape, shape =~ ~r/[1-9]/), else: on)

  defp mode({:string, "]", "8;" <> link, _ended}, on),
    do: Map.put(on, :link, not String.ends_with?(link, ";"))

  defp mode(_effect, on), do: on

  defp open?({:open, _}), do: true
  defp open?({:string, _, _, :open}), do: true
  defp open?(effect), do: effect == :open_query

  # [{offset, effects}], one per character or sequence.
  defp read(text), do: read(text, 0, [])

  defp read("", _at, read), do: Enum.reverse(read)

  defp read(text, at, read) do
    {size, effects} = token(text)
    <<_::binary-size(^size), rest::binary>> = text
    read(rest, at + size, [{at, effects} | read])
  end

  defp token("\e" <> rest) do
    [leading] = Regex.run(@leading, rest)
    skipped = byte_size(leading)
    <<_::binary-size(^skipped), rest::binary>> = rest

    {size, effects} =
      case rest do
        "]" <> _ -> string(Regex.run(@osc, rest), "]", rest)
        <<kind::binary-size(1), _::binary>> when kind in ~w(P X ^ _) -> other_string(rest)
        "[" <> _ -> sequence(:csi, Regex.run(@csi, rest))
        _ -> sequence(:escape, Regex.run(@escape, rest))
      end

    {1 + skipped + size, controls(leading) ++ effects}
  end

  defp token(<<char::utf8, _::binary>>), do: {byte_size(<<char::utf8>>), print(<<char::utf8>>)}

  # CAN and SUB draw nothing, as DEL.
  defp print(char) when char in ["\x18", "\x1A", "\x7F"], do: []
  defp print(char), do: [char]

  defp controls(text), do: for(<<c <- text>>, c < 0x20, do: <<c>>)

  defp other_string(rest) do
    [whole, kind, payload, ender] = Regex.run(@other_string, rest)
    # What is not ASCII is no part of these, and terminals differ on what it does there.
    string([whole, String.replace(payload, ~r/[^\x00-\x7f]/u, ""), ender], kind, rest)
  end

  defp string([whole, payload, ender], kind, rest) do
    ended =
      cond do
        ender in ["\x18", "\x1A"] -> :cancelled
        ender == "" and whole == rest -> :open
        true -> :whole
      end

    {byte_size(whole), [string_effect(kind, payload, ended)] |> Enum.reject(&is_nil/1)}
  end

  # The terminal does nothing with these, whatever is in them.
  defp string_effect("X", _payload, :open), do: {:open, "X"}
  defp string_effect("X", _payload, _ended), do: nil
  defp string_effect("]", "9999;" <> _, :open), do: {:open, "]9999"}
  defp string_effect("]", "9999;" <> _, _ended), do: nil

  defp string_effect(kind, payload, ended) do
    cond do
      not asks?(kind, payload) -> {:string, kind, payload, ended}
      ended == :open -> :open_query
      true -> :query
    end
  end

  defp asks?("]", payload) do
    case String.split(payload, ";") do
      ["4", colour, "?" <> _ | _] -> colour =~ ~r/^\d+$/
      ["52", _clipboard, "?" <> _ | _] -> true
      ["1" <> <<_::binary-size(1)>>, "?" <> _ | _] -> true
      ["1" <> <<_::binary-size(1)>>, "rgb:" <> _ | _] -> true
      _ -> false
    end
  end

  defp asks?("P", payload),
    do: String.starts_with?(String.trim_leading(payload, "0"), ["$q", "+q"])

  defp asks?(_kind, _payload), do: false

  defp sequence(kind, [whole, inside | final]) do
    body = String.replace(inside, ~r/[\x00-\x1f\x7f]/, "")

    effect =
      case final do
        # Something else than a final byte ended it, and is read next.
        [] -> []
        [ender] when ender in ["\x18", "\x1A"] -> []
        [""] -> [{:open, if(byte_size(body) > 1_000, do: :long, else: {kind, body})}]
        # Longer than any terminal takes.
        [_final] when byte_size(body) > 1_000 -> []
        [final] -> whole(kind, body, final)
      end

    {byte_size(whole), controls(inside) ++ effect}
  end

  defp whole(:escape, "", "\\"), do: []
  defp whole(:escape, "", "Z"), do: [:query]
  defp whole(:escape, body, final), do: [{:escape, body <> final}]

  defp whole(:csi, body, final),
    do: if(answered?(final, body), do: [:query], else: [{:csi, body, final}])

  # What xterm answers, or answers with.
  defp answered?("n", body), do: String.first(body) != ">"
  defp answered?("c", body), do: only?(body, "0123456789;?>=")
  defp answered?("R", body), do: only?(body, "0123456789;?")
  defp answered?("u", body), do: String.first(body) == "?"
  defp answered?("q", body), do: String.first(body) == ">" and only?(body, ">0123456789;")

  defp answered?(final, body) when final in ["p", "y"],
    do: String.last(body) == "$" and only?(String.trim_trailing(body, "$"), "0123456789;?")

  defp answered?("t", body),
    do: hd(String.split(body, ";")) in ~w(11 13 14 15 16 18 19 20 21)

  defp answered?(_final, _body), do: false

  defp only?(body, chars),
    do: body |> String.graphemes() |> Enum.all?(&String.contains?(chars, &1))
end

defmodule HalC2.TerminalPropTest do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  `HalC2.Terminal` and its hub against a model of which terminals exist, what each has
  printed, and who is attached. The shell is `cat` on a PTY: a written line comes back
  twice (the terminal's echo, then cat), and ^D ends it, so every line is output the
  model can predict. `inject` hands the terminal output as if the shell had printed it,
  which lands inside the batching window so attaches and clears race the pending batch, and
  `flood` more of it than the terminal has taken when a resize is asked for.

  The promises: every attached client rebuilds exactly the terminal's scrollback from
  its snapshot and the events after (in order, nothing twice, nothing lost); a closed
  terminal, a replaced shell and a crashed terminal leave no OS process; the registry
  and the hub list exactly the terminals that exist, also after the hub restarts or a
  client crashes; a client that stops reading does not stall the others; a shared
  terminal is as large as its smallest attached client; a client resuming its attach
  after the terminal closed is told so, and follows it, rather than opening it again;
  settling a thread closes exactly its terminals whose shell is idle, as `ps` lists it
  at that moment, unless the thread is unsettled or the terminal used meanwhile.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Terminal
  alias HalC2.Terminal.{Answers, History, Hub}
  alias HalC2.TerminalPropTest.{Client, Reference}

  @moduletag timeout: :infinity

  @keys [{"th1", "a"}, {"th1", "b"}, {"th2", "a"}]
  # A terminal's size before anyone asks for one, and the size `launch/2` asks for.
  @initial_size {120, 30}
  @launch_size {80, 24}
  @registry HalC2.Terminal.Registry
  @wait 15_000
  @ended_keys for n <- 1..5, do: {"th-ended", "t#{n}"}
  @ended_limit 2
  # Around every length where the history file's name stops fitting, and a wildcard.
  # What a shell may have running, as `ps` lists it (`ps_rows/2`), and whether it is idle:
  # it is with a prompt theme's helper or a child it has yet to reap, and is not with a
  # command in the foreground, in the background or left behind by a subshell, once
  # replaced by another program, or while it works itself.
  @activities %{
    nothing: true,
    helper: true,
    zombie: true,
    foreground: false,
    background: false,
    left_behind: false,
    replaced: false,
    working: false
  }
  @scrollback_ids [
    "a",
    "*",
    String.duplicate("d", 48),
    String.duplicate("e", 49),
    String.duplicate("b", 128),
    String.duplicate("c", 200),
    String.duplicate("🦀", 128)
  ]

  property "terminals, their clients and the hub agree with the model",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("terminal")
            shell = System.get_env("SHELL")
            System.put_env("SHELL", System.find_executable("cat"))
            fake_ps(home)
            Application.put_env(:hal_c2, :terminal_quiet_ms, 0)
            Process.put(:seen_pids, MapSet.new())
            Process.put(:clients, [])

            HalC2.Prop.start_services([
              {Registry, keys: :unique, name: @registry},
              {DynamicSupervisor, name: HalC2.Terminal.Supervisor, strategy: :one_for_one},
              Hub
            ])

            {history, state, result} = run_commands(__MODULE__, cmds)
            note_pids()
            for pid <- Process.get(:clients), do: Process.exit(pid, :kill)
            HalC2.Prop.stop_services()
            Application.delete_env(:hal_c2, :terminal_ps)
            Application.delete_env(:hal_c2, :terminal_quiet_ms)
            leaked = Enum.reject(Process.get(:seen_pids), &gone?/1)
            if shell, do: System.put_env("SHELL", shell), else: System.delete_env("SHELL")

            (result == :ok and leaked == [])
            |> when_fail(
              IO.puts(
                HalC2.Prop.report(cmds, history, state, result) <>
                  "\nleaked OS pids: #{inspect(leaked)}"
              )
            )
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  property "only the ended terminals over the limit leave memory, their output saved",
    numtests: HalC2.Prop.numtests(30),
    max_size: 20 do
    forall ends <- list(elements(@ended_keys)) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("terminal")
            shell = System.get_env("SHELL")
            System.put_env("SHELL", System.find_executable("cat"))
            Application.put_env(:hal_c2, :terminal_ended_limit, @ended_limit)

            HalC2.Prop.start_services([
              {Registry, keys: :unique, name: @registry},
              {DynamicSupervisor, name: HalC2.Terminal.Supervisor, strategy: :one_for_one},
              Hub
            ])

            running = {"th-kept", "running"}
            {:ok, _} = Terminal.open(launch(running))

            bad =
              ends
              |> Enum.with_index(1)
              |> Enum.find_value(fn {key, n} ->
                {:ok, _} = Terminal.open(launch(key))
                end_shell(key)
                settle_evictions(@ended_keys)
                summaries = Hub.summaries()
                ended = Enum.count(summaries, &(&1["status"] == "exited"))

                if ended > @ended_limit or live_pid(running) == nil or
                     not Enum.all?(Enum.take(ends, n), &output_kept?/1),
                   do: {key, summaries}
              end)

            HalC2.Prop.stop_services()
            Application.delete_env(:hal_c2, :terminal_ended_limit)
            if shell, do: System.put_env("SHELL", shell), else: System.delete_env("SHELL")
            (bad == nil) |> when_fail(IO.inspect(bad, label: "over the limit or lost"))
          end,
          fn -> %{ends: ends} end
        )
      end
    end
  end

  property "history keeps the newest output within its bounds",
    numtests: HalC2.Prop.numtests(100),
    max_size: 60 do
    forall {chunks, max_lines, max_bytes} <-
             {list(resize(40, text_chunk())), integer(1, 8), integer(8, 120)} do
      history =
        Enum.reduce(chunks, History.new(max_lines: max_lines, max_bytes: max_bytes), fn c, h ->
          History.append(h, c)
        end)

      value = History.value(history)
      all = Enum.join(chunks)

      bounded = byte_size(value) <= max_bytes and history.bytes == byte_size(value)
      newest = String.ends_with?(all, value)

      lines =
        length(String.split(value, "\n")) - if(String.ends_with?(value, "\n"), do: 1, else: 0)

      (bounded and newest and lines <= max_lines and history.lines == count(value, "\n"))
      |> when_fail(IO.inspect({value, history}, label: "history"))
    end
  end

  property "history does not depend on how the output is chunked",
    numtests: HalC2.Prop.numtests(100),
    max_size: 60 do
    forall {chunks, cuts} <- {list(resize(30, escape_chunk())), list(integer(1, 7))} do
      whole = Enum.join(chunks)
      history = History.append(History.new(), whole)

      split =
        Enum.reduce(cut(whole, cuts), History.new(), fn piece, h -> History.append(h, piece) end)

      History.value(split) == History.value(history) and split.pending == history.pending
    end
  end

  property "a history cut to its line limit does not depend on how the output is chunked",
    numtests: HalC2.Prop.numtests(100),
    max_size: 60 do
    forall {chunks, cuts, max_lines} <-
             {list(resize(40, text_chunk())), list(integer(1, 7)), integer(1, 8)} do
      fresh = History.new(max_lines: max_lines)
      whole = History.value(History.append(fresh, Enum.join(chunks)))

      split =
        Enum.join(chunks)
        |> cut(cuts)
        |> Enum.reduce(fresh, fn piece, h -> History.append(h, piece) end)
        |> History.value()

      (split == whole) |> when_fail(IO.inspect({split, whole}, label: "split, whole"))
    end
  end

  # `HalC2.Terminal.History` reads output in pieces and stores what a client may be sent
  # again. `HalC2.TerminalPropTest.Reference` is a terminal that reads a whole stream and says
  # what it did: a replay is right when a terminal does the same with it.
  property "a replay followed by the live output does what all of the output did",
    numtests: HalC2.Prop.numtests(400),
    max_size: 60 do
    forall {tokens, cuts, at} <- {list(stream_token()), list(integer(1, 9)), integer(0, 200)} do
      output = Enum.join(tokens)
      {before, live} = split_at_character(output, at)
      history = feed(History.new(), before, cuts)
      stored = Reference.effects(History.value(history))

      asked = Enum.filter(stored, &(&1 in [:query, :open_query]))
      replayed = drawn(History.replay(history) <> live)

      (asked == [] and replayed == drawn(output))
      |> when_fail(
        IO.inspect({output, before, history, replayed, drawn(output)},
          label: "replay",
          limit: 500
        )
      )
    end
  end

  property "a limited replay starts at the first place it can, and joins the live output",
    numtests: HalC2.Prop.numtests(400),
    max_size: 60 do
    forall {tokens, cuts, at, limit} <-
             {list(stream_token()), list(integer(1, 9)), integer(0, 200), integer(1, 80)} do
      output = Enum.join(tokens)
      {before, live} = split_at_character(output, at)
      history = feed(History.new(), before, cuts)
      whole = History.replay(history)
      replay = History.replay(history, limit)
      value = History.value(history)
      held = byte_size(whole) - byte_size(value)
      cut = max(byte_size(value) - max(limit - held, 0), 0)

      starts = Enum.find(Reference.boundaries(value), &(&1 >= cut))
      expected = starts && binary_part(whole, starts, byte_size(whole) - starts)

      # Without such a place the cut is in a string still being printed: all of it goes.
      ((expected == nil or replay == expected) and
         ends_with?(drawn(output), drawn(replay <> live)))
      |> when_fail(
        IO.inspect({before, live, limit, replay, expected, drawn(output)},
          label: "limited replay",
          limit: 500
        )
      )
    end
  end

  property "a history of any output within its limits does not depend on how it is chunked",
    numtests: HalC2.Prop.numtests(400),
    max_size: 60 do
    forall {tokens, cuts, max_lines, max_bytes} <-
             {list(stream_token()), list(integer(1, 9)), integer(1, 8), integer(1, 120)} do
      output = Enum.join(tokens)
      fresh = History.new(max_lines: max_lines, max_bytes: max_bytes)
      whole = History.append(fresh, output)
      split = feed(fresh, output, cuts)
      value = History.value(split)

      (value == History.value(whole) and split.pending == whole.pending and
         byte_size(value) <= max_bytes and split.bytes == byte_size(value) and
         split.lines == count(value, "\n") and
         ends_with?(drawn(output <> "\e\\"), drawn(History.replay(split) <> "\e\\")))
      |> when_fail(IO.inspect({output, split, whole}, label: "split, whole", limit: 500))
    end
  end

  property "a history opened again keeps what it shows and leaves no mode on",
    numtests: HalC2.Prop.numtests(400),
    max_size: 60 do
    forall {tokens, max} <- {list(frequency([{1, stream_token()}, {2, mode()}])), integer(1, 400)} do
      saved = History.value(History.append(History.new(), Enum.join(tokens)))
      reopened = History.value(History.reopen(saved, max))
      again = History.value(History.reopen(reopened, 1_000_000))
      printed = Reference.printed(reopened)
      shell = Reference.printed(Reference.shell_screen(saved))

      (Reference.modes(reopened) == [] and again == reopened and
         String.ends_with?(shell, printed) and
         (max < byte_size(saved) + 100 or printed == shell))
      |> when_fail(
        IO.inspect({saved, max, reopened, again, Reference.modes(reopened)},
          label: "reopened",
          limit: 500
        )
      )
    end
  end

  property "a cleared history draws nothing and holds the modes, and joins the live output",
    numtests: HalC2.Prop.numtests(400),
    max_size: 60 do
    forall {tokens, cuts, at} <-
             {list(frequency([{1, stream_token()}, {2, mode()}])), list(integer(1, 9)),
              integer(0, 200)} do
      output = Enum.join(tokens)
      {before, live} = split_at_character(output, at)
      history = feed(History.new(), before, cuts)
      cleared = History.clear(history)
      value = History.value(cleared)

      (Reference.printed(value) == "" and
         Reference.modes(value) == Reference.modes(History.value(history)) -- [:link] and
         History.clear(cleared) == cleared and
         cleared.bytes == byte_size(value) and cleared.lines == 0 and
         ends_with?(drawn(output), drawn(live_after(cleared, live))))
      |> when_fail(
        IO.inspect({before, live, value, history.pending, Reference.modes(value)},
          label: "cleared",
          limit: 500
        )
      )
    end
  end

  # What a client that attaches after the clear is sent, without the modes.
  defp live_after(cleared, live) do
    modes = History.value(cleared)
    String.replace_prefix(History.replay(cleared) <> live, modes, "")
  end

  # As a terminal's reads arrive: cut at any byte, a character's too.
  defp feed(history, output, cuts) do
    {history, ""} =
      Enum.reduce(cut(output, cuts), {history, ""}, fn piece, {history, carry} ->
        {text, carry} = History.utf8(carry, piece)
        {History.append(history, text), carry}
      end)

    history
  end

  # Without what a terminal only answers, and the strings it does nothing with.
  defp drawn(output),
    do:
      output
      |> Reference.effects()
      |> Enum.reject(&(&1 in [:query, {:open, "X"}, {:open, "]9999"}]))

  defp ends_with?(list, tail), do: Enum.take(list, -length(tail)) == tail

  defp split_at_character(output, at) do
    at = min(at, byte_size(output))
    at = Enum.find(at..byte_size(output), &String.valid?(binary_part(output, 0, &1)))
    {binary_part(output, 0, at), binary_part(output, at, byte_size(output) - at)}
  end

  defp stream_token do
    frequency([
      {4, text_chunk()},
      # Whole sequences: ones that ask, and ones that draw.
      {3,
       elements(
         ~w([6n [?6n [12;5R [c [>0;276;0c [=c [=0c [?25$p [>q [?u Z ]11;?\\ ]4;1;?\\ ]52;c;?\\ P$qm\\ P+q544e\\)
         |> Enum.map(&("\e" <> String.replace(&1, "\\", "\e\\")))
       )},
      {3,
       elements([
         "\e[1;31m",
         "\e[>4;2m",
         "\e[2;1H",
         "\e[2 q",
         "\e[!p",
         "\e[u",
         "\e7",
         "\e(B",
         "\e]0;a tëtle\u009c\a",
         "\e]8;;https://a.b/c?d\e\\",
         "\ePq#0;2;0\a0\e\\",
         "\e^né\u009cte\e\\",
         "\e[" <> String.duplicate("1;", 600) <> "m"
       ])},
      # Starts and ends of them, and what cancels one.
      {3,
       elements(["\e[", "\e[?", "\e[3", "\e]", "\e]0;t", "\e]11;", "\eP", "\eP1$t", "\e_", "\e("])},
      {2, elements(["6n", "$q", "?", ";", "0", "m", "\\", "c", " "])},
      {3, elements(["\e", "\x18", "\x1A", "\a", "\b", "\0", "\n", "\x7F"])},
      {1, elements(["\u0090", "\u009b", "\u009c", "\u009d", "🦀"])}
    ])
  end

  defp mode do
    let {number, on} <- {elements(~w(1 7 25 1000 1002 1006 1049 1049 2004)), elements(~w(h l))} do
      "\e[?#{number}#{on}"
    end
  end

  # Pieces a client writes: text, and answers named by the question they are for.
  @said [
    {nil, "ls\r"},
    {nil, "\e[A"},
    {nil, "\e[<0;3;4M"},
    {nil, "\e"},
    {:cursor, "\e[12;40R"},
    {:cursor, "\e[7;1R"},
    {:device, "\e[?62;22c"},
    {:colours, "\e]10;rgb:0/0/0\a"},
    {:colours, "\e]11;rgb:f/f/f\e\\"},
    {:version, "\eP>|term 1\e\\"}
  ]

  # Checked from what was sent alone: nobody else answered shortly before an answer that
  # went through, somebody still there did before one that was left out, and no text went.
  property "one client at a time answers a program, and no answer is left out for nobody's",
    numtests: 400 do
    write = {:write, range(0, 2), resize(4, list(elements(@said))), range(0, 1_200)}

    forall ops <- list(frequency([{8, write}, {1, {:leave, range(0, 2)}}])) do
      clients = List.to_tuple(for _ <- 0..2, do: spawn(fn -> :ok end))
      hold = Answers.hold_ms()

      {_, _, _, ok?} =
        Enum.reduce(ops, {%{}, 0, [], true}, fn
          {:leave, who}, {held, now, gave, ok?} ->
            {Answers.leave(held, elem(clients, who)), now,
             Enum.reject(gave, &(elem(&1, 0) == who)), ok?}

          {:write, who, pieces, later}, {held, now, gave, ok?} ->
            now = now + later
            data = Enum.map_join(pieces, &elem(&1, 1))
            {held, sent} = Answers.take(held, data, elem(clients, who), now)

            someone? = fn kind ->
              Enum.any?(gave, fn {by, of, at} -> by != who and of == kind and now - at < hold end)
            end

            {expected, new} =
              Enum.reduce(pieces, {"", []}, fn {kind, piece}, {text, new} ->
                cond do
                  kind == nil -> {text <> piece, new}
                  someone?.(kind) -> {text, new}
                  true -> {text <> piece, [{who, kind, now} | new]}
                end
              end)

            {held, now, new ++ gave, ok? and sent == expected}
        end)

      ok?
    end
  end

  property "saved scrollback survives ids of any length",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall ops <- list(scrollback_op()) do
      HalC2.Prop.scratch_home("terminal-scrollback")
      HalC2.Prop.start_services([{Registry, keys: :unique, name: @registry}])

      model =
        Enum.reduce(ops, %{}, fn
          {:put, thread, terminal, text}, model ->
            Terminal.put_scrollback(thread, terminal, text)
            Map.put(model, {thread, terminal}, text)

          {:delete, thread, terminal}, model ->
            Terminal.close(%{
              "threadId" => thread,
              "terminalId" => terminal,
              "deleteHistory" => true
            })

            Map.delete(model, {thread, terminal})

          {:delete_all, thread}, model ->
            Terminal.close(%{"threadId" => thread, "deleteHistory" => true})
            Map.reject(model, fn {{t, _}, _} -> t == thread end)
        end)

      agrees =
        Enum.all?(@scrollback_ids, fn thread ->
          expected = for {{^thread, terminal}, text} <- model, do: {terminal, text}
          Enum.sort(Terminal.saved_scrollback(thread)) == Enum.sort(expected)
        end)

      HalC2.Prop.stop_services()
      agrees
    end
  end

  defp scrollback_op do
    id = oneof(@scrollback_ids)

    oneof([
      {:put, id, id, oneof(["one\n", "two\n"])},
      {:delete, id, id},
      {:delete_all, id}
    ])
  end

  defp text_chunk,
    do: resize(20, list(oneof([range(?a, ?e), ?\n, ?\n, ?é, ?\r]))) |> let_to_string()

  defp escape_chunk do
    oneof([
      text_chunk(),
      elements(["\e[6n", "\e[?u", "\e]11;?\a", "\e[1;31m", "\e[0c", "\e[", "\e]", "\ex"])
    ])
  end

  defp let_to_string(gen), do: let(chars <- gen, do: List.to_string(chars))

  defp cut(binary, []), do: [binary]

  defp cut(binary, [n | rest]) when byte_size(binary) > n do
    <<head::binary-size(^n), tail::binary>> = binary
    [head | cut(tail, rest)]
  end

  defp cut(binary, _), do: [binary]

  defp count(text, str), do: Client.count(text, str)

  # --- model ----------------------------------------

  # terms: key => %{status: :running | :exited, tokens: [{text, times}], attached: [pid]}
  # A term's activity is what its shell runs (`@activities`); a new shell runs nothing.
  # A token ends in "." so none is the start of another, and is counted without its line
  # ending: the PTY writes "t2" and its "\r\n" apart, and `inject` can land in between.
  # disk: key => tokens a closed terminal saved. clients: pid => %{stalled, watching}
  # followers: who was attached to a terminal when it closed, attached again when it opens.
  # closed: terminals closed and not opened since, which a resumed attach does not open.
  # A term's size is its grid; sizes, what each attached client said it has room for.
  def initial_state,
    do: %{terms: %{}, disk: %{}, clients: %{}, n: 0, followers: %{}, closed: MapSet.new()}

  def command(s) do
    keys = @keys
    live = Map.keys(s.terms)
    running = for {k, %{status: :running}} <- s.terms, do: k
    free = for {pid, %{stalled: false}} <- s.clients, do: pid
    attachments = for {k, t} <- s.terms, pid <- t.attached, free?(s, pid), do: {pid, k}
    sized = for {k, t} <- s.terms, t.sizes != %{}, do: k

    shared =
      for {k, t} <- s.terms,
          map_size(t.sizes) > 1,
          pid <- Map.keys(t.sizes),
          free?(s, pid),
          do: {pid, k}

    token = "t#{s.n}."

    # Another client joins one already sized, so one leaving changes the size.
    entries =
      [
        {4, {:call, __MODULE__, :open, [elements(keys)]}},
        # Two clients at least, so they can share a terminal at different sizes.
        {if(map_size(s.clients) < 2, do: 8, else: 2), {:call, __MODULE__, :new_client, []}},
        {2, {:call, __MODULE__, :restart_hub, []}},
        {2, {:call, __MODULE__, :resize, [elements(keys), integer(10, 200), integer(5, 60)]}},
        {2, {:call, __MODULE__, :restart, [elements(keys)]}},
        {2,
         let(
           key <- elements(keys),
           do: {:call, __MODULE__, :close, [key, boolean(), tokens_of(s, key)]}
         )},
        {4, {:call, __MODULE__, :write, [elements(keys), token]}},
        {3,
         let(key <- elements(keys), do: {:call, __MODULE__, :clear, [key, tokens_of(s, key)]})},
        {3, {:call, __MODULE__, :check, [check_args(s)]}},
        {4, {:call, __MODULE__, :sync, [sync_args(s)]}}
      ] ++
        if(running != [],
          do: [
            {4, {:call, __MODULE__, :inject, [elements(running), "i#{s.n}."]}},
            {2,
             {:call, __MODULE__, :flood,
              [elements(running), "f#{s.n}.", integer(10, 200), integer(5, 60)]}},
            {2,
             let(
               key <- elements(running),
               do: {:call, __MODULE__, :die, [key, elements([:eof, :kill]), tokens_of(s, key)]}
             )},
            {3,
             {:call, __MODULE__, :activity, [elements(running), elements(Map.keys(@activities))]}},
            {4,
             let(
               {thread, _} <- elements(running),
               do:
                 {:call, __MODULE__, :settle_thread,
                  [thread, settle_args(s, thread), meanwhile(s, thread, token)]}
             )}
          ],
          else: []
        ) ++
        if(live != [], do: [{1, {:call, __MODULE__, :crash, [elements(live)]}}], else: []) ++
        if(free != [],
          do: [
            {5,
             {:call, __MODULE__, :attach, [elements(free), elements(keys), boolean(), boolean()]}},
            {8,
             {:call, __MODULE__, :attach_sized,
              [elements(free), elements(if(live == [], do: keys, else: live)), size()]}},
            {5, {:call, __MODULE__, :reattach, [elements(free), elements(keys)]}},
            {5, {:call, __MODULE__, :resize_by, [elements(free), elements(keys), size()]}},
            {2, {:call, __MODULE__, :stall, [elements(free)]}},
            {2, {:call, __MODULE__, :kill_client, [elements(free)]}},
            {2, {:call, __MODULE__, :watch, [elements(free)]}},
            {1, {:call, __MODULE__, :unwatch, [elements(free)]}}
          ],
          else: []
        ) ++
        if(attachments != [],
          do: [
            {6, {:call, __MODULE__, :detach, [elements(attachments)]}},
            {3,
             let(
               attachment <- elements(attachments),
               do:
                 {:call, __MODULE__, :close_detaching,
                  [attachment, tokens_of(s, elem(attachment, 1))]}
             )}
          ],
          else: []
        ) ++
        if(free != [] and sized != [],
          do: [{6, {:call, __MODULE__, :attach_sized, [elements(free), elements(sized), size()]}}],
          else: []
        ) ++
        if(shared != [],
          do: [{6, {:call, __MODULE__, :detach, [elements(shared)]}}],
          else: []
        ) ++
        if(Enum.any?(s.clients, fn {_, c} -> c.stalled end),
          do: [
            {2,
             {:call, __MODULE__, :resume,
              [elements(for({p, %{stalled: true}} <- s.clients, do: p))]}}
          ],
          else: []
        )

    frequency(entries)
  end

  defp size, do: {integer(10, 200), integer(5, 60)}

  # The thread's running shells, what each runs and has printed.
  defp settle_args(s, thread),
    do: for({{^thread, _} = k, %{status: :running} = t} <- s.terms, do: {k, t.activity, t.tokens})

  # What happens between the thread settling and its terminals closing.
  defp meanwhile(s, thread, token) do
    key = elements(for {key, _, _} <- settle_args(s, thread), do: key)

    frequency([
      {4, :nothing},
      {1, :unsettle},
      {1, :no_process_list},
      {1, {:open, key}},
      {1, {:write, key, token}}
    ])
  end

  defp settle_closes(_s, _thread, meanwhile) when meanwhile in [:unsettle, :no_process_list],
    do: []

  defp settle_closes(s, thread, meanwhile) do
    used = if is_tuple(meanwhile), do: elem(meanwhile, 1)
    for {key, activity, _} <- settle_args(s, thread), @activities[activity], key != used, do: key
  end

  # Terminals in the model with who is attached, and what the hub should list.
  defp check_args(s) do
    {for({k, t} <- s.terms, do: {k, t.status, t.attached}),
     for({pid, %{watching: true, stalled: false}} <- s.clients, do: pid),
     for({pid, %{stalled: true}} <- s.clients, do: pid),
     for({pid, %{watching: true}} <- s.clients, do: pid), for({k, t} <- s.terms, do: {k, t.size})}
  end

  defp sync_args(s) do
    for {k, t} <- s.terms,
        pid <- t.attached,
        s.clients[pid].stalled == false,
        do: {pid, k, t.tokens, t.status == :exited}
  end

  def precondition(s, {:call, _, :write, [_, token]}), do: token == "t#{s.n}."

  def precondition(s, {:call, _, :inject, [key, token]}),
    do: running?(s, key) and token == "i#{s.n}."

  def precondition(s, {:call, _, :flood, [key, token, _, _]}),
    do: running?(s, key) and token == "f#{s.n}."

  def precondition(s, {:call, _, :die, [key, _, tokens]}),
    do: running?(s, key) and tokens == tokens_of(s, key)

  def precondition(s, {:call, _, :clear, [key, tokens]}), do: tokens == tokens_of(s, key)
  def precondition(s, {:call, _, :close, [key, _, tokens]}), do: tokens == tokens_of(s, key)
  def precondition(s, {:call, _, :crash, [key]}), do: Map.has_key?(s.terms, key)

  def precondition(s, {:call, _, :attach, [pid, key, cwd?, _]}) do
    free?(s, pid) and (cwd? or Map.has_key?(s.terms, key))
  end

  def precondition(s, {:call, _, :attach_sized, [pid, key, _]}),
    do: free?(s, pid) and Map.has_key?(s.terms, key)

  def precondition(s, {:call, _, name, [pid | _]})
      when name in [:stall, :kill_client, :watch, :unwatch, :reattach, :resize_by],
      do: free?(s, pid)

  def precondition(s, {:call, _, :resume, [pid]}), do: match?(%{stalled: true}, s.clients[pid])

  def precondition(s, {:call, _, :detach, [{pid, key}]}),
    do:
      free?(s, pid) and match?(%{attached: attached} when is_list(attached), s.terms[key]) and
        pid in s.terms[key].attached

  def precondition(s, {:call, _, :close_detaching, [{_, key} = attachment, tokens]}),
    do:
      precondition(s, {:call, __MODULE__, :detach, [attachment]}) and
        tokens == tokens_of(s, key)

  def precondition(s, {:call, _, :activity, [key, _]}), do: running?(s, key)

  def precondition(s, {:call, _, :settle_thread, [thread, args, meanwhile]}) do
    args == settle_args(s, thread) and
      case meanwhile do
        {:open, key} -> running?(s, key)
        {:write, key, token} -> running?(s, key) and token == "t#{s.n}."
        _ -> true
      end
  end

  def precondition(s, {:call, _, :check, [args]}), do: args == check_args(s)
  def precondition(s, {:call, _, :sync, [args]}), do: args == sync_args(s)
  def precondition(_, _), do: true

  defp tokens_of(s, key), do: if(s.terms[key], do: s.terms[key].tokens, else: [])

  defp running?(s, key), do: match?(%{status: :running}, s.terms[key])
  defp free?(s, pid), do: match?(%{stalled: false}, s.clients[pid])

  def next_state(s, pid, {:call, _, :new_client, []}),
    do: put_in(s.clients[pid], %{stalled: false, watching: false})

  def next_state(s, _, {:call, _, :kill_client, [pid]}) do
    terms =
      Map.new(s.terms, fn {k, t} ->
        {k, leave(%{t | attached: List.delete(t.attached, pid)}, pid)}
      end)

    followers = Map.new(s.followers, fn {k, pids} -> {k, List.delete(pids, pid)} end)
    %{s | clients: Map.delete(s.clients, pid), terms: terms, followers: followers}
  end

  def next_state(s, _, {:call, _, :stall, [pid]}), do: put_in(s.clients[pid].stalled, true)
  def next_state(s, _, {:call, _, :resume, [pid]}), do: put_in(s.clients[pid].stalled, false)
  def next_state(s, _, {:call, _, :watch, [pid]}), do: put_in(s.clients[pid].watching, true)
  def next_state(s, _, {:call, _, :unwatch, [pid]}), do: put_in(s.clients[pid].watching, false)

  # Who follows a closed terminal is the hub's, and goes with it.
  def next_state(s, _, {:call, _, :restart_hub, []}) do
    clients = Map.new(s.clients, fn {p, c} -> {p, %{c | watching: false}} end)
    %{s | clients: clients, followers: %{}, closed: MapSet.new()}
  end

  def next_state(s, _, {:call, _, :open, [key]}) do
    s =
      case s.terms[key] do
        nil ->
          start(s, key)

        %{status: :exited} = t ->
          put_in(s.terms[key], %{t | status: :running, activity: :nothing, tokens: []})

        _ ->
          s
      end

    update_in(s.terms[key], &%{&1 | size: fit(&1, @launch_size)})
  end

  def next_state(s, _, {:call, _, :attach, [pid, key, cwd?, restart?]}) do
    s =
      case s.terms[key] do
        nil ->
          start(s, key, nil, @initial_size)

        # A new shell is as large as the smallest attached client.
        %{status: :exited} = t when cwd? and restart? ->
          put_in(s.terms[key], %{
            t
            | status: :running,
              activity: :nothing,
              tokens: [],
              size: fit(t, t.size)
          })

        _ ->
          s
      end

    # An attach that says no size changes it only by starting a shell.
    update_in(s.terms[key].attached, &Enum.uniq(&1 ++ [pid]))
  end

  def next_state(s, _, {:call, _, :attach_sized, [pid, key, size]}) do
    update_in(s.terms[key], fn t ->
      t = %{t | attached: Enum.uniq(t.attached ++ [pid]), sizes: Map.put(t.sizes, pid, size)}
      %{t | size: fit(t, t.size)}
    end)
  end

  def next_state(s, r, {:call, m, :reattach, [pid, key]}) do
    if s.terms[key] == nil and MapSet.member?(s.closed, key),
      do:
        update_in(
          s.followers,
          &Map.update(&1, key, [pid], fn pids -> Enum.uniq(pids ++ [pid]) end)
        ),
      else: next_state(s, r, {:call, m, :attach, [pid, key, true, false]})
  end

  def next_state(s, _, {:call, _, :resize, [key, cols, rows]}) do
    if s.terms[key], do: put_in(s.terms[key].size, {cols, rows}), else: s
  end

  def next_state(s, _, {:call, _, :resize_by, [pid, key, size]}) do
    case s.terms[key] do
      nil ->
        s

      t ->
        if pid in t.attached do
          t = %{t | sizes: Map.put(t.sizes, pid, size)}
          put_in(s.terms[key], %{t | size: fit(t, t.size)})
        else
          put_in(s.terms[key].size, size)
        end
    end
  end

  def next_state(s, _, {:call, _, :detach, [{pid, key}]}),
    do: update_in(s.terms[key], &leave(%{&1 | attached: List.delete(&1.attached, pid)}, pid))

  def next_state(s, _, {:call, _, :write, [key, token]}) do
    s = %{s | n: s.n + 1}

    if running?(s, key),
      do: update_in(s.terms[key].tokens, &(&1 ++ [{token, 2}])),
      else: s
  end

  def next_state(s, _, {:call, _, :inject, [key, token]}) do
    s = %{s | n: s.n + 1}
    update_in(s.terms[key].tokens, &(&1 ++ [{token, 1}]))
  end

  def next_state(s, r, {:call, m, :flood, [key, token, cols, rows]}) do
    s = %{s | n: s.n + 1}
    s = update_in(s.terms[key].tokens, &(&1 ++ [{token, 1}]))
    next_state(s, r, {:call, m, :resize, [key, cols, rows]})
  end

  def next_state(s, _, {:call, _, :clear, [key, _]}) do
    if s.terms[key], do: update_in(s.terms[key].tokens, fn _ -> [] end), else: s
  end

  def next_state(s, _, {:call, _, :restart, [key]}) do
    s =
      case s.terms[key] do
        nil -> start(s, key, [])
        t -> put_in(s.terms[key], %{t | status: :running, activity: :nothing, tokens: []})
      end

    update_in(s.terms[key], &%{&1 | size: fit(&1, @launch_size)})
  end

  def next_state(s, _, {:call, _, :close, [key, delete?, _]}) do
    disk =
      case {s.terms[key], delete?} do
        {_, true} -> Map.delete(s.disk, key)
        {nil, false} -> s.disk
        {t, false} -> Map.put(s.disk, key, t.tokens)
      end

    followers =
      case s.terms[key] do
        nil -> s.followers
        t -> Map.put(s.followers, key, t.attached)
      end

    %{
      s
      | terms: Map.delete(s.terms, key),
        disk: disk,
        followers: followers,
        closed: MapSet.put(s.closed, key)
    }
  end

  def next_state(s, r, {:call, m, :close_detaching, [{_, key} = attachment, tokens]}) do
    s
    |> next_state(r, {:call, m, :detach, [attachment]})
    |> next_state(r, {:call, m, :close, [key, false, tokens]})
  end

  def next_state(s, _, {:call, _, :activity, [key, activity]}),
    do: put_in(s.terms[key].activity, activity)

  # Unsettling starts nothing: a closed terminal is one to open again.
  def next_state(s, r, {:call, m, :settle_thread, [thread, _, meanwhile]}) do
    closes = settle_closes(s, thread, meanwhile)

    s =
      case meanwhile do
        {:open, key} -> next_state(s, r, {:call, m, :open, [key]})
        {:write, key, token} -> next_state(s, r, {:call, m, :write, [key, token]})
        _ -> s
      end

    Enum.reduce(closes, s, &next_state(&2, r, {:call, m, :close, [&1, false, nil]}))
  end

  def next_state(s, _, {:call, _, :die, [key, _, _]}), do: put_in(s.terms[key].status, :exited)

  # A killed terminal never saved, so what the disk holds is unknown: expect nothing.
  def next_state(s, _, {:call, _, :crash, [key]}),
    do: %{s | terms: Map.delete(s.terms, key), disk: Map.put(s.disk, key, [])}

  def next_state(s, _, _call), do: s

  # Followers handed to a new process said no size to it.
  defp start(s, key, disk \\ nil, size \\ @launch_size) do
    tokens = disk || Map.get(s.disk, key, [])
    {attached, followers} = Map.pop(s.followers, key, [])

    put_in(%{s | followers: followers, closed: MapSet.delete(s.closed, key)}.terms[key], %{
      status: :running,
      activity: :nothing,
      tokens: tokens,
      attached: attached,
      size: size,
      sizes: %{}
    })
  end

  # The smallest of what the attached clients have room for, else `otherwise`.
  defp fit(%{sizes: sizes}, otherwise) when sizes == %{}, do: otherwise

  defp fit(%{sizes: sizes}, _),
    do:
      {sizes |> Map.values() |> Enum.map(&elem(&1, 0)) |> Enum.min(),
       sizes |> Map.values() |> Enum.map(&elem(&1, 1)) |> Enum.min()}

  # A client that left no longer holds the terminal small.
  defp leave(t, pid) do
    if is_map_key(t.sizes, pid) do
      t = %{t | sizes: Map.delete(t.sizes, pid)}
      %{t | size: fit(t, t.size)}
    else
      t
    end
  end

  def postcondition(s, {:call, _, :open, [key]}, result) do
    next = next_state(s, nil, {:call, nil, :open, [key]})
    match?({:ok, %{status: "running"}}, result) and next.terms[key].status == :running
  end

  def postcondition(s, {:call, _, :attach, [_, key, _, _]} = call, result) do
    next = next_state(s, nil, call)
    {:ok, %{status: status}} = result
    status == Atom.to_string(next.terms[key].status)
  end

  def postcondition(s, {:call, _, :attach_sized, [_, key, _]} = call, result) do
    next = next_state(s, nil, call)
    {cols, rows} = next.terms[key].size
    match?({:ok, %{"cols" => ^cols, "rows" => ^rows}}, result)
  end

  def postcondition(s, {:call, _, :reattach, [pid, key]} = call, result) do
    next = next_state(s, nil, call)

    case next.terms[key] do
      nil -> match?({:closed, %{"type" => "closed"}}, result) and pid in next.followers[key]
      t -> result == {:ok, %{status: Atom.to_string(t.status)}}
    end
  end

  def postcondition(s, {:call, _, :resize_by, [_, key, _]}, result),
    do: postcondition(s, {:call, __MODULE__, :resize, [key]}, result)

  def postcondition(s, {:call, _, :detach, [{_, key}]} = call, result),
    do: result == {:ok, next_state(s, nil, call).terms[key].size}

  def postcondition(s, {:call, _, :write, [key, _]}, result) do
    case s.terms[key] do
      nil -> lookup_error?(result)
      %{status: :running} -> result == {:ok, nil}
      %{status: :exited} -> match?({:error, %{"_tag" => "TerminalNotRunningError"}}, result)
    end
  end

  def postcondition(s, {:call, _, name, [key | _]}, result) when name in [:resize, :clear] do
    if s.terms[key], do: result == {:ok, nil}, else: lookup_error?(result)
  end

  # Answered, and the output still waiting then was taken with what came before it.
  def postcondition(_, {:call, _, :flood, _}, result), do: result == {{:ok, nil}, 1}

  def postcondition(_, {:call, _, :restart, _}, result),
    do: match?({:ok, %{status: "running"}}, result)

  def postcondition(_, {:call, _, name, _}, result) when name in [:close, :close_detaching],
    do: result == {:ok, nil}

  def postcondition(_, {:call, _, name, _}, result) when name in [:new_client, :kill_client],
    do: is_pid(result) or result == :ok

  def postcondition(s, {:call, _, :settle_thread, [thread, _, meanwhile]}, result),
    do: Enum.sort(result) == Enum.sort(settle_closes(s, thread, meanwhile))

  def postcondition(_, _call, result), do: result == :ok

  defp lookup_error?(result),
    do: match?({:error, %{"_tag" => "TerminalSessionLookupError"}}, result)

  # What a poll finds under the shell, as `ps` lists it: `{group, name}` of each child.
  # A child in the shell's own process group while the shell holds the terminal is a
  # subshell of the prompt (command substitution, a theme's helper), whatever its name;
  # a child in a group of its own is a command, also when it is a copy of the shell
  # (`bash ./deploy.sh`, a nested `zsh`). With the terminal in another group, any child is.
  @groups [:shell, :own]
  @names ["cat", "-cat", "vim", "zsh"]

  property "a terminal is busy exactly while its shell has a command of its own",
    numtests: HalC2.Prop.numtests(30),
    max_size: 12 do
    forall polls <-
             non_empty(
               list({
                 resize(4, list({elements(@groups), elements(@names)})),
                 elements([:shell, :other])
               })
             ) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("terminal")
            shell = System.get_env("SHELL")
            System.put_env("SHELL", System.find_executable("cat"))
            table = fake_ps(home)
            # The test asks the hub to look; its own timer stays out of the way.
            Application.put_env(:hal_c2, :terminal_poll_ms, 3_600_000)

            HalC2.Prop.start_services([
              {Registry, keys: :unique, name: @registry},
              {DynamicSupervisor, name: HalC2.Terminal.Supervisor, strategy: :one_for_one},
              Hub
            ])

            key = {"th-busy", "busy"}
            {:ok, _} = Terminal.open(launch(key))
            # The terminal's report to the hub is a cast; the call is answered after it.
            _ = Hub.summaries()
            {:ok, _} = Terminal.open(launch(key))

            bad =
              Enum.find_value(polls, fn {children, foreground} ->
                observed = poll_children(key, table, children, foreground)

                expected =
                  case Enum.find(children, fn {group, _} ->
                         group == :own or foreground == :other
                       end) do
                    nil -> {false, nil}
                    {_, name} -> {true, name}
                  end

                if observed != expected, do: {children, foreground, observed}
              end)

            HalC2.Prop.stop_services()
            Application.delete_env(:hal_c2, :terminal_ps)
            Application.delete_env(:hal_c2, :terminal_poll_ms)
            if shell, do: System.put_env("SHELL", shell), else: System.delete_env("SHELL")

            (bad == nil)
            |> when_fail(
              IO.inspect(bad, label: "children, foreground, then busy and its command")
            )
          end,
          fn -> %{polls: polls} end
        )
      end
    end
  end

  # --- wrappers ----------------------------------------

  # A `ps` that lists what the file it answers holds, and fails without one.
  defp fake_ps(home) do
    table = Path.join(home, "ps-table")
    ps = Path.join(home, "ps")
    File.write!(ps, "#!/bin/sh\nexec cat #{sh(table)}\n")
    File.chmod!(ps, 0o755)
    File.write!(table, "")
    Application.put_env(:hal_c2, :terminal_ps, ps)
    Process.put(:ps_table, table)
    table
  end

  # Lists `children` (`{group, command}`) under the shell for the next look, with the terminal
  # held by `foreground`'s group, and returns `{busy, command}` as the terminal holds them
  # once the hub has looked.
  defp poll_children(key, table, children, foreground) do
    shell = term_state(key).os_pid
    shell_group = shell
    own_group = shell + 1

    rows =
      children
      |> Enum.with_index(1)
      |> Enum.map(fn {{group, name}, n} ->
        pgid = if group == :own, do: own_group + n, else: shell_group

        "#{shell + n * 100_000} #{shell} #{pgid} #{if foreground == :shell, do: shell_group, else: own_group} S #{name}"
      end)

    tpgid = if foreground == :shell, do: shell_group, else: own_group

    File.write!(
      table,
      Enum.join(["#{shell} 1 #{shell_group} #{tpgid} Ss+ cat" | rows], "\n") <> "\n"
    )

    :ok = Hub.refresh()
    state = :sys.get_state(pid_of(key))
    {state.subprocess, state.child_label}
  end

  defp input(key, extra \\ %{}) do
    {thread_id, terminal_id} = key
    Map.merge(%{"threadId" => thread_id, "terminalId" => terminal_id}, extra)
  end

  defp launch(key, extra \\ %{}),
    do: input(key, Map.merge(%{"cwd" => File.cwd!(), "cols" => 80, "rows" => 24}, extra))

  defp slim({:ok, %{"status" => status}}), do: {:ok, %{status: status}}
  defp slim({:ok, _} = ok), do: ok
  defp slim(other), do: other

  defp pid_of(key) do
    [{pid, _}] = Registry.lookup(@registry, key)
    pid
  end

  defp term_state(key), do: :sys.get_state(pid_of(key))

  # Remembers the OS process of every shell, so one that outlives its terminal is found.
  defp note_pids do
    for {_, pid, _} <- registered(), os = os_pid(pid) do
      Process.put(:seen_pids, MapSet.put(Process.get(:seen_pids), os))
    end

    :ok
  end

  defp os_pid(pid) do
    :sys.get_state(pid).os_pid
  catch
    :exit, _ -> nil
  end

  defp registered,
    do: Registry.select(@registry, [{{:"$1", :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}])

  # `tail --pid` returns once the process is gone and reaped: a signal, not a sleep.
  # A shell still there after 5 s is leaked.
  defp gone?(os_pid) do
    {_, status} =
      System.cmd("timeout", ["5", "tail", "--pid=#{os_pid}", "-f", "/dev/null"],
        stderr_to_stdout: true
      )

    status == 0
  end

  defp alive?(os_pid) do
    case File.read("/proc/#{os_pid}/stat") do
      {:ok, stat} ->
        [state | _] = stat |> String.split(") ", parts: 2) |> List.last() |> String.split(" ")
        state != "Z"

      {:error, _} ->
        false
    end
  end

  def open(key) do
    note_pids()
    Terminal.open(launch(key)) |> handed_followers(key) |> slim()
  end

  def restart(key) do
    note_pids()
    Terminal.restart(launch(key)) |> handed_followers(key) |> slim()
  end

  def write(key, token) do
    note_pids()
    Terminal.write(input(key, %{"data" => token <> "\n"}))
  end

  def resize(key, cols, rows), do: Terminal.resize(input(key, %{"cols" => cols, "rows" => rows}))

  # A client resizes the terminal it may be attached to.
  def resize_by(client, key, {cols, rows}),
    do: Terminal.resize(input(key, %{"cols" => cols, "rows" => rows}), client)

  # Output of writes still on its way would land after the clear; wait for it first.
  def clear(key, tokens) do
    settle(key, tokens)
    Terminal.clear(input(key))
  end

  defp settle(key, tokens) do
    with pid when is_pid(pid) <-
           Registry.lookup(@registry, key) |> List.first() |> then(&(&1 && elem(&1, 0))),
         %{status: "running"} <- :sys.get_state(pid) do
      {thread_id, terminal_id} = key
      {:ok, %{"history" => text}} = Terminal.attach(input(key), self())
      settle_loop(key, tokens, text)
      Terminal.detach(thread_id, terminal_id, self())
      :sys.get_state(pid)
      drain()
    end

    :ok
  end

  defp settle_loop(key, tokens, text) do
    if Enum.all?(tokens, fn {str, k} -> Client.count(text, str) >= k end) do
      :ok
    else
      receive do
        {:hal_c2_terminal, ^key, %{"type" => "output", "data" => data}} ->
          settle_loop(key, tokens, text <> data)

        {:hal_c2_terminal, ^key, _} ->
          settle_loop(key, tokens, text)
      after
        @wait ->
          flunk(
            "output of #{inspect(key)} did not arrive: #{inspect(tokens)}; " <>
              "the terminal printed (the last 200 characters) #{inspect(String.slice(text, -200..-1//1))}"
          )
      end
    end
  end

  # The scrollback a close saves holds what the shell printed before it; a line the
  # shell had not printed yet when it was stopped is not lost output.
  def close(key, delete?, tokens) do
    note_pids()
    settle(key, tokens)
    Terminal.close(input(key, %{"deleteHistory" => delete?}))
  end

  # The shell of `key` starts or ends what `activity` names; `settle_thread/3` lists it.
  def activity(_key, _activity), do: :ok

  # The thread settles: its terminals decide by what `ps` lists now, `meanwhile` queued
  # behind their reading of it. Returns the ones that closed.
  def settle_thread(thread, shells, meanwhile) do
    note_pids()
    for {key, _, tokens} <- shells, do: settle(key, tokens)
    table = Process.get(:ps_table)

    if meanwhile == :no_process_list,
      do: File.rm!(table),
      else:
        File.write!(
          table,
          Enum.map_join(shells, &ps_rows(term_state(elem(&1, 0)).os_pid, elem(&1, 1)))
        )

    settled = self()
    used = if is_tuple(meanwhile), do: pid_of(elem(meanwhile, 1))
    if used, do: :sys.suspend(used)

    pids = for {key, _, _} <- shells, pid = pid_of(key), do: {key, pid, Process.monitor(pid)}
    # Asked by this process it is settled, and by a terminal about to close no longer.
    :ok = Terminal.close_idle(thread, fn -> self() == settled or meanwhile != :unsettle end)

    ref = make_ref()

    case meanwhile do
      {:open, key} -> send(used, {:"$gen_call", {self(), ref}, {:open, launch(key)}})
      {:write, _, token} -> send(used, {:"$gen_call", {self(), ref}, {:write, token <> "\n"}})
      _ -> :ok
    end

    if used do
      :sys.resume(used)

      receive do
        {^ref, {:ok, _}} -> :ok
      after
        @wait -> flunk("#{inspect(meanwhile)} was not answered")
      end
    end

    closed = for {key, pid, down} <- pids, closed_idle?(pid, down), do: key
    # The hub has heard of each.
    Hub.summaries()
    File.write!(table, "")
    closed
  end

  # The first answer comes behind the reading, the second behind the closing.
  defp closed_idle?(pid, down) do
    for _ <- 1..2, do: :sys.get_state(pid)
    Process.demonitor(down, [:flush])
    false
  catch
    :exit, _ ->
      receive do
        {:DOWN, ^down, _, _, reason} -> reason == :normal
      after
        @wait -> flunk("a closing terminal did not stop")
      end
  end

  # What `ps` lists of a shell and what it runs: pid, parent, group, the terminal's
  # foreground group, state and name.
  defp ps_rows(shell, activity) do
    # Past any real pid (Linux's highest is 2^22): the next shell's may be this one's + 1.
    own = shell + 10_000_000
    child = shell + 20_000_000

    rows =
      case activity do
        :nothing ->
          [{shell, 1, shell, shell, "Ss+", "cat"}]

        :replaced ->
          [{shell, 1, shell, shell, "Ss+", "vim"}]

        :working ->
          [{shell, 1, shell, shell, "Rs+", "cat"}]

        :helper ->
          [{shell, 1, shell, shell, "Ss+", "cat"}, {child, shell, shell, shell, "S+", "cat"}]

        :zombie ->
          [{shell, 1, shell, shell, "Ss+", "cat"}, {child, shell, own, shell, "Z", "vim"}]

        :foreground ->
          [{shell, 1, shell, own, "Ss", "cat"}, {child, shell, own, own, "S+", "vim"}]

        :background ->
          [{shell, 1, shell, shell, "Ss+", "cat"}, {child, shell, own, shell, "S", "vim"}]

        :left_behind ->
          [{shell, 1, shell, shell, "Ss+", "cat"}, {child, 1, own, shell, "S", "vim"}]
      end

    Enum.map_join(rows, &(&1 |> Tuple.to_list() |> Enum.join(" ") |> Kernel.<>("\n")))
  end

  # A client detaches while the terminal is closing, its detach queued behind the close;
  # it does not follow the terminal's next process.
  def close_detaching({client, key}, tokens) do
    note_pids()
    settle(key, tokens)
    pid = pid_of(key)
    down = Process.monitor(pid)
    :sys.suspend(pid)
    ref = make_ref()
    send(pid, {:"$gen_call", {self(), ref}, {:close, false}})
    :ok = ask(client, :detach, [key])
    :sys.resume(pid)

    receive do
      {^ref, result} ->
        receive do
          {:DOWN, ^down, _, _, _} -> :ok
        after
          @wait -> flunk("terminal #{inspect(key)} did not stop")
        end

        followers = :sys.get_state(Hub).followers |> Map.get(key, %{}) |> Map.keys()
        if client in followers, do: {:error, {:follows, client, key}}, else: result
    after
      @wait -> flunk("close of #{inspect(key)} did not return")
    end
  end

  # Output the shell "printed": into the scrollback and the pending batch.
  def inject(key, token) do
    state = term_state(key)
    send(pid_of(key), {:stdout, state.os_pid, token <> "\r\n"})
    :ok
  end

  # The shell "prints" a byte at a time faster than the terminal takes it, with a resize
  # asked for halfway. Returns its answer and in how many messages the output was handled.
  def flood(key, token, cols, rows) do
    pid = pid_of(key)
    os_pid = term_state(key).os_pid
    test = self()
    tag = make_ref()
    :sys.suspend(pid)

    count = fn
      count, {:in, {:stdout, ^os_pid, _}}, _ -> send(test, {tag, :handled}) && count
      count, _event, _ -> count
    end

    :ok = :sys.install(pid, {tag, count, count}, :infinity)
    {first, last} = String.split_at(token <> "\r\n", 2)
    print = &for(<<byte <- &1>>, do: send(pid, {:stdout, os_pid, <<byte>>}))
    print.(first)
    size = {:resize, cols, rows, nil}
    asked = :gen_server.send_request(pid, size)
    print.(last)
    :sys.resume(pid)
    {:reply, answer} = :gen_server.receive_response(asked, @wait)
    :sys.remove(pid, tag)
    {answer, handled(tag, 0)}
  end

  defp handled(tag, n) do
    receive do
      {^tag, :handled} -> handled(tag, n + 1)
    after
      0 -> n
    end
  end

  # The shell ends on its own (^D) or is killed from outside, once it printed what
  # earlier writes asked for; returns once the terminal has told a subscriber so.
  def die(key, how, tokens) do
    note_pids()
    settle(key, tokens)
    pid = pid_of(key)
    os_pid = :sys.get_state(pid).os_pid
    {thread_id, terminal_id} = key
    {:ok, _} = Terminal.attach(input(key), self())

    case how do
      :eof -> {:ok, nil} = Terminal.write(input(key, %{"data" => <<4>>}))
      :kill -> {_, 0} = System.cmd("kill", ["-KILL", Integer.to_string(os_pid)])
    end

    wait_exit(key)
    Terminal.detach(thread_id, terminal_id, self())
    :sys.get_state(pid)
    drain()
    :ok
  end

  defp wait_exit(key) do
    receive do
      {:hal_c2_terminal, ^key, %{"type" => "exited"}} -> :ok
      {:hal_c2_terminal, _, _} -> wait_exit(key)
    after
      @wait -> flunk("shell of #{inspect(key)} did not exit")
    end
  end

  defp drain do
    receive do
      {:hal_c2_terminal, _, _} -> drain()
    after
      0 -> :ok
    end
  end

  def crash(key) do
    note_pids()
    pid = pid_of(key)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      @wait -> flunk("terminal did not die")
    end

    # A killed process is dropped from the registry by its partition, asynchronously.
    for {_, partition, _, _} <- Supervisor.which_children(@registry),
        is_pid(partition),
        do: :sys.get_state(partition)

    :ok
  end

  def new_client do
    pid = Client.start()
    Process.put(:clients, [pid | Process.get(:clients)])
    pid
  end

  def kill_client(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    end
  end

  defp ask(pid, tag, args \\ []) do
    ref = make_ref()
    send(pid, List.to_tuple([tag, self(), ref | args]))

    receive do
      {^ref, reply} -> reply
    after
      @wait -> :timeout
    end
  end

  def attach(client, key, cwd?, restart?) do
    extra = if cwd?, do: %{"cwd" => File.cwd!()}, else: %{}
    extra = if restart?, do: Map.put(extra, "restartIfNotRunning", true), else: extra
    note_pids()
    client |> ask(:attach, [input(key, extra)]) |> handed_followers(key) |> slim()
  end

  def attach_sized(client, key, {cols, rows}) do
    note_pids()
    ask(client, :attach, [input(key, %{"cols" => cols, "rows" => rows})])
  end

  # A client attaches again after it reconnected, as `attach/4` with a cwd and a restart;
  # a resumed attach restarts no shell.
  def reattach(client, key) do
    note_pids()
    input = input(key, %{"cwd" => File.cwd!(), "restartIfNotRunning" => true, "resume" => true})

    case client |> ask(:attach, [input]) |> handed_followers(key) do
      {:closed, _} = closed -> closed
      other -> slim(other)
    end
  end

  # Returns the terminal's size once it has heard of the detach.
  def detach({client, key}) do
    :ok = ask(client, :detach, [key])
    state = term_state(key)
    {:ok, {state.cols, state.rows}}
  end

  def stall(client), do: ask(client, :stall)

  def resume(client),
    do:
      (
        send(client, :resume)
        :ok
      )

  def watch(client), do: ask(client, :watch)
  def unwatch(client), do: ask(client, :unwatch)

  # A new process has reported to the hub by the time it answers, and the hub hands it
  # whoever followed the terminal before; the model holds them attached from here.
  defp handed_followers(result, key) do
    Hub.summaries()
    sync_terminal(key)
    result
  end

  # The shell of `key` prints a mark and ends, as a process attached to it hears.
  defp end_shell({thread_id, terminal_id} = key) do
    {:ok, _} = Terminal.attach(input(key), self())
    {:ok, nil} = Terminal.write(input(key, %{"data" => "mark\n" <> <<4>>}))
    wait_exit(key)
    Terminal.detach(thread_id, terminal_id, self())
    drain()
  end

  # The hub hears of a shell's end from its terminal and tells the terminals over the
  # limit to go, which they do before answering anyone else.
  defp settle_evictions(keys) do
    Enum.each(keys, &sync_terminal/1)
    Hub.summaries()
    Enum.each(keys, &sync_terminal/1)
    Hub.summaries()
  end

  defp sync_terminal(key) do
    if pid = live_pid(key), do: :sys.get_state(pid)
  catch
    :exit, _ -> :gone
  end

  defp live_pid(key) do
    case Registry.lookup(@registry, key) do
      [{pid, _}] -> if Process.alive?(pid), do: pid
      [] -> nil
    end
  end

  defp output_kept?({thread_id, terminal_id} = key) do
    live_pid(key) != nil or
      thread_id |> Terminal.saved_scrollback() |> List.keyfind!(terminal_id, 0) |> elem(1) =~
        "mark"
  end

  def restart_hub do
    HalC2.Prop.restart_service(Hub)
    # `summaries` runs after the hub asked every terminal to report again.
    Hub.summaries()
    :ok
  end

  # Waits until every attached, reading client has seen the model's output, then
  # compares what each rebuilt with the terminal's scrollback.
  def sync(entries) do
    Enum.find_value(entries, :ok, fn {client, key, tokens, exited?} ->
      conds = [{:tokens, tokens}] ++ if(exited?, do: [:exited], else: [])

      case ask(client, :await, [key, conds]) do
        :ready -> compare(client, key)
        :timeout -> {:error, {:timeout, client, key, tokens, ask(client, :get, [key])}}
      end
    end)
  end

  defp compare(client, key) do
    %{text: text, bad: bad} = ask(client, :get, [key])
    history = History.value(term_state(key).history)

    cond do
      bad != [] -> {:error, {:sequence_not_increasing, bad}}
      text != history -> {:error, {:client_differs, client, key, text, history}}
      true -> nil
    end
  end

  def check({terms, watchers, stalled, all_watchers, sizes}) do
    note_pids()
    live = for {key, _, _} <- terms, do: pid_of(key)
    for pid <- live, do: :sys.get_state(pid)

    expected = terms |> Enum.map(&elem(&1, 0)) |> Enum.sort()
    registry = for({key, _, _} <- registered(), do: key) |> Enum.sort()
    _ = {watchers, stalled}
    summaries = Hub.summaries()
    hub = for(s <- summaries, do: {s["threadId"], s["terminalId"]}) |> Enum.sort()
    hub_state = :sys.get_state(Hub)

    problems =
      [
        {registry != expected, {:registry, registry, expected}},
        {hub != expected, {:hub_lists, hub, expected}},
        {Enum.sort(Map.keys(hub_state.watchers)) != Enum.sort(all_watchers),
         {:hub_watchers, Map.keys(hub_state.watchers), all_watchers}},
        {map_size(hub_state.terminals) != length(expected), :hub_terminals}
      ] ++
        for(
          {key, status, attached} <- terms,
          do: terminal_problems(key, status, attached, summaries)
        ) ++
        for(pid <- watchers, do: watcher_problem(pid, terms)) ++
        for({key, size} <- sizes, do: size_problem(key, size)) ++
        os_problems(terms)

    case for({true, problem} <- problems, do: problem) |> List.flatten() do
      [] -> :ok
      found -> {:error, found}
    end
  end

  defp terminal_problems(key, status, attached, summaries) do
    state = term_state(key)
    summary = Enum.find(summaries, &({&1["threadId"], &1["terminalId"]} == key))
    want = Atom.to_string(status)

    [
      {state.status != want, {:status, key, state.status, want}},
      {Enum.sort(Map.keys(state.subscribers)) != Enum.sort(attached),
       {:subscribers, key, Map.keys(state.subscribers), attached}},
      {summary == nil or summary["status"] != want, {:hub_status, key, summary, want}},
      {state.output != [] and state.output_timer == nil, {:output_without_timer, key}}
    ]
  end

  defp size_problem(key, size) do
    state = term_state(key)
    {{state.cols, state.rows} != size, {:size, key, {state.cols, state.rows}, size}}
  end

  defp watcher_problem(pid, terms) do
    want = Map.new(terms, fn {key, status, _} -> {key, Atom.to_string(status)} end)
    got = ask(pid, :get_hub)
    {got != want, {:watcher_differs, pid, got, want}}
  end

  # A shell exists exactly while its terminal is running.
  defp os_problems(terms) do
    running =
      for {key, :running, _} <- terms, do: term_state(key).os_pid

    exited = for {key, :exited, _} <- terms, do: term_state(key).os_pid
    seen = MapSet.to_list(Process.get(:seen_pids))
    stale = Enum.reject(seen -- running, &gone?/1)
    dead = Enum.reject(running, &alive?/1)

    [
      {stale != [], {:os_process_left_over, stale}},
      {dead != [], {:os_process_missing, for(p <- dead, do: {p, File.read("/proc/#{p}/stat")})}},
      {Enum.any?(exited, &(&1 != nil)), {:exited_with_pid, exited}}
    ]
  end
end
