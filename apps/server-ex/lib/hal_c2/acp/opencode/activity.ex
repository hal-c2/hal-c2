defmodule HalC2.Acp.OpenCode.Activity do
  @moduledoc """
  Which of an OpenCode 1 server's sessions work, as its events tell it. ACP says when a
  prompt has ended, and nothing of the two things OpenCode does unasked: a background
  subagent that finishes after the call that launched it, and the reply OpenCode then
  makes in the thread's own session.

  For that reply OpenCode writes the subagent's result into the session as a message of
  its own (`<task id="…" state="completed">`) and starts to work. Only work that began that
  way is told as `:woken`: any other begins with a prompt of the MC's, which has its answer
  over ACP. A result that comes while the session works is read by the turn in progress.
  """

  defstruct busy: MapSet.new(), failed: %{}, result: nil, woken: false

  @type t :: %__MODULE__{
          busy: MapSet.t(String.t()),
          failed: %{String.t() => map},
          result: String.t() | nil,
          woken: boolean
        }

  @type outcome :: :completed | :interrupted | {:failed, map}

  @typedoc """
  What came of an event: the thread's own session set to work by the message `id`, a
  subagent's session set to work, or one of the two at rest again.
  """
  @type change ::
          {:woken, String.t()} | {:busy, String.t()} | {:idle, String.t(), outcome}

  @types ["session.status", "session.idle", "session.error", "message.part.updated"]

  @doc "Whether `type` is an event `heard/3` reads."
  @spec reads?(String.t()) :: boolean
  def reads?(type), do: type in @types

  @doc "The sessions that work, as the server lists them once its events are followed (again)."
  @spec listed(t, [String.t()], String.t()) :: t
  def listed(activity, sessions, own) do
    busy = MapSet.new(sessions)
    %__MODULE__{busy: busy, woken: activity.woken and own in busy}
  end

  @doc "Reads one event of the server, for the thread whose own session is `own`."
  @spec heard(t, map, String.t()) :: {change | nil, t}
  def heard(activity, %{"type" => type, "properties" => %{} = properties}, own),
    do: heard(activity, type, properties, own)

  def heard(activity, _event, _own), do: {nil, activity}

  defp heard(activity, "session.status", %{"sessionID" => id, "status" => status}, own) do
    case status do
      %{"type" => "idle"} -> idle(activity, id, own)
      %{"type" => type} when type in ["busy", "retry"] -> busy(activity, id, own)
      _ -> {nil, activity}
    end
  end

  # OpenCode sends both this and the idle status: the second changes nothing.
  defp heard(activity, "session.idle", %{"sessionID" => id}, own), do: idle(activity, id, own)

  # OpenCode compacts a session that outgrew its context, and goes on.
  defp heard(activity, "session.error", %{"error" => %{"name" => "ContextOverflowError"}}, _own),
    do: {nil, activity}

  defp heard(activity, "session.error", %{"sessionID" => id, "error" => %{} = error}, _own)
       when is_binary(id),
       do: {nil, put_in(activity.failed[id], error)}

  defp heard(activity, "message.part.updated", %{"part" => part}, own) do
    with %{"type" => "text", "sessionID" => ^own, "messageID" => message, "text" => text} <- part,
         true <- is_binary(text) and text =~ ~r/\A\s*<task id="[^"]+" state="(completed|error)">/,
         false <- own in activity.busy do
      {nil, %{activity | result: message}}
    else
      _ -> {nil, activity}
    end
  end

  defp heard(activity, _type, _properties, _own), do: {nil, activity}

  defp busy(activity, id, own) do
    now = %{activity | busy: MapSet.put(activity.busy, id)}

    cond do
      id in activity.busy -> {nil, activity}
      id != own -> {{:busy, id}, now}
      activity.result == nil -> {nil, now}
      true -> {{:woken, activity.result}, %{now | result: nil, woken: true}}
    end
  end

  defp idle(activity, id, own) do
    {error, failed} = Map.pop(activity.failed, id)
    now = %{activity | busy: MapSet.delete(activity.busy, id), failed: failed}

    cond do
      id not in activity.busy -> {nil, now}
      id != own -> {{:idle, id, outcome(error)}, now}
      activity.woken -> {{:idle, id, outcome(error)}, %{now | woken: false}}
      true -> {nil, now}
    end
  end

  defp outcome(nil), do: :completed
  defp outcome(%{"name" => "MessageAbortedError"}), do: :interrupted
  defp outcome(error), do: {:failed, error}
end
