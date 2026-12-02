defmodule HalC2.Test.FlowNodes do
  @moduledoc """
  Node types flow scenarios add to the MC's catalog (`:flow_node_types`):
  `test.fail` always fails, and `test.hold` waits until it is let go while the app
  env's `:flow_test_hold` names a process, which it tells `{:flow_held, run_id, pid}`
  as it starts waiting; `send(pid, :let_go)` lets it finish. `test.requests` starts a
  run and hands on the `requests` it was run with, a list no core node gives.
  """

  def modules, do: [__MODULE__.Fail, __MODULE__.Hold, __MODULE__.Requests]

  defmodule Fail do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @impl true
    def spec do
      spec(%{
        "type" => "test.fail",
        "label" => "Fails",
        "description" => "Fails, for a scenario.",
        "category" => "transform",
        "role" => "step",
        "inputs" => [input("value", "Value", "any", true)],
        "outputs" => [output("value", "Value", "any")]
      })
    end

    @impl true
    def run(_inputs, _config, _ctx), do: {:error, "It was made to fail."}
  end

  defmodule Hold do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @impl true
    def spec do
      spec(%{
        "type" => "test.hold",
        "label" => "Holds",
        "description" => "Waits until it is let go, for a scenario.",
        "category" => "human",
        "role" => "step",
        "inputs" => [input("value", "Value", "any", true)],
        "outputs" => [output("value", "Value", "any")]
      })
    end

    @impl true
    def run(inputs, _config, ctx) do
      case Application.get_env(:hal_c2, :flow_test_hold) do
        probe when is_pid(probe) ->
          ctx.waiting.()
          send(probe, {:flow_held, ctx.run_id, self()})

          receive do
            :let_go -> :ok
          end

        _ ->
          :ok
      end

      {:ok, %{"value" => inputs["value"]}}
    end
  end

  defmodule Requests do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @impl true
    def spec do
      spec(%{
        "type" => "test.requests",
        "label" => "Requests",
        "description" => "Starts a run with the requests it was given, for a scenario.",
        "category" => "trigger",
        "role" => "source",
        "outputs" => [output("requests", "Requests", "list")]
      })
    end

    @impl true
    def run(_inputs, _config, ctx),
      do: {:ok, %{"requests" => (ctx.trigger || %{})["requests"] || []}}
  end
end
