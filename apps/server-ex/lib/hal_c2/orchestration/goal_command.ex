defmodule HalC2.Orchestration.GoalCommand do
  @moduledoc """
  The `/goal` commands Codex and Claude run themselves (`HalC2.Codex.Goals.parse/1` says
  what each asks), as the thread's stream decides what one sent into a running turn does
  (upstream #25426). It never joins the turn. A new goal, or a resume, stops the turn; a
  clear or a pause stops only a turn the goal drives (`drives?/2`); any other waits in the
  queue. On another provider `/goal …` is an ordinary message.
  """

  alias HalC2.StreamState

  @providers ~w(codex claudeAgent)

  @doc """
  The goal command `message` is for a provider of `driver`, as `HalC2.Codex.Goals.parse/1`
  reads it, or nil.
  """
  def of(message, driver) do
    text = message["text"]

    if driver in @providers and is_binary(text) and (message["attachments"] || []) == [],
      do: HalC2.Codex.Goals.parse(text)
  end

  @doc """
  Whether a user or a tool caller sent `message`. What the MC sends for an agent, a
  scheduled task's prompt and a flow's stop nobody's turn, whatever they say.
  """
  def sender?(message) do
    message["createdBy"] in [nil, "user", "agent"] and message["creationSource"] != "server" and
      Enum.all?(
        ~w(scheduledTaskId notification delegatedCompletion providerWake fromFlow),
        &(message[&1] in [nil, false])
      )
  end

  @doc "Whether goal command `goal` stops run `run`, whose turn the provider works on."
  def stops?(state, %{"status" => status} = run, goal)
      when status in ~w(preparing starting running) do
    case goal do
      {:set, _objective} -> true
      :resume -> true
      ending when ending in [:clear, :pause] -> drives?(state, run)
      :show -> false
    end
  end

  # A turn that is over and only finishes its background work ("waiting") is not stopped.
  def stops?(_state, _run, _goal), do: false

  @doc """
  Whether the thread's goal drives run `run`: the run's own message set or resumed it, or
  it is active and the provider works toward it in this run. Codex works toward an active
  goal in any turn. Claude checks one as a turn ends, so a turn the user started is its
  own until a check sends Claude back to the goal: its runtime names the run it last
  worked toward the goal in (`goalRunId`), which a goal set before it did so lacks until
  the next check. A turn of the MC's own (a delegated result, a wake) goes on with the goal.
  """
  def drives?(state, run) do
    id = run["userMessageId"]
    message = (is_binary(id) && StreamState.fetch(state, "message", id)) || %{}
    driver = HalC2.Orchestration.driver_for(run["providerInstanceId"] || "codex")
    provider = StreamState.get(state, "provider-thread")[run["providerThreadId"]] || %{}

    case of(message, driver) do
      {:set, _objective} ->
        true

      :resume ->
        true

      _ ->
        match?(%{"status" => "active"}, provider["goal"]) and
          (driver == "codex" or provider["goalRunId"] == run["id"] or not sender?(message))
    end
  end
end
