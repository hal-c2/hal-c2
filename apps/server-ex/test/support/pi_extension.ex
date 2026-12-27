defmodule HalC2.Test.PiExtension do
  @moduledoc """
  Runs the extension HAL-C2 writes for Pi (`HalC2.Pi.extension_path/0`) under bun with a
  stand-in Pi API (`pi_extension_harness.ts`), so that a test sees what Pi would be told.
  """

  @harness Path.expand("pi_extension_harness.ts", __DIR__)
  @cleared ~w(HAL_C2_MCP_URL HAL_C2_MCP_BEARER_TOKEN HAL_C2_MCP_PLUGIN_TOOLS HAL_C2_PI_RUNTIME_MODE)

  @doc """
  Hands `event` to the extension's handlers for `name`, with `ctx` as their context and
  `env` (name to value) as the HAL-C2 variables Pi has. Returns what the harness prints.
  """
  def run(name, event, ctx \\ %{}, env \\ %{}) do
    args = [@harness, HalC2.Pi.extension_path(), name, JSON.encode!(event), JSON.encode!(ctx)]
    env = Enum.map(@cleared, &{&1, if(env[&1] != "", do: env[&1])})
    {out, status} = System.cmd("bun", args, env: env, stderr_to_stdout: true)
    if status != 0, do: raise("the extension harness failed: #{out}")
    out |> String.split("\n", trim: true) |> List.last() |> JSON.decode!()
  end

  @doc """
  The variables a Pi started with `mcp`, the thread's server from `HalC2.Mcp.for_agent/2`,
  has for the extension (`HalC2.Pi.launch/2`).
  """
  def env(mcp, mode \\ nil) do
    {:ok, _argv, env} = HalC2.Pi.launch("pi", mcp: mcp, runtime_mode: mode)
    env |> Map.new() |> Map.take(@cleared)
  end

  @doc """
  What the extension asks the user before `tool` runs with `input`, as the confirm's
  `title` and `message`, or nil when the tool runs unasked.
  """
  def asks(tool, input, env \\ %{"HAL_C2_PI_RUNTIME_MODE" => "approval-required"}) do
    event = %{"type" => "tool_call", "toolName" => tool, "input" => input}
    run("tool_call", event, %{}, env)["confirms"] |> List.first()
  end
end
