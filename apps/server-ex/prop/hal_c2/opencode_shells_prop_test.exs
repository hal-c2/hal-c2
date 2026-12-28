defmodule HalC2.OpencodeShellsPropTest do
  @moduledoc """
  A state machine over the commands OpenCode 2 leaves running in the background
  (`HalC2.Acp.ThreadRuntime`, `HalC2.Acp.OpenCode.Shells`): a turn leaves one or none, the
  agent marks one it waits on or takes the mark back, commands end between turns, in a turn
  or while no MC runs, a process id goes to another process, the MC goes down and the next
  one adopts the program, and the user stops the thread between turns.
  OpenCode also sets, changes and clears its session's goal between turns.

  The promise: the thread shows as running exactly the commands that run, each with its
  mark, across any number of restarts. The end of a command the agent waits on wakes the
  thread once, one wake for all a look finds; nothing wakes it for a command nobody waits
  on, one that ended in a turn, whose end OpenCode tells its agent itself, or one a stop
  ended. The goal shown is the last one OpenCode reported.

  Turns run on the scripted fake in `test/support/fake_acp_scripted.py`; the processes are
  those of a machine made of data (`HalC2.Test.FakeHost`), and the runtime looks at it when
  the test has it.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Acp.ThreadRuntime
  alias HalC2.JsonRpc.Connection
  alias HalC2.Orchestration
  alias HalC2.Orchestration.Recovery
  alias HalC2.StreamState
  alias HalC2.Subprocess.Durable
  alias HalC2.Test.FakeHost

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "opencode-shells-prop-thread"
  @script Path.expand("../../test/support/fake_acp_scripted.py", __DIR__)
  @wait_ms 10_000

  property "the thread shows and waits for the commands OpenCode left running",
    numtests: HalC2.Prop.numtests(10),
    max_size: 14 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            FakeHost.stop()
            HalC2.Acp.forget("opencode")

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model -------------------------------------------------------------------

  # open: the commands that run, by number, and whether each is awaited; wakes: the
  # commands each wake named; goal: the state of OpenCode's goal; next: the next turn's
  # number.
  def initial_state, do: %{open: %{}, wakes: [], goal: nil, next: 1}

  def command(state) do
    n = state.next
    running = Map.keys(state.open)

    frequency(
      [{4, {:call, __MODULE__, :leave, [n]}}, {1, {:call, __MODULE__, :no_command, [n]}}] ++
        [{2, {:call, __MODULE__, :end_in_turn, [n, boolean(), some_of(running)]}}] ++
        if(running != [],
          do: [
            {4, {:call, __MODULE__, :mark, [oneof(running), frequency([{3, true}, {1, false}])]}},
            {4, {:call, __MODULE__, :finish, [at_least_one_of(running), boolean()]}},
            {2, {:call, __MODULE__, :restart, [some_of(running)]}},
            {2, {:call, __MODULE__, :goal, [oneof([nil, "active", "paused", "complete"])]}},
            {1, {:call, __MODULE__, :stop, []}}
          ],
          else: []
        ) ++
        if(n > 1 and running != Enum.to_list(1..(n - 1)//1),
          do: [
            {1, {:call, __MODULE__, :mark, [oneof(Enum.to_list(1..(n - 1)) -- running), true]}}
          ],
          else: []
        )
    )
  end

  defp some_of([]), do: exactly([])
  defp some_of(all), do: let(some <- list(oneof(all)), do: Enum.uniq(some))
  defp at_least_one_of(all), do: let(some <- non_empty(list(oneof(all))), do: Enum.uniq(some))

  def precondition(state, {:call, _, name, [n]}) when name in [:leave, :no_command],
    do: n == state.next

  def precondition(state, {:call, _, :end_in_turn, [n, _, others]}),
    do: n == state.next and Enum.all?(others, &is_map_key(state.open, &1))

  # One that no longer runs, or never did, is marked in vain.
  def precondition(state, {:call, _, :mark, [n, _]}), do: n < state.next

  def precondition(state, {:call, _, :finish, [ns, _]}),
    do: ns != [] and Enum.all?(ns, &is_map_key(state.open, &1))

  def precondition(state, {:call, _, :restart, [ns]}),
    do: state.open != %{} and Enum.all?(ns, &is_map_key(state.open, &1))

  # While a command runs, so does OpenCode.
  def precondition(state, {:call, _, name, _}) when name in [:goal, :stop],
    do: state.open != %{}

  def next_state(state, _result, {:call, _, :leave, [n]}),
    do: %{state | open: Map.put(state.open, n, false), next: n + 1}

  def next_state(state, _result, {:call, _, :no_command, [n]}), do: %{state | next: n + 1}

  def next_state(state, _result, {:call, _, :end_in_turn, [n, _marked, others]}),
    do: %{state | open: Map.drop(state.open, others), next: n + 1}

  def next_state(state, _result, {:call, _, :mark, [n, awaited]}) do
    if is_map_key(state.open, n), do: put_in(state.open[n], awaited), else: state
  end

  def next_state(state, _result, {:call, _, :finish, [ns, _]}), do: ended(state, ns)
  def next_state(state, _result, {:call, _, :restart, [ns]}), do: ended(state, ns)
  def next_state(state, _result, {:call, _, :goal, [status]}), do: %{state | goal: status}
  def next_state(state, _result, {:call, _, :stop, []}), do: %{state | open: %{}}

  defp ended(state, ns) do
    told = for n <- Enum.sort(ns), state.open[n], do: n
    wakes = if told == [], do: state.wakes, else: state.wakes ++ [told]
    %{state | open: Map.drop(state.open, ns), wakes: wakes}
  end

  def postcondition(state, {:call, _, :mark, [n, _]} = call, {matched, seen}),
    do: matched == is_map_key(state.open, n) and shows?(next_state(state, nil, call), seen)

  def postcondition(state, call, seen), do: shows?(next_state(state, nil, call), seen)

  defp shows?(state, seen), do: seen == Map.take(state, [:open, :wakes, :goal])

  # --- commands ------------------------------------------------------------------

  def leave(n) do
    prompt(n, [shell(n, process(n)), %{"text" => "Left it."}])
    settled()
    seen()
  end

  def no_command(n) do
    prompt(n, [%{"text" => "Nothing to run."}])
    settled()
    seen()
  end

  # Its own command and `others` end before the turn does, seen by a look.
  def end_in_turn(n, marked, others) do
    shell = id(n)
    prompt(n, [shell(n, process(n)), %{"waitFile" => "end #{n}"}])
    # The command shows as running from its call on, and has its shell id once it is left.
    await_until(fn -> match?({_, %{shells: %{running: %{^shell => _}}}}, runtime()) end)
    if marked, do: {:ok, [_]} = ThreadRuntime.await_background(@tid, [shell], true)
    exits([n | others], false)
    look()
    File.write!(Path.join(fake(), "end #{n}"), "")
    settled()
    seen()
  end

  def mark(n, awaited) do
    {:ok, matched} = ThreadRuntime.await_background(@tid, [id(n)], awaited)
    {matched == [id(n)], seen()}
  end

  def finish(ns, reused) do
    exits(ns, reused)
    look()
    settled()
    seen()
  end

  # The MC goes down, commands end meanwhile, and the next one adopts the program.
  def restart(ns) do
    {runtime, %{conn: conn}} = runtime()
    ref = Process.monitor(conn)
    Recovery.leaving(true)
    GenServer.stop(runtime, :shutdown)
    down(ref)
    Recovery.leaving(false)
    exits(ns, false)
    :ok = ThreadRuntime.adopt(@tid, Map.fetch!(Durable.survivors_peek(), @tid))
    look()
    settled()
    seen()
  end

  def goal(status) do
    {pid, %{conn: conn, session_id: session}} = runtime()
    goal = status && %{"objective" => "Ship it", "status" => status}
    update = %{"sessionUpdate" => "session_info_update", "_meta" => %{"opencode/goal" => goal}}
    params = %{"sessionId" => session, "update" => update}
    send(pid, {:json_rpc, conn, {:notification, "session/update", params}})
    :sys.get_state(pid)
    seen()
  end

  def stop do
    {_, %{conn: conn}} = runtime()
    ref = Process.monitor(conn)
    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid})
    down(ref)
    await_until(fn -> open() == %{} end)
    seen()
  end

  defp down(ref) do
    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      @wait_ms -> raise "the connection outlived its runtime"
    end
  end

  # --- the real side ---------------------------------------------------------------

  # A process of the program's, which a turn of its own starts when none runs.
  defp process(n) do
    unless match?({_, %{conn: conn}} when conn != nil, runtime()) do
      prompt("hello-#{n}", [%{"text" => "Hello."}])
      settled()
    end

    {_, %{conn: conn}} = runtime()
    FakeHost.add(FakeHost.process(:stranger, parent: Connection.os_pid(conn), n: n))
  end

  defp exits(ns, reused) do
    FakeHost.change(fn machine ->
      for {pid, %{n: n}} <- machine.processes, n in ns, reduce: machine do
        machine when reused -> FakeHost.put(machine, pid, FakeHost.process(:stranger))
        machine -> FakeHost.drop(machine, pid)
      end
    end)
  end

  # Looks at the machine as the runtime's timer would have it.
  defp look do
    {pid, _} = runtime()
    send(pid, :opencode_shells)
    :sys.get_state(pid)
  end

  defp seen, do: %{open: open(), wakes: wakes(), goal: shown_goal()}

  defp shown_goal,
    do: Enum.find_value(entities("provider-thread"), &get_in(&1, ["goal", "status"]))

  # The commands the thread shows running, and which of them it waits on.
  defp open do
    for %{"type" => "command_execution", "status" => status} = item <- entities("turn-item"),
        status in ~w(pending running),
        into: %{},
        do: {number(item["input"]), item["awaited"] == true}
  end

  defp wakes do
    for %{"text" => "Background work you started" <> _ = text} <-
          Enum.sort_by(entities("message"), & &1["createdAt"]),
        do:
          ~r/job-\d+/ |> Regex.scan(text) |> Enum.map(fn [job] -> number(job) end) |> Enum.sort()
  end

  defp number("job-" <> n), do: String.to_integer(n)

  defp settled do
    :ok = Orchestration.Wake.drain()

    await_until(fn ->
      Enum.all?(entities("run"), &(&1["status"] in ~w(completed interrupted failed))) and
        match?({_, %{turn: nil}}, runtime())
    end)
  end

  defp id(n), do: "sh_#{n}"

  defp shell(n, pid),
    do: %{
      "shell" => %{"id" => "call-#{n}", "command" => "job-#{n}", "shell" => id(n), "pid" => pid}
    }

  # The user's message `id`, which the program answers with `steps`.
  defp prompt(id, steps) do
    turns = [
      %{"match" => "Background work", "steps" => [%{"text" => "Noted."}]},
      %{"steps" => steps}
    ]

    File.write!(
      Path.join(fake(), "config.json"),
      JSON.encode!(%{"version" => "2.2.0", "turns" => turns})
    )

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{id}",
        "text" => "go on",
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"}
      })
  end

  defp fake, do: Path.join(Application.fetch_env!(:hal_c2, :home), "fake")

  defp entities(kind), do: @tid |> HalC2.Streams.state() |> StreamState.list(kind)

  defp runtime do
    case Registry.lookup(HalC2.Acp.Registry, @tid) do
      [{pid, _}] -> {pid, :sys.get_state(pid)}
      [] -> nil
    end
  end

  defp await_until(fun, deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    if fun.() do
      :ok
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_until(fun, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> raise "it never came"
      end
    end
  end

  defp start_case do
    home = HalC2.Prop.scratch_home("opencode-shells")
    # Durable, so the program outlives the MC that started it (`restart/1`).
    HalC2.Prop.put_env(:durable_programs, true)
    HalC2.Prop.put_env(:settings_check_ms, nil)
    HalC2.Prop.put_env(:opencode_shells_ms, 3_600_000)
    FakeHost.start()

    work = Path.join(home, "work")
    File.mkdir_p!(work)

    {_, 0} =
      System.cmd("git", ~w(init -q -b main), cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])

    {:ok, _} = Application.ensure_all_started(:erlexec)
    File.mkdir_p!(fake())
    bin = Path.join(fake(), "opencode")

    File.write!(
      bin,
      "#!/bin/sh\nexport FAKE_DIR=#{sh(fake())}\nexec python3 -u #{sh(@script)} \"$@\"\n"
    )

    File.chmod!(bin, 0o755)

    registries =
      for registry <- [HalC2.Codex, HalC2.Claude, HalC2.Acp, HalC2.Pi] do
        name = Module.concat(registry, Registry)
        Supervisor.child_spec({Registry, keys: :unique, name: name}, id: name)
      end

    HalC2.Prop.start_services(
      [
        HalC2.Settings,
        {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
        HalC2.Streams,
        HalC2.Shell,
        Orchestration.TurnWatch,
        Orchestration.Wake,
        HalC2.Mcp
      ] ++
        registries ++
        [
          {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
          HalC2.Acp.UrlAuth
        ]
    )

    HalC2.Acp.forget("opencode")
    HalC2.PersistentTerm.put({HalC2.Acp, "opencode", :loading}, true)

    {:ok, _} =
      HalC2.Settings.put(
        %{"providers" => %{"opencode" => %{"enabled" => true, "binaryPath" => bin}}},
        elem(HalC2.Settings.get(), 1)
      )

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "OpenCode commands",
        "modelSelection" => %{"instanceId" => "opencode", "model" => "fake/one"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
  end
end
