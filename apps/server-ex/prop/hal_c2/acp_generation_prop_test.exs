defmodule HalC2.AcpGenerationPropTest do
  @moduledoc """
  Prompts to an agent of the second protocol generation (`HalC2.Acp.Generation`), over a
  real connection. The agent acknowledges a prompt, refuses it, and says its session is
  idle, in any order the protocol leaves open, in two sessions at once, and the MC may go
  and adopt the agent anywhere among it:

  - each prompt is answered exactly once: by its refusal, or, once it is acknowledged, by
    the first idle report since it was sent, with what that report says;
  - a prompt sent while the session has one open is refused at once and is not sent, and
    the open one is not disturbed;
  - an idle report answers no prompt of another session, and none twice.
  """

  # Not async: kept programs are on, and the MC's home is the case's own.
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.JsonRpc.Connection
  alias HalC2.Orchestration.Recovery

  # An agent that says what it is told to, and answers nothing by itself.
  @agent """
  import json, sys
  for line in sys.stdin:
      msg = json.loads(line)
      if msg["method"] == "say":
          sys.stdout.write(json.dumps(msg["params"]) + "\\n")
          sys.stdout.flush()
  """
  @sessions ["s1", "s2"]

  property "a prompt is answered once, by the end the agent gives it",
    numtests: HalC2.Prop.numtests(30),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      home = HalC2.Prop.scratch_home("generation")
      HalC2.Prop.put_env(:durable_programs, true)
      Process.flag(:trap_exit, true)
      connect([])
      Connection.ask(conn(), "initialize", %{}, :init)
      say(%{"id" => 1, "result" => %{"info" => %{}, "capabilities" => %{"session" => %{}}}})
      [{:init, {:ok, _}}] = heard()

      try do
        {history, state, result} = run_commands(__MODULE__, cmds)

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      after
        Connection.close(conn())
        drain()
        Recovery.leaving(false)
        HalC2.Prop.restore_env()
        File.rm_rf!(home)
      end
    end
  end

  # --- model: the open prompt of each session, as `{number, acknowledged?, end}`

  def initial_state, do: %{open: %{}, sent: 0}

  def command(state) do
    waiting = for {session, {_, false, _}} <- state.open, do: session

    oneof(
      [
        {:call, __MODULE__, :prompt, [elements(@sessions), state.sent + 1]},
        {:call, __MODULE__, :idle, [elements(@sessions), ending()]},
        {:call, __MODULE__, :restart, []}
      ] ++
        if(waiting == [],
          do: [],
          else: [
            {:call, __MODULE__, :acknowledge, [elements(waiting)]},
            {:call, __MODULE__, :refuse, [elements(waiting)]}
          ]
        )
    )
  end

  defp ending,
    do: elements([:unsaid, "end_turn", "max_tokens", "cancelled", {:failed, "No room"}])

  def precondition(state, {:call, _, :prompt, [_, n]}), do: n == state.sent + 1

  def precondition(state, {:call, _, answer, [session]}) when answer in [:acknowledge, :refuse],
    do: match?({_, false, _}, state.open[session])

  def precondition(_state, _call), do: true

  def next_state(state, _result, call), do: elem(expected(state, call), 1)
  def postcondition(state, call, heard), do: heard == elem(expected(state, call), 0)

  # The answers a command brings, and the state after it.
  defp expected(state, {:call, _, :prompt, [session, n]}) do
    state = %{state | sent: n}

    if state.open[session],
      do: {[{n, {:error, "ACP session '#{session}' already has an active prompt."}}], state},
      else: {[], put_in(state.open[session], {n, false, nil})}
  end

  defp expected(state, {:call, _, :acknowledge, [session]}) do
    case state.open[session] do
      {n, _, nil} -> {[], put_in(state.open[session], {n, true, nil})}
      {n, _, ending} -> {[{n, answer(ending)}], close(state, session)}
    end
  end

  defp expected(state, {:call, _, :refuse, [session]}) do
    {n, _, _} = state.open[session]
    {[{n, {:error, "refused"}}], close(state, session)}
  end

  defp expected(state, {:call, _, :idle, [session, ending]}) do
    case state.open[session] do
      {n, true, _} -> {[{n, answer(ending)}], close(state, session)}
      {n, false, nil} -> {[], put_in(state.open[session], {n, false, ending})}
      _ -> {[], state}
    end
  end

  defp expected(state, {:call, _, :restart, []}), do: {[], state}

  defp close(state, session), do: %{state | open: Map.delete(state.open, session)}

  defp answer(:unsaid), do: {:ok, "end_turn"}
  defp answer({:failed, message}), do: {:error, message}
  defp answer(reason), do: {:ok, reason}

  # --- commands: each returns the prompts answered by it, in order

  def prompt(session, n) do
    before = :sys.get_state(conn()).next_id
    Connection.ask(conn(), {"session/prompt", n}, %{"sessionId" => session}, n)

    # Sent, and so the one its session's answers are for.
    if :sys.get_state(conn()).next_id != before, do: Process.put({:id, session}, before)
    heard()
  end

  def acknowledge(session) do
    say(%{"id" => id(session), "result" => %{}})
    heard()
  end

  def refuse(session) do
    say(%{"id" => id(session), "error" => %{"code" => 1, "message" => "refused"}})
    heard()
  end

  def idle(session, ending) do
    fields =
      case ending do
        :unsaid -> %{}
        {:failed, message} -> %{"stopReason" => "error", "error" => %{"message" => message}}
        reason -> %{"stopReason" => reason}
      end

    update = Map.merge(%{"sessionUpdate" => "state_update", "state" => "idle"}, fields)

    say(%{
      "method" => "session/update",
      "params" => %{"sessionId" => session, "update" => update}
    })

    heard()
  end

  # The MC goes, and the next one takes the agent up from the last checkpoint.
  def restart do
    old = conn()
    Recovery.leaving(true)
    Connection.stop(old)
    Recovery.leaving(false)
    saved = drain()
    connect(adopt: Map.take(saved, [:dir, :offset, :channel]))
    heard()
  end

  # --- the connection and what its handler is told

  defp conn, do: Process.get(:conn)
  defp id(session), do: Process.get({:id, session})

  defp connect(opts) do
    {:ok, conn} =
      Connection.start_link(
        [
          cmd: ["python3", "-u", "-c", @agent],
          handler: self(),
          dialect: :v2,
          program: "ACP",
          durable: "prop",
          generations: true
        ] ++ opts
      )

    Process.put(:conn, conn)
  end

  defp say(message), do: Connection.notify(conn(), "say", Map.put(message, "jsonrpc", "2.0"))

  # The answers up to a mark the agent sends after all it was told before.
  defp heard do
    mark = System.unique_integer([:positive])
    say(%{"method" => "mark", "params" => %{"mark" => mark}})
    heard(conn(), mark, [])
  end

  defp heard(conn, mark, answers) do
    receive do
      {:json_rpc, ^conn, {:notification, "mark", %{"mark" => ^mark}}} ->
        Enum.reverse(answers)

      {:json_rpc, ^conn, {:reply, tag, reply}} ->
        heard(conn, mark, [{tag, brief(tag, reply)} | answers])

      {:json_rpc, ^conn, {:response_after_restart, {_, tag}, reply}} ->
        heard(conn, mark, [{tag, brief(tag, reply)} | answers])

      {:json_rpc, ^conn, {:checkpoint, saved}} ->
        Process.put(:saved, saved)
        heard(conn, mark, answers)

      {:json_rpc, ^conn, _} ->
        heard(conn, mark, answers)
    after
      5_000 -> [:no_mark | answers]
    end
  end

  defp brief(:init, reply), do: reply
  defp brief(_, {:ok, result}), do: {:ok, result["stopReason"]}
  defp brief(_, {:error, error}), do: {:error, error["message"]}

  # Everything a stopped connection left, and the last checkpoint of it.
  defp drain do
    receive do
      {:json_rpc, _, {:checkpoint, saved}} ->
        Process.put(:saved, saved)
        drain()

      {:json_rpc, _, _} ->
        drain()

      {:EXIT, _, _} ->
        drain()
    after
      0 -> Process.get(:saved)
    end
  end
end
