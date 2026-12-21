defmodule HalC2.ClaudeSessionStartPropTest do
  @moduledoc """
  A state machine over what one `HalC2.Claude.Session` hears from a `claude` program,
  in every order it can arrive: the program's output, the spawner's report on stderr
  that it could not exec the program (`HalC2.Subprocess.Priority`), other prefixed
  stderr, the end of its output, its exit status (0, 125, 127, another), and the user's
  messages, whose writes succeed or hit a program already gone (`:epipe`). Output,
  stderr and the exit status come from three processes, so the spawner's line and the
  exit can reach the session before or after the end of the output or a failed write.

  The program is one that runs (it may talk, never names the spawner though a line
  like the spawner's may follow its talk, and exits 0,
  another status, or 127 as `env` does when it cannot exec what it was to run) or
  one the spawner could not exec (it never talks, its stderr may carry the spawner's
  line, and it exits 125). A script whose interpreter is missing is the latter: the
  spawner checks a script's `#!` line, and through `env` the program `env` runs, so
  only 125 and its own line say a program never ran (hal-c2/hal-c2#2794). The session runs with its mailbox
  filled in the order the commands chose, then the case looks at how it ended.

  The promise: the session ends at the first end of output or failed write. It ends
  with `{:shutdown, :cannot_start}`, for the turn to say where the binary path is set,
  exactly when the program said nothing before that point and the spawner's line or
  exit 125 reached it, whenever they came. Otherwise a program that said nothing and
  exited ends it with that status and its stderr, `{:shutdown, {:exited, status,
  stderr}}`, and one that talked and exited with a failing status ends it with that
  status, for the turn to say how it ended (Upstream #33008, #26086); with no such exit
  it ends as the end of output (`:normal`) or the failed write did. With no end of
  output or failed write, it keeps running.

  The session runs on its real callbacks (`:gen_server.enter_loop/3`) over a stand-in
  for the Exile process, so the order of its mailbox is the case's own. Once a case
  releases it, it works through what came so far, and what comes next reaches it while
  it is idle or already deciding how its program ended: a session that decided without
  waiting for the spawner's line or the exit status ends as one whose program ran.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Claude.Session

  @moduletag timeout: :infinity

  # A line Claude writes on stdout (`HalC2.Claude.Protocol`).
  @output ~s({"type":"system","subtype":"status"})
  @spawner_line "[spawner] execvp(): failed: cannot start '/opt/claude'"
  @other_stderr "[spawner] note"

  # Stands in for the Exile process the session writes to: each write answers what
  # the case queued for it. Like Exile, once it has mailed the program's exit status it
  # ends when stdin closes, so stopping the session finds no status left to wait on.
  defmodule Stdin do
    @moduledoc false
    use GenServer

    def start(exit_ref), do: GenServer.start(__MODULE__, exit_ref)

    @impl true
    def init(exit_ref), do: {:ok, %{exit_ref: exit_ref, writes: :queue.new(), exited: false}}

    @impl true
    def handle_call({:queue, outcome}, _from, state),
      do: {:reply, :ok, %{state | writes: :queue.in(outcome, state.writes)}}

    def handle_call(:exited, _from, state), do: {:reply, :ok, %{state | exited: true}}

    # No program stands behind it, so stopping the session finds no process group to end
    # (`Subprocess.stop/2`), as with a program already reaped.
    def handle_call(:os_pid, _from, state), do: {:reply, :undefined, state}

    def handle_call({:write_stdin, _data}, _from, state) do
      {{:value, outcome}, writes} = :queue.out(state.writes)
      reply = if outcome == :ok, do: :ok, else: {:error, outcome}
      {:reply, reply, %{state | writes: writes}}
    end

    def handle_call({:close_pipe, :stdin}, _from, %{exited: true} = state),
      do: {:stop, :normal, :ok, state}

    def handle_call({:close_pipe, _pipe}, _from, state), do: {:reply, :ok, state}

    @impl true
    def handle_cast({:prepare_exit, owner, _timeout}, state) do
      send(owner, {state.exit_ref, {:ok, 0}})
      {:noreply, state}
    end

    @impl true
    def handle_info(_ack, state), do: {:noreply, state}
  end

  property "a session names a program the spawner could not start, whatever the order",
    numtests: HalC2.Prop.numtests(200) do
    forall kind <- oneof([:runs, :unrunnable]) do
      forall cmds <- commands(__MODULE__, initial_state(kind)) do
        trap_exit do
          HalC2.Prop.explain(
            fn ->
              start()
              {history, state, result} = run_commands(__MODULE__, cmds)
              ended = finish()
              stop_case(ended)
              expected = expected(state)

              (result == :ok and ended == expected)
              |> when_fail(
                IO.puts("""
                #{HalC2.Prop.report(cmds, history, state, result)}
                ended #{inspect(ended)}, expected #{inspect(expected)}
                """)
              )
              |> aggregate(command_names(cmds))
            end,
            fn -> %{kind: kind, cmds: cmds} end
          )
        end
      end
    end
  end

  # ── The model ───────────────────────────────────────────────────────────────

  # `events`: what reached the session, oldest first. `gone`: writes now fail.
  defp initial_state(kind),
    do: %{kind: kind, events: [], gone: false, exited: false, released: false}

  @impl true
  def initial_state, do: initial_state(:runs)

  @impl true
  def command(%{kind: kind} = state) do
    frequency(
      [
        {3, {:call, __MODULE__, :stdout, []}},
        {3, {:call, __MODULE__, :other_stderr, []}},
        {3, {:call, __MODULE__, :spawner_line, []}},
        {2, {:call, __MODULE__, :eof, []}},
        {1, {:call, __MODULE__, :exited, [exit_status(kind)]}},
        {3, {:call, __MODULE__, :write, [write_outcome(state)]}},
        {1, {:call, __MODULE__, :release, []}}
      ]
      |> Enum.filter(fn {_, {:call, _, name, _}} -> allowed?(state, name) end)
    )
  end

  # 127 is how `env` (or a shell) reports a program it could not exec in its own
  # words: an exit of a program that ran, never one the spawner could not start.
  defp exit_status(:runs), do: oneof([0, 1, 127])
  defp exit_status(:unrunnable), do: 125

  # Once a write fails, every later one does; a program that runs is gone only once
  # it has exited.
  defp write_outcome(%{gone: true}), do: :epipe
  defp write_outcome(%{kind: :unrunnable}), do: oneof([:ok, :epipe])
  defp write_outcome(%{exited: true}), do: oneof([:ok, :epipe])
  defp write_outcome(_state), do: :ok

  defp allowed?(%{kind: :unrunnable}, :stdout), do: false
  # A program that runs never names the spawner, but once the session has heard it
  # talk a line like the spawner's can still reach it, and must not hide how it exited.
  defp allowed?(%{kind: :runs} = state, :spawner_line),
    do: talked?(state) and not seen?(state, :spawner_line)

  defp allowed?(state, :spawner_line), do: not seen?(state, :spawner_line)
  defp allowed?(state, :eof), do: not seen?(state, :eof)
  defp allowed?(state, :exited), do: not state.exited
  defp allowed?(state, :release), do: not state.released
  defp allowed?(_state, _name), do: true

  defp seen?(state, name), do: Enum.any?(state.events, &match?({^name, _}, &1))

  # Whether the program talked before its output ended or a write failed.
  defp talked?(state) do
    {before, _} = Enum.split_while(state.events, &(&1 not in [{:eof, nil}, {:write, :epipe}]))
    {:stdout, nil} in before
  end

  @impl true
  def precondition(state, {:call, _, :write, [outcome]}), do: outcome in outcomes(state)

  def precondition(state, {:call, _, name, _args}), do: allowed?(state, name)

  defp outcomes(%{gone: true}), do: [:epipe]
  defp outcomes(%{kind: :runs, exited: false}), do: [:ok]
  defp outcomes(_state), do: [:ok, :epipe]

  @impl true
  def next_state(state, _result, {:call, _, :write, [outcome]}),
    do: %{state | events: state.events ++ [{:write, outcome}], gone: outcome == :epipe}

  def next_state(state, _result, {:call, _, :exited, [status]}),
    do: %{state | events: state.events ++ [{:exited, status}], exited: true}

  def next_state(state, _result, {:call, _, :release, []}), do: %{state | released: true}

  def next_state(state, _result, {:call, _, name, []}),
    do: %{state | events: state.events ++ [{name, nil}]}

  # What the session does is seen once its mailbox is filled (`finish/0`).
  @impl true
  def postcondition(_state, _call, _result), do: true

  # The first end of output or failed write ends the session: as a program that never
  # ran when it said nothing before then and the spawner's line or exit 125 came at all,
  # else with the exit status that came, of a program that said nothing or failed.
  defp expected(%{events: events}) do
    status = Enum.find_value(events, fn {name, status} -> name == :exited && status end)

    case Enum.split_while(events, &(&1 not in [{:eof, nil}, {:write, :epipe}])) do
      {_before, []} ->
        :running

      {before, [point | _]} ->
        cond do
          {:stdout, nil} in before and status not in [nil, 0] ->
            {:shutdown, {:exited, status, ""}}

          {:stdout, nil} in before ->
            otherwise(point)

          {:spawner_line, nil} in events or status == 125 ->
            {:shutdown, :cannot_start}

          # The stand-in keeps no stderr.
          is_integer(status) ->
            {:shutdown, {:exited, status, ""}}

          true ->
            otherwise(point)
        end
    end
  end

  defp otherwise({:eof, nil}), do: :normal
  defp otherwise({:write, :epipe}), do: {:shutdown, {:write, :epipe}}

  # ── The system ──────────────────────────────────────────────────────────────

  def stdout, do: deliver({:subprocess_lines, stdin(), [@output]})
  def other_stderr, do: deliver({:subprocess_stderr, self(), [@other_stderr]})
  def spawner_line, do: deliver({:subprocess_stderr, self(), [@spawner_line]})
  def eof, do: deliver({:subprocess_eof, stdin()})

  def exited(status) do
    stand_in(:exited)
    deliver({Process.get(:exit_ref), {:ok, status}})
  end

  def write(outcome) do
    stand_in({:queue, outcome})
    Session.send_message(Process.get(:session), "hello")
  end

  # The stand-in ends with the session once the program has exited, as Exile does; a
  # session released before its program exited may have taken it along.
  defp stand_in(request) do
    GenServer.call(stdin(), request)
  catch
    :exit, {:noproc, _call} -> :gone
    :exit, {:normal, _call} -> :gone
  end

  # Lets the session work through what reached it so far, and returns once it is idle
  # (it answers a system message sent after all of it), gone, or deciding how its
  # program ended (its call of `await_end/2`, traced), so that what the case sends next
  # reaches it while it decides.
  def release do
    session = Process.get(:session)
    Process.put(:released, true)
    send(session, :go)
    ref = make_ref()
    send(session, {:system, {self(), ref}, :get_state})

    receive do
      {^ref, _state} ->
        :idle

      {:trace, ^session, :call, {Session, :await_end, _args}} ->
        :deciding

      {:DOWN, _, :process, ^session, reason} ->
        Process.put(:ended, reason)
        :ended
    end
  end

  # Lets the session work through its mailbox, then says how it ended, or `:running`:
  # a system message sent after every event is answered only once they are handled.
  def finish do
    session = Process.get(:session)
    if !Process.get(:released), do: send(session, :go)

    case Process.get(:ended) do
      nil -> ended(session)
      reason -> reason
    end
  end

  defp ended(session) do
    _ = :sys.get_state(session, 15_000)
    :running
  catch
    :exit, _ ->
      receive do
        {:DOWN, _, :process, ^session, reason} -> reason
      end
  end

  defp deliver(message), do: send(Process.get(:session), message)
  defp stdin, do: Process.get(:stdin)

  defp start do
    exit_ref = make_ref()
    {:ok, stdin} = Stdin.start(exit_ref)
    test = self()

    # The session's state as `Session.init/1` leaves it, over the stand-in; it waits
    # for `:go` so that the case decides the order of its whole mailbox.
    session =
      :proc_lib.spawn(fn ->
        Process.flag(:trap_exit, true)
        proc = %Exile.Process{pid: stdin, exit_ref: exit_ref, owner: self()}
        proc = %{proc | monitor_ref: Process.monitor(stdin)}

        state = %{
          v: 1,
          sub: %HalC2.Subprocess{proc: proc, reader: stdin, durable: nil, scope: nil},
          handler: test,
          next_id: 1,
          pending: %{},
          offset: 0,
          permissions: %{},
          log: nil,
          mcp_wait: false,
          held: [],
          heard: false,
          spawner: false,
          exit: nil
        }

        receive do
          :go -> :gen_server.enter_loop(Session, [], state)
        end
      end)

    Process.monitor(session)
    # The receipt `release/0` waits on: the session starting to decide how its program
    # ended.
    Code.ensure_loaded!(Session)
    1 = :erlang.trace_pattern({Session, :await_end, 2}, true, [:local])
    :erlang.trace(session, true, [:call])
    Process.delete(:released)
    Process.delete(:ended)
    Process.put(:session, session)
    Process.put(:stdin, stdin)
    Process.put(:exit_ref, exit_ref)
  end

  defp stop_case(ended) do
    if ended == :running, do: GenServer.stop(Process.get(:session))

    if Process.alive?(stdin()), do: GenServer.stop(stdin())
    flush()
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end
end
