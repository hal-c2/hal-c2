defmodule HalC2.Streams.Tasks do
  @moduledoc """
  Supervised fire-and-forget tasks that read or write streams (such as delegated
  task and page-agent completion reports).

  `HalC2.Streams` runs this `Task.Supervisor` after `HalC2.Streams.Registry` and
  `HalC2.Streams.Supervisor`, so on shutdown these tasks stop before the stream
  servers and registry go down and never outlive them into a later test
  (hal-c2/hal-c2#2123).
  """

  @doc "Child specification for `HalC2.Streams`."
  def child_spec(opts) do
    opts
    |> Keyword.put_new(:name, __MODULE__)
    |> Task.Supervisor.child_spec()
  end

  @doc """
  Starts `fun` under `HalC2.Streams.Tasks` when it is running, or returns `:stopped`
  once the streams supervision tree is down.
  """
  @spec start((-> any)) :: {:ok, pid} | :stopped
  def start(fun) when is_function(fun, 0) do
    if Process.whereis(__MODULE__) do
      Task.Supervisor.start_child(__MODULE__, fun)
    else
      :stopped
    end
  catch
    :exit, _ -> :stopped
  end

  @doc """
  Whether `HalC2.Streams.Registry` and `HalC2.Streams.Supervisor` are both up.
  Retry loops (`Delegation.report/5`, `PageAgent`) stop retrying once they are gone.
  """
  @spec streams_running?() :: boolean()
  def streams_running? do
    is_pid(Process.whereis(HalC2.Streams.Registry)) and
      is_pid(Process.whereis(HalC2.Streams.Supervisor))
  end
end
