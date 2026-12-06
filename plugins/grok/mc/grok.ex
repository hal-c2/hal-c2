defmodule HalC2Plugins.Grok do
  @moduledoc """
  Grok (`grok agent stdio`, over ACP) as a provider plugin package.

  The ACP engine that runs Grok (`HalC2.Acp` and its thread runtime, with
  Grok's own corners: its permission-mode arguments, plan capture, background
  tasks and health probes) is core, shared by every ACP agent. This plugin is
  what offers Grok at all: it declares the `grok` driver, the settings an
  instance needs (in `plugin.json`), and the provider entries for Grok's
  instances. With the plugin off or absent no Grok provider is listed, a
  Grok thread refuses a new turn naming the missing provider, and nothing
  else changes.

  `HalC2.Plugins.Bundled.Grok` stands in with the same id, manifest and
  delegations where this package is not staged; where it is, this package
  replaces it, as a file plugin replaces a bundled one. Either way the MC
  runs the turns on the core runtime itself (`HalC2.Orchestration.runtime/1`).
  """
  @behaviour HalC2.Plugins.ProviderAdapter

  alias HalC2.Acp.ThreadRuntime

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
  def providers(_settings), do: HalC2.Acp.entries_for("grok")
end
