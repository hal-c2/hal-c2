defmodule HalC2.AcpCallLabelsPropTest do
  @moduledoc """
  What a registry agent's tool calls are called (review of hal-c2#4455), in the runtime
  itself (`HalC2.Acp.ThreadRuntime`) with the agent's updates handed to it. A command, a file
  change and another tool are announced, given titles and told what they run or change in
  any order, take their titles back (`HalC2.Acp.Generation`), and the next MC may go on with
  the runtime's state anywhere among it:

  - a command or a file change that said what it runs or changes is called by the last of
    those, whatever becomes of its title, also when both read the same;
  - until then it is called by the first title since it had none;
  - any other tool is called by its last title;
  - a call that took its title back, and has no other name, reads as one that never had any.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Acp.ThreadRuntime
  alias HalC2.StreamState

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @thread "t1"
  # Each call's kind in ACP, and how it reads without any name.
  @calls %{
    "c1" => {"execute", "Command"},
    "c2" => {"execute", "Command"},
    "f1" => {"edit", "File change"},
    "t1" => {"other", "other"}
  }

  property "a call is called by what it says it is, else by the title it has",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            kill(Process.get(:runtime))
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model: call -> `{label, whether it named itself}`

  def initial_state, do: %{}

  def command(_state) do
    call = elements(Map.keys(@calls))

    frequency([
      {6, {:call, __MODULE__, :says, [call, title(), name()]}},
      {3, {:call, __MODULE__, :takes_back, [call, name()]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  # Titles and names are often the same words.
  defp title, do: oneof([nil, "make", "a.ex", "Run `make`"])
  defp name, do: frequency([{3, nil}, {1, "make"}, {1, "a.ex"}])

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :restart, []}), do: state

  def next_state(state, _result, {:call, _, :takes_back, [call, name]}) do
    {_kind, plain} = @calls[call]

    case state[call] do
      {_, true} -> state
      _ -> Map.put(state, call, {plain, false})
    end
    |> named(call, name)
  end

  def next_state(state, _result, {:call, _, :says, [call, title, name]}) do
    {kind, plain} = @calls[call]

    label =
      case {state[call], title} do
        {nil, nil} -> {plain, false}
        # A command is announced by what its title quotes.
        {nil, "Run `make`"} when kind == "execute" -> {"make", false}
        {nil, title} -> {title, false}
        {{^plain, false}, title} when title != nil -> {title, false}
        {_, title} when kind == "other" and title != nil -> {title, false}
        {label, _} -> label
      end

    state |> Map.put(call, label) |> named(call, name)
  end

  # What another tool is given is not its name.
  defp named(state, "t1", _name), do: state
  defp named(state, _call, nil), do: state
  defp named(state, call, name), do: Map.put(state, call, {name, true})

  def postcondition(state, call, seen) do
    state = next_state(state, nil, call)
    seen == Map.new(state, fn {call, {label, _}} -> {call, label} end)
  end

  # --- commands: each returns what the thread calls every call

  def says(call, title, name), do: tell(call, if(title, do: %{"title" => title}, else: %{}), name)
  def takes_back(call, name), do: tell(call, %{:cleared => ["title"]}, name)

  defp tell(call, fields, name) do
    {kind, _} = @calls[call]
    known? = Map.has_key?(seen(), call)

    named =
      cond do
        name == nil -> %{}
        kind == "edit" -> %{"locations" => [%{"path" => name}]}
        true -> %{"rawInput" => %{"command" => name}}
      end

    update =
      %{
        "sessionUpdate" => if(known?, do: "tool_call_update", else: "tool_call"),
        "toolCallId" => call,
        "kind" => kind,
        "status" => "in_progress"
      }
      |> Map.merge(fields)
      |> Map.merge(named)

    message =
      {:json_rpc, nil,
       {:notification, "session/update", %{"sessionId" => "s1", "update" => update}}}

    within(fn state ->
      {:noreply, state} = ThreadRuntime.handle_info(message, state)
      state
    end)

    seen()
  end

  # The next MC goes on with what this one saved.
  def restart do
    saved = :erlang.term_to_binary(:sys.get_state(Process.get(:runtime)))
    kill(Process.get(:runtime))
    run()

    within(fn _new ->
      {:ok, state} = ThreadRuntime.code_change(nil, :erlang.binary_to_term(saved), nil)
      state
    end)

    seen()
  end

  # --- harness

  defp start do
    home = HalC2.Prop.scratch_home("acp-call-labels")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      {Registry, keys: :unique, name: HalC2.Acp.Registry},
      {Registry, keys: :unique, name: HalC2.Plugins.Hooks}
    ])

    ids = %{
      thread: @thread,
      run: "r1",
      root_node: "node:root",
      provider_thread: nil,
      driver: "acpRegistry"
    }

    run()

    within(&%{&1 | agent: "acpRegistry", session_id: "s1", turn: %{ids: ids, segment: 0}})
  end

  defp run do
    {:ok, pid} = GenServer.start(ThreadRuntime, @thread)
    Process.put(:runtime, pid)
  end

  defp kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      5_000 -> raise "the runtime outlived its kill"
    end
  end

  # Runs `fun` on the runtime's state, in the runtime; one that raises there fails the command.
  defp within(fun) do
    test = self()

    :sys.replace_state(Process.get(:runtime), fn state ->
      try do
        state = fun.(state)
        send(test, {:within, :ok})
        state
      catch
        kind, reason ->
          send(test, {:within, Exception.format(kind, reason, __STACKTRACE__)})
          state
      end
    end)

    receive do
      {:within, :ok} -> :ok
      {:within, failure} -> raise failure
    after
      0 -> raise "the runtime did not run the command"
    end
  end

  defp seen do
    for item <- StreamState.list(HalC2.Streams.state(@thread), "turn-item"), into: %{} do
      label =
        case item["type"] do
          "command_execution" -> item["input"]
          "file_change" -> item["fileName"]
          "dynamic_tool" -> item["toolName"]
        end

      {item["nativeItemRef"]["nativeId"], label}
    end
  end
end
