defmodule HalC2.Flows.Nodes.Proposal do
  @moduledoc """
  Proposes what its input says, waits for a person to approve or reject it, and goes
  on as they chose: the value goes out on "approved" or "rejected", so only that
  branch runs, and "decision" carries the choice either way. Set to apply, it approves
  at once without asking.

  The run shows the proposal on the node's receipt entry, where any client decides it
  (`flow.run.decide`), and such a wait outlives an MC restart (`HalC2.Flows.Run`).
  """
  @behaviour HalC2.Flows.NodeType
  import HalC2.Flows.NodeType

  alias HalC2.Flows.Nodes.Template

  @proposal_bytes 2 * 1024

  @impl true
  def spec do
    spec(%{
      "type" => "proposal",
      "label" => "Proposal",
      "description" =>
        "Asks a person to approve or reject what it is given, and goes on as they chose.",
      "category" => "human",
      "role" => "step",
      "inputs" => [input("value", "Proposal", "any")],
      "outputs" => [
        output("decision", "Decision", "decision"),
        output("approved", "Approved", "any"),
        output("rejected", "Rejected", "any")
      ],
      "config" => [
        setting("text", "Proposal", "longText", %{
          "description" =>
            "What the person reads, with {{names}} from the value. Empty shows the value."
        }),
        setting("apply", "Apply without asking", "boolean", %{"default" => false})
      ]
    })
  end

  @impl true
  def branches?, do: true

  @impl true
  def run(inputs, config, ctx) do
    value = inputs["value"]

    text =
      case text(config, "text") do
        nil -> to_text(value)
        template -> Template.render(template, value)
      end
      |> HalC2.Flows.State.cut(@proposal_bytes)

    decided = if config["apply"] == true, do: {:ok, "approved"}, else: ctx.propose.(text)

    case decided do
      {:ok, decision} ->
        {:ok, %{"decision" => %{"decision" => decision, "proposal" => text}, decision => value}}

      {:error, _} = error ->
        error
    end
  end
end
