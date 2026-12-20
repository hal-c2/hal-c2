defmodule HalC2.LogOutput do
  @moduledoc """
  The MC's log handlers: Erlang's `logger_std_h`, except that a log line it cannot write
  is dropped instead of failing the process that logged it.

  When the device under a `logger_std_h` handler fails (a full disk under the console's
  output or `server.log`), the handler's process dies on the write. The next line logged
  anywhere then finds it dead, and `:logger` removes the handler and reports that on
  stderr, from the process that logged; on the same full disk that report raises too,
  and a request handler, a stream or a provider runtime crashes over a log line
  (upstream pingdotgg/t3code#34488). Here such a line is lost and the logging process
  goes on; the handler stays installed, so nothing reports its removal.

  `HalC2.LogFile.install/0` puts the console and `server.log` handlers on this module.
  """

  @doc """
  Moves the handler `id`, if there is one, onto this module, keeping its config. If the
  handler cannot be added there, its original config is put back and `{:error, reason}`
  is returned, so the console is never left without a handler. `module` is for tests.
  """
  def guard(id, module \\ __MODULE__) do
    case :logger.get_handler_config(id) do
      {:ok, %{module: :logger_std_h} = original} ->
        # Not a set_handler_config: the module of a handler cannot change in place.
        config = Map.drop(original, [:id, :module])
        :ok = :logger.remove_handler(id)
        config = Map.update(config, :config, %{}, &Map.drop(&1, [:olp]))

        case :logger.add_handler(id, module, config) do
          :ok ->
            :ok

          {:error, reason} ->
            restored = :logger.add_handler(id, :logger_std_h, config)

            require Logger

            Logger.error(
              "Could not move log handler #{inspect(id)} onto #{inspect(module)} " <>
                "(#{inspect(reason)}); original handler restored: #{inspect(restored)}"
            )

            {:error, reason}
        end

      _ ->
        :ok
    end
  end

  @doc "Writes the handler `id`'s buffered lines out, as `:logger_std_h.filesync/1`."
  def filesync(id), do: :logger_h_common.filesync(__MODULE__, id)

  @doc false
  def log(event, config) do
    :logger_h_common.log(event, config)
  catch
    # The handler's process is gone (its device failed) or the write raised: the line is lost.
    _kind, _reason -> :ok
  end

  # The rest is `logger_std_h`, which `logger_h_common` calls back on the handler's module.
  defdelegate adding_handler(config), to: :logger_std_h
  defdelegate removing_handler(config), to: :logger_std_h
  defdelegate changing_config(set_or_update, old, new), to: :logger_std_h
  defdelegate filter_config(config), to: :logger_std_h

  @doc false
  defdelegate check_config(name, set_or_update, old, new), to: :logger_std_h
  @doc false
  defdelegate init(name, config), to: :logger_std_h
  @doc false
  defdelegate config_changed(name, config, state), to: :logger_std_h
  @doc false
  defdelegate reset_state(name, state), to: :logger_std_h
  @doc false
  defdelegate filesync(name, mode, state), to: :logger_std_h
  @doc false
  defdelegate write(name, mode, bin, state), to: :logger_std_h
  @doc false
  defdelegate handle_info(name, message, state), to: :logger_std_h
  @doc false
  defdelegate terminate(name, reason, state), to: :logger_std_h
end
