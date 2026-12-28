defmodule HalC2Plugins.Opencode do
  @moduledoc """
  OpenCode (`opencode acp`) as a provider plugin package.

  The ACP engine that runs OpenCode (`HalC2.Acp` and its thread runtime, with
  OpenCode's own corners: the server it spawns or connects to, its server
  password in the secret store, and its rewind) is core, shared by every ACP
  agent. This plugin is what offers OpenCode at all: it declares the
  `opencode` driver, the settings an instance needs (in `plugin.json`), and
  the provider entries for its instances. It also reports what OpenCode's own
  history says was used to the usage page (`HalC2Plugins.Opencode.Usage`). With
  the plugin off or absent no OpenCode provider or history is listed, an
  OpenCode thread refuses a new turn naming the missing provider, and nothing
  else changes.

  `HalC2.Plugins.Bundled.OpenCode` stands in with the same id, manifest and
  delegations where this package is not staged; where it is, this package
  replaces it, as a file plugin replaces a bundled one. Either way the MC runs
  the turns on the core runtime itself (`HalC2.Orchestration.runtime/1`).
  """
  @behaviour HalC2.Plugins.ProviderAdapter.Own
  @behaviour HalC2.Plugins.UsageSource.Own

  alias HalC2.Acp.ThreadRuntime

  @impl HalC2.Plugins.ProviderAdapter.Own
  defdelegate start_turn(thread_id, turn), to: ThreadRuntime
  @impl HalC2.Plugins.ProviderAdapter.Own
  defdelegate interrupt(thread_id, run_id), to: ThreadRuntime
  @impl HalC2.Plugins.ProviderAdapter.Own
  defdelegate steer(thread_id, run_id, text), to: ThreadRuntime
  @impl HalC2.Plugins.ProviderAdapter.Own
  defdelegate respond(thread_id, request_id, response), to: ThreadRuntime
  @impl HalC2.Plugins.ProviderAdapter.Own
  defdelegate rollback(thread_id, plan), to: ThreadRuntime

  @impl HalC2.Plugins.ProviderAdapter.Own
  def providers(_settings), do: HalC2.Acp.entries_for("opencode")

  # The instances are the MC's settings, not this plugin's own.
  @impl HalC2.Plugins.UsageSource.Own
  def usage_sources(_settings),
    do: {:ok, HalC2Plugins.Opencode.Usage.sources(HalC2.Settings.settings())}
end
