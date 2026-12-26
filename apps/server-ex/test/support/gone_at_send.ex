defmodule HalC2.Test.GoneAtSend do
  @moduledoc """
  Ends a provider's program between the runtime's last look at it and the call that
  starts the turn, at a point the test names. Each function sets the end up and returns
  at once; the message sent next meets it.

  The program is ended from inside the process that must not hear of it yet
  (`:sys.install/2`), so nothing here depends on how fast either side is.

  A program that could not be ended there fails the test: the process that set the end up
  is sent an exit that says why. One that traps exits gets it as a message instead:
  `HalC2.Prop.explain/2` fails a property on it, and a test that traps them has to look.
  """

  @wait_ms 30_000

  @doc """
  The program ends as its connection takes up the call of `method`, before the
  connection writes it: the write fails, or goes to a program nobody runs.
  """
  def at_write(conn, method, finish) do
    test = self()

    :ok =
      :sys.install(
        conn,
        {fn
           :waiting, {:in, message}, _name ->
             if called?(message, method) do
               or_fail(test, finish)
               :done
             else
               :waiting
             end

           state, _event, _name ->
             state
         end, :waiting}
      )
  end

  @doc """
  Holds what is written to the durable program of `conn` in its helper until `conn` has
  written the notification of `method`: a write after the program ended may otherwise find
  the helper gone, or not, by who is faster.
  """
  def held_until_written(conn, method) do
    test = self()
    {:ok, helper} = Exile.Process.os_pid(:sys.get_state(conn).sub.proc)
    {listed, 0} = System.cmd("ps", ["-A", "-o", "pid=,ppid=,comm="])

    [cat] =
      for line <- String.split(listed, "\n", trim: true),
          [pid, parent, command] <- [String.split(line, ~r/\s+/, trim: true, parts: 3)],
          parent == Integer.to_string(helper) and Path.basename(command) == "cat",
          do: String.to_integer(pid)

    signal(cat, "STOP")

    :ok =
      :sys.install(
        conn,
        {fn
           :waiting, {:in, {:"$gen_cast", {:notify, ^method, _params}}}, _name ->
             :writing

           :writing, {:noreply, _state}, _name ->
             or_fail(test, "the helper was not let go on", fn -> signal(cat, "CONT") end)
             :done

           state, _event, _name ->
             state
         end, :waiting}
      )
  end

  @doc """
  The program and its connection end once `method` is answered, before `runtime`, which
  waits on that answer, goes on: its next call finds no connection. Returns the task
  that holds the runtime meanwhile.
  """
  def after_answer(runtime, conn, method, finish) do
    test = self()
    holder = Task.async(fn -> or_fail(test, fn -> hold(runtime, conn, finish) end) end)

    :ok =
      :sys.install(
        conn,
        {fn
           :waiting, {:in, message}, _name ->
             if called?(message, method), do: :called, else: :waiting

           :called, {:in, {:subprocess_lines, _reader, lines}}, _name ->
             if Enum.any?(lines, &answer?/1) do
               ref = Process.monitor(holder.pid)
               send(holder.pid, {:answered, self()})

               # A holder that could not end the program has told the test, and is gone:
               # `finish/2` gives up after two waits.
               receive do
                 :finished -> Process.demonitor(ref, [:flush])
                 {:DOWN, ^ref, _, _, _} -> :ok
               after
                 2 * @wait_ms -> :ok
               end

               :done
             else
               :called
             end

           state, _event, _name ->
             state
         end, :waiting}
      )

    holder
  end

  # The runtime goes on when the process that suspended it ends, however that ends.
  defp hold(runtime, conn, finish) do
    ref = Process.monitor(conn)

    receive do
      {:answered, ^conn} -> :ok
    after
      @wait_ms -> raise "the call was never answered"
    end

    true = :erlang.suspend_process(runtime)
    finish.()
    send(conn, :finished)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      @wait_ms -> raise "the connection never ended"
    end

    true = :erlang.resume_process(runtime)
    :ok
  end

  @doc """
  The program and its connection end as `runtime` takes up the turn, or the steer, it is
  next given, which it does before it hears of either.
  """
  def before_call(runtime, conn, finish) do
    test = self()

    :ok =
      :sys.install(
        runtime,
        {fn
           :waiting, {:in, {:"$gen_call", _from, call}}, _name
           when elem(call, 0) in [:take_turn, :start_turn, :steer] ->
             or_fail(test, fn ->
               ref = Process.monitor(conn)
               finish.()

               receive do
                 {:DOWN, ^ref, _, _, _} -> :ok
               after
                 @wait_ms -> raise "the connection never ended"
               end
             end)

             :done

           state, _event, _name ->
             state
         end, :waiting}
      )
  end

  # OTP drops an installed function that raises and hands the message on, to a program
  # still running, so what goes wrong in one has to reach the test by itself.
  defp or_fail(test, failed \\ "the program was not ended at the send", signalling) do
    signalling.()
  catch
    kind, reason ->
      why = Exception.format_banner(kind, reason, __STACKTRACE__)
      error = RuntimeError.exception("#{failed}: #{why}")
      Process.exit(test, {error, __STACKTRACE__})
  end

  @doc """
  Ends the program `os_pid` with `signal`, and returns once it has gone. Raises when it
  cannot be signalled, as when it had gone already.
  """
  def finish(os_pid, signal \\ "KILL") do
    fn ->
      signal(os_pid, signal)
      gone(os_pid, System.monotonic_time(:millisecond) + @wait_ms)
    end
  end

  defp signal(os_pid, signal) do
    # In a process of its own: the one this runs in may trap exits, the port's too.
    {pid, ref} =
      spawn_monitor(fn ->
        kill = ["-#{signal}", Integer.to_string(os_pid)]
        exit(System.cmd("kill", kill, stderr_to_stdout: true))
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, {_, 0}} -> :ok
      {:DOWN, ^ref, :process, ^pid, why} -> raise "#{os_pid} was not signalled: #{inspect(why)}"
    after
      @wait_ms -> raise "#{os_pid} was never signalled"
    end
  end

  # Nothing tells a process other than its parent that it has gone.
  defp gone(os_pid, deadline) do
    cond do
      HalC2.Subprocess.Orphans.gone?(os_pid) -> :ok
      System.monotonic_time(:millisecond) > deadline -> raise "#{os_pid} is still running"
      true -> Process.sleep(2) && gone(os_pid, deadline)
    end
  end

  defp called?({:"$gen_call", _from, {:call, method, _params}}, method), do: true
  defp called?({:"$gen_cast", {:ask, method, _params, _tag}}, method), do: true
  defp called?(_message, _method), do: false

  defp answer?(line) do
    case JSON.decode(line) do
      {:ok, %{"id" => _} = message} -> not is_map_key(message, "method")
      _ -> false
    end
  end
end
