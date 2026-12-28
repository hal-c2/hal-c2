defmodule HalC2.CodexAllowancesPropTest do
  @moduledoc """
  A state machine over what a user always allowed in one Codex thread's session
  (`HalC2.Codex.Allowances` in `HalC2.Codex.ThreadRuntime`): turns in different access modes,
  requests of each kind from the thread and from a subagent's, answers, the thread moved to
  another mode while a request is open, and a session that ends between turns.

  The promise: a request is accepted without the user exactly when they always allowed its
  kind, for the thread that asks, in a turn of the mode the thread was still in, and neither a
  turn in another mode nor the end of the session came since. All others are shown to the
  user, and what Codex is told is the user's own answer.

  Turns run on the fake app-server in `test/support/fake_codex.py`: one saying "wait" stays
  open until stopped, and each request is handed to the runtime as Codex's.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.JsonRpc.Connection
  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-thread"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 10_000
  @ended ~w(completed failed interrupted cancelled)
  @modes ~w(approval-required auto-accept-edits)
  @asks [:command, :file_change, :old_command, :old_patch, :wider]

  setup_all do
    HalC2.Prop.trap_real_clis(codex_command: ["python3", "-u", @fake_codex])
  end

  property "a request is accepted unasked exactly when the user always allowed its kind",
    numtests: HalC2.Prop.numtests(25),
    max_size: 25 do
    forall cmds <- more_commands(2, commands(__MODULE__)) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            HalC2.Prop.restore_env()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("codex-allowances")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    File.mkdir_p!(Path.join(home, "codex"))
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    HalC2.Prop.put_env(:codex_command, ["python3", "-u", @fake_codex])
    HalC2.Prop.put_system_env("CODEX_HOME", Path.join(home, "codex"))
    HalC2.Prop.put_system_env("FAKE_CODEX_LOG", Path.join(home, "codex-requests.log"))
    Process.put(:log, Path.join(home, "codex-requests.log"))

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      HalC2.Mcp,
      {Registry, keys: :unique, name: HalC2.Codex.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Claude.Registry},
        id: :claude_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Acp.Registry},
        id: :acp_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Pi.Registry},
        id: :pi_registry
      ),
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
      HalC2.Settings
    ])

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Codex",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => hd(@modes),
        "interactionMode" => "default",
        "worktreePath" => work
      })
  end

  # --- model ---------------------------------------------------------------------

  # n: the commands run so far, which number turns and requests. mode: the thread's access
  # mode. turn: the running turn's, or nil. given_in: the mode of the latest turn, which
  # `allowed` was given in. open: the requests waiting on the user. once: every request whose
  # kind was ever allowed, which are asked again the most: an allowance that outlives its
  # end shows on no other.
  def initial_state,
    do: %{n: 0, mode: hd(@modes), turn: nil, given_in: nil, allowed: [], open: [], once: []}

  def command(%{turn: nil} = state) do
    n = state.n + 1

    frequency([
      {6, {:call, __MODULE__, :turn, [n, oneof([state.mode, elements(@modes)])]}},
      # A session's end shows only on what it ends.
      {if(state.allowed == [], do: 1, else: 6),
       {:call, __MODULE__, :end_session, [n, oneof([:released, :exited])]}}
    ])
  end

  def command(state) do
    n = state.n + 1

    frequency(
      [
        {6, {:call, __MODULE__, :ask, [n, elements(@asks), elements([:thread, :subagent])]}},
        {1, {:call, __MODULE__, :move, [n, elements(@modes)]}},
        {2, {:call, __MODULE__, :stop, [n]}}
      ] ++
        for(
          {ask, from} <- state.once,
          do: {6, {:call, __MODULE__, :ask, [n, ask, from]}}
        ) ++
        for {id, _kind, _ask} <- state.open do
          {4,
           {:call, __MODULE__, :answer,
            [
              n,
              id,
              frequency([
                {4, oneof(~w(acceptForSession acceptAlways))},
                {1, oneof(~w(accept decline))}
              ])
            ]}}
        end
    )
  end

  def precondition(state, {:call, _, name, [n | args]}) do
    n == state.n + 1 and
      case {name, args} do
        {name, _} when name in [:turn, :end_session] -> state.turn == nil
        {:answer, [id, _]} -> state.turn != nil and List.keymember?(state.open, id, 0)
        _ -> state.turn != nil
      end
  end

  def next_state(state, _result, {:call, _, name, [n | args]}),
    do: moved(%{state | n: n}, name, n, args)

  defp moved(state, :turn, _n, [mode]) do
    allowed = if mode == state.given_in, do: state.allowed, else: []
    %{state | mode: mode, turn: mode, given_in: mode, allowed: allowed}
  end

  defp moved(state, :end_session, _n, _), do: %{state | allowed: []}
  defp moved(state, :move, _n, [mode]), do: %{state | mode: mode}
  defp moved(state, :stop, _n, []), do: %{state | turn: nil, open: []}

  defp moved(state, :ask, n, [ask, from]) do
    kind = kind(ask, from)

    if kind in state.allowed,
      do: state,
      else: %{state | open: [{n, kind, {ask, from}} | state.open]}
  end

  defp moved(state, :answer, _n, [id, decision]) do
    {{_, kind, ask}, open} = List.keytake(state.open, id, 0)
    always? = decision in ~w(acceptForSession acceptAlways) and kind != nil

    if always? and state.mode == state.turn,
      do: %{
        state
        | open: open,
          allowed: [kind | state.allowed],
          once: Enum.uniq([ask | state.once])
      },
      else: %{state | open: open}
  end

  defp kind(:wider, _from), do: nil
  defp kind(ask, from) when ask in [:command, :old_command], do: {from, :command}
  defp kind(ask, from) when ask in [:file_change, :old_patch], do: {from, :file_change}

  def postcondition(state, {:call, _, :ask, [_n, ask, from]}, seen) do
    if kind(ask, from) in state.allowed,
      do: seen == {:accepted, if(old?(ask), do: "approved", else: "accept")},
      else: seen == :asked
  end

  def postcondition(_state, {:call, _, :answer, [_n, _id, decision]}, {told, status}),
    do: status == "resolved" and told in told(decision)

  def postcondition(_state, _call, result), do: result == :ok

  # What Codex is told, in its words and an older one's.
  defp told("accept"), do: ~w(accept approved)
  defp told("decline"), do: ~w(decline denied)
  defp told(_always), do: ~w(acceptForSession approved_for_session)

  defp old?(ask), do: ask in [:old_command, :old_patch]

  # --- commands ------------------------------------------------------------------

  # The user sends a message with the thread in `mode`, and its turn runs on.
  def turn(n, mode) do
    move(n, mode)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "message:#{n}",
        "text" => "wait #{n}",
        "attachments" => [],
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "dispatchMode" => %{"type" => "queue_after_active"}
      })

    await(fn -> latest_run()["status"] == "running" and latest_run()["ordinal"] end)
    :ok
  end

  def move(_n, mode) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "threadId" => @tid,
        "runtimeMode" => mode
      })

    :ok
  end

  def stop(_n) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => @tid,
        "runId" => latest_run()["id"]
      })

    await(fn -> latest_run()["status"] in @ended end)
    :ok
  end

  def end_session(_n, :released), do: Orchestration.release_session(@tid)

  # The app-server exits; the runtime has seen it go once it answers.
  def end_session(_n, :exited) do
    with pid when is_pid(pid) <- runtime(),
         conn when is_pid(conn) <- :sys.get_state(pid).conn do
      Connection.stop(conn)
      :sys.get_state(pid)
    end

    :ok
  end

  # Codex asks request `n`: what the MC answered at once, or that the user is asked.
  def ask(n, ask, from) do
    runtime = runtime()
    %{conn: conn, native_thread_id: native} = :sys.get_state(runtime)
    thread = if from == :thread, do: native, else: "subagent"
    {method, params} = request(ask, thread, "item-#{n}")
    send(runtime, {:json_rpc, conn, {:request, "ask-#{n}", method, params}})
    :sys.get_state(runtime)

    case {told_codex(n), entity("runtime-request", request_id(n))} do
      {nil, %{"status" => "pending"}} -> :asked
      {decision, nil} when decision != nil -> {:accepted, decision}
      other -> other
    end
  end

  # The user answers request `id`: what Codex is told, and how the request stands.
  def answer(_n, id, decision) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => @tid,
        "requestId" => request_id(id),
        "decision" => decision
      })

    {told_codex(id), entity("runtime-request", request_id(id))["status"]}
  end

  # --- the real side ---------------------------------------------------------------

  defp request(:command, thread, item),
    do:
      {"item/commandExecution/requestApproval",
       %{"threadId" => thread, "itemId" => item, "command" => "run #{item}"}}

  defp request(:file_change, thread, item),
    do: {"item/fileChange/requestApproval", %{"threadId" => thread, "itemId" => item}}

  defp request(:old_command, thread, item),
    do:
      {"execCommandApproval",
       %{"conversationId" => thread, "callId" => item, "command" => ["run", item]}}

  defp request(:old_patch, thread, item),
    do:
      {"applyPatchApproval",
       %{"conversationId" => thread, "callId" => item, "fileChanges" => %{}}}

  defp request(:wider, thread, item) do
    {method, params} = request(:command, thread, item)
    {method, Map.put(params, "networkApprovalContext", %{"host" => "example.test"})}
  end

  defp request_id(n), do: "runtime-request:codex:item-#{n}"

  # What Codex was told to its request `n`, or nil. The fake logs what it reads in order, so
  # once it has answered a call sent after the reply, the reply's line is there.
  defp told_codex(n) do
    {:ok, _} = Connection.call(:sys.get_state(runtime()).conn, "model/list", %{}, @wait_ms)

    Process.get(:log)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
    |> Enum.find_value(fn entry ->
      if entry["method"] == "response" and entry["params"]["id"] == "ask-#{n}",
        do: entry["params"]["result"]["decision"]
    end)
  end

  defp runtime do
    case Registry.lookup(HalC2.Codex.Registry, @tid) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  defp entity(kind, id), do: StreamState.get(HalC2.Streams.state(@tid), kind)[id]

  defp latest_run,
    do:
      HalC2.Streams.state(@tid)
      |> StreamState.list("run")
      |> Enum.max_by(& &1["ordinal"], fn -> %{} end)

  defp await(done?) do
    unless done?.() do
      receive do
        {:hal_c2_stream, @tid, _} -> await(done?)
      after
        @wait_ms -> raise "the thread never got there: #{inspect(latest_run()["status"])}"
      end
    end
  end
end
