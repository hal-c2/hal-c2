defmodule HalC2.RuntimeStop do
  @moduledoc """
  The one way the bundled runtimes ask their own process to stop a turn (#648).

  A runtime answers a stop as soon as it reaches it, but it may be busy writing to the
  store when the stop arrives, and the store may be slow. That wait is the MC's, not the
  provider's: the budget counts only the time the store was not busy (`HalC2.Store.busy_ms/1`),
  so a stop behind a slow write waits for it, however long, instead of timing out.

  When the budget runs out with the store idle, the runtime itself is slow. The stop is
  then still in its mailbox and it reaches it in turn, so the answer is `:held`: sent,
  not yet heard taken. The caller answers that as stopping, never as "no running turn";
  a runtime that must not take a stop late (Codex) cancels it instead. A late reply is
  dropped.

  Any other exit (the runtime dying, `:noproc`) propagates as `GenServer.call/3`'s would.
  """

  @spec call(pid(), term(), timeout()) :: term() | :held
  def call(pid, request, budget) do
    # One knob over every runtime's budget, for tests that hold a stop on purpose.
    budget = Application.get_env(:hal_c2, :runtime_stop_budget_ms, budget)
    req = :gen_server.send_request(pid, request)

    case await(req, budget) do
      {:reply, reply} -> reply
      :timeout -> :held
      {:error, {reason, _}} -> exit({reason, {GenServer, :call, [pid, request, budget]}})
    end
  end

  # Waits out `left` of the budget, then again for the share of it the store was busy.
  defp await(req, left) do
    busy = HalC2.Store.busy_ms()

    case :gen_server.wait_response(req, left) do
      :timeout ->
        case HalC2.Store.busy_ms() - busy do
          store when store > 0 -> await(req, store)
          _ -> :gen_server.receive_response(req, 0)
        end

      response ->
        response
    end
  end
end
