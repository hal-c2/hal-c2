defmodule HalC2.McpOutsidePropTest do
  @moduledoc """
  The outside credentials of `HalC2.Mcp` (`outside/2`, `revoke_outside/1`), which an
  agent outside any thread signs in with (the terminal's thread commands mint one for
  each command), against a model of their promises, beside the thread credentials
  agents inside HAL-C2 hold:

    * a minted outside credential answers until it is revoked, and the sessions it
      opened live until it ends them or is revoked;
    * revoking one outside credential touches no other: no other outside one, no
      thread's, and no session they opened; revoking a thread never touches an outside
      one, and `revoke_outside/1` given a thread's credential revokes nothing;
    * only the credential that opened a session ends it;
    * an outside credential lists every tool, and each that acts as the calling thread
      says it needs one; a call of such a tool is refused with `thread_required`.

  The access ceiling a launch from outside is clamped to (`HalC2.Mcp.Tools.clamp_mode/2`)
  is a law of its own: never past the ceiling, and a mode within it is kept.

  An outside credential is a handle (an integer, in minting order); a session too, so a
  counterexample reads `initialize({:outside, 1})`.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  @threads ["t-a", "t-b"]
  @projects [nil, "p-1"]
  @modes HalC2.Mcp.access_ceilings()
  @thread_only ~w(hal_c2_thread_configure delegate_task schedule_task hal_c2_worktree_handoff)

  property "outside credentials keep their promises beside thread credentials",
    numtests: HalC2.Prop.numtests(200),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            {history, state, result} = run_case(cmds)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  property "a launch from outside never runs past the caller's ceiling",
    numtests: HalC2.Prop.numtests(100) do
    forall {mode, ceiling} <- {oneof(@modes), oneof(@modes)} do
      clamped = HalC2.Mcp.Tools.clamp_mode(mode, ceiling)
      rank = &Enum.find_index(@modes, fn m -> m == &1 end)

      rank.(clamped) <= rank.(ceiling) and
        (rank.(mode) > rank.(ceiling) or clamped == mode) and
        clamped in @modes
    end
  end

  defp run_case(cmds) do
    home = HalC2.Prop.scratch_home("mcp-outside")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Subprocess.Durable,
      HalC2.Mcp
    ])

    {:ok, registry} = Agent.start_link(fn -> %{outside: [], threads: %{}, sessions: []} end)
    Process.put(:outside_registry, registry)
    {history, state, result} = run_commands(__MODULE__, cmds)
    Agent.stop(registry)
    HalC2.Prop.stop_services()
    {history, state, result}
  end

  # --- wrappers the commands call ------------------------------------------------

  defp registry, do: Process.get(:outside_registry)

  defp auth({:outside, handle}), do: Agent.get(registry(), &Enum.at(&1.outside, handle - 1))
  defp auth({:thread, thread}), do: Agent.get(registry(), & &1.threads[thread]) || "Bearer none"

  defp request(holder, method, params \\ %{}) do
    body =
      JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})

    HalC2.Mcp.handle_request(auth(holder), %{}, body)
  end

  def mint_outside(project, access) do
    %{authorization: authorization} = HalC2.Mcp.outside(project, access)
    Agent.update(registry(), &%{&1 | outside: &1.outside ++ [authorization]})
    :ok
  end

  def mint_thread(thread) do
    %{authorization: authorization} = HalC2.Mcp.server(thread, "codex")
    Agent.update(registry(), &put_in(&1, [:threads, thread], authorization))
    :ok
  end

  def revoke_outside(holder), do: HalC2.Mcp.revoke_outside(auth(holder))
  def revoke_thread(thread), do: HalC2.Mcp.revoke(thread)

  def ping(holder) do
    {status, _, _} = request(holder, "ping")
    status
  end

  def initialize(holder) do
    case request(holder, "initialize", %{"protocolVersion" => "2025-06-18"}) do
      {200, %{"mcp-session-id" => session_id}, _} ->
        Agent.update(registry(), &%{&1 | sessions: &1.sessions ++ [session_id]})
        :ok

      {status, _, _} ->
        {:error, status}
    end
  end

  def session_live(session) do
    HalC2.Mcp.session?(session_id(session))
  end

  def end_session(holder, session) do
    HalC2.Mcp.end_session(auth(holder), session_id(session))
  end

  defp session_id(session),
    do: Agent.get(registry(), &Enum.at(&1.sessions, session - 1)) || "no-such-session"

  # What a holder sees of the thread-only tools: whether tools/list says they need a
  # thread (all of them, or none), and, for an outside agent, how a call of the first
  # is answered.
  def thread_tools(holder) do
    case request(holder, "tools/list") do
      {200, _, %{"result" => %{"tools" => tools}}} ->
        described = Map.new(tools, &{&1["name"], &1["description"]})
        said = Enum.map(@thread_only, &(described[&1] =~ "Needs a calling thread"))

        case holder do
          {:outside, _} ->
            {200, _, %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}}} =
              request(holder, "tools/call", %{"name" => hd(@thread_only), "arguments" => %{}})

            {Enum.uniq(said), JSON.decode!(text)["code"]}

          {:thread, _} ->
            {Enum.uniq(said), nil}
        end

      {status, _, _} ->
        status
    end
  end

  # --- the model -------------------------------------------------------------------

  # `outside`: handle => live?; `threads`: the threads with a live credential;
  # `sessions`: session => its opener, {:outside, handle} or {:thread, thread}, while it lives.
  def initial_state, do: %{outside: %{}, threads: MapSet.new(), sessions: %{}, opened: 0}

  defp holder(state) do
    handles = Map.keys(state.outside)

    oneof(
      [{:thread, oneof(@threads)}] ++
        if(handles == [], do: [], else: [{:outside, oneof(handles)}])
    )
  end

  def command(state) do
    sessions = Enum.to_list(1..max(state.opened, 1))

    frequency([
      {3, {:call, __MODULE__, :mint_outside, [oneof(@projects), oneof(@modes)]}},
      {2, {:call, __MODULE__, :mint_thread, [oneof(@threads)]}},
      {2, {:call, __MODULE__, :revoke_outside, [holder(state)]}},
      {1, {:call, __MODULE__, :revoke_thread, [oneof(@threads)]}},
      {3, {:call, __MODULE__, :ping, [holder(state)]}},
      {3, {:call, __MODULE__, :initialize, [holder(state)]}},
      {2, {:call, __MODULE__, :session_live, [oneof(sessions)]}},
      {2, {:call, __MODULE__, :end_session, [holder(state), oneof(sessions)]}},
      {1, {:call, __MODULE__, :thread_tools, [holder(state)]}}
    ])
  end

  # A session is only opened by a credential that answers, so handles stay in step.
  def precondition(state, {:call, _, :initialize, [holder]}), do: live?(state, holder)
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :mint_outside, _}),
    do: %{state | outside: Map.put(state.outside, map_size(state.outside) + 1, true)}

  def next_state(state, _result, {:call, _, :mint_thread, [thread]}),
    do: %{state | threads: MapSet.put(state.threads, thread)}

  def next_state(state, _result, {:call, _, :revoke_outside, [{:outside, handle}]}),
    do: %{state | outside: %{state.outside | handle => false}} |> drop({:outside, handle})

  def next_state(state, _result, {:call, _, :revoke_thread, [thread]}),
    do: %{state | threads: MapSet.delete(state.threads, thread)} |> drop({:thread, thread})

  def next_state(state, _result, {:call, _, :initialize, [holder]}) do
    opened = state.opened + 1
    %{state | opened: opened, sessions: Map.put(state.sessions, opened, holder)}
  end

  def next_state(state, _result, {:call, _, :end_session, [holder, session]}) do
    if live?(state, holder) and state.sessions[session] == holder,
      do: %{state | sessions: Map.delete(state.sessions, session)},
      else: state
  end

  def next_state(state, _result, _call), do: state

  defp drop(state, holder),
    do: %{state | sessions: Map.reject(state.sessions, fn {_, opener} -> opener == holder end)}

  defp live?(state, {:outside, handle}), do: state.outside[handle] == true
  defp live?(state, {:thread, thread}), do: MapSet.member?(state.threads, thread)

  def postcondition(state, {:call, _, :ping, [holder]}, status),
    do: status == if(live?(state, holder), do: 200, else: 401)

  def postcondition(_state, {:call, _, :initialize, _}, result), do: result == :ok

  def postcondition(state, {:call, _, :session_live, [session]}, live),
    do: live == Map.has_key?(state.sessions, session)

  def postcondition(state, {:call, _, :end_session, [holder, session]}, result) do
    opener = state.sessions[session]

    expected =
      cond do
        not live?(state, holder) -> :error
        opener == nil or opener == holder -> :ok
        true -> :error
      end

    result == expected
  end

  def postcondition(state, {:call, _, :thread_tools, [{:outside, _} = holder]}, result) do
    if live?(state, holder), do: result == {[true], "thread_required"}, else: result == 401
  end

  # A thread's own credential runs these tools as its thread: never told it needs one.
  def postcondition(state, {:call, _, :thread_tools, [{:thread, _} = holder]}, result) do
    if live?(state, holder), do: result == {[false], nil}, else: result == 401
  end

  def postcondition(_state, _call, result), do: result == :ok
end
