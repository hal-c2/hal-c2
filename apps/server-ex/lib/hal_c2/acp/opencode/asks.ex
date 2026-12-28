defmodule HalC2.Acp.OpenCode.Asks do
  @moduledoc """
  Follows the events of an OpenCode 1 agent's server for what ACP leaves out: it answers
  the permission asks of the thread's subagents, and tells the runtime when a subagent's
  session works, when it has ended, and when OpenCode sets the thread's own session to work
  without a prompt (`HalC2.Acp.OpenCode.Activity`).

  OpenCode 1 leaves a subagent's permission asks out of ACP and waits for their answer
  without end, so the subagent and the turn would hang (OpenCode 2 sends them on). What the
  user's OpenCode rules allow or deny is settled there, and never asked.

  An agent started in Full access has each ask granted, that one time, as the main
  agent's are. In any other mode, and when the mode is not known, each is refused.

  One watcher runs for each connection to an agent with a server, from when the thread's
  own session is known (`watch/4`) until the connection ends; a new mode starts a new
  agent, with a watcher of its own. The server has the asks of every session, and those of
  the thread's own are the user's to answer, over ACP: they are left alone. The watcher
  follows the server's events, and each time it has connected it also goes through the asks
  already waiting and the sessions that work, so nothing in between is missed. A stream that
  ends, and anything that fails, is tried again after a pause: for as long as the agent runs,
  and after a longer pause each time it fails in a row, up to 30 seconds. A server
  that is slow to answer holds up the watcher alone, never the runtime or its turn.

  An ask is refused with a message, which the subagent reads and works on from; without
  one OpenCode would stop it. OpenCode itself ends the other waiting asks of a session
  one of whose asks is refused, without a message.

  The runtime hears `{:opencode_asks, conn, event}`. For `{:refused, ask}` and `{:failed,
  reason}` it shows the user what `notice/1` says: nothing OpenCode 1 sends over ACP tells
  of a subagent's asks. A grant is not told of.
  """

  alias HalC2.Acp.OpenCode
  alias HalC2.Acp.OpenCode.Activity

  @refusal "HAL-C2 refused this: it cannot show a subagent's permission request to the " <>
             "user. Carry on without it, or end your work and say what you need, so that the " <>
             "main agent can do it and ask the user."

  # OpenCode sends a heartbeat every 10 seconds.
  @silence 30_000

  @longest_pause 30_000

  @type ask :: %{optional(String.t()) => term}
  @type notice :: {:refused, ask} | {:failed, String.t()}

  @typedoc """
  A session at rest comes with what it said last, where that could be read. `:working` is
  every session that works, told each time the watcher has connected, with the
  `System.monotonic_time/0` it was asked at: one set to work since may be missing.
  """
  @type event ::
          notice
          | {:woken, message :: String.t()}
          | {:busy, session :: String.t()}
          | {:idle, session :: String.t(), Activity.outcome(),
             %{id: String.t(), text: String.t()} | nil}
          | {:working, [String.t()], asked_at :: integer}

  @doc """
  Watches `server`, of the agent on `conn`, for the thread whose own session is
  `session`, and tells the calling process, which it is linked to. `mode` is the runtime
  mode the agent was started in, nil if that is not known.
  """
  @spec watch(OpenCode.server(), pid, String.t(), String.t() | nil) :: pid
  def watch(server, conn, session, mode) do
    HalC2.Pump.spawn_link(__MODULE__, %{
      runtime: self(),
      conn: conn,
      server: server,
      session: session,
      grants: mode == "full-access",
      folder: nil,
      # The open event stream, as `OpenCode.listen/2` gave it, what came of an unfinished
      # event, and what is left to do: `:list`, `:working`, `{:heard, event}`, or an ask
      # to answer.
      stream: nil,
      buffer: "",
      todo: [],
      doing: nil,
      activity: %Activity{},
      # How often it failed since it last had everything from the server.
      failures: 0
    })
  end

  @doc "The title and message that tell the user of `event`."
  @spec notice(notice) :: %{String.t() => String.t()}
  def notice({:refused, ask}) do
    permission = if is_binary(ask["permission"]), do: ask["permission"], else: "permission"
    patterns = for pattern <- List.wrap(ask["patterns"]), is_binary(pattern), do: pattern
    about = if patterns == [], do: "", else: " (#{Enum.join(patterns, ", ")})"

    %{
      "title" => "Refused a subagent's permission request",
      "message" =>
        "HAL-C2 refused a subagent's request for \"#{permission}\"#{about}: OpenCode 1 " <>
          "has no way for you to answer a subagent. To let subagents do this, allow " <>
          "\"#{permission}\" in the permissions of your OpenCode configuration."
    }
  end

  def notice({:failed, reason}) do
    %{
      "title" => "Cannot answer subagents' permission requests",
      "message" =>
        "A subagent that asks for permission now waits without an answer, and HAL-C2 " <>
          "keeps trying to answer it. If the turn does not end, stop it. #{reason}"
    }
  end

  # How long the watcher waits before it tries again, after so many `failures` in a row.
  defp pause(failures) do
    first = Application.get_env(:hal_c2, :opencode_asks_pause_ms, 1_000)
    min(first * 2 ** min(max(failures - 1, 0), 16), @longest_pause)
  end

  @doc false
  # A watcher that an older version left, after an upgrade in place: the mode of its agent
  # is not known, so it goes on refusing.
  def step(state, event) when not is_map_key(state, :grants) do
    doing = with {:refuse, ask} <- state.doing, do: {:answer, ask}
    step(Map.merge(state, %{grants: false, doing: doing}), event)
  end

  def step(state, event) when not is_map_key(state, :activity),
    do: step(Map.put(state, :activity, %Activity{}), event)

  def step(state, event) when not is_map_key(state, :failures),
    do: step(Map.put(state, :failures, 0), event)

  def step(state, :start) do
    Process.monitor(state.conn)
    open(state)
  end

  def step(state, {:called, result}), do: called(state.doing, result, state)

  def step(_state, {:message, {:DOWN, _, :process, _, _}}), do: {:done, :ok}

  def step(%{stream: nil} = state, _paused_or_stale), do: open(state)
  def step(state, :timeout), do: failed(state, "OpenCode's event stream went silent.")

  def step(state, {:message, message}) do
    case OpenCode.heard(state.stream, message) do
      {:ok, stream, data} -> read(%{state | stream: stream, buffer: state.buffer <> data})
      :ended -> again(state)
      {:error, reason} -> failed(state, reason)
    end
  end

  # The session's own folder: a thread that moved, or was forked, runs one of another.
  defp open(state),
    do: {:call, {OpenCode, :folder, [state.server, state.session]}, %{state | doing: :folder}}

  defp called(:folder, {:ok, folder}, state) do
    {:call, {OpenCode, :listen, [state.server, folder]},
     %{state | doing: :listen, folder: folder}}
  end

  defp called(:listen, {:ok, stream}, state),
    do: next(%{state | stream: stream, buffer: "", todo: []})

  defp called(:list, {:ok, asks}, state),
    do: next(%{state | todo: Enum.filter(asks, &childs?(&1, state)) ++ state.todo})

  defp called({:answer, _ask}, :ok, %{grants: true} = state), do: next(state)

  defp called({:answer, ask}, :ok, state) do
    tell(state, {:refused, ask})
    next(state)
  end

  # The sessions that work are asked for last: what was missed is made up for.
  defp called({:working, _at}, {:ok, nil}, state), do: next(%{state | failures: 0})

  defp called({:working, at}, {:ok, sessions}, state) do
    tell(state, {:working, sessions, at})
    activity = Activity.listed(state.activity, sessions, state.session)
    next(%{state | activity: activity, failures: 0})
  end

  defp called({:idle, session, outcome}, said, state) do
    said = with {:ok, said} <- said, do: said, else: (_ -> nil)
    tell(state, {:idle, session, outcome, said})
    next(state)
  end

  # Settled since: with another of its session, or by a stop.
  defp called({:answer, _ask}, :gone, state), do: next(state)
  defp called(_doing, {:error, reason}, state), do: failed(state, reason)

  # OpenCode says it is connected before anything else, and has the events from then on.
  defp read(state) do
    {blocks, [rest]} = state.buffer |> String.split("\n\n") |> Enum.split(-1)
    todo = Enum.flat_map(blocks, &(&1 |> event() |> asked_for(state)))
    next(%{state | buffer: rest, todo: state.todo ++ todo})
  end

  # Most events are pieces of messages, of no interest here: those are not even decoded.
  @read ["server.connected", "permission.asked", "session.status", "session.idle"] ++
          ["session.error", "<task id="]

  defp event(block) do
    with true <- String.contains?(block, @read),
         [_, data] <- Regex.run(~r/^data:(.*)$/m, block),
         {:ok, %{"type" => type} = event} when is_binary(type) <- JSON.decode(data) do
      event
    else
      _ -> nil
    end
  end

  defp asked_for(nil, _state), do: []
  defp asked_for(%{"type" => "server.connected"}, _state), do: [:list, :working]

  defp asked_for(%{"type" => "permission.asked", "properties" => ask}, state),
    do: if(childs?(ask, state), do: [ask], else: [])

  defp asked_for(%{"type" => type} = event, _state),
    do: if(Activity.reads?(type), do: [{:heard, event}], else: [])

  defp childs?(%{"id" => id, "sessionID" => session}, state) when is_binary(id),
    do: is_binary(session) and session != state.session

  defp childs?(_ask, _state), do: false

  defp next(%{todo: [:list | todo]} = state) do
    {:call, {OpenCode, :asks, [state.server, state.folder]}, %{state | doing: :list, todo: todo}}
  end

  defp next(%{todo: [:working | todo]} = state) do
    {:call, {OpenCode, :busy, [state.server, state.folder]},
     %{state | doing: {:working, System.monotonic_time()}, todo: todo}}
  end

  defp next(%{todo: [{:heard, event} | todo]} = state) do
    {change, activity} = Activity.heard(state.activity, event, state.session)
    state = %{state | activity: activity, todo: todo}

    case change do
      nil ->
        next(state)

      {:idle, session, _outcome} ->
        {:call, {OpenCode, :last_said, [state.server, session]}, %{state | doing: change}}

      change ->
        tell(state, change)
        next(state)
    end
  end

  defp next(%{todo: [ask | todo]} = state) do
    ask_there = [state.server, state.folder, ask["id"]]

    answer =
      if state.grants,
        do: {OpenCode, :grant, ask_there},
        else: {OpenCode, :refuse, ask_there ++ [@refusal]}

    {:call, answer, %{state | doing: {:answer, ask}, todo: todo}}
  end

  defp next(%{todo: []} = state) do
    {:receive, %{tcp: true, tcp_closed: true, tcp_error: true, DOWN: true}, @silence,
     %{state | doing: nil}}
  end

  defp failed(state, reason) do
    tell(state, {:failed, reason})
    again(%{state | failures: state.failures + 1})
  end

  # The asks left to do are found again by the next connection's list.
  defp again(state) do
    if state.stream, do: OpenCode.hang_up(state.stream)

    {:receive, %{DOWN: true}, pause(state.failures),
     %{state | stream: nil, buffer: "", todo: [], doing: nil}}
  end

  defp tell(state, event), do: send(state.runtime, {:opencode_asks, state.conn, event})
end
