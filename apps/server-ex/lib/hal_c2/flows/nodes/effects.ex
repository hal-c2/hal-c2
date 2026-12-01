defmodule HalC2.Flows.Nodes.SlackPost do
  @moduledoc "Posts text to a Slack channel as the bot."
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "slack.post",
      "label" => "Post to Slack",
      "description" => "Posts the text to a Slack channel.",
      "category" => "effect",
      "role" => "sink",
      "inputs" => [input("text", "Text", "text")],
      "config" => [setting("channel", "Channel", "text")]
    })
  end

  @impl true
  def run(inputs, config, _ctx) do
    with channel when is_binary(channel) <- text(config, "channel"),
         {:ok, _} <-
           HalC2.Slack.call("post", %{"channel" => channel, "text" => to_text(inputs["text"])}) do
      {:ok, %{}}
    else
      nil -> {:error, "Choose the channel to post in."}
      {:error, message} when is_binary(message) -> {:error, message}
      other -> {:error, "Slack did not take the post: #{inspect(other)}"}
    end
  end
end

defmodule HalC2.Flows.Nodes.PageWrite do
  @moduledoc """
  Writes text as the generated part of a Space page, as a page's schedule does
  (`HalC2.Space.Schedule.write/3`).
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "page.write",
      "label" => "Write a page",
      "description" => "Writes the text into a Space page.",
      "category" => "effect",
      "role" => "sink",
      "inputs" => [input("text", "Text", "text"), input("page", "Page", "page", true)],
      "config" => [setting("spaceId", "Space", "text"), setting("pageId", "Page", "text")]
    })
  end

  @impl true
  def run(inputs, config, _ctx) do
    page = if is_map(inputs["page"]), do: inputs["page"], else: %{}
    space_id = page["spaceId"] || text(config, "spaceId")
    page_id = page["pageId"] || page["id"] || text(config, "pageId")

    if is_binary(space_id) and is_binary(page_id) do
      case HalC2.Space.Schedule.write(space_id, page_id, to_text(inputs["text"])) do
        {:ok, _} -> {:ok, %{}}
        {:error, _code, message} -> {:error, message}
        {:error, message} -> {:error, to_text(message)}
      end
    else
      {:error, "Choose the page to write."}
    end
  end
end

defmodule HalC2.Flows.Nodes.TopicPublish do
  @moduledoc """
  Publishes a value on one of the flow's topics; clients watch it as they watch a
  plugin's (`HalC2.Plugins.publish/3`), with the plugin id `flow:<flowId>`.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  @impl true
  def spec do
    spec(%{
      "type" => "topic.publish",
      "label" => "Publish",
      "description" => "Publishes the value on a topic clients watch.",
      "category" => "effect",
      "role" => "sink",
      "inputs" => [input("value", "Value", "any")],
      "config" => [setting("topic", "Topic", "text")]
    })
  end

  @impl true
  def run(inputs, config, ctx) do
    case text(config, "topic") do
      nil ->
        {:error, "Name the topic to publish on."}

      topic ->
        HalC2.Plugins.publish("flow:" <> ctx.flow_id, topic, inputs["value"])
        {:ok, %{}}
    end
  end
end
