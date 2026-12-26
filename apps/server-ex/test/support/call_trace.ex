defmodule HalC2.Test.CallTrace do
  @moduledoc """
  Tells a test when a process calls a function, as the call happens: a deterministic
  hook for "the runtime is now inside this call" (`calls/2`).

  It traces through a trace session of the test's own (`:trace`, OTP 27), so it
  neither replaces nor is replaced by another tracer in the VM, and ends with the test.
  """

  import ExUnit.Assertions, only: [assert: 2]
  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc """
  From now on, each call to `{module, function, arity}` whose arguments match one of
  `args_patterns` (argument lists, `:_` for any) sends the test
  `{:trace, pid, :call, {module, function, args}}`. `tracee` is the one process to
  trace (`:all` by default, which also tells of calls in other tests' processes: match
  the pid you want). `scope` is `:global` (calls from other modules) or `:local` (every
  call, a private function's included). `delivered/1` waits for the messages of calls
  already made. A list of `{module, function, arity}` traces each of them alike.
  """
  def calls(mfas, args_patterns, tracee \\ :all, scope \\ :global) do
    session = :trace.session_create(__MODULE__, self(), [])
    Process.put({__MODULE__, :session}, session)
    on_exit(fn -> :trace.session_destroy(session) end)
    specs = for args <- args_patterns, do: {args, [], []}

    for {module, _, _} = mfa <- List.wrap(mfas) do
      # A pattern applies only to loaded code: set on a module not loaded yet, it
      # matches nothing and the call is never traced (hal-c2#2585).
      Code.ensure_loaded!(module)
      assert :trace.function(session, mfa, specs, [scope]) == 1, "#{inspect(mfa)} is not traced"
    end

    :trace.process(session, tracee, true, [:call])
    :ok
  end

  @lookups [
             read_file_info: 1,
             read_file_info: 2,
             read_link_info: 1,
             read_link_info: 2,
             read_link: 1,
             read_link_all: 1,
             list_dir: 1,
             list_dir_all: 1,
             read_file: 1,
             altname: 1,
             open: 2
           ]
           |> Enum.map(fn {name, arity} -> {:prim_file, name, arity} end)
           |> Kernel.++([{Exile, :stream, 2}])

  @doc """
  From now on, notes every path any process looks up, opens or lists, and every program
  it runs, for `looked_up?/1`. The test's one `calls/4`. The test's own process is not
  traced: it asks from a `Task`.
  """
  def lookups, do: calls(@lookups, [:_])

  @doc "Whether anything since `lookups/0` named `text`. Later answers cover what came before."
  def looked_up?(text) do
    :ok = delivered()
    seen = Process.get({__MODULE__, :seen}, []) ++ traced([])
    Process.put({__MODULE__, :seen}, seen)
    Enum.any?(seen, &String.contains?(&1, text))
  end

  defp traced(seen) do
    receive do
      {:trace, _, :call, {_, _, args}} ->
        traced([inspect(args, limit: :infinity, printable_limit: :infinity) | seen])
    after
      0 -> seen
    end
  end

  @doc """
  Blocks until every trace message for calls `tracee` has made so far is in the
  test's mailbox (trace messages are asynchronous to the calls).
  """
  def delivered(tracee \\ :all) do
    session = Process.get({__MODULE__, :session}) || raise "no CallTrace.calls in this test"
    ref = :trace.delivered(session, tracee)
    ExUnit.Assertions.assert_receive({:trace_delivered, _, ^ref}, 5_000)
    :ok
  end
end
