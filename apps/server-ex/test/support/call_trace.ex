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
  `{:trace, pid, :call, {module, function, args}}`.
  """
  def calls({module, _, _} = mfa, args_patterns) do
    # A pattern applies only to loaded code: set on a module not loaded yet, it matches
    # nothing and the call is never traced (hal-c2#2585).
    Code.ensure_loaded!(module)
    session = :trace.session_create(__MODULE__, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)

    specs = for args <- args_patterns, do: {args, [], []}
    assert :trace.function(session, mfa, specs, [:global]) == 1, "#{inspect(mfa)} is not traced"
    :trace.process(session, :all, true, [:call])
    :ok
  end
end
