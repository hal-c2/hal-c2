defmodule HalC2PluginFixture.BundledClock do
  @behaviour HalC2.Plugins.Extension

  @impl true
  def call("clock.now", _input, context),
    do: {:ok, %{"color" => context.settings["color"]}}
end
