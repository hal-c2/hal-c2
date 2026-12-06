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
  an interval, or a local time of day on chosen weekdays. A `timeOfDay` in the
  config picks the second; otherwise the interval is `everyMs` when a client
  that counts milliseconds set it (the scheduled tasks form does), else
  `everyMinutes`.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "trigger.schedule",
      "label" => "On a schedule",
      "description" =>
        "Starts the flow every so many minutes, or at a local time of day, while it is on.",
      "category" => "trigger",
      "role" => "source",
      "outputs" => [output("event", "Event", "event")],
      "config" => [
        setting("everyMinutes", "Every (minutes)", "number", %{"default" => 60}),
        setting("timeOfDay", "At (HH:MM)", "text", %{
          "description" => "Run at this local time instead of every so many minutes."
        }),
        setting("weekdays", "Weekdays", "list", %{
          "description" => "For a time of day: 0 is Sunday, 6 is Saturday. Empty is every day."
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
    case text(config, "timeOfDay") do
      nil ->
        :ok

      time ->
        if Regex.match?(~r/^([01]?\d|2[0-3]):([0-5]\d)$/, String.trim(time)),
          do: :ok,
          else: {:error, "The time of day must be HH:MM, such as 09:30."}
    end
  end

  @doc "The node's schedule, as a timer record and the scheduled tasks form hold it."
  def schedule(config) do
    case text(config, "timeOfDay") do
      nil ->
        %{"type" => "interval", "everyMs" => interval_ms(config)}

      time ->
        %{"type" => "fixed_time", "timeOfDay" => time, "weekdays" => weekdays(config)}
    end
  end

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

  alias HalC2.Flows.GitHubEvents

  @events ~w(opened labelled commented)
  @part ~r/^[A-Za-z0-9][A-Za-z0-9._-]*$/
  @host ~r/^[A-Za-z0-9][A-Za-z0-9.-]*\.[A-Za-z0-9.-]+$/

  @impl true
  def spec do
    spec(%{
      "type" => "trigger.github",
      "label" => "GitHub",
      "description" =>
        "Starts the flow when an issue or pull request in a GitHub repository is opened, gains a label, or gets a new comment.",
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
            "Which of opened, labelled and commented start the flow. Empty is all three."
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
        "key" => Enum.join([String.downcase(host), owner, name], "/")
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
  Whether the node hears events of `kind` at all ("opened", "labelled" or
  "commented"), before its label is looked at: the poller asks GitHub for a
  comment's item only when some node would.
  """
  def hears_kind?(config, kind), do: kind in events(config)

  defp events(config) do
    case config["events"] do
      list when is_list(list) ->
        case Enum.filter(list, &(&1 in @events)) do
          [] -> @events
          found -> found
        end

      _ ->
        @events
    end
  end

  # Labels an item is opened with land 1 to 4 seconds after it on GitHub (160 such
  # labels sampled across seven busy repositories, December 2026); the next ones
  # their authors put on came 12 seconds after or later.
  @opening_s 4

  defp at_opening?(%{"at" => at, "item" => %{"createdAt" => created}}) do
    case {GitHubEvents.unix(at), GitHubEvents.unix(created)} do
      {at, created} when is_integer(at) and is_integer(created) -> at - created <= @opening_s
      _ -> false
    end
  end

  defp at_opening?(_event), do: false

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

      is_list(config["events"]) and
          Enum.any?(config["events"], &(&1 not in @events)) ->
        {:error, "The events are opened, labelled and commented."}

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
        _ -> nil
      end

    Enum.join(["github", node_id, repo["key"], number, kind | List.wrap(id)], ":")
  end

  @doc """
  The keys besides its own an event the node heard under `arm_id` fires under
  (`HalC2.Flows.Live.fire/2`), with `taken?` saying which keys already have a run.

  GitHub reports each label an item is opened with as put on, one to four
  seconds after the opening, and nothing in that event tells it from a label put
  on just after. So an opening this node hears leaves a mark of each label its
  item carried when it was read, the first time it is taken only, and a label
  put on within four seconds of the opening answers the opening's run only when
  the opening carried it; any other is its own. Each label answers the opening
  once: it leaves a claim, and the same label taken off and put on again starts
  its own run. A node that did not hear the opening (it hears only labels, or
  was armed after it) has no marks, so each label is its own; marks are its arm's,
  so a node armed again, the flow turned off and on, hears a label as its own too.

  The window is a trade-off. A label someone puts on within four seconds of the
  opening, and still on the item when it is read, folds into the opening's run;
  a label set at the opening that lands later than four seconds (none of 160
  sampled did; one took four) starts a second run. The window is kept as narrow as
  the openings GitHub reports allow, erring towards a run too many rather than
  one quietly lost.
  """
  def also(node_id, repo, %{"kind" => "opened", "number" => number} = event, arm_id, taken?) do
    base = base(node_id, repo, number)

    if taken?.(base <> ":opened"),
      do: [],
      else: for(label <- event["item"]["labels"] || [], do: mark(base, arm_id, label))
  end

  def also(node_id, repo, %{"kind" => "labelled", "number" => number} = event, arm_id, taken?) do
    base = base(node_id, repo, number)
    label = event["label"]
    claim = base <> ":opening:" <> to_string(label)

    if at_opening?(event) and taken?.(mark(base, arm_id, label)) and not taken?.(claim),
      do: [base <> ":opened", claim],
      else: []
  end

  def also(_node_id, _repo, _event, _arm_id, _taken?), do: []

  defp mark(base, arm_id, label), do: Enum.join([base, "with", arm_id, label], ":")

  defp base(node_id, repo, number), do: Enum.join(["github", node_id, repo["key"], number], ":")

  @doc "The event in one line a person reads, as the run records and `text` gives."
  def text(%{"kind" => kind, "item" => item} = event) do
    what = if item["kind"] == "pullRequest", do: "pull request", else: "issue"
    where = "#{item["repository"]}"

    case kind do
      "opened" ->
        "#{String.capitalize(what)} ##{item["number"]} opened in #{where}: #{item["title"]}"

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
