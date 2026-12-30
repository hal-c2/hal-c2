defmodule HalC2.Plugin.{{appModule}} do
  @moduledoc """
  MC plugin entry point for {{appName}}.
  """

  use GenServer

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl true
  def init(opts) do
    {:ok, %{host: Keyword.get(opts, :host), settings: Keyword.get(opts, :settings, %{})}}
  end

  @impl true
  def handle_call({:rpc, "ping", _input}, _from, state) do
    {:reply, {:ok, %{"status" => "ok", "plugin" => "{{appSlug}}"}}, state}
  end

  def handle_call({:rpc, method, _input}, _from, state) do
    {:reply, {:error, "Unknown method: #{method}"}, state}
  end
end
