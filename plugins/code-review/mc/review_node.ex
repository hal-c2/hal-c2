defmodule HalC2Plugins.CodeReview.ReviewNode do
  @moduledoc """
  Flow step (`code-review.review`) that hands a pull request to the
  `code-review` plugin's gated, sandboxed review pipeline.

  Accepts either a GitHub trigger event (`trigger.github.event`) or a pull
  request object (`trigger.github.pullRequest`). Non-pull-request events (such
  as GitHub issues) return `status: "ignored"` cleanly rather than failing the
  flow, so a flow can wire `trigger.github.event` through a per-PR `lock`
  directly into this node.

  All trust, fork, commit-signer, force-push, `REVIEW.md` base-branch,
  OpenShell sandbox, daily rate-limit, cluster claim and deduplication rules
  are enforced inside `HalC2Plugins.CodeReview.review_from_flow/3`.
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  alias HalC2Plugins.CodeReview

  @permissions ~w(projects:read pullRequests:read pullRequests:write threads:create threads:organize agentTools)

  @impl true
  def spec do
    spec(%{
      "type" => "review",
      "label" => "Review pull request",
      "description" =>
        "Runs the code-review plugin's gated, sandboxed review pipeline for a pull request.",
      "category" => "ai",
      "role" => "step",
      "inputs" => [input("event", "Pull request or event", "any")],
      "outputs" => [
        output("review", "Review", "json"),
        output("status", "Status", "text"),
        output("key", "Review key", "text")
      ],
      "config" => [
        setting("repository", "Repository", "text", %{
          "description" =>
            "Fallback repository (owner/name) when the incoming pull request does not name one."
        }),
        setting("host", "Host", "text", %{
          "description" => "Optional host name when multiple projects share the same owner/name."
        })
      ],
      "permissions" => @permissions
    })
  end

  @impl true
  def run(inputs, config, _ctx) do
    case extract(inputs["event"], config) do
      {:ignore, reason} ->
        {:ok,
         %{
           "status" => "ignored",
           "key" => "",
           "review" => %{"status" => "ignored", "reason" => reason}
         }}

      {:ok, repository, number, opts} ->
        case CodeReview.review_from_flow(repository, number, opts) do
          {:ok, summary} ->
            {:ok,
             %{
               "review" => summary,
               "status" => summary["status"] || "ready",
               "key" => summary["key"] || ""
             }}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp extract(nil, _config), do: {:ignore, "No pull request in input."}

  defp extract(%{"item" => %{} = item} = event, config) do
    if item["kind"] not in [nil, "pullRequest"] do
      {:ignore, "Event is for #{item["kind"]}, not a pull request."}
    else
      repository =
        pick_text(item["repository"]) || pick_text(event["repository"]) ||
          text(config, "repository")

      number = item["number"] || event["number"]
      build_request(repository, number, event["kind"], event, config)
    end
  end

  defp extract(%{} = input, config) do
    if input["kind"] not in [nil, "pullRequest"] do
      {:ignore, "Input is #{input["kind"]}, not a pull request."}
    else
      repository = pick_text(input["repository"]) || text(config, "repository")
      number = input["number"]
      build_request(repository, number, nil, input, config)
    end
  end

  defp extract(_other, _config),
    do: {:error, "The review node needs a pull request or GitHub event."}

  defp build_request(repository, number, event_kind, event, config)
       when is_binary(repository) and is_integer(number) and number > 0 do
    opts = [
      host: text(config, "host"),
      event_kind: event_kind,
      label: pick_text(event["label"]),
      comment: if(is_map(event["comment"]), do: event["comment"])
    ]

    {:ok, repository, number, opts}
  end

  defp build_request(_repository, _number, _event_kind, _event, _config) do
    {:error, "The review node needs a pull request with a repository and positive number."}
  end

  defp pick_text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp pick_text(_value), do: nil
end
