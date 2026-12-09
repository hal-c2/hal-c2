defmodule HalC2Plugins.Planner.ActionNode do
  @moduledoc """
  The `planner.action` node: one of the planner's actions, as its `actions` flow
  ships them (`flows/actions.json`). The flow is where the actions live: its label and
  config are the action's label, scope, kind, apply and prompt, which the planner's
  settings page edits too, and the planner starts it from its page and runs its
  thread, proposal and apply. As a source it hands on the event it was started with
  and its prompt.
  """

  @scopes [
    %{"value" => "item", "label" => "One task"},
    %{"value" => "plan", "label" => "The plan"}
  ]
  @kinds [%{"value" => "action", "label" => "Action"}, %{"value" => "work", "label" => "Work"}]
  @applies [
    %{"value" => "propose", "label" => "Propose"},
    %{"value" => "apply", "label" => "Apply"}
  ]

  @prompt "{{today}}, {{plan}}, {{items}}, {{project}} and {{item.title}}, " <>
            "{{item.notes}}, {{item.status}}, {{item.start}}, {{item.due}}, " <>
            "{{item.progress}}, {{item.owner}}, {{item.labels}}, {{item.issue}}, " <>
            "{{item.pullRequests}}, {{item.subtasks}} and {{item.after}} are filled in. " <>
            "How to report is added after it."

  def spec do
    %{
      "type" => "action",
      "label" => "Planner action",
      "description" =>
        "An action on a task or the whole plan, run by the agent the planner uses.",
      "category" => "trigger",
      "role" => "source",
      "pluginId" => nil,
      "inputs" => [],
      "outputs" => [
        %{"id" => "event", "label" => "Started with", "type" => "event"},
        %{"id" => "prompt", "label" => "Prompt", "type" => "text"}
      ],
      "config" => [
        %{
          "key" => "scope",
          "label" => "Acts on",
          "type" => "choice",
          "options" => @scopes,
          "default" => "item"
        },
        %{
          "key" => "kind",
          "label" => "Kind",
          "type" => "choice",
          "options" => @kinds,
          "default" => "action"
        },
        %{
          "key" => "apply",
          "label" => "Changes",
          "type" => "choice",
          "options" => @applies,
          "default" => "propose"
        },
        %{
          "key" => "prompt",
          "label" => "Prompt",
          "type" => "longText",
          "description" => @prompt
        }
      ],
      "permissions" => ["threads:create", "agentTools"]
    }
  end

  def run(_inputs, config, ctx),
    do: {:ok, %{"event" => ctx[:trigger] || %{}, "prompt" => config["prompt"] || ""}}
end
