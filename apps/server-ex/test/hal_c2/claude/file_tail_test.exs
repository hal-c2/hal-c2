defmodule HalC2.Claude.FileTailTest do
  use ExUnit.Case, async: true

  alias HalC2.Claude.FileTail

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "out")
    {:ok, path: path, tail: FileTail.new(path)}
  end

  test "each read gives what was added", %{path: path, tail: tail} do
    assert {"", tail} = FileTail.read(tail)
    File.write!(path, "one\n")
    assert {"one\n", tail} = FileTail.read(tail)
    assert {"", tail} = FileTail.read(tail)
    File.write!(path, "two\n", [:append])
    assert {"two\n", _} = FileTail.read(tail)
  end

  test "a character still being written waits for its last byte", %{path: path, tail: tail} do
    for char <- ["é", "日", "🚀"], split <- 1..(byte_size(char) - 1) do
      <<first::binary-size(^split), rest::binary>> = char
      File.write!(path, "a" <> first)
      assert {"a", held} = FileTail.read(tail)
      File.write!(path, rest <> "b", [:append])
      assert {text, _} = FileTail.read(held)
      assert text == char <> "b"
    end
  end

  test "bytes that are no text are replaced", %{path: path, tail: tail} do
    File.write!(path, <<"a", 0xFF, "b", 0xC3, "c\n">>)
    assert {"a\uFFFDb\uFFFDc\n", _} = FileTail.read(tail)
  end

  test "a byte no character starts with is not waited on", %{path: path, tail: tail} do
    File.write!(path, <<"a", 0xFF>>)
    assert {"a\uFFFD", _} = FileTail.read(tail)
  end

  test "a shorter file is read from its start, without the half character of the old one",
       %{path: path, tail: tail} do
    File.write!(path, "Compiling" <> binary_part("é", 0, 1))
    assert {"Compiling", tail} = FileTail.read(tail)
    File.write!(path, "Ready")
    assert {"Ready", tail} = FileTail.read(tail)
    File.write!(path, "")
    assert {"", tail} = FileTail.read(tail)
    File.write!(path, "Again")
    assert {"Again", _} = FileTail.read(tail)
  end

  test "a file put in its place is read from its start", %{path: path, tail: tail} do
    File.write!(path, "old\n")
    assert {"old\n", tail} = FileTail.read(tail)
    File.write!(path <> ".new", "a longer one\n")
    File.rename!(path <> ".new", path)
    assert {"a longer one\n", _} = FileTail.read(tail)
  end

  test "a reader far behind skips to the last of it, at a whole character on its own line",
       %{path: path, tail: tail} do
    many = String.duplicate("é", FileTail.most())
    File.write!(path, many <> ".")
    assert {text, _} = FileTail.read(tail)
    assert text == String.duplicate("é", div(FileTail.most(), 2) - 1) <> "."

    File.write!(path, "start")
    assert {"start", tail} = FileTail.read(tail)
    File.write!(path, many <> ".", [:append])
    assert {"\n" <> ^text, tail} = FileTail.read(tail)
    assert {"", _} = FileTail.read(tail)
  end

  test "a link is not followed, nor a folder or a pipe read", %{tmp_dir: dir, path: path} do
    File.write!(path, "secret")
    link = Path.join(dir, "link")
    File.ln_s!(path, link)
    pipe = Path.join(dir, "pipe")
    {_, 0} = System.cmd("mkfifo", [pipe])

    for path <- [link, dir, pipe], do: assert({"", _} = FileTail.read(FileTail.new(path)))
  end
end
