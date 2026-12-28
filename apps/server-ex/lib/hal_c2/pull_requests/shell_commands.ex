defmodule HalC2.PullRequests.ShellCommands do
  @moduledoc """
  The commands a shell script runs, told from the text it carries: a command named in a
  quoted string, a comment or a heredoc's body is not one. It reads what an agent wrote,
  so it never fails; a script it reads wrong gives other commands, never an error.
  """

  # Words a command may follow: the shell's own, and programs that run the one after them.
  @prefixes ~w(! { if elif then else while until do time env nohup command exec timeout nice)
  @shells ~w(sh bash zsh dash ksh)

  @empty %{commands: [], words: [], word: nil, redirect: false, heredocs: []}

  @doc """
  The commands `script` runs, in the order it starts them, each as its words with their
  quotes read. Assignments, redirections and prefixes such as `env` or `timeout 60` are
  left out, `bash -lc '...'` is the commands of its script, and `$(...)` those inside it.
  A heredoc's body is given as the words `["<<", body]`.
  """
  @spec parse(String.t()) :: [[String.t()]]
  def parse(script) do
    {commands, _rest} = read(script, nil, @empty)
    Enum.reverse(commands)
  end

  # Reads up to the `)` that closes a substitution when `close` is one, or to the end.
  # Gives the commands read by then, the latest first.
  defp read("", _close, s), do: {end_command(s).commands, ""}
  defp read(")" <> rest, ")", s), do: {end_command(s).commands, rest}
  defp read("\\\n" <> rest, close, s), do: read(rest, close, s)
  defp read(<<"\\", c, rest::binary>>, close, s), do: read(rest, close, put(s, <<c>>))

  defp read("'" <> rest, close, s) do
    {text, rest} = up_to(rest, "'")
    read(rest, close, put(s, text))
  end

  defp read("\"" <> rest, close, s) do
    {s, rest} = quoted(rest, put(s, ""))
    read(rest, close, s)
  end

  defp read("$(" <> rest, close, s) do
    {s, rest} = substitution(rest, s)
    read(rest, close, s)
  end

  defp read("`" <> rest, close, s) do
    {s, rest} = backticks(rest, s, "")
    read(rest, close, s)
  end

  defp read("#" <> rest, close, %{word: nil} = s) do
    {comment, _next} = up_to(rest, "\n")
    read(binary_slice(rest, byte_size(comment)..-1//1), close, s)
  end

  defp read("<<<" <> rest, close, s), do: read(rest, close, redirect(s))
  defp read("<<-" <> rest, close, s), do: heredoc(rest, close, s, true)
  defp read("<<" <> rest, close, s), do: heredoc(rest, close, s, false)

  for operator <- ~w(&>> &> >& <& >> >| <> > <) do
    defp read(unquote(operator) <> rest, close, s), do: read(rest, close, redirect(s))
  end

  defp read("\n" <> rest, close, s) do
    {bodies, rest} = Enum.map_reduce(Enum.reverse(s.heredocs), rest, &body/2)
    read(rest, close, s |> end_command() |> nest(bodies) |> Map.put(:heredocs, []))
  end

  defp read("(" <> rest, close, s) do
    {s, rest} = s |> end_command() |> inside(rest)
    read(rest, close, s)
  end

  defp read(<<c, rest::binary>>, close, s) when c in ~c";&|)",
    do: read(rest, close, end_command(s))

  defp read(<<c, rest::binary>>, close, s) when c in ~c" \t\r",
    do: read(rest, close, end_word(s))

  defp read(<<c, rest::binary>>, close, s), do: read(rest, close, put(s, <<c>>))

  # The rest of a double-quoted string, whose substitutions run.
  defp quoted("", s), do: {s, ""}
  defp quoted("\"" <> rest, s), do: {s, rest}
  defp quoted("\\\n" <> rest, s), do: quoted(rest, s)
  defp quoted(<<"\\", c, rest::binary>>, s) when c in ~c"\"\\$`", do: quoted(rest, put(s, <<c>>))

  defp quoted("$(" <> rest, s) do
    {s, rest} = substitution(rest, s)
    quoted(rest, s)
  end

  defp quoted("`" <> rest, s) do
    {s, rest} = backticks(rest, s, "")
    quoted(rest, s)
  end

  defp quoted(<<c, rest::binary>>, s), do: quoted(rest, put(s, <<c>>))

  # What a substitution prints is not known: its place in the word stays as `$()`.
  defp substitution(rest, s) do
    {s, rest} = inside(s, rest)
    {put(s, "$()"), rest}
  end

  # Reads up to the closing `)`. The commands there are added to those before it: a copy
  # of them at each level would take time by the square of the depth.
  defp inside(s, rest) do
    {commands, rest} = read(rest, ")", %{@empty | commands: s.commands})
    {%{s | commands: commands}, rest}
  end

  defp backticks(<<"\\", c, rest::binary>>, s, script) when c in ~c"\\$`",
    do: backticks(rest, s, script <> <<c>>)

  defp backticks(<<c, rest::binary>>, s, script) when c != ?`,
    do: backticks(rest, s, script <> <<c>>)

  defp backticks(rest, s, script),
    do: {s |> nest(parse(script)) |> put("$()"), String.replace_prefix(rest, "`", "")}

  # A heredoc's body starts on the next line, after the rest of this one.
  defp heredoc(rest, close, s, tabs?) do
    [all | names] = Regex.run(~r/\A[ \t]*(?:'([^'\n]*)'|"([^"\n]*)"|\\?([^\s;&|<>()'"]*))/, rest)
    s = end_word(s)
    rest = binary_part(rest, byte_size(all), byte_size(rest) - byte_size(all))
    read(rest, close, %{s | heredocs: [{List.last(names) || "", tabs?} | s.heredocs]})
  end

  defp body({name, tabs?}, text) do
    tabs = if tabs?, do: "\\t*", else: ""

    # Not `Regex.split/3`, which looks for every match in the rest of the script.
    case Regex.run(~r/^#{tabs}#{Regex.escape(name)}(?:\n|\z)/m, text, return: :index) do
      [{at, size}] ->
        {["<<", binary_part(text, 0, at)], binary_slice(text, (at + size)..-1//1)}

      nil ->
        {["<<", text], ""}
    end
  end

  defp up_to(text, mark) do
    case String.split(text, mark, parts: 2) do
      [before, rest] -> {before, rest}
      [before] -> {before, ""}
    end
  end

  defp put(s, text), do: %{s | word: (s.word || "") <> text}
  defp nest(s, commands), do: %{s | commands: Enum.reverse(commands, s.commands)}

  defp end_word(%{word: nil} = s), do: s
  defp end_word(%{redirect: true} = s), do: %{s | word: nil, redirect: false}
  defp end_word(s), do: %{s | word: nil, words: [s.word | s.words]}

  # `2>&1`: the digits before are a file descriptor, and the word after is where to.
  defp redirect(s) do
    s = if s.word && s.word =~ ~r/\A\d+\z/, do: %{s | word: nil}, else: end_word(s)
    %{s | redirect: true}
  end

  defp end_command(s) do
    words = end_word(s).words |> Enum.reverse() |> strip()
    nest(%{s | words: [], word: nil, redirect: false}, unwrap(words))
  end

  defp strip([word | rest] = words) do
    cond do
      word in @prefixes -> rest |> strip_arguments() |> strip()
      word =~ ~r/\A\w+\+?=/ -> strip(rest)
      true -> words
    end
  end

  defp strip([]), do: []

  # A prefix's own: `env -u NAME`, `timeout -k 5 60`, `nice -n 10`.
  defp strip_arguments(["-u", _name | rest]), do: strip_arguments(rest)

  defp strip_arguments([word | rest] = words),
    do: if(word =~ ~r/\A(?:-.*|[\d.]+[smhd]?)\z/s, do: strip_arguments(rest), else: words)

  defp strip_arguments([]), do: []

  defp unwrap([]), do: []

  defp unwrap([program | arguments] = words) do
    with true <- Path.basename(program) in @shells,
         {_flags, [flag, script | _]} <-
           Enum.split_while(arguments, &(&1 =~ ~r/\A-/ and not (&1 =~ ~r/\A-[a-z]*c\z/))),
         true <- flag =~ ~r/\A-[a-z]*c\z/ do
      parse(script)
    else
      _ -> [words]
    end
  end
end
