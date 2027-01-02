defmodule HalC2.Terminal.History do
  @moduledoc """
  A terminal's scrollback: the last `max_lines` lines and `max_bytes` bytes of its
  output, replayed to a client that attaches.

  Output is stored without the escape sequences that only query the terminal (cursor
  position, device attributes, colour queries and the like, and their replies).
  Replaying a stored query makes the client's terminal answer it again, and the
  shell then echoes the answer as junk at the prompt.

  One scanner (`step/2`) says where a sequence starts and ends, for storing output and
  for cutting it. `pending` is its state after everything appended so far:

    * `:ground`: text, until an ESC.
    * `{:escape, held}` and `{:csi, held}`: a sequence that has not ended, held back.
      Its final byte ends it. A control character inside takes effect at once, as in a
      terminal, so it is stored in front of the sequence. CAN, SUB, another ESC or a
      character outside ASCII abandon it, and then nothing of it is stored.
    * `{:string, kind, head}`: an OSC, DCS, SOS, PM or APC (`kind` is the byte after its
      ESC) too short to say whether it is a query.
    * `{:kept, kind}` and `{:dropped, kind, query}`: the rest of such a string, stored as
      it comes or left out. ESC, CAN and SUB end any string, and BEL an OSC. The ESC is
      the first half of the terminator `ESC \\`, or starts the next sequence: either way
      the string is stored with a terminator of its own, so what follows cannot run into it.

  Output is UTF-8, where the C1 controls are ordinary characters: they start and end
  nothing.
  """

  @esc 0x1B
  @can 0x18
  @sub 0x1A
  # OSC, DCS, SOS, PM, APC.
  @strings [?], ?P, ?X, ?^, ?_]

  # How much of a string says whether it is a query (`query/2`), however it arrives.
  @head 32
  # A CSI or escape sequence is held up to this size, far over what any terminal takes;
  # one that reaches it is left out.
  @max_held 1_024
  @lines_window 64 * 1024

  # A chunk is text that starts in `:ground`, or `{state, text}` when it starts inside a
  # kept string.
  defstruct chunks: :queue.new(),
            bytes: 0,
            lines: 0,
            pending: :ground,
            max_lines: 5_000,
            max_bytes: 8 * 1024 * 1024

  @type t :: %__MODULE__{}

  @doc "An empty history; `opts` set its limits."
  def new(opts \\ []), do: struct!(__MODULE__, opts)

  @doc """
  The history a new shell starts with, from the saved `text` of one that is gone: the
  newest `max` bytes, with what that shell left on in the terminal switched off again,
  for the client's keys and mouse to reach the new one as ordinary input. A full-screen
  program it was still showing is left out, as when such a program ends.
  """
  def reopen(text, max) do
    history = new(max_bytes: max) |> append(leave_alternate_screen(text)) |> close()
    history = append(history, resets(value(history)))
    %{history | max_bytes: %__MODULE__{}.max_bytes}
  end

  @doc "Appends raw terminal output."
  # Before the scanner had states, `pending` was the text of the unfinished sequence.
  def append(%__MODULE__{pending: held} = history, data) when is_binary(held),
    do: append(%{history | pending: :ground}, held <> data)

  def append(%__MODULE__{} = history, data) do
    {text, pending} = scan(history.pending, data, [])

    chunk =
      case history.pending do
        {:kept, _} = inside -> {inside, text}
        _ -> text
      end

    push(%{history | pending: pending}, chunk, text)
  end

  @doc """
  Empties the history of a shell that goes on. The modes its programs set hold still, and
  stay, for the terminal of a client that attaches afterwards to be in them too. Reads the
  whole history once.
  """
  def clear(%__MODULE__{} = history) do
    modes =
      for {_position, set, _reset} <- left_on(value(history)), into: "", do: set

    # What has begun and not ended is completed by the output that comes next.
    pending = without_opener(history.pending)

    push(%{history | chunks: :queue.new(), bytes: 0, lines: 0, pending: pending}, modes, modes)
  end

  @doc "The history as one string, without a sequence that has not ended."
  def value(%__MODULE__{chunks: chunks}),
    do: chunks |> :queue.to_list() |> Enum.map(&text/1) |> IO.iodata_to_binary()

  @doc """
  What a client that attaches now is sent: the newest `limit` bytes (all of it for nil),
  from a point outside any sequence, and the start of a sequence that has not ended,
  which the output sent after this completes, whole even over the limit. Costs what it
  returns, and the chunk of output the limit falls in.
  """
  def replay(history, limit \\ nil)

  def replay(history, nil), do: value(history) <> held(history.pending)

  def replay(history, limit) do
    tail = tail(history, limit - byte_size(held(history.pending)))
    value(tail) <> held(tail.pending)
  end

  defp tail(%{bytes: bytes} = history, max) when bytes <= max, do: history

  defp tail(history, max) do
    {chunks, bytes} = newest(history.chunks, max, :queue.new(), 0)
    drop(%{history | chunks: chunks, bytes: bytes}, bytes - max)
  end

  # The newest chunks, up to the one that reaches `max` bytes.
  defp newest(_chunks, max, taken, bytes) when bytes >= max, do: {taken, bytes}

  defp newest(chunks, max, taken, bytes) do
    {{:value, chunk}, chunks} = :queue.out_r(chunks)
    newest(chunks, max, :queue.in_r(chunk, taken), bytes + byte_size(text(chunk)))
  end

  defp text({_state, text}), do: text
  defp text(text), do: text

  # --- limits ---------------------------------------------------------------------

  defp push(history, _chunk, ""), do: history

  # Text with more lines than are kept replaces everything before it, and costs what is
  # kept of it: a command can print far more than that at once.
  defp push(history, chunk, text) do
    case last_lines(text, history.max_lines, @lines_window) do
      nil ->
        add(history, chunk, text)

      cut ->
        history = %{history | chunks: :queue.new(), bytes: 0, lines: 0}

        case boundary(state(chunk), text, 0, cut) do
          at when at in [nil, byte_size(text)] ->
            %{history | pending: without_opener(history.pending)}

          at ->
            kept = binary_part(text, at, byte_size(text) - at)
            add(history, kept, kept)
        end
    end
  end

  # Where the last `max` lines of `text` start, a trailing partial one counted, or nil when
  # it has no more than that. Looks from the end, in a window twice as large each time.
  defp last_lines(text, max, window) do
    size = byte_size(text)
    window = min(window, size)
    newlines = :binary.matches(text, "\n", scope: {size - window, window})
    # The newline before those lines, counted from the end.
    nth = if :binary.last(text) == ?\n, do: max + 1, else: max
    extra = length(newlines) - nth

    cond do
      extra >= 0 -> elem(Enum.at(newlines, extra), 0) + 1
      window == size -> nil
      true -> last_lines(text, max, window * 2)
    end
  end

  defp add(history, chunk, text) do
    history = %{
      history
      | chunks: :queue.in(chunk, history.chunks),
        bytes: history.bytes + byte_size(text),
        lines: history.lines + count_newlines(text)
    }

    history = trim_lines(history)

    if history.bytes > history.max_bytes,
      do: drop(history, history.bytes - history.max_bytes),
      else: history
  end

  # A trailing partial line counts as a line.
  defp excess_lines(history) do
    partial =
      case :queue.peek_r(history.chunks) do
        {:value, last} -> if :binary.last(text(last)) == ?\n, do: 0, else: 1
        :empty -> 0
      end

    history.lines + partial - history.max_lines
  end

  defp trim_lines(history) do
    case excess_lines(history) do
      excess when excess > 0 ->
        {:value, first} = :queue.peek(history.chunks)
        first = text(first)

        case nth_newline_end(first, excess, 0) do
          nil -> history |> drop(byte_size(first)) |> trim_lines()
          cut -> drop(history, cut)
        end

      _ ->
        history
    end
  end

  # Drops at least the oldest `cut` bytes, up to where a character starts outside any
  # sequence. Reads no more than it drops, and the sequence the cut falls in.
  defp drop(history, cut) do
    case :queue.out(history.chunks) do
      {:empty, _} ->
        %{history | pending: without_opener(history.pending)}

      {{:value, chunk}, rest} ->
        text = text(chunk)
        size = byte_size(text)
        at = if cut > size, do: nil, else: boundary(state(chunk), text, 0, cut)

        cond do
          at == 0 ->
            history

          at == nil or at == size ->
            %{history | chunks: rest} |> dropped(text) |> drop(max(cut - size, 0))

          true ->
            kept = binary_part(text, at, size - at)
            dropped(%{history | chunks: :queue.in_r(kept, rest)}, binary_part(text, 0, at))
        end
    end
  end

  defp dropped(history, text),
    do: %{
      history
      | bytes: history.bytes - byte_size(text),
        lines: history.lines - count_newlines(text)
    }

  defp state({state, _text}), do: state
  defp state(_text), do: :ground

  # The first place from `cut` on where a character starts outside any sequence, or nil
  # when `text` ends inside one. `at` is how far `state` has read.
  defp boundary(:ground, text, at, cut) do
    escape =
      if at < cut, do: :binary.match(text, <<@esc>>, scope: {at, cut - at}), else: :nomatch

    case escape do
      :nomatch -> char_boundary(text, max(at, cut))
      {pos, 1} -> boundary({:escape, <<@esc>>}, text, pos + 1, cut)
    end
  end

  defp boundary(_state, text, at, _cut) when at == byte_size(text), do: nil

  defp boundary(state, text, at, cut) do
    {_out, state, rest} = step(state, binary_part(text, at, byte_size(text) - at))
    boundary(state, text, byte_size(text) - byte_size(rest), cut)
  end

  defp char_boundary(binary, offset) when offset >= byte_size(binary), do: byte_size(binary)

  defp char_boundary(binary, offset) do
    case :binary.at(binary, offset) do
      byte when byte in 0x80..0xBF -> char_boundary(binary, offset + 1)
      _ -> offset
    end
  end

  # A kept string whose start was dropped: the rest of it is no text, and no longer a
  # whole command either.
  defp without_opener({:kept, ?]}), do: {:dropped, ?], "9999;"}
  defp without_opener({:kept, _kind}), do: {:dropped, ?X, ""}
  defp without_opener(pending), do: pending

  defp count_newlines(text), do: length(:binary.matches(text, "\n"))

  defp nth_newline_end(_text, 0, from), do: from

  defp nth_newline_end(text, n, from) do
    case :binary.match(text, "\n", scope: {from, byte_size(text) - from}) do
      {pos, 1} -> nth_newline_end(text, n - 1, pos + 1)
      :nomatch -> nil
    end
  end

  # --- scanner --------------------------------------------------------------------

  defp scan(state, "", acc), do: {IO.iodata_to_binary(acc), state}

  defp scan(state, input, acc) do
    {out, state, rest} = step(state, input)
    scan(state, rest, [acc | out])
  end

  # One move of the scanner over non-empty input: what to store of what it read, the
  # state it is in then, and the input it has not read.
  defp step(:ground, input) do
    case :binary.match(input, <<@esc>>) do
      :nomatch ->
        {input, :ground, ""}

      {pos, 1} ->
        <<text::binary-size(^pos), @esc, rest::binary>> = input
        {text, {:escape, <<@esc>>}, rest}
    end
  end

  defp step({:escape, <<@esc>>}, <<?[, rest::binary>>), do: {"", {:csi, <<@esc, ?[>>}, rest}

  defp step({:escape, <<@esc>>}, <<kind, rest::binary>>) when kind in @strings,
    do: {"", {:string, kind, ""}, rest}

  # DECID, a query, and the second half of a terminator (see `:kept`).
  defp step({:escape, <<@esc>>}, <<final, rest::binary>>) when final in [?Z, ?\\],
    do: {"", :ground, rest}

  defp step({:escape, held}, input) do
    {held, rest} = hold(held, input, 0x20..0x2F)

    case rest do
      <<final, rest::binary>> when final in 0x30..0x7E -> finish(held, final, false, rest)
      _ -> interrupt({:escape, held}, rest)
    end
  end

  defp step({:csi, held}, input) do
    {held, rest} = hold(held, input, 0x20..0x3F)

    case rest do
      <<final, rest::binary>> when final in 0x40..0x7E ->
        <<@esc, ?[, body::binary>> = held
        finish(held, final, csi_query?(body, final), rest)

      _ ->
        interrupt({:csi, held}, rest)
    end
  end

  defp step({:string, kind, head}, input) do
    {payload, ender, rest} = payload(kind, input)
    head = head <> payload

    cond do
      ender == nil and byte_size(head) < @head -> {"", {:string, kind, head}, rest}
      query = query(kind, head) -> string({:dropped, kind, query}, "", ender, rest)
      true -> string({:kept, kind}, [@esc, kind, head], ender, rest)
    end
  end

  defp step({:kept, kind} = state, input) do
    {payload, ender, rest} = payload(kind, input)
    string(state, payload, ender, rest)
  end

  defp step({:dropped, kind, _query} = state, input) do
    {_payload, ender, rest} = payload(kind, input)
    string(state, "", ender, rest)
  end

  # After a string's `payload`, of which `out` is stored, and what ended it.
  defp string(state, out, nil, rest), do: {out, state, rest}

  defp string({:kept, _}, out, @esc, rest),
    do: {[out, @esc, ?\\], {:escape, <<@esc>>}, rest}

  defp string({:kept, _}, out, ender, rest), do: {[out, ender], :ground, rest}
  defp string(_dropped, out, @esc, rest), do: {out, {:escape, <<@esc>>}, rest}
  defp string(_dropped, out, _ender, rest), do: {out, :ground, rest}

  # Moves the bytes of `range` at the start of the input to what is held.
  defp hold(held, input, range) do
    n = leading(input, range, 0)
    <<more::binary-size(^n), rest::binary>> = input
    held = held <> more
    {binary_part(held, 0, min(byte_size(held), @max_held)), rest}
  end

  defp leading(<<byte, rest::binary>>, first..last//1 = range, n) when byte in first..last//1,
    do: leading(rest, range, n + 1)

  defp leading(_input, _range, n), do: n

  defp finish(held, final, query?, rest) do
    if query? or byte_size(held) == @max_held,
      do: {"", :ground, rest},
      else: {[held, final], :ground, rest}
  end

  # What comes inside an escape or CSI sequence and is no part of it.
  defp interrupt(state, ""), do: {"", state, ""}
  defp interrupt(_state, <<@esc, rest::binary>>), do: {"", {:escape, <<@esc>>}, rest}
  defp interrupt(_state, <<c, rest::binary>>) when c in [@can, @sub], do: {"", :ground, rest}
  defp interrupt(state, <<c, rest::binary>>) when c < 0x20, do: {<<c>>, state, rest}
  defp interrupt(state, <<0x7F, rest::binary>>), do: {"", state, rest}
  defp interrupt(_state, input), do: {"", :ground, input}

  # The string's payload up to what ends it, that byte (nil for none), and the rest.
  defp payload(kind, input) do
    enders = if kind == ?], do: ["\e", <<@can>>, <<@sub>>, "\a"], else: ["\e", <<@can>>, <<@sub>>]

    case :binary.match(input, enders) do
      :nomatch ->
        {printable(kind, input), nil, ""}

      {pos, 1} ->
        <<payload::binary-size(^pos), ender, rest::binary>> = input
        {printable(kind, payload), ender, rest}
    end
  end

  # Only an OSC carries text. In the others terminals disagree on what is not ASCII:
  # libghostty takes some of its bytes for C1 controls, which end the string.
  defp printable(?], payload), do: payload
  defp printable(_kind, payload), do: for(<<c <- payload>>, c < 0x80, into: "", do: <<c>>)

  # The start of an unfinished sequence, for output sent later to complete.
  defp held(:ground), do: ""
  defp held({:kept, _kind}), do: ""
  defp held({state, held}) when state in [:escape, :csi], do: held

  defp held({state, kind, head}) when state in [:string, :dropped],
    do: <<@esc, kind, head::binary>>

  defp held(held) when is_binary(held), do: held

  # The start of `head` that makes the string a query, or a reply to one; nil when it
  # is neither.
  defp query(kind, head) do
    with asks when asks != nil <- asks(kind),
         [query | _] <- Regex.run(asks, binary_part(head, 0, min(byte_size(head), @head))),
         do: query
  end

  # Colours (10-19 and 4) and the clipboard (52).
  defp asks(?]), do: ~r/^(1\d;(\?|rgb:)|(4;\d+|52;\w*);\?)/
  # DECRQSS and XTGETTCAP.
  defp asks(?P), do: ~r/^[01]?[$+][qr]/
  defp asks(_kind), do: nil

  # DSR and CPR; `>n` (switches a key modifier option off) stays.
  defp csi_query?(body, ?n), do: not String.starts_with?(body, ">")
  defp csi_query?(body, ?R), do: body =~ ~r/^[0-9;?]*$/
  # Primary, secondary and tertiary device attributes.
  defp csi_query?(body, ?c), do: body =~ ~r/^[>=0-9;?]*$/
  # DECRQM queries ($p) and DECRPM replies ($y); DECSTR (!p) and DECSCL ("p) stay.
  defp csi_query?(body, final) when final in [?p, ?y], do: body =~ ~r/^[0-9;?]*\$$/
  # XTVERSION (>q); DECSCUSR (space q) stays.
  defp csi_query?(body, ?q), do: body =~ ~r/^>[0-9;]*$/
  # Kitty keyboard queries (?u); restore-cursor (bare u) stays.
  defp csi_query?(body, ?u), do: String.starts_with?(body, "?")
  # The window's state, position and size, and its title; what changes them stays.
  defp csi_query?(body, ?t), do: body =~ ~r/^(1[13-689]|2[01])(;|$)/
  defp csi_query?(_body, _final), do: false

  # --- what a shell that is gone left on -------------------------------------------

  # What never ended would take in what comes after it.
  defp close(%{pending: {:kept, _}} = history), do: append(history, "\e\\")
  defp close(history), do: %{history | pending: :ground}

  @alternate_screen ~w(47 1047 1049)

  # Up to where the program still on the alternate screen switched to it: the shell's
  # own screen, its cursor where it was.
  defp leave_alternate_screen(text) do
    entered =
      ~r/\ec|\e\[\?([0-9;]*)([hl])/
      |> Regex.scan(text, return: :index)
      |> Enum.reduce(nil, fn
        [_ris], _entered ->
          nil

        [{at, _}, params, {final, 1}], entered ->
          cond do
            not alternate_screen?(part(text, params)) -> entered
            :binary.at(text, final) == ?l -> nil
            true -> entered || at
          end
      end)

    if entered, do: binary_part(text, 0, entered), else: text
  end

  defp part(text, {at, size}), do: binary_part(text, at, size)

  defp alternate_screen?(params),
    do: params |> String.split(";") |> Enum.any?(&(&1 in @alternate_screen))

  # What switches off each thing `text` switched on and left on, and nothing else.
  defp resets(text), do: for({_position, _set, reset} <- left_on(text), into: "", do: reset)

  # Each thing `text` switched on and left on: where it did, what sets it and what
  # switches it off, in the order they were set.
  defp left_on(text) do
    ~r/\e\[([<=>?]?)([0-9;:]*)( ?[hlmnqru])|\e([=>c]|\([0-~])|\e\]8;[^;\a\e]*;([^\a\e]?)|[\x0E\x0F]/
    |> Regex.scan(text)
    |> Enum.reduce(%{pushed: 0, position: 0}, &left_on/2)
    |> Map.drop([:pushed, :position])
    |> Map.values()
    |> Enum.sort()
    |> Enum.map(fn {position, sets, reset} ->
      {position, sets |> List.wrap() |> Enum.reverse() |> Enum.join(), reset}
    end)
  end

  # Application cursor keys, reverse video and wrap, the mouse and focus, application
  # keypad, margins, bracketed paste, synchronized output, colour and size reports.
  @modes ~w(1 5 9 45 66 69 1000 1001 1002 1003 1004 1005 1006 1015 1016 2004 2026 2031 2048)
  # Wrapping and the cursor are on unless switched off.
  @default_modes ~w(7 25)
  # Where the cursor's rows count from, and how wide a character is. A new shell is not
  # told of these: switching the first off moves its cursor.
  @drawing_modes ~w(6 2027)

  # The most keyboard flags pushed at once, over what any terminal keeps, and the most
  # sequences that together make a style.
  @most_pushed 16
  @most_layers 32

  defp left_on([_, "?", params, final], on) when final in ["h", "l"] do
    params
    |> String.split(";")
    |> Enum.reduce(on, fn
      mode, on when mode in @modes ->
        mark(on, mode, final == "h", "\e[?#{mode}h", "\e[?#{mode}l")

      mode, on when mode in @default_modes ->
        mark(on, mode, final == "l", "\e[?#{mode}l", "\e[?#{mode}h")

      mode, on when mode in @drawing_modes ->
        mark(on, mode, final == "h", "\e[?#{mode}h", "")

      mode, on when mode in @alternate_screen ->
        mark(on, :alternate_screen, final == "h", "\e[?#{mode}h", "\e[?#{mode}l")

      _mode, on ->
        on
    end)
  end

  # Insert mode.
  defp left_on([set, "", "4", final], on) when final in ["h", "l"],
    do: mark(on, :insert, final == "h", set, "\e[4l")

  # Colours and styles, the cursor's shape, and the lines that scroll.
  defp left_on([_, "", params, "m"], on) when params in ["", "0"], do: Map.delete(on, :style)

  defp left_on([set, "", params, "m"], on),
    do: layer(on, :style, String.starts_with?(params, ["0;", ";"]), set, "\e[0m")

  defp left_on([set, "", n, " q"], on),
    do: mark(on, :shape, n not in ["", "0"], set, "\e[0 q")

  defp left_on([set, "", params, "r"], on),
    do: mark(on, :region, params != "", set, "\e7\e[r\e8")

  # modifyOtherKeys, and Kitty's keyboard flags: pushed, popped or set.
  defp left_on([set, ">", params, "m"], on),
    do: mark(on, :modifiers, params not in ["", "4", "4;", "4;0"], set, "\e[>4m")

  defp left_on([_, ">", _params, "n"], on), do: Map.delete(on, :modifiers)

  defp left_on([set, ">", _flags, "u"], on) do
    on = if on.pushed < @most_pushed, do: %{on | pushed: on.pushed + 1}, else: pop(on, on.pushed)
    on |> Map.delete({:flags, on.pushed}) |> mark({:pushed, on.pushed}, true, set, "\e[<1u")
  end

  defp left_on([_, "<", count, "u"], on) do
    count = if count =~ ~r/^\d+$/, do: String.to_integer(count), else: 1
    pushed = max(on.pushed - max(count, 1), 0)
    %{Enum.reduce(on.pushed..(pushed + 1)//-1, on, &pop(&2, &1)) | pushed: pushed}
  end

  # Set in place of the flags that hold, or with those (`;2`) or without them (`;3`).
  defp left_on([set, "=", flags, "u"], on) do
    if flags =~ ~r/^0*(;|$)/,
      do: Map.delete(on, {:flags, on.pushed}),
      else: layer(on, {:flags, on.pushed}, not (flags =~ ~r/;[23]$/), set, "\e[=0u")
  end

  # RIS; the application keypad; line-drawing characters.
  defp left_on([_, "", "", "", "c"], _on), do: %{pushed: 0, position: 0}

  defp left_on([set, "", "", "", "(" <> characters], on),
    do: mark(on, :charset, characters != "B", set, "\e(B")

  defp left_on([set, "", "", "", key], on), do: mark(on, :keypad, key == "=", set, "\e>")
  # A link, which is text: it goes with the rest of it.
  defp left_on([_, "", "", "", "", url], on), do: mark(on, :link, url != "", "", "\e]8;;\e\\")
  defp left_on(["\x0E" = set], on), do: mark(on, :shift, true, set, "\x0F")
  defp left_on(["\x0F"], on), do: Map.delete(on, :shift)
  defp left_on(_sequence, on), do: on

  defp pop(on, level), do: Map.drop(on, [{:pushed, level}, {:flags, level}])

  defp mark(on, what, false, _set, _reset), do: Map.delete(on, what)

  defp mark(%{position: position} = on, what, true, set, reset),
    do: on |> Map.put(what, {position, set, reset}) |> Map.put(:position, position + 1)

  # A sequence that adds to those before it, unless it starts over (`fresh?`). One said
  # again changes nothing the last time does not.
  defp layer(on, what, fresh?, set, reset) do
    before =
      case on do
        %{^what => {_position, sets, _reset}} when not fresh? -> List.delete(sets, set)
        _ -> []
      end

    mark(on, what, true, Enum.take([set | before], @most_layers), reset)
  end

  # --- characters -----------------------------------------------------------------

  @doc """
  Splits PTY bytes into complete UTF-8 text and an incomplete trailing character
  to prepend to the next read. Invalid bytes become U+FFFD.
  """
  def utf8(carry, data) do
    bin = carry <> data
    keep = incomplete_tail(bin)
    text = binary_part(bin, 0, byte_size(bin) - keep)
    {String.replace_invalid(text), binary_part(bin, byte_size(bin) - keep, keep)}
  end

  # Bytes at the end that start a multi-byte character not yet complete.
  defp incomplete_tail(bin) do
    size = byte_size(bin)

    Enum.find_value(1..min(3, size)//1, 0, fn back ->
      byte = :binary.at(bin, size - back)

      cond do
        byte in 0x80..0xBF -> nil
        byte in 0xC0..0xDF -> if back < 2, do: back, else: 0
        byte in 0xE0..0xEF -> if back < 3, do: back, else: 0
        byte in 0xF0..0xF7 -> if back < 4, do: back, else: 0
        true -> 0
      end
    end)
  end
end
