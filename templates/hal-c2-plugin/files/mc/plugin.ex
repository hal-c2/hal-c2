defmodule HalC2Plugins.{{appModule}} do
  @moduledoc """
  MC extension module for the {{appName}} HAL-C2 plugin.

  HAL-C2 compiles `mc/*.ex` automatically when the plugin is loaded and
  dispatches `PluginContext.call(method, input)` requests to `call/3`.
  """

  @behaviour HalC2.Plugins.Extension

  @impl HalC2.Plugins.Extension
  def call("ping", _input, _context) do
    {:ok, %{"status" => "ok", "plugin" => "{{appSlug}}"}}
  end

  @impl HalC2.Plugins.Extension
  def call(method, _input, _context) do
    {:error, "Unknown method: #{method}"}
  end
end
