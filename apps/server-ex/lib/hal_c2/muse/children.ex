defmodule HalC2.Muse.Children do
  @moduledoc """
  The subagents and workflows a Muse session runs, from Muse's items alone: which are
  live and under which ids, what each was asked and says, and what ends it.

  A child belongs to the Muse turn whose item it is, and one still running when that
  turn completes goes on after it (Muse reports it under the turn it came from). A turn
  that is stopped or fails ends its children, and the host's end ends them all. An ended
  child is never heard of again. `HalC2.Muse.ThreadRuntime` shows the changes, each
  naming its child by a `key` the thread's records use too.
  """

  # Ended children kept to know their late items by: what comes late comes soon.
  @kept 128
  @kinds ~w(subagent workflow)

  @type key :: String.t()
  @type status :: String.t()
  @type owner :: %{run: String.t(), turn: String.t()}
  @type change ::
          {:started, key, map}
          | {:prompt, key, String.t()}
          | {:progress, key, String.t()}
          | {:agent, key, map}
          | {:ended, key, status, String.t() | nil}
  @type t :: %{live: %{key => map}, ended: [map]}

  @doc "The kinds of Muse's items that are children."
  def kinds, do: @kinds

  @spec new() :: t
  def new, do: %{live: %{}, ended: []}

  @doc "Whether `item` is of a live child; without an item, whether any child is live."
  def live?(children), do: children.live != %{}
  def live?(children, item), do: match?({:live, _}, find(children, item, nil))

  @doc """
  Takes in a child's `item`, seen as the turn `owner` runs, or nil for an item of no turn
  that does: that one may only be news of a child already live.
  """
  @spec hear(t, map, owner | nil) :: {t, [change]}
  def hear(children, %{"itemId" => id} = item, owner) do
    case find(children, item, owner) do
      {:live, key} ->
        child = children.live[key]

        if (child.items[id] || -1) >= revision(item),
          do: {children, []},
          else: revise(children, key, child, item, [])

      nil when owner != nil ->
        key = free_key(children, owner, id)
        task = task(item)

        child = %{
          turn: owner.turn,
          # The item ids Muse has named it by, each with the revision last seen, and the
          # ids of its session.
          items: %{},
          names: [],
          prompt: task["prompt"],
          progress: nil,
          # A workflow's agents by id: `%{index, title, status, result}`.
          agents: %{},
          # What it answered under a status Muse is not known to run or end one with:
          # nil while its status is known, else `{answer | nil}`.
          unsure: nil
        }

        revise(children, key, child, item, [{:started, key, task}])

      _ ->
        {children, []}
    end
  end

  @doc """
  Muse's `turns` ended as `status`. A completed turn leaves its children running, but for
  one last seen in a status Muse is not known to run or end one with: that may have been
  its end, so it ends interrupted with what it answered. Any other end ends them all.
  """
  @spec turn_over(t, [String.t()], status) :: {t, [change]}
  def turn_over(children, turns, "completed"),
    do: finish(children, &(&1.turn in turns and &1.unsure != nil), "interrupted")

  def turn_over(children, turns, status), do: finish(children, &(&1.turn in turns), status)

  @doc "The host that ran the children is gone: every live one ends as `status`."
  @spec settle(t, status) :: {t, [change]}
  def settle(children, status), do: finish(children, fn _ -> true end, status)

  @doc """
  Whether the child behind a request's `subagentOrigin` is live, `:ended`, or
  `:unknown`: Muse names it by the subagent's id, its session's or a workflow agent's.
  """
  @spec asker(t, term) :: :live | :ended | :unknown
  def asker(children, origin) do
    named = if is_map(origin), do: Map.values(origin), else: [origin]
    known? = fn ids -> Enum.any?(named, &(&1 in ids)) end

    cond do
      Enum.any?(children.live, fn {_key, child} -> known?.(ids(child)) end) -> :live
      Enum.any?(children.ended, &known?.(&1.ids)) -> :ended
      true -> :unknown
    end
  end

  # An item id is its turn's own, so a turn tells apart two children under one; an item
  # that names no turn is the running turn's child, else any live one's. A child Muse
  # names by another item, live or ended, is known by its session.
  defp find(children, %{"itemId" => id} = item, owner) do
    turn = item["turnId"] || (owner && owner.turn)
    names = names(item)

    live =
      for {key, child} <- children.live,
          Map.has_key?(child.items, id) or Enum.any?(names, &(&1 in child.names)),
          do: {key, child.turn}

    cond do
      own = Enum.find(live, fn {_key, of} -> of == turn end) ->
        {:live, elem(own, 0)}

      Enum.any?(
        children.ended,
        &(&1.turn == turn and Enum.any?([id | names], fn n -> n in &1.ids end))
      ) ->
        :ended

      item["turnId"] == nil and live != [] ->
        {:live, live |> hd() |> elem(0)}

      true ->
        nil
    end
  end

  # Two turns of Muse's one run shows may both have the item id.
  defp free_key(children, owner, id) do
    key = "#{owner.run}:#{id}"

    if Map.has_key?(children.live, key) or Enum.any?(children.ended, &(&1.key == key)),
      do: "#{owner.run}:#{owner.turn}:#{id}",
      else: key
  end

  defp revise(children, key, child, item, changes) do
    {child, said} = progressed(child, key, item)
    {child, agents} = agents(child, key, item)

    child = %{
      child
      | items: Map.put(child.items, item["itemId"], revision(item)),
        names: Enum.uniq(child.names ++ names(item)),
        unsure: if(status(item) == :unknown, do: {result(item)})
    }

    children = put_in(children.live[key], child)
    changes = changes ++ said ++ agents

    case status(item) do
      open when open in ["running", :unknown] ->
        {children, changes}

      status ->
        answer = if status == "completed", do: answer(item), else: result(item)
        {over(children, key), changes ++ [{:ended, key, status, answer}]}
    end
  end

  defp finish(children, ends?, status) do
    for {key, child} <- Enum.sort(children.live), ends?.(child), reduce: {children, []} do
      {children, changes} ->
        answer = with {answer} <- child.unsure, do: answer
        {over(children, key), changes ++ [{:ended, key, status, answer}]}
    end
  end

  defp over(children, key) do
    {child, live} = Map.pop!(children.live, key)
    ended = %{key: key, turn: child.turn, ids: ids(child)}
    %{children | live: live, ended: Enum.take([ended | children.ended], @kept)}
  end

  defp ids(child), do: Map.keys(child.items) ++ child.names ++ Map.keys(child.agents)

  defp names(item),
    do: Enum.filter([item["subagentId"], item["childSessionId"]], &is_binary/1)

  defp revision(item), do: item["revision"] || 0

  # A status not seen before is taken as still running, not as a failure that would drop
  # the answer after it. One whose result is ready has answered.
  defp status(%{"status" => "inProgress", "controlStatus" => "resultReady"} = item),
    do: if(answer(item), do: "completed", else: "running")

  defp status(%{"status" => "inProgress"}), do: "running"
  defp status(%{"status" => status}) when status in ~w(completed failed cancelled), do: status
  defp status(%{"status" => "canceled"}), do: "cancelled"
  defp status(_item), do: :unknown

  # What Muse says the child is doing: its one-line summary. Its control state
  # ("starting", "resultReady") is protocol, not progress; the item's status shows it runs.
  # A child started without a task (the started item named no objective and said nothing
  # yet) has the first thing Muse says it is doing for one.
  defp progressed(child, key, item) do
    progress = text(item["fallbackText"])

    {child, prompt} =
      if progress != nil and child.prompt == "",
        do: {%{child | prompt: progress}, [{:prompt, key, progress}]},
        else: {child, []}

    if progress != nil and progress != child.progress,
      do: {%{child | progress: progress}, prompt ++ [{:progress, key, progress}]},
      else: {child, prompt}
  end

  # A workflow's agents, each as its latest attempt stands and by the last label it had.
  defp agents(child, key, %{"children" => [_ | _] = listed}) do
    for %{"childId" => id} = agent when is_binary(id) <- listed, reduce: {child, []} do
      {child, changes} ->
        was = child.agents[id] || %{index: map_size(child.agents) + 1, title: nil}
        title = text(agent["label"]) || was.title || "Agent #{was.index}"
        now = %{index: was.index, title: title, status: agent_status(agent), result: nil}

        now =
          if now.status == "failed",
            do: %{now | result: text(agent["failureReason"]) || text(agent["failureKind"])},
            else: now

        if now == was,
          do: {child, changes},
          else:
            {put_in(child.agents[id], now),
             changes ++ [{:agent, key, now |> Map.delete(:index) |> Map.put(:id, id)}]}
    end
  end

  defp agents(child, _key, _item), do: {child, []}

  # Muse gives an attempt that failed its failure's kind even when it "completed".
  defp agent_status(%{"terminal" => "completed", "failureKind" => kind}) when kind != nil,
    do: "failed"

  defp agent_status(%{"terminal" => "completed"}), do: "completed"
  defp agent_status(%{"terminal" => "cancelled"}), do: "cancelled"
  defp agent_status(%{"terminal" => terminal}) when terminal != nil, do: "failed"
  defp agent_status(%{"status" => "scheduled"}), do: "pending"
  defp agent_status(_agent), do: "running"

  # The first item names the child's task (upstream's Muse adapter takes the child
  # thread's title and prompt from it too), and later ones need not repeat it. The item's
  # fields are Muse's shape of the day: a value of some other shape than the text it has
  # been so far degrades this child, not the turn.
  defp task(%{"kind" => "workflow"} = item) do
    name = text(item["entryId"]) || "Workflow"
    %{"title" => name, "prompt" => name}
  end

  defp task(item) do
    objective = text(item["objective"])

    title =
      if objective,
        do: objective |> String.trim() |> String.split("\n") |> hd() |> String.slice(0, 80),
        else: text(item["role"]) || "Muse agent"

    %{"title" => title, "prompt" => objective || text(item["fallbackText"]) || ""}
  end

  # The answer: the result's text, else its summary. What the child was doing (its
  # `fallbackText`, which the ended item still carries) is its progress, never its answer.
  defp answer(item) do
    result = if is_map(item["result"]), do: item["result"], else: %{}
    Enum.find_value([result["text"], result["summary"], item["finalSummary"]], &text/1)
  end

  # One that did not complete shows Muse's reason and what it answered before it stopped.
  defp result(item) do
    case Enum.filter([text(item["failureReason"]), answer(item)], & &1) do
      [] -> nil
      parts -> Enum.join(parts, "\n")
    end
  end

  defp text(value) when is_binary(value), do: if(String.trim(value) != "", do: value)
  defp text(_value), do: nil
end
