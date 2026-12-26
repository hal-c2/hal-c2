defmodule HalC2.Test.GoneAtSend do
  @moduledoc """
  Ends a provider's program between the runtime's last look at it and the call that
  starts the turn, at a point the test names. Each function sets the end up and returns
  at once; the message sent next meets it.

  The program is ended from inside the process that must not hear of it yet
  (`:sys.install/2`), so nothing here depends on how fast either side is.
  """

  @wait_ms 30_000

  @doc """
  The program ends as its connection takes up the call of `method`, before the
  connection writes it: the write fails, or goes to a program nobody runs.
  """
  def at_write(conn, method, finish) do
    :ok =
      :sys.install(
        conn,
        {fn
           :waiting, {:in, message}, _name ->
             if called?(message, method) do
               finish.()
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
             signal(cat, "CONT")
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
    holder = Task.async(fn -> hold(runtime, conn, finish) end)

    :ok =
      :sys.install(
        conn,
        {fn
           :waiting, {:in, message}, _name ->
             if called?(message, method), do: :called, else: :waiting

           :called, {:in, {:subprocess_lines, _reader, lines}}, _name ->
             if Enum.any?(lines, &answer?/1) do
               send(holder.pid, {:answered, self()})

               receive do
                 :finished -> :done
               after
                 @wait_ms -> raise "the program never ended"
               end
             else
               :called
             end

           state, _event, _name ->
             state
         end, :waiting}
      )

    holder
  end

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
    :ok =
      :sys.install(
        runtime,
        {fn
           :waiting, {:in, {:"$gen_call", _from, call}}, _name
           when elem(call, 0) in [:take_turn, :start_turn, :steer] ->
             ref = Process.monitor(conn)
             finish.()

             receive do
               {:DOWN, ^ref, _, _, _} -> :done
             after
               @wait_ms -> raise "the connection never ended"
             end

           state, _event, _name ->
             state
         end, :waiting}
      )
  end

  @doc "Ends the program `os_pid` with `signal`, and returns once it has gone."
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
        {_, 0} = System.cmd("kill", ["-#{signal}", Integer.to_string(os_pid)])
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, :normal} -> :ok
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
