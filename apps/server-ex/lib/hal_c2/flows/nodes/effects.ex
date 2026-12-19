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
  def run(inputs, config, ctx) do
    page = if is_map(inputs["page"]), do: inputs["page"], else: %{}
    space_id = page["spaceId"] || text(config, "spaceId")
    page_id = page["pageId"] || page["id"] || text(config, "pageId")

    if is_binary(space_id) and is_binary(page_id) do
      opts = if is_binary(ctx[:flow_id]), do: [flow_id: ctx[:flow_id]], else: []

      case HalC2.Space.Schedule.write(space_id, page_id, to_text(inputs["text"]), opts) do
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
  Publishes a value on a topic clients watch as they watch a plugin's
  (`HalC2.Plugins.publish/3`). A flow a plugin owns, the user's override of it
  included, publishes as that plugin, so the plugin's own pages hear it; the user's
  own flows publish as `flow:<flowId>`, which no plugin id can be. Only the MC sets a
  flow's owner, so a user's flow cannot speak for a plugin.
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
        HalC2.Plugins.publish(publisher(ctx), topic, inputs["value"])
        {:ok, %{}}
    end
  end

  defp publisher(%{owner: %{"type" => "plugin", "pluginId" => id}}) when is_binary(id), do: id
  defp publisher(ctx), do: "flow:" <> ctx.flow_id
end

defmodule HalC2.Flows.Nodes.GitHubComment do
  @moduledoc """
  Comments on the GitHub issue or pull request it is given, through this MC's `gh`
  sign-in (`HalC2.GitHub.gh/3`). The repository is the item's (`trigger.github`
  hands on `owner/name`), or the node's setting when the item names none; the
  comment is the `text` input when that is fed, else the node's own, a template
  over the item.

  Its item port is typed `any`, since the graph has no union of `issue` and
  `pullRequest`; anything without a number fails as the node runs. The comment goes
  to the issues endpoint, which takes an issue or a pull request alike.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  alias HalC2.Flows.Nodes.Template

  @impl true
  def spec do
    spec(%{
      "type" => "github.comment",
      "label" => "Comment on GitHub",
      "description" => "Comments on the issue or pull request it is given.",
      "category" => "effect",
      "role" => "step",
      "inputs" => [
        input("issue", "Issue or pull request", "any"),
        input("text", "Comment", "text", true)
      ],
      "outputs" => [output("url", "Comment", "text")],
      "config" => [
        setting("repository", "Repository", "text", %{
          "description" =>
            "As owner/name, or host/owner/name, for an item that names no repository of its own."
        }),
        setting("comment", "Comment", "longText", %{
          "description" =>
            "Used when nothing feeds the comment, with the item's fields as {{number}}."
        })
      ]
    })
  end

  @impl true
  def run(inputs, config, _ctx) do
    issue = if is_map(inputs["issue"]), do: inputs["issue"], else: %{}

    body =
      case inputs["text"] do
        text when is_binary(text) and text != "" -> text
        _ -> Template.render(text(config, "comment", ""), issue)
      end

    cond do
      not is_integer(issue["number"]) ->
        {:error, "The item to comment on has no number."}

      String.trim(body) == "" ->
        {:error, "Write the comment, or feed it in."}

      repo = text(issue, "repository") || text(config, "repository") ->
        comment(String.trim(repo), issue["number"], body)

      true ->
        {:error, "Choose the repository the item is in."}
    end
  end

  defp comment(repo, number, body) do
    case String.split(repo, "/", trim: true) do
      [owner, name] -> post("github.com", owner, name, number, body)
      [host, owner, name] -> post(host, owner, name, number, body)
      _ -> {:error, "Write the repository as owner/name or host/owner/name."}
    end
  end

  defp post(host, owner, name, number, body) do
    path = "repos/#{owner}/#{name}/issues/#{number}/comments"

    args = [
      "api",
      path,
      "--hostname",
      host,
      "--method",
      "POST",
      "--input",
      "-",
      "--jq",
      ".html_url"
    ]

    case HalC2.GitHub.gh(System.tmp_dir!(), args, input: JSON.encode!(%{"body" => body})) do
      {:ok, out} -> {:ok, %{"url" => String.trim(out)}}
      {:error, {_reason, detail}} -> {:error, "GitHub did not take the comment: #{detail}"}
    end
  end
end
