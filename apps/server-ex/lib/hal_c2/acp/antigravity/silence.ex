defmodule HalC2.Acp.Antigravity.Silence do
  @moduledoc """
  The limit on how long an Antigravity turn may send nothing. A runtime that stalls inside
  a prompt neither answers it nor exits, and would keep its thread working for good.

  Only what the turn itself says counts: a message, a thought, a plan, a tool's call or
  progress, and a request the user answered. A turn that waits for something, be it an
  answer, a tool, a subagent or background work, is never timed out.
  """

  alias HalC2.Acp.Antigravity

  @heard ~w(agent_message_chunk agent_thought_chunk tool_call tool_call_update plan
            proposed_plan)
  # Items that are the agent speaking, not something it waits for.
  @said [:assistant, :reasoning, :plan]

  @doc """
  Starts counting for the prompt a turn has out, in the calling process: it gets
  `{:antigravity_silence, run}`, for `check/2`. Other agents' turns are left.
  """
  def watch(%{turn: %{ids: ids}, prompt: true} = state) do
    if HalC2.Acp.driver(state.agent) == "antigravity" do
      arm(ids.run, Antigravity.silence_timeout())
      heard(state)
    else
      state
    end
  end

  def watch(state), do: state

  @doc "Notes that a watched turn is alive."
  def heard(%{turn: %{} = turn} = state),
    do: %{state | turn: Map.put(turn, :heard_at, System.monotonic_time(:millisecond))}

  def heard(state), do: state

  @doc "Notes a session `update`, when it is the turn's own work."
  def heard(state, %{"sessionUpdate" => kind}) when kind in @heard, do: heard(state)
  def heard(state, _update), do: state

  @doc """
  What to do as the count set for `run` ends: `:stalled` when its turn has been silent for
  the limit, else the state, counting on for a turn still at work.
  """
  def check(%{turn: %{ids: %{run: run}} = turn, prompt: true, interrupted: false} = state, run) do
    limit = Antigravity.silence_timeout()
    state = if waits?(state), do: heard(state), else: state
    left = limit - (System.monotonic_time(:millisecond) - Map.get(state.turn, :heard_at, 0))

    cond do
      # A turn adopted from an MC that kept no count.
      not is_map_key(turn, :heard_at) -> watch(state)
      left <= 0 -> :stalled
      true -> arm(run, left) && state
    end
  end

  def check(state, _run), do: state

  defp waits?(state) do
    items = state.thread_id |> HalC2.Streams.state() |> HalC2.StreamState.get("turn-item")

    state.requests != %{} or state.tasks != %{} or
      Enum.any?(state.subagents, fn {_, subagent} -> not subagent.done end) or
      Enum.any?(state.items, fn {_, %{id: id, kind: kind}} ->
        kind not in @said and match?(%{"status" => "running"}, items[id])
      end)
  end

  defp arm(run, ms), do: Process.send_after(self(), {:antigravity_silence, run}, ms)
end
