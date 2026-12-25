defmodule HalC2.Codex.Toml do
  @moduledoc """
  Reads the TOML Codex's configuration is written in, and writes its values back as `-c`
  overrides take them (`HalC2.Codex.LaunchArgs`).

  Tables are maps and arrays lists. Dates, times, `inf` and `nan`, which JSON and Elixir
  have no value for, are `{:raw, text}`. It is more lenient than Codex about a table that is
  opened twice, but a key set twice is an error, as there.
  """

  @type value ::
          String.t()
          | integer
          | float
          | boolean
          | [value]
          | %{String.t() => value}
          | {:raw, String.t()}

  @integer ~r/\A[+-]?(0|[1-9](_?\d)*)\z/
  @based ~r/\A0(x[0-9a-fA-F](_?[0-9a-fA-F])*|o[0-7](_?[0-7])*|b[01](_?[01])*)\z/
  @float ~r/\A[+-]?(0|[1-9](_?\d)*)(\.\d(_?\d)*)?([eE][+-]?\d(_?\d)*)?\z/
  @special ~r/\A[+-]?(inf|nan)\z/
  @datetime ~r/\A(\d{4}-\d\d-\d\d([Tt ]\d\d:\d\d(:\d\d(\.\d+)?)?([Zz]|[+-]\d\d:\d\d)?)?|\d\d:\d\d(:\d\d(\.\d+)?)?)\z/
  @bases %{"0x" => 16, "0o" => 8, "0b" => 2}

  @doc "The table a TOML document holds, or the line it cannot be read at."
  @spec decode(String.t()) :: {:ok, %{String.t() => value}} | {:error, {:line, pos_integer}}
  def decode(text),
    do: text |> String.replace_prefix("\uFEFF", "") |> String.replace("\r\n", "\n") |> decoded()

  defp decoded(text) do
    if String.valid?(text), do: document(text, [], %{}), else: throw({:toml, text})
  catch
    {:toml, rest} -> {:error, {:line, line(text, rest)}}
  else
    table -> {:ok, table}
  end

  @doc "The one value `text` holds, as Codex reads the right side of a `-c key=value`."
  @spec value(String.t()) :: {:ok, value} | :error
  def value(text) do
    if not String.valid?(text), do: throw({:toml, text})
    {value, rest} = text |> blank() |> read_value()
    if skip(rest) == "", do: {:ok, value}, else: :error
  catch
    {:toml, _rest} -> :error
  end

  @doc "`value` on one line, in the TOML `value/1` reads back as the same."
  @spec encode(value) :: String.t()
  def encode({:raw, text}), do: text
  def encode(text) when is_binary(text), do: quoted(text)
  def encode(list) when is_list(list), do: "[" <> Enum.map_join(list, ", ", &encode/1) <> "]"

  def encode(%{} = table) do
    entries =
      table |> Enum.sort() |> Enum.map_join(", ", fn {k, v} -> "#{key(k)}=#{encode(v)}" end)

    "{#{entries}}"
  end

  def encode(scalar), do: to_string(scalar)

  @doc "`value` as JSON has it, with the text of what JSON has no value for."
  @spec to_json(value) :: String.t() | number | boolean | list | map
  def to_json({:raw, text}), do: text
  def to_json(list) when is_list(list), do: Enum.map(list, &to_json/1)
  def to_json(%{} = table), do: Map.new(table, fn {key, value} -> {key, to_json(value)} end)
  def to_json(scalar), do: scalar

  @doc "Whether `key` needs no quotes: Codex splits an override's key at every dot, quoted or not."
  @spec bare?(String.t()) :: boolean
  def bare?(key), do: key =~ ~r/\A[A-Za-z0-9_-]+\z/

  defp key(name), do: if(bare?(name), do: name, else: quoted(name))

  # JSON's escapes are TOML's, but for the one control character JSON leaves as it is.
  defp quoted(text), do: text |> JSON.encode!() |> String.replace("\x7F", "\\u007F")

  defp line(text, rest) do
    read = binary_part(text, 0, max(byte_size(text) - byte_size(rest), 0))
    length(:binary.matches(read, "\n")) + 1
  end

  # --- the document -----------------------------------------------------------------------

  # `at` is the path of the table the lines are in.
  defp document(text, at, root) do
    case skip(text) do
      "" ->
        root

      "[[" <> rest = here ->
        {path, rest} = read_keys(rest)
        document(rest |> expect("]]") |> line_end(), path, open(root, path, :array, here))

      "[" <> rest = here ->
        {path, rest} = read_keys(rest)
        document(rest |> expect("]") |> line_end(), path, open(root, path, :table, here))

      here ->
        {path, value, rest} = read_pair(here)
        document(line_end(rest), at, put(root, at ++ path, value, here))
    end
  end

  defp read_pair(text) do
    {path, rest} = read_keys(text)
    {value, rest} = rest |> expect("=") |> blank() |> read_value()
    {path, value, rest}
  end

  # A path goes through the last table of an array, as a header's does.
  defp put(table, [key], value, here) do
    if is_map_key(table, key), do: throw({:toml, here}), else: Map.put(table, key, value)
  end

  defp put(table, [key | path], value, here),
    do: Map.put(table, key, within(table[key], &put(&1, path, value, here), here))

  defp open(table, [key], :table, here),
    do: Map.put(table, key, within(table[key], & &1, here))

  defp open(table, [key], :array, here) do
    case Map.get(table, key, []) do
      tables when is_list(tables) -> Map.put(table, key, tables ++ [%{}])
      _ -> throw({:toml, here})
    end
  end

  defp open(table, [key | path], kind, here),
    do: Map.put(table, key, within(table[key], &open(&1, path, kind, here), here))

  defp within(nil, change, _here), do: change.(%{})
  defp within(%{} = table, change, _here), do: change.(table)

  defp within([_ | _] = tables, change, here),
    do: List.update_at(tables, -1, &within(&1, change, here))

  defp within(_value, _change, here), do: throw({:toml, here})

  # --- keys and values --------------------------------------------------------------------

  defp read_keys(text) do
    {key, rest} = text |> blank() |> read_key()

    case blank(rest) do
      "." <> rest ->
        {keys, rest} = read_keys(rest)
        {[key | keys], rest}

      rest ->
        {[key], rest}
    end
  end

  defp read_key("\"" <> rest), do: basic(rest, "\"", [])
  defp read_key("'" <> rest = here), do: literal(rest, here)

  defp read_key(text) do
    case Regex.run(~r/\A[A-Za-z0-9_-]+/, text) do
      [key] -> {key, after_prefix(text, key)}
      nil -> throw({:toml, text})
    end
  end

  defp read_value(~s(""") <> rest), do: rest |> first_newline() |> basic(~s("""), [])
  defp read_value("\"" <> rest), do: basic(rest, "\"", [])

  defp read_value("'''" <> rest = here) do
    # Up to two quotes may stand right before the closing three.
    case Regex.run(~r/\A(.*?'{0,2})'''(?!')/s, first_newline(rest)) do
      [all, text] -> {text, rest |> first_newline() |> after_prefix(all)}
      nil -> throw({:toml, here})
    end
  end

  defp read_value("'" <> rest = here), do: literal(rest, here)
  defp read_value("[" <> rest), do: read_array(rest, [])
  defp read_value("{" <> rest), do: read_table(rest, %{})

  defp read_value(text) do
    token =
      case Regex.run(
             ~r/\A(\d{4}-\d\d-\d\d \d\d:[0-9:.]+([Zz]|[+-][0-9:]+)?|[0-9A-Za-z+\-_.:]+)/,
             text
           ) do
        [token | _] -> token
        nil -> throw({:toml, text})
      end

    {scalar(token, text), after_prefix(text, token)}
  end

  defp scalar("true", _here), do: true
  defp scalar("false", _here), do: false

  defp scalar(token, here) do
    plain = String.replace(token, "_", "")

    cond do
      token =~ @integer -> String.to_integer(plain)
      token =~ @based -> based(plain)
      token =~ @float -> float(plain, here)
      token =~ @special or token =~ @datetime -> {:raw, token}
      true -> throw({:toml, here})
    end
  end

  defp based(<<prefix::binary-size(2), digits::binary>>),
    do: String.to_integer(digits, @bases[prefix])

  # `Float.parse/1` refuses one too large for a float.
  defp float(plain, here) do
    case Float.parse(plain) do
      {float, ""} -> float
      _ -> throw({:toml, here})
    end
  rescue
    ArgumentError -> throw({:toml, here})
  end

  defp read_array(text, values) do
    case skip(text) do
      "]" <> rest ->
        {Enum.reverse(values), rest}

      here ->
        {value, rest} = read_value(here)

        case skip(rest) do
          "," <> rest -> read_array(rest, [value | values])
          "]" <> rest -> {Enum.reverse([value | values]), rest}
          rest -> throw({:toml, rest})
        end
    end
  end

  defp read_table(text, table) do
    case skip(text) do
      "}" <> rest ->
        {table, rest}

      here ->
        {path, value, rest} = read_pair(here)
        table = put(table, path, value, here)

        case skip(rest) do
          "," <> rest -> read_table(rest, table)
          "}" <> rest -> {table, rest}
          rest -> throw({:toml, rest})
        end
    end
  end

  defp literal(rest, here) do
    case Regex.run(~r/\A([^'\n]*)'/, rest) do
      [all, text] -> {text, after_prefix(rest, all)}
      nil -> throw({:toml, here})
    end
  end

  # Up to two quotes may stand right before the closing three.
  defp basic(~s(""""") <> rest, ~s("""), read), do: {finish([~s("") | read]), rest}
  defp basic(~s("""") <> rest, ~s("""), read), do: {finish([~s(") | read]), rest}
  defp basic(~s(""") <> rest, ~s("""), read), do: {finish(read), rest}
  defp basic("\"" <> rest, "\"", read), do: {finish(read), rest}
  defp basic("\n" <> _ = here, "\"", _read), do: throw({:toml, here})
  defp basic("", _close, _read), do: throw({:toml, ""})

  defp basic("\\" <> rest = here, close, read) do
    case rest do
      "u" <> rest -> code_point(rest, 4, close, read, here)
      "U" <> rest -> code_point(rest, 8, close, read, here)
      "x" <> rest -> code_point(rest, 2, close, read, here)
      "b" <> rest -> basic(rest, close, ["\b" | read])
      "t" <> rest -> basic(rest, close, ["\t" | read])
      "n" <> rest -> basic(rest, close, ["\n" | read])
      "f" <> rest -> basic(rest, close, ["\f" | read])
      "r" <> rest -> basic(rest, close, ["\r" | read])
      "e" <> rest -> basic(rest, close, ["\e" | read])
      "\"" <> rest -> basic(rest, close, ["\"" | read])
      "\\" <> rest -> basic(rest, close, ["\\" | read])
      rest when close == ~s(""") -> basic(line_joined(rest, here), close, read)
      _ -> throw({:toml, here})
    end
  end

  defp basic(<<char::utf8, rest::binary>>, close, read),
    do: basic(rest, close, [<<char::utf8>> | read])

  # A backslash that ends a line takes the line break and the blanks after it.
  defp line_joined(rest, here) do
    case Regex.run(~r/\A[ \t]*\n[ \t\n]*/, rest) do
      [blanks] -> after_prefix(rest, blanks)
      nil -> throw({:toml, here})
    end
  end

  defp code_point(rest, digits, close, read, here) do
    with <<hex::binary-size(^digits), rest::binary>> <- rest,
         true <- hex =~ ~r/\A[0-9a-fA-F]+\z/,
         code = String.to_integer(hex, 16),
         true <- code < 0xD800 or code in 0xE000..0x10FFFF do
      basic(rest, close, [<<code::utf8>> | read])
    else
      _ -> throw({:toml, here})
    end
  end

  defp finish(read), do: read |> Enum.reverse() |> IO.iodata_to_binary()

  # --- blanks, comments and line ends -----------------------------------------------------

  defp blank(<<char, rest::binary>>) when char in ~c" \t", do: blank(rest)
  defp blank(rest), do: rest

  defp skip(<<char, rest::binary>>) when char in ~c" \t\n", do: skip(rest)
  defp skip("#" <> rest), do: rest |> uncommented() |> skip()
  defp skip(rest), do: rest

  defp uncommented(rest) do
    case :binary.match(rest, "\n") do
      {at, _} -> binary_part(rest, at, byte_size(rest) - at)
      :nomatch -> ""
    end
  end

  defp line_end(rest) do
    case blank(rest) do
      "" -> ""
      "\n" <> rest -> rest
      "#" <> rest -> uncommented(rest)
      rest -> throw({:toml, rest})
    end
  end

  defp first_newline("\n" <> rest), do: rest
  defp first_newline(rest), do: rest

  defp expect(text, token) do
    rest = blank(text)
    if String.starts_with?(rest, token), do: after_prefix(rest, token), else: throw({:toml, rest})
  end

  defp after_prefix(text, prefix),
    do: binary_part(text, byte_size(prefix), byte_size(text) - byte_size(prefix))
end
