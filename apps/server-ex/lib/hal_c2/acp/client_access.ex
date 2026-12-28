defmodule HalC2.Acp.ClientAccess do
  @moduledoc """
  What the MC does for a registry agent of `HalC2.Acp.ThreadRuntime` through ACP's client
  methods: it runs commands in terminals (`HalC2.Acp.ClientTerminals`) and writes files, as
  far as the turn's mode and the user's approvals go (`HalC2.Acp.ClientPolicy`).

  All of it is the runtime state's `:client`, nil for an agent that is offered none of this.
  The runtime writes its state to disk, so what a command's environment holds is never in it.
  """

  alias HalC2.Acp.Antigravity.ClientFiles
  alias HalC2.Acp.{ClientDisplay, ClientPolicy, ClientTerminals}
  alias HalC2.JsonRpc.Connection

  @methods ~w(terminal/create terminal/output terminal/wait_for_exit terminal/kill
              terminal/release fs/write_text_file)

  @variable ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/

  @doc "The client methods answered here, for an agent offered them."
  def methods, do: @methods

  @doc """
  The `:client` of an agent about to start for a turn's `context`, nil when it is offered
  nothing: a built-in agent, which has its own tools; one in a sandbox, which what the MC
  runs would be outside of; one kept to a plugin's tools, and a side chat's
  (`HalC2.Mcp.client_access?/1`). What the user approved for the session is kept when the
  same agent starts again (`old`).
  """
  @spec new(String.t(), map, String.t(), map | nil) :: map | nil
  def new(instance, context, thread_id, old) do
    if HalC2.Acp.driver(instance) == "acpRegistry" and not ClientPolicy.contained?(context) and
         HalC2.Mcp.client_access?(thread_id) do
      %{
        # Devin gives a whole command line as the command.
        shell: HalC2.Acp.agent_id(instance) == "devin",
        grants: if(old, do: old.grants, else: []),
        # What each open approval covers, by request id.
        asked: %{},
        terminals: nil,
        # The agent's requests that a terminal answers later.
        waits: MapSet.new(),
        shown: %{}
      }
    end
  end

  @doc "Answers one of `methods/0`."
  @spec request(map, GenServer.server(), term, String.t(), map) :: map
  def request(state, conn, id, method, params) do
    if ClientPolicy.contained?(state.turn || %{}) do
      respond(state, conn, id, {:error, unsupported(method)})
    else
      case answer(method, params, id, state) do
        {:later, state} -> put_in(state.client.waits, MapSet.put(state.client.waits, id))
        {reply, state} -> respond(state, conn, id, reply)
      end
    end
  end

  defp respond(state, conn, id, reply) do
    Connection.respond(conn, id, reply)
    state
  end

  defp unsupported(method), do: %{"code" => -32601, "message" => "#{method} is not supported"}

  defp answer("fs/write_text_file", %{"path" => path, "content" => content}, _id, state)
       when is_binary(path) and is_binary(content) do
    cond do
      Path.type(path) != :absolute ->
        {invalid("ACP fs requests require an absolute path, received '#{path}'."), state}

      not running?(state) ->
        {refused(:deny, "fs/write_text_file", path), state}

      true ->
        {write(path, content, state), state}
    end
  end

  defp answer("fs/write_text_file", _params, _id, state),
    do: {invalid("fs/write_text_file needs a path and content"), state}

  defp answer("terminal/create", params, _id, state) do
    with true <- running?(state),
         :allow <- ClientPolicy.decide(state.turn, state.client.grants, :execute),
         {:ok, session, spec} <- command(params, state.turn),
         true <- folder_allowed?(spec.cwd, state.turn) do
      case created(started(state), session, spec) do
        {{:ok, id}, state} -> {{:ok, %{"terminalId" => id}}, state}
        {{:error, message}, state} -> {failed(message), state}
      end
    else
      {:error, message} -> {invalid(message), state}
      :ask -> {refused(:ask, "terminal/create"), state}
      _ -> {refused(:deny, "terminal/create"), state}
    end
  end

  defp answer(method, params, id, state) do
    terminal = params["terminalId"]

    result =
      if state.client.terminals && is_binary(terminal) do
        alive(
          fn ->
            ask_terminal(method, state.client.terminals, params["sessionId"], terminal, id)
          end,
          :unknown
        )
      else
        :unknown
      end

    case result do
      :later ->
        {:later, state}

      :unknown ->
        {invalid("ACP #{method} received an unknown terminal ID '#{shown_id(terminal)}'."), state}

      reply ->
        {reply, state}
    end
  end

  defp shown_id(id) when is_binary(id), do: id
  defp shown_id(_id), do: ""

  defp ask_terminal("terminal/output", pid, session, terminal, _id),
    do: ClientTerminals.output(pid, session, terminal)

  defp ask_terminal("terminal/kill", pid, session, terminal, _id),
    do: with(:ok <- ClientTerminals.kill(pid, session, terminal), do: {:ok, %{}})

  defp ask_terminal("terminal/wait_for_exit", pid, session, terminal, id),
    do: with(:ok <- ClientTerminals.wait(pid, session, terminal, id), do: :later)

  defp ask_terminal("terminal/release", pid, session, terminal, id),
    do: with(:ok <- ClientTerminals.release(pid, session, terminal, id), do: :later)

  defp write(path, content, state) do
    real =
      case ClientPolicy.resolve(path, state.turn.cwd) do
        {:ok, real} -> real
        :error -> nil
      end

    case ClientPolicy.decide(state.turn, state.client.grants, {:write, real}) do
      :allow ->
        if real != nil and ClientFiles.put(real, content) == :ok,
          do: {:ok, %{}},
          else: failed("Could not write text file '#{path}'.")

      decision ->
        refused(decision, "fs/write_text_file", path)
    end
  end

  # Between turns, and once the user stopped one, the agent does nothing.
  defp running?(state), do: state.turn != nil and not state.interrupted

  defp invalid(message), do: {:error, %{"code" => -32602, "message" => message}}

  defp failed(message), do: {:error, %{"code" => -32603, "message" => message}}

  defp refused(decision, method, path \\ nil),
    do: {:error, ClientPolicy.refusal(decision, method, path)}

  # The command `terminal/create` names, or what is wrong with it.
  defp command(params, turn) do
    args = params["args"] || []
    env = params["env"] || []
    cwd = params["cwd"] || turn.cwd
    limit = params["outputByteLimit"]

    cond do
      not is_binary(params["sessionId"]) ->
        {:error, "terminal/create needs a sessionId"}

      not (text?(params["command"]) and params["command"] != "") ->
        {:error, "terminal/create needs a command"}

      not (is_list(args) and Enum.all?(args, &text?/1)) ->
        {:error, "terminal/create takes args as a list of strings"}

      not (is_list(env) and Enum.all?(env, &variable?/1)) ->
        {:error, "terminal/create takes env as a list of names and values"}

      not (is_nil(limit) or (is_integer(limit) and limit >= 0)) ->
        {:error, "terminal/create takes outputByteLimit as a number of bytes"}

      not (text?(cwd) and Path.type(cwd) == :absolute and File.dir?(cwd)) ->
        {:error, "terminal/create needs cwd to be the absolute path of a folder"}

      true ->
        env = for %{"name" => name, "value" => value} <- env, do: {name, value}
        spec = %{command: params["command"], args: args, cwd: cwd, env: env, limit: limit}
        {:ok, params["sessionId"], spec}
    end
  end

  defp text?(value), do: is_binary(value) and not String.contains?(value, <<0>>)

  defp variable?(%{"name" => name, "value" => value}),
    do: is_binary(name) and name =~ @variable and text?(value)

  defp variable?(_entry), do: false

  # A mode that keeps the agent to the workspace has its commands start in it.
  defp folder_allowed?(cwd, turn) do
    with true <- turn.runtime_mode != "full-access",
         {:ok, real} <- HalC2.Paths.real(cwd),
         {:ok, root} <- HalC2.Paths.real(turn.cwd) do
      ClientPolicy.under?(real, root)
    else
      false -> true
      _ -> false
    end
  end

  # The process that runs the agent's commands, started by the first one with what the
  # agent's own program was given: the project's environment, the agent's settings and the
  # thread it runs for, not HAL-C2's address and credential.
  defp started(%{client: %{terminals: nil}} = state) do
    with {:ok, command, env} <-
           HalC2.Acp.command(state.agent, state.mode, trusted: state.trusted),
         env = env ++ [{"HAL_C2_THREAD_ID", state.thread_id}],
         {:ok, pid} <-
           ClientTerminals.start_link(
             thread_id: state.thread_id,
             env: HalC2.ProjectEnvironment.for_turn(state.turn, env, command),
             shell: state.client.shell
           ),
         do: put_in(state.client.terminals, pid),
         else: (_ -> state)
  end

  defp started(state), do: state

  defp created(state, session, spec) do
    refused = {:error, "Could not start terminal command '#{spec.command}'."}

    if pid = state.client.terminals,
      do: {alive(fn -> ClientTerminals.create(pid, session, spec) end, refused), state},
      else: {refused, state}
  end

  # The terminals' process may have ended, its exit not read yet (`gone/1`).
  defp alive(call, otherwise) do
    call.()
  catch
    :exit, _ -> otherwise
  end

  # --- approvals -------------------------------------------------------------------

  @doc "Notes what the approval `request_id` covers (`ClientPolicy.covers/1`)."
  def asked(%{client: %{}} = state, request_id, covers) when covers != nil,
    do: put_in(state.client.asked[request_id], covers)

  def asked(state, _request_id, _covers), do: state

  @doc "The user answered an approval: what it covers is theirs to do now, for its scope."
  def answered(%{client: %{asked: asked}} = state, request_id, decision)
      when is_map_key(asked, request_id) do
    {covers, asked} = Map.pop!(asked, request_id)

    scope =
      case decision do
        "accept" -> :turn
        d when d in ["acceptForSession", "acceptAlways"] -> :session
        _ -> nil
      end

    grants = state.client.grants

    grants =
      if scope && state.turn,
        do: ClientPolicy.grant(grants, state.turn, covers, scope),
        else: grants

    %{state | client: %{state.client | asked: asked, grants: grants}}
  end

  def answered(state, _request_id, _decision), do: state

  @doc """
  Whether an approval the agent asks for is one the user gave already: `:yes` for files
  they approved, `:no` for a command or files they did not or no longer do, which is asked
  about even where the same tool was allowed before, and `:unknown` for the rest.
  """
  @spec approved(map, ClientPolicy.covers() | nil) :: :yes | :no | :unknown
  def approved(%{client: %{grants: grants}, turn: turn}, covers) when covers != nil do
    cond do
      not ClientPolicy.granted?(turn, grants, covers) -> :no
      match?({:write, [_ | _]}, covers) -> :yes
      true -> :unknown
    end
  end

  def approved(_state, _covers), do: :unknown

  # --- the terminals' process -------------------------------------------------------

  @doc "What the terminals tell the runtime."
  def event(%{client: %{terminals: pid}} = state, pid, {:answer, id, result}) do
    if state.conn, do: Connection.respond(state.conn, id, {:ok, result})
    put_in(state.client.waits, MapSet.delete(state.client.waits, id))
  end

  def event(%{client: %{terminals: pid}} = state, pid, {event, terminal}),
    do: ClientDisplay.event(state, event, terminal)

  def event(state, _pid, _event), do: state

  @doc "The turn was stopped or is over: no command of it is left running."
  def end_commands(%{client: %{terminals: pid}} = state) when is_pid(pid) do
    ClientTerminals.end_all(pid)
    heard(state)
  end

  def end_commands(state), do: state

  @doc "As `end_commands/1`, for the turn's end: its tool calls and open approvals go too."
  def end_turn(%{client: %{}} = state) do
    state = end_commands(state)
    %{state | client: %{state.client | asked: %{}, shown: %{}}}
  end

  def end_turn(state), do: state

  @doc "The agent's session ended: its terminals end with it."
  def stop(%{client: %{terminals: pid}} = state) when is_pid(pid) do
    ClientTerminals.stop(pid)
    Process.unlink(pid)

    receive do
      {:EXIT, ^pid, _} -> :ok
    after
      0 -> :ok
    end

    state |> heard() |> gone()
  end

  def stop(state), do: state

  @doc """
  The terminals' process is gone, by a crash or with the MC that ran it: what the agent
  still waits on is answered, and the terminals it names are unknown.
  """
  def gone(%{client: %{waits: waits}} = state) do
    if state.conn do
      for id <- waits do
        error = %{"code" => -32603, "message" => "The terminal ended with the HAL-C2 server."}
        Connection.respond(state.conn, id, {:error, error})
      end
    end

    %{state | client: %{state.client | terminals: nil, waits: MapSet.new(), shown: %{}}}
  end

  def gone(state), do: state

  # What the terminals said before the call that ended them returned.
  defp heard(state) do
    receive do
      {:client_terminals, pid, event} -> state |> event(pid, event) |> heard()
    after
      0 -> state
    end
  end
end
