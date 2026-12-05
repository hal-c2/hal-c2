defmodule HalC2.Flows.GitHubEvents do
  @moduledoc """
  What is new in a GitHub repository and who hears it, as pure data work
  (`HalC2.Flows.GitHubPoll` holds the process and the `gh` calls).

  A repository's watch is `%{"cursor" => cursor, "members" => %{member => since}}`.
  The cursor holds GitHub's own increasing ids, not times: the highest issue or
  pull request number seen (one sequence for both), comment id and issue event
  id, plus `"at"`, the newest time seen, which only narrows the next ask. So an
  event is new exactly when its id passes the cursor, whatever the clocks say.

  A member is one armed trigger node (`member/2`) and `since` the moment it
  joined: when its flow was turned on, not when the MC last started. It hears
  only events at or after that, so turning a flow on never starts it for what
  already happened, and one turned off (it leaves) and on again starts over
  from now. A watch with no members is dropped, and a first look at a
  repository (no cursor) relies on `since` alone.
  """

  @doc "The member key of a trigger node in a watch."
  def member(flow_id, node_id), do: "#{flow_id} #{node_id}"

  @doc "The flow of a member key."
  def member_flow(member), do: member |> String.split(" ", parts: 2) |> hd()

  @doc "A watch with nobody in it yet."
  def watch, do: %{"cursor" => nil, "members" => %{}}

  @doc "Adds a member from `since` (an ISO 8601 time); one already in keeps its own."
  def join(watch, member, since),
    do: update_in(watch, ["members"], &Map.put_new(&1 || %{}, member, since))

  @doc "Takes a member out."
  def leave(watch, member), do: update_in(watch, ["members"], &Map.delete(&1 || %{}, member))

  @doc "The earliest moment any member listens from, or nil with none."
  def floor(watch) do
    watch["members"] |> Map.values() |> Enum.min_by(&unix/1, fn -> nil end)
  end

  # --- GitHub's answers ------------------------------------------------------------------

  @doc "An issue or pull request as a flow sees it, from the REST answer."
  def item(raw, repository) when is_map(raw) do
    %{
      "kind" => if(is_map(raw["pull_request"]), do: "pullRequest", else: "issue"),
      "repository" => repository,
      "number" => raw["number"],
      "title" => raw["title"] || "",
      "body" => raw["body"] || "",
      "url" => raw["html_url"],
      "state" => raw["state"],
      "labels" => labels(raw["labels"]),
      "author" => get_in(raw, ["user", "login"]),
      "createdAt" => raw["created_at"],
      "updatedAt" => raw["updated_at"]
    }
  end

  @doc "A comment as a flow sees it, from the REST answer; its number is its item's."
  def comment(raw, repository) when is_map(raw) do
    %{
      "id" => raw["id"],
      "repository" => repository,
      "number" => issue_number(raw["issue_url"]),
      "body" => raw["body"] || "",
      "url" => raw["html_url"],
      "author" => get_in(raw, ["user", "login"]),
      "createdAt" => raw["created_at"],
      "updatedAt" => raw["updated_at"]
    }
  end

  @doc """
  A label put on an issue or pull request, from one of the repository's issue
  events (`/issues/events`, which carries the item); nil for any other event.
  """
  def labelled(%{"event" => "labeled", "issue" => %{} = issue} = raw, repository) do
    %{
      "id" => raw["id"],
      "label" => get_in(raw, ["label", "name"]),
      "item" => item(issue, repository),
      "at" => raw["created_at"]
    }
  end

  def labelled(_raw, _repository), do: nil

  @doc "An item known only by its number, for a comment whose item GitHub did not send."
  def bare(repository, number) do
    %{
      "kind" => nil,
      "repository" => repository,
      "number" => number,
      "title" => "",
      "body" => "",
      "url" => nil,
      "state" => nil,
      "labels" => [],
      "author" => nil,
      "createdAt" => nil,
      "updatedAt" => nil
    }
  end

  # --- what is new -----------------------------------------------------------------------

  @doc """
  The events in one look (`items`, `comments` and `labels` from `item/2`,
  `comment/2` and `labelled/2`), oldest first, and the cursor to keep. Without
  a cursor everything handed in counts, for `hears/2` to sort by time.
  """
  def derive(cursor, items, comments, labels) do
    cursor = cursor || %{}
    by_number = Map.new(items, &{&1["number"], &1})
    repository = Enum.find_value(items ++ comments, & &1["repository"])

    opened =
      for item <- items, past?(item["number"], cursor["number"]) do
        event("opened", item, nil, nil, item["createdAt"])
      end

    commented =
      for comment <- comments, past?(comment["id"], cursor["comment"]) do
        item = by_number[comment["number"]] || bare(repository, comment["number"])
        event("commented", item, nil, comment, comment["createdAt"])
      end

    labelled =
      for label <- labels, past?(label["id"], cursor["event"]) do
        event("labelled", label["item"], label["label"], nil, label["at"])
        |> Map.put("id", label["id"])
      end

    events =
      (opened ++ commented ++ labelled)
      |> Enum.sort_by(&{unix(&1["at"]) || 0, &1["number"] || 0, rank(&1["kind"])})

    next = %{
      "number" => highest(cursor["number"], Enum.map(items, & &1["number"])),
      "comment" => highest(cursor["comment"], Enum.map(comments, & &1["id"])),
      "event" => highest(cursor["event"], Enum.map(labels, & &1["id"])),
      "at" =>
        latest(
          cursor["at"],
          Enum.map(items, & &1["updatedAt"]) ++
            Enum.map(comments, & &1["updatedAt"]) ++ Enum.map(labels, & &1["at"])
        )
    }

    {events, next}
  end

  @doc "Whether `event` happened at or after `since`, so a member joined then hears it."
  def heard_since?(%{"at" => at}, since) do
    case {unix(at), unix(since)} do
      {at, since} when is_integer(at) and is_integer(since) -> at >= since
      _ -> false
    end
  end

  @doc "Puts the item an event is about, once fetched on its own."
  def with_item(event, item), do: %{event | "item" => item}

  defp event(kind, item, label, comment, at) do
    %{
      "type" => "github." <> kind,
      "kind" => kind,
      "repository" => item["repository"],
      "number" => item["number"],
      "item" => item,
      "label" => label,
      "comment" => comment,
      "at" => at
    }
  end

  # Within one second an item opens before anything happens to it.
  defp rank("opened"), do: 0
  defp rank("labelled"), do: 1
  defp rank(_kind), do: 2

  defp past?(id, nil), do: is_integer(id)
  defp past?(id, seen) when is_integer(id), do: id > seen
  defp past?(_id, _seen), do: false

  defp highest(seen, ids),
    do: [seen | ids] |> Enum.filter(&is_integer/1) |> Enum.max(fn -> nil end)

  defp latest(seen, times) do
    [seen | times] |> Enum.filter(&unix/1) |> Enum.max_by(&unix/1, fn -> nil end)
  end

  @doc "Seconds since the epoch of an ISO 8601 time, or nil."
  def unix(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _} -> DateTime.to_unix(time)
      _ -> nil
    end
  end

  def unix(_at), do: nil

  defp labels(labels) when is_list(labels) do
    for label <- labels do
      cond do
        is_map(label) -> label["name"]
        is_binary(label) -> label
        true -> nil
      end
    end
    |> Enum.reject(&is_nil/1)
  end

  defp labels(_labels), do: []

  defp issue_number(url) when is_binary(url) do
    case Regex.run(~r{/issues/(\d+)$}, url) do
      [_, number] -> String.to_integer(number)
      _ -> nil
    end
  end

  defp issue_number(_url), do: nil
end
