defmodule HalC2.Command do
  @moduledoc """
  Runs a host program the MC needs to answer a client and waits for it, bounded in
  time and output. A program that exits non-zero is a result like any other; only one
  that cannot start, runs past its time or writes past the limit fails, saying which
  program and where.
  """

  @max_bytes 8 * 1024 * 1024

  @type result :: %{
          code: integer,
          stdout: binary,
          stderr: binary,
          stdout_truncated: boolean,
          stderr_truncated: boolean,
          stdout_invalid_utf8: boolean,
          stderr_invalid_utf8: boolean
        }

  @type reason :: :not_started | :timed_out | :output_limit

  @doc """
  Runs `command args`. Options: `:cd`, `:env` (`[{name, value}]`), `:input` (stdin),
  `:timeout` (ms; `:command_timeout_ms`, a minute by default), `:max_bytes` (each of
  stdout and stderr, 8 MiB by default) and `:output`: `:error` (the default) stops the
  program as soon as a stream passes the limit and fails; `:truncate` keeps each stream
  up to the limit followed by `:marker` and lets the program finish. Output that is not
  valid UTF-8 has its bad bytes replaced and is marked so.

  A program stopped for its time or its output is sent SIGTERM, then SIGKILL within
  half a second, and has exited by the time this returns, so a caller can retry or
  free what it held straight away. So have the children it started, unless one left
  its process group.
  """
  @spec run(String.t(), [String.t()], keyword) ::
          {:ok, result} | {:error, {reason, String.t()}}
  def run(command, args, opts \\ []) do
    cwd = opts[:cd]
    name = if cwd, do: "'#{command}' in '#{cwd}'", else: "'#{command}'"

    cond do
      cwd != nil and not File.dir?(cwd) ->
        {:error, {:not_started, "#{name} could not start: the folder does not exist"}}

      path = executable(command, cwd) ->
        start([path | args], name, opts)

      true ->
        {:error, {:not_started, "#{name} could not start: #{not_found()}"}}
    end
  end

  # A command with a slash is a path, relative to the folder it runs in like a shell's.
  defp executable(command, cwd) do
    if String.contains?(command, "/") do
      path = if cwd, do: Path.expand(command, cwd), else: command
      if File.regular?(path), do: path
    else
      System.find_executable(command)
    end
  end

  # Why a name was not found: a PATH entry that is a file is named, since a lookup
  # through it can never succeed.
  defp not_found do
    files =
      System.get_env("PATH", "")
      |> String.split(":", trim: true)
      |> Enum.filter(&File.regular?/1)

    case files do
      [] ->
        "it was not found on the PATH"

      files ->
        "it was not found on the PATH, which names files as folders: #{Enum.join(files, ", ")}"
    end
  end

  defp start(argv, name, opts) do
    timeout = opts[:timeout] || Application.get_env(:hal_c2, :command_timeout_ms, 60_000)
    max = opts[:max_bytes] || @max_bytes
    mode = opts[:output] || :error
    deadline = System.monotonic_time(:millisecond) + timeout

    exile =
      [stderr: :consume, env: HalC2.Subprocess.Env.overlay(opts[:env] || [])] ++
        if(opts[:cd], do: [cd: opts[:cd]], else: [])

    # The program is owned by a task, so its link and messages never reach the caller;
    # the task returns only once the program has exited, however the run ends.
    task = Task.async(fn -> own(argv, exile, opts[:input], deadline, max, mode) end)

    case Task.await(task, :infinity) do
      {:limit, stream} ->
        {:error, {:output_limit, "#{name} wrote more than #{max} bytes to #{stream}"}}

      {:ok, streams, code} ->
        {:ok, result(streams, code, max, opts[:marker] || "")}

      {:error, message} ->
        {:error, {:not_started, "#{name} could not start: #{message}"}}

      :timed_out ->
        {:error, {:timed_out, "#{name} timed out after #{timeout} ms"}}
    end
  end

  # Reads in one task and writes the input in another, so this one is free to stop the
  # program at the deadline. A program that closed its streams still has until the
  # deadline to exit.
  defp own(argv, exile, input, deadline, max, mode) do
    case Exile.Process.start_link(argv, exile) do
      {:ok, process} -> run_owned(process, input, deadline, max, mode)
      {:error, reason} -> {:error, inspect(reason)}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp run_owned(process, input, deadline, max, mode) do
    group = group(process)
    reader = Task.async(fn -> read(process, max, mode) end)
    writer = if input, do: Task.async(fn -> write(process, input) end)
    left = fn -> max(0, deadline - System.monotonic_time(:millisecond)) end
    %{exit_ref: exit_ref, monitor_ref: monitor_ref} = process

    outcome =
      case Task.yield(reader, left.()) do
        {:ok, {:eof, streams}} ->
          receive do
            {^exit_ref, {:ok, code}} -> {:ok, streams, code}
            {^exit_ref, {:error, reason}} -> {:error, inspect(reason)}
            {:DOWN, ^monitor_ref, _, _, reason} -> {:error, inspect(reason)}
          after
            left.() -> stop(process, group, :timed_out)
          end

        {:ok, other} ->
          stop(process, group, other)

        nil ->
          stop(process, group, :timed_out)
      end

    # A program's own child can hold its streams open after it exits.
    Task.shutdown(reader, :brutal_kill)
    if writer, do: Task.shutdown(writer, :brutal_kill)
    outcome
  end

  # Every port program leads its own session and process group (`erl_child_setup`
  # calls `setsid`), and its children share that group unless they leave it. The
  # group's id is the program's pid, taken while the program is surely unreaped.
  defp group(process) do
    case Exile.Process.os_pid(process) do
      {:ok, os_pid} -> os_pid
      :undefined -> nil
    end
  catch
    :exit, _ -> nil
  end

  # The whole group gets SIGTERM now. Exile's exit sequence sends the program it again
  # and then SIGKILL within the grace, and `await_exit` returns once its exit is in;
  # whatever else of the group outlives the grace gets SIGKILL. Neither waits past
  # the group being gone, so nothing is left running.
  @grace_ms 500
  defp stop(process, group, outcome) do
    until = System.monotonic_time(:millisecond) + @grace_ms
    signal_group(group, :sigterm)

    try do
      Exile.Process.await_exit(process, @grace_ms)
    catch
      # Its server is gone, and the port with it.
      :exit, _ -> :ok
    end

    unless gone?(group, until) do
      signal_group(group, :sigkill)
      gone?(group, System.monotonic_time(:millisecond) + @grace_ms)
    end

    outcome
  end

  # Exile's NIFs pass the pid straight to kill(2), where a negative one names a group.
  defp signal_group(nil, _signal), do: :ok

  defp signal_group(group, signal) do
    if alive?(group), do: Exile.Process.Nif.nif_kill(-group, signal)
  end

  # Members of the group are not the MC's children, so nothing reports their exit:
  # this looks every few milliseconds, until `until`. A member killed with SIGKILL is
  # gone once its new parent (init or a subreaper) has reaped it.
  @look_ms 5
  defp gone?(nil, _until), do: true

  defp gone?(group, until) do
    cond do
      not alive?(group) ->
        true

      System.monotonic_time(:millisecond) >= until ->
        false

      true ->
        Process.sleep(@look_ms)
        gone?(group, until)
    end
  end

  defp alive?(group), do: Exile.Process.Nif.nif_is_os_pid_alive(-group)

  defp write(process, input) do
    with :ok <- Exile.Process.change_pipe_owner(process, :stdin, self()),
         :ok <- Exile.Process.write(process, input) do
      Exile.Process.close_stdin(process)
    end
  end

  defp read(process, max, mode) do
    with :ok <- Exile.Process.change_pipe_owner(process, :stdout, self()),
         :ok <- Exile.Process.change_pipe_owner(process, :stderr, self()) do
      read(process, %{stdout: {[], 0}, stderr: {[], 0}}, max, mode)
    else
      {:error, reason} -> {:error, "could not read its output: #{inspect(reason)}"}
    end
  end

  defp read(process, streams, max, mode) do
    case Exile.Process.read_any(process) do
      {:ok, {stream, data}} ->
        data = IO.iodata_to_binary(data)
        {kept, before} = streams[stream]
        size = before + byte_size(data)

        cond do
          size <= max ->
            read(process, %{streams | stream => {[kept, data], size}}, max, mode)

          mode == :error ->
            {:limit, stream}

          # Past the limit only the count grows: the program runs on to its exit.
          true ->
            kept = if before < max, do: [kept, binary_part(data, 0, max - before)], else: kept
            read(process, %{streams | stream => {kept, size}}, max, mode)
        end

      :eof ->
        {:eof, streams}

      {:error, reason} ->
        {:error, "could not read its output: #{inspect(reason)}"}
    end
  end

  # The atoms are made from the two streams named here, never from input.
  # sobelow_skip ["DOS.BinToAtom"]
  defp result(streams, code, max, marker) do
    for stream <- [:stdout, :stderr], reduce: %{code: code} do
      result ->
        {kept, size} = streams[stream]
        kept = IO.iodata_to_binary(kept)
        text = String.replace_invalid(kept)
        truncated = size > max

        result
        |> Map.put(stream, if(truncated, do: text <> marker, else: text))
        |> Map.put(:"#{stream}_truncated", truncated)
        |> Map.put(:"#{stream}_invalid_utf8", text != kept)
    end
  end
end
