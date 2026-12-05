defmodule HalC2.Flows.GitHubEvents do
  @moduledoc """
  What is new in a GitHub repository, as pure data work (`HalC2.Flows.GitHubPoll`
  holds the process and the `gh` calls).

  A repository's cursor holds GitHub's own increasing ids, not times: the
  highest issue or pull request number seen (one sequence for both), comment
  id and issue event id. So an event is new exactly when its id passes the
  cursor, whatever the clocks say. Each trigger node hears only events at or
  after the moment it was armed (`heard_since?/2`), so turning a flow on never
  starts it for what already happened.
  """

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
  `comment/2` and `labelled/2`) whose ids pass `cursor`, oldest first. Without
  a cursor everything handed in counts, for `heard_since?/2` to sort by time.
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

    (opened ++ commented ++ labelled)
    |> Enum.sort_by(&{unix(&1["at"]) || 0, &1["number"] || 0, rank(&1["kind"])})
  end

  @doc "Whether `event` happened at or after `since`, so a node armed then hears it."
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
