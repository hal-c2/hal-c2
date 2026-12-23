defmodule HalC2.Claude.SessionStartTest do
  @moduledoc """
  How a `HalC2.Claude.Session` whose program the spawner could not exec ends, in the
  three orderings `prop/hal_c2/claude_session_start_prop_test.exs` shrank its failures
  to. Each runs the session on its real callbacks (`:gen_server.enter_loop/3`) over a
  stand-in for the Exile process, with its mailbox filled in the case's order before
  it starts on it.
  """

  use ExUnit.Case, async: true

  alias HalC2.Claude.Session
  alias HalC2.Test.CallTrace

  @spawner_line "[spawner] execvp(): failed: cannot start '/opt/claude'"
  @other_stderr "[spawner] note"
  # A line Claude writes on stdout (`HalC2.Claude.Protocol`).
  @output ~s({"type":"system","subtype":"status"})

  # Stands in for the Exile process of a program that is gone: every write fails with
  # `:epipe`. Like Exile, once it has mailed the program's
  # exit status it ends when stdin closes.
  defmodule FakeExile do
    @moduledoc false
    use GenServer

    def start(exit_ref), do: GenServer.start(__MODULE__, exit_ref)

    @impl true
    def init(exit_ref), do: {:ok, %{exit_ref: exit_ref, exited: false}}

    @impl true
    def handle_call(:exited, _from, state), do: {:reply, :ok, %{state | exited: true}}
    # A program that is gone has no process group left to end (`Subprocess.stop/2`).
    def handle_call(:os_pid, _from, state), do: {:reply, :undefined, state}
    def handle_call({:write_stdin, _data}, _from, state), do: {:reply, {:error, :epipe}, state}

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

  test "a spawner's line followed by other stderr still names a program that never started" do
    %{session: session, exile: exile} = start_session()
    send(session, {:subprocess_stderr, exile, [@spawner_line]})
    send(session, {:subprocess_stderr, exile, [@other_stderr]})
    send(session, {:subprocess_eof, exile})
    send(session, :go)

    assert ended(session) == {:shutdown, :cannot_start}
  end

  test "a spawner's line that comes after the end of output names a program that never started" do
    %{session: session, exile: exile} = start_session()
    CallTrace.calls({Session, :await_end, 2}, [[:_, :_]], session, :local)
    send(session, {:subprocess_eof, exile})
    send(session, :go)

    # The spawner's line goes out only once the session is deciding how its program
    # ended.
    receive do
      {:trace, ^session, :call, {Session, :await_end, _args}} -> :ok
      {:DOWN, _, :process, ^session, reason} -> flunk("ended #{inspect(reason)} before it")
    after
      5_000 -> flunk("never decided how its program ended")
    end

    send(session, {:subprocess_stderr, exile, [@spawner_line]})
    assert ended(session) == {:shutdown, :cannot_start}
  end

  test "exit 125 with no output names a program that never started when a write fails" do
    %{session: session, exile: exile, exit_ref: exit_ref} = start_session()
    :ok = GenServer.call(exile, :exited)
    send(session, {exit_ref, {:ok, 125}})
    Session.send_message(session, "hello")
    send(session, :go)

    assert ended(session) == {:shutdown, :cannot_start}
  end

  # How a program that ran ended is the turn's to say (Upstream #33008, #26086).
  test "a program that exits before it says anything ends with its exit status" do
    %{session: session, exile: exile, exit_ref: exit_ref} = start_session()
    send(session, {:subprocess_eof, exile})
    send(session, {exit_ref, {:ok, 1}})
    send(session, :go)

    assert ended(session) == {:shutdown, {:exited, 1, ""}}
  end

  test "a program that talked and was killed ends with the status its signal gave" do
    %{session: session, exile: exile, exit_ref: exit_ref} = start_session()
    send(session, {:subprocess_lines, exile, [@output]})
    send(session, {:subprocess_eof, exile})
    send(session, {exit_ref, {:ok, 134}})
    send(session, :go)

    assert ended(session) == {:shutdown, {:exited, 134, ""}}
  end

  test "a program that talked and exited 0 ends with that status" do
    %{session: session, exile: exile, exit_ref: exit_ref} = start_session()
    send(session, {:subprocess_lines, exile, [@output]})
    send(session, {:subprocess_eof, exile})
    send(session, {exit_ref, {:ok, 0}})
    send(session, :go)

    assert ended(session) == {:shutdown, {:exited, 0, ""}}
  end

  # As when the scope it was to run in could not start (hal-c2/hal-c2#3631).
  test "a program that is gone without a status says so" do
    %{session: session, exile: exile} = start_session()
    send(session, {:subprocess_eof, exile})
    send(session, :go)

    assert ended(session) == {:shutdown, {:exited, nil, ""}}
  end

  # Only a program that said nothing can be one the spawner could not exec: a line
  # like the spawner's that reaches a session whose program talked does not hide how
  # it exited.
  test "a spawner-like line after a program talked keeps its failing exit status" do
    %{session: session, exile: exile, exit_ref: exit_ref} = start_session()
    send(session, {:subprocess_lines, exile, [@output]})
    send(session, {:subprocess_eof, exile})
    send(session, {:subprocess_stderr, exile, [@spawner_line]})
    send(session, {exit_ref, {:ok, 1}})
    send(session, :go)

    assert ended(session) == {:shutdown, {:exited, 1, ""}}
  end

  defp ended(session) do
    assert_receive {:DOWN, _, :process, ^session, reason}, 5_000
    reason
  end

  # The session's state as `Session.init/1` leaves it, over the stand-in; it waits for
  # `:go`, so the test decides the order of its whole mailbox.
  defp start_session do
    exit_ref = make_ref()
    {:ok, exile} = FakeExile.start(exit_ref)
    on_exit(fn -> if Process.alive?(exile), do: GenServer.stop(exile) end)
    handler = self()

    session =
      :proc_lib.spawn(fn ->
        Process.flag(:trap_exit, true)
        proc = %Exile.Process{pid: exile, exit_ref: exit_ref, owner: self()}
        proc = %{proc | monitor_ref: Process.monitor(exile)}

        state = %{
          v: 1,
          sub: %HalC2.Subprocess{proc: proc, reader: exile, durable: nil, scope: nil},
          handler: handler,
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
    %{session: session, exile: exile, exit_ref: exit_ref}
  end
end
