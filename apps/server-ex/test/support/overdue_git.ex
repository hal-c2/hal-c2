defmodule HalC2.Test.OverdueGit do
  @moduledoc """
  Lets the time limit of git (or ssh) runs that talk to a remote pass as soon as the MC has
  read what the test's stand-in prints before it hangs, so no test waits a limit out.
  """

  @doc "From here on, a run is past its limit once it printed each of `words`. Takes it back on exit."
  def after_printing(words) do
    table = :ets.new(__MODULE__, [:public, :ordered_set])
    Application.put_env(:hal_c2, :git_said_hook, {__MODULE__, :said, [table, words]})
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :git_said_hook) end)
  end

  @doc false
  def said(table, words, caller, data) do
    :ets.insert(table, {{caller, System.unique_integer([:monotonic])}, data})
    printed = table |> :ets.match({{caller, :_}, :"$1"}) |> IO.iodata_to_binary()
    if Enum.all?(words, &(printed =~ &1)), do: send(caller, {HalC2.Git, :overdue})
  end
end
