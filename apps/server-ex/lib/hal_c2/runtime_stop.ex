defmodule HalC2.RuntimeStop do
  @moduledoc """
  The one way the bundled runtimes ask their own process to stop a turn (#648).

  A runtime answers a stop as soon as it reaches it, but it may be busy writing to the
  store when the stop arrives, and the store may be slow. That wait is the MC's, not the
  provider's: the budget counts only the time the store was not busy (`HalC2.Store.busy_ms/1`),
  so a stop behind a slow write waits for it instead of timing out.

  Not past the stop's try, though (`HalC2.Orchestration.Effects.deadline/0`, or the
  limit of one from the call when the stop runs outside one): Effects kills a try it
  gives up on and tries again, with the stop already sent and nothing told of it, so the
  stop answers first, however busy the store still is. That bound is also why the store's
  whole busy time is credited, other threads' writes included, though the runtime may
  not be waiting on them: crediting too much only makes a stop the runtime has not taken
  answer later, by the try's limit at most, and the answer is the same.

  When the wait ends without an answer, the stop is still in the runtime's mailbox and
  it reaches it in turn, so the answer is `:held`: sent, not yet heard taken. The caller
  answers that as stopping, never as "no running turn"; a runtime that must not take a
  stop late (Codex) cancels it instead, which it can, as the try is still running. A
  late reply is dropped.

  Any other exit (the runtime dying, `:noproc`) propagates as `GenServer.call/3`'s would.
  """

  alias HalC2.Orchestration.Effects

  # Kept back from the try's deadline for what the stop does with the answer.
  @answer_ms 1_000

  @spec call(pid(), term(), timeout()) :: term() | :held
  def call(pid, request, budget) do
    # One knob over every runtime's budget, for tests that hold a stop on purpose.
    budget = Application.get_env(:hal_c2, :runtime_stop_budget_ms, budget)
    deadline = Effects.deadline() || now() + Effects.attempt_limit("provider-turn.interrupt")
    req = :gen_server.send_request(pid, request)

    case await(req, budget, deadline - @answer_ms) do
      {:reply, reply} -> reply
      :timeout -> :held
      {:error, {reason, _}} -> exit({reason, {GenServer, :call, [pid, request, budget]}})
    end
  end

  # Waits out `left` of the budget, then again for the share of it the store was busy,
  # until `until` at the latest.
  defp await(req, left, until) do
    busy = HalC2.Store.busy_ms()

    case :gen_server.wait_response(req, max(min(left, until - now()), 0)) do
      :timeout ->
        store = HalC2.Store.busy_ms() - busy

        if store > 0 and now() < until,
          do: await(req, store, until),
          else: :gen_server.receive_response(req, 0)

      response ->
        response
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
