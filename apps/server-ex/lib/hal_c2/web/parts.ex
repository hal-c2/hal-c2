defmodule HalC2.Web.Parts do
  @moduledoc """
  A client's outgoing frames when it takes large ones in parts (`frameParts=1`,
  `HalC2.Web.Protocol`).

  One frame of a few hundred kilobytes takes a slow link longer to deliver than a client
  waits for a sign of life, and holds up every answer behind it. So a frame larger than
  a part goes out as parts, each a message the client hears, and frames for other ids go
  out between them. Frames of one id keep their order: a later one waits for the parts
  of the one before it.

  Only a few parts are on their way at a time, or a slow link's buffers would fill with
  one answer and nothing could pass it. A ping follows each part, and its pong says that
  part arrived. A link that answers soon is given more at a time.
  """

  alias HalC2.Web.Protocol

  # Four seconds of a link of 4,000 bytes a second.
  @part 16 * 1024

  # How many parts may be on their way: at the start and on a slow link, and at most.
  @slow 2
  @fast 64

  # A pong within this many milliseconds of its part lets twice as many go.
  @soon 1_000

  # Frames waiting for an unfinished one may hold this much. Past it everything goes to
  # the connection at once, so a client that takes nothing blocks the socket as it does
  # without parts, and the socket's own limits apply (`HalC2.Web.Socket`).
  @max_waiting 8 * 1024 * 1024

  defstruct queues: %{},
            turns: [],
            waiting: 0,
            sent: 0,
            on_the_way: [],
            window: @slow

  @typedoc """
  `queues`: each id with an unfinished frame => that frame's rest, then the frames after
  it. `turns`: those ids, the next to send a part first. `on_the_way`: the parts no pong
  has answered yet, oldest first, and when each was sent.
  """
  @type t :: %__MODULE__{}

  @doc "The most bytes of a frame's text one part carries; a frame up to it is sent whole."
  def part_size, do: @part

  @doc "The most bytes that may wait behind unfinished frames."
  def max_waiting, do: @max_waiting

  @doc "What to send now of `frames`, in order, at `now` (milliseconds)."
  @spec push(t, [Protocol.frame()], integer) :: {[WebSock.message()], t}
  def push(%__MODULE__{} = parts, frames, now) do
    {whole, parts} = Enum.flat_map_reduce(frames, parts, &take/2)
    {more, parts} = if parts.waiting > @max_waiting, do: all(parts), else: fill(parts, now)
    {whole ++ more, parts}
  end

  @doc """
  The client answered the ping `payload`, so it has that part and every one before it (a
  client may answer only the latest of several pings, RFC 6455 5.5.3). A pong that names
  no part on its way changes nothing.
  """
  @spec pong(t, binary, integer) :: {[WebSock.message()], t}
  def pong(%__MODULE__{} = parts, payload, now) do
    with {n, ""} <- Integer.parse(payload),
         {_n, sent_at} <- List.keyfind(parts.on_the_way, n, 0) do
      window = if now - sent_at <= @soon, do: min(parts.window * 2, @fast), else: @slow
      on_the_way = Enum.drop_while(parts.on_the_way, fn {sent, _at} -> sent <= n end)
      fill(%{parts | window: window, on_the_way: on_the_way}, now)
    else
      _ -> {[], parts}
    end
  end

  @doc "Drops what is unsent for `id`, which the client no longer wants."
  @spec drop(t, term) :: t
  def drop(%__MODULE__{} = parts, id) do
    key = JSON.encode!(id)

    case Map.pop(parts.queues, key) do
      {nil, _queues} ->
        parts

      {queue, queues} ->
        [_unfinished | behind] = :queue.to_list(queue)
        waiting = parts.waiting - (behind |> Enum.map(&size/1) |> Enum.sum())
        %{parts | queues: queues, turns: List.delete(parts.turns, key), waiting: waiting}
    end
  end

  @doc "Whether any frame is unfinished."
  def unfinished?(%__MODULE__{queues: queues}), do: queues != %{}

  # A frame goes out now, or into its id's queue.
  defp take({:text, text} = frame, parts) do
    id = Protocol.id(frame)
    size = IO.iodata_length(text)

    case parts.queues do
      %{^id => queue} ->
        queues = %{parts.queues | id => :queue.in({:whole, frame, size}, queue)}
        {[], %{parts | queues: queues, waiting: parts.waiting + size}}

      _ when id == nil or size <= @part ->
        {[frame], parts}

      queues ->
        queues = Map.put(queues, id, :queue.from_list([begin_parts(frame)]))
        {[], %{parts | queues: queues, turns: parts.turns ++ [id]}}
    end
  end

  # The one copy of the frame there is; its parts are slices of it.
  defp begin_parts({:text, text}), do: {:parts, IO.iodata_to_binary(text), 0}

  # As many parts as may be on their way, the ids taking turns.
  defp fill(%{turns: []} = parts, _now), do: {[], parts}
  defp fill(parts, _now) when length(parts.on_the_way) >= parts.window, do: {[], parts}

  defp fill(parts, now) do
    {frames, parts} = next(parts)
    n = parts.sent + 1
    parts = %{parts | sent: n, on_the_way: parts.on_the_way ++ [{n, now}]}
    {more, parts} = fill(parts, now)
    {frames ++ [{:ping, Integer.to_string(n)} | more], parts}
  end

  defp all(%{turns: []} = parts), do: {[], parts}

  defp all(parts) do
    {frames, parts} = next(parts)
    {more, parts} = all(parts)
    {frames ++ more, parts}
  end

  # The next part of the id whose turn it is, and the frames it held up if it is the last.
  defp next(%{turns: [id | turns]} = parts) do
    {{:value, {:parts, rest, n}}, queue} = :queue.out(parts.queues[id])

    case slice(rest) do
      {text, ""} ->
        {frames, queue, passed} = pass(queue, [], 0)
        parts = %{parts | waiting: parts.waiting - passed}
        {[Protocol.part(id, n, true, text) | frames], put(parts, id, turns, queue)}

      {text, rest} ->
        queue = :queue.in_r({:parts, rest, n + 1}, queue)
        {[Protocol.part(id, n, false, text)], put(parts, id, turns, queue)}
    end
  end

  # The frames up to the next one that needs parts, which is then the id's unfinished one.
  defp pass(queue, frames, passed) do
    case :queue.out(queue) do
      {:empty, queue} ->
        {Enum.reverse(frames), queue, passed}

      {{:value, {:whole, frame, size}}, queue} when size <= @part ->
        pass(queue, [frame | frames], passed + size)

      {{:value, {:whole, frame, size}}, queue} ->
        {Enum.reverse(frames), :queue.in_r(begin_parts(frame), queue), passed + size}
    end
  end

  defp put(parts, id, turns, queue) do
    if :queue.is_empty(queue),
      do: %{parts | queues: Map.delete(parts.queues, id), turns: turns},
      else: %{parts | queues: %{parts.queues | id => queue}, turns: turns ++ [id]}
  end

  defp size({:whole, _frame, size}), do: size

  # Cut between characters: a text frame must be UTF-8 of its own.
  defp slice(text) when byte_size(text) <= @part, do: {text, ""}

  defp slice(text) do
    at = boundary(text, @part)
    {binary_part(text, 0, at), binary_part(text, at, byte_size(text) - at)}
  end

  defp boundary(text, at) do
    case :binary.at(text, at) do
      byte when byte in 0x80..0xBF -> boundary(text, at - 1)
      _ -> at
    end
  end
end
