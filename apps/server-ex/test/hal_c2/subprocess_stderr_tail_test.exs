defmodule HalC2.SubprocessStderrTailTest do
  @moduledoc """
  The end of what a program wrote to stderr (`HalC2.Subprocess.stderr_tail/3`) holds no
  part of a secret, wherever the cut that bounds it falls (hal-c2/hal-c2#3781). The secrets
  are made up, and their bodies are the only place Q, X and Z are in, so any is a leak.
  """
  use ExUnit.Case, async: true

  alias HalC2.Subprocess

  @body String.duplicate("QXZ", 16)
  @kept 4_096

  # The tail as its owner gets it, from a reader fed these reads.
  defp owned(reads, lines, tail \\ "") do
    reads |> reader(tail) |> Subprocess.stderr_tail(5_000, lines)
  end

  # A program whose stderr reader was fed these reads, and answers one question.
  defp reader(reads, tail \\ "") do
    reader = %{kind: :stderr, proc: nil, owner: self(), prefix: nil, partial: "", tail: tail}

    reader =
      Enum.reduce(reads, reader, fn data, reader ->
        {:call, _read, reader} = Subprocess.step(reader, {:called, {:ok, data}})
        reader
      end)

    errors =
      spawn_link(fn ->
        receive do
          message -> Subprocess.step(reader, {:message, message})
        after
          5_000 -> :ok
        end
      end)

    %Subprocess{proc: nil, reader: self(), errors: errors}
  end

  # The same of a kept program, whose stderr is a file.
  defp durable(text, lines) do
    dir = Path.join(System.tmp_dir!(), "tail-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, "err"), text)
    sub = %Subprocess{proc: nil, reader: self(), durable: %{dir: dir}}
    Subprocess.stderr_tail(sub, 5_000, lines)
  end

  # Every way the tail is read: some lines or all, from a pipe or a kept program's file.
  defp tails(text) do
    for lines <- [8, :all], {way, read} <- [owned: &owned([&1], &2), durable: &durable/2] do
      {{way, lines}, read.(text, lines)}
    end
  end

  defp assert_no_part(text, ending) do
    for {way, tail} <- tails(text) do
      refute tail =~ ~r/[QXZ]/, "#{inspect(way)} shows part of the secret: #{inspect(tail)}"
      assert String.ends_with?(tail, ending), "#{inspect(way)}: #{inspect(tail)}"
      assert byte_size(tail) <= @kept
      assert String.valid?(tail)
    end
  end

  # Text whose last 4,096 bytes start `into` bytes into `secret`.
  defp cut_into(secret, into, ending) do
    rest = @kept - (byte_size(secret) - into) - byte_size(ending)
    "started " <> secret <> filler(rest) <> ending
  end

  # It ends in a whole word, and starts apart from what it follows.
  defp filler(size) do
    words = String.duplicate(" word", div(size, 5) + 1)
    " " <> binary_part(words, byte_size(words), 1 - size)
  end

  @secrets [
    {"a provider key", "sk-ant-api03-" <> @body},
    {"a header's key", "x-api-key: " <> @body},
    {"a pairing link", "https://mc.example/pair#token=" <> @body},
    {"a token on the next line", "authorization: bearer\n" <> @body},
    {"a password", "authorization: basic " <> @body}
  ]

  for {name, secret} <- @secrets do
    test "a cut anywhere in #{name} shows none of it" do
      secret = unquote(secret)

      for into <- 0..byte_size(secret),
          do: assert_no_part(cut_into(secret, into, " it failed"), "word it failed")
    end
  end

  test "a secret that ends the output shows none of itself" do
    for {way, tail} <- tails(filler(5_000) <> " sk-ant-api03-" <> @body) do
      assert String.ends_with?(tail, "word [redacted]"), inspect(way)
      refute tail =~ ~r/[QXZ]/
    end
  end

  test "a secret split across two reads, with more after it, shows none of itself" do
    text = cut_into("sk-ant-api03-" <> @body, 20, " it failed")

    for lines <- [8, :all], at <- 8..70 do
      <<first::binary-size(^at), second::binary>> = text
      tail = owned([first, second], lines)
      refute tail =~ ~r/[QXZ]/, "split at #{at}: #{inspect(tail)}"
      assert String.ends_with?(tail, "it failed")
    end
  end

  test "output that is not valid UTF-8 shows no part of a secret" do
    key = "sk-ant-api03-" <> @body
    broken = String.replace(key, "QXZQXZ", "QXZ\xFFQXZ", global: false)

    early = String.replace(key, "ant", "an\xFFt")
    bearer = "bearer " <> @body <> "\xFF" <> @body

    # Bytes that are no text around the key, in it, and a character the cut falls inside.
    for text <- ["\xFF\xC3" <> key <> "\xE2\x82", broken, early, bearer],
        into <- [0, 5, 20, 40],
        do: assert_no_part(cut_into(text, into, " échoué"), "échoué")

    assert_no_part(String.duplicate("é", 4_000) <> " échoué", "échoué")
  end

  test "colour codes and titles in a secret the cut falls in do not carry it past the cut" do
    laced = "sk-ant-api03-QXZ\e[31mQXZ\e]0;a longer window title\aQXZ\e[0mQXZ"
    for into <- 0..byte_size(laced), do: assert_no_part(cut_into(laced, into, " end"), "end")
  end

  test "a secret longer than all that is kept shows none of itself" do
    huge = "sk-ant-api03-" <> String.duplicate("QXZ", 20_000)
    assert_no_part("started " <> huge <> " it failed", "it failed")
    for {way, tail} <- tails("started " <> huge), do: assert(tail == "[redacted]", inspect(way))
  end

  test "a reader from before an upgrade, whose tail was already cut, shows no part of a secret" do
    text = cut_into("bearer " <> @body, 20, " it")
    cut = binary_part(text, byte_size(text) - @kept, @kept)

    for lines <- [8, :all], reads <- [[], [" failed"]] do
      tail = owned(reads, lines, cut)
      refute tail =~ ~r/[QXZ]/, inspect(tail)
      assert String.ends_with?(tail, Enum.join(["word it" | reads]))
    end
  end

  test "output within the limit is shown whole, its secrets redacted" do
    for {way, tail} <- tails("first\n\e[31mbearer\e[0m\n#{@body}\n\nlast \n") do
      assert tail == "first\nBearer [redacted]\nlast", inspect(way)
    end
  end

  # The property of `HalC2.AcpEndingPropTest` found only "failed" shown.
  test "a very long word before the last one shows its end" do
    for {way, tail} <- tails(String.duplicate("w", 5_000) <> " failed") do
      assert tail == String.duplicate("w", @kept - 7) <> " failed", inspect(way)
    end
  end

  test "one very long line shows its last 4,096 bytes at most, and nearly that" do
    for {way, tail} <- tails(filler(100_000) <> " it failed") do
      assert String.ends_with?(tail, "word it failed"), inspect(way)
      assert byte_size(tail) in (@kept - 10)..@kept, inspect(way)
    end
  end

  test "what a program wrote is counted whole, however little of it is kept" do
    reads = [String.duplicate("a", 3 * @kept), "é", "\n"]
    assert Subprocess.stderr_written(reader(reads)) == 3 * @kept + 3
    assert Subprocess.stderr_written(reader([])) == 0

    dir = Path.join(System.tmp_dir!(), "written-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    kept = %Subprocess{proc: nil, reader: self(), durable: %{dir: dir}}
    assert Subprocess.stderr_written(kept) == 0
    File.write!(Path.join(dir, "err"), reads)
    assert Subprocess.stderr_written(kept) == 3 * @kept + 3

    # One whose stderr nobody reads.
    assert Subprocess.stderr_written(%Subprocess{proc: nil, reader: self()}) == 0
  end
end
