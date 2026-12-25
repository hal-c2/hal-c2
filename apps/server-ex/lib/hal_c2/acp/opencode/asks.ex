defmodule HalC2.Acp.OpenCode.Asks do
  @moduledoc """
  Answers the permission asks of an OpenCode 1 thread's subagents. OpenCode 1 leaves
  them out of ACP and waits for their answer without end, so the subagent and the turn
  would hang (OpenCode 2 sends them on). What the user's OpenCode rules allow or deny is
  settled there, and never asked.

  An agent started in Full access has each ask granted, that one time, as the main
  agent's are. In any other mode, and when the mode is not known, each is refused.

  One watcher runs for each connection to an agent with a server, from when the thread's
  own session is known (`watch/4`) until the connection ends; a new mode starts a new
  agent, with a watcher of its own. The server has the asks of every session, and those of
  the thread's own are the user's to answer, over ACP: they are left alone. The watcher
  follows the server's events, and each time it has connected it also goes through the asks
  already waiting, so none asked in between is missed. A stream that ends, and anything
  that fails, is tried again after a pause.

  An ask is refused with a message, which the subagent reads and works on from; without
  one OpenCode would stop it. OpenCode itself ends the other waiting asks of a session
  one of whose asks is refused, without a message.

  The runtime hears `{:opencode_asks, conn, event}`, an event being `{:refused, ask}` or
  `{:failed, reason}`, and shows the user what `notice/1` says of it: nothing OpenCode 1
  sends over ACP tells of a subagent's asks. A grant is not told of.
  """

  alias HalC2.Acp.OpenCode

  @refusal "HAL-C2 refused this: it cannot show a subagent's permission request to the " <>
             "user. Carry on without it, or end your work and say what you need, so that the " <>
             "main agent can do it and ask the user."

  # OpenCode sends a heartbeat every 10 seconds.
  @silence 30_000

  @type ask :: %{optional(String.t()) => term}
  @type event :: {:refused, ask} | {:failed, String.t()}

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
      # event, and what is left to do: `:list`, or an ask to answer.
      stream: nil,
      buffer: "",
      todo: [],
      doing: nil
    })
  end

  @doc "The title and message that tell the user of `event`."
  @spec notice(event) :: %{String.t() => String.t()}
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

  @doc "How long the watcher waits before it tries again."
  def pause, do: Application.get_env(:hal_c2, :opencode_asks_pause_ms, 1_000)

  @doc false
  # A watcher that an older version left, after an upgrade in place: the mode of its agent
  # is not known, so it goes on refusing.
  def step(state, event) when not is_map_key(state, :grants) do
    doing = with {:refuse, ask} <- state.doing, do: {:answer, ask}
    step(Map.merge(state, %{grants: false, doing: doing}), event)
  end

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

  # Settled since: with another of its session, or by a stop.
  defp called({:answer, _ask}, :gone, state), do: next(state)
  defp called(_doing, {:error, reason}, state), do: failed(state, reason)

  # OpenCode says it is connected before anything else, and has the events from then on.
  defp read(state) do
    {blocks, [rest]} = state.buffer |> String.split("\n\n") |> Enum.split(-1)

    todo =
      Enum.flat_map(blocks, fn block ->
        cond do
          block =~ "server.connected" -> [:list]
          block =~ "permission.asked" -> block |> asked() |> Enum.filter(&childs?(&1, state))
          true -> []
        end
      end)

    next(%{state | buffer: rest, todo: state.todo ++ todo})
  end

  defp asked(block) do
    with [_, data] <- Regex.run(~r/^data:(.*)$/m, block),
         {:ok, %{"type" => "permission.asked", "properties" => ask}} <- JSON.decode(data) do
      [ask]
    else
      _ -> []
    end
  end

  defp childs?(%{"id" => id, "sessionID" => session}, state) when is_binary(id),
    do: is_binary(session) and session != state.session

  defp childs?(_ask, _state), do: false

  defp next(%{todo: [:list | todo]} = state) do
    {:call, {OpenCode, :asks, [state.server, state.folder]}, %{state | doing: :list, todo: todo}}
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
    again(state)
  end

  # The asks left to do are found again by the next connection's list.
  defp again(state) do
    if state.stream, do: OpenCode.hang_up(state.stream)
    {:receive, %{DOWN: true}, pause(), %{state | stream: nil, buffer: "", todo: [], doing: nil}}
  end

  defp tell(state, event), do: send(state.runtime, {:opencode_asks, state.conn, event})
end
