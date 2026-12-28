defmodule HalC2.Pi.AsyncSubagents do
  @moduledoc """
  The members of the workflows, chains and parallel groups Pi's `pi-subagents` extension
  runs in the background (upstream #36599).

  Its `subagent` tool returns at once, naming the run it launched (`launched/1`), and the
  extension reports every run it has as a snapshot in a widget (`snapshot/1`), whose first
  one comes before that tool's result. A run works on after the turn that launched it, and
  dies with the Pi process.
  """

  @widget "subagent-async"
  @prefix "PI_SUBAGENT_ASYNC_JSON:"

  @statuses %{
    "queued" => "pending",
    "running" => "running",
    "paused" => "waiting",
    "complete" => "completed",
    "partial" => "completed",
    "failed" => "failed",
    "rejected" => "failed",
    "stopped" => "interrupted"
  }
  @open ~w(pending running waiting)

  @doc """
  The runs an `extension_ui_request` reports, by id, each `%{ended, members}` with its
  members as `%{id, agent, model, status}` in order, or nil when it is no such report. A
  member that names no agent, or has a state not known here, is left out.
  """
  def snapshot(%{"method" => "setWidget", "widgetKey" => @widget, "widgetLines" => lines})
      when is_list(lines) do
    Enum.find_value(lines, fn
      @prefix <> json ->
        case JSON.decode(json) do
          {:ok, %{"runs" => runs}} when is_list(runs) ->
            for %{"id" => id} = run when is_binary(id) <- runs, into: %{}, do: {id, run(run)}

          _ ->
            nil
        end

      _ ->
        nil
    end)
  end

  def snapshot(_request), do: nil

  @doc "The id of the run a `subagent` tool that ended launched, or nil."
  def launched(%{"isError" => true}), do: nil

  def launched(%{"result" => %{"details" => %{"asyncId" => id} = details}}) when is_binary(id),
    do: if(details["results"] in [nil, []], do: id)

  def launched(_event), do: nil

  @doc "Whether a member with `status` still works."
  def open?(status), do: status in @open

  defp run(run) do
    status = status(run)
    children = if is_list(run["children"]), do: run["children"], else: []

    members =
      for %{"kind" => "step", "id" => id, "agent" => agent} = child <- children,
          is_binary(id) and is_binary(agent),
          status = status(child),
          do: %{
            id: id,
            agent: agent,
            model: if(is_binary(child["model"]), do: child["model"]),
            status: status
          }

    %{ended: status != nil and not open?(status), members: members}
  end

  defp status(entry), do: @statuses[entry["state"]]
end
