defmodule HalC2.Plugins.Sandbox.Runner do
  @moduledoc """
  What runs inside a plugin's sandbox (`HalC2.Plugins.Sandbox`): a VM of its own
  holding Elixir and this module only, never the MC's code. It compiles the
  plugin's `pure/*.ex` sources from `/plugin` in name order, in memory, says
  `{"ready": true, "modules": [...], "specs": {module: spec}}` (or `{"failed": message}`
  and stops), `specs` holding what each module with a `spec/0` answered, as a node
  type's spec, then answers one JSON line per request on stdin:

      {"id": 1, "module": "AwsBudget.Plan", "function": "run", "args": [...], "timeout": 5000}

  with one line on stdout:

      {"id": 1, "tag": "ok" | "error" | "value", "value": ...}   # what the function returned
      {"id": 1, "failed": "why"}                                  # it raised, ran out of time or memory

  `{:ok, v}` and `{:error, v}` come back tagged so the MC can give the caller the
  same tuple an in-VM call returns; any other value is `"value"`. Each call runs in
  a process of its own, killed past its `timeout`, whose output goes nowhere, so
  the plugin's prints cannot reach the protocol. The VM's own flags (`+hmax`) cap
  each process's memory, and a call killed for it fails alone.

  It uses nothing but Elixir and Erlang, since nothing else is in the sandbox.
  """

  # Its read loop and output sink wait for as long as the sandbox's VM lives, and
  # that VM takes no hot update: a change here has the MC restart, so no sandbox
  # keeps an older runner than the MC talks to. `use` is compile time only.
  use HalC2.Frozen

  # A request longer than this is refused; the MC never sends one (`HalC2.Plugins.Sandbox`).
  @max_request 16 * 1024 * 1024
  # A reply longer than this fails instead, below what `HalC2.Subprocess` reads.
  @max_reply 4 * 1024 * 1024
  @dir "/plugin"

  @doc false
  # The VM's `-eval`: never returns.
  def main do
    # Crash reports and warnings go to stderr, where the MC does not read the protocol.
    _ = :logger.remove_handler(:default)
    {:ok, _} = Application.ensure_all_started(:elixir)
    port = Port.open({:fd, 0, 1}, [:binary, :eof, {:line, 65_536}])
    sink = spawn(&sink/0)

    # Module bodies run while compiling; what they print goes nowhere too.
    Process.group_leader(self(), sink)

    case compile(@dir |> Path.join("*.ex") |> Path.wildcard() |> Enum.sort()) do
      {:ok, modules} ->
        reply(port, %{"ready" => true, "modules" => Map.keys(modules), "specs" => specs(modules)})
        loop(%{port: port, sink: sink, modules: modules, calls: %{}, partial: []})

      {:error, message} ->
        reply(port, %{"failed" => message})
        System.halt(2)
    end
  end

  defp compile(files) do
    Enum.reduce_while(files, {:ok, %{}}, fn file, {:ok, modules} ->
      case compile_file(file) do
        {:ok, compiled} ->
          {:cont, {:ok, Enum.into(compiled, modules, fn {m, _} -> {inspect(m), m} end)}}

        {:error, message} ->
          {:halt, {:error, message}}
      end
    end)
  end

  # The compiler's first error says why, where the exception only says that it failed.
  # Compiling the plugin's pure code is the sandbox's purpose; this runs only inside it.
  # sobelow_skip ["RCE.Compile"]
  defp compile_file(file) do
    {result, diagnostics} =
      Code.with_diagnostics(fn ->
        try do
          {:ok, Code.compile_file(file)}
        rescue
          e -> {:error, message(e)}
        catch
          kind, reason -> {:error, Exception.format_banner(kind, reason)}
        end
      end)

    case {result, Enum.find(diagnostics, &(&1.severity == :error))} do
      {{:ok, compiled}, _} ->
        {:ok, compiled}

      {{:error, _}, %{message: message} = diagnostic} ->
        {:error, "#{Path.relative_to(file, @dir)}#{at(diagnostic)} does not compile: #{message}"}

      {{:error, message}, nil} ->
        {:error, "#{Path.relative_to(file, @dir)} does not compile: #{message}"}
    end
  end

  # Each module's `spec/0` that answers a JSON object; a spec that raises or is not
  # one is left out, so the node type is not offered.
  defp specs(modules) do
    for {name, mod} <- modules, function_exported?(mod, :spec, 0), into: %{} do
      spec =
        try do
          spec = mod.spec()
          if is_map(spec), do: spec |> JSON.encode!() |> JSON.decode!()
        rescue
          _ -> nil
        catch
          _, _ -> nil
        end

      {name, spec}
    end
    |> Map.reject(fn {_, spec} -> spec == nil end)
  end

  defp at(%{position: {line, _column}}), do: ":#{line}"
  defp at(%{position: line}) when is_integer(line) and line > 0, do: ":#{line}"
  defp at(_), do: ""

  defp message(%{description: description, line: line})
       when is_binary(description) and is_integer(line),
       do: "line #{line}: #{description}"

  defp message(e), do: Exception.message(e)

  defp loop(state) do
    receive do
      {port, {:data, {:noeol, chunk}}} when port == state.port ->
        loop(%{state | partial: [state.partial | chunk]})

      {port, {:data, {:eol, chunk}}} when port == state.port ->
        line = IO.iodata_to_binary([state.partial | chunk])
        loop(request(%{state | partial: []}, line))

      # The MC closed stdin: it is done with this sandbox.
      {port, :eof} when port == state.port ->
        System.halt(0)

      {:result, id, result} ->
        case Map.pop(state.calls, id) do
          {nil, _} ->
            loop(state)

          {{_pid, monitor, timer}, calls} ->
            Process.demonitor(monitor, [:flush])
            Process.cancel_timer(timer)
            reply(state.port, answer(id, result))
            loop(%{state | calls: calls})
        end

      {:overdue, id, timeout} ->
        case Map.pop(state.calls, id) do
          {nil, _} ->
            loop(state)

          {{pid, monitor, _timer}, calls} ->
            Process.demonitor(monitor, [:flush])
            Process.exit(pid, :kill)
            reply(state.port, %{"id" => id, "failed" => "did not finish within #{timeout} ms"})
            loop(%{state | calls: calls})
        end

      {:DOWN, monitor, :process, _pid, reason} ->
        case Enum.find(state.calls, fn {_, {_, m, _}} -> m == monitor end) do
          nil ->
            loop(state)

          {id, {_pid, _monitor, timer}} ->
            Process.cancel_timer(timer)
            reply(state.port, %{"id" => id, "failed" => died(reason)})
            loop(%{state | calls: Map.delete(state.calls, id)})
        end

      _ ->
        loop(state)
    end
  end

  # Killed by `+hmax` (the only kill no one else sends) or ended some other way.
  defp died(:killed), do: "used more memory than its sandbox allows"
  defp died(reason), do: "stopped: #{Exception.format_exit(reason)}"

  defp request(state, line) when byte_size(line) > @max_request, do: state

  defp request(state, line) do
    case JSON.decode(line) do
      {:ok, %{"id" => id, "module" => module, "function" => function, "args" => args} = req}
      when is_integer(id) and is_binary(module) and is_binary(function) and is_list(args) ->
        case resolve(state.modules, module, function, length(args)) do
          {:ok, mod, fun} -> start(state, id, mod, fun, args, timeout(req["timeout"]))
          {:error, message} -> reply(state.port, %{"id" => id, "failed" => message}) && state
        end

      _ ->
        state
    end
  end

  defp timeout(ms) when is_integer(ms) and ms > 0, do: ms
  defp timeout(_), do: 5_000

  # Only a function of the plugin's own pure modules can be called, never one of
  # Elixir's or Erlang's, and only by a name it already has: no atom is made here.
  defp resolve(modules, module, function, arity) do
    with {:ok, mod} <- Map.fetch(modules, module),
         {fun, ^arity} <-
           Enum.find(mod.__info__(:functions), fn {f, a} ->
             Atom.to_string(f) == function and a == arity
           end) do
      {:ok, mod, fun}
    else
      _ -> {:error, "#{module}.#{function}/#{arity} is not in the plugin's pure code"}
    end
  end

  defp start(state, id, mod, fun, args, timeout) do
    me = self()
    sink = state.sink

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.group_leader(self(), sink)
        send(me, {:result, id, run(mod, fun, args)})
      end)

    timer = Process.send_after(me, {:overdue, id, timeout}, timeout)
    %{state | calls: Map.put(state.calls, id, {pid, monitor, timer})}
  end

  defp run(mod, fun, args) do
    {:returned, apply(mod, fun, args)}
  rescue
    e -> {:raised, Exception.message(e)}
  catch
    kind, reason -> {:raised, Exception.format_banner(kind, reason)}
  end

  defp answer(id, {:raised, message}), do: %{"id" => id, "failed" => "raised: #{message}"}

  defp answer(id, {:returned, value}) do
    {tag, value} =
      case value do
        {:ok, v} -> {"ok", v}
        {:error, v} -> {"error", if(is_binary(v), do: v, else: inspect(v))}
        v -> {"value", v}
      end

    line = JSON.encode!(%{"id" => id, "tag" => tag, "value" => value})

    if byte_size(line) > @max_reply,
      do: %{"id" => id, "failed" => "returned more than #{div(@max_reply, 1024 * 1024)} MB"},
      else: {:encoded, line}
  rescue
    _ -> %{"id" => id, "failed" => "returned a value that is not JSON: #{inspect(value)}"}
  end

  defp reply(port, {:encoded, line}), do: Port.command(port, [line, ?\n])
  defp reply(port, message), do: Port.command(port, [JSON.encode!(message), ?\n])

  # An I/O server that answers every request and keeps nothing.
  defp sink do
    receive do
      {:io_request, from, ref, request} ->
        send(from, {:io_reply, ref, sunk(request)})
        sink()

      _ ->
        sink()
    end
  end

  defp sunk({:get_chars, _, _}), do: :eof
  defp sunk({:get_chars, _, _, _}), do: :eof
  defp sunk({:get_line, _}), do: :eof
  defp sunk({:get_line, _, _}), do: :eof
  defp sunk({:get_until, _, _, _, _}), do: :eof
  defp sunk({:get_until, _, _, _, _, _}), do: :eof
  defp sunk({:get_geometry, _}), do: {:error, :enotsup}
  defp sunk({:get_opts}), do: []
  defp sunk(_), do: :ok
end
