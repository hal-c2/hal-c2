defmodule HalC2.Orchestration.SideChat do
  @moduledoc """
  Side chats: hidden forks that ask about a thread beside it, without being part of it.

  One is made by `thread.fork` with `sideChat: true` (`HalC2.Orchestration.Fork`) and is
  a thread like any other from there, working in its parent's checkout. What sets it
  apart is asked here: it is in no list of its own, its parent's row names it
  (`HalC2.Shell`), its first message brings its agent what the parent did since the point it
  was forked at (`digest/1`), and it goes with its parent.
  """

  alias HalC2.{Orchestration, Shell, StreamState}
  alias HalC2.Orchestration.AwaitedWorktree

  # The most characters of the digest, with its tags and what frames it.
  @max_chars 8_000
  # What the user asked of the run in progress is kept whatever comes after it, cut here.
  @max_request 2_000
  @max_message 2_000
  @max_call 240
  # The parts of a turn that act, rather than only read or say something.
  @acts ~w(command_execution file_change dynamic_tool subagent)
  @going ~w(preparing starting running waiting)
  @truncated "- Earlier items truncated."

  @doc "Whether a thread, or its shell row, is a side chat."
  @spec side_chat?(map | nil) :: boolean
  def side_chat?(%{"lineage" => %{"sideChat" => true}}), do: true
  def side_chat?(_thread), do: false

  @doc "The id of the thread a side chat is beside; nil for any other thread."
  @spec parent(map | nil) :: String.t() | nil
  def parent(thread), do: if(side_chat?(thread), do: thread["lineage"]["parentThreadId"])

  @handoff "context-handoff:side-chat:"

  @doc "The id of the handoff recording what the side chat's run `run_id` was told of its parent."
  @spec handoff_id(String.t()) :: String.t()
  def handoff_id(run_id), do: @handoff <> run_id

  @doc "Whether a recorded handoff is one of those, in a copy of the side chat too."
  @spec handoff?(map) :: boolean
  def handoff?(handoff), do: String.starts_with?(handoff["id"] || "", @handoff)

  @doc "Why no side chat can be started from `thread`, whose stream is at `state`, or nil."
  @spec refusal(StreamState.t(), map) :: String.t() | nil
  def refusal(state, thread) do
    cond do
      side_chat?(thread) ->
        "A side chat cannot have a side chat of its own."

      get_in(thread, ["lineage", "relationshipToParent"]) == "subagent" ->
        "A subagent's thread cannot have a side chat. Start one from the thread it works for."

      thread["moving"] != nil or thread["movedTo"] != nil ->
        "#{thread["title"]} is moving to another machine. Start the side chat there."

      # A thread imported from elsewhere has messages and no run.
      StreamState.list(state, "run") == [] and StreamState.list(state, "message") == [] ->
        "#{thread["title"]} has no messages yet. Send it one before starting a side chat."

      AwaitedWorktree.missing?(state, thread) ->
        "The worktree of #{thread["title"]} is still being set up. Start the side chat once it is ready."

      true ->
        nil
    end
  end

  @doc "The ids of the side chats of thread `parent_id` on this MC, deleted ones left out."
  @spec of(String.t()) :: [String.t()]
  def of(parent_id),
    do: for({id, row} <- Shell.side_chats(parent_id), row["deletedAt"] == nil, do: id)

  @doc "Deletes the side chats of deleted thread `parent_id`: the recorded work its delete left."
  @spec delete_all(String.t()) :: :ok | {:retry, String.t()}
  def delete_all(parent_id) do
    Enum.reduce(of(parent_id), :ok, fn id, result ->
      command = %{
        "type" => "thread.delete",
        "commandId" => "side-chat-delete:#{id}",
        "threadId" => id
      }

      case Orchestration.dispatch(command) do
        {:ok, _} -> result
        {:error, reason} -> {:retry, "side chat #{id} was not deleted: #{inspect(reason)}"}
      end
    end)
  end

  @doc "Whether run `run` of `thread` can be brought back: a side chat's own, not its parent's."
  @spec answered(StreamState.t(), map, map) :: :ok | {:error, String.t()}
  def answered(state, thread, run) do
    if not side_chat?(thread) or run in own_runs(state),
      do: :ok,
      else: {:error, "This side chat has no answer to bring back yet."}
  end

  @doc """
  What the parent's row says of its side chats (`sideChats`), from their rows as
  `{id, row}`: enough to list each, its own tags, which a client may hide it by, and what
  it waits on the user for. Oldest first,
  deleted ones left out.
  """
  @spec listed([{String.t(), map}]) :: [map]
  def listed(rows), do: Enum.reduce(rows, [], &listed(&2, &1))

  @doc "`listed`, a parent's `sideChats`, as the side chat of a changed row leaves it."
  @spec listed([map] | nil, {String.t(), map}) :: [map]
  def listed(listed, {id, row}) do
    others = Enum.reject(listed || [], &(&1["threadId"] == id))

    if row["deletedAt"] == nil,
      do: Enum.sort_by([summary(id, row) | others], &{&1["createdAt"] || "", &1["threadId"]}),
      else: others
  end

  defp summary(id, row) do
    requests = row["pendingRuntimeRequests"] || List.wrap(row["pendingRuntimeRequest"])

    %{
      "threadId" => id,
      "title" => row["title"],
      "createdAt" => row["createdAt"],
      "pendingRuntimeRequests" => requests
    }
    |> Map.merge(Map.take(row, ["tags"]))
  end

  @doc "The runs a side chat (any fork) started itself: those after the ones it was made with."
  @spec own_runs(StreamState.t()) :: [map]
  def own_runs(state) do
    thread = state |> StreamState.list("thread") |> List.first()
    from = forked_ordinal(state, thread)
    state |> StreamState.list("run") |> Enum.filter(&((&1["ordinal"] || 0) > from))
  end

  @doc """
  Whether side chat `id` may have touched the files it shares with its parent: a turn of
  its own is going on, or one ran a command, changed a file, called a tool or had a
  subagent. A turn it rewound since counts, as its files were not put back.
  """
  @spec touched?(String.t()) :: boolean
  def touched?(id) do
    HalC2.Streams.read(id, fn state ->
      runs = own_runs(state)

      Enum.any?(runs, &(&1["status"] in @going)) or
        state
        |> StreamState.run_rows(Enum.map(runs, & &1["id"]))
        |> Enum.any?(&match?({"turn-item", _, %{"type" => type}} when type in @acts, &1))
    end)
  end

  @doc """
  What the agent of side chat `thread` is told with its first message: that it is beside its
  parent, and what that thread did since the run it was forked from (all it did, when it
  was forked from none), newest kept, with the message of the run in progress whatever is
  cut.
  """
  @spec digest(map) :: String.t()
  def digest(thread) do
    {parent_id, forked_run} = {parent(thread), get_in(thread, ["forkedFrom", "runId"])}
    {request, lines} = HalC2.Streams.read(parent_id, &activity(&1, forked_run))

    head =
      "<side_chat>\nYou are in a side chat beside the main thread. The main thread may still be " <>
        "running in the same worktree. Answer the user's questions; do not continue or redo the " <>
        "main thread's task."

    foot =
      "\n\nThis was read when the message was sent. For the main thread as it is now, call " <>
        "hal_c2_thread_read with threadId #{parent_id}.\n</side_chat>"

    title = "\n\nMain thread activity since this side chat's starting point:"
    room = @max_chars - String.length(head <> title <> foot)

    case newest(request, lines, room) do
      [] -> head <> foot
      lines -> head <> title <> Enum.map_join(lines, &("\n" <> &1)) <> foot
    end
  end

  # The parent's `{request, lines}` since `forked_run`, oldest first: `request` is the line
  # of the message its run in progress answers, which is in `lines` too. A message still in
  # the queue, or taken back from it, was never the agent's.
  defp activity(state, forked_run) do
    from = (StreamState.fetch(state, "run", forked_run) || %{})["ordinal"] || 0

    runs =
      state
      |> StreamState.list("run")
      |> Enum.filter(
        &((&1["ordinal"] || 0) > from and &1["status"] not in ~w(queued rolled_back) and
            not (&1["status"] == "cancelled" and &1["startedAt"] == nil))
      )

    running =
      runs
      |> Enum.filter(&(&1["status"] in @going))
      |> Enum.max_by(& &1["ordinal"], fn -> %{} end)

    order = Map.new(runs, &{&1["id"], &1["ordinal"]})
    openers = Map.new(runs, &{&1["id"], &1["userMessageId"]})

    lines =
      state
      |> StreamState.run_rows(Map.keys(order))
      |> Enum.flat_map(&line/1)
      # The message that opened a run comes before what the run did.
      |> Enum.sort_by(fn {run, at, id, _text} -> {order[run], id != openers[run], at} end)

    asked = running["userMessageId"]

    request =
      Enum.find_value(lines, fn {_run, _at, id, text} -> if id == asked, do: text end)

    {request, Enum.map(lines, &elem(&1, 3))}
  end

  # A row as `{run, at, id, text}`, if the digest has it.
  defp line({"message", id, %{"text" => text, "runId" => run} = message}) when is_binary(text) do
    {words, _captured} =
      if message["role"] == "user",
        do: HalC2.ComposerContext.for_history(text, message["context"], & &1),
        else: {HalC2.ComposerContext.plain_citations(text), ""}

    case String.trim(words) do
      "" -> []
      words -> [{run, message["createdAt"] || "", id, said(message, words)}]
    end
  end

  defp line({"turn-item", id, %{"type" => type, "runId" => run} = item}) do
    case call(type, item) do
      nil ->
        []

      text ->
        status = if item["status"] in [nil, "completed"], do: "", else: " (#{item["status"]})"
        [{run, item["startedAt"] || "", id, "- #{one_line(text)}#{status}"}]
    end
  end

  defp line(_row), do: []

  defp said(message, words) do
    who =
      cond do
        message["role"] != "user" -> "Assistant"
        message["notification"] != nil -> "Notice"
        message["createdBy"] == "agent" or message["senderThreadId"] != nil -> "Another agent"
        true -> "User"
      end

    limit = if message["role"] == "user", do: @max_request, else: @max_message
    "- #{who}: #{cut(words, limit)}"
  end

  defp call("command_execution", %{"input" => input}), do: "Command: #{input}"

  defp call("file_change", item) do
    paths = for %{"path" => path} <- List.wrap(item["changes"]), is_binary(path), do: path
    "File change: #{Enum.join(if(paths == [], do: [item["fileName"]], else: paths), ", ")}"
  end

  defp call("file_search", item), do: "File search: #{item["pattern"]}"
  defp call("web_search", item), do: "Web search: #{Enum.join(item["patterns"] || [], ", ")}"
  defp call("subagent", item), do: "Subagent: #{item["prompt"]}"

  defp call("dynamic_tool", item) do
    input = item["input"]
    input = if is_binary(input) or input == nil, do: input, else: JSON.encode!(input)
    "Tool call: #{item["toolName"] || "tool"} #{input}"
  end

  defp call(_type, _item), do: nil

  # The newest of `lines` that fit in `room` characters, oldest first, after the request of
  # the run in progress when it is among those left out.
  defp newest(request, lines, room) do
    size = &(String.length(&1) + 1)
    # Room for the request is kept until it is reached.
    held = if request, do: size.(request), else: 0
    room = room - size.(@truncated)

    {kept, _left, _held} =
      lines
      |> Enum.reverse()
      |> Enum.reduce_while({[], room, held}, fn line, {kept, left, held} ->
        held = if line == request, do: 0, else: held

        if size.(line) <= left - held,
          do: {:cont, {[line | kept], left - size.(line), held}},
          else: {:halt, {kept, left, held}}
      end)

    cond do
      length(kept) == length(lines) -> kept
      request == nil or request in kept -> [@truncated | kept]
      true -> [request, @truncated | kept]
    end
  end

  defp one_line(text), do: text |> String.split() |> Enum.join(" ") |> cut(@max_call)

  defp cut(text, limit),
    do: if(String.length(text) > limit, do: String.slice(text, 0, limit - 3) <> "...", else: text)

  defp forked_ordinal(state, thread) do
    case thread["forkedFrom"] do
      %{"runId" => run} -> (StreamState.fetch(state, "run", run) || %{})["ordinal"] || 0
      _ -> 0
    end
  end
end
