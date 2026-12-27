defmodule HalC2.SubprocessPropTest do
  @moduledoc """
  The line filters of `HalC2.Subprocess`: however a program's output is cut into
  reads, the owner gets exactly the whole lines that fit the line limit, in
  order — on stderr only those that start with the prefix, without a trailing
  `\\r`; on stdout every non-empty one (`split_lines/3`, whose limit is 8 MiB
  in the readers and small here). Reads are pure here, so these are plain
  `forall`s. And the end of stderr (`stderr_tail/3`): wherever the reads or the limit cut
  what a program wrote, no part of a secret in it shows, and it still ends as it did.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Subprocess

  @prefix "Open: "
  @limit 65_536

  property "stderr reads yield the prefixed lines, however they are cut",
    numtests: HalC2.Prop.numtests(200),
    max_size: 30 do
    forall lines <- list(line()) do
      text = Enum.map(lines, fn parts -> parts |> Enum.reject(&(&1 == :cut)) |> Enum.join() end)

      expected =
        for line <- text,
            byte_size(line) <= @limit,
            String.starts_with?(line, @prefix),
            do: String.trim_trailing(line, "\r")

      received = lines |> Enum.flat_map(&(&1 ++ ["\n"])) |> chunks() |> feed()

      (received == expected)
      |> when_fail(IO.puts("expected #{inspect(expected)}\nreceived #{inspect(received)}"))
    end
  end

  @line_limit 64

  property "stdout reads yield the lines that fit, however they are cut",
    numtests: HalC2.Prop.numtests(200),
    max_size: 30 do
    forall lines <- list(stdout_line()) do
      text = Enum.map(lines, fn parts -> parts |> Enum.reject(&(&1 == :cut)) |> Enum.join() end)

      expected =
        for line <- text, line != "", byte_size(line) <= @line_limit, do: line

      received = lines |> Enum.flat_map(&(&1 ++ ["\n"])) |> chunks() |> feed_stdout()

      (received == expected)
      |> when_fail(IO.puts("expected #{inspect(expected)}\nreceived #{inspect(received)}"))
    end
  end

  # A read can end inside a character: the messages are the same wherever it does.
  property "protocol messages are read whole, cut at every one of their positions",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall messages <- non_empty(list(message())) do
      text = Enum.map_join(messages, &(JSON.encode!(&1) <> "\n"))
      size = byte_size(text)

      cuts =
        for at <- 0..size,
            do: [binary_part(text, 0, at), binary_part(text, at, size - at)]

      wrong =
        for reads <- [for(<<byte <- text>>, do: <<byte>>) | cuts],
            limit <- [nil, size],
            read = Enum.map(whole_lines(reads, limit), &JSON.decode!/1),
            read != messages,
            do: {reads, limit, read}

      (wrong == [])
      |> when_fail(IO.puts("read otherwise: #{inspect(Enum.take(wrong, 2))}"))
    end
  end

  defp message do
    let parts <- list(elements(["a", " ", "\n", "\"", "é", "漢", "👩‍🚀", "\u2028"])) do
      %{"method" => "session/update", "params" => %{"text" => Enum.join(parts)}}
    end
  end

  defp whole_lines(reads, limit) do
    {lines, ""} =
      Enum.reduce(reads, {[], ""}, fn read, {got, partial} ->
        {lines, rest} = Subprocess.split_capped(partial, read, limit)
        {got ++ lines, rest}
      end)

    lines
  end

  # An owner that cannot do without a line is told of the first that does not fit, once
  # it has those before it.
  property "an owner's own limit ends the reading at the first longer line, however cut",
    numtests: HalC2.Prop.numtests(200),
    max_size: 30 do
    forall lines <- list(stdout_line()) do
      text = Enum.map(lines, fn parts -> parts |> Enum.reject(&(&1 == :cut)) |> Enum.join() end)
      {fit, longer} = Enum.split_while(text, &(byte_size(&1) <= @line_limit))
      expected = {Enum.reject(fit, &(&1 == "")), longer != []}

      received =
        lines
        |> Enum.flat_map(&(&1 ++ ["\n"]))
        |> chunks()
        |> Enum.reduce_while({[], ""}, fn chunk, {got, partial} ->
          case Subprocess.split_capped(partial, chunk, @line_limit) do
            {:too_long, lines} -> {:halt, {got ++ lines, true}}
            {lines, rest} -> {:cont, {got ++ lines, rest}}
          end
        end)
        |> then(fn {got, rest} -> {got, rest == true} end)

      (received == expected)
      |> when_fail(IO.puts("expected #{inspect(expected)}\nreceived #{inspect(received)}"))
    end
  end

  # The durable reader's offset (where a resumed reader starts) after
  # feeding these reads: it must sit at the start of the unfinished line,
  # even while that line is being skipped as oversized, never inside it.
  property "the durable offset stays at the unfinished line's start, however reads are cut",
    numtests: HalC2.Prop.numtests(200),
    max_size: 30 do
    forall lines <- list(stdout_line()) do
      pieces = Enum.intersperse(lines, ["\n"]) |> List.flatten()

      fed =
        lines
        |> Enum.map(&Enum.reject(&1, fn p -> p == :cut end))
        |> Enum.map_join("\n", &Enum.join/1)

      # Byte index just after the last newline fed, or 0: the current line's start.
      expected =
        case :binary.matches(fed, "\n") do
          [] -> 0
          matches -> matches |> List.last() |> elem(0) |> Kernel.+(1)
        end

      {offset, _partial} =
        pieces
        |> chunks()
        |> Enum.reduce({0, ""}, fn chunk, {offset, partial} ->
          {_lines, rest} = Subprocess.split_lines(partial, chunk, @line_limit)
          {offset + rest_bytes(partial) + byte_size(chunk) - rest_bytes(rest), rest}
        end)

      (offset == expected)
      |> when_fail(IO.puts("expected offset #{expected}\nreceived #{offset}"))
    end
  end

  defp rest_bytes({:skip, bytes}), do: bytes
  defp rest_bytes(partial), do: byte_size(partial)

  # What a stdout reader sends: each read's whole lines that fit the limit.
  defp feed_stdout(chunks) do
    {lines, _partial} =
      Enum.reduce(chunks, {[], ""}, fn chunk, {acc, partial} ->
        {lines, rest} = Subprocess.split_lines(partial, chunk, @line_limit)
        {acc ++ lines, rest}
      end)

    lines
  end

  # The bodies of the secrets here are the only place Q, X and Z are in.
  property "the end of stderr shows no part of a secret, however it is cut",
    numtests: HalC2.Prop.numtests(300),
    max_size: 30 do
    forall {pieces, cuts, lines} <- {list(stderr_piece()), list(nat()), oneof([8, :all])} do
      text = Enum.map_join(pieces, &stderr_text/1) <> " it failed"

      shown = [
        pipe: read_tail(split_at(text, cuts), lines),
        file: file_tail(text, lines)
      ]

      Enum.all?(shown, fn {_way, tail} ->
        String.valid?(tail) and byte_size(tail) <= 4_096 and not (tail =~ ~r/[QXZ]/) and
          String.ends_with?(tail, "failed") and
          (byte_size(text) > 8_192 or whole_end?(text, tail, lines))
      end)
      |> when_fail(IO.inspect(shown, label: "shown", limit: :infinity))
    end
  end

  # What the kept text holds of the whole output, redacted in one piece: all that fits.
  defp whole_end?(text, tail, lines) do
    whole =
      text
      |> HalC2.Acp.Stderr.redact()
      |> String.split("\n")
      |> Enum.map(&String.trim_trailing/1)
      |> Enum.reject(&(&1 == ""))
      |> then(&if lines == :all, do: &1, else: Enum.take(&1, -lines))
      |> Enum.join("\n")

    # A file that fills what is kept is taken as cut.
    String.ends_with?(whole, tail) and
      (tail == whole or lines != :all or byte_size(tail) > 4_000 or byte_size(text) == 8_192)
  end

  defp stderr_piece do
    oneof([
      {:words, integer(1, 1_200)},
      {:long_word, integer(1, 5_000)},
      {:accents, integer(1, 1_500)},
      :line,
      {:secret, oneof([:key, :bearer, :next_line, :basic, :header, :link]), integer(8, 3_000),
       oneof([:plain, :colour, :title, :broken])},
      {:secret, :broken_key, integer(8, 3_000), :plain}
    ])
  end

  defp stderr_text({:words, n}), do: String.duplicate(" word", n)
  defp stderr_text({:long_word, n}), do: " " <> String.duplicate("w", n)
  defp stderr_text({:accents, n}), do: " " <> String.duplicate("é", n)
  defp stderr_text(:line), do: "\n"

  defp stderr_text({:secret, kind, n, how}) do
    label =
      %{
        key: "sk-ant-api03-",
        broken_key: "sk-an\xFFt-api03-",
        bearer: "authorization: bearer ",
        next_line: "bearer\n",
        basic: "Authorization: Basic ",
        header: "x-api-key: ",
        link: "https://mc.example/pair#token="
      }[kind]

    # What an agent's output has in the middle of a word: a colour, a window's title, or
    # a byte that is no text.
    laced = %{plain: "", colour: "\e[31m", title: "\e]0;a window title\a", broken: "\xFF"}[how]
    " " <> label <> body(n) <> laced <> body(n)
  end

  defp body(n), do: "QXZ" |> String.duplicate(div(n, 3) + 1) |> binary_part(0, n)

  # The reads a text arrives in: `cuts` are their sizes, in 97 bytes, then the rest.
  defp split_at(text, cuts) do
    {reads, rest} =
      Enum.map_reduce(cuts, text, fn cut, text ->
        at = min(cut * 97 + 1, byte_size(text))
        {binary_part(text, 0, at), binary_part(text, at, byte_size(text) - at)}
      end)

    reads ++ [rest]
  end

  # The tail as its owner gets it from a reader these reads went through.
  defp read_tail(reads, lines) do
    reader = %{kind: :stderr, proc: nil, owner: self(), prefix: nil, partial: "", tail: ""}

    reader =
      Enum.reduce(reads, reader, fn data, reader ->
        {:call, _read, reader} = Subprocess.step(reader, {:called, {:ok, data}})
        reader
      end)

    errors =
      spawn(fn ->
        receive do
          message -> Subprocess.step(reader, {:message, message})
        after
          5_000 -> :ok
        end
      end)

    Subprocess.stderr_tail(%Subprocess{proc: nil, reader: self(), errors: errors}, 5_000, lines)
  end

  # The same of a kept program, whose stderr is a file.
  defp file_tail(text, lines) do
    dir = Path.join(System.tmp_dir!(), "tail-prop-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    try do
      File.write!(Path.join(dir, "err"), text)
      durable = %Subprocess{proc: nil, reader: self(), durable: %{dir: dir}}
      Subprocess.stderr_tail(durable, 5_000, lines)
    after
      File.rm_rf!(dir)
    end
  end

  # Lines around the limit, with read boundaries (`:cut`) anywhere in them.
  defp stdout_line do
    let parts <- list(oneof(["abc", "x", "", "hello world", :long, :edge, :cut])) do
      Enum.map(parts, fn
        :long -> String.duplicate("y", @line_limit + 1)
        :edge -> String.duplicate("z", @line_limit - 3)
        part -> part
      end)
    end
  end

  # What the stderr reader sends: each read's lines, then the rest at end of file.
  defp feed(chunks) do
    {lines, partial} =
      Enum.reduce(chunks, {[], ""}, fn chunk, {acc, partial} ->
        {lines, rest} = Subprocess.prefixed_lines(partial, chunk, @prefix)
        {acc ++ lines, rest}
      end)

    {last, _} = Subprocess.prefixed_lines(partial, "\n", @prefix)
    lines ++ last
  end

  # The reads a stream arrives in: a read ends at every `:cut`.
  defp chunks(parts) do
    parts
    |> Enum.chunk_by(&(&1 == :cut))
    |> Enum.reject(&(hd(&1) == :cut))
    |> Enum.map(&Enum.join/1)
  end

  # Lines that start with the prefix or nearly do, with stray carriage returns, some
  # longer than the limit, and read boundaries (`:cut`) anywhere in them.
  defp line do
    let parts <-
          list(oneof([@prefix, "Open:", "O", "x", "\r", "https://a?b", :long, :edge, :cut])) do
      Enum.map(parts, fn
        :long -> String.duplicate("y", @limit + 1)
        :edge -> String.duplicate("z", @limit - byte_size(@prefix))
        part -> part
      end)
    end
  end
end
