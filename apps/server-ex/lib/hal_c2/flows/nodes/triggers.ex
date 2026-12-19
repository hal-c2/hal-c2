defmodule HalC2.Flows.Nodes.Manual do
  @moduledoc "Starts a run when the user runs the flow; its event is what they gave the run."
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "trigger.manual",
      "label" => "Run by hand",
      "description" => "Starts the flow when you run it.",
      "category" => "trigger",
      "role" => "source",
      "outputs" => [output("event", "Event", "event")]
    })
  end

  @impl true
  def run(_inputs, _config, ctx), do: {:ok, %{"event" => ctx.trigger || %{}}}
end

defmodule HalC2.Flows.Nodes.Schedule do
  @moduledoc """
  Starts a run on a cadence while the flow is on: the flow's timer record
  (`HalC2.ScheduledTasks.put_flow_task/1`) fires it. The cadence is the one
  scheduled tasks have always had (`packages/contracts/src/scheduledTask.ts`):
  an interval, a local time of day on chosen weekdays, or one date and time. A
  `runAt` in the config picks the last and a `timeOfDay` the second, and a
  config holding both is refused, so neither hides the other; otherwise the
  interval is `everyMs` when a client that counts milliseconds set it (the
  scheduled tasks form does), else `everyMinutes`.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "trigger.schedule",
      "label" => "On a schedule",
      "description" =>
        "Starts the flow every so many minutes, at a local time of day, or once at a date and time, while it is on.",
      "category" => "trigger",
      "role" => "source",
      "outputs" => [output("event", "Event", "event")],
      "config" => [
        setting("everyMinutes", "Every (minutes)", "number", %{"default" => 60}),
        setting("timeOfDay", "At (HH:MM)", "text", %{
          "description" =>
            "Run at this local time instead of every so many minutes. Leave it empty for a run once at a date and time."
        }),
        setting("weekdays", "Weekdays", "list", %{
          "description" => "For a time of day: 0 is Sunday, 6 is Saturday. Empty is every day."
        }),
        setting("runAt", "Once at", "text", %{
          "description" =>
            "Run once at this date and time, with its offset, such as 2026-11-03T09:00Z. Leave the time of day empty."
        })
      ]
    })
  end

  @doc "The node's cadence in milliseconds, at least a minute."
  def every_ms(config) do
    minutes =
      case config["everyMinutes"] do
        n when is_number(n) and n >= 1 -> n
        _ -> 60
      end

    round(minutes * 60_000)
  end

  @impl true
  def validate(config) do
    run_at = text(config, "runAt")

    cond do
      # Checked as written, so a signature holding its secret is refused, not
      # read past (`schedule/1` reads only what a signature is).
      is_map(config["webhook"]) ->
        written = Map.put(schedule(config), "signature", config["webhook"]["signature"])

        case HalC2.ScheduledTasks.Webhook.refused(written) do
          nil -> :ok
          message -> {:error, message}
        end

      run_at != nil and run_at(run_at) == nil ->
        {:error,
         "The run time must be a date and time with an offset, such as 2026-11-03T09:00Z."}

      run_at != nil and text(config, "timeOfDay") != nil ->
        {:error,
         "A schedule runs at a time of day or once at a date and time, not both. Clear one of them."}

      run_at != nil ->
        :ok

      true ->
        validate_time(config)
    end
  end

  defp validate_time(config) do
    case text(config, "timeOfDay") do
      nil ->
        :ok

      time ->
        if Regex.match?(~r/^([01]?\d|2[0-3]):([0-5]\d)$/, String.trim(time)),
          do: :ok,
          else: {:error, "The time of day must be HH:MM, such as 09:30."}
    end
  end

  @doc """
  The node's schedule, as a timer record and the scheduled tasks form hold it. A
  `webhook` in the config makes it a webhook's (`HalC2.ScheduledTasks.Webhook`), which
  a request to the task's URL runs rather than the timer.
  """
  def schedule(%{"webhook" => %{} = hook}) do
    %{
      "type" => "webhook",
      # Only what a signature is: its secret is never read from a node.
      "signature" =>
        case hook["signature"] do
          %{} = signature -> Map.take(signature, ~w(header encoding prefix))
          other -> other
        end,
      "filters" => hook["filters"] || [],
      "dedupe" => hook["dedupe"] || %{}
    }
  end

  def schedule(config) do
    case {text(config, "runAt"), text(config, "timeOfDay")} do
      {nil, nil} ->
        %{"type" => "interval", "everyMs" => interval_ms(config)}

      {nil, time} ->
        %{"type" => "fixed_time", "timeOfDay" => time, "weekdays" => weekdays(config)}

      {run_at, _time} ->
        %{"type" => "once", "runAt" => canonical_run_at(run_at)}
    end
  end

  @doc """
  A run time as the MC keeps it, in UTC with milliseconds like
  `Date#toISOString` (`2026-11-03T09:00:00.000Z`), the one form every client's
  contract reads; a value `run_at/1` cannot read comes back as it was.
  """
  def canonical_run_at(value) do
    case run_at(value) do
      %DateTime{microsecond: {us, _}} = at ->
        DateTime.to_iso8601(%{at | microsecond: {div(us, 1000) * 1000, 3}})

      nil ->
        value
    end
  end

  @doc """
  The instant an ISO date and time with an offset names (`2026-11-03T09:00Z`,
  seconds optional), or nil: a time without an offset, an impossible day, or
  one outside the years 0000 to 9999 is no run time.
  """
  def run_at(value) when is_binary(value) do
    value =
      Regex.replace(~r/^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2})(Z|[+-])/, String.trim(value), "\\1:00\\2")

    with {:ok, at, _offset} <- DateTime.from_iso8601(value),
         true <- at.year in 0..9999 do
      at
    else
      _ -> nil
    end
  end

  def run_at(_value), do: nil

  # A count an older MC saved under the minute floor still reads back as it
  # was (the read model keeps it; saving the task again refuses it), so only
  # a missing or unusable one falls back to the minutes.
  defp interval_ms(config) do
    case config["everyMs"] do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> every_ms(config)
    end
  end

  # A list setting may hold the weekday numbers as text; anything else is left out.
  defp weekdays(config) do
    case config["weekdays"] do
      days when is_list(days) ->
        for day <- days,
            n = weekday(day),
            n != nil,
            do: n

      _ ->
        []
    end
  end

  defp weekday(day) when is_integer(day) and day in 0..6, do: day

  defp weekday(day) when is_binary(day) do
    case Integer.parse(String.trim(day)) do
      {n, ""} when n in 0..6 -> n
      _ -> nil
    end
  end

  defp weekday(_day), do: nil

  @impl true
  def run(_inputs, _config, ctx), do: {:ok, %{"event" => ctx.trigger || %{}}}
end

defmodule HalC2.Flows.Nodes.Slack do
  @moduledoc "Starts a run when someone mentions the bot in Slack, in one channel or any."
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "trigger.slack",
      "label" => "Slack mention",
      "description" => "Starts the flow when someone mentions the bot in Slack.",
      "category" => "trigger",
      "role" => "source",
      "outputs" => [
        output("message", "Message", "slackMessage"),
        output("text", "Text", "text")
      ],
      "config" => [
        setting("channel", "Channel", "text", %{
          "description" => "Only mentions in this channel. Empty hears every channel."
        })
      ]
    })
  end

  @doc "Whether the node hears `event`."
  def hears?(config, %{"type" => "slack.mention"} = event) do
    case text(config, "channel") do
      nil -> true
      channel -> channel == event["channel"]
    end
  end

  def hears?(_config, _event), do: false

  @impl true
  def run(_inputs, _config, ctx) do
    event = ctx.trigger || %{}
    {:ok, %{"message" => event, "text" => event["text"] || ""}}
  end
end

defmodule HalC2.Flows.Nodes.McpTool do
  @moduledoc """
  Offers agents a tool in the hal-c2 MCP server while the flow is on. A call starts a
  run with the call's arguments, and the agent gets what the run's tool answer takes.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "trigger.mcpTool",
      "label" => "Tool for agents",
      "description" => "Offers agents a tool; a call starts the flow with its arguments.",
      "category" => "trigger",
      "role" => "source",
      "outputs" => [output("arguments", "Arguments", "json")],
      "config" => [
        setting("name", "Tool name", "text"),
        setting("description", "What it does", "longText"),
        setting("arguments", "Arguments", "list", %{
          "description" => "The names of the text arguments the tool takes."
        })
      ]
    })
  end

  @doc "The tool's name, or nil when the node has none that MCP allows."
  def name(config) do
    with name when is_binary(name) <- text(config, "name"),
         true <- Regex.match?(~r/\A[A-Za-z0-9_-]{1,64}\z/, name),
         do: name,
         else: (_ -> nil)
  end

  @doc "The tool as `tools/list` lists it."
  def tool(config) do
    args =
      case config["arguments"] do
        list when is_list(list) -> Enum.filter(list, &(is_binary(&1) and &1 != ""))
        _ -> []
      end

    %{
      "name" => name(config),
      "description" => text(config, "description", "A tool a HAL-C2 flow offers."),
      "inputSchema" => %{
        "type" => "object",
        "properties" => Map.new(args, &{&1, %{"type" => "string"}}),
        "required" => []
      }
    }
  end

  @impl true
  def run(_inputs, _config, ctx), do: {:ok, %{"arguments" => ctx.trigger || %{}}}
