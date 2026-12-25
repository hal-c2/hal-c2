defmodule HalC2.Test.FakeServer do
  @moduledoc """
  A server that runs outside this VM and tells the test what happens to it
  (`fake_servers.py`): what it receives, and a SIGTERM. A test starts it as an agent or a
  terminal would, with `command/2`, and `await/2` returns once it listens.

  It ends when the test's end of the connection closes, so none outlives its test.
  """

  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  @script Path.expand("fake_servers.py", __DIR__)
  @timeout 10_000

  @doc "The test's end, which a server started with `command/2` reports to."
  def open do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, packet: :line])

    {:ok, control} = :inet.port(listen)
    %{listen: listen, control: control}
  end

  @doc "The shell command that runs the server; `flags` are `fake_servers.py`'s."
  def command(%{control: control}, flags \\ []),
    do: Enum.map_join(argv(control, flags), " ", &sh/1)

  @doc "`command/2` as a list of arguments."
  def argv(control, flags) when is_integer(control),
    do: ["python3", "-u", @script, to_string(control) | Enum.map(flags, &to_string/1)]

  def argv(%{control: control}, flags), do: argv(control, flags)

  @doc "The started server: its port and its `count` processes, a `--worker` last."
  def await(%{listen: listen} = server, count \\ 1) do
    deadline = System.monotonic_time(:millisecond) + @timeout

    processes =
      1..count
      |> Enum.map(fn _ -> started(listen, deadline) end)
      |> Enum.sort_by(& &1.worker)

    Map.merge(server, %{port: hd(processes).port, processes: processes})
  end

  # The next process to say it started. The test's end is a listener of this VM, which no
  # thread started, so a scan of the MC's may ask it for a page (`HalC2.LocalServers`):
  # a connection that says anything else, or nothing, is let go.
  defp started(listen, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    socket =
      case :gen_tcp.accept(listen, left) do
        {:ok, socket} -> socket
        {:error, reason} -> flunk("no server said it started: #{inspect(reason)}")
      end

    with {:ok, line} <- :gen_tcp.recv(socket, 0, left),
         {:ok, %{"event" => "started", "pid" => pid, "port" => port} = said} <- JSON.decode(line) do
      %{pid: pid, port: port, worker: said["worker"], socket: socket}
    else
      _ ->
        :gen_tcp.close(socket)
        started(listen, deadline)
    end
  end

  @doc """
  What a server of one process received so far, as its events but for "started". A
  connection of the test's own marks the end, which also shows that one is recorded.
  """
  def received(%{port: port, processes: [%{socket: socket}]}) do
    mark = "mark-#{System.unique_integer([:positive])}"
    {:ok, connection} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    :ok = :gen_tcp.send(connection, mark)
    events = until(socket, &(&1["hex"] == Base.encode16(mark, case: :lower)))
    :gen_tcp.close(connection)
    # Without the mark's own connection and data.
    Enum.drop(events, -2)
  end

  @doc "What process `index` said until it ended."
  def said(%{processes: processes}, index \\ 0),
    do: until(Enum.at(processes, index).socket, &(&1 == :closed)) |> Enum.drop(-1)

  @doc "Ends the server and returns once it has."
  def stop(%{processes: processes} = server) do
    for %{socket: socket} <- processes, do: :gen_tcp.shutdown(socket, :write)
    for {_, index} <- Enum.with_index(processes), do: said(server, index)
    :ok
  end

  defp until(socket, last?, events \\ []) do
    event = next(socket)
    events = [event | events]

    cond do
      last?.(event) -> Enum.reverse(events)
      event == :closed -> flunk("the server ended: #{inspect(Enum.reverse(events))}")
      true -> until(socket, last?, events)
    end
  end

  defp next(socket) do
    case :gen_tcp.recv(socket, 0, @timeout) do
      {:ok, line} -> JSON.decode!(line)
      {:error, reason} when reason in [:closed, :econnreset] -> :closed
      {:error, reason} -> flunk("the server said nothing: #{inspect(reason)}")
    end
  end
end
