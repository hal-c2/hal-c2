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
  Starts a run on a cadence while the flow is on: the flow's scheduled task
  (`HalC2.ScheduledTasks.put_flow_task/1`) fires it.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "trigger.schedule",
      "label" => "On a schedule",
      "description" => "Starts the flow every so many minutes while it is on.",
      "category" => "trigger",
      "role" => "source",
      "outputs" => [output("event", "Event", "event")],
      "config" => [
        setting("everyMinutes", "Every (minutes)", "number", %{"default" => 60})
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
