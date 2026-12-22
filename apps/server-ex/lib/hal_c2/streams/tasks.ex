defmodule HalC2.Streams.Tasks do
  @moduledoc """
  Runs the fire-and-forget work that writes to streams after the fact: delegated task
  and page-agent reports, what follows a turn's end (hal-c2/hal-c2#2123), and the watch
  on a Stop the agent may not answer.

  It is the first child of `HalC2.Streams` (`:rest_for_one`), so a crash of the stream
  registry or supervisor leaves it alone: a report retrying across that restart lands
  once the streams are back. It still stops with `HalC2.Streams`, so no report outlives
  it into a later test.
  """

  @doc "Child specification for `HalC2.Streams`."
  def child_spec(opts) do
    opts
    |> Keyword.put_new(:name, __MODULE__)
    |> Task.Supervisor.child_spec()
  end

  @doc "Starts `fun` under `HalC2.Streams.Tasks`, or returns `:stopped` while it is down."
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
end
