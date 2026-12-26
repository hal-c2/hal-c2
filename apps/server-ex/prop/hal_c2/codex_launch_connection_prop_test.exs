defmodule HalC2.CodexLaunchConnectionPropTest do
  @moduledoc """
  A state machine over the app-server of one Codex thread
  (`HalC2.Codex.ThreadRuntime`) and the launch arguments it was started with. Between
  turns the user changes the instance's launch arguments, their connector, the agents'
  access to HAL-C2 and the subagents setting; the app-server is released, replaced after
  an upgrade, and adopted by an MC that restarts; the thread is forked, and an MCP app has
  Codex load it again.

  The promise: whenever a native thread is started, resumed or forked, Codex has the MCP
  servers and features of the launch arguments its own app-server was started with, not
  those of the settings now or of an earlier app-server, beside HAL-C2's servers, the
  user's connector and the subagent switches, which win over the launch arguments'. And
  no value of a launch argument is in the runtime's state, which is what is saved for the
  next MC.

  Turns run on `test/support/fake_codex.py`, which traces what each thread it opens ends
  up with (`fake_codex_launch.py`).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Codex.ThreadRuntime
  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.Recovery
  alias HalC2.Subprocess.Durable

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-launch-thread"
  @selection %{"instanceId" => "codex", "model" => "gpt-5.4"}
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @off %{"multi_agent" => false, "multi_agent_v2" => false}
  # What HAL-C2 asks of every Codex whose configuration does not say.
  @summaries %{"concurrent_reasoning_summaries" => true}
  # How long a busy machine may take to start a Codex; nothing waits for it to pass.
  @wait_ms 60_000

  # Launch arguments, and the servers and features they set. The keys are the secrets.
  @launches %{
    neither: {~s(-c model_verbosity="low"), %{}, %{}},
    server:
      {~s(-c 'mcp_servers.launched={command="launched-mcp",env={KEY="sk-launch-1"}}'),
       %{"launched" => %{"command" => "launched-mcp", "env" => %{"KEY" => "sk-launch-1"}}}, %{}},
    both:
      {~s(-c 'mcp_servers.other={command="other-mcp",env={KEY="sk-launch-2"}}' --enable memories),
       %{"other" => %{"command" => "other-mcp", "env" => %{"KEY" => "sk-launch-2"}}},
       %{"memories" => true}},
    features:
      {~s(-c features.multi_agent=true --disable shell_tool), %{},
       %{"multi_agent" => true, "shell_tool" => false}}
  }

  setup_all do
    HalC2.Prop.trap_real_clis(codex_command: ["python3", "-u", @fake_codex])
  end

  property "a Codex thread has what its own app-server's launch arguments set, beside HAL-C2's",
    numtests: HalC2.Prop.numtests(20),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            Recovery.leaving(false)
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

  # What the machine above seldom reaches: an adopted app-server opens the thread again,
  # by keys of HAL-C2's own and, for a server whose name has a dot, by the whole table.
  test "a Codex an MC adopted keeps what its launch arguments set" do
    calls = [
      set: [:launch, :server],
      turn: [],
      restart: [],
      set: [:access, false],
      turn: [],
      set: [:access, true],
      turn: [],
      set: [:connector, "do.cs"],
      release: [],
      turn: [],
      restart: [],
      reload: []
    ]

    cmds =
      for {{name, args}, i} <- Enum.with_index(calls, 1),
          do: {:set, {:var, i}, {:call, __MODULE__, name, args}}

    start()
    {history, state, result} = run_commands(__MODULE__, [{:init, initial_state()} | cmds])
    HalC2.Prop.stop_services()
    HalC2.Prop.restore_env()
    assert result == :ok, HalC2.Prop.report(cmds, history, state, result)
  end

  # --- model ----------------------------------------------------------------------

  # chosen: what the settings say now, its launch arguments by name. live: the launch
  # arguments of the app-server that is up, nil for none; stale: whether Codex was upgraded
  # since; adopted: whether an MC that restarted took it over, and has not yet opened the
  # thread on it with HAL-C2's server. opened: the settings the native thread was last
  # opened with. turns: how many ran.
  def initial_state do
    %{
      chosen: %{launch: :neither, connector: nil, access: true, workers: false},
      live: nil,
      stale: false,
      adopted: false,
      opened: nil,
      turns: 0
    }
  end

  def command(state) do
    frequency(
      [
        {4, {:call, __MODULE__, :set, [:launch, oneof(Map.keys(@launches))]}},
        # A connector whose name has a dot cannot be named by a key of its own.
        {2, {:call, __MODULE__, :set, [:connector, oneof([nil, "docs", "do.cs"])]}},
        {2, {:call, __MODULE__, :set, [:access, not state.chosen.access]}},
        {1, {:call, __MODULE__, :set, [:workers, boolean()]}},
        {6, {:call, __MODULE__, :turn, []}}
      ] ++
        if(state.live != nil,
          do: [
            {2, {:call, __MODULE__, :release, []}},
            {2, {:call, __MODULE__, :upgrade, []}},
            {6, {:call, __MODULE__, :restart, []}},
            {2, {:call, __MODULE__, :reload, []}}
          ],
          else: []
        ) ++
        if(state.turns > 0, do: [{2, {:call, __MODULE__, :fork, [state.turns]}}], else: []) ++
        if(state.adopted and state.live != :neither, do: [{25, reopening(state)}], else: [])
    )
  end

  # What has the app-server the next MC adopted open the thread again, until it does with
  # HAL-C2's server: only that shows whether the MC still knows how it was started.
  defp reopening(state) do
    if opens?(state),
      do: {:call, __MODULE__, :turn, []},
      else: {:call, __MODULE__, :set, [:access, not state.chosen.access]}
  end

  def precondition(state, {:call, _, :fork, [turns]}), do: turns == state.turns and turns > 0

  def precondition(state, {:call, _, name, _}) when name in ~w(release upgrade restart reload)a,
    do: state.live != nil

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :set, [setting, value]}),
    do: put_in(state.chosen[setting], value)

  def next_state(state, _result, {:call, _, :turn, []}) do
    state = %{state | turns: state.turns + 1}

    if opens?(state),
      do: %{
        state
        | live: connected(state),
          stale: false,
          adopted: state.adopted and not replaced?(state) and not state.chosen.access,
          opened: state.chosen
      },
      else: state
  end

  def next_state(state, _result, {:call, _, :release, []}),
    do: %{state | live: nil, stale: false, adopted: false}

  def next_state(state, _result, {:call, _, :restart, []}), do: %{state | adopted: true}
  def next_state(state, _result, {:call, _, :upgrade, []}), do: %{state | stale: true}
  def next_state(state, _result, _call), do: state

  # A turn opens the native thread on an app-server that has not, and again when the
  # access its credential carries is no longer the setting's.
  defp opens?(state), do: replaced?(state) or state.opened.access != state.chosen.access
  defp replaced?(state), do: state.live == nil or state.stale
  defp connected(state), do: if(replaced?(state), do: state.chosen.launch, else: state.live)

  def postcondition(state, {:call, _, :turn, []}, seen) do
    opened = if opens?(state), do: [expected(connected(state), state.chosen)], else: []
    seen == %{ran: "completed", opened: opened, secret: false}
  end

  def postcondition(state, {:call, _, :fork, _}, seen) do
    seen == %{
      ran: "completed",
      opened: [expected(state.chosen.launch, state.chosen)],
      secret: false
    }
  end

  # Loaded again as it was opened, on the app-server that is up.
  def postcondition(state, {:call, _, :reload, []}, seen),
    do: seen == %{ran: :ok, opened: [expected(state.live, state.opened)], secret: false}

  def postcondition(_state, _call, seen), do: seen == :ok

  defp expected(launch, chosen) do
    {_, servers, features} = @launches[launch]
    connector = if(chosen.connector, do: %{chosen.connector => "docs-mcp"}, else: %{})

    hal_c2 =
      if chosen.access, do: %{"hal-c2" => "/mcp", "hal-c2-direct" => "/mcp"}, else: %{}

    off = if chosen.workers and chosen.access, do: @off, else: %{}

    %{
      servers: servers |> Map.merge(connector) |> Map.merge(hal_c2),
      features: features |> Map.merge(@summaries) |> Map.merge(off)
    }
  end

  # --- commands -------------------------------------------------------------------

  def set(:launch, name) do
    {args, _, _} = @launches[name]

    settings(
      "providerInstances",
      %{"codex" => %{"driver" => "codex", "config" => %{"launchArgs" => args}}}
    )
  end

  def set(:connector, nil), do: settings("mcpConnectors", [])

  def set(:connector, name) do
    settings("mcpConnectors", [
      %{"id" => "docs", "name" => name, "transport" => "stdio", "command" => "docs-mcp"}
    ])
  end

  def set(:access, on?), do: settings("enableAgentBrowserAccess", on?)

  def set(:workers, on?),
    do: settings("nativeSubagents", if(on?, do: "hal-c2", else: "provider"))

  defp settings(key, value) do
    {doc, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.put(doc, key, value), version)
    :ok
  end

  def turn, do: run(@tid)

  # The app-server ends, and the thread's next turn starts another.
  def release, do: Orchestration.release_session(@tid)

  # The codex command is upgraded in place, as a package manager does.
  def upgrade, do: File.write!(Process.get(:codex), "# upgraded\n", [:append])

  # The MC goes down, and the next one adopts the app-server from its checkpoint.
  def restart do
    {runtime, %{conn: conn}} = runtime(@tid)
    ref = Process.monitor(conn)
    Recovery.leaving(true)
    GenServer.stop(runtime, :shutdown)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      @wait_ms -> raise "the connection outlived its runtime"
    end

    Recovery.leaving(false)
    ThreadRuntime.adopt(@tid, Map.fetch!(Durable.survivors_peek(), @tid))
  end

  # An MCP app's request found the thread unloaded.
  def reload, do: seen(ThreadRuntime.mcp_resume(@tid), @tid)

  # A fork of the thread, whose first turn has an app-server of its own.
  def fork(turns) do
    fork = "codex-launch-fork-#{turns}-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(fork, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.fork",
        "commandId" => fork,
        "createdBy" => "user",
        "creationSource" => "web",
        "sourceThreadId" => @tid,
        "targetThreadId" => fork,
        "title" => fork
      })

    seen = run(fork)
    :ok = Orchestration.release_session(fork)
    seen
  end

  # --- the real side ----------------------------------------------------------------

  # Runs one turn to its end.
  defp run(tid) do
    message = "m#{System.unique_integer([:positive])}"

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => tid,
        "messageId" => message,
        "text" => "hello",
        "attachments" => [],
        "modelSelection" => @selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    tid |> await_run(message, System.monotonic_time(:millisecond) + @wait_ms) |> seen(tid)
  end

  defp seen(ran, tid) do
    {_, state} = runtime(tid)
    text = inspect(state, limit: :infinity, printable_limit: :infinity, structs: false)
    %{ran: ran, opened: opened(), secret: text =~ "sk-launch"}
  end

  # What Codex's threads opened since the last call have: a server of HAL-C2's by the
  # command or path it is reached at, and a launch argument's whole.
  defp opened do
    entries = Process.get(:trace) |> File.read!() |> HalC2.Test.Jsonl.decode()
    read = Process.put(:read, length(entries))

    for %{"opened" => opened} <- Enum.drop(entries, read) do
      servers =
        Map.new(opened["mcp_servers"], fn
          {name, %{"url" => url}} -> {name, URI.parse(url).path}
          {name, %{"command" => "docs-mcp"}} -> {name, "docs-mcp"}
          {name, server} -> {name, server}
        end)

      %{servers: servers, features: opened["features"]}
    end
  end

  defp runtime(tid) do
    [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, tid)
    {pid, :sys.get_state(pid)}
  end

  defp await_run(tid, message, deadline) do
    run =
      HalC2.Streams.ensure(tid)
      |> HalC2.Streams.Server.state()
      |> StreamState.list("run")
      |> Enum.find(&(&1["userMessageId"] == message))

    if run["status"] in ~w(completed failed interrupted cancelled) do
      run["status"]
    else
      receive do
        {:hal_c2_stream, ^tid, _} -> await_run(tid, message, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> {:timeout, run}
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("codex-launch-connection")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    {:ok, _} = Application.ensure_all_started(:erlexec)

    # Durable, so the app-server outlives the MC that started it (`restart/0`).
    HalC2.Prop.put_env(:durable_programs, true)
    HalC2.Prop.put_env(:durable_look_seconds, 1)
    HalC2.Prop.put_system_env("HAL_C2_CODEX_LAUNCH_ARGS", nil)
    HalC2.Prop.put_system_env("CODEX_HOME", Path.join(home, "codex-home"))

    trace = Path.join(home, "codex.trace")
    File.write!(trace, "")
    Process.put(:trace, trace)
    Process.put(:read, 0)

    # A file of its own, which `upgrade/0` replaces in place.
    codex = Path.join(home, "codex")

    File.write!(codex, """
    #!/bin/sh
    FAKE_CODEX_TRACE='#{trace}' exec python3 -u '#{@fake_codex}' "$@"
    """)

    File.chmod!(codex, 0o755)
    Process.put(:codex, codex)
    HalC2.Prop.put_env(:codex_command, [codex])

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

    :ok = set(:launch, :neither)
    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Codex",
        "modelSelection" => @selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })
  end
end
