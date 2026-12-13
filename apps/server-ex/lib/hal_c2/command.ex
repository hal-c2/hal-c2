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

    exile =
      [
        stderr: :consume,
        ignore_epipe: true,
        # Exile's own 5 s wait for the exit after both streams close would stop a
        # command that outlives them; the task's deadline below is the only limit.
        exit_timeout: :infinity,
        env: HalC2.Subprocess.Env.overlay(opts[:env] || [])
      ] ++
        if(opts[:cd], do: [cd: opts[:cd]], else: []) ++
        if(opts[:input], do: [input: [opts[:input]]], else: [])

    # In a task: a program that outlives its time is stopped by the task's end, which
    # Exile's watcher turns into signals to the program.
    task = Task.async(fn -> collect(argv, exile, max, mode) end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:limit, stream}} ->
        {:error, {:output_limit, "#{name} wrote more than #{max} bytes to #{stream}"}}

      {:ok, {:ok, streams, code}} ->
        {:ok, result(streams, code, max, opts[:marker] || "")}

      {:ok, {:error, message}} ->
        {:error, {:not_started, "#{name} could not start: #{message}"}}

      {:exit, reason} ->
        {:error, {:not_started, "#{name} could not start: #{inspect(reason)}"}}

      nil ->
        {:error, {:timed_out, "#{name} timed out after #{timeout} ms"}}
    end
  end

  defp collect(argv, exile, max, mode) do
    empty = %{stdout: {[], 0}, stderr: {[], 0}}

    Exile.stream(argv, exile)
    |> Enum.reduce_while({empty, 1}, fn
      {:exit, {:status, code}}, {streams, _} ->
        {:cont, {streams, code}}

      {:exit, _other}, acc ->
        {:cont, acc}

      {stream, data}, {streams, code} ->
        {kept, before} = streams[stream]
        size = before + byte_size(data)

        cond do
          size <= max ->
            {:cont, {%{streams | stream => {[kept, data], size}}, code}}

          mode == :error ->
            {:halt, {:limit, stream}}

          # Past the limit only the count grows: the program runs on to its exit.
          true ->
            kept = if before < max, do: [kept, binary_part(data, 0, max - before)], else: kept
            {:cont, {%{streams | stream => {kept, size}}, code}}
        end
    end)
    |> case do
      {:limit, stream} -> {:limit, stream}
      {streams, code} -> {:ok, streams, code}
    end
  rescue
    error -> {:error, Exception.message(error)}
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
