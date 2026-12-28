defmodule HalC2.Acp.OpenCode.Replies do
  @moduledoc """
  The replies OpenCode 1 makes in a thread's session without a prompt, when a background
  subagent has finished (`HalC2.Acp.OpenCode.Activity`). Each is shown by a run of its own,
  which starts a little later than the reply does, or after a turn the user began first. So
  what the agent sends while no turn runs is kept here until a turn takes it:

  - the reply's own run shows it, whether it still runs or has ended;
  - a turn of the user's that starts while the reply still runs shows it too, since
    OpenCode then answers both as one. The run the reply was to have shows nothing.

  A reply streams over ACP and its end is told by the server's events, so the end can come
  before the last of the text. What the session said last is shown up to its end then, and
  what ACP still sends of that message is a repeat (`repeat?/2`).
  """

  # `session` is what these are the replies of, and `early` what came since the last turn,
  # which ACP may send before OpenCode is known to have woken. `said` is the text ACP sent
  # of each message, by its id, while a reply is not over, and `showing` whether the turn
  # that runs is a reply's own. What was kept is newest first.
  defstruct session: nil, early: [], waiting: [], showing: false, said: %{}, whole: nil

  @type kept :: {:update, map} | {:permission, term, map}
  @type ending ::
          {HalC2.Acp.OpenCode.Activity.outcome(), %{id: String.t(), text: String.t()} | nil}

  @typedoc """
  A reply not shown yet: the message `id` its run starts with, the OpenCode message that
  woke the agent, and how it ended once it has.
  """
  @type reply :: %{
          id: String.t(),
          message: String.t(),
          kept: [kept],
          ending: ending | nil,
          joined: boolean
        }
  @type t :: %__MODULE__{}

  @doc "The replies of `session`: none that are left of another."
  @spec of(t, term) :: t
  def of(%{session: session} = replies, session), do: replies
  def of(_replies, session), do: %__MODULE__{session: session}

  @doc "Keeps what the agent sent while no turn runs."
  @spec keep(t, kept) :: t
  def keep(replies, kept) do
    replies = heard(replies, kept)

    case replies.waiting do
      [%{joined: false} = reply | waiting] ->
        %{replies | waiting: [%{reply | kept: [kept | reply.kept]} | waiting]}

      _ ->
        %{replies | early: [kept | replies.early]}
    end
  end

  @doc "Takes note of what the agent sent while a turn runs, for a reply not over yet."
  @spec seen(t, kept) :: t
  def seen(%{showing: false, waiting: []} = replies, _kept), do: replies
  def seen(replies, kept), do: heard(replies, kept)

  defp heard(replies, {:update, %{"sessionUpdate" => "agent_message_chunk"} = update}) do
    text = get_in(update, ["content", "text"])

    if is_binary(text),
      do: %{replies | said: Map.update(replies.said, update["messageId"], text, &(&1 <> text))},
      else: replies
  end

  defp heard(replies, _kept), do: replies

  @doc "Whether `update` is text of a message already shown whole."
  @spec repeat?(t, map) :: boolean
  def repeat?(%{whole: whole}, update),
    do:
      whole != nil and update["messageId"] == whole and
        update["sessionUpdate"] == "agent_message_chunk"

  @doc "OpenCode's own `message` woke the agent. The run that starts with `id` shows its reply."
  @spec woken(t, String.t(), String.t()) :: t
  def woken(replies, message, id) do
    reply = %{id: id, message: message, kept: replies.early, ending: nil, joined: false}
    %{replies | early: [], waiting: [reply | replies.waiting]}
  end

  @doc """
  The session is at rest again. `:show` when that ends the turn that runs, with the updates
  that show the rest of the reply.
  """
  @spec ended(t, ending) :: {:show, [map], t} | {:kept, t}
  def ended(%{showing: true} = replies, ending) do
    {rest, replies} = rest(replies, ending)
    {:show, rest, forget(%{replies | showing: false})}
  end

  def ended(%{waiting: [%{ending: nil, joined: false} | _]} = replies, ending) do
    {rest, replies} = rest(replies, ending)
    %{waiting: [reply | waiting]} = replies = Enum.reduce(rest, replies, &keep(&2, {:update, &1}))
    {:kept, %{replies | waiting: [%{reply | ending: ending} | waiting]}}
  end

  # The end of one that was dropped (`drop/2`): what it said meanwhile is not of the next.
  def ended(%{waiting: [], early: [_ | _]} = replies, {_outcome, said}),
    do: {:kept, %{replies | early: [], said: %{}, whole: said && said.id}}

  def ended(replies, _ending), do: {:kept, replies}

  @doc "Whether a reply runs, or is not known to have ended."
  @spec running?(t) :: boolean
  def running?(%{showing: true}), do: true
  def running?(%{waiting: [%{ending: nil, joined: false} | _]}), do: true
  def running?(_replies), do: false

  @doc """
  A turn begins, with the message `id`. `:show`: it is the reply's own run, and what came of
  the reply so far is in it. `:joined`: it is, and an earlier turn showed the reply.
  `:join`: it is another turn, and a reply still runs, of which this came so far. `:none`:
  it has nothing to do with a reply.
  """
  @spec begin(t, String.t() | nil) ::
          {:show, reply, t} | {:joined, t} | {:join, [kept], t} | {:none, t}
  def begin(replies, id) do
    replies = %{replies | early: [], showing: false}

    case {Enum.split_with(replies.waiting, &(&1.id == id)), replies.waiting} do
      {{[%{joined: true}], waiting}, _} ->
        {:joined, forget(%{replies | waiting: waiting})}

      {{[reply], waiting}, _} ->
        {:show, %{reply | kept: Enum.reverse(reply.kept)},
         %{replies | waiting: waiting, showing: true}}

      {_, [%{ending: nil, joined: false} = reply | waiting]} ->
        joined = %{reply | joined: true, kept: []}
        {:join, Enum.reverse(reply.kept), %{replies | waiting: [joined | waiting]}}

      _ ->
        {:none, forget(replies)}
    end
  end

  @doc """
  The run that was to show the reply `id` will not start: the reply waits no longer. Answers
  the requests it made meanwhile, which no one will see. What it still says is not shown,
  unless a turn runs by then.
  """
  @spec drop(t, String.t()) :: {[request :: term], t}
  def drop(replies, id) do
    {dropped, waiting} = Enum.split_with(replies.waiting, &(&1.id == id))
    asked = for %{kept: kept} <- dropped, {:permission, request, _params} <- kept, do: request
    replies = %{replies | waiting: waiting}
    # What the reply that is shown said is not over.
    {Enum.reverse(asked), if(replies.showing, do: replies, else: forget(replies))}
  end

  defp forget(%{waiting: []} = replies), do: %{replies | said: %{}}
  defp forget(replies), do: replies

  # Without the ids of the messages nothing says which text is still missing.
  defp rest(replies, {_outcome, %{id: id, text: text}}) when not is_map_key(replies.said, nil) do
    said = Map.get(replies.said, id, "")

    cond do
      not String.starts_with?(text, said) -> {[], replies}
      text == said -> {[], %{replies | whole: id}}
      true -> {[chunk(id, binary_slice(text, byte_size(said)..-1//1))], %{replies | whole: id}}
    end
  end

  defp rest(replies, _ending), do: {[], replies}

  defp chunk(message, text) do
    %{
      "sessionUpdate" => "agent_message_chunk",
      "messageId" => message,
      "content" => %{"type" => "text", "text" => text}
    }
  end
end
