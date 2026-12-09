defmodule HalC2Plugins.LjosStudio.Client do
  @moduledoc """
  One short session with Studio's MCP server (`studio --mcp`) on stdio, for the
  Studio page: it starts the server in a project's folder, initializes, calls the
  tools asked for in order, and closes its input, which ends the server.

  `run/4` answers `{:ok, [answer]}`, one per call, each `{:ok, value}` (the tool's
  structured content, else its text read as JSON, else the text) or `{:error,
  message}` (the tool refused, with Studio's message). It answers `{:error,
  message}` when Studio could not start, stopped, or did not answer before the
  deadline; a server still running then is stopped by the process id it was started
  with.
  """

  @protocol "2025-03-26"

  @doc "Runs `calls` (`[{tool, arguments}]`) against `program args`, all within `timeout` ms."
  #
  # The port is linked to the caller, and a write to a Studio that already exited
  # ends the port with `:epipe`, which would end the caller too. Exits are trapped
  # for the session, so the port's end is a message the session reads as Studio
  # stopping, and `close/3` takes it from the mailbox before the flag is restored.
  def run(program, args, calls, timeout) do
    trapping = Process.flag(:trap_exit, true)

    try do
      with {:ok, port} <- start(program, args) do
        deadline = System.monotonic_time(:millisecond) + timeout
        os_pid = Port.info(port, :os_pid)

        case session(port, calls, deadline) do
          {:exited, message} ->
            {:error, message}

          result ->
            close(port, os_pid, match?({:error, _}, result))
            result
        end
      end
    after
      Process.flag(:trap_exit, trapping)
    end
  end

  defp start(program, args) do
    {:ok,
     Port.open({:spawn_executable, program}, [
       :binary,
       :exit_status,
       :use_stdio,
       {:line, 65_536},
       args: args
     ])}
  rescue
    error -> {:error, "Studio could not start (#{program}): #{Exception.message(error)}"}
  end

  defp session(port, calls, deadline) do
    initialize = %{
      "protocolVersion" => @protocol,
      "capabilities" => %{},
      "clientInfo" => %{"name" => "hal-c2-ljos-studio", "version" => "1"}
    }

    with {:ok, _} <- request(port, 1, "initialize", initialize, deadline) do
      send_line(port, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

      calls
      |> Enum.with_index(2)
      |> Enum.reduce_while({:ok, []}, fn {{tool, arguments}, id}, {:ok, answers} ->
        params = %{"name" => tool, "arguments" => arguments}

        case request(port, id, "tools/call", params, deadline) do
          {:ok, result} -> {:cont, {:ok, [answer(result) | answers]}}
          {:refused, message} -> {:cont, {:ok, [{:error, message} | answers]}}
          failed -> {:halt, failed}
        end
      end)
      |> case do
        {:ok, answers} -> {:ok, Enum.reverse(answers)}
        failed -> failed
      end
    else
      {:refused, message} -> {:error, "Studio refused to start a session: #{message}"}
      failed -> failed
    end
  end

  defp request(port, id, method, params, deadline) do
    send_line(port, %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params})
    await(port, id, deadline, "")
  end

  # Lines that are not the answer are skipped: notifications, and requests of the
  # server's, which are answered so it never waits on us.
  defp await(port, id, deadline, partial) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, {:noeol, chunk}}} ->
        await(port, id, deadline, partial <> chunk)

      {^port, {:data, {:eol, chunk}}} ->
        case JSON.decode(partial <> chunk) do
          {:ok, %{"id" => ^id, "result" => result}} ->
            {:ok, result}

          {:ok, %{"id" => ^id, "error" => error}} ->
            {:refused, message(error)}

          {:ok, %{"id" => other, "method" => method}} ->
            answer_server(port, other, method)
            await(port, id, deadline, "")

          _ ->
            await(port, id, deadline, "")
        end

      {^port, {:exit_status, status}} ->
        {:error, "Studio stopped (exit status #{status})."}

      {:EXIT, ^port, reason} ->
        {:exited, "Studio stopped (#{inspect(reason)})."}
    after
      left -> {:error, "Studio did not answer in time."}
    end
  end

  defp answer_server(port, id, "ping"),
    do: send_line(port, %{"jsonrpc" => "2.0", "id" => id, "result" => %{}})

  defp answer_server(port, id, method) do
    send_line(port, %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => %{"code" => -32_601, "message" => "#{method} is not supported here."}
    })
  end

  defp answer(%{"isError" => true} = result), do: {:error, text(result) || "Studio refused."}
  defp answer(%{"structuredContent" => value}) when value != nil, do: {:ok, value}

  defp answer(result) do
    case text(result) do
      nil ->
        {:ok, nil}

      text ->
        case JSON.decode(text) do
          {:ok, value} -> {:ok, value}
          _ -> {:ok, text}
        end
    end
  end

  defp text(%{"content" => content}) when is_list(content) do
    case for(%{"type" => "text", "text" => text} <- content, do: text) do
      [] -> nil
      texts -> Enum.join(texts, "\n")
    end
  end

  defp text(_result), do: nil

  defp message(%{"message" => message}) when is_binary(message), do: message
  defp message(error), do: inspect(error)

  # A port that already ended refuses the write; the session then reads its exit.
  defp send_line(port, message) do
    Port.command(port, [JSON.encode!(message), "\n"])
  rescue
    ArgumentError -> false
  end

  # Closing the port closes Studio's input, which ends its session. A server that
  # failed to answer in time may be busy (a deck renders for minutes): it is
  # stopped by the process id the port started, never one found by name. A
  # session that ended by Studio exiting has nothing left to close.
  #
  # The port's exit signal reaches the trapping caller once the port is gone (before
  # `Port.close/1` returns, when it closes it), so it is waited for and dropped. A
  # session that ended on that signal has already read it and does not close.
  defp close(port, os_pid, stop?) do
    if Port.info(port) != nil do
      Port.close(port)

      with true <- stop?,
           {:os_pid, pid} <- os_pid,
           kill when is_binary(kill) <- System.find_executable("kill") do
        System.cmd(kill, ["-TERM", Integer.to_string(pid)], stderr_to_stdout: true)
      end
    end

    drop_exit(port)
  rescue
    _ -> drop_exit(port)
  end

  defp drop_exit(port) do
    receive do
      {:EXIT, ^port, _reason} -> :ok
    after
      1_000 -> :ok
    end
  end
end
