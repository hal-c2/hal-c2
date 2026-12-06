defmodule HalC2Plugins.Muse do
  @moduledoc """
  Muse Code as a provider plugin package.

  Muse Code does not speak ACP: its session protocol (`HalC2.Muse` and
  `HalC2.Muse.ThreadRuntime`) is core, beside the ACP engine whose provider
  entries it shares. This plugin is what offers Muse Code at all: it declares
  the `muse` driver, the settings an instance needs (in `plugin.json`), and
  the provider entries for its instances. With the plugin off or absent no
  Muse Code provider is listed, a Muse Code thread refuses a new turn naming
  the missing provider, and nothing else changes.

  `HalC2.Plugins.Bundled.Muse` stands in with the same id, manifest and
  delegations where this package is not staged; where it is, this package
  replaces it, as a file plugin replaces a bundled one. Either way the MC runs
  the turns on the core runtime itself (`HalC2.Orchestration.runtime/1`).
  """
  @behaviour HalC2.Plugins.ProviderAdapter

  alias HalC2.Muse.ThreadRuntime

  @impl true
  defdelegate start_turn(thread_id, turn), to: ThreadRuntime
  @impl true
  defdelegate interrupt(thread_id, run_id), to: ThreadRuntime
  @impl true
  defdelegate steer(thread_id, run_id, text), to: ThreadRuntime
  @impl true
  defdelegate respond(thread_id, request_id, response), to: ThreadRuntime
  @impl true
  defdelegate rollback(thread_id, plan), to: ThreadRuntime

  @impl true
  def providers(_settings), do: HalC2.Acp.entries_for("muse")
end
