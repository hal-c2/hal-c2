defmodule HalC2.Orchestration.CommandScreen do
  @moduledoc """
  What a command's output looks like once a terminal has drawn it: a progress bar that
  redraws its line is there once, at its latest state. `render/1` applies the output's
  control codes and returns text whose only escape sequences are colours and styles
  (`\\e[0;…m`, reset at the end of each line), so a client that shows it reads nothing else.

  The thread keeps the output as it was printed; this runs when a client asks for it
  (`orchestration.getCommandOutput`).

  The MC does not know the size of the terminal the command thought it had. Lines do not
  wrap, and the cursor reaches the last 64 lines, as if they were the screen. A code
  it does not support changes nothing. Columns are counted as a terminal does: a wide
  character takes two, a combining mark none.
  """

  @rows 64
  # How far right of a line's text a cursor move goes: a terminal stops at its own width.
  @columns 512

  # One escape sequence. A string (a title, a link) ends at BEL or ST, or before the next
  # escape or line when it was left open, so that it hides no more than itself.
  @sequence ~r/\A\e(?:\[([0-?]*+)([ -\/][ -?]*+)?([@-~]?)|[\]PX^_][^\a\e\n]*+(?:\a|\e\\)?|([ -\/]*+[0-~]?))/
  # One the output ends before the end of.
  @unfinished ~r/\e(?:\[[0-?]*+(?:[ -\/][ -?]*+)?|[\]PX^_][^\a\e\n]*+\e?|[ -\/]*+)\z/
  @control ~r/[\x00-\x08\x0B-\x1F\x7F]|\xC2[\x80-\x9F]/

  @styles [:bold, :dim, :italic, :underline, :inverse, :strike, :fg, :bg]
  @on %{
    1 => {:bold, "1"},
    2 => {:dim, "2"},
    3 => {:italic, "3"},
    4 => {:underline, "4"},
    7 => {:inverse, "7"},
    9 => {:strike, "9"}
  }
  @off %{
    22 => [:bold, :dim],
    23 => [:italic],
    24 => [:underline],
    27 => [:inverse],
    29 => [:strike],
    39 => [:fg],
    49 => [:bg]
  }

  # `lines` holds the lines by number, a missing one being empty. A line is its runs
  # of `{pen, text}`, newest first, while it only grows, and its cells by column once
  # something in it was overwritten; either way with its width.
  defstruct lines: %{}, first: 0, top: 0, last: 0, row: 0, col: 0, pen: %{}, saved: nil

  @blank {[], 0}

  @doc "The text `output` leaves on a terminal, with its colours."
  @spec render(String.t()) :: String.t()
  def render(output) do
    if Regex.match?(@control, output),
      do: %__MODULE__{} |> feed(output) |> text(),
      else: output
  end

  @doc "How many bytes the escape sequence that `output` starts with takes."
  @spec sequence_size(binary) :: pos_integer
  def sequence_size("\e" <> _ = output) do
    [{0, size} | _] = Regex.run(@sequence, output, return: :index)
    size
  end

  @doc """
  How many bytes at the end of `output` start an escape sequence that is not all there: a
  command prints in pieces, and a piece can end anywhere.
  """
  @spec unfinished(binary) :: non_neg_integer
  def unfinished(output) do
    case Regex.run(@unfinished, output, return: :index) do
      [{_at, size}] -> size
      nil -> 0
    end
  end

  # --- reading ----------------------------------------------------------------------

  defp feed(screen, ""), do: screen
  defp feed(screen, "\n" <> rest), do: screen |> newline() |> feed(rest)
  defp feed(screen, "\r" <> rest), do: feed(%{screen | col: 0}, rest)
  defp feed(screen, "\b" <> rest), do: feed(%{screen | col: max(screen.col - 1, 0)}, rest)

  defp feed(screen, "\e" <> _ = output) do
    [sequence | parts] = Regex.run(@sequence, output)
    rest = binary_part(output, byte_size(sequence), byte_size(output) - byte_size(sequence))
    screen |> sequence(parts) |> feed(rest)
  end

  # A control character of two bytes (C1), which UTF-8 output has no use for.
  defp feed(screen, <<0xC2, c, rest::binary>>) when c in 0x80..0x9F, do: feed(screen, rest)

  defp feed(screen, output) do
    case printable(output, 0, true) do
      {0, _ascii?} ->
        <<_control, rest::binary>> = output
        feed(screen, rest)

      {size, ascii?} ->
        <<text::binary-size(^size), rest::binary>> = output
        screen |> write(text, ascii?) |> feed(rest)
    end
  end

  # The bytes up to the next control character, and whether they are all ASCII.
  defp printable(<<c, rest::binary>>, size, ascii?) when c in 0x20..0x7E or c == ?\t,
    do: printable(rest, size + 1, ascii?)

  defp printable(<<0xC2, c, _::binary>>, size, ascii?) when c in 0x80..0x9F, do: {size, ascii?}

  defp printable(<<c, rest::binary>>, size, _ascii?) when c >= 0x80,
    do: printable(rest, size + 1, false)

  defp printable(_rest, size, ascii?), do: {size, ascii?}

  defp newline(screen) do
    row = screen.row + 1
    last = max(screen.last, row)
    %{screen | row: row, col: 0, last: last, top: max(screen.top, last - @rows + 1)}
  end

  defp sequence(screen, [params, "", final]) do
    cond do
      byte_size(params) > 128 -> screen
      final == "m" and params =~ ~r/\A[\d;:]*\z/ -> %{screen | pen: style(screen.pen, params)}
      final != "m" and params =~ ~r/\A[\d;]*\z/ -> control(screen, final, numbers(params))
      true -> screen
    end
  end

  defp sequence(screen, ["", "", "", "7"]), do: %{screen | saved: {screen.row, screen.col}}
  defp sequence(screen, ["", "", "", "8"]), do: restore(screen)
  defp sequence(screen, ["", "", "", "M"]), do: move(screen, screen.row - 1, screen.col)
  defp sequence(screen, _parts), do: screen

  defp control(screen, "A", [n | _]), do: move(screen, screen.row - max(n, 1), screen.col)
  defp control(screen, "B", [n | _]), do: move(screen, screen.row + max(n, 1), screen.col)
  defp control(screen, "C", [n | _]), do: move(screen, screen.row, screen.col + max(n, 1))
  defp control(screen, "D", [n | _]), do: move(screen, screen.row, screen.col - max(n, 1))
  defp control(screen, "E", [n | _]), do: move(screen, screen.row + max(n, 1), 0)
  defp control(screen, "F", [n | _]), do: move(screen, screen.row - max(n, 1), 0)
  defp control(screen, "G", [n | _]), do: move(screen, screen.row, max(n, 1) - 1)

  defp control(screen, final, [row | rest]) when final in ["H", "f"],
    do: move(screen, screen.top + max(row, 1) - 1, max(List.first(rest, 1), 1) - 1)

  defp control(screen, "K", [mode | _]) when mode in 0..2,
    do: put_line(screen, erase(line(screen), screen.col, mode))

  defp control(screen, "J", [0 | _]) do
    screen = control(screen, "K", [0])
    %{drop_lines(screen, (screen.row + 1)..screen.last//1) | last: screen.row}
  end

  defp control(screen, "J", [1 | _]),
    do: screen |> drop_lines(screen.top..(screen.row - 1)//1) |> control("K", [1])

  defp control(screen, "J", [2 | _]) do
    top = screen.top
    %{drop_lines(screen, top..screen.last//1) | last: top, row: top, col: 0}
  end

  # The lines that scrolled off the screen go.
  defp control(screen, "J", [3 | _]),
    do: %{drop_lines(screen, screen.first..(screen.top - 1)//1) | first: screen.top}

  defp control(screen, "s", _), do: %{screen | saved: {screen.row, screen.col}}
  defp control(screen, "u", _), do: restore(screen)
  defp control(screen, _final, _params), do: screen

  defp restore(%{saved: {row, col}} = screen), do: move(screen, row, col)
  defp restore(screen), do: screen

  defp move(screen, row, col) do
    row = row |> max(screen.top) |> min(screen.last)
    {_, width} = Map.get(screen.lines, row, @blank)
    %{screen | row: row, col: col |> max(0) |> min(max(width, @columns))}
  end

  # --- lines --------------------------------------------------------------------------

  defp line(screen), do: Map.get(screen.lines, screen.row, @blank)
  defp put_line(screen, line), do: %{screen | lines: Map.put(screen.lines, screen.row, line)}
  defp drop_lines(screen, rows), do: %{screen | lines: Map.drop(screen.lines, Enum.to_list(rows))}

  defp write(screen, text, ascii?) do
    case line(screen) do
      {runs, width} when is_list(runs) and width == screen.col ->
        width = width + if(ascii?, do: byte_size(text), else: width(text))
        put_line(%{screen | col: width}, {[{screen.pen, text} | runs], width})

      line ->
        {cells, width} = cells(line)
        {cells, col} = overwrite(cells, screen.col, screen.pen, text)
        put_line(%{screen | col: col}, {cells, max(width, col)})
    end
  end

  # A line's cells by column: `{pen, character}`, and `:rest` for the second column of a
  # wide one. A column never written has none.
  defp cells({cells, width}) when is_map(cells), do: {cells, width}

  defp cells({runs, width}) do
    {cells, _col} =
      runs
      |> Enum.reverse()
      |> Enum.reduce({%{}, 0}, fn {pen, text}, {cells, col} ->
        overwrite(cells, col, pen, text)
      end)

    {cells, width}
  end

  defp overwrite(cells, col, pen, text) do
    case String.next_grapheme(text) do
      nil ->
        {cells, col}

      {char, rest} ->
        width = char_width(char)
        overwrite(put_cell(cells, col, width, pen, char), col + width, pen, rest)
    end
  end

  # A mark on its own, as after a colour code, joins the character before the cursor.
  defp put_cell(cells, col, 0, _pen, mark) do
    base = if cells[col - 1] == :rest, do: col - 2, else: col - 1

    case cells do
      %{^base => {pen, char}} -> %{cells | base => {pen, char <> mark}}
      _ -> cells
    end
  end

  defp put_cell(cells, col, width, pen, char) do
    cells = cells |> split(col) |> split(col + width) |> Map.put(col, {pen, char})
    if width == 2, do: Map.put(cells, col + 1, :rest), else: cells
  end

  # Overwriting half of a wide character leaves a space where its other half was.
  defp split(cells, col) do
    case cells do
      %{^col => :rest} ->
        {pen, _char} = cells[col - 1]
        Map.merge(cells, %{(col - 1) => {pen, " "}, col => {pen, " "}})

      _ ->
        cells
    end
  end

  # From the cursor to the line's end (0), from its start to the cursor (1), or all (2).
  # A terminal wraps a line longer than it is wide and erases only the cursor's part of
  # it, so going back stops at the widest terminal too.
  defp erase({_, width} = line, col, 0) when col >= width, do: line
  defp erase(_line, col, mode) when mode == 2 or (mode == 0 and col == 0), do: @blank

  defp erase(line, col, 0) do
    {cells, width} = cells(line)
    {cells |> split(col) |> Map.drop(Enum.to_list(col..(width - 1)//1)), col}
  end

  defp erase(line, col, 1) do
    {cells, width} = cells(line)

    {cells
     |> split(col + 1)
     |> Map.drop(Enum.to_list(max(col - @columns, 0)..min(col, width - 1)//1)), width}
  end

  defp width(text), do: width(String.next_grapheme(text), 0)
  defp width(nil, width), do: width

  defp width({char, rest}, width),
    do: width(String.next_grapheme(rest), width + char_width(char))

  defp char_width(<<c, _::binary>>) when c < 0x80, do: 1

  defp char_width(char) do
    cond do
      not String.valid?(char) -> 1
      char =~ ~r/\A[\p{M}\p{Cf}]/u -> 0
      :unicode_util.is_wide(String.to_charlist(char)) -> 2
      true -> 1
    end
  end

  # --- colours and styles ---------------------------------------------------------------

  defp numbers(params), do: params |> String.split(";") |> Enum.map(&number/1)
  defp number(""), do: 0
  defp number(digits), do: String.to_integer(digits)

  # Each parameter is a list: its own number, then those joined to it by colons.
  defp style(pen, params) do
    params
    |> String.split(";")
    |> Enum.map(fn param -> param |> String.split(":") |> Enum.map(&number/1) end)
    |> then(&styles(pen, &1))
  end

  defp styles(pen, []), do: pen

  # 58 colours the underline, which nothing draws: it is read whole and left out.
  defp styles(pen, [[code], [5], [n] | rest]) when code in [38, 48, 58],
    do: pen |> colour(code, [5, n]) |> styles(rest)

  defp styles(pen, [[code], [2], [r], [g], [b] | rest]) when code in [38, 48, 58],
    do: pen |> colour(code, [2, r, g, b]) |> styles(rest)

  defp styles(pen, [[code], [_, _ | _] = parts | rest]) when code in [38, 48, 58],
    do: styles(pen, [[code | parts] | rest])

  defp styles(pen, [[code] | _rest]) when code in [38, 48, 58], do: pen

  defp styles(pen, [[code, 5, n | _] | rest]) when code in [38, 48, 58],
    do: pen |> colour(code, [5, n]) |> styles(rest)

  # With colons a colour space may come before the three parts.
  defp styles(pen, [[code, 2, _space, r, g, b | _] | rest]) when code in [38, 48, 58],
    do: pen |> colour(code, [2, r, g, b]) |> styles(rest)

  defp styles(pen, [[code, 2, r, g, b] | rest]) when code in [38, 48, 58],
    do: pen |> colour(code, [2, r, g, b]) |> styles(rest)

  defp styles(pen, [[4, 0 | _] | rest]), do: pen |> Map.delete(:underline) |> styles(rest)
  defp styles(_pen, [[0 | _] | rest]), do: styles(%{}, rest)

  defp styles(pen, [[code | _] | rest]) do
    pen =
      case {@on, @off} do
        {%{^code => {style, on}}, _} -> Map.put(pen, style, on)
        {_, %{^code => styles}} -> Map.drop(pen, styles)
        _ when code in 30..37 or code in 90..97 -> Map.put(pen, :fg, "#{code}")
        _ when code in 40..47 or code in 100..107 -> Map.put(pen, :bg, "#{code}")
        _ -> pen
      end

    styles(pen, rest)
  end

  defp colour(pen, 58, _parts), do: pen

  defp colour(pen, code, parts) do
    if Enum.all?(parts, &(&1 <= 255)),
      do: Map.put(pen, if(code == 38, do: :fg, else: :bg), Enum.join([code | parts], ";")),
      else: pen
  end

  # --- the text -------------------------------------------------------------------------

  defp text(screen) do
    screen.first..screen.last
    |> Enum.map_intersperse("\n", fn row ->
      screen.lines |> Map.get(row, @blank) |> runs() |> draw(%{}, [])
    end)
    |> IO.iodata_to_binary()
  end

  defp runs({runs, _width}) when is_list(runs), do: Enum.reverse(runs)

  defp runs({cells, width}) do
    for col <- 0..(width - 1)//1, cell = Map.get(cells, col, {%{}, " "}), cell != :rest, do: cell
  end

  defp draw([], pen, drawn) when pen == %{}, do: Enum.reverse(drawn)
  defp draw([], _pen, drawn), do: Enum.reverse(["\e[0m" | drawn])
  defp draw([{pen, text} | runs], pen, drawn), do: draw(runs, pen, [text | drawn])

  defp draw([{pen, text} | runs], _was, drawn) do
    codes = for style <- @styles, code = pen[style], do: [";", code]
    draw(runs, pen, [["\e[0", codes, "m", text] | drawn])
  end
end
