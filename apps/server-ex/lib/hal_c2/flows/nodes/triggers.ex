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
