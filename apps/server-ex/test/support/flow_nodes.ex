defmodule HalC2.Test.FlowNodes do
  @moduledoc """
  Node types flow scenarios add to the MC's catalog (`:flow_node_types`):
  `test.fail` always fails, and `test.hold` waits until it is let go while the app
  env's `:flow_test_hold` names a process, which it tells `{:flow_held, run_id, pid}`
  as it starts waiting; `send(pid, :let_go)` lets it finish. While `:flow_test_active`
  names an atomics of two (`:atomics.new(2, [])`), it counts the holds going in the
  first and the most going at once in the second. `test.requests` starts a run and
  hands on the `requests` it was run with, a list no core node gives, and
  `test.toolRequests` hands on the `requests` of an agent's tool call (`trigger.mcpTool`'s
  arguments). `test.raise` raises.

  `InGit` (`test.inGit`), which tests add themselves, waits inside a git call that never
  ends (`HalC2.Git.within/2`), telling `:flow_test_hold` `{:in_git, run_id, pid}` (`pid`
  the node's process) from there, where a run's stop finds it.
  """

  def modules,
    do: [
      __MODULE__.Fail,
      __MODULE__.Hold,
      __MODULE__.Requests,
      __MODULE__.ToolRequests,
      __MODULE__.Raise
    ]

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
          active = Application.get_env(:hal_c2, :flow_test_active)
          if active, do: most(active, :atomics.add_get(active, 1, 1))
          ctx.waiting.()
          send(probe, {:flow_held, ctx.run_id, self()})

          receive do
            :let_go -> :ok
          end

          if active, do: :atomics.sub(active, 1, 1)

        _ ->
          :ok
      end

      {:ok, %{"value" => inputs["value"]}}
    end

    defp most(active, now) do
      seen = :atomics.get(active, 2)

      if now > seen and :atomics.compare_exchange(active, 2, seen, now) != :ok,
        do: most(active, now)
    end
  end

  defmodule Raise do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @impl true
    def spec do
      spec(%{
        "type" => "test.raise",
        "label" => "Raises",
        "description" => "Raises, for a test.",
        "category" => "transform",
        "role" => "step",
        "inputs" => [input("value", "Value", "any", true)],
        "outputs" => [output("value", "Value", "any")]
      })
    end

    @impl true
    def run(_inputs, _config, _ctx), do: raise("It broke.")
  end

  defmodule InGit do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @impl true
    def spec do
      spec(%{
        "type" => "test.inGit",
        "label" => "In git",
        "description" => "Waits inside a git call, for a test.",
        "category" => "transform",
        "role" => "step",
        "inputs" => [input("value", "Value", "any", true)],
        "outputs" => [output("value", "Value", "any")]
      })
    end

    @impl true
    def run(_inputs, _config, ctx) do
      probe = Application.get_env(:hal_c2, :flow_test_hold)
      node = self()

      HalC2.Git.within(:infinity, fn ->
        send(probe, {:in_git, ctx.run_id, node})
        Process.sleep(:infinity)
      end)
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

  defmodule ToolRequests do
    @moduledoc false
    @behaviour HalC2.Flows.NodeType
    import HalC2.Flows.NodeType

    @impl true
    def spec do
      spec(%{
        "type" => "test.toolRequests",
        "label" => "Tool requests",
        "description" => "Hands on the requests of an agent's tool call, for a scenario.",
        "category" => "transform",
        "role" => "step",
        "inputs" => [input("arguments", "Arguments", "json", true)],
        "outputs" => [output("requests", "Requests", "list")]
      })
    end

    @impl true
    def run(inputs, _config, _ctx),
      do: {:ok, %{"requests" => (inputs["arguments"] || %{})["requests"] || []}}
  end
end
