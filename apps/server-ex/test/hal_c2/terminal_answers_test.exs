defmodule HalC2.Terminal.AnswersTest do
  use ExUnit.Case, async: true

  alias HalC2.Terminal.Answers

  @hold Answers.hold_ms()

  setup do
    [a, b] = for _ <- 1..2, do: spawn_link(fn -> Process.sleep(:infinity) end)
    %{a: a, b: b}
  end

  # What the program is sent of each `{client, data, at}`, in turn.
  defp sent(writes, held \\ %{}) do
    {sent, _} =
      Enum.map_reduce(writes, held, fn {client, data, at}, held ->
        {held, sent} = Answers.take(held, data, client, at)
        {sent, held}
      end)

    sent
  end

  test "the first client to answer does so for everyone, for each kind of question", %{
    a: a,
    b: b
  } do
    for reply <- [
          "\e[12;40R",
          "\e[?12;40;1R",
          "\e[?62;22c",
          "\e[>0;276;0c",
          "\e[0n",
          "\e[?997;1n",
          "\e[?2026;2$y",
          "\e[?5u",
          "\e[8;24;80t",
          "\e]11;rgb:0000/0000/0000\a",
          "\e]4;1;rgb:ffff/0000/0000\e\\",
          "\e]52;c;aGVsbG8=\a",
          "\eP>|ghostty 1.2\e\\",
          "\eP1$r0m\e\\",
          "\eP1+r544e=78\e\\",
          "\e_Gi=1;OK\e\\"
        ] do
      assert sent([{a, reply, 0}, {b, reply, 5}, {a, reply, 10}]) == [reply, "", reply]
    end
  end

  test "another client answers what the first does not", %{a: a, b: b} do
    version = "\eP>|ghostty 1.2\e\\"

    assert sent([{a, "\e[0n", 0}, {b, version <> "\e[0n", 1}, {a, version, 2}]) ==
             ["\e[0n", version, ""]
  end

  test "one client answers for both colours", %{a: a, b: b} do
    [text, background] = ["\e]10;rgb:0/0/0\a", "\e]11;rgb:f/f/f\a"]
    assert sent([{a, text, 0}, {b, background, 1}, {a, background, 2}]) == [text, "", background]
  end

  test "a client that falls silent or leaves answers no more", %{a: a, b: b} do
    reply = "\e[12;40R"

    assert sent([{a, reply, 0}, {b, reply, @hold - 1}, {b, reply, @hold}, {a, reply, @hold + 1}]) ==
             [reply, "", reply, ""]

    {held, ^reply} = Answers.take(%{}, reply, a, 0)
    assert sent([{b, reply, 1}], held) == [""]
    assert sent([{b, reply, 1}], Answers.leave(held, a)) == [reply]
  end

  test "what is typed goes through, also beside an answer", %{a: a, b: b} do
    reply = "\e[12;40R"

    for keys <- [
          "ls\r",
          "\e",
          "\e[A",
          "\e[97;5u",
          "\e[<0;3;4M",
          "\e[I",
          "\e[1;2S",
          "\e[200~a\nb\e[201~",
          # Shift+F3, though a cursor in the first row says the same.
          "\e[1;2R"
        ] do
      assert sent([{a, reply, 0}, {b, keys, 1}]) == [reply, keys]
      assert sent([{a, reply, 0}, {b, "x" <> reply <> keys, 1}]) == [reply, "x" <> keys]
    end

    # The same answer given twice is no key.
    assert sent([{a, "\e[1;2R", 0}, {b, "\e[1;2R", 1}]) == ["\e[1;2R", ""]
  end

  test "a writer that is no client is written as given", %{a: a} do
    reply = "\e[12;40R"
    assert sent([{a, reply, 0}, {nil, reply, 1}, {a, reply, 2}]) == [reply, reply, reply]
  end
end
