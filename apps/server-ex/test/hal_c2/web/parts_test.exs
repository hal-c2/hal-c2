defmodule HalC2.Web.PartsTest do
  use ExUnit.Case, async: true

  alias HalC2.Web.{Parts, Protocol}

  @part Parts.part_size()

  defp frame(id, bytes, extra \\ %{}),
    do:
      Protocol.encode(
        Map.merge(%{"t" => "x", "id" => id, "d" => String.duplicate("þ", div(bytes, 2))}, extra)
      )

  defp text({:text, text}), do: IO.iodata_to_binary(text)

  # The parts among `messages`: `{header, text}`.
  defp parts(messages) do
    for {:text, _} = message <- messages,
        [header, text] <- [message |> text() |> String.split("\n", parts: 2)],
        do: {JSON.decode!(header), text}
  end

  defp ids(messages) do
    for {:text, _} = message <- messages do
      case message |> text() |> String.split("\n", parts: 2) do
        [header, _] -> {:part, JSON.decode!(header)["id"]}
        [whole] -> {:whole, JSON.decode!(whole)["id"]}
      end
    end
  end

  defp pings(messages), do: for({:ping, payload} <- messages, do: payload)

  # Answers the latest ping of `messages` until no more comes, `late` ms after each.
  defp drain(parts, messages, late \\ 0, now \\ 0) do
    case List.last(pings(messages)) do
      nil ->
        {messages, parts}

      ping ->
        {next, parts} = Parts.pong(parts, ping, now + late)
        {rest, parts} = drain(parts, next, late, now + late)
        {messages ++ rest, parts}
    end
  end

  test "a frame no larger than a part, and one without an id, go out as they are" do
    small = frame(1, 100)
    nameless = Protocol.encode(%{"t" => "error", "reason" => String.duplicate("a", 3 * @part)})
    assert {[^small, ^nameless], %Parts{} = parts} = Parts.push(%Parts{}, [small, nameless], 0)
    refute Parts.unfinished?(parts)
  end

  test "a larger frame goes out in parts of whole characters, which joined are the frame" do
    large = frame(7, 5 * @part, %{"a" => "one byte off"})
    {first, parts} = Parts.push(%Parts{}, [large], 0)

    # Two are on their way until the client answers.
    assert [{%{"t" => "part", "id" => 7, "part" => 0, "done" => false}, _}, {%{"part" => 1}, _}] =
             parts(first)

    assert Parts.unfinished?(parts)
    {messages, parts} = drain(parts, first)
    sent = parts(messages)

    assert Enum.map(sent, fn {header, _} -> header["part"] end) ==
             Enum.to_list(0..(length(sent) - 1))

    assert sent |> Enum.map(fn {header, _} -> header["done"] end) |> Enum.count(& &1) == 1
    assert {%{"done" => true}, _} = List.last(sent)
    assert Enum.all?(sent, fn {_, text} -> String.valid?(text) and byte_size(text) <= @part end)
    assert Enum.map_join(sent, fn {_, text} -> text end) == text(large)
    assert parts.queues == %{} and parts.turns == [] and parts.waiting == 0
  end

  test "another id's answer passes a large one, and the same id's waits for it" do
    {_, parts} = Parts.push(%Parts{}, [frame(1, 5 * @part)], 0)
    other = frame(2, 100)
    assert {[^other], parts} = Parts.push(parts, [other], 0)
    assert {[], parts} = Parts.push(parts, [frame(1, 100)], 0)

    {messages, _parts} = drain(parts, [{:ping, "2"}])
    assert [{:whole, 1} | parts] = Enum.reverse(ids(messages))
    assert Enum.uniq(parts) == [{:part, 1}]
  end

  test "two large answers take turns" do
    {first, parts} = Parts.push(%Parts{}, [frame(1, 4 * @part), frame(2, 4 * @part)], 0)
    {messages, _} = drain(parts, first)
    assert [{:part, 1}, {:part, 2}, {:part, 1}, {:part, 2} | _] = ids(messages)
  end

  test "a link that answers soon is given more at a time, and one that turns slow less" do
    {first, parts} = Parts.push(%Parts{}, [frame(1, 200 * @part)], 0)
    assert length(pings(first)) == 2
    # A pong may answer several pings at once.
    {second, parts} = Parts.pong(parts, "2", 1_000)
    assert length(pings(second)) == 4
    assert {[], parts} = Parts.pong(parts, "3", 5_000)
    assert {[], parts} = Parts.pong(parts, "4", 9_000)
    assert {[{:text, _}, {:ping, "7"}], _} = Parts.pong(parts, "5", 13_000)
  end

  test "a pong that names no part on its way changes nothing" do
    {_, parts} = Parts.push(%Parts{}, [frame(1, 5 * @part)], 0)

    for payload <- ["", "3", "0", "-1", "1x", <<255>>],
        do: assert(Parts.pong(parts, payload, 0) == {[], parts})
  end

  test "what a client no longer wants is dropped with what waited behind it" do
    {_, parts} =
      Parts.push(%Parts{}, [frame(1, 5 * @part), frame(1, 100), frame(2, 3 * @part)], 0)

    parts = parts |> Parts.drop(1) |> Parts.drop(9)
    assert parts.waiting == 0
    {messages, parts} = drain(parts, [{:ping, "2"}])
    assert messages |> ids() |> Enum.uniq() == [{:part, 2}]
    refute Parts.unfinished?(parts)
  end

  test "past what may wait behind an unfinished answer, everything goes to the connection" do
    {_, parts} = Parts.push(%Parts{}, [frame(1, 5 * @part)], 0)
    mb = div(Parts.max_waiting(), 8)
    {[], parts} = Parts.push(parts, for(_ <- 1..7, do: frame(1, mb)), 0)
    {messages, parts} = Parts.push(parts, [frame(1, mb), frame(1, 10)], 0)
    assert {:whole, 1} = List.last(ids(messages))
    assert messages |> parts() |> Enum.count(fn {header, _} -> header["done"] end) == 9
    refute Parts.unfinished?(parts)
    assert parts.waiting == 0
  end
end
