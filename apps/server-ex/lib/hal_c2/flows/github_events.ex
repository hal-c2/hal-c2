defmodule HalC2.Flows.GitHubEvents do
  @moduledoc """
  What is new in a GitHub repository, as pure data work (`HalC2.Flows.GitHubPoll`
  holds the process and the `gh` calls).

  A look reads the rows GitHub changed since its cursor, oldest change first:
  an item opened, a pull request pushed to, a comment written and a label put on
  are events of those rows, each at the time GitHub gives it. Each trigger node
  hears only events at or after the moment it was armed (`heard_since?/2`), so
  turning a flow on never starts it for what already happened.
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
  A label put on `item` (from `item/2`), from one of its issue events
  (`/issues/<number>/events`); nil for any other event.
  """
  def labelled(%{"event" => "labeled"} = raw, item) do
    %{
      "id" => raw["id"],
      "label" => get_in(raw, ["label", "name"]),
      "item" => item,
      "at" => raw["created_at"]
    }
  end

  def labelled(_raw, _item), do: nil

  @doc """
  A pull request whose head moved to a new commit (`pushed`), from its pull
  request REST answer (`/pulls/<number>`); nil when the answer names no head commit.
  """
  def pushed(%{"head" => %{"sha" => sha}} = raw, item) when is_binary(sha) and sha != "" do
    %{
      "headSha" => sha,
      "item" => item,
      "at" => raw["updated_at"] || item["updatedAt"]
    }
  end

  def pushed(_raw, _item), do: nil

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
  The events of one look, oldest first: the items it read opening (`opened`),
  the comments, the labels and the pull request pushes (`item/2`, `comment/2`,
  `labelled/2` and `pushed/2`). `known`: the items the look read, which a comment
  may be on.
  """
  def derive(opened, comments, labels, known \\ [], pushes \\ []) do
    by_number = Map.new(known ++ opened, &{&1["number"], &1})
    repository = Enum.find_value(opened ++ comments, & &1["repository"])

    opened =
      for item <- opened do
        event("opened", item, nil, nil, item["createdAt"])
      end

    commented =
      for comment <- comments do
        item = by_number[comment["number"]] || bare(repository, comment["number"])
        event("commented", item, nil, comment, comment["createdAt"])
      end

    labelled =
      for label <- labels do
        event("labelled", label["item"], label["label"], nil, label["at"])
        |> Map.put("id", label["id"])
      end

    pushed =
      for push <- pushes do
        event("pushed", push["item"], nil, nil, push["at"])
        |> Map.put("headSha", push["headSha"])
      end

    (opened ++ commented ++ labelled ++ pushed)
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
  defp rank("pushed"), do: 1
  defp rank("labelled"), do: 2
  defp rank(_kind), do: 3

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
