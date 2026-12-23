defmodule HalC2.SourceControl.RecentTools do
  @moduledoc """
  The source control tools a scan (`HalC2.SourceControl.discover/1`) found working, kept
  for 5 seconds: several clients and panels ask within moments of each other, and each
  scan starts a dozen programs. A tool that is missing, signed out or did not answer is
  not kept, so what the user does about it shows at the next scan.

  This process only owns the table; reads and writes are the callers' own. Without it
  (a test that did not start it, a restart) every scan asks.
  """
  use GenServer

  @table __MODULE__
  @keep_ms 5_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The tool kept under `key`, else `ask`'s answer, which is kept when the tool works. An
  answer counts from when it was asked for. `:source_control_clock` (ms) stands in for the
  monotonic clock in tests.
  """
  @spec fetch(term(), (-> map())) :: map()
  def fetch(key, ask) do
    now = now()

    case lookup(key) do
      {tool, at} when now - at < @keep_ms ->
        tool

      _ ->
        tool = ask.()
        if works?(tool), do: keep(key, tool, now)
        tool
    end
  end

  # A version control system has no sign-in.
  defp works?(%{"status" => "available"} = tool),
    do: get_in(tool, ["auth", "status"]) in [nil, "authenticated"]

  defp works?(_tool), do: false

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [{^key, tool, at}] -> {tool, at}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp keep(key, tool, at) do
    :ets.insert(@table, {key, tool, at})
  rescue
    ArgumentError -> false
  end

  defp now,
    do:
      (Application.get_env(:hal_c2, :source_control_clock) ||
         fn -> System.monotonic_time(:millisecond) end).()

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, read_concurrency: true])
    {:ok, nil}
  end
end
