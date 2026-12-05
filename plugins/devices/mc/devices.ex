defmodule HalC2Plugins.Devices do
  @moduledoc """
  The MC part of the Devices plugin: it answers its side-panel part
  (`ui/DeviceSidePanel.qml`, in the shell's `thread.sidePanel` slot) from the
  MC's device hub service (`HalC2.Devices`), which owns discovery, boot and
  streaming on this machine and the `device.*` RPCs and proxy the clients'
  native Device panel renders through.

  The hub only runs while this plugin's `enabled` setting is on: the service
  reads the plugin's settings (`enabled`, `agentAccessEnabled`,
  `onboardingCompleted`, `deviceHosts`), so turning the plugin off — or never
  turning it on — leaves nothing installed or started, and the rest of the MC
  works without it. Agents reach devices through the `device_*` tools where
  `agentAccessEnabled` (or a project's override of it) allows, which is the
  `agentTools` permission this plugin asks for and the upgrade migration
  grants to a user who had agent device access on.
  """

  @behaviour HalC2.Plugins.Extension

  @impl HalC2.Plugins.Extension
  def call("state", _input, _context), do: answer(fn -> {:ok, HalC2.Devices.state()} end)

  def call("list", input, _context), do: answer(fn -> HalC2.Devices.list(input || %{}) end)

  def call("open", input, context) do
    case threaded(input, context) do
      {:ok, input} -> answer(fn -> HalC2.Devices.open(input) end)
      :error -> {:error, "Opening a device needs a thread."}
    end
  end

  def call("close", input, context) do
    case threaded(input, context) do
      {:ok, input} -> answer(fn -> HalC2.Devices.close(input) end)
      :error -> {:error, "Closing a device needs a thread."}
    end
  end

  # The part names its thread (the slot's `slotData`); a thread asking through
  # its own context need not.
  defp threaded(input, context) do
    input = input || %{}

    cond do
      is_binary(input["threadId"]) -> {:ok, input}
      is_binary(context[:thread_id]) -> {:ok, Map.put(input, "threadId", context[:thread_id])}
      true -> :error
    end
  end

  def call("shutdown", input, _context),
    do: answer(fn -> HalC2.Devices.shutdown(input || %{}) end)

  def call("detail", input, _context), do: answer(fn -> HalC2.Devices.detail(input || %{}) end)

  def call("action", input, _context), do: answer(fn -> HalC2.Devices.action(input || %{}) end)

  def call("configure", input, _context),
    do: answer(fn -> HalC2.Devices.configure(input || %{}) end)

  def call(method, _input, _context), do: {:error, "Unknown method: #{method}"}

  # The hub's tagged errors (`packages/contracts/src/device.ts`) become the
  # message the part shows; anything else is answered as it came.
  defp answer(fun) do
    case fun.() do
      {:ok, value} -> {:ok, value}
      {:error, %{"message" => message}} -> {:error, message}
      {:error, %{"_tag" => tag}} -> {:error, tag}
      {:error, reason} -> {:error, inspect(reason)}
      other -> {:ok, other}
    end
  end
end
