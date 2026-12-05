defmodule HalC2.FlowGitHubPropTest do
  @moduledoc """
  The laws of a GitHub watch (`HalC2.Flows.GitHubEvents`), over any run of
  trigger nodes joining and leaving one repository while issues open, gain
  labels and get comments, with looks in between, as `HalC2.Flows.GitHubPoll`
  makes them:

    * no member hears the same happening twice (receipt keys from
      `HalC2.Flows.Nodes.GitHub.key/2` never repeat for a member);
    * no member hears what happened before it joined;
    * a member hears everything that happened while it was in, once a look
      follows.

  The watch is pure data, so the run is a plain list of commands folded over a
  model repository; GitHub answers a look with every row changed since the
  watch's cursor time, less the same overlap the poll asks for.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Flows.GitHubEvents
  alias HalC2.Flows.Nodes.GitHub

  @repository "acme/widgets"
  @repo %{"key" => "github.com/acme/widgets"}
  @members ["flow-a node", "flow-b node"]
  @overlap_s 600

  # --- commands ------------------------------------------------------------------------

  defp command do
    frequency([
      {2, {:join, elements(@members)}},
      {1, {:leave, elements(@members)}},
      {3, :open},
      {3, {:comment, integer(1, 4)}},
      {3, {:label, integer(1, 4), elements(["bug", "docs"])}},
      {4, :look}
    ])
  end

  # --- the model repository ---------------------------------------------------------------

  # One second per command, as the poll truncates its clock to the second.
  defp at(second), do: DateTime.from_unix!(1_767_225_600 + second) |> DateTime.to_iso8601()

  defp initial do
    %{
      clock: 0,
      items: %{},
      comments: [],
      events: [],
      ids: 0,
      watch: GitHubEvents.watch(),
      heard: %{},
      # {member, key, at} for each happening, as it should be heard.
      happened: []
    }
  end

  defp step(state, command) do
    state = %{state | clock: state.clock + 1}
    apply_command(state, command)
  end

  defp apply_command(state, {:join, member}) do
    %{state | watch: GitHubEvents.join(state.watch, member, at(state.clock))}
  end

  defp apply_command(state, {:leave, member}) do
    watch = GitHubEvents.leave(state.watch, member)
    # The poll drops a watch nobody is in, cursor and all.
    %{state | watch: if(watch["members"] == %{}, do: GitHubEvents.watch(), else: watch)}
  end

  defp apply_command(state, :open) do
    number = map_size(state.items) + 1

    item = %{
      "number" => number,
      "title" => "Thing #{number}",
      "labels" => [],
      "user" => %{"login" => "dana"},
      "created_at" => at(state.clock),
      "updated_at" => at(state.clock)
    }

    put_in(state.items[number], item)
    |> happen("github:#{@repo["key"]}:#{number}:opened")
  end

  defp apply_command(state, {:comment, which}) do
    case Map.fetch(state.items, which) do
      {:ok, _item} ->
        state = %{state | ids: state.ids + 1}

        comment = %{
          "id" => state.ids,
          "body" => "Hi",
          "issue_url" => "https://api.github.com/repos/#{@repository}/issues/#{which}",
          "user" => %{"login" => "dana"},
          "created_at" => at(state.clock),
          "updated_at" => at(state.clock)
        }

        %{state | comments: [comment | state.comments]}
        |> touch(which)
        |> happen("github:#{@repo["key"]}:#{which}:commented:#{state.ids}")

      :error ->
        state
    end
  end

  defp apply_command(state, {:label, which, label}) do
    case Map.fetch(state.items, which) do
      {:ok, item} ->
        state = %{state | ids: state.ids + 1}
        item = %{item | "labels" => Enum.uniq(item["labels"] ++ [%{"name" => label}])}

        event = %{
          "id" => state.ids,
          "event" => "labeled",
          "label" => %{"name" => label},
          "issue" => item,
          "created_at" => at(state.clock)
        }

        %{state | events: [event | state.events]}
        |> put_in([:items, which], item)
        |> touch(which)
        |> happen("github:#{@repo["key"]}:#{which}:labelled:#{state.ids}")

      :error ->
        state
    end
  end

  defp apply_command(state, :look), do: look(state)

  defp touch(state, number), do: put_in(state.items[number]["updated_at"], at(state.clock))

  defp happen(state, key) do
    happened = for {member, _} <- state.watch["members"], do: {member, key}
    %{state | happened: happened ++ state.happened}
  end

  # A look as the poll makes it: GitHub sends what changed since the cursor's
  # time (less the overlap), every member hears what came at or after it joined.
  defp look(%{watch: %{"members" => members}} = state) when members == %{}, do: state

  defp look(state) do
    from =
      GitHubEvents.unix(state.watch["cursor"]["at"] || GitHubEvents.floor(state.watch)) -
        @overlap_s

    fresh? = fn row, field -> GitHubEvents.unix(row[field]) >= from end

    items =
      for {_, raw} <- state.items,
          fresh?.(raw, "updated_at"),
          do: GitHubEvents.item(raw, @repository)

    comments =
      for raw <- state.comments,
          fresh?.(raw, "updated_at"),
          do: GitHubEvents.comment(raw, @repository)

    labels = Enum.map(state.events, &GitHubEvents.labelled(&1, @repository))

    {events, cursor} = GitHubEvents.derive(state.watch["cursor"], items, comments, labels)

    heard =
      for event <- events,
          {member, since} <- state.watch["members"],
          GitHubEvents.heard_since?(event, since),
          reduce: state.heard do
        heard ->
          key = GitHub.key(@repo, event)

          Map.update(
            heard,
            member,
            [{key, event["at"], since}],
            &[{key, event["at"], since} | &1]
          )
      end

    %{state | watch: %{state.watch | "cursor" => cursor}, heard: heard}
  end

  # --- the laws -------------------------------------------------------------------------

  property "every member hears each happening while it is in exactly once, and none before" do
    forall commands <- list(command()) do
      state = commands |> Enum.reduce(initial(), &step(&2, &1)) |> step(:look)

      for {_member, heard} <- state.heard do
        keys = Enum.map(heard, &elem(&1, 0))
        assert keys == Enum.uniq(keys), "heard twice: #{inspect(keys -- Enum.uniq(keys))}"

        for {key, at, since} <- heard do
          assert GitHubEvents.unix(at) >= GitHubEvents.unix(since),
                 "#{key} came before its member joined"
        end
      end

      # What happened while a member was in, and it still is at the last look,
      # it heard (the node's settings filter later, in `hears?`).
      for {member, key} <- state.happened, Map.has_key?(state.watch["members"], member) do
        since = state.watch["members"][member]
        heard = Map.get(state.heard, member, []) |> Enum.map(&elem(&1, 0))

        if happened_since?(state, key, since) do
          assert key in heard, "#{member} never heard #{key}"
        end
      end

      true
    end
  end

  # Whether the happening behind `key` came at or after `since` (a member that
  # left and came back hears only from its new `since`).
  defp happened_since?(state, key, since) do
    second =
      case String.split(key, ":") do
        [_, _, number, "opened"] ->
          state.items[String.to_integer(number)]["created_at"]

        [_, _, _, "commented", id] ->
          Enum.find(state.comments, &("#{&1["id"]}" == id))["created_at"]

        [_, _, _, "labelled", id] ->
          Enum.find(state.events, &("#{&1["id"]}" == id))["created_at"]
      end

    GitHubEvents.unix(second) >= GitHubEvents.unix(since)
  end
end