end

defmodule HalC2.Flows.Nodes.Alert do
  @moduledoc """
  Starts a run when the MC decides a thread needs the user (`HalC2.Push`): an agent
  finished, failed, or is waiting on an approval or a question. Its event is the
  alert (`%{"type" => "alert", "due", "activity", "sentAt"}`), the same one the
  running notification channels are handed (`HalC2.Plugins.alert/1`), so a channel
  plugin can carry an alert through a flow of its own — and so can the user.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "trigger.alert",
      "label" => "Agent alert",
      "description" =>
        "Starts the flow when an agent finishes, fails or needs the user, with the alert the MC decided on.",
      "category" => "trigger",
      "role" => "source",
      "outputs" => [output("event", "Alert", "event")]
    })
  end

  @impl true
  def run(_inputs, _config, ctx), do: {:ok, %{"event" => ctx.trigger || %{}}}
end

defmodule HalC2.Flows.Nodes.GitHub do
  @moduledoc """
  Starts a run when an issue or pull request in the repository it names is
  opened, gains a label, or gets a new comment (`HalC2.Flows.GitHubPoll`
  does the watching, once per repository for every flow that watches it).

  It is a core type, not the github plugin's: the MC's GitHub reads are core
  (`HalC2.GitHub`, `HalC2.Issues`, `HalC2.PullRequests`) behind that plugin's
  switch, and a plugin's node types only answer `run/3` — nothing arms a
  plugin source, so one could never fire. With the plugin off the poll says
  so on the flow instead of reading GitHub.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @default_events ~w(opened labelled commented)
  @events ~w(opened labelled commented pushed)
  @part ~r/^[A-Za-z0-9][A-Za-z0-9._-]*$/
  @host ~r/^[A-Za-z0-9][A-Za-z0-9.-]*\.[A-Za-z0-9.-]+$/

  @impl true
  def spec do
    spec(%{
      "type" => "trigger.github",
      "label" => "GitHub",
      "description" =>
        "Starts the flow when an issue or pull request in a GitHub repository is opened, pushed to, gains a label, or gets a new comment.",
      "category" => "trigger",
      "role" => "source",
      "outputs" => [
        output("event", "Event", "event"),
        output("issue", "Issue", "issue"),
        output("pullRequest", "Pull request", "pullRequest"),
        output("comment", "Comment", "json"),
        output("text", "Text", "text")
      ],
      "config" => [
        setting("repository", "Repository", "text", %{
          "description" =>
            "The repository to watch, as owner/name. On another GitHub host, host/owner/name."
        }),
        setting("events", "Events", "list", %{
          "description" =>
            "Which of opened, pushed, labelled and commented start the flow. Empty is opened, labelled and commented."
        }),
        setting("label", "Label", "text", %{
          "description" => "Only issues and pull requests with this label. Empty is any."
        }),
        setting("everyMinutes", "Look every (minutes)", "number", %{"default" => 5})
      ]
    })
  end

  @doc """
  The node's repository: `%{"host", "owner", "name", "key"}` where the key
  joins them as one poll (`HalC2.Flows.GitHubPoll`), or nil when the setting
  names none the poller could ask GitHub about.
  """
  def repository(config) do
    case text(config, "repository") do
      nil -> nil
      named -> parse(String.split(String.trim(named), "/"))
    end
  end

  defp parse([owner, name]), do: build("github.com", owner, name)
  defp parse([host, owner, name]), do: build(host, owner, name)
  defp parse(_parts), do: nil

  defp build(host, owner, name) do
    if Regex.match?(@host, host) and Regex.match?(@part, owner) and Regex.match?(@part, name) do
      %{
        "host" => String.downcase(host),
        "owner" => owner,
        "name" => name,
        "key" => [host, owner, name] |> Enum.join("/") |> String.downcase()
      }
    end
  end

  # A week: a node asked to look less often than that still looks weekly.
  @most_minutes 10_080

  @doc "How often the node asks its repository to be looked at, from a minute to a week."
  def every_ms(config) do
    minutes =
      case config["everyMinutes"] do
        n when is_number(n) and n >= 1 -> min(n, @most_minutes)
        _ -> 5
      end

    round(minutes * 60_000)
  end

  @doc "Whether the node hears `event` (a `HalC2.Flows.GitHubEvents` event)."
  def hears?(config, %{"kind" => kind} = event) do
    hears_kind?(config, kind) and labelled?(config, event)
  end

  def hears?(_config, _event), do: false

  @doc """
  Whether the node hears events of `kind` at all ("opened", "pushed", "labelled"
  or "commented"), before its label is looked at: the poller asks GitHub for a
  comment's item, label events or pull request head only when some node would.
  """
  def hears_kind?(config, kind), do: kind in events(config)

  defp events(config) do
    case config["events"] do
      list when is_list(list) ->
        case Enum.filter(list, &(&1 in @events)) do
          [] -> @default_events
          found -> found
        end

      _ ->
        @default_events
    end
  end

  defp labelled?(config, %{"kind" => "labelled", "label" => label}) do
    case text(config, "label") do
      nil -> true
      wanted -> wanted == label
    end
  end

  defp labelled?(config, %{"item" => item}) do
    case text(config, "label") do
      nil -> true
      wanted -> wanted in (item["labels"] || [])
    end
  end

  @impl true
  def validate(config) do
    # A node is added before its settings are written, so only a setting the
    # user gave can be refused.
    cond do
      text(config, "repository") != nil and repository(config) == nil ->
        {:error, "The repository must look like owner/name."}

      config["events"] != nil and
          not (is_list(config["events"]) and Enum.all?(config["events"], &(&1 in @events))) ->
        {:error, "The events are opened, pushed, labelled and commented."}

      is_number(config["everyMinutes"]) and config["everyMinutes"] < 1 ->
        {:error, "GitHub can be looked at at most every minute."}

      is_number(config["everyMinutes"]) and config["everyMinutes"] > @most_minutes ->
        {:error, "GitHub is looked at at least once a week (10080 minutes)."}

      true ->
        :ok
    end
  end

  @doc """
  The event's receipt key under its flow (`HalC2.Flows.Live`): the node, the
  repository, number and kind, then GitHub's id of the happening for a comment
  or a label, so each comment and each time a label is put on is its own.
  """
  def key(node_id, repo, %{"kind" => kind, "number" => number} = event) do
    id =
      case kind do
        "commented" -> event["comment"]["id"]
        "labelled" -> event["id"]
        "pushed" -> event["headSha"] || event["at"]
        _ -> nil
      end

    Enum.join(["github", node_id, repo["key"], number, kind | List.wrap(id)], ":")
  end

  @doc "The event in one line a person reads, as the run records and `text` gives."
  def text(%{"kind" => kind, "item" => item} = event) do
    what = if item["kind"] == "pullRequest", do: "pull request", else: "issue"
    where = "#{item["repository"]}"

    case kind do
      "opened" ->
        "#{String.capitalize(what)} ##{item["number"]} opened in #{where}: #{item["title"]}"

      "pushed" ->
        "New commits pushed to #{what} ##{item["number"]} in #{where}: #{item["title"]}"

      "labelled" ->
        "#{String.capitalize(what)} ##{item["number"]} in #{where} gained the label #{event["label"]}: #{item["title"]}"

      "commented" ->
        body = event["comment"]["body"] |> String.trim() |> String.split("\n", parts: 2) |> hd()
        "New comment on #{what} ##{item["number"]} in #{where}: #{body}"

      _ ->
        "#{String.capitalize(what)} ##{item["number"]} in #{where}: #{item["title"]}"
    end
  end

  def text(_event), do: "GitHub"

  @impl true
  def run(_inputs, _config, ctx) do
    event = ctx.trigger || %{}
    item = event["item"] || %{}

    {:ok,
     %{
       "event" => event,
       "issue" => if(item["kind"] == "issue", do: item),
       "pullRequest" => if(item["kind"] == "pullRequest", do: item),
       "comment" => event["comment"],
       "text" => text(event)
     }}
  end
end

defmodule HalC2.Flows.Nodes.ToolAnswer do
  @moduledoc "What a tool trigger's caller gets back: the value it takes."
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "tool.answer",
      "label" => "Tool answer",
      "description" => "Answers the agent that called the flow's tool.",
      "category" => "control",
      "role" => "sink",
      "inputs" => [input("value", "Answer", "any")]
    })
  end

  @impl true
  def run(_inputs, _config, _ctx), do: {:ok, %{}}
end
