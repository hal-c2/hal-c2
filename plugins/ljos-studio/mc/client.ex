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
  def run(program, args, calls, timeout) do
    port =
      Port.open({:spawn_executable, program}, [
        :binary,
        :exit_status,
        :use_stdio,
        {:line, 65_536},
        args: args
      ])

    deadline = System.monotonic_time(:millisecond) + timeout
    os_pid = Port.info(port, :os_pid)

    result = session(port, calls, deadline)
    close(port, os_pid, match?({:error, _}, result))
    result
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
          {:error, _} = failed -> {:halt, failed}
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

  defp send_line(port, message), do: Port.command(port, [JSON.encode!(message), "\n"])

  # Closing the port closes Studio's input, which ends its session. A server that
  # failed to answer in time may be busy (a deck renders for minutes): it is
  # stopped by the process id the port started, never one found by name. A
  # session that ended by Studio exiting has nothing left to close.
  defp close(port, os_pid, stop?) do
    if Port.info(port) != nil do
      Port.close(port)

      with true <- stop?,
           {:os_pid, pid} <- os_pid,
           kill when is_binary(kill) <- System.find_executable("kill") do
        System.cmd(kill, ["-TERM", Integer.to_string(pid)], stderr_to_stdout: true)
      end
    end

    :ok
  rescue
    _ -> :ok
  end
end
