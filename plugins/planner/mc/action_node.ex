defmodule HalC2Plugins.Planner.ActionNode do
  @moduledoc """
  The `planner.action` node: one of the planner's actions, as its `actions` flow
  ships them (`flows/actions.json`). Its label and config are what the action's
  label, scope, kind, apply and prompt were in the `actions` setting; the planner
  starts it from its page and runs its thread, proposal and apply as before. As a
  source it hands on the event it was started with and its prompt.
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
        %{"key" => "scope", "label" => "Acts on", "type" => "choice", "options" => @scopes},
        %{"key" => "kind", "label" => "Kind", "type" => "choice", "options" => @kinds},
        %{"key" => "apply", "label" => "Changes", "type" => "choice", "options" => @applies},
        %{"key" => "prompt", "label" => "Prompt", "type" => "longText"}
      ],
      "permissions" => ["threads:create", "agentTools"]
    }
  end

  def run(_inputs, config, ctx),
    do: {:ok, %{"event" => ctx[:trigger] || %{}, "prompt" => config["prompt"] || ""}}
end
